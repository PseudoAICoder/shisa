import CryptoKit
import Foundation
import Security

/// Why an update by hand (`shisa upgrade`, install spec 12.5) was refused. The text is shown to the user.
public enum HandUpdateRefusal: Error, Equatable, Sendable, CustomStringConvertible {
    case app(String)
    case keys(String)
    case sparkleKey(String)
    case folder(String)
    case pkg(String)
    case noManifestForPkg(sha256: String)
    case edSignatureInvalid(build: Int)
    case trust(UpdateRefusal)
    case gate(UpdateRefusal)
    case pkgChanged
    case storeFailed(String)
    case notInstalled(expected: Int, installed: Int)

    public var description: String {
        switch self {
        case .app(let reason): "the installed app: \(reason)"
        case .keys(let reason): "the manifest keys of the installed app: \(reason)"
        case .sparkleKey(let reason): "the Sparkle key of the installed app: \(reason)"
        case .folder(let reason): "the manifest folder: \(reason)"
        case .pkg(let reason): "the pkg: \(reason)"
        case .noManifestForPkg(let sha256): "no build-<n>.json in the manifest folder names this pkg (sha256 \(sha256))"
        case .edSignatureInvalid(let build): "ed_signature of the manifest for build \(build) is not a valid Sparkle signature of this pkg"
        case .trust(let refusal): "the installed build is not trusted yet (D7): \(refusal)"
        case .gate(let refusal): refusal.description
        case .pkgChanged: "the manifest that the gate accepted does not name this pkg"
        case .storeFailed(let reason): "the update state cannot be written: \(reason)"
        case .notInstalled(let expected, let installed): "the installed app is build \(installed), not build \(expected)"
        }
    }
}

/// An installed `Shisa.app`: its build and epoch, its built-in manifest keys and its Sparkle public key.
public struct InstalledApp: Sendable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    var info: [String: Any]? {
        guard let data = try? Data(contentsOf: url.appending(path: "Contents/Info.plist")) else { return nil }
        return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    }

    public func build() throws(HandUpdateRefusal) -> InstalledBuild {
        guard let info else { throw .app("cannot read \(url.path(percentEncoded: false))/Contents/Info.plist") }
        do {
            return try InstalledBuild(info: info)
        } catch {
            throw .app("\(error)")
        }
    }

    public func keys() throws(HandUpdateRefusal) -> BuiltInKeys {
        let keys: BuiltInKeys
        do {
            keys = try BuiltInKeys.load(PackageCheck.keysURL(app: url))
        } catch {
            throw .keys(error.description)
        }
        guard !keys.isPlaceholder else { throw .keys("placeholder keys: this build cannot check release manifests") }
        return keys
    }

    public func verifySignature(requirement: String) throws(HandUpdateRefusal) {
        var code: SecStaticCode?
        var expected: SecRequirement?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(requirement as CFString, [], &expected) == errSecSuccess, let expected,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), expected) == errSecSuccess else {
            throw .app("the code signature does not match Shisa's signing identity")
        }
    }

    /// `SUPublicEDKey`, the key that Sparkle checks each pkg with.
    public func sparkleKey() throws(HandUpdateRefusal) -> Curve25519.Signing.PublicKey {
        guard let text = info?["SUPublicEDKey"] as? String, !text.isEmpty else { throw .sparkleKey("SUPublicEDKey is not set") }
        guard let raw = Data(base64Encoded: text), let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw) else {
            throw .sparkleKey("SUPublicEDKey is not an Ed25519 public key")
        }
        return key
    }
}

/// An update by hand from a pkg file and a folder of manifests, with no release host. It runs the checks of the
/// app's gate (`UpdateGate.decide`) and of D7 (`TrustStore.establish`) with a `FileManifestFetcher`, and keeps the
/// state in the same `TrustStore` as the app.
public struct HandUpdate: Sendable {
    public let app: InstalledApp
    public let store: TrustStore
    public let fetcher: FileManifestFetcher?

    public init(app: InstalledApp, store: TrustStore, fetcher: FileManifestFetcher? = nil) {
        self.app = app
        self.store = store
        self.fetcher = fetcher
    }

    public struct Trust: Sendable, Equatable {
        public let trusted: TrustedManifest
        public let events: [TrustStore.Event]
    }

    public struct Prepared: Sendable, Equatable {
        public let installed: InstalledBuild
        public let manifest: ReleaseManifest
        public let trust: Trust
        public let installation: TrustStore.Installation?
    }

    /// The app's start sequence with the manifest folder as the host: commit a pending manifest of the installed
    /// build, else keep the stored state, else D7 from `build-<installed build>.json`.
    public func establishTrust() -> Result<Trust, HandUpdateRefusal> {
        do {
            return .success(try trust(own: try app.build(), keys: try app.keys()))
        } catch {
            return .failure(error)
        }
    }

    func trust(own: InstalledBuild, keys: BuiltInKeys) throws(HandUpdateRefusal) -> Trust {
        let host: any ManifestFetcher
        if let fetcher {
            try checkFolder(fetcher)
            host = fetcher
        } else {
            throw .folder("supply a local manifest folder")
        }
        let result = store.establish(own: own, keys: keys, fetcher: host)
        guard let trusted = result.trusted else { throw .trust(result.refusal ?? .notTrustedYet) }
        return Trust(trusted: trusted, events: result.events)
    }

    /// Checks `pkg` as the gate checks an appcast item, then writes `pending-manifest.json` for `postinstall`.
    public func prepare(pkg: URL, channel: ReleaseChannel? = nil) -> Result<Prepared, HandUpdateRefusal> {
        do {
            return .success(try check(pkg: pkg, channel: channel))
        } catch {
            return .failure(error)
        }
    }

    func check(pkg: URL, channel: ReleaseChannel?) throws(HandUpdateRefusal) -> Prepared {
        guard let fetcher else { throw .folder("supply a local manifest folder") }
        let installed = try app.build()
        let keys = try app.keys()
        let sparkleKey = try app.sparkleKey()
        let trust = try trust(own: installed, keys: keys)
        let selection: TrustStore.Selection?
        let destination: ReleaseFeed?
        do {
            if channel != nil, installed.feeds == nil { throw UpdateRefusal.notTrustedYet }
            selection = try installed.feeds.map { _ in try store.selection(own: installed) }
            destination = try selection?.requesting(channel, own: installed).destination
        } catch let refusal as UpdateRefusal {
            throw .gate(refusal)
        } catch {
            throw .storeFailed("\(error)")
        }
        let contents: Data
        do {
            contents = try Data(contentsOf: pkg, options: .mappedIfSafe)
        } catch {
            throw .pkg("cannot read \(pkg.path(percentEncoded: false))")
        }
        let digest = sha256Hex(contents)
        let named = try manifest(naming: digest, fetcher: fetcher)
        guard let signature = Data(base64Encoded: named.edSignature),
              sparkleKey.isValidSignature(signature, for: contents)
        else { throw .edSignatureInvalid(build: named.build) }
        let item = GateItem(version: String(named.build), edSignature: named.edSignature, length: UInt64(contents.count))
        let decision = UpdateGate.decide(
            item: item, installed: installed, trusted: selection?.trusted ?? trust.trusted, recovery: keys.recovery, fetcher: fetcher,
            destination: destination)
        let accepted: AcceptedUpdate
        switch decision {
        case .success(let value): accepted = value
        case .failure(let refusal): throw .gate(refusal)
        }
        guard accepted.manifest.pkgSHA256 == digest else { throw .pkgChanged }
        let installation: TrustStore.Installation?
        do {
            if let selection {
                installation = try store.reserve(accepted, selection: selection, own: installed, channel: channel)
            } else {
                try store.savePending(accepted.manifest)
                installation = nil
            }
        } catch let refusal as UpdateRefusal {
            throw .gate(refusal)
        } catch {
            throw .storeFailed("\(error)")
        }
        return Prepared(installed: installed, manifest: accepted.manifest, trust: trust, installation: installation)
    }

    /// After `installer` ran: the app must be the build of `manifest`; its pending manifest becomes the last
    /// accepted one, as at the app's first start.
    public func commitInstalled(_ manifest: ReleaseManifest) -> Result<Trust, HandUpdateRefusal> {
        do {
            return .success(try commit(manifest))
        } catch {
            return .failure(error)
        }
    }

    func commit(_ manifest: ReleaseManifest) throws(HandUpdateRefusal) -> Trust {
        let own = try app.build()
        guard own.build == manifest.build else { throw .notInstalled(expected: manifest.build, installed: own.build) }
        return try trust(own: own, keys: try app.keys())
    }

    func manifest(naming digest: String, fetcher: FileManifestFetcher) throws(HandUpdateRefusal) -> ReleaseManifest {
        let builds: [Int]
        do {
            builds = try fetcher.builds()
        } catch {
            throw .folder("cannot list \(fetcher.folder.path(percentEncoded: false))")
        }
        for build in builds {
            guard case .found(let data) = fetcher.manifest(forBuild: String(build)),
                  let manifest = try? ReleaseManifest(data: data),
                  manifest.pkgSHA256 == digest
            else { continue }
            return manifest
        }
        throw .noManifestForPkg(sha256: digest)
    }

    func checkFolder(_ fetcher: FileManifestFetcher) throws(HandUpdateRefusal) {
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: fetcher.folder.path(percentEncoded: false), isDirectory: &directory),
              directory.boolValue
        else { throw .folder("\(fetcher.folder.path(percentEncoded: false)) is not a folder") }
    }
}
