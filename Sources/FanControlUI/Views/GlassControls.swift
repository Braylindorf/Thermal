import AppKit
import SwiftUI

/// Keep the lift in points so a wide disclosure and a small action feel alike.
/// Only the rendered glass moves. Its layout and hit area stay fixed during a press.
extension View {
    @ViewBuilder func glassPress(_ pressed: Bool, reduceMotion: Bool, legacyScale: CGFloat) -> some View {
        if #available(macOS 26.0, *) {
            let swell = pressed && !reduceMotion
            visualEffect { content, proxy in
                let x = min(6 / max(proxy.size.width, 1), 0.08)
                let y = min(3 / max(proxy.size.height, 1), 0.08)
                return content.scaleEffect(x: swell ? 1 + x : 1, y: swell ? 1 + y : 1)
            }
            .animation(reduceMotion ? nil : (pressed ? Motion.glassPress : Motion.glassRelease), value: pressed)
        } else {
            scaleEffect(pressed && !reduceMotion ? legacyScale : 1)
                .animation(reduceMotion ? nil : Motion.control, value: pressed)
        }
    }
}

private struct PillMetrics {
    let height: CGFloat
    let inset: CGFloat
    let font: Font

    init(_ size: ControlSize) {
        switch size {
        case .mini, .small:
            height = 24
            inset = 10
            font = .system(size: 11.5, weight: .medium)
        case .large, .extraLarge:
            height = Theme.actionPillHeight
            inset = Theme.modulePadding
            font = .callout.weight(.medium)
        default:
            height = 30
            inset = 12
            font = .callout.weight(.medium)
        }
    }
}

struct GlassPillButtonStyle: ButtonStyle {
    var tint: Color? = nil
    var morph: GlassMorph? = nil
    @Environment(\.controlSize) private var size
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let metrics = PillMetrics(size)
        configuration.label
            .font(metrics.font)
            .foregroundStyle(tint == nil ? Color.primary : .white)
            .padding(.horizontal, metrics.inset)
            .frame(minHeight: metrics.height)
            .contentShape(Capsule(style: .circular))
            .controlCenterCapsuleGlass(tint: tint, interactive: true, morph: morph)
            .opacity(isEnabled ? 1 : 0.48)
            .glassPress(configuration.isPressed, reduceMotion: reduceMotion, legacyScale: 0.98)
    }
}

struct ControlCenterIconButtonStyle: ButtonStyle {
    var size: CGFloat = Theme.headerHeight
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.primary)
            .frame(width: size, height: size)
            .contentShape(Circle())
            .controlCenterCircleGlass(interactive: true)
            .glassPress(configuration.isPressed, reduceMotion: reduceMotion, legacyScale: 0.94)
    }
}

/// AppKit draws the track and tracks the pointer. On macOS 27, the tabs role
/// gives the selection its native moving glass lens, including the track edges.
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
    var expandsToFill = false

    var body: some View {
        NativePicker(picker: self)
            .controlSize(expandsToFill ? .extraLarge : .large)
    }

    private struct NativePicker: NSViewRepresentable {
        let picker: PillSegmentedControl

        func makeCoordinator() -> Coordinator { Coordinator(picker) }

        func makeNSView(context: Context) -> NSSegmentedControl {
            context.coordinator.makeControl()
        }

        func updateNSView(_ control: NSSegmentedControl, context: Context) {
            context.coordinator.update(control, from: picker, enabled: context.environment.isEnabled)
        }

        func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSSegmentedControl, context: Context) -> CGSize? {
            var size = nsView.intrinsicContentSize
            if !picker.expandsToFill {
                size.width = max(size.width, context.coordinator.naturalWidth)
            } else if let width = proposal.width, width.isFinite {
                size.width = width
            }
            return size
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        private var picker: PillSegmentedControl
        private(set) var naturalWidth: CGFloat = 0

        init(_ picker: PillSegmentedControl) {
            self.picker = picker
        }

        func makeControl() -> NSSegmentedControl {
            let control = NSSegmentedControl()
            if !picker.expandsToFill { control.controlSize = .large }
            control.trackingMode = .selectOne
            control.target = self
            control.action = #selector(choose(_:))
            #if compiler(>=6.2) && canImport(AppKit, _version: 2600)
            if #available(macOS 26.0, *) { control.borderShape = .capsule }
            #endif
            #if compiler(>=6.4) && canImport(AppKit, _version: 2700)
            if #available(macOS 27.0, *) { control.role = .tabs }
            #endif
            configure(control)
            // A glass host can temporarily report a narrower intrinsic width.
            // Measure the large control before SwiftUI mounts it in the card.
            if !picker.expandsToFill { naturalWidth = control.intrinsicContentSize.width }
            return control
        }

        private func configure(_ control: NSSegmentedControl) {
            control.segmentDistribution = picker.expandsToFill ? .fillEqually : .fill
            control.segmentCount = picker.options.count
            control.setAccessibilityLabel(picker.label)
            control.cell?.setAccessibilityLabel(picker.label)
            for (index, option) in picker.options.enumerated() {
                control.setLabel(option.title, forSegment: index)
                control.setEnabled(option.isEnabled, forSegment: index)
                control.setToolTip(option.accessibilityLabel, forSegment: index)
            }
            // Keep short visible titles such as °C and Temp, and speak their full names.
            if let children = control.cell?.accessibilityChildren(), children.count == picker.options.count {
                for (child, option) in zip(children, picker.options) {
                    (child as? NSAccessibilityProtocol)?.setAccessibilityLabel(option.accessibilityLabel ?? option.title)
                }
            }
        }

        func update(_ control: NSSegmentedControl, from picker: PillSegmentedControl, enabled: Bool) {
            // Refresh the binding on every update, but leave AppKit's live drag
            // alone when only the fan readings have changed.
            let previous = self.picker
            self.picker = picker
            if previous.label != picker.label || previous.options != picker.options
                || previous.expandsToFill != picker.expandsToFill {
                configure(control)
                if previous.expandsToFill != picker.expandsToFill
                    || previous.options.map(\.title) != picker.options.map(\.title) {
                    naturalWidth = picker.expandsToFill ? 0 : control.intrinsicContentSize.width
                }
            }
            if control.isEnabled != enabled { control.isEnabled = enabled }
            syncSelection(control)
        }

        private func syncSelection(_ control: NSSegmentedControl) {
            let value = picker.selection
            let index = picker.options.firstIndex { $0.value == value } ?? -1
            if control.selectedSegment != index { control.selectedSegment = index }
        }

        @objc private func choose(_ sender: NSSegmentedControl) {
            let index = sender.selectedSegment
            guard sender.isEnabled, picker.options.indices.contains(index), picker.options[index].isEnabled else {
                syncSelection(sender)
                return
            }
            let value = picker.options[index].value
            if picker.selection != value { picker.selection = value }
        }
    }
}
