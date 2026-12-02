import FanControlCore
import Foundation
@testable import HelperClient
import XCTest

/// Drives the app's session over real XPC connections to a stand-in helper in this process.
/// Nothing here reaches the installed helper, its files or the administrator prompt.
final class HelperSessionTests: XCTestCase {
    // MARK: Installing the helper

    func testInstallEndsOnceTheAppItselfHasAnAnswer() async throws {
        let mac = FakeMac(files: (false, false))
        try await mac.session.install()
        XCTAssertEqual(mac.installations, 1)
        XCTAssertEqual(mac.helper.opened, 1)
        guard case .ready = await mac.session.status() else { return XCTFail("the new helper answers") }
    }

    func testReadsLeaveTheNewHelperToTheInstallersProbe() async throws {
        // It serves one connection at a time, and both files are there before the probe runs.
        for failure in [nil, FanControlError.installCancelled] {
            let mac = FakeMac(files: (true, false), holdsInstallation: true, installFailure: failure)
            let before = await mac.session.status()
            let install = Task { try await mac.session.install() }
            await waitUntil("installation begins") { mac.installations == 1 }
            mac.completeFiles()

            let during = await mac.session.status()
            XCTAssertEqual(during, before)
            await assertThrows(.rejected("Helper setup is in progress.")) { _ = try await mac.session.state() }
            XCTAssertEqual(mac.helper.opened, 0, "the app took the probe's place")

            mac.finishInstallation()
            if let failure {
                await assertThrows(failure) { try await install.value }
            } else {
                try await install.value
            }
            guard case .ready = await mac.session.status() else { return XCTFail("the helper is asked again") }
        }
    }

    func testAnAnswerFromBeforeTheInstallerIsNotTakenForTheNewHelper() async throws {
        // The app would leave setup during the password prompt, send a speed the session turns
        // away, and never see the helper come back, which is what has it send the speed again.
        for failure in [nil, FanControlError.installCancelled] {
            for answersDuringPrompt in [true, false] {
                let mac = FakeMac(files: (true, false), holdsInstallation: true, installFailure: failure)
                let before = await mac.session.status()
                mac.completeFiles()
                mac.helper.holdsReads = true
                let asked = Task { await mac.session.status() }
                await waitUntil("the read arrives") { mac.helper.heldReads == 1 }
                let install = Task { try await mac.session.install() }
                await waitUntil("installation begins") { mac.installations == 1 }
                mac.helper.holdsReads = false

                if answersDuringPrompt {
                    mac.helper.answerOneRead()
                    let answer = await asked.value
                    XCTAssertEqual(answer, before)
                    let during = await mac.session.status()
                    XCTAssertEqual(during, before)
                }
                mac.finishInstallation()
                if let failure {
                    await assertThrows(failure) { try await install.value }
                } else {
                    try await install.value
                }
                if !answersDuringPrompt {
                    mac.helper.answerOneRead()
                    let answer = await asked.value
                    XCTAssertEqual(answer, before)
                }
                guard case .ready = await mac.session.status() else { return XCTFail("the helper is asked again") }
            }
        }
    }

    func testAReadyHelperIsSeenToLeaveWhileItIsReplaced() async throws {
        // It can become ready just as the user asks for setup.
        for failure in [nil, FanControlError.installCancelled] {
            let mac = FakeMac(holdsInstallation: true, installFailure: failure)
            guard case .ready = await mac.session.status() else { return XCTFail("the old helper answers") }
            let install = Task { try await mac.session.install() }
            await waitUntil("installation begins") { mac.installations == 1 }
            let during = await mac.session.status()
            XCTAssertEqual(during, .unreachable(reason: "Helper setup is in progress."))

            mac.finishInstallation()
            _ = await install.result
            guard case .ready = await mac.session.status() else { return XCTFail("the helper is asked again") }
        }
    }

    func testTheHelperIsNotReadyBeforeSpeedsAreAccepted() async throws {
        let mac = FakeMac(files: (true, false))
        let before = await mac.session.status()
        mac.helper.holdsReads = true
        let install = Task { try await mac.session.install() }
        await waitUntil("the app asks the new helper itself") { mac.helper.heldReads == 1 }
        mac.helper.holdsReads = false

        await assertThrows(.rejected("Helper setup is in progress.")) { try await mac.session.setAuto(0) }
        let during = await mac.session.status()
        XCTAssertEqual(during, before)

        mac.helper.answerOneRead()
        try await install.value
        try await mac.session.setAuto(0)
        guard case .ready = await mac.session.status() else { return XCTFail("the helper is asked again") }
    }

    // MARK: Removing the helper

    func testUninstallConfirmsAutoFirst() async throws {
        let mac = FakeMac()
        try await mac.session.uninstall()
        XCTAssertEqual(mac.helper.calls, ["setAllFansAuto"])
        XCTAssertEqual(mac.removals, 1)
    }

    func testUninstallRemovesAHelperThatCannotBeReached() async throws {
        let mac = FakeMac()
        mac.helper.listener.invalidate()
        try await mac.session.uninstall()
        XCTAssertEqual(mac.removals, 1)
    }

    func testUninstallIsBlockedWhenALiveHelperCannotConfirmAuto() async {
        for files in [(true, true), (true, false), (false, true)] {
            let mac = FakeMac(files: files)
            mac.helper.autoAnswers = [.refuse("Fan 1 is stuck.")]
            await assertThrows(.rejected("Fan 1 is stuck.")) { try await mac.session.uninstall() }
            XCTAssertEqual(mac.removals, 0)
        }
    }

    func testUninstallRemovesAHelperThatNeverAnswers() async throws {
        let mac = FakeMac(timeout: 1)
        mac.helper.autoAnswers = [.silence, .silence]
        try await mac.session.uninstall()
        XCTAssertEqual(mac.helper.calls, ["setAllFansAuto", "setAllFansAuto"])
        XCTAssertEqual(mac.removals, 1)
    }

    func testUninstallHearsTheRefusalOfAHelperThatWasOnlyBusy() async {
        let mac = FakeMac(timeout: 2)
        mac.helper.autoAnswers = [.silence, .refuse("Fan 1 is stuck.")]
        await assertThrows(.rejected("Fan 1 is stuck.")) { try await mac.session.uninstall() }
        XCTAssertEqual(mac.removals, 0)
    }

    func testHalfAnInstallationCanBeRepairedOrRemoved() async {
        for files in [(true, false), (false, true)] {
            let mac = FakeMac(files: files)
            guard case .unreachable = await mac.session.status() else {
                return XCTFail("Settings offers removal only for a helper it knows about")
            }
        }
        let mac = FakeMac(files: (false, false))
        let status = await mac.session.status()
        XCTAssertEqual(status, .notInstalled)
    }

    // MARK: Disconnecting when idle

    func testIdleDisconnectWithNothingRunningIsImmediate() async throws {
        let mac = FakeMac()
        _ = try await mac.session.state()
        await mac.session.disconnectIfIdle()
        await waitUntil("the connection closes") { mac.helper.closed == 1 }
    }

    func testIdleDisconnectWaitsForAReadInFlight() async throws {
        let mac = FakeMac()
        mac.helper.holdsReads = true
        let state = Task { try await mac.session.state() }
        await waitUntil("the first read arrives") { mac.helper.heldReads == 1 }
        let status = Task { await mac.session.status() }
        await waitUntil("the second read arrives") { mac.helper.heldReads == 2 }

        await mac.session.disconnectIfIdle()
        mac.helper.answerOneRead()
        _ = try await state.value
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(mac.helper.closed, 0, "the second read still needs the connection")

        mac.helper.answerOneRead()
        guard case .ready = await status.value else { return XCTFail("the read was cut off") }
        await waitUntil("the connection closes") { mac.helper.closed == 1 }
        XCTAssertEqual(mac.helper.opened, 1)
    }

    func testANewRequestCancelsTheWaitingDisconnect() async throws {
        let mac = FakeMac()
        mac.helper.holdsReads = true
        let first = Task { try await mac.session.state() }
        await waitUntil("the first read arrives") { mac.helper.heldReads == 1 }
        await mac.session.disconnectIfIdle()
        try await mac.session.setAuto(0)

        mac.helper.answerOneRead()
        _ = try await first.value
        mac.helper.holdsReads = false
        _ = try await mac.session.state()
        XCTAssertEqual(mac.helper.opened, 1, "the connection stayed open")

        await mac.session.disconnectIfIdle()
        await waitUntil("the connection closes") { mac.helper.closed == 1 }
    }

    func testARefusedWriteStillLetsTheWaitingDisconnectRun() async throws {
        let mac = FakeMac()
        mac.helper.autoAnswers = [.silence]
        let write = Task { try await mac.session.setAllAuto() }
        await waitUntil("the write arrives") { mac.helper.calls.count == 1 }
        await mac.session.disconnectIfIdle()
        mac.helper.answerSilencedWrite("Fan 1 is stuck.")
        await assertThrows(.rejected("Fan 1 is stuck.")) { try await write.value }
        await waitUntil("the connection closes") { mac.helper.closed == 1 }
    }

    func testACancelledReadStillLetsTheWaitingDisconnectRun() async throws {
        let mac = FakeMac()
        mac.helper.holdsReads = true
        let read = Task { try await mac.session.state() }
        await waitUntil("the read arrives") { mac.helper.heldReads == 1 }
        await mac.session.disconnectIfIdle()
        read.cancel()
        mac.helper.answerOneRead()
        _ = try await read.value
        await waitUntil("the connection closes") { mac.helper.closed == 1 }
    }

    func testARequestThatTimedOutNoLongerCounts() async throws {
        let mac = FakeMac(timeout: 2)
        mac.helper.holdsReads = true
        await assertThrows(.helperUnreachable("The request timed out.")) { _ = try await mac.session.state() }
        mac.helper.holdsReads = false

        _ = try await mac.session.state()
        await waitUntil("only the timed-out connection closes") { mac.helper.closed == 1 }
        await mac.session.disconnectIfIdle()
        await waitUntil("the second connection closes") { mac.helper.closed == 2 }
        XCTAssertEqual(mac.helper.opened, 2)
    }

    func testIdleDisconnectNeverRunsDuringRemoval() async throws {
        let mac = FakeMac(holdsRemoval: true)
        mac.helper.holdsReads = true
        let read = Task { try await mac.session.state() }
        await waitUntil("the read arrives") { mac.helper.heldReads == 1 }
        let removal = Task { try await mac.session.uninstall() }
        await waitUntil("removal begins") { mac.removals == 1 }

        await mac.session.disconnectIfIdle()
        mac.helper.answerOneRead()
        _ = try await read.value
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(mac.helper.closed, 0)

        mac.finishRemoval()
        try await removal.value
        await waitUntil("removal closes the connection") { mac.helper.closed == 1 }
    }

    // MARK: Support

    private func assertThrows(_ expected: FanControlError, line: UInt = #line,
                              _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Expected \(expected)", line: line)
        } catch {
            XCTAssertEqual(error as? FanControlError, expected, line: line)
        }
    }

    private func waitUntil(_ what: String, line: UInt = #line, _ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("Timed out: \(what)", line: line) }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}

/// A session together with everything it would otherwise find on the Mac.
private final class FakeMac: @unchecked Sendable {
    let helper = FakeHelper()
    private(set) var session: HelperSession!
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private var files: (Bool, Bool)
    private var installationCount = 0
    private var removalCount = 0

    init(files: (Bool, Bool) = (true, true), timeout: TimeInterval = 5, holdsInstallation: Bool = false,
         installFailure: FanControlError? = nil, holdsRemoval: Bool = false) {
        self.files = files
        let endpoint = helper.listener.endpoint
        session = HelperSession(environment: HelperEnvironment(
            installedFiles: { [weak self] in
                guard let self else { return (false, false) }
                return self.lock.withLock { self.files }
            },
            connect: { NSXPCConnection(listenerEndpoint: endpoint) },
            install: { [weak self] in
                guard let self else { return }
                self.lock.withLock { self.installationCount += 1 }
                if holdsInstallation { _ = self.gate.wait(timeout: .now() + 20) }
                if let installFailure { throw installFailure }
                self.completeFiles()
            },
            uninstall: { [weak self] in
                guard let self else { return }
                self.lock.withLock {
                    self.removalCount += 1
                    self.files = (false, false)
                }
                if holdsRemoval { _ = self.gate.wait(timeout: .now() + 20) }
            },
            timeout: timeout
        ))
    }

    var installations: Int { lock.withLock { installationCount } }
    func completeFiles() { lock.withLock { files = (true, true) } }
    func finishInstallation() { gate.signal() }
    var removals: Int { lock.withLock { removalCount } }
    func finishRemoval() { gate.signal() }
}

private final class FakeHelper: NSObject, NSXPCListenerDelegate, FanHelperXPCProtocol, @unchecked Sendable {
    enum Answer { case confirm, refuse(String), silence }

    let listener = NSXPCListener.anonymous()
    private let lock = NSLock()
    private var _calls: [String] = []
    private var _opened = 0
    private var _closed = 0
    private var _holdsReads = false
    private var _autoAnswers: [Answer] = []
    private var reads: [(Data?) -> Void] = []
    private var writes: [(String?) -> Void] = []

    override init() {
        super.init()
        listener.delegate = self
        listener.resume()
    }

    deinit { listener.invalidate() }

    var calls: [String] { lock.withLock { _calls } }
    var opened: Int { lock.withLock { _opened } }
    var closed: Int { lock.withLock { _closed } }
    var heldReads: Int { lock.withLock { reads.count } }
    var holdsReads: Bool {
        get { lock.withLock { _holdsReads } }
        set { lock.withLock { _holdsReads = newValue } }
    }
    /// Answers for the coming `setAllFansAuto` calls; confirmed once they run out.
    var autoAnswers: [Answer] {
        get { lock.withLock { _autoAnswers } }
        set { lock.withLock { _autoAnswers = newValue } }
    }

    func answerOneRead() { lock.withLock { reads.removeFirst() }(Self.state) }
    func answerSilencedWrite(_ reason: String?) { lock.withLock { writes.removeFirst() }(reason) }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        lock.withLock { _opened += 1 }
        connection.exportedInterface = NSXPCInterface(with: FanHelperXPCProtocol.self)
        connection.exportedObject = self
        connection.invalidationHandler = { [weak self] in
            guard let self else { return }
            self.lock.withLock { self._closed += 1 }
        }
        connection.resume()
        return true
    }

    func getState(reply: @escaping (Data?) -> Void) {
        let held = lock.withLock {
            if _holdsReads { reads.append(reply) }
            return _holdsReads
        }
        if !held { reply(Self.state) }
    }

    func setFanAuto(_ fanIndex: Int, reply: @escaping (String?) -> Void) { reply(nil) }
    func setFanTarget(_ fanIndex: Int, rpm: Int, reply: @escaping (Int, String?) -> Void) { reply(rpm, nil) }

    func setAllFansAuto(reply: @escaping (String?) -> Void) {
        let answer: Answer = lock.withLock {
            _calls.append("setAllFansAuto")
            let answer = _autoAnswers.isEmpty ? Answer.confirm : _autoAnswers.removeFirst()
            if case .silence = answer { writes.append(reply) }
            return answer
        }
        switch answer {
        case .confirm: reply(nil)
        case .refuse(let reason): reply(reason)
        case .silence: break
        }
    }

    private static let state = try? JSONEncoder().encode(HelperState(
        helperVersion: FanControlIdentifiers.helperVersion,
        protocolVersion: FanControlIdentifiers.helperProtocolVersion,
        forcedTargets: [:], thermalFailsafeActive: false, hottestCelsius: 50, lastAutomaticRevertReason: nil
    ))
}
