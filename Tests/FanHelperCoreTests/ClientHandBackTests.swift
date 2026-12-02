import XCTest
import FanControlCore
@testable import FanHelperCore

final class ClientHandBackTests: XCTestCase {
    func testAllAutoOwnsTheHandBackEvenWhenTheLeaseHasExpired() throws {
        let hardware = ClientHardware()
        let controller = FanController(hardware: hardware, clock: { hardware.time })
        controller.start()
        _ = try controller.setTarget(0, rpm: 3000)
        hardware.time = FanSafetyLimits.watchdogTimeout

        try controller.setAllAuto()

        let state = controller.state()
        XCTAssertTrue(state.forcedTargets.isEmpty)
        XCTAssertNil(state.lastAutomaticRevert?.id)
    }

    func testAWatchdogTickStillReportsTheRevertAfterAnExplicitHandBack() throws {
        let hardware = ClientHardware()
        let controller = FanController(hardware: hardware, clock: { hardware.time })
        controller.start()
        _ = try controller.setTarget(0, rpm: 3000)
        hardware.time = FanSafetyLimits.watchdogTimeout

        controller.tick()
        try controller.setAllAuto()

        let state = controller.state()
        XCTAssertTrue(state.forcedTargets.isEmpty)
        XCTAssertEqual(state.lastAutomaticRevert?.reason, "Client heartbeat timed out.")
        XCTAssertNotNil(state.lastAutomaticRevert?.id)
    }

    func testCancelledHoldHandsBackWithoutReportingASafetyRevert() throws {
        let hardware = ClientHardware()
        let controller = FanController(hardware: hardware)
        controller.start()
        _ = try controller.setTarget(0, rpm: 3000)
        var cancelled = false
        hardware.duringHold = { cancelled = true }

        XCTAssertThrowsError(try controller.setTarget(0, rpm: 3500, cancelled: { cancelled }))

        let state = controller.state()
        XCTAssertTrue(state.forcedTargets.isEmpty, "the attempted write was cleaned up")
        XCTAssertNil(state.lastAutomaticRevert?.reason)
        XCTAssertNil(state.lastAutomaticRevert?.id)
    }

    func testRealHoldFailureIsReportedEvenIfTheClientAlsoGoesAway() {
        let hardware = ClientHardware()
        let controller = FanController(hardware: hardware)
        controller.start()
        var cancelled = false
        hardware.duringHold = {
            cancelled = true
            throw FanControlError.rejected("Hardware refused the speed.")
        }

        XCTAssertThrowsError(try controller.setTarget(0, rpm: 3500, cancelled: { cancelled }))

        let state = controller.state()
        XCTAssertTrue(state.forcedTargets.isEmpty)
        XCTAssertNotNil(state.lastAutomaticRevert?.id)
        XCTAssertTrue(state.lastAutomaticRevert?.reason.contains("Hardware refused the speed.") == true)
    }
}

private final class ClientHardware: FanHardware {
    var time: TimeInterval = 0
    var duringHold: () throws -> Void = {}
    private var target: Int?

    func count() throws -> Int { 1 }
    func ratedRange(_ index: Int) throws -> (min: Double, max: Double) { (1200, 5779) }
    func manualTarget(_ index: Int) throws -> Int? { target }
    func hold(_ index: Int, rpm: Int, checkSafety: (Int) throws -> Void) throws {
        target = rpm
        try duringHold()
        try checkSafety(5779)
    }
    func setAuto(_ index: Int) throws -> Bool {
        defer { target = nil }
        return target != nil
    }
    func clearUnlock() throws -> Bool { false }
    func temperatureScan(including needed: Set<String>, countingMisses: Bool)
        -> (hottest: (key: String, celsius: Double)?, readings: [String: Double]) { (("Tp01", 60), ["Tp01": 60]) }
}
