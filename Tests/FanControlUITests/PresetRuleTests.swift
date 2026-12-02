import Observation
import XCTest
import FanControlCore
@testable import FanControlUI

/// When a preset's tile or chip is lit, applying or neither (see `ShownPresets`). The fakes' CPU is
/// at 66 °C, and they have no storage sensor.
@MainActor
final class PresetRuleTests: XCTestCase {
    private let cpu = FanMode.sensorBased(SensorCurve(sensor: .group(.cpu), minTempC: 50, maxTempC: 90))
    private let full = [0: 5779, 1: 6241]

    private func tiles(_ h: Harness) -> [PresetTileState] {
        FanPreset.allCases.map { PresetTileState(preset: $0, active: h.model.activePreset, pending: h.model.applyingPreset) }
    }

    /// Lets the helper take one write after the other, and looks at the picker whenever one waits.
    private func follow(_ h: Harness, _ shown: ShownPresets, _ gate: Gate, _ name: String) async {
        var gate = gate
        func look(_ when: String) {
            if let problem = shown.problem() { XCTFail("\(name), \(when): \(problem)") }
        }
        look("after the pick")
        for write in 1...12 {
            await waitUntil { gate.waiting == 1 || h.model.isIdle }
            look("write \(write)")
            guard gate.waiting == 1 else { break }
            let next = Gate()
            h.control.writeGate = next
            gate.open()
            gate = next
        }
        h.control.writeGate = nil
        gate.open()
        await h.settle()
        look("in the end")
        XCTAssertEqual(h.model.forcedTargets, h.control.forced, name)
    }

    // MARK: The failures this was written for

    func testAutoIsOnItsWayUntilAnOlderSpeedHasComeAndGone() async {
        let h = Harness()
        await h.start()
        let old = Gate(), auto = Gate()
        h.control.writeGate = old
        h.model.setCustomSpeed(4000, for: 0, isFinal: true)
        await waitUntil { old.waiting == 1 }
        XCTAssertEqual(tiles(h), [.idle, .idle, .idle])
        h.model.applyPreset(.auto)
        XCTAssertEqual(h.model.forcedTargets, [:])
        XCTAssertEqual(tiles(h), [.idle, .applying, .idle])
        h.control.writeGate = auto
        old.open()
        await waitUntil { auto.waiting == 1 }
        XCTAssertEqual(h.model.forcedTargets, [0: 4000])
        XCTAssertEqual(tiles(h), [.idle, .applying, .idle])
        auto.open()
        await h.settle()
        XCTAssertEqual(tiles(h), [.idle, .active, .idle])
    }

    func testNothingIsInEffectWhileTheHelperIsClearingMatchingSpeeds() async {
        let preset = SavedPreset(name: "Full", modes: full.mapValues { .custom(rpm: $0) })
        let h = Harness()
        h.model.settings.savedPresets = [preset]
        await h.start()
        h.model.applyPreset(.fullBlast)
        await h.settle()
        XCTAssertEqual(tiles(h), [.idle, .idle, .active])
        h.control.recovering = true
        await h.poll()
        XCTAssertEqual(h.model.forcedTargets, full)
        XCTAssertEqual(tiles(h), [.idle, .idle, .applying])
        XCTAssertNil(h.model.activeSavedPresetID)
        h.control.forced = [:]
        await h.poll()
        XCTAssertEqual(tiles(h), [.idle, .idle, .applying])
        h.control.recovering = false
        await h.poll()
        XCTAssertEqual(h.control.forced, full)
        XCTAssertEqual(tiles(h), [.idle, .idle, .active])
        XCTAssertEqual(h.model.activeSavedPresetID, preset.id)
    }

    /// The same fans have something on its way before and after, and the helper holds the same.
    func testThePickerHearsThatALowerSpeedWasDiscarded() async {
        let throttle = Gate()
        let h = Harness { $0.holdThrottledSpeeds(at: throttle) }
        h.model.settings.linkFans = true
        await h.start()
        h.model.applyPreset(.fullBlast)
        await h.settle()
        let shown = ShownPresets(h.model)
        XCTAssertNil(shown.problem())
        h.model.setCustomSpeed(3000, for: 0, isFinal: false)
        await waitUntil { throttle.waiting == 1 }
        XCTAssertNil(shown.problem())
        XCTAssertEqual(tiles(h), [.idle, .idle, .idle])
        h.model.applyPreset(.fullBlast)
        XCTAssertEqual(tiles(h), [.idle, .idle, .applying])
        XCTAssertNil(shown.problem())
        let same = Gate()
        h.control.writeGate = same
        throttle.open()
        await waitUntil { same.waiting == 1 }
        XCTAssertEqual(h.control.targetCalls.last?.rpm, 5779)
        XCTAssertEqual(tiles(h), [.idle, .idle, .active])
        XCTAssertNil(shown.problem())
        same.open()
        await h.settle()
        XCTAssertNil(shown.problem())
        XCTAssertFalse(h.control.targetCalls.contains { $0.rpm < 5000 })
    }

    func testASettledCurveThatLosesItsReadingsIsInEffectAgainOnceItsFanIsOnAuto() async {
        let preset = SavedPreset(name: "Curve", modes: [0: cpu])
        let h = Harness()
        h.model.settings.savedPresets = [preset]
        await h.start()
        h.model.applySavedPreset(preset)
        await h.settle()
        XCTAssertEqual(h.model.activeSavedPresetID, preset.id)
        let handBack = Gate()
        h.control.writeGate = handBack
        let readings = h.temperatures.readings
        h.temperatures.readings = []
        let poll = Task { await h.model.refresh() }
        await waitUntil { handBack.waiting == 1 }
        XCTAssertEqual(h.model.status(for: h.model.fans[0]), .applying(custom: true))
        XCTAssertNil(h.model.activeSavedPresetID)
        h.control.autoError = .rejected("No.")
        handBack.open()
        await poll.value
        await h.settle()
        XCTAssertNotNil(h.control.forced[0])
        XCTAssertNil(h.model.activeSavedPresetID, "it is still held at a speed the curve no longer works out")
        h.control.autoError = nil
        await h.poll()
        XCTAssertEqual(h.control.forced, [:])
        XCTAssertEqual(h.model.activeSavedPresetID, preset.id)

        let first = Gate()
        h.control.writeGate = first
        h.temperatures.readings = readings
        let next = Task { await h.model.refresh() }
        await waitUntil { first.waiting == 1 }
        XCTAssertNil(h.model.activeSavedPresetID)
        first.open()
        await next.value
        await h.settle()
        XCTAssertEqual(h.model.activeSavedPresetID, preset.id)
    }

    // MARK: The states in between

    func testOneFanWithoutARange() async {
        let h = Harness()
        h.fans.fans[1] = withoutRange(1)
        await h.start()
        XCTAssertEqual(tiles(h), [.idle, .active, .idle], "macOS has every fan, whatever can be read")
        let write = Gate()
        h.control.writeGate = write
        h.model.applyPreset(.fullBlast)
        await waitUntil { write.waiting == 1 }
        XCTAssertEqual(tiles(h), [.idle, .idle, .applying])
        write.open()
        await h.settle()
        XCTAssertEqual(h.control.forced, [0: 5779])
        XCTAssertEqual(tiles(h), [.idle, .idle, .idle], "the other fan isn't at full speed, and nothing more can be done")
        XCTAssertFalse(h.model.canSaveCurrentAsPreset, "it is a preset already")
    }

    func testAutoIsThePresetThatIsChosenWithoutAnyRange() async {
        let h = Harness()
        await h.start()
        h.model.applyPreset(.fullBlast)
        await h.settle()
        h.fans.fans = [withoutRange(0), withoutRange(1)]
        await h.poll()
        XCTAssertEqual(tiles(h), [.idle, .idle, .idle], "nothing says what full speed is")
        let write = Gate()
        h.control.writeGate = write
        h.model.applyPreset(.auto)
        await waitUntil { write.waiting == 1 }
        XCTAssertEqual(tiles(h), [.idle, .applying, .idle])
        write.open()
        await h.settle()
        XCTAssertEqual(tiles(h), [.idle, .active, .idle])
    }

    func testARefusedPresetIsNeitherLitNorApplying() async {
        for refused in [[0], [1], [0, 1]] {
            let h = Harness()
            await h.start()
            h.control.targetErrors = Dictionary(uniqueKeysWithValues: refused.map { ($0, .rejected("No.")) })
            h.model.applyPreset(.fullBlast)
            XCTAssertEqual(tiles(h), [.idle, .idle, .applying])
            await h.settle()
            XCTAssertEqual(tiles(h), [.idle, refused.count == 2 ? .active : .idle, .idle], "what the fans do is shown all the same")
            XCTAssertFalse(h.model.canSaveCurrentAsPreset)
            // A lower speed that is refused leaves Full Blast as it was.
            h.control.targetErrors = [:]
            h.model.applyPreset(.fullBlast)
            await h.settle()
            h.control.targetError = .rejected("No.")
            h.model.setCustomSpeed(3000, for: 0, isFinal: true)
            XCTAssertEqual(tiles(h), [.idle, .idle, .idle])
            await h.settle()
            XCTAssertEqual(tiles(h), [.idle, .idle, .active])
        }
    }

    func testAutoShowsAsApplyingUntilAHandBackThatFailedHasWorked() async {
        let h = Harness()
        await h.start()
        h.model.applyPreset(.silent)
        await h.settle()
        h.control.autoError = .rejected("No.")
        h.model.applyPreset(.auto)
        await h.settle()
        XCTAssertEqual(h.control.forced, [0: 1200, 1: 1200])
        XCTAssertEqual(tiles(h), [.idle, .applying, .idle], "every poll tries again")
        h.control.autoError = nil
        await h.poll()
        XCTAssertEqual(tiles(h), [.idle, .active, .idle])
    }

    /// The curve's fan goes on cooling at full speed, so Auto isn't on its way.
    func testACurveSetAsideAtFullSpeedInTheHeat() async {
        let h = Harness()
        h.temperatures.set("Tp02", 95)
        await h.start()
        h.model.setSensorCurve(SensorCurve(sensor: .group(.cpu), minTempC: 50, maxTempC: 90), for: 0, isFinal: true)
        await h.settle()
        XCTAssertEqual(h.control.forced, [0: 5779])
        XCTAssertEqual(tiles(h), [.idle, .idle, .idle], "a curve is no preset")
        h.control.failsafe = true
        await h.poll(2)
        XCTAssertEqual(h.control.forced, [0: 5779])
        XCTAssertEqual(tiles(h), [.idle, .idle, .idle])
        h.model.applyPreset(.auto)
        XCTAssertEqual(tiles(h), [.idle, .applying, .idle])
        await h.settle()
        XCTAssertEqual(tiles(h), [.idle, .active, .idle])
    }

    /// Full speed is chosen for one fan and kept for the other, whose range can no longer be read.
    func testFullSpeedKeptForACurveWithoutARangeIsNotOnItsWay() async {
        let h = Harness()
        h.temperatures.set("Tp02", 95)
        await h.start()
        h.model.applyPreset(.fullBlast)
        h.model.setSensorCurve(SensorCurve(sensor: .group(.cpu), minTempC: 50, maxTempC: 90), for: 1, isFinal: true)
        await h.settle()
        h.control.failsafe = true
        await h.poll(2)
        XCTAssertEqual(h.control.forced, full)
        XCTAssertEqual(h.model.intent, [0: .custom(rpm: 5779)])
        XCTAssertEqual(tiles(h), [.idle, .idle, .active], "every fan is at full speed")
        h.fans.fans[1] = withoutRange(1)
        await h.poll()
        XCTAssertEqual(h.control.forced, full)
        XCTAssertEqual(tiles(h), [.idle, .idle, .idle], "nothing more is going to happen")
        XCTAssertNil(ShownPresets(h.model).problem())
    }

    func testWhileTheHelperIsSilentOnlyTheHardwareCounts() async {
        let preset = SavedPreset(name: "Full", modes: full.mapValues { .custom(rpm: $0) })
        let h = Harness()
        h.model.settings.savedPresets = [preset]
        await h.start()
        h.model.applyPreset(.fullBlast)
        await h.settle()
        let write = Gate()
        h.control.writeGate = write
        h.model.setCustomSpeed(3000, for: 0, isFinal: true)
        await waitUntil { write.waiting == 1 }
        h.model.applyPreset(.fullBlast)
        h.control.nextTargetError = .helperUnreachable("The request timed out.")
        h.control.nextStateError = .helperUnreachable("The request timed out.")
        h.control.statusOverride = .unreachable(reason: "The request timed out.")
        let shown = ShownPresets(h.model)
        XCTAssertNil(shown.problem())
        write.open()
        await h.settle()
        XCTAssertFalse(h.model.controlAvailable)
        XCTAssertNil(shown.problem())
        XCTAssertEqual(tiles(h), [.idle, .active, .idle], "no fan is under manual control")
        XCTAssertNil(h.model.activeSavedPresetID)
        h.control.statusOverride = nil
        h.control.forced = [:]
        await h.poll()
        XCTAssertNil(shown.problem())
        XCTAssertEqual(tiles(h), [.idle, .idle, .active])
        XCTAssertEqual(h.model.activeSavedPresetID, preset.id)
    }

    func testAPresetGoesDarkForSleepAndShowsAsApplyingUntilItIsBack() async {
        let h = Harness()
        await h.start()
        h.model.applyPreset(.fullBlast)
        await h.settle()
        let shown = ShownPresets(h.model)
        XCTAssertNil(shown.problem())
        let handBack = Gate(), read = HardwareReadGate()
        h.control.writeGate = handBack
        let sleep = h.model.beginSystemSleep()
        XCTAssertEqual(tiles(h), [.idle, .idle, .applying])
        await waitUntil { handBack.waiting == 1 }
        XCTAssertNil(shown.problem())
        handBack.open()
        _ = await sleep.value
        XCTAssertNil(shown.problem())
        h.temperatures.readGate = read
        let wake = Task { await h.model.systemDidWake() }
        await waitUntil { !h.model.isAsleep }
        XCTAssertEqual(tiles(h), [.idle, .idle, .applying])
        h.temperatures.readGate = nil
        read.open()
        await wake.value
        h.model.stopPolling()
        await h.settle()
        XCTAssertNil(shown.problem())
        XCTAssertEqual(tiles(h), [.idle, .idle, .active])
    }

    /// The helper is asked for every fan back before either.
    func testNoSpeedIsInEffectOnceTheAppQuitsOrRemovesTheHelper() async {
        for quits in [true, false] {
            let h = Harness()
            await h.start()
            h.model.applyPreset(.fullBlast)
            await h.settle()
            let shown = ShownPresets(h.model)
            XCTAssertNil(shown.problem())
            shown.isQuitting = quits
            let same = Gate()
            h.control.writeGate = same
            h.model.applyPreset(.fullBlast)
            await waitUntil { same.waiting == 1 }
            let end = Task { quits ? await h.model.prepareForQuit() : await h.model.removeHelper() }
            await waitUntil { h.model.activePreset == nil }
            XCTAssertEqual(tiles(h), [.idle, .idle, quits ? .idle : .applying], "it would be back if the helper stayed")
            XCTAssertNil(shown.problem())
            h.control.writeGate = nil
            same.open()
            await end.value
            XCTAssertNil(shown.problem())
            XCTAssertEqual(tiles(h), [.idle, .active, .idle])
        }
    }

    func testPollsWithNothingToSendDrawNoRequestsAgain() async {
        final class Flag: @unchecked Sendable { var isSet = false }
        for preset in FanPreset.allCases {
            let h = Harness()
            await h.start()
            h.model.applyPreset(preset)
            await h.settle()
            let flag = Flag()
            withObservationTracking { _ = h.model.requested } onChange: { flag.isSet = true }
            await h.poll(3)
            h.control.statusOverride = .unreachable(reason: "No answer.")
            h.control.nextStateError = .helperUnreachable("No answer.")
            await h.poll(3)
            XCTAssertFalse(flag.isSet)
        }
    }

    private func withoutRange(_ index: Int) -> FanReading {
        let fan = FakeFans.standard[index]
        return FanReading(index: index, name: fan.name, currentRPM: fan.currentRPM, minRPM: 0, maxRPM: 0, targetRPM: nil, isForced: false)
    }

    // MARK: Every older write under every pick

    private enum Pick: CaseIterable {
        case silent, auto, fullBlast, fixed, curve, curveWithoutReading, mixed, oneFanAuto, linkedAuto, sliderToTheTop

        var saved: [Int: FanMode]? {
            switch self {
            case .fixed: return [0: .custom(rpm: 3200), 1: .custom(rpm: 3500)]
            case .curve: return [0: .sensorBased(SensorCurve(sensor: .group(.cpu), minTempC: 50, maxTempC: 90))]
            case .curveWithoutReading: return [0: .sensorBased(SensorCurve(sensor: .group(.storage)))]
            case .mixed: return [0: .sensorBased(SensorCurve(sensor: .group(.cpu), minTempC: 55, maxTempC: 80)), 1: .custom(rpm: 6241)]
            default: return nil
            }
        }

        @MainActor func make(_ model: AppModel) {
            switch self {
            case .silent: model.applyPreset(.silent)
            case .auto: model.applyPreset(.auto)
            case .fullBlast: model.applyPreset(.fullBlast)
            case .oneFanAuto:
                model.settings.linkFans = false
                model.setMode(.auto, for: 0)
            case .linkedAuto:
                model.settings.linkFans = true
                model.setMode(.auto, for: 0)
            case .sliderToTheTop:
                model.settings.linkFans = true
                model.setCustomSpeed(9000, for: 0, isFinal: true)
            case .fixed, .curve, .curveWithoutReading, .mixed:
                model.applySavedPreset(model.settings.savedPresets.first { $0.name == "\(self)" }!)
            }
        }
    }

    private func withEveryPreset(_ configure: (inout ModelConfiguration) -> Void = { _ in }) async -> Harness {
        let store = InMemoryPreferenceStore()
        seed(store, settings: AppSettings(readout: .temperature, savedPresets: Pick.allCases.compactMap { pick in
            pick.saved.map { SavedPreset(name: "\(pick)", modes: $0) }
        }))
        let h = Harness(store: store, configure: configure)
        h.control.writeDelayNanoseconds = 0
        await h.start()
        return h
    }

    func testEveryPickOverEveryOlderWrite() async {
        for before in [Pick.auto, .fullBlast, .mixed, .curveWithoutReading] {
            for older in Pick.allCases {
                for pick in Pick.allCases {
                    for isRefused in [false, true] {
                        let h = await withEveryPreset()
                        before.make(h.model)
                        await h.settle()
                        let shown = ShownPresets(h.model)
                        let first = Gate()
                        h.control.writeGate = first
                        older.make(h.model)
                        await waitUntil { first.waiting == 1 || h.model.isIdle }
                        let name = "\(before), \(older)\(isRefused ? " (refused)" : ""), \(pick)"
                        if let problem = shown.problem() { XCTFail("\(name), before the pick: \(problem)") }
                        if isRefused { h.control.nextTargetError = .rejected("No.") }
                        pick.make(h.model)
                        await follow(h, shown, first, name)
                    }
                }
            }
        }
    }

    func testPickingWhatIsInEffectNeverBlinks() async {
        for pick in Pick.allCases {
            let h = await withEveryPreset()
            pick.make(h.model)
            await h.settle()
            let shown = ShownPresets(h.model), before = (tiles(h), h.model.activeSavedPresetID)
            XCTAssertTrue(before.0.contains(.active) || before.1 != nil, "\(pick)")
            func look(_ when: String) {
                XCTAssertEqual(tiles(h), before.0, "\(pick), \(when)")
                XCTAssertEqual(h.model.activeSavedPresetID, before.1, "\(pick), \(when)")
            }
            var gate = Gate()
            h.control.writeGate = gate
            pick.make(h.model)
            look("at once")
            for _ in 0..<4 {
                await waitUntil { gate.waiting == 1 || h.model.isIdle }
                look("on its way")
                let next = Gate()
                h.control.writeGate = next
                gate.open()
                gate = next
            }
            gate.open()
            await h.settle()
            look("in the end")
            XCTAssertNil(shown.problem())
        }
    }
}
