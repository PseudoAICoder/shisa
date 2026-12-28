import ArgumentParser
import Foundation
import ShisaCore
import Testing
@testable import ShisaClient
@testable import shisa

@Suite struct ReferenceTests {
    @Test func helpGroupsCommandsAndColorsOnlyTheirNames() {
        let generated = Shisa.helpMessage(columns: 80)
        let plain = HelpText.render(generated, useColor: false)
        let colored = HelpText.render(generated, useColor: true)
        for group in Shisa.configuration.groupedSubcommands {
            #expect(plain.contains("\n\(group.name):\n"))
            for command in group.subcommands {
                let name = CLIReference.name(of: command)
                #expect(colored.contains("\n  \u{001B}[36m\(name)\u{001B}[39m  "))
            }
        }
        #expect(colored.components(separatedBy: "\u{001B}[36m").count == Shisa.configuration.subcommands.count + 1)
        #expect(colored.replacingOccurrences(of: "\u{001B}[36m", with: "")
            .replacingOccurrences(of: "\u{001B}[39m", with: "") == plain)
    }

    @Test func everyCommandIsDocumented() {
        #expect(CLIReference.commands.count == CLIReference.allCommands.count, "every subcommand conforms to DocumentedCommand")
        for command in CLIReference.commands {
            let name = CLIReference.name(of: command)
            let doc = command.doc
            #expect(!command.configuration.abstract.isEmpty, "\(name) has an abstract")
            #expect(!doc.examples.isEmpty, "\(name) has examples")
            #expect(doc.examples.allSatisfy { $0.command.hasPrefix("shisa \(name)") || $0.command.contains("| shisa \(name)") || name == "reference" },
                    "\(name) examples run \(name)")
            #expect(!doc.exits.isEmpty, "\(name) lists its exit codes")
            #expect(doc.exits.contains(.usage), "\(name) can exit with a usage error")
            #expect(command.configuration.discussion == doc.discussion, "\(name) shows its doc in help")
            if doc.daemon == .required { #expect(doc.exits.contains(.daemonUnavailable), "\(name) needs the daemon") }
        }
    }

    @Test func contributorReferenceUsesItsOwnCommand() {
        let command = "shisa-com.example.shisa.debug"
        let text = CLIReference.markdown(command: command)
        #expect(text.contains("$ \(command) purge --deleted --yes"))
        #expect(text.contains("`\(command) reference`"))
        #expect(!text.contains("$ shisa "))
        #expect(text.contains("`shisa.error/1`"))
    }

    @Test func everyCredentialChangeAsksTheDaemonForTouchID() {
        let docs = Dictionary(uniqueKeysWithValues: CLIReference.commands.map { (CLIReference.name(of: $0), $0.doc) })
        for name in ["approve", "run", "unprotect", "protect", "update", "delete", "purge"] {
            #expect(docs[name]?.person?.enforcedBy == "Touch ID", "\(name) asks the daemon for Touch ID")
            #expect(docs[name]?.exits.contains(.denied) == true, "\(name) exits with denied when the person refuses")
        }
        #expect(docs["init"]?.exits.contains(.denied) == true, "new keys for an empty vault ask for Touch ID")
        let reference = CLIReference.markdown()
        #expect(reference.contains("| `shisa purge` | Type `purge` to confirm"))
        #expect(!reference.contains("need no approval"))
        #expect(reference.contains("| nothing |"))
    }

    @Test func everyExampleParses() throws {
        for command in CLIReference.commands {
            for example in command.doc.examples {
                let words = example.command.components(separatedBy: "| ").last!.split(separator: " ").map(String.init)
                guard words.first == "shisa", words.count > 1, !words[1].hasPrefix("-") else { continue }
                #expect(throws: Never.self, "\(example.command)") { _ = try Shisa.parseAsRoot(Array(words.dropFirst())) }
            }
        }
    }

    @Test func commandsWithJSONTakeTheFlag() throws {
        for command in CLIReference.commands where command.doc.json != nil {
            let name = CLIReference.name(of: command)
            #expect(throws: Never.self, "\(name) --json") { _ = try Shisa.parseAsRoot(name.split(separator: " ").map(String.init) + ["--json"]) }
        }
    }

    @Test func referenceNamesEveryErrorKindAndCommand() {
        let text = CLIReference.markdown()
        for kind in ErrorKind.allCases { #expect(text.contains("| \(kind.exitCode) | `\(kind.rawValue)` |")) }
        for command in CLIReference.commands { #expect(text.contains("### shisa \(CLIReference.name(of: command))")) }
    }

    @Test func theReferenceNamesTheClassOfEachCommand() {
        let platform = CLIReference.commands.filter { $0.doc.commandClass == .platform }.map(CLIReference.name(of:))
        #expect(platform == ["upgrade", "uninstall", "skill", "skill setup", "skill remove", "skill status", "skill show"])
        let text = CLIReference.markdown()
        #expect(text.contains("| `upgrade`, `uninstall`, `skill`"))
        #expect(text.components(separatedBy: "\nClass: platform.\n").count == platform.count + 1)
        #expect(text.components(separatedBy: "\nClass: core.\n").count == CLIReference.commands.count - platform.count + 1)
    }

    @Test func exitCodesAreDistinctAndStable() {
        let codes = ErrorKind.allCases.map(\.exitCode)
        #expect(codes == [1, 2, 3, 4, 5, 6, 7])
    }
}

@Suite struct JSONOutputTests {
    static let date = Date(timeIntervalSince1970: 1_800_000_000)

    static func keys(_ text: String) throws -> Set<String> {
        let object = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        return paths(object, prefix: "")
    }

    static func paths(_ object: [String: Any], prefix: String) -> Set<String> {
        var result = Set<String>()
        for (key, value) in object {
            let path = prefix + key
            result.insert(path)
            if let child = value as? [String: Any] { result.formUnion(paths(child, prefix: path + ".")) }
            if let array = value as? [[String: Any]], let first = array.first { result.formUnion(paths(first, prefix: path + "[].")) }
        }
        return result
    }

    static func documented(_ schema: String) throws -> Set<String> {
        let shape = try #require(JSONOutput.shapes.first { $0.schema == schema })
        return Set(shape.fields.map(\.name))
    }

    static let file = VaultFile(id: "3f9a0c1d2e4b5a67", name: "credentials", size: 120, mode: 0o600, groups: ["aws"], added: date)
    static let link = VaultLink(id: "aa11bb22cc33dd44", fileID: file.id, path: "~/.aws/credentials", device: nil, inode: nil, added: date)
    static let item = ListItem(entry: FileEntry(file: file, links: [link]), readableUntil: date,
                               versions: [VaultVersion(id: "cc11dd22ee33ff44", fileID: file.id, size: 100, stored: date, replaced: date, cause: .reimport)])

    @Test func listMatchesItsDocumentedFields() throws {
        let folder = VaultFolder(id: "bb11cc22dd33ee44", path: "~/.aws", groups: ["aws"], added: Self.date)
        let text = JSONOutput.text(ListOutput(items: [Self.item], folders: [folder], groups: Self.groups, missing: ["~/.aws"]))
        #expect(try Self.keys(text) == Self.documented(ListOutput.schema))
        let object = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let file = try #require((object["files"] as? [[String: Any]])?.first)
        #expect(file["groups"] as? [String] == ["aws"] && file["group"] == nil)
        #expect((object["folders"] as? [[String: Any]])?.first?["groups"] as? [String] == ["aws"])
        let groups = try #require(object["groups"] as? [[String: Any]])
        #expect(groups.map { $0["name"] as? String } == ["aws", "gcp"])
        #expect(groups.map { $0["unlockTogether"] as? Bool } == [true, false])
        #expect(groups.map { $0["files"] as? Int } == [1, 0])
        #expect(text.contains("\"schema\" : \"shisa.list/1\""))
        #expect(text.contains("\"deletedAt\" : null"), "unknown values are null, not left out")
    }

    @Test func statusMatchesItsDocumentedFields() throws {
        let report = StatusReport(
            mounted: true, gateMode: .hold,
            grants: [GrantInfo(fileID: Self.file.id, source: .approve, until: Self.date, leaseID: nil, endOnLock: false)],
            problems: [LinkProblem(linkID: Self.link.id, fileID: Self.file.id, path: Self.link.path, kind: .replaced)],
            checks: [CheckID.moduleInUse.result(.fail)], missingFolders: ["~/.aws"],
            skippedFiles: [FolderSkip(path: "~/.aws/big", reason: .tooLarge, detail: "")], groups: Self.groups)
        let text = JSONOutput.text(StatusOutput(report: report, items: [Self.item]))
        #expect(try Self.keys(text) == Self.documented(StatusOutput.schema))
        let down = try Self.keys(JSONOutput.text(StatusOutput.notRunning))
        #expect(down == ["schema", "daemon", "mounted", "fileSystemOff", "gateMode", "files", "vault", "checks", "hold_reasons", "approvals", "linkProblems", "missingFolders", "skippedFiles", "groups", "limits"])
    }

    static let groups = [GroupInfo(name: "aws", unlockTogether: true, files: 1), GroupInfo(name: "gcp", unlockTogether: false, files: 0)]

    @Test func groupListMatchesItsDocumentedFields() throws {
        let text = JSONOutput.text(GroupListOutput(groups: Self.groups))
        #expect(try Self.keys(text) == Self.documented(GroupListOutput.schema))
        #expect(text.contains("\"schema\" : \"shisa.groups/1\""))
    }

    @Test func doctorMatchesItsDocumentedFields() throws {
        let checks = [DoctorCheck(.vault, status: .fail, detail: "none", fix: "Run `shisa init`"),
                      DoctorCheck(.mount, status: .pass, detail: "~/x", fix: "ignored")]
        let output = DoctorOutput(report: DoctorReport(checks: checks))
        #expect(!output.ok && output.failures == 1 && output.warnings == 0)
        let json = try #require(JSONSerialization.jsonObject(with: Data(JSONOutput.text(output).utf8)) as? [String: Any])
        let rows = try #require(json["checks"] as? [[String: Any]])
        #expect(rows.allSatisfy { Set($0.keys) == ["group", "id", "status", "detail"] })
        #expect(output.checks.map(\.group) == [.vault, .vault])
        #expect(try Self.keys(JSONOutput.text(output)) == Self.documented(DoctorOutput.schema))
    }

    @Test func errorMatchesItsDocumentedFields() throws {
        let text = JSONOutput.error(kind: .notFound, code: 5, message: "~/x is not protected")
        #expect(!text.contains("\n"), "one line on standard error")
        let fields = try Self.documented(ErrorOutput.schema).union(["error"])
        #expect(try Self.keys(text) == fields.filter { !$0.hasPrefix("error.check") })
        let error = ClientError(code: .failure, message: "Changed wording", check: CheckReference(.integrity))
        let withCheck = JSONOutput.error(kind: error.kind, code: error.kind.exitCode, message: error.message, check: error.check)
        #expect(try Self.keys(withCheck) == fields)
        #expect(withCheck.contains("integrity"))
    }

    @Test func auditLinesStayJSON() {
        #expect(AuditLineOutput.line(Data(#"{"ts":"t","event":"protect","file":"~/a/b"}"#.utf8)) == #"{"event":"protect","file":"~/a/b","ts":"t"}"#)
        #expect(AuditLineOutput.line(Data("not json".utf8)) == #"{"raw":"not json"}"#)
    }

    @Test func jsonBeforeTheTerminatorAsksForJSONErrors() {
        #expect(ShisaMain.wantsJSON(["status", "--json"]))
        #expect(ShisaMain.wantsJSON(["run", "--json", "-g", "a", "--", "x"]))
        #expect(!ShisaMain.wantsJSON(["run", "-g", "a", "--", "tool", "--json"]))
    }
}
