import Foundation
import FanControlCore

public extension AppServices {
    /// Simulated hardware for running the interface without the SMC, the helper or any
    /// administrator prompt: two fans that respond to control, drifting temperatures, and a
    /// pretend helper that can be "installed", clamps, has a watchdog and a thermal failsafe.
    static func demo() -> AppServices {
        let machine = DemoMachine()
        return AppServices(
            fans: DemoFanMonitor(machine: machine),
            temperatures: DemoTemperatureMonitor(machine: machine),
            control: DemoFanControlService(machine: machine)
        )
    }
}

/// The whole simulated Mac. Thread-safe; advanced lazily whenever something reads it.
final class DemoMachine: @unchecked Sendable {
    struct Fan {
        let index: Int
        let name: String
        let minRPM: Double
        let maxRPM: Double
        var currentRPM: Double
        var forcedTarget: Int?
        /// Like the real fan controller: once macOS stops a fan, nothing starts it again until the
        /// stop is over, and a start takes a moment before the blades turn.
        var phase: FanPhase = .running
        var phaseEnds = Date.distantPast
    }

    private let lock = NSLock()
    private let start = Date()
    private var lastUpdate = Date()
    private var fans: [Fan] = [
        Fan(index: 0, name: "Left Fan", minRPM: 1200, maxRPM: 5779, currentRPM: 1450),
        Fan(index: 1, name: "Right Fan", minRPM: 1200, maxRPM: 6241, currentRPM: 1520),
    ]
    /// Extra heat injected by "Simulate overheating"; decays over time.
    private var overheat: Double = 0
    private var installed: Bool = ProcessInfo.processInfo.environment["FANCONTROL_DEMO_INSTALLED"] == "1"
    private var lastHeartbeat = Date()
    private var failsafeActive = false
    private var lastRevert: AutomaticRevert?
    private var outcome: DemoInstallOutcome = .succeed
    /// Base temperature of the hottest sensor, before per-sensor offsets.
    private var coreTemperature: Double = 58
    /// Until when macOS keeps the right fan turning in the restart scenario, before it stops it.
    private var rightFanStops: Date?

    init() {
        let env = ProcessInfo.processInfo.environment
        if env["FANCONTROL_DEMO_FANLESS"] == "1" {
            fans = []
            return
        }
        if env["FANCONTROL_DEMO_CUSTOM"] == "1" {
            installed = true
            fans[0].forcedTarget = 3600
            fans[0].currentRPM = 3420
        }
        if env["FANCONTROL_DEMO_CURVE"] == "1" {
            installed = true
        }
        if env["FANCONTROL_DEMO_RESTART"] == "1" {
            // A cool Mac: the left fan is at rest and macOS is about to stop the right one.
            installed = true
            coreTemperature = 40
            fans[0].currentRPM = 0
            fans[0].phase = .stopped
            fans[1].currentRPM = 2600
            rightFanStops = start + 1.2
        }
        if env["FANCONTROL_DEMO_FAILSAFE"] == "1" {
            installed = true
            fans[0].forcedTarget = 2400
            simulateOverheat()
        }
    }

    // Sensors: (id, name, group, offset from core temperature, well known)
    private let sensors: [(String, String, SensorGroup, Double, Bool)] = {
        var list: [(String, String, SensorGroup, Double, Bool)] = []
        for i in 1...8 { list.append(("Tp0\(i)", "Performance Core \(i)", .cpu, -Double(i % 4) * 1.6 + (i == 3 ? 1.2 : 0), true)) }
        for i in 1...2 { list.append(("Te0\(i)", "Efficiency Core \(i)", .cpu, -9 - Double(i), true)) }
        for i in 1...4 { list.append(("Tg0\(i)", "GPU Cluster \(i)", .gpu, -6 - Double(i) * 0.8, true)) }
        list.append(("Tm01", "Memory", .memory, -14, true))
        list.append(("TH0a", "SSD", .storage, -22, true))
        list.append(("TB1T", "Battery 1", .battery, -27, true))
        list.append(("TB2T", "Battery 2", .battery, -28.5, true))
        list.append(("TPMP", "Power Manager", .power, -17, true))
        list.append(("TaLP", "Left Airflow", .airflow, -24, true))
        list.append(("TaRF", "Right Airflow", .airflow, -23, true))
        list.append(("Ts0P", "Palm Rest", .other, -29, true))
        list.append(("Tp1h", "Tp1h", .cpu, -5, false))
        list.append(("Tf0K", "Tf0K", .other, -19, false))
        list.append(("TZ0T", "TZ0T", .other, -31, false))
        return list
    }()

    // MARK: Simulation

    /// Moves the simulation forward to now. Call with the lock held.
    private func advance() {
        let now = Date()
        let dt = min(now.timeIntervalSince(lastUpdate), 5)
        guard dt > 0 else { return }
        lastUpdate = now
        let t = now.timeIntervalSince(start)

        // A gentle, irregular workload.
        let load = 0.5 + 0.28 * sin(t / 23) + 0.14 * sin(t / 7.3) + 0.06 * sin(t / 2.1)
        let airflow = fans.isEmpty ? 0 : fans.map { $0.currentRPM / $0.maxRPM }.reduce(0, +) / Double(fans.count)
        let equilibrium = 44 + load * 30 - airflow * 16 + overheat
        coreTemperature += (equilibrium - coreTemperature) * min(1, dt / 4)
        overheat *= exp(-dt / 14)
        if overheat < 0.5 { overheat = 0 }

        // Thermal failsafe and watchdog, as the real helper does.
        if coreTemperature >= FanSafetyLimits.thermalFailsafeCelsius {
            failsafeActive = true
        } else if coreTemperature < FanSafetyLimits.thermalResumeCelsius {
            failsafeActive = false
        }
        // Too hot: any fan held below its rated maximum sends every fan back to macOS.
        // Fans at full speed are left alone.
        if failsafeActive, fans.contains(where: { fan in
            fan.forcedTarget.map { Double($0) < fan.maxRPM.rounded(.down) } ?? false
        }) {
            for i in fans.indices { fans[i].forcedTarget = nil }
            lastRevert = AutomaticRevert(
                cause: .thermal,
                reason: "Your Mac reached \(Int(FanSafetyLimits.thermalFailsafeCelsius)) °C, so fans were returned to macOS."
            )
        }
        if fans.contains(where: { $0.forcedTarget != nil }),
           now.timeIntervalSince(lastHeartbeat) > FanSafetyLimits.watchdogTimeout {
            for i in fans.indices { fans[i].forcedTarget = nil }
            lastRevert = AutomaticRevert(
                cause: .clientWentQuiet,
                reason: "The app stopped checking in for \(Int(FanSafetyLimits.watchdogTimeout)) seconds, so fans were returned to macOS."
            )
        }

        // Fans spin towards their target with some inertia.
        for i in fans.indices {
            let fan = fans[i]
            let target: Double
            if let forced = fan.forcedTarget {
                target = Double(forced)
            } else if let rightFanStops, fan.index == 1, now < rightFanStops {
                target = 2600
            } else if coreTemperature < 50 {
                target = 0 // Apple silicon rests its fans when cool
            } else {
                let fraction = min(1, max(0, (coreTemperature - 52) / 40))
                target = fan.minRPM + fraction * fraction * (fan.maxRPM - fan.minRPM)
            }
            switch fan.phase {
            case .running where target == 0:
                fans[i].phase = .stopping
                fans[i].phaseEnds = now + FanPhase.stopDuration
            case .stopping where now >= fan.phaseEnds:
                fans[i].phase = .stopped
            case .stopped where target > 0:
                fans[i].phase = .starting
                fans[i].phaseEnds = now + 1.5
            case .starting where now >= fan.phaseEnds:
                fans[i].phase = .running
            default:
                break
            }
            let driven = fans[i].phase == .running ? target : 0
            fans[i].currentRPM += (driven - fan.currentRPM) * min(1, dt / 1.6)
            if fans[i].phase != .running, fans[i].currentRPM < 1 { fans[i].currentRPM = 0 }
        }
    }

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    // MARK: Reads

    func readFans() -> [FanReading] {
        withLock {
            advance()
            return fans.map { fan in
                let jitter = fan.currentRPM > 100 ? Double.random(in: -9...9) : 0
                return FanReading(
                    index: fan.index, name: fan.name, currentRPM: max(0, fan.currentRPM + jitter),
                    minRPM: fan.minRPM, maxRPM: fan.maxRPM,
                    targetRPM: fan.forcedTarget.map(Double.init), isForced: fan.forcedTarget != nil,
                    phase: fan.phase
                )
            }
        }
    }

    func readTemperatures() -> [TemperatureReading] {
        withLock {
            advance()
            return sensors.map { id, name, group, offset, known in
                let scaled = group == .battery || group == .storage || group == .airflow || group == .other
                    ? 30 + (coreTemperature + offset - 30) * 0.45 : coreTemperature + offset
                return TemperatureReading(
                    id: id, name: name, group: group,
                    celsius: scaled + Double.random(in: -0.3...0.3), isWellKnown: known
                )
            }
        }
    }

    // MARK: Pretend helper

    var isInstalled: Bool { withLock { installed } }

    func setInstalled(_ value: Bool) {
        withLock {
            installed = value
            if !value { for i in fans.indices { fans[i].forcedTarget = nil } }
        }
    }

    func helperState() -> HelperState {
        withLock {
            advance()
            lastHeartbeat = Date()
            var targets: [Int: Int] = [:]
            for fan in fans { if let t = fan.forcedTarget { targets[fan.index] = t } }
            let hottest = sensors.map { coreTemperature + $0.3 }.max()
            return HelperState(
                helperVersion: FanControlIdentifiers.helperVersion,
                protocolVersion: FanControlIdentifiers.helperProtocolVersion,
                forcedTargets: targets, thermalFailsafeActive: failsafeActive,
                hottestCelsius: hottest, lastAutomaticRevert: lastRevert
            )
        }
    }

    func setTarget(fanIndex: Int, rpm: Int, lastSeenRevertID: String?) throws -> Int {
        try withLock {
            advance()
            lastHeartbeat = Date()
            guard installed else { throw FanControlError.helperNotInstalled }
            guard let i = fans.firstIndex(where: { $0.index == fanIndex }) else {
                throw FanControlError.rejected("There's no fan number \(fanIndex).")
            }
            guard let range = FanSafetyLimits.wholeRPMRange(min: fans[i].minRPM, max: fans[i].maxRPM) else {
                throw FanControlError.rejected("\(fans[i].name) has an unusable rated speed range.")
            }
            let applied = min(max(rpm, range.lowerBound), range.upperBound)
            if let lastRevert, lastRevert.refuses(seenID: lastSeenRevertID, atRatedMaximum: applied == range.upperBound) {
                throw FanControlError.revertNotSeen(lastRevert)
            }
            guard !failsafeActive || applied >= range.upperBound else {
                throw FanControlError.rejected("Your Mac is too hot to hold a fan below full speed. Lower speeds come back once it cools below \(Int(FanSafetyLimits.thermalResumeCelsius)) °C.")
            }
            fans[i].forcedTarget = applied
            return applied
        }
    }

    func setAuto(fanIndex: Int?) throws {
        try withLock {
            lastHeartbeat = Date()
            guard installed else { throw FanControlError.helperNotInstalled }
            for i in fans.indices where fanIndex == nil || fans[i].index == fanIndex {
                fans[i].forcedTarget = nil
            }
        }
    }

    func simulateOverheat() {
        withLock {
            advance()
            overheat = 48
            coreTemperature = max(coreTemperature, FanSafetyLimits.thermalFailsafeCelsius + 1)
            advance()
        }
    }

    func simulateHelperRestart() {
        withLock {
            for i in fans.indices { fans[i].forcedTarget = nil }
            lastRevert = nil
            failsafeActive = false
        }
    }

    func installOutcome() -> DemoInstallOutcome { withLock { outcome } }
    func setInstallOutcome(_ value: DemoInstallOutcome) { withLock { outcome = value } }
}

struct DemoFanMonitor: FanMonitoring {
    let machine: DemoMachine
    func readFans() throws -> [FanReading] { machine.readFans() }
}

struct DemoTemperatureMonitor: TemperatureMonitoring {
    let machine: DemoMachine
    func readTemperatures() -> [TemperatureReading] { machine.readTemperatures() }
}

/// The pretend helper. Behaves like the real one from the app's point of view.
final class DemoFanControlService: FanControlService, DemoControlling, @unchecked Sendable {
    let machine: DemoMachine

    init(machine: DemoMachine) { self.machine = machine }

    private func pause(_ ms: UInt64) async { try? await Task.sleep(nanoseconds: ms * 1_000_000) }

    func status() async -> HelperStatus {
        await pause(15)
        return machine.isInstalled ? .ready(machine.helperState()) : .notInstalled
    }

    func install() async throws {
        log("install requested")
        await pause(1_100) // stands in for the administrator prompt
        switch machine.installOutcome() {
        case .succeed:
            machine.setInstalled(true)
        case .cancel:
            throw FanControlError.installCancelled
        case .fail:
            throw FanControlError.installFailed("The demo was set to fail this setup.")
        }
    }

    func uninstall() async throws {
        await pause(700)
        machine.setInstalled(false)
    }

    func state() async throws -> HelperState {
        await pause(10)
        guard machine.isInstalled else { throw FanControlError.helperNotInstalled }
        return machine.helperState()
    }

    func setAuto(fanIndex: Int) async throws {
        await pause(30)
        try machine.setAuto(fanIndex: fanIndex)
        log("setAuto fan \(fanIndex)")
    }

    func setTarget(fanIndex: Int, rpm: Int, lastSeenRevertID: String?) async throws -> Int {
        await pause(30)
        let applied = try machine.setTarget(fanIndex: fanIndex, rpm: rpm, lastSeenRevertID: lastSeenRevertID)
        log("setTarget fan \(fanIndex) requested \(rpm) applied \(applied)")
        return applied
    }

    /// FANCONTROL_DEMO_LOG=1 prints every simulated helper call to stderr.
    private let logging = ProcessInfo.processInfo.environment["FANCONTROL_DEMO_LOG"] == "1"
    private func log(_ text: String) {
        guard logging else { return }
        FileHandle.standardError.write(Data("[demo] \(text)\n".utf8))
    }

    func setAllAuto() async throws {
        await pause(30)
        try machine.setAuto(fanIndex: nil)
        log("setAllAuto")
    }

    // DemoControlling
    func simulateOverheat() { machine.simulateOverheat() }
    func simulateHelperRestart() { machine.simulateHelperRestart() }
    var nextInstallOutcome: DemoInstallOutcome {
        get { machine.installOutcome() }
        set { machine.setInstallOutcome(newValue) }
    }
}
