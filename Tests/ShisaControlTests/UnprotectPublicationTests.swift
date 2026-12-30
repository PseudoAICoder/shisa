import Darwin
import Foundation
import Testing
@testable import ShisaControl
@testable import ShisaCore

@Suite struct UnprotectPublicationTests {
    @Test func changedLinkDuringApprovalLeavesEntireFolderProtected() async throws {
        let rig = try ControlRig()
        let first = try rig.write(sampleContent(17), "watched/a")
        let second = try rig.write(sampleContent(22), "watched/b")
        _ = try #require(await rig.watch("watched"))
        let replacement = sampleContent(32)
        let other = try rig.plainFile("other", replacement)
        rig.unlocker.set(.approveAfter {
            #expect(rename(other.path, second.path) == 0)
        })
        let response = await rig.call(.unprotect(selection: FileSelection(folders: ["~/watched"])))
        #expect(isErrorCode(response, .failure))
        #expect(rig.unlocker.unwrappedIDs.withLock { $0.isEmpty })
        #expect(rig.volume.catalog.folder(path: "~/watched") != nil)
        #expect(rig.entries.count == 2)
        #expect(isSymlink(first))
        #expect(try Data(contentsOf: second) == replacement)
        #expect(rig.auditEvents("unprotect").isEmpty)
    }

    @Test func sameDestinationWithAnotherLinkIdentityFailsApproval() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("key", sampleContent(17))
        let url = rig.linkPath(entry)
        let destination = try FileManager.default.destinationOfSymbolicLink(atPath: url.path)
        let other = rig.root.appending(path: "other")
        try FileManager.default.createSymbolicLink(atPath: other.path, withDestinationPath: destination)
        rig.unlocker.set(.approveAfter {
            #expect(rename(other.path, url.path) == 0)
        })
        #expect(isErrorCode(await rig.call(.unprotect(selection: FileSelection(all: true))), .failure))
        #expect(rig.unlocker.unwrappedIDs.withLock { $0.isEmpty })
        #expect(isSymlink(url))
        #expect(rig.storedFile(entry)?.state == .active)
    }

    @Test(arguments: [false, true])
    func absentNameOrParentChangesDuringApproval(_ replaceParent: Bool) async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("key", sampleContent(17))
        let url = rig.linkPath(entry)
        try FileManager.default.removeItem(at: url)
        let folder = url.deletingLastPathComponent()
        let moved = rig.root.appending(path: "old")
        let replacement = sampleContent(18)
        rig.unlocker.set(.approveAfter {
            if replaceParent {
                #expect(rename(folder.path, moved.path) == 0)
                #expect(mkdir(folder.path, 0o700) == 0)
            } else {
                try? replacement.write(to: url)
            }
        })
        #expect(isErrorCode(await rig.call(.unprotect(selection: FileSelection(all: true))), .failure))
        #expect(rig.unlocker.unwrappedIDs.withLock { $0.isEmpty })
        #expect(rig.storedFile(entry)?.state == .active)
        if replaceParent {
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
            #expect(try FileManager.default.contentsOfDirectory(atPath: moved.path).isEmpty)
        } else {
            #expect(try Data(contentsOf: url) == replacement)
        }
    }

    @Test(arguments: ["moved", ".Trash", "removed"])
    func unprotectUsesCurrentOrLastKnownName(_ location: String) async throws {
        let rig = try ControlRig()
        let content = sampleContent(20)
        let entry = try await rig.setUpProtected("key", content)
        let original = rig.linkPath(entry)
        let moved = try rig.folder(location).appending(path: "renamed")
        if location == "removed" {
            try FileManager.default.removeItem(at: original)
        } else {
            try FileManager.default.moveItem(at: original, to: moved)
        }
        let response = await rig.call(.unprotect(selection: FileSelection(all: true)))
        guard case .unprotected(let entries) = response else {
            Issue.record("Expected an unprotected file, got \(response)")
            return
        }
        let output = location == "moved" ? moved : original
        #expect(entries.first?.displayPath == rig.paths.tildePath(output))
        #expect(try Data(contentsOf: output) == content)
        #expect(rig.storedFile(entry)?.state == .deleted)
        if location == ".Trash" { #expect(isSymlink(moved)) }
    }

    @Test(arguments: [false, true])
    func disconnectOrCollisionAfterDisplacingLinkPreservesBothItems(_ collision: Bool) async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("key", sampleContent(17))
        let url = rig.linkPath(entry)
        let parent = url.deletingLastPathComponent()
        let replacement = sampleContent(18)
        let peer = FakePeer {
            guard !isSymlink(url) else { return false }
            if collision { try? replacement.write(to: url, options: .withoutOverwriting) }
            return !collision
        }
        let handler = rig.handler
        Thread { handler.handle(.unprotect(selection: FileSelection(all: true)), peer: peer) }.start()
        #expect(await peer.waitForResponses(1))
        guard case .error(let code, let message, _)? = peer.sent.last else {
            Issue.record("Expected an interrupted publication")
            return
        }
        #expect(rig.storedFile(entry)?.state == .active)
        let names = try FileManager.default.contentsOfDirectory(atPath: parent.path)
        if collision {
            #expect(code == .failure)
            #expect(try Data(contentsOf: url) == replacement)
            let stage = try #require(names.first { $0.hasPrefix(".key.shisa-unprotect-") })
            #expect(message.contains(stage + "/previous"))
            let saved = parent.appending(path: stage)
            #expect(try FileManager.default.contentsOfDirectory(atPath: saved.path) == ["previous"])
            #expect(isSymlink(saved.appending(path: "previous")))
        } else {
            #expect(code == .denied)
            #expect(isSymlink(url))
            #expect(names == ["key"])
        }
    }

    @Test(arguments: [false, true])
    func replacementAfterWritingPlaintextLeavesNoStagingFile(_ absent: Bool) async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("key", sampleContent(10))
        let url = rig.linkPath(entry)
        if absent { try FileManager.default.removeItem(at: url) }
        let parent = url.deletingLastPathComponent()
        let replacement = sampleContent(13)
        let other = try rig.plainFile("other", replacement, directory: "other")
        let peer = FakePeer {
            if let stage = try? FileManager.default.contentsOfDirectory(atPath: parent.path).first(where: { $0.hasPrefix(".key.shisa-unprotect-") }),
               FileManager.default.fileExists(atPath: parent.appending(path: stage + "/plain").path) {
                #expect(rename(other.path, url.path) == 0)
            }
            return false
        }
        let handler = rig.handler
        Thread { handler.handle(.unprotect(selection: FileSelection(all: true)), peer: peer) }.start()
        #expect(await peer.waitForResponses(1))
        #expect(isErrorCode(peer.sent.last ?? .ok, .failure))
        #expect(try Data(contentsOf: url) == replacement)
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent.path) == ["key"])
        #expect(rig.storedFile(entry)?.state == .active)
        #expect(rig.auditEvents("unprotect").isEmpty)
    }

    @Test func fileRevocationDuringUnwrapStopsPublication() async throws {
        let rig = try ControlRig()
        let entry = try await rig.setUpProtected("key", sampleContent(17))
        let grants = rig.grants
        rig.unlocker.afterUnwrap.withLock { $0 = { _ in grants.end(entry.id, reason: .updated) } }
        #expect(isErrorCode(await rig.call(.unprotect(selection: FileSelection(all: true))), .denied))
        #expect(isSymlink(rig.linkPath(entry)))
        #expect(rig.storedFile(entry)?.state == .active)
    }

    @Test func databaseFailureAfterPublicationReportsPlaintextAndEndsGrant() async throws {
        let rig = try ControlRig()
        let content = sampleContent(23)
        let url = try rig.write(content, "watched/key")
        _ = try #require(await rig.watch("watched"))
        let entry = try #require(rig.entries.first)
        #expect(await rig.readable(entry.path) == content)
        let connection = try SQLiteConnection(url: rig.paths.databaseFile, mode: .readWrite)
        try connection.run("""
            CREATE TRIGGER reject_link_deletion BEFORE DELETE ON links
            BEGIN
                SELECT RAISE(ABORT, 'deletion rejected');
            END
            """)
        let response = await rig.call(.unprotect(selection: FileSelection(all: true)))
        guard case .error(.failure, let message, _) = response else {
            Issue.record("Expected a database failure, got \(response)")
            return
        }
        #expect(message.contains("wrote a plain file at \(entry.path)"))
        #expect(!message.contains("still protected"))
        #expect(rig.liveContent(entry) == nil)
        #expect(try Data(contentsOf: url) == content)
        #expect(rig.storedFile(entry)?.state == .active)
        #expect(rig.auditEvents("unprotect").count == 1)
    }
}
