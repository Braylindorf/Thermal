import Foundation
import FanControlCore

public final class HelperFanControlService: FanControlService {
    private let client = HelperSession(environment: .live)

    public init() {}

    public func status() async -> HelperStatus { await client.status() }
    public func install() async throws { try await client.install() }
    public func uninstall() async throws { try await client.uninstall() }
    public func state() async throws -> HelperState { try await client.state() }
    public func setAuto(fanIndex: Int) async throws { try await client.setAuto(fanIndex) }
    public func setTarget(fanIndex: Int, rpm: Int, lastSeenRevertID: String?) async throws -> Int {
        try await client.setTarget(fanIndex, rpm: rpm, lastSeenRevertID: lastSeenRevertID)
    }
    public func setAllAuto() async throws { try await client.setAllAuto() }
    public func disconnectIfIdle() async { await client.disconnectIfIdle() }
}

/// What a session touches outside this process, so tests can stand in for the installed
/// helper, the two files and the administrator prompt.
struct HelperEnvironment: Sendable {
    var installedFiles: @Sendable () -> (helper: Bool, plist: Bool)
    var connect: @Sendable () -> NSXPCConnection
    var install: @Sendable () throws -> Void
    var uninstall: @Sendable () throws -> Void
    /// How long a request may take, unless it is known to need longer.
    var timeout: TimeInterval

    static let live = HelperEnvironment(
        installedFiles: {
            let files = FileManager.default
            return (files.fileExists(atPath: FanControlIdentifiers.helperInstallPath),
                    files.fileExists(atPath: FanControlIdentifiers.helperPlistPath))
        },
        connect: {
            NSXPCConnection(machServiceName: FanControlIdentifiers.helperMachServiceName, options: .privileged)
        },
        install: {
            try HelperInstallation.install(source: HelperInstallation.bundledHelper(nextTo: Bundle.main.executableURL))
        },
        uninstall: { try HelperInstallation.uninstall() },
        timeout: 10
    )
}

actor HelperSession {
    private static let setupInProgress = "Helper setup is in progress."

    private let environment: HelperEnvironment
    private var connection: (link: NSXPCConnection, id: UUID)?
    private var changingInstallation = false
    /// From the password prompt until the new helper has answered. It serves one connection at a
    /// time, and the installer undoes its work unless it gets that one, so nothing else here may
    /// connect meanwhile.
    private var installing = false
    private var installations = 0
    private var lastStatus = HelperStatus.notInstalled
    private var outstandingControls = 0
    /// Every request awaiting its answer, reads included: closing the connection cuts them off.
    private var outstandingRequests = 0
    /// An idle disconnect is waiting for the last of them.
    private var disconnectOwed = false

    init(environment: HelperEnvironment) { self.environment = environment }

    deinit { connection?.link.invalidate() }

    private var installedFiles: (helper: Bool, plist: Bool) { environment.installedFiles() }

    private var installed: Bool {
        let files = installedFiles
        return files.helper && files.plist
    }

    /// During an installation this is what was last known, but never that the helper is ready:
    /// the app sends the user's speeds again when it sees the helper come back, and they would be
    /// turned away until then. So an answer that an installation overtook doesn't count either.
    func status() async -> HelperStatus {
        guard !installing else { return lastStatus }
        let asked = installations
        let status = await currentStatus()
        if asked == installations { lastStatus = status }
        return lastStatus
    }

    private func currentStatus() async -> HelperStatus {
        let files = installedFiles
        guard files.helper || files.plist else { return .notInstalled }
        // Reported as a broken helper, so that the app offers both reinstalling and removing it.
        guard files.helper && files.plist else {
            return .unreachable(reason: "One of the helper's two files is missing.")
        }
        do {
            return HelperStatusMapping.classify(try await fetchState())
        } catch {
            return .unreachable(reason: error.localizedDescription)
        }
    }

    func state() async throws -> HelperState {
        guard installed else { throw FanControlError.helperNotInstalled }
        guard !installing else { throw FanControlError.rejected(Self.setupInProgress) }
        let state = try await fetchState()
        guard state.protocolVersion == FanControlIdentifiers.helperProtocolVersion else {
            throw FanControlError.helperUnreachable("Unsupported helper protocol version \(state.protocolVersion).")
        }
        return state
    }

    func setAuto(_ index: Int) async throws {
        try beginControl()
        defer { outstandingControls -= 1 }
        let _: Void = try await request { proxy, finish in
            proxy.setFanAuto(index) { reason in finish(Self.reply((), reason)) }
        }
    }

    func setTarget(_ index: Int, rpm: Int, lastSeenRevertID: String?) async throws -> Int {
        try beginControl()
        defer { outstandingControls -= 1 }
        return try await request(timeout: 12) { proxy, finish in
            proxy.setFanTarget(index, rpm: rpm, lastSeenRevertID: lastSeenRevertID) { data in
                guard let data, let answer = try? JSONDecoder().decode(TargetReply.self, from: data) else {
                    finish(.failure(.helperUnreachable("Invalid speed response.")))
                    return
                }
                finish(answer.result)
            }
        }
    }

    func setAllAuto() async throws {
        try beginControl()
        defer { outstandingControls -= 1 }
        try await sendAllAuto()
    }

    func disconnectIfIdle() {
        guard !changingInstallation else { return }
        guard outstandingRequests == 0 else {
            disconnectOwed = true
            return
        }
        resetConnection()
    }

    private func beginRequest() {
        outstandingRequests += 1
        // Whoever asked for the disconnect did so before this request was wanted.
        disconnectOwed = false
    }

    private func endRequest() {
        outstandingRequests -= 1
        guard disconnectOwed, outstandingRequests == 0, !changingInstallation else { return }
        disconnectOwed = false
        resetConnection()
    }

    func install() async throws {
        try beginInstallation()
        defer { changingInstallation = false }
        try await waitForControls()
        installing = true
        defer { installing = false }
        installations += 1
        if case .ready = lastStatus { lastStatus = .unreachable(reason: Self.setupInProgress) }
        let installFiles = environment.install
        try await Task.detached(priority: .userInitiated) { try installFiles() }.value
        resetConnection()

        // It has answered the installer. If it has left again by now, launchd can hold back its
        // next start for ten seconds.
        let deadline = ContinuousClock.now + .seconds(20)
        var lastFailure = "The installed helper did not answer."
        repeat {
            do {
                let state = try await fetchState(timeout: 2)
                switch HelperStatusMapping.classify(state) {
                case .ready: return
                case .needsUpdate(let version): lastFailure = "The helper still reports version \(version)."
                case .unreachable(let reason): lastFailure = reason
                case .notInstalled: break
                }
            } catch {
                lastFailure = error.localizedDescription
            }
            resetConnection()
            try await Task.sleep(for: .milliseconds(250))
        } while ContinuousClock.now < deadline
        throw FanControlError.installFailed(lastFailure)
    }

    func uninstall() async throws {
        try beginInstallation()
        defer { changingInstallation = false }
        try await waitForControls()
        let files = installedFiles
        guard files.helper || files.plist else { return }
        // A helper that answers must confirm every fan is back on Auto before it goes, even if
        // one of its files is missing. Silence gets a second request, because the first may
        // have met a stale connection or a helper still busy with an earlier write. A helper
        // silent both times has to be removable all the same: launchd's SIGTERM then gives it
        // one more chance to hand the fans back.
        do {
            try await sendAllAuto()
        } catch FanControlError.helperUnreachable {
            try await Task.sleep(for: .milliseconds(250))
            do {
                try await sendAllAuto()
            } catch FanControlError.helperUnreachable {}
        }
        let removeFiles = environment.uninstall
        try await Task.detached(priority: .userInitiated) { try removeFiles() }.value
        resetConnection()
        let remaining = installedFiles
        guard !remaining.helper, !remaining.plist else {
            throw FanControlError.installFailed("The helper files were not removed.")
        }
    }

    private func beginInstallation() throws {
        guard !changingInstallation else {
            throw FanControlError.installFailed("A helper installation change is already in progress.")
        }
        changingInstallation = true
        disconnectOwed = false
    }

    private func waitForControls() async throws {
        while outstandingControls > 0 {
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    private func beginControl() throws {
        guard installed else { throw FanControlError.helperNotInstalled }
        guard !changingInstallation else {
            throw FanControlError.rejected(Self.setupInProgress)
        }
        outstandingControls += 1
    }

    private func sendAllAuto() async throws {
        let _: Void = try await request { proxy, finish in
            proxy.setAllFansAuto { reason in finish(Self.reply((), reason)) }
        }
    }

    private func fetchState(timeout: TimeInterval? = nil) async throws -> HelperState {
        try await request(timeout: timeout) { proxy, finish in
            proxy.getState { data in
                guard let data, let state = try? JSONDecoder().decode(HelperState.self, from: data) else {
                    finish(.failure(.helperUnreachable("Invalid state response.")))
                    return
                }
                finish(.success(state))
            }
        }
    }

    private static func reply<T>(_ result: T, _ reason: String?) -> Result<T, FanControlError> {
        if let reason { return .failure(.rejected(reason)) }
        return .success(result)
    }

    private func liveConnection() -> (link: NSXPCConnection, id: UUID) {
        if let connection { return connection }

        let new = environment.connect()
        new.remoteObjectInterface = NSXPCInterface(with: FanHelperXPCProtocol.self)
        let id = UUID()
        let onLoss: @Sendable () -> Void = { [weak self] in
            Task { await self?.dropConnection(id) }
        }
        new.interruptionHandler = onLoss
        new.invalidationHandler = onLoss
        connection = (new, id)
        new.resume()
        return (new, id)
    }

    private func dropConnection(_ lost: UUID) {
        if connection?.id == lost { resetConnection() }
    }

    private func resetConnection() {
        let old = connection
        connection = nil
        old?.link.invalidate()
    }

    private func request<T>(
        timeout: TimeInterval? = nil,
        _ send: (any FanHelperXPCProtocol, @escaping (Result<T, FanControlError>) -> Void) -> Void
    ) async throws -> T {
        beginRequest()
        defer { endRequest() }
        let timeout = timeout ?? environment.timeout
        let (link, id) = liveConnection()
        do {
            return try await withCheckedThrowingContinuation { continuation in
                let reply = XPCReply(continuation)
                let expiry = DispatchWorkItem {
                    reply.complete(.failure(.helperUnreachable("The request timed out.")))
                }
                reply.timeout = expiry
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: expiry)
                let remote = link.remoteObjectProxyWithErrorHandler { error in
                    reply.complete(.failure(.helperUnreachable(error.localizedDescription)))
                }
                guard let proxy = remote as? any FanHelperXPCProtocol else {
                    reply.complete(.failure(.helperUnreachable("Could not create the connection proxy.")))
                    return
                }
                send(proxy, reply.complete)
            }
        } catch {
            if case FanControlError.helperUnreachable = error { dropConnection(id) }
            throw error
        }
    }
}

enum HelperStatusMapping {
    static func classify(_ state: HelperState) -> HelperStatus {
        if state.helperVersion != FanControlIdentifiers.helperVersion {
            return .needsUpdate(installedVersion: state.helperVersion)
        }
        guard state.protocolVersion == FanControlIdentifiers.helperProtocolVersion else {
            return .unreachable(reason: "Unsupported helper protocol version \(state.protocolVersion).")
        }
        return .ready(state)
    }
}

private final class XPCReply<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    var timeout: DispatchWorkItem?

    init(_ continuation: CheckedContinuation<T, Error>) { self.continuation = continuation }

    func complete(_ result: Result<T, FanControlError>) {
        let pending = lock.withLock {
            let pending = continuation
            continuation = nil
            timeout?.cancel()
            timeout = nil
            return pending
        }
        pending?.resume(with: result)
    }
}
