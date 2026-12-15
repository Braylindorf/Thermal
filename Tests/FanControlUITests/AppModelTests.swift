import SwiftUI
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
        XCTAssertEqual(h.control.calls.last { $0 != .state }, .setAllAuto)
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
final class ResponsivenessTests: XCTestCase {
    /// Runs the main actor's other work until `condition` holds (or two seconds pass).
    private func wait(until condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(2)
        while !condition() && Date() < deadline { try? await Task.sleep(nanoseconds: 1_000_000) }
    }

    func testPickedPresetIsPendingAtOnceAndOnlyActiveOnceEveryFanIsConfirmed() async {
        let h = Harness()
        h.control.writeDelayNanoseconds = 40_000_000
        await h.start()

        h.model.applyPreset(.silent)
        XCTAssertEqual(h.model.applyingPreset, .silent, "the pick shows before any helper reply")
        XCTAssertNil(h.model.activePreset, "nothing is in effect while speeds are on their way")
        XCTAssertTrue(h.model.isApplying(0))
        XCTAssertTrue(h.model.isApplying(1))
        XCTAssertEqual(PresetTileState(preset: .silent, active: h.model.activePreset, pending: h.model.applyingPreset), .applying)
        XCTAssertEqual(PresetTileState(preset: .auto, active: h.model.activePreset, pending: h.model.applyingPreset), .idle)

        // One fan confirmed, one to go: no preset is active, and Silent is still the pending one.
        await wait { h.model.appliedRPM(for: 0) != nil }
        XCTAssertNil(h.model.activePreset)
        XCTAssertEqual(h.model.applyingPreset, .silent)
        XCTAssertFalse(h.model.isApplying(0))
        XCTAssertTrue(h.model.isApplying(1))

        await h.settle()
        XCTAssertNil(h.model.applyingPreset)
        XCTAssertEqual(h.model.activePreset, .silent)
        XCTAssertFalse(h.model.isApplying(1))
        XCTAssertEqual(PresetTileState(preset: .silent, active: .silent, pending: nil), .active)
    }

    func testPendingPresetIsDroppedWhenTheHelperRefusesOrTheUserChoosesSomethingElse() async {
        let h = Harness()
        await h.start()
        h.control.targetError = .rejected("The helper said no.")
        h.model.applyPreset(.fullBlast)
        XCTAssertEqual(h.model.applyingPreset, .fullBlast)
        await h.settle()
        XCTAssertNil(h.model.applyingPreset)
        XCTAssertNotEqual(h.model.activePreset, .fullBlast, "a refused preset is never shown as applied")

        h.control.targetError = nil
        h.control.writeDelayNanoseconds = 20_000_000
        h.model.applyPreset(.silent)
        h.model.setCustomSpeed(3000, for: 0, isFinal: true)
        XCTAssertNil(h.model.applyingPreset, "a hand-set speed supersedes the preset")
        await h.settle()
        XCTAssertNil(h.model.activePreset)
    }

    func testAReadingFollowsAPresetWithoutWaitingForTheNextPoll() async {
        let h = Harness() // the poll loop is stopped, and its interval is a minute anyway
        await h.start()
        h.control.clearCalls()
        h.fans.fans = h.fans.fans.map {
            FanReading(index: $0.index, name: $0.name, currentRPM: 5600, minRPM: $0.minRPM, maxRPM: $0.maxRPM, targetRPM: nil, isForced: true)
        }

        h.model.applyPreset(.fullBlast)
        await h.settle()
        XCTAssertEqual(h.control.stateCallCount, 1, "one confirming read right after the writes")
        XCTAssertEqual(h.control.calls.last, .state, "and it came after the last write")
        XCTAssertEqual(h.model.fans.map(\.currentRPM), [5600, 5600], "the new speed is on screen already")
    }

    func testPollsHoldOffWhileAWriteIsWithTheHelper() async {
        let h = Harness()
        h.control.writeDelayNanoseconds = 60_000_000
        await h.start()
        h.control.clearCalls()

        h.model.applyPreset(.silent)
        await wait { h.control.targetCalls.count == 1 }
        await h.model.refresh() // a poll lands mid-write
        await h.model.refresh()
        XCTAssertEqual(h.control.stateCallCount, 0, "nothing is queued behind the write on the helper")

        await h.settle()
        XCTAssertEqual(h.control.calls, [.setTarget(0, 1200), .setTarget(1, 1200), .state])
    }

    func testRapidSwitchingDoesNotResendTheSpeedAlreadyOnItsWay() async {
        let h = Harness()
        h.control.writeDelayNanoseconds = 60_000_000
        await h.start()
        h.control.clearCalls()

        h.model.applyPreset(.silent)
        await wait { h.control.targetCalls.count == 1 } // fan 0's write is with the helper
        h.model.applyPreset(.fullBlast)
        h.model.applyPreset(.silent)
        await h.settle()

        XCTAssertEqual(h.control.calls.filter { $0 != .state }, [.setTarget(0, 1200), .setTarget(1, 1200)])
        XCTAssertEqual(h.model.activePreset, .silent)
    }

    func testAutoQueuedBehindAWriteIsNeverSkippedByTheSameSpeedComingBack() async {
        let h = Harness()
        h.control.writeDelayNanoseconds = 60_000_000
        await h.start()
        h.control.clearCalls()

        h.model.applyPreset(.silent)
        await wait { h.control.targetCalls.count == 1 }
        h.model.applyPreset(.auto)
        h.model.applyPreset(.silent) // same speed as the write in flight, but Auto sits in between
        await h.settle()

        XCTAssertEqual(h.control.calls.filter { $0 != .state },
                       [.setTarget(0, 1200), .setAllAuto, .setTarget(0, 1200), .setTarget(1, 1200)])
        XCTAssertEqual(h.model.activePreset, .silent)
        XCTAssertEqual(h.control.forced, [0: 1200, 1: 1200])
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

        let clock = ContinuousClock()
        let start = clock.now
        for step in 0..<80 {
            h.model.setCustomSpeed(1200 + Double(step) * 50, for: 0, isFinal: false)
            try await Task.sleep(nanoseconds: 3_000_000)
        }
        h.model.setCustomSpeed(4321, for: 0, isFinal: true)
        await h.settle()
        let dragged = clock.now - start

        let sent = h.control.targetCalls.filter { $0.fan == 0 }
        // One at once, one per interval after that, and the final value. A busy machine drags for longer.
        let most = Int(dragged / .seconds(h.model.config.sliderThrottle)) + 2
        XCTAssertLessThanOrEqual(sent.count, most, "live updates should be throttled")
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
        // A readout on show polls at the background rate (icon only, idle, is slower still).
        h.model.settings.readout = .temperature
        await h.settle()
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

    func testRevertSeenByAPollThatOverlapsAWriteIsStillRespected() async {
        let h = Harness()
        await h.start()
        h.model.setCustomSpeed(3000, for: 0, isFinal: true)
        await h.settle()

        // The helper takes control back. The poll that first sees it is still waiting on the
        // helper when a write for the other fan starts, so what it says is held can't be trusted.
        h.control.dropControl(reason: "The app stopped checking in for 30 seconds.")
        let answer = Gate(), write = Gate()
        h.control.stateGate = answer
        h.control.writeGate = write
        let overlappingPoll = Task { await h.model.refresh() }
        await waitUntil { answer.waiting == 1 }
        h.control.clearCalls()
        h.model.setCustomSpeed(2500, for: 1, isFinal: true)
        await waitUntil { write.waiting == 1 }
        answer.open()
        await overlappingPoll.value
        XCTAssertTrue(h.model.isSending, "the poll came back while the write was in flight")
        write.open()
        await h.settle()
        await h.model.refresh()
        await h.settle()

        XCTAssertEqual(h.model.notice, .reverted(reason: "The app stopped checking in for 30 seconds."))
        XCTAssertFalse(h.control.targetCalls.contains { $0.fan == 0 }, "the reverted fan is not re-applied")
        XCTAssertEqual(h.model.mode(for: 0), .auto)
        XCTAssertEqual(h.model.suspendedIntent?[0], .custom(rpm: 3000))
        XCTAssertEqual(h.control.forced, [1: 2500], "chosen after the app had asked")
    }

    func testASpeedWaitingItsTurnIsNotSentOnceTheFailsafeTakesOver() async {
        let turn = Gate()
        let h = Harness { $0.holdThrottledSpeeds(at: turn) }
        await h.start()
        h.model.setCustomSpeed(3000, for: 0, isFinal: true)
        await h.settle()

        // A drag update is waiting out the throttle when the failsafe is noticed.
        h.model.setCustomSpeed(3500, for: 0, isFinal: false)
        await waitUntil { turn.waiting == 1 }
        h.control.clearCalls()
        h.control.dropControl(reason: "Your Mac reached 102 °C.", failsafe: true)
        await h.model.refresh()
        turn.open()
        await h.settle()

        XCTAssertTrue(h.control.targetCalls.isEmpty, "the stale speed is dropped, not sent to be refused")
        XCTAssertNil(h.model.message)
        XCTAssertEqual(h.model.notice, .failsafe(hottestCelsius: 70))
        XCTAssertEqual(h.model.mode(for: 0), .auto)
        XCTAssertFalse(h.model.isApplying(0))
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
        XCTAssertEqual(PreferencesCoder(store: h.store).loadIntent(), [0: .custom(rpm: 3000)])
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
        await h.settle()
        XCTAssertTrue(h.control.forced.isEmpty)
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
        // Temperatures are only read once something shows them: here, the panel.
        h.model.setPanelOpen(true)
        h.model.stopPolling()
        await h.settle()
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

    func testRemovingTheHelperForgetsSpeedsTheAppHadGivenUpOn() async {
        let h = Harness { $0.maxReapplies = 0 }
        await h.start()
        h.model.setCustomSpeed(3000, for: 0, isFinal: true)
        await h.settle()
        h.control.dropControl(reason: nil)
        await h.poll()
        XCTAssertEqual(h.model.notice, .stoppedReapplying)
        XCTAssertEqual(PreferencesCoder(store: h.store).loadIntent(), [0: .custom(rpm: 3000)], "still saved")

        await h.model.removeHelper()
        XCTAssertTrue(PreferencesCoder(store: h.store).loadIntent().isEmpty)
        let next = Harness(store: h.store)
        await next.start()
        XCTAssertTrue(next.control.forced.isEmpty)
    }

    func testSetupIsOfferedOnlyOnceFansWereRead() async {
        let h = Harness(installed: false)
        h.fans.error = .hardwareUnavailable("Fan read failed.")
        await h.start()
        XCTAssertNil(h.model.setupStep, "this Mac may have none")

        h.fans.error = nil
        await h.poll()
        XCTAssertEqual(h.model.setupStep, .notInstalled)
        h.fans.error = .hardwareUnavailable("Fan read failed.")
        await h.poll()
        XCTAssertEqual(h.model.setupStep, .notInstalled, "it has some")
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
    func testFanlessMacDetectionAndMenuBarBehavior() async {
        let h = Harness(installed: false)
        h.fans.fans = []
        XCTAssertFalse(h.model.hasLoadedFans)
        XCTAssertFalse(h.model.isFanless, "not fanless until the first fan read succeeds")

        await h.start()
        XCTAssertTrue(h.model.hasLoadedFans)
        XCTAssertTrue(h.model.isFanless)
        XCTAssertTrue(h.model.menuBarStatus.spoken.contains("Passively cooled Mac"))

        // Fan-speed readout produces no text on a fanless Mac and stays on idle cadence.
        h.model.settings.readout = .fanSpeed
        XCTAssertNil(h.model.menuBarText)
        XCTAssertEqual(h.model.pollInterval, max(h.model.config.idleInterval, h.model.config.backgroundInterval))

        // Temperature readout still works normally on a fanless Mac.
        h.model.settings.readout = .temperature
        await h.settle()
        XCTAssertEqual(h.model.menuBarText, Format.temperatureShort(66, unit: h.model.settings.unit))
        XCTAssertEqual(h.model.pollInterval, h.model.config.backgroundInterval)
    }

    func testHeadlineHiddenSensorsAndUnits() async {
        let h = Harness()
        await h.start()
        h.model.setPanelOpen(true)
        h.model.stopPolling()
        await h.settle()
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

@MainActor
final class GlassPillTests: XCTestCase {
    func testFanModePickerFitsNativeLabelsBeforeFirstInteraction() {
        _ = NSApplication.shared
        let picker = PillSegmentedControl(
            label: "Fan mode",
            options: [
                .init(title: "Auto", value: 0),
                .init(title: "Fixed", value: 1),
                .init(title: "Curve", value: 2),
            ],
            selection: .constant(0)
        )
        let coordinator = PillSegmentedControl.Coordinator(picker)
        let reference = coordinator.makeControl()
        reference.controlSize = .large
        coordinator.update(reference, from: picker, enabled: true)

        let host = NSHostingView(rootView: picker.fixedSize().controlCenterGlass(cornerRadius: Theme.moduleRadius))
        XCTAssertGreaterThanOrEqual(host.fittingSize.width, reference.intrinsicContentSize.width)
    }

    func testNativePickerUsesGlassTabsAndKeepsDisabledModesUnavailable() {
        _ = NSApplication.shared
        var value = 1
        var changes: [Int] = []
        let picker = PillSegmentedControl(
            label: "Fan mode",
            options: [
                .init(title: "Auto", value: 0),
                .init(title: "Fixed", value: 1),
                .init(title: "Curve", value: 2, isEnabled: false),
            ],
            selection: Binding(get: { value }, set: { value = $0; changes.append($0) })
        )
        let coordinator = PillSegmentedControl.Coordinator(picker)
        let control = coordinator.makeControl()
        coordinator.update(control, from: picker, enabled: true)
        XCTAssertEqual(control.trackingMode, .selectOne)
        #if compiler(>=6.2) && canImport(AppKit, _version: 2600)
        if #available(macOS 26.0, *) { XCTAssertEqual(control.borderShape, .capsule) }
        #endif
        #if compiler(>=6.4) && canImport(AppKit, _version: 2700)
        if #available(macOS 27.0, *) { XCTAssertEqual(control.role, .tabs) }
        #endif
        XCTAssertEqual(control.selectedSegment, 1)
        XCTAssertFalse(control.isEnabled(forSegment: 2))

        func choose(_ index: Int) {
            control.selectedSegment = index
            control.sendAction(control.action, to: control.target)
        }
        choose(2)
        XCTAssertEqual(control.selectedSegment, 1)
        XCTAssertTrue(changes.isEmpty)
        choose(0)
        choose(0)
        XCTAssertEqual(changes, [0])

        value = 1 // A preset or a helper update can also change the selection.
        coordinator.update(control, from: picker, enabled: false)
        XCTAssertFalse(control.isEnabled)
        XCTAssertEqual(control.selectedSegment, 1)
        choose(0)
        XCTAssertEqual(changes, [0])
    }

    func testFullWidthPickerRefreshesOptionsAndBindingWithoutSendingAnAction() {
        _ = NSApplication.shared
        var value = 0
        let initial = PillSegmentedControl(
            label: "Readout",
            options: [.init(title: "Icon", value: 0), .init(title: "Temp", value: 1, isEnabled: false)],
            selection: .constant(0),
            expandsToFill: true
        )
        let coordinator = PillSegmentedControl.Coordinator(initial)
        let control = coordinator.makeControl()
        coordinator.update(control, from: initial, enabled: true)
        let refreshed = PillSegmentedControl(
            label: "Menu bar readout",
            options: [
                .init(title: "Icon", value: 0),
                .init(title: "Temp", value: 1, accessibilityLabel: "Temperature"),
                .init(title: "Speed", value: 2),
                .init(title: "Both", value: 3),
            ],
            selection: Binding(get: { value }, set: { value = $0 }),
            expandsToFill: true
        )
        coordinator.update(control, from: refreshed, enabled: true)
        XCTAssertEqual(control.segmentDistribution, .fillEqually)
        XCTAssertEqual(control.segmentCount, 4)
        XCTAssertEqual(control.accessibilityLabel(), "Menu bar readout")
        XCTAssertEqual(control.toolTip(forSegment: 1), "Temperature")
        XCTAssertTrue(control.isEnabled(forSegment: 1))
        XCTAssertEqual(value, 0)
        control.selectedSegment = 1
        control.sendAction(control.action, to: control.target)
        XCTAssertEqual(value, 1)
    }

    func testSelectionAndDisabledStateKeepTheSamePillSize() {
        for size: ControlSize in [.small, .regular, .large] {
            func measure(tint: Color?, disabled: Bool) -> CGSize {
                NSHostingView(rootView: Button("Save Preset") {}
                    .buttonStyle(GlassPillButtonStyle(tint: tint))
                    .controlSize(size)
                    .disabled(disabled)).fittingSize
            }
            let idle = measure(tint: nil, disabled: false)
            XCTAssertEqual(idle, measure(tint: .accentColor, disabled: false))
            XCTAssertEqual(idle, measure(tint: .accentColor, disabled: true))
            if size == .large {
                XCTAssertEqual(idle.height, Theme.actionPillHeight, "Must fit the preset naming row")
            }
        }
    }
}

@MainActor
final class MenuBarItemTests: XCTestCase {
    private func key(_ text: String?, manual: Bool = false) -> MenuBarImage.Key {
        MenuBarImage.Key(manual: manual, text: text, readout: text == nil ? .iconOnly : .temperature)
    }

    /// The menu bar adds its own margin around every item. Any margin inside the image makes
    /// the gaps beside this item wider than the gaps between everyone else's.
    func testTheImageIsExactlyAsWideAsItsGlyphAndReadout() {
        let iconOnly = MenuBarImage.make(key(nil), thickness: 22)
        XCTAssertEqual(iconOnly.size.width, MenuBarImage.glyphWidth)

        let reading = key("72°")
        let withReadout = MenuBarImage.make(reading, thickness: 22)
        XCTAssertEqual(withReadout.size.width, MenuBarImage.glyphWidth + MenuBarImage.spacing + MenuBarImage.width(of: "72°"))
    }

    func testMenuBarUsesCompactOuterMarginsWithoutScalingTheImage() {
        for label in [key(nil), key("82°"), key("100°", manual: true),
                      .init(manual: false, text: "1.6k", readout: .fanSpeed),
                      .init(manual: true, text: "99° 1.6k", readout: .both)] {
            let image = MenuBarImage.make(label, thickness: 22)
            let alignment = image.alignmentRect
            XCTAssertEqual(alignment.minX, label.text == nil ? 1.5 : 2, accuracy: 0.001)
            XCTAssertEqual(image.size.width - alignment.maxX, label.text == nil ? 1.5 : 1, accuracy: 0.001)
            XCTAssertEqual(alignment.height, image.size.height, accuracy: 0.001)
        }
    }

    func testOrdinaryReadingsNeverResizeTheItem() {
        var widths = Set<CGFloat>()
        for text in ["38°", "72°", "99°", "41°"] {
            for manual in [false, true] {
                widths.insert(MenuBarImage.make(key(text, manual: manual), thickness: 22).size.width)
            }
        }
        XCTAssertEqual(widths.count, 1)
    }

    func testFirstTwoDigitReadingReleasesTheThirdDigit() async {
        for unit in [TemperatureUnit.celsius, .fahrenheit] {
            for readout in [MenuBarReadout.temperature, .both] {
                let h = Harness()
                await h.start()
                h.model.settings.unit = unit
                h.model.settings.readout = readout
                h.model.settings.menuBarSensor = .group(.battery)
                var widths: [CGFloat] = []
                for degrees in [82, 100, 99, 101, 88] {
                    let celsius = unit == .celsius ? Double(degrees) : Double(degrees - 32) / 1.8
                    h.temperatures.set("TB1T", celsius)
                    await h.poll()
                    let status = h.model.menuBarStatus
                    XCTAssertTrue(status.text?.hasPrefix("\(degrees)°") == true)
                    let key = MenuBarImage.Key(manual: status.manual, text: status.text, readout: readout)
                    widths.append(MenuBarImage.make(key, thickness: 22).alignmentRect.width)
                }
                XCTAssertGreaterThan(widths[1], widths[0], "\(unit) \(readout)")
                XCTAssertEqual(widths[2], widths[0], "\(unit) \(readout)")
                XCTAssertEqual(widths[3], widths[1])
                XCTAssertEqual(widths[4], widths[0], "\(unit) \(readout)")
            }
        }
    }

    func testAnchorFrameAlignsFlushWithHighlightPill() {
        // 45 pt image centered inside a 61 pt status bar window (8 pt margin each side):
        // macOS 26+ pill extends 10 pt past the image on each side (2 pt past windowFrame).
        let windowFrame = NSRect(x: 100, y: 945, width: 61, height: 37)
        let buttonFrame = NSRect(x: 108, y: 952, width: 45, height: 22)
        let liquidGlass = StatusItemController.pillAlignedFrame(
            windowFrame: windowFrame, buttonFrame: buttonFrame, imageWidth: 45, isLiquidGlassMenuBar: true
        )
        XCTAssertEqual(liquidGlass.minX, 98, accuracy: 0.001, "flush with left edge of 10 pt highlight pill")
        XCTAssertEqual(liquidGlass.width, 65, accuracy: 0.001)
        XCTAssertEqual(liquidGlass.minY, 945, accuracy: 0.001, "anchors below the menu bar bottom edge")

        // If the window already carries 10 pt on each side, no extra outset is added.
        let wideWindow = NSRect(x: 98, y: 945, width: 65, height: 37)
        let alreadyAligned = StatusItemController.pillAlignedFrame(
            windowFrame: wideWindow, buttonFrame: buttonFrame, imageWidth: 45, isLiquidGlassMenuBar: true
        )
        XCTAssertEqual(alreadyAligned.minX, 98, accuracy: 0.001)
        XCTAssertEqual(alreadyAligned.width, 65, accuracy: 0.001)

        // Before macOS 26, aligns strictly to the status bar window frame.
        let legacy = StatusItemController.pillAlignedFrame(
            windowFrame: windowFrame, buttonFrame: buttonFrame, imageWidth: 45, isLiquidGlassMenuBar: false
        )
        XCTAssertEqual(legacy.minX, 100, accuracy: 0.001)
        XCTAssertEqual(legacy.width, 61, accuracy: 0.001)
    }

    func testGlassPanelKeepsTopEdgePinnedAndWindowStableWhenContentResizes() async {
        let state = TestPanelResizeState()
        let panel = GlassPanel(rootView: TestPanelResizingContent(state: state))
        let anchor = NSRect(x: 200, y: 945, width: 65, height: 37)
        panel.show(below: anchor, on: nil)
        await waitUntil { abs(panel.currentSurfaceHeight - 300) <= 1 }

        let room = GlassPanel.shadowRoom
        let expectedGlassTop = anchor.minY - GlassPanel.gap
        let initialWindowFrame = panel.frame
        XCTAssertEqual(initialWindowFrame.maxY, expectedGlassTop + room.top, accuracy: 0.001)
        XCTAssertEqual(panel.glassScreenFrame.maxY, expectedGlassTop, accuracy: 0.5)
        XCTAssertEqual(panel.glassScreenFrame.minX, anchor.minX, accuracy: 0.5)
        XCTAssertEqual(panel.currentSurfaceHeight, 300, accuracy: 1.0)

        // Hit-testing succeeds inside the glass card and passes through in the transparent area below it.
        if let contentView = panel.contentView {
            let insidePt = NSPoint(x: room.left + 40, y: contentView.bounds.height - room.top - 100)
            let belowPt = NSPoint(x: room.left + 40, y: 20)
            XCTAssertNotNil(contentView.hitTest(insidePt), "clicks inside glass card must hit the panel")
            XCTAssertNil(contentView.hitTest(belowPt), "clicks in transparent area below glass must pass through")
        }

        // Grow (e.g., expanding All Sensors): OS window frame never moves, glass grows downward from pinned top.
        state.height = 550
        await waitUntil { abs(panel.currentSurfaceHeight - 550) <= 1 }
        XCTAssertEqual(panel.frame, initialWindowFrame, "OS window frame must remain fixed during content growth")
        XCTAssertEqual(panel.glassScreenFrame.maxY, expectedGlassTop, accuracy: 0.5)
        XCTAssertEqual(panel.currentSurfaceHeight, 550, accuracy: 1.0)

        // Shrink (e.g., collapsing All Sensors): OS window frame never moves, glass shrinks upward cleanly.
        state.height = 300
        await waitUntil { abs(panel.currentSurfaceHeight - 300) <= 1 }
        XCTAssertEqual(panel.frame, initialWindowFrame, "OS window frame must remain fixed during content shrink")
        XCTAssertEqual(panel.glassScreenFrame.maxY, expectedGlassTop, accuracy: 0.5)
        XCTAssertEqual(panel.currentSurfaceHeight, 300, accuracy: 1.0)

        panel.orderOut(nil)
    }

    func testGlassPanelClampsTallContentToAvailableHeight() async {
        let state = TestPanelResizeState()
        state.height = 1400
        let panel = GlassPanel(rootView: TestPanelResizingContent(state: state))
        // Available height below anchor: 600 - gap(5) - screenMargin(8) = 587
        let anchor = NSRect(x: 200, y: 600, width: 65, height: 37)
        panel.show(below: anchor, on: nil)
        let expectedMax = anchor.minY - GlassPanel.gap - GlassPanel.screenMargin
        await waitUntil { abs(panel.currentSurfaceHeight - expectedMax) <= 1 }
        XCTAssertLessThanOrEqual(panel.currentSurfaceHeight, expectedMax + 1.0)
        XCTAssertGreaterThan(panel.currentSurfaceHeight, expectedMax - 2.0)

        // Shrinking back under max height restores exact natural height.
        state.height = 280
        await waitUntil { abs(panel.currentSurfaceHeight - 280) <= 1 }
        XCTAssertEqual(panel.currentSurfaceHeight, 280, accuracy: 1.0)

        panel.orderOut(nil)
    }
}

@MainActor
private final class TestPanelResizeState: ObservableObject {
    @Published var height: CGFloat = 300
}

private struct TestPanelResizingContent: View {
    @ObservedObject var state: TestPanelResizeState
    var body: some View {
        Color.clear.frame(height: state.height)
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
        let applied = try await services.control.setTarget(fanIndex: 0, rpm: 99_999, lastSeenRevertID: nil)
        XCTAssertEqual(Double(applied), fans[0].maxRPM)
        let low = try await services.control.setTarget(fanIndex: 1, rpm: 10, lastSeenRevertID: nil)
        XCTAssertEqual(Double(low), fans[1].minRPM)
        XCTAssertFalse(services.temperatures.readTemperatures().isEmpty)

        (services.control as? DemoControlling)?.simulateOverheat()
        let hot = try await services.control.state()
        XCTAssertTrue(hot.thermalFailsafeActive)
        XCTAssertTrue(hot.forcedTargets.isEmpty)
        let revert = try XCTUnwrap(hot.lastAutomaticRevert)
        XCTAssertEqual(revert.cause, .thermal)
        do {
            _ = try await services.control.setTarget(fanIndex: 0, rpm: 3000, lastSeenRevertID: revert.id)
            XCTFail("failsafe should refuse manual control")
        } catch let error as FanControlError {
            guard case .rejected = error else { return XCTFail("unexpected \(error)") }
        }
        do {
            _ = try await services.control.setTarget(fanIndex: 0, rpm: 3000, lastSeenRevertID: nil)
            XCTFail("a speed from before the revert should be refused")
        } catch let error as FanControlError {
            XCTAssertEqual(error, .revertNotSeen(revert))
        }
        let full = try await services.control.setTarget(fanIndex: 0, rpm: 99_999, lastSeenRevertID: nil)
        XCTAssertEqual(Double(full), fans[0].maxRPM)
    }
}

@MainActor
final class Phase3FeatureTests: XCTestCase {
    func testSensorCurveInterpolationClampingAndHysteresis() {
        let fan = FanReading(index: 0, name: "Fan", currentRPM: 1500, minRPM: 1200, maxRPM: 5200, targetRPM: nil, isForced: false)
        let curve = SensorCurve(sensor: .group(.cpu), minTempC: 50, maxTempC: 90)

        XCTAssertEqual(curve.targetRPM(forCelsius: 40, fan: fan), 1200, "below start clamps to rated min")
        XCTAssertEqual(curve.targetRPM(forCelsius: 50, fan: fan), 1200)
        XCTAssertEqual(curve.targetRPM(forCelsius: 70, fan: fan), 3200, "midpoint maps to midpoint RPM")
        XCTAssertEqual(curve.targetRPM(forCelsius: 90, fan: fan), 5200)
        XCTAssertEqual(curve.targetRPM(forCelsius: 105, fan: fan), 5200, "above full clamps to rated max")

        // Hysteresis skips tiny intermediate moves, applies large moves and endpoints immediately.
        XCTAssertTrue(curve.shouldUpdate(currentTarget: nil, newTarget: 3200, fan: fan))
        XCTAssertFalse(curve.shouldUpdate(currentTarget: 3200, newTarget: 3250, fan: fan))
        XCTAssertTrue(curve.shouldUpdate(currentTarget: 3200, newTarget: 3275, fan: fan))
        XCTAssertTrue(curve.shouldUpdate(currentTarget: 1225, newTarget: 1200, fan: fan), "min endpoint applies")
        XCTAssertTrue(curve.shouldUpdate(currentTarget: 5175, newTarget: 5200, fan: fan), "max endpoint applies")
    }

    func testSensorBasedFanTracksTemperatureAndHandlesMissingSensor() async {
        let h = Harness()
        await h.start()
        // Panel is closed, temperatures haven't been read yet. Setting a curve reads them and applies RPM.
        let curve = SensorCurve(sensor: .group(.cpu), minTempC: 50, maxTempC: 90)
        h.model.setSensorCurve(curve, for: 0, isFinal: true)
        await h.settle()

        // FakeTemperatures hottest CPU is Tp02 = 66 C -> (66-50)/40 = 0.40 of (1200..5779) = ~3031 -> 3025
        XCTAssertEqual(h.model.mode(for: 0), .sensorBased(curve))
        XCTAssertNil(h.model.activePreset, "a sensor curve is never reported as a fixed preset")
        let firstRPM = try! XCTUnwrap(h.control.forced[0])
        XCTAssertEqual(firstRPM, 3025)

        // Small jitter (66 -> 66.2) stays inside 75 RPM hysteresis: no extra helper write.
        let writesBeforeJitter = h.control.targetCalls.count
        h.temperatures.set("Tp02", 66.2)
        await h.model.refresh()
        await h.settle()
        XCTAssertEqual(h.control.targetCalls.count, writesBeforeJitter)

        // Significant rise (66 -> 82 C -> 0.80 -> ~4863 -> 4875) sends a new target.
        h.temperatures.set("Tp02", 82)
        await h.model.refresh()
        await h.settle()
        XCTAssertEqual(h.control.forced[0], 4875)

        // If the targeted sensor group disappears, safely hand that fan back to macOS.
        h.temperatures.readings = h.temperatures.readings.filter { $0.group != .cpu }
        await h.model.refresh()
        await h.settle()
        XCTAssertNil(h.control.forced[0])
    }

    func testLinkedFansScaleProportionallyAndSyncModes() async {
        let h = Harness()
        await h.start()
        h.model.settings.linkFans = true

        // Fan 0 range: 1200..5779, Fan 1 range: 1200..6241. Setting Fan 0 to midpoint (~50%) scales Fan 1 to ~50%.
        let mid0 = 1200 + (5779 - 1200) / 2 // 3489 -> snaps to 3500
        h.model.setCustomSpeed(Double(mid0), for: 0, isFinal: true)
        await h.settle()

        XCTAssertEqual(h.control.forced[0], 3500)
        let rpm1 = try! XCTUnwrap(h.control.forced[1])
        XCTAssertGreaterThan(rpm1, 3600, "linked asymmetric fan scales proportionally to its wider range")
        XCTAssertLessThan(rpm1, 3850)

        // Switching Fan 0 to Curve applies the curve to both fans.
        let curve = SensorCurve(sensor: .group(.gpu), minTempC: 50, maxTempC: 80)
        h.model.setSensorCurve(curve, for: 0, isFinal: true)
        await h.settle()
        XCTAssertEqual(h.model.mode(for: 0), .sensorBased(curve))
        XCTAssertEqual(h.model.mode(for: 1), .sensorBased(curve))

        // Switching Fan 1 to Auto hands all fans back to Auto.
        h.model.setMode(.auto, for: 1)
        await h.settle()
        XCTAssertEqual(h.model.mode(for: 0), .auto)
        XCTAssertEqual(h.model.mode(for: 1), .auto)
        XCTAssertTrue(h.control.forced.isEmpty)
    }

    func testSavedPresetsSaveApplyDeleteAndPersist() async {
        let store = InMemoryPreferenceStore()
        let h = Harness(store: store)
        await h.start()

        let curve = SensorCurve(sensor: .group(.cpu), minTempC: 55, maxTempC: 90)
        h.model.setSensorCurve(curve, for: 0, isFinal: true)
        h.model.setCustomSpeed(2400, for: 1, isFinal: true)
        await h.settle()

        XCTAssertTrue(h.model.canSaveCurrentAsPreset)
        h.model.saveCurrentAsPreset(named: "Quiet Work")
        XCTAssertEqual(h.model.settings.savedPresets.count, 1)
        let saved = h.model.settings.savedPresets[0]
        XCTAssertEqual(h.model.activeSavedPresetID, saved.id)
        XCTAssertFalse(h.model.canSaveCurrentAsPreset, "already matches a saved preset")

        // Switch away to Auto, then re-apply the saved preset.
        h.model.applyPreset(.auto)
        await h.settle()
        XCTAssertNil(h.model.activeSavedPresetID)

        h.model.applySavedPreset(saved)
        await h.settle()
        XCTAssertEqual(h.model.mode(for: 0), .sensorBased(curve))
        XCTAssertEqual(h.model.mode(for: 1), .custom(rpm: 2400))
        XCTAssertEqual(h.model.activeSavedPresetID, saved.id)

        // Reload from store: saved preset survives persistence.
        let reloaded = Harness(store: store)
        XCTAssertEqual(reloaded.model.settings.savedPresets, [saved])

        h.model.deleteSavedPreset(id: saved.id)
        XCTAssertTrue(h.model.settings.savedPresets.isEmpty)
    }

    func testASavedPresetIsActiveOnlyOnceItIsInEffect() async {
        let curve = SensorCurve(sensor: .group(.cpu), minTempC: 55, maxTempC: 90)
        for modes in [[0: FanMode.custom(rpm: 2400)], [0: .sensorBased(curve)], [0: .sensorBased(curve), 1: .custom(rpm: 9000)]] {
            let preset = SavedPreset(name: "Quiet Work", modes: modes)
            let h = Harness()
            h.model.settings.savedPresets = [preset]
            await h.start()

            let write = Gate()
            h.control.writeGate = write
            h.model.applySavedPreset(preset)
            await waitUntil { write.waiting == 1 }
            XCTAssertNil(h.model.activeSavedPresetID, "on its way")
            write.open()
            await h.settle()
            XCTAssertEqual(h.model.activeSavedPresetID, preset.id)

            for fan in modes.keys {
                h.control.targetErrors = [:]
                h.model.applyPreset(.auto)
                await h.settle()
                h.control.targetErrors = [fan: .rejected("No.")]
                h.model.applySavedPreset(preset)
                await h.settle()
                XCTAssertEqual(h.model.status(for: h.model.fans[fan]), .notApplied)
                XCTAssertNil(h.model.activeSavedPresetID, "refused")
                XCTAssertFalse(h.model.canSaveCurrentAsPreset, "these choices are saved, whatever became of them")
            }
        }
    }

    func testASavedPresetIsNotActiveWhileAFanItLeavesOnAutoIsStillHeld() async {
        let preset = SavedPreset(name: "Left only", modes: [0: .custom(rpm: 2400)])
        let h = Harness()
        h.model.settings.savedPresets = [preset]
        await h.start()
        h.model.setCustomSpeed(3000, for: 1, isFinal: true)
        await h.settle()
        h.control.autoError = .rejected("No.")
        h.model.applySavedPreset(preset)
        await h.settle()
        XCTAssertEqual(h.control.forced, [0: 2400, 1: 3000])
        XCTAssertNil(h.model.activeSavedPresetID)
        XCTAssertFalse(h.model.canSaveCurrentAsPreset)

        h.control.autoError = nil
        await h.poll()
        XCTAssertEqual(h.model.activeSavedPresetID, preset.id)
    }

    func testASavedPresetStaysActiveWhileItsCurveMovesOrHasNoReading() async {
        let preset = SavedPreset(name: "Curve", modes: [0: .sensorBased(SensorCurve(sensor: .group(.cpu), minTempC: 55, maxTempC: 90))])
        let h = Harness()
        h.model.settings.savedPresets = [preset]
        await h.start()
        h.model.applySavedPreset(preset)
        await h.settle()
        let before = h.control.forced[0]

        let write = Gate()
        h.control.writeGate = write
        h.temperatures.set("Tp02", 80)
        let poll = Task { await h.model.refresh() }
        await waitUntil { write.waiting == 1 }
        XCTAssertTrue(h.model.isApplying(0))
        XCTAssertEqual(h.model.activeSavedPresetID, preset.id)
        write.open()
        await poll.value
        await h.settle()
        XCTAssertNotEqual(h.control.forced[0], before)
        XCTAssertEqual(h.model.activeSavedPresetID, preset.id)

        h.temperatures.readings = []
        await h.poll()
        XCTAssertTrue(h.control.forced.isEmpty)
        XCTAssertEqual(h.model.activeSavedPresetID, preset.id, "there is nothing for the curve to send")
    }

    func testNothingIsSavedAsAPresetWhileTheFansAreUnreadable() async {
        let h = Harness()
        await h.start()
        h.model.setCustomSpeed(2400, for: 0, isFinal: true)
        await h.settle()
        XCTAssertTrue(h.model.canSaveCurrentAsPreset)
        h.fans.error = .hardwareUnavailable("Fan read failed.")
        await h.poll()
        h.model.saveCurrentAsPreset(named: "Empty")
        XCTAssertTrue(h.model.settings.savedPresets.isEmpty)
    }

    func testASavedPresetLeavesTheChoicesAloneWhileTheFansAreUnreadable() async {
        let preset = SavedPreset(name: "Quiet", modes: [0: .custom(rpm: 2000)])
        let h = Harness()
        h.model.settings.savedPresets = [preset]
        await h.start()
        h.model.setCustomSpeed(2400, for: 0, isFinal: true)
        await h.settle()
        h.fans.error = .hardwareUnavailable("Fan read failed.")
        await h.poll()

        h.model.applySavedPreset(preset)
        XCTAssertNotNil(h.model.message, "the click must not seem to do nothing")
        await h.settle()
        XCTAssertEqual(h.model.mode(for: 0), .custom(rpm: 2400))
        XCTAssertEqual(h.control.forced, [0: 2400])
    }

    func testMenuBarSensorSelectionUsesChosenGroup() async {
        let h = Harness()
        await h.start()
        h.model.settings.unit = .celsius
        h.model.settings.readout = .temperature
        await h.settle()
        XCTAssertEqual(h.model.menuBarText, "66°", "defaults to hottest well-known sensor (CPU 66 C)")

        h.model.settings.menuBarSensor = .group(.battery)
        await h.settle()
        XCTAssertEqual(h.model.menuBarText, "31°", "switches immediately to Battery (31 C)")

        // A group with no sensors still owns the temperature slot.
        h.model.settings.menuBarSensor = .group(.memory)
        await h.settle()
        XCTAssertEqual(h.model.menuBarText, "—")
    }
}
