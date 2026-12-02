import FanControlCore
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
        let backUpHelper = try XCTUnwrap(install.range(of: "/bin/cp -p \"$helper\" \"$helper_backup\"")).lowerBound
        let backUpPlist = try XCTUnwrap(install.range(of: "/bin/cp -p \"$plist\" \"$plist_backup\"")).lowerBound
        let stop = try XCTUnwrap(install.range(of: "\nstop_service\n")).lowerBound
        let moveHelper = try XCTUnwrap(install.range(of: "/bin/mv -fh \"$helper_stage\" \"$helper\"")).lowerBound
        let movePlist = try XCTUnwrap(install.range(of: "/bin/mv -fh \"$plist_stage\" \"$plist\"")).lowerBound
        let bootstrap = try XCTUnwrap(install.range(of: "\n/bin/launchctl bootstrap system \"$plist\"\n")).lowerBound
        XCTAssertLessThan(verified, backUpHelper)
        XCTAssertLessThan(backUpHelper, backUpPlist)
        XCTAssertLessThan(backUpPlist, stop)
        XCTAssertLessThan(stop, moveHelper)
        XCTAssertLessThan(moveHelper, movePlist)
        XCTAssertLessThan(movePlist, bootstrap)
        XCTAssertTrue(install.contains("/usr/bin/install -o root -g wheel -m 0755"))
        XCTAssertTrue(install.contains("/usr/sbin/chown root:wheel \"$plist_stage\""))
        XCTAssertTrue(install.contains("/bin/chmod 0644 \"$plist_stage\""))
        XCTAssertTrue(install.contains("trap cleanup EXIT"))
        XCTAssertEqual(remove.components(separatedBy: "/bin/rm").count, 2)
        XCTAssertTrue(remove.contains("\n/bin/rm -f \"$helper\" \"$plist\"\n"))
        XCTAssertFalse(remove.contains("mktemp"))
        XCTAssertFalse(remove.contains("bootstrap"))

        let plistData = Data(HelperInstallation.launchdPlist.utf8)
        let decoded = try XCTUnwrap(PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any])
        XCTAssertEqual(Set(decoded.keys), ["Label", "ProgramArguments", "MachServices"])
        XCTAssertEqual(decoded["Label"] as? String, label)
        XCTAssertEqual(decoded["ProgramArguments"] as? [String], [helper])
        XCTAssertEqual(decoded["MachServices"] as? [String: Bool], [FanControlIdentifiers.helperMachServiceName: true])
    }

    func testAdministratorCancellationMapping() {
        XCTAssertEqual(HelperInstallation.administrationError("execution error: User canceled. (-128)\n"), .installCancelled)
        XCTAssertEqual(HelperInstallation.administrationError("failed (1)"), .installFailed("failed (1)"))
        XCTAssertEqual(HelperInstallation.administrationError(""), .installFailed("The administrator command failed."))
    }

    func testStatusMapping() {
        var state = HelperState(helperVersion: FanControlIdentifiers.helperVersion,
                                protocolVersion: FanControlIdentifiers.helperProtocolVersion,
                                forcedTargets: [0: 3300], thermalFailsafeActive: false, hottestCelsius: 62,
                                lastAutomaticRevertReason: nil)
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
