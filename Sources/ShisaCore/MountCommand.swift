/// The command that mounts a folder with our FSKit module, as the user and without `sudo` (install spec 6.6).
/// `nobrowse` keeps the volume off the desktop and out of the Finder sidebar.
public struct MountCommand: Equatable, Sendable {
    public static let executable = "/sbin/mount"

    public static let moduleDisabledSign = "is disabled"
    public static let moduleRefusedSign = "Unable to invoke task"

    /// `mount` ends each failure with the refused sign. Only with no other error before it does it mean that the module is off.
    public static func showsModuleOff(_ reason: String) -> Bool {
        reason.contains(moduleDisabledSign) || reason.contains(moduleRefusedSign) && !reason.contains("\n")
    }

    public let source: String
    public let mountPoint: String
    public let fileSystem: String

    public init(source: String, mountPoint: String, fileSystem: String = BuildIdentity.current.fileSystemShortName) {
        self.source = source
        self.mountPoint = mountPoint
        self.fileSystem = fileSystem
    }

    public var arguments: [String] { ["-F", "-t", fileSystem, "-o", "rdonly,nobrowse", source, mountPoint] }
}
