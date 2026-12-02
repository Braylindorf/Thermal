import SwiftUI
import FanControlCore

/// Silent · Auto · Full Blast, plus an optional compact row of user-saved presets.
/// The solid highlight follows what the fans are really doing; a preset that was just
/// picked shows as applying until the helper has answered.
struct PresetPicker: View {
    let model: AppModel

    var body: some View {
        let active = model.activePreset
        let pending = model.pendingPreset
        VStack(alignment: .leading, spacing: Theme.moduleSpacing) {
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

            if !model.settings.savedPresets.isEmpty || model.canSaveCurrentAsPreset {
                SavedPresetsRow(model: model)
            }
        }
    }
}

/// Compact floating Liquid Glass capsules for user-saved presets and inline saving.
private struct SavedPresetsRow: View {
    let model: AppModel
    @State private var isNaming = false
    @State private var draftName = ""
    @FocusState private var nameFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if isNaming {
            HStack(spacing: 6) {
                TextField("Preset name", text: $draftName)
                    .textFieldStyle(.plain)
                    .font(.callout)
                    .focused($nameFocused)
                    .onSubmit(commitSave)
                    .onExitCommand(perform: cancelSave)
                Button("Save", action: commitSave)
                    .nativeGlassButton(prominent: true)
                    .controlSize(.small)
                    .disabled(draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button(action: cancelSave) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Cancel")
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 36)
            .controlCenterCapsuleGlass()
            .onAppear { nameFocused = true }
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(model.settings.savedPresets) { preset in
                        let isActive = model.activeSavedPresetID == preset.id
                        Button {
                            model.applySavedPreset(preset)
                        } label: {
                            Text(preset.name)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(isActive ? Color.white : Color.primary)
                                .lineLimit(1)
                                .padding(.horizontal, 12)
                                .frame(minHeight: 30)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(SavedPresetChipStyle(isActive: isActive))
                        .contextMenu {
                            Button("Delete \"\(preset.name)\"", role: .destructive) {
                                model.deleteSavedPreset(id: preset.id)
                            }
                        }
                        .accessibilityAddTraits(isActive ? .isSelected : [])
                    }

                    if model.canSaveCurrentAsPreset {
                        Button {
                            draftName = ""
                            withAnimation(reduceMotion ? nil : Motion.control) {
                                isNaming = true
                            }
                        } label: {
                            Label("Save Preset", systemImage: "plus")
                                .labelStyle(TightLabel())
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.supporting)
                                .padding(.horizontal, 11)
                                .frame(minHeight: 30)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(SavedPresetChipStyle(isActive: false))
                    }
                }
            }
            .scrollClipDisabled()
        }
    }

    private func commitSave() {
        let trimmed = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        model.saveCurrentAsPreset(named: trimmed)
        draftName = ""
        withAnimation(reduceMotion ? nil : Motion.control) {
            isNaming = false
        }
    }

    private func cancelSave() {
        draftName = ""
        withAnimation(reduceMotion ? nil : Motion.control) {
            isNaming = false
        }
    }
}

private struct SavedPresetChipStyle: ButtonStyle {
    let isActive: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let base = configuration.label
            .controlCenterCapsuleGlass(tint: isActive ? Color.accentColor : nil, interactive: true)
        if #available(macOS 26.0, *) {
            base
        } else {
            base
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1)
                .animation(reduceMotion ? nil : Motion.control, value: configuration.isPressed)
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
        // Each preset is a native interactive Liquid Glass tile: regular glass when idle,
        // accent-tinted glass when active, and softly tinted with an accent border while
        // applying so it never claims to be applied before the helper confirms.
        let base = configuration.label
            .foregroundStyle(state == .active ? Color.white : Color.primary)
            .controlCenterGlass(
                cornerRadius: Theme.tileRadius,
                tint: glassTint,
                interactive: true
            )
            .overlay {
                if state == .applying {
                    shape.strokeBorder(Color.accentColor, lineWidth: increased ? 2 : 1.5)
                }
            }
            // The pick itself shows at once; only the settle into the active tile eases.
            .animation(reduceMotion || state == .applying ? nil : Motion.control, value: state)
            .opacity(isEnabled ? 1 : 0.45)

        if #available(macOS 26.0, *) {
            base
        } else {
            base
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1)
                .animation(reduceMotion ? nil : Motion.control, value: configuration.isPressed)
        }
    }

    private var glassTint: Color? {
        switch state {
        case .active:
            return Color.accentColor
        case .applying:
            return Color.accentColor.opacity(0.35)
        case .idle:
            return nil
        }
    }
}
