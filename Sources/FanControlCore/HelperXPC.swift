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
    /// `appliedRPM` is the clamped value (meaningful only when `error` is nil).
    func setFanTarget(_ fanIndex: Int, rpm: Int, reply: @escaping (_ appliedRPM: Int, _ error: String?) -> Void)
    /// Return every fan to macOS automatic control.
    func setAllFansAuto(reply: @escaping (_ error: String?) -> Void)
}
