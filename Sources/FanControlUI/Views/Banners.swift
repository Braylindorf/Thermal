import SwiftUI
import FanControlCore

/// Calm, persistent explanation when the helper has taken control back.
struct NoticeBanner: View {
    let model: AppModel
    let notice: ControlNotice

    var content: (symbol: String, title: String, body: String, tint: Color) {
        let resume = model.resumeTemperatureText
        let returning = model.isRecovering ? "Returning the fans to Auto" : nil
        switch notice {
        case .thermalReverted:
            return ("thermometer.sun.fill", "Thermal safety took over",
                    "The helper handed fan control back to macOS to protect your Mac.", .orange)
        case .failsafe(let hottest):
            // The hottest sensor may have stopped answering since, so this can't speak of now.
            let reading = hottest.map { "The hottest sensor last read \(Format.temperature($0, unit: model.settings.unit))." }
                ?? "Temperatures can't be read right now."
            let control: String
            if !model.controlAvailable {
                control = "The helper isn't answering, so fan speeds can't be changed right now."
            } else {
                let recovering = model.isRecovering
                let cooling: String
                if recovering {
                    cooling = "The helper is still returning the fans to Auto."
                } else {
                    cooling = model.forcedTargets.isEmpty
                        ? "macOS is managing the fans."
                        : "Fans still held at full speed can stay there."
                }
                let fullBlast = recovering ? "Full Blast will work once that is done." : "Full Blast still works."
                var sentences = [cooling]
                if model.unavailableReason(for: .fullBlast) == nil { sentences.append(fullBlast) }
                sentences.append("Lower speeds return below \(resume).")
                control = sentences.joined(separator: " ")
            }
            return ("thermometer.sun.fill", "Safety limit is on", "\(reading) \(control)", .orange)
        case .cooled:
            return ("checkmark.circle.fill", "Your Mac has cooled down",
                    "You can bring back the speeds you had set.", .green)
        case .reverted(let reason):
            return ("hand.raised.fill", returning ?? "Fans were handed back to macOS", reason, .blue)
        case .stoppedReapplying:
            return ("hand.raised.fill", returning ?? "Fans are on Auto",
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
                        .foregroundStyle(.supporting)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if model.suspendedIntent != nil || !isFailsafe {
                HStack(spacing: 8) {
                    Spacer()
                    if !isFailsafe {
                        Button("Dismiss") { model.dismissNotice() }
                            .nativeGlassButton()
                            .controlSize(.small)
                    }
                    if model.suspendedIntent != nil {
                        Button("Restore My Speeds") { model.restoreSuspendedSettings() }
                            .nativeGlassButton(prominent: true)
                            .controlSize(.small)
                            .disabled(!model.canRestoreSuspended)
                    }
                }
            }
        }
        .padding(Theme.modulePadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .controlCenterGlass(cornerRadius: Theme.moduleRadius, tint: c.tint.opacity(0.28))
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
                .foregroundStyle(message.kind == .error ? AnyShapeStyle(Color.red) : AnyShapeStyle(.supporting))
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
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .controlCenterGlass(cornerRadius: 16, tint: message.kind == .error ? Color.red.opacity(0.3) : nil)
        .accessibilityElement(children: .combine)
    }
}

/// Shown in place of the controls until the helper is installed, current and reachable.
struct SetupCard: View {
    let model: AppModel
    let step: SetupStep
    static let installingTitle = "Setting up fan control…"

    private var copy: (title: String, body: String, button: String)? {
        switch step {
        case .checking:
            return nil
        case .notInstalled:
            return ("Enable Fan Control",
                    "Fan speeds and temperatures already show here. To change fan speeds, macOS asks for your administrator password once to install a small helper tool:",
                    "Enable Fan Control…")
        case .needsUpdate(let installed):
            // Also a newer helper, when an older copy of the app is opened after it was installed.
            return ("Update Fan Control",
                    "The installed helper (version \(installed)) doesn't match this version of Thermal. macOS asks for your administrator password once to replace it:",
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
                    .foregroundStyle(.supporting)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 5) {
                    InstallPath(path: FanControlIdentifiers.helperInstallPath)
                    InstallPath(path: FanControlIdentifiers.helperPlistPath)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Installs two files: the helper tool in Library, Privileged Helper Tools, and its launch daemon settings in Library, Launch Daemons.")
                Text("Nothing else is installed. You can remove it any time in Settings.")
                    .font(.caption)
                    .foregroundStyle(.supporting)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 10) {
                    Button {
                        Task { await model.enableFanControl() }
                    } label: {
                        ZStack {
                            // Both labels occupy the space so the button never changes width.
                            Text(copy.button)
                                .frame(maxWidth: .infinity)
                                .opacity(model.isInstalling ? 0 : 1)
                            HStack(spacing: 6) {
                                // Only exists while visible: a hidden indeterminate spinner
                                // still animates every frame.
                                if model.isInstalling {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Color.clear.frame(width: 16, height: 16)
                                }
                                Text(Self.installingTitle)
                            }
                            .opacity(model.isInstalling ? 1 : 0)
                        }
                    }
                    .nativeGlassButton(prominent: true)
                    .controlSize(.large)
                    .disabled(model.isInstalling)
                    .accessibilityLabel(model.isInstalling ? Self.installingTitle : copy.button)
                }
                if let message = model.setupMessage {
                    Label(message.text, systemImage: message.kind == .error ? "exclamationmark.circle.fill" : "info.circle")
                        .font(.caption)
                        .foregroundStyle(message.kind == .error ? AnyShapeStyle(Color.red) : AnyShapeStyle(.supporting))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(Theme.modulePadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .controlCenterGlass(cornerRadius: Theme.moduleRadius)
        } else {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Checking fan control…").font(.callout).foregroundStyle(.supporting)
            }
            .padding(Theme.modulePadding)
            .frame(maxWidth: .infinity, minHeight: 54)
            .controlCenterGlass(cornerRadius: Theme.moduleRadius)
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
                .foregroundStyle(.supporting)
            Text(url.lastPathComponent)
                .foregroundStyle(.primary)
        }
        .font(.system(size: 10.5, design: .monospaced))
        .lineLimit(1)
        .textSelection(.enabled)
    }
}
