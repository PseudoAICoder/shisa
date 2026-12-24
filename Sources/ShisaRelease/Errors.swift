import Foundation

public enum ManifestError: Error, Equatable, Sendable, CustomStringConvertible {
    case notJSON
    case unsupportedValue(String)
    case notObject
    case wrongType(String)
    case field(String)
    case signatureBlockMissing
    case mldsaMissing
    case ecdsaMissing
    case mldsaInvalid
    case ecdsaInvalid
    case nextKeys(String)
    case keys(String)

    public var description: String {
        switch self {
        case .notJSON: "manifest is not JSON"
        case .unsupportedValue(let what): "manifest has a value outside the canonical subset: \(what)"
        case .notObject: "manifest is not a JSON object"
        case .wrongType(let type): "manifest type is \(type), expected \(ReleaseManifest.type)"
        case .field(let name): "manifest field \(name) is missing or malformed"
        case .signatureBlockMissing: "signature block missing"
        case .mldsaMissing: "ML-DSA-87 signature missing"
        case .ecdsaMissing: "ECDSA P-256 signature missing"
        case .mldsaInvalid: "ML-DSA-87 signature invalid"
        case .ecdsaInvalid: "ECDSA P-256 signature invalid"
        case .nextKeys(let reason): "next_keys: \(reason)"
        case .keys(let reason): "manifest keys: \(reason)"
        }
    }
}

/// Why the update gate (install spec 12.3) refused an appcast item. The text is shown to the user.
public enum UpdateRefusal: Error, Equatable, Sendable, CustomStringConvertible {
    case notTrustedYet
    case manifestMissing(build: String)
    case manifestUnavailable(build: String, reason: String)
    case manifest(ManifestError)
    case buildDiffersFromItem(manifest: Int, item: String)
    case buildNotHigher(manifest: Int, installed: Int)
    case epochLower(manifest: Int, installed: Int)
    case minEpochAboveInstalled(minEpoch: Int, installed: Int)
    case epochSkipped(manifest: Int, installed: Int)
    case edSignatureDiffers
    case notThisBuild(manifest: Int, own: Int)
    case storeFailed(String)
    case notThisEpoch(manifest: Int, own: Int)
    case sizeDiffers(manifest: Int, item: UInt64)
    case chainManifestMissing(hash: String)
    case chainHashMismatch(hash: String)
    case chainBuildNotLower(hash: String, parent: Int, child: Int)
    case chainEpochInvalid(hash: String, parent: Int, child: Int)
    case chainEnds(steps: Int, lastAccepted: String)
    case chainTooLong(limit: Int)
    case chainLinkInvalid(hash: String, ManifestError)
    case wrongFeed(channel: ReleaseChannel)
    case requestChanged
    case updateInProgress
    case installedTrustChanged

    /// The epoch of the update is too new for this Mac: the gate tries the next older item (12.3).
    public var isEpochTooNew: Bool {
        switch self {
        case .epochSkipped, .minEpochAboveInstalled: true
        default: false
        }
    }

    public var description: String {
        switch self {
        case .notTrustedYet:
            "no trusted release manifest is stored for this build yet"
        case .manifestMissing(let build):
            "the release manifest for build \(build) is missing"
        case .manifestUnavailable(let build, let reason):
            "the release manifest for build \(build) could not be downloaded: \(reason)"
        case .manifest(let error):
            error.description
        case .buildDiffersFromItem(let manifest, let item):
            "manifest build \(manifest) differs from the appcast item version \(item)"
        case .buildNotHigher(let manifest, let installed):
            "manifest build \(manifest) is not higher than the installed build \(installed)"
        case .epochLower(let manifest, let installed):
            "manifest epoch \(manifest) is lower than the installed epoch \(installed)"
        case .minEpochAboveInstalled(let minEpoch, let installed):
            "the update needs epoch \(minEpoch) or higher, the installed epoch is \(installed)"
        case .epochSkipped(let manifest, let installed):
            "manifest epoch \(manifest) skips an epoch change after the installed epoch \(installed); install the release of epoch \(installed + 1) first"
        case .storeFailed(let reason):
            "the update state cannot be written: \(reason)"
        case .notThisBuild(let manifest, let own):
            "the manifest is for build \(manifest), this app is build \(own)"
        case .notThisEpoch(let manifest, let own):
            "the manifest is for epoch \(manifest), this app has epoch \(own)"
        case .edSignatureDiffers:
            "the EdDSA signature in the manifest differs from the appcast item"
        case .sizeDiffers(let manifest, let item):
            "manifest pkg_size \(manifest) differs from the appcast length \(item)"
        case .chainManifestMissing(let hash):
            "chain: manifest \(hash.prefix(12))… not found on the host"
        case .chainHashMismatch(let hash):
            "chain: the host's manifest \(hash.prefix(12))… has another hash"
        case .chainBuildNotLower(let hash, let parent, let child):
            "chain: parent manifest \(hash.prefix(12))… has build \(parent), which must be lower than build \(child)"
        case .chainEpochInvalid(let hash, let parent, let child):
            "chain: parent manifest \(hash.prefix(12))… at epoch \(parent) cannot lead to epoch \(child)"
        case .chainEnds(let steps, let lastAccepted):
            "chain: the path ends after \(steps) step(s) without the last accepted manifest \(lastAccepted.prefix(12))…"
        case .chainTooLong(let limit):
            "chain: longer than \(limit) steps"
        case .chainLinkInvalid(let hash, let error):
            "chain: manifest \(hash.prefix(12))…: \(error.description)"
        case .wrongFeed(let channel):
            "the signed release manifest does not match the approved \(channel.rawValue) feed"
        case .requestChanged:
            "the update channel request changed. Start a new update check"
        case .updateInProgress:
            "another update is in progress. Wait for it to finish"
        case .installedTrustChanged:
            "the installed build does not match the last trusted release. Verify the update before continuing"
        }
    }
}
