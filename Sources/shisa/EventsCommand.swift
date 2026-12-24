import ArgumentParser
import Foundation
import ShisaClient
import ShisaCore

struct EventsCommand: DocumentedCommand {
    static let doc = CommandDoc(
        details: [
            "An event is something that the daemon tells the user, such as a failed check or a file that Shisa protected in a watched folder, or a change of state, such as a new approval. The text is the same as in a notification.",
            "The daemon keeps the latest \(EventHub.bufferSize) events in memory. `shisa log` is the record on disk.",
        ],
        changes: "nothing. It prints events until you stop it with Control-C or the daemon stops.",
        json: "JSON Lines, one event for each line",
        examples: [
            Example(command: "shisa events", result: "Show new events as they come."),
            Example(command: "shisa events --after 0", result: "Show the events that the daemon still has first, then new ones."),
            Example(command: "shisa events --json", result: "Print new events as JSON Lines."),
        ],
        exits: Standard.daemonExits)

    static let configuration = CommandConfiguration(commandName: "events", abstract: "Show what the daemon reports, as it happens.",
                                                    discussion: doc.discussion)

    @Option(help: ArgumentHelp("First show the events with a larger id that the daemon still has.", valueName: "id")) var after: Int?
    @Flag(help: "Print each event as one line of JSON.") var json = false

    func validate() throws {
        guard (0...Event.maximumID).contains(after ?? 0) else {
            throw ValidationError("--after must be between 0 and \(Event.maximumID)")
        }
    }

    func run() throws {
        let events = try VaultClient().events(after: after)
        defer { events.close() }
        while let event = try events.next() {
            Console.out(json ? EventText.json(event) : EventText.line(event))
        }
        throw ClientError.failure("the daemon closed the connection")
    }
}

enum EventText {
    static func line(_ event: Event) -> String {
        "\(event.time.formatted(.iso8601)) \(Format.pad(event.kind.rawValue, 26)) \(printable(event.title)): \(printable(event.detail))"
    }

    private static func printable(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? "?" : $0 }))
    }

    static func json(_ event: Event) -> String {
        JSONOutput.text(event, pretty: false)
    }

    static let shape = JSONShape(
        schema: "shisa event line", command: "shisa events --json",
        summary: "JSON Lines: one event for each line.",
        fields: [
            JSONField(name: "id", type: "integer", meaning: "The event's id. It only goes up, so `--after` with the last id misses no event that the daemon still has."),
            JSONField(name: "time", type: "string", meaning: "When the event happened (ISO 8601, UTC)."),
            JSONField(name: "kind", type: "string", meaning: Event.Kind.allCases.map { "`\($0.rawValue)`" }.joined(separator: ", ") + "."),
            JSONField(name: "level", type: "string", meaning: "`attention` (for the user to see) or `state` (a change of state)."),
            JSONField(name: "present", type: "string", meaning: "`now`, or `at_unlock`: show it when the user is back at the device."),
            JSONField(name: "title", type: "string", meaning: "What the event is about, such as a path."),
            JSONField(name: "detail", type: "string", meaning: "What happened, for a person."),
            JSONField(name: "data", type: "object", meaning: "Details for an action. Each kind has only its own fields."),
            JSONField(name: "data.files", type: "array of strings", meaning: "The paths, with `~` for the home folder. Empty when the event is not about files."),
            JSONField(name: "data.folder", type: "string", meaning: "The watched folder. Only in `folder_*` events."),
            JSONField(name: "data.until", type: "string", meaning: "When the approval ends, at the latest. Only in `grant_started`."),
            JSONField(name: "data.reason", type: "string", meaning: "In `grant_started`: `open`, `approve` or `run`. In `grant_ended`, `folder_skipped`, `vault_opened` and `vault_closed`: why."),
            JSONField(name: "data.check", type: "object", meaning: "The failed check reference with `group` and `id`."),
            JSONField(name: "data.from_epoch", type: "integer", meaning: "The old security epoch. Only in `epoch_change`."),
            JSONField(name: "data.to_epoch", type: "integer", meaning: "The new security epoch. Only in `epoch_change`."),
        ])
}
