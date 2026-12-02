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

extension View {
    /// Applies Apple's native Liquid Glass button style on macOS 26+, falling back to
    /// standard bordered buttons on earlier macOS versions.
    @ViewBuilder func nativeGlassButton(prominent: Bool = false) -> some View {
        if #available(macOS 26.0, *) {
            if prominent {
                buttonStyle(.glassProminent)
                    .buttonBorderShape(.capsule)
            } else {
                buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
            }
        } else {
            if prominent {
                buttonStyle(.borderedProminent)
            } else {
                buttonStyle(.bordered)
            }
        }
    }
}
