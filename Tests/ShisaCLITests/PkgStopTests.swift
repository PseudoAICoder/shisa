import Foundation
import Testing

/// Stops the real pkg scripts at each step and then runs them again, as a user does after a power loss.
@Suite struct PkgStopTests {
    static let foreignApps = [PkgMac.launcher, "Applications/Shisa Debug (other).app"]

    /// Runs `body` for a stop at each step, until a run comes to its end with no stop.
    static func eachStop(_ kind: PkgMac.Stop.Kind, minimum: Int, _ body: (PkgMac, PkgMac.Stop) throws -> Void) throws {
        var step = 1
        while true {
            let mac = try PkgMac()
            try body(mac, PkgMac.Stop(step: step, kind: kind))
            guard mac.text("end") == nil else { break }
            step += 1
            try #require(step < 200)
        }
        #expect(step > minimum, "only \(step - 1) steps were found")
    }

    static func files(of versions: [PkgMac.Bundle]) throws -> Set<String> {
        let mac = try PkgMac()
        for (index, version) in versions.enumerated() {
            let run = try mac.install(version, manifest: index > 0)
            try #require(run.status == 0, "\(run.output)")
        }
        return try mac.installedFiles()
    }

    static func isGood(_ version: String?) -> Bool { version == "earlier" || version == "new" }

    static func expectFiles(of mac: PkgMac, _ expected: Set<String>, _ comment: String) throws {
        let files = try mac.installedFiles()
        #expect(files == expected, "\(comment): missing \(expected.subtracting(files).sorted()), extra \(files.subtracting(expected).sorted())")
    }

    static func expectNoLostHold(_ mac: PkgMac, _ comment: String) {
        let marker = mac.exists("Library/Shisa Debug/update-hold.marker")
        let hold = mac.exists("home/Library/Application Support/tech.samma.apps.shisa.debug/update-hold")
        #expect(marker == hold, "\(comment): marker \(marker), hold copy \(hold)")
    }

    @Test(arguments: PkgMac.Script.allCases, PkgMac.Stop.Kind.allCases)
    func afterAStoppedFirstInstallTheSamePkgGivesACompleteInstall(script: PkgMac.Script, kind: PkgMac.Stop.Kind) throws {
        let clean = try Self.files(of: [.new])
        try Self.eachStop(kind, minimum: script == .preinstall ? 2 : 10) { mac, stop in
            _ = try mac.install(.new, manifest: false, stop: stop, in: script)
            guard let command = mac.stoppedAt else { return try mac.write("end", "") }
            let place = "\(script) \(stop): \(command)"
            let wasInPlace = mac.version == "new"
            let run = try mac.install(.new, manifest: false)
            #expect(run.status == (wasInPlace ? 1 : 0), "\(place)\n\(run.output)")
            try Self.expectFiles(of: mac, clean, "\(place)")
            #expect(mac.loaded == [PkgMac.daemon, PkgMac.app], "\(place)")
            Self.expectNoLostHold(mac, place)
        }
    }

    @Test(arguments: PkgMac.Script.allCases, PkgMac.Stop.Kind.allCases)
    func afterAStoppedFirstInstallABadPkgLeavesNothingOrTheGoodVersion(script: PkgMac.Script, kind: PkgMac.Stop.Kind) throws {
        let clean = try Self.files(of: [.new])
        try Self.eachStop(kind, minimum: script == .preinstall ? 2 : 10) { mac, stop in
            _ = try mac.install(.new, manifest: false, stop: stop, in: script)
            guard let command = mac.stoppedAt else { return try mac.write("end", "") }
            let place = "\(script) \(stop): \(command)"
            let wasInPlace = mac.version == "new"
            #expect(try mac.install(.badSignature, manifest: false).status == 1, "\(place)")
            try Self.expectFiles(of: mac, (wasInPlace ? clean : []), "\(place)")
            Self.expectNoLostHold(mac, place)
        }
    }

    @Test(arguments: PkgMac.Script.allCases, PkgMac.Stop.Kind.allCases)
    func afterAStoppedUpdateTheNextUpdateIsComplete(script: PkgMac.Script, kind: PkgMac.Stop.Kind) throws {
        let clean = try Self.files(of: [.earlier, .new])
        for first in [PkgMac.Bundle.new, .badSignature] {
            try Self.eachStop(kind, minimum: script == .preinstall ? 2 : 5) { mac, stop in
                #expect(try mac.install(.earlier, manifest: false).status == 0)
                _ = try mac.install(first, stop: stop, in: script)
                guard let command = mac.stoppedAt else { return try mac.write("end", "") }
                let place = "\(first) \(script) \(stop): \(command)"
                #expect(Self.isGood(mac.version) || Self.isGood(mac.keptVersion), "\(place): no good version is left")
                let run = try mac.install(.new)
                #expect(run.status == 0, "\(place)\n\(run.output)")
                try Self.expectFiles(of: mac, clean, "\(place)")
                #expect(mac.loaded == [PkgMac.daemon, PkgMac.app], "\(place)")
                Self.expectNoLostHold(mac, place)
            }
        }
    }

    @Test(arguments: PkgMac.Script.allCases, PkgMac.Stop.Kind.allCases)
    func afterAStoppedUpdateABadPkgKeepsAGoodVersion(script: PkgMac.Script, kind: PkgMac.Stop.Kind) throws {
        for first in [PkgMac.Bundle.new, .badSignature] {
            var onlyKept = 0
            try Self.eachStop(kind, minimum: script == .preinstall ? 2 : 5) { mac, stop in
                #expect(try mac.install(.earlier, manifest: false).status == 0)
                _ = try mac.install(first, stop: stop, in: script)
                guard let command = mac.stoppedAt else { return try mac.write("end", "") }
                let place = "\(first) \(script) \(stop): \(command)"
                let installed = mac.version
                let isOnlyKept = !Self.isGood(installed)
                #expect(try mac.install(.badSignature).status == 1, "\(place)")
                if isOnlyKept {
                    onlyKept += 1
                    #expect(mac.version == "earlier", "\(place)")
                } else {
                    #expect(mac.version == installed, "\(place)")
                }
                #expect(mac.loaded == [PkgMac.daemon, PkgMac.app], "\(place)")
                Self.expectNoLostHold(mac, place)
            }
            #expect((onlyKept > 0) == (script == .postinstall && first == .new))
        }
    }

    @Test(arguments: PkgMac.Stop.Kind.allCases)
    func aStoppedUninstallCanRunAgain(kind: PkgMac.Stop.Kind) throws {
        try Self.eachStop(kind, minimum: 6) { mac, stop in
            #expect(try mac.install(.new, manifest: false).status == 0)
            try mac.write("receipt", "")
            mac.unregisterDaemon()
            _ = try mac.uninstallRoot(stop: stop)
            guard let command = mac.stoppedAt else { return try mac.write("end", "") }
            if mac.exists(PkgMac.installed) || mac.exists(PkgMac.incoming) {
                let retry = try mac.uninstallRoot()
                #expect(retry.status == 0, "\(stop): \(command)\n\(retry.output)")
            }
            #expect(!mac.exists("Library/Shisa Debug") && !mac.exists("receipt") && !mac.exists("Logs"), "\(stop): \(command)")
            #expect(try FileManager.default.contentsOfDirectory(atPath: mac.path("Applications")).isEmpty, "\(stop): \(command)")
            #expect(mac.link("bin/shisa-debug") == nil && mac.link("man/shisa-debug.1") == nil, "\(stop): \(command)")
        }
    }

    @Test(arguments: PkgMac.Stop.Kind.allCases)
    func afterAStoppedUninstallOnlyAnExistingAppNeedsAManifest(kind: PkgMac.Stop.Kind) throws {
        let clean = try Self.files(of: [.new])
        try Self.eachStop(kind, minimum: 6) { mac, stop in
            #expect(try mac.install(.new, manifest: false).status == 0)
            try mac.write("receipt", "")
            mac.unregisterDaemon()
            _ = try mac.uninstallRoot(stop: stop)
            guard let command = mac.stoppedAt else { return try mac.write("end", "") }
            let installed = mac.exists(PkgMac.installed)
            if installed {
                #expect(try mac.install(.new, manifest: false).status == 1)
                #expect(mac.version == "new")
            }
            let retry = try mac.install(.new, manifest: installed)
            #expect(retry.status == 0, "\(stop): \(command)\n\(retry.output)")
            try Self.expectFiles(of: mac, clean, "\(stop): \(command)")
            #expect(mac.loaded == [PkgMac.daemon, PkgMac.app], "\(stop): \(command)")
        }
    }

    @Test(arguments: PkgMac.Stop.Kind.allCases, [PkgMac.Bundle.new, .badSignature])
    func aStopNeverLosesAnAppOfSomebodyAtTheLauncherPath(kind: PkgMac.Stop.Kind, next: PkgMac.Bundle) throws {
        for uninstalls in [false, true] {
            try Self.eachStop(kind, minimum: 10) { mac, stop in
                try mac.write(PkgMac.launcher + "/Contents/file", "an app of somebody")
                _ = try mac.install(.new, manifest: false, stop: stop)
                guard let command = mac.stoppedAt else { return try mac.write("end", "") }
                if uninstalls {
                    mac.unregisterDaemon()
                    #expect(try mac.uninstallRoot().status == 0)
                } else {
                    _ = try mac.install(next, manifest: false)
                }
                let isKept = Self.foreignApps.contains { mac.text($0 + "/Contents/file") == "an app of somebody" }
                #expect(isKept, "\(stop): \(command), then \(uninstalls ? "uninstall" : next.rawValue)")
            }
        }
    }
}
