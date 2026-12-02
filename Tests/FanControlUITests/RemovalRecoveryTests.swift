import XCTest
import FanControlCore
@testable import FanControlUI

@MainActor
final class RemovalRecoveryTests: XCTestCase {
    func testAStatusRequestFromBeforeRemovalCannotBringBackTheOldHelperStatus() async {
        let h = Harness()
        await h.start()
        guard let oldState = h.model.helperState else { return XCTFail("Expected a running helper") }
        let answer = Gate()
        h.control.installed = false
        h.control.statusOverride = .ready(oldState)
        h.control.statusGate = answer
        let poll = Task { await h.model.refresh() }
        await waitUntil { answer.waiting == 1 }
        h.control.statusOverride = nil
        h.control.statusGate = nil

        let removal = Task { await h.model.removeHelper() }
        var completed = false
        let completion = Task {
            await removal.value
            completed = true
        }
        await waitUntil { h.model.isRemovingHelper || completed }
        XCTAssertFalse(completed, "the older status call is still outstanding")
        answer.open()
        await poll.value
        await completion.value
        await h.settle()

        XCTAssertEqual(h.model.helperStatus, .notInstalled)
        XCTAssertNil(h.model.helperState)
    }

    func testAnUnsuccessfulRemovalResumesSpeedsWithoutWritingDuringThePrompt() async {
        for error in [FanControlError.installCancelled, .installFailed("Could not remove the helper.")] {
            let control = RemovalPrompt(error: error)
            let model = AppModel(
                services: AppServices(fans: FakeFans(), temperatures: FakeTemperatures(), control: control),
                store: InMemoryPreferenceStore(), loginItem: FakeLoginItem()
            )
            await model.start()
            model.stopPolling()
            model.setCustomSpeed(3250, for: 0, isFinal: true)
            await model.waitUntilIdle()

            let removal = Task { await model.removeHelper() }
            await waitUntil { control.prompt.waiting == 1 }
            control.base.clearCalls()
            await model.refresh()
            await model.waitUntilIdle()

            XCTAssertTrue(control.base.forced.isEmpty)
            XCTAssertEqual(control.refusedWrites, 0)
            XCTAssertTrue(control.base.targetCalls.isEmpty)
            control.prompt.open()
            await removal.value
            await model.waitUntilIdle()
            XCTAssertEqual(control.base.forced, [0: 3250])
            XCTAssertEqual(control.base.targetCalls.map(\.rpm), [3250])
            XCTAssertNil(model.notice)
        }
    }
}

private final class RemovalPrompt: FanControlService, @unchecked Sendable {
    let base = FakeControl()
    let prompt = Gate()
    let error: FanControlError
    private let lock = NSLock()
    private var refusals = 0
    var refusedWrites: Int { lock.withLock { refusals } }

    init(error: FanControlError) { self.error = error }

    func status() async -> HelperStatus { await base.status() }
    func install() async throws {}
    func uninstall() async throws {
        try await base.setAllAuto()
        await prompt.wait()
        throw error
    }
    func state() async throws -> HelperState { try await base.state() }
    func setAuto(fanIndex: Int) async throws { try await base.setAuto(fanIndex: fanIndex) }
    func setTarget(fanIndex: Int, rpm: Int, lastSeenRevertID: String?) async throws -> Int {
        if prompt.waiting > 0 {
            lock.withLock { refusals += 1 }
            throw FanControlError.rejected("Helper setup is in progress.")
        }
        return try await base.setTarget(fanIndex: fanIndex, rpm: rpm, lastSeenRevertID: lastSeenRevertID)
    }
    func setAllAuto() async throws { try await base.setAllAuto() }
    func disconnectIfIdle() async { await base.disconnectIfIdle() }
}
