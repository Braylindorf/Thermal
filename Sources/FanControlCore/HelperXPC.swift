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
    /// `appliedRPM` is the clamped value (meaningful only when `error` is nil), and `refusal` is the
    /// `TargetRefusal` behind `error` (meaningful only when there is one).
    func setFanTarget(_ fanIndex: Int, rpm: Int, lastSeenRevertID: String?,
                      reply: @escaping (_ appliedRPM: Int, _ refusal: Int, _ error: String?) -> Void)
    /// Return every fan to macOS automatic control.
    func setAllFansAuto(reply: @escaping (_ error: String?) -> Void)
}

/// The kinds of refused speed the app treats differently, as they cross XPC.
public enum TargetRefusal: Int, Sendable {
    case rejected, revertNotSeen, requestEnded

    public init(_ error: Error) {
        switch error {
        case FanControlError.revertNotSeen: self = .revertNotSeen
        case FanControlError.requestEnded: self = .requestEnded
        default: self = .rejected
        }
    }

    public func error(_ reason: String) -> FanControlError {
        switch self {
        case .rejected: return .rejected(reason)
        case .revertNotSeen: return .revertNotSeen(reason)
        case .requestEnded: return .requestEnded
        }
    }
}
