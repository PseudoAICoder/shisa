import ArgumentParser
import Darwin
import Foundation
import ShisaClient
import ShisaCore

struct UninstallCommand: DocumentedCommand {
    static let doc = CommandDoc(
        commandClass: .platform,
        details: ["To run it again after it stopped the daemon is safe: it goes on without the daemon only when an earlier run restored all files and the vault did not change after that.",
                  "The vault folder and its keychain items stay, so `shisa recover` can still read the vault. The last step needs an admin: run the printed command."],
        changes: "unprotects every protected file, stops watching every watched folder, unregisters the daemon, unmounts the vault volume and removes the agent skill.",
        person: PersonStep(action: "Approve with Touch ID, then run the printed sudo command.", enforcedBy: "Touch ID and sudo"),
        examples: [
            Example(command: "shisa uninstall", result: "Put every plain file back and stop Shisa; print the command that removes the app."),
        ],
        exits: Standard.daemonExits + [.denied])

    static let configuration = CommandConfiguration(
        commandName: "uninstall",
        abstract: "Unprotect every protected file (one prompt), stop the daemon and unregister it, then print the admin command that removes the app.",
        discussion: doc.discussion
    )

    func run() throws {
        let client = VaultClient()
        try client.uninstall(progress: Console.out)
        ([""] + UninstallText.rootStepLines() + ["", UninstallText.vaultStaysLine(paths: client.paths)]).forEach(Console.out)
    }
}
