import Darwin
import Foundation
import ShisaCore

/// The vault paths of this user, and the paths that a person types.
public enum ClientPaths {
    public static func current(environment: [String: String] = ProcessInfo.processInfo.environment) -> VaultPaths {
        if let home = environment["HOME"], home.hasPrefix("/") {
            return VaultPaths(home: URL(filePath: home, directoryHint: .isDirectory))
        }
        return VaultPaths(home: URL(filePath: NSHomeDirectory(), directoryHint: .isDirectory))
    }

    public static func absolute(_ path: String, paths: VaultPaths, currentDirectory: String = FileManager.default.currentDirectoryPath) -> URL {
        if path == "~" || path.hasPrefix("~/") { return paths.expand(path) }
        if path.hasPrefix("/") { return URL(filePath: path).standardizedFileURL }
        return URL(filePath: currentDirectory, directoryHint: .isDirectory).appending(path: path).standardizedFileURL
    }
}
