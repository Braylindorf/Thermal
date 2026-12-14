import XCTest
import FanControlCore
@testable import FanControlUI

@MainActor
final class OverlappingControlTests: XCTestCase {
    func testAWriteDuringASlowReadGetsAFreshSnapshotWithoutAnotherPoll() async {
        let h = Harness()
        await h.start()
        let oldAnswer = Gate()
        h.control.stateGate = oldAnswer
        let poll = Task { await h.model.refresh() }
        await waitUntil { oldAnswer.waiting == 1 }

        let changedFan = FanReading(index: 0, name: "Left Fan", currentRPM: 3250, minRPM: 1200, maxRPM: 5779,
                                    targetRPM: 3250, isForced: true)
        h.fans.fans = [changedFan, FakeFans.standard[1]]
        h.model.setCustomSpeed(3250, for: 0, isFinal: true)
        await waitUntil { h.model.latestFans.first == changedFan && !h.model.isSending }

        h.control.forced = [:]
        oldAnswer.open()
        await poll.value
        await h.settle()
        XCTAssertEqual(h.control.forced, [0: 3250])
        XCTAssertEqual(h.control.targetCalls.map(\.rpm), [3250, 3250])
    }

    func testACancelledRequestCanBeRetriedWhenTheHelperAnswers() async {
        let h = Harness()
        await h.start()
        h.control.nextTargetError = .requestEnded
        h.model.setCustomSpeed(3250, for: 0, isFinal: true)
        await h.settle()

        XCTAssertEqual(h.control.targetCalls.map(\.rpm), [3250, 3250])
        XCTAssertEqual(h.control.forced, [0: 3250])
        XCTAssertNil(h.model.suspendedIntent)
    }

    func testASavedPresetReplacesASpeedThatIsStillOnItsWay() async {
        let h = Harness()
        await h.start()
        let write = Gate()
        h.control.writeGate = write
        h.model.setCustomSpeed(3250, for: 0, isFinal: true)
        await waitUntil { write.waiting == 1 }
        h.model.applySavedPreset(SavedPreset(name: "Full", modes: [0: .custom(rpm: 5779)]))
        write.open()
        await h.settle()
        XCTAssertEqual(h.control.forced, [0: 5779])
    }

    func testADragThatEndsWhileTheFansAreUnreadableIsSaved() async {
        let h = Harness()
        await h.start()
        h.model.setCustomSpeed(3250, for: 0, isFinal: false)
        await h.settle()
        h.fans.error = .hardwareUnavailable("Fan read failed.")
        await h.poll()
        h.model.setCustomSpeed(3250, for: 0, isFinal: true)
        XCTAssertEqual(PreferencesCoder(store: h.store).loadIntent(), [0: .custom(rpm: 3250)])
    }

    func testAnOlderRefusalDoesNotMarkTheNewerCurveFailed() async {
        let h = Harness()
        await h.start()
        let write = Gate()
        h.control.writeGate = write
        h.control.nextTargetError = .rejected("Speed rejected.")
        h.model.setCustomSpeed(3250, for: 0, isFinal: true)
        await waitUntil { write.waiting == 1 }
        h.temperatures.readings = []
        let curve = SensorCurve(sensor: .group(.cpu), minTempC: 50, maxTempC: 90)
        h.model.setSensorCurve(curve, for: 0, isFinal: true)
        write.open()
        await h.settle()

        XCTAssertFalse(h.model.failedFans.contains(0))
        XCTAssertEqual(h.model.status(for: h.model.fans[0]), .curveWithoutReading)
    }

    func testACurveWithoutAReadingIsNotNamedWhileItsFanCannotBeHandedBack() async {
        let h = Harness()
        await h.start()
        h.model.setSensorCurve(SensorCurve(sensor: .group(.cpu), minTempC: 50, maxTempC: 90), for: 0, isFinal: true)
        await h.settle()
        let held = h.control.forced[0] ?? 0
        XCTAssertEqual(h.model.status(for: h.model.fans[0]), .curve(sensor: "CPU", rpm: held))

        h.temperatures.readings = []
        h.control.autoError = .rejected("No.")
        await h.poll()
        XCTAssertEqual(h.control.forced[0], held)
        XCTAssertEqual(h.model.status(for: h.model.fans[0]), .ramping(rpm: held, up: true))
    }

    func testACurveIsNotNamedWhileTheHelperReturnsItsFanToAuto() async {
        let h = Harness()
        await h.start()
        h.model.setSensorCurve(SensorCurve(sensor: .group(.cpu), minTempC: 50, maxTempC: 90), for: 0, isFinal: true)
        await h.settle()
        let held = h.control.forced[0] ?? 0
        XCTAssertEqual(h.model.status(for: h.model.fans[0]), .curve(sensor: "CPU", rpm: held))

        h.control.recovering = true
        await h.poll()
        XCTAssertEqual(h.model.forcedTargets[0], held)
        XCTAssertEqual(h.model.status(for: h.model.fans[0]), .ramping(rpm: held, up: true))
    }

    func testAnOlderRefusalDoesNotClearTheNewerPendingPreset() async {
        let h = Harness()
        await h.start()
        let write = Gate(), answer = Gate()
        h.control.writeGate = write
        h.control.stateGate = answer
        h.control.nextTargetError = .rejected("Speed rejected.")
        h.model.applyPreset(.silent)
        await waitUntil { write.waiting == 1 }
        h.model.applyPreset(.fullBlast)
        write.open()
        await waitUntil { answer.waiting == 1 }

        XCTAssertEqual(h.model.applyingPreset, .fullBlast)
        XCTAssertEqual(h.control.targetCalls.map(\.rpm), [1200], "targets wait for the refusal check")
        answer.open()
        await h.settle()
        XCTAssertEqual(h.model.activePreset, .fullBlast)
        XCTAssertNil(h.model.applyingPreset)
        XCTAssertNil(h.model.notice)
    }

    func testARevertThatSetsNothingAsideLeavesNoHandBackNotice() async {
        let h = Harness()
        await h.start()
        let answer = Gate(), write = Gate()
        h.control.stateGate = answer
        h.control.writeGate = write
        h.model.applyPreset(.silent)
        await waitUntil { write.waiting == 1 }
        h.control.dropControl(reason: "The SMC reclaimed control.", id: "preflight")
        h.model.applyPreset(.fullBlast)
        write.open()
        await waitUntil { answer.waiting == 1 }
        answer.open()
        await h.settle()

        XCTAssertEqual(h.model.activePreset, .fullBlast)
        XCTAssertNil(h.model.suspendedIntent)
        XCTAssertNil(h.model.notice)
    }

    func testRefusalChecksAFreshSnapshotBeforeSendingQueuedTargets() async {
        let h = Harness()
        await h.start()
        let firstAnswer = Gate(), refusalAnswer = Gate(), write = Gate()
        h.control.stateGate = firstAnswer
        let poll = Task { await h.model.refresh() }
        await waitUntil { firstAnswer.waiting == 1 }

        h.control.writeGate = write
        h.control.nextTargetError = .rejected("The SMC reclaimed control.")
        h.model.applyPreset(.silent)
        await waitUntil { write.waiting == 1 }
        h.control.stateGate = refusalAnswer
        h.control.dropControl(reason: "The SMC reclaimed control.", id: "preflight")
        write.open()
        await waitUntil { h.model.message?.text == "The SMC reclaimed control." }
        XCTAssertEqual(h.control.stateCallCount, 1, "the older call is still the only one on the wire")
        firstAnswer.open()
        await poll.value

        await waitUntil { refusalAnswer.waiting == 1 }
        XCTAssertEqual(h.control.targetCalls.map(\.rpm), [1200])
        refusalAnswer.open()
        await h.settle()
        XCTAssertEqual(h.control.targetCalls.map(\.rpm), [1200])
        XCTAssertEqual(h.model.notice, .reverted(reason: "The SMC reclaimed control."))
    }
}
