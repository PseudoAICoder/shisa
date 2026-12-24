import Foundation

public enum ReleaseChannel: String, CaseIterable, Codable, Sendable {
    case production
    case staging

    public var name: String {
        switch self {
        case .production: "Production"
        case .staging: "Staging"
        }
    }
}

public struct ReleaseFeed: Codable, Equatable, Sendable {
    public let channel: ReleaseChannel
    public let identity: String

    public var url: URL { URL(string: identity)! }

    public init(channel: ReleaseChannel, identity: String, allowHTTP: Bool = false) throws(ManifestError) {
        guard let parts = URLComponents(string: identity), parts.url?.absoluteString == identity,
              let scheme = parts.scheme, scheme == "https" || (allowHTTP && scheme == "http"),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil, parts.path.hasSuffix("/appcast.xml")
        else { throw .field("appcast URL for \(channel.rawValue)") }
        self.channel = channel
        self.identity = identity
    }

    public init(from decoder: Decoder) throws {
        let data = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(channel: data.decode(ReleaseChannel.self, forKey: .channel),
                      identity: data.decode(String.self, forKey: .identity), allowHTTP: true)
    }
}

public struct ReleaseFeeds: Equatable, Sendable {
    public let production: ReleaseFeed
    public let staging: ReleaseFeed
    public let installedChannel: ReleaseChannel
    public let allowsLegacyManifest: Bool

    public var installed: ReleaseFeed { self[installedChannel] }

    public subscript(channel: ReleaseChannel) -> ReleaseFeed {
        switch channel {
        case .production: production
        case .staging: staging
        }
    }

    public init?(info: [String: Any]) throws(ManifestError) {
        let productionURL = info["ShisaProductionFeedURL"] as? String ?? ""
        let stagingURL = info["ShisaStagingFeedURL"] as? String ?? ""
        let channel = info["ShisaReleaseChannel"] as? String ?? ""
        let allowsLegacyManifest = info["ShisaAllowLegacyManifest"] as? Bool ?? false
        if productionURL.isEmpty, stagingURL.isEmpty, channel.isEmpty, !allowsLegacyManifest { return nil }
        guard let installedChannel = ReleaseChannel(rawValue: channel) else { throw .field("ShisaReleaseChannel") }
        guard productionURL != stagingURL else { throw .field("distinct production and staging appcast URLs") }
        guard !allowsLegacyManifest || installedChannel == .production else { throw .field("ShisaAllowLegacyManifest") }
        let base = info["ShisaBaseBundleIdentifier"] as? String
        let debug = base.map { info["CFBundleIdentifier"] as? String == "\($0).debug" } ?? false
        production = try ReleaseFeed(channel: .production, identity: productionURL, allowHTTP: debug)
        staging = try ReleaseFeed(channel: .staging, identity: stagingURL, allowHTTP: debug)
        self.installedChannel = installedChannel
        self.allowsLegacyManifest = allowsLegacyManifest
        guard info["SUFeedURL"] as? String == installed.identity else { throw .field("SUFeedURL for \(channel)") }
    }
}
