import ArgumentParser
import Darwin
import Foundation
import ShisaClient
import ShisaCore

struct InitCommand: DocumentedCommand {
    static let doc = CommandDoc(
        details: [
            "Run it once, after the install. The recovery key is the only way to read the vault without this Mac's Secure Enclave key; it is not stored anywhere else.",
            "After it creates the vault, init prints the Shisa mascot.",
            "In a terminal, init waits until you type `saved`.",
        ],
        changes: "creates the vault, the device key and the keychain items. With --replace-keys, deletes those of an earlier vault first. When a vault exists, --replace-keys works only if it has no file, no deleted file, no old version and no watched folder, and the daemon asks for Touch ID.",
        person: PersonStep(action: "Store the recovery key that init prints once. An agent must not run init or read its output."),
        examples: [
            Example(command: "shisa init", result: "Create the vault and print the recovery key once."),
            Example(command: "shisa init --replace-keys", result: "After a lost vault, make new keys. It asks you to type `replace`."),
        ],
        exits: Standard.daemonExits + [.denied, .conflict, .needsTerminal])

    static let configuration = CommandConfiguration(
        commandName: "init",
        abstract: "Have the daemon create the vault, and print the recovery key once.",
        discussion: doc.discussion
    )

    @Flag(help: "Delete the device key and keychain items of an earlier vault and make new ones. Asks for confirmation.")
    var replaceKeys = false

    func run() throws {
        if replaceKeys {
            guard isatty(STDIN_FILENO) == 1 else { throw ClientError.needsTerminal("--replace-keys asks for confirmation; run it in a terminal") }
            Console.out(InitText.replaceKeysWarning)
            let confirmed = Self.confirmReplace(prompt: { FileHandle.standardOutput.write(Data($0.utf8)) }, readLine: { Swift.readLine() })
            guard confirmed else { throw ClientError.failure("nothing was changed") }
        }
        try initialize(using: VaultClient())
    }

    func initialize(using client: VaultClient) throws {
        let result = try client.initialize(replaceKeys: replaceKeys)
        MascotCommand.printMascot()
        Console.out("Created vault. RECOVERY KEY (store it in your password manager, shown once):")
        Console.out("  \(result.value.recoveryKey)")
        if isatty(STDIN_FILENO) == 1 && isatty(STDOUT_FILENO) == 1 {
            Self.waitUntilSaved(prompt: { FileHandle.standardOutput.write(Data($0.utf8)) }, readLine: { Swift.readLine() })
        }
        result.lines.forEach(Console.out)
    }
}

extension InitCommand {
    static let savedWord = "saved"
    static let replaceWord = "replace"

    static func confirmReplace(prompt: (String) -> Void, readLine: () -> String?) -> Bool {
        prompt("Type \(replaceWord) to make new keys, or anything else to stop: ")
        guard let line = readLine() else { return false }
        return line.trimmingCharacters(in: .whitespaces).lowercased() == replaceWord
    }

    @discardableResult
    static func waitUntilSaved(prompt: (String) -> Void, readLine: () -> String?) -> Bool {
        while true {
            prompt("Type \(savedWord) once the recovery key is in your password manager: ")
            guard let line = readLine() else { return false }
            if line.trimmingCharacters(in: .whitespaces).lowercased() == savedWord { return true }
        }
    }
}
