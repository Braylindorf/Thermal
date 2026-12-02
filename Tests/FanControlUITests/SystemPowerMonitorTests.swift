import XCTest
import FanControlCore
@testable import FanControlUI

@MainActor
final class SystemPowerMonitorTests: XCTestCase {
    // Drive the callback handler directly with fake services. The tests never register for
    // system notifications or request that the Mac sleep.
    func testCancelledIdleSleepDoesNotInterruptControl() async {
        let h = Harness()
        await h.start()
        h.model.applyPreset(.silent)
        await h.settle()
        h.control.clearCalls()
        let monitor = SystemPowerMonitor(model: h.model)
        var acknowledgements = 0

        monitor.receive(.canSleep) { acknowledgements += 1 }
        monitor.receive(.willNotSleep) { acknowledgements += 1 }

        XCTAssertEqual(acknowledgements, 1)
        XCTAssertFalse(h.model.isAsleep)
        XCTAssertEqual(h.control.forced, [0: 1200, 1: 1200])
        XCTAssertEqual(h.control.count(.setAllAuto), 0)
    }

    func testCommittedIdleSleepLeavesTheIdleHelperAlone() async {
        let h = Harness()
        await h.start()
        h.control.clearCalls()
        let monitor = SystemPowerMonitor(model: h.model)
        var acknowledgements = 0
        monitor.receive(.willSleep) { acknowledgements += 1 }

        XCTAssertTrue(h.model.isAsleep)
        await waitUntil { acknowledgements == 1 }
        XCTAssertEqual(acknowledgements, 1)
        XCTAssertTrue(h.control.calls.isEmpty)
    }

    func testCommittedSleepWaitsForAnInFlightWriteAndThenConfirmedAuto() async {
        let h = Harness()
        await h.start()
        h.control.clearCalls()
        h.control.writeDelayNanoseconds = 100_000_000
        h.model.applyPreset(.silent)
        await waitUntil { h.control.count(.setTarget(0, 1200)) == 1 }
        let monitor = SystemPowerMonitor(model: h.model)
        var acknowledgements = 0

        monitor.receive(.willSleep) {
            XCTAssertTrue(h.control.forced.isEmpty)
            acknowledgements += 1
        }

        XCTAssertTrue(h.model.isAsleep)
        XCTAssertEqual(acknowledgements, 0)
        await waitUntil { h.control.count(.setAllAuto) == 1 }
        XCTAssertEqual(acknowledgements, 0)
        await waitUntil { acknowledgements == 1 }
        XCTAssertEqual(acknowledgements, 1)
        XCTAssertEqual(h.control.calls, [.setTarget(0, 1200), .setAllAuto])
    }

    func testDeadlineAcknowledgesOnceWhileHandBackContinues() async {
        let h = Harness()
        await h.start()
        h.model.applyPreset(.silent)
        await h.settle()
        h.control.clearCalls()
        h.control.writeDelayNanoseconds = 250_000_000
        let monitor = SystemPowerMonitor(model: h.model, deadline: 0.05)
        var acknowledgements = 0

        monitor.receive(.willSleep) {
            XCTAssertFalse(h.control.forced.isEmpty, "the helper is still holding the fans at the deadline")
            acknowledgements += 1
        }

        await waitUntil { acknowledgements == 1 }
        XCTAssertEqual(acknowledgements, 1)
        await waitUntil { h.control.disconnectCount == 1 }
        XCTAssertTrue(h.control.forced.isEmpty)
        XCTAssertEqual(acknowledgements, 1)
    }

    func testFailedHandBackClosesTheSessionAndUsesTheDeadline() async {
        let h = Harness()
        await h.start()
        h.model.applyPreset(.silent)
        await h.settle()
        h.control.clearCalls()
        h.control.autoError = .rejected("Auto could not be confirmed.")
        let monitor = SystemPowerMonitor(model: h.model, deadline: 0.15)
        var acknowledgedAt: Date?
        let started = Date()

        monitor.receive(.willSleep) { acknowledgedAt = Date() }
        await waitUntil { acknowledgedAt != nil }
        XCTAssertGreaterThanOrEqual(acknowledgedAt?.timeIntervalSince(started) ?? 0, 0.14)
        XCTAssertEqual(h.control.count(.setAllAuto), 1)
        XCTAssertEqual(h.control.disconnectCount, 1)
    }
}
