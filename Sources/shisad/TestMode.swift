#if DEBUG
import CryptoKit
import Darwin
import Foundation
import ShisaCore

enum TestModeError: Error, CustomStringConvertible {
    case incomplete
    case badDeviceKey(String)
    case badApproval(String)

    var description: String {
        switch self {
        case .incomplete:
            "test mode needs both SHISA_TEST_DEVICE_KEY and SHISA_TEST_APPROVE"
        case .badDeviceKey(let reason):
            "SHISA_TEST_DEVICE_KEY: \(reason)"
        case .badApproval(let value):
            "SHISA_TEST_APPROVE: unrecognised value \(value) (approve, deny, delay:<seconds>, file:<path>)"
        }
    }
}

enum TestDecision: Equatable, Sendable {
    case approve
    case deny
    case delay(Double)

    init?(_ text: String) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch value {
        case "approve": self = .approve
        case "deny": self = .deny
        default:
            guard value.hasPrefix("delay:"), let seconds = Double(value.dropFirst(6)), seconds >= 0 else { return nil }
            self = .delay(seconds)
        }
    }
}

struct EnvironmentApprover: Approver {
    enum Source: Sendable {
        case fixed(TestDecision)
        case file(URL)
    }

    let source: Source

    init(_ value: String) throws {
        if value.hasPrefix("file:") {
            source = .file(URL(filePath: String(value.dropFirst(5))))
        } else if let decision = TestDecision(value) {
            source = .fixed(decision)
        } else {
            throw TestModeError.badApproval(value)
        }
    }

    func approve(_ request: ApprovalRequest) async -> ApprovalResult {
        await decide()
    }

    func decide() async -> ApprovalResult {
        let decision: TestDecision
        switch source {
        case .fixed(let fixed):
            decision = fixed
        case .file(let url):
            guard let text = try? String(contentsOf: url, encoding: .utf8), let parsed = TestDecision(text) else {
                return .failed(message: "unreadable test approval file")
            }
            decision = parsed
        }
        switch decision {
        case .approve:
            return .approved
        case .deny:
            return .denied
        case .delay(let seconds):
            do {
                try await Task.sleep(for: .seconds(seconds))
            } catch {
                return .cancelled
            }
            return .approved
        }
    }
}

/// `1` watches the parent process; a larger number watches that process, for a daemon that launchd started.
func parentToWatch(_ value: String?) -> pid_t? {
    guard let value, let number = pid_t(value), number >= 1 else { return nil }
    return number == 1 ? getppid() : number
}

struct TestMode: Sendable {
    static func secretItemsDirectory(_ environment: [String: String], epoch: Int = SecurityEpochs.running.current) -> URL? {
        guard let keyPath = environment["SHISA_TEST_DEVICE_KEY"], !keyPath.isEmpty else { return nil }
        return TestSecretItems.directory(forDeviceKeyFile: URL(filePath: keyPath), epoch: epoch)
    }

    /// The device key of a test vault: the software key in the current epoch's items after an epoch change, otherwise
    /// the key file.
    func deviceKey(secrets: VaultSecrets) -> SoftwareDeviceKey {
        (try? secrets.deviceKeyBlobs()).flatMap(SoftwareEpochKeys.key(of:)) ?? deviceKey
    }

    var epochKeys: SoftwareEpochKeys {
        let approver = approver
        return SoftwareEpochKeys(fallback: deviceKey) { _ in await approver.decide() }
    }

    let deviceKey: SoftwareDeviceKey
    let approver: EnvironmentApprover
    let watchedParent: pid_t?

    static func load(_ environment: [String: String]) throws -> TestMode? {
        let keyPath = environment["SHISA_TEST_DEVICE_KEY"] ?? ""
        let approval = environment["SHISA_TEST_APPROVE"] ?? ""
        if keyPath.isEmpty && approval.isEmpty { return nil }
        guard !keyPath.isEmpty, !approval.isEmpty else { throw TestModeError.incomplete }
        let raw: Data
        do {
            raw = try FileIO.readFile(URL(filePath: keyPath), limit: 4096)
        } catch {
            throw TestModeError.badDeviceKey("cannot read \(keyPath)")
        }
        guard let key = try? SoftwareDeviceKey(rawRepresentation: raw) else {
            throw TestModeError.badDeviceKey("not a 64-byte ML-KEM-1024 seed followed by a raw 32-byte P-256 private key")
        }
        return TestMode(
            deviceKey: key,
            approver: try EnvironmentApprover(approval),
            watchedParent: parentToWatch(environment["SHISA_TEST_EXIT_WITH_PARENT"])
        )
    }
}
#endif
