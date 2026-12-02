import XCTest
import FanControlCore
@testable import FanHelperCore

/// What the app relies on to tell the helper's own decisions from a lost connection.
final class RevertReportTests: XCTestCase {
    func testARevertIsReportedBeforeItsCleanupIsDoneAndKeepsItsID() throws {
        let hardware = StubbornHardware()
        let controller = FanController(hardware: hardware, clock: { hardware.time })
        controller.start()
        XCTAssertEqual(try controller.setTarget(0, rpm: 3000), 3000)
        XCTAssertNil(controller.state().lastAutomaticRevert?.id)

        hardware.refusesAuto = true
        hardware.time = FanSafetyLimits.watchdogTimeout
        let unfinished = controller.state()
        XCTAssertEqual(unfinished.forcedTargets, [0: 3000], "still held, and reported as held")
        XCTAssertEqual(unfinished.lastAutomaticRevert?.reason, "Client heartbeat timed out.")
        XCTAssertNotNil(unfinished.lastAutomaticRevert?.id)
        XCTAssertThrowsError(try controller.setTarget(0, rpm: 4000), "no new speed until it is done") {
            XCTAssertEqual($0 as? FanControlError, .recoveryPending, "and not turned down for good")
        }

        hardware.refusesAuto = false
        controller.tick()
        let finished = controller.state()
        XCTAssertTrue(finished.forcedTargets.isEmpty)
        XCTAssertEqual(finished.lastAutomaticRevert?.id, unfinished.lastAutomaticRevert?.id, "the same revert, not another")
    }
}

private final class StubbornHardware: FanHardware {
    var time: TimeInterval = 0
    var refusesAuto = false
    private var target: Int?

    func count() throws -> Int { 1 }
    func ratedRange(_ index: Int) throws -> (min: Double, max: Double) { (1200, 5779) }
    func manualTarget(_ index: Int) throws -> Int? { target }
    func hold(_ index: Int, rpm: Int, checkSafety: (Int?) throws -> Void) throws { target = rpm }
    func setAuto(_ index: Int) throws -> Bool {
        if refusesAuto { throw FanControlError.rejected("The SMC would not return to Auto.") }
        defer { target = nil }
        return target != nil
    }
    func clearUnlock() throws -> Bool { false }
    func temperatureScan(including needed: Set<String>, countingMisses: Bool)
        -> (hottest: (key: String, celsius: Double)?, readings: [String: Double]) { (("Tp01", 60), ["Tp01": 60]) }
}
