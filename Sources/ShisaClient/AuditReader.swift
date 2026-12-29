import Darwin
import Foundation
import ShisaCore

public enum LogFormatter {
    public static func format(line: Data) -> String? {
        guard let object = object(line), let timestamp = object["ts"] as? String, let event = object["event"] as? String else { return nil }
        let parts = [timestamp, Format.pad(event, 14)] + [object["file"] as? String].compactMap { $0 } + extras(object)
        return parts.joined(separator: " ")
    }

    /// The fields of a line without its time, event and file, in the order and form of `format`.
    public static func details(line: Data) -> String {
        object(line).map(extras)?.joined(separator: " ") ?? ""
    }

    private static func object(_ line: Data) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: line) as? [String: Any]
    }

    private static func extras(_ object: [String: Any]) -> [String] {
        object.filter { !["ts", "event", "file"].contains($0.key) }.sorted { $0.key < $1.key }
            .map { key, value in
                let field: String
                switch (key, value) {
                case ("group", let name as String): field = GroupName.display(name)
                case ("groups", let names as [String]): field = names.map(GroupName.display).joined(separator: ", ")
                default: field = render(value)
                }
                return "\(key)=\(field)"
            }
    }

    private static func render(_ value: Any) -> String {
        switch value {
        case let text as String: text
        case let array as [Any]: array.map(render).joined(separator: " ")
        case let number as NSNumber:
            CFGetTypeID(number) == CFBooleanGetTypeID() ? (number.boolValue ? "true" : "false") : "\(number)"
        default: "\(value)"
        }
    }
}

/// The result of an audit event, as a filter shows it.
public enum AuditResult: String, CaseIterable, Sendable {
    case approved
    /// The person refused the prompt or did not answer it, or Shisa refused the open.
    case refused
    case failed
}

/// One line of the audit log. `raw` is the line as the daemon wrote it.
public struct AuditEntry: Equatable, Sendable {
    public let raw: Data
    public let time: Date?
    public let event: String?
    public let file: String?
    public let groups: [String]
    public let result: AuditResult?

    public init(line: Data) {
        raw = line
        guard case .object(let object)? = try? JSONDecoder().decode(JSONValue.self, from: line) else {
            time = nil
            event = nil
            file = nil
            groups = []
            result = nil
            return
        }
        time = Self.text(object["ts"]).flatMap { try? Date($0, strategy: .iso8601.year().month().day().time(includingFractionalSeconds: true)) }
        event = Self.text(object["event"])
        file = Self.text(object["file"])
        let group = Self.text(object["group"]).map { [$0] } ?? []
        if case .array(let names) = object["groups"] {
            groups = group + names.compactMap(Self.text)
        } else {
            groups = group
        }
        result = event.flatMap(AuditEvent.init(rawValue:)).flatMap { Self.result(of: $0, detail: Self.text(object["result"]), outcome: Self.text(object["outcome"])) }
    }

    /// The text that `shisa log` prints.
    public var line: String {
        LogFormatter.format(line: raw) ?? String(decoding: raw, as: UTF8.self)
    }

    /// The fields of the line other than its time, event and file, as `shisa log` prints them.
    public var details: String { LogFormatter.details(line: raw) }

    private static func text(_ value: JSONValue?) -> String? {
        if case .string(let text)? = value { text } else { nil }
    }

    private static let failedOutcomes = [RuntimeCheck.Outcome.doNotMount, .exit].map(\.auditName)

    static func result(of event: AuditEvent, detail: String?, outcome: String?) -> AuditResult? {
        switch event {
        case .runtimeCheck: outcome.map(failedOutcomes.contains) == true ? .failed : nil
        case .approved: .approved
        case .denied: detail == "failed" ? .failed : .refused
        case .timeout, .cooloffReject, .foreignUIDReject: .refused
        case .backupFailed, .integrityFailure, .linkReimportFailed, .mountFailed, .moduleWrongCopy, .updateHoldTimeout: .failed
        default: nil
        }
    }
}

public struct AuditFilter: Equatable, Sendable {
    /// A file or a folder in `~` form. A folder matches each file below it.
    public var file: String?
    public var result: AuditResult?
    private let search: String
    private let groupPaths: Set<String>

    public init(file: String? = nil, result: AuditResult? = nil, search: String = "", groupPaths: Set<String> = []) {
        self.file = file
        self.result = result
        self.search = search
        self.groupPaths = groupPaths
    }

    public func accepts(_ entry: AuditEntry) -> Bool {
        if let result, entry.result != result { return false }
        if let file {
            guard let path = entry.file, path == file || path.hasPrefix(file.hasSuffix("/") ? file : file + "/") else { return false }
        }
        guard !search.isEmpty else { return true }
        return entry.file.map { $0.localizedCaseInsensitiveContains(search) || groupPaths.contains($0) } == true
            || entry.groups.contains { $0.localizedCaseInsensitiveContains(search) }
    }
}

/// Reads the lines that the daemon adds to the audit log, also when the log rotates.
public struct AuditFollower: Sendable {
    private static let readLimit = 64 << 20

    private struct FileVersion: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let size: Int
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int

        init?(_ url: URL) {
            var info = stat()
            guard lstat(url.path(percentEncoded: false), &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
                  (0...Int64(AuditFollower.readLimit)).contains(info.st_size) else { return nil }
            device = info.st_dev
            inode = info.st_ino
            size = Int(info.st_size)
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
        }

        func isSameFile(as other: FileVersion?) -> Bool {
            device == other?.device && inode == other?.inode
        }
    }

    let url: URL
    let filter: AuditFilter
    private var version: FileVersion?
    private var offset: Int
    private var pending = Data()

    init(url: URL, filter: AuditFilter) {
        self.url = url
        self.filter = filter
        let version = FileVersion(url)
        self.version = version
        offset = version?.size ?? 0
    }

    /// The entries since the last call that the filter accepts. It does not wait.
    public mutating func next() -> [AuditEntry] {
        guard let next = FileVersion(url), next != version,
              let current = Self.read(url, version: next) else { return [] }
        var entries: [AuditEntry] = []
        if !next.isSameFile(as: version) {
            guard let rotated = unreadRotations(), next.isSameFile(as: FileVersion(url)) else { return [] }
            for file in rotated {
                entries += newEntries(in: file)
                resetPosition()
            }
            resetPosition()
        } else if current.count < offset {
            resetPosition()
        }
        version = next
        entries += newEntries(in: current)
        return entries.filter(filter.accepts)
    }

    private static func read(_ url: URL, version: FileVersion) -> Data? {
        guard let data = try? FileIO.readFile(url, limit: readLimit), version.isSameFile(as: FileVersion(url)) else { return nil }
        return data
    }

    private func unreadRotations() -> [Data]? {
        guard let version else { return [] }
        let rotations = (1..<AuditLog.defaultKeepFiles).compactMap { generation -> (URL, FileVersion)? in
            let path = AuditLog.generation(generation, of: url)
            return FileVersion(path).map { (path, $0) }
        }
        guard let previous = rotations.firstIndex(where: { $0.1.isSameFile(as: version) }) else { return [] }
        var buffers: [Data] = []
        for (path, stamp) in rotations[...previous].reversed() {
            guard let data = Self.read(path, version: stamp) else { return nil }
            buffers.append(data)
        }
        return buffers
    }

    private mutating func resetPosition() {
        offset = 0
        pending = Data()
    }

    private mutating func newEntries(in data: Data) -> [AuditEntry] {
        guard data.count > offset else { return [] }
        pending.append(data[offset...])
        offset = data.count
        var entries: [AuditEntry] = []
        while let newline = pending.firstIndex(of: 0x0A) {
            let line = Data(pending[pending.startIndex..<newline])
            pending = Data(pending[(newline + 1)...])
            if !line.isEmpty { entries.append(AuditEntry(line: line)) }
        }
        return entries
    }
}

extension VaultClient {
    /// The filter of `shisa log --file PATH --result RESULT`.
    public func auditFilter(file: URL? = nil, result: AuditResult? = nil) -> AuditFilter {
        AuditFilter(file: file.map(paths.tildePath), result: result)
    }

    /// `shisa log -n COUNT`: the latest `count` entries that `filter` accepts, oldest first, from the rotated files too.
    /// Reads the log file; it needs no daemon.
    public func log(count: Int, filter: AuditFilter = AuditFilter()) -> [AuditEntry] {
        guard count > 0 else { return [] }
        let wanted = filter == AuditFilter() ? count : Int.max
        let lines = AuditLog.latestLines(at: paths.auditLog, count: wanted)
        return Array(lines.reversed().lazy.map(AuditEntry.init(line:)).filter(filter.accepts).prefix(count).reversed())
    }

    /// `shisa log --follow`
    public func followLog(filter: AuditFilter = AuditFilter()) -> AuditFollower {
        AuditFollower(url: paths.auditLog, filter: filter)
    }
}
