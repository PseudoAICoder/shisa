import Foundation
import ShisaCore
import Testing

@Test func compareRegularFileAcrossLockedBufferBoundary() throws {
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    var data = Data(repeating: 42, count: 65537)
    try data.write(to: url)
    let limit = data.count
    #expect(try FileIO.matches(url, content: data, limit: limit))
    #expect(throws: FileIOError.self) { try FileIO.matches(url, content: data, limit: limit - 1) }
    data[65536] = 0
    #expect(try !FileIO.matches(url, content: data, limit: limit))
    data.removeLast()
    #expect(try !FileIO.matches(url, content: data, limit: limit))
    try Data().write(to: url)
    #expect(try !FileIO.matches(url, content: data, limit: limit))
    #expect(try FileIO.matches(url, content: Data(), limit: limit))
}
