import Foundation
import Observation
import ShisaClient
import ShisaCore

public enum RootPartResult: Equatable, Sendable {
    case finished
    /// The user closed the password dialog. Nothing was removed.
    case cancelled
    case failed(String)
}

/// The uninstall from the app (Mac app spec 5.11): the user part of `shisa uninstall`, then the root part.
@MainActor
@Observable
public final class UninstallModel {
    public enum Phase: Equatable, Sendable {
        case explain
        case restoring
        /// The user part failed, so nothing more happens. Protected files stay protected.
        case stopped(String)
        case readyForRoot
        case removing
        /// The root part did not run or failed. The user can start it again.
        case rootFailed(String)
        case finished
    }

    public private(set) var phase: Phase = .explain
    public private(set) var lines: [String] = []

    @ObservationIgnored private let client: VaultClient
    @ObservationIgnored private let userPart: @Sendable (@escaping (String) -> Void) throws -> Void
    @ObservationIgnored private let nothingNeedsTheApp: @Sendable () -> Bool
    @ObservationIgnored private let rootPart: () async -> RootPartResult

    public init(client: VaultClient, userPart: (@Sendable (@escaping (String) -> Void) throws -> Void)? = nil,
                nothingNeedsTheApp: (@Sendable () -> Bool)? = nil, rootPart: @escaping () async -> RootPartResult) {
        self.client = client
        self.userPart = userPart ?? { try client.uninstall(progress: $0) }
        self.nothingNeedsTheApp = nothingNeedsTheApp ?? { client.nothingNeedsTheApp() }
        self.rootPart = rootPart
    }

    public static let explanation = [
        "Each protected file becomes a normal file again. Shisa asks for Touch ID one time for all of them.",
        "Shisa stops and macOS removes its background item.",
        "macOS then asks for an administrator password and removes the app, its settings, the `shisa` command and the install log.",
    ]

    public var vaultStays: String {
        "The vault, its keychain items and the audit log stay on this Mac. When you no longer need them, delete the folders \(client.paths.tildePath(client.paths.supportDirectory)) and \(client.paths.tildePath(client.paths.logDirectory)) yourself."
    }

    public var canClose: Bool { phase != .restoring && phase != .removing }

    public static let changedText = "The vault changed after the first step, so a file can be protected again. Try again."

    /// The last text before the administrator prompt: the root part ends the app, so nothing can be shown after it.
    public static let lastText = "When you enter the administrator password, macOS removes Shisa and this window closes. That is the end of the uninstall."

    public func removeProtection() async {
        guard phase == .explain || isStopped else { return }
        phase = .restoring
        lines = []
        let (stream, continuation) = AsyncStream<String>.makeStream()
        let work = userPart
        let result = Task { () -> String? in
            defer { continuation.finish() }
            do {
                try await OffMain.run { try work { continuation.yield($0) } }
                return nil
            } catch {
                return ActionRunner.message(error)
            }
        }
        for await line in stream { lines.append(line) }
        phase = await result.value.map(Phase.stopped) ?? .readyForRoot
    }

    public func removeApp() async {
        guard phase == .readyForRoot || isRootFailed else { return }
        phase = .removing
        guard await OffMain.value(nothingNeedsTheApp) else {
            phase = .stopped(Self.changedText)
            return
        }
        phase = switch await rootPart() {
        case .finished: .finished
        case .cancelled: .rootFailed("The administrator password was not entered. Shisa is still on this Mac, but it protects nothing now.")
        case .failed(let message): .rootFailed(message)
        }
    }

    /// The window closed. The next uninstall starts with the first step, which needs no Touch ID and no daemon when the files
    /// are restored already.
    public func startOver() {
        guard canClose else { return }
        phase = .explain
        lines = []
    }

    private var isStopped: Bool { if case .stopped = phase { true } else { false } }
    private var isRootFailed: Bool { if case .rootFailed = phase { true } else { false } }
}
