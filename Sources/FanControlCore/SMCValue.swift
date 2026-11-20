import Foundation

/// A raw value read from the SMC.
public struct SMCValue: Sendable, Equatable {
    /// Four-character key, e.g. "F0Ac".
    public let key: String
    /// Four-character type code exactly as the SMC reports it, e.g. "flt ", "fpe2", "ui8 ".
    public let dataType: String
    /// Exactly `dataSize` bytes, in the order the SMC returned them.
    public let bytes: [UInt8]

    public init(key: String, dataType: String, bytes: [UInt8]) {
        self.key = key
        self.dataType = dataType
        self.bytes = bytes
    }

    /// The value as a number, or nil when the type is unknown, the size is wrong,
    /// or the result isn't finite.
    public var doubleValue: Double? {
        let value: Double
        switch dataType {
        case "flt ":
            guard bytes.count == 4 else { return nil }
            // Native little-endian IEEE float on both Apple Silicon and Intel.
            let bits = UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24
            value = Double(Float(bitPattern: bits))
        case "fpe2":
            guard bytes.count == 2 else { return nil }
            value = Double(UInt16(bytes[0]) << 8 | UInt16(bytes[1])) / 4.0
        case "sp78":
            guard bytes.count == 2 else { return nil }
            value = Double(Int16(bitPattern: UInt16(bytes[0]) << 8 | UInt16(bytes[1]))) / 256.0
        case "ui8 ", "flag":
            guard bytes.count == 1 else { return nil }
            value = Double(bytes[0])
        case "si8 ":
            guard bytes.count == 1 else { return nil }
            value = Double(Int8(bitPattern: bytes[0]))
        case "ui16":
            guard bytes.count == 2 else { return nil }
            value = Double(UInt16(bytes[0]) << 8 | UInt16(bytes[1]))
        case "si16":
            guard bytes.count == 2 else { return nil }
            value = Double(Int16(bitPattern: UInt16(bytes[0]) << 8 | UInt16(bytes[1])))
        case "ui32":
            guard bytes.count == 4 else { return nil }
            value = Double(UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16 | UInt32(bytes[2]) << 8 | UInt32(bytes[3]))
        default:
            return nil
        }
        return value.isFinite ? value : nil
    }
}
