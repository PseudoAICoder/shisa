import Foundation
import Testing

@Suite struct BuildEpochTests {
    private static let helper = PkgScripts.repository
        .appending(path: "tools/build/helpers/security-epoch.sh").path(percentEncoded: false)

    private func run(_ command: String, _ arguments: String...) throws -> (Int32, String) {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = ["-c", ". \"$0\"; " + command, Self.helper] + arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines))
    }

    @Test func releasesKeepTheImmediatePreviousEpoch() throws {
        for (epoch, previous) in [("1", ""), ("2", "1"), ("7", "6")] {
            #expect(try run(#"release_epoch_error "$1" "$2""#, epoch, previous).1.isEmpty)
        }
        for (epoch, previous) in [("2", ""), ("3", "1"), ("1", "0"), ("", ""), ("01", ""), ("9223372036854775808", "")] {
            #expect(try !run(#"release_epoch_error "$1" "$2""#, epoch, previous).1.isEmpty)
        }
    }

    @Test func onlyDevelopmentBuildsCanOverrideTheReleaseEpoch() throws {
        let check = #"build_flavor="$1"; SHISA_EPOCH="$2"; SHISA_PREVIOUS_EPOCH="$3"; load_security_epoch && printf '%s|%s|%s' "$epoch" "$previous_epoch" "$debug_daemon_entitlements""#
        #expect(try run(check, "debug", "2", "1").1 == "2|1|ShisaDaemonEpochChange")
        #expect(try run(check, "debug", "2", "").1 == "2||ShisaDaemon")
        #expect(try run(check, "debug", "3", "1").0 == 64)
        #expect(try run(check, "release", "2", "1").0 == 64)
    }

    @Test func packagingChecksBothBuiltEpochsAndThePreviousEpoch() throws {
        let home = try TempHome()
        let app = home.url.appending(path: "Shisa.app")
        let contents = app.appending(path: "Contents")
        let daemon = contents.appending(path: "Helpers/ShisaDaemon.app/Contents")
        try FileManager.default.createDirectory(at: daemon, withIntermediateDirectories: true)
        let appInfo = contents.appending(path: "Info.plist")
        let daemonInfo = daemon.appending(path: "Info.plist")
        func write(_ values: [String: String], to url: URL) throws {
            try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0).write(to: url)
        }
        try write(["ShisaSecurityEpoch": "2"], to: appInfo)
        let check = #"epoch=2; previous_epoch=1; verify_built_epoch "$1""#
        for (current, previous, passes) in [("2", "1", true), ("1", "1", false), ("2", "", false)] {
            try write(["ShisaSecurityEpoch": current, "ShisaPreviousSecurityEpoch": previous], to: daemonInfo)
            let result = try run(check, app.path)
            #expect((result.0 == 0) == passes)
        }
        try write(["ShisaSecurityEpoch": "1"], to: appInfo)
        #expect(try run(check, app.path).0 != 0)
    }
}
