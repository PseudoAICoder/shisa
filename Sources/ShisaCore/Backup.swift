import CryptoKit
import Foundation

public struct BackupPolicy: Codable, Equatable, Sendable {
    public static let intervalHoursRange = 1...48
    public static let retentionCountRange = 1...30

    public let intervalHours: Int
    public let retentionCount: Int

    public init(intervalHours: Int = 24, retentionCount: Int = 14) {
        self.intervalHours = intervalHours
        self.retentionCount = retentionCount
    }

    public var isValid: Bool {
        Self.intervalHoursRange.contains(intervalHours) && Self.retentionCountRange.contains(retentionCount)
    }
}

public enum BackupAction: Codable, Equatable, Sendable {
    case enable(destination: String, verification: RecoveryPublicKeys?, policy: BackupPolicy = .init())
    case configure(policy: BackupPolicy)
    case disable, now, status, list
}

public struct BackupReport: Codable, Equatable, Sendable {
    public let destination: String?
    public let encrypted: Bool
    public let files: [String]
    public let failure: String?
    public let policy: BackupPolicy
    public let skipped: Bool

    public init(destination: String? = nil, encrypted: Bool = false, files: [String] = [], failure: String? = nil,
                policy: BackupPolicy = .init(), skipped: Bool = false) {
        self.destination = destination
        self.encrypted = encrypted
        self.files = files
        self.failure = failure
        self.policy = policy
        self.skipped = skipped
    }
}

extension RecoveryPublicKeys: Codable {
    private enum CodingKeys: CodingKey { case mlkem, x25519 }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(mlkem: MLKEM1024.PublicKey(rawRepresentation: values.decode(Data.self, forKey: .mlkem)),
                      x25519: Curve25519.KeyAgreement.PublicKey(rawRepresentation: values.decode(Data.self, forKey: .x25519)))
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(mlkem.rawRepresentation, forKey: .mlkem)
        try values.encode(x25519.rawRepresentation, forKey: .x25519)
    }
}
