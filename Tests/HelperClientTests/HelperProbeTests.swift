import FanControlCore
@testable import FanControlHelper
import Foundation
import XCTest

/// The probe that decides whether an installation stands, over real XPC connections to a
/// stand-in helper in this process.
final class HelperProbeTests: XCTestCase {
    // MARK: What the installer's arguments start

    func testOnlyExactArgumentsChooseAMode() {
        XCTAssertEqual(HelperMode(arguments: []), .daemon)
        XCTAssertEqual(HelperMode(arguments: ["--check"]), .check)
        XCTAssertEqual(HelperMode(arguments: ["--probe"]), .probe)
        XCTAssertEqual(HelperMode(arguments: ["--selftest"]), .selfTest)
        for arguments in [["--unknown"], [""], ["probe"], ["--probe", "--probe"], ["--check", "--probe"], ["--probe", ""]] {
            XCTAssertNil(HelperMode(arguments: arguments), "\(arguments)")
        }
    }

    func testEachModeStartsOnlyItsOwnWorkAndSaysWhatTheInstallerReads() throws {
        for (mode, work, answer) in [(HelperMode.check, "check", "checked"), (.probe, "probe", "probed"),
                                     (.daemon, "daemon", nil), (.selfTest, "self-test", nil)] {
            var started: [String] = []
            let said = try mode.start(
                check: { started.append("check"); return "checked" },
                probe: { started.append("probe"); return "probed" },
                asRoot: { started.append($0 ? "self-test" : "daemon") }
            )
            XCTAssertEqual(started, [work])
            XCTAssertEqual(said, answer)
        }
    }

    // MARK: Becoming the user at the screen

    func testTheRealProcessAsksTheKernel() throws {
        try XCTSkipIf(geteuid() == 0)
        let live = ProcessIdentity.live
        XCTAssertTrue(live.users() == (getuid(), geteuid()))
        XCTAssertTrue(live.setUser(getuid()))
        XCTAssertTrue(live.setGroup(getgid()))
        XCTAssertFalse(live.setUser(0), "only root may become root")
        XCTAssertFalse(live.setGroups(getgid()), "only root may change its groups")
        // The console belongs to whoever is at the screen, and to root while nobody is.
        var console = stat()
        XCTAssertEqual(stat("/dev/console", &console), 0)
        XCTAssertEqual(live.consoleUser()?.user ?? 0, console.st_uid)
    }

    func testRootBecomesTheUserAtTheScreenBeforeItConnects() throws {
        let process = FakeProcess()
        let helper = ScriptedHelper([.answer(version: "9.8.7", protocolVersion: 42)])
        let answer = try HelperProbe.run(as: process.identity) {
            process.log("connect as \(process.user)")
            return NSXPCConnection(listenerEndpoint: helper.listener.endpoint)
        }
        XCTAssertEqual(answer, "9.8.7 42", "what the installer compares")
        XCTAssertEqual(process.calls, ["groups 20", "group 20", "user 501", "user 0", "connect as 501"])
    }

    func testAnythingButACompleteChangeOfUserEndsTheProbe() {
        let failures: [(String, (FakeProcess) -> Void, [String])] = [
            ("nobody at the screen", { $0.console = nil }, []),
            ("root at the screen", { $0.console = (0, 0) }, []),
            ("groups refused", { $0.refused = "groups 20" }, ["groups 20"]),
            ("group refused", { $0.refused = "group 20" }, ["groups 20", "group 20"]),
            ("user refused", { $0.refused = "user 501" }, ["groups 20", "group 20", "user 501"]),
            ("the user stays root", { $0.ignored = "user 501" }, ["groups 20", "group 20", "user 501"]),
            ("root can be had back", { $0.canReturnToRoot = true }, ["groups 20", "group 20", "user 501", "user 0"]),
        ]
        for (name, breakIt, calls) in failures {
            let process = FakeProcess()
            breakIt(process)
            XCTAssertThrowsError(try HelperProbe.run(as: process.identity) {
                XCTFail("connected although \(name)")
                return NSXPCConnection(listenerEndpoint: NSXPCListener.anonymous().endpoint)
            }, name)
            XCTAssertEqual(process.calls, calls, name)
        }
    }

    func testAUserIsAskedAsThemselves() throws {
        let process = FakeProcess(user: 501)
        let helper = ScriptedHelper([.answer(version: "1.0", protocolVersion: 1)])
        XCTAssertEqual(try HelperProbe.run(as: process.identity) {
            NSXPCConnection(listenerEndpoint: helper.listener.endpoint)
        }, "1.0 1")
        XCTAssertEqual(process.calls, [])
    }

    // MARK: Asking

    func testAnAnswerIsPassedOnAsTheHelperGaveIt() throws {
        let helper = ScriptedHelper([.answer(version: "9.8.7", protocolVersion: 42)])
        let state = try helper.probe(within: 30)
        XCTAssertEqual(state.helperVersion, "9.8.7")
        XCTAssertEqual(state.protocolVersion, 42)
        XCTAssertEqual(helper.opened, 1)
    }

    func testAHelperThatIsBusyOrStartedAgainIsAskedAgain() throws {
        // Serving another connection, gone in the middle of the request, and answering nonsense.
        let helper = ScriptedHelper([.refuse, .leave, .answerNothing, .answer(version: "1.0", protocolVersion: 1)])
        XCTAssertEqual(try helper.probe(within: 30).helperVersion, "1.0")
        XCTAssertEqual(helper.opened, 4)
    }

    func testAHelperThatNeverAnswersIsGivenUpOn() {
        let stalled = ScriptedHelper([.silence])
        let start = ContinuousClock.now
        XCTAssertThrowsError(try stalled.probe(within: 0.5)) {
            XCTAssertEqual($0 as? FanControlError, .helperUnreachable("The request timed out."))
        }
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - start, .milliseconds(500))
        XCTAssertEqual(stalled.opened, 1)

        XCTAssertThrowsError(try ScriptedHelper([.refuse]).probe(within: 0.5))
        let gone = ScriptedHelper([])
        gone.listener.invalidate()
        XCTAssertThrowsError(try gone.probe(within: 0.5))
    }

    func testTheProbeHangsUpSoThatTheAppCanConnect() throws {
        let helper = ScriptedHelper([.answer(version: "1.0", protocolVersion: 1)])
        _ = try helper.probe(within: 30)
        wait(for: [helper.hungUp], timeout: 10)
    }
}

/// A process of root's with the kernel's rule that only root may change its groups and user.
private final class FakeProcess {
    var console: (user: uid_t, group: gid_t)? = (501, 20)
    var refused: String?
    var ignored: String?
    var canReturnToRoot = false
    private(set) var user: uid_t
    private(set) var calls: [String] = []

    init(user: uid_t = 0) { self.user = user }

    var identity: ProcessIdentity {
        ProcessIdentity(
            users: { (self.user, self.user) },
            consoleUser: { self.console },
            setGroups: { self.change("groups \($0)") },
            setGroup: { self.change("group \($0)") },
            setUser: { user in
                guard self.change("user \(user)") || self.canReturnToRoot else { return false }
                if self.ignored != "user \(user)" { self.user = user }
                return true
            }
        )
    }

    func log(_ call: String) { calls.append(call) }

    private func change(_ call: String) -> Bool {
        log(call)
        return user == 0 && refused != call
    }
}

/// Meets each connection in turn as scripted, and any further ones like the last.
private final class ScriptedHelper: NSObject, NSXPCListenerDelegate, FanHelperXPCProtocol, @unchecked Sendable {
    enum Behaviour { case answer(version: String, protocolVersion: Int), answerNothing, refuse, leave, silence }

    let listener = NSXPCListener.anonymous()
    let hungUp = XCTestExpectation(description: "the probe closes its connection")
    private let lock = NSLock()
    private let script: [Behaviour]
    private var count = 0
    private var unanswered: [(Data?) -> Void] = []

    init(_ script: [Behaviour]) {
        self.script = script
        super.init()
        listener.delegate = self
        listener.resume()
    }

    deinit { listener.invalidate() }

    var opened: Int { lock.withLock { count } }

    func probe(within limit: TimeInterval) throws -> HelperState {
        try HelperProbe.askForState(within: limit) { NSXPCConnection(listenerEndpoint: listener.endpoint) }
    }

    private var behaviour: Behaviour { lock.withLock { script[min(count, script.count) - 1] } }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        lock.withLock { count += 1 }
        if case .refuse = behaviour { return false }
        connection.exportedInterface = NSXPCInterface(with: FanHelperXPCProtocol.self)
        connection.exportedObject = self
        connection.invalidationHandler = { [hungUp] in hungUp.fulfill() }
        connection.resume()
        return true
    }

    func getState(reply: @escaping (Data?) -> Void) {
        switch behaviour {
        case .answer(let version, let protocolVersion):
            reply(try? JSONEncoder().encode(HelperState(
                helperVersion: version, protocolVersion: protocolVersion, forcedTargets: [:],
                thermalFailsafeActive: false, hottestCelsius: nil, lastAutomaticRevertReason: nil
            )))
        case .answerNothing: reply(nil)
        case .leave: NSXPCConnection.current()?.invalidate()
        case .silence, .refuse: lock.withLock { unanswered.append(reply) }
        }
    }

    func setFanAuto(_ fanIndex: Int, reply: @escaping (String?) -> Void) { XCTFail("The probe only reads") }
    func setFanTarget(_ fanIndex: Int, rpm: Int, reply: @escaping (Int, String?) -> Void) { XCTFail("The probe only reads") }
    func setAllFansAuto(reply: @escaping (String?) -> Void) { XCTFail("The probe only reads") }
}
