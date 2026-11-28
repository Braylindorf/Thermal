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
    /// Expanding or collapsing sections (`Fans & Sensors`, `All sensors`). Bounded ease-out
    /// avoids a long spring tail on Liquid Glass transitions.
    static let expand: Animation = .easeOut(duration: 0.22)
    /// Navigating between the main panel and Settings.
    static let page: Animation = .easeOut(duration: 0.20)
    /// Inline control state transitions (chevrons, mode swaps, presets).
    static let control: Animation = .spring(duration: 0.22, bounce: 0.0)
    /// Tactile segmented lens glide.
    static let lens: Animation = .spring(duration: 0.26, bounce: 0.08)
}

/// Batches sibling floating Liquid Glass modules into a single container pass on macOS 26+
/// without merging separate cards together (`spacing: 0`).
struct ControlCenterGlassGroup<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: 0) {
                content
            }
        } else {
            content
        }
    }
}

/// Control Center-grade Liquid Glass surface: uses `.regular` Liquid Glass on macOS 26+ so
/// behind-window text melts into a smooth blur (matching Control Center instead of letting
/// sharp text bleed through), deepens Dark Mode with an obsidian smoked backing so it never
/// looks milky grey, adds a crisp diagonal Fresnel specular rim highlight, and uses
/// `.glassEffectTransition(.identity)` so expanding modules never enter the inverted-refraction
/// materialize shader or snap after settling.
struct ControlCenterGlassModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    var tint: Color? = nil
    var includeBaseScrim: Bool = true
    var interactive: Bool = false

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var baseScrim: Color {
        if contrast == .increased || reduceTransparency {
            return colorScheme == .dark ? Color(white: 0.08, opacity: 0.82) : Color(white: 0.96, opacity: 0.86)
        }
        return colorScheme == .dark ? Color.black.opacity(0.44) : Color.white.opacity(0.16)
    }

    private var specularRim: LinearGradient {
        let dark = colorScheme == .dark
        if contrast == .increased {
            return LinearGradient(
                colors: [Color.primary.opacity(0.55), Color.primary.opacity(0.55)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
        return LinearGradient(
            colors: dark
                ? [Color.white.opacity(0.38), Color.white.opacity(0.08), Color.white.opacity(0.24)]
                : [Color.white.opacity(0.8), Color.white.opacity(0.25), Color.white.opacity(0.5)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            let glass: Glass = interactive ? .regular.interactive() : .regular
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
                .glassEffect(glass, in: shape)
                .glassEffectTransition(.identity)
                .overlay {
                    shape.strokeBorder(specularRim, lineWidth: contrast == .increased ? 1 : 0.5)
                        .allowsHitTesting(false)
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
                    shape.strokeBorder(specularRim, lineWidth: contrast == .increased ? 1 : 0.5)
                        .allowsHitTesting(false)
                }
                .shadow(color: .black.opacity(0.22), radius: 14, y: 6)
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
