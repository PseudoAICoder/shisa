import ArgumentParser
import Darwin
import Foundation
import ShisaClient
import ShisaCore

struct ProtectCommand: VaultCommand {
    static let doc = CommandDoc(
        details: [
            "The file must be a regular file of at most \(VaultStore.maxFileSizeText). After protect, programs read it at the same path; each open asks for Touch ID until an approval is live.",
            "Protect long-lived credentials, such as SSH private keys, static access keys and service-account JSON. Do not protect files that tools rewrite by themselves, such as a config file that gets refreshed short-lived tokens: the vault is read-only, so a write in place fails, and each atomic rewrite asks for Touch ID. To change a protected credential, run `shisa update PATH --from FILE`.",
            "When a tool replaced a link with a plain file (`shisa status` shows `replaced`), protect on that path re-imports it as an update and keeps the old content. A re-import asks for Touch ID. A refused re-import leaves the vault and the plain file as they are.",
            "When the path belonged to a file you deleted, protect asks for Touch ID, undeletes that file and makes the plain file its new content. The content from before the delete is kept as an old version. A watched folder does the same with a new file at such a path.",
            "Protect always asks for Touch ID first, for a file and for a folder, with or without groups. The prompt names the file, the folder and the groups. A refused prompt leaves the plain files as they are and creates no watch.",
            "When PATH is a folder, protect handles every file directly in it (not in subfolders) and watches the folder. A file larger than \(VaultStore.maxFileSizeText) stays plain; protect lists such files with the reason. When a tool rewrites a protected file, Shisa asks for Touch ID before it protects the new content. `shisa unprotect FOLDER` stops the watch.",
            "A watched folder asks for Touch ID before it protects a new file, and the file stays plain until you approve. Many new files at once (a git checkout, an unzip) give one prompt. A refused prompt leaves the files plain: `shisa status` lists them, and Shisa asks again for a file only when it changes. After a refused prompt, the folder waits 1 minute before its next prompt, then 2, 4 and 8 minutes, at most 15, while the refusals continue.",
            "--group can be repeated: the file goes in each group. For a folder, the groups go to the files that are already protected directly in it, to the files that it protects now, and to each new file that you approve later. Protect does not change the groups of a file that is already protected; use `shisa groups add`.",
        ],
        changes: "encrypts the file into the vault, overwrites and removes the plain file, and puts a link at its path. For a folder, it does this for each file in the folder and keeps watching the folder.",
        person: PersonStep(action: "Approve with Touch ID: every protect asks, for a file or a folder, and a watched folder asks for its new files.", enforcedBy: "Touch ID"),
        examples: [
            Example(command: "shisa protect ~/.aws/credentials --group aws", result: "Protect the AWS credentials in the group aws."),
            Example(command: "shisa protect ~/.netrc", result: "Protect ~/.netrc with no group."),
            Example(command: "shisa protect ~/.config/gcloud/key.json -g gcp -g deploy", result: "Protect the key in the groups gcp and deploy."),
            Example(command: "shisa protect ~/.aws --group aws", result: "Protect every file in ~/.aws, in the group aws, and watch the folder for new files."),
        ],
        exits: Standard.daemonExits + [.denied, .notFound, .conflict])

    static let configuration = CommandConfiguration(
        commandName: "protect",
        abstract: "Protect a file, or every file in a folder: encrypt it, overwrite the original and leave a link to the vault.",
        discussion: doc.discussion
    )

    @Argument(help: "The file to protect, or a folder to protect and watch.") var path: String
    @Option(name: .shortAndLong, help: "A group to put the file in, for approving or running several files together. Can be repeated.")
    var group: [String] = []

    func validate() throws {
        try GroupText.validate(group)
    }

    func run(using client: VaultClient) throws {
        try client.protect(client.url(path), groups: group).lines.forEach(Console.out)
    }
}

struct UpdateCommand: VaultCommand {
    static let doc = CommandDoc(
        details: ["Give the new content with exactly one of --from FILE or - (standard input). The new content is at most \(VaultStore.maxFileSizeText). The link stays as it is."],
        changes: "replaces the encrypted content and ends any live approval of the file. Shisa keeps the old content as an old version until `shisa purge --versions`.",
        person: PersonStep(action: "Approve with Touch ID.", enforcedBy: "Touch ID"),
        examples: [
            Example(command: "shisa update ~/.aws/credentials --from ~/Downloads/new-credentials", result: "Store the content of the downloaded file. Delete the download yourself."),
            Example(command: "op read op://dev/aws/credentials | shisa update ~/.aws/credentials -", result: "Store the content that another command prints."),
        ],
        exits: Standard.daemonExits + [.denied, .notFound])

    static let configuration = CommandConfiguration(
        commandName: "update",
        abstract: "Replace the protected content of an entry. Ends any live approval of it.",
        discussion: doc.discussion
    )

    @Argument(help: "The protected path.") var path: String
    @Option(name: .customLong("from"), help: ArgumentHelp("Read the new content from this file.", valueName: "file")) var from: String?
    @Argument(help: "Use - to read the new content from standard input.") var standardInput: String?

    func validate() throws {
        if let standardInput, standardInput != "-" {
            throw ValidationError("unexpected argument \(standardInput); use --from FILE or -")
        }
        guard (from != nil) != (standardInput != nil) else {
            throw ValidationError("give the new content with exactly one of --from FILE or -")
        }
    }

    func run(using client: VaultClient) throws {
        let target = client.url(path)
        let result = if let from, from != "-" {
            try client.update(target, from: client.url(from))
        } else {
            try client.update(target, content: StandardInput.read(
                limit: VaultStore.maxFileSize, limitError: describeVaultError(VaultStoreError.tooLarge("the new content"))))
        }
        result.lines.forEach(Console.out)
    }
}

struct UnprotectCommand: VaultCommand {
    static let doc = CommandDoc(
        details: [
            "Use it to stop protecting a file. To make a file readable for a while, use `shisa approve` or `shisa run`.",
            "PATH may be a watched folder, and -d DIR names one too. Unprotect then stops the watch and unprotects every protected file directly in the folder, after one Touch ID prompt. A folder with no protected files needs no prompt. Shisa refuses to unprotect one file in a watched folder, because it would protect the file again at once: unprotect the folder, or move the file out first.",
            "-d DIR also works for a folder that is not watched: it unprotects every protected file directly in it. If unprotecting a watched folder fails partway, the watch is already stopped; the error names the files that are still protected, and `shisa unprotect -d DIR` unprotects them.",
        ],
        changes: "writes the plain content at the link's path (mode 0600) and marks the file deleted. The encrypted copy stays until `shisa purge`. For a folder, it also stops watching the folder.",
        person: PersonStep(action: "Approve with Touch ID.", enforcedBy: "Touch ID"),
        examples: [
            Example(command: "shisa unprotect ~/.netrc", result: "Put the plain ~/.netrc back after one Touch ID prompt."),
            Example(command: "shisa unprotect ~/.aws", result: "Stop watching ~/.aws and put back every plain file in it, after one Touch ID prompt."),
            Example(command: "shisa unprotect -d ~/.aws -d ~/.config/gh", result: "The same for two watched folders."),
        ],
        exits: Standard.daemonExits + [.denied, .notFound])

    static let configuration = CommandConfiguration(
        commandName: "unprotect",
        abstract: "Turn a protected file, or every file of a watched folder, back into plain files and mark them deleted in the vault.",
        discussion: doc.discussion
    )

    @Argument(help: "The protected path, or a watched folder.") var path: String?
    @Option(name: [.customShort("d"), .customLong("dir")], help: ArgumentHelp("Unprotect every protected file directly in this folder, and stop watching it if it is watched. Can be repeated.", valueName: "dir"))
    var dir: [String] = []

    func validate() throws {
        guard path != nil || !dir.isEmpty else { throw ValidationError("name a PATH or a watched folder with -d DIR") }
    }

    func run(using client: VaultClient) throws {
        let paths = [path].compactMap { $0 }.map(client.url)
        try client.unprotect(paths, folders: dir.map(client.url)).lines.forEach(Console.out)
    }
}

struct ReloadCommand: VaultCommand {
    static let doc = CommandDoc(
        details: ["The daemon reads the configuration and file list before it replies."],
        changes: "refreshes the daemon settings and file list.",
        examples: [Example(command: "shisa reload", result: "Read the configuration again.")],
        exits: Standard.daemonExits)

    static let configuration = CommandConfiguration(commandName: "reload", abstract: "Reload the daemon settings and file list.", discussion: doc.discussion)

    func run(using client: VaultClient) throws {
        try client.reload().lines.forEach(Console.out)
    }
}

struct LockCommand: VaultCommand {
    static let doc = CommandDoc(
        details: ["Commands that `shisa run` started keep running, but they can no longer read the files."],
        changes: "ends every live approval. Files stay in the vault.",
        examples: [
            Example(command: "shisa lock", result: "Make every protected file need Touch ID again."),
        ],
        exits: Standard.daemonExits)

    static let configuration = CommandConfiguration(commandName: "lock", abstract: "End every approval and lease now.", discussion: doc.discussion)

    func run(using client: VaultClient) throws {
        try client.lock().lines.forEach(Console.out)
    }
}

struct ApproveCommand: VaultCommand {
    static let doc = CommandDoc(
        details: [
            "While the approval is active, any program under your account can read the files. By default, the approval ends when the screen locks, the Mac sleeps, or you switch users. Use `--keep-on-lock` to keep the approval through these events. Use `shisa lock` to end access early.",
            "A file in a group that is marked to unlock together brings the other active files of that group into the same approval (see `shisa groups`). The Shisa dialog lists the requested files and the other files that unlock with them.",
        ],
        changes: "makes the files readable for up to the approved time.",
        person: PersonStep(action: "Approve with Touch ID.", enforcedBy: "Touch ID"),
        examples: [
            Example(command: "shisa approve -g aws --for 30m", result: "Make every file in the group aws readable for up to 30 minutes."),
            Example(command: "shisa approve ~/.netrc", result: "Make ~/.netrc readable for the normal window."),
            Example(command: "shisa approve -d ~/.aws", result: "Make every protected file directly in ~/.aws readable for the normal window."),
        ],
        exits: Standard.daemonExits + [.denied, .notFound])

    static let configuration = CommandConfiguration(
        commandName: "approve",
        abstract: "Approve access to protected files for a limited time.",
        discussion: doc.discussion
    )

    @Argument(help: "Protected paths to approve.") var paths: [String] = []
    @Option(name: .shortAndLong, help: "Approve every file in this group.") var group: [String] = []
    @Option(name: [.customShort("d"), .customLong("dir")], help: ArgumentHelp("Approve every protected file directly in this folder. Can be repeated.", valueName: "dir"))
    var dir: [String] = []
    @Option(name: .customLong("for"), help: ArgumentHelp("How long, such as 10m or 2h. Default: the normal window.", valueName: "duration")) var duration: String?
    @Flag(help: "Keep the approval when the screen locks, the Mac sleeps, or you switch users.") var keepOnLock = false

    func validate() throws {
        guard !paths.isEmpty || !group.isEmpty || !dir.isEmpty else { throw ValidationError("name a PATH, a group with -g or a folder with -d") }
        try validateDuration(duration)
    }

    func run(using client: VaultClient) throws {
        let seconds = try duration.map(DurationParser.seconds)
        let selection = VaultClient.selection(paths.map(client.url), groups: group, folders: dir.map(client.url))
        try client.approve(selection, seconds: seconds, endOnLock: !keepOnLock).lines.forEach(Console.out)
    }
}
