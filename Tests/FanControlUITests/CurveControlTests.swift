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

/// Everything the speed slider and curve graph edits do, called the way SwiftUI calls them.
@MainActor
final class CardSliderTests: XCTestCase {
    private func saved(_ h: Harness) -> FanMode? { PreferencesCoder(store: h.store).loadIntent()[0] }

    private func card(_ mode: FanMode) async -> Harness {
        let h = Harness()
        await h.start()
        h.model.setMode(mode, for: 0)
        await h.settle()
        return h
    }

    func testMultiPointCurveInterpolationAndClamping() {
        let fan = FanReading(index: 0, name: "Fan", currentRPM: 1500, minRPM: 1200, maxRPM: 5200, targetRPM: nil, isForced: false)
        let curve = SensorCurve(sensor: .group(.cpu), points: [
            CurvePoint(tempC: 40, speedFraction: 0.10),
            CurvePoint(tempC: 70, speedFraction: 0.40),
            CurvePoint(tempC: 90, speedFraction: 1.00),
        ])

        XCTAssertEqual(curve.targetRPM(forCelsius: 30, fan: fan), 1600, "below first point holds floor speed")
        XCTAssertEqual(curve.targetRPM(forCelsius: 40, fan: fan), 1600)
        XCTAssertEqual(curve.targetRPM(forCelsius: 55, fan: fan), 2200, "midpoint of first segment (25%)")
        XCTAssertEqual(curve.targetRPM(forCelsius: 70, fan: fan), 2800, "exact knee point (40%)")
        XCTAssertEqual(curve.targetRPM(forCelsius: 80, fan: fan), 4000, "midpoint of second segment (70%)")
        XCTAssertEqual(curve.targetRPM(forCelsius: 90, fan: fan), 5200)
        XCTAssertEqual(curve.targetRPM(forCelsius: 105, fan: fan), 5200, "above last point holds ceiling speed")
    }

    func testMovingPointPushesNeighborsInTemperatureAndSpeed() {
        var curve = SensorCurve.recommended(sensor: .group(.cpu))
        // Default: (45, 0.0), (70, 0.35), (88, 1.0)
        curve.movePoint(at: 1, tempC: 86, speedFraction: 0.50)
        XCTAssertEqual(curve.points[1], CurvePoint(tempC: 86, speedFraction: 0.50))
        XCTAssertEqual(curve.points[2], CurvePoint(tempC: 91, speedFraction: 1.00), "pushes hotter point up by 5°C")

        // Raising point 0's speed above point 1 pushes point 1 up to preserve monotonic cooling.
        curve.movePoint(at: 0, tempC: 45, speedFraction: 0.70)
        XCTAssertEqual(curve.points[0].speedFraction, 0.70)
        XCTAssertEqual(curve.points[1].speedFraction, 0.70)
        XCTAssertEqual(curve.points[2].speedFraction, 1.00)

        // Lowering point 2's speed below point 1 pulls cooler points down smoothly.
        curve.movePoint(at: 2, tempC: 91, speedFraction: 0.60)
        XCTAssertEqual(curve.points.map(\.speedFraction), [0.60, 0.60, 0.60])
    }

    func testAddAndRemovePointsRespectBoundsAndMinimumSpan() {
        var curve = SensorCurve(sensor: .group(.cpu), minTempC: 40, maxTempC: 90)
        XCTAssertEqual(curve.points.count, 2)
        XCTAssertFalse(curve.removePoint(at: 0), "cannot drop below 2 points")

        // Adding with nil speed snaps onto the existing line.
        let inserted = curve.addPoint(tempC: 65)
        XCTAssertEqual(inserted, 1)
        XCTAssertEqual(curve.points[1], CurvePoint(tempC: 65, speedFraction: 0.50))

        // Add up to maxPoints (5), then refuse a 6th.
        XCTAssertNotNil(curve.addPoint(tempC: 52, speedFraction: 0.20))
        XCTAssertNotNil(curve.addPoint(tempC: 78, speedFraction: 0.75))
        XCTAssertEqual(curve.points.count, SensorCurve.maxPoints)
        XCTAssertNil(curve.addPoint(tempC: 32, speedFraction: 0.0), "cannot exceed maxPoints")

        // Remove middle point cleanly.
        XCTAssertTrue(curve.removePoint(at: 2))
        XCTAssertEqual(curve.points.count, 4)

        // Cannot insert between two points that are too close (< 2 * minimumSpanC).
        var tight = SensorCurve(sensor: .hottest, minTempC: 50, maxTempC: 58)
        XCTAssertNil(tight.addPoint(tempC: 54))
    }

    func testMultiPointCurveRoundTripsAndDecodesLegacyFormat() throws {
        let multi = SensorCurve.recommended(sensor: .group(.gpu))
        let encoded = try JSONEncoder().encode(multi)
        let decoded = try JSONDecoder().decode(SensorCurve.self, from: encoded)
        XCTAssertEqual(decoded, multi)

        let legacyJSON = Data(#"{"sensor":{"group":{"_0":"cpu"}},"minTempC":50,"maxTempC":85}"#.utf8)
        let legacy = try JSONDecoder().decode(SensorCurve.self, from: legacyJSON)
        XCTAssertEqual(legacy, SensorCurve(sensor: .group(.cpu), minTempC: 50, maxTempC: 85))
        XCTAssertEqual(legacy.points, [CurvePoint(tempC: 50, speedFraction: 0), CurvePoint(tempC: 85, speedFraction: 1)])
    }

    func testCurveGraphGeometryRoundTripsAndHitTests() {
        let geom = CurveGraphGeometry(plotRect: CGRect(x: 10, y: 20, width: 280, height: 100))
        let pt = CurvePoint(tempC: 65, speedFraction: 0.40)
        let pos = geom.point(for: pt)
        XCTAssertEqual(pos.x, 150, accuracy: 0.01)
        XCTAssertEqual(pos.y, 80, accuracy: 0.01)
        XCTAssertEqual(geom.tempC(forX: pos.x), 65)
        XCTAssertEqual(geom.fraction(forY: pos.y), 0.40)

        let curve = SensorCurve.recommended()
        let midPos = geom.point(for: curve.points[1])
        XCTAssertEqual(geom.nearestPointIndex(to: CGPoint(x: midPos.x + 8, y: midPos.y - 6), in: curve.points), 1)
        XCTAssertNil(geom.nearestPointIndex(to: CGPoint(x: 10, y: 20), in: curve.points, hitRadius: 12))
    }

    func testDraggingCurvePointAppliesLiveAndCommitsOnRelease() async {
        let curve = SensorCurve.recommended(sensor: .group(.cpu))
        let h = await card(.sensorBased(curve))

        h.model.editSensorCurve(for: 0, isFinal: false) { $0.movePoint(at: 1, tempC: 66, speedFraction: 0.55) }
        XCTAssertEqual(h.model.mode(for: 0).sensorCurve?.points[1], CurvePoint(tempC: 66, speedFraction: 0.55))
        XCTAssertEqual(saved(h), .sensorBased(curve), "not persisted until drag ends")

        h.model.editSensorCurve(for: 0, isFinal: true)
        XCTAssertEqual(saved(h)?.sensorCurve?.points[1], CurvePoint(tempC: 66, speedFraction: 0.55))
        await h.settle()
    }

    func testASpeedSavedOutsideTheRatedRangeStepsFromWhereTheSliderShowsIt() async {
        for (rpm, shown, step, stepped) in [(9000, 5779.0, AccessibilityAdjustmentDirection.decrement, 5675),
                                            (500, 1200, .increment, 1300)] {
            let store = InMemoryPreferenceStore()
            seed(store, intent: [0: .custom(rpm: rpm)])
            let h = Harness(store: store)
            await h.start()
            let speed = CardSlider.speed(model: h.model, fan: h.model.fans[0])
            XCTAssertEqual(speed.value.wrappedValue, shown)
            speed.adjust(step)
            XCTAssertEqual(h.model.mode(for: 0), .custom(rpm: stepped))
            await h.settle()
        }
    }

    func testTheSpeedSliderDragsStepsAndStaysInTheRatedRange() async {
        let h = await card(.custom(rpm: 3000))
        let speed = CardSlider.speed(model: h.model, fan: h.model.fans[0])
        XCTAssertEqual(speed.range, 1200...5779)
        XCTAssertEqual(speed.value.wrappedValue, 3000)
        speed.value.wrappedValue = 3500
        XCTAssertEqual(speed.value.wrappedValue, 3500)
        XCTAssertEqual(saved(h), .custom(rpm: 3000))
        speed.editingChanged(false)
        XCTAssertEqual(saved(h), .custom(rpm: 3500))
        speed.adjust(.increment)
        speed.adjust(.increment)
        speed.adjust(.decrement)
        XCTAssertEqual(saved(h), .custom(rpm: 3600))

        for (end, up) in [(5779, true), (1200, false)] {
            speed.value.wrappedValue = Double(end)
            speed.editingChanged(false)
            speed.adjust(up ? .increment : .decrement)
            XCTAssertEqual(saved(h), .custom(rpm: end))
        }
        await h.settle()
        XCTAssertEqual(h.control.forced[0], 1200)
        XCTAssertEqual(h.control.targetCalls.last?.rpm, 1200)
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
        var found: [NSObject] = []
        func visit(_ element: Any, depth: Int) {
            guard let element = element as? NSObject, depth < 12 else { return }
            if element.value(forKey: "accessibilityRole") as? String == NSAccessibility.Role.slider.rawValue { found.append(element) }
            for child in element.value(forKey: "accessibilityChildren") as? [Any] ?? [] { visit(child, depth: depth + 1) }
        }
        await waitUntil {
            found = []
            visit(host, depth: 0)
            return !found.isEmpty
        }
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
