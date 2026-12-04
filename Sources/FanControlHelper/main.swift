import Foundation
import Darwin
import OSLog
import SystemConfiguration
import FanControlCore
import FanHelperCore
import SMCKit

private let logger = Logger(subsystem: FanControlIdentifiers.helperLabel, category: "daemon")

private final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false

    var isSet: Bool { lock.withLock { stopped } }
    func set() { lock.withLock { stopped = true } }
}

private func signalSources(_ stop: StopFlag, onStop: @escaping () -> Void) -> [DispatchSourceSignal] {
    let queue = DispatchQueue(label: FanControlIdentifiers.helperLabel + ".signals")
    return [SIGTERM, SIGINT].map { number in
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
        source.setEventHandler {
            stop.set()
            onStop()
        }
        source.resume()
        return source
    }
}

private final class Daemon: NSObject, NSXPCListenerDelegate {
    // Runs the thermal safety checks and XPC replies at interactive priority so heavy user
    // workloads cannot starve the 2-second SMC scans behind background scheduling.
    private let queue = DispatchQueue(label: FanControlIdentifiers.helperLabel, qos: .userInitiated)
    private let controller: FanController
    private let stop: StopFlag
    private var session: Session?
    private var shuttingDown = false
    private lazy var timer = DispatchSource.makeTimerSource(queue: queue)
    private var tickInterval: Int?

    init(controller: FanController, stop: StopFlag) {
        self.controller = controller
        self.stop = stop
    }

    func start() {
        queue.sync {
            controller.start()
            timer.setEventHandler { [weak self] in self?.tick() }
            updateTimer()
            timer.resume()
        }
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        queue.sync {
            // NSXPC supplies the peer's effective UID. Admit the active
            // console user only, and one session at a time. An ad-hoc signature
            // cannot authenticate an app publisher. Another process owned by that
            // user could impersonate the app, so the interface always enforces
            // hardware limits, temperature checks and the watchdog at the helper.
            let uid = connection.effectiveUserIdentifier
            guard !stop.isSet, Self.isConsoleUser(uid) else { return false }
            if let existing = session {
                // If the previous connection already invalidated and its async removal is still
                // queued behind us, finish tearing it down now instead of rejecting the reconnect.
                guard existing.ended.isSet else { return false }
                detach(existing)
            }

            let accepted = Session(daemon: self, connection: connection, uid: uid)
            session = accepted
            connection.exportedInterface = NSXPCInterface(with: FanHelperXPCProtocol.self)
            connection.exportedObject = accepted
            connection.invalidationHandler = { [weak accepted] in accepted?.end() }
            connection.interruptionHandler = { [weak accepted] in accepted?.end() }
            connection.resume()
            updateTimer()
            return true
        }
    }

    private static func isConsoleUser(_ uid: uid_t) -> Bool {
        var consoleUID = uid_t.max
        guard uid != 0, SCDynamicStoreCopyConsoleUser(nil, &consoleUID, nil) != nil else { return false }
        return uid == consoleUID
    }

    func perform(_ client: Session, _ action: @escaping (FanController, () -> Bool) -> Void) {
        queue.async {
            guard self.session === client else { return }
            defer { self.updateTimer() }
            guard !self.stop.isSet, !client.ended.isSet, Self.isConsoleUser(client.uid) else {
                client.end()
                return
            }
            action(self.controller) {
                self.stop.isSet || client.ended.isSet || !Self.isConsoleUser(client.uid)
            }
        }
    }

    func remove(_ client: Session) {
        queue.async {
            guard self.session === client else { return }
            self.detach(client)
            self.updateTimer(resetDeadline: !self.shuttingDown)
        }
    }

    private func detach(_ client: Session) {
        dispatchPrecondition(condition: .onQueue(queue))
        if !shuttingDown { controller.disconnected() }
        session = nil
        client.connection?.invalidate()
    }

    private func tick() {
        if !shuttingDown, let session, !Self.isConsoleUser(session.uid) { session.end() }
        controller.tick(stopping: shuttingDown)
        updateTimer()
    }

    private func updateTimer(resetDeadline: Bool = false) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let interval = controller.nextTickDelay(clientConnected: session != nil, stopping: shuttingDown) else {
            exit(EXIT_SUCCESS)
        }
        // Keep the current deadline on routine requests so they cannot delay
        // watchdog or thermal checks.
        guard resetDeadline || interval != tickInterval else { return }
        tickInterval = interval
        let period = DispatchTimeInterval.seconds(interval)
        timer.schedule(deadline: .now() + period, repeating: period,
                       leeway: interval == 2 ? .milliseconds(100) : .seconds(5))
    }

    func shutdown() {
        queue.async {
            guard !self.shuttingDown else { return }
            self.shuttingDown = true
            self.controller.shutdown()
            self.updateTimer()
        }
    }
}

private final class Session: NSObject, FanHelperXPCProtocol {
    private weak var daemon: Daemon?
    weak var connection: NSXPCConnection?
    let ended = StopFlag()
    let uid: uid_t

    init(daemon: Daemon, connection: NSXPCConnection, uid: uid_t) {
        self.daemon = daemon
        self.connection = connection
        self.uid = uid
    }

    func end() {
        ended.set()
        daemon?.remove(self)
    }

    func getState(reply: @escaping (Data?) -> Void) {
        daemon?.perform(self) { controller, _ in
            reply(try? JSONEncoder().encode(controller.state()))
        }
    }

    func setFanAuto(_ fanIndex: Int, reply: @escaping (String?) -> Void) {
        daemon?.perform(self) { controller, _ in
            do {
                try controller.setAuto(fanIndex)
                reply(nil)
            } catch { reply(error.localizedDescription) }
        }
    }

    func setFanTarget(_ fanIndex: Int, rpm: Int, lastSeenRevertID: String?, reply: @escaping (Data?) -> Void) {
        daemon?.perform(self) { controller, cancelled in
            do {
                let applied = try controller.setTarget(fanIndex, rpm: rpm, lastSeenRevertID: lastSeenRevertID, cancelled: cancelled)
                reply(try? JSONEncoder().encode(TargetReply.applied(applied)))
            } catch {
                reply(try? JSONEncoder().encode(TargetReply(error)))
            }
        }
    }

    func setAllFansAuto(reply: @escaping (String?) -> Void) {
        daemon?.perform(self) { controller, _ in
            do {
                try controller.setAllAuto()
                reply(nil)
            } catch { reply(error.localizedDescription) }
        }
    }
}

private func selfTest(controller: FanController, reader: any SMCReading, stop: StopFlag) throws {
    let monitor = SMCFanMonitor(reader: reader)
    defer {
        controller.shutdown()
        // A transient SMC failure can leave cleanup pending. Keep trying
        // before exiting so a failed test does not abandon manual control.
        while !controller.canExit {
            Thread.sleep(forTimeInterval: 0.5)
            controller.tick()
        }
    }

    let fans = try monitor.readFans()
    guard !fans.isEmpty else { throw FanControlError.hardwareUnavailable("No fans reported by the SMC.") }
    for fan in fans {
        guard !stop.isSet else { throw FanControlError.rejected("Self-test interrupted.") }
        print("\(fan.name): rated \(fan.minRPM)–\(fan.maxRPM) RPM; actual \(fan.currentRPM); forced=\(fan.isForced)")
        guard fan.hasValidRange else { throw FanControlError.rejected("Invalid rated range.") }
        let midpoint = Int(((fan.minRPM + fan.maxRPM) / 2).rounded())
        let applied = try controller.setTarget(fan.index, rpm: midpoint, lastSeenRevertID: nil, cancelled: { stop.isSet })
        print("Holding \(applied) RPM")
        for _ in 0..<8 {
            for _ in 0..<10 {
                if stop.isSet { throw FanControlError.rejected("Self-test interrupted.") }
                Thread.sleep(forTimeInterval: 0.1)
            }
            controller.tick()
            guard controller.state().forcedTargets[fan.index] == applied else {
                throw FanControlError.rejected("Manual control ended during the self-test.")
            }
            let measured = try monitor.readFans().first { $0.index == fan.index }
            guard let measured else { throw FanControlError.hardwareUnavailable("Fan disappeared during self-test.") }
            print("  measured \(String(format: "%.0f", measured.currentRPM)) RPM")
        }
        try controller.setAllAuto()
        let automatic = try monitor.readFans().first { $0.index == fan.index }
        guard automatic?.isForced == false else {
            throw FanControlError.rejected("The fan did not return to automatic mode.")
        }
        print("Automatic mode confirmed.")
    }
}

/// What the helper was started for: by launchd, by the installer or by hand.
enum HelperMode {
    case daemon, check, probe, selfTest

    init?(arguments: [String]) {
        switch arguments {
        case []: self = .daemon
        case ["--check"]: self = .check
        case ["--probe"]: self = .probe
        case ["--selftest"]: self = .selfTest
        default: return nil
        }
    }

    /// Starts this mode's work, and returns what to print for the installer.
    func start(check: () throws -> String, probe: () throws -> String,
               asRoot: (_ selfTesting: Bool) throws -> Void) throws -> String? {
        switch self {
        case .check: return try check()
        case .probe: return try probe()
        case .daemon: try asRoot(false)
        case .selfTest: try asRoot(true)
        }
        return nil
    }
}

private func run() throws {
    guard let mode = HelperMode(arguments: Array(CommandLine.arguments.dropFirst())) else {
        throw FanControlError.rejected("Usage: FanControlHelper [--check | --probe | --selftest]")
    }
    let answer = try mode.start(
        check: {
            // The installer runs this on a new helper before it replaces the old one. It only
            // reads, so it needs no root and can run beside a helper that is holding a fan.
            _ = try SMCFanMonitor(reader: SMCConnection(), readsTarget: false).readFans()
            return "\(FanControlIdentifiers.helperVersion) \(FanControlIdentifiers.helperProtocolVersion)"
        },
        probe: { try HelperProbe.run() },
        asRoot: runAsRoot
    )
    if let answer { print(answer) }
}

private func runAsRoot(selfTesting: Bool) throws {
    guard geteuid() == 0 else { throw FanControlError.rejected("FanControlHelper requires root.") }

    let stop = StopFlag()
    // Before the signal sources and the listener: until the SMC opens no fan can be handed back, so
    // SIGTERM may end the process at once, and clients get no answer before recovery has run.
    let reader = selfTesting ? try SMCConnection() : openSMC { try SMCConnection() }
    let controller = FanController(hardware: reader.fanHardware())
    if selfTesting {
        let signals = signalSources(stop, onStop: {})
        try withExtendedLifetime(signals) {
            controller.start()
            try selfTest(controller: controller, reader: reader, stop: stop)
        }
        return
    }

    let daemon = Daemon(controller: controller, stop: stop)
    let signals = signalSources(stop, onStop: { daemon.shutdown() })
    let listener = NSXPCListener(machServiceName: FanControlIdentifiers.helperMachServiceName)
    listener.delegate = daemon
    daemon.start()
    listener.resume()
    withExtendedLifetime((signals, listener, daemon)) { dispatchMain() }
}

do {
    try run()
} catch {
    logger.error("\(error.localizedDescription, privacy: .public)")
    if CommandLine.arguments.count > 1 {
        FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
    }
    exit(EXIT_FAILURE)
}
