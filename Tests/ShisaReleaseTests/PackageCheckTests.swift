import Foundation
import Testing
@testable import ShisaRelease

@Suite struct PackageCheckTests {
    let fixture: Fixture
    let folder: URL
    let app: URL
    let pkg: URL
    let manifestURL: URL

    init() throws {
        fixture = try Fixture()
        folder = FileManager.default.temporaryDirectory.appending(path: "shisa-pkgcheck-\(UUID().uuidString)")
        app = folder.appending(path: "Shisa.app")
        pkg = folder.appending(path: "Shisa-2.pkg")
        manifestURL = folder.appending(path: "pending-manifest.json")
        try FileManager.default.createDirectory(at: app.appending(path: "Contents/Resources"), withIntermediateDirectories: true)
        try Data("pkg 2".utf8).write(to: pkg)
        try writeApp(build: "2", epoch: "1", keys: fixture.builtIn)
    }

    func writeApp(build: String, epoch: String, keys: BuiltInKeys) throws {
        let info: [String: Any] = ["CFBundleVersion": build, "ShisaSecurityEpoch": epoch]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appending(path: "Contents/Info.plist"))
        try keys.encoded().write(to: PackageCheck.keysURL(app: app))
    }

    func check(_ manifest: ReleaseManifest?) throws -> PackageCheckFailure? {
        defer { try? FileManager.default.removeItem(at: folder) }
        if let manifest { try manifest.canonical.write(to: manifestURL) }
        do {
            _ = try PackageCheck.verify(manifest: manifestURL, pkg: pkg, app: app)
            return nil
        } catch {
            return error
        }
    }

    var good: ReleaseManifest { get throws { try fixture.signed(fixture.unsigned(build: 2, prev: nil)) } }

    @Test func acceptsTheMatchingPkgAndApp() throws {
        #expect(try check(good) == nil)
    }

    @Test func signatureFailureExits10() throws {
        let bad = try good.replacingSignature { $0["ecdsa"] = flipByte($0["ecdsa"]) }
        let failure = try check(bad)
        #expect(failure == .signature(.ecdsaInvalid))
        #expect(failure?.exitCode == 10)
    }

    @Test func otherPkgExits11() throws {
        try Data("pkg X".utf8).write(to: pkg)
        let failure = try check(good)
        #expect(failure?.exitCode == 11)
        guard case .pkgDigest = failure else {
            Issue.record("expected a digest failure, got \(String(describing: failure))")
            return
        }
    }

    @Test func otherSizeExits11() throws {
        try Data("pkg 22".utf8).write(to: pkg)
        #expect(try check(good) == .pkgSize(manifest: 5, pkg: 6))
    }

    @Test func otherBuildExits12() throws {
        try writeApp(build: "3", epoch: "1", keys: fixture.builtIn)
        let failure = try check(good)
        #expect(failure == .build(manifest: 2, installed: 3))
        #expect(failure?.exitCode == 12)
    }

    @Test func otherEpochExits13() throws {
        try writeApp(build: "2", epoch: "2", keys: fixture.builtIn)
        let failure = try check(good)
        #expect(failure == .epoch(manifest: 1, installed: 2))
        #expect(failure?.exitCode == 13)
    }

    @Test func missingManifestExits66() throws {
        let failure = try check(nil)
        #expect(failure?.exitCode == 66)
    }

    @Test func malformedManifestExits65() throws {
        try Data("{\"t\":\"x\"}".utf8).write(to: manifestURL)
        let failure = try check(nil)
        #expect(failure == .malformed(.wrongType("x")))
        #expect(failure?.exitCode == 65)
    }

    @Test func placeholderKeysExit78() throws {
        try writeApp(build: "2", epoch: "1", keys: BuiltInKeys(manifest: fixture.key.publicKeys, recovery: fixture.recovery.publicKeys, placeholder: true))
        let failure = try check(good)
        #expect(failure == .keys("placeholder keys"))
        #expect(failure?.exitCode == 78)
    }

    @Test func usageDocumentsEveryExitCode() {
        for code in [0, 10, 11, 12, 13, 64, 65, 66, 78] {
            #expect(PackageCheck.usage.contains("  \(code) "))
        }
    }
}

@Suite struct AppcastTests {
    @Test func writesPkgItemsNewestFirst() throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let appcast = Appcast(title: "Shisa & Co", items: [
            Appcast.Item(build: 1, version: "0.1.0", url: URL(string: "https://h/Shisa-1.pkg")!, length: 10, edSignature: "c2lnMQ==", published: date),
            Appcast.Item(build: 2, version: "0.2.0", url: URL(string: "https://h/Shisa-2.pkg")!, length: 20, edSignature: "c2lnMg==", published: date),
        ])
        let xml = appcast.xml
        #expect(xml.contains("<title>Shisa &amp; Co</title>"))
        let second = try #require(xml.range(of: "<sparkle:version>2</sparkle:version>"))
        let first = try #require(xml.range(of: "<sparkle:version>1</sparkle:version>"))
        #expect(second.lowerBound < first.lowerBound)
        #expect(xml.contains(#"<enclosure url="https://h/Shisa-2.pkg" length="20" type="application/octet-stream" sparkle:installationType="package" sparkle:edSignature="c2lnMg=="/>"#))
        #expect(xml.contains("<pubDate>Fri, 15 Jan 2027 08:00:00 +0000</pubDate>"))
        let parsed = try XMLDocument(xmlString: xml)
        #expect(try parsed.nodes(forXPath: "//item").count == 2)
    }
}
