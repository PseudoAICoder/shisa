import ArgumentParser
import Foundation
import ShisaClient
import ShisaCore

extension ErrorKind {
    var exitCode: Int32 {
        switch self {
        case .failure: 1
        case .usage: 2
        case .daemonUnavailable: 3
        case .denied: 4
        case .notFound: 5
        case .conflict: 6
        case .needsTerminal: 7
        }
    }

    var meaning: String {
        switch self {
        case .failure: "The command failed for a reason the other codes do not name. The message on standard error says why."
        case .usage: "The arguments or options are wrong. Nothing was changed. `shisa help COMMAND` shows the correct form."
        case .daemonUnavailable: "The daemon does not run or is not genuine. Nothing was sent to it. Run `shisa doctor`."
        case .denied: "The person refused the Touch ID prompt, cancelled it, or let it time out. Nothing was approved."
        case .notFound: "The path, link id, file id or group is not in the vault, or the input file does not exist."
        case .conflict: "The vault is in the wrong state for the request: the path is already protected, a vault already exists, or the file is not deleted."
        case .needsTerminal: "The command asks a person to type a confirmation, and standard input is not a terminal. Ask the person to run it."
        }
    }
}

extension ClientError {
    var exitCode: Int32 { kind.exitCode }
}

enum ExitStatus {
    static let success: Int32 = 0
    static let failure = ErrorKind.failure.exitCode
    static let usage = ErrorKind.usage.exitCode
    static let daemonNotRunning = ErrorKind.daemonUnavailable.exitCode
    static let denied = ErrorKind.denied.exitCode

    static func code(for error: any Error) -> Int32 {
        if let error = error as? ClientError { return error.exitCode }
        if let exit = error as? ExitCode { return exit.rawValue }
        let parsed = Shisa.exitCode(for: error)
        if parsed == .success { return success }
        if parsed == .validationFailure { return usage }
        return failure
    }

    static func kind(for error: any Error) -> ErrorKind {
        if let error = error as? ClientError { return error.kind }
        return code(for: error) == usage ? .usage : .failure
    }

    static func childStatus(exited: Bool, value: Int32) -> Int32 {
        exited ? value : 128 + value
    }
}

enum ShisaMain {
    static func run(arguments: [String]) -> Int32 {
        do {
            var command = try Shisa.parseAsRoot(arguments)
            try command.run()
            return ExitStatus.success
        } catch {
            let code = ExitStatus.code(for: error)
            if error is ExitCode { return code }
            if code != ExitStatus.success, wantsJSON(arguments) {
                Console.error(JSONOutput.error(kind: ExitStatus.kind(for: error), code: code, message: message(for: error), check: (error as? ClientError)?.check))
                return code
            }
            if let error = error as? ClientError {
                Console.error("shisa: \(error.message)")
            } else {
                let text = Shisa.fullMessage(for: error)
                if code == ExitStatus.success {
                    Console.out(HelpText.forStandardOutput(text))
                } else {
                    Console.error(text)
                }
            }
            return code
        }
    }

    static func wantsJSON(_ arguments: [String]) -> Bool {
        arguments.prefix { $0 != "--" }.contains("--json")
    }

    static func message(for error: any Error) -> String {
        (error as? ClientError)?.message ?? Shisa.message(for: error)
    }
}

enum Console {
    static func out(_ text: String) {
        FileHandle.standardOutput.write(Data((text + "\n").utf8))
    }

    static func error(_ text: String) {
        FileHandle.standardError.write(Data((text + "\n").utf8))
    }
}
