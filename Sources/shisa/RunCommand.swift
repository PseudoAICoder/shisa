import ArgumentParser
import Darwin
import Dispatch
import Foundation
import ShisaClient
import ShisaCore
import Synchronization

enum SignalForwarding {
    static let alwaysForwarded: [Int32] = [SIGTERM, SIGUSR1, SIGUSR2]
    static let terminalSignals: [Int32] = [SIGINT, SIGQUIT, SIGHUP, SIGWINCH]

    /// When the child shares the terminal's foreground process group, the terminal already delivers
    /// interrupts, hangups and window changes to it; forwarding them again would deliver each twice.
    static func forwarded(terminalReachesChild: Bool) -> [Int32] {
        terminalReachesChild ? alwaysForwarded : alwaysForwarded + terminalSignals
    }

    static var ignoredWhileRunning: [Int32] {
        alwaysForwarded + terminalSignals
    }

    static func terminalReachesChild() -> Bool {
        isatty(STDIN_FILENO) == 1 && tcgetpgrp(STDIN_FILENO) == getpgrp()
    }
}

struct SpawnFailure: Error {
    let command: String
    let code: Int32

    var exitStatus: Int32 { code == EACCES ? 126 : 127 }
    var message: String { "cannot run \(command): \(String(cString: strerror(code)))" }
}

final class ChildProcess: Sendable {
    let pid: pid_t
    private let sources: Mutex<[any DispatchSourceSignal]>

    init(pid: pid_t, sources: [any DispatchSourceSignal]) {
        self.pid = pid
        self.sources = Mutex(sources)
    }

    func waitStatus() -> Int32 {
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 {
            if errno != EINTR { return ExitStatus.failure }
        }
        sources.withLock { sources in
            sources.forEach { $0.cancel() }
            sources = []
        }
        if status & 0x7f == 0 { return ExitStatus.childStatus(exited: true, value: (status >> 8) & 0xff) }
        return ExitStatus.childStatus(exited: false, value: status & 0x7f)
    }
}

enum ChildLauncher {
    static func launch(_ command: [String]) throws -> ChildProcess {
        let forwarded = SignalForwarding.forwarded(terminalReachesChild: SignalForwarding.terminalReachesChild())
        for number in SignalForwarding.ignoredWhileRunning { signal(number, SIG_IGN) }

        var attributes: posix_spawnattr_t? = nil
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for number in SignalForwarding.ignoredWhileRunning { sigaddset(&defaults, number) }
        var mask = sigset_t()
        sigemptyset(&mask)
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        posix_spawnattr_setsigmask(&attributes, &mask)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))

        var arguments: [UnsafeMutablePointer<CChar>?] = command.map { strdup($0) }
        arguments.append(nil)
        defer { arguments.forEach { free($0) } }
        var pid: pid_t = 0
        let result = posix_spawnp(&pid, command[0], nil, &attributes, arguments, environ)
        guard result == 0 else { throw SpawnFailure(command: command[0], code: result) }
        let queue = DispatchQueue(label: "shisa.signals")
        let childPID = pid
        let sources = forwarded.map { number -> any DispatchSourceSignal in
            let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
            source.setEventHandler { @Sendable in kill(childPID, number) }
            source.resume()
            return source
        }
        return ChildProcess(pid: childPID, sources: sources)
    }
}

struct RunCommand: DocumentedCommand {
    static let doc = CommandDoc(
        details: [
            "The command gets standard input, output, error and the environment of shisa, and the signals that shisa gets. The approval ends when the command exits, at the time cap, or with `shisa lock`.",
            "By default, the approval stays active when the screen locks, the Mac sleeps, or you switch users. Use `--end-on-lock` to end access at these events. The command continues to run.",
            "A file in a group that is marked to unlock together brings the other active files of that group into the same approval (see `shisa groups`). The Shisa dialog lists the requested files and the other files that unlock with them.",
            "A command can exit with any code, also with one that shisa uses. Add --json to tell them apart: when shisa fails before the command starts, or cannot start it, standard error has one shisa.error/1 line. With no such line, the exit code is the command's.",
        ],
        changes: "makes the files readable while the command runs.",
        person: PersonStep(action: "Approve with Touch ID, once for the whole command.", enforcedBy: "Touch ID"),
        examples: [
            Example(command: "shisa run -g aws -- terraform apply", result: "Make the group aws readable while terraform runs."),
            Example(command: "shisa run -f ~/.netrc --for 10m -- ./deploy.sh", result: "Make ~/.netrc readable for at most 10 minutes."),
            Example(command: "shisa run -d ~/.aws -- aws s3 ls", result: "Make every protected file directly in ~/.aws readable while aws runs."),
            Example(command: "shisa run --json -g aws -- aws s3 ls", result: "As above; a shisa error comes as JSON on standard error."),
        ],
        exits: Standard.daemonExits + [.denied, .notFound],
        exitNote: "After the command starts: the command's own code, 128 + N for signal N, 126 when it cannot run, 127 when it is not found.")

    static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: "Approve files once, run a command, and end the approval when it exits.",
        discussion: doc.discussion
    )

    @Option(name: .shortAndLong, help: "Make every file in this group readable.") var group: [String] = []
    @Option(name: .customShort("f"), parsing: .singleValue, help: ArgumentHelp("Make this protected file readable.", valueName: "path")) var file: [String] = []
    @Option(name: [.customShort("d"), .customLong("dir")], help: ArgumentHelp("Make every protected file directly in this folder readable. Can be repeated.", valueName: "dir"))
    var dir: [String] = []
    @Flag(help: "Make every protected file readable.") var all = false
    @Option(name: .customLong("for"), help: ArgumentHelp("Longest the approval may last, such as 30m. Default: the configured cap.", valueName: "duration")) var duration: String?
    @Flag(help: "End the approval when the screen locks, the Mac sleeps or you switch to another user.") var endOnLock = false
    @Flag(name: .shortAndLong, help: "Do not print the Phase 1 notice or the warning that the approval ended.") var quiet = false
    @Flag(help: "Report shisa's own errors as \(ErrorOutput.schema) JSON on standard error, so they differ from the command's exit codes.")
    var json = false
    @Argument(parsing: .postTerminator, help: "The command and its arguments, after --.") var command: [String] = []

    func validate() throws {
        guard !group.isEmpty || !file.isEmpty || !dir.isEmpty || all else { throw ValidationError("name files with -g GROUP, -f PATH, -d DIR or --all") }
        guard !command.isEmpty else { throw ValidationError("give the command after --, as in: shisa run -g aws -- terraform apply") }
        try validateDuration(duration)
    }

    func run() throws {
        let vault = VaultClient()
        let seconds = try duration.map(DurationParser.seconds)
        let selection = VaultClient.selection(file.map(vault.url), groups: group, folders: dir.map(vault.url), all: all)
        let client = try vault.connect()
        guard case .granted = try client.call(.lease(selection: selection, seconds: seconds, endOnLock: endOnLock, command: command)) else {
            throw ClientError.failure("unexpected reply to run")
        }
        if !quiet { Console.error(RunText.notice) }

        let child: ChildProcess
        do {
            child = try ChildLauncher.launch(command)
        } catch let failure as SpawnFailure {
            client.close()
            Console.error(json ? JSONOutput.error(kind: .failure, code: failure.exitStatus, message: failure.message) : "shisa: \(failure.message)")
            throw ExitCode(failure.exitStatus)
        }
        let quietly = quiet
        Thread.detachNewThread {
            watchLease(client, quiet: quietly)
        }
        let status = child.waitStatus()
        client.close()
        if status != 0 { throw ExitCode(status) }
    }
}

private func watchLease(_ client: any ControlClient, quiet: Bool) {
    guard !quiet else { return }
    do {
        if case .leaseEnded(let reason) = try client.receive() {
            Console.error("shisa: the approval ended (\(reason.rawValue)); the command keeps running but can no longer read the files.")
        }
    } catch {
        return
    }
}
