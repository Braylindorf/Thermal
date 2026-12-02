import Foundation
import FanControlCore

// Callers serialize transactions on this hardware interface. SMCConnection
// separately serializes individual IOKit read and write requests.
package final class SMCFanHardware {
    private let enumerateKeys: ([Int]?) -> (keys: [String], missing: [Int])?
    private let keyDataType: (String) throws -> String?
    private let readRegister: (String) throws -> SMCValue?
    private let writeRegister: (SMCValue, [UInt8]) throws -> Void
    private let pause: (TimeInterval) -> Void
    private var temperatureKeys: [String] = []
    private var unclassifiedTemperatureKeys: [String] = []
    private var discoveredTemperatureKeys: Set<String> = []
    private var missingKeyIndices: [Int]?
    private var nextEnumerationScan = 1
    private var quickEnumerationRetries = 3
    private var unusableTemperatureStreak: [String: Int] = [:]
    private var dormantTemperatureKeys: Set<String> = []
    private var thermalScanCount = 0
    /// Fans whose manual mode was requested and not yet answered with a confirmed Auto write.
    private var manualRequested: Set<Int> = []

    /// Number of consecutive counted misses before a sensor key is moved off the 2-second
    /// hot scan list into the periodic recheck bucket.
    private static let dormantThreshold = 3
    /// How often (in scans) dormant keys are re-sampled in case a probe wakes up later.
    private static let dormantRecheckInterval = 15
    private static let enumerationRetryInterval = 15

    init(enumerateKeys: @escaping ([Int]?) -> (keys: [String], missing: [Int])?,
         keyDataType: @escaping (String) throws -> String?,
         readRegister: @escaping (String) throws -> SMCValue?,
         writeRegister: @escaping (SMCValue, [UInt8]) throws -> Void,
         pause: @escaping (TimeInterval) -> Void = Thread.sleep(forTimeInterval:)) {
        self.enumerateKeys = enumerateKeys
        self.keyDataType = keyDataType
        self.readRegister = readRegister
        self.writeRegister = writeRegister
        self.pause = pause
    }

    package func count() throws -> Int {
        try fanCount(read: readRegister)
    }

    package func ratedRange(_ index: Int) throws -> (min: Double, max: Double) {
        try (requiredNumber("F\(index)Mn", read: readRegister), requiredNumber("F\(index)Mx", read: readRegister))
    }

    package func manualTarget(_ index: Int) throws -> Int? {
        let mode = try mode(index)
        if Self.automatic(mode) { return nil }
        let target = try requiredNumber("F\(index)Tg", read: readRegister)
        guard target >= 0, target <= FanSafetyLimits.implausibleMaxRPM,
              let rpm = Int(exactly: target.rounded()) else {
            throw FanControlError.hardwareUnavailable("Fan \(index + 1) has an unreadable manual target.")
        }
        return rpm
    }

    package func hold(_ index: Int, rpm: Int, checkSafety: (_ ratedMaximum: Int) throws -> Void) throws {
        try validateIndex(index)
        let ratedMaximum = try validatedMaximum(index, rpm: rpm)

        let mode = try mode(index)
        let targetKey = "F\(index)Tg"
        guard let target = try readRegister(targetKey),
              let bytes = Self.encode(rpm, for: target) else {
            throw FanControlError.hardwareUnavailable("Missing or unsupported SMC target register \(targetKey).")
        }
        try checkSafety(ratedMaximum)
        manualRequested.insert(index)
        if mode.bytes[0] != 1 {
            try enterManual(mode, index: index) { try checkSafety(ratedMaximum) }
        }

        // Check again after an unlock delay. Encode once, and never send a
        // target outside the latest bounds even if firmware changed them.
        let latestMaximum = try validatedMaximum(index, rpm: rpm)
        try checkSafety(latestMaximum)
        do {
            try writeRegister(target, bytes)
        } catch SMCIOError.firmware(0x87) {
            // Some firmware reports a size mismatch despite applying the
            // target. Only the readback below can establish success.
        }
        for attempt in 0...10 {
            try checkSafety(latestMaximum)
            if let actual = try manualTarget(index), abs(actual - rpm) <= 1 {
                try checkSafety(validatedMaximum(index, rpm: rpm))
                return
            }
            if attempt < 10 { pause(0.05) }
        }
        throw FanControlError.rejected("The SMC did not confirm fan \(index + 1)'s manual target.")
    }

    private func validatedMaximum(_ index: Int, rpm: Int) throws -> Int {
        let range = try (try? ratedRange(index)) ?? ratedRange(index)
        guard let rated = FanSafetyLimits.wholeRPMRange(min: range.min, max: range.max), rated.contains(rpm) else {
            throw FanControlError.rejected("Fan \(index + 1)'s rated range changed or is unusable.")
        }
        return rated.upperBound
    }

    package func setAuto(_ index: Int) throws -> Bool {
        // Recovery can use a reported or previously tracked fan even if FNum fails.
        guard (0..<maximumFanCount).contains(index) else {
            throw FanControlError.rejected("Invalid fan index \(index).")
        }
        guard let original = try modeRegister(index) else {
            // Legacy hardware exposes only FS!, which this helper does not write. Without a
            // readable FS! a missing mode register can be a glitch that hides a manual fan.
            guard !manualRequested.contains(index), try readRegister("FS! ")?.doubleValue != nil else {
                throw Self.unavailableMode(index)
            }
            return false
        }
        let readsAutomatic = Self.automatic(original)
        // On M1/M2 an accepted manual request can take a moment to read back, so a fan that was
        // asked for manual mode gets an explicit Auto even when it already reads as Auto.
        if readsAutomatic && !manualRequested.contains(index) { return false }
        do {
            try writeRegister(original, [0])
        } catch SMCIOError.firmware(let code) where readsAutomatic && (code == 0x82 || code == 0x85) {
            // M3/M4/M5 firmware blocks mode writes while macOS holds the fan, which is the goal.
        }
        for attempt in 0...5 {
            if try Self.automatic(mode(index)) {
                manualRequested.remove(index)
                return true
            }
            if attempt < 5 { pause(0.05) }
        }
        throw FanControlError.rejected("The SMC did not confirm automatic mode for fan \(index + 1).")
    }

    package func clearUnlock() throws -> Bool {
        guard let original = try unlockRegister(), original.bytes[0] != 0 else { return false }
        try writeRegister(original, [0])
        guard try unlockRegister()?.bytes == [0] else {
            throw FanControlError.rejected("The SMC did not confirm that fan test mode was cleared.")
        }
        return true
    }

    /// Reads every sensor except the dormant ones, plus any the caller still needs an answer from.
    /// Only scans a routine check apart may count misses: several in a moment are all one miss.
    package func temperatureScan(including needed: Set<String> = [], countingMisses: Bool = true)
        -> (hottest: (key: String, celsius: Double)?, readings: [String: Double]) {
        thermalScanCount += 1
        discoverTemperatureKeys()
        let skipped = dormantTemperatureKeys.subtracting(needed)
        var hottest: (key: String, celsius: Double)?
        var readings: [String: Double] = [:]
        var unusable: [String] = []

        func sample(_ key: String) {
            if let temperature = (try? readRegister(key))?.doubleValue,
               FanSafetyLimits.isPlausibleCelsius(temperature) {
                unusableTemperatureStreak[key] = 0
                dormantTemperatureKeys.remove(key)
                readings[key] = temperature
                if temperature > (hottest?.celsius ?? -Double.infinity) {
                    hottest = (key, temperature)
                }
            } else {
                unusable.append(key)
            }
        }

        for key in temperatureKeys where !skipped.contains(key) { sample(key) }
        if !skipped.isEmpty && (hottest == nil || thermalScanCount % Self.dormantRecheckInterval == 0) {
            for key in temperatureKeys where skipped.contains(key) { sample(key) }
        }
        for key in unusable where !dormantTemperatureKeys.contains(key) && (countingMisses || hottest == nil) {
            // When nothing answers, the SMC is out, which says nothing about any one sensor. Give
            // each extra scans to come back, so one that heated up is read as soon as it answers.
            let streak = hottest == nil ? -Self.dormantRecheckInterval : (unusableTemperatureStreak[key] ?? 0) + 1
            unusableTemperatureStreak[key] = streak
            if streak >= Self.dormantThreshold { dormantTemperatureKeys.insert(key) }
        }
        return (hottest, readings)
    }

    private func discoverTemperatureKeys() {
        // With no sensors at all the failsafe refuses manual control, so keep looking every scan.
        if missingKeyIndices?.isEmpty != true,
           temperatureKeys.isEmpty || thermalScanCount >= nextEnumerationScan {
            if let result = enumerateKeys(missingKeyIndices) {
                // Retry transient misses on the next passes, then spread out retries for
                // unreadable indices while continuing to scan the keys already discovered.
                quickEnumerationRetries -= 1
                nextEnumerationScan = thermalScanCount
                    + (quickEnumerationRetries > 0 ? 1 : Self.enumerationRetryInterval)
                missingKeyIndices = result.missing
                for key in result.keys where key.utf8.count == 4 && key.hasPrefix("T") {
                    if discoveredTemperatureKeys.insert(key).inserted {
                        unclassifiedTemperatureKeys.append(key)
                    }
                }
            }
        }
        var retry: [String] = []
        for key in unclassifiedTemperatureKeys {
            do {
                // The SMC listed this key, so "not found" is as transient as an error.
                guard let type = try keyDataType(key) else {
                    retry.append(key)
                    continue
                }
                if type == "flt " || type == "sp78" { temperatureKeys.append(key) }
            } catch {
                // Retry transient metadata failures at the next thermal check.
                retry.append(key)
            }
        }
        unclassifiedTemperatureKeys = retry
    }

    private func validateIndex(_ index: Int) throws {
        guard try (0..<count()).contains(index) else {
            throw FanControlError.rejected("Invalid fan index \(index).")
        }
    }

    private func mode(_ index: Int) throws -> SMCValue {
        guard let register = try modeRegister(index) else { throw Self.unavailableMode(index) }
        return register
    }

    private func modeRegister(_ index: Int) throws -> SMCValue? {
        let primary = "F\(index)Md"
        guard let register = try readRegister(primary) ?? readRegister("F\(index)md") ?? readRegister("f\(index)md")
        else { return nil }
        guard Self.isByte(register), [0, 1, 2, 3].contains(register.bytes[0]) else {
            throw Self.unavailableMode(index)
        }
        return register
    }

    private static func unavailableMode(_ index: Int) -> FanControlError {
        .hardwareUnavailable("Missing or unsupported SMC mode register F\(index)Md.")
    }

    private func unlockRegister() throws -> SMCValue? {
        guard let register = try readRegister("Ftst") else { return nil }
        guard Self.isByte(register), register.bytes[0] <= 1 else {
            throw FanControlError.hardwareUnavailable("Unsupported SMC fan test register Ftst.")
        }
        return register
    }

    private func enterManual(_ mode: SMCValue, index: Int, checkSafety: () throws -> Void) throws {
        var blockedByFirmware = false
        do {
            try writeRegister(mode, [1])
            // Without an Ftst register there is no secondary unlock path: return immediately
            // and let hold()'s readback loop confirm both manual mode and target RPM after
            // F<n>Tg is written (on M1/M2 firmware F<n>Md can lag until F<n>Tg or the next tick).
            guard try unlockRegister() != nil else { return }
            // On M3/M4/M5 hardware that exposes Ftst, confirm F<n>Md stuck; if thermalmonitord
            // silently kept Mode 3, fall through to the Ftst unlock sequence.
            for attempt in 0...2 {
                if try self.mode(index).bytes[0] == 1 { return }
                if attempt < 2 {
                    pause(0.05)
                    try checkSafety()
                }
            }
        } catch SMCIOError.firmware(let code) where code == 0x82 || code == 0x85 {
            blockedByFirmware = true
        }

        guard let unlock = try unlockRegister() else {
            let reason = blockedByFirmware
                ? "The SMC blocked manual mode and exposes no Ftst unlock register."
                : "The SMC did not enter manual mode and exposes no Ftst unlock register."
            throw FanControlError.rejected(reason)
        }
        if unlock.bytes[0] == 0 { try writeRegister(unlock, [1]) }

        // Documented on M3/M4/M5 firmware: thermalmonitord can take several seconds to yield
        // after Ftst=1. Cap the wait and check cancellation and thermal safety on every step.
        for _ in 0..<65 {
            pause(0.10)
            try checkSafety()
            do {
                try writeRegister(mode, [1])
                if try self.mode(index).bytes[0] == 1 { return }
            } catch SMCIOError.firmware(let code) where code == 0x82 || code == 0x85 {
                continue
            }
        }
        throw FanControlError.rejected("The SMC did not yield manual fan control in time.")
    }

    private static func automatic(_ mode: SMCValue) -> Bool {
        mode.bytes[0] == 0 || mode.bytes[0] == 3
    }

    private static func isByte(_ value: SMCValue) -> Bool {
        ["ui8 ", "flag"].contains(value.dataType) && value.bytes.count == 1
    }

    static func encode(_ rpm: Int, for register: SMCValue) -> [UInt8]? {
        guard rpm >= 0 else { return nil }
        switch (register.dataType, register.bytes.count) {
        case ("flt ", 4):
            guard let float = Float(exactly: rpm) else { return nil }
            let bits = float.bitPattern
            return (0..<4).map { UInt8(truncatingIfNeeded: bits >> (8 * $0)) }
        case ("fpe2", 2):
            guard rpm <= Int(UInt16.max) / 4 else { return nil }
            let fixed = UInt16(rpm * 4)
            return [UInt8(fixed >> 8), UInt8(truncatingIfNeeded: fixed)]
        default:
            return nil
        }
    }
}
