import Darwin
import Foundation
import ShisaClient

enum SecretPrompt {
    static let attempts = 5

    static func readLine(prompt: String) throws -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        defer { buffer.withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) } }
        for _ in 0..<attempts {
            let result = buffer.withUnsafeMutableBufferPointer { readpassphrase(prompt, $0.baseAddress, $0.count, RPP_ECHO_OFF | RPP_REQUIRE_TTY) }
            guard result != nil else { throw ClientError.usage("cannot read the recovery key from the terminal") }
            let line = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !line.isEmpty { return line }
        }
        throw ClientError.usage("no recovery key was entered")
    }
}
