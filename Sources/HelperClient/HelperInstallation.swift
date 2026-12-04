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
        # Has the new helper speak for itself, from where only root can change it. Nothing the app's
        # environment holds may reach it, nor the lock, which it could keep for longer than this
        # script runs. The alarm outlives the exec to end one that hangs.
        ask() {
          /usr/bin/env -i /usr/bin/perl -e 'alarm shift; exec @ARGV or exit 1' "$@" < /dev/null 9<&-
        }
        # Fills a file that mktemp made with nothing but the bytes it is given. Copying the file
        # itself would bring along its access list, which can let anyone write, and its lock.
        fill() {
          /bin/cat > "$2"
          /usr/sbin/chown root:wheel "$2"
          /bin/chmod "$1" "$2"
        }
        trap cleanup EXIT
        # PIPE: nobody may be left to read what it has to say, and it must clean up all the same.
        trap 'exit 1' HUP INT QUIT TERM PIPE
        if [ ! -d "$helper_dir" ]; then
          /bin/mkdir -m 1755 "$helper_dir"
          made_dir=1
        fi
        # Whoever can write here can replace what launchd runs as root, and new files take on
        # the directory's access list. So it is made root's alone before anything goes in, and
        # the plist is made here too, since moving it doesn't change its access list.
        /usr/sbin/chown root:wheel "$helper_dir"
        /bin/chmod -N "$helper_dir"
        /bin/chmod go-w "$helper_dir"
        [ ! -d "$helper" ] && [ ! -d "$plist" ] || exit 1
        helper_stage=$(/usr/bin/mktemp "${helper}.XXXXXXXX")
        plist_stage=$(/usr/bin/mktemp "${helper}.plist.XXXXXXXX")
        fill 0755 "$helper_stage" < "$source"
        actual=$(/usr/bin/env -i /usr/bin/shasum -a 256 < "$helper_stage")
        if [ "${actual%% *}" != "$expected" ]; then
          echo "The bundled helper changed before installation." >&2
          exit 1
        fi
        fill 0644 "$plist_stage" <<'THERMAL_PLIST'
        \(launchdPlist)
        THERMAL_PLIST
        /usr/bin/plutil -lint "$plist_stage" >/dev/null
        # Have the copy that would be installed show that it starts, reads this Mac's fans and is
        # the version the app expects, while the old helper is still in place.
        answer=$(ask 15 "$helper_stage" --check) || answer=''
        if [ "$answer" != "$expected_answer" ]; then
          echo "The new helper did not pass its check, so it was not installed." >&2
          exit 1
        fi
        # Back up where only root can write. Links are not followed:
        # this installer never made one, and what it points at may not be root's alone.
        if [ -f "$helper" ] && [ ! -L "$helper" ]; then
          helper_backup=$(/usr/bin/mktemp "${helper}.XXXXXXXX")
          fill 0755 "$helper_backup" < "$helper"
        fi
        if [ -f "$plist" ] && [ ! -L "$plist" ]; then
          plist_backup=$(/usr/bin/mktemp "${helper}.plist.XXXXXXXX")
          fill 0644 "$plist_backup" < "$plist"
        fi
        service_absent || was_loaded=1
        replacing=1
        stop_service
        /bin/mv -fh "$helper_stage" "$helper"
        /bin/mv -fh "$plist_stage" "$plist"
        /bin/launchctl bootstrap system "$plist"
        # The old helper is let go only once launchd has started the new one and it has answered
        # over its Mach service, as the user at the screen: this becomes them, since the helper
        # turns root away. It gives up by itself after 20 seconds, and leaves the helper running
        # for the app to connect to.
        answer=$(ask 25 "$helper" --probe) || answer=''
        if [ "$answer" != "$expected_answer" ]; then
          echo "The new helper did not answer, so the installation was undone. If Thermal is also open elsewhere, such as in another account, quit it there and try again." >&2
          exit 1
        fi
        replacing=''
        sweep
        """
    }

    static var uninstallCommand: String {
        header + "\n" +
        """
        stopped=1
        stop_service || stopped=''
        /bin/rm -f "$helper" "$plist"
        sweep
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
      <key>ProcessType</key>
      <string>Interactive</string>
      <key>ExitTimeOut</key>
      <integer>20</integer>
      <key>KeepAlive</key>
      <dict><key>Crashed</key><true/></dict>
    </dict>
    </plist>
    """

    private static var header: String {
        """
        set -eu
        umask 077
        # One setup at a time: each undoes its own work, so two would undo each other's. The lock
        # is on root's home, which only root can open, and goes when this script does.
        exec 9< /var/root
        if ! /usr/bin/env -i /usr/bin/perl -MFcntl=:flock -e 'open(L, "<&=9") && flock(L, LOCK_EX | LOCK_NB) or exit 1'; then
          echo "Another setup of the helper is still running. Let it finish, then try again." >&2
          exit 1
        fi
        helper=\(shellQuote(FanControlIdentifiers.helperInstallPath))
        helper_dir=\(shellQuote((FanControlIdentifiers.helperInstallPath as NSString).deletingLastPathComponent))
        plist=\(shellQuote(FanControlIdentifiers.helperPlistPath))
        service=\(shellQuote("system/" + FanControlIdentifiers.helperLabel))
        # Removes what setups that were cut off, by a power failure for one, were working with.
        sweep() { /bin/rm -f "$helper".???????? "$helper".plist.???????? "$plist".????????; }
        # Only launchd saying it has no such service counts: any other failure to answer says
        # nothing about whether the helper is still there. The status is kept with the answer
        # because zsh, which can be a Mac's sh, loses it during the cleanup.
        service_absent() {
          answer=$(/bin/launchctl print "$service" 2>&1 || echo "refused with $?")
          case "$answer" in
            *'refused with 113' | *'Could not find service'*) return 0 ;;
          esac
          return 1
        }
        # Bootout can report a failure while the helper is still handing its fans back, so
        # wait for the service to go. The plist has launchd kill one that takes over 20 seconds.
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

    /// What the script had to say, out of what osascript made of it, such as
    /// `0:138: execution error: First line.<carriage return>Second line. (1)`.
    static func administrationError(_ message: String) -> FanControlError {
        var detail = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if detail.hasSuffix("(-128)") { return .installCancelled }
        detail = detail.replacingOccurrences(of: "\r", with: "\n")
        if let prefix = detail.range(of: #"(?m)^\d+:\d+: execution error: "#, options: .regularExpression) {
            detail = detail[prefix.upperBound...]
                .replacingOccurrences(of: #" \(-?\d+\)$"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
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
