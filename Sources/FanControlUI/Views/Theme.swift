import SwiftUI

/// The few shared values the panel is built from.
enum Theme {
    static let panelWidth: CGFloat = 340
    static let outerPadding: CGFloat = 14
    static let sectionSpacing: CGFloat = 12
    static let cardRadius: CGFloat = 10
    static let innerRadius: CGFloat = 7
    static let cardPadding: CGFloat = 12
    /// The corner macOS gives its own popovers and menu bar dropdowns.
    static let panelRadius: CGFloat = 20
    /// The band that holds either the range bar or the speed slider, so a fan card keeps its
    /// height when a preset switches it between Auto and Custom.
    static let speedBandHeight: CGFloat = 20
    /// One option of a capsule segmented control, and the track's inset around the lens.
    static let pillSegmentHeight: CGFloat = 22
    static let pillInset: CGFloat = 2
}

/// A quiet inset well. The panel is one sheet of glass and its content sits directly on it,
/// the way macOS builds its own menu bar dropdowns; a well is only for the few things that
/// need a container of their own: a callout, a scrolling list, a group of settings. It is a
/// plain fill with no outline (an outline on every box is what made the glass look hazy),
/// except for tinted callouts and under Increase Contrast.
struct CardBackground: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast
    var radius: CGFloat = Theme.cardRadius
    var tint: Color? = nil

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let increased = contrast == .increased
        content
            .background {
                shape.fill(tint.map { $0.opacity(0.14) } ?? Color.primary.opacity(increased ? 0.09 : 0.055))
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

/// Supporting text: section headers, units, captions. The system's secondary style measures
/// about 2.4:1 on this glass over a light backdrop, which is what made the panel hard to
/// read. This measures about 4.8:1 there, and it is still translucent, so the backdrop
/// tints it the way it tints a vibrant label.
struct SupportingStyle: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> some ShapeStyle {
        Color.primary.opacity(environment.colorSchemeContrast == .increased ? 0.9 : 0.74)
    }
}

extension ShapeStyle where Self == SupportingStyle {
    static var supporting: SupportingStyle { SupportingStyle() }
}

extension View {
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
