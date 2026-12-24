import ArgumentParser
import Foundation
import ShisaRelease

@main
struct ShisaReleaseTool: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "shisa-release",
        abstract: "Release manifest keys and manifests (install spec 12.2, 12.4, 12.5). Runs only on the release Mac.",
        subcommands: [
            CreateKeys.self, CreateRecoveryKey.self, ExportKeys.self, SignManifest.self, SignNextKeys.self,
            Verify.self, VerifyPaths.self, Hash.self, WriteAppcast.self,
        ])
}

func fileURL(_ path: String) -> URL { URL(fileURLWithPath: path) }

struct CreateKeys: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Make the manifest key: ML-DSA-87 and P-256, both in the Secure Enclave with .userPresence.")

    @Option(help: "Folder for the key blobs and manifest-public-keys.json. Must not hold a key yet.")
    var dir: String

    @Flag(help: "Test only: software keys in a 0600 file, no Secure Enclave, no Touch ID.")
    var softwareTestKey = false

    func run() throws {
        let folder = fileURL(dir)
        for name in [SecureEnclaveHybridKey.fileName, KeyFolder.softwareFileName, KeyFolder.publicFileName]
        where FileManager.default.fileExists(atPath: folder.appending(path: name).path) {
            throw ToolError("\(folder.appending(path: name).path) exists; a manifest key is never replaced by this command")
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let publicKeys: ManifestPublicKeys
        if softwareTestKey {
            let key = try SoftwareHybridKey()
            try writePrivate(key.privateFile, to: folder.appending(path: KeyFolder.softwareFileName))
            publicKeys = key.publicKeys
        } else {
            let key = try SecureEnclaveHybridKey.create(userPresence: true)
            try writePrivate(key.file, to: folder.appending(path: SecureEnclaveHybridKey.fileName))
            publicKeys = key.publicKeys
        }
        try writePublicKeys(publicKeys, to: folder.appending(path: KeyFolder.publicFileName))
        print("manifest key \(publicKeys.fingerprint) made (\(softwareTestKey ? "software, test only" : "Secure Enclave, .userPresence"))")
        print("public keys: \(folder.appending(path: KeyFolder.publicFileName).path)")
    }
}

struct CreateRecoveryKey: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Make the offline manifest recovery key. Its only use is to sign next_keys.",
        discussion: """
            The private key goes to --out (mode 0600, never printed). Move that file into the password manager \
            and delete it from the disk. The public key goes to --public-out and is built into the app.
            """)

    @Option(help: "New file for the private recovery key.")
    var out: String

    @Option(help: "New file for the public recovery key.")
    var publicOut: String

    func run() throws {
        let key = try SoftwareHybridKey()
        try writePrivate(key.privateFile, to: fileURL(out))
        try writePublicKeys(key.publicKeys, to: fileURL(publicOut))
        print("manifest recovery key \(key.publicKeys.fingerprint) made")
        print("private key file: \(out) -- move it into the password manager, then delete it from this disk")
        print("public key: \(publicOut)")
    }
}

struct ExportKeys: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Write the manifest-keys.json that the app builds in (manifest key and recovery key).")

    @Option(help: "manifest-public-keys.json of the manifest key.")
    var manifestPublic: String

    @Option(help: "Public file of the recovery key.")
    var recoveryPublic: String

    @Flag(help: "Mark the file as a placeholder (no private keys exist); the app then keeps update checks off.")
    var placeholder = false

    @Option(help: "Output file.")
    var out: String

    func run() throws {
        let keys = BuiltInKeys(
            manifest: try readPublicKeys(fileURL(manifestPublic)), recovery: try readPublicKeys(fileURL(recoveryPublic)),
            placeholder: placeholder ? true : nil)
        try keys.encoded().write(to: fileURL(out), options: .atomic)
        print("\(out): manifest key \(keys.manifest.fingerprint), recovery key \(keys.recovery.fingerprint)")
    }
}

struct SignManifest: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Make and sign a release manifest (Touch ID for a Secure Enclave key). Prints its hash.")

    @Option(help: "Folder of the manifest key.") var key: String
    @Option(help: "The pkg of the release.") var pkg: String
    @Option(help: "CFBundleShortVersionString.") var version: String
    @Option(help: "CFBundleVersion, equal to sparkle:version.") var build: Int
    @Option(help: "ShisaSecurityEpoch of the build.") var epoch: Int
    @Option(help: "Lowest installed epoch that can install this build (default: --epoch).") var minEpoch: Int?
    @Option(help: "Sparkle EdDSA signature of the pkg (sign_update -p).") var edSignature: String
    @Option(help: "Hash of the first parent, or none for the first manifest.") var prev: String
    @Option(help: "Hash of an additional parent for a merge. Repeat for each additional parent.") var mergeParent: [String] = []
    @Option(help: "A next_keys file from sign-next-keys.") var nextKeys: String?
    @Option(help: "Channel of the signed app (production or staging).") var channel: String?
    @Option(name: .customLong("feed-id"), help: "Exact appcast URL built into the signed app.") var feedID: String?
    @Option(help: "Release time, ISO 8601 (default: now).") var released: String?
    @Option(help: "Output file.") var out: String

    func validate() throws {
        if let channel {
            guard ReleaseChannel(rawValue: channel) != nil, let feedID,
                  let url = URLComponents(string: feedID), ["https", "http"].contains(url.scheme),
                  url.host != nil, url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
                  feedID.hasSuffix("/appcast.xml") else {
                throw ValidationError("give a valid channel and its exact --feed-id URL")
            }
        } else if feedID != nil {
            throw ValidationError("--feed-id requires --channel")
        }
        if !mergeParent.isEmpty, prev == "none" {
            throw ValidationError("a merge requires the hash of the first parent in --prev")
        }
    }

    func run() throws {
        let pkgURL = fileURL(pkg)
        guard let size = (try FileManager.default.attributesOfItem(atPath: pkgURL.path)[.size] as? NSNumber)?.intValue else {
            throw ToolError("cannot read the size of \(pkg)")
        }
        let next = try nextKeys.map { try nextKeysFile(fileURL($0)) }
        let unsigned = ReleaseManifest.Unsigned(
            version: version, build: build, epoch: epoch, minEpoch: minEpoch ?? epoch,
            pkgSHA256: try sha256Hex(fileAt: pkgURL), pkgSize: size, edSignature: edSignature,
            released: released ?? ISO8601DateFormatter().string(from: Date()),
            parents: prev == "none" ? [] : [prev] + mergeParent, nextKeys: next,
            channel: channel.flatMap(ReleaseChannel.init(rawValue:)), feedID: feedID)
        let signer = try KeyFolder.signer(in: fileURL(key), reason: "sign the Shisa release manifest for build \(build)")
        let manifest = try unsigned.signed(by: signer)
        try manifest.verifySignatures(next?.keys ?? signer.publicKeys)
        try manifest.canonical.write(to: fileURL(out), options: .withoutOverwriting)
        print(manifest.hash)
    }
}

func nextKeysFile(_ url: URL) throws -> NextKeys {
    guard let data = try? Data(contentsOf: url) else { throw ToolError("cannot read \(url.path)") }
    return try NextKeys(json: try CanonicalJSON.parse(data))
}

struct SignNextKeys: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Sign next_keys: announce a new manifest key, with the current manifest key or the recovery key.")

    @Option(help: "manifest-public-keys.json of the new manifest key.") var newPublic: String
    @Option(help: "Folder of the current manifest key (signer current).") var currentKey: String?
    @Option(help: "Private recovery key file from the password manager (signer recovery).") var recoveryKey: String?
    @Option(help: "Output file.") var out: String

    func validate() throws {
        guard (currentKey == nil) != (recoveryKey == nil) else {
            throw ValidationError("give exactly one of --current-key and --recovery-key")
        }
    }

    func run() throws {
        let newKeys = try readPublicKeys(fileURL(newPublic))
        let next: NextKeys
        if let currentKey {
            let signer = try KeyFolder.signer(in: fileURL(currentKey), reason: "announce Shisa manifest key \(newKeys.fingerprint)")
            next = try NextKeys.sign(keys: newKeys, as: .current, with: signer)
        } else if let recoveryKey {
            guard let data = try? Data(contentsOf: fileURL(recoveryKey)) else { throw ToolError("cannot read \(recoveryKey)") }
            next = try NextKeys.sign(keys: newKeys, as: .recovery, with: try SoftwareHybridKey(privateFile: data))
        } else {
            throw ToolError("no signer")
        }
        try CanonicalJSON.encode(next.json).write(to: fileURL(out), options: .withoutOverwriting)
        print("next_keys for \(newKeys.fingerprint), signed by the \(next.signer.rawValue) key: \(out)")
    }
}

struct Verify: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Check a manifest with the keys built into an app (manifest-keys.json), and optionally a pkg.")

    @Option(help: "manifest-keys.json (BuiltInKeys format).") var keys: String
    @Option(help: "Manifest file.") var manifest: String
    @Option(help: "The pkg that the manifest names.") var pkg: String?
    @Option(help: "Public keys of the key before next_keys (to check a next_keys signed by the current key).")
    var previousPublic: String?

    func run() throws {
        let builtIn = try BuiltInKeys.load(fileURL(keys))
        guard let data = try? Data(contentsOf: fileURL(manifest)) else { throw ToolError("cannot read \(manifest)") }
        let parsed = try ReleaseManifest(data: data)
        try parsed.verifyAnchored(own: builtIn.manifest)
        if let next = parsed.nextKeys {
            switch (next.signer, previousPublic) {
            case (.recovery, _):
                try next.verify(current: builtIn.manifest, recovery: builtIn.recovery)
            case (.current, let previous?):
                try next.verify(current: try readPublicKeys(fileURL(previous)), recovery: builtIn.recovery)
            case (.current, nil):
                print("next_keys is signed by the key before it; give --previous-public to check that signature")
            }
        }
        if let pkg {
            let digest = try sha256Hex(fileAt: fileURL(pkg))
            guard digest == parsed.pkgSHA256 else { throw ToolError("pkg sha256 \(digest) differs from \(parsed.pkgSHA256)") }
        }
        print("ok build \(parsed.build) epoch \(parsed.epoch) hash \(parsed.hash)")
    }
}

struct Hash: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Print the hash of a manifest for use as a parent.")

    @Option(help: "Manifest file.") var manifest: String

    func run() throws {
        guard let data = try? Data(contentsOf: fileURL(manifest)) else { throw ToolError("cannot read \(manifest)") }
        print(try ReleaseManifest(data: data).hash)
    }
}

struct WriteAppcast: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "appcast",
        abstract: "Write an unsigned appcast with pkg items; sign it afterwards with Sparkle's sign_update.")

    @Option(help: "Channel title.") var title: String
    @Option(
        name: .customLong("item"),
        help: "build,version,url,pkg path,EdDSA signature (repeat for each item).")
    var items: [String]
    @Option(help: "Output file.") var out: String

    func run() throws {
        let parsed = try items.map { spec -> Appcast.Item in
            let parts = spec.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 5, let build = Int(parts[0]), let url = URL(string: parts[2]) else {
                throw ToolError("item \(spec) is not build,version,url,pkg,signature")
            }
            guard let size = (try FileManager.default.attributesOfItem(atPath: parts[3])[.size] as? NSNumber)?.uint64Value else {
                throw ToolError("cannot read the size of \(parts[3])")
            }
            return Appcast.Item(build: build, version: parts[1], url: url, length: size, edSignature: parts[4], published: Date())
        }
        try Data(Appcast(title: title, items: parsed).xml.utf8).write(to: fileURL(out), options: .atomic)
        print(out)
    }
}
