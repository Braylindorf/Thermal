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
    private lazy var panel = GlassPanel { onHeightChange in
        PanelView(model: model, onContentHeightChange: onHeightChange)
    }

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
    private var pendingShrink: DispatchWorkItem?

    init(model: AppModel) {
        self.model = model
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        if let button = statusItem.button {
            button.imagePosition = .imageOnly
            button.setAccessibilityLabel("Mac Fan Control")
        }
        if #available(macOS 27.0, *) {
            // The menu bar runs the open/close session itself, so it keeps the item
            // highlighted while the panel is showing and includes it in keyboard navigation.
            // Setting `highlight(true)` on the button no longer draws anything on macOS 27.
            statusItem.expandedInterfaceDelegate = self
        } else if let button = statusItem.button {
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
        let textWidth = readoutSlot.width(actual: metrics.actual, reserved: metrics.reserved, now: Date())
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
        if let wait = readoutSlot.timeUntilShrink(now: Date()) {
            let work = DispatchWorkItem { [weak self] in self?.renderLabel(force: true) }
            pendingShrink = work
            DispatchQueue.main.asyncAfter(deadline: .now() + wait + 0.1, execute: work)
        }
    }

    // MARK: Panel

    /// Before macOS 27 the item toggles the panel through target/action.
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
        if #unavailable(macOS 27.0) { button.highlight(true) }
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

    /// Closes the panel. On macOS 27, while the menu bar's session is running, ending the
    /// session is what closes it, so the item's highlight goes away in step with the panel.
    private func close(auto: Bool = false) {
        guard panel.isVisible else { return }
        if auto { lastAutoClose = ProcessInfo.processInfo.systemUptime }
        if #available(macOS 27.0, *), let session = statusItem.expandedInterfaceSession {
            session.cancel() // the menu bar answers with statusItemDidEndExpandedInterfaceSession
            return
        }
        dismissPanel()
    }

    private func dismissPanel() {
        guard panel.isVisible else { return }
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = nil
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        resignObserver = nil
        panel.orderOut(nil)
        if #unavailable(macOS 27.0) { statusItem.button?.highlight(false) }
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

@available(macOS 27.0, *)
extension StatusItemController: @MainActor NSStatusItemExpandedInterfaceDelegate {
    func statusItem(_ statusItem: NSStatusItem, didBegin session: NSStatusItemExpandedInterfaceSession) {
        open()
    }

    func statusItemDidEndExpandedInterfaceSession(_ statusItem: NSStatusItem, animated: Bool) {
        dismissPanel()
    }
}

/// A borderless panel holding one sheet of the system glass material. Its content stays
/// pinned to the top edge of the glass while the panel animates its height smoothly downward
/// and upward as sections expand or collapse.
final class GlassPanel: NSPanel {
    static let gap: CGFloat = 5
    static let screenMargin: CGFloat = 8
    static let resizeDuration: TimeInterval = 0.22
    /// Clear room around the glass. The glass casts its own soft shadow (about 20 pt above,
    /// 30 pt to the sides and 35 pt below); in a window the size of the glass that shadow is
    /// cut off square at the window's edge and shows as grey wedges outside the rounded
    /// corners. The room is fully transparent, and clicks in it go to whatever is underneath.
    static let shadowRoom = NSEdgeInsets(top: 24, left: 36, bottom: 44, right: 36)

    var onCancel: (() -> Void)?
    /// The y of the top edge while open. Every resize keeps it.
    private var pinnedTop: CGFloat?
    /// Maximum height the glass sheet may reach without running past the bottom of the screen.
    private var maxGlassHeight: CGFloat?
    /// Latest height reported by the SwiftUI root view.
    private var desiredContentHeight: CGFloat?
    /// Height the glass surface is currently settled at or animating toward.
    private var targetGlassHeight: CGFloat = 200
    /// Monotonic token so only the latest resize animation trims the window frame on completion.
    private var resizeGeneration = 0
    private var hostingView: NSView!
    private var surfaceView: NSView!
    private var surfaceHeightConstraint: NSLayoutConstraint!

    convenience init<Content: View>(rootView: Content) {
        self.init { _ in rootView }
    }

    init<Content: View>(makeRootView: (@escaping (CGFloat) -> Void) -> Content) {
        let room = Self.shadowRoom
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: Theme.panelWidth + room.left + room.right, height: 200 + room.top + room.bottom),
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

        let rootView = makeRootView { [weak self] height in
            self?.updateContentHeight(height, animated: true)
        }
        let hosting = NSHostingView(rootView: rootView)
        hosting.translatesAutoresizingMaskIntoConstraints = false
        // `GlassPanel` owns sizing so height changes animate smoothly from `pinnedTop`
        // inside a stable window frame rather than snapping or stuttering via window resizes.
        hosting.sizingOptions = [.intrinsicContentSize]
        hostingView = hosting
        let assembled = Self.glassSurface(around: hosting, initialHeight: targetGlassHeight)
        surfaceView = assembled.surface
        surfaceHeightConstraint = assembled.heightConstraint
        contentView = assembled.root
    }

    /// Liquid Glass on macOS 26 and later; the popover material before that.
    ///
    /// Both the outer window container and the inner glass content holder are flipped and pinned
    /// to their top edge, with the glass sheet's height driven by `heightConstraint`. Growing or
    /// shrinking animates only that constraint inside a stable transparent window, keeping the
    /// top edge, Liquid Glass material, and upper sections completely still at full refresh rate.
    private static func glassSurface(around content: NSView, initialHeight: CGFloat) -> (root: NSView, surface: NSView, heightConstraint: NSLayoutConstraint) {
        let radius = Theme.panelRadius
        let holder = FlippedContainerView()
        holder.clipsToBounds = true
        holder.wantsLayer = true
        holder.layer?.cornerRadius = radius
        holder.layer?.cornerCurve = .continuous
        holder.layer?.masksToBounds = true
        holder.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: holder.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: holder.trailingAnchor),
            content.topAnchor.constraint(equalTo: holder.topAnchor),
        ])

        let surface: NSView
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.cornerRadius = radius
            holder.autoresizingMask = [.width, .height]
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
            holder.translatesAutoresizingMaskIntoConstraints = false
            effect.addSubview(holder)
            NSLayoutConstraint.activate([
                holder.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
                holder.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
                holder.topAnchor.constraint(equalTo: effect.topAnchor),
                holder.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
            ])
            surface = effect
        }
        let root = FlippedContainerView()
        root.wantsLayer = true
        surface.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(surface)
        let heightConstraint = surface.heightAnchor.constraint(equalToConstant: initialHeight)
        NSLayoutConstraint.activate([
            surface.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: shadowRoom.left),
            surface.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -shadowRoom.right),
            surface.topAnchor.constraint(equalTo: root.topAnchor, constant: shadowRoom.top),
            heightConstraint,
        ])
        return (root, surface, heightConstraint)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// Current visual height of the glass sheet (used by tests and mid-animation checks).
    var currentSurfaceHeight: CGFloat { surfaceView.frame.height }

    /// Opens with the glass under the menu bar item, left edges aligned, kept on screen.
    /// The window itself is larger than the glass by `shadowRoom` on every side.
    func show(below itemFrame: NSRect, on screen: NSScreen?) {
        resizeGeneration += 1
        contentView?.layoutSubtreeIfNeeded()
        let room = Self.shadowRoom
        let glassWidth = Theme.panelWidth
        let windowWidth = glassWidth + room.left + room.right
        var x = itemFrame.minX
        let glassTop = itemFrame.minY - Self.gap
        if let visible = screen?.visibleFrame {
            x = min(max(x, visible.minX + Self.screenMargin), visible.maxX - Self.screenMargin - glassWidth)
            maxGlassHeight = max(200, glassTop - (visible.minY + Self.screenMargin))
        } else {
            maxGlassHeight = nil
        }
        let top = glassTop + room.top
        pinnedTop = top

        let measuredHeight = desiredContentHeight ?? max(hostingView.fittingSize.height, 200)
        let glassHeight = ceil(min(measuredHeight, maxGlassHeight ?? measuredHeight))
        targetGlassHeight = glassHeight
        let windowHeight = glassHeight + room.top + room.bottom
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0
            self.surfaceHeightConstraint.animator().constant = glassHeight
        }, completionHandler: nil)
        surfaceHeightConstraint.constant = glassHeight
        setFrame(NSRect(x: x - room.left, y: top - windowHeight, width: windowWidth, height: windowHeight), display: false)
        contentView?.layoutSubtreeIfNeeded()
        CATransaction.commit()
        makeKeyAndOrderFront(nil)
    }

    override func orderOut(_ sender: Any?) {
        resizeGeneration += 1
        super.orderOut(sender)
    }

    /// Smoothly grows or shrinks the glass sheet from `pinnedTop` when SwiftUI content changes
    /// height, keeping the OS window frame stable throughout the animation so the glass never
    /// stutters or shifts its top edge.
    func updateContentHeight(_ contentHeight: CGFloat, animated: Bool) {
        desiredContentHeight = contentHeight
        guard isVisible, let pinnedTop else { return }
        let room = Self.shadowRoom
        let glassHeight = ceil(min(contentHeight, maxGlassHeight ?? contentHeight))
        let targetWindowHeight = glassHeight + room.top + room.bottom
        let needsSurfaceChange = abs(glassHeight - targetGlassHeight) > 0.5 || abs(surfaceHeightConstraint.constant - glassHeight) > 0.5
        let needsWindowChange = abs(frame.height - targetWindowHeight) > 0.5
        guard needsSurfaceChange || needsWindowChange else { return }

        resizeGeneration += 1
        let generation = resizeGeneration
        targetGlassHeight = glassHeight

        let shouldAnimate = animated && needsSurfaceChange && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if shouldAnimate {
            // Ensure the transparent window is already tall enough for the whole animation so
            // AppKit never resizes the OS window mid-transition.
            if targetWindowHeight > frame.height + 0.5 {
                let currentVisibleHeight = surfaceView.frame.height
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                if currentVisibleHeight > 0 {
                    surfaceHeightConstraint.constant = currentVisibleHeight
                }
                setFrame(NSRect(x: frame.minX, y: pinnedTop - targetWindowHeight, width: frame.width, height: targetWindowHeight), display: true)
                contentView?.layoutSubtreeIfNeeded()
                CATransaction.commit()
            }

            NSAnimationContext.runAnimationGroup({ context in
                context.duration = Self.resizeDuration
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 0.1, 0.25, 1.0)
                context.allowsImplicitAnimation = true
                self.surfaceHeightConstraint.animator().constant = glassHeight
            }, completionHandler: { [weak self] in
                Task { @MainActor in
                    guard let self, self.resizeGeneration == generation, self.isVisible,
                          let pinnedTop = self.pinnedTop else { return }
                    let finalWindowHeight = self.targetGlassHeight + room.top + room.bottom
                    guard abs(self.frame.height - finalWindowHeight) > 0.5 else { return }
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    self.setFrame(
                        NSRect(x: self.frame.minX, y: pinnedTop - finalWindowHeight, width: self.frame.width, height: finalWindowHeight),
                        display: true
                    )
                    self.contentView?.layoutSubtreeIfNeeded()
                    CATransaction.commit()
                }
            })
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0
                self.surfaceHeightConstraint.animator().constant = glassHeight
            }, completionHandler: nil)
            surfaceHeightConstraint.constant = glassHeight
            setFrame(NSRect(x: frame.minX, y: pinnedTop - targetWindowHeight, width: frame.width, height: targetWindowHeight), display: true)
            contentView?.layoutSubtreeIfNeeded()
            CATransaction.commit()
        }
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

private final class FlippedContainerView: NSView {
    override var isFlipped: Bool { true }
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
    private var lastNeeded: Date?
    /// The latest text needed more than the reserved width.
    private var oversized = false

    mutating func reset() {
        extraWidth = 0
        lastNeeded = nil
        oversized = false
    }

    /// The width to draw with: never less than `reserved` or what the text needs right now.
    mutating func width(actual: CGFloat, reserved: CGFloat, now: Date) -> CGFloat {
        if actual > reserved {
            extraWidth = max(extraWidth, actual)
            lastNeeded = now
            oversized = true
        } else {
            oversized = false
            if let last = lastNeeded, now.timeIntervalSince(last) >= Self.hold { reset() }
        }
        return max(actual, reserved, extraWidth)
    }

    /// Seconds until held extra width is due to be given back, or nil if there is nothing to
    /// give back yet: none is held, or the latest text still needs it (re-measuring that text
    /// would only push the deadline out again).
    func timeUntilShrink(now: Date) -> TimeInterval? {
        guard let last = lastNeeded, !oversized else { return nil }
        return max(0, Self.hold - now.timeIntervalSince(last))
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
