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

    func testAHealthyFanSuppliesTheSpeedReadoutWhenAnotherReadingIsBad() async {
        let store = InMemoryPreferenceStore()
        seed(store, settings: AppSettings(readout: .fanSpeed))
        let h = Harness(store: store)
        h.fans.fans = [
            FakeFans.standard[0],
            FanReading(index: 1, name: "Right Fan", currentRPM: .infinity, minRPM: 1200, maxRPM: 6241,
                       targetRPM: nil, isForced: false),
        ]
        await h.start()

        XCTAssertEqual(h.model.menuBarStatus.text, "1.5k")
        XCTAssertEqual(DetailsTogglePill(model: h.model, expanded: false, action: {}).fanSummary, "1,500 rpm")
        XCTAssertEqual(SettingsPage(model: h.model, back: {}).menuBarPreviewText, "1.5k")
    }

    func testTheDetailsButtonSaysWhenTheFansCannotBeRead() async {
        let h = Harness()
        h.fans.error = .hardwareUnavailable("Fan read failed.")
        await h.start()
        XCTAssertEqual(DetailsTogglePill(model: h.model, expanded: false, action: {}).fanSummary, "Fan speed unavailable")

        h.fans.error = nil
        h.fans.fans = []
        await h.poll()
        h.fans.error = .hardwareUnavailable("Fan read failed.")
        await h.poll()
        XCTAssertNil(DetailsTogglePill(model: h.model, expanded: false, action: {}).fanSummary, "this Mac has no fans")
    }

    func testRangeBarShowsNoEndsWithoutAUsableRange() {
        func bar(_ maximum: Double) -> RangeBar {
            RangeBar(fan: FanReading(index: 0, name: "Fan", currentRPM: 3000, minRPM: 0, maxRPM: maximum, targetRPM: nil, isForced: true))
        }
        XCTAssertEqual(bar(0).ends.lowest, "Min —")
        XCTAssertEqual(bar(0).ends.highest, "Max —")
        XCTAssertEqual(bar(6000).ends.lowest, "Min 0")
        XCTAssertEqual(bar(6000).ends.highest, "Max 6,000")
    }

    func testRangeBarDoesNotShowImplausibleReadingsAsFullSpeed() {
        let fan = FanReading(index: 0, name: "Fan", currentRPM: .infinity, minRPM: 1200, maxRPM: 5779,
                             targetRPM: nil, isForced: false)
        XCTAssertEqual(RangeBar(fan: fan).fraction, 0)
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
