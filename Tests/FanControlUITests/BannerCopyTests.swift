import XCTest
import FanControlCore
@testable import FanControlUI

@MainActor
final class BannerCopyTests: XCTestCase {
    func testFailsafeNoticeReflectsAFullSpeedCurveStillHeldByTheHelper() async {
        let h = Harness()
        await h.start()
        h.temperatures.set("Tp02", 95)
        let curve = SensorCurve(sensor: .group(.cpu), minTempC: 50, maxTempC: 90)
        h.model.setSensorCurve(curve, for: 0, isFinal: true)
        await h.settle()
        XCTAssertEqual(h.control.forced, [0: 5779])
        h.control.clearCalls()
        h.control.failsafe = true
        await h.poll(2)

        XCTAssertEqual(h.control.forced, [0: 5779], "the failsafe keeps maximum cooling")
        XCTAssertEqual(h.model.suspendedIntent, [0: .sensorBased(curve)])
        XCTAssertEqual(h.control.count(.setAuto(0)), 0)
        guard let notice = h.model.notice else { return XCTFail("Expected a failsafe notice") }
        XCTAssertTrue(NoticeBanner(model: h.model, notice: notice).content.body.contains("still held at full speed"))
    }

    /// Started while the helper's safety limit is on.
    private func tooHot(at celsius: Double? = 104, recovering: Bool = false, forced: [Int: Int] = [:]) async -> Harness {
        let store = InMemoryPreferenceStore()
        seed(store, settings: AppSettings(unit: .celsius))
        let h = Harness(store: store)
        h.control.hottestCelsius = celsius
        h.control.failsafe = true
        h.control.recovering = recovering
        h.control.forced = forced
        await h.start()
        return h
    }

    private func banner(_ h: Harness, file: StaticString = #filePath, line: UInt = #line) -> (title: String, body: String) {
        guard let notice = h.model.notice else {
            XCTFail("Expected a notice", file: file, line: line)
            return ("", "")
        }
        let content = NoticeBanner(model: h.model, notice: notice).content
        return (content.title, content.body)
    }

    /// The helper can report the last reading of a hot sensor that has gone silent.
    func testFailsafeNoticeDoesNotClaimItsReadingIsFromNow() async {
        let h = await tooHot()
        let body = banner(h).body
        XCTAssertEqual(body, "The hottest sensor last read 104°C. macOS is managing the fans. Full Blast still works. Lower speeds return below 85°C.")

        let unread = await tooHot(at: nil)
        XCTAssertTrue(banner(unread).body.hasPrefix("Temperatures can't be read right now."))
    }

    /// The helper takes no speed until every fan is back on Auto, full speed included.
    func testFailsafeNoticePromisesNothingWhileTheFansAreStillBeingReturned() async {
        for forced in [[:], [1: 3200]] {
            let h = await tooHot(recovering: true, forced: forced)
            let body = banner(h).body
            XCTAssertEqual(body, "The hottest sensor last read 104°C. The helper is still returning the fans to Auto. Full Blast will work once that is done. Lower speeds return below 85°C.")
        }
    }

    func testFailsafeNoticeOmitsFullBlastWhenNoRangeIsUsable() async {
        for recovering in [false, true] {
            let h = await tooHot(recovering: recovering)
            h.fans.fans = FakeFans.standard.map {
                FanReading(index: $0.index, name: $0.name, currentRPM: $0.currentRPM,
                           minRPM: 0, maxRPM: 0, targetRPM: nil, isForced: false)
            }
            await h.poll()

            XCTAssertNotNil(h.model.unavailableReason(for: .fullBlast))
            let control = recovering ? "The helper is still returning the fans to Auto." : "macOS is managing the fans."
            XCTAssertEqual(banner(h).body, "The hottest sensor last read 104°C. \(control) Lower speeds return below 85°C.")
        }
    }

    /// Full Blast can be picked meanwhile. It is sent once the fans are back, and shown as on its way.
    func testFullBlastPickedWhileTheFansAreStillBeingReturnedShowsAsApplyingUntilItIs() async {
        let h = await tooHot(recovering: true)
        func tiles() -> [PresetTileState] {
            [.silent, .auto, .fullBlast].map { PresetTileState(preset: $0, active: h.model.activePreset, pending: h.model.applyingPreset) }
        }
        XCTAssertNil(h.model.unavailableReason(for: .fullBlast))
        XCTAssertEqual(tiles(), [.idle, .applying, .idle])
        h.model.applyPreset(.fullBlast)
        await h.settle()
        await h.poll()
        XCTAssertEqual(h.control.forced, [:])
        XCTAssertEqual(tiles(), [.idle, .idle, .applying])

        h.control.recovering = false
        let write = Gate()
        h.control.writeGate = write
        let poll = Task { await h.model.refresh() }
        await waitUntil { write.waiting == 1 }
        XCTAssertFalse(h.model.isRecovering)
        XCTAssertEqual(tiles(), [.idle, .idle, .applying])
        write.open()
        await poll.value
        await h.settle()
        XCTAssertEqual(h.control.forced, [0: 5779, 1: 6241])
        XCTAssertEqual(tiles(), [.idle, .idle, .active])
    }

    func testAPresetTheHelperTurnedDownIsNotShownAsApplying() async {
        let h = Harness()
        await h.start()
        h.control.targetError = .rejected("No.")
        h.model.applyPreset(.fullBlast)
        XCTAssertEqual(h.model.applyingPreset, .fullBlast)
        await h.settle()
        XCTAssertNil(h.model.applyingPreset)
    }

    func testFailsafeNoticePromisesNothingWhileTheHelperIsSilent() async {
        let h = await tooHot()
        h.control.nextStateError = .helperUnreachable("The request timed out.")
        h.control.statusOverride = .unreachable(reason: "The request timed out.")
        await h.poll()
        XCTAssertFalse(h.model.controlAvailable)
        XCTAssertEqual(banner(h).body, "The hottest sensor last read 104°C. The helper isn't answering, so fan speeds can't be changed right now.")
    }

    func testFansAreNotCalledHandedBackBeforeTheyAre() async {
        let h = Harness()
        await h.start()
        h.model.setCustomSpeed(3000, for: 0, isFinal: true)
        await h.settle()
        h.control.dropControl(reason: "The SMC no longer confirmed the requested fan state.")
        h.control.recovering = true
        await h.poll()
        XCTAssertEqual(banner(h).title, "Returning the fans to Auto")
        h.control.recovering = false
        await h.poll()
        XCTAssertEqual(banner(h).title, "Fans were handed back to macOS")
    }

    func testUnavailableHelperCopyKeepsTheReasonWithoutAssumingWhatHappened() async throws {
        for reason in ["One of the helper's two files is missing.", "The request timed out.", ""] {
            let h = Harness()
            h.control.statusOverride = .unreachable(reason: reason)
            await h.start()

            let step = try XCTUnwrap(h.model.setupStep)
            let copy = try XCTUnwrap(SetupCard(model: h.model, step: step).copy)
            XCTAssertEqual(copy.title, "Fan control is unavailable")
            let why = reason.isEmpty ? "Thermal can't use the helper." : reason
            XCTAssertEqual(copy.body, "\(why) Reinstalling the helper usually fixes this; macOS asks for your administrator password once:")
            XCTAssertEqual(SettingsPage(model: h.model, back: {}).helperStatusInfo.text, "Unavailable")
        }
    }

    func testSetupProgressTitleCoversApprovalAndVerification() {
        XCTAssertEqual(SetupCard.installingTitle, "Setting up fan control…")
    }
}
