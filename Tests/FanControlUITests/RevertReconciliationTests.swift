import XCTest
import FanControlCore
@testable import FanControlUI

private let curve = SensorCurve(sensor: .group(.cpu), minTempC: 50, maxTempC: 90)

/// The helper hands fans back on its own, at whatever moment: the app never drives them again
/// by itself, and says what happened.
@MainActor
final class RevertReconciliationTests: XCTestCase {
    private let reason = "Client heartbeat timed out."

    private func holding(_ mode: FanMode) async -> Harness {
        let h = Harness()
        await h.start()
        h.model.setMode(mode, for: 0)
        await h.settle()
        XCTAssertNotNil(h.control.forced[0])
        h.control.clearCalls()
        return h
    }

    private func assertRespected(_ h: Harness, _ mode: FanMode, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(h.control.forced.isEmpty, "macOS has every fan", file: file, line: line)
        XCTAssertEqual(h.model.notice, .reverted(reason: reason), file: file, line: line)
        XCTAssertEqual(h.model.suspendedIntent, [0: mode], file: file, line: line)
        XCTAssertEqual(h.model.mode(for: 0), .auto, file: file, line: line)
        XCTAssertNil(h.model.appliedRPM(for: 0), file: file, line: line)
    }

    func testACurveThatMovesBeforeTheHelperHasAnsweredIsTurnedDown() async {
        let h = await holding(.sensorBased(curve))
        h.control.dropControl(reason: reason, id: "timeout")
        let answer = Gate()
        h.control.stateGate = answer
        h.temperatures.set("Tp02", 95)
        let poll = Task { await h.model.refresh() }
        await waitUntil { answer.waiting == 1 && h.model.latestTemperatures.contains { $0.celsius == 95 } }
        await waitUntil { h.control.targetCalls.count == 1 }

        answer.open()
        await poll.value
        await h.settle()
        assertRespected(h, .sensorBased(curve))
        XCTAssertNil(h.model.message, "the notice says what happened")
        await h.poll(2)
        XCTAssertEqual(h.control.targetCalls.count, 1)
    }

    func testACurveFollowsTheTemperatureOnceTheHelperHasAnswered() async {
        let h = await holding(.sensorBased(curve))
        let answer = Gate()
        h.control.stateGate = answer
        h.temperatures.set("Tp02", 95)
        let poll = Task { await h.model.refresh() }
        await waitUntil { answer.waiting == 1 && h.model.latestTemperatures.contains { $0.celsius == 95 } }
        answer.open()
        await poll.value
        await h.settle()
        XCTAssertEqual(h.control.targetCalls.map(\.rpm), [5779], "from that same poll")

        // A helper quicker than the temperatures leaves the curve no further behind.
        h.temperatures.readDelay = 0.03
        h.temperatures.set("Tp02", 70)
        await h.poll()
        XCTAssertEqual(h.control.targetCalls.map(\.rpm), [5779, 3500])
    }

    /// The helper can act after its last answer and before the curve's next speed reaches it.
    func testARevertWhileACurvesSpeedIsOnItsWayIsRespected() async {
        let h = await holding(.sensorBased(curve))
        let write = Gate()
        h.control.writeGate = write
        h.temperatures.set("Tp02", 95)
        await h.model.refresh()
        await waitUntil { write.waiting == 1 }
        h.control.dropControl(reason: reason, id: "timeout")
        write.open()
        await h.settle()
        XCTAssertEqual(h.control.targetCalls.map(\.rpm), [5779])
        assertRespected(h, .sensorBased(curve))
        await h.poll(2)
        XCTAssertEqual(h.control.targetCalls.count, 1)
    }

    /// While the SMC won't confirm Auto, the helper reports the revert and the held speed together.
    func testARevertTheHelperHasNotFinishedIsRespectedAtOnce() async {
        for mode in [FanMode.custom(rpm: 3000), .sensorBased(curve)] {
            let h = await holding(mode)
            let held = h.control.forced
            h.control.dropControl(reason: reason, id: "timeout")
            h.control.forced = held
            h.control.autoError = .rejected("Could not confirm automatic control.")
            h.temperatures.set("Tp02", 95)
            await h.poll(2)
            XCTAssertEqual(h.model.notice, .reverted(reason: reason))
            XCTAssertEqual(h.model.status(for: h.model.fans[0]), .ramping(rpm: held[0]!, up: true), "which it still is")

            h.control.autoError = nil
            h.control.forced = [:]
            h.control.clearCalls()
            await h.poll(3)
            XCTAssertTrue(h.control.targetCalls.isEmpty, "the later loss is the same revert, not a new chance")
            assertRespected(h, mode)
        }
    }

    func testFullBlastChosenBeforeTheAppHeardOfAThermalRevertStays() async {
        let h = Harness()
        await h.start()
        h.model.applyPreset(.silent)
        await h.settle()
        h.control.dropControl(reason: "Too hot.", id: "thermal", failsafe: true)
        h.model.applyPreset(.fullBlast)
        await h.settle()
        await h.poll(3)
        XCTAssertEqual(h.control.forced, [0: 5779, 1: 6241])
        XCTAssertEqual(h.model.activePreset, .fullBlast)
        XCTAssertNil(h.model.notice)
        XCTAssertNil(h.model.suspendedIntent)

        // A later revert isn't the thermal one it was chosen through.
        h.control.clearCalls()
        h.control.dropControl(reason: reason, id: "timeout", cause: .clientWentQuiet, failsafe: true)
        await h.poll(3)
        XCTAssertTrue(h.control.targetCalls.isEmpty)
        XCTAssertEqual(h.model.suspendedIntent, [0: .custom(rpm: 5779), 1: .custom(rpm: 6241)])
    }

    func testAnActiveFailsafeOnlyConfirmsCooldownWithTheRevertItReported() async {
        for restarted in [false, true] {
            let h = await holding(.custom(rpm: 3250))
            h.control.dropControl(reason: "Thermal trip", id: "thermal", cause: .thermal, failsafe: true)
            await h.poll()
            XCTAssertEqual(h.model.notice, .failsafe(hottestCelsius: 70))

            if restarted { h.control.dropControl(reason: nil) }
            else { h.control.failsafe = false }
            await h.poll(2)

            XCTAssertEqual(h.model.notice, restarted ? .thermalReverted : .cooled)
            XCTAssertEqual(h.model.suspendedIntent, [0: .custom(rpm: 3250)])
            XCTAssertTrue(h.model.canRestoreSuspended)
        }
    }

    func testAFailsafeWithoutARevertDoesNotUseAnEarlierCooledTrip() async {
        let h = await holding(.custom(rpm: 3250))
        h.control.dropControl(reason: "Thermal trip", id: "thermal", cause: .thermal, failsafe: true)
        await h.poll()
        h.control.failsafe = false
        await h.poll()
        XCTAssertEqual(h.model.notice, .cooled)
        h.model.dismissNotice()

        // The next failsafe starts with every fan on Auto. The helper still remembers the old trip.
        h.control.failsafe = true
        h.model.setCustomSpeed(3500, for: 0, isFinal: true)
        await h.settle()
        XCTAssertEqual(h.model.notice, .failsafe(hottestCelsius: 70))
        XCTAssertEqual(h.model.helperState?.lastAutomaticRevert?.id, "thermal")

        h.control.dropControl(reason: nil)
        await h.poll()
        XCTAssertEqual(h.model.notice, .cooled)
    }

    func testTheMacHasCooledWhateverTheSameHelperRevertedMeanwhile() async {
        let h = await holding(.custom(rpm: 3250))
        h.control.dropControl(reason: "Thermal trip", cause: .thermal, failsafe: true)
        await h.poll()
        // Nothing is left of the user's choices for this one to end.
        h.control.dropControl(reason: "Fan 1 left manual control.", cause: .hardware, failsafe: true)
        await h.poll()
        XCTAssertEqual(h.model.notice, .failsafe(hottestCelsius: 70))

        h.control.failsafe = false
        await h.poll()
        XCTAssertEqual(h.model.notice, .cooled)
    }

    /// While the Mac sleeps, the helper leaves once it has cooled, and the next one knows of no trip.
    func testTheNoticeAfterASleepIsAboutTheHelperThatAnswersThen() async {
        for stillHot in [false, true] {
            let h = await holding(.custom(rpm: 3250))
            h.control.dropControl(reason: "Thermal trip", cause: .thermal, failsafe: true)
            await h.poll()
            await h.model.systemWillSleep()
            if !stillHot { h.control.dropControl(reason: nil) }
            await h.model.systemDidWake()
            await h.settle()
            XCTAssertEqual(h.model.notice, stillHot ? .failsafe(hottestCelsius: 70) : .cooled)
            guard stillHot else { continue }

            // That helper crashes, so the next one can't say whether the Mac has cooled.
            h.control.dropControl(reason: nil)
            await h.poll()
            XCTAssertEqual(h.model.notice, .thermalReverted)
        }
    }

    func testTheFirstSnapshotOfAThermalRevertDoesNotCountLostFullSpeedAsABenignLoss() async {
        let h = Harness { $0.maxReapplies = 0 }
        await h.start()
        h.model.setCustomSpeed(5779, for: 0, isFinal: true)
        h.model.setCustomSpeed(3000, for: 1, isFinal: true)
        await h.settle()

        h.control.dropControl(reason: "Too hot.", cause: .thermal, failsafe: true)
        await h.poll()

        XCTAssertEqual(h.control.forced, [0: 5779])
        XCTAssertEqual(h.model.suspendedIntent, [1: .custom(rpm: 3000)])
        XCTAssertEqual(h.model.notice, .failsafe(hottestCelsius: 70))
    }

    /// A thermal revert takes every fan, the one already at full speed included.
    func testTheLastFanPutToFullSpeedThroughAThermalRevertBringsTheOthersBackToFull() async {
        let h = Harness()
        await h.start()
        h.model.setCustomSpeed(5779, for: 0, isFinal: true)
        h.model.setCustomSpeed(3000, for: 1, isFinal: true)
        await h.settle()
        h.control.dropControl(reason: "Too hot.", id: "thermal", failsafe: true)
        h.model.setCustomSpeed(6241, for: 1, isFinal: true)
        await h.settle()
        await h.poll()
        XCTAssertEqual(h.control.forced, [0: 5779, 1: 6241])
        XCTAssertNil(h.model.notice)
    }

    func testRestoringSpeedsKeepsAFanChosenSinceTheyWereStopped() async {
        let h = await partlySuspended()
        h.model.restoreSuspendedSettings()
        await h.settle()
        XCTAssertEqual(h.control.forced, [0: 3600, 1: 1200])
    }

    func testASecondRevertKeepsBothSetsOfSpeedsAvailableForRestore() async {
        let h = await partlySuspended()
        h.control.dropControl(reason: reason, id: "second-timeout")
        await h.poll()
        XCTAssertEqual(h.model.suspendedIntent, [0: .custom(rpm: 3600), 1: .custom(rpm: 1200)])

        h.model.restoreSuspendedSettings()
        await h.settle()
        XCTAssertEqual(h.control.forced, [0: 3600, 1: 1200])
    }

    private func partlySuspended() async -> Harness {
        let h = Harness()
        await h.start()
        h.model.applyPreset(.fullBlast)
        await h.settle()
        h.control.clearCalls()
        let write = Gate(), answer = Gate()
        h.control.writeGate = write
        h.control.stateGate = answer
        h.control.nextTargetError = .rejected(reason)
        h.model.applyPreset(.silent)
        await waitUntil { write.waiting == 1 }
        h.control.dropControl(reason: reason, id: "timeout")
        write.open()
        await waitUntil { answer.waiting == 1 }
        h.model.setCustomSpeed(3600, for: 0, isFinal: true)
        answer.open()
        await h.settle()
        XCTAssertEqual(h.control.forced, [0: 3600])
        XCTAssertEqual(h.model.suspendedIntent, [1: .custom(rpm: 1200)])
        return h
    }
}
