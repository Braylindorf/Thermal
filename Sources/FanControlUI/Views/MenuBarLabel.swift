import SwiftUI
import FanControlCore

/// The menu bar item: a template fan glyph, filled while any fan is under manual control,
/// with an optional compact readout chosen in Settings. Reads only `menuBarStatus`, which
/// changes only when what's shown changes.
struct MenuBarLabel: View {
    let model: AppModel

    var body: some View {
        let status = model.menuBarStatus
        HStack(spacing: 4) {
            Image(systemName: status.manual ? "fan.fill" : "fan")
            if let text = status.text {
                Text(text).monospacedDigit()
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Mac Fan Control")
        .accessibilityValue(status.spoken)
    }
}
