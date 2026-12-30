import Darwin
import Foundation

package enum PlaintextPublisher {
    package static func publish(_ plaintext: SecureBytes, at target: URL, checkAccess: () throws -> Void) throws {
        let directory = target.deletingLastPathComponent()
        let temp = directory.appending(path: ".\(target.lastPathComponent).shisa-unprotect-\(UUID().uuidString.prefix(8))")
        do {
            do {
                defer { plaintext.wipe() }
                try checkAccess()
                try plaintext.withUnsafeBytes { try FileIO.writeNew(bytes: $0, to: temp) }
            }
            try checkAccess()
            try FileIO.rename(from: temp, to: target)
        } catch {
            Darwin.unlink(temp.path(percentEncoded: false))
            throw error
        }
        try FileIO.fsyncDirectory(directory)
    }
}
