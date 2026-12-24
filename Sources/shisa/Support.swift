import ArgumentParser
import Darwin
import Foundation
import ShisaClient
import ShisaCore

func validateDuration(_ text: String?) throws {
    guard let text else { return }
    do {
        _ = try DurationParser.seconds(text)
    } catch let error as ClientError {
        throw ValidationError(error.message)
    }
}

enum RunText {
    static let notice = "shisa: the files are readable by any program of this user while the command runs, not only by the command."
}

enum StandardInput {
    static func read(limit: Int, limitError: String) throws -> Data {
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = Darwin.read(0, &chunk, chunk.count)
            if n < 0 {
                if errno == EINTR { continue }
                throw ClientError.failure("cannot read standard input: \(String(cString: strerror(errno)))")
            }
            if n == 0 { break }
            data.append(contentsOf: chunk[0..<n])
            guard data.count <= limit else { throw ClientError.usage(limitError) }
        }
        return data
    }
}
