import CryptoKit
import Foundation
import FanControlCore

enum HelperInstallation {
    static func bundledHelper(nextTo executable: URL?) throws -> URL {
        guard let executable, executable.isFileURL else {
            throw FanControlError.installFailed("Couldn't determine the running executable's location.")
        }
        let candidates = [executable, executable.resolvingSymlinksInPath()].map {
            $0.deletingLastPathComponent().appendingPathComponent(FanControlIdentifiers.helperExecutableName)
        }
        guard let helper = candidates.first(where: {
            FileManager.default.isExecutableFile(atPath: $0.path)
                && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }) else {
            throw FanControlError.installFailed("The bundled FanControlHelper executable is missing.")
        }
        return helper
    }

    static func install(source: URL) throws {
        let hash: String
        do {
            let bytes = try Data(contentsOf: source)
            hash = SHA256.hash(data: bytes).map { String(format: "%02x", Int($0)) }.joined()
        } catch {
            throw FanControlError.installFailed("Couldn't read the bundled helper. \(error.localizedDescription)")
        }
        try runAsAdministrator(installCommand(sourcePath: source.path, sha256: hash))
    }

    static func uninstall() throws { try runAsAdministrator(uninstallCommand) }

    static func installCommand(sourcePath: String, sha256: String) -> String {
        header + "\n" +
        """
        source=\(shellQuote(sourcePath))
        expected=\(shellQuote(sha256))
        helper_stage=''
        plist_stage=''
        cleanup() {
          [ -z "$helper_stage" ] || /bin/rm -f "$helper_stage"
          [ -z "$plist_stage" ] || /bin/rm -f "$plist_stage"
        }
        trap cleanup EXIT
        trap 'exit 1' HUP INT TERM
        [ ! -d "$helper" ] && [ ! -d "$plist" ] || exit 1
        if [ ! -d "$helper_dir" ]; then
          /bin/mkdir -m 1755 "$helper_dir"
          /usr/sbin/chown root:wheel "$helper_dir"
        fi
        helper_stage=$(/usr/bin/mktemp "${helper}.XXXXXXXX")
        plist_stage=$(/usr/bin/mktemp "${plist}.XXXXXXXX")
        /usr/bin/install -o root -g wheel -m 0755 "$source" "$helper_stage"
        actual=$(/usr/bin/env -i /usr/bin/shasum -a 256 < "$helper_stage")
        if [ "${actual%% *}" != "$expected" ]; then
          echo "The bundled helper changed before installation." >&2
          exit 1
        fi
        /bin/cat > "$plist_stage" <<'MAC_FAN_CONTROL_PLIST'
        \(launchdPlist)
        MAC_FAN_CONTROL_PLIST
        /usr/sbin/chown root:wheel "$plist_stage"
        /bin/chmod 0644 "$plist_stage"
        /usr/bin/plutil -lint "$plist_stage" >/dev/null
        \(bootout)
        /bin/mv -fh "$helper_stage" "$helper"
        /bin/mv -fh "$plist_stage" "$plist"
        /bin/launchctl bootstrap system "$plist"
        """
    }

    static var uninstallCommand: String {
        header + "\n" + bootout + "\n" +
        """
        /bin/rm -f "$helper" "$plist"
        """
    }

    static let launchdPlist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
      <key>Label</key>
      <string>\(FanControlIdentifiers.helperLabel)</string>
      <key>ProgramArguments</key>
      <array><string>\(FanControlIdentifiers.helperInstallPath)</string></array>
      <key>MachServices</key>
      <dict><key>\(FanControlIdentifiers.helperMachServiceName)</key><true/></dict>
    </dict>
    </plist>
    """

    private static var header: String {
        """
        set -eu
        umask 077
        helper=\(shellQuote(FanControlIdentifiers.helperInstallPath))
        helper_dir=\(shellQuote((FanControlIdentifiers.helperInstallPath as NSString).deletingLastPathComponent))
        plist=\(shellQuote(FanControlIdentifiers.helperPlistPath))
        service=\(shellQuote("system/" + FanControlIdentifiers.helperLabel))
        """
    }

    private static let bootout = """
    if /bin/launchctl print "$service" >/dev/null 2>&1; then
      /bin/launchctl bootout "$service"
    fi
    """

    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func scriptLiteral(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\t", with: "\\t") + "\""
    }

    static func administratorScript(_ command: String) -> String {
        "do shell script " + scriptLiteral(command) + " with administrator privileges"
    }

    static func administrationError(_ message: String) -> FanControlError {
        let detail = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if detail.hasSuffix("(-128)") { return .installCancelled }
        return .installFailed(detail.isEmpty ? "The administrator command failed." : detail)
    }

    private static func runAsAdministrator(_ command: String) throws {
        let process = Process()
        let stderr = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", administratorScript(command)]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderr
        do {
            try process.run()
        } catch {
            throw FanControlError.installFailed(error.localizedDescription)
        }
        let data = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw administrationError(String(decoding: data, as: UTF8.self))
        }
    }
}
