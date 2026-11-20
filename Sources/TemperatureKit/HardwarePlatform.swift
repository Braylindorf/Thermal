import Darwin
import Foundation

/// Identifies the Mac CPU/SoC generation so platform-specific SMC temperature
/// keys (whose meanings differ across M1/M2/M3/M4/M5 and Intel) are resolved
/// accurately instead of guessed.
public enum HardwarePlatform: String, Sendable, Equatable, CaseIterable {
    case intel

    case m1
    case m1Pro
    case m1Max
    case m1Ultra

    case m2
    case m2Pro
    case m2Max
    case m2Ultra

    case m3
    case m3Pro
    case m3Max
    case m3Ultra

    case m4
    case m4Pro
    case m4Max
    case m4Ultra

    case m5
    case m5Pro
    case m5Max
    case m5Ultra

    case unknownAppleSilicon

    /// Broad chip family used when a sensor mapping applies across a whole generation.
    public enum Family: String, Sendable, Equatable, CaseIterable {
        case intel
        case m1
        case m2
        case m3
        case m4
        case m5
        case unknownAppleSilicon
    }

    public var family: Family {
        switch self {
        case .intel:
            return .intel
        case .m1, .m1Pro, .m1Max, .m1Ultra:
            return .m1
        case .m2, .m2Pro, .m2Max, .m2Ultra:
            return .m2
        case .m3, .m3Pro, .m3Max, .m3Ultra:
            return .m3
        case .m4, .m4Pro, .m4Max, .m4Ultra:
            return .m4
        case .m5, .m5Pro, .m5Max, .m5Ultra:
            return .m5
        case .unknownAppleSilicon:
            return .unknownAppleSilicon
        }
    }

    public var isAppleSilicon: Bool {
        self != .intel
    }

    /// The hardware platform of the current Mac, detected once via `sysctlbyname`.
    public static let current: HardwarePlatform = {
        let brand = readSysctlString("machdep.cpu.brand_string") ?? ""
        #if arch(arm64)
        let isARM64 = true
        #else
        let isARM64 = false
        #endif
        return detect(brandString: brand, isARM64: isARM64)
    }()

    /// Pure parser for unit testing and platform detection.
    public static func detect(brandString: String, isARM64: Bool) -> HardwarePlatform {
        let tokens = brandString
            .lowercased()
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)

        if tokens.contains("intel") {
            return .intel
        }

        let hasPro = tokens.contains("pro")
        let hasMax = tokens.contains("max")
        let hasUltra = tokens.contains("ultra")

        if tokens.contains("m1") {
            if hasUltra { return .m1Ultra }
            if hasMax { return .m1Max }
            if hasPro { return .m1Pro }
            return .m1
        }
        if tokens.contains("m2") {
            if hasUltra { return .m2Ultra }
            if hasMax { return .m2Max }
            if hasPro { return .m2Pro }
            return .m2
        }
        if tokens.contains("m3") {
            if hasUltra { return .m3Ultra }
            if hasMax { return .m3Max }
            if hasPro { return .m3Pro }
            return .m3
        }
        if tokens.contains("m4") {
            if hasUltra { return .m4Ultra }
            if hasMax { return .m4Max }
            if hasPro { return .m4Pro }
            return .m4
        }
        if tokens.contains("m5") {
            if hasUltra { return .m5Ultra }
            if hasMax { return .m5Max }
            if hasPro { return .m5Pro }
            return .m5
        }

        return isARM64 ? .unknownAppleSilicon : .intel
    }

    private static func readSysctlString(_ name: String) -> String? {
        var size: Int = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else {
            return nil
        }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else {
            return nil
        }
        return String(cString: buffer)
    }
}
