import Darwin
import Foundation
import FanControlCore
import SystemConfiguration

/// The other end of the installer's last question: does the helper that launchd now has answer
/// the way the app needs it to? The installer runs `--probe` as root, but the helper admits only
/// the user at the Mac's screen, so the probe becomes that user for good before it connects.
enum HelperProbe {
    /// launchd can hold a helper's next start back for ten seconds after it left. This sees one
    /// such wait through, and the installer's own limit on the probe is a little longer.
    static let patience: TimeInterval = 20

    static func run() throws {
        if geteuid() == 0 { try becomeConsoleUser() }
        let state = try askForState(within: patience) {
            NSXPCConnection(machServiceName: FanControlIdentifiers.helperMachServiceName, options: .privileged)
        }
        print("\(state.helperVersion) \(state.protocolVersion)")
    }

    private static func becomeConsoleUser() throws {
        var user = uid_t.max
        var group = gid_t.max
        guard SCDynamicStoreCopyConsoleUser(nil, &user, &group) != nil, user != 0 else {
            throw FanControlError.rejected("Nobody is logged in at this Mac's screen to use the helper.")
        }
        // The user last: without root, the groups could no longer be changed.
        guard setgroups(1, &group) == 0, setgid(group) == 0, setuid(user) == 0,
              getuid() == user, geteuid() == user, setuid(0) != 0 else {
            throw FanControlError.rejected("Couldn't ask the helper as the user at this Mac's screen.")
        }
    }

    /// Asks until the helper answers or the time is up. A connection is lost when launchd starts
    /// the helper again, and refused while the helper still serves another one.
    static func askForState(within limit: TimeInterval, connect: () -> NSXPCConnection) throws -> HelperState {
        let deadline = DispatchTime.now() + limit
        var failure = "The helper didn't answer."
        repeat {
            let connection = connect()
            connection.remoteObjectInterface = NSXPCInterface(with: FanHelperXPCProtocol.self)
            connection.resume()
            defer { connection.invalidate() }

            let reply = Reply()
            let remote = connection.remoteObjectProxyWithErrorHandler { reply.finish(.failure($0)) }
            (remote as? any FanHelperXPCProtocol)?.getState { data in
                reply.finish(Result { try JSONDecoder().decode(HelperState.self, from: data ?? Data()) })
            }
            switch reply.wait(until: deadline) {
            case .success(let state)?: return state
            case .failure(let error)?: failure = error.localizedDescription
            case nil: throw FanControlError.helperUnreachable("The request timed out.")
            }
            Thread.sleep(forTimeInterval: 0.25)
        } while DispatchTime.now() < deadline
        throw FanControlError.helperUnreachable(failure)
    }

    /// The first outcome of one request, handed over from the connection's queue.
    private final class Reply: @unchecked Sendable {
        private let lock = NSLock()
        private let arrived = DispatchSemaphore(value: 0)
        private var result: Result<HelperState, Error>?

        func finish(_ outcome: Result<HelperState, Error>) {
            let isFirst = lock.withLock {
                defer { result = result ?? outcome }
                return result == nil
            }
            if isFirst { arrived.signal() }
        }

        func wait(until deadline: DispatchTime) -> Result<HelperState, Error>? {
            _ = arrived.wait(timeout: deadline)
            return lock.withLock { result }
        }
    }
}
