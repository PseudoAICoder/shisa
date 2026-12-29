import Darwin
import Foundation
import ShisaClient
import ShisaCore

enum SecretPrompt {
    static let attempts = 5

    static func readLine(prompt: String) throws -> String {
        try readLine(prompt: prompt, secret: "recovery key", trimmingWhitespace: true)
    }

    static func backupPassphrase(confirmation: Bool = false) throws -> String {
        try readLine(
            prompt: confirmation ? "Confirm backup passphrase (hidden): " : "Backup passphrase (hidden): ",
            secret: "backup passphrase", trimmingWhitespace: false
        )
    }

    static func backupRecoveryKey() throws -> RecoveryKey {
        let text = try readLine(prompt: "Recovery key (hidden): ", secret: "recovery key", trimmingWhitespace: true)
        return try Recovery.parseKey(text)
    }

    private static func readLine(prompt: String, secret: String, trimmingWhitespace: Bool) throws -> String {
        var buffer = [CChar](repeating: 0, count: 4098)
        defer { buffer.withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) } }
        for _ in 0..<attempts {
            let result = buffer.withUnsafeMutableBufferPointer { readpassphrase(prompt, $0.baseAddress, $0.count, RPP_ECHO_OFF | RPP_REQUIRE_TTY) }
            guard let result else {
                if errno == ENOTTY || errno == ENXIO {
                    throw ClientError.needsTerminal("run this command in a terminal to enter the \(secret)")
                }
                throw ClientError.usage("cannot read the \(secret) from the terminal")
            }
            guard strlen(result) < buffer.count - 1 else { throw ClientError.usage("the \(secret) input is too long") }
            guard let text = String(validatingCString: result) else { throw ClientError.usage("the \(secret) is not valid UTF-8") }
            let line = trimmingWhitespace ? text.trimmingCharacters(in: .whitespacesAndNewlines) : text
            if !line.isEmpty { return line }
        }
        throw ClientError.usage("enter the \(secret)")
    }
}
