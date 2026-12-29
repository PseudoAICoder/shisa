import Foundation

public enum BackupAction: Codable, Equatable, Sendable {
    case enable(destination: String, encryption: BackupEncryption?)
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
