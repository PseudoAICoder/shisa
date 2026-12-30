import ArgumentParser
import Darwin
import Foundation
import ShisaClient
import ShisaCore

struct ListCommand: VaultCommand {
    static let doc = CommandDoc(
        details: [
            "STATE is `locked`, `readable until HH:MM:SS` while an approval is live, or `deleted`. Use the ID column with undelete and purge.",
            "GROUPS separates the names of the groups with commas. A group name that contains a comma or an asterisk appears in quotes. An asterisk after a name means that opening one file also unlocks the other files of the group (see `shisa groups`).",
            "Below the files, list shows the watched folders with their groups and the day they were added. A folder that is missing on disk is marked MISSING.",
        ],
        changes: "nothing. It only reads.",
        json: ListOutput.schema,
        examples: [
            Example(command: "shisa list", result: "Show a table: ID, LINKS, GROUPS, SIZE, STATE."),
            Example(command: "shisa list --json", result: "Print every file with its id, links, groups, state and approval end, every watched folder and every group."),
        ],
        exits: Standard.daemonExits)

    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List stored files with their links and state, also files with no link and deleted files, and the watched folders.",
        discussion: doc.discussion
    )

    @Flag(help: "Print JSON (\(ListOutput.schema)) instead of the table.") var json = false

    func run(using client: VaultClient) throws {
        let result = try client.list()
        if json {
            let catalog = result.value.catalog
            Console.out(JSONOutput.text(ListOutput(
                items: catalog.items, folders: catalog.folders, groups: catalog.groups, missing: result.value.missingFolders)))
            return
        }
        result.lines.forEach(Console.out)
    }
}

struct StatusCommand: VaultCommand {
    static let doc = CommandDoc(
        details: ["When the daemon does not run, status still prints what it knows, and exits with 3. A watched folder that is missing on disk shows under `folders`; Shisa watches it again when it is back.",
            "A file in a watched folder that Shisa left plain (larger than \(VaultStore.maxFileSizeText), unreadable, or failed) shows under `skipped` with the reason and what to do. It goes away when the file is protected, removed, or its folder is no longer watched."],
        changes: "nothing. It only reads.",
        json: StatusOutput.schema,
        examples: [
            Example(command: "shisa status", result: "Show the daemon, the mount, the gate mode, file counts, live approvals, broken links, missing watched folders, skipped files and the groups that unlock together."),
            Example(command: "shisa status --json", result: "Print the same as one JSON object; `daemon` is `not_running` when it does not answer."),
        ],
        exits: Standard.daemonExits)

    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Show the daemon, the mount, live approvals, link problems, watched-folder problems, the groups that unlock together and the Phase 1 limits.",
        discussion: doc.discussion
    )

    @Flag(help: "Print JSON (\(StatusOutput.schema)) instead of text.") var json = false

    func run(using client: VaultClient) throws {
        let result: ActionResult<StatusSnapshot>
        do {
            result = try client.status(includingClosed: json)
        } catch ClientError.daemonNotRunning {
            if json {
                Console.out(JSONOutput.text(StatusOutput.notRunning))
            } else {
                StatusReportText.notRunningLines.forEach(Console.out)
            }
            throw ClientError.daemonNotRunning
        }
        if json {
            let report = result.value.report
            Console.out(JSONOutput.text(StatusOutput(report: report, items: result.value.items)))
            if let refusal = ControlResponse.status(report).refusal {
                throw ClientError(code: refusal.code, message: refusal.message, check: report.vault.check?.reference)
            }
            return
        }
        result.lines.forEach(Console.out)
    }
}

extension ShisaClient.AuditResult: ArgumentParser.ExpressibleByArgument {}

struct LogCommand: VaultCommand {
    static let doc = CommandDoc(
        details: ["The daemon writes one audit event for each prompt, approval, denial, approval end and vault change. Contents of files never go into the log.",
            "--file and --result choose the events to show. With both, an event must match both. -n then counts only the events that match, and --follow shows only new events that match.",
            "--file takes the path of a protected file, or a folder for every file below it. Events that are not about one file, such as `lock`, do not match.",
            "--result approved shows each approval. --result refused shows each open or request that was not approved: the person refused the prompt or did not answer it, or Shisa refused without a prompt. --result failed shows each step that did not work, such as a mount or a check of the vault. Other events have no result."],
        changes: "nothing. It only reads the audit log, ~/Library/Logs/shisa/audit.jsonl.",
        daemon: .notUsed,
        json: "JSON Lines, one audit event for each line",
        examples: [
            Example(command: "shisa log", result: "Show the latest 20 events."),
            Example(command: "shisa log -n 100 --json", result: "Print the latest 100 events as JSON Lines."),
            Example(command: "shisa log --file ~/.aws --result refused", result: "Show the latest 20 refused events of the files in ~/.aws."),
            Example(command: "shisa log -f", result: "Show new events as they come, until you stop it with Control-C."),
        ],
        exits: [.failure, .usage])

    static let configuration = CommandConfiguration(commandName: "log", abstract: "Show the audit log.", discussion: doc.discussion)

    @Option(name: .customShort("n"), help: ArgumentHelp("How many of the latest lines to show, from the rotated files too.", valueName: "count")) var count = 20
    @Flag(name: .shortAndLong, help: "Keep showing new lines as they arrive.") var follow = false
    @Option(help: ArgumentHelp("Show only the events of this file, or of every file below this folder.", valueName: "path")) var file: String?
    @Option(help: ArgumentHelp("Show only the events with this result: approved, refused or failed.", valueName: "result")) var result: AuditResult?
    @Flag(help: "Print each event as one line of JSON, as the daemon wrote it.") var json = false

    func validate() throws {
        guard count >= 0 else { throw ValidationError("-n must not be negative") }
    }

    func render(_ entry: AuditEntry) -> String {
        json ? AuditLineOutput.line(entry.raw) : entry.line
    }

    func run(using client: VaultClient) throws {
        let filter = client.auditFilter(file: file.map(client.url), result: result)
        for entry in client.log(count: count, filter: filter) { Console.out(render(entry)) }
        guard follow else { return }
        var follower = client.followLog(filter: filter)
        while true {
            usleep(300_000)
            for entry in follower.next() { Console.out(render(entry)) }
        }
    }
}
