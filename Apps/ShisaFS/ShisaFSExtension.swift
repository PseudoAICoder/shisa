import Darwin
import ExtensionFoundation
import FSKit
import os
import ShisaCore

@main
struct ShisaFSExtension: UnaryFileSystemExtension {
    private static let memoryPrepared: Void = {
        do {
            try MemoryStartup.prepare()
        } catch {
            log.error("refusing to start: \(String(describing: error), privacy: .public)")
            exit(EXIT_FAILURE)
        }
    }()

    init() {
        _ = Self.memoryPrepared
    }

    var fileSystem: ShisaFileSystem { ShisaFileSystem() }
}
