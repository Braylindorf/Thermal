import XCTest
import FanControlCore
@testable import FanControlUI

@MainActor
final class LaunchIntentTests: XCTestCase {
    func testAnExplicitChoiceSurvivesWhileLaunchIsWaitingForReadings() async {
        let store = InMemoryPreferenceStore()
        seed(store, settings: AppSettings(restoreOnLaunch: false), intent: [1: .custom(rpm: 3000)])
        let h = Harness(store: store)
        h.fans.error = .hardwareUnavailable("Fan read failed.")
        await h.start()

        h.fans.error = nil
        let answer = Gate()
        h.control.stateGate = answer
        let poll = Task { await h.model.refresh() }
        await waitUntil { answer.waiting == 1 }
        h.model.setCustomSpeed(3250, for: 0, isFinal: true)
        answer.open()
        await poll.value
        await h.settle()

        XCTAssertEqual(h.control.forced, [0: 3250])
        XCTAssertEqual(PreferencesCoder(store: store).loadIntent(), [0: .custom(rpm: 3250)])
    }

    func testAnEmptyLaunchReadKeepsBothFixedAndCurveChoices() async {
        let curve = SensorCurve(sensor: .group(.cpu), minTempC: 50, maxTempC: 90)
        for mode in [FanMode.custom(rpm: 3000), .sensorBased(curve)] {
            let store = InMemoryPreferenceStore()
            seed(store, intent: [0: mode, 1: .custom(rpm: 3100)])
            let h = Harness(store: store)
            h.fans.fans = []
            await h.start()
            XCTAssertTrue(h.model.helperCanSleep)
            XCTAssertEqual(h.model.pollInterval, max(h.model.config.idleInterval, h.model.config.backgroundInterval))
            XCTAssertEqual(h.activity.held, 0)

            h.fans.fans = FakeFans.standard
            await h.poll()
            XCTAssertEqual(h.control.forced[0], mode.customRPM ?? 3025)
            XCTAssertEqual(h.control.forced[1], 3100)

            h.model.setCustomSpeed(4000, for: 1, isFinal: true)
            await h.settle()
            XCTAssertEqual(PreferencesCoder(store: store).loadIntent(), [0: mode, 1: .custom(rpm: 4000)])
        }
    }

    func testAnActiveFailsafeSetsAsideSavedSpeedsIfNoRangeWasEverRead() async {
        for emptyInventory in [true, false] {
            let store = InMemoryPreferenceStore()
            let fullSpeeds: [Int: FanMode] = [0: .custom(rpm: 5779), 1: .custom(rpm: 6241)]
            seed(store, intent: fullSpeeds)
            let h = Harness(store: store)
            if emptyInventory { h.fans.fans = [] }
            else { h.fans.error = .hardwareUnavailable("Fan read failed.") }
            h.control.failsafe = true
            await h.start()
            XCTAssertEqual(PreferencesCoder(store: store).loadIntent(), [:])
            XCTAssertEqual(h.model.suspendedIntent, fullSpeeds)

            h.fans.fans = FakeFans.standard
            h.fans.error = nil
            await h.poll()
            XCTAssertTrue(h.control.forced.isEmpty)
            XCTAssertTrue(h.model.canRestoreSuspended)
            h.model.restoreSuspendedSettings()
            await h.settle()
            XCTAssertEqual(h.control.forced, [0: 5779, 1: 6241])
        }
    }
}
