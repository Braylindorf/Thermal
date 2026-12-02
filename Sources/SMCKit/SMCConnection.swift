import Foundation
import IOKit
import FanControlCore

public final class SMCConnection: SMCReading, @unchecked Sendable {
    typealias Exchange = (UnsafeRawBufferPointer, UnsafeMutableRawBufferPointer, inout Int) -> kern_return_t

    private enum KeyInfo {
        case available(size: UInt32, dataType: String)
        case missing
    }

    /// Keys whose absence means "no fans", "nothing to recover" or "no sensors". One false
    /// "not found" must not settle that, so their absence is never remembered.
    private static let pivotalKeys: Set<String> = ["FNum", "Ftst", "#KEY"]

    private let connection: io_connect_t
    private let exchange: Exchange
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
        let handle = opened
        exchange = { input, output, outputSize in
            IOConnectCallStructMethod(handle, 2, input.baseAddress, input.count, output.baseAddress, &outputSize)
        }
    }

    init(exchange: @escaping Exchange) {
        connection = IO_OBJECT_NULL
        self.exchange = exchange
    }

    deinit {
        if connection != IO_OBJECT_NULL { IOServiceClose(connection) }
    }

    public func readValue(_ key: String) -> SMCValue? {
        try? readRegister(key)
    }

    private func readRegister(_ key: String) throws -> SMCValue? {
        try lock.withLock {
            guard let code = Self.fourCC(key),
                  case let .available(size, dataType) =
                    try keyInfo(code, key, recheckingMissing: Self.pivotalKeys.contains(key)) else { return nil }
            do {
                let value = try request(.read, key: code, size: size)
                return SMCValue(key: key, dataType: dataType,
                                bytes: Array(value[Offset.bytes..<(Offset.bytes + Int(size))]))
            // Only missing metadata can establish that a pivotal key is absent. If a known
            // one fails to read, the helper must treat its value as unknown.
            } catch SMCIOError.firmware(0x84) where !Self.pivotalKeys.contains(key),
                    SMCIOError.transport(kIOReturnNotFound) where !Self.pivotalKeys.contains(key) {
                return nil
            }
        }
    }

    /// For keys the SMC itself listed, so a remembered miss is always asked about again.
    private func keyDataType(_ key: String) throws -> String? {
        try lock.withLock {
            guard let code = Self.fourCC(key),
                  case let .available(_, dataType) = try keyInfo(code, key, recheckingMissing: true) else { return nil }
            return dataType
        }
    }

    /// The key table and its metadata are stable for this connection. Call with the lock held.
    private func keyInfo(_ code: UInt32, _ key: String, recheckingMissing: Bool) throws -> KeyInfo {
        switch keyInfoCache[code] {
        case .available(let size, let dataType)?: return .available(size: size, dataType: dataType)
        case .missing? where !recheckingMissing: return .missing
        default: break
        }
        let info: [UInt8]
        do {
            info = try request(.keyInfo, key: code)
        } catch SMCIOError.firmware(0x84), SMCIOError.transport(kIOReturnNotFound) {
            keyInfoCache[code] = .missing
            return .missing
        }
        let size = info.word(at: Offset.dataSize)
        guard (1...32).contains(size) else { throw SMCIOError.invalidSize(key) }
        let entry = KeyInfo.available(size: size, dataType: Self.string(info.word(at: Offset.dataType)))
        keyInfoCache[code] = entry
        return entry
    }

    package func fanHardware(pause: @escaping (TimeInterval) -> Void = Thread.sleep(forTimeInterval:)) -> SMCFanHardware {
        SMCFanHardware(reader: self, enumerateKeys: enumerateKeys, keyDataType: keyDataType, readRegister: readRegister,
                       writeRegister: writeFanRegister, pause: pause)
    }

    public func allKeys() -> [String] {
        enumerateKeys(nil)?.keys ?? []
    }

    private func enumerateKeys(_ retryIndices: [Int]?) -> (keys: [String], missing: [Int])? {
        if let retryIndices { return keys(at: retryIndices) }
        guard let count = readValue("#KEY")?.doubleValue, (1...65_536).contains(count) else { return nil }
        return keys(at: 0..<Int(count))
    }

    private func keys(at indices: some Sequence<Int>) -> (keys: [String], missing: [Int]) {
        lock.withLock {
            var keys: [String] = []
            var missing: [Int] = []
            for index in indices {
                if let result = try? request(.index, data: UInt32(index)) {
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
