import XCTest
import Observation
import FanControlCore
@testable import FanControlUI

/// Runs the main actor's other work until `condition` holds (or `timeout` passes).
@MainActor
func waitUntil(timeout: TimeInterval = 2, until condition: () -> Bool) async {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() && Date() < deadline { try? await Task.sleep(nanoseconds: 1_000_000) }
}

@MainActor
final class TemperatureReadPathTests: XCTestCase {
    func testSummaryUpdatesWithoutReplacingTheFullListAndExpandsDuringAPoll() async {
        let h = Harness()
        await h.start()
        h.model.setSummaryOnly(true)
        h.model.setPanelOpen(true)
        h.model.stopPolling()
        await h.settle()
        XCTAssertEqual(h.temperatures.reads, [false])
        let full = h.model.temperatures
        h.temperatures.set("Tp02", 82)
        await h.poll()
        XCTAssertEqual(h.temperatures.reads.last, true)
        XCTAssertEqual(h.model.headlineTemperatures.first?.celsius, 82)
        XCTAssertEqual(h.model.temperatures, full)

        h.temperatures.readings.removeAll { $0.id == "Tp02" }
        await h.poll()
        XCTAssertEqual(h.model.headlineTemperatures.first?.celsius, 61, "don't keep a stale peak")
        h.temperatures.clearReads()
        let gate = HardwareReadGate()
        h.temperatures.readGate = gate
        let poll = Task { await h.model.refresh() }
        await waitUntil { gate.waiting }
        XCTAssertTrue(gate.waiting)
        h.model.setSummaryOnly(false)
        h.temperatures.set("Tx9Z", 75)
        h.temperatures.readGate = nil
        gate.open()
        await poll.value
        await h.settle()
        XCTAssertEqual(h.temperatures.reads, [true, false])
        XCTAssertEqual(h.model.temperatures, h.temperatures.readings)
        XCTAssertEqual(h.model.visibleSensorCount, 3)
        h.model.settings.showAllSensors = true
        XCTAssertEqual(h.model.visibleSensorCount, 4)
    }

    func testCompactPanelFallsBackToUnnamedReadingsAndReopensWithAFullRead() async {
        let h = Harness()
        await h.start()
        h.model.setSummaryOnly(true)
        h.model.setPanelOpen(true)
        h.model.stopPolling()
        await h.settle()
        let original = h.temperatures.readings
        h.temperatures.readings = original.filter { !$0.isWellKnown }
        await h.poll()
        XCTAssertEqual(h.model.headlineTemperatures.map(\.celsius), [70])
        h.temperatures.readings = []
        await h.poll()
        XCTAssertTrue(h.model.headlineTemperatures.isEmpty)
        h.model.setPanelOpen(false)
        h.temperatures.readings = original
        h.temperatures.set("Tx9Z", 80)
        h.model.setPanelOpen(true)
        h.model.stopPolling()
        await h.settle()
        XCTAssertEqual(h.temperatures.reads, [false, true, true, false])
        XCTAssertEqual(h.model.temperatures, h.temperatures.readings)
    }

    func testSummaryKeepsFullReadsForFanlessMacsCurvesAndSelectedGroups() async {
        let h = Harness()
        await h.start()
        h.model.setPanelOpen(true)
        h.model.stopPolling()
        await h.settle()
        h.model.setSummaryOnly(true)
        h.model.settings.menuBarSensor = .group(.cpu)
        h.model.settings.readout = .temperature
        await h.settle()
        XCTAssertEqual(h.temperatures.reads.last, false)
        h.model.settings.readout = .iconOnly
        h.model.setSensorCurve(.recommended(), for: 0, isFinal: true)
        await h.settle()
        XCTAssertNotNil(h.control.forced[0])
        h.temperatures.readings.removeAll()
        await h.poll()
        XCTAssertEqual(h.temperatures.reads.last, false)
        XCTAssertNil(h.control.forced[0])
        XCTAssertTrue(h.model.headlineTemperatures.isEmpty)

        let air = Harness()
        air.fans.fans = []
        await air.start()
        air.model.setPanelOpen(true)
        air.model.stopPolling()
        await air.settle()
        air.model.setSummaryOnly(true)
        air.temperatures.set("Tx9Z", 76)
        await air.poll()
        XCTAssertEqual(air.temperatures.reads.last, false)
        XCTAssertEqual(air.model.temperatures, air.temperatures.readings)
    }

    func testTemperaturePriorityTiesAndUnnamedFallback() async {
        let h = Harness()
        let groups: [SensorGroup] = [.memory, .cpu, .battery, .gpu, .storage, .cpu, .power]
        h.temperatures.readings = groups.enumerated().map { i, group in
            TemperatureReading(id: "\(i)", name: "Sensor \(i)", group: group,
                               celsius: group == .power ? 87 : 60, isWellKnown: group != .power)
        }
        h.model.setPanelOpen(true)
        await h.poll()
        XCTAssertEqual(h.model.headlineTemperatures.map(\.group), [.cpu, .gpu, .storage, .battery])
        XCTAssertEqual(h.model.headlineTemperatures.first?.sensorCount, 2)
        XCTAssertEqual(h.model.headlineTemperatures.first?.sensorName, "Sensor 1")
        XCTAssertEqual(h.model.temperature(for: .group(.cpu))?.id, "1")
        XCTAssertEqual(h.model.temperature(for: .group(.power))?.celsius, 87)
        XCTAssertEqual(h.model.hottest?.id, "0")
        XCTAssertEqual(h.model.groupedTemperatures.map(\.group), [.cpu, .gpu, .memory, .storage, .battery])
        XCTAssertEqual(h.model.groupedTemperatures.first?.readings.map(\.id), ["1", "5"])
        h.temperatures.readings.removeAll(where: \.isWellKnown)
        await h.poll()
        XCTAssertEqual(h.model.headlineTemperatures.first?.group, .power)
        XCTAssertEqual(h.model.hottest?.celsius, 87)
    }

    func testHelperPeakAloneDoesNotInvalidateControlState() async {
        let h = Harness()
        await h.start()
        let invalidated = expectation(description: "control changed")
        invalidated.isInverted = true
        withObservationTracking {
            _ = h.model.failsafeActive
            _ = h.model.isRecovering
        } onChange: { invalidated.fulfill() }
        h.control.hottestCelsius = 77
        await h.poll()
        XCTAssertEqual(h.model.helperState?.hottestCelsius, 77)
        await fulfillment(of: [invalidated], timeout: 0.01)
        h.control.recovering = true
        h.control.failsafe = true
        await h.poll()
        XCTAssertTrue(h.model.failsafeActive)
        XCTAssertTrue(h.model.isRecovering)
    }

    func testIconOnlyReadsNoTemperaturesUntilSomethingShowsThem() async {
        let h = Harness()
        await h.start()
        await h.model.refresh()
        XCTAssertEqual(h.temperatures.reads, [], "icon only with the panel closed: no discovery, no reads")
        XCTAssertTrue(h.model.temperatures.isEmpty)
        XCTAssertNil(h.model.menuBarText)

        h.model.settings.readout = .temperature
        await h.settle()
        XCTAssertEqual(h.temperatures.reads, [true], "the menu bar needs only the well-known sensors")
        XCTAssertEqual(h.model.menuBarText, Format.temperatureShort(66, unit: h.model.settings.unit))
    }

    func testClosedPanelReadsWellKnownSensorsOnlyAndNeverPublishesThemAsTheList() async {
        let h = Harness()
        await h.start()
        h.model.settings.readout = .temperature
        await h.settle()
        // The unnamed sensor is the hottest overall (70), but the menu bar prefers named ones.
        XCTAssertEqual(h.model.latestTemperatures.count, 4)
        XCTAssertEqual(h.model.menuBarText, Format.temperatureShort(66, unit: h.model.settings.unit))
        XCTAssertTrue(h.model.menuBarStatus.spoken.contains("hottest"))
        XCTAssertTrue(h.model.temperatures.isEmpty, "a subset is never the panel's list")

        // Opening: the full list arrives, and a short one never shows.
        h.model.setPanelOpen(true)
        h.model.stopPolling()
        XCTAssertTrue(h.model.temperatures.isEmpty)
        await h.settle()
        XCTAssertEqual(h.model.temperatures.count, 5)
        XCTAssertEqual(h.temperatures.reads.last, false)

        // Closed again: the menu bar stays fresh, the panel's list stays whole and untouched.
        h.model.setPanelOpen(false)
        h.temperatures.clearReads()
        h.temperatures.set("Tp02", 80)
        await h.model.refresh()
        XCTAssertEqual(h.temperatures.reads, [true])
        XCTAssertEqual(h.model.menuBarText, Format.temperatureShort(80, unit: h.model.settings.unit))
        XCTAssertEqual(h.model.temperatures.count, 5)
        XCTAssertEqual(h.model.temperatures.first { $0.id == "Tp02" }?.celsius, 66, "a hidden panel isn't re-rendered")

        // Reopening shows the whole list at once with the fresher values in it, then a full read.
        h.model.setPanelOpen(true)
        h.model.stopPolling()
        XCTAssertEqual(h.model.temperatures.count, 5)
        XCTAssertEqual(h.model.temperatures.first { $0.id == "Tp02" }?.celsius, 80)
        XCTAssertEqual(h.model.hottest?.celsius, 80)
        await h.settle()
        XCTAssertEqual(h.model.temperatures.count, 5)
        XCTAssertEqual(h.temperatures.reads.last, false)
    }

    func testACurveOnOneSensorReadsTheFullListOnlyForAnUnnamedOne() async {
        for (id, wellKnownOnly) in [("Tp02", true), ("Tx9Z", false)] {
            let h = Harness()
            await h.start()
            h.model.setPanelOpen(true)
            h.model.stopPolling()
            await h.settle()
            h.model.setSensorCurve(SensorCurve(sensor: .sensor(id: id, name: id), minTempC: 50, maxTempC: 90), for: 0, isFinal: true)
            await h.settle()
            h.model.setPanelOpen(false)
            h.model.stopPolling()
            h.temperatures.clearReads()
            h.temperatures.set(id, 85)
            await h.poll(2)
            XCTAssertEqual(Set(h.temperatures.reads), [wellKnownOnly], id)
            XCTAssertEqual(h.model.temperature(for: .sensor(id: id, name: id))?.celsius, 85, "and the curve follows it")

            // A sensor that stays silent is looked for in the full list.
            h.temperatures.readings.removeAll { $0.id == id }
            await h.poll()
            h.temperatures.clearReads()
            await h.poll()
            XCTAssertEqual(Set(h.temperatures.reads), [false], id)
        }
    }

    func testOpeningDuringAWellKnownReadEndsWithTheFullList() async {
        let h = Harness()
        await h.start()
        h.model.settings.readout = .temperature
        await h.settle()
        h.temperatures.clearReads()
        h.temperatures.readDelay = 0.05

        let poll = Task { await h.model.refresh() }
        await waitUntil { h.temperatures.readsStarted == 1 } // the well-known read is under way
        h.model.setPanelOpen(true)
        h.model.stopPolling()

        var counts = Set<Int>()
        let deadline = Date().addingTimeInterval(2)
        while h.temperatures.reads.count < 2 && Date() < deadline {
            counts.insert(h.model.temperatures.count)
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        await poll.value
        await h.settle()
        counts.insert(h.model.temperatures.count)

        XCTAssertEqual(h.temperatures.reads.first, true, "the read that was under way")
        XCTAssertEqual(h.temperatures.reads.last, false, "followed by a full one")
        XCTAssertTrue(counts.isSubset(of: [0, 5]), "the panel only ever saw the full list, got counts \(counts)")
        XCTAssertEqual(h.model.temperatures.count, 5)
    }
}

@MainActor
final class PollCadenceTests: XCTestCase {
    func testIdleIntervalOnlyWhenNothingIsShownOrPending() async {
        let h = Harness { config in
            config.foregroundInterval = 1
            config.backgroundInterval = 4
            config.idleInterval = 10
        }
        await h.start()
        XCTAssertEqual(h.model.pollInterval, 10, "icon only, panel closed, every fan on Auto")
        h.model.settings.readout = .fanSpeed
        XCTAssertEqual(h.model.pollInterval, 4)
        h.model.settings.readout = .iconOnly
        XCTAssertEqual(h.model.pollInterval, 10)
        h.model.setPanelOpen(true)
        h.model.stopPolling()
        XCTAssertEqual(h.model.pollInterval, 1)
        h.model.setPanelOpen(false)
        await h.settle()

        let heartbeat = FanSafetyLimits.heartbeatInterval / 2
        h.model.applyPreset(.silent)
        XCTAssertTrue(h.model.isSending)
        XCTAssertEqual(h.model.pollInterval, heartbeat, "a write is pending")
        await h.settle()
        XCTAssertEqual(h.model.pollInterval, heartbeat, "fans held: the heartbeat, never idle")

        h.model.applyPreset(.auto)
        await h.settle()
        XCTAssertEqual(h.model.pollInterval, 10)

        // Idle is never faster than the ordinary closed-panel rate.
        let slow = Harness { config in
            config.backgroundInterval = 30
            config.idleInterval = 10
        }
        await slow.start()
        XCTAssertEqual(slow.model.pollInterval, 30)
    }

    /// A saved speed is sent as soon as the fans can be read, so the app keeps looking for that.
    func testSavedSpeedsKeepTheAppLookingForFansItCannotRead() async {
        for mode in [FanMode.custom(rpm: 3000), .sensorBased(SensorCurve())] {
            let store = InMemoryPreferenceStore()
            seed(store, settings: AppSettings(readout: .iconOnly), intent: [0: mode])
            let h = Harness(store: store) { config in
                config.backgroundInterval = 2
                config.idleInterval = 10
            }
            h.fans.error = .hardwareUnavailable("Fan read failed.")
            await h.start()
            XCTAssertEqual(h.model.pollInterval, 2, "never read yet")

            h.fans.error = nil
            await h.poll()
            XCTAssertNotNil(h.control.forced[0])
            h.fans.error = .hardwareUnavailable("Fan read failed.")
            h.control.dropControl(reason: nil)
            await h.poll()
            XCTAssertEqual(h.model.forcedTargets, [:])
            XCTAssertEqual(h.model.pollInterval, 2, "no longer readable")

            h.model.applyPreset(.auto)
            await h.settle()
            XCTAssertEqual(h.model.pollInterval, 10, "nothing to send")
        }

        // No helper can take them before the user sets one up.
        for status in [HelperStatus.notInstalled, .needsUpdate(installedVersion: "1.0.3")] {
            let store = InMemoryPreferenceStore()
            seed(store, settings: AppSettings(readout: .iconOnly), intent: [0: .custom(rpm: 3000)])
            let h = Harness(store: store) { config in
                config.backgroundInterval = 2
                config.idleInterval = 10
            }
            h.control.statusOverride = status
            await h.start()
            XCTAssertEqual(h.model.pollInterval, 10, "\(status)")
        }

        // Without fans there is nothing to wait for, whatever was saved.
        let store = InMemoryPreferenceStore()
        seed(store, settings: AppSettings(readout: .iconOnly), intent: [0: .custom(rpm: 3000)])
        let fanless = Harness(store: store) { config in
            config.backgroundInterval = 2
            config.idleInterval = 10
        }
        fanless.fans.fans = []
        await fanless.start()
        XCTAssertEqual(fanless.model.pollInterval, 10)
        fanless.fans.error = .hardwareUnavailable("Fan read failed.")
        await fanless.poll()
        XCTAssertEqual(fanless.model.pollInterval, 10)
    }

    func testTheLoopPicksUpAFasterIntervalAtOnce() async {
        let recorder = SleepRecorder()
        let h = Harness { config in
            config.foregroundInterval = 1
            config.backgroundInterval = 2
            config.idleInterval = 10
            config.sleeper = { seconds in
                recorder.record(seconds)
                // Idle sleeps take "forever" (only a restart ends them); the others are quick.
                try? await Task.sleep(nanoseconds: seconds >= 10 ? 30_000_000_000 : 2_000_000)
            }
        }
        await h.model.start()
        await waitUntil { recorder.intervals == [10] }
        XCTAssertEqual(recorder.intervals, [10])

        // Switching a readout on.
        let started = Date()
        h.model.settings.readout = .temperature
        await waitUntil { recorder.intervals.contains(2) }
        XCTAssertTrue(recorder.intervals.contains(2))
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)

        // Back to idle, then a fan is forced.
        h.model.settings.readout = .iconOnly
        await waitUntil { recorder.intervals.last == 10 }
        XCTAssertEqual(recorder.intervals.last, 10)
        let before = recorder.intervals.count
        let forcedAt = Date()
        h.model.applyPreset(.fullBlast)
        await waitUntil { recorder.intervals.count > before + 3 }
        XCTAssertLessThan(Date().timeIntervalSince(forcedAt), 1, "the idle sleep didn't hold the heartbeat back")
        for interval in recorder.intervals.dropFirst(before) {
            XCTAssertLessThanOrEqual(interval, FanSafetyLimits.heartbeatInterval / 2)
        }
        h.model.stopPolling()
        await h.settle()
    }

    /// A helper that crashed leaves it like that, and the next one returns it.
    func testAFanLeftInManualModeKeepsTheAppAskingForTheHelper() async {
        let h = Harness()
        await h.start()
        XCTAssertTrue(h.model.helperCanSleep)
        h.fans.fans = [FanReading(index: 0, name: "Left Fan", currentRPM: 1500, minRPM: 1200, maxRPM: 5779,
                                  targetRPM: nil, isForced: true), FakeFans.standard[1]]
        await h.poll()
        XCTAssertFalse(h.model.helperCanSleep)
    }

    func testIdleBackgroundLoopSkipsHelperAndDisconnectsOnAuto() async {
        let h = Harness { config in
            config.foregroundInterval = 0.005
            config.backgroundInterval = 0.005
            config.idleInterval = 0.005
            config.sleeper = { seconds in try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
        }
        await h.model.start()
        // Wait for startup idle disconnect and several background poll ticks.
        await waitUntil { h.control.disconnectCount > 0 }
        h.control.clearCalls()
        h.temperatures.clearReads()
        h.model.settings.readout = .temperature // lets us count background ticks via temperature reads
        await waitUntil { h.temperatures.reads.count >= 4 }
        h.model.stopPolling()
        await h.settle()

        XCTAssertEqual(h.control.stateCallCount, 0, "idle Auto background ticks must not wake the helper")
        XCTAssertEqual(h.control.count(.status), 0)

        // Opening the panel wakes the helper immediately; closing it on Auto disconnects again.
        h.model.setPanelOpen(true)
        h.model.stopPolling()
        // The loop's last poll may still be running, with the panel's own read owed after it.
        await waitUntil { h.control.stateCallCount > 0 }
        await h.settle()
        XCTAssertGreaterThan(h.control.stateCallCount, 0)

        let beforeClose = h.control.disconnectCount
        h.model.setPanelOpen(false)
        await waitUntil { h.control.disconnectCount > beforeClose }
        XCTAssertGreaterThan(h.control.disconnectCount, beforeClose)
    }

    func testDefaultSleeperToleranceKeepsTheHeartbeatInsideTheLimit() {
        let heartbeat = FanSafetyLimits.heartbeatInterval / 2
        XCTAssertEqual(ModelConfiguration.sleepTolerance(for: heartbeat), heartbeat * 0.1, accuracy: 1e-9)
        XCTAssertLessThan(heartbeat + ModelConfiguration.sleepTolerance(for: heartbeat), FanSafetyLimits.heartbeatInterval * 0.6)
        XCTAssertEqual(ModelConfiguration.sleepTolerance(for: 10), 1, accuracy: 1e-9)
        XCTAssertEqual(ModelConfiguration.sleepTolerance(for: 600), 1, accuracy: 1e-9, "capped")
        XCTAssertEqual(ModelConfiguration.sleepTolerance(for: -1), 0)
    }

    func testDefaultSleeperSleepsAndStopsWhenCancelled() async {
        let sleeper = ModelConfiguration().sleeper
        let started = Date()
        await sleeper(0.05)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.045)

        let long = Task { await sleeper(30) }
        long.cancel()
        let cancelledAt = Date()
        await long.value
        XCTAssertLessThan(Date().timeIntervalSince(cancelledAt), 1)
    }
}

@MainActor
final class SlowHelperTests: XCTestCase {
    func testReadingsArePublishedWithoutWaitingForASlowHelper() async {
        let h = Harness()
        await h.start()
        h.model.setPanelOpen(true)
        h.model.stopPolling()
        await h.settle()
        h.control.clearCalls()
        let answer = Gate()
        h.control.stateGate = answer
        h.temperatures.set("Tp02", 90)

        let poll = Task { await h.model.refresh() }
        await waitUntil { h.model.hottest?.celsius == 90 && answer.waiting == 1 }
        XCTAssertEqual(h.model.hottest?.celsius, 90, "published before the helper answered")
        XCTAssertEqual(h.control.stateCallCount, 1)

        // Another poll while the helper is still busy: new readings again, and no second call.
        h.temperatures.set("Tp02", 95)
        var secondHasReturned = false
        let second = Task {
            await h.model.refresh()
            secondHasReturned = true
        }
        await waitUntil { h.model.hottest?.celsius == 95 }
        XCTAssertEqual(h.model.hottest?.celsius, 95)
        XCTAssertEqual(answer.waiting, 1)
        XCTAssertEqual(h.control.stateCallCount, 1, "the overlapping poll shares the helper call")
        XCTAssertFalse(secondHasReturned, "refresh() still returns after the helper")

        answer.open()
        await poll.value
        await second.value
        await h.settle()
    }

    func testOpeningThePanelOwesOnlyOneFullReadDuringASlowHelperReply() async {
        let h = Harness()
        await h.start()
        let answer = Gate()
        h.control.stateGate = answer
        h.control.clearCalls()
        h.temperatures.clearReads()
        let poll = Task { await h.model.refresh() }
        await waitUntil { answer.waiting == 1 }

        h.model.setPanelOpen(true)
        h.model.stopPolling()
        await waitUntil { h.temperatures.reads.contains(false) }
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(h.temperatures.reads.count, 1)
        XCTAssertEqual(h.control.stateCallCount, 1)
        answer.open()
        await poll.value
        await h.settle()
        XCTAssertEqual(h.temperatures.reads, [false])
    }

    func testThePollLoopKeepsReadingWhileTheHelperIsSlow() async {
        let h = Harness { config in
            config.foregroundInterval = 0.005
            config.sleeper = { seconds in try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
        }
        await h.start()
        let answer = Gate()
        h.control.stateGate = answer
        h.control.clearCalls()
        h.temperatures.clearReads()
        h.model.setPanelOpen(true) // starts the loop
        await waitUntil { h.temperatures.reads.count >= 5 && answer.waiting == 1 }
        h.model.stopPolling()
        XCTAssertGreaterThanOrEqual(h.temperatures.reads.count, 5, "the loop kept reading")
        XCTAssertEqual(h.control.stateCallCount, 1, "one helper call at a time, none queued behind it")
        answer.open()
        await h.settle()
    }
}

@MainActor
final class QuitSequenceTests: XCTestCase {
    @MainActor private final class Replies {
        var count = 0
        var at: Date?
        func record() {
            count += 1
            if at == nil { at = Date() }
        }
    }

    func testRepliesOnceAtTheDeadlineWhenTheHandBackHangs() async {
        let replies = Replies()
        let gate = Gate()
        let started = Date()
        HandBackSequence.run(deadline: 0.1, work: {
            await gate.wait()
            return true
        }, reply: { replies.record() })
        XCTAssertEqual(replies.count, 0)
        await waitUntil { replies.count > 0 }
        XCTAssertEqual(replies.count, 1)
        let elapsed = (replies.at ?? .distantFuture).timeIntervalSince(started)
        XCTAssertGreaterThanOrEqual(elapsed, 0.09)
        XCTAssertLessThan(elapsed, 1)

        gate.open() // the hand-back finishes late
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(replies.count, 1, "a late finish doesn't reply again")
    }

    func testRepliesAsSoonAsTheHandBackFinishes() async {
        let replies = Replies()
        let started = Date()
        HandBackSequence.run(deadline: 0.3, work: { true }, reply: { replies.record() })
        await waitUntil { replies.count > 0 }
        XCTAssertLessThan((replies.at ?? .distantFuture).timeIntervalSince(started), 0.2)
        try? await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(replies.count, 1, "the deadline passing doesn't reply again")
    }

    func testAHelperThatDoesNotAnswerDoesNotHoldUpTheQuit() async {
        let h = Harness()
        await h.start()
        h.model.applyPreset(.silent)
        await h.settle()
        h.control.writeDelayNanoseconds = 1_000_000_000 // setAllAuto takes a second

        let replies = Replies()
        let started = Date()
        HandBackSequence.run(deadline: 0.1, work: {
            await h.model.prepareForQuit()
            return true
        }, reply: { replies.record() })
        await waitUntil { replies.count > 0 }
        XCTAssertEqual(replies.count, 1)
        XCTAssertLessThan((replies.at ?? .distantFuture).timeIntervalSince(started), 0.5)
        XCTAssertEqual(h.control.calls.last, .setAllAuto, "the hand-back was still attempted")
    }
}

@MainActor
final class ReadoutSlotTests: XCTestCase {
    private func metrics(_ text: String) -> (actual: CGFloat, reserved: CGFloat) {
        MenuBarImage.textMetrics(for: MenuBarImage.Key(manual: false, text: text, readout: .temperature, unit: .celsius))
    }

    func testAReadingThatStillNeedsTheExtraWidthNeverArmsTheShrink() {
        var slot = ReadoutSlot()
        let start = ContinuousClock.now
        let hot = metrics("100°")
        let normal = metrics("72°")

        XCTAssertEqual(slot.width(actual: hot.actual, reserved: hot.reserved, now: start), hot.actual)
        XCTAssertNil(slot.timeUntilShrink(now: start), "nothing to give back while the text needs it")

        // Re-measuring the same hot reading (what the shrink timer used to do) doesn't arm it.
        let later = start + .seconds(ReadoutSlot.hold + 0.1)
        XCTAssertEqual(slot.width(actual: hot.actual, reserved: hot.reserved, now: later), hot.actual)
        XCTAssertNil(slot.timeUntilShrink(now: later))

        // Once the text fits, the hold counts from the last reading that needed the width...
        let cooled = later + .seconds(5)
        XCTAssertEqual(slot.width(actual: normal.actual, reserved: normal.reserved, now: cooled), hot.actual)
        XCTAssertEqual(slot.timeUntilShrink(now: cooled) ?? -1, ReadoutSlot.hold - 5, accuracy: 0.001)

        // ...and the width is given back when it runs out.
        let due = later + .seconds(ReadoutSlot.hold)
        XCTAssertEqual(slot.width(actual: normal.actual, reserved: normal.reserved, now: due), normal.reserved)
        XCTAssertNil(slot.timeUntilShrink(now: due))
    }

    func testGlyphWidthIsStable() {
        let first = MenuBarImage.glyphWidth
        XCTAssertGreaterThan(first, 0)
        XCTAssertEqual(MenuBarImage.glyphWidth, first)
        let manual = MenuBarImage.make(.init(manual: true, text: nil, readout: .iconOnly, unit: .celsius), textWidth: 0, thickness: 22)
        let automatic = MenuBarImage.make(.init(manual: false, text: nil, readout: .iconOnly, unit: .celsius), textWidth: 0, thickness: 22)
        XCTAssertEqual(manual.size.width, automatic.size.width, "filling the fan in doesn't shift anything")
    }
}

@MainActor
final class SteadyMenuBarTemperatureTests: XCTestCase {
    func testSteadyDegreesHoldsWithinADegree() {
        XCTAssertEqual(AppModel.steadyDegrees(67.6, previous: nil), 68)
        XCTAssertEqual(AppModel.steadyDegrees(67.1, previous: 68), 68)
        XCTAssertEqual(AppModel.steadyDegrees(68.9, previous: 68), 68)
        XCTAssertEqual(AppModel.steadyDegrees(69.0, previous: 68), 69)
        XCTAssertEqual(AppModel.steadyDegrees(66.4, previous: 68), 66)
    }

    func testJitterDoesNotChangeTheMenuBarText() async {
        let h = Harness()
        await h.start()
        h.model.settings.unit = .celsius
        h.model.settings.readout = .temperature
        await h.settle()
        XCTAssertEqual(h.model.menuBarText, "66°")

        // A sensor wobbling across the 66/67 rounding boundary leaves the readout alone.
        for value in [66.6, 65.6, 66.9, 65.2] {
            h.temperatures.set("Tp02", value)
            await h.model.refresh()
            XCTAssertEqual(h.model.menuBarText, "66°", "at \(value)")
        }
        // A real move of a degree or more shows up at once.
        h.temperatures.set("Tp02", 67.2)
        await h.model.refresh()
        XCTAssertEqual(h.model.menuBarText, "67°")
        XCTAssertTrue(h.model.menuBarStatus.spoken.contains("hottest 67 degrees Celsius"))

        // Switching unit starts afresh in the new unit.
        h.model.settings.unit = .fahrenheit
        XCTAssertEqual(h.model.menuBarText, Format.temperatureShort(67.2, unit: .fahrenheit))
    }
}
