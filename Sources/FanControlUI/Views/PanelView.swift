import AppKit
import SwiftUI
import FanControlCore

/// The window that opens from the menu bar icon.
struct PanelView: View {
    @Bindable var model: AppModel
    @State private var showingSettings = false

    var body: some View {
        Group {
            if showingSettings {
                SettingsPage(model: model) { showingSettings = false }
            } else {
                MainPage(model: model) { showingSettings = true }
            }
        }
        .frame(width: Theme.panelWidth)
        // Report the ideal height so the window grows and shrinks with its content.
        .fixedSize(horizontal: false, vertical: true)
        .background(WindowVisibilityReader { model.setPanelOpen($0) })
        .background {
            // Keyboard shortcuts that work anywhere in the panel.
            Group {
                Button("Settings") { showingSettings.toggle() }.keyboardShortcut(",", modifiers: .command)
                Button("Quit") { NSApp.terminate(nil) }.keyboardShortcut("q", modifiers: .command)
            }
            .opacity(0)
            .accessibilityHidden(true)
            .allowsHitTesting(false)
        }
    }
}

struct MainPage: View {
    @Bindable var model: AppModel
    let openSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.sectionSpacing) {
            PanelHeader(model: model, openSettings: openSettings)

            if let notice = model.notice {
                NoticeBanner(model: model, notice: notice)
            }
            if let message = model.message {
                MessageBanner(message: message) { model.dismissMessage() }
            }

            if model.controlAvailable {
                PresetPicker(model: model)
            } else if let step = model.setupStep {
                SetupCard(model: model, step: step)
            }

            FansSection(model: model)

            Divider().padding(.horizontal, -Theme.outerPadding)

            TemperatureSection(model: model)
        }
        .padding(Theme.outerPadding)
    }
}

struct PanelHeader: View {
    let model: AppModel
    let openSettings: () -> Void

    private var status: String {
        if model.failsafeTookControl { return "macOS is cooling your Mac" }
        if model.setupStep != nil && model.helperStatus != nil { return "Monitoring only" }
        if model.anyFanForced {
            let count = model.forcedTargets.count
            if let preset = model.activePreset, preset != .auto { return "\(preset.title) · fans under your control" }
            return count == 1 ? "1 fan under your control" : "\(count) fans under your control"
        }
        return "macOS is managing your fans"
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text("Mac Fan Control").font(.headline)
                    if model.isDemo {
                        Text("DEMO")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .card(radius: 4)
                            .accessibilityLabel("Demo mode, simulated hardware")
                    }
                }
                Text(status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .contentTransition(.opacity)
            }
            Spacer()
            Button(action: openSettings) {
                Image(systemName: "gearshape")
                    .font(.system(size: 14, weight: .regular))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help("Settings (⌘,)")
            .accessibilityLabel("Settings")
        }
    }
}

/// Reports whether the panel's window is actually on screen, so polling and
/// animation can slow down or stop while it's closed.
struct WindowVisibilityReader: NSViewRepresentable {
    let onChange: (Bool) -> Void

    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ nsView: ObserverView, context: Context) {
        nsView.onChange = onChange
    }

    final class ObserverView: NSView {
        var onChange: ((Bool) -> Void)?
        private var tokens: [NSObjectProtocol] = []
        private var lastReported: Bool?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            tokens.forEach(NotificationCenter.default.removeObserver)
            tokens = []
            guard let window else { report(false); return }
            let names: [Notification.Name] = [
                NSWindow.didChangeOcclusionStateNotification, NSWindow.didBecomeKeyNotification,
                NSWindow.didResignKeyNotification, NSWindow.willCloseNotification,
            ]
            for name in names {
                tokens.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] note in
                    MainActor.assumeIsolated {
                        guard let self, let window = self.window else { return }
                        if note.name == NSWindow.willCloseNotification { self.report(false); return }
                        self.report(window.isVisible && window.occlusionState.contains(.visible))
                    }
                })
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window else { return }
                self.report(window.isVisible)
            }
        }

        // The menu bar panel grows with its content but doesn't shrink on its own.
        // This view sits behind the content at exactly the content's size, so keep the
        // window's height equal to it, with the top edge pinned under the menu bar.
        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            scheduleHeightSync()
        }

        private var syncScheduled = false

        private func scheduleHeightSync() {
            guard !syncScheduled else { return }
            syncScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.syncScheduled = false
                self.syncWindowHeight()
            }
        }

        private func syncWindowHeight() {
            guard let window, bounds.height > 40 else { return }
            let current = window.contentRect(forFrameRect: window.frame)
            guard abs(current.height - bounds.height) > 0.5 else { return }
            let target = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: current.width, height: bounds.height))
            var frame = window.frame
            frame.origin.y += frame.height - target.height
            frame.size.height = target.height
            window.setFrame(frame, display: true, animate: false)
        }

        private func report(_ visible: Bool) {
            guard visible != lastReported else { return }
            lastReported = visible
            onChange?(visible)
        }

        deinit {
            tokens.forEach(NotificationCenter.default.removeObserver)
        }
    }
}
