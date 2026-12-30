import CryptoKit
import Darwin
import Foundation
@testable import ShisaCore
import Testing

let sizes = [1, 116, 3389, 1 << 20]

@Suite("integration: the registered Debug app through launchd", .serialized,
       .enabled(if: integrationEnabled, "set SHISA_INTEGRATION=1"), .registeredDebugApp)
struct Integration {}

func read(_ path: String) async -> ReadResult {
    await Harness.blocking { PosixFile.readAll(path) }
}

extension Integration {
    @Suite("shisad and its FSKit module")
    struct DaemonTests {
        func waitForExit(code: String, timeout: TimeInterval = 15) -> Bool {
            Harness.poll(timeout: timeout) { DebugApp.lastExitCode == code }
        }

        @Test func theDaemonRegistersItsModuleWithoutAVault() throws {
            let vault = try TestVault.empty()
            let session = vault.session
            #expect(!FileManager.default.fileExists(atPath: session.paths.databaseFile.path(percentEncoded: false)))
            let existing = try #require(ModuleCopies.copy(of: DebugApp.appPath)?.uuid)
            try ModuleCopies.engageHold()
            defer {
                do { try ModuleCopies.keepOnly(DebugApp.appPath) }
                catch { Issue.record("Cannot restore the registered Debug module: \(error)") }
            }

            let result = try Command.run(ModuleRegistration.pluginkit, ["-r", DebugApp.module], timeout: 60)
            try #require(result.status == 0, Comment(rawValue: result.stderr))
            #expect(Harness.poll(timeout: 60, interval: 500_000) {
                guard let current = ModuleCopies.copy(of: DebugApp.appPath)?.uuid else { return false }
                return current != existing
            })
            #expect(!session.isMounted)
            #expect(!FileManager.default.fileExists(atPath: session.paths.databaseFile.path(percentEncoded: false)))
        }

        @Test func aTestKeyThatIsNotTheVaultsDeviceKeyIsRefused() throws {
            let vault = try TestVault.make(sizes: [116], config: quickConfig(), start: false)
            try SoftwareDeviceKey().rawRepresentation.write(to: vault.keyFile)
            vault.session.restart()
            #expect(waitForExit(code: "1"))
            #expect(DaemonLog.waitFor("does not match the device public keys", since: vault.started), Comment(rawValue: vault.daemonLog))
            #expect(!vault.session.isMounted)
        }

        @Test func refusesAnotherStoreFormat() throws {
            let vault = try TestVault.make(sizes: [116], config: quickConfig(), start: false)
            let connection = try SQLiteConnection(url: vault.paths.databaseFile, mode: .readWrite)
            let value = Data("2".utf8)
            let mac = RowMAC.compute(table: "meta", columns: [.text("format"), .blob(value)], key: try vault.integrityKey)
            try connection.run("UPDATE meta SET v = ?, mac = ? WHERE k = 'format'", [.blob(value), .blob(mac)])
            vault.session.restart()
            #expect(waitForExit(code: "1"))
            #expect(DaemonLog.waitFor("the vault is format 2; this version of shisa reads only formats 3, 4 and 5", since: vault.started), Comment(rawValue: vault.daemonLog))
            #expect(!vault.session.isMounted)
        }

        @Test func refusesAChangedKeysRow() throws {
            let vault = try TestVault.make(sizes: [116], config: quickConfig(), start: false)
            let connection = try SQLiteConnection(url: vault.paths.databaseFile, mode: .readWrite)
            try connection.run("UPDATE keys SET added = added + 1 WHERE role = 'device'")
            vault.session.restart()
            let pid = DebugApp.pid
            #expect(DaemonLog.waitFor("the vault stays closed", since: vault.started), Comment(rawValue: vault.daemonLog))
            #expect(DaemonLog.waitFor("notification: Vault integrity check failed.", since: vault.started), Comment(rawValue: vault.daemonLog))
            #expect(vault.daemonLog.contains("vault integrity"))
            #expect(DebugApp.pid == pid, "the daemon stays up and keeps the vault closed")
            #expect(!vault.session.isMounted)
            let line = vault.audit().first { $0["event"] == .string(AuditEvent.runtimeCheck.rawValue) && $0["outcome"] == .string("do_not_mount") }
            #expect(line?["check"] == .string("vault integrity"))
            let status = try vault.run(["status"])
            #expect(status.stderr.contains("Vault integrity check failed."), "\(status.stderr)")
        }

        @Test func halfATestModeIsRefused() throws {
            let vault = try TestVault.make(sizes: [116], config: quickConfig(), start: false)
            _ = Launchctl.run(["unsetenv", "SHISA_TEST_APPROVE"])
            defer { _ = Launchctl.run(["setenv", "SHISA_TEST_APPROVE", "file:" + vault.session.approvalFile.path(percentEncoded: false)]) }
            vault.session.restart()
            #expect(waitForExit(code: "1"))
            #expect(DaemonLog.waitFor("needs both", since: vault.started), Comment(rawValue: vault.daemonLog))
            #expect(!vault.session.isMounted)
        }

        @Test func refusesAMismatchedDeviceKey() throws {
            let vault = try TestVault.make(sizes: [116], config: quickConfig(), start: false)
            let otherKey = vault.root.appending(path: "other.key")
            try SoftwareDeviceKey().rawRepresentation.write(to: otherKey)
            _ = Launchctl.run(["setenv", "SHISA_TEST_DEVICE_KEY", otherKey.path(percentEncoded: false)])
            defer { _ = Launchctl.run(["setenv", "SHISA_TEST_DEVICE_KEY", vault.keyFile.path(percentEncoded: false)]) }
            vault.session.restart()
            let pid = DebugApp.pid
            #expect(DaemonLog.waitFor("check FAILED: vault integrity", since: vault.started), Comment(rawValue: vault.daemonLog))
            #expect(DebugApp.pid == pid, "missing secret items keep the vault closed; the daemon stays up")
            #expect(!vault.session.isMounted)
        }

        @Test func screenLockEndsWindowGrants() async throws {
            let vault = try TestVault.make(sizes: [116, 3389], config: quickConfig(window: 30))
            try vault.requireServing()
            for file in vault.files {
                #expect(await read(file.path).data == file.content)
            }
            #expect(await read(vault.files[0].path).data == vault.files[0].content)
            #expect(vault.auditCount(.prompt) == 2)

            kill(DebugApp.pid, SIGUSR2)
            let ended = Harness.poll(timeout: 5) {
                vault.audit().filter { $0["event"] == .string("grant_end") && $0["reason"] == .string("screen_lock") }.count == 2
            }
            #expect(ended)
            #expect(DaemonLog.waitFor("screen_lock: ended 2 grants", since: vault.started))

            #expect(await read(vault.files[0].path).data == vault.files[0].content)
            #expect(vault.auditCount(.prompt) == 3, "the next open after a screen lock prompts again")
            #expect(vault.session.isMounted)
        }

        @Test func fskitOpenGivesExactBytesStatAndWindow() async throws {
            let vault = try TestVault.make(sizes: sizes, config: quickConfig(window: 8))
            try vault.requireServing()
            var volume = statfs()
            #expect(statfs(vault.mountPath, &volume) == 0)
            #expect(volume.f_flags & UInt32(MNT_DONTBROWSE) != 0, "the volume is mounted with nobrowse, so Finder does not show it")
            #expect(volume.f_flags & UInt32(MNT_RDONLY) != 0)

            for file in vault.files {
                let result = await read(file.path)
                #expect(result.error == 0, "read \(file.name)")
                #expect(result.data == file.content, "exact bytes for \(file.content.count) B")
            }
            #expect(vault.auditCount(.prompt) == 4)
            #expect(vault.auditCount(.approved) == 4)

            for file in vault.files {
                #expect(await read(file.path).data == file.content)
            }
            #expect(vault.auditCount(.prompt) == 4, "second reads inside the window raise no prompt")

            let small = vault.file(size: 116)
            let info = PosixFile.statResult(small.path).info
            #expect(info?.st_uid == getuid())
            #expect(info.map { $0.st_mode & 0o777 } == 0o600)
            #expect(info?.st_size == 116)
            let directory = PosixFile.statResult(vault.mountPath).info
            #expect(directory.map { $0.st_mode & 0o777 } == 0o700)
            let names = try FileManager.default.contentsOfDirectory(atPath: vault.mountPath)
            #expect(Set(names) == Set([VaultVolume.neverIndexName] + vault.files.map(\.linkID)))
            #expect(PosixFile.readAll(vault.mountPath + "/" + VaultVolume.neverIndexName).data == Data())
        }

        @Test func denialStartsCoolOff() async throws {
            let vault = try TestVault.make(sizes: [116], config: quickConfig(coolOff: 3))
            try vault.setApproval("deny")
            try vault.requireServing()
            let path = vault.files[0].path

            let denied = await read(path)
            #expect(denied.error == EACCES)
            #expect(vault.auditCount(.prompt) == 1)
            #expect(vault.auditCount(.denied) == 1)

            try vault.setApproval("approve")
            let coolingOff = await read(path)
            #expect(coolingOff.error == EACCES)
            #expect(coolingOff.seconds < 1)
            #expect(vault.auditCount(.prompt) == 1, "no prompt during cool-off")
            #expect(vault.auditCount(.cooloffReject) >= 1)

            try await Task.sleep(for: .seconds(3.5))
            #expect(await read(path).data == vault.files[0].content)
            #expect(vault.auditCount(.prompt) == 2)
        }

        @Test func holdTimesOut() async throws {
            let vault = try TestVault.make(sizes: [116], config: quickConfig(hold: 2, coolOff: 30))
            try vault.setApproval("delay:30")
            try vault.requireServing()
            let path = vault.files[0].path

            let result = await read(path)
            #expect(result.error == EACCES)
            #expect(result.seconds >= 1.8 && result.seconds < 5, "held \(result.seconds) s")
            #expect(vault.auditCount(.timeout) == 1)
            let again = await read(path)
            #expect(again.error == EACCES)
            #expect(again.seconds < 1)
            #expect(vault.auditCount(.prompt) == 1)
        }

        @Test func otherRequestsAnswerWhileAPromptIsHeld() async throws {
            let vault = try TestVault.make(sizes: [116, 3389], config: quickConfig(window: 10, hold: 8))
            try vault.setApproval("delay:2")
            try vault.requireServing()
            let a = vault.file(size: 116)
            let b = vault.file(size: 3389)
            let pathA = a.path
            let pathB = b.path

            async let firstA = read(pathA)
            try await Task.sleep(for: .milliseconds(300))
            async let secondA = read(pathA)
            async let readB = read(pathB)
            try await Task.sleep(for: .milliseconds(300))

            let statA = PosixFile.statResult(pathA)
            let statB = PosixFile.statResult(pathB)
            #expect(statA.error == 0 && statA.seconds < 0.5, "stat A took \(statA.seconds) s")
            #expect(statB.error == 0 && statB.seconds < 0.5, "stat B took \(statB.seconds) s")
            let listStart = Date()
            let names = try FileManager.default.contentsOfDirectory(atPath: vault.mountPath)
            #expect(names.count == 3)
            #expect(Date().timeIntervalSince(listStart) < 0.5)
            #expect(vault.auditCount(.prompt) == 1, "only one prompt on screen")

            let (resultA1, resultA2, resultB) = await (firstA, secondA, readB)
            #expect(resultA1.data == a.content)
            #expect(resultA2.data == a.content)
            #expect(resultB.data == b.content)
            #expect(resultA1.seconds >= 1.8 && resultA1.seconds < 4, "A held \(resultA1.seconds) s")
            #expect(resultB.seconds >= 3.2, "B waited for A's prompt, then its own: \(resultB.seconds) s")
            #expect(vault.auditCount(.prompt) == 2, "the second open of A joined its prompt")
        }

        @Test func readAfterExpiryOfAnUnreadRangeIsRefused() async throws {
            let vault = try TestVault.make(sizes: [1 << 20], config: quickConfig(window: 2, coolOff: 30))
            try vault.requireServing()
            let file = vault.files[0]
            let path = file.path

            let outcome = await Harness.blocking { () -> (first: Data?, late: Int32) in
                let fd = open(path, O_RDONLY | O_CLOEXEC)
                guard fd >= 0 else { return (nil, errno) }
                defer { close(fd) }
                var head = [UInt8](repeating: 0, count: 4096)
                let n = pread(fd, &head, head.count, 0)
                let first = n > 0 ? Data(head[0..<n]) : nil
                Thread.sleep(forTimeInterval: 3.5)
                return (first, PosixFile.preadError(fd, at: off_t((1 << 20) - 4096), count: 4096))
            }
            #expect(outcome.first == file.content.prefix(4096))
            #expect(outcome.late == EACCES)
            #expect(vault.audit().contains { $0["event"] == .string("grant_end") && $0["reason"] == .string("expired") })
        }

        @Test func aReadAfterTheGrantEndsFailsOnADescriptorThatIsStillOpen() async throws {
            let vault = try TestVault.make(sizes: [3389], config: quickConfig(window: 60, coolOff: 1))
            try vault.requireServing()
            let file = vault.files[0]
            let fd = open(file.path, O_RDONLY | O_CLOEXEC)
            try #require(fd >= 0, "open: \(errno)")
            defer { close(fd) }
            #expect(PosixFile.preadError(fd, at: 0) == 0)

            let lock = try vault.run(["lock"])
            #expect(lock.status == 0, "\(lock.stderr)")
            #expect(PosixFile.preadError(fd, at: 0) == EACCES, "F2: the grant ended, so the open descriptor reads nothing")
            #expect(PosixFile.preadError(fd, at: 2048) == EACCES)
            #expect(vault.audit().contains { $0["event"] == .string("grant_end") && $0["reason"] == .string("lock") })
        }

        @Test func upgradeWhileAnotherProcessHoldsTheFileRunsTheGate() async throws {
            let content = Data("second-process-content".utf8)
            let vault = try TestVault.make(sizes: [content.count], config: quickConfig(window: 60, coolOff: 1)) { _ in content }
            try vault.requireServing()
            let file = vault.files[0]
            let holder = open(file.path, O_RDONLY | O_CLOEXEC)
            try #require(holder >= 0, "open: \(errno)")
            defer { close(holder) }
            #expect(vault.auditCount(.prompt) == 1)

            let inWindow = try Command.run("/bin/cat", [file.path])
            #expect(inWindow.status == 0, "a second process inside the grant reads at once")
            #expect(inWindow.stdout == String(decoding: content, as: UTF8.self))
            #expect(vault.auditCount(.prompt) == 1)

            #expect(try vault.run(["lock"]).status == 0)
            try vault.setApproval("deny")
            let denied = try Command.run("/bin/cat", [file.path])
            #expect(denied.status != 0)
            #expect(denied.stderr.contains("Permission denied"), "\(denied.stderr)")
            #expect(vault.auditCount(.prompt) == 2, "the open from another process reached the gate as upgrade")
            #expect(vault.auditCount(.denied) == 1)
            #expect(PosixFile.preadError(holder, at: 0) == EACCES, "the first descriptor reads nothing either")

            try vault.setApproval("approve")
            try await Task.sleep(for: .seconds(1.5))
            let approved = try Command.run("/bin/cat", [file.path])
            #expect(approved.status == 0)
            #expect(approved.stdout == String(decoding: content, as: UTF8.self))
            #expect(vault.auditCount(.prompt) == 3)
            #expect(PosixFile.preadError(holder, at: 0) == 0, "the new grant serves the held descriptor again")
        }

        @Test func concurrentReadsStopWhenTheGrantIsLocked() async throws {
            let vault = try TestVault.make(sizes: [3389], config: quickConfig(window: 60))
            try vault.requireServing()
            let fd = open(vault.files[0].path, O_RDONLY | O_CLOEXEC)
            try #require(fd >= 0, "open: \(errno)")
            defer { close(fd) }
            #expect(PosixFile.preadError(fd, at: 0) == 0)

            async let reads = Harness.blocking {
                DispatchQueue.concurrentPerform(iterations: 8) { _ in
                    for _ in 0..<100 {
                        let result = PosixFile.preadError(fd, at: 0)
                        #expect(result == 0 || result == EACCES, "read error: \(result)")
                    }
                }
            }
            let lock = try vault.run(["lock"])
            #expect(lock.status == 0, "\(lock.stderr)")
            await reads
            await Harness.blocking {
                DispatchQueue.concurrentPerform(iterations: 8) { _ in
                    #expect(PosixFile.preadError(fd, at: 0) == EACCES)
                }
            }
        }

        @Test func aModuleCrashIsMountedAgain() async throws {
            let vault = try TestVault.make(sizes: [116], config: quickConfig(window: 60))
            try vault.requireServing()
            let file = vault.files[0]
            #expect(await read(file.path).data == file.content)
            let holder = open(file.path, O_RDONLY | O_CLOEXEC)
            try #require(holder >= 0)
            defer { close(holder) }

            let modules = Harness.debugModuleProcesses()
            try #require(!modules.isEmpty, "no Debug module process runs")
            for pid in modules { kill(pid, SIGKILL) }

            #expect(Harness.poll(timeout: 10) { vault.auditCount(.volumeLost) == 1 }, "audit: \(vault.audit())")
            #expect(PosixFile.preadError(holder, at: 0) != 0, "the old descriptor does not read after the crash")
            #expect(vault.waitUntilServing(timeout: 30), "the daemon mounts again")
            #expect(Harness.poll(timeout: 5) {
                vault.audit().last { $0["event"] == .string(AuditEvent.volumeMount.rawValue) }?["again"] == .bool(true)
            }, "audit: \(vault.audit())")
            #expect(await read(file.path).data == file.content)
            #expect(Harness.debugModuleProcesses().allSatisfy { !modules.contains($0) })
        }

        @Test func writesAreRefused() async throws {
            let vault = try TestVault.make(sizes: [116], config: quickConfig())
            try vault.requireServing()
            let inMount = vault.mountedPath(vault.files[0])
            let directory = (inMount as NSString).deletingLastPathComponent

            #expect(PosixFile.openError(inMount, flags: O_WRONLY) == EROFS)
            #expect(PosixFile.openError(inMount, flags: O_RDWR) == EROFS)
            #expect(PosixFile.openError(directory + "/new", flags: O_WRONLY | O_CREAT) == EROFS)
            #expect(unlink(inMount) == -1 && errno == EROFS)
            #expect(rename(inMount, directory + "/renamed") == -1 && errno == EROFS)
            #expect(mkdir(directory + "/sub", 0o700) == -1 && errno == EROFS)
            #expect(chmod(inMount, 0o644) == -1 && errno == EROFS)
            #expect(setxattr(inMount, "user.test", "x", 1, 0, 0) == -1 && errno == EROFS)
            #expect(getxattr(inMount, "user.test", nil, 0, 0, 0) == -1 && errno == ENOATTR)
            #expect(vault.auditCount(.prompt) == 0, "refused writes never prompt")
        }

        @Test func stopRestartAndStaleMount() async throws {
            let marker = "synthetic-vault-content-\(UUID().uuidString)"
            let content = Data(marker.utf8)
            let vault = try TestVault.make(sizes: [content.count], config: quickConfig()) { _ in content }
            try vault.requireServing()
            let file = vault.files[0]
            #expect(await read(file.path).data == file.content)

            let holder = open(file.path, O_RDONLY | O_CLOEXEC)
            #expect(holder >= 0, "a client keeps the file open across the stop")
            defer { if holder >= 0 { close(holder) } }
            vault.session.bootOut()
            #expect(PosixFile.preadError(holder, at: 5, count: 1) != 0, "the held handle no longer reads after the stop")
            #expect(!vault.session.isMounted)
            #expect(PosixFile.readAll(file.path).error == ENOENT)
            #expect(vault.audit().contains { $0["event"] == .string("grant_end") && $0["reason"] == .string("daemon_stop") })
            #expect(vault.auditCount(.daemonStop) >= 1)

            try vault.session.register()
            try vault.requireServing()
            #expect(await read(file.path).data == file.content)
            #expect(vault.auditCount(.prompt) == 2, "grants do not survive a restart")

            let crashedAt = Date()
            let killed = DebugApp.pid
            try #require(killed > 0)
            try #require(kill(killed, SIGKILL) == 0)
            try #require(Harness.poll(timeout: 10) { kill(killed, 0) != 0 })
            vault.session.restart()
            try vault.requireServing()
            #expect(DebugApp.pid != killed)
            let afterKill = await read(file.path)
            #expect(afterKill.data == content, "the new daemon serves after a SIGKILL: errno \(afterKill.error)")
            #expect(vault.auditCount(.prompt) == 3, "the grant does not survive a crash")
            try #require(DaemonLog.waitFor("serving ", since: crashedAt))
            let log = vault.daemonLog
            let audit = try Data(contentsOf: vault.paths.auditLog)
            for text in [marker, content.base64EncodedString()] {
                #expect(!log.contains(text))
                #expect(audit.range(of: Data(text.utf8)) == nil)
            }
        }

        @Test func retryModeAfterReload() async throws {
            let vault = try TestVault.make(sizes: [116], config: quickConfig(window: 8))
            try vault.setApproval("delay:1")
            try vault.requireServing()
            let file = vault.files[0]

            try vault.writeConfig(quickConfig(window: 8, mode: .retry))
            kill(DebugApp.pid, SIGHUP)
            #expect(DaemonLog.waitFor("reloaded settings and file list", since: vault.started))
            #expect(try vault.run(["status"]).stdout.contains("gate mode   retry"))

            let first = await read(file.path)
            #expect(first.error == EACCES)
            #expect(first.seconds < 0.5, "retry returns at once: \(first.seconds) s")
            #expect(Harness.poll(timeout: 5) { vault.auditCount(.approved) == 1 })
            #expect(await read(file.path).data == file.content)
            #expect(vault.auditCount(.prompt) == 1)
            #expect(DaemonLog.waitFor("notification: Approved. Run the command again within 8 s. \(vault.display(file.link))", since: vault.started))
        }
    }
}
