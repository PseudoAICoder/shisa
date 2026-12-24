import ExtensionFoundation
import Foundation
import FSKit

@main
struct ShisaFSExtension: UnaryFileSystemExtension {
    var fileSystem: ShisaFileSystem { ShisaFileSystem() }
}
