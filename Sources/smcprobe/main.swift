import Darwin
import Foundation
import FanControlCore
import SMCKit
import TemperatureKit

func describe(_ value: SMCValue) -> String {
    let raw = value.bytes.map { String(format: "%02x", Int($0)) }.joined(separator: " ")
    let decoded = value.doubleValue.map { String($0) } ?? "—"
    return "\(value.key) type=\(String(reflecting: value.dataType)) size=\(value.bytes.count) raw=[\(raw)] value=\(decoded)"
}

func sysctlString(_ name: String) -> String {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "unknown" }
    var buffer = [CChar](repeating: 0, count: size)
    guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return "unknown" }
    return String(cString: buffer)
}

func printHardwareReport(_ connection: SMCConnection) {
    let model = sysctlString("hw.model")
    let cpu = sysctlString("machdep.cpu.brand_string")
    let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
    let platform = HardwarePlatform.current

    print("# Thermal Hardware Report")
    print("")
    print("- **Model:** \(model)")
    print("- **CPU:** \(cpu)")
    print("- **Detected platform:** \(platform.rawValue) (family: \(platform.family.rawValue))")
    print("- **macOS:** \(osVersion)")
    print("- **App version:** \(FanControlIdentifiers.appVersion) (helper \(FanControlIdentifiers.helperVersion))")
    print("")

    print("## Fans")
    /// A register that can't be read is not one the Mac lacks: which it is decides how fans are unlocked.
    func register(_ key: String, indent: String = "", showsAbsent: Bool = true) {
        do {
            if let value = try connection.readRegister(key) {
                print("\(indent)- \(describe(value))")
            } else if showsAbsent {
                print("\(indent)- \(key) absent")
            }
        } catch {
            print("\(indent)- \(key) unreadable: \(error.localizedDescription)")
        }
    }

    register("FNum")
    register("Ftst")
    register("FS! ", showsAbsent: false)

    do {
        let fans = try SMCFanMonitor(reader: connection).readFans()
        if fans.isEmpty {
            print("- Detected: 0 fans (passively cooled)")
        } else {
            for fan in fans {
                let target = fan.targetRPM.map { String(format: "%.1f", $0) } ?? "—"
                print("- Fan \(fan.index) (\(fan.name)): actual=\(String(format: "%.1f", fan.currentRPM)) min=\(String(format: "%.1f", fan.minRPM)) max=\(String(format: "%.1f", fan.maxRPM)) target=\(target) forced=\(fan.isForced) phase=\(fan.phase?.rawValue ?? "—")")
                for key in ["F\(fan.index)ID", "F\(fan.index)Md", "F\(fan.index)md", "F\(fan.index)Tg", "F\(fan.index)St", "f\(fan.index)md"] {
                    register(key, indent: "  ", showsAbsent: false)
                }
            }
        }
    } catch {
        print("- Fan read error: \(error.localizedDescription)")
    }

    let monitor = SMCTemperatureMonitor(reader: connection, platform: platform)
    let readings = monitor.readTemperatures()
    let known = readings.filter(\.isWellKnown)
    let unnamed = readings.filter { !$0.isWellKnown }

    print("")
    print("## Well-Known Temperature Sensors (\(known.count))")
    for reading in known {
        print("- `\(reading.id)` [\(reading.group.displayName)] \(reading.name): \(String(format: "%.1f", reading.celsius)) °C")
    }

    print("")
    print("## Unnamed Plausible Temperature Sensors (\(unnamed.count))")
    for reading in unnamed {
        print("- `\(reading.id)`: \(String(format: "%.1f", reading.celsius)) °C")
    }

    let allKeys = connection.allKeys()
    var filtered: [String] = []
    for key in allKeys where key.utf8.count == 4 && key.hasPrefix("T") {
        guard let value = connection.readValue(key),
              value.dataType == "flt " || value.dataType == "sp78",
              let num = value.doubleValue,
              !FanSafetyLimits.isPlausibleCelsius(num) else { continue }
        filtered.append("`\(key)` (\(value.dataType.trimmingCharacters(in: .whitespaces))): \(String(format: "%.2f", num))")
    }
    if !filtered.isEmpty {
        print("")
        print("## Filtered Out-of-Range T* Sensors (\(filtered.count))")
        for item in filtered.sorted() {
            print("- \(item)")
        }
    }
}

func run(_ arguments: [String]) throws -> Int32 {
    switch arguments {
    case []:
        let connection = try SMCConnection()
        do {
            let fans = try SMCFanMonitor(reader: connection).readFans()
            print("Fans: \(fans.count)")
            for fan in fans {
                let target = fan.targetRPM.map { String($0) } ?? "—"
                print("\(fan.index) \(fan.name): actual=\(fan.currentRPM) min=\(fan.minRPM) max=\(fan.maxRPM) target=\(target) forced=\(fan.isForced) phase=\(fan.phase?.rawValue ?? "—")")
            }
        } catch {
            print("Fan readings unavailable: \(error.localizedDescription)")
        }
        print("\nTemperature-looking keys:")
        for key in connection.allKeys() where key.hasPrefix("T") {
            print(connection.readValue(key).map(describe) ?? "\(key) unreadable")
        }
    case ["--report"]:
        let connection = try SMCConnection()
        printHardwareReport(connection)
    case ["--keys"]:
        let connection = try SMCConnection()
        for key in connection.allKeys() {
            print(connection.readValue(key).map(describe) ?? "\(key) unreadable")
        }
    case let args where args.count == 2 && args[0] == "--key" && args[1].utf8.count == 4
        && args[1].utf8.allSatisfy { (0x20...0x7E).contains($0) }:
        let connection = try SMCConnection()
        guard let value = try connection.readRegister(args[1]) else {
            print("\(args[1]) absent")
            return 1
        }
        print(describe(value))
    default:
        print("Usage: smcprobe [--report | --keys | --key XXXX]")
        return 2
    }
    return 0
}

do {
    exit(try run(Array(CommandLine.arguments.dropFirst())))
} catch {
    FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
    exit(1)
}
