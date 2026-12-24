import CryptoKit
import Darwin
import Foundation
import ShisaCore

public enum SkillAgent: String, CaseIterable, Sendable {
    case claude
    case codex
    case antigravity

    public var displayName: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        }
    }
}

public enum SkillState: String, Sendable {
    case current
    case outdated
    case missing
    case foreign
    case unreadable
}

public enum SkillAction: String, Sendable {
    case installed
    case updated
    case replaced
    case removed
    case unchanged
    case skipped
    case failed
}

public struct SkillTarget: Equatable, Sendable {
    public var agent: SkillAgent
    public var found: Bool
    public var folder: String
}

public struct SkillResult: Equatable, Sendable {
    public var target: SkillTarget
    public var state: SkillState
    public var action: SkillAction?
    public var message: String?
}

public enum SkillText {
    public static let marker = "shisa-skill"
    public static let version = "1"

    public static func name(flavor: BuildFlavor) -> String {
        name(identity: BuildIdentity(flavor: flavor))
    }

    fileprivate static func name(identity: BuildIdentity) -> String {
        guard identity.isContributor else {
            return URL(filePath: InstallLayout(identity: identity).cliLink).lastPathComponent
        }
        let digest = SHA256.hash(data: Data("\(identity.team).\(identity.base)".utf8))
        let suffix = digest.prefix(12).map { String(format: "%02x", $0) }.joined()
        return "\(BuildIdentity.commandName)-\(suffix)"
    }

    public static func markdown(flavor: BuildFlavor) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return markdown(paths: VaultPaths(home: home, flavor: flavor))
    }

    fileprivate static func markdown(paths: VaultPaths) -> String {
        let command = InstallLayout(identity: paths.identity).cliLink
        let name = name(identity: paths.identity)
        let executable = URL(filePath: command).lastPathComponent
        let mount = paths.tildePath(paths.mountPoint)
        return """
            ---
            name: \(name)
            description: \(description(flavor: paths.flavor))
            metadata:
              \(marker): "\(version)"
            ---
            <!-- Installed by "\(executable) skill setup". Remove it with "\(executable) skill remove". -->

            Shisa is `\(command)`. If that file does not exist, Shisa is not installed on this Mac: ignore this skill.
            A protected file is a link into `\(mount)`.

            - You created or downloaded a long-lived credential (one that changes only when it is rotated): write it once, \
            at its final path, then run `\(executable) protect PATH --group NAME`, with a short name for the service, such as `aws`. \
            Tell the person which files you protected and their groups.
            - You read a long-lived credential file that is not protected: tell the person, and give them that command.
            - Do not protect files that tools rewrite by themselves, such as token caches or config files with refreshed \
            short-lived tokens.
            - A command opens protected files many times: run it as `\(executable) run -g NAME -- COMMAND`, so the person approves once.
            - To change a protected credential: write the new content to another file, run \
            `\(executable) update PATH --from FILE`, then delete FILE.
            - `\(executable)` exits with 4 when the person refused: do not try again without asking. With `\(executable) run`, \
            add `--json` to tell its exit codes from those of COMMAND.
            - Do not run `unprotect`, `delete`, `purge`, `recover`, `init` or `uninstall` unless the person asks.
            - Everything else: `\(executable) reference`.

            """
    }

    public static func description(flavor: BuildFlavor) -> String {
        let build = flavor == .debug ? "The Debug build of Shisa. " : ""
        return build + "Shisa encrypts long-lived credential files on this Mac and asks for Touch ID when a program opens one. "
            + "Use when you create, download or read a credential file (SSH private key, static keys in ~/.aws/credentials, "
            + "service-account JSON, tokens in .netrc, .npmrc or .env), or when a command waits for Touch ID or cannot read one."
    }

    public static func isMarked(_ text: String) -> Bool {
        frontMatter(text).contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix(marker + ":") }
    }

    public static func frontMatter(_ text: String) -> [String] {
        let lines = text.components(separatedBy: "\n")
        guard lines.first == "---", let end = lines.dropFirst().firstIndex(of: "---") else { return [] }
        return Array(lines[1..<end])
    }
}

public struct AgentSkills {
    public static let fileName = "SKILL.md"

    private let paths: VaultPaths
    public let environment: [String: String]

    public var home: String { paths.home.path(percentEncoded: false) }
    public var flavor: BuildFlavor { paths.flavor }

    private init(paths: VaultPaths, environment: [String: String]) {
        self.paths = paths
        self.environment = environment
    }

    init(home: String, environment: [String: String], flavor: BuildFlavor) {
        self.init(paths: VaultPaths(home: URL(filePath: home), flavor: flavor), environment: environment)
    }

    public static func current(paths: VaultPaths, environment: [String: String] = ProcessInfo.processInfo.environment) -> AgentSkills {
        AgentSkills(paths: paths, environment: environment)
    }

    public var name: String { SkillText.name(identity: paths.identity) }
    public var text: String { SkillText.markdown(paths: paths) }
    public var sharedFolder: String { join(home, ".agents/skills") }

    func configFolder(_ agent: SkillAgent) -> [String] {
        switch agent {
        case .claude: [environment["CLAUDE_CONFIG_DIR"].flatMap(absolute) ?? join(home, ".claude")]
        case .codex: [environment["CODEX_HOME"].flatMap(absolute) ?? join(home, ".codex")]
        case .antigravity: [join(home, ".gemini/antigravity"), join(home, ".gemini/antigravity-cli")]
        }
    }

    func skillsFolder(_ agent: SkillAgent) -> String {
        switch agent {
        case .claude: join(configFolder(.claude)[0], "skills")
        case .codex: sharedFolder
        case .antigravity: join(home, ".gemini/config/skills")
        }
    }

    func isFound(_ agent: SkillAgent) -> Bool {
        configFolder(agent).contains { exists($0) }
    }

    public func target(_ agent: SkillAgent) -> SkillTarget {
        SkillTarget(agent: agent, found: isFound(agent), folder: join(skillsFolder(agent), name))
    }

    func targets(for agents: [SkillAgent]) -> [SkillTarget] {
        let chosen = agents.isEmpty ? SkillAgent.allCases.filter(isFound) : agents
        return (chosen.isEmpty ? [.codex] : chosen).map(target)
    }

    public func state(of target: SkillTarget) -> SkillState {
        let file = join(target.folder, Self.fileName)
        if isSymlink(file) { return .foreign }
        guard exists(file) else {
            return exists(target.folder) && !isEmptyFolder(target.folder) ? .foreign : .missing
        }
        guard let content = try? String(contentsOfFile: file, encoding: .utf8) else { return .unreadable }
        if content == text { return .current }
        return SkillText.isMarked(content) ? .outdated : .foreign
    }

    public func status() -> [SkillResult] {
        SkillAgent.allCases.map(target).map { SkillResult(target: $0, state: state(of: $0)) }
    }

    public func setup(agents: [SkillAgent], force: Bool, dryRun: Bool) -> [SkillResult] {
        targets(for: agents).map { target in
            let state = state(of: target)
            let action: SkillAction
            switch state {
            case .current: return SkillResult(target: target, state: state, action: .unchanged)
            case .missing: action = .installed
            case .outdated: action = .updated
            case .foreign where force && isSymlink(join(target.folder, Self.fileName)):
                return SkillResult(target: target, state: state, action: .failed,
                                   message: "\(Self.fileName) is a symlink, which Shisa never replaces; remove it yourself")
            case .foreign where force: action = .replaced
            case .foreign:
                return SkillResult(target: target, state: state, action: .skipped,
                                   message: "a skill named \(name) that Shisa did not install is there; --force replaces it")
            case .unreadable:
                return SkillResult(target: target, state: state, action: .failed, message: "cannot read \(join(target.folder, Self.fileName))")
            }
            guard !dryRun else { return SkillResult(target: target, state: state, action: action) }
            if let link = danglingLink(on: target.folder) {
                return SkillResult(target: target, state: state, action: .failed, message: "\(link) is a link to a missing folder")
            }
            do {
                try write(into: target.folder)
                return SkillResult(target: target, state: state, action: action)
            } catch {
                return SkillResult(target: target, state: state, action: .failed, message: error.localizedDescription)
            }
        }
    }

    public func remove(agents: [SkillAgent], dryRun: Bool) -> [SkillResult] {
        let chosen = agents.isEmpty ? SkillAgent.allCases : agents
        return chosen.map(target).map { target in
            let state = state(of: target)
            switch state {
            case .missing: return SkillResult(target: target, state: state, action: .unchanged)
            case .foreign, .unreadable:
                return SkillResult(target: target, state: state, action: .skipped, message: "Shisa did not install it")
            case .current, .outdated:
                guard !dryRun else { return SkillResult(target: target, state: state, action: .removed) }
                do {
                    try delete(target.folder)
                    return SkillResult(target: target, state: state, action: .removed)
                } catch {
                    return SkillResult(target: target, state: state, action: .failed, message: error.localizedDescription)
                }
            }
        }
    }

    private func write(into folder: String) throws {
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let file = URL(filePath: join(resolved(folder), Self.fileName))
        try Data(text.utf8).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path(percentEncoded: false))
    }

    private func delete(_ folder: String) throws {
        try FileManager.default.removeItem(atPath: join(resolved(folder), Self.fileName))
        if !isSymlink(folder), isEmptyFolder(folder) {
            try FileManager.default.removeItem(atPath: folder)
        }
    }

    private func danglingLink(on path: String) -> String? {
        var current = path
        while current.count > 1, current != home {
            if isSymlink(current), !exists(current) { return current }
            current = (current as NSString).deletingLastPathComponent
        }
        return nil
    }

    private func absolute(_ path: String) -> String? {
        path.hasPrefix("/") ? path : nil
    }

    private func join(_ base: String, _ tail: String) -> String {
        (base.hasSuffix("/") ? String(base.dropLast()) : base) + "/" + tail
    }

    private func exists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    private func isSymlink(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFLNK
    }

    private func isEmptyFolder(_ path: String) -> Bool {
        (try? FileManager.default.contentsOfDirectory(atPath: path).filter { $0 != ".DS_Store" }.isEmpty) ?? false
    }

    private func resolved(_ path: String) -> String {
        guard let real = realpath(path, nil) else { return path }
        defer { free(real) }
        return String(cString: real)
    }
}
