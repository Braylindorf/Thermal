import Foundation
import FanControlCore

public struct SMCFanMonitor: FanMonitoring {
    private let reader: any SMCReading
    private let readsTarget: Bool
    private let cache = MetadataCache()

    public init(reader: any SMCReading, readsTarget: Bool = true) {
        self.reader = reader
        self.readsTarget = readsTarget
    }

    public func readFans() throws -> [FanReading] {
        let count = try fanCount(read: reader.readRegister)
        // Only read the legacy Intel FS! bitmask if a fan lacks a per-fan mode register.
        var legacyMaskLoaded = false
        var legacyMask: Int?
        return try (0..<count).map { index in
            let prefix = "F\(index)"
            let current = try requiredNumber(prefix + "Ac", read: reader.readValue)
            // Without its whole range this fan can't be set, but it and the others can still be shown.
            let minimum = reader.readValue(prefix + "Mn")?.doubleValue
            let maximum = reader.readValue(prefix + "Mx")?.doubleValue
            let range = minimum.flatMap { minimum in maximum.map { (min: minimum, max: $0) } } ?? (min: 0, max: 0)
            let mode = modeRegister(reader, index)?.doubleValue
            let isForced: Bool
            if let mode {
                isForced = mode == 1 || mode == 2
            } else {
                if !legacyMaskLoaded {
                    legacyMaskLoaded = true
                    legacyMask = reader.readValue("FS! ")?.doubleValue.flatMap(Int.init(exactly:))
                }
                isForced = legacyMask.map { ($0 & (1 << index)) != 0 } ?? false
            }
            let name = cache.fanName(for: index) { Self.hardwareFanName(reader, index: index) }
                ?? Self.defaultFanName(index: index, count: count)
            return FanReading(index: index, name: name, currentRPM: current, minRPM: range.min, maxRPM: range.max,
                              targetRPM: readsTarget ? reader.readValue(prefix + "Tg")?.doubleValue : nil,
                              isForced: isForced, phase: reader.readValue(prefix + "St").flatMap(FanPhase.init(smcState:)))
        }
    }

    private final class MetadataCache: @unchecked Sendable {
        private let lock = NSLock()
        private var fanNames: [Int: String] = [:]

        func fanName(for index: Int, resolve: () -> String?) -> String? {
            if let cached = lock.withLock({ fanNames[index] }) { return cached }
            guard let resolved = resolve() else { return nil }
            lock.withLock { fanNames[index] = resolved }
            return resolved
        }
    }

    private static func defaultFanName(index: Int, count: Int) -> String {
        switch count {
        case 1: return "Fan"
        case 2: return index == 0 ? "Left Fan" : "Right Fan"
        default: return "Fan \(index + 1)"
        }
    }

    /// Extracts a human-readable fan label from `F<n>ID` (`{fds` / `fds ` / `ch8*`) when present.
    static func hardwareFanName(_ reader: any SMCReading, index: Int) -> String? {
        guard let value = reader.readValue("F\(index)ID") else { return nil }
        return parseFanID(value)
    }

    static func parseFanID(_ value: SMCValue) -> String? {
        let slice: ArraySlice<UInt8>
        switch value.dataType {
        case "fds ", "{fds":
            // Apple SMC FanTypeDescStruct: 4 metadata bytes followed by 12 ASCII label bytes.
            guard value.bytes.count > 4 else { return nil }
            slice = value.bytes.dropFirst(4)
        case "ch8*":
            slice = value.bytes[...]
        default:
            return nil
        }
        let rawBytes = slice.prefix { $0 != 0 }
        guard !rawBytes.isEmpty, rawBytes.allSatisfy({ (0x20...0x7E).contains($0) }) else { return nil }
        let trimmed = String(decoding: rawBytes, as: UTF8.self)
            .split(whereSeparator: \.isWhitespace)
            .map { word -> String in
                // Preserve acronyms/mixed-case like "PCIe" or "CPU", capitalize plain lowercase words like "side".
                let text = String(word)
                return text == text.lowercased() ? text.capitalized : text
            }
            .joined(separator: " ")
        return trimmed.isEmpty ? nil : trimmed
    }
}

let maximumFanCount = 10 // The fan index occupies one digit in each four-byte SMC key.

func fanCount(read: (String) throws -> SMCValue?) throws -> Int {
    guard let raw = try read("FNum") else {
        // Fanless Apple Silicon Macs (e.g. MacBook Air) can omit FNum entirely while still
        // exposing a live SMC with #KEY and temperature sensors.
        if let keyCount = try read("#KEY")?.doubleValue, keyCount > 0 {
            return 0
        }
        throw FanControlError.hardwareUnavailable("Missing or unreadable SMC key FNum.")
    }
    guard let number = raw.doubleValue, let count = Int(exactly: number), (0...maximumFanCount).contains(count) else {
        throw FanControlError.hardwareUnavailable("Invalid fan count in FNum.")
    }
    return count
}

func requiredNumber(_ key: String, read: (String) throws -> SMCValue?) throws -> Double {
    guard let number = try read(key)?.doubleValue else {
        throw FanControlError.hardwareUnavailable("Missing or unreadable SMC key \(key).")
    }
    return number
}

func modeRegister(_ reader: any SMCReading, _ index: Int) -> SMCValue? {
    reader.readValue("F\(index)Md") ?? reader.readValue("F\(index)md") ?? reader.readValue("f\(index)md")
}
