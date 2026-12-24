import Foundation
import ShisaCore

struct InstallResult {
    enum State: String {
        case started
        case ok
        case failed
    }

    enum Entry: Equatable {
        case note(String)
        case warning(String, fix: String)
        case failure(String, fix: String)

        init?(_ line: Substring) {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count == 3, !fields[1].isEmpty else { return nil }
            let detail = String(fields[1])
            let fix = String(fields[2])
            switch fields[0] {
            case "note" where fix.isEmpty: self = .note(detail)
            case "warning" where !fix.isEmpty: self = .warning(detail, fix: fix)
            case "failure" where !fix.isEmpty: self = .failure(detail, fix: fix)
            default: return nil
            }
        }
    }

    let state: State
    let timestamp: String
    let entries: [Entry]

    init?(_ text: String) {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard let header = lines.first?.split(separator: "\t"), header.count == 2,
              lines.last == "", let state = State(rawValue: String(header[0])),
              (try? Date.ISO8601FormatStyle().parse(String(header[1]))) != nil else { return nil }
        let rows = lines.dropFirst().dropLast()
        let entries = rows.compactMap(Entry.init)
        let hasFailure = entries.contains { if case .failure = $0 { true } else { false } }
        guard entries.count == rows.count, hasFailure == (state == .failed) else { return nil }
        self.state = state
        timestamp = String(header[1])
        self.entries = entries
    }

    static func check(layout: InstallLayout, files: any FileStatusProvider,
                      read: (String) -> String? = readRecord) -> DoctorCheck {
        var details: [String] = []
        var fixes: [String] = []
        let logFix = "Check the installer log at \(layout.installLog)"

        let folder = files.status(layout.logFolder)
        if folder == nil {
            details.append("No install result recorded")
        } else if !trusted(folder, kind: .directory) {
            details.append("Cannot read the install result from an untrusted log folder")
            fixes.append("Ask an administrator to check \(layout.logFolder)")
        } else if let record = files.status(layout.installResult) {
            if trusted(record, kind: .file), let text = read(layout.installResult), let result = InstallResult(text) {
                switch result.state {
                case .started:
                    details.append("Install started at \(result.timestamp) with no final result")
                    fixes.append("If Installer has closed, check the installer log at \(layout.installLog)")
                case .ok:
                    details.append("Install succeeded at \(result.timestamp)")
                case .failed:
                    details.append("Install failed at \(result.timestamp)")
                }
                for entry in result.entries {
                    switch entry {
                    case .note(let detail):
                        details.append(detail)
                    case .warning(let detail, let fix), .failure(let detail, let fix):
                        details.append(detail)
                        if !fixes.contains(fix) { fixes.append(fix) }
                    }
                }
            } else {
                details.append("Cannot read the install result at \(layout.installResult)")
                fixes.append(logFix)
            }
        } else {
            details.append("No install result recorded")
        }

        let launcherWork = layout.folder + "/.launcher"
        let oldLauncher = launcherWork + "/old"
        let paths = [layout.folder + "/.incoming", layout.folder + "/.previous", oldLauncher]
        let leftovers = paths.filter { files.status($0) != nil }
        if !leftovers.isEmpty {
            details.append("Files remain from an install: \(leftovers.joined(separator: ", "))")
            fixes.append("After Installer closes, ask an administrator to check the files listed")
        }
        if !leftovers.contains(oldLauncher), let work = files.status(launcherWork),
           work.kind == .directory, work.mode & 0o001 == 0 {
            details.append("A private installer folder can contain a saved app at \(oldLauncher)")
            fixes.append("After Installer closes, ask an administrator to check for a saved app at \(oldLauncher)")
        }

        return DoctorCheck(.installResult, status: fixes.isEmpty ? .pass : .warn,
                           detail: details.joined(separator: ". "),
                           fix: fixes.isEmpty ? nil : fixes.joined(separator: ". "))
    }

    private static func trusted(_ status: FileStatus?, kind: FileStatus.Kind) -> Bool {
        guard let status else { return false }
        return status.owner == 0 && status.kind == kind && !status.groupOrOtherCanWrite
    }

    private static func readRecord(_ path: String) -> String? {
        let limit = 64 * 1024
        guard let file = try? FileHandle(forReadingFrom: URL(filePath: path)) else { return nil }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: limit + 1), data.count <= limit else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
