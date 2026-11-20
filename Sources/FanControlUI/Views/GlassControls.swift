import SwiftUI

/// A capsule segmented control with one glass lens that slides to the chosen option, the
/// Liquid Glass segmented control: the track is painted on the panel, the lens sits on top
/// of it, the chosen label takes the text colour and the others are muted.
///
/// Everything here is ordinary SwiftUI drawing that only changes when the selection or a
/// press changes, so an open panel costs nothing extra while it sits still.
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

    @Namespace private var lens
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.value) { option in
                let chosen = option.value == selection
                Button {
                    if !chosen { onSelect(option.value) }
                } label: {
                    Text(option.title)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .padding(.horizontal, 12)
                        .frame(minHeight: Theme.pillSegmentHeight)
                        .background {
                            if chosen {
                                GlassLens().matchedGeometryEffect(id: "lens", in: lens)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(GlassSegmentStyle(chosen: chosen))
                .disabled(!option.isEnabled)
                .accessibilityLabel(option.title)
                .accessibilityAddTraits(chosen ? .isSelected : [])
            }
        }
        .padding(Theme.pillInset)
        .background {
            Capsule().fill(Color.primary.opacity(contrast == .increased ? 0.14 : 0.07))
        }
        .overlay {
            if contrast == .increased { Capsule().strokeBorder(Color.primary.opacity(0.4), lineWidth: 1) }
        }
        .fixedSize()
        .animation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.8), value: selection)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }
}

/// The chosen option's lens: real Liquid Glass on macOS 26 and later, a raised capsule
/// (what a native segmented control draws) before that.
private struct GlassLens: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if #available(macOS 26.0, *) {
            Color.clear
                .glassEffect(.regular, in: .capsule)
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.25 : 0.12), radius: 1.5, y: 0.5)
        } else {
            Capsule()
                .fill(colorScheme == .dark ? Color.white.opacity(0.22) : Color.white)
                .shadow(color: .black.opacity(0.15), radius: 1.5, y: 0.5)
        }
    }
}

/// Glass grows when pressed; an option that isn't chosen dims and shrinks like a labelled
/// button. Disabled options are flat and don't press; the control's help says why.
private struct GlassSegmentStyle: ButtonStyle {
    let chosen: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed && isEnabled
        configuration.label
            .foregroundStyle(chosen ? AnyShapeStyle(.primary) : AnyShapeStyle(.supporting))
            .opacity(isEnabled ? (pressed && !chosen ? 0.7 : 1) : 0.4)
            .scaleEffect(reduceMotion || !pressed ? 1 : (chosen ? 1.06 : 0.97))
            .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.7), value: pressed)
    }
}

extension View {
    /// A capsule Liquid Glass button (macOS 26 and later), or a bordered capsule before that.
    @ViewBuilder func glassCapsuleButton() -> some View {
        if #available(macOS 26.0, *) {
            buttonStyle(.glass).buttonBorderShape(.capsule)
        } else {
            buttonStyle(.bordered).buttonBorderShape(.capsule)
        }
    }
}
