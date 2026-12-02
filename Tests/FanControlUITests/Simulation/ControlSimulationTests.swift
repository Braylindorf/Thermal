import XCTest
import FanControlCore
@testable import FanControlUI
@testable import FanHelperCore

/// Drives the real app model against the real helper logic with random use, heat, faults, crashes
/// and sleep. Safety is checked after everything that happens. Once things have been quiet for a
/// while, the cards, the helper, the hardware and the saved speeds have to agree.
///
/// `THERMAL_SIMULATION_RUNS=5000` runs that many, `THERMAL_SIMULATION_SEED=42` starts there, and
/// `THERMAL_SIMULATION_LOG=1` prints what happened in each.
@MainActor
final class ControlSimulationTests: XCTestCase {
    func testRandomUseStaysSafeAndEndsInAgreement() {
        // XCTest's own wait for an async test takes longer over each job than the job itself.
        var isDone = false
        Task {
            await simulate()
            isDone = true
            CFRunLoopStop(CFRunLoopGetMain())
        }
        while !isDone { CFRunLoopRun() }
    }

    private func simulate() async {
        let environment = ProcessInfo.processInfo.environment
        let first = environment["THERMAL_SIMULATION_SEED"].flatMap(UInt64.init) ?? 1
        let usual: UInt64 = 60
        let runs = environment["THERMAL_SIMULATION_RUNS"].flatMap(UInt64.init) ?? (environment["THERMAL_SIMULATION_SEED"] == nil ? usual : 1)
        var completed = 0
        var failures = 0
        var covered: [String: Int] = [:]
        for seed in first..<(first + runs) {
            let run = ControlSimulation(seed: seed, printsLog: environment["THERMAL_SIMULATION_LOG"] != nil)
            let ran = await MainThreadJobs.run(delaying: { run.mac.delay($0) }) { await run.run() }
            guard ran else { return XCTFail("This Swift runtime has no hooks to run its jobs in order") }
            completed += 1
            for (name, count) in run.covered { covered[name, default: 0] += count }
            guard let failure = run.failure else { continue }
            failures += 1
            XCTFail("Seed \(seed): \(failure)\n" + run.log.suffix(30).joined(separator: "\n"))
            if failures == 5 { break }
        }
        print("Simulated \(completed) runs from seed \(first): \(failures) failed.", covered.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))
        // Runs that never get into trouble prove nothing.
        guard completed >= usual else { return }
        for needed in ["accepted speed", "thermal revert", "quiet revert", "hardware revert", "revert not seen", "restore", "helper crash", "sleep", "relaunch", "curve without inputs",
                       "wait for launchd", "no range for the app", "refusal", "recovery pending", "temperature shown", "no temperature shown", "fan speed shown",
                       "preset lit", "preset applying", "preset picked again", "chip lit"] {
            XCTAssertGreaterThan(covered[needed] ?? 0, 0, "\(needed) never happened")
        }
    }

    /// Otherwise a failing seed couldn't be looked into.
    func testARunCanBeRepeated() async {
        var logs: [[String]] = []
        for _ in 0..<2 {
            let run = ControlSimulation(seed: 7)
            _ = await MainThreadJobs.run(delaying: { run.mac.delay($0) }) { await run.run() }
            logs.append(run.log)
        }
        XCTAssertGreaterThan(logs[0].count, 20)
        XCTAssertEqual(logs[0], logs[1])
    }

    func testACrashedHelperStartsAgainAndHandsItsFansBackWithoutAnApp() async {
        for (runs, wait) in [(3.0, 8.0), (30, 1)] {
            let mac = SimulatedMac(seed: 1)
            _ = await MainThreadJobs.run(delaying: { _ in false }) {
                let control = SimulatedControl(mac: mac)
                Task { _ = try? await control.setTarget(fanIndex: 0, rpm: 3200, lastSeenRevertID: nil) }
                // Too short for the silence to end it.
                await mac.time.advance(runs) {}
                XCTAssertEqual(mac.hardware.manual, [0: 3200])
                XCTAssertTrue(mac.hardware.isUnlocked)
                mac.crashHelper()
                control.die()
                if wait > 1 {
                    await mac.time.advance(wait - 2) {}
                    XCTAssertEqual(mac.hardware.manual, [0: 3200], "launchd lets ten seconds pass between two starts")
                }
                await mac.time.advance(2) {}
                XCTAssertTrue(mac.hardware.manual.isEmpty, "after running for \(runs) s")
                await mac.time.advance(13) {}
                XCTAssertFalse(mac.helper?.isRunning ?? true, "with nothing left to do")
                XCTAssertTrue(mac.violations.isEmpty, mac.violations.joined(separator: "\n"))
                let start = mac.helper?.startedAt
                await mac.time.advance(30) {}
                XCTAssertEqual(mac.helper?.startedAt, start, "only a crash brings it back")
            }
        }
    }

    func testARequestWaitsForLaunchdAsLongAsTheAppWaitsForAnAnswer() async {
        for (runs, isAnswered) in [(8.0, true), (3, false)] {
            let mac = SimulatedMac(seed: 1)
            _ = await MainThreadJobs.run(delaying: { _ in false }) {
                let control = SimulatedControl(mac: mac)
                Task { _ = await control.status() }
                await mac.time.advance(runs) {}
                mac.crashHelper()
                await mac.time.advance(0.1) {}
                var status: HelperStatus?
                Task { status = await control.status() }
                await mac.time.advance(1.8) {}
                XCTAssertNil(status, "the helper may start ten seconds after the last time")
                await mac.time.advance(2.3) {}
                guard let status else { return XCTFail("the app waits four seconds") }
                if case .ready = status { XCTAssertTrue(isAnswered) } else { XCTAssertFalse(isAnswered) }
                control.die()
                await mac.time.advance(20) {}
            }
        }
    }

    func testHeardThermalRevertEndsTheSavedSpeedAcrossACrashOrQuit() async {
        for crash in [true, false] {
            let mac = SimulatedMac(seed: 1)
            let control = CrashAfterRevertRefusal(mac)
            let store = InMemoryPreferenceStore()
            var configuration = ModelConfiguration()
            configuration.beginActivity = { {} }
            let model = AppModel(services: AppServices(fans: mac.hardware, temperatures: mac.hardware,
                                                       control: crash ? control : control.base),
                                 store: store, loginItem: FakeLoginItem(), configuration: configuration)
            let ran = await MainThreadJobs.run(delaying: { _ in false }) {
                model.setPanelOpen(true)
                model.settings.restoreOnLaunch = true
                Task { await model.start() }
                await mac.time.advance(1) {}
                model.stopPolling()
                model.setCustomSpeed(3000, for: 0, isFinal: true)
                await mac.time.advance(12) {}
                XCTAssertEqual(mac.hardware.manual, [0: 3000])

                mac.hardware.celsius["Tp01"] = 104
                await mac.time.advance(3) {}
                XCTAssertTrue(mac.hardware.manual.isEmpty)
                XCTAssertFalse(model.failsafeActive)
                mac.hardware.celsius["Tp01"] = 90
                if crash {
                    model.setCustomSpeed(3250, for: 0, isFinal: true)
                    await mac.time.advance(2) {}
                    XCTAssertTrue(control.didCrash)
                    Task { await model.refresh() }
                    await mac.time.advance(2) {}
                    XCTAssertEqual(model.suspendedIntent, [0: .custom(rpm: 3250)])
                    XCTAssertTrue(model.canRestoreSuspended)
                } else {
                    mac.hardware.faults.fanReadsFail = true
                    Task { await model.refresh() }
                    await mac.time.advance(2) {}
                    XCTAssertTrue(model.failsafeActive)
                    XCTAssertEqual(model.suspendedIntent, [0: .custom(rpm: 3000)])
                    Task { await model.prepareForQuit() }
                    await mac.time.advance(2) {}
                    control.base.die()
                    mac.hardware.faults.fanReadsFail = false

                    let relaunched = AppModel(services: AppServices(fans: mac.hardware, temperatures: mac.hardware,
                                                                  control: SimulatedControl(mac: mac)),
                                              store: store, loginItem: FakeLoginItem(), configuration: configuration)
                    Task { await relaunched.start() }
                    await mac.time.advance(2) {}
                    relaunched.stopPolling()
                    XCTAssertEqual(relaunched.mode(for: 0), .auto)
                    XCTAssertFalse(relaunched.canRestoreSuspended)
                }
                XCTAssertEqual(PreferencesCoder(store: store).loadIntent(), [:])
                XCTAssertEqual(mac.hardware.manual, [:])
                XCTAssertTrue(mac.violations.isEmpty)
            }
            XCTAssertTrue(ran)
        }
    }

    func testAHelperThatHasExitedSetsNoMoreTimers() async {
        let mac = SimulatedMac(seed: 1)
        _ = await MainThreadJobs.run(delaying: { _ in false }) {
            let control = SimulatedControl(mac: mac)
            Task { _ = await control.status() }
            await mac.time.advance(1) {}
            await control.disconnectIfIdle()
            await mac.time.advance(13) {}
            XCTAssertFalse(mac.helper?.isRunning ?? true)
            let before = mac.time.newID()
            await mac.time.advance(120) {}
            XCTAssertEqual(mac.time.newID(), before + 1)
        }
    }
}

private final class CrashAfterRevertRefusal: FanControlService, @unchecked Sendable {
    let mac: SimulatedMac
    let base: SimulatedControl
    private(set) var didCrash = false

    init(_ mac: SimulatedMac) {
        self.mac = mac
        self.base = SimulatedControl(mac: mac)
    }

    func status() async -> HelperStatus { await base.status() }
    func install() async throws {}
    func uninstall() async throws {}
    func state() async throws -> HelperState { try await base.state() }
    func setAuto(fanIndex: Int) async throws { try await base.setAuto(fanIndex: fanIndex) }
    func setAllAuto() async throws { try await base.setAllAuto() }
    func disconnectIfIdle() async { await base.disconnectIfIdle() }

    func setTarget(fanIndex: Int, rpm: Int, lastSeenRevertID: String?) async throws -> Int {
        do {
            return try await base.setTarget(fanIndex: fanIndex, rpm: rpm, lastSeenRevertID: lastSeenRevertID)
        } catch FanControlError.revertNotSeen(let revert) {
            didCrash = true
            mac.crashHelper()
            throw FanControlError.revertNotSeen(revert)
        }
    }
}

@MainActor
final class ControlSimulation {
    let mac: SimulatedMac
    private(set) var log: [String] = []
    private(set) var failure: String?
    private(set) var covered: [String: Int] = [:]

    /// One launch of the app.
    @MainActor private final class Launch {
        let model: AppModel
        let control: SimulatedControl
        let store: SimulatedStore
        let activity: ActivityRecorder
        let presets: ShownPresets
        var knownFanRanges: Set<Int> = []
        init(model: AppModel, control: SimulatedControl, store: SimulatedStore, activity: ActivityRecorder) {
            (self.model, self.control, self.store, self.activity) = (model, control, store, activity)
            presets = ShownPresets(model)
        }
    }

    private var random: SeededGenerator
    private let savedData = InMemoryPreferenceStore()
    private var lastRead: (version: Int, modes: [Int: FanMode])?
    private var app: Launch?
    private var isAsleep = false
    /// What the app wanted, had set aside and had saved the last time anyone looked.
    private var lastIntent: [Int: FanMode] = [:]
    private var lastSuspended: [Int: FanMode] = [:]
    private var lastSaved: [Int: FanMode] = [:]
    /// Speeds set aside because they kept getting lost. They stay saved for the next launch.
    private var keptSaved: [Int: FanMode] = [:]
    private var seenReverts: Set<String> = []
    /// Since when each curve has had nothing to go by while nothing kept the app from saying so.
    private var withoutInputsSince: [Int: TimeInterval] = [:]
    /// What the menu bar item showed last, and under which settings.
    private var lastMenuBar: (status: MenuBarStatus, settings: AppSettings)?
    /// Since when the app has hidden manual control, or claimed it, while nothing kept it from knowing better.
    private var hiddenSince: TimeInterval?
    private var claimedSince: TimeInterval?
    /// Since when a preset has been lit for other speeds than the fans are held at, likewise.
    private var litWronglySince: TimeInterval?

    private let printsLog: Bool

    init(seed: UInt64, printsLog: Bool = false) {
        self.printsLog = printsLog
        mac = SimulatedMac(seed: seed ^ 0xFA0)
        random = SeededGenerator(seed: seed)
        if printsLog {
            print("Seed \(seed)")
            mac.trace = { [unowned self] in note("    " + $0) }
        }
    }

    private var model: AppModel { app!.model }
    private var hardware: SimulatedHardware { mac.hardware }
    private var time: VirtualTime { mac.time }

    private var saved: [Int: FanMode] {
        if let lastRead, lastRead.version == SimulatedStore.changes { return lastRead.modes }
        let modes = PreferencesCoder(store: savedData).loadIntent()
        lastRead = (SimulatedStore.changes, modes)
        return modes
    }

    private func note(_ text: String) {
        log.append(String(format: "%9.2f  ", time.now) + text)
        if printsLog { FileHandle.standardError.write(Data((log.last! + "\n").utf8)) }
    }

    private func count(_ name: String) { covered[name, default: 0] += 1 }

    private func fail(_ text: String) {
        guard failure == nil else { return }
        failure = text
        note("FAILED: \(text)")
    }

    private func pick<T>(_ values: [T]) -> T { values[Int.random(in: 0..<values.count, using: &random)] }
    private func chance(_ probability: Double) -> Bool { Double.random(in: 0..<1, using: &random) < probability }

    // MARK: A run

    func run() async {
        if chance(0.3) {
            let modes: [Int: FanMode] = [0: randomMode(0), 1: randomMode(1)].filter { $0.value != .auto }
            PreferencesCoder(store: savedData).save(modes)
            note("saved earlier: \(describe(modes))")
        }
        await launch()
        for _ in 0..<3 {
            for _ in 0..<Int.random(in: 3...15, using: &random) where failure == nil { await step() }
            guard failure == nil else { break }
            await quiet()
        }
        await quit()
        await advance(5)
        if failure == nil, !hardware.manual.isEmpty { fail("fans still held after quitting: \(hardware.manual)") }
        if failure == nil, hardware.isUnlocked { fail("Ftst unlock still set after quitting") }
        app = nil
    }

    private func step() async {
        if chance(0.55) { await use() } else { await trouble() }
        await advance(pick([0, 0, 0.02, 0.3, 1, 2.5, 6, Double.random(in: 0...45, using: &random)]))
    }

    private func advance(_ seconds: TimeInterval) async {
        await time.advance(seconds) { [self] in
            mac.checkSafety()
            look()
        }
    }

    // MARK: What the user does

    private func randomCurve() -> SensorCurve {
        SensorCurve(sensor: pick([.hottest, .group(.cpu), .group(.gpu), .sensor(id: "Tx9Z", name: "Tx9Z")]),
                    minTempC: pick([40, 50, 60]), maxTempC: pick([75, 90, 100]))
    }

    private func randomMode(_ fan: Int) -> FanMode {
        switch Int.random(in: 0..<5, using: &random) {
        case 0: return .auto
        case 1: return .sensorBased(randomCurve())
        case 2: return .custom(rpm: hardware.top(fan))
        default: return .custom(rpm: pick([1200, 2000, 2025, 3500]))
        }
    }

    /// What the user does to the fans: to all of them, to those that were set aside, or to one and
    /// those linked to it.
    private enum Reach {
        case nothing, everyFan(evenInHeat: Bool), preset([Int: FanMode]), setAside, fan(Int, isFinal: Bool)
    }

    /// Everything the user does changes the app's mind at once, so what it changed is theirs.
    private func act(_ name: String, _ reach: Reach = .nothing, _ body: (AppModel) -> Void) {
        guard !isAsleep, !time.appIsStopped, app != nil else { return }
        note(name)
        look()
        var isOffered = model.controlAvailable && !model.fans.isEmpty && !model.failsafeActive
        let couldRestore = model.canRestoreSuspended
        // Nothing can be chosen for a fan without a range.
        let usable = Set(model.fans.filter(\.hasValidRange).map(\.index))
        body(model)
        var reached: Set<Int> = []
        switch reach {
        case .nothing: break
        case .everyFan(let evenInHeat):
            reached = usable
            if evenInHeat { isOffered = model.controlAvailable && !model.fans.isEmpty }
        case .preset(let modes):
            reached = [0, 1]
            isOffered = isOffered && usable.isSuperset(of: modes.filter(\.value.isCustom).keys)
        case .setAside:
            reached = Set(lastSuspended.keys)
            isOffered = couldRestore
        case .fan(let fan, let isFinal):
            let linked: Set = model.settings.linkFans ? [0, 1] : [fan]
            reached = usable.contains(fan) ? linked.intersection(usable) : []
            for other in Set([0, 1]).subtracting(linked)
            where model.mode(for: other) != lastIntent[other] ?? .auto || model.suspendedIntent?[other] != lastSuspended[other] {
                fail("that changed fan \(other) too")
            }
            // Moving a linked slider chooses speeds for both fans, even if one rounds to
            // the speed it already had. A drag giving both the same speeds changes neither.
            if !isFinal, !reached.contains(where: { model.intent[$0] != lastIntent[$0] }) { reached = [] }
        }
        for fan in reached where isOffered || model.intent[fan] != lastIntent[fan] { app?.control.noteChoice(fan) }
        remember()
    }

    private func remember() {
        lastIntent = model.intent
        lastSuspended = model.suspendedIntent ?? [:]
        lastSaved = saved
    }

    private func use() async {
        let fan = Int.random(in: 0...1, using: &random)
        switch Int.random(in: 0..<16, using: &random) {
        case 0, 1: pickPreset(.fullBlast, .everyFan(evenInHeat: true))
        case 2: pickPreset(.silent, .everyFan(evenInHeat: false))
        case 3: pickPreset(.auto, .everyFan(evenInHeat: true))
        case 4, 5, 6:
            let mode = randomMode(fan)
            act("fan \(fan) to \(describe(mode))", .fan(fan, isFinal: true)) { $0.setMode(mode, for: fan) }
        case 7:
            act("link fans \(!(app?.model.settings.linkFans ?? false))") { $0.settings.linkFans.toggle() }
        case 8, 9:
            let end = Double(pick([1200, 2400, 4000, 6300]))
            for step in 1...4 {
                act("drag fan \(fan) to \(end * Double(step) / 4)", .fan(fan, isFinal: step == 4)) { $0.setCustomSpeed(end * Double(step) / 4, for: fan, isFinal: step == 4) }
                await advance(pick([0, 0.05, 0.2]))
            }
        case 10:
            let curve = randomCurve()
            for step in 0...3 {
                act("drag curve of fan \(fan)", .fan(fan, isFinal: step == 3)) {
                    $0.setSensorCurve(SensorCurve(sensor: curve.sensor, minTempC: curve.minTempC + Double(step), maxTempC: curve.maxTempC),
                                      for: fan, isFinal: step == 3)
                }
                await advance(pick([0, 0.05, 0.2]))
            }
        case 11:
            act("save preset") { $0.saveCurrentAsPreset(named: "Preset") }
        case 12:
            guard let presets = app?.model.settings.savedPresets, !presets.isEmpty else { return }
            let preset = pick(presets)
            if chance(0.15) {
                act("delete preset") { $0.deleteSavedPreset(id: preset.id) }
            } else {
                act("use saved preset", .preset(preset.modes)) { model in
                    let wasLit = model.activeSavedPresetID == preset.id
                    model.applySavedPreset(preset)
                    if wasLit, model.activeSavedPresetID != preset.id { fail("the chip in effect went dark when picked again") }
                }
            }
        case 13: act("panel \(app?.model.isPanelOpen == true ? "closed" : "open")") { $0.setPanelOpen(!$0.isPanelOpen) }
        case 14:
            let readout = pick(MenuBarReadout.allCases), source = pick(MenuBarTemperatureSource.choices), unit = pick(TemperatureUnit.allCases)
            act("menu bar shows \(readout), \(source.title) in \(unit)") {
                ($0.settings.readout, $0.settings.menuBarSensor, $0.settings.unit) = (readout, source, unit)
            }
        default:
            if app?.model.canRestoreSuspended == true {
                count("restore")
                act("restore", .setAside) { $0.restoreSuspendedSettings() }
            } else if chance(0.3) {
                act("dismiss") { $0.dismissNotice() }
            }
        }
    }

    /// The tile shows the pick at once. One in effect already stays lit.
    private func pickPreset(_ preset: FanPreset, _ reach: Reach) {
        act("preset \(preset.title)", reach) { model in
            guard model.unavailableReason(for: preset) == nil, !model.fans.isEmpty else { return model.applyPreset(preset) }
            let before = app!.presets.shown.tiles[preset]
            model.applyPreset(preset)
            let after = app!.presets.shown.tiles[preset]
            // With one fan's range missing, the others can be there already, and that is all there is to it.
            let canBeComplete = preset == .auto || model.fans.allSatisfy(\.hasValidRange)
            if !canBeComplete, after == .idle, model.message != nil { return count("preset for fewer fans") }
            if before == .active ? after != .active : after == .idle { fail("picking \(preset.title) turned its tile from \(before!) to \(after!)") }
            if before == .active { count("preset picked again") }
        }
    }

    // MARK: What goes wrong

    private func trouble() async {
        switch Int.random(in: 0..<27, using: &random) {
        case 0, 1, 2, 20, 21, 22:
            let sensor = pick(["Tp01", "Tg01", "Tx9Z"]), celsius = pick([45, 65, 80, 84, 86, 95, 101, 102, 104, 104, 108])
            hardware.celsius[sensor] = Double(celsius)
            note("\(sensor) at \(celsius) °C")
        case 3:
            for sensor in hardware.celsius.keys { hardware.celsius[sensor] = 60 }
            note("cooled down")
        case 4:
            let sensor = pick(["Tp01", "Tg01", "Tx9Z"])
            if hardware.missingSensors.remove(sensor) == nil { hardware.missingSensors.insert(sensor) }
            note("sensors missing: \(hardware.missingSensors.sorted())")
        case 5, 6:
            let fan = Int.random(in: 0...1, using: &random)
            note("macOS reclaims fan \(fan)")
            hardware.reclaim(fan)
        case 7:
            hardware.faults.lostReplies = pick([0, 0.1, 0.5])
            hardware.faults.slowReplies = pick([0, 0.2, 0.8])
            note("replies lost \(hardware.faults.lostReplies), slow \(hardware.faults.slowReplies)")
        case 8:
            hardware.faults.busyThreads = pick([0, 0.1, 0.4])
            note("busy threads \(hardware.faults.busyThreads)")
        case 9:
            count("helper crash")
            note("helper crashes")
            app?.control.expectAnotherTry()
            mac.crashHelper()
        case 10:
            hardware.faults.refusesAuto.toggle()
            note("refuses Auto: \(hardware.faults.refusesAuto)")
        case 11:
            hardware.faults.failsHolds = pick([0, 0.3])
            hardware.faults.eventsDuringHolds = pick([0, 0.5])
            note("holds fail \(hardware.faults.failsHolds), take long \(hardware.faults.eventsDuringHolds)")
        case 12:
            let kind = Int.random(in: 0...5, using: &random)
            hardware.faults.fanReadsFail = kind == 1
            hardware.faults.fanReadsAreEmpty = kind == 2
            hardware.faults.rangesFail = kind == 3 || kind == 5
            hardware.faults.appRangesMissing = kind < 4 ? [] : pick([[0], [1], [0, 1]])
            note("fan reads: \(["work", "fail", "are empty", "have no range for the helper", "have no range for the app", "have no range"][kind]) \(hardware.faults.appRangesMissing.sorted())")
            if kind >= 4 {
                count("no range for the app")
                await advance(pick([1, 3, 40]))
            }
        case 13, 14:
            guard !isAsleep else { return }
            note("the app gets no time")
            time.appIsStopped = true
            await advance(pick([5, 28, 35, 60]))
            time.appIsStopped = false
            note("the app runs again")
        case 15, 16: await sleep()
        case 17:
            await quit()
            await advance(pick([0, 1, 20]))
            await launch()
        case 18:
            note("the app is killed")
            kill()
            await advance(pick([0, 1, 20]))
            await launch()
        case 25, 26:
            switch Int.random(in: 0..<3, using: &random) {
            case 0: hardware.faults.flakyHandBacks = pick([0, 0.3, 0.6])
            case 1: hardware.faults.nextAutoFails = pick([[0], [1]])
            default: hardware.faults.nextUnlockClearFails = true
            }
            note("hand-backs fail \(hardware.faults.flakyHandBacks), next for \(hardware.faults.nextAutoFails.sorted()), unlock \(hardware.faults.nextUnlockClearFails)")
        case 23, 24:
            note("the app can read neither fans nor temperatures")
            hardware.faults.fanReadsFail = chance(0.7)
            hardware.faults.fanReadsAreEmpty = !hardware.faults.fanReadsFail
            hardware.faults.appTemperaturesFail = true
            await advance(pick([1, 3, 40]))
            guard chance(0.7) else { return }
            note("the app can read them again")
            (hardware.faults.fanReadsFail, hardware.faults.fanReadsAreEmpty, hardware.faults.appTemperaturesFail) = (false, false, false)
        default: clearFaults()
        }
    }

    private func clearFaults() {
        note("faults clear")
        hardware.faults = Faults()
        hardware.missingSensors = []
        for sensor in hardware.celsius.keys.sorted() { hardware.celsius[sensor] = pick([45, 60, 75]) }
    }

    private func sleep() async {
        count("sleep")
        note("going to sleep")
        let model = model
        _ = model.beginSystemSleep()
        isAsleep = true
        // The Mac waits a second at most.
        await advance(pick([0, 0.01, 1]))
        let length = Double(pick([3, 40, 600, 36_000]))
        if chance(0.3) { hardware.reclaim(0); hardware.reclaim(1) }
        note("asleep for \(length) s, fans held \(describe(hardware.manual))")
        time.sleep(length)
        if chance(0.2) { await advance(0.5) }
        note("awake")
        isAsleep = false
        app?.control.expectAnotherTry()
        Task { await model.systemDidWake() }
        await advance(0)
    }

    // MARK: The app's life

    private func launch() async {
        let store = SimulatedStore(savedData)
        let control = SimulatedControl(mac: mac)
        var configuration = ModelConfiguration()
        let time = time, activity = ActivityRecorder()
        configuration.now = { Date(timeIntervalSinceReferenceDate: time.now) }
        configuration.beginActivity = { activity.begin() }
        configuration.sleeper = { await time.wait($0) }
        let model = AppModel(services: AppServices(fans: hardware, temperatures: hardware, control: control),
                             store: store, loginItem: FakeLoginItem(), configuration: configuration)
        if chance(0.1) { model.settings.restoreOnLaunch.toggle() }
        count("relaunch")
        app = Launch(model: model, control: control, store: store, activity: activity)
        (lastMenuBar, hiddenSince, claimedSince, litWronglySince) = (nil, nil, nil, nil)
        note("launch with \(describe(model.intent)), restoring: \(model.settings.restoreOnLaunch)")
        if !model.settings.restoreOnLaunch {
            Task { await model.start() }
            await MainThreadJobs.settle()
            remember()
        } else {
            remember()
            Task { await model.start() }
        }
        await advance(pick([0, 0.1, 3]))
    }

    private func quit() async {
        guard let app else { return }
        note("quit")
        look()
        app.presets.isQuitting = true
        Task { await app.model.prepareForQuit() }
        // The app delegate gives this a few seconds.
        await advance(pick([0.5, 3]))
        kill()
    }

    private func kill() {
        guard let app else { return }
        app.model.stopPolling()
        app.store.isDead = true
        app.control.die()
        self.app = nil
    }

    // MARK: After everything that happens

    private func look() {
        for violation in mac.violations { fail(violation) }
        for revert in mac.helper?.reverts ?? [] where seenReverts.insert(revert.id).inserted {
            note("helper reverted: \(revert.cause)")
            count(["thermal": "thermal revert", "clientWentQuiet": "quiet revert"]["\(revert.cause)"] ?? "hardware revert")
        }
        for (name, number) in mac.counts { covered[name] = number }
        guard failure == nil, let app else { return }
        let model = app.model
        app.knownFanRanges.formUnion(model.latestFans.filter(\.hasValidRange).map(\.index))
        let suspended = model.suspendedIntent ?? [:]
        let saved = saved
        let gaveUp = model.notice == .stoppedReapplying

        if gaveUp { keptSaved = suspended }
        for (fan, mode) in lastIntent.sorted(by: { $0.key < $1.key }) where mode.isCustom && model.mode(for: fan) != mode {
            if suspended[fan] != mode { fail("fan \(fan) lost \(describe(mode)) without a way to restore it") }
            if !app.control.wasToldOfHandBack && !gaveUp { fail("fan \(fan) lost \(describe(mode)) though the helper never took it") }
            if !gaveUp, app.control.lastAnswerIsLatched == false, (app.control.choices[fan]?.moment ?? 0) > app.control.lastAskedAboutARevert {
                fail("fan \(fan) lost \(describe(mode)), chosen after the app asked about the revert")
            }
            if mode == .custom(rpm: hardware.top(fan)), !app.control.wasToldOfNonThermalRevert, !gaveUp, app.knownFanRanges.contains(fan) {
                fail("full speed was taken from fan \(fan) for heat")
            }
        }
        for (fan, mode) in lastSuspended.sorted(by: { $0.key < $1.key }) where suspended[fan] == nil { fail("\(describe(mode)) can no longer be restored for fan \(fan)") }
        for (fan, mode) in lastSaved.sorted(by: { $0.key < $1.key }) where saved[fan] == nil && !app.control.wasToldOfHandBack {
            fail("the saved \(describe(mode)) of fan \(fan) was erased though the helper never took it")
        }
        if !suspended.isEmpty && model.notice == nil { fail("speeds were set aside without a word") }
        if model.intent != lastIntent || suspended != lastSuspended {
            note("app: \(describe(model.intent)), set aside \(describe(suspended)), \(model.notice.map { "\($0)" } ?? "no notice")")
        }
        remember()
        checkCurvesHaveInputs()
        checkMenuBar()
        checkPresets()
    }

    /// What is lit is in effect, going by what the app knows at every moment, and going by the
    /// hardware within a round of requests.
    private func checkPresets() {
        guard let app else { return }
        if let problem = app.presets.problem() { fail(problem) }
        let shown = app.presets.shown
        if shown.lit != nil { count("preset lit") }
        if shown.onItsWay != nil { count("preset applying") }
        if shown.chip != nil { count("chip lit") }

        var isWrong = false
        if let lit = shown.lit {
            isWrong = hardware.manual != (lit == .auto ? [:] : Dictionary(uniqueKeysWithValues: (0...1).map {
                ($0, lit == .silent ? Int(hardware.fans[$0].range.min.rounded(.up)) : hardware.top($0))
            }))
        }
        if shown.chip != nil {
            for fan in 0...1 {
                switch model.mode(for: fan) {
                case .auto: isWrong = isWrong || hardware.manual[fan] != nil
                case .custom(let rpm): isWrong = isWrong || hardware.manual[fan] != rpm
                case .sensorBased: isWrong = isWrong || (hardware.manual[fan] == nil) != model.curvesWithoutReading.contains(fan)
                }
            }
        }
        litWronglySince = canKnow && isWrong ? litWronglySince ?? time.awake : nil
        if let litWronglySince, time.awake - litWronglySince > Self.answerTime {
            fail("\(shown) while \(describe(hardware.manual)) is held, for \(time.awake - litWronglySince) s")
        }
    }

    /// Nothing keeps the app from learning what the hardware does.
    private var canKnow: Bool {
        let faults = hardware.faults
        return !isAsleep && !time.appIsStopped && model.controlAvailable && !faults.fanReadsFail && !faults.fanReadsAreEmpty
            && faults.lostReplies == 0 && faults.slowReplies == 0 && faults.busyThreads == 0
    }

    /// The menu bar item and the cards say who has the fans. They may be behind by a round of requests.
    private func checkMenuBar() {
        let status = model.menuBarStatus, settings = model.settings
        if let last = lastMenuBar, last.settings == settings, last.status != status, last.status.text == status.text,
           last.status.manual == status.manual, last.status.spoken.hasPrefix("Passively") == status.spoken.hasPrefix("Passively"),
           last.status.spoken.hasPrefix("Fan control unknown") == status.spoken.hasPrefix("Fan control unknown") {
            fail("only the spoken text changed, from \(last.status.spoken) to \(status.spoken)")
        }
        lastMenuBar = (status, settings)

        let isHidden = canKnow && !hardware.manual.isEmpty && !status.manual
        hiddenSince = isHidden ? hiddenSince ?? time.awake : nil
        if let hiddenSince, time.awake - hiddenSince > Self.answerTime {
            fail("nothing says that \(describe(hardware.manual)) is held, for \(time.awake - hiddenSince) s")
        }
        let isClaimed = canKnow && model.fans.contains { model.status(for: $0) == .manual && hardware.manual[$0.index] == nil }
        claimedSince = isClaimed ? claimedSince ?? time.awake : nil
        if let claimedSince, time.awake - claimedSince > Self.answerTime {
            fail("manual control is claimed for a fan on Auto, for \(time.awake - claimedSince) s")
        }
    }

    /// The slowest poll and what its request can take.
    private static let answerTime = 14.0

    /// A poll, after a request whose answer was lost has timed out and another has followed it.
    private static let handBackTime = 20.0

    /// No curve keeps its fan at an old speed once a whole round of reads was no use to it.
    private func checkCurvesHaveInputs() {
        let faults = hardware.faults
        let isHindered = isAsleep || time.appIsStopped || !model.controlAvailable || model.failsafeActive
            || faults.refusesAuto || faults.flakyHandBacks > 0
            || faults.lostReplies > 0 || faults.slowReplies > 0 || faults.busyThreads > 0
        let hasFans = !faults.fanReadsFail && !faults.fanReadsAreEmpty
        for fan in 0...1 {
            guard !isHindered, let curve = model.mode(for: fan).sensorCurve,
                  !hasFans || faults.appRangesMissing.contains(fan) || model.temperature(for: curve.sensor, in: hardware.readTemperatures()) == nil else {
                withoutInputsSince[fan] = nil
                continue
            }
            let since = withoutInputsSince[fan] ?? time.awake
            withoutInputsSince[fan] = since
            guard time.awake - since > Self.handBackTime else { continue }
            if !hasFans && faults.appTemperaturesFail { count("curve without inputs") }
            if let held = hardware.manual[fan] { fail("fan \(fan) is still at \(held) after \(time.awake - since) s without inputs for its curve") }
        }
    }

    // MARK: Once it is quiet

    private func quiet() async {
        if app == nil { await launch() }
        clearFaults()
        await advance(100)
        await check("after a quiet while")
        if failure == nil, model.suspendedIntent != nil {
            count("restore")
            act("restore", .setAside) { $0.restoreSuspendedSettings() }
            await advance(15)
            await check("after restoring")
            if failure == nil, model.suspendedIntent != nil { fail("restoring left \(describe(model.suspendedIntent!)) behind") }
        }
        // Speeds that were all turned down leave the helper nothing to do either.
        let refused = model.failedFans
        guard failure == nil, hardware.manual.isEmpty, model.intent.allSatisfy({ !$0.value.isCustom || refused.contains($0.key) }) else { return }
        if model.isPanelOpen { act("panel closed") { $0.setPanelOpen(false) } }
        await advance(65)
        if mac.helper?.isRunning == true { fail("the helper stays with nothing to do") }
        guard failure == nil, !refused.isEmpty else { return }
        count("refusal kept")
        if model.settings.readout == .iconOnly, model.pollInterval != model.config.idleInterval { fail("polls every \(model.pollInterval) s for nothing") }
        // The next helper's start is no news.
        act("panel open") { $0.setPanelOpen(true) }
        await advance(pick([3, 20]))
        if model.failedFans != refused || !hardware.manual.isEmpty { fail("opening the panel turned the refused \(refused) into \(model.failedFans), held \(describe(hardware.manual))") }
        if chance(0.5) { act("panel closed") { $0.setPanelOpen(false) } }
    }

    private func check(_ when: String) async {
        // A poll may be on its way right now.
        for _ in 0..<100 where !model.isIdle { await advance(0.02) }
        look()
        guard failure == nil else { return }
        func expect(_ condition: Bool, _ text: @autoclosure () -> String) {
            if !condition { fail("\(when): \(text())") }
        }
        expect(model.isIdle && !model.isSending && (0...1).allSatisfy { !model.isApplying($0) }, "the app is still busy")
        expect(model.controlAvailable, "no helper: \(String(describing: model.helperStatus))")
        expect(!model.failsafeActive && !model.failsafeTookControl, "the failsafe is still shown")
        expect(model.forcedTargets == hardware.manual, "the app thinks \(describe(model.forcedTargets)) is held, not \(describe(hardware.manual))")
        for (index, fan) in model.latestFans.enumerated() {
            let held = hardware.manual[index]
            let status = model.status(for: fan)
            switch model.mode(for: index) {
            case .auto:
                expect(held == nil && status == .automatic, "fan \(index) on Auto is held at \(held ?? 0) and shows \(status)")
            case .custom(let rpm):
                if model.failedFans.contains(index) {
                    expect(status == (held.map { .holding(rpm: $0) } ?? .notApplied), "fan \(index) shows \(status) at \(held ?? 0)")
                } else {
                    expect(held == rpm && status == .holding(rpm: rpm), "fan \(index) should be at \(rpm), is at \(held ?? 0) and shows \(status)")
                }
            case .sensorBased(let curve):
                if model.failedFans.contains(index) {
                    expect(held == nil && status == .notApplied, "fan \(index) has a failed curve, is at \(held ?? 0) and shows \(status)")
                } else if let held, let celsius = model.temperature(for: curve.sensor, in: hardware.readTemperatures())?.celsius,
                          let wanted = curve.targetRPM(forCelsius: celsius, fan: fan) {
                    expect(!curve.shouldUpdate(currentTarget: held, newTarget: wanted, fan: fan), "fan \(index) is at \(held), its curve at \(wanted)")
                    expect(status == .curve(sensor: curve.sensor.displayName, rpm: held), "fan \(index) shows \(status)")
                } else {
                    fail("\(when): the curve of fan \(index) isn't followed")
                }
            }
        }
        for fan in model.failedFans {
            expect(app?.control.lastRefusal[fan] ?? -1 > app?.control.choices[fan]?.moment ?? 0, "fan \(fan) was given up on though the helper never turned it down for good")
        }
        checkReadout(when)
        let tiles = app!.presets.shown
        expect(tiles.onItsWay == nil, "\(tiles.onItsWay!) still shows as applying")
        let chosen = model.settings.savedPresets.first { preset in (0...1).allSatisfy { model.mode(for: $0) == preset.modes[$0] ?? .auto } }
        if model.failedFans.isEmpty {
            expect(model.activeSavedPresetID == chosen?.id, "the active saved preset isn't the one in effect")
        } else if model.latestFans.contains(where: { model.status(for: $0) == .notApplied }) {
            expect(model.activeSavedPresetID == nil, "a saved preset is active though a fan isn't following it")
        }
        expect(model.menuBarStatus.manual == !hardware.manual.isEmpty, "the menu bar shows manual: \(model.menuBarStatus.manual)")
        expect(app?.activity.held == (hardware.manual.isEmpty ? 0 : 1), "\(app?.activity.held ?? 0) activities held")
        let suspended = model.suspendedIntent ?? [:]
        if !suspended.isEmpty { expect(model.canRestoreSuspended && model.notice != nil, "Restore isn't offered for \(describe(suspended))") }
        if case .failsafe = model.notice {} else if model.notice != nil { expect(!suspended.isEmpty, "\(model.notice!) with nothing to restore") }
        let saved = saved
        let alsoSaved = saved.filter { model.intent[$0.key] == nil }
        expect(saved.filter { model.intent[$0.key] != nil } == model.intent, "saved \(describe(saved)), not \(describe(model.intent))")
        expect(alsoSaved.allSatisfy { keptSaved[$0.key] == $0.value }, "\(describe(alsoSaved)) is still saved")
    }

    /// The menu bar shows what the hardware says.
    private func checkReadout(_ when: String) {
        let settings = model.settings
        var shown = model.menuBarStatus.text?.split(separator: " ").map(String.init) ?? []
        var isRight = shown.count == (settings.readout.showsTemperature ? 1 : 0) + (settings.readout.showsFanSpeed ? 1 : 0)
        if settings.readout.showsTemperature, isRight {
            let source: CurveSensor
            if case .group(let group) = settings.menuBarSensor { source = .group(group) } else { source = .hottest }
            let text = shown.removeFirst()
            if let celsius = model.temperature(for: source, in: hardware.readTemperatures())?.celsius {
                count("temperature shown")
                // It only follows a whole degree (`steadyDegrees`).
                isRight = Double(text.dropLast()).map { abs($0 - Format.convert(celsius, to: settings.unit)) < 1.01 } ?? false
            } else {
                count("no temperature shown")
                isRight = text == "—"
            }
        }
        if !isRight { fail("\(when): the menu bar shows \(model.menuBarStatus.text ?? "nothing") for \(settings.readout), \(settings.menuBarSensor.title)") }
        if settings.readout.showsFanSpeed, let peak = hardware.fans.map(\.currentRPM).max() {
            count("fan speed shown")
            let expected = peak < 1000 ? "\(peak)" : String(format: "%.1fk", Double(peak) / 1000)
            let spokenRPM = expected.hasSuffix("k") ? "\(expected.dropLast()) thousand" : expected
            if shown.last != expected {
                fail("\(when): the menu bar shows \(shown.last ?? "nothing") for fan speed at \(peak) RPM (expected \(expected))")
            }
            if !model.menuBarStatus.spoken.hasSuffix(", fan speed \(spokenRPM) RPM") {
                fail("\(when): the menu bar says \(model.menuBarStatus.spoken) for fan speed at \(peak) RPM")
            }
        }
        if model.menuBarPreviewText != model.menuBarStatus.text { fail("\(when): the preview shows \(model.menuBarPreviewText ?? "nothing")") }
    }

    // MARK: Words

    private func describe(_ mode: FanMode) -> String {
        switch mode {
        case .auto: return "Auto"
        case .custom(let rpm): return "\(rpm)"
        case .sensorBased(let curve): return "\(curve.sensor.displayName) \(Int(curve.minTempC))-\(Int(curve.maxTempC))"
        }
    }

    private func describe(_ modes: [Int: FanMode]) -> String {
        "[" + modes.sorted { $0.key < $1.key }.map { "\($0.key): \(describe($0.value))" }.joined(separator: ", ") + "]"
    }

    private func describe(_ targets: [Int: Int]) -> String { describe(targets.mapValues { FanMode.custom(rpm: $0) }) }
}
