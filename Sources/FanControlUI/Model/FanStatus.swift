import FanControlCore

/// Who is driving a fan right now, as its card says it: the short visible text and what
/// VoiceOver reads.
enum FanStatus: Equatable {
    /// A change is queued or with the helper, so neither "Holding" the old speed nor "Auto"
    /// would be true.
    case applying(custom: Bool)
    case curve(sensor: String, rpm: Int)
    /// A curve that has nothing applied yet.
    case curveStarting(sensor: String)
    /// A curve whose sensor gives no temperature, so macOS has the fan until it does.
    case curveWithoutReading
    case holding(rpm: Int)
    /// Under manual control while the helper can't say at what speed.
    case manual
    /// A speed the user chose that the helper isn't holding, with nothing on its way.
    case notApplied
    case resting
    case automatic

    var text: String {
        switch self {
        case .applying: return "Applying…"
        case .curve(_, let rpm): return "Curve · \(Format.rpm(rpm))"
        case .curveStarting(let sensor): return "\(sensor) curve"
        case .curveWithoutReading: return "Auto · no reading"
        case .notApplied: return "Not applied"
        case .holding(let rpm): return "Holding \(Format.rpm(rpm))"
        case .manual: return "Manual control"
        case .resting: return "Resting"
        case .automatic: return "Auto"
        }
    }

    var symbol: String? {
        switch self {
        case .curve: return "chart.line.uptrend.xyaxis"
        case .holding, .manual: return "lock.fill"
        default: return nil
        }
    }

    var spoken: String {
        switch self {
        case .applying(let custom): return custom ? "applying custom speed" : "returning to automatic"
        case .curve(let sensor, let rpm): return "\(sensor) curve, targeting \(Format.rpm(rpm)) rpm"
        case .curveStarting(let sensor): return "\(sensor) curve"
        case .curveWithoutReading: return "automatic until the curve's sensor has a reading"
        case .notApplied: return "your setting isn't applied, macOS is managing this fan"
        case .holding(let rpm): return "held at \(Format.rpm(rpm)) rpm"
        case .manual: return "under manual control, speed not confirmed"
        case .resting: return "resting, macOS has stopped it while cool"
        case .automatic: return "automatic"
        }
    }
}
