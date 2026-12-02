import SwiftUI
import FanControlCore

/// Silent · Auto · Full Blast. The solid highlight follows what the fans are really doing;
/// a preset that was just picked shows as applying until the helper has answered.
struct PresetPicker: View {
    let model: AppModel

    var body: some View {
        let active = model.activePreset
        let pending = model.pendingPreset
        HStack(spacing: 8) {
            ForEach(FanPreset.allCases) { preset in
                PresetButton(
                    preset: preset,
                    state: PresetTileState(preset: preset, active: active, pending: pending),
                    disabledReason: model.unavailableReason(for: preset)
                ) {
                    model.applyPreset(preset)
                }
            }
        }
    }
}

enum PresetTileState: Equatable {
    case idle
    /// Picked, and the helper hasn't answered for every fan yet.
    case applying
    /// What the helper reports the fans are doing.
    case active

    /// While a pick is on its way the selection moves to it at once and the previous tile lets
    /// go, so exactly one tile is ever emphasised. Only a confirmed preset is drawn as active.
    init(preset: FanPreset, active: FanPreset?, pending: FanPreset?) {
        if let pending {
            self = pending != preset ? .idle : (active == preset ? .active : .applying)
        } else {
            self = active == preset ? .active : .idle
        }
    }
}

struct PresetButton: View {
    let preset: FanPreset
    let state: PresetTileState
    let disabledReason: String?
    let action: () -> Void

    /// Bumped each time this tile is picked, so its glyph gives the same little hop a Control
    /// Center toggle gives when it turns on.
    @State private var bounce = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: preset.symbol)
                    .font(.system(size: 18, weight: .medium))
                    .symbolEffect(.bounce.up.byLayer, options: .speed(1.2), value: bounce)
                    .frame(height: 22)
                Text(preset.title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, minHeight: 60)
            .contentShape(RoundedRectangle(cornerRadius: Theme.tileRadius, style: .continuous))
        }
        .buttonStyle(PresetButtonStyle(state: state))
        .disabled(disabledReason != nil)
        .onChange(of: state) { old, new in
            // On the pick itself, or when the fans land on this preset from elsewhere; not
            // again when a pick it already showed is confirmed.
            if !reduceMotion && old == .idle && new != .idle { bounce += 1 }
        }
        .accessibilityLabel(preset.title)
        .accessibilityHint(disabledReason ?? preset.explanation)
        .accessibilityValue(state == .applying ? "Applying" : "")
        .accessibilityAddTraits(state == .active ? .isSelected : [])
    }
}

struct PresetButtonStyle: ButtonStyle {
    let state: PresetTileState
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.tileRadius, style: .continuous)
        let increased = contrast == .increased
        let pressed = configuration.isPressed
        // Each preset is its own floating interactive Liquid Glass tile: crystal-clear when
        // idle, glowing accent-tinted glass when active, and softly tinted with a crisp accent
        // rim while applying so it never claims to be applied before the helper confirms.
        configuration.label
            .foregroundStyle(state == .active ? Color.white : Color.primary)
            .controlCenterGlass(
                cornerRadius: Theme.tileRadius,
                tint: glassTint(pressed: pressed),
                includeBaseScrim: state != .active,
                interactive: true
            )
            .overlay {
                if state == .applying {
                    shape.strokeBorder(Color.accentColor, lineWidth: increased ? 2 : 1.5)
                }
            }
            // The pick itself shows at once; only the settle into the active tile eases.
            .animation(reduceMotion || state == .applying ? nil : Motion.control, value: state)
            .liquidGlassInteraction(shape, isPressed: pressed, pressScale: 1.05)
            .opacity(isEnabled ? 1 : 0.45)
    }

    private func glassTint(pressed: Bool) -> Color? {
        switch state {
        case .active:
            return Color.accentColor.opacity(pressed ? 0.92 : 0.84)
        case .applying:
            return Color.accentColor.opacity(pressed ? 0.44 : 0.34)
        case .idle:
            return nil
        }
    }
}
