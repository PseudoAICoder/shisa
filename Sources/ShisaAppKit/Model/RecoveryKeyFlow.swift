import Foundation
import Observation
import ShisaClient

/// The pasteboard, for the recovery key. A copy is marked as concealed and stays on this Mac.
@MainActor
public protocol KeyPasteboard: AnyObject {
    /// Puts `text` on the pasteboard and returns its change count.
    func copyConcealed(_ text: String) -> Int
    var changeCount: Int { get }
    func clear()
}

/// The recovery key while the app shows it, in groups of four characters.
public struct RecoveryKeyText: Sendable {
    public static let groupSize = 4

    public let text: String

    public init(_ text: String) {
        self.text = text
    }

    /// The key as it is shown: the prefix, then the groups. `shisa recover` accepts spaces between the groups.
    public var groups: [String] {
        let dash = text.lastIndex(of: "-").map { text.index(after: $0) } ?? text.startIndex
        let prefix = text[..<dash]
        let body = Array(text[dash...])
        let groups = stride(from: 0, to: body.count, by: Self.groupSize).map { String(body[$0..<min($0 + Self.groupSize, body.count)]) }
        return (prefix.isEmpty ? [] : [String(prefix)]) + groups
    }

    public func endsWith(group typed: String) -> Bool {
        guard let last = groups.last else { return false }
        return typed.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == last.uppercased()
    }
}

/// Makes the vault and shows its recovery key one time (Mac app spec 5.7).
///
/// The key is only in `key`, from the daemon's answer until the user typed its last group. It is in no log, file,
/// preference or notification. The mark in the preferences says only whether the user confirmed it.
@MainActor
@Observable
public final class RecoveryKeyFlow {
    public static let pasteboardTime: Duration = .seconds(60)

    public private(set) var isCreating = false
    public private(set) var key: RecoveryKeyText?
    public private(set) var failure: String?
    public private(set) var confirmationFailed = false
    /// The key is on the pasteboard because of the app, and the app removes it soon.
    public private(set) var isOnPasteboard = false

    @ObservationIgnored private let client: VaultClient
    @ObservationIgnored private let preferences: AppPreferences
    @ObservationIgnored private let pasteboard: any KeyPasteboard
    @ObservationIgnored private let wait: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private var copied: Int?
    @ObservationIgnored private var clearing: Task<Void, Never>?
    @ObservationIgnored public var changed: () -> Void = {}

    public init(client: VaultClient, preferences: AppPreferences, pasteboard: any KeyPasteboard,
                wait: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.client = client
        self.preferences = preferences
        self.pasteboard = pasteboard
        self.wait = wait
    }

    /// True from the request for a vault until the user confirmed the key. The app must not give its place to another copy
    /// and must not restart for an update in this time.
    public var holdsKey: Bool { isCreating || key != nil }

    public func create(again: Bool) async {
        guard !holdsKey else { return }
        isCreating = true
        failure = nil
        let before = preferences.recoveryKeyMark
        preferences.recoveryKeyMark = .shown
        changed()
        do {
            let client = client
            key = RecoveryKeyText(try await OffMain.run { try client.initialize(replaceKeys: again).value.recoveryKey })
        } catch {
            failure = ActionRunner.message(error)
            preferences.recoveryKeyMark = before
        }
        isCreating = false
        changed()
    }

    public func copy() {
        guard let key else { return }
        copied = pasteboard.copyConcealed(key.text)
        isOnPasteboard = true
        clearing?.cancel()
        clearing = Task { [weak self, wait] in
            guard (try? await wait(Self.pasteboardTime)) != nil else { return }
            self?.clearPasteboard()
        }
    }

    /// Removes the key from the pasteboard, if it is still there. Call it also before the app ends.
    public func clearPasteboard() {
        clearing?.cancel()
        clearing = nil
        if let copied, pasteboard.changeCount == copied { pasteboard.clear() }
        copied = nil
        isOnPasteboard = false
    }

    /// The user typed the last group of the key. When it is right, the app forgets the key.
    @discardableResult
    public func confirm(lastGroup typed: String) -> Bool {
        guard let key else { return false }
        guard key.endsWith(group: typed) else {
            confirmationFailed = true
            return false
        }
        confirmationFailed = false
        preferences.recoveryKeyMark = .stored
        self.key = nil
        changed()
        return true
    }

    /// The user closed the window with the key on the screen. The mark stays "shown", so the setup offers a new vault.
    public func abandon() {
        key = nil
        confirmationFailed = false
        clearPasteboard()
        changed()
    }

    /// The user says that the key of a vault, which the app did not see confirmed, is stored.
    public func markStored() {
        preferences.recoveryKeyMark = .stored
        changed()
    }
}
