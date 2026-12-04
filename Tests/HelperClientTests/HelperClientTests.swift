import FanControlCore
@testable import FanControlHelper
@testable import HelperClient
import XCTest

final class HelperClientTests: XCTestCase {
    func testHostileSourcePathRoundTripsThroughAppleScriptAndShell() throws {
        let path = "/repo/Spaces 'single' \"double\" $HOME `uname` \\dir\nnext\tline\r/Helper"
        let command = HelperInstallation.installCommand(sourcePath: path, sha256: String(repeating: "a", count: 64))
        let script = HelperInstallation.administratorScript(command)
        XCTAssertEqual(script, "do shell script " + HelperInstallation.scriptLiteral(command) + " with administrator privileges")

        // Evaluate the AppleScript literal only. Never execute the privileged
        // command. Then evaluate just the source assignment through /bin/sh.
        let literal = HelperInstallation.scriptLiteral(command)
        let decoded = try run("/usr/bin/osascript", ["-e", "return " + literal])
        XCTAssertEqual(decoded, command + "\n")
        let assignment = "source=" + HelperInstallation.shellQuote(path)
        XCTAssertTrue(command.contains(assignment))
        XCTAssertEqual(try run("/bin/sh", ["-c", assignment + "\nprintf '%s' \"$source\""]), path)
        XCTAssertEqual(try run("/bin/sh", ["-n", "-c", command]), "")
        XCTAssertEqual(try run("/bin/sh", ["-n", "-c", HelperInstallation.uninstallCommand]), "")
    }

    func testRootScriptsConstrainInstallAndRemovalToExpectedPaths() throws {
        let helper = FanControlIdentifiers.helperInstallPath
        let plist = FanControlIdentifiers.helperPlistPath
        let label = FanControlIdentifiers.helperLabel
        let install = HelperInstallation.installCommand(sourcePath: "/Test/FanControlHelper", sha256: "a")
        let remove = HelperInstallation.uninstallCommand

        for command in [install, remove] {
            XCTAssertTrue(command.contains("helper='\(helper)'"))
            XCTAssertTrue(command.contains("plist='\(plist)'"))
            XCTAssertTrue(command.contains("service='system/\(label)'"))
            XCTAssertTrue(command.contains("/bin/launchctl bootout \"$service\""))
        }
        let verified = try XCTUnwrap(install.range(of: "/usr/bin/plutil -lint")).lowerBound
        let check = try XCTUnwrap(install.range(of: "\"$helper_stage\" --check")).lowerBound
        let backUpHelper = try XCTUnwrap(install.range(of: "fill 0755 \"$helper_backup\" < \"$helper\"")).lowerBound
        let backUpPlist = try XCTUnwrap(install.range(of: "fill 0644 \"$plist_backup\" < \"$plist\"")).lowerBound
        let stop = try XCTUnwrap(install.range(of: "\nstop_service\n")).lowerBound
        let moveHelper = try XCTUnwrap(install.range(of: "/bin/mv -fh \"$helper_stage\" \"$helper\"")).lowerBound
        let movePlist = try XCTUnwrap(install.range(of: "/bin/mv -fh \"$plist_stage\" \"$plist\"")).lowerBound
        let bootstrap = try XCTUnwrap(install.range(of: "\n/bin/launchctl bootstrap system \"$plist\"\n")).lowerBound
        let probe = try XCTUnwrap(install.range(of: "\"$helper\" --probe")).lowerBound
        let commit = try XCTUnwrap(install.range(of: "\nreplacing=''", options: .backwards)).lowerBound
        XCTAssertLessThan(verified, check)
        XCTAssertLessThan(check, backUpHelper)
        XCTAssertLessThan(backUpHelper, backUpPlist)
        XCTAssertLessThan(backUpPlist, stop)
        XCTAssertLessThan(stop, moveHelper)
        XCTAssertLessThan(moveHelper, movePlist)
        XCTAssertLessThan(movePlist, bootstrap)
        XCTAssertLessThan(bootstrap, probe)
        XCTAssertLessThan(probe, commit)
        XCTAssertTrue(install.contains("\nfill 0755 \"$helper_stage\" < \"$source\"\nactual="), "what was staged is hashed")
        XCTAssertTrue(install.contains("\nfill 0644 \"$plist_stage\" <<'THERMAL_PLIST'\n"))
        XCTAssertTrue(install.contains("trap cleanup EXIT"))
        XCTAssertEqual(remove.components(separatedBy: "/bin/rm").count, 3)
        XCTAssertTrue(remove.contains("\n/bin/rm -f \"$helper\" \"$plist\"\n"))
        XCTAssertTrue(remove.contains("{ /bin/rm -f \"$helper\".???????? \"$helper\".plist.???????? \"$plist\".????????; }\n"))
        XCTAssertFalse(remove.contains("mktemp"))
        XCTAssertFalse(remove.contains("bootstrap"))

        let plistData = Data(HelperInstallation.launchdPlist.utf8)
        let decoded = try XCTUnwrap(PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any])
        XCTAssertEqual(Set(decoded.keys), ["Label", "ProgramArguments", "MachServices", "ProcessType", "ExitTimeOut", "KeepAlive"])
        XCTAssertEqual(decoded["Label"] as? String, label)
        XCTAssertEqual(decoded["ProgramArguments"] as? [String], [helper])
        XCTAssertEqual(decoded["MachServices"] as? [String: Bool], [FanControlIdentifiers.helperMachServiceName: true])
        // Keeps the 2-second thermal checks from starving behind heavy user workloads.
        XCTAssertEqual(decoded["ProcessType"] as? String, "Interactive")
        // Without this launchd may kill a helper still handing its fans back after five seconds.
        XCTAssertEqual(decoded["ExitTimeOut"] as? Int, 20)
        // One that crashed may have left a fan held, and no app may be there to start it again.
        // One that left by itself stays away.
        XCTAssertEqual(decoded["KeepAlive"] as? [String: Bool], ["Crashed": true])
    }

    func testTheRealHelperGivesTheAnswerTheInstallerExpects() throws {
        let check = try runRealHelper("--check")
        let reason = check.errors
        // A virtual Mac has no fan controller to read. Nothing else excuses the helper.
        if check.reason == .exit, check.status == 1, reason.hasPrefix("Fan hardware isn't available."),
           reason.contains("AppleSMC") || Self.isVirtualMac {
            throw XCTSkip(reason)
        }
        XCTAssertEqual(check.reason, .exit, "the helper crashed")
        XCTAssertEqual(check.status, 0, reason)
        let install = HelperInstallation.installCommand(sourcePath: "/Test/FanControlHelper", sha256: "a")
        XCTAssertTrue(install.contains("\nexpected_answer='\(check.output.trimmingCharacters(in: .newlines))'\n"), check.output)
    }

    func testTheRealHelperKnowsWhatTheInstallerAsksOfIt() throws {
        // `--probe` itself would start a helper that is installed on this Mac.
        let usage = try runRealHelper("--unknown")
        XCTAssertEqual(usage.status, 1)
        XCTAssertEqual(usage.errors, "Usage: FanControlHelper [--check | --probe | --selftest]\n")
        let install = HelperInstallation.installCommand(sourcePath: "/Test/FanControlHelper", sha256: "a")
        XCTAssertTrue(install.contains("ask 15 \"$helper_stage\" --check)"))
        XCTAssertTrue(install.contains("ask 25 \"$helper\" --probe)"))
        XCTAssertGreaterThan(25, HelperProbe.patience, "the probe says why it gave up before it is stopped")
    }

    private static var isVirtualMac: Bool {
        var present: Int32 = 0
        var size = MemoryLayout.size(ofValue: present)
        return sysctlbyname("kern.hv_vmm_present", &present, &size, nil, 0) == 0 && present != 0
    }

    private func runRealHelper(_ argument: String) throws
        -> (reason: Process.TerminationReason, status: Int32, output: String, errors: String) {
        let process = Process()
        let (output, errors) = (Pipe(), Pipe())
        process.executableURL = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
            .appendingPathComponent(FanControlIdentifiers.helperExecutableName)
        process.arguments = [argument]
        process.standardOutput = output
        process.standardError = errors
        let ended = expectation(description: "the helper ends")
        process.terminationHandler = { _ in ended.fulfill() }
        try process.run()
        if XCTWaiter().wait(for: [ended], timeout: 60) != .completed {
            kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
            XCTFail("FanControlHelper \(argument) hung")
        }
        // Either answer is far smaller than what a pipe holds.
        return (process.terminationReason, process.terminationStatus,
                String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
                String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    }

    func testAdministratorCancellationMapping() {
        XCTAssertEqual(HelperInstallation.administrationError("execution error: User canceled. (-128)\n"), .installCancelled)
        XCTAssertEqual(HelperInstallation.administrationError("0:138: execution error: Cancelado. (-128)\n"), .installCancelled)
        XCTAssertEqual(HelperInstallation.administrationError(""), .installFailed("The administrator command failed."))
        XCTAssertEqual(HelperInstallation.administrationError("0:9: execution error:  (1)\n"),
                       .installFailed("The administrator command failed."))
    }

    func testSetupErrorsReadAsTheScriptWroteThem() throws {
        // The real osascript, without the administrator part, so what it adds is what it adds.
        func message(_ command: String) throws -> FanControlError {
            let process = Process()
            let errors = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", "do shell script " + HelperInstallation.scriptLiteral(command)]
            process.standardError = errors
            try process.run()
            let data = errors.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 1)
            return HelperInstallation.administrationError(String(decoding: data, as: UTF8.self))
        }
        XCTAssertEqual(try message("echo 'It failed: 5 (of 6).' >&2\necho 'Try again.' >&2\nexit 1"),
                       .installFailed("It failed: 5 (of 6).\nTry again."))
        XCTAssertEqual(try message("echo 'Ends in a number (-128)' >&2\nexit 3"), .installFailed("Ends in a number (-128)"))
        XCTAssertEqual(HelperInstallation.administrationError("osascript[1:2] A warning.\n0:138: execution error: It failed. (1)\n"),
                       .installFailed("It failed."))
        XCTAssertEqual(HelperInstallation.administrationError("Something else entirely"), .installFailed("Something else entirely"))
        XCTAssertEqual(HelperInstallation.administrationError("failed (1)"), .installFailed("failed (1)"))
    }

    func testStatusMapping() {
        var state = HelperState(helperVersion: FanControlIdentifiers.helperVersion,
                                protocolVersion: FanControlIdentifiers.helperProtocolVersion,
                                forcedTargets: [0: 3300], thermalFailsafeActive: false, hottestCelsius: 62)
        XCTAssertEqual(HelperStatusMapping.classify(state), .ready(state))
        state.protocolVersion = 99
        XCTAssertEqual(HelperStatusMapping.classify(state), .unreachable(reason: "Unsupported helper protocol version 99."))
        state.helperVersion = "0.9.0"
        XCTAssertEqual(HelperStatusMapping.classify(state), .needsUpdate(installedVersion: "0.9.0"))
    }

    func testMissingInstallationIsReportedWithoutPromptOrConnection() async throws {
        let files = FileManager.default
        // This test can also run on a lead's Mac with a live installation.
        guard !files.fileExists(atPath: FanControlIdentifiers.helperInstallPath),
              !files.fileExists(atPath: FanControlIdentifiers.helperPlistPath) else {
            throw XCTSkip("Missing-installation check requires both paths to be absent.")
        }
        let service = HelperFanControlService()
        let status = await service.status()
        XCTAssertEqual(status, .notInstalled)
        do {
            _ = try await service.state()
            XCTFail("Expected the helper to be absent")
        } catch {
            XCTAssertEqual(error as? FanControlError, .helperNotInstalled)
        }
    }

    private func run(_ path: String, _ arguments: [String]) throws -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return String(decoding: data, as: UTF8.self)
    }
}
