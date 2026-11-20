import SwiftUI

/// The few shared values the panel is built from.
enum Theme {
    static let panelWidth: CGFloat = 340
    static let outerPadding: CGFloat = 14
    static let sectionSpacing: CGFloat = 12
    static let cardRadius: CGFloat = 10
    static let innerRadius: CGFloat = 7
    static let cardPadding: CGFloat = 12
    /// The panel's own corner: a card's corner plus the gap around it, so the two nest.
    static let panelRadius: CGFloat = cardRadius + outerPadding
    /// The band that holds either the range bar or the speed slider, so a fan card keeps its
    /// height when a preset switches it between Auto and Custom.
    static let speedBandHeight: CGFloat = 20
}

/// A quiet rounded module, like the ones in Control Center. Stronger under Increase Contrast.
struct CardBackground: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast
    var radius: CGFloat = Theme.cardRadius
    var tint: Color? = nil

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background {
                shape.fill(tint.map { $0.opacity(0.14) } ?? Color.primary.opacity(contrast == .increased ? 0.09 : 0.05))
            }
            .overlay {
                shape.strokeBorder(
                    (tint ?? Color.primary).opacity(contrast == .increased ? 0.45 : (tint == nil ? 0.06 : 0.25)),
                    lineWidth: contrast == .increased ? 1 : 0.5
                )
            }
    }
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
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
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
