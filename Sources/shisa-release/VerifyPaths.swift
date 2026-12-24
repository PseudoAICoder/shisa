import ArgumentParser
import Foundation
import ShisaRelease

struct VerifyPaths: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Run the update gate from each signed ancestor to the new release.")

    @Option(help: "Built-in manifest keys.") var keys: String
    @Option(help: "Folder of signed manifests.") var manifests: String
    @Option(help: "Build advertised by the signed appcast. Repeat for every item.") var item: [Int]

    func run() throws {
        let builtIn = try BuiltInKeys.load(fileURL(keys))
        let folder = fileURL(manifests)
        let fetcher = FileManifestFetcher(folder: folder)
        let candidates = try item.map { build -> ReleaseManifest in
            let data = try Data(contentsOf: folder.appending(path: "build-\(build).json"))
            return try ReleaseManifest(data: data)
        }
        guard let latest = candidates.max(by: { $0.build < $1.build }), let channel = latest.channel,
              let identity = latest.feedID else { throw ToolError("missing signed channel") }
        let destination = try ReleaseFeed(channel: channel, identity: identity, allowHTTP: true)
        let items = candidates.map { GateItem(version: String($0.build), edSignature: $0.edSignature, length: UInt64($0.pkgSize)) }
        let paths = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        var checked = Set<String>()
        for path in paths where path.lastPathComponent.count == 69 {
            var base = try ReleaseManifest(data: Data(contentsOf: path))
            try base.verifyAnchored(own: builtIn.manifest)
            while base.build < latest.build, checked.insert(base.hash).inserted {
                let installed = InstalledBuild(build: base.build, epoch: base.epoch)
                let trusted = TrustedManifest(hash: base.hash, build: base.build, keys: builtIn.manifest)
                let choice = UpdateGate.choose(items: items, installed: installed) { item in
                    UpdateGate.decide(item: item, installed: installed, trusted: trusted, recovery: builtIn.recovery,
                                      fetcher: fetcher, destination: destination)
                }
                switch choice {
                case .accepted(_, let accepted, _):
                    base = accepted.manifest
                case .refused(_, let reason, _):
                    throw ToolError("update from \(base.build) refused: \(reason)")
                case .nothing:
                    throw ToolError("no compatible package from \(base.build) to \(latest.build)")
                }
            }
        }
    }
}
