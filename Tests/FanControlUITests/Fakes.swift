import XCTest
import FanControlCore
@testable import FanControlUI

// MARK: - Fakes of the three protocols

final class FakeFans: FanMonitoring, @unchecked Sendable {
    private let lock = NSLock()
    private var _fans: [FanReading]
    var error: FanControlError?
    private var _readGate: HardwareReadGate?

    init(_ fans: [FanReading] = FakeFans.standard) { _fans = fans }

    static let standard: [FanReading] = [
        FanReading(index: 0, name: "Left Fan", currentRPM: 1500, minRPM: 1200, maxRPM: 5779, targetRPM: nil, isForced: false),
        FanReading(index: 1, name: "Right Fan", currentRPM: 1600, minRPM: 1200, maxRPM: 6241, targetRPM: nil, isForced: false),
    ]

    var fans: [FanReading] {
        get { lock.lock(); defer { lock.unlock() }; return _fans }
        set { lock.lock(); _fans = newValue; lock.unlock() }
    }

    var readGate: HardwareReadGate? {
        get { lock.withLock { _readGate } }
        set { lock.withLock { _readGate = newValue } }
    }

    func readFans() throws -> [FanReading] {
        if let error { throw error }
        let readings = fans
        readGate?.wait()
        return readings
    }
}

final class FakeTemperatures: TemperatureMonitoring, @unchecked Sendable {
    private let lock = NSLock()
    private var _readings: [TemperatureReading] = [
        TemperatureReading(id: "Tp01", name: "Performance Core 1", group: .cpu, celsius: 61, isWellKnown: true),
        TemperatureReading(id: "Tp02", name: "Performance Core 2", group: .cpu, celsius: 66, isWellKnown: true),
        TemperatureReading(id: "Tg01", name: "GPU Cluster 1", group: .gpu, celsius: 55, isWellKnown: true),
        TemperatureReading(id: "TB1T", name: "Battery 1", group: .battery, celsius: 31, isWellKnown: true),
        TemperatureReading(id: "Tx9Z", name: "Tx9Z", group: .other, celsius: 70, isWellKnown: false),
    ]
    /// One entry per read: true for a well-known-only read.
    private var _reads: [Bool] = []
    private var _readsStarted = 0
    private var _readDelay: TimeInterval = 0
    private var _readGate: HardwareReadGate?

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    var readings: [TemperatureReading] { get { locked { _readings } } set { locked { _readings = newValue } } }
    var reads: [Bool] { locked { _reads } }
    /// Reads begun, finished or not.
    var readsStarted: Int { locked { _readsStarted } }
    var readDelay: TimeInterval { get { locked { _readDelay } } set { locked { _readDelay = newValue } } }
    var readGate: HardwareReadGate? { get { locked { _readGate } } set { locked { _readGate = newValue } } }
    func clearReads() { locked { _reads = []; _readsStarted = 0 } }

    /// Sets one sensor's value.
    func set(_ id: String, _ celsius: Double) {
        locked {
            _readings = _readings.map {
                $0.id == id ? TemperatureReading(id: $0.id, name: $0.name, group: $0.group, celsius: celsius, isWellKnown: $0.isWellKnown) : $0
            }
        }
    }

    func readTemperatures() -> [TemperatureReading] { readTemperatures(wellKnownOnly: false) }

    /// Like `SMCTemperatureMonitor`: the well-known subset, or everything if none is well known.
    func readTemperatures(wellKnownOnly: Bool) -> [TemperatureReading] {
        let delay = locked {
            _readsStarted += 1
            return _readDelay
        }
        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
        let readings = locked {
            _reads.append(wellKnownOnly)
            guard wellKnownOnly else { return _readings }
            let known = _readings.filter(\.isWellKnown)
            return known.isEmpty ? _readings : known
        }
        readGate?.wait()
        return readings
    }
}

/// Pauses a synchronous hardware read after capturing its answer.
final class HardwareReadGate: @unchecked Sendable {
    private let group = DispatchGroup()
    private let lock = NSLock()
    private var started = false
    var waiting: Bool { lock.withLock { started } }

    init() { group.enter() }

    func wait() {
        lock.withLock { started = true }
        _ = group.wait(timeout: .now() + 5)
    }

    func open() { group.leave() }
}

/// Holds whoever waits at it until it is opened, so a test decides when an answer arrives.
final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false

    /// How many are held right now.
    var waiting: Int { lock.withLock { waiters.count } }

    func wait() async {
        await withCheckedContinuation { waiter in
            let held = lock.withLock {
                if !isOpen { waiters.append(waiter) }
                return !isOpen
            }
            if !held { waiter.resume() }
        }
    }

    func open() {
        let held = lock.withLock {
            isOpen = true
            defer { waiters = [] }
            return waiters
        }
        held.forEach { $0.resume() }
    }
}

final class FakeControl: FanControlService, @unchecked Sendable {
    enum Call: Equatable {
        case status, install, uninstall, state, setAuto(Int), setTarget(Int, Int), setAllAuto
    }

    private let lock = NSLock()
    private var _calls: [Call] = []
    private var _disconnectCount = 0
    private var _installed: Bool
    private var _forced: [Int: Int] = [:]
    private var _failsafe = false
    private var _recovering = false
    private var _revert: AutomaticRevert?
    private var _statusOverride: HelperStatus?
    private var _installError: FanControlError?
    private var _targetError: FanControlError?
    private var _targetErrors: [Int: FanControlError] = [:]
    private var _nextTargetError: FanControlError?
    private var _nextStateError: FanControlError?
    private var _autoError: FanControlError?
    private var _statusGate: Gate?
    private var _stateGate: Gate?
    private var _writeGate: Gate?
    private var _outstandingReads = 0
    private var _cutOffReads = 0
    var hottestCelsius: Double? = 70
    var ranges: [Int: (Double, Double)] = [0: (1200, 5779), 1: (1200, 6241)]
    var writeDelayNanoseconds: UInt64 = 1_000_000
    var stateDelayNanoseconds: UInt64 = 0

    init(installed: Bool = true) { _installed = installed }

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    var calls: [Call] { locked { _calls } }
    var disconnectCount: Int { locked { _disconnectCount } }
    var installed: Bool { get { locked { _installed } } set { locked { _installed = newValue } } }
    var forced: [Int: Int] { get { locked { _forced } } set { locked { _forced = newValue } } }
    var failsafe: Bool { get { locked { _failsafe } } set { locked { _failsafe = newValue } } }
    /// Still returning the fans to Auto, as after a crash. It takes no speed until that is over.
    var recovering: Bool { get { locked { _recovering } } set { locked { _recovering = newValue } } }
    var statusOverride: HelperStatus? { get { locked { _statusOverride } } set { locked { _statusOverride = newValue } } }
    var installError: FanControlError? { get { locked { _installError } } set { locked { _installError = newValue } } }
    var targetError: FanControlError? { get { locked { _targetError } } set { locked { _targetError = newValue } } }

    var targetErrors: [Int: FanControlError] { get { locked { _targetErrors } } set { locked { _targetErrors = newValue } } }
    /// Fails the next speed only.
    var nextTargetError: FanControlError? { get { locked { _nextTargetError } } set { locked { _nextTargetError = newValue } } }
    /// Loses the next answer to a state read.
    var nextStateError: FanControlError? { get { locked { _nextStateError } } set { locked { _nextStateError = newValue } } }
    var autoError: FanControlError? { get { locked { _autoError } } set { locked { _autoError = newValue } } }
    var statusGate: Gate? { get { locked { _statusGate } } set { locked { _statusGate = newValue } } }
    /// Holds each state read's answer, already made up, on its way back to the app.
    var stateGate: Gate? { get { locked { _stateGate } } set { locked { _stateGate = newValue } } }
    /// Holds each write before the helper acts on it.
    var writeGate: Gate? { get { locked { _writeGate } } set { locked { _writeGate = newValue } } }
    /// State reads that were still waiting for an answer when the app let the helper go.
    var cutOffReads: Int { locked { _cutOffReads } }

    func clearCalls() { locked { _calls = []; _disconnectCount = 0 } }
    func count(_ call: Call) -> Int { calls.filter { $0 == call }.count }
    var stateCallCount: Int { calls.filter { $0 == .state }.count }
    var targetCalls: [(fan: Int, rpm: Int)] {
        calls.compactMap { if case .setTarget(let f, let r) = $0 { return (f, r) } else { return nil } }
    }

    private func record(_ call: Call) { locked { _calls.append(call) } }

    private var currentState: HelperState {
        locked {
            HelperState(helperVersion: "1.0.0", protocolVersion: 1, forcedTargets: _forced,
                        thermalFailsafeActive: _failsafe, hottestCelsius: hottestCelsius, lastAutomaticRevert: _revert,
                        automaticRecoveryPending: _recovering)
        }
    }

    func status() async -> HelperStatus {
        record(.status)
        let answer = statusOverride ?? (installed ? .ready(currentState) : .notInstalled)
        await statusGate?.wait()
        return answer
    }

    func install() async throws {
        record(.install)
        try? await Task.sleep(nanoseconds: 2_000_000)
        if let error = installError { throw error }
        installed = true
    }

    func uninstall() async throws {
        record(.uninstall)
        forced = [:]
        installed = false
    }

    func state() async throws -> HelperState {
        record(.state)
        locked { _outstandingReads += 1 }
        defer { locked { _outstandingReads -= 1 } }
        if stateDelayNanoseconds > 0 { try? await Task.sleep(nanoseconds: stateDelayNanoseconds) }
        guard installed else { throw FanControlError.helperNotInstalled }
        let answer = currentState
        await stateGate?.wait()
        let error = locked {
            defer { _nextStateError = nil }
            return _nextStateError
        }
        if let error { throw error }
        return answer
    }

    func setAuto(fanIndex: Int) async throws {
        record(.setAuto(fanIndex))
        await writeGate?.wait()
        try? await Task.sleep(nanoseconds: writeDelayNanoseconds)
        if let error = autoError { throw error }
        locked { _forced[fanIndex] = nil }
    }

    func setTarget(fanIndex: Int, rpm: Int, lastSeenRevertID: String?) async throws -> Int {
        record(.setTarget(fanIndex, rpm))
        await writeGate?.wait()
        try? await Task.sleep(nanoseconds: writeDelayNanoseconds)
        let error = locked {
            defer { _nextTargetError = nil }
            return _nextTargetError ?? _targetErrors[fanIndex] ?? _targetError
        }
        if let error { throw error }
        guard installed else { throw FanControlError.helperUnreachable("Not answering.") }
        if recovering { throw FanControlError.recoveryPending }
        let range = ranges[fanIndex] ?? (0, 10_000)
        // Like the real helper: whole speeds inside the rated range only.
        guard let whole = FanSafetyLimits.wholeRPMRange(min: range.0, max: range.1) else { throw FanControlError.rejected("Bad range") }
        let applied = min(max(rpm, whole.lowerBound), whole.upperBound)
        // Like the real helper: nothing from an app that has missed a revert, and only a fan's
        // rated maximum while too hot.
        let isFull = Double(applied) >= range.1.rounded(.down)
        if let revert = locked({ _revert }), revert.refuses(seenID: lastSeenRevertID, atRatedMaximum: isFull) {
            throw FanControlError.revertNotSeen(revert)
        }
        if failsafe && !isFull { throw FanControlError.rejected("Too hot") }
        locked { _forced[fanIndex] = applied }
        return applied
    }

    func setAllAuto() async throws {
        record(.setAllAuto)
        await writeGate?.wait()
        try? await Task.sleep(nanoseconds: writeDelayNanoseconds)
        if let error = autoError { throw error }
        locked { _forced = [:] }
    }

    func disconnectIfIdle() async {
        locked {
            _disconnectCount += 1
            _cutOffReads += _outstandingReads
        }
    }

    /// The helper reverts behind the app's back, or restarts if there is no reason. It is the
    /// same revert as before when the ID is.
    func dropControl(reason: String?, id: String = UUID().uuidString,
                     cause: AutomaticRevert.Cause? = nil, failsafe: Bool = false, duringTargetWrite: Bool? = nil) {
        locked {
            _forced = [:]
            if _revert?.id != id || reason == nil {
                _revert = reason.map {
                    AutomaticRevert(id: id, cause: cause ?? (failsafe ? .thermal : .hardware),
                                    reason: $0, duringTargetWrite: duringTargetWrite)
                }
            }
            _failsafe = failsafe
        }
    }
}

@MainActor
final class FakeLoginItem: LoginItemControlling {
    var state: LoginItemState = .disabled
    var setCalls: [Bool] = []
    func currentState() -> LoginItemState { state }
    func setEnabled(_ enabled: Bool) throws {
        setCalls.append(enabled)
        if case .unavailable = state { return }
        state = enabled ? .enabled : .disabled
    }
    func openSystemSettings() {}
}

/// Thread-safe list of intervals the poll loop asked to sleep for.
final class SleepRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _intervals: [TimeInterval] = []
    var intervals: [TimeInterval] { lock.lock(); defer { lock.unlock() }; return _intervals }
    func record(_ t: TimeInterval) { lock.lock(); _intervals.append(t); lock.unlock() }
}

/// Counts the activities the model holds to keep macOS from throttling it.
@MainActor
final class ActivityRecorder {
    private(set) var begun = 0
    private(set) var ended = 0
    private(set) var mostAtOnce = 0
    var held: Int { begun - ended }

    func begin() -> @MainActor () -> Void {
        begun += 1
        mostAtOnce = max(mostAtOnce, held)
        return { self.ended += 1 }
    }
}

// MARK: - Helpers

extension ModelConfiguration {
    /// Keeps each throttled speed waiting its turn until the gate opens.
    mutating func holdThrottledSpeeds(at gate: Gate) {
        sliderThrottle = 30
        sleeper = { seconds in
            // The poll loop sleeps for less and messages stay for longer.
            if (10...30).contains(seconds) { await gate.wait() } else { try? await Task.sleep(for: .seconds(seconds)) }
        }
    }
}

@MainActor
struct Harness {
    let fans = FakeFans()
    let temperatures = FakeTemperatures()
    let control: FakeControl
    let store: InMemoryPreferenceStore
    let loginItem = FakeLoginItem()
    let activity = ActivityRecorder()
    let model: AppModel

    init(installed: Bool = true, store: InMemoryPreferenceStore = InMemoryPreferenceStore(),
         configure: (inout ModelConfiguration) -> Void = { _ in }) {
        control = FakeControl(installed: installed)
        self.store = store
        var config = ModelConfiguration()
        config.foregroundInterval = 60
        config.backgroundInterval = 60
        config.sliderThrottle = 0.05
        config.messageDuration = 60
        let recorder = activity
        config.beginActivity = { recorder.begin() }
        configure(&config)
        model = AppModel(
            services: AppServices(fans: fans, temperatures: temperatures, control: control),
            store: store, loginItem: loginItem, configuration: config
        )
    }

    /// Starts the model without leaving the background loop running.
    func start() async {
        await model.start()
        model.stopPolling()
        await settle()
    }

    /// Waits until the model has nothing left to do, however long that takes to come. A model
    /// that never gets there, such as one sending the same write over and over, fails the test.
    func settle(file: StaticString = #filePath, line: UInt = #line) async {
        await waitUntil(timeout: 5) { model.isIdle }
        XCTAssertTrue(model.isIdle, "the model never stopped working", file: file, line: line)
    }

    /// Ordinary polls, each followed by whatever it set off.
    func poll(_ times: Int = 1) async {
        for _ in 0..<times {
            await model.refresh()
            await settle()
        }
    }
}

func seed(_ store: InMemoryPreferenceStore, settings: AppSettings? = nil, intent: [Int: FanMode]? = nil) {
    let coder = PreferencesCoder(store: store)
    if let settings { coder.save(settings) }
    if let intent { coder.save(intent) }
}

/// A moment on the model's clock, in seconds from a fixed start.
func testInstant(_ seconds: TimeInterval) -> ContinuousClock.Instant { testStart + .seconds(seconds) }
private let testStart = ContinuousClock.now
