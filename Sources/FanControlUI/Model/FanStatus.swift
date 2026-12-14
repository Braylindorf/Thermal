import FanControlCore

/// Who is driving a fan right now, as its card says it: the short visible text and what
/// VoiceOver reads.
enum FanStatus: Equatable {
    /// How far a fan's measured speed may lag behind a confirmed target before the card shows it
    /// as ramping rather than holding. Wide enough to absorb normal steady-state RPM jitter.
    static let rampToleranceRPM: Double = 300

    /// A change is queued or with the helper, so neither "Holding" the old speed nor "Auto"
    /// would be true.
    case applying(custom: Bool)
    case curve(sensor: String, rpm: Int)
    /// A curve that has nothing applied yet.
    case curveStarting(sensor: String)
    /// A curve whose sensor gives no temperature, so macOS has the fan until it does.
    case curveWithoutReading
    /// Confirmed by the helper, while the fan motor is still accelerating or slowing toward it.
    case ramping(rpm: Int, up: Bool)
    /// Confirmed by the helper while macOS is still stopping the fan. The Mac's fan controller
    /// starts it once that ends, in `secondsLeft` if the app saw the stop begin.
    case waitingToStart(rpm: Int, secondsLeft: Int?)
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
        case .ramping(let rpm, let up): return up ? "Ramping to \(Format.rpm(rpm))" : "Slowing to \(Format.rpm(rpm))"
        case .waitingToStart(_, let seconds): return seconds.map { "Starts in \($0) s" } ?? "Starting shortly"
        case .holding(let rpm): return "Holding \(Format.rpm(rpm))"
        case .manual: return "Manual control"
        case .resting: return "Resting"
        case .automatic: return "Auto"
        }
    }

    var symbol: String? {
        switch self {
        case .curve: return "chart.line.uptrend.xyaxis"
        case .ramping(_, let up): return up ? "arrow.up.right" : "arrow.down.right"
        case .waitingToStart: return "hourglass"
        case .holding, .manual: return "lock.fill"
        default: return nil
        }
    }

    var spoken: String {
        switch self {
        case .applying(let custom): return custom ? "applying your speed" : "returning to automatic"
        case .curve(let sensor, let rpm): return "\(sensor) curve, targeting \(Format.rpm(rpm)) rpm"
        case .curveStarting(let sensor): return "\(sensor) curve"
        case .curveWithoutReading: return "automatic until the curve's sensor has a reading"
        case .notApplied: return "your setting isn't applied, macOS is managing this fan"
        case .ramping(let rpm, let up): return up ? "ramping up to \(Format.rpm(rpm)) rpm" : "slowing down to \(Format.rpm(rpm)) rpm"
        case .waitingToStart(let rpm, let seconds):
            let when = seconds.map { $0 == 1 ? "in 1 second" : "in \($0) seconds" } ?? "shortly"
            return "macOS is finishing stopping this fan, it starts toward \(Format.rpm(rpm)) rpm \(when)"
        case .holding(let rpm): return "held at \(Format.rpm(rpm)) rpm"
        case .manual: return "under manual control, speed not confirmed"
        case .resting: return "resting, macOS has stopped it while cool"
        case .automatic: return "automatic"
        }
    }
}
