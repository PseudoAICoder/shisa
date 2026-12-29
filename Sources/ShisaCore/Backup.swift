import CryptoKit
import Foundation

public enum BackupAction: Codable, Equatable, Sendable {
    case enable(destination: String, verification: RecoveryPublicKeys?)
    case disable, now, status, list
}

public struct BackupReport: Codable, Equatable, Sendable {
    public let destination: String?
    public let encrypted: Bool
    public let files: [String]
    public let failure: String?

    public init(destination: String? = nil, encrypted: Bool = false, files: [String] = [], failure: String? = nil) {
        self.destination = destination
        self.encrypted = encrypted
        self.files = files
        self.failure = failure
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
