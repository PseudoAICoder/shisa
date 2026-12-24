import Darwin
import Foundation
import ShisaCore

/// The file or link that a person names, by a path or by an id.
public enum ItemArgument {
    public static func reference(_ text: String, paths: VaultPaths, currentDirectory: String = FileManager.default.currentDirectoryPath) -> ItemRef {
        let url = ClientPaths.absolute(text, paths: paths, currentDirectory: currentDirectory)
        var info = stat()
        let exists = lstat(url.path(percentEncoded: false), &info) == 0
        if VaultID.isValid(text), !exists { return .id(text) }
        return .path(url.path(percentEncoded: false))
    }

    /// The deleted file that a person names, by its id or by the path that it had.
    public static func deletedReference(_ text: String, paths: VaultPaths) -> ItemRef {
        VaultID.isValid(text) ? .id(text) : .path(ClientPaths.absolute(text, paths: paths).path(percentEncoded: false))
    }
}
