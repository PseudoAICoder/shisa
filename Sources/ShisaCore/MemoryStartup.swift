import Darwin

public enum MemoryStartup {
    private struct PreparationError: Error, CustomStringConvertible {
        let description: String
    }

    /// Reserves locked memory for control connections before the daemon can issue grants.
    public static func prepareForDaemon() throws {
        try prepare()
        do {
            try SecureBytes.prepareControlReserve()
        } catch {
            throw PreparationError(description: "cannot lock memory for control connections: \(error)")
        }
    }

    /// Disables core dumps and checks that the process can allocate locked memory.
    public static func prepare() throws {
        var limit = rlimit(rlim_cur: 0, rlim_max: 0)
        guard setrlimit(RLIMIT_CORE, &limit) == 0 else {
            throw PreparationError(description: "cannot disable core dumps (errno \(errno))")
        }
        guard getrlimit(RLIMIT_CORE, &limit) == 0 else {
            throw PreparationError(description: "cannot verify that core dumps are disabled (errno \(errno))")
        }
        guard limit.rlim_cur == 0, limit.rlim_max == 0 else {
            throw PreparationError(description: "core dumps are still enabled")
        }
        do {
            try SecureBytes(count: 1).wipe()
        } catch {
            throw PreparationError(description: "cannot lock memory for the vault: \(error)")
        }
    }
}
