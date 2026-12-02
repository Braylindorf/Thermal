import FanControlCore
@testable import FanHelperCore

extension FanController {
    /// A speed from an app that has acted on every revert so far.
    func setTarget(_ index: Int, rpm: Int, cancelled: () -> Bool = { false }) throws -> Int {
        try setTarget(index, rpm: rpm, lastSeenRevertID: lastRevert?.id, cancelled: cancelled)
    }
}
