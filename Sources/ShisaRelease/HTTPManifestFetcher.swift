import Foundation

/// Gets manifests from the folder of the appcast with a short time-out. Sparkle calls the gate synchronously, so
/// this fetcher blocks.
public struct HTTPManifestFetcher: ManifestFetcher, Sendable {
    public let base: URL
    public let timeout: TimeInterval

    /// `feed` is the appcast URL; manifests are in `manifests/` next to it.
    public init(feed: URL, timeout: TimeInterval = 5) {
        base = feed.deletingLastPathComponent().appending(path: "manifests")
        self.timeout = timeout
    }

    public static func buildPath(_ build: String) -> String { "build-\(build).json" }

    public func manifest(forBuild build: String) -> FetchResult {
        guard Int(build) != nil else { return .failed("build \(build) is not an integer") }
        return get(base.appending(path: Self.buildPath(build)))
    }

    public func manifest(forHash hash: String) -> FetchResult {
        guard isSHA256Hex(hash) else { return .failed("\(hash) is not a SHA-256 hash") }
        return get(base.appending(path: "\(hash).json"))
    }

    private final class Box: @unchecked Sendable {
        var result: FetchResult = .failed("no response")
    }

    private func get(_ url: URL) -> FetchResult {
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: timeout)
        let session = URLSession(configuration: .ephemeral)
        session.dataTask(with: request) { data, response, error in
            if let error {
                box.result = .failed(error.localizedDescription)
            } else if let status = (response as? HTTPURLResponse)?.statusCode {
                switch status {
                case 200: box.result = .found(data ?? Data())
                case 404: box.result = .notFound
                default: box.result = .failed("HTTP \(status)")
                }
            }
            done.signal()
        }.resume()
        if done.wait(timeout: .now() + timeout + 1) == .timedOut {
            session.invalidateAndCancel()
            return .failed("time-out after \(Int(timeout)) s")
        }
        session.finishTasksAndInvalidate()
        return box.result
    }
}
