import ArgumentParser
import Foundation
import ShisaClient
import ShisaCore

struct DoctorCommand: DocumentedCommand {
    static let doc = CommandDoc(
        details: ["Each line is `ok`, `WARN` or `FAIL`, the check's name and what it found. A `fix:` line under a warning or a failure says what to do.",
            "The checks come in two groups. `platform` looks at the install on this Mac: the app, its signatures, its background items, the updates and the file system module. `vault` looks at the vault, its links and the daemon.",
            "With --check-recovery, enter the key at the hidden terminal prompt or supply it through standard input. The check compares both public keys in the vault's recovery row. It also works on an empty vault. Enter the key yourself and keep it out of agent messages. Use `shisa recover --key - --verify` to test decryption of every file."],
        changes: "nothing. It only reads.",
        daemon: .optional("used by the regular checks when it runs. The recovery check reads the vault directly."),
        json: DoctorOutput.schema,
        examples: [
            Example(command: "shisa doctor", result: "Run every check and print a fix for each failure."),
            Example(command: "shisa doctor --json", result: "Print the checks as JSON; `ok` is false when a check failed."),
            Example(command: "shisa doctor --wait 120", result: "Wait up to 120 s until the daemon answers and the vault is mounted, then run every check. `shisa upgrade` runs this with the new install's shisa."),
            Example(command: "shisa doctor --check-recovery", result: "Check only whether your saved recovery key matches the vault."),
        ],
        exits: [.failure, .usage],
        exitNote: "1 also means that at least one check failed.")

    static let configuration = CommandConfiguration(
        commandName: "doctor",
        abstract: "Check the install, the code signatures, the background item, the automatic updates, the file system module, the vault, links, file modes, the mount and the daemon, and say how to fix each failure.",
        discussion: doc.discussion
    )

    @Flag(help: "Print JSON (\(DoctorOutput.schema)) instead of text.") var json = false
    @Flag(help: "Check only the recovery key against the vault. Read it at a hidden prompt or from standard input.")
    var checkRecovery = false
    @Option(help: ArgumentHelp("Wait up to this many seconds until the daemon answers and the vault is mounted, then run the checks.", valueName: "seconds"))
    var wait: Int?

    func validate() throws {
        if let wait, !(1...600).contains(wait) { throw ValidationError("--wait takes 1 to 600 seconds") }
        if checkRecovery, wait != nil { throw ValidationError("--check-recovery cannot be used with --wait") }
    }

    func run() throws {
        let report: DoctorReport
        if checkRecovery {
            let check = try Self.recoveryCheck(key: Recovery.readKey(), database: ClientPaths.current().databaseFile)
            report = DoctorReport(checks: [check])
        } else {
            report = regularReport()
        }
        if json {
            Console.out(JSONOutput.text(DoctorOutput(report: report)))
        } else {
            report.lines.forEach(Console.out)
        }
        if report.failures > 0 { throw ExitCode(ExitStatus.failure) }
    }

    private func regularReport() -> DoctorReport {
        let client = VaultClient()
        if let wait {
            let quiet = json
            client.waitForVault(seconds: wait) { line in if !quiet { Console.out(line) } }
        }
        return client.doctor()
    }

    static func recoveryCheck(key: RecoveryKey, database: URL) -> DoctorCheck {
        let stored: RecoveryPublicKeys
        do {
            stored = try VaultRecoveryReader.recoveryPublicKeys(at: database)
        } catch VaultDatabaseError.uncheckpointedOrChanging {
            return DoctorCheck(.recoveryKey, status: .fail, detail: "the vault is changing or has pending changes",
                               fix: "Open Shisa and wait for the vault to finish opening and saving changes. Then try again.")
        } catch {
            return DoctorCheck(.recoveryKey, status: .fail, detail: "cannot read the vault: \(describeVaultError(error))",
                               fix: "Make sure the vault exists and you can read it. Check `\(CLIInvocation.command) doctor` for details.")
        }
        guard key.publicKeys == stored else {
            return DoctorCheck(.recoveryKey, status: .fail, detail: "the recovery key does not match this vault",
                               fix: "Check the key you saved for this vault and try again.")
        }
        return DoctorCheck(.recoveryKey, status: .pass, detail: "the recovery key matches both public keys in this vault")
    }
}
