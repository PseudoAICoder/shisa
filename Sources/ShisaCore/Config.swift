import Darwin
import Foundation

public enum GateMode: String, Codable, Sendable {
    case hold
    case retry
}

/// `config.json`. Every key is optional; out-of-range values are clamped and unknown keys ignored.
public struct Config: Codable, Equatable, Sendable {
    private static let fileSizeLimit = 1 << 20
    public static let maxDenyCooloffSeconds = 900
    public static let maxWindowSeconds = 900
    public static let maxCapSeconds = 86_400
    public static let maxLinkCheckSeconds = 3600
    public static let maxHoldSeconds = 30
    public static let maxOpenQueueSeconds = 120

    public var gateMode: GateMode
    public var windowSeconds: Int
    public var holdSeconds: Int
    public var openQueueSeconds: Int
    public var denyCooloffSeconds: Int {
        didSet { denyCooloffSeconds = Self.clamp(denyCooloffSeconds, upTo: Self.maxDenyCooloffSeconds) }
    }
    public var maxApproveSeconds: Int
    public var maxLeaseSeconds: Int
    public var linkCheckSeconds: Int

    public init(
        gateMode: GateMode = .hold,
        windowSeconds: Int = 60,
        holdSeconds: Int = 15,
        openQueueSeconds: Int = 60,
        denyCooloffSeconds: Int = 30,
        maxApproveSeconds: Int = 28_800,
        maxLeaseSeconds: Int = 28_800,
        linkCheckSeconds: Int = 30
    ) {
        self.gateMode = gateMode
        self.windowSeconds = Self.clamp(windowSeconds, upTo: Self.maxWindowSeconds)
        self.holdSeconds = Self.clamp(holdSeconds, upTo: Self.maxHoldSeconds)
        self.openQueueSeconds = Self.clamp(openQueueSeconds, upTo: Self.maxOpenQueueSeconds)
        self.denyCooloffSeconds = Self.clamp(denyCooloffSeconds, upTo: Self.maxDenyCooloffSeconds)
        self.maxApproveSeconds = Self.clamp(maxApproveSeconds, upTo: Self.maxCapSeconds)
        self.maxLeaseSeconds = Self.clamp(maxLeaseSeconds, upTo: Self.maxCapSeconds)
        self.linkCheckSeconds = Self.clamp(linkCheckSeconds, upTo: Self.maxLinkCheckSeconds)
    }

    private static func clamp(_ value: Int, upTo limit: Int) -> Int {
        min(max(value, 1), limit)
    }

    enum CodingKeys: String, CodingKey {
        case gateMode = "gate_mode"
        case windowSeconds = "window_seconds"
        case holdSeconds = "hold_seconds"
        case openQueueSeconds = "open_queue_seconds"
        case denyCooloffSeconds = "deny_cooloff_seconds"
        case maxApproveSeconds = "max_approve_seconds"
        case maxLeaseSeconds = "max_lease_seconds"
        case linkCheckSeconds = "link_check_seconds"
    }

    public init(from decoder: Decoder) throws {
        let defaults = Config()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            gateMode: try c.decodeIfPresent(GateMode.self, forKey: .gateMode) ?? defaults.gateMode,
            windowSeconds: try c.decodeIfPresent(Int.self, forKey: .windowSeconds) ?? defaults.windowSeconds,
            holdSeconds: try c.decodeIfPresent(Int.self, forKey: .holdSeconds) ?? defaults.holdSeconds,
            openQueueSeconds: try c.decodeIfPresent(Int.self, forKey: .openQueueSeconds) ?? defaults.openQueueSeconds,
            denyCooloffSeconds: try c.decodeIfPresent(Int.self, forKey: .denyCooloffSeconds) ?? defaults.denyCooloffSeconds,
            maxApproveSeconds: try c.decodeIfPresent(Int.self, forKey: .maxApproveSeconds) ?? defaults.maxApproveSeconds,
            maxLeaseSeconds: try c.decodeIfPresent(Int.self, forKey: .maxLeaseSeconds) ?? defaults.maxLeaseSeconds,
            linkCheckSeconds: try c.decodeIfPresent(Int.self, forKey: .linkCheckSeconds) ?? defaults.linkCheckSeconds
        )
    }

    public static func decode(_ data: Data) throws -> Config {
        try JSONDecoder().decode(Config.self, from: data)
    }

    /// Loads the config; a missing file gives the defaults.
    public static func load(from url: URL) throws -> Config {
        try readFile(url).map(decode) ?? Config()
    }

    public func save(to url: URL) throws {
        try Self.writeFile(ShisaJSON.encoder().encode(self), to: url)
    }

    private static func readFile(_ url: URL) throws -> Data? {
        do {
            return try FileIO.readFile(url, limit: fileSizeLimit)
        } catch FileIOError.posix(_, _, ENOENT) {
            return nil
        }
    }

    private static func writeFile(_ data: Data, to url: URL) throws {
        guard data.count <= fileSizeLimit else {
            throw FileIOError.tooLarge(path: url.path(percentEncoded: false))
        }
        try FileIO.ensureDirectory(url.deletingLastPathComponent())
        try FileIO.atomicWrite(data, to: url)
    }

    package struct FileSnapshot: Sendable {
        package enum SaveError: Error {
            case changedOnDisk
        }

        package let config: Config
        private let data: Data?
        private let url: URL

        package init(url: URL) throws {
            let data = try Config.readFile(url)
            self.init(config: try data.map(Config.decode) ?? Config(), data: data, url: url)
        }

        private init(config: Config, data: Data?, url: URL) {
            self.config = config
            self.data = data
            self.url = url
        }

        /// Updates the known settings and keeps other settings already in the file.
        package func save(_ config: Config) throws -> FileSnapshot {
            var fields = try data.map(Self.fields) ?? [:]
            let encoder = ShisaJSON.encoder()
            let previous = try Self.fields(encoder.encode(self.config))
            let edited = try Self.fields(encoder.encode(config))
            for (key, value) in edited where (value as? NSObject)?.isEqual(previous[key]) != true {
                fields[key] = value
            }
            let updated = try JSONSerialization.data(withJSONObject: fields, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            guard try Config.readFile(url) == data else { throw SaveError.changedOnDisk }
            try Config.writeFile(updated, to: url)
            return FileSnapshot(config: config, data: updated, url: url)
        }

        private static func fields(_ data: Data) throws -> [String: Any] {
            guard let fields = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return fields
        }
    }
}
