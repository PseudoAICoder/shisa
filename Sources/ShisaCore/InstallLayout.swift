import Foundation

/// Where the pkg puts a build (install spec 5.1, 10.1). Debug and Release use separate folders, CLI links, logs,
/// receipts and Sparkle rules, so a Debug install never touches a Release install.
public struct InstallLayout: Sendable, Equatable {
    public let identity: BuildIdentity
    public var flavor: BuildFlavor { identity.flavor }

    public init(flavor: BuildFlavor = .current) {
        self.init(identity: BuildIdentity(flavor: flavor))
    }

    package init(identity: BuildIdentity) {
        self.identity = identity
    }

    package var commandName: String {
        identity.isContributor ? "\(BuildIdentity.commandName)-\(identity.base)" : flavor.folderName
    }

    public var folder: String { "/Library/Application Support/\(identity.displayName)" }
    public var appPath: String { folder + "/" + AppBundle.directoryName }
    public var cliInBundle: String { appPath + "/" + AppBundle.cliSuffix }
    public var manualInBundle: String { appPath + "/" + AppBundle.manualSuffix }
    public var appExecutable: String { appPath + "/" + AppBundle.appSuffix }

    /// The user-owned copy of the installed app that `preinstall` keeps registered while the pkg changes the files,
    /// so the file system module stays on (install spec 6.8). The daemon removes it when the registration of the
    /// installed copy is stable.
    public func holdFolder(home: String) -> String { userFolder(home: home) + "/update-hold" }
    /// The app's own files of this user: the lock of the running copy and the state of the updates.
    public func userFolder(home: String) -> String {
        (home.hasSuffix("/") ? String(home.dropLast()) : home) + "/Library/Application Support/" + identity.app
    }
    public func holdAppPath(home: String) -> String { holdFolder(home: home) + "/" + Self.holdAppName }
    public static let holdAppName = AppBundle.directoryName

    /// The root-owned record of the current hold (`UpdateHoldMarker`), which `preinstall` writes.
    public var holdMarker: String { folder + "/update-hold.marker" }
    public var holdProcess: String { folder + "/update-hold.process" }

    /// The root-owned hold folder of the 0.2.2 and 0.2.3 pkgs. The pkg scripts remove it.
    public var legacyHoldFolder: String { folder + "/.update-hold" }

    public var cliLink: String { "/usr/local/bin/\(commandName)" }

    /// The root-owned link that `man` finds: `/usr/local/share/man` is on the default manual path.
    public var manualLink: String { "/usr/local/share/man/man1/\(commandName).1" }

    public var logFolder: String { "/Library/Logs/\(identity.displayName)" }

    public var installLog: String { logFolder + "/install.log" }
    public var installResult: String { logFolder + "/last-install" }
    public var packageID: String { identity.app + ".pkg" }
    public var sparkleAuthorizationRule: String { identity.app + ".sparkle2-auth" }
    public var agentLabel: String { identity.daemon }
    public var appAgentLabel: String { identity.appAgent }

    /// The copy of the launcher that users find in Finder and Spotlight (Mac app spec 5.10). `postinstall` makes it
    /// from the launcher in the bundle.
    public var launcherPath: String { "/Applications/\(identity.displayName).app" }
    public var launcherInBundle: String { appPath + "/" + AppBundle.launcherSuffix }
    public var uninstallScript: String { appPath + "/" + AppBundle.uninstallScriptSuffix }

    /// A plist of the Phase 1 install, which `shisa install-agent` wrote. The protected install registers the agent
    /// from the bundle instead.
    public func oldAgentPlist(home: URL) -> URL {
        home.appending(path: "Library/LaunchAgents/\(agentLabel).plist")
    }

    /// The one admin command that removes what only root can remove: the bundle, the launcher, the command and manual
    /// links, the install log, the pkg receipt and Sparkle's authorization rule. The script is in the installed bundle.
    public var rootRemovalCommand: String { "sudo " + rootRemovalScript }

    /// The same command without `sudo`, for the administrator prompt of macOS. It has only constants of the build.
    public var rootRemovalScript: String { ShellText.quoted(uninstallScript) + " --\(flavor.rawValue)" }
}

/// The parts of the app bundle that run (install spec 5.1).
public enum AppBundle {
    package static let directoryName = BuildIdentity.productName + ".app"
    public static let cliSuffix = "Contents/Helpers/" + BuildIdentity.commandName
    public static let daemonSuffix = "Contents/Helpers/ShisaDaemon.app/Contents/MacOS/shisad"
    public static let appSuffix = "Contents/MacOS/" + BuildIdentity.productName
    public static let manualSuffix = "Contents/Resources/\(BuildIdentity.commandName).1"
    public static let uninstallScriptSuffix = "Contents/Resources/uninstall-root.sh"
    public static let launcherSuffix = "Contents/Helpers/ShisaLauncher.app"

    /// The `Shisa.app` that holds `executable` (a resolved path), or nil when it is not one of the bundle's programs,
    /// as for a SwiftPM build.
    public static func containing(executable: String) -> String? {
        for suffix in [cliSuffix, daemonSuffix, appSuffix] where executable.hasSuffix("/" + suffix) {
            let app = String(executable.dropLast(suffix.count + 1))
            guard app.hasSuffix(".app"), app.hasPrefix("/") else { return nil }
            return app
        }
        return nil
    }

    /// `ShisaSecurityEpoch` in the `Info.plist` of the app bundle at `app`.
    public static func securityEpoch(app: String) -> Int? {
        guard let info = NSDictionary(contentsOfFile: app + "/Contents/Info.plist") else { return nil }
        switch info["ShisaSecurityEpoch"] {
        case let number as Int: return number
        case let text as String: return Int(text)
        default: return nil
        }
    }

    public static let daemonBundleSuffix = "Contents/Helpers/ShisaDaemon.app"

    /// `ShisaSecurityEpoch` of the daemon in the app bundle at `app`: the epoch whose keychain group it uses.
    public static func daemonSecurityEpoch(app: String) -> Int? {
        securityEpoch(app: app + "/" + daemonBundleSuffix)
    }
}

/// Where the running program is, relative to the install location.
public enum InstallPlacement: Equatable, Sendable {
    case installed(app: String)
    case elsewhere(app: String)
    case noBundle(executable: String)

    public init(executable: String, layout: InstallLayout) {
        guard let app = AppBundle.containing(executable: executable) else {
            self = .noBundle(executable: executable)
            return
        }
        self = app == layout.appPath ? .installed(app: app) : .elsewhere(app: app)
    }

    /// The placement of this process, from its resolved executable path.
    public static func current(layout: InstallLayout = InstallLayout()) -> InstallPlacement {
        let executable = Bundle.main.executablePath.flatMap(FileStatusReader.resolved) ?? CommandLine.arguments.first ?? ""
        return InstallPlacement(executable: executable, layout: layout)
    }

    public var app: String? {
        switch self {
        case .installed(let app), .elsewhere(let app): app
        case .noBundle: nil
        }
    }
}

/// Files of the Phase 1 install that Shisa no longer uses (install spec 11): macFUSE, `libfuse3`, and the old
/// daemon in `/usr/local/libexec`.
public enum Phase1Leftovers {
    public static let fixedPaths = [
        "/Library/Filesystems/macfuse.fs",
        "/usr/local/include/fuse3",
        "/usr/local/libexec/shisad",
    ]
    public static let libraryFolder = "/usr/local/lib"

    /// True for a `libfuse` file name that is safe to put in a command: `libfuse`, then only ASCII letters, digits,
    /// `.`, `_` and `-`.
    public static func isLibraryName(_ name: String) -> Bool {
        guard name.hasPrefix("libfuse") else { return false }
        return name.dropFirst("libfuse".count).unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || "._-".unicodeScalars.contains(scalar))
        }
    }

    public static func find(fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
                            libraryNames: () -> [String] = { (try? FileManager.default.contentsOfDirectory(atPath: libraryFolder)) ?? [] }) -> [String] {
        let libraries = libraryNames().filter(isLibraryName).sorted().map { "\(libraryFolder)/\($0)" }
        return fixedPaths.filter(fileExists) + libraries
    }

    /// The steps that remove `found`. Only the fixed paths, and the `libfuse` files of a root-owned `/usr/local/lib`,
    /// go into the `sudo` command; when another user owns that folder, its owner removes the files without `sudo`.
    public static func removalSteps(_ found: [String], libraryFolderStatus: FileStatus?) -> String {
        let libraryRootOwned = libraryFolderStatus.map { $0.owner == 0 && $0.kind == .directory && !$0.groupOrOtherCanWrite } ?? false
        let fixed = fixedPaths.filter { found.contains($0) && !$0.hasPrefix("/Library/Filesystems/") }
        let libraries = found.filter { path in
            path.hasPrefix(libraryFolder + "/") && isLibraryName(String(path.dropFirst(libraryFolder.count + 1)))
        }
        var steps: [String] = []
        if found.contains(where: { $0.hasPrefix("/Library/Filesystems/") }) {
            steps.append("uninstall macFUSE (System Settings > macFUSE > Remove macFUSE)")
        }
        let rootFiles = fixed + (libraryRootOwned ? libraries : [])
        if !rootFiles.isEmpty { steps.append("run `" + ShellText.command("sudo rm -rf", rootFiles) + "`") }
        if !libraryRootOwned, !libraries.isEmpty {
            steps.append("as the owner of \(libraryFolder), run `" + ShellText.command("rm -f", libraries) + "`")
        }
        return steps.joined(separator: ", then ")
    }
}
