import Observation
import XCTest
import FanControlCore
@testable import FanControlUI

/// When a saved preset's chip is lit. The fakes' CPU is at 66 °C, and they have no storage sensor.
@MainActor
final class SavedPresetInEffectTests: XCTestCase {
    private func cpuPreset(_ start: Double, _ full: Double) -> SavedPreset {
        SavedPreset(name: "Curve", modes: [0: .sensorBased(SensorCurve(sensor: .group(.cpu), minTempC: start, maxTempC: full))])
    }

    /// A started model that holds fan 0 at 3,200 RPM and has this preset saved.
    private func holding3200(saved preset: SavedPreset) async -> Harness {
        let h = Harness()
        await h.start()
        h.model.setCustomSpeed(3200, for: 0, isFinal: true)
        await h.settle()
        h.model.settings.savedPresets = [preset]
        h.control.clearCalls()
        return h
    }

    func testACurvePresetIsActiveOnceAppliedAndStaysSoWhileItsSpeedMoves() async {
        let preset = cpuPreset(90, 100)
        let h = await holding3200(saved: preset)
        let first = Gate()
        h.control.writeGate = first
        h.model.applySavedPreset(preset)
        await waitUntil { first.waiting == 1 }
        XCTAssertEqual(h.control.targetCalls.map(\.rpm), [1200])
        XCTAssertEqual(h.control.forced, [0: 3200])
        XCTAssertNil(h.model.activeSavedPresetID, "the fan is still held at the old speed")
        first.open()
        await waitUntil { h.model.forcedTargets == [0: 1200] }
        XCTAssertEqual(h.model.activeSavedPresetID, preset.id)
        await h.settle()

        let next = Gate()
        h.control.writeGate = next
        h.temperatures.set("Tp02", 95)
        await h.model.refresh()
        await waitUntil { next.waiting == 1 }
        XCTAssertEqual(next.waiting, 1)
        XCTAssertEqual(h.model.activeSavedPresetID, preset.id, "the curve is only moving on")
        // Picking it again changes nothing either.
        h.model.applySavedPreset(preset)
        XCTAssertEqual(h.model.activeSavedPresetID, preset.id)
        next.open()
        await h.settle()
        XCTAssertEqual(h.model.activeSavedPresetID, preset.id)
    }

    func testASpeedFromBeforeTheCurveWasChosenDoesNotMakeItActive() async {
        let preset = cpuPreset(90, 100)
        let h = await holding3200(saved: preset)
        let old = Gate(), new = Gate()
        h.control.writeGate = old
        h.model.setCustomSpeed(4000, for: 0, isFinal: true)
        await waitUntil { old.waiting == 1 }
        h.model.applySavedPreset(preset)
        h.control.writeGate = new
        old.open()
        await waitUntil { new.waiting == 1 }
        XCTAssertEqual(h.model.forcedTargets, [0: 4000])
        XCTAssertNil(h.model.activeSavedPresetID)
        new.open()
        await h.settle()
        XCTAssertEqual(h.model.activeSavedPresetID, preset.id)
    }

    func testACurvePresetThatNeedsNoNewSpeedIsActive() async {
        // It wants 3,225 RPM, too close to the 3,200 held to be worth sending.
        let preset = cpuPreset(55, 80)
        let h = await holding3200(saved: preset)
        h.model.applySavedPreset(preset)
        await h.settle()
        XCTAssertTrue(h.control.targetCalls.isEmpty)
        XCTAssertEqual(h.model.activeSavedPresetID, preset.id)

        let write = Gate()
        h.control.writeGate = write
        h.temperatures.set("Tp02", 75)
        await h.model.refresh()
        await waitUntil { write.waiting == 1 }
        XCTAssertEqual(h.model.activeSavedPresetID, preset.id, "its first own speed is no new choice")
        write.open()
        await h.settle()
    }

    func testACurvePresetWithoutAReadingIsActiveOnceTheOldSpeedIsHandedBack() async {
        let preset = SavedPreset(name: "Storage", modes: [0: .sensorBased(SensorCurve(sensor: .group(.storage)))])
        let h = await holding3200(saved: preset)
        await h.poll() // temperatures are read only once something needs them
        let handBack = Gate()
        h.control.writeGate = handBack
        h.model.applySavedPreset(preset)
        await waitUntil { handBack.waiting == 1 }
        XCTAssertEqual(h.control.forced, [0: 3200])
        XCTAssertNil(h.model.activeSavedPresetID)
        handBack.open()
        await h.settle()
        XCTAssertEqual(h.control.forced, [:])
        XCTAssertEqual(h.model.activeSavedPresetID, preset.id)
    }

    func testACurveThatReplacesOneWithoutAReadingIsNotActiveBeforeItsFirstSpeed() async {
        let preset = cpuPreset(55, 80)
        let h = await holding3200(saved: preset)
        h.model.setSensorCurve(SensorCurve(sensor: .group(.storage)), for: 0, isFinal: true)
        await h.settle()
        XCTAssertEqual(h.model.status(for: h.model.fans[0]), .curveWithoutReading)
        let write = Gate()
        h.control.writeGate = write
        h.model.applySavedPreset(preset)
        XCTAssertNil(h.model.activeSavedPresetID)
        await waitUntil { write.waiting == 1 }
        XCTAssertNil(h.model.activeSavedPresetID)
        write.open()
        await h.settle()
        XCTAssertEqual(h.model.activeSavedPresetID, preset.id)
    }

    func testAChoiceForAnotherFanDoesNotMakeACurveNewAgain() async {
        let preset = cpuPreset(55, 80)
        let h = await holding3200(saved: preset)
        h.model.applySavedPreset(preset)
        h.model.setCustomSpeed(3000, for: 1, isFinal: true)
        await h.settle()
        let auto = Gate(), curve = Gate()
        h.control.writeGate = auto
        h.temperatures.set("Tp02", 75)
        h.model.setMode(.auto, for: 1)
        await waitUntil { auto.waiting == 1 }
        XCTAssertNil(h.model.activeSavedPresetID, "the other fan is still held")
        h.control.writeGate = curve
        auto.open()
        await waitUntil { curve.waiting == 1 }
        XCTAssertEqual(curve.waiting, 1)
        XCTAssertEqual(h.model.activeSavedPresetID, preset.id, "the curve is only moving on")
        curve.open()
        await h.settle()
    }

    /// Auto isn't in effect for a fan the helper is still trying to return to macOS.
    func testAPresetIsNotActiveWhileAFanItLeavesOnAutoIsBeingRecovered() async {
        let modes: [Int: FanMode] = [0: .auto, 1: .custom(rpm: 3000)]
        let preset = SavedPreset(name: "Right", modes: modes)
        let store = InMemoryPreferenceStore()
        seed(store, settings: AppSettings(savedPresets: [preset]), intent: [1: .custom(rpm: 3000)])
        let h = Harness(store: store)
        h.control.forced = [1: 3000]
        h.control.statusOverride = .ready(recovering(forced: [1: 3000]))
        h.fans.fans[0] = FanReading(index: 0, name: "Left Fan", currentRPM: 1500, minRPM: 1200, maxRPM: 5779,
                                    targetRPM: nil, isForced: true)
        await h.start()
        XCTAssertEqual(h.model.forcedTargets, [1: 3000])
        XCTAssertNil(h.model.activeSavedPresetID)

        await h.poll() // the helper has confirmed Auto
        XCTAssertEqual(h.model.activeSavedPresetID, preset.id)
    }

    /// Nor is it for a curve that has no reading, and so leaves its fan to macOS.
    func testACurvePresetWithoutAReadingIsNotActiveWhileItsFanIsBeingRecovered() async {
        let modes: [Int: FanMode] = [0: .sensorBased(SensorCurve(sensor: .group(.storage)))]
        let preset = SavedPreset(name: "Storage", modes: modes)
        let store = InMemoryPreferenceStore()
        seed(store, settings: AppSettings(savedPresets: [preset]), intent: modes)
        let h = Harness(store: store)
        h.control.recovering = true
        h.fans.fans[0] = FanReading(index: 0, name: "Left Fan", currentRPM: 3200, minRPM: 1200, maxRPM: 5779,
                                    targetRPM: 3200, isForced: true)
        await h.start()
        XCTAssertEqual(h.model.curvesWithoutReading, [0])
        XCTAssertEqual(h.model.status(for: h.model.fans[0]), .manual)
        XCTAssertNil(h.model.activeSavedPresetID)

        h.control.recovering = false
        h.fans.fans = FakeFans.standard
        await h.poll()
        XCTAssertEqual(h.model.status(for: h.model.fans[0]), .curveWithoutReading)
        XCTAssertEqual(h.model.activeSavedPresetID, preset.id)
    }

    /// The fan isn't held yet, but it is about to be.
    func testAPresetThatLeavesAFanToMacOSIsNotActiveWhileAnOlderSpeedForItIsOnItsWay() async {
        for mode in [FanMode.auto, .sensorBased(SensorCurve(sensor: .group(.storage)))] {
            let preset = SavedPreset(name: "Right", modes: [0: mode, 1: .custom(rpm: 3000)])
            let store = InMemoryPreferenceStore()
            seed(store, settings: AppSettings(readout: .temperature, savedPresets: [preset]), intent: [1: .custom(rpm: 3000)])
            let h = Harness(store: store)
            await h.start()
            let old = Gate()
            h.control.writeGate = old
            h.model.setCustomSpeed(4000, for: 0, isFinal: true)
            await waitUntil { old.waiting == 1 }
            h.model.applySavedPreset(preset)
            XCTAssertEqual(h.model.forcedTargets, [1: 3000])
            XCTAssertEqual(h.model.status(for: h.model.fans[0]), .applying(custom: mode.isCustom))
            XCTAssertNil(h.model.activeSavedPresetID)
            old.open()
            await h.settle()
            XCTAssertEqual(h.control.forced, [1: 3000])
            XCTAssertEqual(h.model.activeSavedPresetID, preset.id)
        }
    }

    /// The preset wants 3,225 RPM, which the 3,200 held would do for if it stayed.
    func testACurveDoesNotSettleOnASpeedThatAnOlderWriteIsAboutToReplace() async {
        // What the older write comes to, and what the curve sends after it.
        let writes: [(rpm: Int, isRefused: Bool, sent: [Int])] = [(4000, false, [4000, 3225]), (3250, false, [3250]), (4000, true, [4000])]
        for (rpm, isRefused, sent) in writes {
            let preset = cpuPreset(55, 80)
            let h = await holding3200(saved: preset)
            h.model.setPanelOpen(true)
            h.model.stopPolling()
            await h.settle()
            let read = HardwareReadGate(), old = Gate(), new = Gate()
            h.temperatures.set("TB1T", 33)
            h.temperatures.readGate = read
            h.control.writeGate = old
            let poll = Task { await h.model.refresh() }
            await waitUntil { read.waiting }
            h.model.setCustomSpeed(Double(rpm), for: 0, isFinal: true)
            await waitUntil { old.waiting == 1 }
            h.model.applySavedPreset(preset)
            h.temperatures.readGate = nil
            read.open()
            await waitUntil { h.model.temperatures.contains { $0.celsius == 33 } }
            XCTAssertEqual(h.model.forcedTargets, [0: 3200])
            XCTAssertEqual(h.model.newCurves, [0], "\(rpm) is still on its way")
            XCTAssertNil(h.model.activeSavedPresetID)

            h.control.writeGate = new
            if isRefused { h.control.nextTargetError = .rejected("No.") }
            old.open()
            if sent.count > 1 {
                await waitUntil { new.waiting == 1 }
                XCTAssertEqual(h.model.forcedTargets, [0: rpm])
                XCTAssertNil(h.model.activeSavedPresetID)
            }
            new.open()
            await poll.value
            await h.settle()
            XCTAssertEqual(h.control.targetCalls.map(\.rpm), sent)
            XCTAssertEqual(h.model.newCurves, [])
            XCTAssertEqual(h.model.activeSavedPresetID, preset.id)
        }
    }

    /// 3,200 RPM is held again in the end, after the older request has had its turn.
    func testAFixedSpeedPresetIsNotActiveWhileAnOlderRequestIsOnItsWay() async {
        let preset = SavedPreset(name: "Fixed", modes: [0: .custom(rpm: 3200)])
        for (older, whileItWaits) in [(FanMode.custom(rpm: 4000), [0: 4000]), (.auto, [:])] {
            let h = await holding3200(saved: preset)
            XCTAssertEqual(h.model.activeSavedPresetID, preset.id)
            let old = Gate(), new = Gate()
            h.control.writeGate = old
            h.model.setMode(older, for: 0)
            await waitUntil { old.waiting == 1 }
            h.model.applySavedPreset(preset)
            XCTAssertEqual(h.model.forcedTargets, [0: 3200])
            XCTAssertNil(h.model.activeSavedPresetID, "\(older) is about to land")
            h.control.writeGate = new
            old.open()
            await waitUntil { new.waiting == 1 }
            XCTAssertEqual(h.model.forcedTargets, whileItWaits)
            XCTAssertNil(h.model.activeSavedPresetID)
            new.open()
            await h.settle()
            XCTAssertEqual(h.control.forced, [0: 3200])
            XCTAssertEqual(h.model.activeSavedPresetID, preset.id)
        }
    }

    func testNothingIsLitWhileTheHelperHoldsAFanMissingFromTheReading() async {
        let preset = SavedPreset(name: "Fixed", modes: [0: .custom(rpm: 3200)])
        for (mode, lit) in [(FanMode.auto, FanPreset?.some(.auto)), (.custom(rpm: 3200), nil)] {
            let h = Harness()
            await h.start()
            h.model.settings.savedPresets = [preset]
            h.model.setMode(mode, for: 0)
            await h.settle()
            XCTAssertEqual(h.model.activePreset, lit)
            XCTAssertEqual(h.model.activeSavedPresetID, lit == nil ? preset.id : nil)

            h.model.setCustomSpeed(3250, for: 1, isFinal: true)
            await h.settle()
            h.fans.fans = [FakeFans.standard[0]]
            await h.poll()
            XCTAssertNotNil(h.model.forcedTargets[1])
            XCTAssertNil(h.model.activePreset)
            XCTAssertNil(h.model.activeSavedPresetID)
        }
    }

    func testNothingIsSavedAsAPresetWhileAFanItWouldLeaveOutIsHeld() async {
        let h = Harness()
        await h.start()
        h.model.setCustomSpeed(3200, for: 0, isFinal: true)
        h.model.setCustomSpeed(3250, for: 1, isFinal: true)
        await h.settle()
        XCTAssertTrue(h.model.canSaveCurrentAsPreset)

        h.fans.fans = [FakeFans.standard[0]]
        await h.poll()
        XCTAssertNotNil(h.model.forcedTargets[1])
        XCTAssertFalse(h.model.canSaveCurrentAsPreset)
        h.model.saveCurrentAsPreset(named: "Half")
        XCTAssertTrue(h.model.settings.savedPresets.isEmpty)

        h.fans.fans = FakeFans.standard
        await h.poll()
        h.model.saveCurrentAsPreset(named: "Both")
        XCTAssertEqual(h.model.settings.savedPresets.map(\.modes), [[0: .custom(rpm: 3200), 1: .custom(rpm: 3250)]])
    }

    func testFullBlastIsNotActiveWhileALowerSpeedIsOnItsWay() async {
        let h = Harness()
        await h.start()
        h.model.applyPreset(.fullBlast)
        await h.settle()
        XCTAssertEqual(h.model.activePreset, .fullBlast)

        let old = Gate(), new = Gate()
        h.control.writeGate = old
        h.model.setCustomSpeed(3200, for: 0, isFinal: true)
        await waitUntil { old.waiting == 1 }
        h.model.applyPreset(.fullBlast)
        XCTAssertNil(h.model.activePreset, "the lower speed is about to land")
        XCTAssertEqual(h.model.applyingPreset, .fullBlast)
        XCTAssertFalse(h.model.canSaveCurrentAsPreset, "it is a preset already")
        h.control.writeGate = nil
        old.open()
        await h.settle()
        XCTAssertEqual(h.model.activePreset, .fullBlast)

        // Picking it again changes nothing.
        h.control.writeGate = new
        h.model.applyPreset(.fullBlast)
        await waitUntil { new.waiting == 1 }
        XCTAssertEqual(h.model.activePreset, .fullBlast)
        new.open()
        await h.settle()
    }

    /// Nothing the helper holds has changed then, so the chip has to hear of it some other way.
    func testAFixedSpeedPresetIsDrawnActiveOnceAnOlderSpeedWasRefused() async {
        let preset = SavedPreset(name: "Fixed", modes: [0: .custom(rpm: 3200)])
        let h = await holding3200(saved: preset)
        let old = Gate()
        h.control.writeGate = old
        h.model.setCustomSpeed(4000, for: 0, isFinal: true)
        await waitUntil { old.waiting == 1 }
        h.model.applySavedPreset(preset)
        let drawnAgain = expectation(description: "drawn again")
        withObservationTracking { XCTAssertNil(h.model.activeSavedPresetID) } onChange: { drawnAgain.fulfill() }
        h.control.nextTargetError = .rejected("No.")
        old.open()
        await h.settle()
        XCTAssertEqual(h.control.forced, [0: 3200])
        XCTAssertEqual(h.model.activeSavedPresetID, preset.id)
        await fulfillment(of: [drawnAgain], timeout: 1)
    }

    func testPickingAnActiveFixedSpeedPresetAgainKeepsItActive() async {
        let preset = SavedPreset(name: "Fixed", modes: [0: .custom(rpm: 3200)])
        let h = await holding3200(saved: preset)
        let write = Gate()
        h.control.writeGate = write
        h.model.applySavedPreset(preset)
        XCTAssertEqual(h.model.activeSavedPresetID, preset.id)
        await waitUntil { write.waiting == 1 }
        XCTAssertEqual(h.control.targetCalls.map(\.rpm), [3200])
        XCTAssertEqual(h.model.activeSavedPresetID, preset.id)
        write.open()
        await waitUntil { !h.model.isSending }
        XCTAssertEqual(h.model.activeSavedPresetID, preset.id)
        await h.settle()
        XCTAssertEqual(h.model.activeSavedPresetID, preset.id)
    }

    /// The helper has set it, but its answer never came.
    func testACurveDoesNotSettleWhileItIsOpenWhatAnOlderWriteCameTo() async {
        let preset = cpuPreset(55, 80)
        let h = await holding3200(saved: preset)
        let old = Gate(), new = Gate()
        h.control.writeGate = old
        h.model.setCustomSpeed(4000, for: 0, isFinal: true)
        await waitUntil { old.waiting == 1 }
        h.model.applySavedPreset(preset)
        h.control.forced = [0: 4000]
        h.control.nextTargetError = .helperUnreachable("The request timed out.")
        h.control.nextStateError = .helperUnreachable("The request timed out.")
        h.control.statusOverride = .unreachable(reason: "The request timed out.")
        old.open()
        await h.settle()
        await h.poll()
        XCTAssertFalse(h.model.controlAvailable)
        XCTAssertEqual(h.model.forcedTargets, [0: 3200])

        h.control.statusOverride = nil
        h.control.writeGate = new
        let poll = Task { await h.model.refresh() }
        await waitUntil { new.waiting == 1 }
        XCTAssertEqual(h.model.forcedTargets, [0: 4000])
        XCTAssertNil(h.model.activeSavedPresetID)
        new.open()
        await poll.value
        await h.settle()
        XCTAssertEqual(h.control.forced, [0: 3225])
        XCTAssertEqual(h.model.activeSavedPresetID, preset.id)
    }

    /// The readings can say Auto before the helper has confirmed it.
    func testTheHelperIsKeptUntilItHasConfirmedItsRecovery() async {
        let h = Harness()
        h.control.statusOverride = .ready(recovering(forced: [:]))
        await h.start()
        XCTAssertFalse(h.model.latestFans.contains(where: \.isForced))
        XCTAssertFalse(h.model.helperCanSleep)
        XCTAssertEqual(h.control.disconnectCount, 0)

        await h.poll()
        XCTAssertTrue(h.model.helperCanSleep)
    }

    private func recovering(forced: [Int: Int]) -> HelperState {
        HelperState(helperVersion: "1.0.0", protocolVersion: 1, forcedTargets: forced, thermalFailsafeActive: false,
                    hottestCelsius: 70, automaticRecoveryPending: true)
    }
}

@MainActor
final class UnreadableRangeTests: XCTestCase {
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

    /// Full Blast and Silent still cool with the fans that can be set.
    func testFullBlastAndSilentSayWhichFanTheyCannotSet() async {
        for (preset, rpm) in [(FanPreset.fullBlast, 5779), (.silent, 1200)] {
            // The other fan was on Auto all along, or held until its range could no longer be read.
            for wasHeld in [false, true] {
                let h = Harness()
                await h.start()
                if wasHeld { h.model.setCustomSpeed(3000, for: 1, isFinal: true) }
                await h.settle()
                h.fans.fans[1] = withoutRange(FakeFans.standard[1])
                await h.poll()
                h.model.applyPreset(preset)
                XCTAssertEqual(h.model.message?.text, "Right Fan was skipped because its speed range can't be read.")
                XCTAssertEqual(h.model.message?.kind, .info)
                await h.settle()
                XCTAssertEqual(h.control.forced, [0: rpm])
                XCTAssertNotNil(h.model.message)
            }
        }
    }

    func testEveryFanAPresetCannotSetIsNamed() async {
        let h = Harness()
        let third = FanReading(index: 2, name: "Rear Fan", currentRPM: 900, minRPM: 0, maxRPM: 0, targetRPM: nil, isForced: false)
        h.fans.fans = [FakeFans.standard[0], withoutRange(FakeFans.standard[1]), third]
        await h.start()
        h.model.applyPreset(.fullBlast)
        XCTAssertEqual(h.model.message?.text, "Right Fan and Rear Fan were skipped because their speed ranges can't be read.")
        await h.settle()
    }

    func testPresetsThatSetEveryFanSayNothing() async {
        let h = Harness()
        await h.start()
        for preset in FanPreset.allCases {
            h.model.applyPreset(preset)
            await h.settle()
            XCTAssertNil(h.model.message)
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

        let curves = changeFlag { _ = (h.model.curvesWithoutReading, h.model.newCurves) }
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
