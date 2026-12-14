import Foundation

/// One fan as the hardware reports it right now.
public struct FanReading: Sendable, Equatable, Identifiable, Codable {
    /// Zero-based SMC fan index. Also the identity.
    public let index: Int
    /// Human name, e.g. "Left Fan", "Right Fan", "Fan".
    public let name: String
    /// Measured speed.
    public let currentRPM: Double
    /// Hardware-rated minimum (SMC `F<n>Mn`).
    public let minRPM: Double
    /// Hardware-rated maximum (SMC `F<n>Mx`). Nothing in this product may request more.
    public let maxRPM: Double
    /// Current target if the hardware exposes one.
    public let targetRPM: Double?
    /// True when the fan is under manual (forced) control, false when macOS controls it.
    public let isForced: Bool
    /// What the Mac's fan controller says the motor is doing, if it says.
    public let phase: FanPhase?

    public var id: Int { index }

    public init(
        index: Int, name: String, currentRPM: Double, minRPM: Double, maxRPM: Double,
        targetRPM: Double?, isForced: Bool, phase: FanPhase? = nil
    ) {
        self.index = index
        self.name = name
        self.currentRPM = currentRPM
        self.minRPM = minRPM
        self.maxRPM = maxRPM
        self.targetRPM = targetRPM
        self.isForced = isForced
        self.phase = phase
    }

    /// The lowest and highest whole RPM inside the rated range, or nil when the range is
    /// unusable. The helper clamps to these same bounds, so a speed the app asks for at either
    /// end is the speed the helper reports back.
    public var ratedLowerRPM: Int? { FanSafetyLimits.wholeRPMRange(min: minRPM, max: maxRPM)?.lowerBound }
    public var ratedUpperRPM: Int? { FanSafetyLimits.wholeRPMRange(min: minRPM, max: maxRPM)?.upperBound }

    /// True when the rated range is usable for manual control.
    public var hasValidRange: Bool { FanSafetyLimits.wholeRPMRange(min: minRPM, max: maxRPM) != nil }

    /// The requested speed limited to the rated range, or nil when the range is unusable.
    /// The helper performs its own clamp against values it reads itself; this one is for the UI.
    public func clampedRPM(_ requested: Double) -> Int? {
        guard let range = FanSafetyLimits.wholeRPMRange(min: minRPM, max: maxRPM), requested.isFinite else { return nil }
        // Clamp before converting: a huge finite request would trap in Int(_:).
        return Int(min(max(requested, Double(range.lowerBound)), Double(range.upperBound)).rounded())
    }
}

/// The motor state the SMC reports for a fan (`F<n>St`), as read on Apple silicon. Only shown to
/// the user: nothing decides fan control from it.
public enum FanPhase: String, Sendable, Codable {
    /// Being started from a standstill. It reads 0 RPM for about a second and a half.
    case starting
    /// macOS has stopped the fan. The fan controller won't start it again until this ends, whatever
    /// target it is given.
    case stopping
    /// At rest and free to start.
    case stopped
    case running

    /// How long a stop lasts once macOS begins it, measured on an M1 Pro (11.0 s on each fan).
    public static let stopDuration: TimeInterval = 11

    public init?(smcState: SMCValue) {
        guard ["ui8 ", "flag"].contains(smcState.dataType), smcState.bytes.count == 1 else { return nil }
        switch smcState.bytes[0] {
        case 1: self = .starting
        case 2: self = .stopping
        case 3: self = .stopped
        case 5: self = .running
        default: return nil
        }
    }
}

public enum SensorGroup: String, Sendable, Codable, CaseIterable {
    case cpu, gpu, memory, storage, battery, power, airflow, other

    public var displayName: String {
        switch self {
        case .cpu: return "CPU"
        case .gpu: return "GPU"
        case .memory: return "Memory"
        case .storage: return "Storage"
        case .battery: return "Battery"
        case .power: return "Power"
        case .airflow: return "Airflow"
        case .other: return "Other"
        }
    }
}

/// One temperature sensor reading.
public struct TemperatureReading: Sendable, Equatable, Identifiable, Codable {
    /// Stable identifier (the SMC key).
    public let id: String
    /// Human name, e.g. "Performance Core 1".
    public let name: String
    public let group: SensorGroup
    public let celsius: Double
    /// False for sensors with no known friendly name; the UI hides these by default.
    public let isWellKnown: Bool

    public init(id: String, name: String, group: SensorGroup, celsius: Double, isWellKnown: Bool) {
        self.id = id
        self.name = name
        self.group = group
        self.celsius = celsius
        self.isWellKnown = isWellKnown
    }
}

/// The helper returned every fan to macOS on its own decision.
public struct AutomaticRevert: Sendable, Equatable, Codable {
    public enum Cause: String, Sendable, Codable {
        /// Too hot, or no temperature to go by, for a fan held below its rated maximum.
        case thermal
        /// The app stopped checking in.
        case clientWentQuiet
        /// The hardware didn't confirm a change, or no longer holds what was confirmed.
        case hardware
    }

    /// Unique to each revert, so two with the same wording can be told apart.
    public let id: String
    /// System uptime when the helper reverted. Orders replies even across helper restarts.
    public let uptime: UInt64
    public let cause: Cause
    /// The same in words, for the user.
    public let reason: String
    /// Present when this revert followed a failure to set a speed during the hold itself.
    public let duringTargetWrite: Bool?

    public init(id: String = UUID().uuidString, cause: Cause, reason: String, duringTargetWrite: Bool? = nil) {
        self.id = id
        self.uptime = DispatchTime.now().uptimeNanoseconds
        self.cause = cause
        self.reason = reason
        self.duringTargetWrite = duringTargetWrite
    }

    /// Whether the helper turns down a speed from an app that last acted on the revert `seenID`.
    /// An app that hasn't acted on this one is asking for a world that is gone. Only a fan's rated
    /// maximum is let through after a thermal revert: it is the most cooling there is, and what a
    /// user reaches for when the Mac gets hot.
    ///
    /// The last revert can speak for every one the app has missed. Nothing but that maximum is
    /// held again before the app has acted, so all the missed ones before the last were thermal.
    public func refuses(seenID: String?, atRatedMaximum: Bool) -> Bool {
        id != seenID && !(cause == .thermal && atRatedMaximum)
    }
}

/// What the privileged helper reports about itself. Sent over XPC as JSON.
public struct HelperState: Sendable, Equatable, Codable {
    public var helperVersion: String
    public var protocolVersion: Int
    /// Fans the helper is currently holding in manual mode: fan index -> applied target RPM. A fan
    /// still waiting to be handed back has the RPM the hardware reports.
    public var forcedTargets: [Int: Int]
    /// True while the helper refuses manual control because the machine is too hot.
    public var thermalFailsafeActive: Bool
    /// Hottest temperature the helper last saw, if it has one. During a cooldown this can be the last
    /// reading of a hot sensor that has stopped answering.
    public var hottestCelsius: Double?
    /// The last time this helper took the fans back on its own, if it has. Its own housekeeping
    /// (starting, stopping, the app's connection closing) is no such decision and never shows here.
    public var lastAutomaticRevert: AutomaticRevert?
    /// True while the helper is still trying to confirm automatic control. Older helpers omit it.
    public var automaticRecoveryPending: Bool?

    public init(
        helperVersion: String, protocolVersion: Int, forcedTargets: [Int: Int],
        thermalFailsafeActive: Bool, hottestCelsius: Double?, lastAutomaticRevert: AutomaticRevert? = nil,
        automaticRecoveryPending: Bool? = nil
    ) {
        self.helperVersion = helperVersion
        self.protocolVersion = protocolVersion
        self.forcedTargets = forcedTargets
        self.thermalFailsafeActive = thermalFailsafeActive
        self.hottestCelsius = hottestCelsius
        self.lastAutomaticRevert = lastAutomaticRevert
        self.automaticRecoveryPending = automaticRecoveryPending
    }
}

/// Whether fan control is available to the app.
public enum HelperStatus: Sendable, Equatable {
    /// The helper has never been installed (or was removed).
    case notInstalled
    /// A helper is installed but is a different version than this app ships.
    case needsUpdate(installedVersion: String)
    /// Installed, reachable and current.
    case ready(HelperState)
    /// Installed but not answering.
    case unreachable(reason: String)
}

public enum FanControlError: Error, Equatable, LocalizedError {
    case helperNotInstalled
    case helperUnreachable(String)
    /// The helper refused the request (bad index, unusable range, thermal failsafe, ...).
    case rejected(String)
    /// The helper has taken the fans back since the revert the app last acted on.
    case revertNotSeen(AutomaticRevert)
    /// The helper takes no speed until it has confirmed every fan on Auto, which it keeps trying.
    case recoveryPending
    /// The helper gave the request up unfinished, because it or the app's connection was ending.
    case requestEnded
    case installCancelled
    case installFailed(String)
    case hardwareUnavailable(String)

    public var errorDescription: String? {
        switch self {
        case .helperNotInstalled: return "Fan control isn't enabled yet."
        case .helperUnreachable(let why): return "The fan control helper isn't responding. \(why)"
        case .rejected(let why): return why
        case .revertNotSeen(let revert): return revert.reason
        case .recoveryPending: return "Automatic control has not been confirmed for every fan."
        case .requestEnded: return "The control request ended."
        case .installCancelled: return "Setup was cancelled."
        case .installFailed(let why): return "Setup failed. \(why)"
        case .hardwareUnavailable(let why): return "Fan hardware isn't available. \(why)"
        }
    }
}
