/// The arguments of the app's executable (Mac app spec 5.3).
public enum AppArguments: Equatable, Sendable {
    case menuBar
    case window(part: String?)
    case setup
    case register
    case unregister
    case unregisterAgents
    /// The last step of an uninstall, from `uninstall-root.sh`: launchd then stops the app.
    case unregisterApp
    /// Runs `uninstall-root.sh` of the installed bundle after the administrator prompt of macOS (Mac app spec 5.11).
    case uninstallRoot
    case status
    case ping
    case checkUpdates
    case probeUpdates
    case updateStatus

    /// What the launcher gives to the app.
    public static let openWindow = "--window"
    /// What the app gives to the process that asks for the administrator password.
    public static let removeInstall = "--uninstall-root"

    public static let usage = "usage: Shisa [--window [part] | --setup | --register | --unregister | --unregister-agent | --unregister-app | --uninstall-root | --status | --ping"
        + " | --check-updates | --probe-updates | --update-status]"

    /// The command in `arguments` (without the executable), or nil when they are not valid.
    public init?(_ arguments: [String]) {
        if arguments.first == Self.openWindow, arguments.count <= 2 {
            self = .window(part: arguments.dropFirst().first)
            return
        }
        switch arguments {
        case []: self = .menuBar
        case ["--setup"]: self = .setup
        case ["--register"]: self = .register
        case ["--unregister"]: self = .unregister
        case ["--unregister-agent"]: self = .unregisterAgents
        case ["--unregister-app"]: self = .unregisterApp
        case [Self.removeInstall]: self = .uninstallRoot
        case ["--status"]: self = .status
        case ["--ping"]: self = .ping
        case ["--check-updates"]: self = .checkUpdates
        case ["--probe-updates"]: self = .probeUpdates
        case ["--update-status"]: self = .updateStatus
        default: return nil
        }
    }
}
