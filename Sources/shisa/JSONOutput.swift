import ArgumentParser
import Foundation
import ShisaClient
import ShisaCore

struct JSONField: Equatable {
    var name: String
    var type: String
    var meaning: String
}

struct JSONShape {
    var schema: String
    var command: String
    var summary: String
    var fields: [JSONField]
}

enum JSONOutput {
    static func encoder(pretty: Bool) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    static func text(_ value: some Encodable, pretty: Bool = true) -> String {
        guard let data = try? encoder(pretty: pretty).encode(value) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    static func error(kind: ErrorKind, code: Int32, message: String, check: CheckReference? = nil) -> String {
        text(ErrorOutput(error: .init(kind: kind.rawValue, exitCode: code, message: message, check: check)), pretty: false)
    }

    static let shapes: [JSONShape] = [
        JSONShape(schema: ListOutput.schema, command: "shisa list --json", summary: "Every stored file, with its links and state.", fields: [
            JSONField(name: "schema", type: "string", meaning: "Always `\(ListOutput.schema)`."),
            JSONField(name: "files", type: "array", meaning: "One object for each stored file, active and deleted."),
            JSONField(name: "files[].id", type: "string", meaning: "The file id: 16 hex digits. Commands that take a file id accept it."),
            JSONField(name: "files[].name", type: "string", meaning: "The file name when it was added."),
            JSONField(name: "files[].groups", type: "array of strings", meaning: "The names of the file's groups, sorted. Empty when the file is in no group."),
            JSONField(name: "files[].size", type: "integer", meaning: "The size of the plain content in bytes."),
            JSONField(name: "files[].state", type: "string", meaning: "`active`, or `deleted` until `shisa purge`."),
            JSONField(name: "files[].added", type: "string", meaning: "When the file was added (ISO 8601, UTC)."),
            JSONField(name: "files[].updated", type: "string", meaning: "When the content last changed (ISO 8601, UTC)."),
            JSONField(name: "files[].deletedAt", type: "string or null", meaning: "When the file was marked deleted, or null."),
            JSONField(name: "files[].readableUntil", type: "string or null", meaning: "The end of the live approval, or null when the file is locked."),
            JSONField(name: "files[].links", type: "array", meaning: "The links to the file. Empty when the file has no link."),
            JSONField(name: "files[].links[].id", type: "string", meaning: "The link id. `shisa delete` accepts it."),
            JSONField(name: "files[].links[].path", type: "string", meaning: "The link's path, with `~` for the home folder. A deleted file keeps the path that `shisa undelete` puts the link back at."),
            JSONField(name: "files[].versions", type: "array", meaning: "Old content that newer content replaced, kept until `shisa purge --versions`. Empty when there is none."),
            JSONField(name: "files[].versions[].id", type: "string", meaning: "The version id."),
            JSONField(name: "files[].versions[].size", type: "integer", meaning: "The size of the old plain content in bytes."),
            JSONField(name: "files[].versions[].replaced", type: "string", meaning: "When newer content replaced it (ISO 8601, UTC)."),
            JSONField(name: "files[].versions[].cause", type: "string", meaning: "`reimport` (a plain file replaced the link) or `update` (`shisa update`)."),
            JSONField(name: "folders", type: "array", meaning: "The watched folders. Empty when none is watched."),
            JSONField(name: "folders[].id", type: "string", meaning: "The folder id."),
            JSONField(name: "folders[].path", type: "string", meaning: "The folder's path, with `~` for the home folder."),
            JSONField(name: "folders[].groups", type: "array of strings", meaning: "The groups that each file of the folder gets, sorted. Empty when there are none."),
            JSONField(name: "folders[].added", type: "string", meaning: "When the folder was added (ISO 8601, UTC)."),
            JSONField(name: "folders[].missing", type: "boolean", meaning: "True when the folder does not exist on disk now."),
        ] + groupFields(prefix: "groups")),
        JSONShape(schema: StatusOutput.schema, command: "shisa status --json",
                  summary: "The daemon, the mount, live approvals and link problems. When the daemon does not run, it prints the object with `daemon` set to `not_running` and exits with 3.",
                  fields: [
            JSONField(name: "schema", type: "string", meaning: "Always `\(StatusOutput.schema)`."),
            JSONField(name: "daemon", type: "string", meaning: "`running`, or `not_running` when no genuine daemon answers."),
            JSONField(name: "mounted", type: "boolean or null", meaning: "True when the vault volume is mounted. Null unless the vault is open."),
            JSONField(name: "fileSystemOff", type: "boolean or null", meaning: "True when file access is off. Null unless the vault is open."),
            JSONField(name: "gateMode", type: "string or null", meaning: "`hold` or `retry`: what an open does while the prompt shows. Null unless the vault is open."),
            JSONField(name: "files", type: "object or null", meaning: "Counts of stored files. Null unless the vault is open."),
            JSONField(name: "files.active", type: "integer", meaning: "Active files."),
            JSONField(name: "files.deleted", type: "integer", meaning: "Deleted files that `shisa purge` has not removed."),
            JSONField(name: "files.versions", type: "integer", meaning: "Old versions that `shisa purge --versions` has not removed."),
            JSONField(name: "vault", type: "object or null", meaning: "The vault status, or null if the daemon is unavailable."),
            JSONField(name: "vault.state", type: "string", meaning: "`open`, `closed`, `locked`, `starting`, or `none`."),
            JSONField(name: "checks", type: "array", meaning: "Active warnings and failures. The first failure explains why a vault is closed."),
            JSONField(name: "checks[].group", type: "string", meaning: "`vault` or `platform`."),
            JSONField(name: "checks[].id", type: "string", meaning: "The stable check ID in this group."),
            JSONField(name: "checks[].status", type: "string", meaning: "`warn` or `fail`."),
            JSONField(name: "checks[].detail", type: "string", meaning: "What the check found."),
            JSONField(name: "hold_reasons", type: "array of strings", meaning: "Reasons to wait before stopping or updating the daemon."),
            JSONField(name: "approvals", type: "array", meaning: "Live approvals. Empty when all files are locked."),
            JSONField(name: "approvals[].fileID", type: "string", meaning: "The approved file's id."),
            JSONField(name: "approvals[].path", type: "string", meaning: "The file's first link, or its name."),
            JSONField(name: "approvals[].source", type: "string", meaning: "`open` (Touch ID on open), `approve` or `run`."),
            JSONField(name: "approvals[].until", type: "string", meaning: "When the approval ends (ISO 8601, UTC)."),
            JSONField(name: "approvals[].endOnLock", type: "boolean", meaning: "True when the approval also ends when the screen locks, the Mac sleeps or you switch to another user."),
            JSONField(name: "linkProblems", type: "array", meaning: "Links that need attention. Empty when all links are intact."),
            JSONField(name: "linkProblems[].linkID", type: "string", meaning: "The link id."),
            JSONField(name: "linkProblems[].fileID", type: "string", meaning: "The file id."),
            JSONField(name: "linkProblems[].path", type: "string", meaning: "The link's path."),
            JSONField(name: "linkProblems[].kind", type: "string", meaning: "`missing`, `replaced`, `wrong_target`, `folder_missing` or `volume_missing`."),
            JSONField(name: "linkProblems[].advice", type: "string", meaning: "What the problem is and how to fix it."),
            JSONField(name: "missingFolders", type: "array of strings", meaning: "Paths of watched folders that are missing on disk. Empty when all exist."),
            JSONField(name: "skippedFiles", type: "array", meaning: "Files in watched folders that are still plain: left plain by the last scan, refused at their Touch ID prompt, or waiting for it. Empty when there are none."),
            JSONField(name: "skippedFiles[].path", type: "string", meaning: "The file's path."),
            JSONField(name: "skippedFiles[].reason", type: "string", meaning: "`too_large` (over \(VaultStore.maxFileSizeText)), `unreadable`, `hard_linked` (more than one hard link), `failed`, `refused` (the Touch ID prompt was refused or not answered) or `awaiting_approval` (it waits for its prompt)."),
            JSONField(name: "skippedFiles[].advice", type: "string", meaning: "Why the file is plain and what to do."),
        ] + groupFields(prefix: "groups") + [
            JSONField(name: "limits", type: "array of strings", meaning: "What Phase 1 does not protect against."),
        ]),
        JSONShape(schema: GroupListOutput.schema, command: "shisa groups list --json", summary: "Every group, with its mark and its number of files.",
                  fields: [JSONField(name: "schema", type: "string", meaning: "Always `\(GroupListOutput.schema)`.")] + groupFields(prefix: "groups")),
        JSONShape(schema: DoctorOutput.schema, command: "shisa doctor --json",
                  summary: "Every install and vault check. The command exits with 1 when a check fails.", fields: [
            JSONField(name: "schema", type: "string", meaning: "Always `\(DoctorOutput.schema)`."),
            JSONField(name: "ok", type: "boolean", meaning: "True when no check failed. Warnings do not make it false."),
            JSONField(name: "failures", type: "integer", meaning: "The number of failed checks."),
            JSONField(name: "warnings", type: "integer", meaning: "The number of checks with a warning."),
            JSONField(name: "checks", type: "array", meaning: "The checks, sorted by group: first `platform`, then `vault`."),
            JSONField(name: "checks[].id", type: "string", meaning: "The check's id, such as `mount`. It stays the same when the name changes."),
            JSONField(name: "checks[].group", type: "string", meaning: "`platform` (the install on this Mac) or `vault` (the vault, its links and the daemon)."),
            JSONField(name: "checks[].status", type: "string", meaning: "`pass`, `warn` or `fail`."),
            JSONField(name: "checks[].detail", type: "string", meaning: "What the check found."),
        ]),
        JSONShape(schema: SkillOutput.schema, command: "shisa skill status --json",
                  summary: "One object for each agent. `shisa skill setup --json` and `shisa skill remove --json` print the same shape, with `action` set.",
                  fields: [
            JSONField(name: "schema", type: "string", meaning: "Always `\(SkillOutput.schema)`."),
            JSONField(name: "dryRun", type: "boolean", meaning: "True when --dry-run was given: the actions were not done."),
            JSONField(name: "skills", type: "array", meaning: "One object for each agent that the command looked at."),
            JSONField(name: "skills[].agent", type: "string", meaning: "`claude`, `codex` or `antigravity`."),
            JSONField(name: "skills[].found", type: "boolean", meaning: "True when the agent's config folder exists on this Mac."),
            JSONField(name: "skills[].path", type: "string", meaning: "The skill folder, with `~` for the home folder."),
            JSONField(name: "skills[].state", type: "string", meaning: "What the command found: `current`, `outdated`, `missing`, `foreign` or `unreadable`."),
            JSONField(name: "skills[].action", type: "string or null", meaning: "`installed`, `updated`, `replaced`, `removed`, `unchanged`, `skipped` or `failed`. Null from `status`."),
            JSONField(name: "skills[].message", type: "string or null", meaning: "Why the agent was skipped or failed, or null."),
        ]),
        JSONShape(schema: "shisa audit line", command: "shisa log --json",
                  summary: "JSON Lines: one audit event for each line, as the daemon wrote it. A line that is not JSON comes as `{\"raw\": \"...\"}`.",
                  fields: [
            JSONField(name: "ts", type: "string", meaning: "When the event happened (ISO 8601)."),
            JSONField(name: "event", type: "string", meaning: "The event name, such as `prompt`, `approved`, `denied`, `grant_end`, `protect` or `module_turned_off`."),
            JSONField(name: "file", type: "string", meaning: "The file's path, when the event is about one file."),
            JSONField(name: "(other keys)", type: "any", meaning: "Details of the event, such as `source`, `reason` or `result`. `role` identifies the caller as `cli`, `app`, or `file_system`."),
        ]),
        EventText.shape,
        JSONShape(schema: ErrorOutput.schema, command: "any command with --json, on standard error",
                  summary: "When a command with `--json` fails, standard error has one line with this object.", fields: [
            JSONField(name: "schema", type: "string", meaning: "Always `\(ErrorOutput.schema)`."),
            JSONField(name: "error.kind", type: "string", meaning: "The error kind from the exit code table, such as `daemon_unavailable`."),
            JSONField(name: "error.exitCode", type: "integer", meaning: "The exit code of the command."),
            JSONField(name: "error.message", type: "string", meaning: "What went wrong, for a person."),
            JSONField(name: "error.check", type: "object, optional", meaning: "The condition that caused the error, when available."),
            JSONField(name: "error.check.group", type: "string", meaning: "The diagnostic group."),
            JSONField(name: "error.check.id", type: "string", meaning: "The condition ID in that group."),
        ]),
    ]

    static func groupFields(prefix: String) -> [JSONField] {
        [
            JSONField(name: prefix, type: "array", meaning: "Every group: of a file, of a watched folder, or with a mark. Sorted by name. Empty when there are none."),
            JSONField(name: "\(prefix)[].name", type: "string", meaning: "The group name."),
            JSONField(name: "\(prefix)[].unlockTogether", type: "boolean", meaning: "True when the group is marked: unlocking one of its files also unlocks its other active files."),
            JSONField(name: "\(prefix)[].files", type: "integer", meaning: "The number of active files in the group."),
        ]
    }
}

struct GroupOutput: Encodable {
    var name: String
    var unlockTogether: Bool
    var files: Int

    init(_ info: GroupInfo) {
        name = info.name
        unlockTogether = info.unlockTogether
        files = info.files
    }
}

struct GroupListOutput: Encodable {
    static let schema = "shisa.groups/1"

    var schema = Self.schema
    var groups: [GroupOutput]

    init(groups: [GroupInfo]) {
        self.groups = groups.map(GroupOutput.init)
    }
}

struct ErrorOutput: Encodable {
    static let schema = "shisa.error/1"

    struct Body: Encodable {
        var kind: String
        var exitCode: Int32
        var message: String
        var check: CheckReference?
    }

    var schema = Self.schema
    var error: Body
}

struct ListOutput: Encodable {
    static let schema = "shisa.list/1"

    struct Link: Encodable {
        var id: String
        var path: String
    }

    struct Version: Encodable {
        var id: String
        var size: Int
        var replaced: Date
        var cause: String
    }

    struct File: Encodable {
        var id: String
        var name: String
        var groups: [String]
        var size: Int
        var state: String
        var added: Date
        var updated: Date
        var deletedAt: Date?
        var readableUntil: Date?
        var links: [Link]
        var versions: [Version]

        enum CodingKeys: String, CodingKey {
            case id, name, groups, size, state, added, updated, deletedAt, readableUntil, links, versions
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(id, forKey: .id)
            try container.encode(name, forKey: .name)
            try container.encode(groups, forKey: .groups)
            try container.encode(size, forKey: .size)
            try container.encode(state, forKey: .state)
            try container.encode(added, forKey: .added)
            try container.encode(updated, forKey: .updated)
            try container.encode(deletedAt, forKey: .deletedAt)
            try container.encode(readableUntil, forKey: .readableUntil)
            try container.encode(links, forKey: .links)
            try container.encode(versions, forKey: .versions)
        }
    }

    struct Folder: Encodable {
        var id: String
        var path: String
        var groups: [String]
        var added: Date
        var missing: Bool

        enum CodingKeys: String, CodingKey { case id, path, groups, added, missing }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(id, forKey: .id)
            try container.encode(path, forKey: .path)
            try container.encode(groups, forKey: .groups)
            try container.encode(added, forKey: .added)
            try container.encode(missing, forKey: .missing)
        }
    }

    var schema = Self.schema
    var files: [File]
    var folders: [Folder]
    var groups: [GroupOutput]

    init(items: [ListItem], folders: [VaultFolder] = [], groups: [GroupInfo] = [], missing: Set<String> = []) {
        self.folders = folders.map { Folder(id: $0.id, path: $0.path, groups: $0.groups, added: $0.added, missing: missing.contains($0.path)) }
        self.groups = groups.map(GroupOutput.init)
        files = items.map { item in
            let file = item.entry.file
            return File(
                id: file.id, name: file.name, groups: file.groups, size: file.size, state: file.state.rawValue, added: file.added,
                updated: file.updated, deletedAt: file.deletedAt, readableUntil: file.state == .active ? item.readableUntil : nil,
                links: item.entry.links.map { Link(id: $0.id, path: $0.path) },
                versions: item.versions.map { Version(id: $0.id, size: $0.size, replaced: $0.replaced, cause: $0.cause.rawValue) })
        }
    }
}

struct StatusOutput: Encodable {
    static let schema = "shisa.status/2"

    struct Counts: Encodable {
        var active: Int
        var deleted: Int
        var versions: Int
    }

    struct Vault: Encodable {
        var state: VaultStatus.State
    }

    struct Approval: Encodable {
        var fileID: String
        var path: String
        var source: String
        var until: Date
        var endOnLock: Bool
    }

    struct Problem: Encodable {
        var linkID: String
        var fileID: String
        var path: String
        var kind: String
        var advice: String
    }

    struct Skip: Encodable {
        var path: String
        var reason: String
        var advice: String
    }

    var schema = Self.schema
    var daemon: String
    var mounted: Bool?
    var fileSystemOff: Bool?
    var gateMode: String?
    var files: Counts?
    var vault: Vault?
    var checks: [CheckResult]
    var holdReasons: [String]
    var approvals: [Approval]
    var linkProblems: [Problem]
    var missingFolders: [String]
    var skippedFiles: [Skip]
    var groups: [GroupOutput]
    var limits = [Limits.anonymousReaders, Limits.grantEnd]

    enum CodingKeys: String, CodingKey {
        case schema, daemon, mounted, fileSystemOff, gateMode, files, vault, checks, approvals, linkProblems, missingFolders, skippedFiles, groups, limits
        case holdReasons = "hold_reasons"
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schema, forKey: .schema)
        try container.encode(daemon, forKey: .daemon)
        try container.encode(mounted, forKey: .mounted)
        try container.encode(fileSystemOff, forKey: .fileSystemOff)
        try container.encode(gateMode, forKey: .gateMode)
        try container.encode(files, forKey: .files)
        try container.encode(vault, forKey: .vault)
        try container.encode(checks, forKey: .checks)
        try container.encode(holdReasons, forKey: .holdReasons)
        try container.encode(approvals, forKey: .approvals)
        try container.encode(linkProblems, forKey: .linkProblems)
        try container.encode(missingFolders, forKey: .missingFolders)
        try container.encode(skippedFiles, forKey: .skippedFiles)
        try container.encode(groups, forKey: .groups)
        try container.encode(limits, forKey: .limits)
    }

    static let notRunning = StatusOutput(daemon: "not_running", approvals: [], linkProblems: [])

    init(daemon: String, mounted: Bool? = nil, fileSystemOff: Bool? = nil, gateMode: String? = nil, files: Counts? = nil,
         vault: Vault? = nil, checks: [CheckResult] = [], holdReasons: [String] = [],
         approvals: [Approval], linkProblems: [Problem], missingFolders: [String] = [], skippedFiles: [Skip] = [], groups: [GroupOutput] = []) {
        self.daemon = daemon
        self.mounted = mounted
        self.fileSystemOff = fileSystemOff
        self.gateMode = gateMode
        self.files = files
        self.vault = vault
        self.checks = checks
        self.holdReasons = holdReasons
        self.approvals = approvals
        self.linkProblems = linkProblems
        self.missingFolders = missingFolders
        self.skippedFiles = skippedFiles
        self.groups = groups
    }

    init(report: StatusReport, items: [ListItem]) {
        let vault = Vault(state: report.vault.state)
        guard report.vault.state == .open else {
            self.init(daemon: "running", vault: vault, checks: report.checks, holdReasons: report.holdReasons, approvals: [], linkProblems: [])
            return
        }
        let names = Dictionary(uniqueKeysWithValues: items.map { ($0.entry.file.id, $0.entry.displayPath) })
        let active = items.filter { $0.entry.file.state == .active }.count
        self.init(
            daemon: "running", mounted: report.mounted, fileSystemOff: report.fileSystemOff, gateMode: report.gateMode.rawValue,
            files: Counts(active: active, deleted: items.count - active, versions: items.reduce(0) { $0 + $1.versions.count }),
            vault: vault, checks: report.checks, holdReasons: report.holdReasons,
            approvals: report.grants.map {
                Approval(fileID: $0.fileID, path: names[$0.fileID] ?? $0.fileID, source: $0.source.rawValue, until: $0.until, endOnLock: $0.endOnLock)
            },
            linkProblems: report.problems.map {
                Problem(linkID: $0.linkID, fileID: $0.fileID, path: $0.path, kind: $0.kind.rawValue, advice: StatusReportText.describe($0))
            },
            missingFolders: report.missingFolders,
            skippedFiles: report.skippedFiles.map { Skip(path: $0.path, reason: $0.reason.rawValue, advice: FolderText.skipReason($0)) },
            groups: report.groups.map(GroupOutput.init))
    }
}

enum AuditLineOutput {
    static func line(_ data: Data) -> String {
        if let object = try? JSONSerialization.jsonObject(with: data), object is [String: Any],
           let compact = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) {
            return String(decoding: compact, as: UTF8.self)
        }
        return JSONOutput.text(["raw": String(decoding: data, as: UTF8.self)], pretty: false)
    }
}
