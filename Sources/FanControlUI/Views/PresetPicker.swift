import SwiftUI
import FanControlCore

/// Silent · Auto · Full Blast. The highlight follows what the fans are really doing.
struct PresetPicker: View {
    let model: AppModel

    var body: some View {
        let active = model.activePreset
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ForEach(FanPreset.allCases) { preset in
                    PresetButton(
                        preset: preset,
                        isActive: active == preset,
                        disabledReason: model.unavailableReason(for: preset)
                    ) {
                        model.applyPreset(preset)
                    }
                }
            }
            Text(caption(active))
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
                .contentTransition(.opacity)
                .accessibilityHidden(true)
        }
    }

    private func caption(_ active: FanPreset?) -> String {
        if model.failsafeActive && active != .fullBlast {
            return "Too warm for Silent or custom speeds. Auto and Full Blast still work"
        }
        if let active { return active.explanation }
        return "Custom speeds"
    }
}

struct PresetButton: View {
    let preset: FanPreset
    let isActive: Bool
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
        .buttonStyle(PresetButtonStyle(isActive: isActive))
        .disabled(disabledReason != nil)
        .help(disabledReason ?? preset.explanation)
        .accessibilityLabel(preset.title)
        .accessibilityHint(disabledReason ?? preset.explanation)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }
}

struct PresetButtonStyle: ButtonStyle {
    let isActive: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
        let increased = contrast == .increased
        configuration.label
            .foregroundStyle(isActive ? Color.accentColor : Color.primary)
            .background {
                shape.fill(
                    isActive
                        ? Color.accentColor.opacity(increased ? 0.26 : 0.16)
                        : Color.primary.opacity(configuration.isPressed ? 0.12 : (increased ? 0.09 : 0.05))
                )
            }
            .overlay {
                shape.strokeBorder(
                    isActive ? Color.accentColor.opacity(increased ? 1 : 0.6) : Color.primary.opacity(increased ? 0.4 : 0.06),
                    lineWidth: isActive ? 1.5 : (increased ? 1 : 0.5)
                )
            }
            .opacity(isEnabled ? 1 : 0.4)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isActive)
    }
}
