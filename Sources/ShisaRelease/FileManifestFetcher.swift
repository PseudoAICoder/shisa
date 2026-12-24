import Foundation

/// Gets manifests from a local folder with the layout of the host's `manifests/`: `build-<build>.json` and
/// `<sha256>.json` (install spec 12.8). `scripts/release.sh` writes this folder in its feed folder.
public struct FileManifestFetcher: ManifestFetcher, Sendable {
    public let folder: URL

    public init(folder: URL) {
        self.folder = folder
    }

    public func manifest(forBuild build: String) -> FetchResult {
        guard Int(build) != nil else { return .failed("build \(build) is not an integer") }
        return read(folder.appending(path: HTTPManifestFetcher.buildPath(build)))
    }

    public func manifest(forHash hash: String) -> FetchResult {
        guard isSHA256Hex(hash) else { return .failed("\(hash) is not a SHA-256 hash") }
        return read(folder.appending(path: "\(hash).json"))
    }

    /// The builds that have a `build-<build>.json` file, highest first.
    public func builds() throws -> [Int] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))
            .compactMap { name -> Int? in
                guard name.hasPrefix("build-"), name.hasSuffix(".json") else { return nil }
                return Int(name.dropFirst("build-".count).dropLast(".json".count))
            }
            .sorted(by: >)
    }

    private func read(_ url: URL) -> FetchResult {
        let path = url.path(percentEncoded: false)
        guard FileManager.default.fileExists(atPath: path) else { return .notFound }
        do {
            return .found(try Data(contentsOf: url))
        } catch {
            return .failed("cannot read \(path): \(error.localizedDescription)")
        }
    }
}
