import AppKit
import SwiftUI

/// The few shared values the panel is built from.
enum Theme {
    static let panelWidth: CGFloat = 340
    static let outerPadding: CGFloat = 14
    static let sectionSpacing: CGFloat = 12
    /// Transparent air gap between floating Control Center-style Liquid Glass modules.
    static let moduleSpacing: CGFloat = 10
    /// Corner radius of floating glass modules (fan cards, temperatures, settings groups).
    static let moduleRadius: CGFloat = 22
    /// Corner radius of floating preset glass tiles.
    static let tileRadius: CGFloat = 20
    /// Height of the floating title capsule and circular icon buttons in the header row.
    static let headerHeight: CGFloat = 40
    /// Inner padding of a floating glass module.
    static let modulePadding: CGFloat = 14
    static let cardRadius: CGFloat = 12
    static let innerRadius: CGFloat = 8
    static let cardPadding: CGFloat = 12
    /// The corner macOS gives its own popovers and menu bar dropdowns.
    static let panelRadius: CGFloat = 22
    /// The band that holds either the range bar or the speed slider, so a fan card keeps its
    /// height when a preset switches it between Auto and Custom.
    static let speedBandHeight: CGFloat = 20
    /// One option of a capsule segmented control, and the track's inset around the lens.
    static let pillSegmentHeight: CGFloat = 22
    static let pillInset: CGFloat = 2
}

/// Unified native macOS motion timings shared across the panel.
enum Motion {
    /// Expanding the `Fans & Sensors` or `All sensors` section.
    static let expand: Animation = .spring(duration: 0.42, bounce: 0.12)
    /// Collapsing the `Fans & Sensors` section cleanly without a long spring tail.
    static let collapse: Animation = .spring(duration: 0.28, bounce: 0)
    /// Navigating between the main panel and Settings.
    static let page: Animation = .spring(duration: 0.36, bounce: 0.08)
    /// Inline control state transitions (chevrons, mode swaps, presets).
    static let control: Animation = .spring(duration: 0.26, bounce: 0.1)
    /// Tactile segmented lens glide, with the small overshoot of the system's own lens.
    static let lens: Animation = .spring(duration: 0.34, bounce: 0.26)
    /// Glass swelling under the pointer as a button goes down.
    static let press: Animation = .spring(duration: 0.2, bounce: 0.18)
    /// Glass settling back with a soft wobble when the button is let go.
    static let release: Animation = .spring(duration: 0.5, bounce: 0.42)
    /// The pointer sheen fading in and out on hover.
    static let hover: Animation = .easeOut(duration: 0.18)
    /// Live readouts rolling to a new value.
    static let readout: Animation = .smooth(duration: 0.4)
}

private struct GlassRevealAlphaKey: EnvironmentKey {
    static let defaultValue: CGFloat = 1
}

private struct DetailsRevealProgressKey: EnvironmentKey {
    static let defaultValue: CGFloat = 1
}

extension EnvironmentValues {
    /// Live 0...1 reveal alpha fed directly to `NSGlassEffectView.alphaValue` during smooth
    /// expand/collapse animations so the glass, specular rim, scrim, and content fade in lockstep.
    /// Nested reveals multiply into it, so a card fading in inside a page that is fading in
    /// never shows brighter glass than its page.
    var glassRevealAlpha: CGFloat {
        get { self[GlassRevealAlphaKey.self] }
        set { self[GlassRevealAlphaKey.self] = newValue }
    }

    /// Raw 0...1 progress of the `Fans & Sensors` reveal, read by each module so they can
    /// cascade in one after another rather than appearing as one rigid block.
    var detailsRevealProgress: CGFloat {
        get { self[DetailsRevealProgressKey.self] }
        set { self[DetailsRevealProgressKey.self] = newValue }
    }
}

/// Fades a group of glass modules in or out together: glass, rim, scrim and content share one
/// alpha, and the group glides a few points along `slide`. Used as an animatable transition
/// (`progress` 0 = gone, 1 = in place) for page pushes and section reveals.
struct GlassRevealModifier: ViewModifier, Animatable {
    var progress: CGFloat
    var slide: CGSize = .zero

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        let clamped = min(max(progress, 0), 1)
        content
            .transformEnvironment(\.glassRevealAlpha) { $0 *= clamped }
            .opacity(clamped)
            .offset(x: (1 - progress) * slide.width, y: (1 - progress) * slide.height)
    }
}

extension AnyTransition {
    /// Slides a page of glass modules a short way in from (and back out to) `edge`, fading the
    /// native glass in lockstep with its content.
    static func glassPage(from edge: HorizontalEdge, reduceMotion: Bool) -> AnyTransition {
        let distance: CGFloat = reduceMotion ? 0 : (edge == .leading ? -28 : 28)
        return .modifier(
            active: GlassRevealModifier(progress: 0, slide: CGSize(width: distance, height: 0)),
            identity: GlassRevealModifier(progress: 1, slide: CGSize(width: distance, height: 0))
        )
    }
}

/// Places one module in the `Fans & Sensors` cascade: later modules start a beat after earlier
/// ones on the way in, and leave first on the way out.
private struct DetailsStageModifier: ViewModifier {
    let stage: Int
    @Environment(\.detailsRevealProgress) private var progress
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let delay = min(CGFloat(stage) * 0.1, 0.3)
        let local = reduceMotion ? progress : (progress - delay) / 0.7
        content.modifier(GlassRevealModifier(
            progress: min(local, 1.04),
            slide: CGSize(width: 0, height: reduceMotion ? 0 : -14)
        ))
    }
}

extension View {
    /// Joins the `Fans & Sensors` cascade at position `stage` (0 = first in).
    func detailsStage(_ stage: Int) -> some View {
        modifier(DetailsStageModifier(stage: stage))
    }
}

/// Control Center-grade clear Liquid Glass surface.
///
/// - Interactive controls (presets, circular icon buttons, pills) use SwiftUI's native
///   `.glassEffect(.clear.interactive(), in: shape)` directly for macOS 26+ pointer lensing.
/// - Non-interactive floating cards (fan cards, temperatures, notices, settings groups) are
///   backed by AppKit's `NSGlassEffectView(style: .clear)` directly (outside any
///   `GlassEffectContainer`) with the smoked legibility backing placed inside `contentView`
///   beneath the glass specular rim. That keeps the exact `.clear` refraction from frame 0
///   onward with zero shader-switch snap and lets `alphaValue` animate smoothly at 120 Hz.
struct ControlCenterGlassModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    var fixedCornerRadius: CGFloat? = nil
    var tint: Color? = nil
    var includeBaseScrim: Bool = true
    var interactive: Bool = false

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.glassRevealAlpha) private var glassRevealAlpha

    private var baseScrim: Color {
        if contrast == .increased || reduceTransparency {
            return colorScheme == .dark ? Color(white: 0.08, opacity: 0.84) : Color(white: 0.96, opacity: 0.88)
        }
        return colorScheme == .dark ? Color.black.opacity(0.56) : Color.white.opacity(0.62)
    }

    private var baseScrimNSColor: NSColor? {
        guard includeBaseScrim else { return nil }
        if contrast == .increased || reduceTransparency {
            return colorScheme == .dark
                ? NSColor(white: 0.08, alpha: 0.84)
                : NSColor(white: 0.96, alpha: 0.88)
        }
        return colorScheme == .dark
            ? NSColor.black.withAlphaComponent(0.56)
            : NSColor.white.withAlphaComponent(0.62)
    }

    func body(content: Content) -> some View {
        let useRegular = contrast == .increased || reduceTransparency
        if #available(macOS 26.0, *) {
            if interactive {
                let base: Glass = useRegular ? .regular : .clear
                content
                    .background {
                        ZStack {
                            if includeBaseScrim {
                                shape.fill(baseScrim)
                            }
                            if let tint {
                                shape.fill(tint)
                            }
                        }
                    }
                    .clipShape(shape)
                    .glassEffect(base.interactive(), in: shape)
                    .overlay {
                        if contrast == .increased {
                            shape.strokeBorder(Color.primary.opacity(0.5), lineWidth: 1)
                        }
                    }
            } else {
                content
                    .clipShape(shape)
                    .background {
                        NativeClearGlassBackdrop(
                            cornerRadius: fixedCornerRadius,
                            style: useRegular ? .regular : .clear,
                            baseScrim: baseScrimNSColor,
                            tintColor: tint.map { NSColor($0) },
                            alpha: glassRevealAlpha
                        )
                    }
                    .overlay {
                        if contrast == .increased {
                            shape.strokeBorder(Color.primary.opacity(0.5), lineWidth: 1)
                        }
                    }
            }
        } else {
            content
                .background {
                    LegacyGlassSurface()
                        .overlay {
                            ZStack {
                                if includeBaseScrim {
                                    shape.fill(colorScheme == .dark ? Color.black.opacity(0.28) : Color.white.opacity(0.32))
                                }
                                if let tint {
                                    shape.fill(tint)
                                }
                            }
                        }
                        .clipShape(shape)
                }
                .overlay {
                    shape.strokeBorder(
                        Color.primary.opacity(contrast == .increased ? 0.5 : (colorScheme == .dark ? 0.16 : 0.1)),
                        lineWidth: contrast == .increased ? 1 : 0.5
                    )
                }
                .shadow(color: .black.opacity(0.22), radius: 14, y: 6)
        }
    }
}

@available(macOS 26.0, *)
private struct NativeClearGlassBackdrop: NSViewRepresentable {
    let cornerRadius: CGFloat?
    let style: NSGlassEffectView.Style
    let baseScrim: NSColor?
    let tintColor: NSColor?
    let alpha: CGFloat

    func makeNSView(context: Context) -> AutoRadiusGlassEffectView {
        let view = AutoRadiusGlassEffectView()
        view.style = style
        view.fixedCornerRadius = cornerRadius
        view.updateScrim(base: baseScrim, tint: tintColor)
        view.alphaValue = alpha
        return view
    }

    func updateNSView(_ nsView: AutoRadiusGlassEffectView, context: Context) {
        if nsView.style != style { nsView.style = style }
        if nsView.fixedCornerRadius != cornerRadius {
            nsView.fixedCornerRadius = cornerRadius
            nsView.updateCornerRadius()
        }
        nsView.updateScrim(base: baseScrim, tint: tintColor)
        if abs(nsView.alphaValue - alpha) > 0.0005 {
            nsView.alphaValue = alpha
        }
    }
}

/// Standalone `NSGlassEffectView` with its smoked legibility backing inside `contentView`
/// (so macOS draws the bright Fresnel specular rim on top of the scrim) and passthrough
/// hit-testing so SwiftUI controls above it receive all pointer events directly.
@available(macOS 26.0, *)
private final class AutoRadiusGlassEffectView: NSGlassEffectView {
    var fixedCornerRadius: CGFloat?
    private let scrimHost = NSView()
    private let tintLayer = CALayer()
    private var storedBase: NSColor?
    private var storedTint: NSColor?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        scrimHost.wantsLayer = true
        scrimHost.layer?.masksToBounds = true
        scrimHost.layer?.cornerCurve = .continuous
        scrimHost.layer?.addSublayer(tintLayer)
        tintLayer.cornerCurve = .continuous
        scrimHost.autoresizingMask = [.width, .height]
        contentView = scrimHost
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        updateCornerRadius()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tintLayer.frame = scrimHost.bounds
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    func updateCornerRadius() {
        let radius = fixedCornerRadius ?? (min(bounds.width, bounds.height) / 2)
        if abs(cornerRadius - radius) > 0.25 {
            cornerRadius = radius
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        scrimHost.layer?.cornerRadius = radius
        tintLayer.cornerRadius = radius
        CATransaction.commit()
    }

    func updateScrim(base: NSColor?, tint: NSColor?) {
        guard storedBase != base || storedTint != tint else { return }
        storedBase = base
        storedTint = tint
        applyColors()
    }

    private func applyColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            scrimHost.layer?.backgroundColor = storedBase?.cgColor
            tintLayer.backgroundColor = storedTint?.cgColor
            CATransaction.commit()
        }
    }
}

private struct LegacyGlassSurface: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

/// A quiet inset well inside a glass module, used for nested elements such as the scrolling
/// sensor list or the small Demo badge. Plain translucent fill with no outline except under
/// Increase Contrast or when explicitly tinted.
struct CardBackground: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    var radius: CGFloat = Theme.cardRadius
    var tint: Color? = nil

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let increased = contrast == .increased
        content
            .background {
                let neutralOpacity = increased ? 0.12 : (colorScheme == .dark ? 0.08 : 0.055)
                shape.fill(tint.map { $0.opacity(0.16) } ?? Color.primary.opacity(neutralOpacity))
            }
            .overlay {
                if increased || tint != nil {
                    shape.strokeBorder(
                        (tint ?? Color.primary).opacity(increased ? 0.45 : 0.25),
                        lineWidth: increased ? 1 : 0.5
                    )
                }
            }
    }
}

/// Supporting text: section headers, units, captions. High enough contrast to stay razor-sharp
/// on smoked clear Liquid Glass over busy or bright backdrops, matching Control Center subtitles.
struct SupportingStyle: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> some ShapeStyle {
        Color.primary.opacity(environment.colorSchemeContrast == .increased ? 0.95 : 0.84)
    }
}

extension ShapeStyle where Self == SupportingStyle {
    static var supporting: SupportingStyle { SupportingStyle() }
}

extension View {
    func controlCenterGlass(
        cornerRadius: CGFloat = Theme.moduleRadius,
        tint: Color? = nil,
        includeBaseScrim: Bool = true,
        interactive: Bool = false
    ) -> some View {
        modifier(ControlCenterGlassModifier(
            shape: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous),
            fixedCornerRadius: cornerRadius,
            tint: tint,
            includeBaseScrim: includeBaseScrim,
            interactive: interactive
        ))
    }

    func controlCenterCapsuleGlass(
        tint: Color? = nil,
        includeBaseScrim: Bool = true,
        interactive: Bool = false
    ) -> some View {
        modifier(ControlCenterGlassModifier(
            shape: Capsule(),
            fixedCornerRadius: nil,
            tint: tint,
            includeBaseScrim: includeBaseScrim,
            interactive: interactive
        ))
    }

    func controlCenterCircleGlass(
        tint: Color? = nil,
        includeBaseScrim: Bool = true,
        interactive: Bool = false
    ) -> some View {
        modifier(ControlCenterGlassModifier(
            shape: Circle(),
            fixedCornerRadius: nil,
            tint: tint,
            includeBaseScrim: includeBaseScrim,
            interactive: interactive
        ))
    }

    func card(radius: CGFloat = Theme.cardRadius, tint: Color? = nil) -> some View {
        modifier(CardBackground(radius: radius, tint: tint))
    }
}

/// Section header: small, secondary, with an optional trailing accessory.
struct SectionHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.body.weight(.semibold))
                .foregroundStyle(.supporting)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            trailing
        }
    }
}

extension SectionHeader where Trailing == EmptyView {
    init(title: String) {
        self.title = title
        self.trailing = EmptyView()
    }
}

/// Temperature emphasis that never relies on colour alone.
enum HeatLevel {
    case normal, warm, hot

    init(celsius: Double) {
        if celsius >= 90 { self = .hot } else if celsius >= 80 { self = .warm } else { self = .normal }
    }

    var color: Color {
        switch self {
        case .normal: return .primary
        case .warm: return .orange
        case .hot: return .red
        }
    }

    var symbol: String? {
        switch self {
        case .normal: return nil
        case .warm: return "thermometer.medium"
        case .hot: return "exclamationmark.triangle.fill"
        }
    }

    var spoken: String? {
        switch self {
        case .normal: return nil
        case .warm: return "warm"
        case .hot: return "hot"
        }
    }
}
