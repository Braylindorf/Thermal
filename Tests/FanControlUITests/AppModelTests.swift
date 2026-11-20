import XCTest
import FanControlCore
@testable import FanControlUI

@MainActor
final class PresetTests: XCTestCase {
    func testPresetsApplyRatedLimitsAndAreDetectedFromHelperState() async {
        let h = Harness()
        await h.start()
        XCTAssertEqual(h.model.activePreset, .auto)

        h.model.applyPreset(.silent)
        await h.settle()
        XCTAssertTrue(h.control.calls.contains(.setTarget(0, 1200)))
        XCTAssertTrue(h.control.calls.contains(.setTarget(1, 1200)))
        XCTAssertEqual(h.model.activePreset, .silent)
        XCTAssertTrue(h.model.anyFanForced)

        h.model.applyPreset(.fullBlast)
        await h.settle()
        XCTAssertTrue(h.control.calls.contains(.setTarget(0, 5779)))
        XCTAssertTrue(h.control.calls.contains(.setTarget(1, 6241)))
        XCTAssertEqual(h.model.activePreset, .fullBlast)

        h.model.applyPreset(.auto)
        await h.settle()
        XCTAssertEqual(h.control.calls.last, .setAllAuto)
        XCTAssertEqual(h.model.activePreset, .auto)
        XCTAssertFalse(h.model.anyFanForced)
        XCTAssertEqual(h.model.mode(for: 0), .auto)
    }

    func testMixedSpeedsReadAsCustomNotAPreset() async {
        let h = Harness()
        await h.start()
        h.model.applyPreset(.fullBlast)
        await h.settle()
        h.model.setCustomSpeed(3000, for: 1, isFinal: true)
        await h.settle()
        XCTAssertNil(h.model.activePreset)

        // Detection follows what the helper reports after a poll, not just what was asked for.
        h.control.forced = [0: 1200, 1: 1200]
        await h.model.refresh()
        XCTAssertEqual(h.model.activePreset, .silent)
    }

    func testPresetsUnavailableWithoutHelperAndDuringFailsafe() async {
        let h = Harness(installed: false)
        await h.start()
        XCTAssertNotNil(h.model.unavailableReason(for: .silent))
        h.model.applyPreset(.fullBlast)
        await h.settle()
        XCTAssertTrue(h.control.targetCalls.isEmpty)

        // Too hot: Silent is off the table, Auto and Full Blast are not.
        let hot = Harness()
        hot.control.failsafe = true
        await hot.start()
        XCTAssertNotNil(hot.model.unavailableReason(for: .silent))
        XCTAssertNil(hot.model.unavailableReason(for: .auto))
        XCTAssertNil(hot.model.unavailableReason(for: .fullBlast))
        hot.model.applyPreset(.silent)
        await hot.settle()
        XCTAssertTrue(hot.control.targetCalls.isEmpty)
    }

    func testFullBlastWorksAndIsKeptDuringTheFailsafe() async {
        // Applied while already too hot.
        let hot = Harness()
        hot.control.failsafe = true
        await hot.start()
        XCTAssertTrue(hot.model.failsafeTookControl)
        hot.model.applyPreset(.fullBlast)
        await hot.settle()
        for _ in 0..<3 { await hot.model.refresh(); await hot.settle() }
        XCTAssertEqual(hot.model.activePreset, .fullBlast)
        XCTAssertEqual(hot.model.mode(for: 0), .custom(rpm: 5779))
        XCTAssertNil(hot.model.notice, "nothing was taken away, so there is nothing to announce")
        XCTAssertFalse(hot.model.failsafeTookControl)
        XCTAssertNil(hot.model.suspendedIntent)
        // Lower speeds stay refused at the UI boundary.
        hot.control.clearCalls()
        hot.model.setCustomSpeed(3000, for: 0, isFinal: true)
        await hot.settle()
        XCTAssertTrue(hot.control.targetCalls.isEmpty)
        XCTAssertEqual(hot.model.mode(for: 0), .custom(rpm: 5779))
        // And the fan can still be handed back.
        hot.model.setMode(.auto, for: 0)
        await hot.settle()
        XCTAssertEqual(hot.model.appliedRPM(for: 0), nil)

        // Running at Full Blast when the failsafe latches: the helper keeps holding it.
        let h = Harness()
        await h.start()
        h.model.applyPreset(.fullBlast)
        await h.settle()
        let before = h.control.targetCalls.count
        h.control.failsafe = true
        for _ in 0..<3 { await h.model.refresh(); await h.settle() }
        XCTAssertEqual(h.model.activePreset, .fullBlast)
        XCTAssertNil(h.model.notice)
        XCTAssertEqual(h.control.targetCalls.count, before)
    }
}

@MainActor
final class ClampingTests: XCTestCase {
    func testCustomSpeedIsClampedToExactlyTheRatedRange() async {
        let h = Harness()
        await h.start()

        h.model.setCustomSpeed(99_999, for: 0, isFinal: true)
        await h.settle()
        XCTAssertEqual(h.control.targetCalls.last?.rpm, 5779)

        h.model.setCustomSpeed(-50, for: 0, isFinal: true)
        await h.settle()
        XCTAssertEqual(h.control.targetCalls.last?.rpm, 1200)

        h.model.setCustomSpeed(5770, for: 1, isFinal: true) // snaps to 25s, still inside the range
        await h.settle()
        XCTAssertEqual(h.control.targetCalls.last?.rpm, 5775)

        h.model.setCustomSpeed(6240, for: 1, isFinal: true) // near the top: exactly the max
        await h.settle()
        XCTAssertEqual(h.control.targetCalls.last?.rpm, 6241)

        let before = h.control.targetCalls.count
        h.model.setCustomSpeed(.nan, for: 0, isFinal: true)
        h.model.setCustomSpeed(.infinity, for: 0, isFinal: true)
        h.model.setCustomSpeed(3000, for: 7, isFinal: true) // no such fan
        await h.settle()
        XCTAssertEqual(h.control.targetCalls.count, before)

        for call in h.control.targetCalls {
            let fan = FakeFans.standard[call.fan]
            XCTAssertGreaterThanOrEqual(Double(call.rpm), fan.minRPM)
            XCTAssertLessThanOrEqual(Double(call.rpm), fan.maxRPM)
        }
    }

    func testFanWithUnusableRangeCannotBeControlled() async {
        let h = Harness()
        h.fans.fans = [
            FanReading(index: 0, name: "Fan", currentRPM: 1500, minRPM: 1200, maxRPM: 50_000, targetRPM: nil, isForced: false),
        ]
        await h.start()
        let fan = h.model.fans[0]
        XCTAssertFalse(h.model.canUseCustom(fan))
        h.model.beginCustom(for: 0)
        h.model.setCustomSpeed(3000, for: 0, isFinal: true)
        h.model.applyPreset(.fullBlast)
        await h.settle()
        XCTAssertTrue(h.control.targetCalls.isEmpty)
    }
}

@MainActor
final class ThrottleTests: XCTestCase {
    func testDraggingIsThrottledAndTheFinalValueIsAlwaysSent() async throws {
        let h = Harness()
        h.control.writeDelayNanoseconds = 5_000_000
        await h.start()

        for step in 0..<80 {
            h.model.setCustomSpeed(1200 + Double(step) * 50, for: 0, isFinal: false)
            try await Task.sleep(nanoseconds: 3_000_000)
        }
        h.model.setCustomSpeed(4321, for: 0, isFinal: true)
        await h.settle()

        let sent = h.control.targetCalls.filter { $0.fan == 0 }
        XCTAssertLessThan(sent.count, 20, "live updates should be throttled, got \(sent.count)")
        XCTAssertGreaterThan(sent.count, 1, "some live updates should go out while dragging")
        XCTAssertEqual(sent.last?.rpm, 4325)
        XCTAssertEqual(h.model.appliedRPM(for: 0), 4325, "shows the value the helper applied")
        XCTAssertEqual(h.model.mode(for: 0), .custom(rpm: 4325))
    }

    func testAppliedValueComesFromTheHelper() async {
        let h = Harness()
        h.control.ranges[0] = (1200, 5000) // helper reads a lower max than the app saw
        await h.start()
        h.model.setCustomSpeed(5700, for: 0, isFinal: true)
        await h.settle()
        XCTAssertEqual(h.control.targetCalls.last?.rpm, 5700)
        XCTAssertEqual(h.model.appliedRPM(for: 0), 5000)
    }
}

@MainActor
final class HeartbeatTests: XCTestCase {
    func testPollingIsAHeartbeatWhileAnyFanIsForced() async throws {
        let recorder = SleepRecorder()
        let h = Harness { config in
            // Deliberately slow polling: the heartbeat rule must still win while forced.
            config.backgroundInterval = 30
            config.foregroundInterval = 30
            config.sleeper = { seconds in
                recorder.record(seconds)
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
        }
        await h.model.start()
        XCTAssertEqual(h.model.pollInterval, 30, "idle polling stays slow")

        h.model.applyPreset(.fullBlast)
        await h.settle()
        let statesBefore = h.control.stateCallCount
        let recordedBefore = recorder.intervals.count

        let deadline = Date().addingTimeInterval(5)
        while recorder.intervals.count < recordedBefore + 10 && Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        h.model.stopPolling()

        let forcedIntervals = recorder.intervals.dropFirst(recordedBefore + 1)
        XCTAssertGreaterThanOrEqual(forcedIntervals.count, 8)
        for interval in forcedIntervals {
            XCTAssertLessThanOrEqual(interval, FanSafetyLimits.heartbeatInterval)
        }
        XCTAssertGreaterThanOrEqual(h.control.stateCallCount - statesBefore, 8, "each poll calls state()")
    }

    func testIntervalsAreFasterWithThePanelOpenAndNeverExceedTheHeartbeatWhileForced() async {
        let h = Harness { config in
            config.foregroundInterval = 1
            config.backgroundInterval = 2
        }
        await h.start()
        XCTAssertEqual(h.model.pollInterval, 2)
        h.model.setPanelOpen(true)
        XCTAssertEqual(h.model.pollInterval, 1)
        h.model.setPanelOpen(false)
        h.model.stopPolling()
        h.model.applyPreset(.silent)
        await h.settle()
        XCTAssertLessThanOrEqual(h.model.pollInterval, FanSafetyLimits.heartbeatInterval)
    }
}

@MainActor
final class SafetyHandlingTests: XCTestCase {
    func testThermalFailsafeShowsAutoAndIsNotFought() async {
        let h = Harness()
        await h.start()
        h.model.applyPreset(.silent)
        await h.settle()
        let targetsBefore = h.control.targetCalls.count

        h.control.dropControl(reason: "Your Mac reached 102 °C.", failsafe: true)
        for _ in 0..<3 { await h.model.refresh(); await h.settle() }

        XCTAssertEqual(h.control.targetCalls.count, targetsBefore, "must not re-apply during the failsafe")
        XCTAssertEqual(h.model.notice, .failsafe(hottestCelsius: 70))
        XCTAssertEqual(h.model.mode(for: 0), .auto)
        XCTAssertEqual(h.model.mode(for: 1), .auto)
        XCTAssertEqual(h.model.activePreset, .auto)
        XCTAssertFalse(h.model.canRestoreSuspended)
        h.model.restoreSuspendedSettings()
        h.model.setCustomSpeed(3000, for: 0, isFinal: true)
        await h.settle()
        XCTAssertEqual(h.control.targetCalls.count, targetsBefore)

        // Cooled down: still not re-applied on its own; the user chooses.
        h.control.failsafe = false
        await h.model.refresh()
        await h.settle()
        XCTAssertEqual(h.model.notice, .cooled)
        XCTAssertEqual(h.control.targetCalls.count, targetsBefore)
        XCTAssertTrue(h.model.canRestoreSuspended)

        h.model.restoreSuspendedSettings()
        await h.settle()
        XCTAssertEqual(h.model.activePreset, .silent)
        XCTAssertNil(h.model.notice)
    }

    func testHelperRevertWithNewReasonIsRespected() async {
        let h = Harness()
        await h.start()
        h.model.setCustomSpeed(3000, for: 0, isFinal: true)
        await h.settle()
        await h.model.refresh()
        let targetsBefore = h.control.targetCalls.count

        h.control.dropControl(reason: "The app stopped checking in for 30 seconds.")
        await h.model.refresh()
        await h.model.refresh()
        await h.settle()

        XCTAssertEqual(h.control.targetCalls.count, targetsBefore)
        XCTAssertEqual(h.model.notice, .reverted(reason: "The app stopped checking in for 30 seconds."))
        XCTAssertEqual(h.model.mode(for: 0), .auto)
        XCTAssertEqual(h.model.suspendedIntent?[0], .custom(rpm: 3000))
    }

    func testBenignLossIsReapplied() async {
        let h = Harness()
        await h.start()
        h.model.setCustomSpeed(3000, for: 0, isFinal: true)
        await h.settle()
        await h.model.refresh()

        h.control.dropControl(reason: nil) // helper restarted/updated: no revert reason
        await h.model.refresh()
        await h.settle()

        XCTAssertEqual(h.control.targetCalls.last?.rpm, 3000)
        XCTAssertEqual(h.control.forced[0], 3000)
        XCTAssertNil(h.model.notice)
        XCTAssertEqual(h.model.mode(for: 0), .custom(rpm: 3000))
    }

    func testRepeatedLossStopsReapplying() async {
        let h = Harness()
        await h.start()
        h.model.setCustomSpeed(3000, for: 0, isFinal: true)
        await h.settle()
        await h.model.refresh()
        for _ in 0..<6 {
            h.control.dropControl(reason: nil)
            await h.model.refresh()
            await h.settle()
            await h.model.refresh()
        }
        XCTAssertEqual(h.model.notice, .stoppedReapplying)
        XCTAssertEqual(h.model.mode(for: 0), .auto)
        XCTAssertLessThanOrEqual(h.control.targetCalls.count, 1 + 3)
    }

    func testErrorsAppearAsInlineMessages() async {
        let h = Harness()
        await h.start()
        h.control.targetError = .rejected("The helper said no.")
        h.model.setCustomSpeed(3000, for: 0, isFinal: true)
        await h.settle()
        XCTAssertEqual(h.model.message?.text, "The helper said no.")
        XCTAssertEqual(h.model.message?.kind, .error)
    }
}

@MainActor
final class LifecycleTests: XCTestCase {
    func testSleepHandsBackAndWakeReapplies() async {
        let h = Harness()
        await h.start()
        h.model.applyPreset(.fullBlast)
        await h.settle()

        await h.model.systemWillSleep()
        XCTAssertEqual(h.control.calls.last, .setAllAuto)
        XCTAssertTrue(h.control.forced.isEmpty)
        XCTAssertEqual(h.model.mode(for: 0), .custom(rpm: 5779), "intent survives sleep")

        h.control.clearCalls()
        await h.model.systemDidWake()
        await h.settle()
        h.model.stopPolling()
        XCTAssertTrue(h.control.calls.contains(.setTarget(0, 5779)))
        XCTAssertTrue(h.control.calls.contains(.setTarget(1, 6241)))
        XCTAssertEqual(h.model.activePreset, .fullBlast)
    }

    func testWakeDuringFailsafeDoesNotReapply() async {
        let h = Harness()
        await h.start()
        h.model.applyPreset(.silent)
        await h.settle()
        await h.model.systemWillSleep()
        h.control.failsafe = true
        h.control.clearCalls()
        await h.model.systemDidWake()
        await h.settle()
        h.model.stopPolling()
        XCTAssertTrue(h.control.targetCalls.isEmpty)
        XCTAssertEqual(h.model.notice, .failsafe(hottestCelsius: 70))
    }

    func testQuitHandsBackButKeepsTheSavedIntent() async {
        let h = Harness()
        await h.start()
        h.model.setCustomSpeed(3000, for: 0, isFinal: true)
        await h.settle()
        await h.model.prepareForQuit()
        XCTAssertEqual(h.control.calls.last, .setAllAuto)
        XCTAssertEqual(PreferencesCoder(store: h.store).loadIntent()[0], .custom(rpm: 3000))
    }

    func testRestoreOnLaunchOnReappliesSavedSpeeds() async {
        let store = InMemoryPreferenceStore()
        seed(store, settings: AppSettings(restoreOnLaunch: true), intent: [0: .custom(rpm: 3000)])
        let h = Harness(store: store)
        await h.start()
        XCTAssertTrue(h.control.calls.contains(.setTarget(0, 3000)))
        XCTAssertEqual(h.model.mode(for: 0), .custom(rpm: 3000))
        XCTAssertEqual(h.model.appliedRPM(for: 0), 3000)
    }

    func testRestoreOnLaunchOffStartsOnAuto() async {
        let store = InMemoryPreferenceStore()
        seed(store, settings: AppSettings(restoreOnLaunch: false), intent: [0: .custom(rpm: 3000)])
        let h = Harness(store: store)
        h.control.forced = [0: 3000] // left over from somewhere
        await h.start()
        XCTAssertTrue(h.control.targetCalls.isEmpty)
        XCTAssertTrue(h.control.calls.contains(.setAllAuto))
        XCTAssertEqual(h.model.mode(for: 0), .auto)
        XCTAssertTrue(PreferencesCoder(store: store).loadIntent().isEmpty)
    }

    func testRestoreWaitsForTheHelperToBecomeReachable() async {
        let store = InMemoryPreferenceStore()
        seed(store, settings: AppSettings(restoreOnLaunch: true), intent: [1: .custom(rpm: 2500)])
        let h = Harness(store: store)
        h.control.statusOverride = .unreachable(reason: "Starting up.")
        await h.start()
        XCTAssertTrue(h.control.targetCalls.isEmpty)
        h.control.statusOverride = nil
        await h.model.refresh()
        await h.settle()
        XCTAssertTrue(h.control.calls.contains(.setTarget(1, 2500)))
    }
}

@MainActor
final class SetupTests: XCTestCase {
    func testSetupStatesCancelFailAndSucceed() async {
        let h = Harness(installed: false)
        await h.start()
        XCTAssertEqual(h.model.setupStep, .notInstalled)
        XCTAssertFalse(h.model.controlAvailable)
        XCTAssertFalse(h.model.fans.isEmpty, "readouts work without the helper")
        XCTAssertFalse(h.model.temperatures.isEmpty)

        h.control.installError = .installCancelled
        await h.model.enableFanControl()
        XCTAssertEqual(h.model.setupStep, .notInstalled)
        XCTAssertEqual(h.model.setupMessage?.text, "Setup was cancelled. Nothing was changed.")
        XCTAssertEqual(h.model.setupMessage?.kind, .info)
        XCTAssertFalse(h.model.isInstalling)

        h.control.installError = .installFailed("Disk is read-only.")
        await h.model.enableFanControl()
        XCTAssertEqual(h.model.setupStep, .notInstalled)
        XCTAssertEqual(h.model.setupMessage?.text, "Setup failed. Disk is read-only.")
        XCTAssertEqual(h.model.setupMessage?.kind, .error)

        h.control.installError = nil
        await h.model.enableFanControl()
        XCTAssertNil(h.model.setupStep)
        XCTAssertTrue(h.model.controlAvailable)
        XCTAssertNil(h.model.setupMessage)
        XCTAssertEqual(h.control.count(.install), 3)
    }

    func testNeedsUpdateAndUnreachableMapToSetupSteps() async {
        let h = Harness()
        h.control.statusOverride = .needsUpdate(installedVersion: "0.9.0")
        await h.start()
        XCTAssertEqual(h.model.setupStep, .needsUpdate(installedVersion: "0.9.0"))

        h.control.statusOverride = .unreachable(reason: "Timed out.")
        h.control.installed = false
        await h.model.refresh()
        XCTAssertEqual(h.model.setupStep, .unreachable(reason: "Timed out."))

        h.control.statusOverride = nil
        h.control.installed = true
        await h.model.refresh()
        XCTAssertNil(h.model.setupStep)
    }

    func testRemoveHelperReturnsToSetup() async {
        let h = Harness()
        await h.start()
        h.model.applyPreset(.silent)
        await h.settle()
        await h.model.removeHelper()
        XCTAssertTrue(h.control.calls.contains(.uninstall))
        XCTAssertEqual(h.model.setupStep, .notInstalled)
        XCTAssertEqual(h.model.mode(for: 0), .auto)
        XCTAssertEqual(h.model.message?.kind, .info)
    }
}

@MainActor
final class PersistenceTests: XCTestCase {
    func testSettingsAndIntentRoundTrip() async {
        let store = InMemoryPreferenceStore()
        let first = Harness(store: store)
        await first.start()
        first.model.settings.unit = .fahrenheit
        first.model.settings.readout = .both
        first.model.settings.showAllSensors = true
        first.model.settings.restoreOnLaunch = false
        first.model.setCustomSpeed(2500, for: 1, isFinal: true)
        await first.settle()

        let second = Harness(store: store)
        XCTAssertEqual(second.model.settings, AppSettings(restoreOnLaunch: false, readout: .both, unit: .fahrenheit, showAllSensors: true))
        XCTAssertEqual(second.model.mode(for: 1), .custom(rpm: 2500))
        XCTAssertEqual(second.model.mode(for: 0), .auto)
    }

    func testCorruptOrPartialPreferencesFallBackToDefaults() {
        let store = InMemoryPreferenceStore()
        store.set(Data("{\"unit\":\"fahrenheit\"}".utf8), forKey: PreferencesCoder.settingsKey)
        store.set(Data("not json".utf8), forKey: PreferencesCoder.intentKey)
        let coder = PreferencesCoder(store: store)
        let settings = coder.loadSettings()
        XCTAssertEqual(settings.unit, .fahrenheit)
        XCTAssertTrue(settings.restoreOnLaunch)
        XCTAssertEqual(settings.readout, .iconOnly)
        XCTAssertTrue(coder.loadIntent().isEmpty)
    }

    func testDemoModeNeverTouchesTheRealPreferences() async {
        let realDomain = UserDefaults(suiteName: FanControlIdentifiers.appBundleID)
        let settingsBefore = realDomain?.data(forKey: PreferencesCoder.settingsKey)
        let intentBefore = realDomain?.data(forKey: PreferencesCoder.intentKey)

        let model = FanControlApp.makeModel(services: .demo(), isDemo: true)
        XCTAssertTrue(model.store is InMemoryPreferenceStore)
        XCTAssertNotNil(model.demo)
        XCTAssertEqual(model.loginItem.currentState(), .unavailable(reason: "Not available in the demo."))
        model.settings.unit = model.settings.unit == .celsius ? .fahrenheit : .celsius
        model.settings.readout = .both

        XCTAssertEqual(realDomain?.data(forKey: PreferencesCoder.settingsKey), settingsBefore)
        XCTAssertEqual(realDomain?.data(forKey: PreferencesCoder.intentKey), intentBefore)
        XCTAssertFalse((model.store as? InMemoryPreferenceStore)?.isEmpty ?? true, "demo writes stay in memory")
    }
}

@MainActor
final class LoginItemTests: XCTestCase {
    func testLaunchAtLoginReflectsTheSystemState() async {
        let h = Harness()
        await h.start()
        XCTAssertEqual(h.model.loginItemState, .disabled)
        h.model.setLaunchAtLogin(true)
        XCTAssertEqual(h.model.loginItemState, .enabled)

        // Changed in System Settings while the app runs: picked up when the panel opens.
        h.loginItem.state = .needsApproval
        h.model.setPanelOpen(true)
        h.model.stopPolling()
        XCTAssertEqual(h.model.loginItemState, .needsApproval)
        XCTAssertTrue(h.model.loginItemState.isOn)
    }

    func testUnbundledRunReportsUnavailableWithoutRegistering() {
        // The test runner is not the bundled app, so the real implementation must refuse.
        let item = SystemLoginItem()
        guard case .unavailable = item.currentState() else {
            return XCTFail("expected unavailable outside the app bundle")
        }
        XCTAssertNoThrow(try item.setEnabled(true)) // a no-op here, never a registration
        guard case .unavailable = item.currentState() else { return XCTFail() }
    }
}

@MainActor
final class TemperaturePresentationTests: XCTestCase {
    func testHeadlineHiddenSensorsAndUnits() async {
        let h = Harness()
        await h.start()
        XCTAssertEqual(h.model.headlineTemperatures.map(\.group), [.cpu, .gpu, .battery])
        XCTAssertEqual(h.model.headlineTemperatures.first?.celsius, 66)
        XCTAssertEqual(h.model.hottest?.name, "Performance Core 2", "unnamed sensors don't drive the headline")
        XCTAssertEqual(h.model.visibleTemperatures.count, 4)
        XCTAssertEqual(h.model.hiddenSensorCount, 1)
        h.model.settings.showAllSensors = true
        XCTAssertEqual(h.model.visibleTemperatures.count, 5)

        XCTAssertEqual(Format.temperature(66, unit: .celsius), "66°C")
        XCTAssertEqual(Format.temperature(100, unit: .fahrenheit), "212°F")
        h.model.settings.readout = .both
        XCTAssertEqual(h.model.menuBarText, "\(Format.temperatureShort(66, unit: h.model.settings.unit)) 1.6k")
    }
}

final class DemoServicesTests: XCTestCase {
    func testDemoHelperInstallsClampsAndHasAFailsafe() async throws {
        let services = AppServices.demo()
        let status = await services.control.status()
        XCTAssertEqual(status, .notInstalled)
        try await services.control.install()
        guard case .ready = await services.control.status() else { return XCTFail("expected ready") }

        let fans = try services.fans.readFans()
        XCTAssertEqual(fans.count, 2)
        XCTAssertTrue(fans.allSatisfy(\.hasValidRange))
        let applied = try await services.control.setTarget(fanIndex: 0, rpm: 99_999)
        XCTAssertEqual(Double(applied), fans[0].maxRPM)
        let low = try await services.control.setTarget(fanIndex: 1, rpm: 10)
        XCTAssertEqual(Double(low), fans[1].minRPM)
        XCTAssertFalse(services.temperatures.readTemperatures().isEmpty)

        (services.control as? DemoControlling)?.simulateOverheat()
        let hot = try await services.control.state()
        XCTAssertTrue(hot.thermalFailsafeActive)
        XCTAssertTrue(hot.forcedTargets.isEmpty)
        XCTAssertNotNil(hot.lastAutomaticRevertReason)
        do {
            _ = try await services.control.setTarget(fanIndex: 0, rpm: 3000)
            XCTFail("failsafe should refuse manual control")
        } catch let error as FanControlError {
            guard case .rejected = error else { return XCTFail("unexpected \(error)") }
        }
    }
}
