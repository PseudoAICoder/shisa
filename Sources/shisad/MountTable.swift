import Darwin
import Foundation
import ShisaCore

enum MountTable {
    static func mountedPaths() -> [String] {
        MountInfo.mountedPaths()
    }

    static func isMounted(_ path: String) -> Bool {
        mountedPaths().contains(path)
    }

    static func unmountForcingIfBusy(_ path: String) -> Int32 {
        if Darwin.unmount(path, 0) == 0 { return 0 }
        let first = errno
        if first == EBUSY, Darwin.unmount(path, MNT_FORCE) == 0 { return 0 }
        return first == EBUSY ? errno : first
    }

    static func waitUntilUnmounted(_ path: String, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while isMounted(path) {
            if Date() >= deadline { return false }
            usleep(20_000)
        }
        return true
    }

    static func resolvedPath(_ url: URL) -> String? {
        guard let resolved = realpath(url.path(percentEncoded: false), nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
