import AppKit
import Observation
import SwiftUI
import FanControlCore

/// The menu bar item and the glass panel it opens.
///
/// AppKit directly rather than SwiftUI's `MenuBarExtra`, so the panel can use the system's
/// Liquid Glass material, keep its top edge pinned under the menu bar as its content changes
/// height, and so the menu bar item can hold a fixed width while its readout changes.
@MainActor
final class StatusItemController: NSObject {
    private let model: AppModel
    private let statusItem: NSStatusItem
    private lazy var panel = GlassPanel(rootView: PanelView(model: model))

    private var clickMonitor: Any?
    private var resignObserver: NSObjectProtocol?
    /// When the panel last closed itself; a click on the item that closed it shouldn't reopen it.
    private var lastAutoClose: TimeInterval = 0

    private var renderedLabel: MenuBarImage.Key?
    /// The widest the readout has needed for the current readout and unit. The item never
    /// gets narrower than this, so a reading that drops a digit doesn't slide the glyph.
    private var textFloor: CGFloat = 0

    init(model: AppModel) {
        self.model = model
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(toggle(_:))
            button.sendAction(on: [.leftMouseDown, .rightMouseDown])
            button.imagePosition = .imageOnly
            button.setAccessibilityLabel("Mac Fan Control")
        }
        observeLabel()
    }

    // MARK: Menu bar item

    /// Re-renders the item whenever what it shows changes. Reads only `menuBarStatus` and the
    /// readout setting, so ordinary polling doesn't touch the menu bar.
    private func observeLabel() {
        withObservationTracking {
            renderLabel()
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeLabel() }
        }
    }

    private func renderLabel() {
        let status = model.menuBarStatus
        let settings = model.settings
        let key = MenuBarImage.Key(manual: status.manual, text: status.text, readout: settings.readout, unit: settings.unit)
        guard key != renderedLabel, let button = statusItem.button else { return }
        if key.readout != renderedLabel?.readout || key.unit != renderedLabel?.unit { textFloor = 0 }
        renderedLabel = key
        let (image, textWidth) = MenuBarImage.make(key, textFloor: textFloor, thickness: NSStatusBar.system.thickness)
        textFloor = textWidth
        button.image = image
        statusItem.length = image.size.width
        button.setAccessibilityValue(status.spoken)
    }

    // MARK: Panel

    @objc private func toggle(_ sender: Any?) {
        if panel.isVisible {
            close()
        } else if ProcessInfo.processInfo.systemUptime - lastAutoClose > 0.25 {
            open()
        }
    }

    private func open() {
        guard let button = statusItem.button, let buttonWindow = button.window else { return }
        let itemFrame = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let screen = buttonWindow.screen ?? NSScreen.main
        panel.show(below: itemFrame, on: screen)
        button.highlight(true)
        model.setPanelOpen(true)

        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.close(auto: true) }
        }
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: panel, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.close(auto: true) }
        }
        panel.onCancel = { [weak self] in self?.close() }
    }

    private func close(auto: Bool = false) {
        guard panel.isVisible else { return }
        if auto { lastAutoClose = ProcessInfo.processInfo.systemUptime }
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = nil
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        resignObserver = nil
        panel.orderOut(nil)
        statusItem.button?.highlight(false)
        model.setPanelOpen(false)
    }
}

/// A borderless panel whose whole surface is the system glass material. Its height follows
/// the SwiftUI content through Auto Layout, in the same pass as the content, with the top
/// edge held still.
final class GlassPanel: NSPanel {
    static let gap: CGFloat = 6
    static let screenMargin: CGFloat = 8

    var onCancel: (() -> Void)?
    /// The y of the top edge while open. Every resize keeps it.
    private var pinnedTop: CGFloat?

    init<Content: View>(rootView: Content) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: Theme.panelWidth, height: 200),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        isOpaque = false
        backgroundColor = .clear
        // The glass draws its own edge and shadow; a window shadow would trace the
        // rectangular frame behind the rounded corners.
        hasShadow = false
        level = .popUpMenu
        isFloatingPanel = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        animationBehavior = .utilityWindow
        collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary, .moveToActiveSpace]

        let hosting = NSHostingView(rootView: rootView)
        hosting.translatesAutoresizingMaskIntoConstraints = false
        contentView = Self.glassSurface(around: hosting)
    }

    /// Liquid Glass on macOS 26 and later; the popover material before that.
    private static func glassSurface(around content: NSView) -> NSView {
        let radius = Theme.panelRadius
        let surface: NSView
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.cornerRadius = radius
            let holder = NSView()
            holder.translatesAutoresizingMaskIntoConstraints = false
            holder.addSubview(content)
            pin(content, to: holder)
            glass.contentView = holder
            surface = glass
        } else {
            let effect = NSVisualEffectView()
            effect.material = .popover
            effect.blendingMode = .behindWindow
            effect.state = .active
            effect.wantsLayer = true
            effect.layer?.cornerRadius = radius
            effect.layer?.cornerCurve = .continuous
            effect.layer?.masksToBounds = true
            effect.addSubview(content)
            pin(content, to: effect)
            surface = effect
        }
        let root = NSView()
        surface.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(surface)
        pin(surface, to: root)
        return root
    }

    private static func pin(_ view: NSView, to container: NSView) {
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            view.topAnchor.constraint(equalTo: container.topAnchor),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// Opens under the menu bar item, left edges aligned, kept on screen.
    func show(below itemFrame: NSRect, on screen: NSScreen?) {
        contentView?.layoutSubtreeIfNeeded()
        let size = contentView?.fittingSize ?? frame.size
        let top = itemFrame.minY - Self.gap
        var x = itemFrame.minX
        if let visible = screen?.visibleFrame {
            x = min(max(x, visible.minX + Self.screenMargin), visible.maxX - Self.screenMargin - size.width)
        }
        pinnedTop = top
        setFrame(NSRect(x: x, y: top - size.height, width: size.width, height: size.height), display: false)
        makeKeyAndOrderFront(nil)
    }

    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        var rect = frameRect
        if let pinnedTop { rect.origin.y = pinnedTop - rect.height }
        super.setFrame(rect, display: flag)
    }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}

/// Draws the menu bar item as one template image of fixed width, so neither the glyph nor
/// the digits move as the readout changes, and the menu bar tints it like any system item.
enum MenuBarImage {
    struct Key: Equatable {
        var manual: Bool
        var text: String?
        var readout: MenuBarReadout
        var unit: TemperatureUnit
    }

    private static let padding: CGFloat = 4
    private static let spacing: CGFloat = 4

    /// Returns the image and the text width it reserved, which the caller passes back as
    /// `textFloor` next time so the item only ever grows while the readout stays the same.
    static func make(_ key: Key, textFloor: CGFloat, thickness: CGFloat) -> (NSImage, CGFloat) {
        let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: NSFont.systemFontSize + 1, weight: .regular)
        func symbol(_ name: String) -> NSImage? {
            NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(symbolConfig)
        }
        let glyph = symbol(key.manual ? "fan.fill" : "fan")
        // Both glyphs share one box, so filling the fan in doesn't shift anything.
        let glyphBox = NSSize(
            width: ceil(max(symbol("fan")?.size.width ?? 16, symbol("fan.fill")?.size.width ?? 16)),
            height: thickness
        )

        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.black]
        let textWidth: CGFloat
        if let text = key.text {
            let actual = ceil(NSAttributedString(string: text, attributes: attributes).size().width)
            textWidth = max(actual, textFloor, reservedWidth(for: key.readout, unit: key.unit, attributes: attributes))
        } else {
            textWidth = 0
        }
        let width = ceil(padding + glyphBox.width + (textWidth > 0 ? spacing + textWidth : 0) + padding)
        let size = NSSize(width: width, height: thickness)

        let image = NSImage(size: size, flipped: false) { rect in
            if let glyph {
                let s = glyph.size
                glyph.draw(in: NSRect(
                    x: padding + (glyphBox.width - s.width) / 2,
                    y: (rect.height - s.height) / 2,
                    width: s.width, height: s.height
                ))
            }
            if let text = key.text {
                let string = NSAttributedString(string: text, attributes: attributes)
                let textSize = string.size()
                string.draw(at: NSPoint(
                    x: padding + glyphBox.width + spacing,
                    y: (rect.height - textSize.height) / 2
                ))
            }
            return true
        }
        image.isTemplate = true
        return (image, textWidth)
    }

    /// The usual widest text for this readout, so ordinary changes never resize the item:
    /// two-digit temperatures in Celsius, three in Fahrenheit, and the wider of "850" and
    /// "2.1k" for fan speed. Anything wider (100 °C and up) grows it via the floor.
    private static func reservedWidth(for readout: MenuBarReadout, unit: TemperatureUnit, attributes: [NSAttributedString.Key: Any]) -> CGFloat {
        func width(_ s: String) -> CGFloat { NSAttributedString(string: s, attributes: attributes).size().width }
        var parts: [String] = []
        if readout.showsTemperature { parts.append(unit == .celsius ? "00°" : "000°") }
        if readout.showsFanSpeed { parts.append(width("000") > width("0.0k") ? "000" : "0.0k") }
        return ceil(width(parts.joined(separator: " ")))
    }
}
