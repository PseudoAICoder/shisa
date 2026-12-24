import Darwin
import Foundation
import Security

/// The root-owned record that `preinstall` writes next to the installed app when it makes a hold copy (install spec
/// 6.8). The hold folder is in the user's home, so any process of the user can make it; only this record,
/// which the user cannot write, makes the daemon wait for an update. It counts for `limitSeconds` from `started`, so
/// removing and making the hold folder again does not extend the wait.
public struct UpdateHoldMarker: Equatable, Sendable {
    public static let limitSeconds = TimeInterval(MountSupervisor.holdWaitLimitTicks)
    public static let futureSlackSeconds: TimeInterval = 60

    public var hold: String
    public var started: TimeInterval

    public init(hold: String, started: TimeInterval) {
        self.hold = hold
        self.started = started
    }

    /// The `hold=<folder>` and `started=<seconds since 1970>` lines that `preinstall` writes.
    public static func parse(_ text: String) -> UpdateHoldMarker? {
        var hold: String?
        var started: TimeInterval?
        for line in text.split(separator: "\n") {
            if line.hasPrefix("hold="), hold == nil {
                hold = String(line.dropFirst("hold=".count))
            } else if line.hasPrefix("started="), started == nil, let seconds = Int(line.dropFirst("started=".count)) {
                started = TimeInterval(seconds)
            } else {
                return nil
            }
        }
        guard let hold, let started else { return nil }
        return UpdateHoldMarker(hold: hold, started: started)
    }

    public enum Verdict: Equatable, Sendable {
        case current(started: TimeInterval)
        case missing
        case notRootOnly
        case unreadable
        case otherHold
        case expired
    }

    /// Whether the marker makes the hold folder `hold` count at `now`: the marker is a regular file owned by root that
    /// no group or other user can write, in a folder with the same rules, names `hold`, and is younger than
    /// `limitSeconds`.
    public static func verdict(marker: FileStatus?, folder: FileStatus?, contents: String?, hold: String, now: TimeInterval) -> Verdict {
        guard let marker else { return .missing }
        guard marker.kind == .file, marker.owner == 0, !marker.groupOrOtherCanWrite,
              let folder, folder.kind == .directory, folder.owner == 0, !folder.groupOrOtherCanWrite
        else { return .notRootOnly }
        guard let parsed = contents.flatMap(parse) else { return .unreadable }
        guard parsed.hold == hold else { return .otherHold }
        guard parsed.started <= now + futureSlackSeconds, now - parsed.started < limitSeconds else { return .expired }
        return .current(started: parsed.started)
    }

    public static func verdict(layout: InstallLayout, hold: String, now: TimeInterval = Date().timeIntervalSince1970,
                               files: any FileStatusProvider = FileStatusReader(),
                               read: (String) -> String? = { try? String(contentsOfFile: $0, encoding: .utf8) }) -> Verdict {
        let marker = files.status(layout.holdMarker)
        let contents = marker?.kind == .file ? read(layout.holdMarker) : nil
        return verdict(marker: marker, folder: files.status(layout.folder), contents: contents, hold: hold, now: now)
    }
}

/// The processes that install Shisa: Apple's `installer` and Installer.app, and Sparkle's `Autoupdate` of our team.
/// A process counts only when its code meets the requirement for its name, so a process that only takes the name
/// does not keep the hold.
public enum InstallerProcesses {
    public static let appleInstaller = "anchor apple"
    public static let sparkleAutoupdate = "anchor apple generic and certificate leaf[subject.OU] = \"\(BuildIdentity.teamID)\""

    public static func requirement(name: String) -> String? {
        switch name {
        case "installer", "Installer": appleInstaller
        case "Autoupdate": sparkleAutoupdate
        default: nil
        }
    }

    public static func running(
        _ processes: [(pid: pid_t, name: String)] = list(),
        meets: (pid_t, String) -> Bool = meets
    ) -> Bool {
        processes.contains { process in
            requirement(name: process.name).map { meets(process.pid, $0) } ?? false
        }
    }

    public static func running(
        layout: InstallLayout,
        holdStarted: TimeInterval,
        files: any FileStatusProvider = FileStatusReader(),
        read: (String) -> String? = { try? String(contentsOfFile: $0, encoding: .utf8) },
        identity: (pid_t) -> (owner: uid_t, started: Int64)? = identity,
        legacy: () -> Bool = { running() }
    ) -> Bool {
        let path = layout.holdProcess
        guard let info = files.status(path), info.kind == .file, info.owner == 0, !info.groupOrOtherCanWrite,
              let fields = read(path)?.split(whereSeparator: \.isWhitespace), fields.count == 3,
              let markerStart = Int64(fields[0]), TimeInterval(markerStart) == holdStarted,
              let pid = pid_t(fields[1]), pid > 1,
              let processStart = Int64(fields[2]), processStart > 0, processStart <= markerStart
        else { return legacy() }
        guard let process = identity(pid) else { return false }
        return process.owner == 0 && process.started == processStart
    }

    public static func identity(_ pid: pid_t) -> (owner: uid_t, started: Int64)? {
        var query = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        guard sysctl(&query, u_int(query.count), &info, &size, nil, 0) == 0,
              size == MemoryLayout<kinfo_proc>.size, info.kp_proc.p_stat != SZOMB
        else { return nil }
        return (info.kp_eproc.e_ucred.cr_uid, Int64(info.kp_proc.p_un.__p_starttime.tv_sec))
    }

    public static func meets(_ pid: pid_t, _ requirementText: String) -> Bool {
        var code: SecCode?
        var requirement: SecRequirement?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(requirementText as CFString, [], &requirement) == errSecSuccess, let requirement
        else { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    public static func list() -> [(pid: pid_t, name: String)] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let filled = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard filled > 0 else { return [] }
        var processes: [(pid: pid_t, name: String)] = []
        var buffer = [CChar](repeating: 0, count: Int(MAXCOMLEN) * 2 + 1)
        for pid in pids.prefix(Int(filled)) where pid > 0 {
            let length = proc_name(pid, &buffer, UInt32(buffer.count))
            guard length > 0 else { continue }
            processes.append((pid, String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)))
        }
        return processes
    }
}
