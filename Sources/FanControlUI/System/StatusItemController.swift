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
    private var usesExpandedInterface = false

    private var clickMonitor: Any?
    private var resignObserver: NSObjectProtocol?
    /// When the panel last closed itself; a click on the item that closed it shouldn't reopen it.
    private var lastAutoClose: TimeInterval = 0

    private var renderedLabel: MenuBarImage.Key?
    private var renderedTextWidth: CGFloat?
    private var renderedSpoken: String?
    /// How much room the readout's text gets: steady through ordinary changes, wider while
    /// a reading needs it, and back to normal once it no longer does.
    private var readoutSlot = ReadoutSlot()
    private var pendingShrink: Task<Void, Never>?

    init(model: AppModel) {
        self.model = model
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        if let button = statusItem.button {
            button.imagePosition = .imageOnly
            button.setAccessibilityLabel("Thermal")
        }
        // AppKit's framework version distinguishes SDKs even when swiftc is newer.
        #if compiler(>=6.4) && canImport(AppKit, _version: 2700)
        if #available(macOS 27.0, *) {
            // The menu bar runs the open/close session itself, so it keeps the item
            // highlighted while the panel is showing and includes it in keyboard navigation.
            // Setting `highlight(true)` on the button no longer draws anything on macOS 27.
            statusItem.expandedInterfaceDelegate = self
            usesExpandedInterface = true
        }
        #endif
        if !usesExpandedInterface, let button = statusItem.button {
            button.target = self
            button.action = #selector(toggle(_:))
            button.sendAction(on: [.leftMouseDown, .rightMouseDown])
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

    /// `force` re-measures even when what's shown hasn't changed, to give back extra width.
    /// The image and the item's length are only replaced when they actually change.
    private func renderLabel(force: Bool = false) {
        let status = model.menuBarStatus
        let settings = model.settings
        guard let button = statusItem.button else { return }
        if status.spoken != renderedSpoken {
            renderedSpoken = status.spoken
            button.setAccessibilityValue(status.spoken)
        }
        let key = MenuBarImage.Key(manual: status.manual, text: status.text, readout: settings.readout, unit: settings.unit)
        guard force || key != renderedLabel else { return }
        if key.readout != renderedLabel?.readout || key.unit != renderedLabel?.unit { readoutSlot.reset() }
        let metrics = MenuBarImage.textMetrics(for: key)
        let textWidth = readoutSlot.width(actual: metrics.actual, reserved: metrics.reserved, now: .now)
        if key != renderedLabel || textWidth != renderedTextWidth {
            let image = MenuBarImage.make(key, textWidth: textWidth, thickness: NSStatusBar.system.thickness)
            button.image = image
        }
        renderedLabel = key
        renderedTextWidth = textWidth

        // The readout may not change again for a while, so come back when the extra width
        // is due to be given up rather than waiting for the next change. Only armed once the
        // text fits again: while it is still too wide, the next change re-renders anyway.
        pendingShrink?.cancel()
        pendingShrink = nil
        if let wait = readoutSlot.timeUntilShrink(now: .now) {
            // The hold runs on while the Mac sleeps, so the wait for its end has to as well.
            let due = ContinuousClock.now + .seconds(wait + 0.1)
            pendingShrink = Task { [weak self] in
                try? await Task.sleep(until: due, clock: .continuous)
                guard !Task.isCancelled else { return }
                self?.renderLabel(force: true)
            }
        }
    }

    // MARK: Panel

    /// Toggles the panel through target/action when expanded sessions are unavailable.
    @objc private func toggle(_ sender: Any?) {
        if panel.isVisible {
            close()
        } else if ProcessInfo.processInfo.systemUptime - lastAutoClose > 0.25 {
            open()
        }
    }

    /// Shows the panel. Called by the menu bar's session on macOS 27, by the item's action
    /// before that, and directly by the demo's open-at-launch hook.
    func open() {
        guard !panel.isVisible, let button = statusItem.button, let buttonWindow = button.window else { return }
        let anchorFrame = Self.anchorFrame(for: button, in: buttonWindow)
        let screen = buttonWindow.screen ?? NSScreen.main
        panel.show(below: anchorFrame, on: screen)
        if !usesExpandedInterface { button.highlight(true) }
        model.setPanelOpen(true)
        let openedAt = ProcessInfo.processInfo.systemUptime

        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            // On macOS 27 the menu bar is another process, so the click that opened the
            // panel reaches this monitor too, just after the session began. Only a click
            // that started after the panel opened closes it, including a second click on
            // the item, which the menu bar leaves to the app.
            guard event.timestamp >= openedAt else { return }
            MainActor.assumeIsolated { self?.close(auto: true) }
        }
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: panel, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.close(auto: true) }
        }
        panel.onCancel = { [weak self] in self?.close() }
    }

    /// Screen rect (top-left origin for `screencapture -R`) and window number of the live glass panel.
    func panelCaptureInfo() -> String? {
        guard panel.isVisible, let screen = panel.screen ?? NSScreen.main else { return nil }
        let glass = panel.glassScreenFrame
        let screenHeight = NSScreen.screens.first?.frame.height ?? screen.frame.height
        let pad: CGFloat = 24
        let x = Int((glass.minX - pad).rounded())
        let y = Int((screenHeight - glass.maxY - pad).rounded())
        let w = Int((glass.width + pad * 2).rounded())
        let h = Int((glass.height + pad * 2).rounded())
        return "PANEL_CAPTURE window=\(panel.windowNumber) rect=\(x),\(y),\(w),\(h)"
    }

    /// Closes the panel. On macOS 27, while the menu bar's session is running, ending the
    /// session is what closes it, so the item's highlight goes away in step with the panel.
    private func close(auto: Bool = false) {
        guard panel.isVisible else { return }
        if auto { lastAutoClose = ProcessInfo.processInfo.systemUptime }
        #if compiler(>=6.4) && canImport(AppKit, _version: 2700)
        if #available(macOS 27.0, *), let session = statusItem.expandedInterfaceSession {
            session.cancel() // the menu bar answers with statusItemDidEndExpandedInterfaceSession
            return
        }
        #endif
        dismissPanel()
    }

    private func dismissPanel() {
        guard panel.isVisible else { return }
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = nil
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        resignObserver = nil
        panel.orderOut(nil)
        if !usesExpandedInterface { statusItem.button?.highlight(false) }
        model.setPanelOpen(false)
    }

    /// The screen rect of the status item's visual highlight pill.
    ///
    /// `NSStatusBarWindow` already includes AppKit's 8 pt horizontal margin around the image,
    /// and on macOS 26+ the menu bar's capsule highlight pill extends to 10 pt on each side of
    /// the image (2 pt past the window frame). Aligning the panel's left edge to this rect keeps
    /// the dropdown glass flush with the highlight pill.
    static func anchorFrame(for button: NSStatusBarButton, in buttonWindow: NSWindow) -> NSRect {
        let buttonFrame = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let isLiquidGlassMenuBar: Bool
        if #available(macOS 26.0, *) { isLiquidGlassMenuBar = true } else { isLiquidGlassMenuBar = false }
        return pillAlignedFrame(
            windowFrame: buttonWindow.frame,
            buttonFrame: buttonFrame,
            imageWidth: button.image?.size.width,
            isLiquidGlassMenuBar: isLiquidGlassMenuBar
        )
    }

    static func pillAlignedFrame(
        windowFrame: NSRect,
        buttonFrame: NSRect,
        imageWidth: CGFloat?,
        isLiquidGlassMenuBar: Bool
    ) -> NSRect {
        var frame = windowFrame
        if frame.height <= 0 || frame.width <= 0 {
            frame = buttonFrame
        } else {
            frame.origin.y = min(frame.minY, buttonFrame.minY)
        }
        if isLiquidGlassMenuBar, let imageWidth {
            let windowSidePadding = max(0, (frame.width - imageWidth) / 2)
            let pillOutset = max(0, menuBarPillSidePadding - windowSidePadding)
            frame = frame.insetBy(dx: -pillOutset, dy: 0)
        }
        return frame
    }

    /// Horizontal padding from the drawn template image to each edge of the macOS 26+ menu bar
    /// highlight pill.
    static let menuBarPillSidePadding: CGFloat = 10
}

#if compiler(>=6.4) && canImport(AppKit, _version: 2700)
@available(macOS 27.0, *)
extension StatusItemController: @MainActor NSStatusItemExpandedInterfaceDelegate {
    func statusItem(_ statusItem: NSStatusItem, didBegin session: NSStatusItemExpandedInterfaceSession) {
        open()
    }

    func statusItemDidEndExpandedInterfaceSession(_ statusItem: NSStatusItem, animated: Bool) {
        dismissPanel()
    }
}
#endif

/// A borderless transparent panel holding floating Control Center-style Liquid Glass modules.
///
/// The OS window is sized once on open to the full vertical drop available below the menu bar
/// and never resized while open. Inside it, SwiftUI renders top-pinned clear Liquid Glass modules
/// inside a `GlassEffectContainer` and drives all height changes (such as expanding or collapsing
/// All Sensors) in a single synchronized animation, so the window never jumps and content never
/// desyncs from the glass.
final class GlassPanel: NSPanel {
    static let gap: CGFloat = 5
    static let screenMargin: CGFloat = 8
    static let resizeDuration: TimeInterval = 0.25
    /// Clear room around the glass. The glass casts its own soft shadow (about 20 pt above,
    /// 30 pt to the sides and 35 pt below); in a window the size of the glass that shadow is
    /// cut off square at the window's edge and shows as grey wedges outside the rounded
    /// corners. The room is fully transparent, and clicks in it go to whatever is underneath.
    static let shadowRoom = NSEdgeInsets(top: 24, left: 36, bottom: 44, right: 36)

    var onCancel: (() -> Void)?
    /// The screen y of the window's top edge while open (`glassTop + shadowRoom.top`).
    private var pinnedTop: CGFloat?
    private let layout = GlassPanelLayout()
    private var passthroughHost: GlassHostView!

    init<Content: View>(rootView: Content) {
        let room = Self.shadowRoom
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: Theme.panelWidth + room.left + room.right, height: 600),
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

        let box = WeakHostBox()
        let canvas = GlassPanelCanvas(content: rootView, layout: layout) { height in
            box.host?.updateGlassHeight(height)
        }
        let host = PassthroughHostingView(rootView: canvas)
        host.autoresizingMask = [.width, .height]
        box.host = host
        passthroughHost = host
        contentView = host
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// Current visual height of the glass sheet (used by hit-testing and tests).
    var currentSurfaceHeight: CGFloat { passthroughHost.glassHeight }

    /// The visual glass sheet's frame in screen coordinates.
    var glassScreenFrame: NSRect {
        let room = Self.shadowRoom
        let glassHeight = passthroughHost.glassHeight
        let glassTop = frame.maxY - room.top
        return NSRect(x: frame.minX + room.left, y: glassTop - glassHeight, width: Theme.panelWidth, height: glassHeight)
    }

    /// Opens with the glass under the menu bar item, left edges aligned, kept on screen.
    /// The transparent window spans the full vertical room below the menu bar once on open
    /// and stays fixed while sections expand or collapse inside it.
    func show(below itemFrame: NSRect, on screen: NSScreen?) {
        let room = Self.shadowRoom
        let glassWidth = Theme.panelWidth
        let windowWidth = glassWidth + room.left + room.right
        var x = itemFrame.minX
        let glassTop = itemFrame.minY - Self.gap
        let maxGlassHeight: CGFloat
        if let visible = screen?.visibleFrame {
            x = min(max(x, visible.minX + Self.screenMargin), visible.maxX - Self.screenMargin - glassWidth)
            maxGlassHeight = max(200, glassTop - (visible.minY + Self.screenMargin))
        } else {
            maxGlassHeight = max(200, glassTop - Self.screenMargin)
        }
        let top = glassTop + room.top
        pinnedTop = top
        layout.maxGlassHeight = maxGlassHeight

        let windowHeight = ceil(maxGlassHeight + room.top + room.bottom)
        setFrame(NSRect(x: x - room.left, y: top - windowHeight, width: windowWidth, height: windowHeight), display: false)
        contentView?.layoutSubtreeIfNeeded()
        makeKeyAndOrderFront(nil)
    }

    /// The shadow room may reach over the menu bar and past the screen's edges; only the
    /// glass has to stay on screen, and `show` already places it there.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        var rect = frameRect
        if let pinnedTop { rect.origin.y = pinnedTop - rect.height }
        super.setFrame(rect, display: flag)
    }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}

@MainActor
private protocol GlassHostView: AnyObject {
    var glassHeight: CGFloat { get }
    func updateGlassHeight(_ height: CGFloat)
}

@MainActor
private final class WeakHostBox {
    weak var host: GlassHostView?
}

/// Hosting view filling the fixed transparent `GlassPanel` window that only accepts mouse events
/// inside the live glass sheet rect, letting clicks in the transparent area below pass through.
private final class PassthroughHostingView<Content: View>: NSHostingView<Content>, GlassHostView {
    private(set) var glassHeight: CGFloat = 0

    func updateGlassHeight(_ height: CGFloat) {
        if height > 0 { glassHeight = height }
    }

    private var interactiveGlassRect: NSRect {
        let room = GlassPanel.shadowRoom
        return NSRect(x: room.left, y: room.top, width: Theme.panelWidth, height: max(glassHeight, 1))
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard interactiveGlassRect.contains(local) else { return nil }
        return super.hitTest(point)
    }
}

@MainActor
@Observable
private final class GlassPanelLayout {
    var maxGlassHeight: CGFloat = 1000
}

/// Top-pins the floating Liquid Glass modules inside the fixed-height transparent panel window
/// so growing or shrinking sections only move the bottom edge in one synchronized SwiftUI pass.
/// When content exceeds the available vertical room (e.g. 3+ fan Macs or compact displays),
/// smoothly clamps to `maxGlassHeight` and enables scrolling without clipping normal shadows.
private struct GlassPanelCanvas<Content: View>: View {
    let content: Content
    let layout: GlassPanelLayout
    let onHeightChange: (CGFloat) -> Void
    @State private var naturalHeight: CGFloat = 0

    private var clampedHeight: CGFloat {
        naturalHeight > 0 ? min(naturalHeight, layout.maxGlassHeight) : 0
    }

    private var overflows: Bool {
        naturalHeight > layout.maxGlassHeight + 0.5
    }

    var body: some View {
        let room = GlassPanel.shadowRoom
        VStack(spacing: 0) {
            ScrollView(.vertical, showsIndicators: overflows) {
                content
                    .frame(width: Theme.panelWidth)
                    .fixedSize(horizontal: false, vertical: true)
                    .background {
                        GeometryReader { proxy in
                            Color.clear.onChange(of: proxy.size.height, initial: true) { _, height in
                                if height > 0 { naturalHeight = height }
                            }
                        }
                    }
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollClipDisabled(!overflows)
            .frame(width: Theme.panelWidth, height: clampedHeight > 0 ? clampedHeight : nil)
            .onChange(of: clampedHeight, initial: true) { _, height in
                if height > 0 { onHeightChange(height) }
            }
            Spacer(minLength: 0)
        }
        .padding(.top, room.top)
        .padding(.leading, room.left)
        .padding(.trailing, room.right)
        .padding(.bottom, room.bottom)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// The width given to the menu bar readout's text.
///
/// Ordinary readings fit the reserved width, so the item never resizes as digits change.
/// A reading that needs more (100 °C and up) widens it at once. That extra width is held
/// for a short while after the last reading that needed it, so a value hovering around the
/// boundary doesn't make the menu bar jiggle, and is then given back. It must be given
/// back: holding it forever left a permanent gap beside the item after one hot spell.
struct ReadoutSlot {
    /// How long extra width outlives the last reading that needed it.
    static let hold: TimeInterval = 30

    private var extraWidth: CGFloat = 0
    private var lastNeeded: ContinuousClock.Instant?
    /// The latest text needed more than the reserved width.
    private var oversized = false

    mutating func reset() {
        extraWidth = 0
        lastNeeded = nil
        oversized = false
    }

    /// The width to draw with: never less than `reserved` or what the text needs right now.
    mutating func width(actual: CGFloat, reserved: CGFloat, now: ContinuousClock.Instant) -> CGFloat {
        if actual > reserved {
            extraWidth = max(extraWidth, actual)
            lastNeeded = now
            oversized = true
        } else {
            oversized = false
            if let last = lastNeeded, now - last >= .seconds(Self.hold) { reset() }
        }
        return max(actual, reserved, extraWidth)
    }

    /// Seconds until held extra width is due to be given back, or nil if there is nothing to
    /// give back yet: none is held, or the latest text still needs it (re-measuring that text
    /// would only push the deadline out again).
    func timeUntilShrink(now: ContinuousClock.Instant) -> TimeInterval? {
        guard let last = lastNeeded, !oversized else { return nil }
        return max(0, Self.hold - (now - last) / .seconds(1))
    }
}

/// Draws the menu bar item as one template image, so neither the glyph nor the digits move
/// as the readout changes, and the menu bar tints it like any system item.
enum MenuBarImage {
    struct Key: Equatable {
        var manual: Bool
        var text: String?
        var readout: MenuBarReadout
        var unit: TemperatureUnit
    }

    /// The gap between the fan glyph and the readout.
    static let spacing: CGFloat = 4

    private static let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
    private static let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.black]

    private static func symbol(_ name: String) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: NSFont.systemFontSize + 1, weight: .regular)
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config)
    }

    /// Built once: every render draws one of these.
    private static let fanGlyph = symbol("fan")
    private static let fanFillGlyph = symbol("fan.fill")

    /// Both glyphs share one box, so filling the fan in doesn't shift anything.
    static let glyphWidth: CGFloat = ceil(max(fanGlyph?.size.width ?? 16, fanFillGlyph?.size.width ?? 16))

    /// What the text needs right now, and the width reserved for this readout's usual text.
    /// Both are zero when the item shows the icon only.
    static func textMetrics(for key: Key) -> (actual: CGFloat, reserved: CGFloat) {
        guard let text = key.text else { return (0, 0) }
        let actual = ceil(NSAttributedString(string: text, attributes: attributes).size().width)
        return (actual, reservedWidth(for: key.readout, unit: key.unit))
    }

    /// The whole item's width for a given text width. The image has no margin of its own:
    /// the menu bar already puts the same 8 pt on each side of every item, so the glyph and
    /// the readout end exactly where a plain icon would and the gaps to the neighbouring
    /// items match everyone else's. Anything added here shows up as a wider gap.
    static func itemWidth(textWidth: CGFloat) -> CGFloat {
        ceil(glyphWidth + (textWidth > 0 ? spacing + textWidth : 0))
    }

    static func make(_ key: Key, textWidth: CGFloat, thickness: CGFloat) -> NSImage {
        let glyph = key.manual ? fanFillGlyph : fanGlyph
        let glyphWidth = glyphWidth
        let size = NSSize(width: itemWidth(textWidth: key.text == nil ? 0 : textWidth), height: thickness)

        let image = NSImage(size: size, flipped: false) { rect in
            if let glyph {
                let s = glyph.size
                glyph.draw(in: NSRect(
                    x: (glyphWidth - s.width) / 2,
                    y: (rect.height - s.height) / 2,
                    width: s.width, height: s.height
                ))
            }
            if let text = key.text {
                let string = NSAttributedString(string: text, attributes: attributes)
                let textSize = string.size()
                string.draw(at: NSPoint(
                    x: glyphWidth + spacing,
                    y: (rect.height - textSize.height) / 2
                ))
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    /// The usual widest text for this readout, so ordinary changes never resize the item:
    /// two-digit temperatures in Celsius, three in Fahrenheit, and the wider of "850" and
    /// "2.1k" for fan speed. Anything wider (100 °C and up) is handled by `ReadoutSlot`.
    private static func reservedWidth(for readout: MenuBarReadout, unit: TemperatureUnit) -> CGFloat {
        func width(_ s: String) -> CGFloat { NSAttributedString(string: s, attributes: attributes).size().width }
        var parts: [String] = []
        if readout.showsTemperature { parts.append(unit == .celsius ? "00°" : "000°") }
        if readout.showsFanSpeed { parts.append(width("000") > width("0.0k") ? "000" : "0.0k") }
        return ceil(width(parts.joined(separator: " ")))
    }
}
