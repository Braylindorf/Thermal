import AppKit
import SwiftUI
import XCTest
import FanControlCore
@testable import FanControlUI

@MainActor
final class CurveSensorChoicesTests: XCTestCase {
    private func reading(_ id: String, _ group: SensorGroup, known: Bool = true) -> TemperatureReading {
        TemperatureReading(id: id, name: "Sensor \(id)", group: group, celsius: 50, isWellKnown: known)
    }

    func testGroupsTheMacDoesNotHaveAreLeftOut() {
        let desktop = [reading("Tp01", .cpu), reading("Tg01", .gpu), reading("TH0a", .storage), reading("Tx", .other, known: false)]
        let choices = CurveSensorChoices(readings: desktop, selected: .group(.cpu))
        XCTAssertEqual(choices.groups, [.group(.cpu), .group(.gpu), .group(.storage), .hottest])
        XCTAssertEqual(choices.sensors.map(\.displayName), ["Sensor Tp01", "Sensor Tg01", "Sensor TH0a"])
    }

    func testTheChosenSensorStaysInTheListWhenItIsAbsent() {
        let desktop = [reading("Tp01", .cpu)]
        XCTAssertEqual(CurveSensorChoices(readings: desktop, selected: .group(.battery)).groups,
                       [.group(.cpu), .group(.battery), .hottest])
        XCTAssertEqual(CurveSensorChoices(readings: desktop, selected: .group(.memory)).groups,
                       [.group(.cpu), .hottest, .group(.memory)])

        let gone = CurveSensor.sensor(id: "TB1T", name: "Battery 1")
        XCTAssertEqual(CurveSensorChoices(readings: desktop, selected: gone).sensors.last, gone)

        // Saved under an older name: the same sensor, listed once, as it was saved.
        let renamed = CurveSensor.sensor(id: "Tp01", name: "CPU Core 1")
        XCTAssertEqual(CurveSensorChoices(readings: desktop, selected: renamed).sensors, [renamed])
    }

    func testTheWholeListShowsUntilThereAreReadingsToGoBy() {
        let choices = CurveSensorChoices(readings: [], selected: .hottest)
        XCTAssertEqual(choices.groups, CurveSensor.defaultGroupChoices)
        XCTAssertTrue(choices.sensors.isEmpty)
    }
}

/// What the sliders do with a value, without the sliders.
@MainActor
final class SliderEditTests: XCTestCase {
    private func saved(_ h: Harness) -> FanMode? { PreferencesCoder(store: h.store).loadIntent()[0] }

    func testReleasingCommitsTheCurveInForceNotTheOneTheCardWasDrawnWith() async {
        let h = Harness()
        await h.start()
        h.model.setSensorCurve(SensorCurve(sensor: .group(.cpu), minTempC: 50, maxTempC: 90), for: 0, isFinal: true)
        await h.settle()
        h.model.editSensorCurve(for: 0, isFinal: false) { $0.setStart(60) }
        XCTAssertEqual(saved(h)?.sensorCurve?.minTempC, 50, "a drag isn't saved until it ends")
        h.model.editSensorCurve(for: 0, isFinal: true)
        XCTAssertEqual(saved(h)?.sensorCurve?.minTempC, 60)
        await h.settle()
    }

    func testTheThresholdsPushEachOther() {
        var curve = SensorCurve(sensor: .hottest, minTempC: 50, maxTempC: 90)
        curve.setStart(88.4)
        XCTAssertEqual([curve.minTempC, curve.maxTempC], [88, 93])
        curve.setFull(60)
        XCTAssertEqual([curve.minTempC, curve.maxTempC], [55, 60])
        curve.setStart(99)
        XCTAssertEqual([curve.minTempC, curve.maxTempC], [95, 100])
        curve.setFull(20)
        XCTAssertEqual([curve.minTempC, curve.maxTempC], [30, 35])
    }

    func testADragThatOutlivesItsModeChangesNothing() async {
        let curve = SensorCurve(sensor: .group(.cpu), minTempC: 50, maxTempC: 90)
        for mode in [FanMode.custom(rpm: 3000), .sensorBased(curve)] {
            let h = Harness()
            await h.start()
            h.model.setMode(mode, for: 0)
            await h.settle()
            await h.model.refresh()
            h.control.dropControl(reason: "The helper took it back.")
            await h.model.refresh()
            await h.settle()
            h.control.clearCalls()

            for isFinal in [false, true] {
                h.model.editCustomSpeed(for: 0, isFinal: isFinal) { $0 + 500 }
                h.model.editSensorCurve(for: 0, isFinal: isFinal) { $0.setStart(40) }
            }
            await h.settle()
            XCTAssertEqual(h.model.mode(for: 0), .auto)
            XCTAssertNotNil(h.model.notice, "the notice, and with it Restore My Speeds, stays")
            XCTAssertTrue(h.control.targetCalls.isEmpty)
        }
    }
}

/// The real controls, in a window that is never put on screen, worked through the same
/// accessibility actions VoiceOver uses. Setting a slider's value runs its editing callbacks
/// with no redraw in between, exactly like a click on the track.
@MainActor
final class CurveControlTests: XCTestCase {
    private var window: NSWindow?

    override func tearDown() async throws {
        Self.setAssistiveTree(false)
        window = nil
    }

    private static func setAssistiveTree(_ on: Bool) {
        NSApplication.shared.perform(NSSelectorFromString("setAccessibilityEnhancedUserInterface:"), with: on ? NSNumber(value: true) : nil)
    }

    private func findSliders(in view: some View) async throws -> [NSObject] {
        guard #available(macOS 26.0, *),
              NSApplication.shared.responds(to: NSSelectorFromString("setAccessibilityEnhancedUserInterface:")) else {
            throw XCTSkip("SwiftUI's sliders can't be driven offscreen here")
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 240), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view)
        window.contentView = host
        self.window = window
        host.layoutSubtreeIfNeeded()
        Self.setAssistiveTree(true)
        try await Task.sleep(for: .milliseconds(150))
        var found: [NSObject] = []
        func visit(_ element: Any, depth: Int) {
            guard let element = element as? NSObject, depth < 12 else { return }
            if element.value(forKey: "accessibilityRole") as? String == NSAccessibility.Role.slider.rawValue { found.append(element) }
            for child in element.value(forKey: "accessibilityChildren") as? [Any] ?? [] { visit(child, depth: depth + 1) }
        }
        visit(host, depth: 0)
        if found.isEmpty { throw XCTSkip("No accessibility tree offscreen here") }
        return found
    }

    private func set(_ slider: NSObject, to value: Double) {
        slider.perform(NSSelectorFromString("setAccessibilityValue:"), with: NSNumber(value: value))
    }

    private func saved(_ h: Harness) -> FanMode? { PreferencesCoder(store: h.store).loadIntent()[0] }

    private func curveHarness() async -> Harness {
        let h = Harness()
        await h.start()
        h.model.setSensorCurve(SensorCurve(sensor: .group(.cpu), minTempC: 50, maxTempC: 90), for: 0, isFinal: true)
        await h.settle()
        return h
    }

    private struct Card: View {
        let model: AppModel
        var body: some View {
            if let curve = model.mode(for: 0).sensorCurve {
                CurveControl(model: model, fan: model.fans[0], curve: curve)
            } else if model.mode(for: 0).isFixed {
                SpeedControl(model: model, fan: model.fans[0])
            }
        }
    }

    func testAClickOnTheTrackKeepsTheNewThreshold() async throws {
        let h = await curveHarness()
        let sliders = try await findSliders(in: Card(model: h.model))
        XCTAssertEqual(sliders.count, 2)

        set(sliders[0], to: 60)
        XCTAssertEqual(h.model.mode(for: 0).sensorCurve?.minTempC, 60, "release doesn't put the old value back")
        XCTAssertEqual(saved(h)?.sensorCurve?.minTempC, 60)
        set(sliders[1], to: 80)
        XCTAssertEqual(h.model.mode(for: 0).sensorCurve, SensorCurve(sensor: .group(.cpu), minTempC: 60, maxTempC: 80))
        XCTAssertEqual(saved(h), h.model.mode(for: 0))
        await h.settle()
    }

    func testAVoiceOverStepMovesOneDegreeOnceAndIsSaved() async throws {
        let h = await curveHarness()
        let sliders = try await findSliders(in: Card(model: h.model))
        let up = NSSelectorFromString("accessibilityPerformIncrement"), down = NSSelectorFromString("accessibilityPerformDecrement")
        sliders[0].perform(up)
        XCTAssertEqual(h.model.mode(for: 0).sensorCurve?.minTempC, 51)
        sliders[0].perform(up)
        XCTAssertEqual(h.model.mode(for: 0).sensorCurve?.minTempC, 52, "steps add up even before a redraw")
        XCTAssertEqual(saved(h)?.sensorCurve?.minTempC, 52)
        sliders[1].perform(down)
        XCTAssertEqual(saved(h)?.sensorCurve?.maxTempC, 89)
        await h.settle()
    }

    func testAVoiceOverStepOnTheSpeedMovesOnceAndIsSaved() async throws {
        let h = Harness()
        await h.start()
        h.model.setCustomSpeed(3000, for: 0, isFinal: true)
        await h.settle()
        let slider = try await findSliders(in: Card(model: h.model))[0]
        slider.perform(NSSelectorFromString("accessibilityPerformIncrement"))
        XCTAssertEqual(h.model.mode(for: 0), .custom(rpm: 3100))
        XCTAssertEqual(saved(h), .custom(rpm: 3100))
        await h.settle()
    }
}
