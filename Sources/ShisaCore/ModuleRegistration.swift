import Foundation

/// One copy of the FSKit module that `pluginkit` knows.
public struct ModuleCopy: Equatable, Sendable {
    public var identifier: String
    public var version: String
    public var path: String
    /// The UUID that `pkd` gave this registration. Each registration gives a new one.
    public var uuid: String?

    public init(identifier: String, version: String, path: String, uuid: String? = nil) {
        self.identifier = identifier
        self.version = version
        self.path = path
        self.uuid = uuid
    }

    /// True when `path` is a plain absolute path (`ShellText.isPlainPath`) that ends in `Contents/Extensions/ShisaFS.appex`.
    public static func isPlausible(path: String) -> Bool {
        ShellText.isPlainPath(path) && path.hasSuffix("/" + ModuleRegistration.bundleSuffix)
    }

    /// The `Shisa.app` that holds this copy, or nil when the copy is not at `Contents/Extensions/ShisaFS.appex`.
    public var app: String? {
        let suffix = "/" + ModuleRegistration.bundleSuffix
        guard path.hasSuffix(suffix) else { return nil }
        return String(path.dropLast(suffix.count))
    }
}

/// The copies of our FSKit module that `pluginkit` knows, and the copy it selected (install spec 6.7). Only one
/// copy may be registered. FSKit can run another registered copy than the selected one, so the daemon decides on the
/// copy that runs (`RuntimeChecks.runningModule`), and this listing is extra information for `shisa doctor`.
public struct ModuleRegistration: Equatable, Sendable {
    public static let bundleSuffix = "Contents/Extensions/ShisaFS.appex"
    public static let pluginkit = "/usr/bin/pluginkit"
    public static let lsregister = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

    /// Registers the module of `app`, as the user: `pluginkit -a` does nothing for a module whose app LaunchServices
    /// does not know, so `lsregister -f` comes first (install spec 6.7).
    public static func registrationCommands(app: String) -> [(executable: String, arguments: [String])] {
        [(lsregister, ["-f", app]), (pluginkit, ["-a", modulePath(app: app)])]
    }

    /// The path of the module in `app`. A trailing `/` of `app`, as a directory URL gives it, does not count.
    public static func modulePath(app: String) -> String {
        var app = app
        while app.count > 1 && app.hasSuffix("/") { app.removeLast() }
        return app + "/" + bundleSuffix
    }

    /// Registers the module of `app` only when `pluginkit` does not list it. Each registration gives the module a new
    /// UUID, and while it changes `pkd` can have no copy for a moment, which turns the module off (install spec 6.7).
    public static func ensure(
        app: String, query: () -> ModuleRegistration, register: (_ executable: String, _ arguments: [String]) -> Void
    ) -> (registration: ModuleRegistration, registered: Bool) {
        let current = query()
        guard !current.lists(app: app) else { return (current, false) }
        for command in registrationCommands(app: app) {
            register(command.executable, command.arguments)
        }
        return (query(), true)
    }

    public func lists(app: String) -> Bool {
        copy(app: app) != nil
    }

    public func copy(app: String) -> ModuleCopy? {
        copies.first { $0.path == Self.modulePath(app: app) }
    }

    /// Removes the registration of the module copy in `app`, as the user: `pluginkit -r` on the module, then
    /// `lsregister -u` on the module, the daemon bundle, the launcher and the app.
    public static func unregistrationCommands(app: String) -> [(executable: String, arguments: [String])] {
        [
            (pluginkit, ["-r", modulePath(app: app)]),
            (lsregister, ["-u", modulePath(app: app)]),
            (lsregister, ["-u", app + "/" + AppBundle.daemonBundleSuffix]),
            (lsregister, ["-u", app + "/" + AppBundle.launcherSuffix]),
            (lsregister, ["-u", app]),
        ]
    }

    public var selected: ModuleCopy?
    public var copies: [ModuleCopy]

    public init(selected: ModuleCopy?, copies: [ModuleCopy]) {
        self.selected = selected
        self.copies = copies
    }

    /// `pluginkit -m` without `-A` and `-D` gives the copy that discovery selects; with both, every copy it knows.
    public static func selectedArguments(bundleID: String) -> [String] {
        ["-m", "-vvv", "-i", bundleID]
    }

    public static func allArguments(bundleID: String) -> [String] {
        ["-m", "-A", "-D", "-vvv", "-i", bundleID]
    }

    /// Asks `pluginkit` through `run`, which gets the arguments and returns the standard output.
    public static func query(bundleID: String, run: ([String]) -> String) -> ModuleRegistration {
        let selected = parse(verboseOutput: run(selectedArguments(bundleID: bundleID)), bundleID: bundleID).first
        var copies = parse(verboseOutput: run(allArguments(bundleID: bundleID)), bundleID: bundleID)
        if let selected, !copies.contains(where: { $0.path == selected.path }) { copies.insert(selected, at: 0) }
        return ModuleRegistration(selected: selected, copies: copies)
    }

    /// The copies of `bundleID` in a `pluginkit -m -vvv` listing: a header line `id(version)`, optionally after an
    /// election mark, then `Key = value` lines that start with a tab, `Path` first. Field values come from the
    /// `Info.plist` of any bundle that uses our identifier, so a record counts only when its first field is its one
    /// `Path`, at most one `UUID` follows, and the path is a plain path to a `ShisaFS.appex` (`ModuleCopy.isPlausible`).
    public static func parse(verboseOutput: String, bundleID: String) -> [ModuleCopy] {
        var copies: [ModuleCopy] = []
        var record: ListingRecord?
        func finish() {
            if let copy = record?.copy(bundleID: bundleID), !copies.contains(where: { $0.path == copy.path }) {
                copies.append(copy)
            }
            record = nil
        }
        for line in verboseOutput.split(separator: "\n", omittingEmptySubsequences: false) {
            if let header = header(line) {
                finish()
                record = ListingRecord(identifier: header.identifier, version: header.version)
            } else if let field = field(line) {
                record?.fields.append(field)
            }
        }
        finish()
        return copies
    }

    struct ListingRecord {
        var identifier: String
        var version: String
        var fields: [(key: String, value: String)] = []

        func copy(bundleID: String) -> ModuleCopy? {
            guard identifier == bundleID, let first = fields.first, first.key == "Path",
                  fields.count(where: { $0.key == "Path" }) == 1,
                  ModuleCopy.isPlausible(path: first.value)
            else { return nil }
            let uuids = fields.filter { $0.key == "UUID" }.map(\.value)
            guard uuids.count <= 1 else { return nil }
            return ModuleCopy(identifier: identifier, version: version, path: first.value, uuid: uuids.first)
        }
    }

    static func field(_ line: Substring) -> (key: String, value: String)? {
        guard line.hasPrefix("\t"), let separator = line.range(of: " = ") else { return nil }
        let key = line[..<separator.lowerBound].trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty else { return nil }
        return (key, String(line[separator.upperBound...]))
    }

    static func header(_ line: Substring) -> (identifier: String, version: String)? {
        guard let first = line.first, !line.hasPrefix("\t") else { return nil }
        var rest = line[...]
        if "+-=!?".contains(first) { rest = rest.dropFirst() }
        let token = rest.drop { $0 == " " }.prefix { $0 != "\t" }.trimmingCharacters(in: .whitespaces)
        guard !token.contains(" "), token.hasSuffix(")"), let open = token.firstIndex(of: "("), open != token.startIndex else { return nil }
        let identifier = String(token[..<open])
        let version = String(token[token.index(after: open)..<token.index(before: token.endIndex)])
        return (identifier, version)
    }

    /// The module state for the mount decision. The copy that `pluginkit` selected is not always the copy that FSKit
    /// runs, so only `refused`, a copy that ran and that the daemon refused (`ModuleCopyGuard`), blocks the mount as a
    /// wrong copy.
    public func state(refused: ModuleCopyReport?) -> FileSystemModuleState {
        if refused != nil { return .wrongCopy }
        return selected == nil ? .notRegistered : .registered
    }

    static func expectedPath(placement: InstallPlacement, layout: InstallLayout) -> (path: String?, strict: Bool) {
        if layout.flavor == .release { return (layout.appPath + "/" + bundleSuffix, true) }
        if case .installed(let app) = placement { return (app + "/" + bundleSuffix, true) }
        return (placement.app.map { $0 + "/" + bundleSuffix }, false)
    }
}

extension RuntimeChecks {
    /// Row 7 as `pluginkit` sees it (install spec 6.7): the module is registered, `pluginkit` selected the copy
    /// in the installed bundle, and no other copy is registered. Only "not registered" fails; another selected copy
    /// warns, because the copy that FSKit runs is what counts (`runningModule`).
    public static func moduleCopy(
        _ registration: ModuleRegistration, placement: InstallPlacement, layout: InstallLayout, hold: UpdateHoldState = UpdateHoldState()
    ) -> RuntimeCheck {
        let identity = layout.identity
        guard let selected = registration.selected else {
            if let held = heldCopy(registration, hold: hold, layout: layout) { return held }
            return RuntimeCheck(id: .fileSystemModule, outcome: .doNotMount,
                                detail: "\(identity.fileSystemModule) is not registered; the vault is not mounted",
                                fix: FileSystemModuleState.registrationAdvice(for: identity))
        }
        let expected = ModuleRegistration.expectedPath(placement: placement, layout: layout)
        if let held = heldCopy(registration, hold: hold, layout: layout) { return held }
        let others = registration.copies.map(\.path).filter { $0 != expected.path }
        let listing = registration.copies.map(\.path).joined(separator: ", ")
        if selected.path == expected.path {
            guard !others.isEmpty else {
                return RuntimeCheck(id: .fileSystemModule, outcome: .pass, detail: "pluginkit selected \(selected.path), the only registered copy")
            }
            return RuntimeCheck(id: .fileSystemModule, outcome: .warn,
                                detail: "pluginkit selected \(selected.path); other registered copies, which it can select later: \(others.joined(separator: ", "))",
                                fix: removalFix(others, keep: expected.path))
        }
        let wanted = expected.path ?? "the copy of this build"
        let detail = "pluginkit selected \(selected.path), not \(wanted); registered copies: \(listing)"
        let note = expected.strict
            ? "; FSKit can run this copy, and the daemon then refuses it (see \"\(runningModuleCheckName)\")"
            : " (Debug build outside the install location)"
        return RuntimeCheck(id: .fileSystemModule, outcome: .warn, detail: detail + note, fix: removalFix(others, keep: expected.path))
    }

    /// The copy that `preinstall` holds during an update. The daemon removes it when no installer runs and the
    /// registration of the installed copy has not changed for `HoldRelease.quietSeconds`; until then it does not mount.
    static func heldCopy(_ registration: ModuleRegistration, hold: UpdateHoldState, layout: InstallLayout) -> RuntimeCheck? {
        let holdFolder = hold.folder
        let holdOnDisk = hold.onDisk
        let legacyOnDisk = hold.legacyOnDisk
        let folders = [holdFolder, layout.legacyHoldFolder].filter { !$0.isEmpty }
        let held = registration.copies.map(\.path).filter { path in folders.contains { path.hasPrefix($0 + "/") } }
        guard holdOnDisk || legacyOnDisk || !held.isEmpty else { return nil }
        let register = ModuleRegistration.registrationCommands(app: layout.appPath)
            .map { "`" + ShellText.command($0.executable, $0.arguments) + "`" }
        func removal(_ folder: String, sudo: Bool) -> String {
            let app = folder + "/" + InstallLayout.holdAppName
            return "`" + ShellText.command("pluginkit", ["-r", app + "/" + ModuleRegistration.bundleSuffix]) + "`; `"
                + ShellText.command(ModuleRegistration.lsregister, ["-u", app]) + "`; `"
                + ShellText.command((sudo ? "sudo " : "") + "rm -rf", [folder]) + "`"
        }
        if legacyOnDisk {
            return RuntimeCheck(id: .fileSystemModule, outcome: .doNotMount,
                                detail: "an earlier update left its hold copy at \(layout.legacyHoldFolder)",
                                fix: "Register the installed copy first (" + register.joined(separator: "; ") + "), then remove the hold copy ("
                                    + removal(layout.legacyHoldFolder, sudo: true) + ")")
        }
        guard hold.marked else {
            return RuntimeCheck(id: .fileSystemModule, outcome: .warn,
                                detail: "a hold copy of the module is at \(holdFolder), but no update is running (\(layout.holdMarker) does not name it); "
                                    + "the daemon removes it",
                                fix: "If it stays, register the installed copy (" + register.joined(separator: "; ") + ") and remove the hold copy ("
                                    + removal(holdFolder, sudo: false) + ")")
        }
        let detail = held.isEmpty
            ? "an update holds a copy of the module at \(holdFolder)"
            : "an update holds a registered copy of the module: \(held.joined(separator: ", "))"
        return RuntimeCheck(id: .fileSystemModule, outcome: .warn,
                            detail: detail + "; the daemon removes it about \(Int(HoldRelease.quietSeconds)) s after the installer ends, then mounts",
                            fix: "Wait. If it stays after the update, restart the daemon (`launchctl kickstart -k gui/\(getuid())/\(layout.identity.daemon)`); "
                                + "if it still stays, register the installed copy (" + register.joined(separator: "; ") + ") and remove the hold copy ("
                                + removal(holdFolder, sudo: false) + ")")
    }

    static func removalFix(_ paths: [String], keep: String?) -> String {
        "Remove each extra copy (" + paths.map(otherCopyStep).joined(separator: "; ") + ")" + reregisterStep(keep)
    }

    /// The installed copies of both flavors, which only the pkg puts in place and only root can delete.
    static let installedApps = [InstallLayout(flavor: .release).appPath, InstallLayout(flavor: .debug).appPath]

    /// How to remove one module copy that is not ours to keep. The path comes from a listing or a process, so it goes
    /// into a command only quoted, and never into a `sudo` command: root steps name only the fixed install paths.
    static func otherCopyStep(_ appex: String) -> String {
        if let installed = installedApps.first(where: { $0 + "/" + ModuleRegistration.bundleSuffix == appex }) {
            return "`" + ShellText.command("pluginkit", ["-r", installed + "/" + ModuleRegistration.bundleSuffix]) + "`, then `"
                + ShellText.command("sudo rm -rf", [installed]) + "`"
        }
        guard ModuleCopy.isPlausible(path: appex) else {
            return "a copy at \(ShellText.printable(appex)), a path that is not safe to put in a command: check what it is, "
                + "and remove it from pluginkit yourself"
        }
        let app = ModuleCopy(identifier: "", version: "", path: appex).app ?? appex
        return "`" + ShellText.command("pluginkit", ["-r", appex]) + "` as yourself; then check what \(app) is, "
            + "and move it to the Trash when you do not need it"
    }

    static func reregisterStep(_ keep: String?) -> String {
        var text = ""
        if let keep, ShellText.isPlainPath(keep) { text += ", then `" + ShellText.command("pluginkit", ["-a", keep]) + "`" }
        return text + ", and turn on " + FileSystemModuleState.settingsPath + " again"
    }
}

public struct UpdateHoldState: Equatable, Sendable {
    public var folder: String
    public var onDisk: Bool
    public var legacyOnDisk: Bool
    /// True when the root-owned marker of `preinstall` names this hold and is current (`UpdateHoldMarker`).
    public var marked: Bool

    public init(folder: String = "", onDisk: Bool = false, legacyOnDisk: Bool = false, marked: Bool = false) {
        self.folder = folder
        self.onDisk = onDisk
        self.legacyOnDisk = legacyOnDisk
        self.marked = marked
    }
}
