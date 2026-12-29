import Foundation

public enum BackupUpload: String, Sendable {
    case uploaded = "macOS reports that the newest backup was uploaded to iCloud Drive."
    case uploading = "The newest backup is uploading to iCloud Drive."
    case pending = "The newest backup is waiting for upload to iCloud Drive."
    case failed = "The iCloud Drive upload failed. Check the file in Finder."
    case unknown = "Check the iCloud Drive upload status in Finder."

    static func status(uploaded: Bool?, uploading: Bool?, failed: Bool) -> Self {
        if failed { return .failed }
        if uploading == true { return .uploading }
        guard let uploaded else { return .unknown }
        return uploaded ? .uploaded : .pending
    }

    public static func check(_ file: URL) -> Self? {
        let folder = file.deletingLastPathComponent()
        let folderValues = try? folder.resourceValues(forKeys: [.isUbiquitousItemKey])
        let values = try? file.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemIsUploadedKey,
                                                       .ubiquitousItemIsUploadingKey, .ubiquitousItemUploadingErrorKey])
        guard folderValues?.isUbiquitousItem == true || values?.isUbiquitousItem == true else { return nil }
        guard values?.isUbiquitousItem == true else { return .unknown }
        return status(uploaded: values?.ubiquitousItemIsUploaded, uploading: values?.ubiquitousItemIsUploading,
                      failed: values?.ubiquitousItemUploadingError != nil)
    }
}
