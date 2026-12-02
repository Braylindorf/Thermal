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

    override class func tearDown() {
        ScriptSandbox.removeTools()
        super.tearDown()
    }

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

    // MARK: What the files carry

    func testOnlyTheBytesOfTheBundledHelperAreInstalled() throws {
        for (tool, change) in [("chmod", ["+a", "everyone allow write,delete"]), ("chflags", ["uchg"])] {
            let mac = try ScriptSandbox(helper: old.helper, plist: old.plist, registered: true)
            try mac.changeSource(tool, change)
            let result = try mac.install()
            XCTAssertEqual(result.status, 0, "\(change): \(result.errors)")
            try assertNewHelperInstalled(mac)
            XCTAssertEqual(try mac.accessListsAndFlags(), [], "\(change)")
        }
    }

    func testOnlyTheBytesOfThePreviousFilesAreRestored() throws {
        let mac = try ScriptSandbox(helper: old.helper, plist: old.plist, registered: true)
        let before = try mac.files()
        for name in [mac.helperName, mac.plistName] {
            try mac.changeInstalled(name, "chmod", ["+a", "everyone allow write"])
            try mac.changeInstalled(name, "chmod", ["go+w"])
        }
        try mac.set("failing-bootstraps", "1")
        XCTAssertNotEqual(try mac.install().status, 0)
        XCTAssertEqual(try mac.files(), before)
        XCTAssertEqual(try mac.accessListsAndFlags(), [])
        XCTAssertEqual(mac.runningHelper, old.helper)
    }

    func testAHelperDirectoryThatOthersCouldWriteIsClosedToThem() throws {
        for exists in [true, false] {
            let mac = try ScriptSandbox()
            if exists {
                try mac.changeHelperDirectory("0777")
            } else {
                try mac.removeHelperDirectory()
                // The directory that the script makes starts out with access for everyone.
                try mac.passOnAccess(from: "")
            }
            let result = try mac.install()
            XCTAssertEqual(result.status, 0, result.errors)
            try assertNewHelperInstalled(mac)
            XCTAssertEqual(try mac.accessListsAndFlags(), [])
            XCTAssertEqual(try mac.helperDirectoryMode(), exists ? 0o755 : 0o1755)
            XCTAssertEqual(mac.chowned.first, "PrivilegedHelperTools", "before anything is put in it")
        }
    }

    func testNothingTakesOnTheAccessListOfTheLaunchDaemonsDirectory() throws {
        for failingBootstraps in ["0", "1"] {
            let mac = try ScriptSandbox(helper: old.helper, plist: old.plist, registered: true)
            try mac.passOnAccess(from: "LaunchDaemons")
            try mac.set("failing-bootstraps", failingBootstraps)
            XCTAssertEqual(try mac.install().status == 0, failingBootstraps == "0")
            XCTAssertEqual(try mac.files().count, 2)
            XCTAssertEqual(try mac.accessListsAndFlags(), [])
        }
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
            XCTAssertTrue(result.errors.contains("it was not installed"), result.errors)
            // One that hangs can be stopped before it got to say anything.
            XCTAssertTrue(mac.checks.count == 1 || outcome == "hang", outcome)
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

    // MARK: Hearing from the new helper

    func testTheOldHelperIsKeptUntilTheNewOneAnswers() throws {
        let mac = try ScriptSandbox(helper: old.helper, plist: old.plist, registered: true)
        let result = try mac.install()
        XCTAssertEqual(result.status, 0, result.errors)
        XCTAssertEqual(mac.probes, ["new helper installed, new helper running, old files kept: 2"])
        try assertNewHelperInstalled(mac)
    }

    func testAHelperThatDoesNotAnswerIsUndoneWhateverLaunchdSays() throws {
        // A helper stalled before it listens is "running", and one that launchd couldn't start
        // stays "spawn scheduled".
        for (outcome, state) in [("fail", "running"), ("fail", "spawn scheduled"), ("another version", "running"),
                                 ("nothing", "not running"), ("crash", "running"), ("hang", "running")] {
            let mac = try ScriptSandbox(helper: old.helper, plist: old.plist, registered: true)
            let before = try mac.files()
            try mac.set("probe-outcome", outcome)
            try mac.set("launchd-state", state)
            let result = try mac.install()
            XCTAssertEqual(result.status, 1, "\(outcome), \(state)")
            XCTAssertTrue(result.errors.contains("installation was undone"), result.errors)
            // Another copy of the app may have taken the one connection the helper serves.
            XCTAssertTrue(result.errors.contains("quit it there and try again"), result.errors)
            XCTAssertEqual(try mac.files(), before, "\(outcome), \(state)")
            XCTAssertEqual(mac.runningHelper, old.helper, "\(outcome), \(state)")
            XCTAssertEqual(mac.bootstraps, 2, "the new helper, then the old one again")
        }
    }

    func testAHelperThatDoesNotAnswerLeavesNothingThatWasNotThereBefore() throws {
        let unloaded = try ScriptSandbox(helper: old.helper, plist: old.plist)
        let before = try unloaded.files()
        try unloaded.set("probe-outcome", "fail")
        XCTAssertNotEqual(try unloaded.install().status, 0)
        XCTAssertEqual(try unloaded.files(), before)
        XCTAssertNil(unloaded.runningHelper, "it wasn't loaded before")

        let first = try ScriptSandbox()
        try first.set("probe-outcome", "fail")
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
                               ("TERM", "check"), ("HUP", "probe"), ("INT", "probe"), ("TERM", "probe"),
                               ("QUIT", "probe"), ("TERM", "sleep")] {
            let mac = try ScriptSandbox(helper: old.helper, plist: old.plist, registered: true)
            let before = try mac.files()
            if tool == "sleep" { try mac.set("checks-until-stopped", "3") }
            try mac.set("signal-during-\(tool)", signal)
            XCTAssertNotEqual(try mac.install().status, 0, "\(signal) during \(tool)")
            XCTAssertEqual(try mac.files(), before, "\(signal) during \(tool)")
            XCTAssertEqual(mac.runningHelper, old.helper, "\(signal) during \(tool)")
        }
    }

    func testARollbackDoesNotNeedAnyoneToReadItsErrors() throws {
        let mac = try ScriptSandbox(helper: old.helper, plist: old.plist, registered: true)
        let before = try mac.files()
        try mac.set("probe-outcome", "fail")
        XCTAssertEqual(try mac.install(readingErrors: false).status, 1)
        XCTAssertEqual(try mac.files(), before)
        XCTAssertEqual(mac.runningHelper, old.helper)
    }

    func testEveryShellThatCanBeShRunsTheScriptsTheSame() throws {
        for shell in ["bash", "dash", "zsh"] {
            let mac = try ScriptSandbox(helper: old.helper, plist: old.plist, registered: true)
            try mac.useAsSh(shell)
            let before = try mac.files()
            try mac.set("probe-outcome", "fail")
            XCTAssertEqual(try mac.install().status, 1, shell)
            XCTAssertEqual(try mac.files(), before, shell)
            XCTAssertEqual(mac.runningHelper, old.helper, shell)

            try mac.forget("probe-outcome")
            let result = try mac.install()
            XCTAssertEqual(result.status, 0, "\(shell): \(result.errors)")
            try assertNewHelperInstalled(mac)

            XCTAssertEqual(try mac.uninstall().status, 0, shell)
            XCTAssertEqual(try mac.files(), [:], shell)
            XCTAssertNil(mac.runningHelper, shell)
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

    // MARK: Two at once

    func testASecondSetupIsTurnedAwayWhileOneRuns() throws {
        let installed = (old.helper, old.plist)
        for (files, firstRemoves, secondRemoves) in [(nil, false, false), (installed, false, false), (installed, false, true),
                                                     (installed, true, false), (installed, true, true)]
            as [((String, String)?, Bool, Bool)] {
            let mac = try ScriptSandbox(helper: files?.0, plist: files?.1, registered: files != nil)
            // The second runs from start to end at the first's first change: before the files are
            // moved, or while the old helper is being stopped.
            try mac.startAnother(removing: secondRemoves, during: firstRemoves ? "bootout" : "mv")
            let first = try firstRemoves ? mac.uninstall() : mac.install()
            let name = "removes: \(firstRemoves), then \(secondRemoves)"

            let second = try XCTUnwrap(mac.otherSetup, name)
            XCTAssertEqual(second.status, 1, name)
            XCTAssertEqual(second.errors, "Another setup of the helper is still running. Let it finish, then try again.\n", name)
            XCTAssertEqual(first.status, 0, "\(name): \(first.errors)")
            if firstRemoves {
                XCTAssertEqual(try mac.files(), [:], name)
                XCTAssertNil(mac.runningHelper, name)
            } else {
                try assertNewHelperInstalled(mac)
            }
        }
    }

    func testTheNextSetupAfterOneThatWasKilledWorksAndClearsUp() throws {
        for (moment, removes) in [("mv", false), ("bootstrap", false), ("probe", false), ("probe", true)] {
            let mac = try ScriptSandbox(helper: old.helper, plist: old.plist, registered: true)
            try mac.set("signal-during-\(moment)", "KILL")
            XCTAssertEqual(try mac.install().status, SIGKILL, moment)
            try mac.forget("signal-during-\(moment)")
            XCTAssertGreaterThan(try mac.files().count, 2, "\(moment): what it was working with is still there")
            let next = try removes ? mac.uninstall() : mac.install()
            XCTAssertEqual(next.status, 0, "\(moment): \(next.errors)")
            if removes {
                XCTAssertEqual(try mac.files(), [:])
            } else {
                try assertNewHelperInstalled(mac)
            }
        }
    }

    func testOnlyRootCanHoldTheLock() throws {
        let home = "/var/root"
        XCTAssertTrue(HelperInstallation.uninstallCommand.contains("\nexec 9< \(home)\n"))
        try XCTSkipIf(geteuid() == 0)
        XCTAssertEqual(open(home, O_RDONLY), -1)
        XCTAssertEqual(errno, EACCES)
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

    /// Runs from the directory it was staged in, as the real one would. Its probe stands for
    /// what a helper started by launchd made of the request.
    static let newHelper = """
    #!/bin/sh
    cd "${0%/*}/.." || exit 99
    [ -z "${LEAKED:-}" ] && [ ! -e /dev/fd/9 ] || exit 64
    tool='PrivilegedHelperTools/\(FanControlIdentifiers.helperLabel)'
    case "$*" in
    --check)
      mode=check
      echo "installed: $(cat "$tool" 2>/dev/null), running: $(cat running 2>/dev/null)" >> checks ;;
    --probe)
      mode=probe
      [ "$0" -ef "$tool" ] && cmp -s "$tool" running || exit 64
      kept=$(grep -lx 'old [a-z]*' PrivilegedHelperTools/* LaunchDaemons/* | wc -l)
      echo "new helper installed, new helper running, old files kept: $((kept))" >> probes ;;
    *) exit 64 ;;
    esac
    [ ! -e "signal-during-$mode" ] || kill -s "$(cat "signal-during-$mode")" "$(cat script-pid)"
    case "$(cat "$mode-outcome" 2>/dev/null)" in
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
    private var shell = URL(fileURLWithPath: "/bin/sh")
    private let manager = FileManager.default

    init(helper: String? = nil, plist: String? = nil, registered: Bool = false) throws {
        root = manager.temporaryDirectory.appendingPathComponent("thermal-script-\(UUID().uuidString)")
        source = root.appendingPathComponent("Bundled 'helper'")
        for directory in ["PrivilegedHelperTools", "LaunchDaemons", "var-root"] {
            try manager.createDirectory(at: root.appendingPathComponent(directory), withIntermediateDirectories: true)
        }
        try Self.newHelper.write(to: source, atomically: true, encoding: .utf8)
        if let helper { try Self.write(helper, to: installed(helperName), mode: 0o755) }
        if let plist { try Self.write(plist, to: installed(plistName), mode: 0o644) }
        if registered { try set("running", helper ?? "") }
    }

    deinit {
        for name in (try? manager.subpathsOfDirectory(atPath: root.path)) ?? [] {
            _ = lchflags(root.appendingPathComponent(name).path, 0)
        }
        try? manager.removeItem(at: root)
    }

    /// The stand-ins, which find the sandbox they work in through their environment. macOS looks
    /// at every new program before its first run, so one set serves all tests.
    private static let tools: URL = {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("thermal-tools-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for (name, body) in stubs {
                try write("#!/bin/sh\ncd \"$SANDBOX\" || exit 99\n" + startOther + body, to: directory.appendingPathComponent(name), mode: 0o755)
            }
        } catch { fatalError("Couldn't write the stand-ins: \(error)") }
        return directory
    }()

    static func removeTools() { try? FileManager.default.removeItem(at: tools) }

    /// Lets a second script run from start to end in the middle of the first. It opens files of
    /// its own, as one that another app started would.
    private static let startOther = """
    if [ "$(cat other-during 2>/dev/null)" = "${0##*/}" ] || [ "$(cat other-during 2>/dev/null)" = "${1:-}" ]; then
      rm other-during
      /bin/sh other-setup 2> other-errors 9<&-
      echo $? > other-status
    fi

    """

    // `running` holds the contents of the helper launchd has registered, if any.
    private static let stubs = [
        "launchctl": """
        echo "$*" >> calls
        service='system/\(FanControlIdentifiers.helperLabel)'
        case "$1" in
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
          echo "state = $(cat launchd-state 2>/dev/null || echo running)" ;;
        bootout)
          [ "$2" = "$service" ] && [ -e running ] || exit 113
          if [ -e checks-until-stopped ]; then
            touch stopping
            echo 'Boot-out failed: 36: Operation now in progress' >&2
            exit 36
          fi
          rm -f running ;;
        bootstrap)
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
        "chown": "[ \"$1\" = root:wheel ] && [ -e \"$2\" ] && echo \"${2##*/}\" >> chowned",
        "sleep": "[ ! -e signal-during-sleep ] || kill -s \"$(cat signal-during-sleep)\" \"$PPID\"",
    ]

    /// Moves the production script into the sandbox, and refuses to run it if anything that
    /// matters would still be the real one.
    func relocate(_ script: String) -> String {
        var moved = script.replacingOccurrences(of: "/Library/", with: root.path + "/")
            .replacingOccurrences(of: "/var/root", with: HelperInstallation.shellQuote(root.path + "/var-root"))
        for (tool, path) in [("launchctl", "/bin/launchctl"), ("mv", "/bin/mv"), ("sleep", "/bin/sleep"),
                             ("chown", "/usr/sbin/chown")] {
            moved = moved.replacingOccurrences(of: path, with: HelperInstallation.shellQuote("\(Self.tools.path)/\(tool)"))
        }
        // The time limits are for a slow Mac and stay, except for the copy that is going to hang.
        for (mode, limit) in [("check", "ask 15 "), ("probe", "ask 25 ")] where state("\(mode)-outcome") == "hang" {
            XCTAssertTrue(moved.contains(limit), "the \(mode) has no time limit")
            moved = moved.replacingOccurrences(of: limit, with: "ask 1 ")
        }
        return moved
    }

    private func relocateSafely(_ script: String) throws -> String {
        let script = relocate(script)
        let withoutSandbox = script.replacingOccurrences(of: root.path, with: "").replacingOccurrences(of: Self.tools.path, with: "")
        for real in ["/Library", "/var/root", "/bin/launchctl", "/usr/sbin/chown"] {
            guard !withoutSandbox.contains(real) else {
                throw FanControlError.installFailed("The script would use the real \(real).")
            }
        }
        return script
    }

    private func run(_ script: String, readingErrors: Bool = true) throws -> (status: Int32, errors: String) {
        let script = try relocateSafely(script)
        for count in ["calls", "moves", "checks", "probes", "chowned"] { try? manager.removeItem(at: root.appendingPathComponent(count)) }
        let process = Process()
        let errors = Pipe()
        process.executableURL = shell
        process.arguments = ["-c", "echo $$ > '\(root.path)/script-pid'\n" + script]
        process.environment = ["PATH": "/usr/bin:/bin", "SANDBOX": root.path, "LEAKED": "from the app"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        if !readingErrors { try errors.fileHandleForReading.close() }
        try process.run()
        let data = readingErrors ? errors.fileHandleForReading.readDataToEndOfFile() : Data()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    func install(sha256: String? = nil, readingErrors: Bool = true) throws -> (status: Int32, errors: String) {
        try run(installCommand(sha256: sha256), readingErrors: readingErrors)
    }

    private func installCommand(sha256: String? = nil) -> String {
        let hash = SHA256.hash(data: Data(Self.newHelper.utf8)).map { String(format: "%02x", Int($0)) }.joined()
        return HelperInstallation.installCommand(sourcePath: source.path, sha256: sha256 ?? hash)
    }

    /// Has another setup run in full the first time the next one uses this tool.
    func startAnother(removing: Bool, during tool: String) throws {
        try set("other-setup", relocateSafely(removing ? HelperInstallation.uninstallCommand : installCommand()))
        try set("other-during", tool)
    }

    var otherSetup: (status: Int32, errors: String)? {
        guard let status = state("other-status").flatMap({ Int32($0.trimmingCharacters(in: .newlines)) }) else { return nil }
        return (status, state("other-errors") ?? "")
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
    /// What was installed and running each time the new helper was asked to check itself.
    var checks: [String] { (state("checks") ?? "").split(separator: "\n").map(String.init) }
    /// What the new helper found around it each time it was asked over its Mach service.
    var probes: [String] { (state("probes") ?? "").split(separator: "\n").map(String.init) }
    /// What was given to root, in order.
    var chowned: [String] { (state("chowned") ?? "").split(separator: "\n").map(String.init) }
    var bootouts: Int { launchctlCalls.filter { $0.hasPrefix("bootout") }.count }

    func set(_ name: String, _ value: String) throws {
        try value.write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    /// macOS lets an administrator choose which of its shells `/bin/sh` is. They go by that name.
    func useAsSh(_ name: String) throws {
        shell = root.appendingPathComponent("sh")
        try manager.createSymbolicLink(at: shell, withDestinationURL: URL(fileURLWithPath: "/bin/\(name)"))
    }

    func forget(_ name: String) throws { try manager.removeItem(at: root.appendingPathComponent(name)) }

    var hasHelperDirectory: Bool {
        manager.fileExists(atPath: root.appendingPathComponent("PrivilegedHelperTools").path)
    }

    func removeHelperDirectory() throws {
        try manager.removeItem(at: root.appendingPathComponent("PrivilegedHelperTools"))
    }

    func link(_ name: String, to target: URL) throws {
        try manager.createSymbolicLink(at: installed(name), withDestinationURL: target)
    }

    func changeSource(_ tool: String, _ arguments: [String]) throws { try Self.change(source, tool, arguments) }

    func changeInstalled(_ name: String, _ tool: String, _ arguments: [String]) throws {
        try Self.change(installed(name), tool, arguments)
    }

    func changeHelperDirectory(_ mode: String) throws {
        let directory = root.appendingPathComponent("PrivilegedHelperTools")
        try Self.change(directory, "chmod", [mode])
        try Self.change(directory, "chmod", ["+a", Self.inheritedAccess])
    }

    /// Has whatever is made in this directory start out with access for everyone.
    func passOnAccess(from directory: String) throws {
        try Self.change(root.appendingPathComponent(directory), "chmod", ["+a", Self.inheritedAccess])
    }

    func helperDirectoryMode() throws -> Int? {
        let path = root.appendingPathComponent("PrivilegedHelperTools").path
        return try manager.attributesOfItem(atPath: path)[.posixPermissions] as? Int
    }

    /// The helper directory and the files in both, if they carry an access list or a flag.
    func accessListsAndFlags() throws -> [String] {
        let directory = root.appendingPathComponent("PrivilegedHelperTools")
        return try ([directory.path] + files().keys.sorted().map { installed($0).path }).filter { path in
            var details = stat()
            guard lstat(path, &details) == 0 else { throw CocoaError(.fileReadUnknown) }
            let list = acl_get_link_np(path, ACL_TYPE_EXTENDED)
            defer { list.map { _ = acl_free(UnsafeMutableRawPointer($0)) } }
            return list != nil || details.st_flags != 0
        }
    }

    private static let inheritedAccess = "everyone allow add_file,delete_child,write,file_inherit,directory_inherit"

    private static func change(_ url: URL, _ tool: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool == "chflags" ? "/usr/bin/chflags" : "/bin/chmod")
        process.arguments = arguments + [url.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "\(tool) \(arguments)")
    }

    private func state(_ name: String) -> String? {
        try? String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)
    }

    private func installed(_ name: String) -> URL {
        root.appendingPathComponent(name == helperName ? "PrivilegedHelperTools" : "LaunchDaemons").appendingPathComponent(name)
    }

    private static func write(_ contents: String, to url: URL, mode: Int) throws {
        try contents.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }
}
