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
    }

    let label: String
    let options: [Option]
    let selection: Value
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
        guard isDragging, let dragX = dragLensX,
              let firstValue = options.first?.value,
              let lastValue = options.last?.value,
              let firstRect = segmentFrames[firstValue],
              let lastRect = segmentFrames[lastValue],
              lastRect.minX > firstRect.minX else {
            return (selectedRect.minX, selectedRect.width, selectedRect.height)
        }
        let clampedX = min(max(dragX, firstRect.minX), lastRect.minX)
        let progress = (clampedX - firstRect.minX) / (lastRect.minX - firstRect.minX)
        let width = firstRect.width + (lastRect.width - firstRect.width) * progress
        return (clampedX, width, selectedRect.height)
    }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.value) { option in
                let chosen = option.value == activeValue
                Button {
                    if option.value != selection { onSelect(option.value) }
                } label: {
                    Text(option.title)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .padding(.horizontal, 12)
                        .frame(minHeight: Theme.pillSegmentHeight)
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
                .accessibilityLabel(option.title)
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
                    .animation(reduceMotion ? nil : Motion.control, value: isInteracting)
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
        .fixedSize()
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: activeValue)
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
            .scaleEffect(x: isInteracting ? 1.04 : 1, y: isInteracting ? 1.06 : 1)
    }
}

/// A circular interactive clear Liquid Glass icon button matching Control Center's circular
/// action buttons.
struct ControlCenterIconButtonStyle: ButtonStyle {
    var size: CGFloat = Theme.headerHeight
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let base = configuration.label
            .foregroundStyle(.primary)
            .frame(width: size, height: size)
            .contentShape(Circle())
            .controlCenterCircleGlass(interactive: true)
        if #available(macOS 26.0, *) {
            base
        } else {
            base
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.94 : 1)
                .animation(reduceMotion ? nil : Motion.control, value: configuration.isPressed)
        }
    }
}

/// A capsule interactive Control Center glass button with the same smoked legibility backing as
/// the rest of the panel.
struct ControlCenterCapsuleButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let base = configuration.label
            .foregroundStyle(.primary)
            .padding(.horizontal, 14)
            .frame(minHeight: 30)
            .contentShape(Capsule())
            .controlCenterCapsuleGlass(interactive: true)
        if #available(macOS 26.0, *) {
            base
        } else {
            base
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1)
                .animation(reduceMotion ? nil : Motion.control, value: configuration.isPressed)
        }
    }
}

extension View {
    /// A clear capsule Liquid Glass button with Control Center legibility backing.
    @ViewBuilder func glassCapsuleButton() -> some View {
        buttonStyle(ControlCenterCapsuleButtonStyle())
    }
}
