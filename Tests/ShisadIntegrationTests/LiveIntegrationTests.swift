import Darwin
import Foundation
@testable import ShisaCore
import Testing

let iCloudDrive = URL(filePath: NSHomeDirectory()).appending(path: "Library/Mobile Documents/com~apple~CloudDocs", directoryHint: .isDirectory)
let liveIntegrationEnabled = ProcessInfo.processInfo.environment["SHISA_INTEGRATION_LIVE"] == "1"

extension Integration {
    @Suite("the system Trash, a second volume and iCloud Drive", .serialized,
           .enabled(if: liveIntegrationEnabled, "set SHISA_INTEGRATION_LIVE=1: uses the real Trash, a disk image and iCloud Drive"))
    struct LiveTests {
        @Test func movingALinkToTheHomeTrashDeletesItAndTheLinkStaysThere() throws {
            let vault = try liveVault()
            let file = try vault.plainFile("key", content: randomData(30))
            try trashAndUndelete(file, in: vault, trashPrefix: NSHomeDirectory() + "/.Trash/", homeTrash: true)
        }

        @Test func movingALinkToTheTrashOfAnotherVolumeDeletesIt() throws {
            let vault = try liveVault()
            let image = try DiskImage()
            defer { image.detach() }
            let file = image.volume.appending(path: "key")
            try randomData(30).write(to: file)
            chmod(file.path(percentEncoded: false), 0o600)
            try trashAndUndelete(file, in: vault, trashPrefix: image.volume.path(percentEncoded: false) + ".Trashes/")
        }

        @Test(.enabled(if: FileManager.default.fileExists(atPath: iCloudDrive.path(percentEncoded: false)), "iCloud Drive is not on"))
        func aLinkInICloudDriveStaysInPlaceAndItsTrashDeletesIt() throws {
            let vault = try liveVault()
            let folder = iCloudDrive.appending(path: "shisa-it-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            defer {
                _ = try? vault.run(["unprotect", folder.appending(path: "key").path(percentEncoded: false)])
                try? FileManager.default.removeItem(at: folder)
            }
            let file = folder.appending(path: "key")
            try randomData(30).write(to: file)
            chmod(file.path(percentEncoded: false), 0o600)
            let protect = try vault.run(["protect", file.path(percentEncoded: false)])
            try #require(protect.status == 0, "\(protect.stderr)")

            let quiet = Harness.poll(timeout: 180, interval: 1_000_000) {
                !vault.isLink(file) || vault.auditCount(.delete) > 0 || vault.auditCount(.linkMissing) > 0
            }
            #expect(!quiet, "within 3 minutes of sync the link changed: \(vault.audit())")
            #expect(vault.isLink(file))

            try trashAndUndelete(file, in: vault, protectFirst: false)
        }

        private func liveVault() throws -> TestVault {
            let vault = try TestVault.empty()
            _ = try vault.initialize(config: quickConfig(window: 10, hold: 5, coolOff: 3))
            try vault.requireServing()
            return vault
        }

        private func trashAndUndelete(_ file: URL, in vault: TestVault, trashPrefix: String? = nil, protectFirst: Bool = true, homeTrash: Bool = false) throws {
            if protectFirst {
                let protect = try vault.run(["protect", file.path(percentEncoded: false)])
                try #require(protect.status == 0, "\(protect.stderr)")
            }
            try #require(vault.isLink(file))
            let deletesBefore = vault.auditCount(.delete)

            var resulting: NSURL?
            try FileManager.default.trashItem(at: file, resultingItemURL: &resulting)
            let systemTrash = try #require(resulting as URL?).path(percentEncoded: false)

            #expect(Harness.poll(timeout: 20) { vault.auditCount(.delete) == deletesBefore + 1 }, "audit: \(vault.audit())")
            let delete = try #require(vault.audit().last { $0["event"] == .string(AuditEvent.delete.rawValue) })
            #expect(delete["cause"] == .string("link_trashed"), "audit: \(delete)")
            guard case .string(let trashed) = delete["trash"] else {
                Issue.record("the delete names no Trash path: \(delete)")
                return
            }
            let trashedPath = vault.paths.expand(trashed).path(percentEncoded: false)
            #expect(TrashLocator.realPath(trashedPath) ?? trashedPath == TrashLocator.realPath(systemTrash) ?? systemTrash)
            if let trashPrefix { #expect(trashedPath.hasPrefix(trashPrefix), "\(trashedPath)") }
            var info = stat()
            let gone = lstat(trashedPath, &info) != 0 ? errno : 0
            if homeTrash {
                #expect(delete["trash_link_kept"] == .string("Operation not permitted"), "audit: \(delete)")
                #expect(gone == 0, "the link stays in the home Trash")
                unlink(trashedPath)
            } else {
                #expect(delete["trash_link_kept"] == nil, "audit: \(delete)")
                #expect(gone == ENOENT, "Shisa did not take its link out of the Trash (\(trashedPath)): errno \(gone)")
            }
            #expect(DaemonLog.waitFor("notification: You moved \(file.lastPathComponent) to the Trash", since: vault.started))

            let undelete = try vault.run(["undelete", file.path(percentEncoded: false)])
            #expect(undelete.status == 0, "\(undelete.stderr)")
            #expect(vault.isLink(file))
        }
    }
}

private struct DiskImage {
    let image: URL
    let volume: URL

    init() throws {
        let name = "ShisaIT-\(UUID().uuidString.prefix(6))"
        image = Session.shared.work.appending(path: "\(name).dmg")
        let created = try Command.run("/usr/bin/hdiutil", ["create", "-size", "32m", "-fs", "APFS", "-volname", name, image.path(percentEncoded: false)])
        guard created.status == 0 else { throw HarnessError(description: "hdiutil create: \(created.stderr)") }
        let attached = try Command.run("/usr/bin/hdiutil", ["attach", image.path(percentEncoded: false)])
        guard attached.status == 0 else { throw HarnessError(description: "hdiutil attach: \(attached.stderr)") }
        volume = URL(filePath: "/Volumes/\(name)", directoryHint: .isDirectory)
    }

    func detach() {
        _ = try? Command.run("/usr/bin/hdiutil", ["detach", volume.path(percentEncoded: false), "-force"])
        try? FileManager.default.removeItem(at: image)
    }
}
