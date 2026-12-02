import XCTest
import FanControlCore
@testable import FanControlUI

/// A helper that starts after a crash takes no speed until every fan is back on Auto.
@MainActor
final class PendingRecoveryTests: XCTestCase {
    private let curve = FanMode.sensorBased(SensorCurve(sensor: .group(.cpu), minTempC: 50, maxTempC: 90))
    private var choices: [FanMode] { [.custom(rpm: 3450), .custom(rpm: 5779), curve] }

    func testSavedSpeedsWaitUntilTheHelperHasTheFansBack() async {
        for choice in choices {
            await recovering(saved: [0: choice]) { mac, model, asked in
                XCTAssertEqual(model.helperState?.automaticRecoveryPending, true)
                await mac.time.advance(10) {}
                XCTAssertTrue(mac.helper?.isRunning == true && mac.helper?.client != nil, "the app stays connected while it waits")
                XCTAssertEqual(asked(), [], "the helper would only turn \(choice) down")

                await self.finishRecovery(mac, model, choice)

                model.applyPreset(.auto)
                await mac.time.advance(15) {}
                XCTAssertFalse(mac.helper?.isRunning ?? true, "nothing keeps the helper any longer")
            }
        }
    }

    func testASpeedPickedDuringTheRecoveryIsTriedOnceAndThenWaits() async {
        for choice in choices {
            for isPreset in [false, true] {
                await recovering { mac, model, asked in
                    model.setPanelOpen(true)
                    await mac.time.advance(1) {}
                    XCTAssertEqual(model.helperState?.automaticRecoveryPending, true)
                    if isPreset {
                        model.applySavedPreset(SavedPreset(name: "Saved", modes: [0: choice]))
                    } else {
                        model.setMode(choice, for: 0)
                    }
                    await mac.time.advance(10) {}
                    XCTAssertEqual(asked().count, 1, "\(choice), preset: \(isPreset)")
                    XCTAssertNil(model.message, "nothing went wrong that the user could do anything about")

                    await self.finishRecovery(mac, model, choice)
                }
            }
        }
    }

    /// The other fan's curve was chosen earlier, so the app waits with it.
    func testARestoredCurveIsTriedOnceDuringTheRecoveryEvenInTheMiddleOfAReading() async {
        for isReading in [false, true] {
            let h = Harness()
            await h.start()
            h.model.setMode(curve, for: 0)
            h.model.setMode(curve, for: 1)
            await h.settle()
            h.control.dropControl(reason: "The SMC reclaimed control.")
            await h.poll()
            h.model.setMode(curve, for: 1)
            await h.settle()
            XCTAssertEqual(h.model.suspendedIntent, [0: curve])
            h.control.recovering = true
            h.control.forced = [:]
            h.control.clearCalls()
            await h.poll(2)
            XCTAssertTrue(h.control.targetCalls.isEmpty)

            let read = HardwareReadGate()
            var poll: Task<Void, Never>?
            if isReading {
                h.temperatures.readGate = read
                poll = Task { await h.model.refresh() }
                await waitUntil { read.waiting }
            }
            h.model.restoreSuspendedSettings()
            await waitUntil { !h.control.targetCalls.isEmpty }
            XCTAssertEqual(h.control.targetCalls.map(\.fan), [0], "in the middle of a reading: \(isReading)")
            h.temperatures.readGate = nil
            read.open()
            await poll?.value
            await h.settle()
            await h.poll(2)
            XCTAssertEqual(h.control.targetCalls.map(\.fan), [0])
            XCTAssertNil(h.model.message)

            h.control.recovering = false
            h.control.clearCalls()
            await h.poll()
            XCTAssertEqual(h.control.forced, [0: 3025, 1: 3225])
            XCTAssertEqual(h.control.targetCalls.map(\.fan).sorted(), [0, 1], "each sent once")
            await h.poll()
            XCTAssertEqual(h.control.targetCalls.count, 2)
        }
    }

    /// The app hasn't heard from the new helper yet, so it can't know.
    func testASpeedPickedRightAfterACrashIsNotLost() async {
        for choice in choices {
            await recovering { mac, model, _ in
                mac.hardware.faults.refusesAuto = false
                model.setPanelOpen(true)
                await mac.time.advance(12) {}
                XCTAssertEqual(model.helperState?.automaticRecoveryPending, false)
                mac.hardware.fans[1].target = 3200
                mac.hardware.faults.refusesAuto = true
                mac.crashHelper()
                await mac.time.advance(0.02) {}
                model.setMode(choice, for: 0)
                await mac.time.advance(5) {}
                XCTAssertEqual(model.helperState?.automaticRecoveryPending, true)

                await self.finishRecovery(mac, model, choice)
            }
        }
    }

    func testASpeedIsSentAgainWhenTheRecoveryEndsRightAfterTurningItDown() async {
        let h = Harness()
        await h.start()
        h.control.nextTargetError = .recoveryPending
        h.model.setCustomSpeed(3450, for: 0, isFinal: true)
        await h.settle()
        XCTAssertEqual(h.control.forced, [0: 3450])
        XCTAssertEqual(h.control.targetCalls.count, 2)
        XCTAssertNil(h.model.message)
    }

    /// The app learns of the trip at any point between two tries of the helper.
    func testFullSpeedSurvivesAThermalRevertWhoseHandBackNeedsASecondTry() async {
        for panelOpen in [true, false] {
            for (autoFails, unlockFails) in [(Set([1]), false), ([], true)] {
                for step in 0..<12 {
                    await recovering { mac, model, _ in
                        mac.hardware.faults.refusesAuto = false
                        model.setPanelOpen(true)
                        await mac.time.advance(5) {}
                        model.setCustomSpeed(5779, for: 0, isFinal: true)
                        model.setCustomSpeed(3000, for: 1, isFinal: true)
                        model.setPanelOpen(panelOpen)
                        await mac.time.advance(10 + Double(step) * 0.2) {}
                        XCTAssertEqual(mac.hardware.manual, [0: 5779, 1: 3000])
                        mac.hardware.faults.nextAutoFails = autoFails
                        mac.hardware.faults.nextUnlockClearFails = unlockFails
                        mac.hardware.celsius["Tp01"] = 104
                        await mac.time.advance(12) {}
                        XCTAssertEqual(mac.hardware.manual, [0: 5779], "panel open \(panelOpen), unlock \(unlockFails), step \(step)")
                        XCTAssertEqual(model.suspendedIntent, [1: .custom(rpm: 3000)])
                        XCTAssertEqual(model.failedFans, [])
                    }
                }
            }
        }
    }

    func testChoosingAutoEndsTheWait() async {
        await recovering { mac, model, asked in
            model.setPanelOpen(true)
            await mac.time.advance(1) {}
            model.setMode(.custom(rpm: 3450), for: 0)
            await mac.time.advance(3) {}
            model.setMode(.auto, for: 0)
            await mac.time.advance(3) {}
            mac.hardware.faults.refusesAuto = false
            await mac.time.advance(10) {}
            XCTAssertEqual(mac.hardware.manual, [:])
            XCTAssertEqual(asked().count, 1)
        }
    }

    /// One tick of the helper, one poll, and what the messages take. Full speed waits no longer.
    private func finishRecovery(_ mac: SimulatedMac, _ model: AppModel, _ choice: FanMode) async {
        mac.hardware.faults.refusesAuto = false
        await mac.time.advance(2.1 + FanSafetyLimits.heartbeatInterval / 2 + 0.3) {}
        XCTAssertEqual(model.mode(for: 0), choice)
        XCTAssertNotNil(mac.hardware.manual[0], "\(choice) was lost")
        XCTAssertNil(mac.hardware.manual[1])
        if case .custom(let rpm) = choice { XCTAssertEqual(mac.hardware.manual[0], rpm) }
        XCTAssertEqual(model.forcedTargets, mac.hardware.manual)
        XCTAssertEqual(model.failedFans, [])
        XCTAssertNil(model.notice)
    }

    /// The app starts while a helper can't return the fan that another one crashed with.
    private func recovering(saved: [Int: FanMode] = [:],
                            _ body: (SimulatedMac, AppModel, _ asked: () -> [String]) async -> Void) async {
        let mac = SimulatedMac(seed: 9)
        var asked: [String] = []
        let ran = await MainThreadJobs.run(delaying: { _ in false }) {
            let previous = SimulatedControl(mac: mac)
            Task { _ = try? await previous.setTarget(fanIndex: 1, rpm: 3200, lastSeenRevertID: nil) }
            // Long enough for launchd to start the next helper at once.
            await mac.time.advance(11) {}
            XCTAssertEqual(mac.hardware.manual, [1: 3200])
            mac.hardware.faults.refusesAuto = true
            mac.crashHelper()
            previous.die()
            mac.trace = { if $0.hasPrefix("asked for") { asked.append($0) } }

            let store = InMemoryPreferenceStore()
            seed(store, intent: saved)
            let control = SimulatedControl(mac: mac), time = mac.time
            var configuration = ModelConfiguration()
            configuration.beginActivity = { {} }
            configuration.sleeper = { await time.wait($0) }
            configuration.now = { Date(timeIntervalSinceReferenceDate: time.now) }
            let model = AppModel(services: AppServices(fans: mac.hardware, temperatures: mac.hardware, control: control),
                                 store: store, loginItem: FakeLoginItem(), configuration: configuration)
            Task { await model.start() }
            await mac.time.advance(1) {}
            await body(mac, model, { asked })
            XCTAssertEqual(mac.violations, [])
            model.stopPolling()
            control.die()
            await mac.time.advance(3) {}
        }
        XCTAssertTrue(ran)
    }
}
