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

    /// What the helper answered, in the words the installer compares.
    static func run(
        as process: ProcessIdentity = .live,
        connect: () -> NSXPCConnection = {
            NSXPCConnection(machServiceName: FanControlIdentifiers.helperMachServiceName, options: .privileged)
        }
    ) throws -> String {
        if process.users().effective == 0 { try becomeConsoleUser(process) }
        let state = try askForState(within: patience, connect: connect)
        return "\(state.helperVersion) \(state.protocolVersion)"
    }

    private static func becomeConsoleUser(_ process: ProcessIdentity) throws {
        guard let (user, group) = process.consoleUser(), user != 0 else {
            throw FanControlError.rejected("Nobody is logged in at this Mac's screen to use the helper.")
        }
        // The user last: without root, the groups could no longer be changed.
        guard process.setGroups(group), process.setGroup(group), process.setUser(user),
              process.users() == (user, user), !process.setUser(0) else {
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

/// Who this process runs as, so tests can stand in for the kernel: only root can change it.
struct ProcessIdentity {
    var users: () -> (real: uid_t, effective: uid_t)
    /// The user at the Mac's screen, with their main group.
    var consoleUser: () -> (user: uid_t, group: gid_t)?
    /// Leaves the process in this group alone.
    var setGroups: (gid_t) -> Bool
    var setGroup: (gid_t) -> Bool
    var setUser: (uid_t) -> Bool

    static let live = ProcessIdentity(
        users: { (getuid(), geteuid()) },
        consoleUser: {
            var user = uid_t.max
            var group = gid_t.max
            guard SCDynamicStoreCopyConsoleUser(nil, &user, &group) != nil else { return nil }
            return (user, group)
        },
        setGroups: { group in withUnsafePointer(to: group) { setgroups(1, $0) == 0 } },
        setGroup: { setgid($0) == 0 },
        setUser: { setuid($0) == 0 }
    )
}
