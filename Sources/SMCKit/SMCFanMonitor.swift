import FanControlCore

public struct SMCFanMonitor: FanMonitoring {
    private let reader: any SMCReading
    private let readsTarget: Bool

    public init(reader: any SMCReading, readsTarget: Bool = true) {
        self.reader = reader
        self.readsTarget = readsTarget
    }

    public func readFans() throws -> [FanReading] {
        let count = try fanCount(reader)
        let legacyMask = reader.readValue("FS! ")?.doubleValue.flatMap(Int.init(exactly:))
        return try (0..<count).map { index in
            let prefix = "F\(index)"
            let current = try requiredNumber(reader, prefix + "Ac")
            let minimum = try requiredNumber(reader, prefix + "Mn")
            let maximum = try requiredNumber(reader, prefix + "Mx")
            let mode = modeRegister(reader, index)?.doubleValue
            let name: String
            switch count {
            case 1: name = "Fan"
            case 2: name = index == 0 ? "Left Fan" : "Right Fan"
            default: name = "Fan \(index + 1)"
            }
            return FanReading(index: index, name: name, currentRPM: current, minRPM: minimum, maxRPM: maximum,
                              targetRPM: readsTarget ? reader.readValue(prefix + "Tg")?.doubleValue : nil,
                              isForced: mode.map { $0 == 1 || $0 == 2 }
                                  ?? legacyMask.map { ($0 & (1 << index)) != 0 } ?? false)
        }
    }
}

func fanCount(_ reader: any SMCReading) throws -> Int {
    let number = try requiredNumber(reader, "FNum")
    guard let count = Int(exactly: number), (0...10).contains(count) else {
        throw FanControlError.hardwareUnavailable("Invalid fan count in FNum.")
    }
    return count
}

func requiredNumber(_ reader: any SMCReading, _ key: String) throws -> Double {
    guard let number = reader.readValue(key)?.doubleValue else {
        throw FanControlError.hardwareUnavailable("Missing or unreadable SMC key \(key).")
    }
    return number
}

func modeRegister(_ reader: any SMCReading, _ index: Int) -> SMCValue? {
    reader.readValue("F\(index)Md") ?? reader.readValue("F\(index)md")
}
