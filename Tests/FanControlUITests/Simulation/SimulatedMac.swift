import Foundation
import FanControlCore
@testable import FanControlUI
@testable import FanHelperCore

/// What is wrong with the Mac right now.
struct Faults {
    var refusesAuto = false
    /// Single steps of a hand-back fail: this often, the next time for these fans, or the next time
    /// the unlock is cleared.
    var flakyHandBacks = 0.0
    var nextAutoFails: Set<Int> = []
    var nextUnlockClearFails = false
    /// Whole requests get lost on the way back to the app.
    var lostReplies = 0.0
    var slowReplies = 0.0
    /// Work for the thread pool starts late, so that things that overlap end in any order.
    var busyThreads = 0.0
    var failsHolds = 0.0
    var fanReadsFail = false
    var fanReadsAreEmpty = false
    /// The helper can't read a rated range.
    var rangesFail = false
    /// Fans whose rated range comes out unusable when the app reads it.
    var appRangesMissing: Set<Int> = []
    /// The app reads no temperature, while the helper still does.
    var appTemperaturesFail = false
    /// The chance of something happening while the helper is still putting a fan into manual mode.
    var eventsDuringHolds = 0.0
}

/// Fans and sensors. Both the helper and the app read them.
final class SimulatedHardware: FanHardware, FanMonitoring, TemperatureMonitoring, @unchecked Sendable {
    struct Fan {
        var range: (min: Double, max: Double)
        var target: Int?
        /// Firmware may report a target 1 rpm off.
        var readbackOffset = 0
        var currentRPM: Int { target ?? 1500 }
    }

    let time: VirtualTime
    var random: SeededGenerator
    var faults = Faults()
    var fans = [Fan(range: (1200, 5779)), Fan(range: (1199.4, 6241.75))]
    /// The simulated Mac needs Ftst to enter manual mode, like M3–M5 firmware.
    private(set) var isUnlocked = false
    var celsius: [String: Double] = ["Tp01": 60, "Tg01": 55, "Tx9Z": 50]
    var missingSensors: Set<String> = []
    /// Something went wrong that the helper can only answer by taking its fans back.
    var hasMisbehaved = false
    var lastRefusedAuto = -Double.infinity
    var duringHold: () -> Void = {}
    private(set) var appTimeSpentInHolds: TimeInterval = 0

    init(time: VirtualTime, random: SeededGenerator) {
        self.time = time
        self.random = random
    }

    var hottest: (key: String, celsius: Double)? {
        celsius.filter { !missingSensors.contains($0.key) }.max { ($0.value, $0.key) < ($1.value, $1.key) }.map { ($0.key, $0.value) }
    }

    func top(_ index: Int) -> Int { Int(fans[index].range.max.rounded(.down)) }
    var manual: [Int: Int] {
        Dictionary(uniqueKeysWithValues: fans.enumerated().compactMap { fan in fan.element.target.map { (fan.offset, $0) } })
    }
    var slowFans: [Int: Int] { manual.filter { $0.value < top($0.key) } }

    /// macOS takes a fan back by itself.
    func reclaim(_ index: Int) {
        guard fans[index].target != nil else { return }
        fans[index].target = nil
        hasMisbehaved = true
    }

    private func fail(_ text: String) -> FanControlError {
        hasMisbehaved = true
        return .hardwareUnavailable(text)
    }

    private func chance(_ probability: Double) -> Bool { probability > 0 && Double.random(in: 0..<1, using: &random) < probability }

    // MARK: The helper's side

    func count() throws -> Int { fans.count }

    func ratedRange(_ index: Int) throws -> (min: Double, max: Double) {
        if faults.rangesFail { throw fail("The range is unreadable.") }
        return fans[index].range
    }

    func manualTarget(_ index: Int) throws -> Int? { fans[index].target.map { $0 + fans[index].readbackOffset } }

    func hold(_ index: Int, rpm: Int, checkSafety: (Int) throws -> Void) throws {
        try checkSafety(Int(fans[index].range.max))
        if chance(faults.failsHolds) { throw fail("The fan did not enter manual mode.") }
        if fans[index].target == nil { isUnlocked = true }
        if chance(faults.eventsDuringHolds) {
            let duration = Double.random(in: 0.1...3, using: &random)
            if !time.appIsStopped { appTimeSpentInHolds += duration }
            time.spend(duration)
            duringHold()
        }
        try checkSafety(Int(fans[index].range.max))
        fans[index].target = rpm
        let reported = Double(rpm + Int.random(in: -1...1, using: &random))
        let range = fans[index].range
        fans[index].readbackOffset = Int(min(max(reported, range.min.rounded(.up)), range.max.rounded(.down))) - rpm
    }

    func setAuto(_ index: Int) throws -> Bool {
        if faults.refusesAuto || chance(faults.flakyHandBacks) || faults.nextAutoFails.remove(index) != nil {
            lastRefusedAuto = time.awake
            throw fail("The SMC would not return to Auto.")
        }
        defer { fans[index].target = nil }
        return fans[index].target != nil
    }

    func clearUnlock() throws -> Bool {
        if faults.nextUnlockClearFails || chance(faults.flakyHandBacks) {
            faults.nextUnlockClearFails = false
            lastRefusedAuto = time.awake
            throw fail("The SMC would not clear the unlock.")
        }
        defer { isUnlocked = false }
        return isUnlocked
    }

    func temperatureScan(including needed: Set<String>, countingMisses: Bool)
        -> (hottest: (key: String, celsius: Double)?, readings: [String: Double]) {
        (hottest, celsius.filter { !missingSensors.contains($0.key) })
    }

    // MARK: The app's side

    func readFans() throws -> [FanReading] {
        if faults.fanReadsFail { throw FanControlError.hardwareUnavailable("Fan read failed.") }
        if faults.fanReadsAreEmpty { return [] }
        return fans.enumerated().map { index, fan in
            let range = faults.appRangesMissing.contains(index) ? (min: 0, max: 0) : fan.range
            return FanReading(index: index, name: "Fan \(index + 1)", currentRPM: Double(fan.currentRPM), minRPM: range.min,
                              maxRPM: range.max, targetRPM: nil, isForced: fan.target != nil)
        }
    }

    func readTemperatures() -> [TemperatureReading] { readTemperatures(wellKnownOnly: false) }

    func readTemperatures(wellKnownOnly: Bool) -> [TemperatureReading] {
        if faults.appTemperaturesFail { return [] }
        let groups: [(String, SensorGroup, Bool)] = [("Tp01", .cpu, true), ("Tg01", .gpu, true), ("Tx9Z", .other, false)]
        let all = groups.filter { !missingSensors.contains($0.0) }.map { id, group, known in
            TemperatureReading(id: id, name: id, group: group, celsius: celsius[id]!, isWellKnown: known)
        }
        let known = all.filter(\.isWellKnown)
        return wellKnownOnly && !known.isEmpty ? known : all
    }
}

/// One run of the root helper: the real controller on one serial queue, for one client at a time,
/// with the timer and the reasons to exit of the daemon around it.
final class SimulatedHelper {
    struct Revert {
        var id: String
        var cause: AutomaticRevert.Cause
        var moment: Int
    }

    let controller: FanController
    let hardware: SimulatedHardware
    let time: VirtualTime
    let startedAt: TimeInterval
    /// The same moment on the clock that runs on during sleep.
    let launchedAt: TimeInterval
    private(set) var isRunning = true
    private(set) var client: SimulatedLink?
    private(set) var reverts: [Revert] = []
    /// The last request that counts as the client checking in.
    private(set) var lastCall: TimeInterval
    /// When the last client was let go of, while there is none.
    private(set) var clientLeftAt: TimeInterval
    private var work: [() -> Void] = []
    private var isWorking = false
    private var tickInterval: Int?
    private var tickTimer = 0
    var violation: (String) -> Void

    init(hardware: SimulatedHardware, time: VirtualTime, violation: @escaping (String) -> Void) {
        self.hardware = hardware
        self.time = time
        self.violation = violation
        startedAt = time.awake
        lastCall = time.awake
        clientLeftAt = time.awake
        controller = FanController(hardware: hardware, clock: { time.now }, awakeClock: { time.awake })
        launchedAt = time.now
        perform { $0.start() }
    }

    /// The helper is gone, whatever it was holding.
    func stop() {
        isRunning = false
        work = []
        time.cancel(tickTimer)
        client?.close()
    }

    private func enqueue(_ job: @escaping () -> Void) {
        guard isRunning else { return }
        work.append(job)
        next()
    }

    private func next() {
        guard isRunning, !isWorking, !work.isEmpty else { return }
        let job = work.removeFirst()
        isWorking = true
        job()
        updateTimer()
        time.after(Double.random(in: 0...0.05, using: &hardware.random)) { [self] in
            isWorking = false
            next()
        }
    }

    /// Runs one thing the controller does and checks what came of it.
    private func perform(_ action: @escaping (FanController) -> Void) {
        enqueue { [self] in act(action) }
    }

    private func act(checksIn: Bool = false, attempting attempt: (fan: Int, rpm: Int)? = nil, _ action: (FanController) -> Void) {
        let before = controller.lastRevert?.id
        var slow = !hardware.slowFans.isEmpty
        if let attempt { slow = slow || attempt.rpm < hardware.top(attempt.fan) }
        let quiet = time.awake - lastCall
        // However long it takes, the client was there when it asked.
        if checksIn { lastCall = time.awake }
        action(controller)
        // The helper may still think it holds a fan macOS has just reclaimed, and can't tell whether
        // a speed is full while the range is unreadable.
        slow = slow || hardware.hasMisbehaved
        if let revert = controller.lastRevert, revert.id != before {
            reverts.append(Revert(id: revert.id, cause: revert.cause, moment: time.newID()))
            switch revert.cause {
            case .thermal where !slow: violation("full speed was reverted for heat")
            case .clientWentQuiet where quiet < FanSafetyLimits.watchdogTimeout: violation("gave up on a client after \(quiet) s")
            case .hardware where !hardware.hasMisbehaved: violation("reverted for hardware that did nothing wrong")
            default: break
            }
            hardware.hasMisbehaved = false
        }
        for (fan, rpm) in hardware.manual {
            let range = hardware.fans[fan].range
            if Double(rpm) < range.min || Double(rpm) > range.max { violation("fan \(fan) at \(rpm), outside its range") }
        }
    }

    private func updateTimer() {
        guard isRunning else { return }
        guard let interval = controller.nextTickDelay(clientConnected: client != nil) else {
            if !hardware.manual.isEmpty { violation("exited while fans were held: \(hardware.manual)") }
            if hardware.isUnlocked { violation("exited with the Ftst unlock still set") }
            if time.now - launchedAt < SimulatedMac.startInterval { violation("left before launchd would start the next one at once") }
            return stop()
        }
        guard interval != tickInterval else { return }
        restartTimer(interval)
    }

    private func restartTimer(_ interval: Int) {
        tickInterval = interval
        scheduleTick(due: time.awake + Double(interval), interval)
    }

    /// Repeats by itself, like the daemon's, until the tick or anything else changes the interval or
    /// ends the helper. Each may come late, which doesn't put off the next one. Those missed
    /// meanwhile are skipped.
    private func scheduleTick(due: TimeInterval, _ interval: Int) {
        time.cancel(tickTimer)
        let leeway = Double.random(in: 0...(interval == 2 ? 0.1 : 5), using: &hardware.random)
        tickTimer = time.after(due - time.awake + leeway) { [self] in
            let passed = ((time.awake - due) / Double(interval)).rounded(.down) + 1
            scheduleTick(due: due + passed * Double(interval), interval)
            perform { $0.tick() }
        }
    }

    // MARK: Clients

    func connect(_ link: SimulatedLink) {
        enqueue { [self] in
            guard !link.isClosed else { return }
            guard client == nil else { return link.close() }
            client = link
        }
    }

    func disconnect(_ link: SimulatedLink) {
        enqueue { [self] in
            guard client === link else { return }
            act { $0.disconnected() }
            client = nil
            clientLeftAt = time.awake
            tickInterval = nil
        }
    }

    func request(_ link: SimulatedLink, checksIn: Bool = true, attempting attempt: (fan: Int, rpm: Int)? = nil,
                 _ action: @escaping (FanController) -> Void) {
        enqueue { [self] in
            guard client === link, !link.isClosed else { return }
            act(checksIn: checksIn, attempting: attempt, action)
        }
    }
}

/// One XPC connection.
final class SimulatedLink {
    private(set) var isClosed = false
    /// Nil until launchd has started it.
    private var helper: SimulatedHelper?
    /// Sent before there was a helper to take it.
    private var held: [(SimulatedHelper) -> Void] = []
    private var waiting: [Int: () -> Void] = [:]

    func reach(_ helper: SimulatedHelper) {
        self.helper = helper
        helper.connect(self)
        for message in held { message(helper) }
        held = []
    }

    func send(_ message: @escaping (SimulatedHelper) -> Void) {
        if let helper { message(helper) } else { held.append(message) }
    }

    func wait(_ id: Int, onLoss: @escaping () -> Void) { waiting[id] = onLoss }
    func stopWaiting(_ id: Int) { waiting[id] = nil }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        let lost = waiting.sorted { $0.key < $1.key }.map(\.value)
        waiting = [:]
        lost.forEach { $0() }
        helper?.disconnect(self)
    }
}

/// The app's end: `HelperSession`'s timeouts, connection handling and errors.
final class SimulatedControl: FanControlService, @unchecked Sendable {
    private let mac: SimulatedMac
    private var link: SimulatedLink?
    private var outstanding = 0
    private var disconnectOwed = false
    private var lastArrival: TimeInterval = 0
    /// The app this belonged to has been killed.
    private(set) var isDead = false
    /// What the helper has told the app about taking the fans back.
    var lastToldRevert: String? { latestTelling?.id ?? firstFoundRevert }
    private var latestTelling: AutomaticRevert?
    private(set) var wasToldOfHandBack = false
    private(set) var wasToldOfNonThermalRevert = false
    private(set) var lastAnswerIsLatched: Bool?
    private var tellings: [Telling] = []
    private struct Telling {
        var earliestRequest: (moment: Int, time: TimeInterval)
        var latestRequest: Int
        var heard: (moment: Int, time: TimeInterval)
        var cause: AutomaticRevert.Cause
    }
    /// What the user chose after this, no revert the app has been told of can have ended.
    var lastAskedAboutARevert: Int { tellings.map(\.latestRequest).max() ?? 0 }
    /// The revert the app found when it first heard from the helper, which was about an earlier launch.
    private(set) var firstFoundRevert: String?
    private var hasHeldASpeed = false
    /// When the user last chose something for each fan. These times count only while the app can run.
    private(set) var choices: [Int: (moment: Int, time: TimeInterval)] = [:]
    /// When the helper last turned a speed down for good, for each fan. That it hasn't got the fans
    /// back yet is no such reason.
    private(set) var lastRefusal: [Int: Int] = [:]
    /// The choices it did that for, and when, until there is reason to think the answer is different now.
    private var settledRefusals: [Int: (choice: Int, time: TimeInterval)] = [:]
    private var retryReasons = 0
    private var lastHeld: Set<Int> = []
    private var recentSpeeds: [TimeInterval] = []
    /// The last speed for each fan that reached the helper, and when the user had chosen it.
    private var received: [Int: Received] = [:]
    private struct Received {
        var rpm: Int
        var chosen: Int
        var arrived: Int
    }

    init(mac: SimulatedMac) { self.mac = mac }

    // The simulator advances time inside a blocking hold without giving app jobs a turn.
    private var appTime: TimeInterval { mac.time.appRunning - mac.hardware.appTimeSpentInHolds }

    func noteChoice(_ fan: Int) { choices[fan] = (mac.time.newID(), appTime) }

    /// The helper was replaced, lost contact or lost a hold, or the Mac has slept.
    func expectAnotherTry() {
        settledRefusals = [:]
        retryReasons += 1
    }

    private func checkRefusal(_ fan: Int, _ rpm: Int, chosen: Int) {
        guard let refusal = settledRefusals[fan], refusal.choice == chosen, appTime - refusal.time > 5 else { return }
        mac.violation("sent \(rpm) to fan \(fan) again by itself after it was turned down")
    }

    func die() {
        isDead = true
        link?.close()
        link = nil
    }

    private func request<T>(timeout: TimeInterval = 4, checksIn: Bool = true, attempting attempt: (fan: Int, rpm: Int)? = nil,
                            _ action: @escaping (FanController, SimulatedLink, SimulatedHelper) -> Result<T, FanControlError>) async throws -> T {
        guard !isDead else { throw FanControlError.helperUnreachable("The app is gone.") }
        outstanding += 1
        disconnectOwed = false
        defer {
            outstanding -= 1
            if disconnectOwed, outstanding == 0 { closeIdleLink() }
        }
        let time = mac.time
        let link = link.flatMap { $0.isClosed ? nil : $0 } ?? mac.connect()
        self.link = link
        let id = time.newID(), asked = appTime
        do {
            let value: T = try await withCheckedThrowingContinuation { continuation in
                var isAnswered = false
                func answer(_ result: Result<T, FanControlError>) {
                    guard !isAnswered else { return }
                    isAnswered = true
                    time.cancel(id)
                    link.stopWaiting(id)
                    continuation.resume(with: result.mapError { $0 as Error })
                }
                time.after(timeout, isApp: true, id: id) { answer(.failure(.helperUnreachable("The request timed out."))) }
                link.wait(id) { answer(.failure(.helperUnreachable("The connection was lost."))) }
                lastArrival = max(lastArrival, time.awake + mac.latency())
                time.after(lastArrival - time.awake) { [mac] in
                    link.send { helper in
                        helper.request(link, checksIn: checksIn, attempting: attempt) { controller in
                            let result = action(controller, link, helper)
                            guard !mac.losesReply() else { return }
                            time.after(mac.latency(), isApp: true) {
                                guard !link.isClosed else { return }
                                answer(result)
                            }
                        }
                    }
                }
            }
            // The reply can be waiting for an app thread after reaching the connection.
            if let state = value as? HelperState { told(state, asked: (id, asked)) }
            return value
        } catch {
            if case FanControlError.revertNotSeen(let revert) = error { heard(of: revert, asked: (id, asked)) }
            if case FanControlError.helperUnreachable = error {
                expectAnotherTry()
                link.close()
                if self.link === link { self.link = nil }
            }
            throw error
        }
    }

    private func told(_ state: HelperState, asked: (moment: Int, time: TimeInterval)) {
        defer { lastAnswerIsLatched = state.thermalFailsafeActive }
        // A fan that is no longer held is a loss, after which the app tries everything again.
        if !lastHeld.isSubset(of: state.forcedTargets.keys) { expectAnotherTry() }
        lastHeld = Set(state.forcedTargets.keys)
        mac.trace("told: held \(state.forcedTargets.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }), latched \(state.thermalFailsafeActive), last revert \(state.lastAutomaticRevert.map { "\($0.cause) \($0.id.prefix(4))" } ?? "none")")
        if state.thermalFailsafeActive { wasToldOfHandBack = true }
        if lastAnswerIsLatched == nil, !hasHeldASpeed, latestTelling == nil {
            firstFoundRevert = state.lastAutomaticRevert?.id
        }
        if let revert = state.lastAutomaticRevert { heard(of: revert, asked: asked) }
    }

    private func heard(of revert: AutomaticRevert, asked: (moment: Int, time: TimeInterval)) {
        guard revert.id != firstFoundRevert else { return }
        if let latestTelling, revert.uptime <= latestTelling.uptime {
            // Two replies close together can resume their callers in either order. Check the
            // cutoffs they agree on here. The gated app tests decide the exact first reply.
            if revert.id == latestTelling.id, let index = tellings.indices.last,
               appTime - tellings[index].heard.time <= 2 * SimulatedMac.longestThreadDelay {
                if asked.moment < tellings[index].earliestRequest.moment { tellings[index].earliestRequest = asked }
                tellings[index].latestRequest = max(tellings[index].latestRequest, asked.moment)
            }
            return
        }
        wasToldOfHandBack = true
        if revert.cause != .thermal { wasToldOfNonThermalRevert = true }
        latestTelling = revert
        tellings.append(Telling(earliestRequest: asked, latestRequest: asked.moment,
                                heard: (mac.time.newID(), appTime), cause: revert.cause))
    }

    /// A revert ends what the user chose before the app sent the request whose answer told of it.
    private func checkChosenSince(_ fan: Int, _ rpm: Int, chosen: (moment: Int, time: TimeInterval), sent: Int) {
        let isFull = rpm == mac.hardware.top(fan)
        for telling in tellings where !(isFull && telling.cause == .thermal) {
            // A status request can pass through three async calls before it leaves the app.
            guard telling.heard.moment < sent,
                  telling.earliestRequest.time - chosen.time > 3 * SimulatedMac.longestThreadDelay else { continue }
            mac.violation("held \(rpm) on fan \(fan), chosen before the app asked about the \(telling.cause) revert")
        }
    }

    /// A speed the helper was sent before it took the fans back for anything but heat is over, until
    /// the user chooses it again.
    private func checkNotOver(_ fan: Int, _ rpm: Int, chosen: Int, earlier: Received?, by helper: SimulatedHelper) {
        let found = helper.reverts.lastIndex { $0.id == firstFoundRevert } ?? -1
        guard let revert = helper.reverts.dropFirst(found + 1).last(where: { $0.cause != .thermal }),
              let earlier, earlier.rpm == rpm, earlier.chosen == chosen, earlier.arrived < revert.moment else { return }
        mac.violation("held \(rpm) on fan \(fan) again, which nobody chose since the \(revert.cause) revert")
    }

    private func reply(_ body: () throws -> Void) -> Result<Void, FanControlError> {
        do { return .success(try body()) } catch { return .failure(.rejected(error.localizedDescription)) }
    }

    func status() async -> HelperStatus {
        do { return .ready(try await state()) } catch { return .unreachable(reason: error.localizedDescription) }
    }

    func install() async throws { expectAnotherTry() }
    func uninstall() async throws {}

    func state() async throws -> HelperState { try await request { controller, _, _ in .success(controller.state()) } }

    func setAuto(fanIndex: Int) async throws {
        try await request { controller, _, _ in self.reply { try controller.setAuto(fanIndex) } }
    }

    func setAllAuto() async throws {
        try await request(checksIn: false) { controller, _, _ in self.reply { try controller.setAllAuto() } }
    }

    func setTarget(fanIndex: Int, rpm: Int, lastSeenRevertID: String?) async throws -> Int {
        // On a busy Mac the app may have let go of this before the user's latest choice.
        let choice = choices[fanIndex] ?? (0, -.infinity)
        let sent = mac.time.newID()
        let isSettled = appTime - choice.time > SimulatedMac.longestThreadDelay
        recentSpeeds = recentSpeeds.filter { mac.time.awake - $0 < 10 } + [mac.time.awake]
        if recentSpeeds.count > 100 { mac.violation("\(recentSpeeds.count) speeds sent within 10 s") }
        if isSettled { checkRefusal(fanIndex, rpm, chosen: choice.moment) }
        let reasonsBefore = retryReasons
        do {
            return try await send(fanIndex, rpm, lastSeenRevertID: lastSeenRevertID, choice: choice, sent: sent, isSettled: isSettled)
        } catch FanControlError.rejected(let reason) {
            // A queued write can follow the first refusal. Further refusals for the same
            // choice must not give periodic retries a fresh grace period. One that arrives only after
            // a reason to try again, such as a sleep, is about the try before it.
            if isSettled, retryReasons == reasonsBefore, choices[fanIndex]?.moment ?? 0 == choice.moment,
               settledRefusals[fanIndex]?.choice != choice.moment {
                settledRefusals[fanIndex] = (choice.moment, appTime)
            }
            throw FanControlError.rejected(reason)
        }
    }

    private func send(_ fanIndex: Int, _ rpm: Int, lastSeenRevertID: String?, choice: (moment: Int, time: TimeInterval),
                      sent: Int, isSettled: Bool) async throws -> Int {
        try await request(timeout: 12, attempting: (fanIndex, rpm)) { [mac] controller, link, helper in
            let earlier = self.received[fanIndex]
            self.received[fanIndex] = isSettled ? Received(rpm: rpm, chosen: choice.moment, arrived: mac.time.newID()) : nil
            let hottest = mac.hardware.hottest?.celsius
            mac.trace("asked for \(rpm) on fan \(fanIndex), seen \(lastSeenRevertID?.prefix(4) ?? "none")")
            do {
                let applied = try controller.setTarget(fanIndex, rpm: rpm, lastSeenRevertID: lastSeenRevertID) { link.isClosed }
                mac.count("accepted speed")
                mac.checkAccepted(fanIndex, applied, at: hottest, from: self, by: helper)
                self.checkChosenSince(fanIndex, applied, chosen: choice, sent: sent)
                self.checkNotOver(fanIndex, rpm, chosen: choice.moment, earlier: earlier, by: helper)
                self.hasHeldASpeed = true
                if applied < mac.hardware.top(fanIndex) { (self.wasToldOfHandBack, self.wasToldOfNonThermalRevert) = (false, false) }
                return .success(applied)
            } catch {
                let reply = TargetReply(error)
                switch reply {
                case .revertNotSeen:
                    mac.count("revert not seen")
                case .recoveryPending:
                    mac.count("recovery pending")
                case .rejected:
                    mac.count("refusal")
                    self.lastRefusal[fanIndex] = mac.time.newID()
                case .requestEnded, .applied:
                    break
                }
                return reply.result
            }
        }
    }

    func disconnectIfIdle() async {
        if outstanding == 0 { closeIdleLink() } else { disconnectOwed = true }
    }

    private func closeIdleLink() {
        disconnectOwed = false
        link?.close()
        link = nil
    }
}

/// Saves what the app saves until the app is killed.
final class SimulatedStore: PreferenceStore {
    let base: PreferenceStore
    var isDead = false
    /// How often anything was saved.
    nonisolated(unsafe) private(set) static var changes = 0
    init(_ base: PreferenceStore) { self.base = base }
    func data(forKey key: String) -> Data? { base.data(forKey: key) }
    func set(_ data: Data?, forKey key: String) {
        guard !isDead else { return }
        Self.changes += 1
        base.set(data, forKey: key)
    }
}

/// The hardware, the helper and the launchd that starts it, and whatever goes wrong between them.
final class SimulatedMac: @unchecked Sendable {
    let time = VirtualTime()
    let hardware: SimulatedHardware
    private(set) var helper: SimulatedHelper?
    private(set) var violations: [String] = []
    private(set) var counts: [String: Int] = [:]
    private var hotSince: TimeInterval?
    /// launchd lets this much time pass between two starts of a program.
    static let startInterval: TimeInterval = 10
    private var lastStart = -Double.infinity
    /// Connections to a helper that launchd is still holding back.
    private var heldLinks: [SimulatedLink] = []

    init(seed: UInt64) {
        hardware = SimulatedHardware(time: time, random: SeededGenerator(seed: seed))
        hardware.duringHold = { [unowned self] in
            switch Int.random(in: 0..<4, using: &hardware.random) {
            case 0: hardware.celsius["Tp01"] = 104
            case 1: helper?.client?.close()
            default: break
            }
        }
    }

    func violation(_ text: String) { violations.append(text) }
    /// Follows the messages between the app and the helper, when wanted.
    var trace: (String) -> Void = { _ in }
    func count(_ name: String) { counts[name, default: 0] += 1 }

    private func chance(_ probability: Double) -> Bool {
        probability > 0 && Double.random(in: 0..<1, using: &hardware.random) < probability
    }

    func latency() -> TimeInterval {
        if chance(hardware.faults.slowReplies) { return Double.random(in: 0.1...6, using: &hardware.random) }
        return Bool.random(using: &hardware.random) ? 0 : Double.random(in: 0...0.03, using: &hardware.random)
    }

    func losesReply() -> Bool { chance(hardware.faults.lostReplies) }

    static let longestThreadDelay = 0.5

    /// Takes a job for the thread pool and starts it later.
    func delay(_ job: UnownedJob) -> Bool {
        guard chance(hardware.faults.busyThreads) else { return false }
        time.after(Double.random(in: 0...Self.longestThreadDelay, using: &hardware.random), isApp: true) { MainActor.shared.enqueue(job) }
        return true
    }

    /// Like a Mach service, this doesn't fail while launchd holds the helper back: what is sent
    /// waits for the start, or until the app gives up on it.
    func connect() -> SimulatedLink {
        let link = SimulatedLink()
        startHelper()
        if let helper, helper.isRunning {
            link.reach(helper)
        } else {
            heldLinks.append(link)
            startHelperOnceAllowed()
        }
        return link
    }

    private func startHelper() {
        guard helper?.isRunning != true, time.now - lastStart >= Self.startInterval else { return }
        lastStart = time.now
        let helper = SimulatedHelper(hardware: hardware, time: time) { [unowned self] in violation($0) }
        self.helper = helper
        let links = heldLinks
        heldLinks = []
        for link in links where !link.isClosed {
            count("wait for launchd")
            link.reach(helper)
        }
    }

    private func startHelperOnceAllowed() {
        // A little over, so that rounding can't make it come too early.
        time.after(lastStart + Self.startInterval - time.now + 0.01, duringSleep: true) { [unowned self] in startHelper() }
    }

    /// launchd starts it again by itself, which it doesn't do for a helper that has exited.
    func crashHelper() {
        guard let helper, helper.isRunning else { return }
        helper.stop()
        startHelperOnceAllowed()
    }

    // MARK: Safety

    func checkAccepted(_ fan: Int, _ rpm: Int, at celsius: Double?, from app: SimulatedControl, by helper: SimulatedHelper) {
        let isFull = rpm == hardware.top(fan)
        let known = helper.reverts.lastIndex { $0.id == app.lastToldRevert } ?? -1
        for missed in helper.reverts.dropFirst(known + 1) where !(isFull && missed.cause == .thermal) {
            violation("took \(rpm) for fan \(fan) from an app that hadn't heard of a \(missed.cause) revert")
        }
        if !isFull, (celsius ?? .infinity) >= FanSafetyLimits.thermalFailsafeCelsius {
            violation("took \(rpm) for fan \(fan) at \(celsius ?? .infinity) °C")
        }
    }

    /// Two ticks may pass before a check is due, and the one that makes it may have to wait its turn.
    private static let reaction = 2 * 2.1 + 3.2

    func checkSafety() {
        let isHot = (hardware.hottest?.celsius ?? .infinity) >= FanSafetyLimits.thermalFailsafeCelsius
        hotSince = isHot ? hotSince ?? time.awake : nil
        guard let helper, helper.isRunning else { return }
        let able = max(helper.startedAt, hardware.lastRefusedAuto) + Self.reaction
        guard !hardware.faults.refusesAuto, time.awake > able, !hardware.manual.isEmpty else { return }
        if let hotSince, time.awake - hotSince > Self.reaction, !hardware.slowFans.isEmpty {
            violation("fans held at \(hardware.slowFans) after \(time.awake - hotSince) s of heat")
        }
        if helper.client == nil, time.awake - helper.clientLeftAt > Self.reaction {
            violation("fans held at \(hardware.manual) for nobody")
        }
        if time.awake - helper.lastCall > FanSafetyLimits.watchdogTimeout + Self.reaction {
            violation("fans held at \(hardware.manual) for a client that went quiet")
        }
    }
}
