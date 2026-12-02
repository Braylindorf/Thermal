import XCTest
import FanControlCore
@testable import FanControlUI

/// What is shown while a temperature read is still on its way.
@MainActor
final class AwaitedTemperatureTests: XCTestCase {
    func testTheMenuBarKeepsItsTemperatureUntilTheFirstReadAfterWake() async {
        // The chosen sensor has a reading, or none.
        for (sensor, text) in [(SensorGroup.cpu, "66°"), (.storage, "—")] {
            let store = InMemoryPreferenceStore()
            seed(store, settings: AppSettings(readout: .temperature, unit: .celsius, menuBarSensor: .group(sensor)),
                 intent: [0: .custom(rpm: 3450)])
            let h = Harness(store: store)
            await h.start()
            XCTAssertEqual(h.model.menuBarText, text)
            await h.model.systemWillSleep()
            XCTAssertEqual(h.model.menuBarText, text)

            let read = HardwareReadGate()
            h.temperatures.readGate = read
            let wake = Task { await h.model.systemDidWake() }
            await waitUntil { read.waiting }
            XCTAssertEqual(h.model.menuBarPreviewText, text)
            // Restoring the speed updates the item before the temperatures are in.
            await waitUntil { h.model.menuBarStatus.manual }
            XCTAssertTrue(h.model.menuBarStatus.manual)
            XCTAssertEqual(h.model.menuBarText, text)
            XCTAssertEqual(h.model.menuBarPreviewText, text)

            h.temperatures.set("Tp02", 80)
            h.temperatures.readGate = nil
            read.open()
            await wake.value
            h.model.stopPolling()
            await h.settle()
            XCTAssertEqual(h.model.menuBarText, sensor == .cpu ? "80°" : "—")
        }
    }
}
