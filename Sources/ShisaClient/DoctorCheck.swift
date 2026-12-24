import Foundation
import ShisaCore

/// A part of System Settings where the person fixes a check.
public enum SettingsPane: String, CaseIterable, Sendable {
    case loginItems = "login_items"
    case fileSystemExtensions = "file_system_extensions"
    case notifications
}

public protocol PlatformChecks: Sendable {
    func localChecks(paths: VaultPaths) -> [DoctorCheck]
    func repair(for result: CheckResult) -> String?
    func settingsPane(for check: CheckReference) -> SettingsPane?
}

public struct MacPlatformChecks: PlatformChecks {
    let environment: DoctorEnvironment

    public init() {
        self.init(environment: DoctorEnvironment(connect: { try DaemonClient.connect() }))
    }

    init(environment: DoctorEnvironment) {
        self.environment = environment
    }

    public func repair(for result: CheckResult) -> String? {
        guard result.status != .pass else { return nil }
        return switch result.reference.knownID {
        case .fileSystemOff: FileSystemModuleState.turnOnAdvice
        case .moduleInUse where result.status == .fail: "Run `shisa doctor` to check the file system provider."
        case .installLocation, .codeSignature, .daemonSignature, .securityEpoch: "Install Shisa again with its signed package."
        case .backgroundItem: "Allow Shisa in System Settings > General > Login Items & Extensions."
        case .daemon: Doctor.startDaemonFix(layout: environment.layout, app: environment.placement.app)
        case .mount: FileSystemModuleState.turnOnAdvice + ". " + Doctor.startDaemonFix(layout: environment.layout, app: environment.placement.app)
        case .integrity: "Use `shisa recover` with the recovery key and a trusted vault copy."
        case .epochChange: "Keep the vault and its copies. Unlock the Mac and restart Shisa. If the change fails again, use `shisa recover`."
        case .vaultEpoch: "Install a Shisa release that supports the vault security epoch."
        default: nil
        }
    }

    public func settingsPane(for check: CheckReference) -> SettingsPane? {
        switch check.knownID {
        case .fileSystemOff: .fileSystemExtensions
        case .backgroundItem: .loginItems
        default: nil
        }
    }
}

public struct DoctorCheck: Equatable, Sendable {
    public typealias Status = CheckResult.Status

    public let result: CheckResult
    public var reference: CheckReference { result.reference }
    public var status: Status { result.status }
    public var detail: String
    public var fix: String?
    public var settingsPane: SettingsPane?

    public init(_ id: CheckID, status: Status, detail: String, fix: String? = nil, pane: SettingsPane? = nil) {
        result = id.group == .platform ? id.result(status) : CheckResult(CheckReference(id), status: status, detail: detail)
        self.detail = detail
        self.fix = fix
        settingsPane = status == .pass ? nil : pane
    }

    init(_ check: RuntimeCheck) {
        self.init(check.id, status: check.result.status, detail: check.detail, fix: check.fix,
                  pane: check.requiresLoginItemApproval ? .loginItems : nil)
    }

    public init(_ result: CheckResult, platform: any PlatformChecks = MacPlatformChecks(), nativeCheck: RuntimeCheck? = nil) {
        self.result = result
        let evidence = nativeCheck.flatMap { result.reference == CheckReference($0.id) && result.status == .fail ? $0 : nil }
        detail = evidence?.detail ?? result.detail
        fix = evidence?.fix ?? (result.status == .pass ? nil : platform.repair(for: result))
        settingsPane = result.status == .pass ? nil : platform.settingsPane(for: result.reference)
    }

    public var group: CheckGroup { reference.group }
    public var id: CheckID? { reference.knownID }
    public var name: String { id?.name ?? reference.id }

    /// The check as `shisa doctor` prints it: one line, and a `fix:` line when it did not pass.
    public var lines: [String] {
        let marker = switch status {
        case .pass: "ok  "
        case .warn: "WARN"
        case .fail: "FAIL"
        }
        var lines = ["\(marker)  \(Format.pad(name, 36))  \(detail)"]
        if status != .pass, let fix { lines.append("      fix: \(fix)") }
        return lines
    }
}

public struct DoctorReport: Equatable, Sendable {
    /// The checks, sorted by group.
    public let checks: [DoctorCheck]

    public init(results: [CheckResult], platform: any PlatformChecks = MacPlatformChecks()) {
        self.init(checks: results.map { DoctorCheck($0, platform: platform) })
    }

    public init(checks: [DoctorCheck]) {
        self.checks = CheckGroup.allCases.flatMap { group in checks.filter { $0.group == group } }
    }

    public var failures: Int { checks.count { $0.status == .fail } }
    public var warnings: Int { checks.count { $0.status == .warn } }

    public func checks(in group: CheckGroup) -> [DoctorCheck] {
        checks.filter { $0.group == group }
    }

    /// The text of `shisa doctor`.
    public var lines: [String] {
        let groups = CheckGroup.allCases.flatMap { group in
            ["\(group.rawValue):"] + checks(in: group).flatMap(\.lines) + [""]
        }
        return groups + [failures == 0 ? "No problems found." : "\(failures) problem\(failures == 1 ? "" : "s") found."]
    }
}

public struct DoctorOutput: Encodable {
    public static let schema = "shisa.doctor/2"

    public let schema = Self.schema
    public let ok: Bool
    public let failures: Int
    public let warnings: Int
    public let checks: [CheckResult]

    public init(report: DoctorReport) {
        failures = report.failures
        warnings = report.warnings
        ok = failures == 0
        checks = report.checks.map(\.result)
    }
}
