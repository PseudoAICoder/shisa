import Foundation
import ShisaCore
import Testing
@testable import ShisaClient

@Suite struct AuditReaderTests {
    let fixture: ClientFixture
    let log: AuditLog

    init() throws {
        fixture = try ClientFixture()
        log = AuditLog(url: fixture.paths.auditLog)
        log.record(.prompt, file: "~/.aws/credentials")
        log.record(.approved, file: "~/.aws/credentials", ["seconds": .number(60)])
        log.record(.denied, file: "~/.netrc", ["result": .string("canceled")])
        log.record(.denied, file: "~/.netrc", ["result": .string("failed")])
        log.record(.timeout, file: "~/.aws/config")
        log.record(.lock)
    }

    func events(_ filter: AuditFilter, count: Int = 20) -> [String?] {
        fixture.client(FakeDaemon()).log(count: count, filter: filter).map(\.event)
    }

    @Test func filtersByFileFolderAndResult() {
        #expect(events(AuditFilter()).count == 6)
        #expect(events(AuditFilter(file: "~/.aws/credentials")) == ["prompt", "approved"])
        #expect(events(AuditFilter(file: "~/.aws")) == ["prompt", "approved", "timeout"])
        #expect(events(AuditFilter(file: "~/.aw")).isEmpty)
        #expect(events(AuditFilter(result: .approved)) == ["approved"])
        #expect(events(AuditFilter(result: .refused)) == ["denied", "timeout"])
        #expect(events(AuditFilter(result: .failed)) == ["denied"])
        #expect(events(AuditFilter(file: "~/.netrc", result: .refused)) == ["denied"])
    }

    @Test func theCountIsOfTheLinesThatTheFilterAccepts() {
        #expect(events(AuditFilter(), count: 1) == ["lock"])
        #expect(events(AuditFilter(file: "~/.aws"), count: 2) == ["approved", "timeout"])
        #expect(events(AuditFilter(), count: 0).isEmpty)
    }

    @Test func theFilterTakesAPathAsAPersonTypesIt() {
        let client = fixture.client(FakeDaemon())
        for path in ["~/.aws", "~/.aws/", fixture.home.appending(path: ".aws").path(percentEncoded: false)] {
            #expect(client.auditFilter(file: client.url(path)) == AuditFilter(file: "~/.aws"), "\(path)")
        }
        #expect(client.auditFilter() == AuditFilter())
    }

    @Test func aFollowerShowsOnlyWhatTheFilterAccepts() {
        var follower = fixture.client(FakeDaemon()).followLog(filter: AuditFilter(file: "~/.aws", result: .refused))
        log.record(.denied, file: "~/.netrc")
        log.record(.approved, file: "~/.aws/config")
        log.record(.timeout, file: "~/.aws/config")
        #expect(follower.next().map(\.event) == ["timeout"])
    }

    @Test func anEntryHasItsTimeAndItsLine() throws {
        let entry = try #require(fixture.client(FakeDaemon()).log(count: 20).first)
        #expect(abs(try #require(entry.time).timeIntervalSinceNow) < 60)
        #expect(entry.line.contains("prompt") && entry.line.hasSuffix("~/.aws/credentials"))
        let broken = AuditEntry(line: Data("not json".utf8))
        #expect(broken.event == nil && broken.line == "not json")
    }

    @Test func aFollowerGetsOnlyNewLinesAlsoAfterARotation() throws {
        var follower = fixture.client(FakeDaemon()).followLog()
        #expect(follower.next().isEmpty)
        log.record(.lock)
        #expect(follower.next().map(\.event) == ["lock"])
        #expect(follower.next().isEmpty)
        try FileManager.default.removeItem(at: fixture.paths.auditLog)
        log.record(.daemonStart)
        #expect(follower.next().map(\.event) == ["daemon_start"])
    }

    @Test func aFollowerStartsAtTheBeginningOfALargerReplacementLog() throws {
        let url = fixture.paths.auditLog
        var follower = fixture.client(FakeDaemon()).followLog()
        let size = try Data(contentsOf: url).count
        let previous = url.appendingPathExtension("previous")
        try FileManager.default.moveItem(at: url, to: previous)
        let entries = Data((#"{"event":"volume_mount"}"# + "\n" + String(repeating: "\n", count: size)).utf8)
        try entries.write(to: url)

        #expect(follower.next().map(\.event) == ["volume_mount"])
        #expect(follower.next().isEmpty)
    }

    @Test func aFollowerReadsEventsWrittenBeforeAndBetweenRotations() throws {
        let url = fixture.paths.auditLog
        var follower = fixture.client(FakeDaemon()).followLog()
        log.record(.volumeMount)
        try FileManager.default.moveItem(at: url, to: AuditLog.generation(2, of: url))
        log.record(.moduleTurnedOn)
        try FileManager.default.moveItem(at: url, to: AuditLog.generation(1, of: url))
        log.record(.openServed)

        #expect(follower.next().map(\.event) == ["volume_mount", "module_turned_on", "open_served"])
        #expect(follower.next().isEmpty)
    }

    @Test(arguments: [(RuntimeCheck.Outcome.doNotMount, AuditResult.failed as AuditResult?), (.exit, .failed), (.warn, nil), (.pass, nil)])
    func aCheckThatKeepsTheVaultClosedIsAFailure(outcome: RuntimeCheck.Outcome, result: AuditResult?) {
        #expect(AuditEntry.result(of: .runtimeCheck, detail: nil, outcome: outcome.auditName) == result)
    }
}
