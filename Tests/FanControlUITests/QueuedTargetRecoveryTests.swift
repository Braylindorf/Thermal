import XCTest
import FanControlCore
@testable import FanControlUI

@MainActor
final class QueuedTargetRecoveryTests: XCTestCase {
    func testAnOutageDoesNotLoseAQueuedSpeedWhileAnEarlierSpeedSucceeds() async {
        let curve = SensorCurve(sensor: .group(.cpu), minTempC: 50, maxTempC: 90)
        for (mode, expected) in [(FanMode.custom(rpm: 3500), 3500), (.sensorBased(curve), 3025)] {
            let store = InMemoryPreferenceStore()
            seed(store, settings: AppSettings(readout: .temperature))
            let h = Harness(store: store)
            await h.start()
            let answer = Gate(), write = Gate()
            h.control.stateGate = answer
            h.control.nextStateError = .helperUnreachable("State request timed out.")
            h.control.statusOverride = .unreachable(reason: "Status request timed out.")
            let poll = Task { await h.model.refresh() }
            await waitUntil { answer.waiting == 1 }
            h.control.writeGate = write
            h.model.setCustomSpeed(3000, for: 0, isFinal: true)
            await waitUntil { write.waiting == 1 }
            h.model.setMode(mode, for: 0)
            XCTAssertEqual(h.model.mode(for: 0), mode)

            answer.open()
            await poll.value
            XCTAssertFalse(h.model.controlAvailable)
            write.open()
            await h.settle()
            XCTAssertEqual(h.control.targetCalls.map(\.rpm), [3000])
            XCTAssertEqual(h.control.forced[0], 3000)

            h.control.statusOverride = nil
            await h.poll(3)
            XCTAssertEqual(h.control.forced[0], expected)
            XCTAssertEqual(h.control.targetCalls.map(\.rpm), [3000, expected], "the lost update is sent once")
        }
    }

    func testAThrottledSpeedWaitsForTheHelperToReturn() async {
        let throttle = Gate()
        let h = Harness { $0.holdThrottledSpeeds(at: throttle) }
        await h.start()
        h.model.setCustomSpeed(3000, for: 0, isFinal: true)
        await h.settle()
        h.control.clearCalls()

        h.model.setCustomSpeed(3500, for: 0, isFinal: false)
        await waitUntil { throttle.waiting == 1 }
        h.control.nextStateError = .helperUnreachable("State request timed out.")
        h.control.statusOverride = .unreachable(reason: "Status request timed out.")
        await h.model.refresh()
        XCTAssertFalse(h.model.controlAvailable)
        throttle.open()
        await h.settle()
        XCTAssertTrue(h.control.targetCalls.isEmpty)
        XCTAssertEqual(h.control.forced[0], 3000)

        h.control.statusOverride = nil
        await h.poll()
        XCTAssertEqual(h.control.targetCalls.map(\.rpm), [3500])
        XCTAssertEqual(h.control.forced[0], 3500)
    }
}
