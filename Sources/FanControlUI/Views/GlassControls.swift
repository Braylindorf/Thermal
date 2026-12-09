import AppKit
import SwiftUI

/// A circular interactive native Liquid Glass icon button matching Control Center's circular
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

/// A Liquid Glass pill selector. One native glass lens sits under a single row of labels.
///
/// - Click an option: the lens lifts, flies there and settles.
/// - Click and hold anywhere: the lens lifts into a larger, clearer lens that follows the pointer
///   (keeping the grab point when pressed on the lens) and magnifies the label beneath it.
///   Releasing settles it on the nearest enabled option.
///
/// Every lens property is driven by one state change at a time inside one spring, so a quick run
/// of clicks retargets the same motion instead of stacking competing animations.
struct PillSegmentedControl<Value: Hashable>: View {
    struct Option: Equatable {
        let title: String
        let value: Value
        var isEnabled: Bool = true
        var accessibilityLabel: String? = nil
    }

    let label: String
    let options: [Option]
    @Binding var selection: Value
    var controlSize: NSControl.ControlSize = .regular
    var expandsToFill: Bool = false

    /// The pointer press in progress, if any.
    private struct Press: Equatable {
        /// How far from the lens's center the pointer grabbed it.
        var grabOffset: CGFloat
        /// The option the lens would settle on if released now.
        var targetIndex: Int?
    }

    @State private var segmentFrames: [Int: CGRect] = [:]
    @State private var hoveredIndex: Int?
    @State private var press: Press?
    /// The lens's center while held, in the track's coordinates.
    @State private var heldCenterX: CGFloat = 0
    /// How far the held lens leans toward the pointer.
    @State private var lean: CGSize = .zero
    /// Extra width from moving quickly; eases back once the pointer rests.
    @State private var stretch: CGFloat = 0
    @State private var stretchRelease: Task<Void, Never>?
    /// True while the pointer gesture is live; resets on its own if the gesture is cancelled.
    @GestureState private var isTracking = false

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private let trackSpace = "PillSegmentedTrack"

    private var trackPadding: CGFloat { controlSize == .small ? 2.5 : 3 }
    private var itemHeight: CGFloat { controlSize == .small ? 24 : 27 }
    private var horizontalPadding: CGFloat { controlSize == .small ? 10 : 12 }
    private var labelFont: Font {
        (controlSize == .small ? Font.system(size: 11.5) : .caption).weight(.medium)
    }

    private var isLifted: Bool { press != nil && !reduceMotion }

    private var selectedIndex: Int? {
        options.firstIndex(where: { $0.value == selection })
    }

    // MARK: Body

    var body: some View {
        let lens = lensGeometry

        labelsRow(lens: lens)
            .padding(trackPadding)
            .background(alignment: .topLeading) {
                if let lens {
                    lensView(lens)
                }
            }
            .background {
                Capsule()
                    .fill(wellFill)
                    .overlay {
                        Capsule().strokeBorder(wellBorder, lineWidth: contrast == .increased ? 1 : 0.5)
                    }
            }
            .coordinateSpace(name: trackSpace)
            .onPreferenceChange(SegmentFrameMapKey.self) { frames in
                if frames != segmentFrames { segmentFrames = frames }
            }
            .contentShape(Capsule())
            .onContinuousHover(coordinateSpace: .named(trackSpace)) { phase in
                switch phase {
                case .active(let location):
                    let index = segmentFrames.first(where: { $0.value.contains(location) })?.key
                    let hoverable = index.map { isEnabled && options[$0].isEnabled } ?? false
                    setHovered(hoverable ? index : nil)
                case .ended:
                    setHovered(nil)
                }
            }
            .gesture(pressGesture)
            .frame(maxWidth: expandsToFill ? .infinity : nil)
            .opacity(isEnabled ? 1 : 0.48)
            .sensoryFeedback(.alignment, trigger: press?.targetIndex) { old, new in
                old != nil && new != nil && old != new
            }
            .onChange(of: isEnabled) { _, enabled in
                if !enabled { cancelPress() }
            }
            .onChange(of: isTracking) { _, tracking in
                guard !tracking else { return }
                // A gesture that ends normally has already settled the lens in `onEnded`; one
                // that was cancelled (the panel closing mid-press) never calls it.
                DispatchQueue.main.async { cancelPress() }
            }
            .onDisappear { cancelPress() }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(label)
    }

    // MARK: Labels

    private func labelsRow(lens: LensGeometry?) -> some View {
        HStack(spacing: 1) {
            ForEach(Array(options.enumerated()), id: \.offset) { index, option in
                let emphasis = emphasis(of: index, lens: lens)
                let isHovered = press == nil && hoveredIndex == index && selectedIndex != index

                Text(option.title)
                    .font(labelFont)
                    .lineLimit(1)
                    .foregroundStyle(Color.primary.opacity(labelOpacity(emphasis: emphasis, hovered: isHovered)))
                    // The held lens magnifies whatever label sits under it.
                    .scaleEffect(isLifted ? 1 + 0.09 * emphasis : 1)
                    .padding(.horizontal, horizontalPadding)
                    .frame(maxWidth: expandsToFill ? .infinity : nil, minHeight: itemHeight)
                    .background {
                        Capsule()
                            .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
                            .opacity(isHovered ? 1 : 0)
                    }
                    .opacity(option.isEnabled ? 1 : 0.4)
                    .background {
                        GeometryReader { proxy in
                            Color.clear.preference(
                                key: SegmentFrameMapKey.self,
                                value: [index: proxy.frame(in: .named(trackSpace))]
                            )
                        }
                    }
                    .help(option.accessibilityLabel ?? "")
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(option.accessibilityLabel ?? option.title)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAddTraits(option.value == selection ? .isSelected : [])
                    .accessibilityAction {
                        guard isEnabled, option.isEnabled else { return }
                        withAnimation(reduceMotion ? nil : Motion.lens) {
                            commitSelection(at: index)
                        }
                    }
            }
        }
    }

    /// 1 for the label the lens covers, falling to 0 one segment away.
    private func emphasis(of index: Int, lens: LensGeometry?) -> CGFloat {
        guard let lens, let frame = segmentFrames[index] else {
            return index == selectedIndex ? 1 : 0
        }
        let distance = abs(frame.midX - lens.centerX)
        return max(0, 1 - distance / max(frame.width, 1))
    }

    private func labelOpacity(emphasis: CGFloat, hovered: Bool) -> Double {
        let rest: Double = contrast == .increased ? 0.78 : (hovered ? 0.82 : 0.58)
        return rest + (1 - rest) * Double(emphasis)
    }

    // MARK: Lens

    private struct LensGeometry {
        var centerX: CGFloat
        var width: CGFloat
        var height: CGFloat
        var midY: CGFloat
    }

    private var orderedFrames: [(index: Int, frame: CGRect)] {
        options.indices.compactMap { index in segmentFrames[index].map { (index, $0) } }
    }

    /// Where the lens rests, or where the pointer holds it, with its width blended between the
    /// two options it is between.
    private var lensGeometry: LensGeometry? {
        guard let selectedIndex, let selectedFrame = segmentFrames[selectedIndex] else { return nil }
        guard press != nil else {
            return LensGeometry(
                centerX: selectedFrame.midX, width: selectedFrame.width,
                height: selectedFrame.height, midY: selectedFrame.midY
            )
        }

        let frames = orderedFrames.map(\.frame)
        guard let first = frames.first, let last = frames.last else { return nil }

        // Gentle rubber band past either end.
        let raw = heldCenterX
        let centerX: CGFloat
        if raw < first.midX {
            centerX = first.midX - min(6, (first.midX - raw) * 0.18)
        } else if raw > last.midX {
            centerX = last.midX + min(6, (raw - last.midX) * 0.18)
        } else {
            centerX = raw
        }

        let clamped = min(max(centerX, first.midX), last.midX)
        var width = selectedFrame.width
        for (a, b) in zip(frames, frames.dropFirst()) where clamped <= b.midX {
            let t = min(max((clamped - a.midX) / max(b.midX - a.midX, 1), 0), 1)
            width = a.width + (b.width - a.width) * t
            break
        }
        if frames.count == 1 { width = first.width }

        return LensGeometry(centerX: centerX, width: width, height: selectedFrame.height, midY: selectedFrame.midY)
    }

    @ViewBuilder
    private func lensView(_ lens: LensGeometry) -> some View {
        let lifted = isLifted
        let width = lens.width * (lifted ? 1.08 : 1) + (lifted ? stretch : 0)
        let height = lens.height * (lifted ? 1.36 : 1) - (lifted ? stretch * 0.2 : 0)

        lensSurface(lifted: lifted)
            .frame(width: width, height: height)
            .shadow(
                color: .black.opacity(lifted ? (colorScheme == .dark ? 0.32 : 0.14) : 0),
                radius: lifted ? 7 : 0,
                y: lifted ? 2.5 : 0
            )
            .offset(
                x: lens.centerX - width / 2 + (lifted ? lean.width : 0),
                y: lens.midY - height / 2 + (lifted ? lean.height : 0)
            )
            .allowsHitTesting(false)
            .animation(reduceMotion ? nil : Motion.lens, value: selection)
    }

    @ViewBuilder
    private func lensSurface(lifted: Bool) -> some View {
        #if compiler(>=6.2) && canImport(SwiftUI, _version: 7)
        if #available(macOS 26.0, *), !reduceTransparency {
            Capsule()
                .fill(.clear)
                .glassEffect(lifted ? .clear.interactive() : .regular.interactive(), in: Capsule())
                .overlay {
                    // A brighter rim while held, as a lens catching the light.
                    Capsule()
                        .strokeBorder(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(colorScheme == .dark ? 0.55 : 0.9),
                                    Color.white.opacity(0.06),
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.8
                        )
                        .opacity(lifted ? 1 : 0)
                }
                .overlay {
                    if contrast == .increased {
                        Capsule().strokeBorder(Color.primary.opacity(0.5), lineWidth: 1)
                    }
                }
        } else {
            solidLens(lifted: lifted)
        }
        #else
        solidLens(lifted: lifted)
        #endif
    }

    private func solidLens(lifted: Bool) -> some View {
        Capsule()
            .fill(colorScheme == .dark
                  ? Color.white.opacity(lifted ? 0.24 : 0.18)
                  : Color.white.opacity(lifted ? 0.96 : 0.9))
            .overlay {
                Capsule().strokeBorder(
                    Color.primary.opacity(contrast == .increased ? 0.45 : (colorScheme == .dark ? 0.22 : 0.1)),
                    lineWidth: contrast == .increased ? 1 : 0.5
                )
            }
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.25 : 0.1), radius: 2, y: 1)
    }

    private var wellFill: Color {
        if colorScheme == .dark {
            return Color.black.opacity(contrast == .increased ? 0.42 : 0.24)
        }
        return Color.black.opacity(contrast == .increased ? 0.16 : 0.08)
    }

    private var wellBorder: Color {
        Color.primary.opacity(contrast == .increased ? 0.36 : 0.08)
    }

    // MARK: Pointer

    private var pressGesture: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named(trackSpace))
            .updating($isTracking) { _, tracking, _ in tracking = true }
            .onChanged { value in
                guard isEnabled else { return }
                if let press {
                    follow(value, grabOffset: press.grabOffset)
                } else {
                    begin(value)
                }
            }
            .onEnded { value in
                guard let press else { return }
                let target = press.targetIndex
                    ?? nearestEnabledIndex(toX: value.location.x - press.grabOffset)
                stretchRelease?.cancel()
                withAnimation(reduceMotion ? nil : Motion.lens) {
                    self.press = nil
                    lean = .zero
                    stretch = 0
                    if let target { commitSelection(at: target) }
                }
            }
    }

    private func begin(_ value: DragGesture.Value) {
        guard let start = segmentFrames.first(where: { $0.value.contains(value.startLocation) })?.key
                ?? nearestEnabledIndex(toX: value.startLocation.x),
              options[start].isEnabled
        else { return }

        // Pressed on the lens, keep the grab point; pressed elsewhere, fly to the pointer.
        var grabOffset: CGFloat = 0
        if start == selectedIndex, let frame = segmentFrames[start] {
            grabOffset = value.startLocation.x - frame.midX
        }

        // Start the held lens where the lens rests (no visible change yet), so the lift below
        // carries it from there to the pointer in one motion.
        if let selectedIndex, let frame = segmentFrames[selectedIndex] {
            heldCenterX = frame.midX
        }
        setHovered(nil)

        let centerX = value.location.x - grabOffset
        withAnimation(reduceMotion ? nil : Motion.lensLift) {
            heldCenterX = centerX
            press = Press(grabOffset: grabOffset, targetIndex: nearestEnabledIndex(toX: centerX))
        }
    }

    private func follow(_ value: DragGesture.Value, grabOffset: CGFloat) {
        let centerX = value.location.x - grabOffset
        let pull = CGSize(
            width: 0,
            height: min(max((value.location.y - value.startLocation.y) * 0.1, -4), 4)
        )
        let speed = abs(value.velocity.width)
        withAnimation(reduceMotion ? nil : Motion.lensFollow) {
            heldCenterX = centerX
            lean = pull
            stretch = min(speed / 1100, 1) * 6
            press?.targetIndex = nearestEnabledIndex(toX: centerX)
        }

        // The pointer may rest without sending another event; let the stretch ease out.
        stretchRelease?.cancel()
        stretchRelease = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(90))
            guard !Task.isCancelled, press != nil else { return }
            withAnimation(reduceMotion ? nil : Motion.lensLift) { stretch = 0 }
        }
    }

    private func cancelPress() {
        stretchRelease?.cancel()
        guard press != nil else { return }
        withAnimation(reduceMotion ? nil : Motion.lens) {
            press = nil
            lean = .zero
            stretch = 0
        }
    }

    private func setHovered(_ index: Int?) {
        guard hoveredIndex != index else { return }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) { hoveredIndex = index }
    }

    private func commitSelection(at index: Int) {
        guard options.indices.contains(index), options[index].isEnabled else { return }
        let chosen = options[index].value
        if selection != chosen { selection = chosen }
    }

    private func nearestEnabledIndex(toX x: CGFloat) -> Int? {
        orderedFrames
            .filter { options[$0.index].isEnabled }
            .min { abs($0.frame.midX - x) < abs($1.frame.midX - x) }?
            .index
    }
}

private struct SegmentFrameMapKey: PreferenceKey {
    static let defaultValue: [Int: CGRect] = [:]
    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

extension View {
    /// Uses native Liquid Glass when both the SDK and runtime support it.
    @ViewBuilder func nativeGlassButton(prominent: Bool = false) -> some View {
        #if compiler(>=6.2) && canImport(SwiftUI, _version: 7)
        if #available(macOS 26.0, *) {
            if prominent {
                buttonStyle(.glassProminent)
                    .buttonBorderShape(.capsule)
            } else {
                buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
            }
        } else {
            borderedButton(prominent: prominent)
        }
        #else
        borderedButton(prominent: prominent)
        #endif
    }

    @ViewBuilder private func borderedButton(prominent: Bool) -> some View {
        if prominent {
            buttonStyle(.borderedProminent)
        } else {
            buttonStyle(.bordered)
        }
    }
}
