import CryptoKit
import FanControlCore
import Foundation
@testable import HelperClient
import XCTest

/// Runs the generated root scripts, unprivileged, inside a temporary directory. The text is
/// the production text with its `/Library` paths moved there and the tools that need root
/// (or a launchd) replaced by stand-ins, so production needs no switch for changing either.
final class InstallScriptTests: XCTestCase {
    private let old = (helper: "old helper", plist: "old plist")

    // MARK: Installing

    func testFirstInstall() throws {
        let mac = try ScriptSandbox()
        let result = try mac.install()
        XCTAssertEqual(result.status, 0, result.errors)
        try assertNewHelperInstalled(mac)
    }

    func testUpdateReplacesBothFilesAndLeavesNoBackups() throws {
        let mac = try ScriptSandbox(helper: old.helper, plist: old.plist, registered: true)
        let result = try mac.install()
        XCTAssertEqual(result.status, 0, result.errors)
        try assertNewHelperInstalled(mac)
    }

    func testAChangedSourceTouchesNothing() throws {
        let mac = try ScriptSandbox(helper: old.helper, plist: old.plist, registered: true)
        let before = try mac.files()
        let result = try mac.install(sha256: String(repeating: "0", count: 64))
        XCTAssertNotEqual(result.status, 0)
        XCTAssertEqual(try mac.files(), before)
        XCTAssertEqual(mac.launchctlCalls, [])
        XCTAssertEqual(mac.runningHelper, old.helper)
    }

    func testUpdateWaitsForAHelperThatIsSlowToStop() throws {
        let mac = try ScriptSandbox(helper: old.helper, plist: old.plist, registered: true)
        try mac.set("checks-until-stopped", "5")
        let result = try mac.install()
        XCTAssertEqual(result.status, 0, result.errors)
        try assertNewHelperInstalled(mac)
    }

    // MARK: Trying the new helper first

    func testNewHelperIsCheckedBeforeTheOldOneIsTouched() throws {
        let mac = try ScriptSandbox(helper: old.helper, plist: old.plist, registered: true)
        let result = try mac.install()
        XCTAssertEqual(result.status, 0, result.errors)
        XCTAssertEqual(mac.checks, ["installed: \(old.helper), running: \(old.helper)"])
    }

    func testAHelperThatFailsItsCheckChangesNothing() throws {
        for outcome in ["fail", "another version", "nothing", "crash", "hang"] {
            let mac = try ScriptSandbox(helper: old.helper, plist: old.plist, registered: true)
            let before = try mac.files()
            try mac.set("check-outcome", outcome)
            let result = try mac.install()
            XCTAssertNotEqual(result.status, 0, outcome)
            XCTAssertTrue(result.errors.contains("nothing was changed"), result.errors)
            XCTAssertEqual(mac.checks.count, 1, outcome)
            XCTAssertEqual(try mac.files(), before, outcome)
            XCTAssertEqual(mac.launchctlCalls, [], "the old helper was left alone")
            XCTAssertEqual(mac.runningHelper, old.helper, outcome)
        }
    }

    func testAChangedSourceIsNeverRun() throws {
        let mac = try ScriptSandbox()
        XCTAssertNotEqual(try mac.install(sha256: String(repeating: "0", count: 64)).status, 0)
        XCTAssertEqual(mac.checks, [])
    }

    func testAFailedFirstInstallRemovesTheDirectoryItMade() throws {
        for outcome in ["fail", "pass"] {
            let mac = try ScriptSandbox()
            try mac.removeHelperDirectory()
            try mac.set("check-outcome", outcome)
            let result = try mac.install()
            XCTAssertEqual(result.status == 0, outcome == "pass", result.errors)
            XCTAssertEqual(mac.hasHelperDirectory, outcome == "pass")
            XCTAssertEqual(try mac.files().count, outcome == "pass" ? 2 : 0)
        }
    }

    // MARK: Seeing it run

    func testAHelperThatLaunchdRunsIsKept() throws {
        // It leaves by itself when nothing needs it and stays while an app is connected. If
        // launchd ever words its answer differently, the check beforehand has to do.
        for behaviour in ["leaves", "stays", "starts late", "unknown wording"] {
            let mac = try ScriptSandbox(helper: old.helper, plist: old.plist, registered: true)
            try mac.set("new-helper", behaviour)
            let result = try mac.install()
            XCTAssertEqual(result.status, 0, "\(behaviour): \(result.errors)")
            try assertNewHelperInstalled(mac)
            XCTAssertEqual(mac.kickstarts, 1)
        }
    }

    func testAHelperThatLaunchdCannotRunIsUndone() throws {
        for behaviour in ["exits with an error", "fails late", "is killed", "exits and is started again", "never starts", "disappears"] {
            let update = try ScriptSandbox(helper: old.helper, plist: old.plist, registered: true)
            let before = try update.files()
            try update.set("new-helper", behaviour)
            let result = try update.install()
            XCTAssertNotEqual(result.status, 0, behaviour)
            XCTAssertTrue(result.errors.contains("installation was undone"), result.errors)
            XCTAssertEqual(try update.files(), before, behaviour)
            XCTAssertEqual(update.runningHelper, old.helper, behaviour)
            XCTAssertEqual(update.kickstarts, 1, "only the new helper is started by hand")
        }

        let unloaded = try ScriptSandbox(helper: old.helper, plist: old.plist)
        let before = try unloaded.files()
        try unloaded.set("new-helper", "exits with an error")
        XCTAssertNotEqual(try unloaded.install().status, 0)
        XCTAssertEqual(try unloaded.files(), before)
        XCTAssertNil(unloaded.runningHelper, "it wasn't loaded before")

        let first = try ScriptSandbox()
        try first.set("new-helper", "exits with an error")
        XCTAssertNotEqual(try first.install().status, 0)
        XCTAssertEqual(try first.files(), [:])
        XCTAssertNil(first.runningHelper)
    }

    // MARK: Rolling back

    func testFailedUpdateRestoresAndRestartsThePreviousHelper() throws {
        let mac = try ScriptSandbox(helper: old.helper, plist: old.plist, registered: true)
        let before = try mac.files()
        // Also when launchd holds on to the new helper despite reporting a failure.
        for registersAnyway in [false, true] {
            try mac.set("failing-bootstraps", "1")
            if registersAnyway { try mac.set("registers-anyway", "") }
            let result = try mac.install()
            XCTAssertNotEqual(result.status, 0)
            XCTAssertTrue(result.errors.contains("Bootstrap failed"), result.errors)
            XCTAssertEqual(try mac.files(), before)
            XCTAssertEqual(mac.runningHelper, old.helper)
            XCTAssertEqual(mac.bootouts, registersAnyway ? 2 : 1)
        }
    }

    func testRollbackDoesNotStartAHelperThatWasNotLoadedBefore() throws {
        let mac = try ScriptSandbox(helper: old.helper, plist: old.plist)
        let before = try mac.files()
        try mac.set("failing-bootstraps", "1")
        XCTAssertNotEqual(try mac.install().status, 0)
        XCTAssertEqual(try mac.files(), before)
        XCTAssertNil(mac.runningHelper)
        XCTAssertEqual(mac.bootstraps, 1)
    }

    func testPreviousHelperIsRestoredEvenIfItWontRestart() throws {
        let mac = try ScriptSandbox(helper: old.helper, plist: old.plist, registered: true)
        let before = try mac.files()
        try mac.set("failing-bootstraps", "2")
        let result = try mac.install()
        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.errors.contains("could not be started"), result.errors)
        XCTAssertEqual(try mac.files(), before)
        XCTAssertNil(mac.runningHelper)
    }

    func testFailedFirstInstallLeavesNothing() throws {
        for registersAnyway in [false, true] {
            let mac = try ScriptSandbox()
            try mac.set("failing-bootstraps", "1")
            if registersAnyway { try mac.set("registers-anyway", "") }
            let result = try mac.install()
            XCTAssertNotEqual(result.status, 0)
            XCTAssertEqual(try mac.files(), [:])
            XCTAssertNil(mac.runningHelper)
            XCTAssertEqual(mac.bootstraps, 1)
        }
    }

    func testFailureWithOnlyOneOldFilePutsJustThatOneBack() throws {
        for (helper, plist) in [(old.helper, nil), (nil, old.plist)] {
            let mac = try ScriptSandbox(helper: helper, plist: plist)
            let before = try mac.files()
            try mac.set("failing-bootstraps", "1")
            XCTAssertNotEqual(try mac.install().status, 0)
            XCTAssertEqual(try mac.files(), before)
            XCTAssertEqual(mac.bootstraps, 1, "half an installation can't be started")
        }
    }

    func testFailureBetweenTheTwoMoves() throws {
        let update = try ScriptSandbox(helper: old.helper, plist: old.plist, registered: true)
        let before = try update.files()
        try update.set("failing-move", "2")
        XCTAssertNotEqual(try update.install().status, 0)
        XCTAssertEqual(try update.files(), before)
        XCTAssertEqual(update.runningHelper, old.helper)

        let first = try ScriptSandbox()
        try first.set("failing-move", "2")
        XCTAssertNotEqual(try first.install().status, 0)
        XCTAssertEqual(try first.files(), [:])
        XCTAssertEqual(first.bootstraps, 0)
    }

    func testInterruptionsRollBackAndCannotStopTheRollback() throws {
        // The stand-in signals the script every time it runs, so during the restore as well.
        for (signal, tool) in [("HUP", "mv"), ("INT", "mv"), ("TERM", "mv"), ("QUIT", "mv"), ("TERM", "bootstrap"),
                               ("TERM", "check"), ("TERM", "kickstart"), ("HUP", "sleep"), ("INT", "sleep"),
                               ("TERM", "sleep")] {
            let mac = try ScriptSandbox(helper: old.helper, plist: old.plist, registered: true)
            let before = try mac.files()
            try mac.set("signal-during-\(tool)", signal)
            XCTAssertNotEqual(try mac.install().status, 0, "\(signal) during \(tool)")
            XCTAssertEqual(try mac.files(), before, "\(signal) during \(tool)")
            XCTAssertEqual(mac.runningHelper, old.helper, "\(signal) during \(tool)")
        }
    }

    func testUpdateLeavesAHelperThatWontStopAsItWas() throws {
        let mac = try ScriptSandbox(helper: old.helper, plist: old.plist, registered: true)
        let before = try mac.files()
        try mac.set("checks-until-stopped", "1000")
        let result = try mac.install()
        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.errors.contains("Restart your Mac"), result.errors)
        XCTAssertEqual(try mac.files(), before)
        XCTAssertEqual(mac.bootstraps, 0)
    }

    func testABackupThatCannotBeRestoredIsKept() throws {
        let mac = try ScriptSandbox(helper: old.helper, plist: old.plist, registered: true)
        try mac.set("failing-bootstraps", "1")
        try mac.set("failing-move", "3") // the helper's restore
        let result = try mac.install()
        XCTAssertNotEqual(result.status, 0)

        let files = try mac.files()
        let kept = try XCTUnwrap(files.first { $0.value.contents == old.helper })
        XCTAssertTrue(result.errors.contains(kept.key), result.errors)
        XCTAssertEqual(files[mac.plistName]?.contents, old.plist)
        XCTAssertEqual(files.count, 3)
        XCTAssertEqual(mac.bootstraps, 1, "the old plist must not start the new helper")
    }

    func testLinksAreReplacedButNeverFollowedOrRestored() throws {
        for failingBootstraps in ["0", "1"] {
            let mac = try ScriptSandbox()
            let target = mac.root.appendingPathComponent("elsewhere")
            try "someone else's file".write(to: target, atomically: true, encoding: .utf8)
            try mac.link(mac.helperName, to: target)
            try mac.link(mac.plistName, to: target)
            try mac.set("failing-bootstraps", failingBootstraps)

            let result = try mac.install()
            XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "someone else's file")
            if failingBootstraps == "0" {
                XCTAssertEqual(result.status, 0, result.errors)
                try assertNewHelperInstalled(mac)
            } else {
                XCTAssertNotEqual(result.status, 0)
                XCTAssertEqual(try mac.files(), [:])
            }
        }
    }

    // MARK: Removing

    func testRemovalStopsTheHelperAndDeletesBothFiles() throws {
        for registered in [true, false] {
            let mac = try ScriptSandbox(helper: old.helper, plist: old.plist, registered: registered)
            let result = try mac.uninstall()
            XCTAssertEqual(result.status, 0, result.errors)
            XCTAssertEqual(try mac.files(), [:])
            XCTAssertNil(mac.runningHelper)
        }
    }

    func testRemovalWaitsForAHelperThatIsSlowToStop() throws {
        let mac = try ScriptSandbox(helper: old.helper, plist: old.plist, registered: true)
        try mac.set("checks-until-stopped", "5")
        let result = try mac.uninstall()
        XCTAssertEqual(result.status, 0, result.errors)
        XCTAssertEqual(try mac.files(), [:])
        XCTAssertNil(mac.runningHelper)
    }

    func testAFailedQueryIsNotTakenForAStoppedHelper() throws {
        // A passing glitch: the helper is still stopped before its files go.
        var mac = try ScriptSandbox(helper: old.helper, plist: old.plist, registered: true)
        try mac.set("failing-prints", "1")
        XCTAssertEqual(try mac.uninstall().status, 0)
        XCTAssertNil(mac.runningHelper)

        // launchd never answers: removal can't claim the helper is gone.
        mac = try ScriptSandbox(helper: old.helper, plist: old.plist, registered: true)
        try mac.set("failing-prints", "1000")
        let result = try mac.uninstall()
        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.errors.contains("Restart your Mac"), result.errors)
        XCTAssertEqual(try mac.files(), [:])
    }

    func testRemovalDeletesTheFilesOfAHelperThatWontStopAndSaysSo() throws {
        let mac = try ScriptSandbox(helper: old.helper, plist: old.plist, registered: true)
        try mac.set("checks-until-stopped", "1000")
        let result = try mac.uninstall()
        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.errors.contains("Restart your Mac"), result.errors)
        XCTAssertEqual(try mac.files(), [:])
    }

    private func assertNewHelperInstalled(_ mac: ScriptSandbox, line: UInt = #line) throws {
        XCTAssertEqual(try mac.files(), [
            mac.helperName: .init(contents: ScriptSandbox.newHelper, mode: 0o755),
            mac.plistName: .init(contents: mac.relocate(HelperInstallation.launchdPlist) + "\n", mode: 0o644),
        ], line: line)
        XCTAssertEqual(mac.runningHelper, ScriptSandbox.newHelper, line: line)
    }
}

private final class ScriptSandbox {
    struct File: Equatable {
        var contents: String
        var mode: Int
    }

    /// Runs from the directory it was staged in, as the real one would.
    static let newHelper = """
    #!/bin/sh
    cd "${0%/*}/.." || exit 99
    [ "$*" = --check ] && [ -z "${LEAKED:-}" ] || exit 64
    echo "installed: $(cat 'PrivilegedHelperTools/\(FanControlIdentifiers.helperLabel)' 2>/dev/null), running: $(cat running 2>/dev/null)" >> checks
    [ ! -e signal-during-check ] || kill -s "$(cat signal-during-check)" "$(cat script-pid)"
    case "$(cat check-outcome 2>/dev/null)" in
    fail) exit 1 ;;
    'another version') echo '0.0.1 \(FanControlIdentifiers.helperProtocolVersion)' ;;
    nothing) ;;
    crash) kill -s SEGV $$ ;;
    hang) exec /bin/sleep 60 ;;
    *) echo '\(FanControlIdentifiers.helperVersion) \(FanControlIdentifiers.helperProtocolVersion)' ;;
    esac
    """
    let root: URL
    let helperName = (FanControlIdentifiers.helperInstallPath as NSString).lastPathComponent
    let plistName = (FanControlIdentifiers.helperPlistPath as NSString).lastPathComponent
    private let source: URL
    private let manager = FileManager.default

    init(helper: String? = nil, plist: String? = nil, registered: Bool = false) throws {
        root = manager.temporaryDirectory.appendingPathComponent("thermal-script-\(UUID().uuidString)")
        source = root.appendingPathComponent("Bundled 'helper'")
        for directory in ["stubs", "PrivilegedHelperTools", "LaunchDaemons"] {
            try manager.createDirectory(at: root.appendingPathComponent(directory), withIntermediateDirectories: true)
        }
        try Self.newHelper.write(to: source, atomically: true, encoding: .utf8)
        if let helper { try write(helper, to: installed(helperName), mode: 0o755) }
        if let plist { try write(plist, to: installed(plistName), mode: 0o644) }
        if registered { try set("running", helper ?? "") }
        for (name, body) in Self.stubs {
            try write("#!/bin/sh\ncd '\(root.path)' || exit 99\n" + body, to: root.appendingPathComponent("stubs/\(name)"), mode: 0o755)
        }
    }

    deinit { try? manager.removeItem(at: root) }

    // `running` holds the contents of the helper launchd has registered, if any.
    private static let stubs = [
        "launchctl": """
        echo "$*" >> calls
        service='system/\(FanControlIdentifiers.helperLabel)'
        case "$1" in
        kickstart)
          [ "$2" = "$service" ] && [ -e running ] || exit 113
          echo 0 > started
          [ "$(cat new-helper 2>/dev/null)" != disappears ] || rm -f running
          [ ! -e signal-during-kickstart ] || kill -s "$(cat signal-during-kickstart)" "$PPID" ;;
        print)
          left=$(cat failing-prints 2>/dev/null || echo 0)
          if [ "$left" -gt 0 ]; then
            echo $((left - 1)) > failing-prints
            exit 5
          fi
          [ "$2" = "$service" ] && [ -e running ] || exit 113
          if [ -e stopping ]; then
            left=$(($(cat checks-until-stopped) - 1))
            echo "$left" > checks-until-stopped
            [ "$left" -gt 0 ] || rm -f running stopping checks-until-stopped
          fi
          # How launchd words what became of the helper, some time passing with each question.
          never='last exit code = (never exited)'
          [ -e started ] || { echo "state = not running\n$never"; exit 0; }
          age=$(($(cat started) + 1))
          echo "$age" > started
          case "$(cat new-helper 2>/dev/null):$age" in
          'unknown wording':*) echo 'status: fine' ;;
          stays:* | 'starts late':[4-7] | leaves:1 | 'fails late':1 | :[12]) echo "state = running\n$never" ;;
          'starts late':[123] | 'never starts':*) echo "state = not running\n$never" ;;
          'exits with an error':* | 'fails late':*) echo 'state = not running\nlast exit code = 78: EX_CONFIG' ;;
          'exits and is started again':*) echo 'state = running\nlast exit code = 1' ;;
          'is killed':*) echo 'state = not running\nlast terminating signal = Killed: 9' ;;
          *) echo 'state = not running\nlast exit code = 0' ;;
          esac ;;
        bootout)
          [ "$2" = "$service" ] && [ -e running ] || exit 113
          if [ -e checks-until-stopped ]; then
            touch stopping
            echo 'Boot-out failed: 36: Operation now in progress' >&2
            exit 36
          fi
          rm -f running ;;
        bootstrap)
          rm -f started
          [ "$2" = system ] && [ -f "$3" ] && [ ! -e running ] || exit 37
          [ ! -e signal-during-bootstrap ] || kill -s "$(cat signal-during-bootstrap)" "$PPID"
          left=$(cat failing-bootstraps 2>/dev/null || echo 0)
          if [ "$left" -gt 0 ]; then
            echo $((left - 1)) > failing-bootstraps
            [ ! -e registers-anyway ] || cp 'PrivilegedHelperTools/\(FanControlIdentifiers.helperLabel)' running
            echo 'Bootstrap failed: 5: Input/output error' >&2
            exit 5
          fi
          cp 'PrivilegedHelperTools/\(FanControlIdentifiers.helperLabel)' running ;;
        *) exit 64 ;;
        esac
        """,
        "mv": """
        count=$(($(cat moves 2>/dev/null || echo 0) + 1))
        echo "$count" > moves
        [ "$count" != "$(cat failing-move 2>/dev/null)" ] || exit 1
        /bin/mv "$@" || exit 1
        [ ! -e signal-during-mv ] || kill -s "$(cat signal-during-mv)" "$PPID"
        """,
        "install": """
        [ "$1 $2 $3 $4" = '-o root -g wheel' ] || exit 64
        shift 4
        exec /usr/bin/install "$@"
        """,
        "chown": "[ \"$1\" = root:wheel ] && [ -e \"$2\" ]",
        "sleep": "[ ! -e signal-during-sleep ] || kill -s \"$(cat signal-during-sleep)\" \"$PPID\"",
    ]

    /// Moves the production script into the sandbox, and refuses to run it if anything that
    /// matters would still be the real one.
    func relocate(_ script: String) -> String {
        var moved = script.replacingOccurrences(of: "/Library/", with: root.path + "/")
        for (tool, path) in [("launchctl", "/bin/launchctl"), ("mv", "/bin/mv"), ("sleep", "/bin/sleep"),
                             ("install", "/usr/bin/install"), ("chown", "/usr/sbin/chown")] {
            moved = moved.replacingOccurrences(of: path, with: "\(root.path)/stubs/\(tool)")
        }
        // Long enough for a slow Mac, too long for a test.
        return moved.replacingOccurrences(of: "alarm 15;", with: "alarm 1;")
    }

    private func run(_ script: String) throws -> (status: Int32, errors: String) {
        let script = relocate(script)
        let withoutSandbox = script.replacingOccurrences(of: root.path, with: "")
        for real in ["/Library", "/bin/launchctl", "/usr/sbin/chown", "/usr/bin/install"] {
            guard !withoutSandbox.contains(real) else {
                throw FanControlError.installFailed("The script would use the real \(real).")
            }
        }
        for count in ["calls", "moves", "checks", "started"] { try? manager.removeItem(at: root.appendingPathComponent(count)) }
        let process = Process()
        let errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "echo $$ > '\(root.path)/script-pid'\n" + script]
        process.environment = ["PATH": "/usr/bin:/bin", "LEAKED": "from the app"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        try process.run()
        let data = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    func install(sha256: String? = nil) throws -> (status: Int32, errors: String) {
        let hash = SHA256.hash(data: Data(Self.newHelper.utf8)).map { String(format: "%02x", Int($0)) }.joined()
        return try run(HelperInstallation.installCommand(sourcePath: source.path, sha256: sha256 ?? hash))
    }

    func uninstall() throws -> (status: Int32, errors: String) { try run(HelperInstallation.uninstallCommand) }

    /// Everything in the two system directories, so a leftover of any name shows up.
    func files() throws -> [String: File] {
        var found: [String: File] = [:]
        for directory in ["PrivilegedHelperTools", "LaunchDaemons"] {
            let url = root.appendingPathComponent(directory)
            for name in (try? manager.contentsOfDirectory(atPath: url.path)) ?? [] {
                let path = url.appendingPathComponent(name).path
                let attributes = try manager.attributesOfItem(atPath: path)
                let isFile = attributes[.type] as? FileAttributeType == .typeRegular
                found[name] = File(
                    contents: isFile ? try String(contentsOfFile: path, encoding: .utf8) : "not a file",
                    mode: (attributes[.posixPermissions] as? Int) ?? 0
                )
            }
        }
        return found
    }

    var runningHelper: String? { state("running") }
    var launchctlCalls: [String] { (state("calls") ?? "").split(separator: "\n").map(String.init) }
    var bootstraps: Int { launchctlCalls.filter { $0.hasPrefix("bootstrap") }.count }
    var kickstarts: Int { launchctlCalls.filter { $0.hasPrefix("kickstart") }.count }
    /// What was installed and running each time the new helper was asked to check itself.
    var checks: [String] { (state("checks") ?? "").split(separator: "\n").map(String.init) }
    var bootouts: Int { launchctlCalls.filter { $0.hasPrefix("bootout") }.count }

    func set(_ name: String, _ value: String) throws {
        try value.write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    var hasHelperDirectory: Bool {
        manager.fileExists(atPath: root.appendingPathComponent("PrivilegedHelperTools").path)
    }

    func removeHelperDirectory() throws {
        try manager.removeItem(at: root.appendingPathComponent("PrivilegedHelperTools"))
    }

    func link(_ name: String, to target: URL) throws {
        try manager.createSymbolicLink(at: installed(name), withDestinationURL: target)
    }

    private func state(_ name: String) -> String? {
        try? String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)
    }

    private func installed(_ name: String) -> URL {
        root.appendingPathComponent(name == helperName ? "PrivilegedHelperTools" : "LaunchDaemons").appendingPathComponent(name)
    }

    private func write(_ contents: String, to url: URL, mode: Int) throws {
        try contents.write(to: url, atomically: true, encoding: .utf8)
        try manager.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }
}
