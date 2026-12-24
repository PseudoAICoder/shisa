import Foundation
import ShisaCore
import ShisaTestSupport
import Testing
@testable import ShisaClient
@testable import shisa

@Suite struct SkillTests {
    let home: TempHome
    let skills: AgentSkills

    init() throws {
        home = try TempHome()
        skills = AgentSkills.current(paths: VaultPaths(home: home.url, identity: .officialFixture(.release)), environment: [:])
    }

    func path(_ tail: String) -> String { home.url.appending(path: tail).path(percentEncoded: false) }

    func makeFolder(_ tail: String) throws {
        try FileManager.default.createDirectory(atPath: path(tail), withIntermediateDirectories: true)
    }

    func read(_ tail: String) -> String? { try? String(contentsOfFile: path(tail), encoding: .utf8) }

    @Test func setupInstallsIntoEachFoundAgentAndASecondRunChangesNothing() throws {
        try makeFolder(".claude")
        try makeFolder(".gemini/antigravity")
        let first = skills.setup(agents: [], force: false, dryRun: false)
        #expect(first.map(\.target.agent) == [.claude, .antigravity])
        #expect(first.allSatisfy { $0.action == .installed })
        #expect(read(".claude/skills/shisa/SKILL.md") == skills.text)
        #expect(read(".gemini/config/skills/shisa/SKILL.md") == skills.text)
        #expect(read(".agents/skills/shisa/SKILL.md") == nil)
        let second = skills.setup(agents: [], force: false, dryRun: false)
        #expect(second.allSatisfy { $0.action == .unchanged && $0.state == .current })
    }

    @Test func withNoAgentFoundTheSkillGoesIntoTheSharedFolder() {
        let results = skills.setup(agents: [], force: false, dryRun: false)
        #expect(results.map(\.target.agent) == [.codex])
        #expect(results.first?.target.found == false)
        #expect(read(".agents/skills/shisa/SKILL.md") == skills.text)
    }

    @Test func theConfigFolderVariablesAreRead() throws {
        try makeFolder("custom-claude")
        let custom = AgentSkills.current(paths: VaultPaths(home: home.url, identity: .officialFixture(.release)),
                                         environment: ["CLAUDE_CONFIG_DIR": path("custom-claude")])
        let results = custom.setup(agents: [.claude], force: false, dryRun: false)
        #expect(results.first?.action == .installed)
        #expect(read("custom-claude/skills/shisa/SKILL.md") == skills.text)
    }

    @Test func aSymlinkedSkillsFolderStaysASymlink() throws {
        try makeFolder("synced/skills")
        try FileManager.default.createSymbolicLink(atPath: path(".agents"), withDestinationPath: path("synced"))
        _ = skills.setup(agents: [.codex], force: false, dryRun: false)
        let attributes = try FileManager.default.attributesOfItem(atPath: path(".agents"))
        #expect(attributes[.type] as? FileAttributeType == .typeSymbolicLink)
        #expect(read("synced/skills/shisa/SKILL.md") == skills.text)
        _ = skills.remove(agents: [.codex], dryRun: false)
        #expect(read("synced/skills/shisa/SKILL.md") == nil)
        #expect((try FileManager.default.attributesOfItem(atPath: path(".agents")))[.type] as? FileAttributeType == .typeSymbolicLink)
    }

    @Test func aForeignSkillIsLeftAloneUnlessForced() throws {
        try makeFolder(".claude/skills/shisa")
        let theirs = "---\nname: shisa\n---\ntheirs\n"
        try theirs.write(toFile: path(".claude/skills/shisa/SKILL.md"), atomically: true, encoding: .utf8)
        let skipped = skills.setup(agents: [.claude], force: false, dryRun: false)
        #expect(skipped.first?.state == .foreign)
        #expect(skipped.first?.action == .skipped)
        #expect(read(".claude/skills/shisa/SKILL.md") == theirs)
        #expect(skills.remove(agents: [.claude], dryRun: false).first?.action == .skipped)
        #expect(read(".claude/skills/shisa/SKILL.md") == theirs)
        let forced = skills.setup(agents: [.claude], force: true, dryRun: false)
        #expect(forced.first?.action == .replaced)
        #expect(read(".claude/skills/shisa/SKILL.md") == skills.text)
    }

    @Test func aSkillFileThatIsASymlinkIsNeverRemovedOrReplaced() throws {
        try makeFolder("dotfiles")
        try skills.text.write(toFile: path("dotfiles/SKILL.md"), atomically: true, encoding: .utf8)
        try makeFolder(".claude/skills/shisa")
        try FileManager.default.createSymbolicLink(atPath: path(".claude/skills/shisa/SKILL.md"), withDestinationPath: path("dotfiles/SKILL.md"))
        #expect(skills.state(of: skills.target(.claude)) == .foreign)
        #expect(skills.remove(agents: [.claude], dryRun: false).first?.action == .skipped)
        let forced = skills.setup(agents: [.claude], force: true, dryRun: false)
        #expect(forced.first?.action == .failed)
        #expect(read("dotfiles/SKILL.md") == skills.text)
        let attributes = try FileManager.default.attributesOfItem(atPath: path(".claude/skills/shisa/SKILL.md"))
        #expect(attributes[.type] as? FileAttributeType == .typeSymbolicLink)
    }

    @Test func aLinkToAMissingFolderIsNamedInTheFailure() throws {
        try FileManager.default.createSymbolicLink(atPath: path(".agents"), withDestinationPath: path("gone"))
        let result = try #require(skills.setup(agents: [.codex], force: false, dryRun: false).first)
        #expect(result.action == .failed)
        #expect(result.message == "\(path(".agents")) is a link to a missing folder")
        #expect(!FileManager.default.fileExists(atPath: path("gone")))
    }

    @Test func aFolderWithOtherFilesButNoSkillIsForeign() throws {
        try makeFolder(".claude/skills/shisa")
        try "x".write(toFile: path(".claude/skills/shisa/notes.txt"), atomically: true, encoding: .utf8)
        #expect(skills.state(of: skills.target(.claude)) == .foreign)
    }

    @Test func anOlderMarkedSkillIsOutdatedAndUpdated() throws {
        try makeFolder(".claude/skills/shisa")
        try "---\nname: shisa\nmetadata:\n  shisa-skill: \"0\"\n---\nold\n".write(
            toFile: path(".claude/skills/shisa/SKILL.md"), atomically: true, encoding: .utf8)
        #expect(skills.state(of: skills.target(.claude)) == .outdated)
        #expect(skills.setup(agents: [.claude], force: false, dryRun: false).first?.action == .updated)
        #expect(read(".claude/skills/shisa/SKILL.md") == skills.text)
    }

    @Test func removeKeepsAFolderThatHoldsOtherFiles() throws {
        _ = skills.setup(agents: [.claude, .codex], force: false, dryRun: false)
        try "x".write(toFile: path(".claude/skills/shisa/notes.txt"), atomically: true, encoding: .utf8)
        let results = skills.remove(agents: [], dryRun: false)
        #expect(results.map(\.target.agent) == SkillAgent.allCases)
        #expect(results.map(\.action) == [.removed, .removed, .unchanged])
        #expect(read(".claude/skills/shisa/notes.txt") == "x")
        #expect(read(".claude/skills/shisa/SKILL.md") == nil)
        #expect(!FileManager.default.fileExists(atPath: path(".agents/skills/shisa")))
    }

    @Test func dryRunChangesNothing() throws {
        try makeFolder(".claude")
        #expect(skills.setup(agents: [], force: false, dryRun: true).first?.action == .installed)
        #expect(!FileManager.default.fileExists(atPath: path(".claude/skills")))
        _ = skills.setup(agents: [], force: false, dryRun: false)
        #expect(skills.remove(agents: [.claude], dryRun: true).first?.action == .removed)
        #expect(read(".claude/skills/shisa/SKILL.md") == skills.text)
    }

    @Test func theDebugBuildHasItsOwnSkill() throws {
        let debug = AgentSkills.current(paths: VaultPaths(home: home.url, identity: .officialFixture(.debug)), environment: [:])
        #expect(debug.target(.claude).folder.hasSuffix("/.claude/skills/shisa-debug"))
        #expect(debug.text.contains("name: shisa-debug\n"))
        #expect(debug.text.contains("`/usr/local/bin/shisa-debug`"))
        #expect(debug.text.contains("~/.shisa-debug/mnt"))
        #expect(!debug.text.contains("`shisa "))
        _ = skills.setup(agents: [.claude], force: false, dryRun: false)
        #expect(debug.state(of: debug.target(.claude)) == .missing)
    }

    @Test(arguments: [BuildFlavor.debug, .release])
    func contributorSkillUsesTheVaultMount(flavor: BuildFlavor) throws {
        let identity = BuildIdentity(flavor: flavor, team: "TEST123456", baseBundle: "com.example.shisa")
        let paths = VaultPaths(home: home.url, identity: identity)
        let contributor = AgentSkills.current(paths: paths, environment: [:])
        let result = contributor.setup(agents: [.codex], force: false, dryRun: false)
        #expect(result.first?.action == .installed)
        let installed = try #require(read(".agents/skills/\(contributor.name)/SKILL.md"))
        #expect(contributor.name.wholeMatch(of: /shisa-[0-9a-f]{24}/) != nil)
        #expect(SkillText.frontMatter(installed).first == "name: \(contributor.name)")
        #expect(installed.contains("`shisa-\(identity.base) protect PATH --group NAME`"))
        #expect(installed.contains("`/usr/local/bin/shisa-\(identity.base)`"))
        #expect(installed.contains("A protected file is a link into `\(paths.tildePath(paths.mountPoint))`."))
        #expect(!installed.contains("~/.shisa-\(identity.base)/mnt"))
    }

    @Test(arguments: [BuildFlavor.release, .debug]) func theFrontMatterIsValid(flavor: BuildFlavor) throws {
        let text = SkillText.markdown(flavor: flavor)
        let lines = SkillText.frontMatter(text)
        #expect(lines.first == "name: \(SkillText.name(flavor: flavor))")
        let description = try #require(lines.first { $0.hasPrefix("description: ") }).dropFirst("description: ".count)
        #expect(description.count < 1024)
        #expect(!description.contains(": "), "a plain YAML scalar")
        #expect(!description.contains("#"))
        #expect(SkillText.isMarked(text))
        let paths = VaultPaths(home: home.url, flavor: flavor)
        #expect(text.contains("A protected file is a link into `\(paths.tildePath(paths.mountPoint))`."))
    }

    @Test func everyCommandInTheSkillExists() throws {
        let text = skills.text
        let pattern = try Regex("`shisa ([a-z]+)")
        let named = Set(text.matches(of: pattern).map { String($0.output[1].substring ?? "") })
        let quoted = ["unprotect", "delete", "purge", "recover", "init", "uninstall"]
        let all = Set(CLIReference.commands.map(CLIReference.name(of:)))
        #expect(named.count >= 4)
        for name in named.union(quoted) { #expect(all.contains(name), "shisa \(name) exists") }
    }

    @Test func theJSONMatchesItsDocumentedFields() throws {
        let report = SkillReport(skills: skills, json: true, dryRun: false)
        let text = JSONOutput.text(SkillOutput(dryRun: false, skills: skills.status().map(report.entry)))
        #expect(try JSONOutputTests.keys(text) == JSONOutputTests.documented(SkillOutput.schema))
    }

    @Test func statusReportsEveryAgent() {
        #expect(skills.status().map(\.target.agent) == SkillAgent.allCases)
        #expect(skills.status().allSatisfy { $0.state == .missing && $0.action == nil })
    }

    @Test func theDoctorCheckWarnsOnlyForAnOutdatedSkill() throws {
        #expect(Doctor.agentSkill(skills.status()).detail == "no AI agent found")
        try makeFolder(".claude")
        let missing = Doctor.agentSkill(skills.status())
        #expect(missing.status == .pass)
        #expect(missing.detail.contains("shisa skill setup"))
        try makeFolder(".claude/skills/shisa")
        try "---\nmetadata:\n  shisa-skill: \"0\"\n---\n".write(toFile: path(".claude/skills/shisa/SKILL.md"), atomically: true, encoding: .utf8)
        let outdated = Doctor.agentSkill(skills.status())
        #expect(outdated.status == .warn)
        #expect(outdated.fix == "Run `shisa skill setup`")
    }
}
