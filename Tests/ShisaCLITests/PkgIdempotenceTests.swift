import Foundation
import Testing

@Suite struct PkgIdempotenceTests {
    @Test func retryKeepsCorrectLinksAndAnUnchangedLauncher() throws {
        let mac = try PkgMac()
        #expect(try mac.install(.earlier, manifest: false).status == 0)
        let paths = ["bin/shisa-debug", "man/shisa-debug.1", PkgMac.launcher]
        let attributes: (String) throws -> NSDictionary = { path in
            try FileManager.default.attributesOfItem(atPath: mac.path(path)) as NSDictionary
        }
        let inodes = try paths.map { try #require(try attributes($0)[FileAttributeKey.systemFileNumber] as? NSNumber) }
        let run = try mac.install(.earlier)
        #expect(run.status == 0, "\(run.output)")
        #expect(run.output.contains("launcher unchanged"))
        for (path, inode) in zip(paths, inodes) {
            #expect(try attributes(path)[FileAttributeKey.systemFileNumber] as? NSNumber == inode)
        }
        let date = try #require(try attributes(PkgMac.installed)[FileAttributeKey.modificationDate] as? Date)
        #expect(date.timeIntervalSince1970 == 1_577_836_800)
    }

    @Test func retryReplacesAWrongLinkAndClearsAnInterruptedReplacement() throws {
        let mac = try PkgMac()
        #expect(try mac.install(.earlier, manifest: false).status == 0)
        let link = "bin/shisa-debug"
        let scratch = "bin/.shisa-shisa-debug.new"
        let target = mac.path(PkgMac.installed + "/Contents/Helpers/shisa")
        try FileManager.default.removeItem(atPath: mac.path(link))
        try FileManager.default.createSymbolicLink(atPath: mac.path(link), withDestinationPath: "/wrong")
        try FileManager.default.createSymbolicLink(atPath: mac.path(scratch), withDestinationPath: target)
        let run = try mac.install(.new)
        #expect(run.status == 0, "\(run.output)")
        #expect(mac.link(link) == target)
        #expect(!mac.exists(scratch))
    }
}
