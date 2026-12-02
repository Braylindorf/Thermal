import XCTest
import FanControlCore
@testable import FanControlUI

@MainActor
final class RevertDeliveryTests: XCTestCase {
    func testAThermalRefusalWaitsForTheSnapshotToSayWhetherTheMacHasCooled() async {
        let h = Harness()
        await h.start()
        let snapshot = Gate()
        h.control.stateGate = snapshot
        h.control.dropControl(reason: "Thermal trip", cause: .thermal)
        h.model.setCustomSpeed(3250, for: 0, isFinal: true)
        await waitUntil { snapshot.waiting == 1 }
        let pending = h.model.notice.map { NoticeBanner(model: h.model, notice: $0).content.title }
        XCTAssertEqual(pending, "Thermal safety took over")
        XCTAssertNil(h.model.message)

        snapshot.open()
        await h.settle()
        let settled = h.model.notice.map { NoticeBanner(model: h.model, notice: $0).content.title }
        XCTAssertEqual(settled, "Your Mac has cooled down")
        XCTAssertTrue(h.model.canRestoreSuspended)
    }

    func testARefusalEndsTheChoiceEvenIfTheHelperCrashes() async {
        let h = Harness()
        await h.start()
        h.control.dropControl(reason: "Thermal trip", id: "thermal", cause: .thermal, failsafe: true)
        let answer = Gate()
        h.control.stateGate = answer
        h.model.setCustomSpeed(3250, for: 0, isFinal: true)
        await waitUntil { answer.waiting == 1 }
        XCTAssertEqual(h.control.targetCalls.map(\.rpm), [3250])
        XCTAssertTrue(h.control.forced.isEmpty)
        // Lose the first snapshot, which was taken by the daemon before it crashed.
        h.control.nextStateError = .helperUnreachable("The old helper crashed.")
        h.control.dropControl(reason: nil)
        h.control.stateGate = nil
        answer.open()
        await h.settle()

        XCTAssertEqual(h.control.targetCalls.map(\.rpm), [3250], "The refusal already told us the first request's choice ended.")
        XCTAssertEqual(h.control.forced, [:])
        XCTAssertEqual(h.model.suspendedIntent, [0: .custom(rpm: 3250)])
        XCTAssertTrue(h.model.canRestoreSuspended)
        XCTAssertEqual(PreferencesCoder(store: h.store).loadIntent(), [:])
        XCTAssertEqual(h.model.notice, .thermalReverted, "a restarted helper can't confirm the Mac cooled")
    }

    func testRepeatedHardwareRevertsTryOnlyTheSpeedsTheUserChose() async {
        let h = Harness()
        await h.start()
        let write = Gate(), settlement = Gate()
        h.control.writeGate = write
        h.control.stateGate = settlement
        h.model.setCustomSpeed(3250, for: 0, isFinal: true)
        await waitUntil { write.waiting == 1 }
        h.model.setCustomSpeed(3500, for: 0, isFinal: true)

        let firstReason = "Manual control stopped: target write failed."
        h.control.dropControl(reason: firstReason, cause: .hardware, duringTargetWrite: true)
        let nextWrite = Gate()
        h.control.writeGate = nextWrite
        write.open()
        await waitUntil { settlement.waiting == 1 }
        XCTAssertNil(h.model.notice)
        XCTAssertEqual(h.model.message?.text, firstReason)
        XCTAssertEqual(PreferencesCoder(store: h.store).loadIntent(), [0: .custom(rpm: 3500)])

        settlement.open()
        await waitUntil { nextWrite.waiting == 1 }
        let nextReason = "Manual control stopped: target could not be confirmed."
        h.control.dropControl(reason: nextReason, cause: .hardware, duringTargetWrite: true)
        nextWrite.open()
        await h.settle()
        await h.poll(2)
        XCTAssertEqual(h.control.targetCalls.map(\.rpm), [3250, 3500])
        XCTAssertEqual(h.model.notice, .reverted(reason: nextReason))
        XCTAssertNil(h.model.message)
        XCTAssertTrue(PreferencesCoder(store: h.store).loadIntent().isEmpty)
    }

    func testASecondHardwareRevertUpdatesTheNoticeWhenANewerSpeedSurvives() async {
        let h = Harness()
        await h.start()
        let reason = "Manual control stopped: target write failed."
        h.control.dropControl(reason: reason, cause: .hardware, duringTargetWrite: true)
        h.model.setCustomSpeed(3250, for: 1, isFinal: true)
        await h.settle()
        XCTAssertEqual(h.model.notice, .reverted(reason: reason))
        XCTAssertNil(h.model.message)

        let write = Gate()
        h.control.writeGate = write
        h.model.setCustomSpeed(3000, for: 0, isFinal: true)
        await waitUntil { write.waiting == 1 }
        h.model.setCustomSpeed(3500, for: 0, isFinal: true)
        let secondReason = "Manual control stopped: target could not be confirmed."
        h.control.dropControl(reason: secondReason, cause: .hardware, duringTargetWrite: true)
        write.open()
        await h.settle()

        XCTAssertEqual(h.model.suspendedIntent, [1: .custom(rpm: 3250)])
        XCTAssertEqual(h.control.forced, [0: 3500])
        XCTAssertEqual(h.model.notice, .reverted(reason: secondReason))
        XCTAssertNil(h.model.message)
    }

    func testAHardwareRevertReplacesOnlyAMessageAboutAnEarlierOne() async {
        let h = Harness()
        await h.start()
        h.model.show("Thermal couldn't change the login item.", kind: .error)
        h.control.dropControl(reason: "Manual control stopped: first.", cause: .hardware, duringTargetWrite: true)
        h.model.setCustomSpeed(3250, for: 1, isFinal: true)
        await h.settle()
        XCTAssertEqual(h.model.notice, .reverted(reason: "Manual control stopped: first."))
        XCTAssertEqual(h.model.message?.text, "Thermal couldn't change the login item.")

        // With a newer speed already picked, the failure is told in a message.
        h.model.dismissNotice()
        let write = Gate()
        h.control.writeGate = write
        h.model.setCustomSpeed(3000, for: 0, isFinal: true)
        await waitUntil { write.waiting == 1 }
        h.model.setCustomSpeed(3500, for: 0, isFinal: true)
        h.control.dropControl(reason: "Manual control stopped: second.", cause: .hardware, duringTargetWrite: true)
        write.open()
        await h.settle()
        XCTAssertEqual(h.model.message?.text, "Manual control stopped: second.")

        h.control.dropControl(reason: "Manual control stopped: third.", cause: .hardware, duringTargetWrite: true)
        h.model.setCustomSpeed(3600, for: 0, isFinal: true)
        await h.settle()
        XCTAssertEqual(h.model.notice, .reverted(reason: "Manual control stopped: third."))
        XCTAssertNil(h.model.message)
    }

    func testATripDuringTheWriteClearsTheSavedSpeedWithoutAnotherSnapshot() async {
        for quitting in [false, true] {
            let mac = SimulatedMac(seed: 1)
            let store = InMemoryPreferenceStore()
            seed(store, settings: AppSettings(restoreOnLaunch: true))
            let control = SimulatedControl(mac: mac)
            var config = ModelConfiguration()
            config.beginActivity = { {} }
            let model = AppModel(services: AppServices(fans: mac.hardware, temperatures: mac.hardware, control: control),
                                 store: store, loginItem: FakeLoginItem(), configuration: config)
            let ran = await MainThreadJobs.run(delaying: { _ in false }) {
                Task { await model.start() }
                await mac.time.advance(3) {}
                model.stopPolling()
                model.setCustomSpeed(3000, for: 0, isFinal: true)
                await mac.time.advance(3) {}
                XCTAssertEqual(mac.hardware.manual, [0: 3000])

                mac.hardware.duringHold = { mac.hardware.celsius["Tp01"] = 104 }
                mac.hardware.faults.eventsDuringHolds = 1
                model.setCustomSpeed(3250, for: 0, isFinal: true)
                if quitting { Task { await model.prepareForQuit() } }
                else { Task { await model.systemWillSleep() } }
                await mac.time.advance(8) {}
                XCTAssertEqual(mac.helper?.reverts.last?.cause, .thermal)
                XCTAssertTrue(mac.hardware.manual.isEmpty)
                XCTAssertEqual(model.notice, .thermalReverted)
                XCTAssertNil(model.message)
                XCTAssertTrue(PreferencesCoder(store: store).loadIntent().isEmpty)
                control.die()
            }
            XCTAssertTrue(ran)
        }
    }

    func testASpeedTheHeatTurnsDownIsOfferedAgainWhateverHappenedEarlier() async {
        for earlier in [nil, "earlier"] {
            let h = Harness()
            await h.start()
            if let earlier {
                h.model.setCustomSpeed(2400, for: 0, isFinal: true)
                await h.settle()
                h.control.dropControl(reason: "macOS took the fan.", id: earlier, cause: .hardware)
                await h.poll()
                h.model.applyPreset(.auto)
                await h.settle()
            }
            // It gets too hot with every fan on Auto, so there is nothing to revert.
            h.control.failsafe = true
            h.control.targetErrors = [0: .rejected("Too hot.")]
            h.model.setCustomSpeed(3250, for: 0, isFinal: true)
            await h.settle()
            XCTAssertEqual(h.model.suspendedIntent, [0: .custom(rpm: 3250)], earlier ?? "no revert")
            XCTAssertEqual(h.model.notice, .failsafe(hottestCelsius: 70), earlier ?? "no revert")

            h.control.failsafe = false
            h.control.targetErrors = [:]
            await h.poll()
            XCTAssertTrue(h.model.canRestoreSuspended, earlier ?? "no revert")
        }
    }

    func testInvalidAppSideRangeDoesNotHandBackKnownFullSpeedDuringTheLatch() async {
        let h = Harness()
        await h.start()
        h.model.applyPreset(.fullBlast)
        await h.settle()
        h.control.failsafe = true
        let fan = FakeFans.standard[0]
        h.fans.fans = [FanReading(index: fan.index, name: fan.name, currentRPM: fan.currentRPM,
                                  minRPM: 0, maxRPM: 0, targetRPM: nil, isForced: true), FakeFans.standard[1]]
        await h.poll()
        XCTAssertEqual(h.control.forced, [0: 5779, 1: 6241])
        XCTAssertEqual(h.model.mode(for: 0), .custom(rpm: 5779))
        XCTAssertEqual(PreferencesCoder(store: h.store).loadIntent(), [0: .custom(rpm: 5779), 1: .custom(rpm: 6241)])
        XCTAssertFalse(h.model.canRestoreSuspended)
    }

    func testQuittingAfterHearingARevertCannotRestoreTheEndedSpeedOnLaunch() async {
        let h = Harness()
        h.model.settings.restoreOnLaunch = true
        await h.start()
        h.model.setCustomSpeed(3250, for: 0, isFinal: true)
        await h.settle()
        h.fans.error = .hardwareUnavailable("Fan read failed")
        h.control.dropControl(reason: "Thermal trip", id: "thermal", cause: .thermal, failsafe: true)
        await h.poll()
        XCTAssertEqual(h.model.helperState?.lastAutomaticRevert?.id, "thermal")
        XCTAssertEqual(h.control.forced, [:])
        XCTAssertEqual(h.model.suspendedIntent, [0: .custom(rpm: 3250)])
        XCTAssertEqual(PreferencesCoder(store: h.store).loadIntent(), [:])
        await h.model.prepareForQuit()
        let next = Harness(store: h.store)
        await next.start()
        XCTAssertEqual(next.control.forced, [:])
        XCTAssertEqual(next.model.mode(for: 0), .auto)
        XCTAssertFalse(next.model.canRestoreSuspended)
    }

    func testAnOlderLatchWithoutARevertDoesNotDiscardAnAcceptedCurve() async {
        let h = Harness()
        await h.start()
        let curve = SensorCurve(sensor: .group(.cpu), minTempC: 50, maxTempC: 90)
        h.model.setSensorCurve(curve, for: 0, isFinal: true)
        await h.settle()

        let answer = Gate(), write = Gate()
        h.control.stateGate = answer
        h.control.writeGate = write
        h.control.dropControl(reason: nil, failsafe: true)
        h.temperatures.set("Tp02", 85)
        let poll = Task { await h.model.refresh() }
        await waitUntil { answer.waiting == 1 && write.waiting == 1 }
        XCTAssertEqual(answer.waiting, 1)
        XCTAssertEqual(write.waiting, 1)

        h.control.failsafe = false
        write.open()
        await waitUntil { h.control.forced[0] != nil }
        let accepted = h.control.forced
        XCTAssertFalse(accepted.isEmpty)
        answer.open()
        await poll.value
        await h.settle()

        XCTAssertEqual(h.control.forced, accepted)
        XCTAssertEqual(PreferencesCoder(store: h.store).loadIntent(), [0: .sensorBased(curve)])
        XCTAssertFalse(h.model.canRestoreSuspended)
    }

    func testARevertDeliveredDuringQuitStillUpdatesTheSavedChoices() async {
        let h = Harness()
        h.model.settings.restoreOnLaunch = true
        await h.start()
        h.model.setCustomSpeed(3250, for: 0, isFinal: true)
        await h.settle()

        let answer = Gate(), handBack = Gate()
        h.control.stateGate = answer
        h.control.writeGate = handBack
        h.control.dropControl(reason: "Firmware reclaimed control", cause: .hardware)
        let poll = Task { await h.model.refresh() }
        await waitUntil { answer.waiting == 1 }
        let quit = Task { await h.model.prepareForQuit() }
        await waitUntil { handBack.waiting == 1 }
        answer.open()
        await poll.value
        XCTAssertEqual(PreferencesCoder(store: h.store).loadIntent(), [:])

        handBack.open()
        await quit.value
        XCTAssertEqual(h.control.forced, [:])
        XCTAssertEqual(h.model.suspendedIntent, [0: .custom(rpm: 3250)])
    }

    func testASecondRevertsRefusalHasItsOwnCutoff() async {
        let h = Harness()
        await h.start()
        h.model.setCustomSpeed(3200, for: 0, isFinal: true)
        h.model.setCustomSpeed(6241, for: 1, isFinal: true)
        await h.settle()

        h.fans.error = .hardwareUnavailable("Fan read failed")
        h.control.dropControl(reason: "Earlier thermal trip", id: "first", cause: .thermal)
        await h.poll()
        XCTAssertEqual(h.model.helperState?.lastAutomaticRevert?.id, "first")

        // Before the previous reply is delivered, firmware reclaims a full-speed fan
        // that the helper could hold during a thermal cooldown.
        h.control.forced = [1: 6241]
        h.fans.error = nil
        let state = Gate()
        h.control.stateGate = state
        let poll = Task { await h.model.refresh() }
        await waitUntil { state.waiting == 1 }
        h.control.dropControl(reason: "Firmware reclaimed control", id: "second", cause: .hardware)

        let write = Gate()
        h.control.writeGate = write
        h.model.setCustomSpeed(3300, for: 0, isFinal: true)
        await waitUntil { write.waiting == 1 }
        h.model.setCustomSpeed(3600, for: 0, isFinal: true)
        // This instead gates the settlement snapshot; the first one overlapped the write.
        let settlement = Gate()
        h.control.stateGate = settlement
        write.open()
        await waitUntil { h.model.notice == .reverted(reason: "Firmware reclaimed control") }
        state.open()
        await poll.value
        await waitUntil { settlement.waiting == 1 }
        settlement.open()
        await h.settle()

        XCTAssertEqual(h.model.mode(for: 0), .custom(rpm: 3600))
        XCTAssertEqual(h.control.forced[0], 3600)
        XCTAssertEqual(PreferencesCoder(store: h.store).loadIntent(), [0: .custom(rpm: 3600)])
        XCTAssertEqual(h.model.suspendedIntent, [1: .custom(rpm: 6241)])
        XCTAssertTrue(h.model.canRestoreSuspended)
    }

    func testACurveAlreadyWaitingForTheSliderThrottleCannotOutrunAKnownRevert() async {
        let throttle = Gate()
        let h = Harness { config in
            config.now = { Date(timeIntervalSinceReferenceDate: 0) }
            config.sleeper = { seconds in
                if seconds < 1 { await throttle.wait() }
            }
        }
        await h.start()
        h.model.setSensorCurve(SensorCurve(sensor: .group(.cpu), minTempC: 50, maxTempC: 90),
                               for: 0, isFinal: true)
        await h.settle()
        h.control.clearCalls()
        let edited = SensorCurve(sensor: .group(.cpu), minTempC: 85, maxTempC: 100)
        h.model.setSensorCurve(edited, for: 0, isFinal: false)
        await waitUntil { throttle.waiting == 1 }
        XCTAssertEqual(throttle.waiting, 1)
        XCTAssertTrue(h.control.targetCalls.isEmpty)

        h.fans.error = .hardwareUnavailable("Fan read failed")
        h.control.dropControl(reason: "Thermal trip", id: "thermal", cause: .thermal, failsafe: true)
        await h.model.refresh()
        XCTAssertEqual(h.model.helperState?.lastAutomaticRevert?.id, "thermal")
        XCTAssertTrue(h.model.latestFans.isEmpty)
        XCTAssertFalse(h.model.isApplying(0), "the set-aside speed is no longer waiting to apply")

        h.control.dropControl(reason: nil)
        throttle.open()
        await h.settle()
        XCTAssertTrue(h.control.targetCalls.isEmpty)
        XCTAssertEqual(h.control.forced, [:])
        XCTAssertEqual(PreferencesCoder(store: h.store).loadIntent(), [:])
        XCTAssertEqual(h.model.suspendedIntent, [0: .sensorBased(edited)])
        XCTAssertTrue(h.model.canRestoreSuspended)
    }
}
