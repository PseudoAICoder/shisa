import Darwin
import Foundation
import ShisaCore
@testable import ShisaDaemonKit
import Testing

@Suite struct MemoryStartupTests {
    @Test func daemonDisablesBothCoreLimitsBeforeItChecksHome() async throws {
        let result = try await #require(processExitsWith: .exitCode(1), observing: [\.standardErrorContent]) {
            var core = rlimit()
            guard getrlimit(RLIMIT_CORE, &core) == 0 else { exit(2) }
            core.rlim_cur = min(core.rlim_max, 1 << 20)
            guard setrlimit(RLIMIT_CORE, &core) == 0, unsetenv("HOME") == 0 else { exit(2) }

            let status = Daemon.run()

            guard getrlimit(RLIMIT_CORE, &core) == 0, core.rlim_cur == 0, core.rlim_max == 0 else { exit(2) }
            exit(status)
        }
        #expect(String(decoding: result.standardErrorContent, as: UTF8.self).contains("HOME must be an absolute path"))
    }

    @Test func daemonStopsWhenOnlyTheTestPageCanBeLocked() async throws {
        let result = try await #require(processExitsWith: .exitCode(1), observing: [\.standardErrorContent]) {
            let page = rlim_t(getpagesize())
            var memlock = rlimit(rlim_cur: page, rlim_max: page)
            guard setrlimit(RLIMIT_MEMLOCK, &memlock) == 0, unsetenv("HOME") == 0 else { exit(2) }
            exit(Daemon.run())
        }
        let diagnostics = String(decoding: result.standardErrorContent, as: UTF8.self)
        #expect(diagnostics.contains("cannot lock memory for control connections"))
        #expect(!diagnostics.contains("HOME"))
    }

    @Test func daemonStopsWhenItCannotLockOnePage() async throws {
        let result = try await #require(processExitsWith: .exitCode(1), observing: [\.standardErrorContent]) {
            var memlock = rlimit(rlim_cur: 0, rlim_max: 0)
            guard setrlimit(RLIMIT_MEMLOCK, &memlock) == 0, unsetenv("HOME") == 0 else { exit(2) }
            exit(Daemon.run())
        }
        let diagnostics = String(decoding: result.standardErrorContent, as: UTF8.self)
        #expect(diagnostics.contains("cannot lock memory for the vault"))
        #expect(!diagnostics.contains("HOME"))
    }
}

extension MemoryStartupTests {
    @Test func abruptExitWithLiveGrantAndFreshStartup() async throws {
        let killed = try await #require(processExitsWith: .signal(SIGKILL),
                                        observing: [\.standardOutputContent, \.standardErrorContent]) {
            try MemoryStartup.prepare()
            var marker = Data("synthetic-shisa-crash-marker".utf8)
            let bytes = try SecureBytes(consuming: &marker)
            let table = GrantTable()
            table.add(fileID: "fixture", plaintext: bytes, source: .open, expiry: .at(Date().addingTimeInterval(60)))
            guard table.liveGrant("fixture") === bytes else { exit(2) }
            withExtendedLifetime(table) {
                guard raise(SIGKILL) == 0 else { exit(3) }
                sleep(1)
                exit(4)
            }
        }
        let log = killed.standardOutputContent + killed.standardErrorContent
        #expect(!String(decoding: log, as: UTF8.self).contains("synthetic-shisa-crash-marker"))
        _ = try await #require(processExitsWith: .exitCode(0)) {
            try MemoryStartup.prepare()
            guard GrantTable().liveGrant("fixture") == nil else { exit(2) }
            exit(0)
        }
    }
}
