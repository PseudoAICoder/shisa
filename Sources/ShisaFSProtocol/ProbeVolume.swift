import Foundation

/// An empty volume that the module serves by itself, with no daemon and no vault. The app mounts it for a moment to find
/// out if the user turned the module on: macOS starts the module only then.
public enum ProbeVolume {
    /// A resource folder with this name gives a probe volume.
    public static let folderName = "shisa-module-probe"

    public static func isProbe(_ resource: URL) -> Bool {
        resource.lastPathComponent == folderName
    }

    public static func answer(to request: ModuleRequest, now: Date = Date()) -> ModuleReply {
        switch request {
        case .hello: .hello(version: ModuleWire.version)
        case .attributes(path: ModulePath.root): .node(root(modified: now))
        case .list(directory: ModulePath.root): .entries([])
        case .close: .closed
        case .attributes, .list, .lookup, .open, .read: .failure(errno: ENOENT)
        }
    }

    private static func root(modified: Date) -> ModuleNode {
        ModuleNode(path: ModulePath.root, kind: .directory, fileID: nil, size: 0, permissions: 0o500, linkCount: 2,
                   modified: modified.timeIntervalSince1970)
    }
}
