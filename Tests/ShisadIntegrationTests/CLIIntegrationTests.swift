import CryptoKit
import Darwin
import Foundation
@testable import ShisaCore
import Testing

extension Integration {
    @Suite("the CLI in the bundle against the daemon")
    struct CLITests {
        func storedContent(_ vault: TestVault, _ link: URL) throws -> Data {
            let path = vault.display(link)
            let files = try VaultRecoveryReader.read(at: vault.paths.databaseFile)
            let entry = try #require(files.first { $0.file.state == .active && $0.links.contains { $0.path == path } })
            let document = try StoreDocument.decode(entry.ciphertext)
            let device = try SoftwareDeviceKey(rawRepresentation: Data(contentsOf: vault.keyFile))
            return try StoreCrypto.decrypt(document, expectedID: entry.file.id, device: device).withUnsafeBytes { Data($0) }
        }

        @Test func recoveryKeyBackupRoundTrip() throws {
            let vault = try TestVault.empty()
            let recovery = try RecoveryKey.parse(vault.initialize())
            try vault.requireServing()
            let folder = vault.root.appending(path: "Backup copies")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let content = randomData(320)
            let file = try vault.plainFile("backup-secret.json", content: content)
            try #require(vault.run(["protect", file.path]).status == 0)
            let setup = try vault.run(["backup", "enable", "--destination", folder.path])
            try #require(setup.status == 0, "\(setup.stderr)")
            let archive = try #require(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first)
            #expect(archive.pathExtension == "shisabackup")
            let bytes = try Data(contentsOf: archive)
            #expect(bytes.range(of: Data(file.lastPathComponent.utf8)) == nil)
            let copy = vault.root.appending(path: "recovered.sqlite")
            try BackupEncryption.open(bytes, recovery: recovery).write(to: copy)
            let entry = try #require(VaultRecoveryReader.read(at: copy).first)
            let document = try StoreDocument.decode(entry.ciphertext)
            let restored = try StoreCrypto.decrypt(document, expectedID: entry.file.id, recovery: recovery)
            defer { restored.wipe() }
            #expect(try restored.withUnsafeBytes { Data($0) } == content)
            vault.session.restart()
            try vault.requireServing()
            #expect(try vault.run(["backup", "status"]).stdout.contains(folder.path))
            #expect(try vault.run(["backup", "now"]).status == 0)
            #expect(try vault.run(["backup", "list"]).stdout.contains(archive.lastPathComponent))
            #expect(try vault.run(["backup", "disable"]).status == 0)
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 2)
        }

        @Test func initProtectCatListStatusLockUnprotectRoundTrip() async throws {
            let vault = try TestVault.empty()
            let key = try vault.initialize(config: quickConfig(window: 20, hold: 5, coolOff: 3))
            #expect(key.hasPrefix("SHRK-2-"))
            try vault.requireServing()

            let content = randomData(1500)
            let before = sha256(content)
            let file = try vault.plainFile("service.json", content: content)
            let shown = vault.display(file)

            let add = try vault.run(["protect", file.path(percentEncoded: false), "--group", "cloud"])
            #expect(add.status == 0, "\(add.stderr)")
            #expect(add.stdout.contains("links/service.json (1500 bytes) as file "), "\(add.stdout)")
            #expect(add.stdout.contains("The original was overwritten and removed."))
            #expect(!add.stdout.contains("rotating this credential"))
            #expect(vault.isLink(file))
            #expect(vault.auditCount(.protect) == 1)

            let readBack = await read(file.path(percentEncoded: false))
            #expect(readBack.error == 0)
            #expect(readBack.data == content)
            #expect(vault.auditCount(.prompt) == 2, "protect asked, then the read")

            let list = try vault.run(["list"])
            #expect(list.status == 0)
            #expect(list.stdout.contains(shown))
            #expect(list.stdout.contains("cloud"))
            #expect(list.stdout.contains("1500 B"))
            #expect(list.stdout.contains("readable until"))

            let status = try vault.run(["status"])
            #expect(status.status == 0)
            #expect(status.stdout.contains("daemon      running"))
            #expect(status.stdout.contains("mount       up"))
            #expect(status.stdout.contains("gate mode   hold"))
            #expect(status.stdout.contains("approvals   1 live"))
            #expect(status.stdout.contains("links       all intact"))

            let lock = try vault.run(["lock"])
            #expect(lock.status == 0)
            #expect(try vault.run(["status"]).stdout.contains("approvals   none live"))
            #expect(try vault.run(["list"]).stdout.contains("locked"))
            #expect(vault.auditCount(.lock) == 1)

            #expect(await read(file.path(percentEncoded: false)).data == content)
            #expect(vault.auditCount(.prompt) == 3, "after lock the next read prompts again")

            let unprotect = try vault.run(["unprotect", file.path(percentEncoded: false)])
            #expect(unprotect.status == 0, "\(unprotect.stderr)")
            #expect(!vault.isLink(file))
            #expect(sha256(try Data(contentsOf: file)) == before)
            var info = stat()
            #expect(lstat(file.path(percentEncoded: false), &info) == 0)
            #expect(info.st_mode & S_IFMT == S_IFREG)
            #expect(info.st_mode & 0o777 == 0o600)
            #expect(try vault.run(["list"]).stdout.contains("deleted"))
            #expect(vault.auditCount(.unprotect) == 1)
            let stored = try VaultRecoveryReader.read(at: vault.paths.databaseFile)
            #expect(stored.count == 1)
            let fileID = try #require(stored.first?.file.id)

            let promptsBeforePurge = vault.auditCount(.prompt)
            let purge = try vault.run(["purge", "--yes", fileID])
            #expect(purge.status == 0, "\(purge.stderr)")
            #expect(try vault.run(["list"]).stdout.contains("No protected files"))
            #expect(vault.auditCount(.purge) == 1)
            #expect(vault.auditCount(.prompt) == promptsBeforePurge + 1, "--yes skips only the typed question: purge still asks for Touch ID")

            let log = try vault.run(["log", "-n", "50"])
            #expect(log.status == 0)
            #expect(log.stdout.contains("unprotect"))
            #expect(!log.stdout.contains(before))
        }

        @Test func runReturnsTheChildStatusAndTheLeaseEndsAfterIt() async throws {
            let vault = try TestVault.empty()
            _ = try vault.initialize(config: quickConfig(window: 5, hold: 5, coolOff: 3))
            try vault.requireServing()
            let file = try vault.plainFile("key", content: randomData(300))
            #expect(try vault.run(["protect", file.path(percentEncoded: false), "-g", "keys"]).status == 0)

            let link = file.path(percentEncoded: false)
            let result = try vault.run(["run", "-g", "keys", "--", "sh", "-c", "cat \"$0\" | wc -c; sleep 6; cat \"$0\" | wc -c; exit 7", link])
            #expect(result.status == 7, "\(result.stderr)")
            #expect(result.stdout.split(whereSeparator: \.isWhitespace) == ["300", "300"], "reads inside the lease outlive the 5 s window")
            #expect(vault.auditCount(.prompt) == 2, "protect asked, then one prompt for the whole run")
            #expect(vault.auditCount(.leaseStart) == 1)
            #expect(Harness.poll(timeout: 5) { vault.auditCount(.leaseEnd) == 1 })

            try vault.setApproval("deny")
            #expect(await read(link).error == EACCES, "the lease is over: opening prompts again and is denied")
            #expect(vault.auditCount(.prompt) == 3)
        }

        @Test func runDeniedExitsFourAndNeverStartsTheCommand() throws {
            let vault = try TestVault.empty()
            _ = try vault.initialize()
            try vault.requireServing()
            let file = try vault.plainFile("key", content: randomData(40))
            #expect(try vault.run(["protect", file.path(percentEncoded: false)]).status == 0)
            try vault.setApproval("deny")

            let marker = vault.root.appending(path: "started")
            let run = try vault.run(["run", "--all", "--", "sh", "-c", "touch \"$0\"", marker.path(percentEncoded: false)])
            #expect(run.status == 4)
            #expect(!FileManager.default.fileExists(atPath: marker.path(percentEncoded: false)))
            #expect(try vault.run(["approve", file.path(percentEncoded: false), "--for", "5m"]).status == 4)
            #expect(try vault.run(["unprotect", file.path(percentEncoded: false)]).status == 4)
            #expect(vault.isLink(file))
        }

        @Test func killingTheCLIEndsTheLease() throws {
            let vault = try TestVault.empty()
            _ = try vault.initialize()
            try vault.requireServing()
            let file = try vault.plainFile("key", content: randomData(10))
            #expect(try vault.run(["protect", file.path(percentEncoded: false)]).status == 0)

            let running = try vault.start(["run", "-f", file.path(percentEncoded: false), "--quiet", "--", "sh", "-c", "echo $$; exec sleep 60"])
            #expect(Harness.poll(timeout: 15) { !running.stdout.isEmpty })
            let childPID = Int32(running.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            defer { if childPID > 0 { kill(childPID, SIGKILL) } }
            #expect(try vault.run(["status"]).stdout.contains("approvals   1 live"))
            kill(running.pid, SIGKILL)
            #expect(Harness.poll(timeout: 10) { (try? vault.run(["status"]).stdout.contains("approvals   none live")) == true })
        }

        @Test func recoverReproducesEveryFileWithoutTheDeviceKeyBlob() throws {
            let vault = try TestVault.empty()
            let key = try vault.initialize()
            try vault.requireServing()
            var originals: [(String, Data)] = []
            for (name, size) in [("one", 1), ("sa.json", 3389), ("big", 1 << 20)] {
                let content = randomData(size)
                let file = try vault.plainFile(name, content: content)
                #expect(try vault.run(["protect", file.path(percentEncoded: false)]).status == 0)
                originals.append((name, content))
            }
            vault.session.bootOut()
            defer { try? vault.session.register() }
            try FileManager.default.removeItem(at: vault.session.secretItems)
            try FileManager.default.removeItem(at: vault.keyFile)

            let output = vault.root.appending(path: "recovered")
            let recover = try vault.run(["recover", "--key", key, "--to", output.path(percentEncoded: false)])
            #expect(recover.status == 0, "\(recover.stderr)")
            let recovered = FileManager.default.enumerator(atPath: output.path(percentEncoded: false))?.allObjects as? [String] ?? []
            for (name, content) in originals {
                let match = try #require(recovered.first { $0.hasSuffix("/" + name) }, "\(name) in \(recovered)")
                #expect(try Data(contentsOf: output.appending(path: match)) == content, Comment(rawValue: name))
            }
            let wrong = try vault.run(["recover", "--key", RecoveryKey.generate().text, "--to", vault.root.appending(path: "nope").path(percentEncoded: false)])
            #expect(wrong.status == 1)
            #expect(try vault.run(["recover", "--key", "not-a-key"]).status == 2)
        }

        @Test func initRefusesTheKeysOfAnEarlierVault() throws {
            let vault = try TestVault.empty()
            _ = try vault.initialize()
            vault.session.stopDaemon()
            try FileManager.default.removeItem(at: vault.paths.databaseFile)
            vault.session.restart()
            #expect(Harness.poll(timeout: 15) { (try? vault.run(["status"]))?.status != 3 })
            let refused = try vault.run(["init"])
            #expect(refused.status == 6, "\(refused.stderr)")
            #expect(refused.stderr.contains("--replace-keys"))
            #expect(!refused.stdout.contains("SHRK-"))
            #expect(!FileManager.default.fileExists(atPath: vault.paths.databaseFile.path(percentEncoded: false)))
            #expect(try vault.run(["init", "--replace-keys"]).status == 7)
            #expect(!vault.daemonLog.contains("SHRK-"))
        }

        @Test func withoutTheDaemonCommandsExitThreeAndNothingChanges() throws {
            let vault = try TestVault.empty()
            _ = try vault.initialize()
            vault.session.bootOut()
            defer { try? vault.session.register() }
            let content = randomData(50)
            let file = try vault.plainFile("key", content: content)
            let path = file.path(percentEncoded: false)
            for arguments in [["protect", path], ["unprotect", path], ["list"], ["status"], ["approve", path], ["run", "-f", path, "--", "true"], ["lock"]] {
                #expect(try vault.run(arguments).status == 3, "\(arguments)")
            }
            #expect(try Data(contentsOf: file) == content)
            #expect(!vault.isLink(file))
            let doctor = try vault.run(["doctor"])
            #expect(doctor.status == 1)
            #expect(doctor.stdout.contains("FAIL  daemon"))
            #expect(doctor.stdout.contains("fix: Start it through its background item"))
        }

        @Test func addOnAReplacedLinkReimportsAndUpdateReplacesContent() async throws {
            let vault = try TestVault.empty()
            _ = try vault.initialize(config: quickConfig(window: 10, hold: 5, coolOff: 3))
            try vault.requireServing()
            let file = try vault.plainFile("key", content: randomData(30))
            #expect(try vault.run(["protect", file.path(percentEncoded: false)]).status == 0)

            try FileManager.default.removeItem(at: file)
            let rewritten = randomData(77)
            try rewritten.write(to: file)
            let status = try vault.run(["status"])
            #expect(status.stdout.contains("links       1 need attention"))

            let promptsBeforeReimport = vault.auditCount(.prompt)
            let reimport = try vault.run(["protect", file.path(percentEncoded: false)])
            #expect(reimport.status == 0, "\(reimport.stderr)")
            #expect(vault.auditCount(.prompt) == promptsBeforeReimport + 1, "a re-import asks for Touch ID")
            #expect(reimport.stdout.contains("Re-imported \(vault.display(file)) (77 bytes)"), "\(reimport.stdout)")
            #expect(await read(file.path(percentEncoded: false)).data == rewritten)

            let replacement = vault.root.appending(path: "new-content")
            let newContent = randomData(21)
            try newContent.write(to: replacement)
            let promptsBeforeUpdate = vault.auditCount(.prompt)
            let update = try vault.run(["update", file.path(percentEncoded: false), "--from", replacement.path(percentEncoded: false)])
            #expect(update.status == 0, "\(update.stderr)")
            #expect(vault.auditCount(.prompt) == promptsBeforeUpdate + 1, "update asks for Touch ID")
            #expect(try storedContent(vault, file) == newContent)
        }

        @Test func aReplacedLinkIsReimportedAfterApprovalAndARemovedLinkIsDeletedThenUndeleted() throws {
            let vault = try TestVault.empty()
            var config = quickConfig(window: 10, hold: 5, coolOff: 3)
            config.linkCheckSeconds = 1
            _ = try vault.initialize(config: config)
            try vault.requireServing()
            let file = try vault.plainFile("key", content: randomData(30))
            #expect(try vault.run(["protect", file.path(percentEncoded: false)]).status == 0)
            let promptsBefore = vault.auditCount(.prompt)
            try FileManager.default.removeItem(at: file)
            try randomData(40).write(to: file)
            #expect(Harness.poll(timeout: 10) { vault.auditCount(.update) == 1 }, "audit: \(vault.audit())")
            #expect(vault.isLink(file))
            #expect(vault.auditCount(.prompt) == promptsBefore + 1, "the daemon asks before it re-imports a rewritten link")
            #expect(DaemonLog.waitFor("notification: A tool rewrote key. Shisa protected the new content and kept the old content.",
                                      since: vault.started))
            let list = try vault.run(["list"])
            #expect(list.stdout.contains("+1 old"), Comment(rawValue: list.stdout))

            try FileManager.default.removeItem(at: file)
            #expect(Harness.poll(timeout: 20) { vault.auditCount(.delete) == 1 }, "audit: \(vault.audit())")
            #expect(DaemonLog.waitFor("notification: You removed key, so Shisa marked it deleted.", since: vault.started))
            let undelete = try vault.run(["undelete", file.path(percentEncoded: false)])
            #expect(undelete.status == 0, "\(undelete.stderr)")
            #expect(vault.isLink(file))
        }

        @Test func aNewFileAtThePathOfARemovedFileInAWatchedFolderIsTakenInOnlyAfterApproval() throws {
            let vault = try TestVault.empty()
            var config = quickConfig(window: 10, hold: 5, coolOff: 3)
            config.linkCheckSeconds = 1
            _ = try vault.initialize(config: config)
            try vault.requireServing()
            let file = try vault.plainFile("watched/key", content: randomData(30))
            let folder = file.deletingLastPathComponent()
            #expect(try vault.run(["protect", folder.path(percentEncoded: false)]).status == 0)
            #expect(Harness.poll(timeout: 10) { vault.isLink(file) }, "a file written a moment ago is taken in after the quiet period")

            try FileManager.default.removeItem(at: file)
            #expect(Harness.poll(timeout: 20) { vault.auditCount(.delete) == 1 }, "audit: \(vault.audit())")
            let promptsBefore = vault.auditCount(.prompt)
            let newer = randomData(40)
            try newer.write(to: file)

            #expect(Harness.poll(timeout: 15) { vault.auditCount(.update) == 1 }, "audit: \(vault.audit())")
            #expect(vault.isLink(file))
            #expect(vault.auditCount(.prompt) == promptsBefore + 1, "the daemon asks before it takes the file in")
            #expect(vault.auditCount(.protect) == 1, "the new file is not protected as a new file")
            #expect(vault.auditCount(.undelete) == 1)
            #expect(DaemonLog.waitFor("notification: A new file took the place of the deleted file key.", since: vault.started))
            #expect(try storedContent(vault, file) == newer)
            let list = try vault.run(["list"])
            #expect(list.stdout.contains("+1 old"), Comment(rawValue: list.stdout))
        }

        func intakePrompts(_ vault: TestVault) -> [[String: JSONValue]] {
            vault.audit().filter { $0["event"] == .string(AuditEvent.prompt.rawValue) && $0["source"] == .string("intake") }
        }

        func watchedFolder(_ vault: TestVault) throws -> URL {
            let folder = vault.links.appending(path: "intake", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            #expect(try vault.run(["protect", folder.path(percentEncoded: false), "-g", "aws"]).status == 0)
            return folder
        }

        @Test func aBurstOfNewFilesInAWatchedFolderIsProtectedAfterOnePrompt() throws {
            let vault = try TestVault.empty()
            _ = try vault.initialize(config: quickConfig(window: 10, hold: 5, coolOff: 3))
            try vault.requireServing()
            let folder = try watchedFolder(vault)
            let names = ["a", "b", "c", "d"]
            for name in names { try randomData(20).write(to: folder.appending(path: name)) }
            let folderProtects = { vault.audit().filter { $0["event"] == .string("protect") && $0["folder"] != nil }.count }
            #expect(Harness.poll(timeout: 20) { folderProtects() == 4 }, "audit: \(vault.audit())")
            #expect(names.allSatisfy { vault.isLink(folder.appending(path: $0)) })
            #expect(intakePrompts(vault).count == 1, "one prompt for the burst: \(intakePrompts(vault))")
            let groups = try vault.run(["groups", "list"])
            #expect(groups.stdout.contains("aws    4"), Comment(rawValue: groups.stdout))
        }

        @Test func aRefusedNewFileStaysPlainAndIsListed() throws {
            let vault = try TestVault.empty()
            _ = try vault.initialize(config: quickConfig(window: 10, hold: 5, coolOff: 3))
            try vault.requireServing()
            let folder = try watchedFolder(vault)
            try vault.setApproval("deny")
            let notes = folder.appending(path: "notes")
            let content = randomData(20)
            try content.write(to: notes)
            #expect(Harness.poll(timeout: 20) {
                vault.audit().contains { $0["event"] == .string("denied") && $0["source"] == .string("intake") }
            }, "audit: \(vault.audit())")
            #expect(try !vault.isLink(notes) && Data(contentsOf: notes) == content, "the file stays plain")
            #expect(DaemonLog.waitFor("notification: Shisa did not protect notes in", since: vault.started))
            let status = try vault.run(["status"])
            #expect(status.stdout.contains("\(vault.display(notes))  the approval prompt to protect it was refused or not answered"), Comment(rawValue: status.stdout))
            let doctor = try vault.run(["doctor"])
            #expect(doctor.stdout.contains("left plain"), Comment(rawValue: doctor.stdout))

            try vault.setApproval("approve")
            #expect(try vault.run(["protect", notes.path(percentEncoded: false)]).status == 0)
            #expect(vault.isLink(notes))
            #expect(intakePrompts(vault).count == 1, "no second intake prompt for the same content")
        }

        @Test func doctorShowsTheSelectedModuleCopyAndPassesTheDaemonChecks() throws {
            let vault = try TestVault.empty()
            _ = try vault.initialize()
            try vault.requireServing()
            let doctor = try vault.run(["doctor"])
            #expect(doctor.stdout.contains("ok    mount"), Comment(rawValue: doctor.stdout))
            #expect(doctor.stdout.contains("ok    daemon"))
            #expect(doctor.stdout.contains("ok    vault integrity"))
            #expect(doctor.stdout.contains("WARN  install location"))
            #expect(doctor.stdout.contains("file system module"))
            #expect(doctor.stdout.contains("pluginkit selected \(DebugApp.module)"))
            #expect(doctor.stdout.contains("module copy in use"))
            #expect(!doctor.stdout.contains("FAIL  module copy in use"))
        }
    }

    @Suite("XPC peer checks in both directions")
    struct PeerCheckTests {
        @Test func theGenuineCLIAndDaemonAcceptEachOther() throws {
            let vault = try TestVault.empty()
            _ = try vault.initialize()
            try vault.requireServing()
            let status = try vault.run(["status"])
            #expect(status.status == 0, "\(status.stderr)")
            #expect(status.stdout.contains("daemon      running"))
            let ping = DebugApp.app("--ping")
            #expect(ping.status == 0, "\(ping.stderr)")
        }

        @Test func anAdHocSignedCopyOfTheCLIIsRefused() throws {
            let vault = try TestVault.empty()
            _ = try vault.initialize()
            let copy = vault.root.appending(path: "shisa-adhoc").path(percentEncoded: false)
            try FileManager.default.copyItem(atPath: DebugApp.cli, toPath: copy)
            let signed = try Command.run("/usr/bin/codesign", ["--force", "--sign", "-", copy])
            try #require(signed.status == 0, "\(signed.stderr)")
            #expect(try Command.run("/usr/bin/codesign", ["-dv", copy]).stderr.contains("Signature=adhoc"))

            let refused = try vault.run(["status"], cli: copy)
            #expect(refused.status == 3, "\(refused.stdout)\(refused.stderr)")
            #expect(refused.stderr.contains("not genuine"), "\(refused.stderr)")
            #expect(DaemonLog.waitFor("refused a peer that does not meet the client code requirement", since: vault.started))

            let raw = try Command.run(DebugApp.testTool, ["connect", DebugApp.identity.machService])
            #expect(raw.status == 1, "\(raw.stdout)")
            #expect(raw.stdout.hasPrefix("refused"))
            #expect(try vault.run(["status"]).status == 0, "the genuine CLI still connects")
        }

        @Test func theCLIRefusesAFakeServiceAndSendsItOnlyHello() throws {
            let vault = try TestVault.empty()
            _ = try vault.initialize()
            vault.session.bootOut()
            defer { try? vault.session.register() }

            let label = "\(DebugApp.identity.base).test.fake-\(UUID().uuidString.prefix(6).lowercased())"
            let log = vault.root.appending(path: "fake.jsonl")
            let plist = vault.root.appending(path: "fake.plist")
            let job: [String: Any] = [
                "Label": label,
                "ProgramArguments": [DebugApp.testTool, "fake-service", DebugApp.identity.machService, log.path(percentEncoded: false)],
                "MachServices": [DebugApp.identity.machService: true],
                "RunAtLoad": true,
            ]
            try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0).write(to: plist)
            let bootstrap = Launchctl.run(["bootstrap", DebugApp.domain, plist.path(percentEncoded: false)])
            try #require(bootstrap.status == 0, "\(bootstrap.stdout)\(bootstrap.stderr)")
            defer { _ = Launchctl.run(["bootout", "\(DebugApp.domain)/\(label)"]) }
            #expect(Harness.poll(timeout: 10) { ((try? String(contentsOf: log, encoding: .utf8)) ?? "").contains("listening") })

            let content = randomData(64)
            let file = try vault.plainFile("key", content: content)
            var commandPIDs: [pid_t] = []
            for arguments in [["status"], ["protect", file.path(percentEncoded: false)]] {
                let result = try vault.run(arguments)
                commandPIDs.append(result.pid)
                #expect(result.status == 3, "\(arguments): \(result.stderr)")
                #expect(result.stderr.contains("not genuine"), "\(result.stderr)")
            }
            #expect(try Data(contentsOf: file) == content)
            #expect(!vault.isLink(file))

            let lines = ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").compactMap {
                try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
            }
            let received = lines.filter { $0["event"] as? String == "received" && $0["type"] as? String == "message" }
            for pid in commandPIDs {
                #expect(received.count { ($0["pid"] as? NSNumber)?.int32Value == pid } == 1, "one hello for command \(pid): \(lines)")
            }
            for message in received {
                #expect(message["kind"] as? String == "hello")
                #expect(message["keys"] as? [String] == ["kind", "protocol", "share_v1"])
                #expect(message["data_bytes"] as? Int == 32)
            }
        }
    }
}
