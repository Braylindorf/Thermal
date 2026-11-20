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

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: preset.symbol)
                    .font(.system(size: 17, weight: .medium))
                    .frame(height: 20)
                Text(preset.title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(PresetButtonStyle(state: state))
        .disabled(disabledReason != nil)
        .help(disabledReason ?? preset.explanation)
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
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
        let increased = contrast == .increased
        let pressed = configuration.isPressed
        // The active preset is a solid accent tile with a white glyph, like an active
        // Control Center module, so it reads clearly on the glass behind it. A preset that is
        // still being applied is an accent outline over a light tint: clearly picked, but
        // not yet claiming to be what the fans are doing.
        configuration.label
            .foregroundStyle(state == .active ? Color.white : Color.primary)
            .background { shape.fill(fill(pressed: pressed, increased: increased)) }
            .overlay {
                switch state {
                case .active:
                    EmptyView()
                case .applying:
                    shape.strokeBorder(Color.accentColor, lineWidth: increased ? 2 : 1.5)
                case .idle:
                    // A plain fill reads as a button on glass; an outline only adds haze.
                    if increased { shape.strokeBorder(Color.primary.opacity(0.4), lineWidth: 1) }
                }
            }
            .opacity(isEnabled ? 1 : 0.4)
            // The pick itself shows at once; only the settle into the solid tile eases.
            .animation(reduceMotion || state == .applying ? nil : .easeOut(duration: 0.15), value: state)
    }

    private func fill(pressed: Bool, increased: Bool) -> Color {
        switch state {
        case .active: return Color.accentColor.opacity(pressed ? 0.85 : 1)
        case .applying: return Color.accentColor.opacity(pressed ? 0.38 : 0.28)
        case .idle:
            // White needs a little more than black to show as a surface on dark glass.
            let rest = colorScheme == .dark ? 0.11 : 0.07
            return Color.primary.opacity(pressed ? rest + 0.07 : (increased ? rest + 0.04 : rest))
        }
    }
}
