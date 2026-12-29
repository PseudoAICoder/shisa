import Foundation
import Testing
@testable import ShisaClient

@Suite struct BackupUploadTests {
    @Test func uploadRequiresExplicitConfirmation() {
        #expect(BackupUpload.status(uploaded: nil, uploading: nil, failed: false) == .unknown)
        #expect(BackupUpload.status(uploaded: false, uploading: false, failed: false) == .pending)
        #expect(BackupUpload.status(uploaded: true, uploading: true, failed: false) == .uploading)
        #expect(BackupUpload.status(uploaded: true, uploading: false, failed: true) == .failed)
        #expect(BackupUpload.status(uploaded: true, uploading: false, failed: false) == .uploaded)
        #expect(BackupUpload.check(FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)) == nil)
    }
}
