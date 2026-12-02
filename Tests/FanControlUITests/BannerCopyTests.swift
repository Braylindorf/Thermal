import XCTest
import FanControlCore
@testable import FanControlUI

@MainActor
final class BannerCopyTests: XCTestCase {
    func testFailsafeNoticeReflectsAFullSpeedCurveStillHeldByTheHelper() async {
        let h = Harness()
        await h.start()
        h.temperatures.set("Tp02", 95)
        let curve = SensorCurve(sensor: .group(.cpu), minTempC: 50, maxTempC: 90)
        h.model.setSensorCurve(curve, for: 0, isFinal: true)
        await h.settle()
        XCTAssertEqual(h.control.forced, [0: 5779])
        h.control.clearCalls()
        h.control.failsafe = true
        await h.poll(2)

        XCTAssertEqual(h.control.forced, [0: 5779], "the failsafe keeps maximum cooling")
        XCTAssertEqual(h.model.suspendedIntent, [0: .sensorBased(curve)])
        XCTAssertEqual(h.control.count(.setAuto(0)), 0)
        guard let notice = h.model.notice else { return XCTFail("Expected a failsafe notice") }
        XCTAssertTrue(NoticeBanner(model: h.model, notice: notice).content.body.contains("still held at full speed"))
    }

    func testSetupProgressTitleCoversApprovalAndVerification() {
        XCTAssertEqual(SetupCard.installingTitle, "Setting up fan control…")
    }
}
