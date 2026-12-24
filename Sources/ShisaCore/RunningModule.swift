import Foundation
import Synchronization

/// What the daemon found out about the copy of the module that FSKit runs (install spec 6.7), for `shisa status`
/// and `shisa doctor`.
public struct ModuleCopyReport: Equatable, Sendable {
    public var path: String?
    public var accepted: Bool
    public var detail: String
    public var fix: String?
    private var retryMount = false

    public init(path: String?, accepted: Bool, detail: String, fix: String? = nil) {
        self.path = path
        self.accepted = accepted
        self.detail = detail
        self.fix = fix
    }

    public init(_ check: RuntimeCheck, path: String?) {
        self.init(path: path, accepted: !check.blocksMount, detail: check.detail, fix: check.fix)
    }

    public init(path: String?, daemonApp: String?, build: ModuleBuildMatch) {
        self.init(RuntimeChecks.runningModule(path: path, daemonApp: daemonApp, build: build), path: path)
        retryMount = build == .different && Self.isOwnModule(path: path, daemonApp: daemonApp)
    }

    static func isOwnModule(path: String?, daemonApp: String?) -> Bool {
        guard let path, let daemonApp else { return false }
        let expected = ModuleRegistration.modulePath(app: daemonApp)
        return path == expected || path.hasPrefix(expected + "/")
    }

    var blockingPath: String? { retryMount ? nil : path }

    public var check: RuntimeCheck {
        RuntimeCheck(id: .moduleInUse, outcome: accepted ? .pass : .doNotMount, detail: detail, fix: fix)
    }
}

extension RuntimeChecks {
    public static let runningModuleCheckName = CheckID.moduleInUse.name

    /// The copy part of row 7 as the daemon sees it (install spec 6.7): the module process that connects runs
    /// from `path`, the on-disk path of its code, and the daemon accepts it only inside `daemonApp`, the app bundle
    /// that holds the daemon, and only when its code is the build in that bundle (`build`, by cdhash). `pluginkit` can
    /// list a different copy than the one FSKit runs, so this is the check that counts.
    public static func runningModule(path: String?, daemonApp: String?, build: ModuleBuildMatch) -> RuntimeCheck {
        guard let daemonApp else {
            return RuntimeCheck(id: .moduleInUse, outcome: .doNotMount,
                                detail: "The daemon does not run from an app bundle. It refused the file system provider.",
                                fix: reinstallFix(InstallLayout()))
        }
        let expected = daemonApp + "/" + ModuleRegistration.bundleSuffix
        guard let path else {
            return RuntimeCheck(id: .moduleInUse, outcome: .doNotMount,
                                detail: "The daemon could not read the code path of the file system provider. It refused the provider.",
                                fix: "Wait for the daemon to try again. If the error continues, restart the Mac")
        }
        guard ModuleCopyReport.isOwnModule(path: path, daemonApp: daemonApp) else {
            let appex = ModuleCopy.appex(containing: path) ?? path
            return RuntimeCheck(id: .moduleInUse, outcome: .doNotMount,
                                detail: "the module process runs from \(ShellText.printable(appex)), not from \(expected); its requests are refused, and the vault is unmounted",
                                fix: wrongCopyFix(appex, keep: expected))
        }
        switch build {
        case .same:
            return RuntimeCheck(id: .moduleInUse, outcome: .pass, detail: "the module process runs from \(expected), in the daemon's own bundle, and is the same build")
        case .different:
            return RuntimeCheck(id: .moduleInUse, outcome: .doNotMount,
                                detail: "the module process runs from \(expected), but its code is not the build that is there now (another cdhash); "
                                    + "its requests are refused, and the vault is unmounted",
                                fix: "The module process started before the bundle changed. Wait for the daemon to mount again; if it does not, "
                                    + "restart the Mac")
        case .unknown:
            return RuntimeCheck(id: .moduleInUse, outcome: .doNotMount,
                                detail: "the daemon cannot read the cdhash of \(expected), so it cannot tell its own module build; module requests are refused",
                                fix: reinstallFix(InstallLayout()))
        }
    }

    static func wrongCopyFix(_ appex: String, keep: String) -> String {
        "Remove the other copy (" + otherCopyStep(appex) + ")" + reregisterStep(keep)
    }
}

/// Whether the code of a module process is the build in the daemon's own bundle: its cdhash is the cdhash of
/// `<daemon app>/Contents/Extensions/ShisaFS.appex` that the daemon read when it started.
public enum ModuleBuildMatch: Equatable, Sendable {
    case same
    case different
    case unknown
}

/// The code requirement that pins the module to one build: `base`, the module requirement, and the cdhash of the
/// module in the daemon's own bundle.
public enum ModulePin {
    public static func requirement(base: String, cdhash: [UInt8]) -> String? {
        guard cdhash.count == 20 else { return nil }
        let hex = cdhash.map { String(format: "%02x", $0) }.joined()
        return "(\(base)) and cdhash H\"\(hex)\""
    }
}

extension ModuleCopy {
    /// The `ShisaFS.appex` folder that holds `path`, or nil when `path` is not inside one.
    public static func appex(containing path: String) -> String? {
        let marker = "/" + ModuleRegistration.bundleSuffix
        guard let range = path.range(of: marker) else { return nil }
        let end = range.upperBound
        guard end == path.endIndex || path[end] == "/" else { return nil }
        return String(path[..<end])
    }
}

/// The daemon's verdict on the module copies that connected (install spec 6.7). A refused copy keeps the vault
/// unmounted while it is still on disk, because FSKit would run it again at the next mount.
public final class ModuleCopyGuard: Sendable {
    private struct State {
        var last: ModuleCopyReport?
        var refused: ModuleCopyReport?
    }

    private let state = Mutex(State())
    private let exists: @Sendable (String) -> Bool

    public init(exists: @escaping @Sendable (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) {
        self.exists = exists
    }

    /// Records the verdict for one module process. Returns true when the copy is refused and was not refused before,
    /// so the caller audits it once.
    @discardableResult
    public func record(_ report: ModuleCopyReport) -> Bool {
        state.withLock { state in
            state.last = report
            guard !report.accepted else {
                state.refused = nil
                return false
            }
            let new = state.refused.map { $0.path != report.path } ?? true
            state.refused = report
            return new
        }
    }

    /// The last verdict, for `shisa status` and `shisa doctor`.
    public var report: ModuleCopyReport? {
        state.withLock { $0.last }
    }

    public var statusCheck: RuntimeCheck {
        report?.check ?? RuntimeCheck(id: .moduleInUse, outcome: .warn, detail: CheckID.moduleInUse.result(.warn).detail)
    }

    /// Returns the refused copy that still blocks the mount. Retry after the copy disappears, when its path is unknown,
    /// or when a stale process used the correct path.
    public func blocking() -> ModuleCopyReport? {
        let refused = state.withLock { $0.refused }
        guard let refused else { return nil }
        guard let path = refused.blockingPath, exists(path) else {
            state.withLock { state in
                if state.refused == refused { state.refused = nil }
            }
            return nil
        }
        return refused
    }
}
