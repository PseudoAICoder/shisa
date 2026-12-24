import Foundation
@testable import ShisaCore
import Testing

extension Integration {
    @Suite("uninstall, after every other suite")
    struct UninstallTests {
        @Test func uninstallUnprotectsEverythingAndUnregistersTheBackgroundItem() throws {
            let vault = try TestVault.empty()
            _ = try vault.initialize()
            try vault.requireServing()
            try ModuleCopies.engageHold()
            try ModuleCopies.waitUntilQuiet(ModuleCopies.holdApp, timeout: 120)
            defer { try? vault.session.register() }
            var originals: [(URL, Data)] = []
            for name in ["a", "b"] {
                let content = randomData(100)
                let file = try vault.plainFile(name, content: content)
                #expect(try vault.run(["protect", file.path(percentEncoded: false)]).status == 0)
                originals.append((file, content))
            }
            let uninstall = try vault.run(["uninstall"])
            #expect(uninstall.status == 0, "\(uninstall.stderr)")
            #expect(uninstall.stdout.contains("Unregistered the background item \(DebugApp.identity.daemon)"), "\(uninstall.stdout)")
            #expect(uninstall.stdout.contains("The vault volume is unmounted."))
            #expect(uninstall.stdout.contains(InstallLayout(identity: DebugApp.identity).rootRemovalCommand), "\(uninstall.stdout)")
            #expect(vault.auditCount(.prompt) == 4, "two protects, then the uninstall prompt with a line for each file")
            for (file, content) in originals {
                #expect(!vault.isLink(file))
                #expect(try Data(contentsOf: file) == content)
            }
            #expect(!DebugApp.isLoaded)
            let again = try vault.run(["uninstall"])
            #expect(again.status == 0, "\(again.stderr)")
            #expect(again.stdout.contains("An earlier uninstall made the protected files normal files again."), "\(again.stdout)")
            #expect(vault.auditCount(.prompt) == 4, "the second uninstall asks for nothing")
            #expect(!vault.session.isMounted)
            #expect(!ModuleCopies.isListed(DebugApp.appPath), "uninstall runs Shisa --unregister, which unregisters the module")
            #expect(ModuleCopies.isListed(ModuleCopies.holdApp))
        }
    }
}
