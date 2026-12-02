import AppKit
import XCTest
import FanControlCore
@testable import FanControlUI

@MainActor
final class MenuBarReadoutRegressionTests: XCTestCase {
    private func fanReading(_ fan: FanReading, rpm: Double) -> FanReading {
        FanReading(index: fan.index, name: fan.name, currentRPM: rpm, minRPM: fan.minRPM,
                   maxRPM: fan.maxRPM, targetRPM: fan.targetRPM, isForced: fan.isForced)
    }

    func testMissingSelectedSensorShowsPlaceholderInMenuBarAndPreview() async {
        let store = InMemoryPreferenceStore()
        seed(store, settings: AppSettings(readout: .temperature, unit: .celsius, menuBarSensor: .group(.battery)))
        let h = Harness(store: store)
        let settings = SettingsPage(model: h.model, back: {})
        XCTAssertNil(h.model.menuBarText)
        XCTAssertEqual(settings.menuBarPreviewText, "58°")

        await h.start()
        XCTAssertEqual(h.model.menuBarText, "31°")
        XCTAssertEqual(settings.menuBarPreviewText, h.model.menuBarText)

        h.temperatures.readings.removeAll { $0.group == .battery }
        await h.poll()
        XCTAssertNil(h.model.menuBarTemperatureReading())
        XCTAssertEqual(h.model.menuBarText, "—")
        XCTAssertEqual(settings.menuBarPreviewText, "—")

        h.temperatures.readings = []
        await h.poll()
        XCTAssertEqual(h.model.menuBarText, "—")
        XCTAssertEqual(settings.menuBarPreviewText, "—")
    }

    func testSensorPickerKeepsCurrentSelectionAndFiltersUnavailableGroupsAfterReading() async {
        let store = InMemoryPreferenceStore()
        seed(store, settings: AppSettings(readout: .temperature, menuBarSensor: .group(.battery)))
        let h = Harness(store: store)
        h.temperatures.readings.removeAll { $0.group == .battery }
        XCTAssertEqual(h.model.menuBarSensorChoices, MenuBarTemperatureSource.choices)

        await h.start()
        XCTAssertEqual(h.model.menuBarSensorChoices, [.hottest, .group(.cpu), .group(.gpu), .group(.battery)])

        h.model.settings.menuBarSensor = .group(.cpu)
        await h.settle()
        XCTAssertEqual(h.model.menuBarSensorChoices, [.hottest, .group(.cpu), .group(.gpu)])

        h.temperatures.readings = []
        await h.poll()
        XCTAssertEqual(h.model.menuBarSensorChoices, [.hottest, .group(.cpu)])
    }

    func testTemperaturePlaceholderDrawsInTheUsualReadoutWidth() throws {
        for (readout, normalText, missingText) in [
            (MenuBarReadout.temperature, "72°", "—"), (.both, "72° 1.6k", "— 1.6k")
        ] {
            var slot = ReadoutSlot()
            let now = ContinuousClock.now
            let normal = MenuBarImage.Key(manual: false, text: normalText, readout: readout, unit: .celsius)
            let normalMetrics = MenuBarImage.textMetrics(for: normal)
            let normalWidth = slot.width(actual: normalMetrics.actual, reserved: normalMetrics.reserved, now: now)
            let missing = MenuBarImage.Key(manual: false, text: missingText, readout: readout, unit: .celsius)
            let missingMetrics = MenuBarImage.textMetrics(for: missing)
            let missingWidth = slot.width(actual: missingMetrics.actual, reserved: missingMetrics.reserved, now: now)
            XCTAssertEqual(missingWidth, normalWidth)
            XCTAssertNil(slot.timeUntilShrink(now: now))

            let image = MenuBarImage.make(missing, textWidth: missingWidth, thickness: 22)
            XCTAssertEqual(image.size.width, MenuBarImage.itemWidth(textWidth: normalWidth))
            let tiff = try XCTUnwrap(image.tiffRepresentation)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: tiff))
            let scale = CGFloat(bitmap.pixelsWide) / image.size.width
            let start = Int((MenuBarImage.glyphWidth + MenuBarImage.spacing) * scale)
            let dash = MenuBarImage.Key(manual: false, text: "—", readout: .temperature, unit: .celsius)
            let end = start + Int(MenuBarImage.textMetrics(for: dash).actual * scale)
            XCTAssertTrue((start..<end).contains { x in
                (0..<bitmap.pixelsHigh).contains { y in
                    (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0
                }
            })
        }
    }

    func testSpokenReadoutTracksSourceModeAndDisplayedPrecision() async {
        let h = Harness()
        await h.start()
        h.model.settings.unit = .celsius
        h.model.settings.menuBarSensor = .group(.gpu)
        h.model.settings.readout = .both
        await h.settle()
        XCTAssertEqual(h.model.menuBarStatus.text, "55° 1.6k")
        XCTAssertEqual(h.model.menuBarStatus.spoken, "Fans on automatic, GPU temperature 55 degrees Celsius, fan speed 1.6 thousand RPM")

        let status = h.model.menuBarStatus
        h.temperatures.set("Tg01", 55.6)
        h.fans.fans[1] = fanReading(FakeFans.standard[1], rpm: 1620)
        await h.poll()
        XCTAssertEqual(h.model.menuBarStatus, status)
        XCTAssertEqual(SettingsPage(model: h.model, back: {}).menuBarPreviewText, status.text)

        h.model.settings.readout = .fanSpeed
        XCTAssertEqual(h.model.menuBarStatus.spoken, "Fans on automatic, fan speed 1.6 thousand RPM")

        h.fans.fans[1] = fanReading(FakeFans.standard[1], rpm: 1670)
        await h.poll()
        XCTAssertEqual(h.model.menuBarStatus.text, "1.7k")
        XCTAssertEqual(h.model.menuBarStatus.spoken, "Fans on automatic, fan speed 1.7 thousand RPM")

        h.model.settings.readout = .iconOnly
        XCTAssertEqual(h.model.menuBarStatus.spoken, "Fans on automatic")
    }

    func testSpokenReadoutReportsUnavailableReadings() async {
        let store = InMemoryPreferenceStore()
        seed(store, settings: AppSettings(readout: .both, unit: .celsius, menuBarSensor: .group(.battery)))
        let h = Harness(store: store)
        h.fans.fans = [fanReading(FakeFans.standard[0], rpm: .infinity)]
        h.temperatures.readings.removeAll { $0.group == .battery }
        await h.start()

        XCTAssertEqual(h.model.menuBarStatus.text, "— —")
        XCTAssertEqual(h.model.menuBarStatus.spoken, "Fans on automatic, Battery temperature unavailable, fan speed unavailable")
    }

    func testAFailedFanReadKeepsThePlaceForTheSpeed() async {
        for (readout, usual, missing) in [(MenuBarReadout.fanSpeed, "1.6k", "—"), (.both, "66° 1.6k", "66° —")] {
            let store = InMemoryPreferenceStore()
            seed(store, settings: AppSettings(readout: readout, unit: .celsius))
            let h = Harness(store: store)
            await h.start()
            XCTAssertEqual(h.model.menuBarText, usual)

            h.fans.error = .hardwareUnavailable("Fan read failed.")
            await h.poll()
            XCTAssertEqual(h.model.menuBarText, missing)
            XCTAssertEqual(h.model.menuBarPreviewText, missing)
            XCTAssertTrue(h.model.menuBarStatus.spoken.hasSuffix(", fan speed unavailable"), h.model.menuBarStatus.spoken)

            h.fans.error = nil
            await h.poll()
            XCTAssertEqual(h.model.menuBarText, usual)
        }
    }

    func testMenuBarReportsUnknownControlWhenNeitherSourceAnswers() async {
        let store = InMemoryPreferenceStore()
        seed(store, settings: AppSettings(readout: .fanSpeed))
        let h = Harness(store: store)
        await h.start()
        h.model.setCustomSpeed(3200, for: 0, isFinal: true)
        await h.settle()
        XCTAssertTrue(h.model.menuBarStatus.manual)

        h.fans.error = .hardwareUnavailable("Fan read failed.")
        await h.poll()
        XCTAssertEqual(h.model.menuBarStatus.spoken, "Fans under manual control, fan speed unavailable")
        XCTAssertTrue(h.model.menuBarStatus.manual)

        h.control.nextStateError = .helperUnreachable("The connection was lost.")
        h.control.statusOverride = .unreachable(reason: "The connection was lost.")
        await h.poll()
        XCTAssertEqual(h.model.menuBarStatus.spoken, "Fan control unknown, fan speed unavailable")
        XCTAssertFalse(h.model.menuBarStatus.manual, "the filled icon requires confirmed manual control")
    }

    func testTheFirstFanReadDecidesWhetherASpeedIsMissing() async {
        let store = InMemoryPreferenceStore()
        seed(store, settings: AppSettings(readout: .fanSpeed))
        let h = Harness(store: store)
        h.fans.error = .hardwareUnavailable("Fan read failed.")
        XCTAssertNil(h.model.menuBarText)
        XCTAssertEqual(h.model.menuBarPreviewText, "1.8k", "an example until then")
        await h.start()
        XCTAssertEqual(h.model.menuBarText, "—")
        XCTAssertEqual(h.model.menuBarPreviewText, "—")

        // It turns out to have none.
        h.fans.error = nil
        h.fans.fans = []
        await h.poll()
        XCTAssertNil(h.model.menuBarText)
        XCTAssertNil(h.model.menuBarPreviewText)
    }

    /// One failed poll doesn't give a MacBook Air fans.
    func testAFanlessMacStaysFanlessWhenAReadFails() async {
        let store = InMemoryPreferenceStore()
        seed(store, settings: AppSettings(readout: .fanSpeed), intent: [0: .custom(rpm: 3000)])
        let h = Harness(store: store)
        h.fans.fans = []
        await h.start()
        let status = h.model.menuBarStatus
        XCTAssertNil(status.text)

        h.fans.error = .hardwareUnavailable("Fan read failed.")
        await h.poll()
        XCTAssertTrue(h.model.isFanless)
        XCTAssertEqual(h.model.menuBarStatus, status)
        XCTAssertNil(h.model.menuBarPreviewText)
        XCTAssertEqual(h.model.pollInterval, h.model.config.backgroundInterval, "nothing to hurry for")

        h.fans.error = nil
        h.fans.fans = FakeFans.standard
        await h.poll()
        XCTAssertFalse(h.model.isFanless)
        XCTAssertEqual(h.model.menuBarText, "1.6k")
    }
}

final class PreferenceDecodingRegressionTests: XCTestCase {
    func testSavedCurvesUseValidatedBoundsAndKeepTheVersionOneJSONShape() throws {
        let store = InMemoryPreferenceStore()
        let coder = PreferencesCoder(store: store)
        let badCurve = #"""
        {"sensorBased":{"_0":{"sensor":{"group":{"_0":"cpu"}},"minTempC":200,"maxTempC":250}}}
        """#
        let shortCurve = #"""
        {"sensorBased":{"_0":{"sensor":{"hottest":{}},"minTempC":70,"maxTempC":71}}}
        """#
        store.set(Data("""
        {"0":\(badCurve),"1":\(shortCurve)}
        """.utf8), forKey: PreferencesCoder.intentKey)
        store.set(Data("""
        {"savedPresets":[{"id":"A7777777-7777-7777-7777-777777777777","name":"Curve","modes":{"0":\(badCurve)}}]}
        """.utf8), forKey: PreferencesCoder.settingsKey)

        let intent = coder.loadIntent()
        let clamped = FanMode.sensorBased(SensorCurve(sensor: .group(.cpu), minTempC: 95, maxTempC: 100))
        XCTAssertEqual(intent[0], clamped)
        XCTAssertEqual(intent[1], .sensorBased(SensorCurve(sensor: .hottest, minTempC: 70, maxTempC: 75)))
        XCTAssertEqual(coder.loadSettings().savedPresets.first?.modes[0], clamped)
        XCTAssertGreaterThan(try XCTUnwrap(intent[0]?.sensorCurve?.targetRPM(forCelsius: 98, fan: FakeFans.standard[0])), 1200)

        coder.save(intent)
        let encoded = try XCTUnwrap(store.data(forKey: PreferencesCoder.intentKey))
        let versionOne = Data(#"""
        {"0":{"sensorBased":{"_0":{"sensor":{"group":{"_0":"cpu"}},"minTempC":95,"maxTempC":100}}},
         "1":{"sensorBased":{"_0":{"sensor":{"hottest":{}},"minTempC":70,"maxTempC":75}}}}
        """#.utf8)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: encoded) as? NSDictionary,
                       try JSONSerialization.jsonObject(with: versionOne) as? NSDictionary)
    }

    func testOneDamagedPresetDoesNotEraseOtherPresetsOnSave() {
        let store = InMemoryPreferenceStore()
        let coder = PreferencesCoder(store: store)
        store.set(Data(#"""
        {"savedPresets":[
            {"id":"A1111111-1111-1111-1111-111111111111","name":"Quiet","modes":{"0":{"custom":{"rpm":1700}}}},
            {"id":"broken","name":"Bad ID","modes":{"0":{"auto":{}}}},
            {"id":"A2222222-2222-2222-2222-222222222222","name":"Bad mode","modes":{"0":{"invalid":{}}}},
            null,
            {"id":"A3333333-3333-3333-3333-333333333333","name":"Cool","modes":{"1":{"custom":{"rpm":4500}}}}
        ]}
        """#.utf8), forKey: PreferencesCoder.settingsKey)

        var settings = coder.loadSettings()
        XCTAssertEqual(settings.savedPresets.map(\.name), ["Quiet", "Cool"])
        XCTAssertEqual(settings.savedPresets.map(\.modes), [[0: .custom(rpm: 1700)], [1: .custom(rpm: 4500)]])
        settings.showAllSensors = true
        coder.save(settings)
        XCTAssertEqual(coder.loadSettings().savedPresets.map(\.name), ["Quiet", "Cool"])
    }

    func testOneDamagedModeDoesNotEraseOtherFansIntent() {
        let store = InMemoryPreferenceStore()
        store.set(Data(#"""
        {"0":{"custom":{"rpm":1700}},"1":{"invalid":{}},"2":null,"3":{"auto":{}},"bad index":{"auto":{}}}
        """#.utf8), forKey: PreferencesCoder.intentKey)
        XCTAssertEqual(PreferencesCoder(store: store).loadIntent(), [0: .custom(rpm: 1700), 3: .auto])
    }

    func testValidPresetsBeyondTheCreationLimitStillLoadInOrder() {
        let coder = PreferencesCoder(store: InMemoryPreferenceStore())
        let presets = (1...5).map { SavedPreset(name: "Preset \($0)", modes: [0: .custom(rpm: $0 * 1000)]) }
        coder.save(AppSettings(savedPresets: presets))
        XCTAssertEqual(coder.loadSettings().savedPresets, presets)
    }
}
