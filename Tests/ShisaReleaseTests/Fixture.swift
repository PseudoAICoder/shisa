import Foundation
@testable import ShisaRelease

final class MemoryHost: ManifestFetcher {
    var byBuild: [String: Data] = [:]
    var byHash: [String: Data] = [:]
    var failure: String?
    private(set) var requests: [String] = []

    func manifest(forBuild build: String) -> FetchResult {
        requests.append("build-\(build)")
        if let failure { return .failed(failure) }
        return byBuild[build].map(FetchResult.found) ?? .notFound
    }

    func manifest(forHash hash: String) -> FetchResult {
        requests.append(hash)
        if let failure { return .failed(failure) }
        return byHash[hash].map(FetchResult.found) ?? .notFound
    }

    func publish(_ manifest: ReleaseManifest) {
        byBuild[String(manifest.build)] = manifest.canonical
        byHash[manifest.hash] = manifest.canonical
    }
}

struct Fixture {
    let key: SoftwareHybridKey
    let recovery: SoftwareHybridKey
    let host = MemoryHost()

    init() throws {
        key = try SoftwareHybridKey()
        recovery = try SoftwareHybridKey()
    }

    var builtIn: BuiltInKeys { BuiltInKeys(manifest: key.publicKeys, recovery: recovery.publicKeys) }

    func unsigned(build: Int, epoch: Int = 1, prev: String?, pkg: Data? = nil) -> ReleaseManifest.Unsigned {
        let pkg = pkg ?? Data("pkg \(build)".utf8)
        return ReleaseManifest.Unsigned(
            version: "0.\(build).0", build: build, epoch: epoch, minEpoch: epoch, pkgSHA256: sha256Hex(pkg),
            pkgSize: pkg.count, edSignature: "ed-\(build)", released: "2026-12-1\(build % 10)T00:00:00Z",
            parents: prev.map { [$0] } ?? [])
    }

    func signed(_ unsigned: ReleaseManifest.Unsigned, by signer: HybridSigner? = nil) throws -> ReleaseManifest {
        try unsigned.signed(by: signer ?? key)
    }

    func chain(_ count: Int, epoch: Int = 1) throws -> [ReleaseManifest] {
        var manifests: [ReleaseManifest] = []
        for build in 1...count {
            let manifest = try signed(unsigned(build: build, epoch: epoch, prev: manifests.last?.hash))
            host.publish(manifest)
            manifests.append(manifest)
        }
        return manifests
    }

    func trusted(_ manifest: ReleaseManifest) -> TrustedManifest {
        TrustedManifest(hash: manifest.hash, build: manifest.build, keys: key.publicKeys)
    }

    func item(for manifest: ReleaseManifest) -> GateItem {
        GateItem(version: String(manifest.build), edSignature: manifest.edSignature, length: UInt64(manifest.pkgSize))
    }

    func decide(
        _ item: GateItem, installed: InstalledBuild, trusted: TrustedManifest?
    ) -> Result<AcceptedUpdate, UpdateRefusal> {
        UpdateGate.decide(item: item, installed: installed, trusted: trusted, recovery: recovery.publicKeys, fetcher: host)
    }
}

extension ReleaseManifest {
    func replacing(_ edit: (inout [String: JSONValue]) -> Void) throws -> ReleaseManifest {
        var fields = fields
        edit(&fields)
        return try ReleaseManifest(fields: fields)
    }

    func replacingSignature(_ edit: (inout [String: JSONValue]) -> Void) throws -> ReleaseManifest {
        try replacing { fields in
            var sig = fields["sig"]?.object ?? [:]
            edit(&sig)
            fields["sig"] = .object(sig)
        }
    }
}

func flipByte(_ base64: JSONValue?) -> JSONValue {
    var data = Data(base64Encoded: base64?.string ?? "") ?? Data(count: 16)
    data[data.startIndex + 10] ^= 0x01
    return .string(data.base64EncodedString())
}

extension Result {
    var failure: Failure? {
        if case .failure(let error) = self { error } else { nil }
    }

    var success: Success? {
        if case .success(let value) = self { value } else { nil }
    }
}
