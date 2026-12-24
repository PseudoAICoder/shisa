import Foundation
import ShisaCore

/// `shisa doctor --wait`: waits until the daemon answers and the vault is mounted.
struct VaultWait {
    let paths: VaultPaths
    let probe: () -> DaemonProbe
    let mounted: () -> [String]
    var seconds = 120
    var progressEvery = 10
    var pause: () -> Void = { Thread.sleep(forTimeInterval: 1) }

    static func current(paths: VaultPaths, connect: @escaping VaultClient.Connector) -> VaultWait {
        let environment = DoctorEnvironment(connect: connect)
        return VaultWait(paths: paths, probe: environment.probeDaemon, mounted: environment.mountedPaths)
    }

    /// True when the daemon answers and the vault is mounted within `seconds`. Without a vault it does not wait.
    func wait(progress: (String) -> Void) -> Bool {
        guard Doctor.vaultFiles(paths: paths).status == .pass else { return false }
        progress("Waiting up to \(seconds) s for the daemon to answer and the vault to mount at \(paths.tildePath(paths.mountPoint)).")
        for elapsed in 0...seconds {
            let (answers, isMounted) = state()
            if answers, isMounted { return true }
            guard elapsed < seconds else { break }
            if elapsed > 0, elapsed % progressEvery == 0 {
                progress("  \(elapsed) s: the daemon \(answers ? "answers" : "does not answer yet"), \(isMounted ? "the vault is mounted" : "nothing is mounted yet")")
            }
            pause()
        }
        progress("The vault is not mounted at \(paths.tildePath(paths.mountPoint)) after \(seconds) s.")
        return false
    }

    func state() -> (answers: Bool, mounted: Bool) {
        let answers: Bool
        if case .serving = probe() { answers = true } else { answers = false }
        return (answers, Doctor.mount(paths: paths, mounted: mounted()).status == .pass)
    }
}
