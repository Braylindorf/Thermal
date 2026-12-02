import XCTest
import FanControlCore
@testable import FanControlUI

@MainActor
final class PowerSnapshotTests: XCTestCase {
    func testFirstReadyStatusArrivingDuringSleepDoesNotEnableControls() async {
        let h = Harness()
        let answer = Gate()
        h.control.statusGate = answer
        let launch = Task { await h.model.start() }
        await waitUntil { answer.waiting == 1 }
        await h.model.systemWillSleep()
        answer.open()
        await launch.value

        XCTAssertFalse(h.model.controlAvailable)
        await h.model.systemDidWake()
        h.model.stopPolling()
        await h.settle()
        XCTAssertTrue(h.model.controlAvailable)
    }

    func testFanReadStartedBeforeSleepCannotPublishItsResult() async {
        let h = Harness()
        await h.start()
        let initialFans = h.model.latestFans
        let gate = HardwareReadGate()
        h.fans.fans = []
        h.fans.readGate = gate
        let poll = Task { await h.model.refresh() }
        await waitUntil { gate.waiting }

        await h.model.systemWillSleep()
        gate.open()
        await poll.value
        XCTAssertEqual(h.model.latestFans, initialFans)
    }

    func testTemperatureReadStartedBeforeSleepCannotPublishItsResult() async {
        let h = Harness()
        h.model.settings.readout = .temperature
        await h.start()
        let initialTemperatures = h.model.latestTemperatures
        let gate = HardwareReadGate()
        h.temperatures.readings = []
        h.temperatures.readGate = gate
        let poll = Task { await h.model.refresh() }
        await waitUntil { gate.waiting }

        await h.model.systemWillSleep()
        gate.open()
        await poll.value
        XCTAssertEqual(h.model.latestTemperatures, initialTemperatures)
    }

    func testWakeWaitsForTheOldHelperCallAndDiscardsItsReply() async {
        let h = Harness()
        await h.start()
        let beforeSleep = h.model.helperState
        h.control.failsafe = true
        let oldAnswer = Gate()
        h.control.stateGate = oldAnswer
        let poll = Task { await h.model.refresh() }
        await waitUntil { oldAnswer.waiting == 1 }

        await h.model.systemWillSleep()
        var wakeStarted = false
        let wake = Task {
            wakeStarted = true
            await h.model.systemDidWake()
        }
        await waitUntil { wakeStarted }
        XCTAssertTrue(h.model.isAsleep)

        let newAnswer = Gate()
        h.control.failsafe = false
        h.control.stateGate = newAnswer
        oldAnswer.open()
        await poll.value
        await waitUntil { newAnswer.waiting == 1 }
        XCTAssertEqual(h.model.helperState, beforeSleep)
        newAnswer.open()
        await wake.value
        h.model.stopPolling()
        await h.settle()
        XCTAssertFalse(h.model.failsafeActive)
    }

    func testStatusReplyStartedBeforeSleepDoesNotChangeAvailability() async {
        let h = Harness()
        await h.start()
        let answer = Gate()
        h.control.installed = false
        h.control.statusGate = answer
        let poll = Task { await h.model.refresh() }
        await waitUntil { answer.waiting == 1 }

        await h.model.systemWillSleep()
        answer.open()
        await poll.value

        XCTAssertTrue(h.model.controlAvailable)
    }

    func testStartingPollingWhileAsleepDoesNotScheduleALoop() async {
        let h = Harness()
        await h.start()
        await h.model.systemWillSleep()

        h.model.startPolling()

        XCTAssertFalse(h.model.isPolling)
        h.model.stopPolling()
    }

    func testPanelKeepsTheLastFullTemperatureReadUntilNewDataComesIn() async {
        let h = Harness()
        await h.start()
        h.model.setPanelOpen(true)
        h.model.stopPolling()
        await h.settle()
        let initialTemperatures = h.model.temperatures
        XCTAssertFalse(initialTemperatures.isEmpty)
        h.model.setPanelOpen(false)
        await h.model.systemWillSleep()
        await h.model.systemDidWake()
        h.model.stopPolling()
        await h.settle()

        let gate = HardwareReadGate()
        h.temperatures.readings = []
        h.temperatures.readGate = gate
        h.model.setPanelOpen(true)
        h.model.stopPolling()
        await waitUntil { gate.waiting }
        XCTAssertEqual(h.model.temperatures, initialTemperatures)
        gate.open()
        await h.settle()
        XCTAssertTrue(h.model.temperatures.isEmpty, "a finished empty read clears the list")
    }

    func testMenuBarKeepsItsTemperatureUntilTheWakeReadCompletes() async {
        let store = InMemoryPreferenceStore()
        seed(store, settings: AppSettings(readout: .temperature))
        let h = Harness(store: store)
        await h.start()
        h.model.applyPreset(.silent)
        await h.settle()
        let text = h.model.menuBarStatus.text
        XCTAssertNotNil(text)
        await h.model.systemWillSleep()

        let gate = HardwareReadGate()
        h.temperatures.readings = []
        h.temperatures.readGate = gate
        let wake = Task { await h.model.systemDidWake() }
        await waitUntil { gate.waiting && h.control.forced.count == 2 }
        XCTAssertEqual(h.model.menuBarStatus.text, text)

        gate.open()
        await wake.value
        h.model.stopPolling()
        await h.settle()
        XCTAssertEqual(h.model.menuBarStatus.text, "—")
    }

    func testTheMenuBarSensorChoicesOutlastASleepBeforeThePanelWasEverOpen() async {
        let store = InMemoryPreferenceStore()
        seed(store, settings: AppSettings(readout: .temperature, menuBarSensor: .group(.cpu)))
        let h = Harness(store: store)
        await h.start()
        XCTAssertEqual(h.temperatures.reads, [true], "only the well-known sensors have been read")
        let choices: [MenuBarTemperatureSource] = [.hottest, .group(.cpu), .group(.gpu), .group(.battery)]
        XCTAssertEqual(h.model.menuBarSensorChoices, choices)
        await h.model.systemWillSleep()

        let gate = HardwareReadGate()
        h.temperatures.readGate = gate
        let wake = Task { await h.model.systemDidWake() }
        await waitUntil { gate.waiting }
        h.model.setPanelOpen(true)
        XCTAssertEqual(h.model.menuBarSensorChoices, choices)

        h.temperatures.readings.removeAll { $0.group == .battery }
        h.temperatures.readGate = nil
        gate.open()
        await wake.value
        h.model.stopPolling()
        await h.settle()
        XCTAssertEqual(h.model.menuBarSensorChoices, [.hottest, .group(.cpu), .group(.gpu)])
    }

    func testTheMenuBarSensorChoicesStayTheSameAcrossAWake() async {
        // With the panel open or closed, the last read was a full one or of the well-known sensors.
        for panelOpen in [true, false] {
            let store = InMemoryPreferenceStore()
            seed(store, settings: AppSettings(readout: .temperature, menuBarSensor: .group(.cpu)))
            let h = Harness(store: store)
            h.temperatures.readings.removeAll { $0.group == .battery }
            await h.start()
            h.model.setPanelOpen(true)
            h.model.stopPolling()
            await h.settle()
            h.model.setPanelOpen(panelOpen)
            await h.poll()
            let choices: [MenuBarTemperatureSource] = [.hottest, .group(.cpu), .group(.gpu)]
            XCTAssertEqual(h.model.menuBarSensorChoices, choices)
            await h.model.systemWillSleep()

            let gate = HardwareReadGate()
            h.temperatures.readGate = gate
            let wake = Task { await h.model.systemDidWake() }
            await waitUntil { gate.waiting }
            XCTAssertEqual(h.model.menuBarSensorChoices, choices, "panel open: \(panelOpen)")

            gate.open()
            await wake.value
            h.model.stopPolling()
            await h.settle()
            XCTAssertEqual(h.model.menuBarSensorChoices, choices)
        }
    }
}
