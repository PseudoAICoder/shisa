import Foundation
import ShisaFSProtocol
import Testing

@Suite struct ProbeVolumeTests {
    @Test func onlyAFolderWithTheNameIsAProbe() {
        #expect(ProbeVolume.isProbe(URL(filePath: "/tmp/x/\(ProbeVolume.folderName)/", directoryHint: .isDirectory)))
        #expect(!ProbeVolume.isProbe(URL(filePath: "/Users/me/Library/Application Support/shisa/", directoryHint: .isDirectory)))
    }

    @Test func theVolumeIsAnEmptyFolder() {
        guard case .node(let root) = ProbeVolume.answer(to: .attributes(path: ModulePath.root)) else {
            Issue.record("the kernel needs the attributes of the root for a mount")
            return
        }
        #expect(root.kind == .directory)
        #expect(ProbeVolume.answer(to: .list(directory: ModulePath.root)) == .entries([]))
        #expect(ProbeVolume.answer(to: .lookup(directory: ModulePath.root, name: "file")) == .failure(errno: ENOENT))
        let caller = ModuleCaller(realUID: 501, effectiveUID: 501)
        #expect(ProbeVolume.answer(to: .open(path: "/file", caller: caller, write: false, kind: .open)) == .failure(errno: ENOENT))
        #expect(ProbeVolume.answer(to: .read(path: "/file", offset: 0, length: 1)) == .failure(errno: ENOENT))
    }
}
