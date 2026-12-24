import Foundation
import ShisaFSProtocol
import Testing

@Suite struct VolumeIdentityTests {
    @Test func matchesTheVersionFiveTestVector() {
        let dns = UUID(uuidString: "6ba7b810-9dad-11d1-80b4-00c04fd430c8")!
        #expect(VolumeIdentity.nameBased("www.example.com", namespace: dns) == UUID(uuidString: "2ed6657d-e927-568b-95e1-2665a8aea6a2"))
    }

    @Test func eachVaultFolderHasItsOwnStableIdentity() {
        let release = VolumeIdentity.uuid(forPath: "/Users/a/Library/Application Support/shisa")
        let debug = VolumeIdentity.uuid(forPath: "/Users/a/Library/Application Support/shisa-debug")
        let otherUser = VolumeIdentity.uuid(forPath: "/Users/b/Library/Application Support/shisa")
        #expect(Set([release, debug, otherUser]).count == 3, "Release, Debug and another user never share a container")
        #expect(VolumeIdentity.uuid(forPath: "/Users/a/Library/Application Support/shisa/") == release)
        let resource = URL(string: "file:///Users/a/Library/Application%20Support/shisa/")!
        #expect(VolumeIdentity.uuid(forResource: resource) == release, "the mount resource URL gives the same identity")
        #expect(release != VolumeIdentity.namespace)
    }
}
