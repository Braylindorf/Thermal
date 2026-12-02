import Foundation

/// The complete interface of the privileged helper. This is deliberately tiny: the
/// helper can hand fans to macOS, or hold a fan at a speed inside its rated range.
/// It cannot write arbitrary SMC keys, touch files, or run anything.
///
/// Reply conventions: `error` is nil on success, otherwise a short human-readable reason.
@objc public protocol FanHelperXPCProtocol {
    /// JSON-encoded `HelperState`, or nil if it couldn't be produced. Counts as a heartbeat.
    func getState(reply: @escaping (Data?) -> Void)
    /// Return one fan to macOS automatic control.
    func setFanAuto(_ fanIndex: Int, reply: @escaping (_ error: String?) -> Void)
    /// Hold one fan at `rpm`, clamped by the helper to the rated range it reads itself.
    /// `lastSeenRevertID` names the last `AutomaticRevert` the app has acted on, or is nil before
    /// any. The helper turns the speed down if it has reverted since (`AutomaticRevert.refuses`).
    /// JSON-encoded `TargetReply`, carrying the clamped speed or the reason for turning it down.
    func setFanTarget(_ fanIndex: Int, rpm: Int, lastSeenRevertID: String?, reply: @escaping (Data?) -> Void)
    /// Return every fan to macOS automatic control.
    func setAllFansAuto(reply: @escaping (_ error: String?) -> Void)
}

/// The answer to a speed request. If it comes after a revert, tell the app exactly which one.
package enum TargetReply: Codable, Sendable {
    case applied(Int)
    case rejected(String)
    case revertNotSeen(AutomaticRevert)
    case recoveryPending
    case requestEnded

    package init(_ error: Error) {
        switch error {
        case FanControlError.revertNotSeen(let revert): self = .revertNotSeen(revert)
        case FanControlError.recoveryPending: self = .recoveryPending
        case FanControlError.requestEnded: self = .requestEnded
        default: self = .rejected(error.localizedDescription)
        }
    }

    package var result: Result<Int, FanControlError> {
        switch self {
        case .applied(let rpm): return .success(rpm)
        case .rejected(let reason): return .failure(.rejected(reason))
        case .revertNotSeen(let revert): return .failure(.revertNotSeen(revert))
        case .recoveryPending: return .failure(.recoveryPending)
        case .requestEnded: return .failure(.requestEnded)
        }
    }
}
