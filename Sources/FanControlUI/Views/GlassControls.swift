import SwiftUI

/// A capsule segmented control with one persistent Liquid Glass lens that glides smoothly
/// between options on tap or drag.
///
/// Keeping a single lens view in the hierarchy (rather than conditionally inserting and
/// removing glass views per option) prevents double-glass flicker and popping when switching
/// selections, and lets the lens track pointer drags continuously across the track.
struct GlassSegmentedControl<Value: Hashable>: View {
    struct Option {
        let title: String
        let value: Value
        var isEnabled = true
        var accessibilityLabel: String? = nil
    }

    let label: String
    let options: [Option]
    let selection: Value
    var expandsToFill = false
    let onSelect: (Value) -> Void

    @State private var segmentFrames: [Value: CGRect] = [:]
    @State private var isInteracting = false
    @State private var isDragging = false
    @State private var dragLensX: CGFloat?
    @State private var dragTarget: Value?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    private let trackSpace = "GlassSegmentedTrack"

    /// The option currently emphasized (follows a live drag, otherwise the committed selection).
    private var activeValue: Value { dragTarget ?? selection }

    private var trackFill: Color {
        if contrast == .increased { return Color.primary.opacity(0.22) }
        return colorScheme == .dark ? Color.black.opacity(0.32) : Color.black.opacity(0.08)
    }

    private var trackBorder: Color {
        if contrast == .increased { return Color.primary.opacity(0.45) }
        return colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.08)
    }

    private var lensMetrics: (x: CGFloat, width: CGFloat, height: CGFloat)? {
        guard let selectedRect = segmentFrames[selection] else { return nil }
        guard isDragging, let dragX = dragLensX else {
            return (selectedRect.minX, selectedRect.width, selectedRect.height)
        }
        let orderedRects = options.compactMap { segmentFrames[$0.value] }
        guard let firstRect = orderedRects.first,
              let lastRect = orderedRects.last,
              lastRect.minX > firstRect.minX else {
            return (selectedRect.minX, selectedRect.width, selectedRect.height)
        }
        let clampedX = min(max(dragX, firstRect.minX), lastRect.minX)
        let width: CGFloat = {
            for pair in zip(orderedRects, orderedRects.dropFirst()) {
                if clampedX <= pair.1.minX || pair.1.minX == lastRect.minX {
                    let span = max(pair.1.minX - pair.0.minX, 1)
                    let t = min(max((clampedX - pair.0.minX) / span, 0), 1)
                    return pair.0.width + (pair.1.width - pair.0.width) * t
                }
            }
            return selectedRect.width
        }()
        return (clampedX, width, selectedRect.height)
    }

    var body: some View {
        let content = HStack(spacing: 0) {
            ForEach(options, id: \.value) { option in
                let chosen = option.value == activeValue
                Button {
                    if option.value != selection { onSelect(option.value) }
                } label: {
                    Text(option.title)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .padding(.horizontal, expandsToFill ? 8 : 12)
                        .frame(
                            maxWidth: expandsToFill ? .infinity : nil,
                            minHeight: Theme.pillSegmentHeight
                        )
                        .foregroundStyle(chosen ? AnyShapeStyle(.primary) : AnyShapeStyle(.supporting))
                        .opacity(option.isEnabled ? 1 : 0.4)
                        .contentShape(Capsule())
                        .background {
                            GeometryReader { proxy in
                                Color.clear.preference(
                                    key: SegmentFramePreference<Value>.self,
                                    value: [option.value: proxy.frame(in: .named(trackSpace))]
                                )
                            }
                        }
                }
                .buttonStyle(.plain)
                .disabled(!option.isEnabled)
                .accessibilityLabel(option.accessibilityLabel ?? option.title)
                .accessibilityAddTraits(option.value == selection ? .isSelected : [])
            }
        }
        .background(alignment: .leading) {
            if let lens = lensMetrics {
                GlassLens(isInteracting: isInteracting && !reduceMotion, width: lens.width, height: lens.height)
                    .offset(x: lens.x)
                    .allowsHitTesting(false)
                    .animation(reduceMotion ? nil : Motion.lens, value: selection)
                    .animation(reduceMotion ? nil : Motion.lens, value: isDragging)
                    .animation(reduceMotion ? nil : (isInteracting ? Motion.press : Motion.release), value: isInteracting)
            }
        }
        .coordinateSpace(name: trackSpace)
        .onPreferenceChange(SegmentFramePreference<Value>.self) { frames in
            if frames != segmentFrames { segmentFrames = frames }
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .named(trackSpace))
                .onChanged { value in
                    guard canInteract(at: value.startLocation) else { return }
                    let pressedSelected = enabledOption(containing: value.startLocation) == selection
                    if pressedSelected && !isInteracting { isInteracting = true }
                    if abs(value.translation.width) > 4, canDragAcrossOptions {
                        if !isInteracting { isInteracting = true }
                        isDragging = true
                        if let currentRect = segmentFrames[selection] {
                            let targetX = value.location.x - currentRect.width / 2
                            dragLensX = targetX
                            dragTarget = nearestEnabledOption(toX: value.location.x)
                        }
                    }
                }
                .onEnded { value in
                    let wasDragging = isDragging
                    let finalTarget: Value? = wasDragging
                        ? (dragTarget ?? nearestEnabledOption(toX: value.location.x))
                        : enabledOption(containing: value.location)
                    isInteracting = false
                    isDragging = false
                    dragLensX = nil
                    dragTarget = nil
                    if wasDragging, let finalTarget, finalTarget != selection {
                        onSelect(finalTarget)
                    }
                }
        )
        .padding(Theme.pillInset)
        .background {
            Capsule()
                .fill(trackFill)
                .overlay { Capsule().strokeBorder(trackBorder, lineWidth: contrast == .increased ? 1 : 0.5) }
        }

        Group {
            if expandsToFill {
                content.frame(maxWidth: .infinity)
            } else {
                content.fixedSize()
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: activeValue)
        // A light tick on a Force Touch trackpad as a drag snaps the lens to another option.
        .sensoryFeedback(.alignment, trigger: dragTarget) { old, new in
            old != nil && new != nil && old != new
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }

    private var canDragAcrossOptions: Bool {
        options.filter(\.isEnabled).count > 1
    }

    private func canInteract(at point: CGPoint) -> Bool {
        guard let hit = option(containing: point) else { return false }
        return hit.isEnabled
    }

    private func option(containing point: CGPoint) -> Option? {
        options.first { option in
            guard let frame = segmentFrames[option.value] else { return false }
            return frame.contains(point)
        }
    }

    private func enabledOption(containing point: CGPoint) -> Value? {
        guard let hit = option(containing: point), hit.isEnabled else { return nil }
        return hit.value
    }

    private func nearestEnabledOption(toX x: CGFloat) -> Value? {
        options
            .filter(\.isEnabled)
            .compactMap { option -> (Value, CGFloat)? in
                guard let frame = segmentFrames[option.value] else { return nil }
                return (option.value, abs(frame.midX - x))
            }
            .min { $0.1 < $1.1 }?
            .0
    }
}

private struct SegmentFramePreference<Value: Hashable>: PreferenceKey {
    static var defaultValue: [Value: CGRect] { [:] }
    static func reduce(value: inout [Value: CGRect], nextValue: () -> [Value: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

/// The single persistent capsule lens inside `GlassSegmentedControl`.
///
/// Drawn as a crisp specular capsule directly on the parent glass module rather than nesting a
/// second `GlassEffectContainer` / `.glassEffect()` inside `FanCard` — nesting glass-on-glass
/// inside an expanding card caused the enclosing fan card's refraction map to snap once segment
/// frames arrived on the layout pass after appearance.
private struct GlassLens: View {
    let isInteracting: Bool
    let width: CGFloat
    let height: CGFloat

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let dark = colorScheme == .dark
        let topFill = dark
            ? Color.white.opacity(isInteracting ? 0.34 : (contrast == .increased ? 0.32 : 0.25))
            : Color.white.opacity(isInteracting ? 0.96 : 0.9)
        let bottomFill = dark
            ? Color.white.opacity(isInteracting ? 0.22 : (contrast == .increased ? 0.22 : 0.16))
            : Color.white.opacity(isInteracting ? 0.84 : 0.76)

        Capsule()
            .fill(
                LinearGradient(
                    colors: [topFill, bottomFill],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .overlay {
                Capsule()
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(dark ? (isInteracting ? 0.52 : 0.36) : (isInteracting ? 0.9 : 0.7)),
                                Color.white.opacity(dark ? 0.08 : 0.18),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: contrast == .increased ? 1 : 0.5
                    )
            }
            .shadow(color: .black.opacity(dark ? 0.28 : 0.14), radius: 2.5, y: 1)
            .frame(width: width, height: height)
            .scaleEffect(x: isInteracting ? 1.08 : 1, y: isInteracting ? 1.14 : 1)
    }
}

/// Makes a Liquid Glass control respond to presses the way Control Center controls do:
/// the glass swells and uniformly brightens slightly while pressed, then settles back with a
/// soft spring when released. Hovering does not project a cursor-tracking highlight.
struct LiquidGlassInteraction<S: Shape>: ViewModifier {
    let shape: S
    let isPressed: Bool
    var pressScale: CGFloat

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var pressed: Bool { isPressed && isEnabled }

    private var pressHighlightOpacity: Double {
        guard pressed, !reduceTransparency else { return 0 }
        return colorScheme == .dark ? 0.14 : 0.28
    }

    func body(content: Content) -> some View {
        content
            .overlay {
                shape
                    .fill(Color.white)
                    .opacity(pressHighlightOpacity)
                    .blendMode(.plusLighter)
                    .allowsHitTesting(false)
                    .animation(reduceMotion ? nil : (pressed ? Motion.press : Motion.release), value: pressed)
            }
            .scaleEffect(pressed && !reduceMotion ? pressScale : 1)
            .animation(reduceMotion ? nil : (pressed ? Motion.press : Motion.release), value: pressed)
    }
}

extension View {
    /// Adds press highlight, press swell and a springy release to a Liquid Glass control.
    func liquidGlassInteraction<S: Shape>(_ shape: S, isPressed: Bool, pressScale: CGFloat = 1.05) -> some View {
        modifier(LiquidGlassInteraction(shape: shape, isPressed: isPressed, pressScale: pressScale))
    }
}

/// A Liquid Glass toggle switch matching macOS 26+ Control Center & Settings switches:
/// an elongated pill thumb inside a translucent capsule track that swells into a clear
/// refractive glass lens when pressed or dragged.
struct GlassSwitchToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        GlassSwitchControl(configuration: configuration)
    }
}

private struct GlassSwitchControl: View {
    let configuration: ToggleStyleConfiguration

    @State private var isInteracting = false
    @State private var isDragging = false
    @State private var dragProgress: CGFloat?
    @State private var dragStartProgress: CGFloat = 0

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private let trackWidth: CGFloat = 42
    private let trackHeight: CGFloat = 22
    private let inset: CGFloat = 2
    private let thumbWidth: CGFloat = 24
    private let thumbHeight: CGFloat = 18

    private var travel: CGFloat { trackWidth - inset * 2 - thumbWidth }
    private var progress: CGFloat { dragProgress ?? (configuration.isOn ? 1 : 0) }
    private var displayedOn: Bool { progress >= 0.5 }

    private var offTrackFill: Color {
        if contrast == .increased { return Color.primary.opacity(0.28) }
        return colorScheme == .dark ? Color.white.opacity(0.18) : Color.black.opacity(0.14)
    }

    private var trackBorder: Color {
        if contrast == .increased { return Color.primary.opacity(0.5) }
        return colorScheme == .dark ? Color.white.opacity(0.16) : Color.black.opacity(0.10)
    }

    var body: some View {
        let dark = colorScheme == .dark
        let glassActive = isInteracting && !reduceMotion

        ZStack(alignment: .leading) {
            Capsule()
                .fill(offTrackFill)
                .overlay {
                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color.accentColor.opacity(0.95),
                                    Color.accentColor,
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .opacity(progress)
                }
                .overlay {
                    Capsule()
                        .strokeBorder(trackBorder, lineWidth: contrast == .increased ? 1 : 0.5)
                }

            GlassSwitchThumb(
                isInteracting: glassActive,
                dark: dark,
                increasedContrast: contrast == .increased,
                reduceTransparency: reduceTransparency
            )
            .frame(width: thumbWidth, height: thumbHeight)
            .offset(x: inset + progress * travel)
            .scaleEffect(x: glassActive ? 1.18 : 1, y: glassActive ? 1.26 : 1)
            .animation(reduceMotion ? nil : Motion.lens, value: configuration.isOn)
            .animation(reduceMotion ? nil : (glassActive ? Motion.press : Motion.release), value: glassActive)
        }
        .frame(width: trackWidth, height: trackHeight)
        .contentShape(Capsule())
        .opacity(isEnabled ? 1 : 0.42)
        .animation(reduceMotion ? nil : Motion.control, value: configuration.isOn)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    guard isEnabled else { return }
                    if !isInteracting {
                        dragStartProgress = configuration.isOn ? 1 : 0
                        isInteracting = true
                    }
                    if abs(value.translation.width) > 3 {
                        isDragging = true
                        let next = dragStartProgress + value.translation.width / max(travel, 1)
                        dragProgress = min(max(next, 0), 1)
                    }
                }
                .onEnded { value in
                    guard isEnabled else { return }
                    let hitRect = CGRect(x: -12, y: -12, width: trackWidth + 24, height: trackHeight + 24)
                    let target: Bool
                    if isDragging {
                        target = progress >= 0.5
                    } else if hitRect.contains(value.location) {
                        target = !configuration.isOn
                    } else {
                        target = configuration.isOn
                    }
                    isInteracting = false
                    isDragging = false
                    dragProgress = nil
                    if target != configuration.isOn {
                        configuration.isOn = target
                    }
                }
        )
        .sensoryFeedback(.alignment, trigger: displayedOn)
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) {
                configuration.label
            }
        }
    }
}

private struct GlassSwitchThumb: View {
    let isInteracting: Bool
    let dark: Bool
    let increasedContrast: Bool
    let reduceTransparency: Bool

    var body: some View {
        let refractive = isInteracting && !reduceTransparency
        let topFill = Color.white.opacity(refractive ? (dark ? 0.24 : 0.42) : 0.98)
        let bottomFill = Color.white.opacity(refractive ? (dark ? 0.12 : 0.24) : 0.88)
        let rimTop = Color.white.opacity(refractive ? 0.85 : 0.95)
        let rimBottom = Color.white.opacity(refractive ? 0.28 : (dark ? 0.22 : 0.35))

        let pill = Capsule()
            .fill(
                LinearGradient(
                    colors: [topFill, bottomFill],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .overlay {
                Capsule()
                    .strokeBorder(
                        LinearGradient(
                            colors: [rimTop, rimBottom],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: increasedContrast ? 1 : 0.75
                    )
            }
            .shadow(color: .black.opacity(dark ? 0.30 : 0.18), radius: refractive ? 3.5 : 2, y: 1)

        if #available(macOS 26.0, *), !reduceTransparency {
            pill.glassEffect(.clear, in: Capsule())
        } else {
            pill
        }
    }
}

/// A circular interactive clear Liquid Glass icon button matching Control Center's circular
/// action buttons.
struct ControlCenterIconButtonStyle: ButtonStyle {
    var size: CGFloat = Theme.headerHeight

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.primary)
            .frame(width: size, height: size)
            .contentShape(Circle())
            .controlCenterCircleGlass(interactive: true)
            .liquidGlassInteraction(Circle(), isPressed: configuration.isPressed, pressScale: 1.08)
    }
}

/// A capsule interactive Control Center glass button with the same smoked legibility backing as
/// the rest of the panel.
struct ControlCenterCapsuleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.primary)
            .padding(.horizontal, 14)
            .frame(minHeight: 30)
            .contentShape(Capsule())
            .controlCenterCapsuleGlass(interactive: true)
            .liquidGlassInteraction(Capsule(), isPressed: configuration.isPressed, pressScale: 1.05)
    }
}

/// A Liquid Glass capsule button designed to sit inside an existing floating glass module
/// (without stacking a second dark legibility scrim underneath).
struct GlassActionButtonStyle: ButtonStyle {
    enum Tone {
        case neutral
        case accent
        case destructive
        case destructiveProminent
    }

    var tone: Tone = .neutral
    var fullWidth: Bool = false
    var minHeight: CGFloat = 30

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    func makeBody(configuration: Configuration) -> some View {
        let dark = colorScheme == .dark
        let pressed = configuration.isPressed && isEnabled

        configuration.label
            .font(.callout.weight(isProminent ? .semibold : .medium))
            .foregroundStyle(foregroundColor(dark: dark))
            .padding(.horizontal, 14)
            .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: minHeight)
            .contentShape(Capsule())
            .controlCenterCapsuleGlass(
                tint: glassTint(dark: dark, pressed: pressed),
                includeBaseScrim: false,
                interactive: true
            )
            .overlay {
                Capsule()
                    .strokeBorder(
                        borderGradient(dark: dark),
                        lineWidth: contrast == .increased ? 1 : 0.5
                    )
                    .allowsHitTesting(false)
            }
            .liquidGlassInteraction(Capsule(), isPressed: configuration.isPressed, pressScale: fullWidth ? 1.025 : 1.04)
            .opacity(isEnabled ? 1 : 0.45)
    }

    private var isProminent: Bool {
        tone == .accent || tone == .destructiveProminent
    }

    private func foregroundColor(dark: Bool) -> Color {
        switch tone {
        case .neutral:
            return .primary
        case .accent, .destructiveProminent:
            return .white
        case .destructive:
            return dark ? Color(red: 1.0, green: 0.48, blue: 0.45) : Color(red: 0.82, green: 0.13, blue: 0.13)
        }
    }

    private func glassTint(dark: Bool, pressed: Bool) -> Color {
        switch tone {
        case .neutral:
            if dark {
                return Color.white.opacity(pressed ? 0.18 : 0.11)
            }
            return Color.white.opacity(pressed ? 0.76 : 0.56)
        case .accent:
            return Color.accentColor.opacity(pressed ? 0.92 : 0.84)
        case .destructive:
            if dark {
                return Color.red.opacity(pressed ? 0.34 : 0.22)
            }
            return Color.red.opacity(pressed ? 0.22 : 0.13)
        case .destructiveProminent:
            return Color.red.opacity(pressed ? 0.94 : 0.82)
        }
    }

    private func borderGradient(dark: Bool) -> LinearGradient {
        let top: Color
        let bottom: Color
        switch tone {
        case .neutral:
            top = Color.white.opacity(dark ? 0.28 : 0.72)
            bottom = Color.white.opacity(dark ? 0.08 : 0.18)
        case .accent:
            top = Color.white.opacity(0.36)
            bottom = Color.white.opacity(0.10)
        case .destructive:
            top = Color.red.opacity(dark ? 0.46 : 0.32)
            bottom = Color.red.opacity(dark ? 0.16 : 0.12)
        case .destructiveProminent:
            top = Color.white.opacity(0.36)
            bottom = Color.red.opacity(0.24)
        }
        return LinearGradient(colors: [top, bottom], startPoint: .top, endPoint: .bottom)
    }
}

extension View {
    /// A clear capsule Liquid Glass button with Control Center legibility backing.
    @ViewBuilder func glassCapsuleButton() -> some View {
        buttonStyle(ControlCenterCapsuleButtonStyle())
    }

    /// A Liquid Glass capsule button styled for use inside a floating glass card.
    @ViewBuilder func glassActionButton(
        tone: GlassActionButtonStyle.Tone = .neutral,
        fullWidth: Bool = false,
        minHeight: CGFloat = 30
    ) -> some View {
        buttonStyle(GlassActionButtonStyle(tone: tone, fullWidth: fullWidth, minHeight: minHeight))
    }
}
