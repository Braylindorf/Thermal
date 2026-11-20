import SwiftUI
import FanControlCore

/// Calm, persistent explanation when the helper has taken control back.
struct NoticeBanner: View {
    let model: AppModel
    let notice: ControlNotice

    private var content: (symbol: String, title: String, body: String, tint: Color) {
        let resume = model.resumeTemperatureText
        switch notice {
        case .failsafe(let hottest):
            let reading = hottest.map { " (\(Format.temperature($0, unit: model.settings.unit)))" } ?? ""
            return ("thermometer.sun.fill", "macOS is cooling your Mac",
                    "It got very warm\(reading), so the safety limit handed every fan back to macOS. Full Blast still works; lower speeds return once it's below \(resume).",
                    .orange)
        case .cooled:
            return ("checkmark.circle.fill", "Your Mac has cooled down",
                    "Fans are on Auto. You can bring back the speeds you had set.", .green)
        case .reverted(let reason):
            return ("hand.raised.fill", "Fans were handed back to macOS", reason, .blue)
        case .stoppedReapplying:
            return ("hand.raised.fill", "Fans are on Auto",
                    "macOS kept taking fan control back, so the app stopped re-applying your speeds.", .blue)
        }
    }

    var body: some View {
        let c = content
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: c.symbol)
                    .foregroundStyle(c.tint)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(c.title).font(.callout.weight(.semibold))
                    Text(c.body)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if model.suspendedIntent != nil || !isFailsafe {
                HStack(spacing: 8) {
                    Spacer()
                    if !isFailsafe {
                        Button("Dismiss") { model.dismissNotice() }
                            .controlSize(.small)
                    }
                    if model.suspendedIntent != nil {
                        Button("Restore My Speeds") { model.restoreSuspendedSettings() }
                            .controlSize(.small)
                            .disabled(!model.canRestoreSuspended)
                            .help(model.canRestoreSuspended ? "Re-apply the speeds you had set" : "Available once your Mac cools below \(model.resumeTemperatureText)")
                    }
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(tint: c.tint)
        .accessibilityElement(children: .contain)
    }

    private var isFailsafe: Bool {
        if case .failsafe = notice { return true }
        return false
    }
}

/// Brief inline message (errors from the helper, confirmations). Never a modal alert.
struct MessageBanner: View {
    let message: InlineMessage
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: message.kind == .error ? "exclamationmark.circle.fill" : "info.circle.fill")
                .foregroundStyle(message.kind == .error ? Color.red : Color.secondary)
                .accessibilityHidden(true)
            Text(message.text)
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Dismiss message")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .card(radius: Theme.innerRadius, tint: message.kind == .error ? .red : nil)
        .accessibilityElement(children: .combine)
    }
}

/// Shown in place of the controls until the helper is installed, current and reachable.
struct SetupCard: View {
    let model: AppModel
    let step: SetupStep

    private var copy: (title: String, body: String, button: String)? {
        switch step {
        case .checking:
            return nil
        case .notInstalled:
            return ("Enable Fan Control",
                    "Fan speeds and temperatures already show here. To change fan speeds, macOS asks for your administrator password once to install a small helper tool:",
                    "Enable Fan Control…")
        case .needsUpdate(let installed):
            return ("Update Fan Control",
                    "The installed helper (version \(installed)) is older than this app. macOS asks for your administrator password once to replace it:",
                    "Update Helper…")
        case .unreachable(let reason):
            let why = reason.isEmpty ? "" : " \(reason)"
            return ("Fan control isn't responding",
                    "The helper is installed but didn't answer.\(why) Reinstalling it usually fixes this; macOS asks for your administrator password once:",
                    "Reinstall Helper…")
        }
    }

    var body: some View {
        if let copy {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "lock.shield")
                        .font(.title3)
                        .foregroundStyle(Color.accentColor)
                        .accessibilityHidden(true)
                    Text(copy.title).font(.callout.weight(.semibold))
                }
                Text(copy.body)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 5) {
                    InstallPath(path: FanControlIdentifiers.helperInstallPath)
                    InstallPath(path: FanControlIdentifiers.helperPlistPath)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Installs two files: the helper tool in Library, Privileged Helper Tools, and its launch daemon settings in Library, Launch Daemons.")
                Text("Nothing else on your Mac is changed. You can remove it any time in Settings.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 10) {
                    Button {
                        Task { await model.enableFanControl() }
                    } label: {
                        ZStack {
                            // Both labels occupy the space so the button never changes width.
                            Text(copy.button).opacity(model.isInstalling ? 0 : 1)
                            HStack(spacing: 6) {
                                // Only exists while visible: a hidden indeterminate spinner
                                // still animates every frame.
                                if model.isInstalling {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Color.clear.frame(width: 16, height: 16)
                                }
                                Text("Waiting for approval…")
                            }
                            .opacity(model.isInstalling ? 1 : 0)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isInstalling)
                    .accessibilityLabel(model.isInstalling ? "Waiting for administrator approval" : copy.button)
                }
                if let message = model.setupMessage {
                    Label(message.text, systemImage: message.kind == .error ? "exclamationmark.circle.fill" : "info.circle")
                        .font(.caption)
                        .foregroundStyle(message.kind == .error ? Color.red : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(Theme.cardPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .card()
        } else {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Checking fan control…").font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 54)
            .card()
        }
    }
}

/// One installed file: folder on the first line, file name below, so nothing is cut off.
struct InstallPath: View {
    let path: String

    var body: some View {
        let url = URL(fileURLWithPath: path)
        VStack(alignment: .leading, spacing: 0) {
            Text(url.deletingLastPathComponent().path + "/")
                .foregroundStyle(.secondary)
            Text(url.lastPathComponent)
                .foregroundStyle(.primary)
        }
        .font(.system(size: 10.5, design: .monospaced))
        .lineLimit(1)
        .textSelection(.enabled)
    }
}
