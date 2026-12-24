import ArgumentParser
import Foundation
import ShisaClient
import ShisaCore

extension ShisaClient.SkillAgent: ArgumentParser.ExpressibleByArgument {}

struct SkillCommand: DocumentedCommand {
    static let doc = CommandDoc(
        commandClass: .platform,
        details: [
            "The skill tells an agent to protect each long-lived credential file that it creates or downloads, to tell the person about one that is not protected, and to use `shisa run` when a command opens protected files many times.",
            "Agents: Claude Code (skills folder of $CLAUDE_CONFIG_DIR or ~/.claude), Codex (~/.agents/skills, which OpenCode and Pi read too) and Antigravity (~/.gemini/config/skills). The skill holds no data from the vault.",
        ],
        changes: "only the skill files in the agents' folders (setup and remove).",
        daemon: .notUsed,
        examples: [
            Example(command: "shisa skill setup", result: "Install the skill into each agent found on this Mac."),
            Example(command: "shisa skill status", result: "Show whether each agent has the skill and whether it is current."),
        ],
        exits: [.failure, .usage, .conflict])

    static let configuration = CommandConfiguration(
        commandName: "skill",
        abstract: "Install, check or remove the skill that teaches AI agents to use Shisa.",
        discussion: doc.discussion,
        subcommands: [SkillSetupCommand.self, SkillRemoveCommand.self, SkillStatusCommand.self, SkillShowCommand.self]
    )
}

struct SkillSetupCommand: DocumentedCommand {
    static let doc = CommandDoc(
        commandClass: .platform,
        details: [
            "Without --agent, setup installs into each agent that it finds. When it finds none, it installs into ~/.agents/skills, which most agents read.",
            "Running it again is safe: it updates an outdated skill and leaves a current one. It writes through a folder that is a symlink and never replaces a symlink. A SKILL.md that is a symlink counts as not installed by Shisa.",
            "A skill of the same name that Shisa did not install is left as it is, and setup exits with 6. --force replaces it.",
        ],
        changes: "writes SKILL.md into the skill folder of each agent.",
        daemon: .notUsed,
        json: "`shisa.skill/1`",
        examples: [
            Example(command: "shisa skill setup", result: "Install the skill into each agent found on this Mac."),
            Example(command: "shisa skill setup --agent claude --dry-run", result: "Show what setup would do for Claude Code, and change nothing."),
        ],
        exits: [.failure, .usage, .conflict])

    static let configuration = CommandConfiguration(
        commandName: "setup",
        abstract: "Install the skill into the AI agents found on this Mac, or update it.",
        discussion: doc.discussion
    )

    @Option(name: .customLong("agent"), help: "Use only this agent: claude, codex or antigravity. Repeatable.")
    var agents: [SkillAgent] = []
    @Flag(help: "Report what would change, and change nothing.") var dryRun = false
    @Flag(help: "Replace a skill of the same name that Shisa did not install.") var force = false
    @Flag(help: "Print the result as JSON.") var json = false

    func run() throws {
        let skills = AgentSkills.current(paths: ClientPaths.current())
        let results = skills.setup(agents: agents, force: force, dryRun: dryRun)
        SkillReport(skills: skills, json: json, dryRun: dryRun).print(results)
        if results.contains(where: { $0.action == .failed }) { throw ClientError.failure("the skill could not be written for every agent") }
        if results.contains(where: { $0.action == .skipped }) {
            throw ClientError.conflict("a skill that Shisa did not install was left as it is; use --force to replace it")
        }
    }
}

struct SkillRemoveCommand: DocumentedCommand {
    static let doc = CommandDoc(
        commandClass: .platform,
        details: [
            "Without --agent, remove looks in every agent, also agents that are no longer installed. It removes only a skill that Shisa installed, never a SKILL.md that is a symlink.",
            "When a skills folder is a link into a synced folder (such as iCloud Drive), the removal reaches every Mac that syncs it, also Macs where Shisa stays installed. Run `shisa skill setup` there again.",
        ],
        changes: "removes SKILL.md, and its folder when nothing else is in it.",
        daemon: .notUsed,
        json: "`shisa.skill/1`",
        examples: [
            Example(command: "shisa skill remove", result: "Remove the skill from every agent."),
        ],
        exits: [.failure, .usage])

    static let configuration = CommandConfiguration(
        commandName: "remove",
        abstract: "Remove the skill from the AI agents.",
        discussion: doc.discussion
    )

    @Option(name: .customLong("agent"), help: "Use only this agent: claude, codex or antigravity. Repeatable.")
    var agents: [SkillAgent] = []
    @Flag(help: "Report what would change, and change nothing.") var dryRun = false
    @Flag(help: "Print the result as JSON.") var json = false

    func run() throws {
        let skills = AgentSkills.current(paths: ClientPaths.current())
        let results = skills.remove(agents: agents, dryRun: dryRun)
        SkillReport(skills: skills, json: json, dryRun: dryRun).print(results)
        if results.contains(where: { $0.action == .failed }) { throw ClientError.failure("the skill could not be removed from every agent") }
    }
}

struct SkillStatusCommand: DocumentedCommand {
    static let doc = CommandDoc(
        commandClass: .platform,
        details: ["States: current, outdated (an older text, or edited), missing, foreign (a skill of the same name that Shisa did not install) and unreadable."],
        changes: "nothing.",
        daemon: .notUsed,
        json: "`shisa.skill/1`",
        examples: [
            Example(command: "shisa skill status", result: "Show whether each agent has the skill and whether it is current."),
        ],
        exits: [.usage])

    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Show, for each AI agent, whether it is found and the state of its skill.",
        discussion: doc.discussion
    )

    @Flag(help: "Print the result as JSON.") var json = false

    func run() throws {
        let skills = AgentSkills.current(paths: ClientPaths.current())
        SkillReport(skills: skills, json: json, dryRun: false).print(skills.status())
    }
}

struct SkillShowCommand: DocumentedCommand {
    static let doc = CommandDoc(
        commandClass: .platform,
        details: ["An agent without the skill can run it to read the same rules."],
        changes: "nothing. It only prints.",
        daemon: .notUsed,
        examples: [
            Example(command: "shisa skill show", result: "Print SKILL.md."),
        ],
        exits: [.usage])

    static let configuration = CommandConfiguration(
        commandName: "show",
        abstract: "Print the skill that setup installs.",
        discussion: doc.discussion
    )

    func run() throws {
        FileHandle.standardOutput.write(Data(SkillText.markdown(flavor: .current).utf8))
    }
}

struct SkillReport {
    let skills: AgentSkills
    let json: Bool
    let dryRun: Bool
    var out: (String) -> Void = Console.out

    func print(_ results: [SkillResult]) {
        if json {
            out(JSONOutput.text(SkillOutput(dryRun: dryRun, skills: results.map { entry($0) })))
            return
        }
        for result in results {
            let agent = result.target.agent.displayName + (result.target.found ? "" : " (not found)")
            var line = "\(agent): \(label(result)) \(tilde(result.target.folder))"
            if let message = result.message { line += ": \(message)" }
            out(line)
        }
    }

    func entry(_ result: SkillResult) -> SkillOutput.Skill {
        SkillOutput.Skill(agent: result.target.agent.rawValue, found: result.target.found, path: tilde(result.target.folder),
                          state: result.state.rawValue, action: result.action?.rawValue, message: result.message)
    }

    func label(_ result: SkillResult) -> String {
        guard let action = result.action else { return result.state.rawValue.padding(toLength: 10, withPad: " ", startingAt: 0) }
        let verb = action.rawValue
        return dryRun && [.installed, .updated, .replaced, .removed].contains(action) ? "would be \(verb)" : verb
    }

    func tilde(_ path: String) -> String {
        let home = skills.home.hasSuffix("/") ? String(skills.home.dropLast()) : skills.home
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
}

struct SkillOutput: Encodable {
    static let schema = "shisa.skill/1"

    struct Skill: Encodable {
        var agent: String
        var found: Bool
        var path: String
        var state: String
        var action: String?
        var message: String?

        enum CodingKeys: String, CodingKey { case agent, found, path, state, action, message }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(agent, forKey: .agent)
            try container.encode(found, forKey: .found)
            try container.encode(path, forKey: .path)
            try container.encode(state, forKey: .state)
            try container.encode(action, forKey: .action)
            try container.encode(message, forKey: .message)
        }
    }

    var schema = Self.schema
    var dryRun: Bool
    var skills: [Skill]
}
