import ArgumentParser
import Foundation
import ShisaCore
import ShisaXPC
import Testing
@testable import ShisaClient
@testable import shisa

@Suite struct ParsingTests {
    @Test func addTakesPathAndGroup() throws {
        let command = try #require(try Shisa.parseAsRoot(["protect", "~/.aws/credentials", "--group", "aws"]) as? ProtectCommand)
        #expect(command.path == "~/.aws/credentials")
        #expect(command.group == ["aws"])
        let short = try #require(try Shisa.parseAsRoot(["protect", "x", "-g", "g", "--group", "h"]) as? ProtectCommand)
        #expect(short.group == ["g", "h"])
        let none = try #require(try Shisa.parseAsRoot(["protect", "x"]) as? ProtectCommand)
        #expect(none.group.isEmpty)
    }

    @Test func eventsOnlyAcceptsSafeCursorValues() throws {
        for id in [0, Event.maximumID] {
            let command = try #require(try Shisa.parseAsRoot(["events", "--after", String(id)]) as? EventsCommand)
            #expect(command.after == id)
        }
        for id in [-1, Event.maximumID + 1] {
            #expect(throws: (any Error).self) { try Shisa.parseAsRoot(["events", "--after=\(id)"]) }
        }
    }

    @Test func protectRefusesABadGroupName() {
        for name in ["", "a\u{0}b"] {
            #expect(throws: (any Error).self) { try Shisa.parseAsRoot(["protect", "x", "-g", name]) }
        }
        #expect(throws: (any Error).self) { try Shisa.parseAsRoot(["protect", "x", "-g", "ok", "-g", ""]) }
    }

    @Test func groupSubcommandsParse() throws {
        let add = try #require(try Shisa.parseAsRoot(["groups", "add", "aws", "~/.aws/config", "~/.aws/credentials"]) as? GroupAddCommand)
        #expect(add.group == "aws" && add.paths == ["~/.aws/config", "~/.aws/credentials"])
        let remove = try #require(try Shisa.parseAsRoot(["groups", "remove", "aws", "~/.aws/config"]) as? GroupRemoveCommand)
        #expect(remove.group == "aws" && remove.paths == ["~/.aws/config"])
        let mark = try #require(try Shisa.parseAsRoot(["groups", "set", "aws", "--unlock-together"]) as? GroupSetCommand)
        #expect(mark.group == "aws" && mark.unlockTogether)
        let unmark = try #require(try Shisa.parseAsRoot(["groups", "set", "aws", "--no-unlock-together"]) as? GroupSetCommand)
        #expect(!unmark.unlockTogether)
        let list = try #require(try Shisa.parseAsRoot(["groups", "list", "--json"]) as? GroupListCommand)
        #expect(list.json)
    }

    @Test func groupSubcommandsRefuseMissingOrBadInput() {
        for arguments in [["groups", "add", "aws"], ["groups", "remove", "aws"], ["groups", "set", "aws"], ["groups", "add", "", "~/x"],
                          ["groups", "set", "", "--unlock-together"], ["groups", "remove", "x\u{0}", "~/x"]] {
            #expect(throws: (any Error).self) { try Shisa.parseAsRoot(arguments) }
        }
    }

    @Test func groupArgumentsPreservePunctuationAndWhitespace() throws {
        let name = "- 中文,测试\n🧑‍💻 "
        let add = try #require(Shisa.parseAsRoot(["groups", "add", "--", name, "~/x"]) as? GroupAddCommand)
        #expect(add.group == name)
        let protect = try #require(Shisa.parseAsRoot(["protect", "x", "--group=\(name)"]) as? ProtectCommand)
        #expect(protect.group == [name])
    }

    @Test func runSplitsOptionsFromTheCommandAtTheTerminator() throws {
        let command = try #require(try Shisa.parseAsRoot([
            "run", "-g", "aws", "-g", "gcp", "-f", "~/.netrc", "--for", "30m", "--end-on-lock", "--quiet",
            "--", "terraform", "apply", "-auto-approve", "--for", "x",
        ]) as? RunCommand)
        #expect(command.group == ["aws", "gcp"])
        #expect(command.file == ["~/.netrc"])
        #expect(!command.all)
        #expect(command.duration == "30m")
        #expect(command.endOnLock)
        #expect(command.quiet)
        #expect(command.command == ["terraform", "apply", "-auto-approve", "--for", "x"])
    }

    @Test func runWithAll() throws {
        let command = try #require(try Shisa.parseAsRoot(["run", "--all", "--", "env"]) as? RunCommand)
        #expect(command.all)
        #expect(!command.endOnLock)
        #expect(command.command == ["env"])
    }

    @Test func approveTakesPathsGroupsAndDuration() throws {
        let command = try #require(try Shisa.parseAsRoot(["approve", "~/a", "~/b", "-g", "aws", "--for", "10m", "--keep-on-lock"]) as? ApproveCommand)
        #expect(command.paths == ["~/a", "~/b"])
        #expect(command.group == ["aws"])
        #expect(command.duration == "10m")
        #expect(command.keepOnLock)
    }

    @Test func foldersAreNamedWithDirOrD() throws {
        let run = try #require(try Shisa.parseAsRoot(["run", "-d", "~/.aws", "--dir", "~/.config/gh", "--", "aws", "s3", "ls"]) as? RunCommand)
        #expect(run.dir == ["~/.aws", "~/.config/gh"])
        #expect(run.command == ["aws", "s3", "ls"])
        let approve = try #require(try Shisa.parseAsRoot(["approve", "-d", "~/.aws"]) as? ApproveCommand)
        #expect(approve.dir == ["~/.aws"] && approve.paths.isEmpty)
        #expect(!approve.keepOnLock)
        let unprotect = try #require(try Shisa.parseAsRoot(["unprotect", "-d", "~/.aws", "--dir", "~/.ssh"]) as? UnprotectCommand)
        #expect(unprotect.dir == ["~/.aws", "~/.ssh"] && unprotect.path == nil)
        let positional = try #require(try Shisa.parseAsRoot(["unprotect", "~/.aws"]) as? UnprotectCommand)
        #expect(positional.path == "~/.aws" && positional.dir.isEmpty)
        #expect(throws: (any Error).self) { try Shisa.parseAsRoot(["unprotect"]) }
    }

    @Test func updateTakesAFileOrStandardInput() throws {
        let fromFile = try #require(try Shisa.parseAsRoot(["update", "~/a", "--from", "new.txt"]) as? UpdateCommand)
        #expect(fromFile.from == "new.txt")
        let fromInput = try #require(try Shisa.parseAsRoot(["update", "~/a", "-"]) as? UpdateCommand)
        #expect(fromInput.standardInput == "-")
        #expect(throws: (any Error).self) { try Shisa.parseAsRoot(["update", "~/a"]) }
        #expect(throws: (any Error).self) { try Shisa.parseAsRoot(["update", "~/a", "-", "--from", "x"]) }
    }

    @Test func logAndRecoverOptions() throws {
        let log = try #require(try Shisa.parseAsRoot(["log", "-n", "5", "--follow"]) as? LogCommand)
        #expect(log.count == 5)
        #expect(log.follow)
        #expect(log.file == nil && log.result == nil)
        let filtered = try #require(try Shisa.parseAsRoot(
            ["log", "--file", "~/.aws", "--result", "refused", "-n", "5", "--follow", "--json"]) as? LogCommand)
        #expect(filtered.file == "~/.aws" && filtered.result == .refused)
        #expect(filtered.count == 5 && filtered.follow && filtered.json)
        #expect(throws: (any Error).self) { try Shisa.parseAsRoot(["log", "--result", "maybe"]) }
        let recover = try #require(try Shisa.parseAsRoot(["recover", "--key", "SHRK-2-X", "--to", "out"]) as? RecoverCommand)
        #expect(recover.key == "SHRK-2-X")
        #expect(recover.destination == "out")
        #expect(recover.source == nil)
        let fromBackup = try #require(try Shisa.parseAsRoot(["recover", "--key", "k", "--from", "/Volumes/Backup/shisa"]) as? RecoverCommand)
        #expect(fromBackup.source == "/Volumes/Backup/shisa")
    }

    @Test func initWaitsUntilTheRecoveryKeyIsMarkedSaved() {
        var answers = ["", "ok", " Saved "]
        var prompts = 0
        let saved = InitCommand.waitUntilSaved(prompt: { _ in prompts += 1 }, readLine: { answers.isEmpty ? nil : answers.removeFirst() })
        #expect(saved)
        #expect(prompts == 3)
        #expect(!InitCommand.waitUntilSaved(prompt: { _ in }, readLine: { nil }))
    }

    @Test func replaceKeysNeedsTheWordReplace() throws {
        let plain = try #require(try Shisa.parseAsRoot(["init"]) as? InitCommand)
        #expect(!plain.replaceKeys)
        let replacing = try #require(try Shisa.parseAsRoot(["init", "--replace-keys"]) as? InitCommand)
        #expect(replacing.replaceKeys)
        #expect(InitCommand.confirmReplace(prompt: { _ in }, readLine: { " Replace " }))
        for answer in ["", "y", "yes", "saved", nil] as [String?] {
            #expect(!InitCommand.confirmReplace(prompt: { _ in }, readLine: { answer }))
        }
        #expect(InitText.replaceKeysWarning.contains("open only with the old recovery key"))
    }

    @Test(arguments: [
        "init", "protect x", "update x -", "unprotect x", "list", "status", "approve x", "run -g a -- true", "lock", "log",
        "doctor", "recover --key k", "uninstall",
    ])
    func everyCommandOfTheSpecParses(_ line: String) throws {
        _ = try Shisa.parseAsRoot(line.split(separator: " ").map(String.init))
    }

    @Test(arguments: [
        ["run", "--", "true"],
        ["run", "-g", "aws"],
        ["run", "-g", "aws", "--"],
        ["run", "-g", "aws", "--for", "soon", "--", "true"],
        ["approve"],
        ["approve", "x", "--for", "0"],
        ["protect"],
        ["recover"],
        ["nonsense"],
        ["list", "--bogus"],
    ])
    func badUsageExitsWithTwo(_ arguments: [String]) {
        do {
            var command = try Shisa.parseAsRoot(arguments)
            try command.run()
            Issue.record("expected a usage error for \(arguments)")
        } catch {
            #expect(ExitStatus.code(for: error) == 2, "\(arguments): \(error)")
        }
    }
}

@Suite struct DurationTests {
    @Test(arguments: [
        ("90", 90), ("90s", 90), ("10m", 600), ("8h", 28_800), ("1d", 86_400), ("1h30m", 5400), ("2m30s", 150), (" 5M ", 300),
    ])
    func parses(_ text: String, _ seconds: Int) throws {
        #expect(try DurationParser.seconds(text) == seconds)
    }

    @Test(arguments: ["", "0", "-5", "0m", "m", "10x", "1h-3m", "h1", "1.5h", "99999999999999999999d", "10 m"])
    func rejects(_ text: String) {
        #expect(throws: ClientError.self) { try DurationParser.seconds(text) }
    }
}

@Suite struct ExitStatusTests {
    @Test func documentedCodes() {
        #expect(ExitStatus.code(for: ClientError.failure("x")) == 1)
        #expect(ExitStatus.code(for: ClientError.usage("x")) == 2)
        #expect(ExitStatus.code(for: ClientError.daemonNotRunning) == 3)
        #expect(ExitStatus.code(for: ClientError.denied("x")) == 4)
        #expect(ExitStatus.code(for: ClientError.notFound("x")) == 5)
        #expect(ExitStatus.code(for: ClientError.conflict("x")) == 6)
        #expect(ExitStatus.code(for: ClientError.needsTerminal("x")) == 7)
    }

    @Test func controlErrorCodesMap() {
        #expect(ClientError(code: .denied, message: "m") == .denied("m"))
        #expect(ClientError(code: .usage, message: "m") == .usage("m"))
        #expect(ClientError(code: .notFound, message: "m") == .notFound("m"))
        #expect(ClientError(code: .exists, message: "m") == .conflict("m"))
        #expect(ClientError(code: .failure, message: "m") == .failure("m"))
        #expect(ClientError(code: .unsupportedVersion, message: "m") == .unsupportedVersion("m"))
        #expect(ExitStatus.code(for: ClientError.unsupportedVersion("m")) == 1)
    }

    @Test func childStatusPassesThroughOrAddsOneTwentyEight() {
        #expect(ExitStatus.childStatus(exited: true, value: 7) == 7)
        #expect(ExitStatus.childStatus(exited: false, value: 15) == 143)
        #expect(ExitStatus.childStatus(exited: false, value: 9) == 137)
    }

    @Test func parserAndOtherErrors() {
        #expect(ExitStatus.code(for: ValidationError("x")) == 2)
        #expect(ExitStatus.code(for: CleanExit.helpRequest(Shisa.self)) == 0)
        #expect(ExitStatus.code(for: ExitCode(7)) == 7)
        #expect(ExitStatus.code(for: POSIXError(.EIO)) == 1)
    }

    @Test func daemonDownMessageNamesTheFailClosedState() {
        #expect(ClientError.daemonNotRunning.message.contains("No such file or directory"))
        #expect(ClientError.daemonNotRunning.message.hasPrefix("daemon not running or not genuine"))
    }
}

@Suite struct SignalForwardingTests {
    @Test func forwardsTheDocumentedSignals() {
        let all = Set(SignalForwarding.forwarded(terminalReachesChild: false))
        #expect(all == [SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGWINCH, SIGUSR1, SIGUSR2])
    }

    @Test func doesNotForwardWhatTheTerminalAlreadyDeliversToTheChild() {
        let shared = Set(SignalForwarding.forwarded(terminalReachesChild: true))
        #expect(shared == [SIGTERM, SIGUSR1, SIGUSR2])
        #expect(Set(SignalForwarding.ignoredWhileRunning).isSuperset(of: [SIGINT, SIGQUIT, SIGHUP, SIGWINCH]))
    }
}

@Suite struct FormattingTests {
    @Test func logLinesAreReadable() throws {
        let line = Data(#"{"ts":"2026-12-05T10:31:00.123Z","event":"lease_start","command":["terraform","apply"],"files":2,"ok":true}"#.utf8)
        let text = try #require(LogFormatter.format(line: line))
        #expect(text.hasPrefix("2026-12-05T10:31:00.123Z lease_start"))
        #expect(text.contains("command=terraform apply"))
        #expect(text.contains("files=2"))
        #expect(text.contains("ok=true"))
        let withFile = try #require(LogFormatter.format(line: Data(#"{"ts":"t","event":"approved","file":"~/.aws/credentials","seconds":60}"#.utf8)))
        #expect(withFile.contains("~/.aws/credentials seconds=60"))
        #expect(LogFormatter.format(line: Data("garbage".utf8)) == nil)
    }

    @Test func statusTextCarriesBothLimitsAndTheProblems() {
        let entry = FileEntry(
            file: VaultFile(id: "9f2c41d07ab3e655", name: "credentials", size: 116, mode: 0o600, added: Date()),
            links: [VaultLink(id: "0123456789abcdef", fileID: "9f2c41d07ab3e655", path: "~/.aws/credentials", added: Date())]
        )
        let report = StatusReport(
            mounted: true, gateMode: .hold,
            grants: [GrantInfo(fileID: entry.file.id, source: .open, until: Date().addingTimeInterval(30), leaseID: nil, endOnLock: true)],
            problems: [LinkProblem(linkID: "0123456789abcdef", fileID: entry.file.id, path: "~/.aws/credentials", kind: .replaced)]
        )
        let text = StatusReportText.lines(report: report, items: [ListItem(entry: entry, readableUntil: nil)]).joined(separator: "\n")
        #expect(text.contains("gate mode   hold"))
        #expect(text.contains("~/.aws/credentials  open, until"))
        #expect(text.contains("replaced the link with a plain file"))
        #expect(text.contains(Limits.anonymousReaders))
        #expect(text.contains(Limits.grantEnd))
        #expect(!text.contains("kernel cache"))
    }

    @Test func absolutePathsDoNotResolveSymlinks() {
        let paths = VaultPaths(home: URL(filePath: "/Users/test"))
        #expect(ClientPaths.absolute("~/a/../b", paths: paths).path(percentEncoded: false) == "/Users/test/b")
        #expect(ClientPaths.absolute("x/y", paths: paths, currentDirectory: "/work").path(percentEncoded: false) == "/work/x/y")
        #expect(ClientPaths.absolute("/etc/./hosts", paths: paths).path(percentEncoded: false) == "/etc/hosts")
    }

    @Test func connectingWithoutADaemonIsExitThree() throws {
        let missing = ControlIdentity.testServicePrefix + "missing-\(UUID().uuidString.prefix(8))"
        #expect(throws: ClientError.daemonNotRunning) {
            try DaemonClient.connect(environment: [ControlEndpoint.testServiceVariable: missing])
        }
        #expect(throws: ClientError.self) {
            try DaemonClient.connect(environment: [ControlEndpoint.testServiceVariable: ControlIdentity.machService])
        }
    }
}
