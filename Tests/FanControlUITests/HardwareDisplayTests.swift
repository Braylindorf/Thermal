import XCTest
import FanControlCore
@testable import FanControlUI

@MainActor
final class HardwareDisplayTests: XCTestCase {
    func testFixedStartsAtRatedMinimumWhenMeasuredSpeedIsImplausible() async {
        for reading in [Double.nan, .infinity, -.infinity, .greatestFiniteMagnitude] {
            let h = Harness()
            h.fans.fans = [FanReading(index: 0, name: "Fan", currentRPM: reading, minRPM: 1200.5, maxRPM: 5779,
                                     targetRPM: nil, isForced: false)]
            await h.start()
            h.model.beginCustom(for: 0)
            await h.settle()
            XCTAssertEqual(h.control.forced[0], 1201)
        }
    }

    func testAHealthyFanSuppliesTheSpeedReadoutWhenAnotherReadingIsBad() async {
        let store = InMemoryPreferenceStore()
        seed(store, settings: AppSettings(readout: .fanSpeed))
        let h = Harness(store: store)
        h.fans.fans = [
            FakeFans.standard[0],
            FanReading(index: 1, name: "Right Fan", currentRPM: .infinity, minRPM: 1200, maxRPM: 6241,
                       targetRPM: nil, isForced: false),
        ]
        await h.start()

        XCTAssertEqual(h.model.menuBarStatus.text, "1.5k")
        XCTAssertEqual(DetailsTogglePill(model: h.model, expanded: false, action: {}).fanSummary, "1,500 rpm")
        XCTAssertEqual(SettingsPage(model: h.model, back: {}).menuBarPreviewText, "1.5k")
    }

    func testTheDetailsButtonSaysWhenTheFansCannotBeRead() async {
        let h = Harness()
        h.fans.error = .hardwareUnavailable("Fan read failed.")
        await h.start()
        XCTAssertEqual(DetailsTogglePill(model: h.model, expanded: false, action: {}).fanSummary, "Fan speed unavailable")

        h.fans.error = nil
        h.fans.fans = []
        await h.poll()
        h.fans.error = .hardwareUnavailable("Fan read failed.")
        await h.poll()
        XCTAssertNil(DetailsTogglePill(model: h.model, expanded: false, action: {}).fanSummary, "this Mac has no fans")
    }

    func testRangeBarShowsNoEndsWithoutAUsableRange() {
        func bar(_ maximum: Double) -> RangeBar {
            RangeBar(fan: FanReading(index: 0, name: "Fan", currentRPM: 3000, minRPM: 0, maxRPM: maximum, targetRPM: nil, isForced: true))
        }
        XCTAssertEqual(bar(0).ends.lowest, "Min —")
        XCTAssertEqual(bar(0).ends.highest, "Max —")
        XCTAssertEqual(bar(6000).ends.lowest, "Min 0")
        XCTAssertEqual(bar(6000).ends.highest, "Max 6,000")
    }

    func testRangeBarDoesNotShowImplausibleReadingsAsFullSpeed() {
        let fan = FanReading(index: 0, name: "Fan", currentRPM: .infinity, minRPM: 1200, maxRPM: 5779,
                             targetRPM: nil, isForced: false)
        XCTAssertEqual(RangeBar(fan: fan).fraction, 0)
    }

    func testBadHardwareNumbersDisplayAsUnavailable() {
        for reading in [Double.nan, .infinity, -.infinity, .greatestFiniteMagnitude] {
            XCTAssertEqual(Format.rpm(reading), "—")
            XCTAssertEqual(Format.rpmCompact(reading), "—")
            XCTAssertEqual(Format.temperature(reading, unit: .celsius), "—")
            XCTAssertEqual(Format.temperatureShort(reading, unit: .fahrenheit), "—")
            XCTAssertEqual(Format.temperatureSpoken(reading, unit: .fahrenheit), "Temperature unavailable")
            XCTAssertNil(AppModel.steadyDegrees(reading, previous: 65))
        }
    }

    func testFanStatusShowsRampingUntilActualSpeedCatchesUp() async {
        let h = Harness()
        func setRPM(_ rpm: Double, forced: Bool = true, target: Double? = nil) {
            h.fans.fans = [
                FanReading(index: 0, name: "Left Fan", currentRPM: rpm, minRPM: 1200, maxRPM: 5779,
                           targetRPM: target, isForced: forced),
                FanReading(index: 1, name: "Right Fan", currentRPM: rpm, minRPM: 1200, maxRPM: 6241,
                           targetRPM: target, isForced: forced),
            ]
        }
        setRPM(0, forced: false)
        await h.start()
        h.model.setPanelOpen(true)
        await h.settle()
        XCTAssertEqual(h.model.status(for: h.model.fans[0]), .resting)

        h.model.applyPreset(.fullBlast)
        await h.settle()
        let rampingUp = h.model.status(for: h.model.fans[0])
        XCTAssertEqual(rampingUp, .ramping(rpm: 5779, up: true))
        XCTAssertEqual(rampingUp.text, "Ramping to 5,779")
        XCTAssertEqual(rampingUp.symbol, "arrow.up.right")
        XCTAssertEqual(rampingUp.spoken, "ramping up to 5,779 rpm")

        // Still at the tolerance edge (300 RPM below target).
        setRPM(5479, target: 5779)
        await h.poll()
        XCTAssertEqual(h.model.status(for: h.model.fans[0]), .ramping(rpm: 5779, up: true))

        // Within tolerance of target: settles to Holding.
        setRPM(5480, target: 5779)
        await h.poll()
        let holding = h.model.status(for: h.model.fans[0])
        XCTAssertEqual(holding, .holding(rpm: 5779))
        XCTAssertEqual(holding.text, "Holding 5,779")
        XCTAssertEqual(holding.symbol, "lock.fill")
        XCTAssertEqual(holding.spoken, "held at 5,779 rpm")

        // Switching down while fans are still spinning fast shows Slowing.
        setRPM(5785, target: 5779)
        await h.poll()
        h.model.applyPreset(.silent)
        await h.settle()
        let slowing = h.model.status(for: h.model.fans[0])
        XCTAssertEqual(slowing, .ramping(rpm: 1200, up: false))
        XCTAssertEqual(slowing.text, "Slowing to 1,200")
        XCTAssertEqual(slowing.symbol, "arrow.down.right")
        XCTAssertEqual(slowing.spoken, "slowing down to 1,200 rpm")

        // Within tolerance on the way down: settles to Holding.
        setRPM(1499, target: 1200)
        await h.poll()
        XCTAssertEqual(h.model.status(for: h.model.fans[0]), .holding(rpm: 1200))

        // Implausible measured RPM falls back to Holding rather than guessing a ramp direction.
        setRPM(.infinity, target: 1200)
        await h.poll()
        XCTAssertEqual(h.model.status(for: h.model.fans[0]), .holding(rpm: 1200))
    }

    func testDetailsTogglePillShowsSpinningUpWhileStoppedFansAreForced() async {
        let h = Harness()
        func setRPM(_ rpm: Double, forced: Bool = false, target: Double? = nil) {
            h.fans.fans = [
                FanReading(index: 0, name: "Left Fan", currentRPM: rpm, minRPM: 1200, maxRPM: 5779,
                           targetRPM: target, isForced: forced),
                FanReading(index: 1, name: "Right Fan", currentRPM: rpm, minRPM: 1200, maxRPM: 6241,
                           targetRPM: target, isForced: forced),
            ]
        }
        setRPM(0)
        await h.start()
        h.model.setPanelOpen(true)
        await h.settle()
        XCTAssertEqual(DetailsTogglePill(model: h.model, expanded: false, action: {}).fanSummary, "Resting")

        h.model.applyPreset(.fullBlast)
        await h.settle()
        XCTAssertEqual(DetailsTogglePill(model: h.model, expanded: false, action: {}).fanSummary, "Spinning up…")

        // While the helper is returning fans to Auto at 0 RPM, do not claim they are spinning up.
        h.control.recovering = true
        await h.poll()
        XCTAssertEqual(DetailsTogglePill(model: h.model, expanded: false, action: {}).fanSummary, "0 rpm")

        // Once the motors start moving, show the live speed again.
        h.control.recovering = false
        setRPM(420, forced: true, target: 5779)
        await h.poll()
        XCTAssertEqual(DetailsTogglePill(model: h.model, expanded: false, action: {}).fanSummary, "420 rpm")

        // Without the helper installed, hardware-forced stopped fans targeting >= 100 RPM still say Spinning up.
        h.control.installed = false
        h.control.forced = [:]
        setRPM(0, forced: true, target: 5779)
        await h.poll()
        XCTAssertEqual(DetailsTogglePill(model: h.model, expanded: false, action: {}).fanSummary, "Spinning up…")
    }

    /// Measured on an M1 Pro: once macOS stops a fan, the fan controller won't start it again for
    /// 11 seconds whatever its target, while a fan already at rest starts at once.
    func testAFanMacOSIsStillStoppingSaysWhenItWillStart() async {
        let clock = TestClock()
        let h = Harness { $0.now = { testInstant(clock.seconds) } }
        func read(_ phases: [FanPhase], rpm: [Double], forced: Bool = true) {
            h.fans.fans = [
                FanReading(index: 0, name: "Left Fan", currentRPM: rpm[0], minRPM: 1200, maxRPM: 5779,
                           targetRPM: nil, isForced: forced, phase: phases[0]),
                FanReading(index: 1, name: "Right Fan", currentRPM: rpm[1], minRPM: 1200, maxRPM: 6241,
                           targetRPM: nil, isForced: forced, phase: phases[1]),
            ]
        }
        func pill() -> String? { DetailsTogglePill(model: h.model, expanded: false, action: {}).fanSummary }

        // The left fan has been at rest a while; the right one was just handed back to macOS.
        read([.stopped, .running], rpm: [0, 2600], forced: false)
        await h.start()
        h.model.setPanelOpen(true)
        await h.settle()
        clock.seconds = 1
        read([.stopped, .stopping], rpm: [0, 1800], forced: false)
        await h.poll()

        h.model.applyPreset(.fullBlast)
        await h.settle()
        clock.seconds = 1.5
        read([.starting, .stopping], rpm: [0, 0])
        await h.poll()
        XCTAssertEqual(h.model.status(for: h.model.fans[0]), .ramping(rpm: 5779, up: true))
        let waiting = h.model.status(for: h.model.fans[1])
        XCTAssertEqual(waiting, .waitingToStart(rpm: 6241, secondsLeft: 11))
        XCTAssertEqual(waiting.text, "Starts in 11 s")
        XCTAssertEqual(waiting.symbol, "hourglass")
        XCTAssertEqual(waiting.spoken, "macOS is finishing stopping this fan, it starts toward 6,241 rpm in 11 seconds")
        XCTAssertEqual(pill(), "Starts in 11 s")

        clock.seconds = 7
        read([.running, .stopping], rpm: [3000, 0])
        await h.poll()
        XCTAssertEqual(h.model.status(for: h.model.fans[1]), .waitingToStart(rpm: 6241, secondsLeft: 5))
        XCTAssertEqual(pill(), "3,000 rpm", "a fan that is turning shows its speed")

        // A stop that runs long says so rather than counting past zero.
        clock.seconds = 12.5
        read([.running, .stopping], rpm: [5779, 0])
        await h.poll()
        let late = h.model.status(for: h.model.fans[1])
        XCTAssertEqual(late, .waitingToStart(rpm: 6241, secondsLeft: nil))
        XCTAssertEqual(late.text, "Starting shortly")
        XCTAssertEqual(late.spoken, "macOS is finishing stopping this fan, it starts toward 6,241 rpm shortly")

        clock.seconds = 13
        read([.running, .starting], rpm: [5779, 0])
        await h.poll()
        XCTAssertEqual(h.model.status(for: h.model.fans[1]), .ramping(rpm: 6241, up: true))
    }

    func testAStopThatBeganUnseenHasNoCountdown() async {
        let clock = TestClock()
        let h = Harness { $0.now = { testInstant(clock.seconds) } }
        func read(_ phase: FanPhase, rpm: Double = 0, forced: Bool = true) {
            h.fans.fans = [FanReading(index: 0, name: "Fan", currentRPM: rpm, minRPM: 1200, maxRPM: 5779,
                                      targetRPM: nil, isForced: forced, phase: phase)]
        }
        // Already stopping at the first reading.
        read(.stopping, forced: false)
        await h.start()
        h.model.setPanelOpen(true)
        await h.settle()
        h.model.applyPreset(.fullBlast)
        await h.settle()
        read(.stopping)
        await h.poll()
        XCTAssertEqual(h.model.status(for: h.model.fans[0]), .waitingToStart(rpm: 5779, secondsLeft: nil))
        XCTAssertEqual(DetailsTogglePill(model: h.model, expanded: false, action: {}).fanSummary, "Starting shortly")

        // Readings far apart can't say when a stop began either.
        clock.seconds = 10
        read(.running, rpm: 5779)
        await h.poll()
        clock.seconds = 14
        read(.stopping, rpm: 900)
        await h.poll()
        XCTAssertEqual(h.model.status(for: h.model.fans[0]), .waitingToStart(rpm: 5779, secondsLeft: nil))

        // Neither can a failed read in between.
        clock.seconds = 15
        read(.running, rpm: 5779)
        await h.poll()
        h.fans.error = .hardwareUnavailable("Fan read failed.")
        clock.seconds = 16
        await h.poll()
        h.fans.error = nil
        clock.seconds = 17
        read(.stopping, rpm: 900)
        await h.poll()
        XCTAssertEqual(h.model.status(for: h.model.fans[0]), .waitingToStart(rpm: 5779, secondsLeft: nil))
    }

    func testAFanAtItsTargetHoldsWhateverPhaseItReports() async {
        let h = Harness()
        h.fans.fans = [FanReading(index: 0, name: "Fan", currentRPM: 5779, minRPM: 1200, maxRPM: 5779,
                                  targetRPM: nil, isForced: true, phase: .stopping)]
        await h.start()
        h.model.setPanelOpen(true)
        h.model.applyPreset(.fullBlast)
        await h.settle()
        XCTAssertEqual(h.model.status(for: h.model.fans[0]), .holding(rpm: 5779))
    }
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var _seconds: TimeInterval = 0
    var seconds: TimeInterval {
        get { lock.withLock { _seconds } }
        set { lock.withLock { _seconds = newValue } }
    }
}
