import Foundation
import ShisaAppKit
import ShisaCore

/// The root part of an uninstall (Mac app spec 5.11). The administrator prompt of macOS blocks the main thread of the
/// process that asks, so a second process of the app asks. The command is made only of constants of this build.
enum RootPart {
    private static let cancelled: Int32 = 2
    private static let userCancelledError = -128

    /// Starts the second process and waits for it. The root part ends this app, so `finished` does not normally come back.
    static func run() async -> RootPartResult {
        let process = Process()
        process.executableURL = Bundle.main.executableURL
        process.arguments = [AppArguments.removeInstall]
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": NSHomeDirectory()]
        process.currentDirectoryURL = URL(filePath: "/")
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        return await OffMain.value {
            do {
                try process.run()
            } catch {
                return .failed("The uninstall script did not start: \(error.localizedDescription)")
            }
            let text = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            return switch process.terminationStatus {
            case 0: .finished
            case cancelled: .cancelled
            default: .failed(text.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
    }

    /// The second process: only the installed app, whose folder and files only root can change, may start the script.
    static func askAndRun(layout: InstallLayout = InstallLayout()) -> Never {
        let placement = InstallPlacement.current(layout: layout)
        guard case .installed = placement else { fail("This is not the installed Shisa app; there is nothing to remove") }
        let location = RuntimeChecks.location(placement, layout: layout)
        guard location.outcome == .pass else { fail("The install location is not safe: \(location.detail)") }
        let source = "do shell script \"\(layout.rootRemovalScript)\" with prompt \"Shisa wants to remove itself from this Mac.\" with administrator privileges"
        var error: NSDictionary?
        guard let script = NSAppleScript(source: source) else { fail("macOS did not accept the uninstall command") }
        script.executeAndReturnError(&error)
        guard let error else { exit(0) }
        if error[NSAppleScript.errorNumber] as? Int == userCancelledError { exit(cancelled) }
        fail(error[NSAppleScript.errorMessage] as? String ?? "The uninstall script failed")
    }
}
