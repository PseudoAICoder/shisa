import Foundation

/// A new plain file that a watched folder found, with its stamp when it was found.
public struct IntakeFile: Equatable, Sendable {
    public var path: String
    public var folder: String
    public var stamp: FileStamp

    public init(path: String, folder: String, stamp: FileStamp) {
        self.path = path
        self.folder = folder
        self.stamp = stamp
    }
}

/// The new files of the watched folders that wait for the Touch ID prompt that protects them (spec 4.4a).
///
/// - One prompt for a burst: a folder is asked for `IntakeLimit.gatherSeconds` after its first waiting file, for all its
///   waiting files.
/// - One intake prompt at a time: no batch starts while one is asked.
/// - A refused content is not asked for again: a file comes back only with a new stamp.
/// - Prompt-flood limit: after a refused or unanswered prompt a folder waits `IntakeLimit.coolOff(refusals:)` before
///   its next prompt, and the wait doubles with each refusal in a row. New files wait and are listed meanwhile. An
///   approval ends the wait.
public struct IntakeQueue: Sendable {
    private struct Waiting {
        var file: IntakeFile
        var since: Date
    }

    private struct Limit {
        var refusals = 0
        var until: Date?
    }

    private var waiting: [String: Waiting] = [:]
    private var asking: [String: IntakeFile] = [:]
    private var refused: [String: IntakeFile] = [:]
    private var limits: [String: Limit] = [:]

    public init() {}

    public enum Offer: Equatable, Sendable {
        /// The file waits for a prompt.
        case queued
        /// The person refused this content already.
        case refused
        /// The file is in the prompt on screen.
        case asking
    }

    /// Adds `file` to the files that wait, or updates its stamp. A refused content stays refused.
    @discardableResult
    public mutating func offer(_ file: IntakeFile, now: Date) -> Offer {
        if asking[file.path] != nil { return .asking }
        if let declined = refused[file.path] {
            guard declined.stamp != file.stamp else { return .refused }
            refused[file.path] = nil
        }
        waiting[file.path] = Waiting(file: file, since: waiting[file.path]?.since ?? now)
        return .queued
    }

    /// When the next batch may start: nil while a batch is asked or when no file waits.
    public func nextAsk() -> Date? {
        guard asking.isEmpty else { return nil }
        return Set(waiting.values.map(\.file.folder)).compactMap(readyTime).min()
    }

    private func readyTime(_ folder: String) -> Date? {
        guard let first = waiting.values.filter({ $0.file.folder == folder }).map(\.since).min() else { return nil }
        let gathered = first.addingTimeInterval(IntakeLimit.gatherSeconds)
        guard let until = limits[folder]?.until else { return gathered }
        return max(gathered, until)
    }

    /// Starts the next batch: every waiting file of the folder that is ready first. Nil while a batch is asked or when no
    /// folder is ready at `now`.
    public mutating func startBatch(now: Date) -> [IntakeFile]? {
        guard asking.isEmpty else { return nil }
        let ready = Set(waiting.values.map(\.file.folder)).compactMap { folder in readyTime(folder).map { (folder, $0) } }
            .filter { $0.1 <= now }.min { ($0.1, $0.0) < ($1.1, $1.0) }
        guard let folder = ready?.0 else { return nil }
        let batch = waiting.values.map(\.file).filter { $0.folder == folder }.sorted { $0.path < $1.path }
        for file in batch {
            waiting[file.path] = nil
            asking[file.path] = file
        }
        return batch
    }

    /// Ends the batch after an approval: the folder's wait ends. The caller offers again each file that changed.
    public mutating func approved() {
        for folder in Set(asking.values.map(\.folder)) { limits[folder] = nil }
        asking = [:]
    }

    /// Ends the batch after a refusal, a timeout or a failure: its files are refused at their stamps, and their folder
    /// waits before its next prompt.
    public mutating func refused(now: Date) {
        for folder in Set(asking.values.map(\.folder)) {
            var limit = limits[folder] ?? Limit()
            limit.refusals += 1
            limit.until = now.addingTimeInterval(IntakeLimit.coolOff(refusals: limit.refusals))
            limits[folder] = limit
        }
        for file in asking.values { refused[file.path] = file }
        asking = [:]
    }

    /// Ends the batch with no prompt: none of its files needed one any more.
    public mutating func dropped() {
        asking = [:]
    }

    public mutating func retainBatch(_ paths: Set<String>) {
        asking = asking.filter { paths.contains($0.key) }
    }

    /// Forgets the files whose paths match `drop`.
    public mutating func forget(where drop: (String) -> Bool) {
        waiting = waiting.filter { !drop($0.key) }
        refused = refused.filter { !drop($0.key) }
    }

    /// The files that wait or were refused, as skips.
    public var skips: [FolderSkip] {
        let open = (Array(waiting.values.map(\.file)) + Array(asking.values)).map {
            FolderSkip(path: $0.path, reason: .awaitingApproval, detail: "")
        }
        return open + refused.values.map { FolderSkip(path: $0.path, reason: .refused, detail: "") }
    }

    /// When the folder may be asked again after refusals, or nil when it has no wait.
    public func coolOffEnd(of folder: String) -> Date? {
        limits[folder]?.until
    }
}

/// The timing of intake prompts.
public enum IntakeLimit {
    /// A folder is asked this long after its first waiting file, so that a burst of new files gives one prompt.
    public static let gatherSeconds: TimeInterval = FolderRules.quietSeconds

    /// The first wait after a refused prompt. It doubles with each refusal in a row, up to `maxCoolOffSeconds`.
    public static let firstCoolOffSeconds: TimeInterval = 60
    public static let maxCoolOffSeconds: TimeInterval = 15 * 60

    public static func coolOff(refusals: Int) -> TimeInterval {
        guard refusals > 0 else { return 0 }
        return min(firstCoolOffSeconds * pow(2, Double(min(refusals - 1, 16))), maxCoolOffSeconds)
    }
}
