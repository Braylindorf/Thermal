import Observation
import XCTest
import FanControlCore
@testable import FanControlUI

@MainActor
final class SavedPresetUnreadableRangeTests: XCTestCase {
    private func withoutRange(_ fan: FanReading) -> FanReading {
        FanReading(index: fan.index, name: fan.name, currentRPM: fan.currentRPM, minRPM: 0, maxRPM: 0,
                   targetRPM: nil, isForced: fan.isForced)
    }

    func testAPresetThatNeedsAnUnreadableRangeChangesNothing() async {
        for mode in [FanMode.custom(rpm: 2400), .sensorBased(SensorCurve())] {
            let h = Harness()
            await h.start()
            h.model.setCustomSpeed(3250, for: 0, isFinal: true)
            await h.settle()
            // The other fan can still be read. A preset is applied as a whole or not at all.
            h.fans.fans[0] = withoutRange(FakeFans.standard[0])
            await h.poll()
            h.control.clearCalls()

            h.model.applySavedPreset(SavedPreset(name: "Both", modes: [0: mode, 1: .custom(rpm: 2400)]))
            XCTAssertNotNil(h.model.message, "the click must not seem to do nothing")
            await h.settle()
            XCTAssertEqual(h.model.intent, [0: .custom(rpm: 3250)])
            XCTAssertEqual(PreferencesCoder(store: h.store).loadIntent(), [0: .custom(rpm: 3250)])
            XCTAssertEqual(h.control.forced, [0: 3250])
            XCTAssertTrue(h.control.targetCalls.isEmpty)
        }
    }

    func testOnlyTheRangesAPresetNeedsMatter() async {
        let h = Harness()
        h.fans.fans[1] = withoutRange(FakeFans.standard[1])
        await h.start()
        // It leaves the unreadable fan on Auto, and names one this Mac doesn't have.
        h.model.applySavedPreset(SavedPreset(name: "Left", modes: [0: .custom(rpm: 2400), 1: .auto, 2: .custom(rpm: 2400)]))
        await h.settle()
        XCTAssertNil(h.model.message)
        XCTAssertEqual(h.model.intent, [0: .custom(rpm: 2400)])
        XCTAssertEqual(h.control.forced, [0: 2400])
    }
}

/// What is shown while a temperature read is still on its way.
@MainActor
final class AwaitedTemperatureTests: XCTestCase {
    private final class Flag: @unchecked Sendable { var isSet = false }

    /// Set as soon as something `body` read has changed, which is when SwiftUI draws it again.
    private func changeFlag(_ body: () -> Void) -> Flag {
        let flag = Flag()
        withObservationTracking(body) { flag.isSet = true }
        return flag
    }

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

    /// The panel opens before the first temperatures are in, and nothing else changes after that.
    func testACardAndItsPresetAreDrawnAgainWhenTheFirstReadLeavesACurveWithoutAReading() async {
        let curve = FanMode.sensorBased(SensorCurve(sensor: .group(.storage)))
        let preset = SavedPreset(name: "Storage", modes: [0: curve])
        let store = InMemoryPreferenceStore()
        seed(store, settings: AppSettings(savedPresets: [preset]), intent: [0: curve])
        let h = Harness(store: store)
        let read = HardwareReadGate()
        h.temperatures.readGate = read
        h.model.setPanelOpen(true)
        let start = Task { await h.start() }
        await waitUntil { read.waiting && h.model.helperState != nil }
        let fan = h.model.fans[0]
        XCTAssertEqual(h.model.status(for: fan), .curveStarting(sensor: "Storage"))
        XCTAssertNil(h.model.activeSavedPresetID)

        let card = changeFlag { _ = h.model.status(for: fan) }
        let chip = changeFlag { _ = h.model.activeSavedPresetID }
        h.temperatures.readGate = nil
        read.open()
        await start.value
        XCTAssertEqual(h.model.status(for: fan), .curveWithoutReading)
        XCTAssertEqual(h.model.activeSavedPresetID, preset.id)
        XCTAssertTrue(card.isSet)
        XCTAssertTrue(chip.isSet)
    }

    func testPollsThatLeaveACurveAsItWasDrawNothingAgain() async {
        let store = InMemoryPreferenceStore()
        seed(store, settings: AppSettings(readout: .temperature, unit: .celsius),
             intent: [0: .sensorBased(SensorCurve(sensor: .group(.storage))), 1: .sensorBased(SensorCurve())])
        let h = Harness(store: store)
        await h.start()
        await h.poll()
        XCTAssertEqual(h.model.curvesWithoutReading, [0])

        let curves = changeFlag { _ = h.model.curvesWithoutReading }
        let item = changeFlag { _ = h.model.menuBarStatus }
        h.temperatures.set("TB1T", 33)
        await h.poll(3)
        XCTAssertFalse(curves.isSet)
        XCTAssertFalse(item.isSet)

        h.temperatures.readings.removeAll { $0.group == .cpu }
        await h.poll()
        XCTAssertEqual(h.model.curvesWithoutReading, [0, 1])
        XCTAssertTrue(curves.isSet)
    }
}
