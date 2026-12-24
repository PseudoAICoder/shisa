import Foundation
import Testing

@Suite struct TestVaultDirectoryTests {
    @Test func unmarkedFoldersAndSymlinksKeepTheirContents() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? files.removeItem(at: root) }
        let real = root.appending(path: "existing", directoryHint: .isDirectory)
        try files.createDirectory(at: real, withIntermediateDirectories: true)
        let backup = real.appending(path: "backup")
        try Data("keep".utf8).write(to: backup)
        let link = root.appending(path: "link", directoryHint: .isDirectory)
        try files.createSymbolicLink(at: link, withDestinationURL: real)

        for path in [real, link] {
            let directory = TestVaultDirectory(url: path)
            #expect(throws: HarnessError.self) { try directory.create() }
            #expect(throws: HarnessError.self) { try directory.remove() }
        }

        #expect(try Data(contentsOf: backup) == Data("keep".utf8))
    }

    @Test func onlyOwnedTestFoldersCanBeRemoved() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? files.removeItem(at: root) }
        let directory = TestVaultDirectory(url: root.appending(path: "test"))
        #expect(try !directory.isMarked())
        try directory.create()
        #expect(try directory.isMarked())
        try Data().write(to: directory.url.appending(path: "fixture"))
        try directory.remove()
        #expect(try !directory.isMarked())
        #expect(!files.fileExists(atPath: directory.url.path(percentEncoded: false)))
    }
}
