import Darwin
import Foundation
import ShisaClient
import ShisaCore

enum SecretPrompt {
    static let attempts = 5

    static func recoveryKey() throws -> RecoveryKey {
        try Recovery.parseKey(readLine(prompt: "Recovery key (hidden): "))
    }

    static func readLine(prompt: String) throws -> String {
        var buffer = [CChar](repeating: 0, count: 4098)
        defer { buffer.withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) } }
        for _ in 0..<attempts {
            let result = buffer.withUnsafeMutableBufferPointer { readpassphrase(prompt, $0.baseAddress, $0.count, RPP_ECHO_OFF | RPP_REQUIRE_TTY) }
            guard let result else {
                if errno == ENOTTY || errno == ENXIO {
                    throw ClientError.needsTerminal("run this command in a terminal to enter the recovery key")
                }
                throw ClientError.usage("cannot read the recovery key from the terminal")
            }
            guard strlen(result) < buffer.count - 1 else { throw ClientError.usage("the recovery key input is too long") }
            guard let text = String(validatingCString: result) else { throw ClientError.usage("the recovery key is not valid UTF-8") }
            let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !line.isEmpty { return line }
        }
        throw ClientError.usage("enter the recovery key")
    }
}
