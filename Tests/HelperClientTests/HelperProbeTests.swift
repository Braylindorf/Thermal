import FanControlCore
@testable import FanControlHelper
import Foundation
import XCTest

/// The probe that decides whether an installation stands, over real XPC connections to a
/// stand-in helper in this process.
final class HelperProbeTests: XCTestCase {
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
