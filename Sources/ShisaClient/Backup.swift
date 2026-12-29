import ShisaCore

extension VaultClient {
    public func backup(_ action: BackupAction) throws -> BackupReport {
        try withConnection { client in
            guard case .backup(let report) = try client.call(.backup(action)) else {
                throw Self.unexpected("backup")
            }
            return report
        }
    }
}
