import XCTest
import FanControlCore
@testable import FanControlUI

private let curve = SensorCurve(sensor: .group(.cpu), minTempC: 50, maxTempC: 90)

@MainActor
private extension Harness {
    var autoCalls: Int { control.calls.filter { $0 == .setAllAuto || $0 == .setAuto(0) || $0 == .setAuto(1) }.count }
    func status(_ index: Int = 0) -> FanStatus { model.status(for: model.fans[index]) }
}

/// A speed the helper wouldn't or couldn't set.
@MainActor
final class FailedWriteTests: XCTestCase {
    func testARefusedCurveIsTriedOnceAndResumesWhenTheUserAppliesItAgain() async {
        let h = Harness()
        await h.start()
        h.control.targetError = .rejected("The helper said no.")
        h.model.setSensorCurve(curve, for: 0, isFinal: true)
        await h.settle()
        XCTAssertEqual(h.control.targetCalls.count, 1, "the reading that follows the failure doesn't send it again")
        XCTAssertEqual(h.model.message?.text, "The helper said no.")
        guard h.control.targetCalls.count == 1 else { h.control.targetError = nil; return await h.settle() }

        await h.poll(2)
        h.model.setPanelOpen(true)
        h.model.stopPolling()
        await h.settle()
        h.temperatures.set("Tp02", 85)
        await h.poll(2)
        h.model.setPanelOpen(false)
        await h.settle()
        h.temperatures.set("Tp02", 95)
        await h.poll(2)
        XCTAssertEqual(h.control.targetCalls.count, 1, "nor do polls, the panel or the temperature")
        XCTAssertEqual(h.model.mode(for: 0), .sensorBased(curve), "the curve is still what the user chose")
        XCTAssertEqual(h.status(), .notApplied)

        h.control.targetError = nil
        await h.poll()
        XCTAssertEqual(h.control.targetCalls.count, 1)
        h.model.setSensorCurve(curve, for: 0, isFinal: true)
        await h.settle()
        XCTAssertEqual(h.control.forced[0], 5779)
        h.temperatures.set("Tp02", 70)
        await h.poll()
        XCTAssertEqual(h.control.forced[0], 3500, "and it follows the temperature again")
    }

    func testARefusedCurveResumesAfterAnEditAModeSwitchOrAPreset() async {
        let edited = SensorCurve(sensor: .group(.cpu), minTempC: 40, maxTempC: 90)
        let preset = SavedPreset(name: "Mine", modes: [0: .sensorBased(curve)])
        let ways: [(String, @MainActor (AppModel) -> Void)] = [
            ("edit", { $0.setSensorCurve(edited, for: 0, isFinal: false) }),
            ("fixed", { $0.beginCustom(for: 0) }),
            ("silent", { $0.applyPreset(.silent) }),
            ("saved preset", { $0.applySavedPreset(preset) }),
            ("linked change from the other fan", { $0.settings.linkFans = true; $0.setSensorCurve(curve, for: 1, isFinal: true) }),
        ]
        for (name, act) in ways {
            let h = Harness()
            await h.start()
            h.control.targetError = .rejected("No.")
            h.model.setSensorCurve(curve, for: 0, isFinal: true)
            await h.settle()
            h.control.targetError = nil
            await h.settle()
            h.control.clearCalls()
            await h.poll()
            XCTAssertEqual(h.control.targetCalls.count, 0, name)
            act(h.model)
            await h.settle()
            XCTAssertNotNil(h.control.forced[0], name)
        }
    }

    func testReapplyingWhileThereIsNoReadingResumesOnceThereIsOne() async {
        let h = Harness()
        await h.start()
        h.control.targetError = .rejected("No.")
        h.model.setSensorCurve(curve, for: 0, isFinal: true)
        await h.settle()
        h.control.targetError = nil
        let readings = h.temperatures.readings
        h.temperatures.readings = []
        await h.poll()
        XCTAssertEqual(h.status(), .notApplied)

        h.model.setSensorCurve(curve, for: 0, isFinal: true)
        await h.settle()
        XCTAssertEqual(h.status(), .curveWithoutReading)
        h.temperatures.readings = readings
        await h.poll()
        XCTAssertEqual(h.control.forced[0], 3025)
    }

    func testEditingOneCurveLeavesTheOtherFansRefusedCurveAlone() async {
        let h = Harness()
        await h.start()
        h.control.targetError = .rejected("No.")
        h.model.setSensorCurve(curve, for: 0, isFinal: true)
        await h.settle()
        h.control.targetError = nil
        await h.settle()
        h.control.clearCalls()

        for start in stride(from: 41.0, through: 45, by: 1) {
            h.model.setSensorCurve(SensorCurve(sensor: .group(.cpu), minTempC: start, maxTempC: 90), for: 1, isFinal: false)
        }
        await h.settle()
        XCTAssertFalse(h.control.targetCalls.contains { $0.fan == 0 })
        XCTAssertNotNil(h.control.forced[1])
    }

    func testARefusedUpdateHandsTheFanBackInsteadOfHoldingItsOldSpeed() async {
        let h = Harness()
        await h.start()
        h.model.setSensorCurve(curve, for: 0, isFinal: true)
        await h.settle()
        XCTAssertEqual(h.control.forced[0], 3025)

        // It has warmed up, and the faster speed is refused while the old one stays held.
        h.control.clearCalls()
        h.control.targetError = .rejected("No.")
        h.temperatures.set("Tp02", 85)
        await h.model.refresh()
        await h.settle()
        XCTAssertEqual(h.control.targetCalls.count, 1)
        guard h.control.targetCalls.count == 1 else { h.control.targetError = nil; return await h.settle() }
        await h.poll(3)
        XCTAssertNil(h.control.forced[0], "macOS cools a warming Mac better than a speed nothing updates")
        XCTAssertEqual(h.control.count(.setAuto(0)), 1)
        XCTAssertEqual(h.control.targetCalls.count, 1)
        XCTAssertEqual(h.model.mode(for: 0), .sensorBased(curve))
        XCTAssertEqual(h.status(), .notApplied)
    }

    func testARefusedFixedSpeedDoesNotStayOnApplying() async {
        let h = Harness()
        h.control.writeDelayNanoseconds = 20_000_000
        await h.start()
        h.control.targetError = .rejected("The helper said no.")
        h.model.setCustomSpeed(3000, for: 0, isFinal: true)
        XCTAssertEqual(h.status(), .applying(custom: true))
        await h.settle()
        XCTAssertFalse(h.model.isApplying(0))
        XCTAssertEqual(h.status(), .notApplied)
        XCTAssertEqual(h.status().text, "Not applied")
        XCTAssertFalse(h.status().spoken.contains("applying"))

        h.control.targetError = nil
        h.model.setCustomSpeed(3000, for: 0, isFinal: true)
        await h.settle()
        XCTAssertEqual(h.status(), .holding(rpm: 3000))
    }

    func testACurveTheHelperNeverAnsweredForResumesWhenTheHelperIsBack() async {
        let h = Harness()
        await h.start()
        h.model.settings.readout = .temperature // with a reading in hand, the write goes out at once
        await h.settle()
        h.control.targetError = .helperUnreachable("Gone.")
        h.control.installed = false
        h.control.statusOverride = .unreachable(reason: "Gone.")
        h.model.setSensorCurve(curve, for: 0, isFinal: true)
        await h.settle()
        await h.poll(3)
        XCTAssertEqual(h.control.targetCalls.count, 1)

        h.control.targetError = nil
        h.control.installed = true
        h.control.statusOverride = nil
        await h.poll(2)
        XCTAssertEqual(h.control.forced[0], 3025, "nobody refused it, so it isn't stranded")
        XCTAssertNil(h.model.notice)
    }

    func testASpeedLostWithTheConnectionIsSentAgainWhenTheHelperAnswersAtOnce() async {
        let h = Harness()
        await h.start()
        h.model.settings.readout = .temperature
        await h.settle()
        h.control.nextTargetError = .rejected("No.")
        h.model.setSensorCurve(curve, for: 1, isFinal: true)
        await h.settle()
        h.control.clearCalls()

        h.control.nextTargetError = .helperUnreachable("The connection was lost.")
        h.model.setCustomSpeed(3000, for: 0, isFinal: true)
        await h.settle()
        XCTAssertTrue(h.model.controlAvailable, "the helper was never seen to be away")
        XCTAssertEqual(h.control.forced, [0: 3000])
        XCTAssertEqual(h.control.targetCalls.map(\.fan), [0, 0], "the curve it did refuse stays off")
        XCTAssertNil(h.model.notice)
    }

    func testASpeedWhoseConnectionIsLostEveryTimeIsGivenUpOn() async {
        let h = Harness()
        await h.start()
        h.control.targetError = .helperUnreachable("The connection was lost.")
        h.model.setCustomSpeed(3000, for: 0, isFinal: true)
        await h.settle()
        await h.poll(3)
        XCTAssertEqual(h.control.targetCalls.count, 1 + h.model.config.maxReapplies)
        XCTAssertEqual(h.model.notice, .stoppedReapplying)
        XCTAssertEqual(h.model.suspendedIntent, [0: .custom(rpm: 3000)])
    }

    func testAHelperRestartDuringAFailedFanReadStillBringsTheSpeedBack() async {
        let h = Harness()
        await h.start()
        h.model.setCustomSpeed(3000, for: 0, isFinal: true)
        await h.settle()
        h.control.clearCalls()

        h.control.dropControl(reason: nil)
        h.fans.error = .hardwareUnavailable("Fan read failed.")
        await h.poll(2)
        XCTAssertTrue(h.control.targetCalls.isEmpty)
        h.fans.error = nil
        await h.poll()
        XCTAssertEqual(h.control.forced, [0: 3000])
    }

    func testAReplacedSpeedIsNeverSentNorBlamedOnItsReplacement() async {
        let gone = SensorCurve(sensor: .sensor(id: "Tz01", name: "Not read yet"))
        let preset = SavedPreset(name: "Mine", modes: [0: .sensorBased(gone)])
        // Still in the queue, and taken off it but waiting out the slider's throttle.
        for throttled in [false, true] {
            let turn = Gate()
            let h = Harness { $0.holdThrottledSpeeds(at: turn) }
            await h.start()
            h.model.settings.readout = .temperature
            await h.settle()
            if throttled {
                h.model.setCustomSpeed(2500, for: 0, isFinal: true)
                await h.settle()
            }
            h.control.clearCalls()
            h.control.targetError = .rejected("No.")
            h.model.setCustomSpeed(3000, for: 0, isFinal: !throttled)
            if throttled { await waitUntil { turn.waiting == 1 } }
            h.model.applySavedPreset(preset)
            turn.open()
            await h.settle()
            XCTAssertTrue(h.control.targetCalls.isEmpty)
            XCTAssertFalse(h.model.failedFans.contains(0))
            XCTAssertNil(h.model.message)

            h.control.targetError = nil
            h.temperatures.readings.append(TemperatureReading(id: "Tz01", name: "Here now", group: .other, celsius: 70, isWellKnown: false))
            await h.poll()
            XCTAssertNotNil(h.control.forced[0])
        }
    }

    func testAHelperThatKeepsDyingOnTheWriteIsNotRetriedForever() async {
        let h = Harness()
        await h.start()
        h.control.targetError = .helperUnreachable("Crashed.")
        h.model.setSensorCurve(curve, for: 0, isFinal: true)
        await h.settle()
        for _ in 0..<8 {
            // Gone for one poll, back for the next, gone again on the write.
            h.control.installed = false
            h.control.statusOverride = .unreachable(reason: "Crashed.")
            await h.model.refresh()
            await h.settle()
            h.control.installed = true
            h.control.statusOverride = nil
            await h.model.refresh()
            await h.settle()
        }
        XCTAssertLessThanOrEqual(h.control.targetCalls.count, 1 + h.model.config.maxReapplies)
        XCTAssertEqual(h.model.notice, .stoppedReapplying)
        XCTAssertEqual(h.model.suspendedIntent?[0], .sensorBased(curve))

        h.control.targetError = nil
        h.model.restoreSuspendedSettings()
        await h.settle()
        XCTAssertEqual(h.control.forced[0], 3025, "restoring starts it afresh")
    }

    func testWakeGivesARefusedCurveOneMoreTry() async {
        let h = Harness()
        await h.start()
        h.control.targetError = .rejected("No.")
        h.model.setSensorCurve(curve, for: 0, isFinal: true)
        await h.settle()
        await h.model.systemWillSleep()
        h.control.clearCalls()
        // Slow enough that the curve's write has failed by the time waking re-applies speeds.
        h.control.stateDelayNanoseconds = 60_000_000
        await h.model.systemDidWake()
        h.model.stopPolling()
        await h.settle()
        h.control.stateDelayNanoseconds = 0
        XCTAssertEqual(h.control.targetCalls.count, 1, "still refused: once, not a loop")
        await h.poll(2)
        XCTAssertEqual(h.control.targetCalls.count, 1)

        await h.model.systemWillSleep()
        h.control.targetError = nil
        await h.model.systemDidWake()
        h.model.stopPolling()
        await h.settle()
        XCTAssertEqual(h.control.forced[0], 3025)
    }

    func testARelaunchTriesASavedCurveOnce() async {
        let store = InMemoryPreferenceStore()
        seed(store, settings: AppSettings(restoreOnLaunch: true), intent: [0: .sensorBased(curve)])
        let h = Harness(store: store)
        h.control.targetError = .rejected("No.")
        await h.start()
        XCTAssertEqual(h.control.targetCalls.count, 1)
        h.control.targetError = nil
        await h.poll(2)
        XCTAssertEqual(h.control.targetCalls.count, 1)

        let second = Harness(store: store)
        await second.start()
        XCTAssertEqual(second.control.forced[0], 3025)
    }

    func testAnAutoThatFailsIsRetriedWithThePollsNotInALoop() async {
        let h = Harness()
        await h.start()
        h.model.setCustomSpeed(3000, for: 0, isFinal: true)
        await h.settle()
        h.control.clearCalls()
        h.control.autoError = .rejected("Couldn't confirm automatic control.")
        h.model.setMode(.auto, for: 0)
        await h.settle()
        XCTAssertLessThanOrEqual(h.autoCalls, 2)
        guard h.autoCalls <= 2 else { h.control.autoError = nil; return await h.settle() }

        let before = h.autoCalls
        for _ in 0..<4 { await h.model.refresh(); await h.settle() }
        XCTAssertGreaterThan(h.autoCalls, before, "a fan the user wants back is never given up on")
        XCTAssertEqual(h.model.mode(for: 0), .auto)
        XCTAssertEqual(h.status(), .holding(rpm: 3000), "the card says who has the fan, not who should")
        XCTAssertLessThanOrEqual(h.autoCalls, before + 4)
        h.control.autoError = nil
        await h.poll(2)
        XCTAssertNil(h.control.forced[0])
        XCTAssertEqual(h.status(), .automatic)
    }
}

/// Rated limits that aren't whole numbers, or barely apart.
@MainActor
final class CurveEndpointTests: XCTestCase {
    func testACurveAtARatedEndSendsOneWriteWithFractionalLimits() async {
        for (celsius, expected) in [(95.0, 5999), (30.0, 1200)] {
            let h = Harness()
            h.fans.fans = [FanReading(index: 0, name: "Fan", currentRPM: 1500, minRPM: 1199.4, maxRPM: 5999.75, targetRPM: nil, isForced: false)]
            h.control.ranges[0] = (1199.4, 5999.75)
            h.temperatures.set("Tp02", celsius)
            h.temperatures.set("Tp01", 25)
            await h.start()
            h.model.setSensorCurve(curve, for: 0, isFinal: true)
            await h.settle()
            XCTAssertEqual(h.control.targetCalls.count, 1)
            guard h.control.targetCalls.count == 1 else { return h.model.applyPreset(.auto) }
            await h.poll(3)
            XCTAssertEqual(h.control.targetCalls.map(\.rpm), [expected])
        }
    }

    func testBothEndsOfARangeNarrowerThanTheSnappingCanBeChosen() async {
        for (low, high) in [(1199.75, 1201.25), (1200, 1202), (1200, 1210)] {
            let h = Harness()
            h.fans.fans = [FanReading(index: 0, name: "Fan", currentRPM: 1200, minRPM: low, maxRPM: high, targetRPM: nil, isForced: false)]
            h.control.ranges[0] = (low, high)
            await h.start()
            let top = Int(high)
            for (rpm, preset) in [(1200, FanPreset.silent), (top, .fullBlast)] {
                h.model.setCustomSpeed(Double(rpm), for: 0, isFinal: true)
                await h.settle()
                XCTAssertEqual(h.control.forced[0], rpm)
                XCTAssertEqual(h.model.activePreset, preset)
                h.model.applyPreset(preset)
                await h.settle()
                XCTAssertEqual(h.control.forced[0], rpm)
                XCTAssertEqual(h.model.activePreset, preset)
            }
        }
    }

    func testLinkedFansReachTheirEndsTogetherWithFractionalLimits() async {
        let h = Harness()
        h.fans.fans = [
            FanReading(index: 0, name: "Left", currentRPM: 1500, minRPM: 1199.4, maxRPM: 1800.9, targetRPM: nil, isForced: false),
            FanReading(index: 1, name: "Right", currentRPM: 1500, minRPM: 1000.5, maxRPM: 11999.5, targetRPM: nil, isForced: false),
        ]
        h.control.ranges = [0: (1199.4, 1800.9), 1: (1000.5, 11999.5)]
        await h.start()
        h.model.settings.linkFans = true
        h.model.setCustomSpeed(1800, for: 0, isFinal: true)
        await h.settle()
        XCTAssertEqual(h.control.forced, [0: 1800, 1: 11999])
        XCTAssertEqual(h.model.activePreset, .fullBlast)
        h.model.setCustomSpeed(1200, for: 0, isFinal: true)
        await h.settle()
        XCTAssertEqual(h.control.forced, [0: 1200, 1: 1001])
        XCTAssertEqual(h.model.activePreset, .silent)
    }
}

@MainActor
final class RevertIdentityTests: XCTestCase {
    private let reason = "The SMC no longer confirmed the requested fan state."

    private func held(_ configure: (Harness) -> Void = { _ in }) async -> Harness {
        let h = Harness()
        configure(h)
        await h.start()
        h.model.setCustomSpeed(3000, for: 0, isFinal: true)
        await h.settle()
        await h.poll()
        h.control.clearCalls()
        return h
    }

    func testASecondRevertWithTheSameWordingIsRespectedToo() async {
        let h = await held()
        h.control.dropControl(reason: reason, id: "first")
        await h.poll()
        XCTAssertEqual(h.model.notice, .reverted(reason: reason))

        h.model.restoreSuspendedSettings()
        await h.settle()
        await h.poll()
        XCTAssertEqual(h.control.forced[0], 3000)
        h.control.clearCalls()

        h.control.dropControl(reason: reason, id: "second")
        await h.poll(3)
        XCTAssertTrue(h.control.targetCalls.isEmpty, "the helper's decision isn't fought")
        XCTAssertEqual(h.model.notice, .reverted(reason: reason))
        XCTAssertEqual(h.model.suspendedIntent?[0], .custom(rpm: 3000))
    }

    func testARevertFromBeforeThisSessionDoesNotExplainALaterLoss() async {
        // Already there at first contact.
        let h = await held { $0.control.dropControl(reason: "Client heartbeat timed out.", id: "old") }
        XCTAssertNil(h.model.notice)
        h.control.dropControl(reason: "Client heartbeat timed out.", id: "old")
        await h.poll()
        XCTAssertEqual(h.control.targetCalls.map(\.rpm), [3000], "a benign loss, re-applied")
        XCTAssertNil(h.model.notice)
    }

    func testAHelperRestartClearsTheIDAndIsABenignLoss() async {
        let h = await held { $0.control.dropControl(reason: "Old.", id: "old") }
        h.control.dropControl(reason: nil)
        await h.poll()
        XCTAssertEqual(h.control.forced[0], 3000)
        XCTAssertNil(h.model.notice)

        // The restarted helper's own first revert still counts, even in the same words.
        h.control.clearCalls()
        h.control.dropControl(reason: "Old.", id: "new")
        await h.poll(2)
        XCTAssertTrue(h.control.targetCalls.isEmpty)
        XCTAssertEqual(h.model.notice, .reverted(reason: "Old."))
    }
}

/// A curve whose temperatures stop coming.
@MainActor
final class MissingReadingsTests: XCTestCase {
    func testAnEmptyPollHandsTheFanBackOnceAndTheCurveResumesByItself() async {
        let h = Harness()
        await h.start()
        h.model.setSensorCurve(curve, for: 0, isFinal: true)
        await h.settle()
        XCTAssertEqual(h.control.forced[0], 3025)
        let readings = h.temperatures.readings

        h.control.clearCalls()
        h.temperatures.readings = []
        await h.poll(4)
        XCTAssertNil(h.control.forced[0], "no reading, so no speed is held blind")
        XCTAssertEqual(h.control.calls.filter { $0 != .state }, [.setAuto(0)], "handed back once")
        XCTAssertEqual(h.model.mode(for: 0), .sensorBased(curve))
        XCTAssertEqual(h.status(), .curveWithoutReading)
        XCTAssertNil(h.model.notice)
        XCTAssertTrue(h.model.helperCanSleep, "nothing to send until there is a reading")
        XCTAssertGreaterThan(h.control.disconnectCount, 0)
        XCTAssertEqual(h.activity.held, 0)
        XCTAssertLessThanOrEqual(h.model.pollInterval, FanSafetyLimits.heartbeatInterval / 2, "still looking for one")

        h.temperatures.readings = readings
        await h.poll()
        XCTAssertFalse(h.model.helperCanSleep)
        XCTAssertEqual(h.activity.held, 1)
        XCTAssertEqual(h.control.forced[0], 3025)
        XCTAssertEqual(h.status(), .curve(sensor: "CPU", rpm: 3025))
    }

    func testTheClosedPanelLeavesTheHelperAloneUntilTheCurveHasAReading() async {
        let h = Harness { config in
            config.foregroundInterval = 0.005
            config.backgroundInterval = 0.005
            config.sleeper = { seconds in try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
        }
        let readings = h.temperatures.readings
        h.temperatures.readings = []
        await h.start()
        h.model.setSensorCurve(curve, for: 0, isFinal: true)
        await h.settle()
        XCTAssertEqual(h.status(), .curveWithoutReading)
        await waitUntil { h.control.disconnectCount > 0 }
        h.control.clearCalls()
        h.temperatures.clearReads()
        h.model.startPolling()
        await waitUntil { h.temperatures.reads.count >= 4 }
        XCTAssertEqual(h.control.calls, [], "the daemon stays gone")
        XCTAssertEqual(h.activity.held, 0)

        h.temperatures.readings = readings
        await waitUntil { h.control.forced[0] != nil }
        h.model.stopPolling()
        await h.settle()
        XCTAssertEqual(h.control.forced, [0: 3025])
        XCTAssertEqual(h.activity.held, 1)
    }

    func testAFixedSpeedBesideACurveWithoutAReadingKeepsTheHelper() async {
        let h = Harness()
        h.temperatures.readings = []
        await h.start()
        h.model.setCustomSpeed(3000, for: 1, isFinal: true)
        h.model.setSensorCurve(curve, for: 0, isFinal: true)
        await h.settle()
        XCTAssertFalse(h.model.helperCanSleep)
        XCTAssertEqual(h.activity.held, 1)
    }

    func testAReadThatHasNotFinishedIsNotAnEmptyOne() async {
        let h = Harness()
        await h.start()
        h.model.setCustomSpeed(3000, for: 0, isFinal: true)
        await h.settle()
        h.control.clearCalls()

        // Icon only and the panel closed: nothing has read a temperature yet.
        h.temperatures.readDelay = 0.4
        h.model.setSensorCurve(curve, for: 0, isFinal: true)
        await waitUntil { h.temperatures.readsStarted == 1 }
        XCTAssertTrue(h.temperatures.reads.isEmpty)
        XCTAssertEqual(h.control.forced[0], 3000)
        XCTAssertNotEqual(h.status(), .curveWithoutReading)
        await h.settle()
        XCTAssertEqual(h.autoCalls, 0, "from the old speed straight to the curve's")
        XCTAssertNotNil(h.control.forced[0])
    }

    func testLaunchDoesNotHandBackBeforeTheFirstReading() async {
        let store = InMemoryPreferenceStore()
        seed(store, settings: AppSettings(restoreOnLaunch: true), intent: [0: .sensorBased(curve)])
        let h = Harness(store: store)
        h.temperatures.readDelay = 0.05
        await h.start()
        XCTAssertEqual(h.autoCalls, 0)
        XCTAssertEqual(h.control.forced[0], 3025)
    }

    func testAHandBackThatFailsIsNotSentInALoop() async {
        let h = Harness()
        await h.start()
        h.model.setSensorCurve(curve, for: 0, isFinal: true)
        await h.settle()
        h.control.clearCalls()
        h.control.autoError = .rejected("No.")
        h.temperatures.readings = []
        await h.model.refresh()
        await h.settle()
        XCTAssertLessThanOrEqual(h.autoCalls, 2)
        XCTAssertGreaterThanOrEqual(h.autoCalls, 1)
        h.control.autoError = nil
        await h.poll(2)
        XCTAssertNil(h.control.forced[0])
    }
}

/// A curve whose fan can't be read, which loses every other fan's reading too.
@MainActor
final class MissingFansTests: XCTestCase {
    private let unreadable = FanControlError.hardwareUnavailable("Fan read failed.")

    func testALostFanListHandsTheCurvesFanBackAndTheCurveResumesByItself() async {
        let noRange = FakeFans.standard.map {
            FanReading(index: $0.index, name: $0.name, currentRPM: $0.currentRPM, minRPM: 0, maxRPM: 0, targetRPM: nil, isForced: false)
        }
        // Failed, empty, without this fan and without its range, each with and without temperatures.
        let reads: [(fans: [FanReading], error: FanControlError?)] = [
            (FakeFans.standard, unreadable), ([], nil), ([FakeFans.standard[1]], nil), (noRange, nil),
        ]
        for (number, read) in reads.enumerated() {
            for hasTemperatures in [false, true] {
                let name = "read \(number), temperatures: \(hasTemperatures)"
                let h = Harness()
                await h.start()
                h.model.setSensorCurve(curve, for: 0, isFinal: true)
                h.model.setCustomSpeed(3000, for: 1, isFinal: true)
                await h.settle()
                XCTAssertEqual(h.control.forced, [0: 3025, 1: 3000])
                let readings = h.temperatures.readings

                h.control.clearCalls()
                h.fans.fans = read.fans
                h.fans.error = read.error
                if !hasTemperatures { h.temperatures.readings = [] }
                await h.poll(3)
                XCTAssertEqual(h.control.forced, [1: 3000], "\(name): the fixed speed needs no reading")
                XCTAssertEqual(h.control.calls.filter { $0 != .state }, [.setAuto(0)], "\(name): handed back once")
                XCTAssertEqual(PreferencesCoder(store: h.store).loadIntent(), [0: .sensorBased(curve), 1: .custom(rpm: 3000)], name)
                XCTAssertNil(h.model.notice, name)

                h.fans.fans = FakeFans.standard
                h.fans.error = nil
                h.temperatures.readings = readings
                await h.poll()
                XCTAssertEqual(h.control.forced, [0: 3025, 1: 3000], name)
            }
        }
    }

    func testACurveWhoseUpdateFailedIsHandedBackTooOnceTheFansAreLost() async {
        for error in [FanControlError.helperUnreachable("The request timed out."), .rejected("No.")] {
            let h = Harness()
            await h.start()
            h.model.setSensorCurve(curve, for: 0, isFinal: true)
            await h.settle()

            // A new speed is on its way when a read that finds no fans comes in.
            let read = HardwareReadGate(), write = Gate()
            h.fans.fans = []
            h.fans.readGate = read
            let poll = Task { await h.model.refresh() }
            await waitUntil { read.waiting }
            h.control.writeGate = write
            h.control.nextTargetError = error
            let steeper = SensorCurve(sensor: .group(.cpu), minTempC: 40, maxTempC: 70)
            h.model.setSensorCurve(steeper, for: 0, isFinal: true)
            await waitUntil { write.waiting == 1 }
            read.open()
            await waitUntil { h.model.latestFans.isEmpty }
            write.open()
            await poll.value
            await h.settle()
            await h.poll()
            XCTAssertEqual(h.control.forced, [:], "\(error)")
            XCTAssertEqual(h.model.mode(for: 0), .sensorBased(steeper))
        }
    }

    func testAFailedHandBackIsRetriedWhileTheFansAreUnreadable() async {
        let h = Harness()
        await h.start()
        h.model.setCustomSpeed(3250, for: 0, isFinal: true)
        h.model.setCustomSpeed(3000, for: 1, isFinal: true)
        await h.settle()
        h.control.autoError = .rejected("No.")
        h.model.setMode(.auto, for: 0)
        await h.settle()
        h.fans.error = unreadable
        await h.poll()
        XCTAssertEqual(h.control.forced, [0: 3250, 1: 3000])

        h.control.autoError = nil
        await h.poll()
        XCTAssertEqual(h.control.forced, [1: 3000], "Auto needs no reading")
    }

    func testFullSpeedInTheHeatIsKeptWhileTheFansAreUnreadable() async {
        let h = Harness()
        await h.start()
        h.temperatures.set("Tp02", 101)
        h.model.setSensorCurve(curve, for: 0, isFinal: true)
        await h.settle()
        h.control.failsafe = true
        await h.poll()
        XCTAssertEqual(h.model.suspendedIntent, [0: .sensorBased(curve)])
        XCTAssertEqual(h.control.forced, [0: 5779])

        h.control.clearCalls()
        h.fans.error = unreadable
        await h.poll(2)
        XCTAssertEqual(h.autoCalls, 0, "macOS couldn't cool harder")
        XCTAssertEqual(h.control.forced, [0: 5779])
    }

    func testFullSpeedIsKeptWhenTheHeatRefusesASlowerOneAsTheFansAreLost() async {
        let h = Harness()
        await h.start()
        h.temperatures.set("Tp02", 101)
        h.model.setSensorCurve(curve, for: 0, isFinal: true)
        await h.settle()
        XCTAssertEqual(h.control.forced, [0: 5779])

        let read = HardwareReadGate(), write = Gate()
        h.fans.fans = []
        h.fans.readGate = read
        h.temperatures.set("Tp02", 80)
        h.control.failsafe = true
        h.control.writeGate = write
        let poll = Task { await h.model.refresh() }
        await waitUntil { read.waiting }
        h.model.setSensorCurve(SensorCurve(sensor: .group(.gpu), minTempC: 50, maxTempC: 90), for: 0, isFinal: true)
        await waitUntil { write.waiting == 1 }
        read.open()
        await waitUntil { h.model.latestFans.isEmpty }
        write.open()
        await poll.value
        await h.settle()
        await h.poll()
        XCTAssertTrue(h.model.failsafeActive)
        XCTAssertTrue(h.model.failedFans.contains(0))
        XCTAssertEqual(h.control.forced, [0: 5779])

        h.control.failsafe = false
        await h.poll()
        XCTAssertEqual(h.control.forced, [:], "cooled down, and still nothing to go by")
    }

    /// The helper forgets its reverts when it exits, and with the fans unreadable the app can't
    /// yet tell which speeds this one ended.
    func testTheHelperStaysUntilARevertItReportedHasBeenActedOn() async {
        let h = Harness()
        await h.start()
        h.model.setCustomSpeed(3250, for: 0, isFinal: true)
        await h.settle()
        h.control.clearCalls()

        h.fans.error = unreadable
        h.control.dropControl(reason: "The SMC reclaimed control.")
        await h.poll(2)
        XCTAssertFalse(h.model.helperCanSleep)
        XCTAssertEqual(h.control.disconnectCount, 0)

        h.fans.error = nil
        await h.poll()
        XCTAssertEqual(h.model.notice, .reverted(reason: "The SMC reclaimed control."))
        XCTAssertTrue(h.control.targetCalls.isEmpty)
        XCTAssertTrue(h.model.helperCanSleep)
    }
}

@MainActor
final class IdleDisconnectTests: XCTestCase {
    func testClosingThePanelLetsARefreshFinishBeforeTheHelperGoes() async {
        let h = Harness()
        await h.start()
        h.model.setPanelOpen(true)
        h.model.stopPolling()
        await h.settle()

        let answer = Gate()
        h.control.stateGate = answer
        h.control.clearCalls()
        let poll = Task { await h.model.refresh() }
        await waitUntil { answer.waiting == 1 }
        h.model.setPanelOpen(false)
        XCTAssertFalse(h.model.helperCanSleep, "the helper is still answering")
        XCTAssertEqual(h.control.disconnectCount, 0)

        answer.open()
        await poll.value
        await waitUntil { h.control.disconnectCount > 0 }
        XCTAssertGreaterThan(h.control.disconnectCount, 0, "and is let go once it has")
        XCTAssertEqual(h.control.cutOffReads, 0)
        XCTAssertEqual(h.control.count(.status), 0)
    }

    /// The poll loop doesn't wait for the helper, so nothing but the reply itself is left to
    /// let it go.
    func testALateReplyToAPollThatDidNotWaitStillLetsTheHelperGo() async {
        let h = Harness { config in
            config.foregroundInterval = 0.005
            config.sleeper = { seconds in try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
        }
        await h.start()
        let answer = Gate()
        h.control.stateGate = answer
        h.model.setPanelOpen(true)
        await waitUntil { !h.model.temperatures.isEmpty && answer.waiting == 1 }
        h.model.stopPolling()
        h.control.clearCalls()
        h.model.setPanelOpen(false)
        XCTAssertFalse(h.model.helperCanSleep)
        answer.open()
        await waitUntil { h.control.disconnectCount > 0 }
        XCTAssertGreaterThan(h.control.disconnectCount, 0)
        XCTAssertEqual(h.control.cutOffReads, 0)
    }
}

/// macOS is told not to throttle the app only while there are speeds to keep.
@MainActor
final class ActivityTests: XCTestCase {
    func testHeldFromManualControlUntilAuto() async {
        let h = Harness()
        await h.start()
        await h.poll()
        XCTAssertEqual(h.activity.begun, 0, "nothing is held on Auto")

        h.model.applyPreset(.silent)
        XCTAssertEqual(h.activity.held, 1)
        await h.settle()
        h.model.setCustomSpeed(3000, for: 0, isFinal: true)
        h.model.setSensorCurve(curve, for: 1, isFinal: true)
        await h.settle()
        await h.poll(3)
        XCTAssertEqual(h.activity.begun, 1, "one activity however much changes")

        h.model.applyPreset(.auto)
        await h.settle()
        XCTAssertEqual(h.activity.held, 0)
        XCTAssertEqual(h.activity.mostAtOnce, 1)
    }

    func testReleasedForSleepAndTakenUpAgainOnWake() async {
        let h = Harness()
        await h.start()
        h.model.applyPreset(.fullBlast)
        await h.settle()
        await h.model.systemWillSleep()
        XCTAssertEqual(h.activity.held, 0)
        await h.model.systemDidWake()
        h.model.stopPolling()
        await h.settle()
        XCTAssertEqual(h.activity.held, 1)
        XCTAssertEqual(h.activity.mostAtOnce, 1)
    }

    func testReleasedOnQuitSuspensionAndRemoval() async {
        let quitting = Harness()
        await quitting.start()
        quitting.model.applyPreset(.silent)
        await quitting.settle()
        await quitting.model.prepareForQuit()
        XCTAssertEqual(quitting.activity.held, 0)
        XCTAssertEqual(quitting.activity.begun, 1)

        let reverted = Harness()
        await reverted.start()
        reverted.model.applyPreset(.silent)
        await reverted.settle()
        reverted.control.dropControl(reason: "Too hot.", failsafe: true)
        await reverted.poll()
        XCTAssertEqual(reverted.activity.held, 0)
        XCTAssertEqual(reverted.activity.begun, 1)

        let removed = Harness()
        await removed.start()
        removed.model.applyPreset(.silent)
        await removed.settle()
        await removed.model.removeHelper()
        XCTAssertEqual(removed.activity.held, 0)
        XCTAssertEqual(removed.activity.begun, 1)
    }

    func testNotHeldForSpeedsThatAreNotApplied() async {
        let h = Harness()
        await h.start()
        h.control.targetError = .rejected("No.")
        h.model.setCustomSpeed(3000, for: 0, isFinal: true)
        await h.settle()
        XCTAssertEqual(h.activity.begun, 1)
        XCTAssertEqual(h.activity.held, 0, "refused: macOS has the fan")

        let store = InMemoryPreferenceStore()
        seed(store, intent: [0: .custom(rpm: 3000)])
        let noHelper = Harness(installed: false, store: store)
        await noHelper.start()
        XCTAssertEqual(noHelper.activity.begun, 0)
    }
}

@MainActor
final class LaunchAndWakeRecoveryTests: XCTestCase {
    func testSavedFixedSpeedWaitsForAUsableFanRead() async {
        let store = InMemoryPreferenceStore()
        seed(store, intent: [0: .custom(rpm: 3000)])
        let h = Harness(store: store)
        h.fans.error = .hardwareUnavailable("Fan read failed.")
        await h.start()
        XCTAssertTrue(h.control.targetCalls.isEmpty)
        XCTAssertEqual(h.model.mode(for: 0), .custom(rpm: 3000))

        h.fans.error = nil
        await h.poll()
        XCTAssertEqual(h.control.targetCalls.map(\.rpm), [3000])
    }

    func testSuccessfulEmptyFanReadFinishesStartupAndLetsTheHelperGo() async {
        let store = InMemoryPreferenceStore()
        seed(store, intent: [0: .custom(rpm: 3000)])
        let h = Harness(store: store)
        h.fans.error = .hardwareUnavailable("Fan read failed.")
        await h.start()
        XCTAssertFalse(h.model.helperCanSleep)

        h.fans.error = nil
        h.fans.fans = []
        await h.poll()
        XCTAssertTrue(h.model.isFanless)
        XCTAssertTrue(h.model.helperCanSleep)
        XCTAssertTrue(h.control.targetCalls.isEmpty)
        XCTAssertEqual(PreferencesCoder(store: store).loadIntent(), [0: .custom(rpm: 3000)])
        await waitUntil { h.control.disconnectCount > 0 }
        XCTAssertGreaterThan(h.control.disconnectCount, 0)
    }

    func testARevertAfterAFirstAnswerWithoutAnyFansIsThisSessionsOwn() async {
        let store = InMemoryPreferenceStore()
        seed(store, intent: [0: .custom(rpm: 3000)])
        let h = Harness(store: store)
        h.fans.error = .hardwareUnavailable("Fan read failed.")
        await h.start()

        h.fans.error = nil
        h.control.dropControl(reason: "The SMC reclaimed control.", id: "since-launch")
        await h.poll(2)
        XCTAssertTrue(h.control.targetCalls.isEmpty)
        XCTAssertEqual(h.model.notice, .reverted(reason: "The SMC reclaimed control."))
    }

    func testFixedAndCurveResumeWhenTheHelperReturnsAfterWake() async {
        let h = await sleepingWithTwoSpeeds()
        await wakeWithoutHelper(h)
        await h.poll(2)

        XCTAssertEqual(h.control.forced, [0: 3250, 1: 3225])
        XCTAssertEqual(h.control.targetCalls.map(\.fan).sorted(), [0, 1])
    }

    func testWakeRespectsANewSafetyRevertWhenTheHelperReturns() async {
        let h = await sleepingWithTwoSpeeds()
        await wakeWithoutHelper(h)
        h.control.dropControl(reason: "The SMC reclaimed control.", id: "during-sleep")
        await h.poll(2)

        XCTAssertTrue(h.control.targetCalls.isEmpty)
        XCTAssertEqual(h.model.notice, .reverted(reason: "The SMC reclaimed control."))
    }

    func testSleepDuringStartupLeavesTheSavedFixedSpeedPending() async {
        let store = InMemoryPreferenceStore()
        seed(store, intent: [0: .custom(rpm: 3000)])
        let h = Harness(store: store)
        h.fans.error = .hardwareUnavailable("Fan read failed.")
        await h.start()
        await h.model.systemWillSleep()

        h.fans.error = nil
        await h.model.systemDidWake()
        h.model.stopPolling()
        await h.settle()

        XCTAssertEqual(h.control.targetCalls.map(\.rpm), [3000])
    }

    func testWakeWaitsForAFreshTemperatureBeforeSendingACurveTarget() async {
        let h = await sleepingWithTwoSpeeds()
        h.temperatures.readDelay = 0.06
        h.temperatures.readings = []
        await h.model.systemDidWake()
        h.model.stopPolling()
        await h.settle()

        XCTAssertEqual(h.control.targetCalls.map(\.fan), [0])
        XCTAssertEqual(h.control.forced, [0: 3250])
    }

    func testChoosingAutoWhileWakeRecoveryAwaitsAFanReadCancelsIt() async {
        let h = await sleepingWithTwoSpeeds()
        await wakeWithoutHelper(h)
        h.fans.error = .hardwareUnavailable("Fan read failed.")
        await h.poll()
        XCTAssertTrue(h.model.controlAvailable)
        h.model.applyPreset(.auto)
        await h.settle()
        h.fans.error = nil
        await h.poll(2)

        XCTAssertTrue(h.control.targetCalls.isEmpty)
        XCTAssertTrue(h.control.forced.isEmpty)
    }

    private func sleepingWithTwoSpeeds() async -> Harness {
        let h = Harness()
        await h.start()
        h.model.setCustomSpeed(3250, for: 0, isFinal: true)
        h.model.setSensorCurve(curve, for: 1, isFinal: true)
        await h.settle()
        await h.model.systemWillSleep()
        h.control.clearCalls()
        return h
    }

    private func wakeWithoutHelper(_ h: Harness) async {
        h.control.installed = false
        h.control.statusOverride = .unreachable(reason: "Waking up.")
        await h.model.systemDidWake()
        h.model.stopPolling()
        await h.settle()
        XCTAssertFalse(h.model.controlAvailable)
        XCTAssertNil(h.model.message, "what got no answer is sent again, not complained about")
        h.control.clearCalls()
        h.control.installed = true
        h.control.statusOverride = nil
    }
}

@MainActor
final class QueuedRefusalTests: XCTestCase {
    func testSafetyRevertStopsTheRemainingPresetAndLinkedTargets() async {
        for linked in [false, true] {
            let h = await holdingBothFans()
            h.control.targetErrors = [0: .rejected("The SMC reclaimed control.")]
            if linked {
                h.model.settings.linkFans = true
                h.model.setCustomSpeed(3500, for: 0, isFinal: true)
            } else {
                h.model.applyPreset(.silent)
            }
            await waitUntil { !h.control.targetCalls.isEmpty }
            h.control.dropControl(reason: "The SMC reclaimed control.", id: "preflight")
            await h.settle()

            XCTAssertEqual(h.control.targetCalls.map(\.fan), [0])
            XCTAssertTrue(h.control.forced.isEmpty)
            XCTAssertEqual(h.model.notice, .reverted(reason: "The SMC reclaimed control."))
        }
    }

    func testARefusedFanDoesNotStopTheOtherFanWhenThereWasNoRevert() async {
        let h = await holdingBothFans()
        h.control.targetErrors = [0: .rejected("Unusable range.")]
        h.model.applyPreset(.silent)
        await h.settle()

        XCTAssertEqual(h.control.targetCalls.map(\.fan), [0, 1])
        XCTAssertEqual(h.control.forced, [0: 5779, 1: 1200])
        XCTAssertNil(h.model.notice)
    }

    func testNewerFullBlastIsSentEvenIfTheOlderPresetCausedARevert() async {
        let h = await holdingBothFans()
        h.model.applyPreset(.silent)
        await waitUntil { !h.control.targetCalls.isEmpty }
        h.control.failsafe = true
        h.control.dropControl(reason: "Thermal safety.", id: "thermal", failsafe: true)
        h.model.applyPreset(.fullBlast)
        await h.settle()

        XCTAssertEqual(h.control.targetCalls.map(\.rpm), [1200, 5779, 6241])
        XCTAssertEqual(h.control.forced, [0: 5779, 1: 6241])
        XCTAssertNil(h.model.notice, "nothing was set aside")
    }

    func testRecoveryChecksARevertBeforeRetryingTargetsWhenTheRefusalCheckCannotReachTheHelper() async {
        let h = await holdingBothFans()
        h.control.targetErrors = [0: .rejected("The SMC reclaimed control.")]
        h.model.applyPreset(.silent)
        await waitUntil { !h.control.targetCalls.isEmpty }
        h.control.installed = false
        h.control.statusOverride = .unreachable(reason: "Not answering.")
        await h.settle()
        XCTAssertEqual(h.control.targetCalls.map(\.fan), [0])

        h.control.dropControl(reason: "The SMC reclaimed control.", id: "during-outage")
        h.control.targetErrors = [:]
        h.control.installed = true
        h.control.statusOverride = nil
        await h.poll()
        XCTAssertEqual(h.control.targetCalls.map(\.fan), [0])
        XCTAssertEqual(h.model.notice, .reverted(reason: "The SMC reclaimed control."))
    }

    func testNewerFixedChoiceSurvivesAnOlderPresetRefusal() async {
        let h = await holdingBothFans()
        h.control.targetErrors = [0: .rejected("The SMC reclaimed control.")]
        h.control.stateDelayNanoseconds = 150_000_000
        h.model.applyPreset(.silent)
        await waitUntil { !h.control.targetCalls.isEmpty }
        h.control.dropControl(reason: "The SMC reclaimed control.", id: "preflight")
        await waitUntil { h.control.stateCallCount == 1 }
        XCTAssertEqual(h.control.targetCalls.map(\.fan), [0], "pause until the helper answers")
        h.control.targetErrors = [:]
        h.model.setCustomSpeed(3600, for: 0, isFinal: true)
        await h.settle()

        XCTAssertEqual(h.control.targetCalls.map(\.rpm), [1200, 3600])
        XCTAssertEqual(h.control.forced, [0: 3600])
        XCTAssertEqual(h.model.suspendedIntent, [1: .custom(rpm: 1200)])
    }

    private func holdingBothFans() async -> Harness {
        let h = Harness()
        await h.start()
        h.model.applyPreset(.fullBlast)
        await h.settle()
        h.control.clearCalls()
        h.control.writeDelayNanoseconds = 60_000_000
        return h
    }
}

@MainActor
final class SleepRecoveryTests: XCTestCase {
    func testAThrottledTargetDoesNotGetSentOnceSleepStarts() async {
        let turn = Gate()
        let h = Harness { $0.holdThrottledSpeeds(at: turn) }
        await h.start()
        h.model.setCustomSpeed(3000, for: 0, isFinal: true)
        await h.settle()
        h.control.clearCalls()

        h.model.setCustomSpeed(3300, for: 0, isFinal: false)
        await waitUntil { turn.waiting == 1 }
        let sleep = Task { await h.model.systemWillSleep() }
        await waitUntil { h.model.isAsleep }
        turn.open()
        await sleep.value
        await h.settle()
        XCTAssertTrue(h.control.targetCalls.isEmpty)
        XCTAssertEqual(h.control.count(.setAllAuto), 1)
    }

    func testWakeWaitsForHandBackAndASecondSleepSupersedesIt() async {
        let h = Harness()
        await h.start()
        h.model.applyPreset(.silent)
        await h.settle()
        h.control.clearCalls()
        let handBack = Gate()
        h.control.writeGate = handBack

        let firstSleep = Task { await h.model.systemWillSleep() }
        await waitUntil { handBack.waiting == 1 }
        var isWaking = false
        let wake = Task {
            isWaking = true
            await h.model.systemDidWake()
        }
        await waitUntil { isWaking } // and so as far as it gets while the hand-back runs
        XCTAssertTrue(h.model.isAsleep, "wake waits for the previous hand-back")
        let secondSleep = h.model.beginSystemSleep()
        handBack.open()
        _ = await secondSleep.value
        await firstSleep.value
        await wake.value
        XCTAssertTrue(h.model.isAsleep)
        XCTAssertTrue(h.control.targetCalls.isEmpty)
        XCTAssertEqual(h.control.count(.setAllAuto), 1)
        h.model.stopPolling()
    }
}
