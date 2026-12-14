import XCTest
import FanControlCore
@testable import FanControlUI

@MainActor
final class IdleControlTests: XCTestCase {
    func testAppDoesNotClaimAutoWhileStartupHandBackIsPending() async {
        let mac = SimulatedMac(seed: 9064)
        let ran = await MainThreadJobs.run(delaying: { _ in false }) {
            let previous = SimulatedControl(mac: mac)
            Task { _ = try? await previous.setTarget(fanIndex: 0, rpm: 3200, lastSeenRevertID: nil) }
            // Long enough for launchd to start the next helper at once.
            await mac.time.advance(11) {}
            XCTAssertEqual(mac.hardware.manual, [0: 3200])
            mac.crashHelper()
            mac.hardware.faults.refusesAuto = true

            let control = SimulatedControl(mac: mac)
            let model = makeModel(mac, control)
            Task { await model.start(); model.stopPolling() }
            await mac.time.advance(1) {}
            XCTAssertTrue(model.controlAvailable)
            XCTAssertEqual(mac.hardware.manual, [0: 3200])
            XCTAssertEqual(model.fans.map { model.status(for: $0) }, [.manual, .automatic])
            XCTAssertNil(model.activePreset)
            XCTAssertTrue(model.anyFanForced)
            XCTAssertTrue(model.menuBarStatus.manual)

            mac.hardware.faults.refusesAuto = false
            // The helper retries without a user action. The next poll reflects the hand-back.
            await mac.time.advance(5) {}
            Task { await model.refresh() }
            await mac.time.advance(1) {}
            XCTAssertTrue(mac.hardware.manual.isEmpty)
            XCTAssertEqual(model.fans.map { model.status(for: $0) }, [.automatic, .automatic])
            XCTAssertEqual(model.activePreset, .auto)
            XCTAssertFalse(model.anyFanForced)
            XCTAssertFalse(model.menuBarStatus.manual)
        }
        XCTAssertTrue(ran)
    }

    func testConfirmedWritesTakePrecedenceOverAnOlderFanRead() async {
        let h = Harness()
        await h.start()
        h.model.setCustomSpeed(3200, for: 0, isFinal: true)
        await h.settle()
        // The helper has taken the fan, but the read still shows its old Auto mode and lower RPM.
        XCTAssertFalse(h.model.fans[0].isForced)
        XCTAssertEqual(h.model.status(for: h.model.fans[0]), .ramping(rpm: 3200, up: true))
        XCTAssertTrue(h.model.menuBarStatus.manual)

        h.fans.fans = [FanReading(index: 0, name: "Left Fan", currentRPM: 3200, minRPM: 1200,
                                  maxRPM: 5779, targetRPM: 3200, isForced: true), FakeFans.standard[1]]
        await h.poll()
        XCTAssertEqual(h.model.status(for: h.model.fans[0]), .holding(rpm: 3200))
        h.model.applyPreset(.auto)
        await h.settle()
        // The helper has given the fan back, but the read still shows its old manual mode.
        XCTAssertTrue(h.model.fans[0].isForced)
        XCTAssertEqual(h.model.status(for: h.model.fans[0]), .automatic)
        XCTAssertEqual(h.model.activePreset, .auto)
        XCTAssertFalse(h.model.menuBarStatus.manual)
    }

    func testHardwareAutoReleasesActivityWithoutForgettingTheLastTargets() async {
        let h = Harness { config in
            config.maxReapplies = 0
        }
        await h.start()
        h.model.setCustomSpeed(3200, for: 0, isFinal: true)
        await h.settle()
        XCTAssertEqual(h.activity.held, 1)

        h.fans.error = .hardwareUnavailable("Fan read failed.")
        h.control.nextStateError = .helperUnreachable("The connection was lost.")
        h.control.statusOverride = .unreachable(reason: "The connection was lost.")
        await h.poll()
        XCTAssertEqual(h.activity.held, 1, "a failed read cannot confirm Auto")
        XCTAssertEqual(h.model.pollInterval, FanSafetyLimits.heartbeatInterval / 2)

        h.fans.error = nil
        h.fans.fans[0] = FanReading(index: 0, name: "Left Fan", currentRPM: 3200, minRPM: 1200,
                                   maxRPM: 5779, targetRPM: 3200, isForced: true)
        await h.poll()
        XCTAssertEqual(h.activity.held, 1, "hardware still shows a held fan")

        // A read that omits the last held fan cannot confirm that it is back on Auto.
        for incomplete in [[], [FakeFans.standard[1]]] {
            h.fans.fans = incomplete
            await h.poll()
            XCTAssertEqual(h.activity.held, 1)
        }

        h.fans.fans = FakeFans.standard
        h.control.forced = [:]
        await h.poll()
        XCTAssertEqual(h.activity.held, 0, "hardware now confirms Auto")
        XCTAssertEqual(h.model.forcedTargets, [0: 3200], "remember the last targets for reconciliation")

        h.control.statusOverride = nil
        await h.poll()
        XCTAssertEqual(h.model.notice, .stoppedReapplying, "count the loss once the helper confirms it")
        XCTAssertTrue(h.control.forced.isEmpty)
        XCTAssertEqual(h.activity.held, 0)
    }

    func testAnAutoReadingFromBeforeAWriteDoesNotReleaseActivity() async {
        let h = Harness()
        await h.start()
        let oldRead = HardwareReadGate()
        h.fans.readGate = oldRead
        let poll = Task { await h.model.refresh() }
        await waitUntil { oldRead.waiting }
        XCTAssertTrue(oldRead.waiting)

        h.model.setCustomSpeed(3200, for: 0, isFinal: true)
        await waitUntil { h.model.forcedTargets[0] == 3200 }
        XCTAssertEqual(h.model.forcedTargets, [0: 3200])

        let newRead = HardwareReadGate()
        h.fans.readGate = newRead
        h.control.nextStateError = .helperUnreachable("The connection was lost.")
        h.control.statusOverride = .unreachable(reason: "The connection was lost.")
        oldRead.open()
        await poll.value
        await waitUntil { newRead.waiting }
        XCTAssertTrue(newRead.waiting)
        XCTAssertFalse(h.model.controlAvailable)
        XCTAssertEqual(h.activity.held, 1, "the Auto reading is older than the confirmed write")

        h.fans.readGate = nil
        newRead.open()
        await h.settle()
    }

    func testOldHelperDisconnectsAndChecksForAnUpdateOnceAMinuteWhileIdle() async {
        let time = VirtualTime()
        let ran = await MainThreadJobs.run(delaying: { _ in false }) {
            let store = InMemoryPreferenceStore()
            seed(store, intent: [0: .custom(rpm: 3200)])
            let h = Harness(store: store) { config in
                config.backgroundInterval = 2
                config.now = { testInstant(time.now) }
                config.sleeper = { await time.wait($0) }
                config.messageDuration = 0
            }
            h.control.statusOverride = .needsUpdate(installedVersion: "1.0.3")
            h.control.writeDelayNanoseconds = 0
            Task { await h.model.start() }
            await time.advance(1) {}
            XCTAssertTrue(h.model.helperCanSleep, "the old helper can't take the saved speed")
            XCTAssertGreaterThan(h.control.disconnectCount, 0)
            XCTAssertEqual(h.control.count(.status), 1)

            await time.advance(58) {}
            XCTAssertEqual(h.control.count(.status), 1, "Auto polls leave the old helper alone")
            await time.advance(1) {}
            XCTAssertEqual(h.control.count(.status), 2, "recheck on the first idle poll at one minute")

            h.control.statusOverride = nil
            await time.advance(60) {}
            XCTAssertEqual(h.control.count(.status), 3)
            XCTAssertTrue(h.model.controlAvailable)
            XCTAssertEqual(h.control.targetCalls.count, 1)
            h.model.stopPolling()
        }
        XCTAssertTrue(ran)
    }

    func testOpeningThePanelAndFinishingSetupCheckTheOldHelperImmediately() async {
        let h = Harness()
        h.control.statusOverride = .needsUpdate(installedVersion: "1.0.3")
        await h.start()
        h.control.clearCalls()

        h.model.setPanelOpen(true)
        h.model.stopPolling()
        await h.settle()
        XCTAssertEqual(h.control.count(.status), 1)
        XCTAssertFalse(h.model.helperCanSleep)
        h.model.setPanelOpen(false)

        h.control.statusOverride = nil
        await h.model.enableFanControl()
        await h.settle()
        XCTAssertEqual(h.control.count(.install), 1)
        XCTAssertEqual(h.control.count(.status), 2, "setup checks the version after installing")
        XCTAssertTrue(h.model.controlAvailable)
    }

    func testFinishedRefusalLeavesNoIdleHelperWork() async {
        let mac = SimulatedMac(seed: 9067)
        let ran = await MainThreadJobs.run(delaying: { _ in false }) {
            let control = SimulatedControl(mac: mac)
            let model = makeModel(mac, control)
            model.setPanelOpen(true)
            Task { await model.start(); model.stopPolling() }
            await mac.time.advance(2) {}
            mac.hardware.faults.rangesFail = true
            model.setCustomSpeed(3450, for: 0, isFinal: true)
            await mac.time.advance(1) {}
            XCTAssertEqual(model.status(for: model.fans[0]), .notApplied)
            XCTAssertTrue(mac.hardware.manual.isEmpty)

            let previousHelper = mac.helper
            model.setPanelOpen(false)
            XCTAssertEqual(model.pollInterval, model.config.idleInterval)
            await mac.time.advance(11) {}
            XCTAssertFalse(previousHelper?.isRunning ?? true, "the idle helper should exit after the refusal")

            // The new helper would accept the speed. Opening the panel only asks for readings.
            mac.hardware.faults.rangesFail = false
            model.setPanelOpen(true)
            model.stopPolling()
            await mac.time.advance(1) {}
            XCTAssertTrue(model.controlAvailable)
            XCTAssertTrue(mac.helper?.isRunning == true && mac.helper !== previousHelper)
            XCTAssertEqual(model.status(for: model.fans[0]), .notApplied)
            XCTAssertTrue(mac.hardware.manual.isEmpty)

            model.setCustomSpeed(3450, for: 0, isFinal: true)
            await mac.time.advance(1) {}
            XCTAssertEqual(mac.hardware.manual, [0: 3450])
            control.die()
            await mac.time.advance(3) {}
        }
        XCTAssertTrue(ran)
    }

    func testRefusalSurvivesAnIdleReconnectThatInitiallyCannotReachTheHelper() async {
        let h = Harness()
        await h.start()
        h.model.setPanelOpen(true)
        h.model.stopPolling()
        await h.settle()

        h.control.nextTargetError = .rejected("The range is unreadable.")
        h.model.setCustomSpeed(3450, for: 0, isFinal: true)
        await h.settle()
        h.control.clearCalls()
        h.model.setPanelOpen(false)
        await waitUntil { h.control.disconnectCount > 0 }
        XCTAssertGreaterThan(h.control.disconnectCount, 0)

        h.control.installed = false
        h.control.statusOverride = .unreachable(reason: "The helper has not started yet.")
        h.model.setPanelOpen(true)
        h.model.stopPolling()
        await h.settle()
        XCTAssertFalse(h.model.controlAvailable)

        h.control.installed = true
        h.control.statusOverride = nil
        await h.poll()
        XCTAssertTrue(h.model.controlAvailable)
        XCTAssertTrue(h.control.targetCalls.isEmpty)
        XCTAssertEqual(h.model.status(for: h.model.fans[0]), .notApplied)

        // Losing the helper again while still connected is a reason to retry.
        h.control.installed = false
        h.control.statusOverride = .unreachable(reason: "The connection was lost.")
        await h.poll()
        h.control.installed = true
        h.control.statusOverride = nil
        await h.poll()
        XCTAssertEqual(h.control.forced[0], 3450)
    }

    func testRepairingTheHelperAfterAnIdleDisconnectRetriesARefusedSpeed() async {
        let h = Harness()
        await h.start()
        h.model.setPanelOpen(true)
        h.model.stopPolling()
        await h.settle()
        h.control.nextTargetError = .rejected("The range is unreadable.")
        h.model.setCustomSpeed(3450, for: 0, isFinal: true)
        await h.settle()
        h.control.clearCalls()
        h.model.setPanelOpen(false)
        await waitUntil { h.control.disconnectCount > 0 }

        h.control.statusOverride = .unreachable(reason: "The helper is broken.")
        h.control.nextStateError = .helperUnreachable("The helper is broken.")
        h.model.setPanelOpen(true)
        h.model.stopPolling()
        await h.settle()
        XCTAssertFalse(h.model.controlAvailable)
        XCTAssertEqual(h.control.forced, [:])

        h.control.statusOverride = nil
        await h.model.enableFanControl()
        await h.settle()
        XCTAssertTrue(h.model.controlAvailable)
        XCTAssertEqual(h.control.forced, [0: 3450])
    }

    func testAFixedSpeedWithoutARangeLetsTheHelperGoAndIsSetOnceTheRangeIsBack() async {
        let mac = SimulatedMac(seed: 9068)
        let ran = await MainThreadJobs.run(delaying: { _ in false }) {
            let control = SimulatedControl(mac: mac), time = mac.time, activity = ActivityRecorder()
            let store = InMemoryPreferenceStore()
            seed(store, intent: [0: .custom(rpm: 3450)])
            mac.hardware.faults.appRangesMissing = [0]
            let model = self.makeModel(mac, control, store: store) {
                $0.beginActivity = { activity.begin() }
                $0.sleeper = { await time.wait($0) }
            }
            Task { await model.start() }
            await mac.time.advance(20) {}
            XCTAssertTrue(model.controlAvailable)
            XCTAssertFalse(mac.helper?.isRunning ?? true, "there is nothing to send it")
            XCTAssertEqual(activity.held, 0)
            XCTAssertEqual(model.mode(for: 0), .custom(rpm: 3450))
            XCTAssertEqual(model.status(for: model.fans[0]), .notApplied)
            let start = mac.helper?.startedAt
            // Not a multiple of the idle interval, which must not be what brings the speed back.
            await mac.time.advance(64) {}
            XCTAssertEqual(mac.helper?.startedAt, start, "and nothing to ask it")

            mac.hardware.faults.appRangesMissing = []
            await mac.time.advance(FanSafetyLimits.heartbeatInterval / 2 + 0.3) {}
            XCTAssertEqual(mac.hardware.manual, [0: 3450], "no later than the next look at the fans")
            XCTAssertEqual(activity.held, 1)

            // Once it is held, the helper needs to hear from the app whatever can be read.
            mac.hardware.faults.appRangesMissing = [0]
            await mac.time.advance(FanSafetyLimits.watchdogTimeout * 2) {}
            XCTAssertEqual(mac.hardware.manual, [0: 3450])
            XCTAssertEqual(activity.held, 1)
            XCTAssertNil(model.notice)
            XCTAssertEqual(mac.violations, [])
            model.stopPolling()
            control.die()
            await mac.time.advance(3) {}
        }
        XCTAssertTrue(ran)
    }

    private func makeModel(_ mac: SimulatedMac, _ control: SimulatedControl, store: PreferenceStore = InMemoryPreferenceStore(),
                           configure: (inout ModelConfiguration) -> Void = { _ in }) -> AppModel {
        var config = ModelConfiguration()
        config.beginActivity = { {} }
        configure(&config)
        return AppModel(services: AppServices(fans: mac.hardware, temperatures: mac.hardware, control: control),
                        store: store, loginItem: FakeLoginItem(), configuration: config)
    }
}
