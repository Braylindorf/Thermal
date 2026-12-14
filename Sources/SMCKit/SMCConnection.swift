import Foundation
import IOKit
import FanControlCore

public final class SMCConnection: SMCReading, @unchecked Sendable {
    typealias Exchange = (UnsafeRawBufferPointer, UnsafeMutableRawBufferPointer, inout Int) -> kern_return_t

    private enum KeyInfo {
        case available(size: UInt32, dataType: String)
        case missing(retryAt: TimeInterval)
    }

    private enum MissingKeyPolicy {
        case cached, recheck, confirm, confirmAndCache
    }

    /// Read-only discovery rechecks these keys if a previous poll hasn't found them.
    private static let recheckedKeys = Set(["FNum", "Ftst", "#KEY"] + (0..<maximumFanCount).flatMap { index in
        ["F\(index)Ac", "F\(index)Mn", "F\(index)Mx"]
    })
    private static let optionalFanKeys = Set(["FS! "] + (0..<maximumFanCount).flatMap { index in
        ["F\(index)Md", "F\(index)md", "f\(index)md", "F\(index)Tg", "F\(index)ID", "F\(index)St"]
    })
    private static let optionalKeyRetryDelay: TimeInterval = 60

    private let connection: io_connect_t
    private let exchange: Exchange
    private let now: () -> TimeInterval
    private let lock = NSLock()
    private var keyInfoCache: [UInt32: KeyInfo] = [:]

    public init() throws {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != IO_OBJECT_NULL else {
            throw FanControlError.hardwareUnavailable("The AppleSMC service was not found.")
        }
        defer { IOObjectRelease(service) }

        var opened: io_connect_t = IO_OBJECT_NULL
        let result = IOServiceOpen(service, mach_task_self_, 0, &opened)
        guard result == KERN_SUCCESS, opened != IO_OBJECT_NULL else {
            throw FanControlError.hardwareUnavailable("AppleSMC could not be opened (\(String(UInt32(bitPattern: result), radix: 16))).")
        }
        connection = opened
        now = { ProcessInfo.processInfo.systemUptime }
        let handle = opened
        exchange = { input, output, outputSize in
            IOConnectCallStructMethod(handle, 2, input.baseAddress, input.count, output.baseAddress, &outputSize)
        }
    }

    init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         exchange: @escaping Exchange) {
        connection = IO_OBJECT_NULL
        self.exchange = exchange
        self.now = now
    }

    deinit {
        if connection != IO_OBJECT_NULL { IOServiceClose(connection) }
    }

    public func readValue(_ key: String) -> SMCValue? {
        // Temperature keys are only read because the SMC listed them, so a miss is worth asking again.
        let policy: MissingKeyPolicy
        if Self.recheckedKeys.contains(key) || key.hasPrefix("T") {
            policy = .recheck
        } else if Self.optionalFanKeys.contains(key) {
            policy = .confirmAndCache
        } else {
            policy = .cached
        }
        return try? readRegister(key, policy: policy)
    }

    public func readRegister(_ key: String) throws -> SMCValue? {
        try readRegister(key, policy: .confirm)
    }

    private func readRegister(_ key: String, policy: MissingKeyPolicy) throws -> SMCValue? {
        try lock.withLock {
            guard let code = Self.fourCC(key),
                  case let .available(size, dataType) = try keyInfo(code, key, policy: policy) else { return nil }
            // Once metadata confirms a key exists, a failed value read leaves its state unknown.
            let value = try lookup(.read, key: code, size: size, policy: policy)
            return SMCValue(key: key, dataType: dataType,
                            bytes: Array(value[Offset.bytes..<(Offset.bytes + Int(size))]))
        }
    }

    /// For keys the SMC itself listed, so a remembered miss is always asked about again.
    private func keyDataType(_ key: String) throws -> String? {
        try lock.withLock {
            guard let code = Self.fourCC(key),
                  case let .available(_, dataType) = try keyInfo(code, key, policy: .confirm) else { return nil }
            return dataType
        }
    }

    /// Cache available metadata for the connection and confirmed optional fan misses briefly.
    /// Call with the lock held.
    private func keyInfo(_ code: UInt32, _ key: String, policy: MissingKeyPolicy) throws -> KeyInfo {
        switch keyInfoCache[code] {
        case .available(let size, let dataType)?: return .available(size: size, dataType: dataType)
        case let .missing(retryAt)? where policy == .cached || (policy == .confirmAndCache && now() < retryAt):
            return .missing(retryAt: retryAt)
        default: break
        }
        let info: [UInt8]
        do {
            info = try lookup(.keyInfo, key: code, policy: policy == .confirmAndCache ? .confirm : policy)
        } catch SMCIOError.firmware(0x84), SMCIOError.transport(kIOReturnNotFound) {
            let missing: KeyInfo = .missing(retryAt: policy == .confirmAndCache ? now() + Self.optionalKeyRetryDelay : .infinity)
            if policy == .cached || policy == .confirmAndCache { keyInfoCache[code] = missing }
            return missing
        }
        let size = info.word(at: Offset.dataSize)
        guard (1...32).contains(size) else { throw SMCIOError.invalidSize(key) }
        let entry = KeyInfo.available(size: size, dataType: Self.string(info.word(at: Offset.dataType)))
        keyInfoCache[code] = entry
        return entry
    }

    package func fanHardware(pause: @escaping (TimeInterval) -> Void = Thread.sleep(forTimeInterval:)) -> SMCFanHardware {
        SMCFanHardware(enumerateKeys: { self.enumerateKeys($0, policy: .confirm) },
                       keyDataType: keyDataType, readRegister: readRegister,
                       writeRegister: writeFanRegister, pause: pause)
    }

    public func allKeys() -> [String] {
        scanKeys() ?? []
    }

    public func scanKeys() -> [String]? {
        enumerateKeys(nil, policy: .recheck)?.keys
    }

    private func enumerateKeys(_ retryIndices: [Int]?, policy: MissingKeyPolicy) -> (keys: [String], missing: [Int])? {
        if let retryIndices { return keys(at: retryIndices, policy: policy) }
        guard let count = (try? readRegister("#KEY", policy: policy))?.doubleValue,
              (1...65_536).contains(count) else { return nil }
        return keys(at: 0..<Int(count), policy: policy)
    }

    private func keys(at indices: some Sequence<Int>, policy: MissingKeyPolicy) -> (keys: [String], missing: [Int]) {
        lock.withLock {
            var keys: [String] = []
            var missing: [Int] = []
            for index in indices {
                if let result = try? lookup(.index, data: UInt32(index), policy: policy) {
                    keys.append(Self.string(result.word(at: Offset.key)))
                } else {
                    missing.append(index)
                }
            }
            return (keys, missing)
        }
    }

    // This raw write is file-private. The register names and supported encodings
    // are selected by SMCKit's fan operations, never by an XPC client.
    fileprivate func writeFanRegister(_ register: SMCValue, bytes: [UInt8]) throws {
        try lock.withLock {
            guard let code = Self.fourCC(register.key), bytes.count == register.bytes.count,
                  (1...32).contains(bytes.count) else {
                throw FanControlError.hardwareUnavailable("Invalid fan register data.")
            }
            _ = try request(.write, key: code, size: UInt32(bytes.count), bytes: bytes)
        }
    }

    // AppleSMC's 80-byte user-client ABI. Explicit offsets preserve the C
    // struct's padding independently of Swift layout.
    private enum Offset {
        static let key = 0
        static let dataSize = 28
        static let dataType = 32
        static let result = 40
        static let command = 42
        static let data32 = 44
        static let bytes = 48
        static let packetSize = 80
    }

    private enum Command: UInt8 {
        case read = 5, write = 6, index = 8, keyInfo = 9
    }

    private func lookup(_ command: Command, key: UInt32 = 0, size: UInt32 = 0, data: UInt32 = 0,
                        policy: MissingKeyPolicy) throws -> [UInt8] {
        do {
            return try request(command, key: key, size: size, data: data)
        } catch SMCIOError.firmware(0x84) where policy == .confirm,
                SMCIOError.transport(kIOReturnNotFound) where policy == .confirm {
            // A single false miss could hide a manual fan, an unlocked SMC, or a hot sensor.
            // Verify it with one immediate retry so absent keys don't introduce a wait.
            return try request(command, key: key, size: size, data: data)
        }
    }

    private func request(_ command: Command, key: UInt32 = 0, size: UInt32 = 0, data: UInt32 = 0,
                         bytes: [UInt8] = []) throws -> [UInt8] {
        var input = [UInt8](repeating: 0, count: Offset.packetSize)
        input.setWord(key, at: Offset.key)
        input.setWord(size, at: Offset.dataSize)
        input.setWord(data, at: Offset.data32)
        input[Offset.command] = command.rawValue
        input.replaceSubrange(Offset.bytes..<(Offset.bytes + bytes.count), with: bytes)

        var output = [UInt8](repeating: 0, count: Offset.packetSize)
        var outputSize = output.count
        let result = input.withUnsafeBytes { input in
            output.withUnsafeMutableBytes { output in
                exchange(input, output, &outputSize)
            }
        }
        guard result == KERN_SUCCESS else { throw SMCIOError.transport(result) }
        guard outputSize == Offset.packetSize else { throw SMCIOError.shortResponse }
        guard output[Offset.result] == 0 else { throw SMCIOError.firmware(output[Offset.result]) }
        return output
    }

    private static func fourCC(_ value: String) -> UInt32? {
        let bytes = Array(value.utf8)
        guard bytes.count == 4, bytes.allSatisfy({ (0x20...0x7E).contains($0) }) else { return nil }
        return bytes.reduce(0) { ($0 << 8) | UInt32($1) }
    }

    private static func string(_ code: UInt32) -> String {
        String(decoding: [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: code >> $0) }, as: UTF8.self)
    }
}

enum SMCIOError: LocalizedError, Equatable {
    case transport(kern_return_t)
    case shortResponse
    case invalidSize(String)
    case firmware(UInt8)

    var errorDescription: String? {
        switch self {
        case .transport(let code):
            return "AppleSMC transport error (0x\(String(UInt32(bitPattern: code), radix: 16)))."
        case .invalidSize(let key):
            return "Invalid data size for AppleSMC key \(key)."
        case .shortResponse:
            return "AppleSMC returned an incomplete response."
        case .firmware(let code):
            return "AppleSMC rejected the request (0x\(String(code, radix: 16)))."
        }
    }
}

private extension Array where Element == UInt8 {
    func word(at offset: Int) -> UInt32 {
        UInt32(self[offset]) | UInt32(self[offset + 1]) << 8
            | UInt32(self[offset + 2]) << 16 | UInt32(self[offset + 3]) << 24
    }

    mutating func setWord(_ word: UInt32, at offset: Int) {
        for byte in 0..<4 { self[offset + byte] = UInt8(truncatingIfNeeded: word >> (byte * 8)) }
    }
}
