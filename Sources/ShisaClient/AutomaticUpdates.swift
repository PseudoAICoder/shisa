import CoreFoundation
import Darwin
import Foundation
import ShisaCore

/// The app's daily update check, as `launchd` and the app's preferences show it.
public enum AutomaticUpdates {
    public static let maxAge: TimeInterval = 3 * 86_400

    /// The preference in which Sparkle keeps the time of its last check.
    static let lastCheckKey = "SULastCheckTime"

    /// The time of the app's last update check, or nil when it made none.
    public static func lastCheck(app: String = BuildIdentity.current.app) -> Date? {
        CFPreferencesAppSynchronize(app as CFString)
        return CFPreferencesCopyAppValue(lastCheckKey as CFString, app as CFString) as? Date
    }

    /// When the pkg put this copy on the disk. The modification time is the time of the build, so this is the time of
    /// the last change of the file's record.
    static func installed(app: String) -> Date? {
        var info = stat()
        guard lstat(app + "/Contents/Info.plist", &info) == 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(info.st_ctimespec.tv_sec))
    }

    static func check(
        placement: InstallPlacement, layout: InstallLayout, uid: uid_t, runner: any CommandRunner, lastCheck: Date?, installed: Date?,
        now: Date
    ) -> DoctorCheck {
        guard case .installed = placement else {
            return DoctorCheck(.automaticUpdates, status: .pass, detail: "not checked: this shisa is not the installed one")
        }
        let label = layout.appAgentLabel
        guard runner.run("/bin/launchctl", ["print", "gui/\(uid)/\(label)"]).status == 0 else {
            return DoctorCheck(
                .automaticUpdates, status: .warn, detail: "the app's background item \(label) is not loaded, so Shisa does not look for updates",
                fix: "Allow Shisa in System Settings > General > Login Items & Extensions; if it is allowed there, run "
                    + "`\(ShellText.quoted(layout.appExecutable)) --register`", pane: .loginItems)
        }
        let fix = "Choose Check for Updates in the Shisa menu; the message shows why a check does not work"
        guard let lastCheck else {
            if let installed, now.timeIntervalSince(installed) >= maxAge {
                return DoctorCheck(.automaticUpdates, status: .warn, detail: "no check since the install \(age(of: installed, now: now))", fix: fix)
            }
            return DoctorCheck(.automaticUpdates, status: .pass, detail: "on; no check yet, the app makes the first one by itself")
        }
        guard now.timeIntervalSince(lastCheck) < maxAge else {
            return DoctorCheck(.automaticUpdates, status: .warn, detail: "the last check was \(age(of: lastCheck, now: now))", fix: fix)
        }
        return DoctorCheck(.automaticUpdates, status: .pass, detail: "on; the last check was \(age(of: lastCheck, now: now))")
    }

    static func age(of date: Date, now: Date) -> String {
        let hours = max(0, Int(now.timeIntervalSince(date) / 3600))
        switch hours {
        case 0: return "less than 1 hour ago"
        case 1: return "1 hour ago"
        case ..<48: return "\(hours) hours ago"
        default: return "\(hours / 24) days ago"
        }
    }
}
