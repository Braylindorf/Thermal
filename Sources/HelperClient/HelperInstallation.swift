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
        expected_answer=\(shellQuote("\(FanControlIdentifiers.helperVersion) \(FanControlIdentifiers.helperProtocolVersion)"))
        helper_stage=''
        plist_stage=''
        helper_backup=''
        plist_backup=''
        made_dir=''
        was_loaded=''
        replacing=''
        put_back() {
          if [ -z "$1" ]; then
            /bin/rm -f "$2"
          elif ! /bin/mv -fh "$1" "$2"; then
            echo "Could not restore $2. The previous version was kept at $1." >&2
            return 1
          fi
        }
        cleanup() {
          code=$?
          # From here on nothing may stop a restore halfway.
          trap '' HUP INT QUIT TERM PIPE
          set +e
          if [ -n "$replacing" ]; then
            code=1
            stopped=1
            # launchd can keep a service it reported a failure for.
            stop_service || stopped=''
            # Forget a backup that could not be put back, so that it isn't deleted below.
            put_back "$helper_backup" "$helper" || helper_backup=''
            put_back "$plist_backup" "$plist" || plist_backup=''
            if [ -z "$stopped" ]; then
              echo "The running helper did not stop. Restart your Mac, then try again." >&2
            elif [ -n "$was_loaded" ] && [ -n "$helper_backup" ] && [ -n "$plist_backup" ]; then
              /bin/launchctl bootstrap system "$plist" ||
                echo "The previous helper was put back, but could not be started." >&2
            fi
          fi
          for leftover in "$helper_stage" "$plist_stage" "$helper_backup" "$plist_backup"; do
            [ -z "$leftover" ] || /bin/rm -f "$leftover"
          done
          # Only ever removes an empty directory.
          [ -z "$made_dir" ] || [ "$code" -eq 0 ] || /bin/rmdir "$helper_dir"
          exit "$code"
        }
        # Whether launchd can run the helper it was just given. One that can't reach the SMC exits
        # with an error at once, and one that nothing needs leaves by itself after two seconds, so
        # a clean exit says as much as staying does. Being quick leaves it running for the app to
        # connect to: launchd won't start it again within ten seconds.
        service_starts() {
          /bin/launchctl kickstart "$service" || :
          tries=0
          seen_running=0
          while [ "$tries" -lt 30 ]; do
            answer=$(/bin/launchctl print "$service" 2>&1) || answer=''
            case "$answer" in
              *'last exit code = 0'*) return 0 ;;
              *'last exit code = (never exited)'*) ;;
              *'last exit code = '* | *'last exit reason = '* | *'last terminating signal = '*) return 1 ;;
            esac
            case "$answer" in
              *'state = running'*)
                seen_running=$((seen_running + 1))
                [ "$seen_running" -lt 2 ] || return 0 ;;
            esac
            tries=$((tries + 1))
            /bin/sleep 0.5
          done
          # Apple may reword this answer, which says nothing against a helper that passed its
          # check. launchd saying that it never ran, or that it is gone, does.
          case "$answer" in
            *'last exit code = (never exited)'*) return 1 ;;
          esac
          ! service_absent
        }
        trap cleanup EXIT
        trap 'exit 1' HUP INT QUIT TERM
        [ ! -d "$helper" ] && [ ! -d "$plist" ] || exit 1
        if [ ! -d "$helper_dir" ]; then
          /bin/mkdir -m 1755 "$helper_dir"
          made_dir=1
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
        /bin/cat > "$plist_stage" <<'THERMAL_PLIST'
        \(launchdPlist)
        THERMAL_PLIST
        /usr/sbin/chown root:wheel "$plist_stage"
        /bin/chmod 0644 "$plist_stage"
        /usr/bin/plutil -lint "$plist_stage" >/dev/null
        # Have the copy that would be installed show that it starts, reads this Mac's fans and is
        # the version the app expects, while the old helper is still in place. It is verified and
        # only root can change it by now. Nothing the app's environment holds may reach it, and
        # the alarm outlives the exec to end a copy that hangs.
        answer=$(/usr/bin/env -i /usr/bin/perl -e 'alarm 15; exec @ARGV or exit 1' "$helper_stage" --check < /dev/null) || answer=''
        if [ "$answer" != "$expected_answer" ]; then
          echo "The new helper did not pass its check, so nothing was changed." >&2
          exit 1
        fi
        # Back up beside the originals, where only root can write. Links are not followed:
        # this installer never made one, and what it points at may not be root's alone.
        if [ -f "$helper" ] && [ ! -L "$helper" ]; then
          helper_backup=$(/usr/bin/mktemp "${helper}.XXXXXXXX")
          /bin/cp -p "$helper" "$helper_backup"
        fi
        if [ -f "$plist" ] && [ ! -L "$plist" ]; then
          plist_backup=$(/usr/bin/mktemp "${plist}.XXXXXXXX")
          /bin/cp -p "$plist" "$plist_backup"
        fi
        service_absent || was_loaded=1
        replacing=1
        stop_service
        /bin/mv -fh "$helper_stage" "$helper"
        /bin/mv -fh "$plist_stage" "$plist"
        /bin/launchctl bootstrap system "$plist"
        if ! service_starts; then
          echo "macOS could not run the new helper, so the installation was undone." >&2
          exit 1
        fi
        replacing=''
        """
    }

    static var uninstallCommand: String {
        header + "\n" +
        """
        stopped=1
        stop_service || stopped=''
        /bin/rm -f "$helper" "$plist"
        if [ -z "$stopped" ]; then
          echo "The helper's files were removed, but it may still be running. Restart your Mac to stop it." >&2
          exit 1
        fi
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
        # Only launchd saying it has no such service counts: any other failure to answer says
        # nothing about whether the helper is still there.
        service_absent() {
          answer=$(/bin/launchctl print "$service" 2>&1) && return 1 || code=$?
          [ "$code" -ne 113 ] || return 0
          case "$answer" in
            *'Could not find service'*) return 0 ;;
          esac
          return 1
        }
        # Bootout can report a failure while the helper is still handing its fans back, so
        # wait for the service to go. launchd kills a helper that takes over 20 seconds.
        stop_service() {
          service_absent && return 0
          /bin/launchctl bootout "$service" || :
          tries=0
          until service_absent; do
            [ "$tries" -lt 25 ] || return 1
            tries=$((tries + 1))
            /bin/sleep 1
          done
        }
        """
    }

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
