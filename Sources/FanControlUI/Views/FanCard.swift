import AppKit
import SwiftUI
import FanControlCore

struct FansSection: View {
    let model: AppModel
    /// Kept here so an in-progress preset name survives if `canSaveCurrentAsPreset` flickers off.
    @State private var isNamingPreset = false
    @Namespace private var glassSpace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let error = model.fanReadError {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: "Fans")
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.supporting)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(Theme.modulePadding)
            .controlCenterGlass(cornerRadius: Theme.moduleRadius)
            .detailsStage(0)
        } else if model.fans.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: "Fans")
                if model.hasLoadedFans {
                    Text("This Mac has no fans.")
                        .font(.callout)
                        .foregroundStyle(.supporting)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Reading fans…").font(.callout).foregroundStyle(.supporting)
                    }
                    .frame(maxWidth: .infinity, minHeight: 54)
                }
            }
            .padding(Theme.modulePadding)
            .controlCenterGlass(cornerRadius: Theme.moduleRadius)
            .detailsStage(0)
        } else {
            VStack(alignment: .leading, spacing: Theme.moduleSpacing) {
                if model.fans.count > 1 && model.controlAvailable {
                    FansActionBar(model: model, isNaming: $isNamingPreset)
                        .detailsStage(0)
                }
                let stageOffset = (model.fans.count > 1 && model.controlAvailable) ? 1 : 0
                ForEach(Array(model.fans.enumerated()), id: \.element.id) { idx, fan in
                    FanCard(model: model, fan: fan)
                        .detailsStage(idx + stageOffset)
                }
                // On single-fan Macs there is no Link bar above the fan card, so Save Preset sits
                // cleanly below the fan card to avoid shifting the card under the pointer.
                if model.fans.count == 1 && model.controlAvailable && (model.canSaveCurrentAsPreset || isNamingPreset) {
                    LiquidGlassGroup {
                        SavePresetInlineBar(
                            model: model,
                            isNaming: $isNamingPreset,
                            fullWidthTrigger: true,
                            morph: GlassMorph(id: "save", namespace: glassSpace)
                        )
                    }
                    .detailsStage(1)
                    .transition(reduceMotion ? .identity : .opacity)
                }
            }
            .animation(reduceMotion ? nil : Motion.control, value: model.canSaveCurrentAsPreset)
            .animation(reduceMotion ? nil : Motion.control, value: isNamingPreset)
        }
    }
}

/// Fixed-height toolbar above multi-fan cards: links all fans and offers inline preset saving
/// in the same 36 pt row so switching modes never shifts the fan cards vertically.
///
/// The row is one liquid. Save Preset's glass always sits at the row's trailing end, hidden inside
/// the full-width Link pill while there is nothing to save. When there is, only the Link pill's
/// trailing edge pulls back, so the glass necks and parts right where the two buttons divide;
/// neither button travels. Naming a preset grows Save Preset's glass back over the Link pill.
private struct FansActionBar: View {
    @Bindable var model: AppModel
    @Binding var isNaming: Bool
    @Namespace private var glassSpace
    /// Save Preset's width, so the Link pill knows where the divide is.
    @State private var saveWidth: CGFloat = 112
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let offersSave = model.canSaveCurrentAsPreset
        let divided = offersSave || isNaming
        LiquidGlassGroup {
            ZStack(alignment: .trailing) {
                LinkFansPill(
                    model: model,
                    compact: divided,
                    isRevealed: !isNaming,
                    morph: GlassMorph(id: "link", namespace: glassSpace)
                )
                .padding(.trailing, divided ? saveWidth + 8 : 0)

                SavePresetInlineBar(
                    model: model,
                    isNaming: $isNaming,
                    morph: GlassMorph(id: "save", namespace: glassSpace),
                    keepsGlassWhenIdle: true,
                    // Hidden inside the Link pill, it takes the pill's tint so the two read as one.
                    idleTint: model.settings.linkFans ? Color.accentColor : nil
                )
                .fixedSize(horizontal: !isNaming, vertical: false)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                    if !isNaming { saveWidth = width }
                }
            }
        }
        .frame(height: 36)
        .animation(reduceMotion ? nil : Motion.liquid, value: isNaming)
        .animation(reduceMotion ? nil : Motion.liquid, value: offersSave)
    }
}

/// Compact toggle pill shown when a Mac has 2+ fans, linking speed sliders and sensor curves.
private struct LinkFansPill: View {
    @Bindable var model: AppModel
    /// Sharing the row with Save Preset: the `Independent` note steps aside.
    var compact: Bool = false
    /// False while the preset name field covers it: its glass stays, its content and tint go.
    var isRevealed: Bool = true
    var morph: GlassMorph? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let linked = model.settings.linkFans
        Button {
            withAnimation(reduceMotion ? nil : Motion.control) {
                model.settings.linkFans.toggle()
            }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "link")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(linked ? Color.white : Color.secondary)
                // The title stays put while Save Preset splits off. Linking blurs one title into
                // the other instead of crossfading two strings over each other.
                ZStack(alignment: .leading) {
                    Text(linked ? "Fans linked" : "Link all fans")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(linked ? Color.white : Color.primary)
                        .lineLimit(1)
                        .id(linked)
                        .transition(reduceMotion ? .opacity : AnyTransition(.blurReplace))
                }
                Spacer(minLength: 4)
                if !linked && !compact {
                    // Sits where Save Preset's label appears, so the two take turns.
                    Text("Independent")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                        .transition(reduceMotion ? .opacity : .asymmetric(
                            insertion: .opacity.animation(Motion.labelIn),
                            removal: .opacity.animation(Motion.labelOut)
                        ))
                }
            }
            .opacity(isRevealed ? 1 : 0)
            .animation(reduceMotion ? nil : (isRevealed ? Motion.labelIn : Motion.labelOut), value: isRevealed)
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 36)
            .contentShape(Capsule())
        }
        .buttonStyle(LinkFansButtonStyle(tint: linked && isRevealed ? Color.accentColor : nil, morph: morph))
        .allowsHitTesting(isRevealed)
        .accessibilityHidden(!isRevealed)
        .accessibilityLabel(linked ? "Unlink fans" : "Link all fans")
        .accessibilityHint("When linked, changing one fan's mode, speed, or curve adjusts every fan together.")
    }
}

private struct SavePresetTriggerPill: View {
    var fullWidth: Bool = false
    var morph: GlassMorph? = nil
    var tint: Color? = nil
    /// False while its glass waits, hidden, inside the Link pill.
    var isRevealed: Bool = true
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "bookmark.fill")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text("Save Preset")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                if fullWidth {
                    Spacer(minLength: 0)
                }
            }
            .opacity(isRevealed ? 1 : 0)
            .animation(reduceMotion ? nil : (isRevealed ? Motion.labelIn : Motion.labelOut), value: isRevealed)
            .padding(.horizontal, 13)
            .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: 36)
            .contentShape(Capsule())
        }
        .buttonStyle(LinkFansButtonStyle(tint: tint, morph: morph))
        .allowsHitTesting(isRevealed)
        .accessibilityHidden(!isRevealed)
        .accessibilityHint("Saves the current fan speeds and curves as a one-click preset.")
    }
}

/// Inline preset naming capsule (and single-fan trigger) sharing the exact 36 pt toolbar height.
private struct SavePresetInlineBar: View {
    let model: AppModel
    @Binding var isNaming: Bool
    var fullWidthTrigger: Bool = false
    /// The trigger and the naming capsule share it, so one grows into the other.
    var morph: GlassMorph? = nil
    /// Keeps the trigger's glass, hidden, while there is nothing to save.
    var keepsGlassWhenIdle: Bool = false
    var idleTint: Color? = nil
    @State private var draftName = ""
    @FocusState private var nameFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if isNaming {
            HStack(spacing: 6) {
                Image(systemName: "bookmark.fill")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                TextField("Preset name", text: $draftName)
                    .textFieldStyle(.plain)
                    .font(.callout)
                    .focused($nameFocused)
                    .onSubmit(commitSave)
                    .onExitCommand(perform: cancelSave)
                Button("Save", action: commitSave)
                    .nativeGlassButton(prominent: true)
                    .controlSize(.small)
                    .disabled(nameToSave == nil)
                Button(action: cancelSave) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.supporting)
                        .frame(width: 20, height: 20)
                        .contentShape(Circle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Cancel")
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 36)
            .controlCenterCapsuleGlass(morph: morph)
            .onAppear { nameFocused = true }
        } else if model.canSaveCurrentAsPreset || keepsGlassWhenIdle {
            let offered = model.canSaveCurrentAsPreset
            SavePresetTriggerPill(
                fullWidth: fullWidthTrigger,
                morph: morph,
                tint: offered ? nil : idleTint,
                isRevealed: offered
            ) {
                draftName = ""
                withAnimation(reduceMotion ? nil : Motion.liquid) {
                    isNaming = true
                }
            }
        }
    }

    /// Nil while there is nothing to save, as when the fans can't be read for a moment: the draft stays.
    private var nameToSave: String? {
        let trimmed = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || !model.canSaveCurrentAsPreset ? nil : trimmed
    }

    private func commitSave() {
        guard let nameToSave else { return }
        withAnimation(reduceMotion ? nil : Motion.liquid) {
            model.saveCurrentAsPreset(named: nameToSave)
            draftName = ""
            isNaming = false
        }
    }

    private func cancelSave() {
        draftName = ""
        withAnimation(reduceMotion ? nil : Motion.liquid) {
            isNaming = false
        }
    }
}

/// A glass pill button. On macOS 26+ the glass swells a few points under the pointer, whatever
/// the pill's width, and wobbles back when let go.
private struct LinkFansButtonStyle: ButtonStyle {
    let tint: Color?
    var morph: GlassMorph? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let base = configuration.label
            .controlCenterCapsuleGlass(tint: tint, interactive: true, morph: morph)
        if #available(macOS 26.0, *) {
            let swell = configuration.isPressed && !reduceMotion
            base
                .visualEffect { content, proxy in
                    content.scaleEffect(
                        x: swell ? 1 + 6 / max(proxy.size.width, 1) : 1,
                        y: swell ? 1 + 3 / max(proxy.size.height, 1) : 1
                    )
                }
                .animation(
                    reduceMotion ? nil : (configuration.isPressed ? Motion.glassPress : Motion.glassRelease),
                    value: configuration.isPressed
                )
        } else {
            base
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.98 : 1)
                .animation(reduceMotion ? nil : Motion.control, value: configuration.isPressed)
        }
    }
}

/// One fan in its own floating Control Center-style Liquid Glass module (mirroring Display and
/// Sound): name and mode, measured speed, and either the range bar, fixed speed slider, or
/// interactive fan curve.
struct FanCard: View {
    let model: AppModel
    let fan: FanReading

    @State private var expandedToCurve: Bool
    @State private var keepingCurveMounted: Bool
    @State private var lastCurve: SensorCurve
    @State private var measuredCompactHeight: CGFloat?
    @State private var measuredCurveHeight: CGFloat?
    @State private var transitionGeneration = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(model: AppModel, fan: FanReading) {
        self.model = model
        self.fan = fan
        let initialCurve = model.mode(for: fan.index).sensorCurve
        let startsInCurve = initialCurve != nil && model.controlAvailable && fan.hasValidRange
        _expandedToCurve = State(initialValue: startsInCurve)
        _keepingCurveMounted = State(initialValue: startsInCurve)
        _lastCurve = State(initialValue: initialCurve ?? SensorCurve.recommended())
    }

    private var mode: FanMode { model.mode(for: fan.index) }
    private var status: FanStatus { model.status(for: fan) }

    private var showingCurve: Bool {
        mode.isSensorBased && model.controlAvailable && fan.hasValidRange
    }

    private var compactHeight: CGFloat {
        if let measuredCompactHeight, measuredCompactHeight > 0 {
            return measuredCompactHeight
        }
        return 38
    }

    private var curveHeight: CGFloat {
        if let measuredCurveHeight, measuredCurveHeight > 0 {
            return measuredCurveHeight
        }
        return 146
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                SpinningFan(rpm: fan.currentRPM, maxRPM: fan.maxRPM, animate: model.isPanelOpen, highlighted: mode.isCustom)
                Text(fan.name).font(.callout.weight(.semibold))
                Spacer(minLength: 8)
                // Hidden during the thermal failsafe (the notice above explains, and a greyed-out
                // control reads poorly), except on a fan still held at full speed, which the
                // user must be able to hand back to Auto.
                if model.controlAvailable && (!model.failsafeActive || mode.isCustom) {
                    modePicker
                }
            }

            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(Format.rpm(fan.currentRPM))
                    .font(.system(.title2, design: .rounded).weight(.semibold))
                    .monospacedDigit()
                Text("rpm").font(.callout).foregroundStyle(.supporting)
                Spacer(minLength: 8)
                statusText
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(fan.name) speed")
            .accessibilityValue("\(Format.rpm(fan.currentRPM)) rpm, \(status.spoken)")

            // Top-pinned height-animated container (matching TemperatureSection) so switching
            // between Auto/Fixed and Curve expands or collapses the Liquid Glass card cleanly
            // without teleporting sibling cards or clipping content mid-flight.
            Color.clear
                .frame(height: expandedToCurve ? curveHeight : compactHeight)
                .overlay(alignment: .top) {
                    ZStack(alignment: .top) {
                        compactControl
                            .fixedSize(horizontal: false, vertical: true)
                            .background {
                                GeometryReader { proxy in
                                    Color.clear.onChange(of: proxy.size.height, initial: true) { _, height in
                                        if height > 0 { measuredCompactHeight = height }
                                    }
                                }
                            }
                            .opacity(expandedToCurve ? 0 : 1)
                            .allowsHitTesting(!expandedToCurve)

                        if keepingCurveMounted {
                            CurveControl(model: model, fan: fan, curve: mode.sensorCurve ?? lastCurve)
                                .fixedSize(horizontal: false, vertical: true)
                                .background {
                                    GeometryReader { proxy in
                                        Color.clear.onChange(of: proxy.size.height, initial: true) { _, height in
                                            if height > 0 { measuredCurveHeight = height }
                                        }
                                    }
                                }
                                .opacity(expandedToCurve ? 1 : 0)
                                .offset(y: (expandedToCurve || reduceMotion) ? 0 : -6)
                                .allowsHitTesting(expandedToCurve)
                        }
                    }
                }
                .clipped()

            if model.controlAvailable && !fan.hasValidRange {
                Text("This fan's speed range can't be read, so its speed can't be changed. Auto still works.")
                    .font(.caption).foregroundStyle(.supporting)
            }
        }
        .padding(Theme.modulePadding)
        .controlCenterGlass(cornerRadius: Theme.moduleRadius)
        .onChange(of: mode.sensorCurve) { _, curve in
            if let curve { lastCurve = curve }
        }
        .onChange(of: showingCurve) { _, isCurve in
            animateCurveDisclosure(isCurve)
        }
    }

    @ViewBuilder
    private var compactControl: some View {
        ZStack {
            if mode.isFixed && model.controlAvailable && fan.hasValidRange {
                SpeedControl(model: model, fan: fan)
                    .transition(.opacity)
            } else {
                RangeBar(fan: fan)
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : Motion.control, value: mode.isFixed)
    }

    private func animateCurveDisclosure(_ show: Bool) {
        transitionGeneration += 1
        let generation = transitionGeneration

        if show {
            if let curve = mode.sensorCurve { lastCurve = curve }
            keepingCurveMounted = true
            withAnimation(reduceMotion ? nil : Motion.expand) {
                expandedToCurve = true
            }
        } else if reduceMotion {
            expandedToCurve = false
            keepingCurveMounted = false
        } else {
            withAnimation(Motion.collapse) {
                expandedToCurve = false
            } completion: {
                if transitionGeneration == generation && !expandedToCurve {
                    keepingCurveMounted = false
                }
            }
        }
    }

    private enum ModeKind: Hashable { case auto, fixed, curve }

    private var modeKind: ModeKind {
        switch mode {
        case .auto: return .auto
        case .custom: return .fixed
        case .sensorBased: return .curve
        }
    }

    private var modePicker: some View {
        let canCustom = model.canUseCustom(fan)
        return PillSegmentedControl(
            label: "\(fan.name) mode",
            options: [
                .init(title: "Auto", value: ModeKind.auto, isEnabled: true),
                .init(title: "Fixed", value: ModeKind.fixed, isEnabled: canCustom || mode.isFixed),
                .init(title: "Curve", value: ModeKind.curve, isEnabled: canCustom),
            ],
            selection: Binding(
                get: { modeKind },
                set: { kind in
                    withAnimation(reduceMotion ? nil : Motion.lens) {
                        switch kind {
                        case .auto: model.setMode(.auto, for: fan.index)
                        case .fixed: model.beginCustom(for: fan.index)
                        case .curve: model.beginSensorCurve(for: fan.index)
                        }
                    }
                }
            ),
            controlSize: .small
        )
        .fixedSize()
        .disabled(!mode.isCustom && !canCustom)
        .accessibilityHint(customHelp)
    }

    private var customHelp: String {
        if model.failsafeActive { return "Manual modes return once your Mac cools below \(model.resumeTemperatureText)." }
        if !fan.hasValidRange { return "This fan's speed range can't be read." }
        return "Auto lets macOS decide. Fixed holds one speed. Curve scales speed with a temperature sensor."
    }

    private var statusText: some View {
        Group {
            if let symbol = status.symbol {
                Label(status.text, systemImage: symbol).labelStyle(TightLabel())
            } else {
                Text(status.text)
            }
        }
        .font(.caption)
        .foregroundStyle(.supporting)
        .monospacedDigit()
        .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .trailing)))
        .animation(reduceMotion ? nil : Motion.control, value: status)
    }
}

private extension FanReading {
    /// The ends of the rated range as the card shows them: the speeds that can really be set.
    var lowestRPM: Double { ratedLowerRPM.map(Double.init) ?? minRPM }
    var highestRPM: Double { ratedUpperRPM.map(Double.init) ?? maxRPM }
}

/// Where the measured speed sits in the fan's rated range.
struct RangeBar: View {
    let fan: FanReading
    @Environment(\.colorSchemeContrast) private var contrast

    var fraction: Double {
        guard fan.hasValidRange, Format.isPlausibleRPM(fan.currentRPM) else { return 0 }
        let measured = min(fan.maxRPM, max(fan.minRPM, fan.currentRPM))
        return (measured - fan.minRPM) / (fan.maxRPM - fan.minRPM)
    }

    var ends: (lowest: String, highest: String) {
        guard fan.hasValidRange else { return ("Min —", "Max —") }
        return ("Min \(Format.rpm(fan.lowestRPM))", "Max \(Format.rpm(fan.highestRPM))")
    }

    var body: some View {
        VStack(spacing: 4) {
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(contrast == .increased ? 0.28 : 0.16))
                    Capsule()
                        .fill(Color.primary.opacity(0.88))
                        .frame(width: max(6, proxy.size.width * fraction))
                        .opacity(fan.currentRPM < fan.minRPM - 50 ? 0 : 1)
                }
            }
            .frame(height: 6)
            .frame(height: Theme.speedBandHeight)
            HStack {
                Text(ends.lowest)
                Spacer()
                Text(ends.highest)
            }
            .font(.caption)
            .foregroundStyle(.supporting)
            .monospacedDigit()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Rated range")
        .accessibilityValue(fan.hasValidRange
            ? "\(Format.rpm(fan.lowestRPM)) to \(Format.rpm(fan.highestRPM)) rpm, now at \(Int((fraction * 100).rounded())) percent"
            : "unknown")
    }
}

/// What a slider on a fan's card shows and does, whether it is dragged, clicked on its track or
/// stepped by VoiceOver.
@MainActor
struct CardSlider {
    let range: ClosedRange<Double>
    let value: Binding<Double>
    /// Saves what dragging has arrived at.
    let commit: () -> Void
    /// Moves one step up or down and saves it.
    let step: (_ up: Bool) -> Void

    static func speed(model: AppModel, fan: FanReading) -> CardSlider {
        let (lowest, highest) = (fan.lowestRPM, fan.highestRPM)
        return CardSlider(
            range: lowest...max(highest, lowest + 1),
            value: Binding(
                get: { min(max(model.mode(for: fan.index).customRPM.map(Double.init) ?? lowest, lowest), highest) },
                set: { value in model.editCustomSpeed(for: fan.index, isFinal: false) { _ in value } }
            ),
            commit: { model.editCustomSpeed(for: fan.index, isFinal: true) },
            step: { up in model.editCustomSpeed(for: fan.index, isFinal: true) { $0 + (up ? 100 : -100) } }
        )
    }

    func editingChanged(_ editing: Bool) {
        if !editing { commit() }
    }

    /// Takes the place of a slider's own VoiceOver step, which is a tenth of the whole range.
    func adjust(_ direction: AccessibilityAdjustmentDirection) {
        switch direction {
        case .increment: step(true)
        case .decrement: step(false)
        @unknown default: break
        }
    }
}

private extension Slider where Label == EmptyView, ValueLabel == EmptyView {
    @MainActor init(_ slider: CardSlider) {
        self.init(value: slider.value, in: slider.range, onEditingChanged: { slider.editingChanged($0) })
    }
}

/// The Fixed speed slider: bounded to exactly the rated range, throttled while dragging,
/// final value always sent on release.
struct SpeedControl: View {
    let model: AppModel
    let fan: FanReading

    var body: some View {
        let slider = CardSlider.speed(model: model, fan: fan)
        let requested = slider.value.wrappedValue
        VStack(spacing: 4) {
            Slider(slider)
                .controlSize(.small)
                .frame(height: Theme.speedBandHeight)
                // While too warm, only full speed is accepted, so there is nothing to drag to.
                .disabled(model.failsafeActive)
                .accessibilityLabel("\(fan.name) fixed speed")
                .accessibilityValue("\(Format.rpm(requested)) rpm")
                .accessibilityAdjustableAction { slider.adjust($0) }

            HStack(alignment: .firstTextBaseline) {
                Text(Format.rpm(fan.lowestRPM))
                Spacer()
                Text("Target \(Format.rpm(requested)) rpm")
                    .foregroundStyle(.primary)
                    .fontWeight(.medium)
                Spacer()
                Text(Format.rpm(fan.highestRPM))
            }
            .font(.caption)
            .foregroundStyle(.supporting)
            .monospacedDigit()
            .accessibilityHidden(true)
        }
    }
}

/// Sensor-based curve control: pick a temperature source and shape the fan speed curve directly
/// on the interactive graph.
struct CurveControl: View {
    let model: AppModel
    let fan: FanReading
    let curve: SensorCurve

    @State private var activePointIndex: Int?

    private var unit: TemperatureUnit { model.settings.unit }

    private var currentReading: TemperatureReading? {
        model.temperature(for: curve.sensor)
    }

    var body: some View {
        let choices = CurveSensorChoices(readings: model.temperatures, selected: curve.sensor)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Picker("Sensor", selection: Binding(
                    get: { curve.sensor },
                    set: { sensor in model.editSensorCurve(for: fan.index, isFinal: true) { $0.sensor = sensor } }
                )) {
                    ForEach(choices.groups, id: \.self) { choice in
                        Text(choice.displayName).tag(choice)
                    }
                    if !choices.sensors.isEmpty {
                        Divider()
                        ForEach(choices.sensors, id: \.self) { choice in
                            Text(choice.displayName).tag(choice)
                        }
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
                .disabled(model.failsafeActive)
                .accessibilityLabel("\(fan.name) curve sensor")

                if curve.points != SensorCurve.recommended(sensor: curve.sensor).points && !model.failsafeActive {
                    Button("Reset") {
                        model.editSensorCurve(for: fan.index, isFinal: true) {
                            $0 = SensorCurve.recommended(sensor: $0.sensor)
                        }
                    }
                    .buttonStyle(.borderless)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.supporting)
                    .accessibilityLabel("Reset fan curve to default")
                }

                Spacer(minLength: 6)

                if let idx = activePointIndex, curve.points.indices.contains(idx) {
                    let pt = curve.points[idx]
                    let rpm = curve.rpm(forFraction: pt.speedFraction, fan: fan)
                    Text("\(Format.temperature(pt.tempC, unit: unit)) → \(rpm.map { "\(Format.rpm($0)) rpm" } ?? "\(Int((pt.speedFraction * 100).rounded()))%")")
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(Color.accentColor)
                } else if let reading = currentReading {
                    Text(Format.temperature(reading.celsius, unit: unit))
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(HeatLevel(celsius: reading.celsius).color)
                } else {
                    Text("—")
                        .font(.caption)
                        .foregroundStyle(.supporting)
                }
            }

            FanCurveGraph(
                model: model,
                fan: fan,
                curve: curve,
                currentReading: currentReading,
                activePointIndex: $activePointIndex
            )
        }
    }
}

/// A fan glyph that turns with the measured speed while the panel is open.
/// Still under Reduce Motion, when the fan is resting, or when the panel is closed.
/// The rotation is a Core Animation animation, so the window server does the per-frame
/// work and the app itself stays idle while it spins.
struct SpinningFan: View {
    let rpm: Double
    let maxRPM: Double
    let animate: Bool
    let highlighted: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let moving = animate && !reduceMotion && rpm >= 100
        // A readable turn rate, proportional to speed (revolutions per second).
        let rate = moving ? 0.2 + 1.1 * min(1, rpm / max(maxRPM, 1)) : 0
        SpinnerLayerView(revolutionsPerSecond: (rate * 20).rounded() / 20, highlighted: highlighted)
            .frame(width: 20, height: 20)
            .accessibilityHidden(true)
    }
}

struct SpinnerLayerView: NSViewRepresentable {
    let revolutionsPerSecond: Double
    let highlighted: Bool

    func makeNSView(context: Context) -> SpinnerNSView { SpinnerNSView() }

    func updateNSView(_ view: SpinnerNSView, context: Context) {
        view.highlighted = highlighted
        view.setRate(revolutionsPerSecond)
    }

    final class SpinnerNSView: NSView {
        private let glyph = CALayer()
        private var rate: Double = 0
        var highlighted = false {
            didSet { if highlighted != oldValue { updateImage() } }
        }

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.addSublayer(glyph)
            glyph.contentsGravity = .resizeAspect
            glyph.speed = 0
            let spin = CABasicAnimation(keyPath: "transform.rotation.z")
            spin.fromValue = 0
            spin.toValue = -2 * Double.pi // clockwise
            spin.duration = 1 // one turn per second at speed 1
            spin.repeatCount = .infinity
            spin.isRemovedOnCompletion = false
            glyph.add(spin, forKey: "spin")
            updateImage()
        }

        required init?(coder: NSCoder) { nil }

        override var isFlipped: Bool { true }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            glyph.bounds = bounds
            glyph.position = CGPoint(x: bounds.midX, y: bounds.midY)
            glyph.contentsScale = window?.backingScaleFactor ?? 2
            CATransaction.commit()
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            updateImage()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            updateImage()
            needsLayout = true
        }

        /// Changes speed without the glyph jumping: re-anchor the layer's local time.
        func setRate(_ newRate: Double) {
            guard newRate != rate else { return }
            rate = newRate
            let now = CACurrentMediaTime()
            let local = glyph.convertTime(now, from: nil)
            glyph.speed = Float(newRate)
            glyph.timeOffset = local
            glyph.beginTime = now
        }

        private func updateImage() {
            let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
            guard let symbol = NSImage(systemSymbolName: "fan", accessibilityDescription: nil)?
                .withSymbolConfiguration(config) else { return }
            let color: NSColor = highlighted ? .controlAccentColor : .labelColor.withAlphaComponent(0.88)
            var image: CGImage?
            effectiveAppearance.performAsCurrentDrawingAppearance {
                let size = NSSize(width: 20, height: 20)
                let tinted = NSImage(size: size, flipped: false) { rect in
                    let s = symbol.size
                    let origin = NSPoint(x: (rect.width - s.width) / 2, y: (rect.height - s.height) / 2)
                    symbol.draw(in: NSRect(origin: origin, size: s))
                    color.set()
                    rect.fill(using: .sourceAtop)
                    return true
                }
                var proposed = NSRect(origin: .zero, size: size)
                let scale = window?.backingScaleFactor ?? 2
                let rep = tinted.bestRepresentation(for: proposed, context: nil, hints: [.ctm: AffineTransform(scale: scale)])
                image = rep?.cgImage(forProposedRect: &proposed, context: nil, hints: [.ctm: AffineTransform(scale: scale)])
                    ?? tinted.cgImage(forProposedRect: &proposed, context: nil, hints: nil)
            }
            glyph.contents = image
        }
    }
}

struct TightLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) {
            configuration.icon.imageScale(.small)
            configuration.title
        }
    }
}
