import CryptoKit
import Foundation

/// The code identities of install spec 5.2 and 5.3: the one source for the app, the daemon, the CLI and the
/// module. The values must equal the build settings in `project.yml`.
public struct BuildIdentity: Sendable, Equatable {
    public static let productName = "Shisa"
    package static let commandName = "shisa"
    private static let officialSignerName = "SAMMA AI LLC"
    private static let officialTeam = "DUH2FZN555"
    private static let officialBundle = "tech.samma.apps.shisa"
    private static let swiftPMBundle = "local.swiftpm.shisa"
    public static var teamID: String { current.team }

    /// The security epoch of a program outside an app bundle (7.4); the default `SHISA_EPOCH` in `project.yml` must
    /// equal it. A bundled program uses `SecurityEpochs.running`, from its `Info.plist`.
    public static let builtSecurityEpoch = 1

    public let flavor: BuildFlavor
    public let team: String
    private let baseBundle: String

    public init(flavor: BuildFlavor = .current) {
        self.init(flavor: flavor, team: Self.current.team, baseBundle: Self.current.baseBundle)
    }

    package init(flavor: BuildFlavor, team: String, baseBundle: String) {
        self.flavor = flavor
        self.team = team
        self.baseBundle = baseBundle
    }

    public static let current: BuildIdentity = {
        let bundle = Bundle.main
        let info = bundle.infoDictionary
        if info?["ShisaTeamIdentifier"] == nil, info?["ShisaBaseBundleIdentifier"] == nil,
           bundle.bundleIdentifier == nil, !["app", "appex"].contains(bundle.bundleURL.pathExtension),
           let executable = bundle.executablePath, AppBundle.containing(executable: executable) == nil {
            return BuildIdentity(flavor: .current, team: "SWIFTPM000", baseBundle: Self.swiftPMBundle)
        }
        guard let identity = BuildIdentity(flavor: .current, bundleInfo: info) else {
            fatalError("Missing or invalid Shisa build identity in Info.plist")
        }
        return identity
    }()

    package init?(flavor: BuildFlavor, bundleInfo: [String: Any]?) {
        guard let team = bundleInfo?["ShisaTeamIdentifier"] as? String,
              let prefix = bundleInfo?["ShisaBaseBundleIdentifier"] as? String,
              let identifier = bundleInfo?["CFBundleIdentifier"] as? String,
              team.wholeMatch(of: /[A-Z0-9]{10}/) != nil,
              prefix.utf8.count <= 150,
              prefix.wholeMatch(of: /[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?){2,}/) != nil,
              !prefix.hasSuffix(".debug"),
              !prefix.hasPrefix(Self.officialBundle + "."),
              prefix != Self.swiftPMBundle, !prefix.hasPrefix(Self.swiftPMBundle + "."),
              prefix != Self.officialBundle || team == Self.officialTeam else { return nil }
        self.init(flavor: flavor, team: team, baseBundle: prefix)
        guard [app, daemon, cli, launcher, fileSystemModule].contains(identifier) else { return nil }
    }

    package var isSwiftPM: Bool { baseBundle == Self.swiftPMBundle }

    public var isContributor: Bool { team != Self.officialTeam || baseBundle != Self.officialBundle }

    public var base: String { flavor == .release ? baseBundle : "\(baseBundle).debug" }

    public var displayName: String {
        if isContributor { return "\(Self.productName) (\(base))" }
        return flavor == .release ? Self.productName : Self.productName + " Debug"
    }

    public var signerName: String {
        team == Self.officialTeam ? Self.officialSignerName : "Apple Developer team \(team)"
    }

    public var app: String { base }
    public var daemon: String { "\(base).daemon" }
    public var fileSystemModule: String { "\(base).fs" }
    public var cli: String { "\(base).cli" }
    public var machService: String { "\(team).\(daemon)" }
    public var agentPlistName: String { "\(daemon).plist" }
    public var appAgent: String { "\(base).app" }
    /// The Mach service of the app's agent: a connection to it makes launchd start the app (Mac app spec 5.2).
    public var appMachService: String { "\(team).\(appAgent)" }
    public var appAgentPlistName: String { "\(appAgent).plist" }
    /// The launcher in /Applications (Mac app spec 5.10). No code requirement of Shisa accepts this identifier.
    public var launcher: String { "\(base).launcher" }

    /// `ShisaSecurityEpoch` of the running bundle; nil outside an app bundle.
    public static var securityEpoch: Int? {
        (Bundle.main.object(forInfoDictionaryKey: "ShisaSecurityEpoch") as? String).flatMap(Int.init)
    }

    /// `FSShortName` of the module, the type name for `mount -F -t`.
    public var fileSystemShortName: String {
        if isContributor {
            let suffix = SHA256.hash(data: Data(base.utf8)).prefix(5).map { String(format: "%02x", $0) }.joined()
            return Self.commandName + suffix
        }
        return Self.commandName + (flavor == .release ? "fs" : "fsdebug")
    }

    /// The module's name in System Settings > General > Login Items & Extensions > File System Extensions.
    public var fileSystemDisplayName: String {
        displayName + " FS"
    }

    public var signer: String {
        switch flavor {
        case .release:
            "anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = \"\(team)\""
        case .debug:
            "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
        }
    }

    public func requirement(for identifiers: [String]) -> String {
        let names = identifiers.map { "identifier \"\($0)\"" }.joined(separator: " or ")
        return "\(signer) and (\(names))"
    }
}
