import Darwin
import ShisaCore

enum MemoryStartup {
    static func prepare() throws {
        var limit = rlimit(rlim_cur: 0, rlim_max: 0)
        guard setrlimit(RLIMIT_CORE, &limit) == 0 else {
            throw StartupError(description: "cannot disable core dumps (errno \(errno))")
        }
        guard getrlimit(RLIMIT_CORE, &limit) == 0 else {
            throw StartupError(description: "cannot verify that core dumps are disabled (errno \(errno))")
        }
        guard limit.rlim_cur == 0, limit.rlim_max == 0 else {
            throw StartupError(description: "core dumps are still enabled")
        }
        do {
            try SecureBytes(count: 1).wipe()
        } catch {
            throw StartupError(description: "cannot lock memory for the vault: \(error)")
        }
    }
}
