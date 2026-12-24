import Darwin
import Foundation
import ShisaCore

/// Reads the plain file that a client sends to the daemon.
public enum PlainFile {
    public static func read(_ url: URL, display: String, linkAdvice: String? = nil) throws -> Data {
        let path = url.path(percentEncoded: false)
        var info = stat()
        guard lstat(path, &info) == 0 else {
            let reason = "\(display): \(String(cString: strerror(errno)))"
            throw errno == ENOENT ? ClientError.notFound(reason) : ClientError.failure(reason)
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            throw ClientError.usage((info.st_mode & S_IFMT) == S_IFLNK
                ? "\(display) is a symbolic link; protect the file it points to, or it may already be protected" + (linkAdvice.map { "; \($0)" } ?? "")
                : "\(display) is not a regular file")
        }
        let sizeError = ClientError.usage(describeVaultError(VaultStoreError.tooLarge(display)))
        guard info.st_size <= VaultStore.maxFileSize else { throw sizeError }
        do {
            return try FileIO.readFile(url, limit: VaultStore.maxFileSize)
        } catch FileIOError.tooLarge {
            throw sizeError
        } catch {
            throw ClientError.failure(describeVaultError(error))
        }
    }
}
