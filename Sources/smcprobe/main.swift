import Foundation
import FanControlCore
import SMCKit

func describe(_ value: SMCValue) -> String {
    let raw = value.bytes.map { String(format: "%02x", Int($0)) }.joined(separator: " ")
    let decoded = value.doubleValue.map { String($0) } ?? "—"
    return "\(value.key) type=\(String(reflecting: value.dataType)) size=\(value.bytes.count) raw=[\(raw)] value=\(decoded)"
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
                print("\(fan.index) \(fan.name): actual=\(fan.currentRPM) min=\(fan.minRPM) max=\(fan.maxRPM) target=\(target) forced=\(fan.isForced)")
            }
        } catch {
            print("Fan readings unavailable: \(error.localizedDescription)")
        }
        print("\nTemperature-looking keys:")
        for key in connection.allKeys() where key.hasPrefix("T") {
            print(connection.readValue(key).map(describe) ?? "\(key) unreadable")
        }
    case ["--keys"]:
        let connection = try SMCConnection()
        for key in connection.allKeys() {
            print(connection.readValue(key).map(describe) ?? "\(key) unreadable")
        }
    case let args where args.count == 2 && args[0] == "--key" && args[1].utf8.count == 4:
        let connection = try SMCConnection()
        guard let value = connection.readValue(args[1]) else {
            print("\(args[1]) absent or unreadable")
            return 1
        }
        print(describe(value))
    default:
        print("Usage: smcprobe [--keys | --key XXXX]")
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
