import Foundation

public enum ModuleNodeKind: String, Codable, Sendable {
    case directory
    case file
}

/// One node of the volume: `/`, `/<link id>`, `/<link id>/<name>` or `/.metadata_never_index`.
public struct ModuleNode: Codable, Equatable, Sendable {
    public var path: String
    public var kind: ModuleNodeKind
    public var fileID: String?
    public var size: UInt64
    public var permissions: UInt16
    public var linkCount: UInt32
    public var modified: Double

    public init(path: String, kind: ModuleNodeKind, fileID: String?, size: UInt64, permissions: UInt16, linkCount: UInt32,
                modified: Double) {
        self.path = path
        self.kind = kind
        self.fileID = fileID
        self.size = size
        self.permissions = permissions
        self.linkCount = linkCount
        self.modified = modified
    }
}

public struct ModuleEntry: Codable, Equatable, Sendable {
    public var name: String
    public var node: ModuleNode

    public init(name: String, node: ModuleNode) {
        self.name = name
        self.node = node
    }
}

/// The user ids that FSKit gives in `FSContext` for an `open` or `upgrade`.
public struct ModuleCaller: Codable, Equatable, Sendable {
    public var realUID: UInt32
    public var effectiveUID: UInt32

    public init(realUID: UInt32, effectiveUID: UInt32) {
        self.realUID = realUID
        self.effectiveUID = effectiveUID
    }
}

public enum ModuleOpenKind: String, Codable, Sendable {
    case open
    case upgrade
}

public enum ModuleRequest: Codable, Equatable, Sendable {
    case hello
    case lookup(directory: String, name: String)
    case attributes(path: String)
    case list(directory: String)
    case open(path: String, caller: ModuleCaller, write: Bool, kind: ModuleOpenKind)
    case read(path: String, offset: Int64, length: Int)
    case close(path: String, caller: ModuleCaller)
}

public enum ModuleReply: Codable, Equatable, Sendable {
    case hello(version: Int)
    case node(ModuleNode)
    case entries([ModuleEntry])
    case opened
    case bytes(count: Int)
    case closed
    case failure(errno: Int32)
}

/// Messages that the daemon sends to the module without a request.
public enum ModuleEvent: Codable, Equatable, Sendable {
    case grantsEnded(fileIDs: [String])
}

public enum ModuleWireError: Error, Equatable, Sendable {
    case tooLarge(Int)
    case unsupportedVersion(Int)
    case malformed
}

/// Messages between the FSKit module and `shisad` (install spec 6.3). They travel on the daemon's Mach service as
/// one JSON value under `messageKey` in an XPC dictionary; file bytes travel beside it as raw data under `bytesKey`,
/// never inside the JSON.
public enum ModuleWire {
    public static let version = 1
    public static let messageKey = "shisa.fs"
    public static let bytesKey = "shisa.fs.bytes"
    public static let maxMessageBytes = 256 << 10
    public static let maxReadLength = 4 << 20

    struct Version: Decodable {
        var v: Int
    }

    struct Envelope<Body: Codable>: Codable {
        var v: Int
        var body: Body
    }

    public static func encode<Body: Codable>(_ body: Body) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(Envelope(v: version, body: body))
        guard data.count <= maxMessageBytes else { throw ModuleWireError.tooLarge(data.count) }
        return data
    }

    public static func decode<Body: Codable>(_ type: Body.Type, from data: Data) throws -> Body {
        guard data.count <= maxMessageBytes else { throw ModuleWireError.tooLarge(data.count) }
        guard let header = try? JSONDecoder().decode(Version.self, from: data) else { throw ModuleWireError.malformed }
        guard header.v == version else { throw ModuleWireError.unsupportedVersion(header.v) }
        guard let envelope = try? JSONDecoder().decode(Envelope<Body>.self, from: data) else { throw ModuleWireError.malformed }
        return envelope.body
    }
}

public enum ModulePath {
    public static let root = "/"

    /// The path of `name` in `directory`, or nil for a name that cannot be one entry of the volume.
    public static func child(of directory: String, named name: String) -> String? {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0") else { return nil }
        return directory == root ? root + name : directory + "/" + name
    }

    public static func parent(of path: String) -> String {
        guard path != root, let slash = path.lastIndex(of: "/") else { return root }
        let parent = String(path[..<slash])
        return parent.isEmpty ? root : parent
    }
}

/// The answer to one request of the file system module. File bytes are beside the reply, never in it.
public struct ModuleAnswer: Sendable {
    public var reply: ModuleReply
    public var bytes: Data?

    public init(reply: ModuleReply, bytes: Data? = nil) {
        self.reply = reply
        self.bytes = bytes
    }
}
