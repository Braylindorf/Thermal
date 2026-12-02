import XCTest
import FanControlCore
@testable import FanControlUI

/// Which of the user's choices are still in force after the helper has taken the fans back, and
/// what the app says about the ones that aren't.
@MainActor
final class RevertSurvivalTests: XCTestCase {
    private let curve = SensorCurve(sensor: .group(.cpu), minTempC: 50, maxTempC: 90)
    private let thermalReason = "Thermal failsafe: 104 °C (Tp02) is too hot to hold a fan below full speed. Available again under 85 °C."
    private let watchdogReason = "Client heartbeat timed out."

    private func holdingSilent() async -> Harness {
        let h = Harness()
        await h.start()
        h.model.applyPreset(.silent)
        await h.settle()
        h.control.clearCalls()
        return h
    }

    func testARevertSinceTheLastAnswerStopsACurveThatIsAlreadyAhead() async {
        let h = Harness()
        await h.start()
        h.model.setSensorCurve(curve, for: 0, isFinal: true)
        await h.settle()
        h.control.clearCalls()
        let answer = Gate()
        h.control.stateGate = answer
        h.temperatures.set("Tp02", 66.5)
        let earlier = Task { await h.model.refresh() }
        await waitUntil { answer.waiting == 1 && h.control.targetCalls.count == 1 && !h.model.isSending }
        XCTAssertEqual(answer.waiting, 1)
        XCTAssertEqual(h.control.targetCalls.count, 1, "the curve doesn't wait for the answer")

        h.control.dropControl(reason: watchdogReason, id: "watchdog", cause: .clientWentQuiet)
        h.temperatures.set("Tp02", 95)
        h.model.settings.readout = .temperature // asks for a reading, after any that is still running
        await waitUntil { h.control.targetCalls.last?.rpm == 5779 }
        XCTAssertEqual(h.control.targetCalls.map(\.rpm).last, 5779)
        await waitUntil(timeout: 0.1) { !h.control.forced.isEmpty }
        XCTAssertTrue(h.control.forced.isEmpty, "the helper turns it down")
        answer.open()
        await earlier.value
        await h.settle()

        XCTAssertTrue(h.control.forced.isEmpty)
        XCTAssertEqual(h.model.notice, .reverted(reason: watchdogReason))
        XCTAssertEqual(h.model.suspendedIntent, [0: .sensorBased(curve)])
        h.control.clearCalls()
        await h.poll(2)
        XCTAssertTrue(h.control.targetCalls.isEmpty)
    }

    func testRestartOnPollThatLosesSensorDoesNotResendTheOldCurveSpeed() async {
        let h = Harness()
        let temperatures = BlockingTemperatures()
        let model = AppModel(
            services: AppServices(fans: h.fans, temperatures: temperatures, control: h.control),
            store: h.store, loginItem: h.loginItem
        )
        await model.start()
        model.stopPolling()
        model.setSensorCurve(curve, for: 0, isFinal: true)
        await waitUntil { model.isIdle }
        XCTAssertTrue(model.isIdle)
        XCTAssertNotNil(h.control.forced[0])
        h.control.clearCalls()

        temperatures.blockNextRead()
        h.control.dropControl(reason: nil)
        let poll = Task { await model.refresh() }
        await waitUntil { temperatures.isBlocked && model.helperState?.forcedTargets.isEmpty == true }
        XCTAssertTrue(temperatures.isBlocked)
        XCTAssertEqual(model.helperState?.forcedTargets, [:])
        temperatures.finishWithoutReadings()
        await poll.value
        await waitUntil { model.isIdle }
        XCTAssertTrue(model.isIdle)

        XCTAssertEqual(h.control.targetCalls.map(\.rpm), [], "No curve speed can be calculated from this poll.")
        XCTAssertEqual(h.control.forced, [:])
        XCTAssertEqual(model.mode(for: 0), .sensorBased(curve))
    }

    func testFailsafeNoticeDismissesOnlyTheMessageForTheSpeedItSetsAside() async {
        for replaceMessage in [false, true] {
            let h = Harness()
            await h.start()
            let snapshot = Gate()
            h.control.stateGate = snapshot
            h.control.failsafe = true
            h.control.targetError = .rejected(thermalReason)
            h.model.setCustomSpeed(3250, for: 0, isFinal: true)
            await waitUntil { snapshot.waiting == 1 }
            XCTAssertEqual(h.model.message?.text, thermalReason)
            // A separate action can put up a message while the helper is answering.
            if replaceMessage { h.model.show("Couldn't change Launch at Login.", kind: .error) }
            let remainingMessage = replaceMessage ? h.model.message : nil

            snapshot.open()
            await h.settle()
            XCTAssertEqual(h.model.notice, .failsafe(hottestCelsius: 70))
            XCTAssertEqual(h.model.suspendedIntent, [0: .custom(rpm: 3250)])
            XCTAssertEqual(h.model.message, remainingMessage)

            h.control.failsafe = false
            await h.poll()
            XCTAssertEqual(h.model.notice, .cooled)
            XCTAssertEqual(h.model.message, remainingMessage)
        }
    }

    func testFullBlastSurvivesAThermalRevertThatCooledBeforeTheAnswer() async {
        let h = await holdingSilent()
        h.control.dropControl(reason: thermalReason, id: "thermal", cause: .thermal)
        h.model.applyPreset(.fullBlast)
        await h.settle()

        XCTAssertEqual(h.control.forced, [0: 5779, 1: 6241])
        XCTAssertNil(h.model.suspendedIntent)
    }

    func testFullBlastDoesNotOverrideAWatchdogRevertWhileThermalLatchIsActive() async {
        let h = Harness()
        await h.start()
        h.control.failsafe = true
        await h.poll()
        h.model.applyPreset(.fullBlast)
        await h.settle()
        XCTAssertEqual(h.control.forced, [0: 5779, 1: 6241])
        h.control.clearCalls()

        h.control.dropControl(reason: watchdogReason, id: "watchdog", cause: .clientWentQuiet, failsafe: true)
        h.model.applyPreset(.fullBlast)
        await h.settle()

        XCTAssertTrue(h.control.forced.isEmpty)
        XCTAssertEqual(h.model.notice, .reverted(reason: watchdogReason))
    }

    func testFullBlastSurvivesAThermalRevertWhenItsFirstWriteGetsNoAnswer() async {
        let h = await holdingSilent()
        h.control.dropControl(reason: thermalReason, id: "thermal", failsafe: true)
        h.control.nextTargetError = .helperUnreachable("The connection was lost.")
        h.model.applyPreset(.fullBlast)
        await h.settle()

        XCTAssertEqual(h.control.forced, [0: 5779, 1: 6241])
        XCTAssertNil(h.model.suspendedIntent)
    }

    func testHandingBackOtherSpeedsKeepsNewFullSpeedOnOneFan() async {
        let h = await holdingSilent()
        h.control.dropControl(reason: thermalReason, id: "thermal", failsafe: true)
        h.model.setCustomSpeed(5779, for: 0, isFinal: true)
        await h.settle()

        XCTAssertEqual(h.control.forced, [0: 5779])
        XCTAssertEqual(h.model.mode(for: 0), .custom(rpm: 5779))
        XCTAssertEqual(h.model.suspendedIntent, [1: .custom(rpm: 1200)])
    }

    func testAnActiveThermalRevertStillHandsBackReportedTargets() async {
        let h = await holdingSilent()
        let held = h.control.forced
        h.control.dropControl(reason: thermalReason, id: "thermal", failsafe: true)
        h.control.forced = held // The helper reports a revert before confirming cleanup.
        await h.poll(2)

        XCTAssertEqual(h.model.mode(for: 0), .auto)
        XCTAssertEqual(h.control.forced, [:])
        XCTAssertGreaterThan(h.control.count(.setAuto(0)), 0)
    }

    func testChangingOneFanAfterTheNoticeKeepsRestoreForTheOther() async {
        let h = await holdingSilent()
        h.control.dropControl(reason: watchdogReason, id: "watchdog", cause: .clientWentQuiet)
        await h.poll()
        XCTAssertTrue(h.model.canRestoreSuspended)
        h.model.setCustomSpeed(3600, for: 0, isFinal: true)
        await h.settle()

        XCTAssertTrue(h.model.canRestoreSuspended)
        h.model.restoreSuspendedSettings()
        await h.settle()
        XCTAssertEqual(h.control.forced, [0: 3600, 1: 1200])
    }

    func testFullBlastChosenAgainDuringTheFailsafeDoesNotHideAReclaimByMacOS() async {
        let h = Harness()
        await h.start()
        h.model.applyPreset(.silent)
        await h.settle()
        h.control.dropControl(reason: thermalReason, id: "thermal", failsafe: true)
        await h.poll()
        h.model.applyPreset(.fullBlast)
        await h.settle()
        XCTAssertEqual(h.control.forced, [0: 5779, 1: 6241])

        let reclaimed = "The SMC no longer confirmed the requested fan state."
        h.control.dropControl(reason: reclaimed, id: "reclaim", cause: .hardware, failsafe: true)
        h.model.applyPreset(.fullBlast)
        await h.settle()
        XCTAssertTrue(h.control.forced.isEmpty)
        XCTAssertEqual(h.model.notice, .reverted(reason: reclaimed))
        XCTAssertTrue(h.model.canRestoreSuspended, "full speed is available however hot the Mac is")

        h.model.restoreSuspendedSettings()
        await h.settle()
        await h.poll()
        XCTAssertEqual(h.control.forced, [0: 5779, 1: 6241])
        XCTAssertNil(h.model.notice)
    }

    func testChoosingAutoForOneStoppedFanKeepsRestoreForTheOther() async {
        let h = await holdingSilent()
        h.control.dropControl(reason: watchdogReason, id: "watchdog", cause: .clientWentQuiet)
        await h.poll()
        h.model.setMode(.auto, for: 0)
        await h.settle()
        XCTAssertEqual(h.model.notice, .reverted(reason: watchdogReason))
        h.model.restoreSuspendedSettings()
        await h.settle()
        XCTAssertEqual(h.control.forced, [1: 1200])
    }

    /// Giving up on a speed leaves it saved, which says nothing about the next one for that fan.
    func testASpeedTakenForHeatIsNoLongerSavedThoughAnEarlierOneWasKept() async {
        let h = Harness()
        await h.start()
        h.model.setCustomSpeed(3000, for: 0, isFinal: true)
        await h.settle()
        for _ in 0...h.model.config.maxReapplies {
            h.control.dropControl(reason: nil)
            await h.poll()
        }
        XCTAssertEqual(h.model.notice, .stoppedReapplying)
        XCTAssertEqual(PreferencesCoder(store: h.store).loadIntent(), [0: .custom(rpm: 3000)])

        h.model.setCustomSpeed(2000, for: 0, isFinal: false)
        await h.settle()
        h.control.dropControl(reason: thermalReason, failsafe: true)
        await h.poll()
        XCTAssertEqual(h.model.suspendedIntent, [0: .custom(rpm: 2000)])
        XCTAssertEqual(PreferencesCoder(store: h.store).loadIntent(), [:])
    }

    // MARK: Which answer told of a revert

    /// The answer to a poll is too old to say what is held once a write has overlapped it, but it
    /// was the first to tell of the revert.
    func testAChoiceMadeSinceThePollThatToldOfARevertStaysThoughItsWriteIsTurnedDown() async {
        let h = Harness()
        await h.start()
        h.model.setCustomSpeed(3250, for: 0, isFinal: true)
        h.model.setCustomSpeed(3000, for: 1, isFinal: true)
        await h.settle()
        h.control.dropControl(reason: watchdogReason, id: "watchdog", cause: .clientWentQuiet)
        let answer = Gate(), write = Gate()
        h.control.stateGate = answer
        h.control.writeGate = write
        let poll = Task { await h.model.refresh() }
        await waitUntil { answer.waiting == 1 }
        h.model.setCustomSpeed(3700, for: 0, isFinal: true)
        await waitUntil { write.waiting == 1 }
        answer.open()
        await poll.value
        XCTAssertEqual(h.model.mode(for: 0), .custom(rpm: 3700))
        write.open()
        await h.settle()

        XCTAssertEqual(h.control.forced, [0: 3700])
        XCTAssertEqual(h.model.suspendedIntent, [1: .custom(rpm: 3000)])
        XCTAssertEqual(PreferencesCoder(store: h.store).loadIntent(), [0: .custom(rpm: 3700)])
    }

    /// Full speed gets past a thermal revert, so the helper can still hold it after turning down the
    /// speed chosen next.
    func testASpeedTurnedDownForARevertItOutlivesReplacesTheFullSpeedStillHeld() async {
        let h = await holdingSilent()
        h.control.dropControl(reason: thermalReason, id: "thermal", cause: .thermal)
        h.control.forced = [0: 5779]
        let answer = Gate(), write = Gate()
        h.control.stateGate = answer
        h.control.writeGate = write
        let poll = Task { await h.model.refresh() }
        await waitUntil { answer.waiting == 1 }
        h.model.setCustomSpeed(3700, for: 0, isFinal: true)
        await waitUntil { write.waiting == 1 }
        answer.open()
        await poll.value
        write.open()
        await h.settle()

        XCTAssertEqual(h.control.forced, [0: 3700])
        XCTAssertEqual(h.model.mode(for: 0), .custom(rpm: 3700))
        XCTAssertEqual(h.control.targetCalls.map(\.rpm), [3700, 3700])
    }

    /// The refused write is the first answer to tell of the revert. The older poll cannot
    /// change its cutoff when it finally arrives.
    func testTheFirstAnswerSetsTheCutoffEvenWithAnOlderPollOutstanding() async {
        let h = await holdingSilent()
        h.control.dropControl(reason: watchdogReason, id: "watchdog", cause: .clientWentQuiet)
        let answer = Gate()
        h.control.stateGate = answer
        let poll = Task { await h.model.refresh() }
        await waitUntil { answer.waiting == 1 }
        h.model.applyPreset(.fullBlast)
        let full: [Int: FanMode] = [0: .custom(rpm: 5779), 1: .custom(rpm: 6241)]
        await waitUntil { h.model.suspendedIntent == full }
        XCTAssertEqual(h.control.targetCalls.map(\.rpm), [5779])
        XCTAssertEqual(h.model.suspendedIntent, full)
        XCTAssertEqual(PreferencesCoder(store: h.store).loadIntent(), [:])

        answer.open()
        await poll.value
        await h.settle()

        XCTAssertTrue(h.control.forced.isEmpty)
        XCTAssertTrue(h.model.canRestoreSuspended)
    }

    /// The helper forgets its reverts when it crashes. The app had already been told of this one.
    func testARevertTheAppWasToldOfIsRespectedThoughTheHelperCrashesBeforeItSaysSoAgain() async {
        let h = await holdingSilent()
        h.control.dropControl(reason: watchdogReason, id: "watchdog", cause: .clientWentQuiet)
        let answer = Gate(), write = Gate()
        h.control.stateGate = answer
        h.control.writeGate = write
        let poll = Task { await h.model.refresh() }
        await waitUntil { answer.waiting == 1 }
        h.model.setCustomSpeed(3700, for: 0, isFinal: true)
        await waitUntil { write.waiting == 1 }
        answer.open()
        await poll.value
        h.control.dropControl(reason: nil)
        write.open()
        await h.settle()

        XCTAssertEqual(h.control.forced, [0: 3700])
        XCTAssertEqual(h.model.suspendedIntent, [1: .custom(rpm: 1200)])
        XCTAssertEqual(h.model.notice, .reverted(reason: watchdogReason))
    }

    /// A write that failed for another reason told of no revert, so the request that follows it
    /// decides, whether the choice was made while the write was under way or after it.
    func testAWriteThatFailedForAnotherReasonDoesNotSpareTheChoicesMadeSince() async {
        for duringTheWrite in [true, false] {
            let h = Harness()
            await h.start()
            h.model.setCustomSpeed(3250, for: 1, isFinal: true)
            await h.settle()
            // The request after the write has to wait for this one's answer.
            let earlier = Gate(), write = Gate()
            h.control.stateGate = earlier
            let poll = Task { await h.model.refresh() }
            await waitUntil { earlier.waiting == 1 }
            h.control.writeGate = write
            h.control.nextTargetError = .rejected("The range is unreadable.")
            h.model.setCustomSpeed(3450, for: 0, isFinal: true)
            await waitUntil { write.waiting == 1 }

            let preset = SavedPreset(name: "Mixed", modes: [1: .custom(rpm: 3700)])
            if duringTheWrite { h.model.applySavedPreset(preset) }
            write.open()
            await waitUntil { h.model.message?.text == "The range is unreadable." }
            if !duringTheWrite { h.model.applySavedPreset(preset) }
            h.control.dropControl(reason: "macOS took fan 1.", id: "reclaim", cause: .hardware)
            earlier.open()
            await poll.value
            await h.settle()

            XCTAssertEqual(h.model.suspendedIntent, [1: .custom(rpm: 3700)], "during the write: \(duringTheWrite)")
            XCTAssertTrue(h.control.forced.isEmpty)
        }
    }

    /// The first request got no answer, so it told of nothing. The app then asked again.
    func testAChoiceMadeBeforeTheRequestThatWasAnsweredIsOver() async {
        let turn = Gate()
        let h = Harness { $0.holdThrottledSpeeds(at: turn) }
        await h.start()
        h.model.applyPreset(.silent)
        await h.settle()
        let lost = Gate()
        h.control.stateGate = lost
        h.control.nextStateError = .helperUnreachable("The request timed out.")
        let poll = Task { await h.model.refresh() }
        await waitUntil { lost.waiting == 1 }
        h.model.setCustomSpeed(3600, for: 0, isFinal: false) // waits its turn, so nothing overlaps the answer
        h.control.dropControl(reason: watchdogReason, id: "watchdog", cause: .clientWentQuiet)
        lost.open()
        await poll.value
        XCTAssertEqual(h.model.suspendedIntent, [0: .custom(rpm: 3600), 1: .custom(rpm: 1200)])
        turn.open()
        await h.settle()
        XCTAssertTrue(h.control.forced.isEmpty)
    }

    func testAnUnreachableHelperWhoseTargetsCannotBeReadLeavesTheSpeedOpen() async {
        let h = await holdingSilent()
        h.fans.fans = [FanReading(index: 0, name: "Left Fan", currentRPM: 1200, minRPM: 1200, maxRPM: 5779,
                                  targetRPM: nil, isForced: true), h.fans.fans[1]]
        h.control.installed = false
        h.control.statusOverride = .unreachable(reason: "Still unavailable.")
        await h.poll()
        XCTAssertEqual(h.model.status(for: h.model.fans[0]), .manual)
        XCTAssertEqual(h.model.status(for: h.model.fans[1]), .notApplied)
    }

    func testAnUnreachableHelperDoesNotTurnAStillForcedFanIntoAnAutomaticStatus() async {
        let h = await holdingSilent()
        let heldFan = FanReading(index: 0, name: "Left Fan", currentRPM: 1200, minRPM: 1200,
                                 maxRPM: 5779, targetRPM: 1200, isForced: true)
        h.fans.fans = [heldFan, h.fans.fans[1]]
        h.control.autoError = .helperUnreachable("The connection was lost.")
        h.control.installed = false // Makes the fake state read fail and consult status().
        h.control.statusOverride = .unreachable(reason: "Still unavailable.")
        h.model.applyPreset(.auto)
        await h.settle()

        XCTAssertFalse(h.model.controlAvailable)
        XCTAssertTrue(h.model.menuBarStatus.manual)
        XCTAssertEqual(h.model.status(for: h.model.fans[0]), .holding(rpm: 1200))
    }
}

private final class BlockingTemperatures: TemperatureMonitoring, @unchecked Sendable {
    private let source = FakeTemperatures()
    private let condition = NSCondition()
    private var blocked = false
    private var withhold = false
    private var noReadings = false

    var isBlocked: Bool { condition.withLock { blocked } }

    func blockNextRead() {
        condition.withLock { withhold = true }
    }

    func finishWithoutReadings() {
        condition.withLock {
            noReadings = true
            withhold = false
            condition.broadcast()
        }
    }

    func readTemperatures() -> [TemperatureReading] {
        condition.withLock {
            while withhold {
                blocked = true
                condition.wait()
            }
            return noReadings ? [] : source.readTemperatures()
        }
    }
}
