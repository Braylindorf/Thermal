import XCTest
import FanControlCore
@testable import FanControlUI

@MainActor
final class HardwareDisplayTests: XCTestCase {
    func testFixedStartsAtRatedMinimumWhenMeasuredSpeedIsImplausible() async {
        for reading in [Double.nan, .infinity, -.infinity, .greatestFiniteMagnitude] {
            let h = Harness()
            h.fans.fans = [FanReading(index: 0, name: "Fan", currentRPM: reading, minRPM: 1200.5, maxRPM: 5779,
                                     targetRPM: nil, isForced: false)]
            await h.start()
            h.model.beginCustom(for: 0)
            await h.settle()
            XCTAssertEqual(h.control.forced[0], 1201)
        }
    }

    func testBadHardwareNumbersDisplayAsUnavailable() {
        for reading in [Double.nan, .infinity, -.infinity, .greatestFiniteMagnitude] {
            XCTAssertEqual(Format.rpm(reading), "—")
            XCTAssertEqual(Format.rpmCompact(reading), "—")
            XCTAssertEqual(Format.temperature(reading, unit: .celsius), "—")
            XCTAssertEqual(Format.temperatureShort(reading, unit: .fahrenheit), "—")
            XCTAssertEqual(Format.temperatureSpoken(reading, unit: .fahrenheit), "Temperature unavailable")
            XCTAssertNil(AppModel.steadyDegrees(reading, previous: 65))
        }
    }
}
