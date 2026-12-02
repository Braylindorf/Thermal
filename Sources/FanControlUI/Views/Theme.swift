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

/// Native Apple Liquid Glass surface.
///
/// - Interactive controls (presets, circular icon buttons, pills) use SwiftUI's native
///   `.glassEffect(.regular.interactive(), in: shape)`.
/// - Non-interactive floating cards (fan cards, temperatures, notices, settings groups) use
///   AppKit's native `NSGlassEffectView(style: .regular)` so `alphaValue` animates smoothly
///   at 120 Hz during expand/collapse and page transitions without any custom scrims.
struct ControlCenterGlassModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    var fixedCornerRadius: CGFloat? = nil
    var tint: Color? = nil
    var interactive: Bool = false

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.glassRevealAlpha) private var glassRevealAlpha

    func body(content: Content) -> some View {
        // SwiftUI's framework version 7 starts with the macOS 26 SDK.
        #if compiler(>=6.2) && canImport(SwiftUI, _version: 7)
        if #available(macOS 26.0, *) {
            if interactive {
                let glass: Glass = tint.map { Glass.regular.tint($0) } ?? .regular
                content
                    .clipShape(shape)
                    .glassEffect(glass.interactive(), in: shape)
                    .overlay {
                        if contrast == .increased {
                            shape.strokeBorder(Color.primary.opacity(0.5), lineWidth: 1)
                        }
                    }
            } else {
                content
                    .clipShape(shape)
                    .background {
                        NativeGlassBackdrop(
                            cornerRadius: fixedCornerRadius,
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
            legacySurface(content: content)
        }
        #else
        legacySurface(content: content)
        #endif
    }

    private func legacySurface(content: Content) -> some View {
        content
            .background {
                LegacyGlassSurface()
                    .overlay {
                        if let tint {
                            shape.fill(tint)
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

#if compiler(>=6.2) && canImport(SwiftUI, _version: 7)
@available(macOS 26.0, *)
private struct NativeGlassBackdrop: NSViewRepresentable {
    let cornerRadius: CGFloat?
    let tintColor: NSColor?
    let alpha: CGFloat

    func makeNSView(context: Context) -> AutoRadiusGlassEffectView {
        let view = AutoRadiusGlassEffectView()
        view.style = .regular
        view.fixedCornerRadius = cornerRadius
        view.tintColor = tintColor
        view.alphaValue = alpha
        return view
    }

    func updateNSView(_ nsView: AutoRadiusGlassEffectView, context: Context) {
        if nsView.style != .regular { nsView.style = .regular }
        if nsView.fixedCornerRadius != cornerRadius {
            nsView.fixedCornerRadius = cornerRadius
            nsView.updateCornerRadius()
        }
        if nsView.tintColor != tintColor {
            nsView.tintColor = tintColor
        }
        if abs(nsView.alphaValue - alpha) > 0.0005 {
            nsView.alphaValue = alpha
        }
    }
}

/// Standalone `NSGlassEffectView` with automatic capsule/fixed corner radius and passthrough
/// hit-testing so SwiftUI controls above it receive all pointer events directly.
@available(macOS 26.0, *)
private final class AutoRadiusGlassEffectView: NSGlassEffectView {
    var fixedCornerRadius: CGFloat?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        updateCornerRadius()
    }

    func updateCornerRadius() {
        let radius = fixedCornerRadius ?? (min(bounds.width, bounds.height) / 2)
        if abs(cornerRadius - radius) > 0.25 {
            cornerRadius = radius
        }
    }
}
#endif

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

/// Supporting text: section headers, units, captions. Uses native `.secondary` vibrancy
/// on Apple's adaptive Liquid Glass and steps up under Increase Contrast.
struct SupportingStyle: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> some ShapeStyle {
        if environment.colorSchemeContrast == .increased {
            return AnyShapeStyle(Color.primary.opacity(0.92))
        }
        return AnyShapeStyle(Color.secondary)
    }
}

extension ShapeStyle where Self == SupportingStyle {
    static var supporting: SupportingStyle { SupportingStyle() }
}

extension View {
    func controlCenterGlass(
        cornerRadius: CGFloat = Theme.moduleRadius,
        tint: Color? = nil,
        interactive: Bool = false
    ) -> some View {
        modifier(ControlCenterGlassModifier(
            shape: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous),
            fixedCornerRadius: cornerRadius,
            tint: tint,
            interactive: interactive
        ))
    }

    func controlCenterCapsuleGlass(
        tint: Color? = nil,
        interactive: Bool = false
    ) -> some View {
        modifier(ControlCenterGlassModifier(
            shape: Capsule(),
            fixedCornerRadius: nil,
            tint: tint,
            interactive: interactive
        ))
    }

    func controlCenterCircleGlass(
        tint: Color? = nil,
        interactive: Bool = false
    ) -> some View {
        modifier(ControlCenterGlassModifier(
            shape: Circle(),
            fixedCornerRadius: nil,
            tint: tint,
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
