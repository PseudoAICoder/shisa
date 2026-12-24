import Darwin
import Foundation
import Testing
@testable import ShisaCore

private struct LinkScene {
    let home = try! TempHome()
    let file = VaultFile(id: "aaaaaaaaaaaaaaaa", name: "key", size: 4, mode: 0o600, added: Date())
    let linkID = "bbbbbbbbbbbbbbbb"

    var paths: VaultPaths { home.paths }
    var trashRoot: URL { home.url.appending(path: ".Trash", directoryHint: .isDirectory) }
    var locator: LinkLocator { LinkLocator(paths: paths, trash: TrashLocator(roots: [trashRoot.path(percentEncoded: false)])) }
    var target: String { paths.mountedFile(linkID: linkID, name: file.name).path(percentEncoded: false) }

    func url(_ relative: String) -> URL { home.url.appending(path: relative) }

    func makeLink(_ relative: String = ".creds/key") throws -> VaultLink {
        let link = url(relative)
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: link.path(percentEncoded: false), withDestinationPath: target)
        var info = stat()
        #expect(lstat(link.path(percentEncoded: false), &info) == 0)
        return VaultLink(id: linkID, fileID: file.id, path: "~/" + relative, device: Int64(info.st_dev),
                         inode: Int64(bitPattern: info.st_ino), added: Date())
    }

    func move(_ from: String, _ to: String) throws {
        try FileManager.default.createDirectory(at: url(to).deletingLastPathComponent(), withIntermediateDirectories: true)
        #expect(rename(url(from).path(percentEncoded: false), url(to).path(percentEncoded: false)) == 0)
    }

    func fate(_ link: VaultLink) -> LinkFate {
        locator.locate(link, name: file.name)
    }
}

@Suite struct LinkFateTests {
    @Test func aLinkAtItsPathIsInPlace() throws {
        let scene = LinkScene()
        let link = try scene.makeLink()
        guard case .inPlace(let placement) = scene.fate(link) else {
            Issue.record("expected in place, got \(scene.fate(link))")
            return
        }
        #expect(placement.path == "~/.creds/key")
        #expect(placement.inode == link.inode)
    }

    @Test(arguments: [".creds/renamed", "elsewhere/key"])
    func aLinkMovedOutsideATrashIsMoved(_ destination: String) throws {
        let scene = LinkScene()
        let link = try scene.makeLink()
        try scene.move(".creds/key", destination)
        #expect(scene.fate(link) == .moved(LinkPlacement(path: "~/" + destination, device: link.device!, inode: link.inode!)))
    }

    @Test func aLinkMovedIntoTheTrashIsTrashed() throws {
        let scene = LinkScene()
        let link = try scene.makeLink()
        try scene.move(".creds/key", ".Trash/key")
        #expect(scene.fate(link) == .trashed(LinkPlacement(path: "~/.Trash/key", device: link.device!, inode: link.inode!)))
    }

    @Test func aLinkInAFolderMovedIntoTheTrashIsTrashed() throws {
        let scene = LinkScene()
        let link = try scene.makeLink()
        try scene.move(".creds", ".Trash/creds 12.03.11")
        guard case .trashed(let placement) = scene.fate(link) else {
            Issue.record("expected trashed, got \(scene.fate(link))")
            return
        }
        #expect(placement.path == "~/.Trash/creds 12.03.11/key")
    }

    @Test func aFolderNamedTrashElsewhereIsNotATrash() throws {
        let scene = LinkScene()
        let link = try scene.makeLink()
        try scene.move(".creds/key", "projects/.Trash/key")
        guard case .moved = scene.fate(link) else {
            Issue.record("expected moved, got \(scene.fate(link))")
            return
        }
    }

    @Test func anAtomicSaveOverTheLinkIsReplaced() throws {
        let scene = LinkScene()
        let link = try scene.makeLink()
        try writeFile(Data("new".utf8), at: scene.url(".creds/.key.tmp"))
        try scene.move(".creds/.key.tmp", ".creds/key")
        guard case .replaced(let stamp) = scene.fate(link) else {
            Issue.record("expected replaced, got \(scene.fate(link))")
            return
        }
        #expect(stamp.size == 3)
    }

    @Test func anEditorThatRenamesTheLinkAwayAndWritesANewFileReplacesIt() throws {
        let scene = LinkScene()
        let link = try scene.makeLink()
        try scene.move(".creds/key", ".creds/key~")
        try writeFile(Data("plain".utf8), at: scene.url(".creds/key"))
        guard case .replaced = scene.fate(link) else {
            Issue.record("a plain file at the path wins over the moved inode, got \(scene.fate(link))")
            return
        }
        #expect(isSymlink(scene.url(".creds/key~")), "the backup link is left alone")
    }

    @Test func anotherSymlinkAtThePathIsAWrongTarget() throws {
        let scene = LinkScene()
        let link = try scene.makeLink()
        try FileManager.default.removeItem(at: scene.url(".creds/key"))
        try FileManager.default.createSymbolicLink(at: scene.url(".creds/key"), withDestinationURL: scene.url("other"))
        #expect(scene.fate(link) == .wrongTarget)
    }

    @Test func aRemovedLinkWithItsFolderPresentIsRemoved() throws {
        let scene = LinkScene()
        let link = try scene.makeLink()
        try FileManager.default.removeItem(at: scene.url(".creds/key"))
        #expect(scene.fate(link) == .removed)
    }

    @Test func aLinkWhoseFolderIsGoneIsFolderMissing() throws {
        let scene = LinkScene()
        let link = try scene.makeLink()
        try FileManager.default.removeItem(at: scene.url(".creds"))
        #expect(scene.fate(link) == .folderMissing)
    }

    @Test func aLinkOnAVolumeThatIsNotMountedIsVolumeMissing() throws {
        let scene = LinkScene()
        let link = VaultLink(id: scene.linkID, fileID: scene.file.id, path: "/Volumes/ShisaNoSuchVolume-\(UUID().uuidString)/dir/key",
                             device: 0x7fff_fff0, inode: 42, added: Date())
        #expect(scene.fate(link) == .volumeMissing)
    }

    @Test func aMovedParentFolderGivesTheNewPath() throws {
        let scene = LinkScene()
        let link = try scene.makeLink()
        try scene.move(".creds", ".creds-old")
        #expect(scene.fate(link) == .moved(LinkPlacement(path: "~/.creds-old/key", device: link.device!, inode: link.inode!)))
    }

    @Test func theScanNamesProblemsAndUnsettledLinks() throws {
        let scene = LinkScene()
        let link = try scene.makeLink()
        try FileManager.default.removeItem(at: scene.url(".creds"))
        let catalog = VaultCatalog(files: [scene.file], links: [link])
        let scan = LinkCheck.scan(catalog, paths: scene.paths, trash: TrashLocator(roots: [scene.trashRoot.path(percentEncoded: false)]))
        #expect(scan.unsettled == [link.id])
        #expect(scan.problems == [LinkProblem(linkID: link.id, fileID: scene.file.id, path: link.path, kind: .folderMissing)])
        #expect(scan.moved.isEmpty)
    }
}

@Suite struct TrashLocatorTests {
    @Test func pathsUnderARootAreInTheTrashAndOthersAreNot() throws {
        let home = try TempHome()
        let trash = home.url.appending(path: ".Trash", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: trash.appending(path: "folder"), withIntermediateDirectories: true)
        let locator = TrashLocator(roots: [trash.path(percentEncoded: false)])
        #expect(locator.isInTrash(trash.appending(path: "key").path(percentEncoded: false)))
        #expect(locator.isInTrash(trash.appending(path: "folder/key").path(percentEncoded: false)))
        #expect(!locator.isInTrash(home.url.appending(path: ".Trashy/key").path(percentEncoded: false)))
        #expect(!locator.isInTrash(home.url.appending(path: "key").path(percentEncoded: false)))
    }

    @Test func aRootGivenThroughASymlinkedFolderStillMatches() throws {
        let home = try TempHome()
        let real = home.url.appending(path: "real", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let alias = home.url.appending(path: "alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: real)
        let locator = TrashLocator(roots: [alias.path(percentEncoded: false)])
        #expect(locator.isInTrash(real.appending(path: "key").path(percentEncoded: false)))
    }

    @Test func theHomeLocatorKnowsTheHomeAndICloudTrash() throws {
        let home = try TempHome()
        let resolved = home.url.path(percentEncoded: false).trimmingTrailingSlash
        let locator = TrashLocator(home: home.url)
        #expect(locator.roots.contains(resolved + "/.Trash"))
        #expect(locator.roots.contains(resolved + "/Library/Mobile Documents/.Trash"))
    }
}
