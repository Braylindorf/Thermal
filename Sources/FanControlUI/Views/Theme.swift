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

/// Control Center-grade Liquid Glass surface: uses the crystal-clear `.clear` variant on
/// macOS 26+ so backdrop color, optical lensing, and luminous specular rims stay vivid
/// instead of milky, while stepping up to `.regular` under Increase Contrast or Reduce
/// Transparency. Falls back to an active behind-window `NSVisualEffectView` on macOS 14-15.
struct ControlCenterGlassModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    var tint: Color? = nil
    var interactive: Bool = false

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            let useRegular = contrast == .increased || reduceTransparency
            let base: Glass = useRegular ? .regular : .clear
            let tinted = tint.map { base.tint($0) } ?? base
            let glass = interactive ? tinted.interactive() : tinted
            content
                .clipShape(shape)
                .glassEffect(glass, in: shape)
                .overlay {
                    if contrast == .increased {
                        shape.strokeBorder(Color.primary.opacity(0.45), lineWidth: 1)
                    }
                }
        } else {
            content
                .background {
                    LegacyGlassSurface()
                        .overlay {
                            if let tint { tint.opacity(0.32) }
                        }
                        .clipShape(shape)
                }
                .overlay {
                    shape.strokeBorder(
                        Color.primary.opacity(contrast == .increased ? 0.45 : (colorScheme == .dark ? 0.14 : 0.1)),
                        lineWidth: contrast == .increased ? 1 : 0.5
                    )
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
/// on clear Liquid Glass over busy or bright backdrops, while remaining subtly translucent.
struct SupportingStyle: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> some ShapeStyle {
        Color.primary.opacity(environment.colorSchemeContrast == .increased ? 0.92 : 0.78)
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
            tint: tint,
            interactive: interactive
        ))
    }

    func controlCenterCapsuleGlass(tint: Color? = nil, interactive: Bool = false) -> some View {
        modifier(ControlCenterGlassModifier(shape: Capsule(), tint: tint, interactive: interactive))
    }

    func controlCenterCircleGlass(tint: Color? = nil, interactive: Bool = false) -> some View {
        modifier(ControlCenterGlassModifier(shape: Circle(), tint: tint, interactive: interactive))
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
