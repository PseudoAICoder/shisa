import Darwin
import Foundation
import Testing

/// Runs the real preinstall, postinstall and uninstall-root.sh on fake bundles in a temporary folder. The functions and
/// tools that need root, launchd or a signature are replaced.
final class PkgMac {
    struct Run {
        var status: Int32
        var output: String
    }

    enum Bundle: String {
        case beforeTheApp = "0.2.16"
        case earlier
        case new
        case badSignature = "bad"

        var hasApp: Bool { self != .beforeTheApp }
    }

    let root: URL
    static let daemon = "tech.samma.apps.shisa.debug.daemon"
    static let app = "tech.samma.apps.shisa.debug.app"

    static let overrides = #"""

        eval "real_$(sed -n '/^shisa_layout() {/,/^}/p' "$LIBRARY")"
        shisa_layout() {
          real_shisa_layout "$@" || return 1
          folder="$T/Library/Shisa Debug"
          app="$folder/Shisa.app"
          app_executable="$app/Contents/MacOS/Shisa"
          app_agent_plist="$app/Contents/Library/LaunchAgents/$app_agent_label.plist"
          bundle_launcher="$app/Contents/Helpers/ShisaLauncher.app"
          manual_target="$app/Contents/Resources/shisa.1"
          manual_link="$T/man/shisa-debug.1"
          launcher="$T/Applications/Shisa Debug.app"
          launcher_work="$folder/.launcher"
          command_folder="$T/bin"
          log_folder="$T/Logs"
          install_log="$log_folder/install.log"
          install_result="$log_folder/last-install"
          legacy_hold_folder="$folder/.update-hold"
          hold_marker="$folder/update-hold.marker"
          hold_process="$folder/update-hold.process"
          incoming_folder="$folder/.incoming"
          incoming_app="$incoming_folder/Shisa.app"
          previous_folder="$folder/.previous"
          previous_app="$previous_folder/Shisa"
          root_uid=$(/usr/bin/id -u)
          register_tries=0
        }
        find_user() {
          if [ -e "$T/no-console-user" ]; then
            user="" uid="" home=""
          else
            user=me uid=501 home="$T/home"
            set_hold_paths
          fi
        }
        registration_user() { echo me; }
        ps() { [ ! -e "$T/no-process-clock" ] && echo "Mon Dec 21 12:00:00 2026"; }
        sw_vers() { echo "${TEST_MACOS_VERSION-27.0}"; }
        dscl() { echo "NFSHomeDirectory: $T/home"; }
        id() { case "$*" in -u) echo "${FAKE_ID:-501}" ;; -un*) echo "user$2" ;; *) echo 501 ;; esac; }
        chown() { :; }
        sleep() {
          [ "$1" != 0.25 ] || /bin/sleep 0.02
        }
        sudo() { shift 2; "$@"; }
        security() { return 1; }
        defaults() { echo "defaults $*" >>"$T/calls"; }
        pkgutil() {
          case "$1" in
            --pkg-info) [ -e "$T/receipt" ] ;;
            --forget) rm -f "$T/receipt" ;;
            *) return 1 ;;
          esac
        }
        lsof() { cat "$T/processes" 2>/dev/null; }
        codesign() {
          eval "path=\${$#}"
          case "$*" in *'.launcher"'*) [ -e "$path/version" ] ;; *) [ -e "$path/Contents/version" ] && [ ! -e "$path/bad" ] ;; esac
        }
        mv() {
          eval "to=\${$#}"
          if [ -e "$T/no-commit" ] && [ "$1" = "$incoming_app" ]; then return 1; fi
          if [ -e "$T/swap-launcher" ] && [ "$to" = "$launcher_work/old" ]; then
            /bin/rm -rf "$launcher" && mkdir -p "$launcher/Contents" && echo "an app of somebody" >"$launcher/Contents/file"
          fi
          if [ -e "$T/no-put-back" ]; then
            case "$*" in *"$launcher_work/old "*) return 1 ;; esac
          fi
          if [ -e "$T/no-launcher-move" ] && [ "$to" = "$launcher" ]; then
            case "$*" in *new.app*) return 1 ;; esac
          fi
          /bin/mv "$@"
        }
        rm() {
          eval "target=\${$#}"
          if [ -e "$T/no-clear" ] && [ "$target" = "$launcher_work" ] && [ -d "$target" ]; then return 1; fi
          /bin/rm "$@"
        }
        launchctl() {
          echo "launchctl $*" >>"$T/calls"
          case "$1" in
            print) [ -e "$T/loaded/${2##*/}" ] ;;
            bootout) rm -f "$T/loaded/${2##*/}" ;;
            kickstart) [ -e "$T/loaded/${2##*/}" ] ;;
          esac
        }
        open() {
          echo "open $*" >>"$T/calls"
          case "$*" in
            *--register) "$app_executable" --register ;;
            *--setup) "$app_executable" --setup ;;
          esac
        }
        [ ! -e "$T/short-registration-timeout" ] || register_wait_ticks=10
        as_user() {
          case "$1" in
            "$pluginkit") [ "$2" != -m ] || printf '            Path = %s\n' "$app/$module_suffix" ;;
            "$lsregister") ;;
            pgrep | pkill) return 1 ;;
            *) "$@" ;;
          esac
        }
        break_files_of() {
          [ "$1" != as_user ] || shift
          case "$1" in
            rm) ;;
            ditto) "$@" ;;
            *) return 0 ;;
          esac
          eval "broken=\${$#}"
          find "$broken" -name version -delete 2>/dev/null
        }
        stop_at_step() {
          case "${FUNCNAME[1]:-}" in mv | rm | launchctl | as_user | pkgutil) return 0 ;; esac
          case "$1" in
            launchctl\ print* | as_user\ pgrep* | as_user\ test* | as_user\ *pluginkit*\ -m* | *'"$T/'*) return 0 ;;
            rm\ * | mv\ * | ditto\ * | mkdir\ * | ln\ * | touch\ * | chmod\ * | launchctl\ * | as_user\ * | printf\ * | pkgutil\ --forget*) ;;
            *) return 0 ;;
          esac
          step=0
          if [ -f "$T/step" ]; then read -r step <"$T/step"; fi
          step=$((step + 1))
          echo "$step" >"$T/step"
          [ "$step" = "$STOP_AT" ] || return 0
          echo "$1" >"$T/stopped"
          [ "$STOP_KIND" != during ] || eval "break_files_of $1"
          kill -9 $$
          exit 137
        }
        if [ -n "${STOP_AT:-}" ]; then
          echo 0 >"$T/step"
          set -T
          trap 'stop_at_step "$BASH_COMMAND"' DEBUG
        fi
        """#

    static let appProgram = #"""
        #!/bin/sh
        contents="${0%/MacOS/Shisa}"
        echo "Shisa $*" >>"$T/calls"
        case "$1" in
          --register|--setup)
            if [ -e "$T/register-app-waits" ]; then
              touch "$T/loaded/\#(daemon)"
              printf 'register-result\t%s\tenabled\n' "\#(daemon)"
              printf 'register-result\t%s\trequiresApproval\n' "\#(app)"
              exit 1
            fi
            if [ -e "$T/register-hangs" ]; then
              touch "$T/loaded/\#(daemon)"
              printf 'register-result\t%s\tenabled\n' "\#(daemon)"
              echo "$$" >"$T/registration-pid"
              exec /bin/sleep 60
            fi
            [ ! -e "$T/register-does-not-load" ] || exit 0
            touch "$T/loaded/\#(daemon)"
            [ ! -f "$contents/Library/LaunchAgents/\#(app).plist" ] || touch "$T/loaded/\#(app)" ;;
          --unregister-agent) rm -f "$T/loaded/"* "$T/register-does-not-load" ;;
          --unregister-app) rm -f "$T/loaded/\#(app)" ;;
          --status) echo enabled ;;
        esac
        """#

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "shisa-pkg-\(UUID().uuidString)")
        for folder in ["Library/Shisa Debug", "Applications", "bin", "man", "loaded", "home/Library/Application Support/tech.samma.apps.shisa.debug", "scripts/pkg"] {
            try FileManager.default.createDirectory(at: root.appending(path: folder), withIntermediateDirectories: true)
        }
        let library = try PkgScripts.text("postinstall-lib.sh") + Self.overrides
        let uninstaller = try String(contentsOf: PkgScripts.folder.deletingLastPathComponent().appending(path: "uninstall-root.sh"), encoding: .utf8)
        try write("scripts/uninstall-root.sh", uninstaller)
        for (name, text) in try [("postinstall-lib.sh", library), ("preinstall", PkgScripts.text("preinstall")),
                                 ("postinstall", PkgScripts.text("postinstall")), ("pkg.conf", "flavor=debug\nteam_id=DUH2FZN555\nbundle_id=tech.samma.apps.shisa\nminimum_macos=27.0\ninstalled_app_date=202001010000\n")] {
            try write("scripts/pkg/\(name)", text)
        }
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func path(_ relative: String) -> String { root.appending(path: relative).path(percentEncoded: false) }
    func exists(_ relative: String) -> Bool { (try? FileManager.default.attributesOfItem(atPath: path(relative))) != nil }
    func text(_ relative: String) -> String? { try? String(contentsOfFile: path(relative), encoding: .utf8) }
    func link(_ relative: String) -> String? { try? FileManager.default.destinationOfSymbolicLink(atPath: path(relative)) }

    func write(_ relative: String, _ text: String, executable: Bool = false) throws {
        let file = root.appending(path: relative)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
        if executable { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path(percentEncoded: false)) }
    }

    func putPayload(_ bundle: Bundle) throws {
        let contents = Self.incoming + "/Contents/"
        try write(contents + "version", bundle.rawValue)
        try write(contents + "Info.plist", Self.info)
        try write(contents + "Resources/uninstall-root.sh", try #require(text("scripts/uninstall-root.sh")))
        try write(contents + "Resources/pkg/postinstall-lib.sh", try #require(text("scripts/pkg/postinstall-lib.sh")))
        try write(contents + "MacOS/Shisa", Self.appProgram, executable: true)
        try write(contents + "Helpers/shisa", "#!/bin/sh\n", executable: true)
        try write(contents + "Helpers/shisa-verify-release", "#!/bin/sh\nexit 0\n", executable: true)
        try write(contents + "Resources/shisa.1", ".Dt SHISA 1\n")
        try write(contents + "Extensions/ShisaFS.appex/x", "")
        if bundle.hasApp {
            try write(contents + "Helpers/ShisaLauncher.app/version", bundle.rawValue)
            try write(contents + "Library/LaunchAgents/\(Self.app).plist", "")
        }
        if bundle == .badSignature { try write(Self.incoming + "/bad", "") }
    }

    static let info = """
        <plist version="1.0"><dict>
        <key>CFBundleIdentifier</key><string>tech.samma.apps.shisa.debug</string>
        <key>ShisaTeamIdentifier</key><string>DUH2FZN555</string>
        <key>ShisaBaseBundleIdentifier</key><string>tech.samma.apps.shisa</string>
        </dict></plist>
        """
    static let installed = "Library/Shisa Debug/Shisa.app"
    static let incoming = "Library/Shisa Debug/.incoming/Shisa.app"
    static let launcher = "Applications/Shisa Debug.app"

    @discardableResult
    func run(_ script: String, _ arguments: [String], environment: [String: String] = [:]) throws -> Run {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = [path(script)] + arguments
        process.environment = ["T": root.path(percentEncoded: false), "LIBRARY": PkgScripts.library, "INSTALLER_TEMP": path("tmp"), "PATH": "/usr/bin:/bin"]
            .merging(environment) { $1 }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Run(status: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
    }

    /// The installer sets a new date on the bundle at the payload path after `postinstall` ended, when it is still there.
    private func dateThePayload() throws {
        guard exists(Self.incoming) else { return }
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: path(Self.incoming))
    }

    enum Script: CaseIterable { case preinstall, postinstall }

    /// Ends a script as `kill -9` does: before its step number `step`, or with the files of that step half removed or
    /// half copied. A step is a command that changes something.
    struct Stop: CustomStringConvertible {
        enum Kind: String, CaseIterable { case before, during }
        var step: Int
        var kind: Kind

        var environment: [String: String] { ["STOP_AT": String(step), "STOP_KIND": kind.rawValue] }
        var description: String { "\(kind.rawValue) step \(step)" }
    }

    /// The command at which the last run stopped, or nil when it came to its end.
    var stoppedAt: String? { text("stopped")?.trimmingCharacters(in: .newlines) }

    func install(_ bundle: Bundle, manifest: Bool = true, stop: Stop? = nil, in script: Script = .postinstall) throws -> Run {
        try? FileManager.default.removeItem(atPath: path("stopped"))
        try? FileManager.default.removeItem(atPath: path("tmp"))
        try FileManager.default.createDirectory(atPath: path("tmp"), withIntermediateDirectories: true)
        let pending = "home/Library/Application Support/tech.samma.apps.shisa.debug/pending-manifest.json"
        if manifest { try write(pending, "{}") } else { try? FileManager.default.removeItem(atPath: path(pending)) }
        try? FileManager.default.removeItem(atPath: path("calls"))
        let before = try run("scripts/pkg/preinstall", ["x.pkg", "/", "/"], environment: script == .preinstall ? stop?.environment ?? [:] : [:])
        guard before.status == 0 else { return before }
        try putPayload(bundle)
        let after = try run("scripts/pkg/postinstall", ["x.pkg", "/", "/"], environment: script == .postinstall ? stop?.environment ?? [:] : [:])
        try dateThePayload()
        return Run(status: after.status, output: before.output + after.output)
    }

    func uninstallRoot(stop: Stop? = nil) throws -> Run {
        try? FileManager.default.removeItem(atPath: path("stopped"))
        let bundle = exists(Self.installed) ? Self.installed : Self.incoming
        let script = bundle + "/Contents/Resources/uninstall-root.sh"
        return try run(script, ["--debug"], environment: ["FAKE_ID": "0"].merging(stop?.environment ?? [:]) { $1 })
    }

    /// `shisa uninstall` as the user, which comes before the uninstall as root.
    func unregisterDaemon() { try? FileManager.default.removeItem(atPath: path("loaded/\(Self.daemon)")) }

    var version: String? { exists(Self.installed + "/bad") ? "bad" : text(Self.installed + "/Contents/version") }
    var keptVersion: String? { exists("Library/Shisa Debug/.previous/Shisa/bad") ? "bad" : text("Library/Shisa Debug/.previous/Shisa/Contents/version") }

    /// Each file and link of Shisa outside the hold copy, with the version that a `version` file names.
    func installedFiles() throws -> Set<String> {
        var files: Set<String> = []
        for folder in ["Library/Shisa Debug", "Applications", "bin", "man"] {
            for item in try FileManager.default.subpathsOfDirectory(atPath: path(folder)) {
                let relative = folder + "/" + item
                guard !["update-hold.marker", "update-hold.process"].contains(item) else { continue }
                files.insert(relative + (relative.hasSuffix("/version") ? "=" + (text(relative) ?? "") : "") + (link(relative).map { "->" + $0.replacingOccurrences(of: path(""), with: "") } ?? ""))
            }
        }
        return files
    }

    var calls: String { text("calls") ?? "" }
    var loaded: Set<String> { Set((try? FileManager.default.contentsOfDirectory(atPath: path("loaded"))) ?? []) }
}

@Suite struct PkgRunTests {
    @Test func aFirstInstallPutsTheLauncherAndOpensTheSetupAssistant() throws {
        let mac = try PkgMac()
        let run = try mac.install(.new, manifest: false)
        #expect(run.status == 0, "\(run.output)")
        #expect(mac.text(PkgMac.launcher + "/version") == "new")
        #expect(mac.link("bin/shisa-debug") == mac.path(PkgMac.installed + "/Contents/Helpers/shisa"))
        #expect(mac.loaded == [PkgMac.daemon, PkgMac.app])
        #expect(mac.calls.components(separatedBy: "\n").filter { $0.hasPrefix("open ") }.count == 1)
        #expect(mac.calls.contains("--args --setup"))
        #expect(!mac.calls.contains("--register"))
        #expect(!mac.calls.contains("kickstart"))
        #expect(!mac.exists("Library/Shisa Debug/.launcher") && !mac.exists("Library/Shisa Debug/.incoming"))
    }

    @Test func unavailableProcessIdentityKeepsTheHold() throws {
        let mac = try PkgMac()
        #expect(try mac.install(.earlier, manifest: false).status == 0)
        try mac.write("no-process-clock", "")
        let run = try mac.install(.new)
        #expect(run.status == 0, "\(run.output)")
        #expect(run.output.contains("could not identify this postinstall process"))
        #expect(mac.exists("home/Library/Application Support/tech.samma.apps.shisa.debug/update-hold/Shisa.app"))
        #expect(mac.exists("Library/Shisa Debug/update-hold.marker"))
        #expect(!mac.exists("Library/Shisa Debug/update-hold.process"))
    }

    @Test func aFirstInstallWithNoConsoleUserLeavesSetupForFirstLaunch() throws {
        let mac = try PkgMac()
        try mac.write("no-console-user", "")
        let run = try mac.install(.new, manifest: false)
        #expect(run.status == 0, "\(run.output)")
        #expect(mac.version == "new")
        #expect(mac.loaded.isEmpty)
        #expect(!mac.calls.contains("open "))
        #expect(run.output.contains("the setup opens when a user opens Shisa"))
    }

    @Test func anInstallWithNoPayloadKeepsTheEarlierVersion() throws {
        let mac = try PkgMac()
        #expect(try mac.install(.earlier).status == 0)
        #expect(try mac.run("scripts/pkg/preinstall", ["x.pkg", "/", "/"]).status == 0)
        let run = try mac.run("scripts/pkg/postinstall", ["x.pkg", "/", "/"])
        #expect(run.status == 1)
        #expect(run.output.contains("the installer put no app at"))
        #expect(mac.text(PkgMac.installed + "/Contents/version") == "earlier")
        #expect(mac.loaded == [PkgMac.daemon, PkgMac.app])
    }

    @Test func aStalePayloadOfAStoppedInstallIsRemoved() throws {
        let mac = try PkgMac()
        try mac.write(PkgMac.incoming + "/stale", "")
        #expect(try mac.install(.new, manifest: false).status == 0)
        #expect(!mac.exists(PkgMac.installed + "/stale"))
    }

    @Test(arguments: ["26.9.9", "27.0", "27.0.1", "28.0", ""])
    func preinstallChecksMacOSBeforeRemovingStalePayload(version: String) throws {
        let mac = try PkgMac()
        let stalePayload = PkgMac.incoming + "/stale"
        try mac.write(stalePayload, "")
        let run = try mac.run("scripts/pkg/preinstall", ["x.pkg", "/", "/"], environment: ["TEST_MACOS_VERSION": version])
        let supported = ["27.0", "27.0.1", "28.0"].contains(version)
        #expect(run.status == (supported ? 0 : 1), "\(run.output)")
        #expect(mac.exists(stalePayload) == !supported)
        if version == "26.9.9" {
            #expect(run.output.contains("Shisa requires macOS 27.0 or later"))
        }
    }

    @Test func theInstalledAppHasAnOldDateSoItsStartsDoNotRegisterTheModuleAgain() throws {
        let mac = try PkgMac()
        func age() throws -> TimeInterval {
            let attributes = try FileManager.default.attributesOfItem(atPath: mac.path(PkgMac.installed))
            return Date().timeIntervalSince(try #require(attributes[.modificationDate] as? Date))
        }
        #expect(try mac.install(.earlier).status == 0)
        #expect(try age() > 1800)
        #expect(try mac.install(.new).status == 0)
        #expect(try age() > 1800)
        #expect(try mac.install(.badSignature).status == 1)
        #expect(try age() > 1800)
        #expect(!mac.exists(PkgMac.incoming))
    }

    @Test func aFailedFirstInstallLeavesNothing() throws {
        let mac = try PkgMac()
        let run = try mac.install(.badSignature, manifest: false)
        #expect(run.status == 1)
        for item in [PkgMac.installed, PkgMac.launcher, "bin/shisa-debug", "man/shisa-debug.1"] { #expect(!mac.exists(item), "\(item)") }
        #expect(mac.loaded.isEmpty)
        #expect(!mac.calls.contains("--setup"))
    }

    @Test func aFailedFirstInstallLeavesWhatWasThereBefore() throws {
        let mac = try PkgMac()
        try mac.write(PkgMac.launcher + "/Contents/file", "an app of somebody")
        for link in ["bin/shisa-debug", "man/shisa-debug.1"] {
            try FileManager.default.createSymbolicLink(atPath: mac.path(link), withDestinationPath: "/somebody")
        }
        let run = try mac.install(.badSignature, manifest: false)
        #expect(run.status == 1)
        #expect(mac.text(PkgMac.launcher + "/Contents/file") == "an app of somebody", "\(run.output)")
        #expect(mac.link("bin/shisa-debug") == "/somebody" && mac.link("man/shisa-debug.1") == "/somebody")
        #expect(!mac.exists(PkgMac.installed))
    }

    @Test func anAppOfSomebodyAtTheLauncherPathIsKeptBesideTheLauncher() throws {
        let mac = try PkgMac()
        for (index, kept) in ["Applications/Shisa Debug (other).app", "Applications/Shisa Debug (other 2).app"].enumerated() {
            try? FileManager.default.removeItem(atPath: mac.path(PkgMac.launcher))
            try mac.write(PkgMac.launcher + "/Contents/file", "app \(index)")
            let run = try mac.install(.new, manifest: index > 0)
            #expect(run.status == 0, "\(run.output)")
            #expect(mac.text(PkgMac.launcher + "/version") == "new")
            #expect(mac.text(kept + "/Contents/file") == "app \(index)")
            #expect(!mac.exists("Library/Shisa Debug/.launcher"))
        }
    }

    @Test func aLauncherThatCannotBePlacedKeepsTheEarlierOne() throws {
        let mac = try PkgMac()
        #expect(try mac.install(.earlier, manifest: false).status == 0)
        try mac.write("no-launcher-move", "")
        let run = try mac.install(.new)
        #expect(run.status == 0)
        #expect(run.output.contains("cannot put the launcher"))
        #expect(mac.text(PkgMac.launcher + "/version") == "earlier", "\(run.output)")
        #expect(!mac.exists("Library/Shisa Debug/.launcher"))
    }

    @Test func theUninstallLeavesAnAppOfSomebodyAtTheLauncherPath() throws {
        let mac = try PkgMac()
        #expect(try mac.install(.new, manifest: false).status == 0)
        try FileManager.default.removeItem(atPath: mac.path("loaded/\(PkgMac.daemon)"))
        try FileManager.default.removeItem(atPath: mac.path(PkgMac.launcher))
        try mac.write(PkgMac.launcher + "/Contents/file", "keep")
        #expect(try mac.uninstallRoot().status == 0)
        #expect(mac.text(PkgMac.launcher + "/Contents/file") == "keep")
    }

    @Test func aFirstInstallThatFailsAtTheLinksRemovesWhatItMade() throws {
        let mac = try PkgMac()
        try mac.write("bin/shisa-debug/file", "a folder of somebody")
        let run = try mac.install(.new, manifest: false)
        #expect(run.status == 1)
        #expect(!mac.exists(PkgMac.installed) && !mac.exists(PkgMac.launcher))
        #expect(mac.exists("bin/shisa-debug/file"))
    }

    @Test(arguments: [PkgMac.Bundle.beforeTheApp, .earlier])
    func anUpdateReplacesTheLauncherAndStartsBothAgents(from: PkgMac.Bundle) throws {
        let mac = try PkgMac()
        #expect(try mac.install(from, manifest: false).status == 0)
        #expect(mac.exists(PkgMac.launcher) == from.hasApp)
        let run = try mac.install(.new)
        #expect(run.status == 0, "\(run.output)")
        #expect(mac.text(PkgMac.installed + "/Contents/version") == "new")
        #expect(mac.text(PkgMac.launcher + "/version") == "new")
        #expect(mac.loaded == [PkgMac.daemon, PkgMac.app])
        #expect(mac.calls.components(separatedBy: "\n").filter { $0 == "Shisa --register" }.count == 1)
        #expect(mac.calls.components(separatedBy: "\n").filter { $0 == "launchctl kickstart gui/501/\(PkgMac.app)" }.count == 1)
        #expect(!mac.calls.contains("Shisa --status"))
        #expect(!mac.calls.contains("--args --register"))
        #expect(run.output.contains("\(PkgMac.daemon) registration: loaded"))
        #expect(run.output.contains("\(PkgMac.app) registration: loaded"))
        #expect(!mac.calls.contains("--setup"))
        #expect(mac.calls.contains("bootout gui/501/\(PkgMac.app)") == from.hasApp)
        #expect(!mac.exists("Library/Shisa Debug/.previous"))
    }

    @Test func aStopWhileTheEarlierCopyIsRemovedKeepsTheNewVersion() throws {
        let mac = try PkgMac()
        #expect(try mac.install(.earlier, manifest: false).status == 0)
        let script = try #require(mac.text("scripts/pkg/postinstall"))
        let cleanup = #"rm -rf "$previous_folder""#
        let halfRemoved = #"rm -rf "$previous_app/Contents/version"; touch "$previous_app/bad"; kill -TERM $$"#
        let stopped = script.replacingOccurrences(of: cleanup, with: halfRemoved)
        #expect(stopped != script)
        try mac.write("scripts/pkg/postinstall", stopped)
        let run = try mac.install(.new)
        #expect(run.status == 1)
        #expect(mac.text(PkgMac.installed + "/Contents/version") == "new", "\(run.output)")
        #expect(!mac.exists("Library/Shisa Debug/.previous"))
    }

    @Test(arguments: [PkgMac.Bundle.beforeTheApp, .earlier])
    func aFailedUpdateLeavesTheEarlierVersionRunning(from: PkgMac.Bundle) throws {
        let mac = try PkgMac()
        #expect(try mac.install(from, manifest: false).status == 0)
        let run = try mac.install(.badSignature)
        #expect(run.status == 1)
        #expect(run.output.contains("the verified version stays installed"))
        #expect(mac.text(PkgMac.installed + "/Contents/version") == from.rawValue)
        #expect(mac.text(PkgMac.launcher + "/version") == (from.hasApp ? from.rawValue : nil))
        #expect(mac.exists(PkgMac.launcher) == from.hasApp)
        #expect(mac.link("bin/shisa-debug") == mac.path(PkgMac.installed + "/Contents/Helpers/shisa"))
        #expect(mac.loaded == (from.hasApp ? [PkgMac.daemon, PkgMac.app] : [PkgMac.daemon]))
        #expect(mac.calls.isEmpty)
    }

    @Test func aFailedCommitRestoresAndStartsTheEarlierVersion() throws {
        let mac = try PkgMac()
        #expect(try mac.install(.earlier, manifest: false).status == 0)
        try mac.write("no-commit", "")
        let run = try mac.install(.new)
        #expect(run.status == 1, "\(run.output)")
        #expect(mac.version == "earlier" && mac.keptVersion == nil)
        #expect(mac.loaded == [PkgMac.daemon, PkgMac.app])
        #expect(mac.calls.contains("bootout") && mac.calls.contains("--register"))
    }

    @Test func aRejectedManifestDoesNotStopTheInstalledApp() throws {
        let mac = try PkgMac()
        #expect(try mac.install(.earlier).status == 0)
        let args = ["x.pkg", "/", "/"]
        #expect(try mac.run("scripts/pkg/preinstall", args).status == 0)
        #expect(mac.loaded == [PkgMac.daemon, PkgMac.app])
        try mac.putPayload(.new)
        let verifier = #"""
            #!/bin/sh
            echo "$6" >"$T/checked"
            exit 1
            """#
        try mac.write(PkgMac.incoming + "/Contents/Helpers/shisa-verify-release", verifier, executable: true)
        let before = mac.calls
        #expect(try mac.run("scripts/pkg/postinstall", args).status == 1)
        #expect(mac.calls == before)
        #expect(mac.text("checked") == mac.path(PkgMac.incoming) + "\n")
        #expect(mac.version == "earlier" && !mac.exists(PkgMac.incoming))
    }

    @Test func aCanceledChannelSwitchCannotReplaceTheInstalledApp() throws {
        let mac = try PkgMac()
        try #require(mac.install(.earlier).status == 0)
        let args = ["x.pkg", "/", "/"]
        try #require(mac.run("scripts/pkg/preinstall", args).status == 0)
        try mac.putPayload(.new)
        let verifier = #"""
            #!/bin/sh
            if [ "$1" = --manifest ]; then
                echo "shisa-verify-release: OK build 101 epoch 1 manifest abc"
                exit 0
            fi
            printf '%s\n' "$@" > "$T/authorization"
            exit 14
            """#
        try mac.write(PkgMac.incoming + "/Contents/Helpers/shisa-verify-release", verifier, executable: true)
        let before = mac.calls
        #expect(try mac.run("scripts/pkg/postinstall", args).status == 1)
        let expected = ["--authorize-update", "abc", "--previous-app", mac.path(PkgMac.installed), "--trust-store",
                        mac.path("home/Library/Application Support/tech.samma.apps.shisa.debug"), "--installer-pid"]
        let actual = try #require(mac.text("authorization")).split(separator: "\n").map(String.init)
        #expect(Array(actual.dropLast()) == expected)
        #expect((actual.last.flatMap(Int.init) ?? 0) > 1)
        #expect(mac.calls == before)
        #expect(mac.version == "earlier" && !mac.exists(PkgMac.incoming))
    }

    @Test func anUpdateWithoutAConsoleUserFailsBeforeStaging() throws {
        let mac = try PkgMac()
        #expect(try mac.install(.earlier).status == 0)
        try mac.write("no-console-user", "")
        let run = try mac.install(.new)
        #expect(run.status == 1 && !run.output.contains("postinstall:"))
        #expect(mac.version == "earlier" && mac.calls.isEmpty)
    }

    @Test func uninstallRepairsAnInterruptedSwapBeforeCheckingForTheDaemon() throws {
        let mac = try PkgMac()
        #expect(try mac.install(.earlier).status == 0)
        try mac.putPayload(.new)
        try mac.write("Library/Shisa Debug/.previous/quiet", "")
        try FileManager.default.moveItem(atPath: mac.path(PkgMac.installed), toPath: mac.path("Library/Shisa Debug/.previous/Shisa"))
        #expect(try mac.uninstallRoot().status == 1)
        #expect(mac.version == "earlier" && mac.keptVersion == nil)
    }

    @Test func anUpdateWithNoManifestKeepsTheEarlierVersion() throws {
        let mac = try PkgMac()
        #expect(try mac.install(.earlier, manifest: false).status == 0)
        #expect(try mac.install(.new, manifest: false).status == 1)
        #expect(mac.calls.isEmpty && !mac.exists(PkgMac.incoming))
        #expect(mac.text(PkgMac.installed + "/Contents/version") == "earlier")
        #expect(mac.text(PkgMac.launcher + "/version") == "earlier")
    }

    @Test func aSymlinkAtTheLauncherPathIsReplacedAndItsTargetIsNotTouched() throws {
        let mac = try PkgMac()
        try mac.write("victim/Contents/file", "keep")
        try FileManager.default.createSymbolicLink(atPath: mac.path(PkgMac.launcher), withDestinationPath: mac.path("victim"))
        let run = try mac.install(.new, manifest: false)
        #expect(run.status == 0)
        #expect(run.output.contains("which is not the Shisa launcher"))
        #expect(mac.link(PkgMac.launcher) == nil)
        #expect(mac.text(PkgMac.launcher + "/version") == "new")
        #expect(try FileManager.default.contentsOfDirectory(atPath: mac.path("victim")) == ["Contents"])
        #expect(mac.text("victim/Contents/file") == "keep")
    }

    @Test func theUninstallRemovesEverythingAndUnregistersTheAppLast() throws {
        let mac = try PkgMac()
        #expect(try mac.install(.new, manifest: false).status == 0)
        let refused = try mac.uninstallRoot()
        #expect(refused.status == 1)
        #expect(refused.output.contains("still runs for me"))
        #expect(mac.exists(PkgMac.installed) && mac.exists(PkgMac.launcher))

        try FileManager.default.removeItem(atPath: mac.path("loaded/\(PkgMac.daemon)"))
        let run = try mac.uninstallRoot()
        #expect(run.status == 0, "\(run.output)")
        for item in ["Library/Shisa Debug", PkgMac.launcher, "bin/shisa-debug", "man/shisa-debug.1", "Logs"] { #expect(!mac.exists(item), "\(item)") }
        #expect(mac.calls.contains("Shisa --unregister-app"))
        #expect(try PostinstallTests.order(mac.calls, ["Shisa --unregister-app", "defaults delete tech.samma.apps.shisa.debug"]))
        #expect(mac.loaded.isEmpty)
    }

    @Test func theUninstallLeavesWhatIsNotOurs() throws {
        let mac = try PkgMac()
        #expect(try mac.install(.new, manifest: false).status == 0)
        try FileManager.default.removeItem(atPath: mac.path("loaded/\(PkgMac.daemon)"))
        try FileManager.default.removeItem(atPath: mac.path(PkgMac.launcher))
        try mac.write("victim/file", "keep")
        try FileManager.default.createSymbolicLink(atPath: mac.path(PkgMac.launcher), withDestinationPath: mac.path("victim"))
        let run = try mac.uninstallRoot()
        #expect(run.output.contains("is not the Shisa launcher"))
        #expect(mac.text("victim/file") == "keep")
        #expect(mac.link(PkgMac.launcher) != nil)
    }

    @Test func theUninstallWorksFromInsideTheBundleThatItRemoves() throws {
        let mac = try PkgMac()
        #expect(try mac.install(.new, manifest: false).status == 0)
        try FileManager.default.removeItem(atPath: mac.path("loaded/\(PkgMac.daemon)"))
        let resources = PkgMac.installed + "/Contents/Resources/"
        let run = try mac.run(resources + "uninstall-root.sh", ["--debug"], environment: ["FAKE_ID": "0"])
        #expect(run.status == 0, "\(run.output)")
        #expect(run.output.contains("The vault"))
        #expect(!mac.exists("Library/Shisa Debug"))
    }

    @Test func rootRemovalRequiresTheInstalledBundleAndItsIdentity() throws {
        let mac = try PkgMac()
        try #require(mac.install(.new, manifest: false).status == 0)
        mac.unregisterDaemon()
        let info = PkgMac.installed + "/Contents/Info.plist"
        let script = PkgMac.installed + "/Contents/Resources/uninstall-root.sh"
        let env = ["FAKE_ID": "0"]
        #expect(try mac.run("scripts/uninstall-root.sh", ["--debug"], environment: env).status == 1)
        #expect(try mac.run(script, ["--release"], environment: env).status == 1)
        try FileManager.default.removeItem(atPath: mac.path(info))
        #expect(try mac.run(script, ["--debug"], environment: env).status == 1)
        for invalid in [
            "<plist><dict><key>CFBundleIdentifier</key><string>tech.samma.apps.shisa.debug</string></dict></plist>",
            PkgMac.info.replacingOccurrences(of: "DUH2FZN555", with: ""),
            PkgMac.info.replacingOccurrences(of: "DUH2FZN555", with: "TEST123456"),
        ] {
            try mac.write(info, invalid)
            #expect(try mac.run(script, ["--debug"], environment: env).status == 1)
        }
        try mac.write(info, PkgMac.info)
        try mac.write(PkgMac.installed + "/bad", "")
        #expect(try mac.run(script, ["--debug"], environment: env).status == 1)
        #expect(mac.exists(PkgMac.installed) && mac.exists(PkgMac.launcher))
    }

    @Test func onlyASignedStagedBundleCanFinishRemovingAMovedApp() throws {
        let mac = try PkgMac()
        try #require(mac.install(.new, manifest: false).status == 0)
        mac.unregisterDaemon()
        try mac.putPayload(.new)
        let script = PkgMac.incoming + "/Contents/Resources/uninstall-root.sh"
        let env = ["FAKE_ID": "0"]
        #expect(try mac.run(script, ["--debug"], environment: env).status == 1)
        #expect(mac.exists(PkgMac.installed))
        try FileManager.default.removeItem(atPath: mac.path(PkgMac.installed))
        try mac.write(PkgMac.incoming + "/bad", "")
        #expect(try mac.run(script, ["--debug"], environment: env).status == 1)
        #expect(mac.exists(PkgMac.incoming) && mac.exists(PkgMac.launcher))
        try FileManager.default.removeItem(atPath: mac.path(PkgMac.incoming + "/bad"))
        #expect(try mac.run(script, ["--debug"], environment: env).status == 0)
        #expect(!mac.exists(PkgMac.incoming) && !mac.exists(PkgMac.launcher))
    }

    @Test func aStagedAppMustMatchThePackageIdentity() throws {
        let mac = try PkgMac()
        let arguments = ["x.pkg", "/", "/"]
        try #require(mac.run("scripts/pkg/preinstall", arguments).status == 0)
        try mac.putPayload(.new)
        try mac.write(PkgMac.incoming + "/Contents/Info.plist", PkgMac.info.replacingOccurrences(of: "DUH2FZN555", with: "TEST123456"))
        let result = try mac.run("scripts/pkg/postinstall", arguments)
        #expect(result.status == 1)
        #expect(result.output.contains("the bundle identity does not match the package"))
        #expect(!mac.exists(PkgMac.installed))
    }

    @Test func aReceiptWithNoBundleIsNotAnEarlierInstall() throws {
        let mac = try PkgMac()
        try mac.write("receipt", "")
        let run = try mac.install(.new, manifest: false)
        #expect(run.status == 0, "\(run.output)")
        #expect(mac.calls.contains("--setup"))
    }

    @Test func aFailedInstallThatLeavesNoBundleForgetsTheReceipt() throws {
        let mac = try PkgMac()
        try mac.write("receipt", "")
        #expect(try mac.install(.badSignature, manifest: false).status == 1)
        #expect(!mac.exists("receipt"))

        #expect(try mac.install(.earlier, manifest: false).status == 0)
        try mac.write("receipt", "")
        #expect(try mac.install(.badSignature).status == 1)
        #expect(mac.exists("receipt"))
    }

    @Test func aDamagedAppIsRemovedAndThenAFirstInstallWorks() throws {
        let mac = try PkgMac()
        #expect(try mac.install(.new, manifest: false).status == 0)
        try mac.write("receipt", "")
        try mac.write(PkgMac.installed + "/bad", "")
        try FileManager.default.removeItem(atPath: mac.path(PkgMac.installed))
        let run = try mac.install(.new, manifest: false)
        #expect(run.status == 0, "\(run.output)")
        #expect(mac.version == "new")
        #expect(mac.text(PkgMac.launcher + "/version") == "new")
        #expect(mac.loaded == [PkgMac.daemon, PkgMac.app])
    }

    @Test func aFirstInstallDoesNotReadAPendingManifestThatWasLeft() throws {
        let mac = try PkgMac()
        let library = try #require(mac.text("scripts/pkg/postinstall-lib.sh"))
        try mac.write("scripts/pkg/postinstall-lib.sh", library + "\nverify_outcome() { echo fail; }\n")
        let run = try mac.install(.new, manifest: true)
        #expect(run.status == 0, "\(run.output)")
        #expect(run.output.contains("pending manifest missing"))
        #expect(try mac.install(.new, manifest: true).status == 1)
    }

    @Test func onlyTheNewAppGetsNewModes() throws {
        let mac = try PkgMac()
        func mode(_ item: String) throws -> Int? {
            try FileManager.default.attributesOfItem(atPath: mac.path(item))[.posixPermissions] as? Int
        }
        let file = "/Contents/file"
        try mac.write("Library/Shisa Debug/.launcher/old" + file, "an app of somebody")
        try FileManager.default.setAttributes([.posixPermissions: 0o664], ofItemAtPath: mac.path("Library/Shisa Debug/.launcher/old" + file))
        let postinstall = try #require(mac.text("scripts/pkg/postinstall"))
        try mac.write("scripts/pkg/postinstall", postinstall.replacingOccurrences(of: "find_user\ntrap", with: "find_user\nchmod g+w \"$incoming_app/Contents/version\"\ntrap"))
        #expect(try mac.install(.new, manifest: false).status == 0)
        #expect(try mode("Applications/Shisa Debug (other).app" + file) == 0o664)
        #expect(try mode(PkgMac.installed + "/Contents/version") == 0o644)
    }

    @Test func theUninstallRefusesWhileShisaRunsForAnotherUser() throws {
        let mac = try PkgMac()
        #expect(try mac.install(.new, manifest: false).status == 0)
        mac.unregisterDaemon()
        try mac.write("processes", "p10\nu501\np11\nu502\np12\nu502\np13\nu503\np14\nu0\n")
        let before = try mac.installedFiles()
        let refused = try mac.uninstallRoot()
        #expect(refused.status == 1)
        #expect(refused.output.contains("these other users of this Mac: user502 user503\n"), "\(refused.output)")
        #expect(try mac.installedFiles() == before)

        try mac.write("processes", "p10\nu501\np14\nu0\n")
        #expect(try mac.uninstallRoot().status == 0)
        #expect(!mac.exists("Library/Shisa Debug"))
    }

    @Test func anUpdateNamesTheOtherUsersInTheLog() throws {
        let mac = try PkgMac()
        #expect(try mac.install(.earlier, manifest: false).status == 0)
        try mac.write("processes", "p11\nu502\n")
        #expect(try mac.install(.new).output.contains("warning: Shisa also runs for user502 "))
    }

    @Test func theProcessesOfAFolderAreFoundByTheirExecutable() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "shisa-run-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder.appending(path: "tools"), withIntermediateDirectories: true)
        let program = folder.appending(path: "tools/wait")
        try FileManager.default.copyItem(at: URL(filePath: "/bin/sleep"), to: program)
        let process = Process()
        process.executableURL = program
        process.arguments = ["60"]
        try process.run()
        defer { process.terminate() }
        func users(uid: String) throws -> String {
            try PkgScripts.run("app='\(folder.path(percentEncoded: false))' uid=\(uid); PATH=$PATH:/usr/sbin; other_users_of_bundle").output
        }
        #expect(try users(uid: "0") == NSUserName())
        #expect(try users(uid: String(getuid())).isEmpty)
    }

    @Test func anUpdateRetriesRegistrationWhenTheAgentsDoNotLoad() throws {
        let mac = try PkgMac()
        #expect(try mac.install(.earlier, manifest: false).status == 0)
        try mac.write("register-does-not-load", "")
        let run = try mac.install(.new)
        #expect(run.status == 0, "\(run.output)")
        let appCalls = mac.calls.components(separatedBy: "\n").filter { $0.hasPrefix("Shisa ") }
        #expect(appCalls == ["Shisa --register", "Shisa --unregister-agent", "Shisa --register"])
        #expect(mac.loaded == [PkgMac.daemon, PkgMac.app])
    }

    @Test func anUpdateReportsApprovalWithoutResettingTheAgents() throws {
        let mac = try PkgMac()
        #expect(try mac.install(.earlier, manifest: false).status == 0)
        try mac.write("register-app-waits", "")
        let run = try mac.install(.new)
        #expect(run.status == 0, "\(run.output)")
        #expect(run.output.contains("\(PkgMac.daemon) registration: loaded"))
        #expect(run.output.contains("\(PkgMac.app) registration waits for approval"))
        #expect(!mac.calls.contains("Shisa --unregister-agent"))
        #expect(!mac.calls.contains("kickstart"))
    }

    @Test func anUpdateStopsAHungRegistrationAndKeepsItsCompletedResult() throws {
        let mac = try PkgMac()
        #expect(try mac.install(.earlier, manifest: false).status == 0)
        try mac.write("register-hangs", "")
        try mac.write("short-registration-timeout", "")
        let run = try mac.install(.new)
        #expect(run.status == 0, "\(run.output)")
        #expect(run.output.contains("registration timed out"))
        #expect(run.output.contains("\(PkgMac.daemon) registration: loaded"))
        #expect(run.output.contains("\(PkgMac.app) registration failed"))
        #expect(!mac.calls.contains("Shisa --unregister-agent"))
        let pid = try #require(mac.text("registration-pid").flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) })
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
    }

    @Test func aFailedCheckNeverNeedsRegistration() throws {
        let mac = try PkgMac()
        #expect(try mac.install(.earlier, manifest: false).status == 0)
        try mac.write("register-does-not-load", "")
        #expect(try mac.install(.badSignature).status == 1)
        #expect(mac.version == "earlier")
        #expect(mac.loaded == [PkgMac.daemon, PkgMac.app])
    }

    @Test func theUninstallUnregistersAnAppThatIsNotLoaded() throws {
        let mac = try PkgMac()
        #expect(try mac.install(.new, manifest: false).status == 0)
        for agent in mac.loaded { try FileManager.default.removeItem(atPath: mac.path("loaded/\(agent)")) }
        #expect(try mac.uninstallRoot().status == 0)
        #expect(mac.calls.contains("Shisa --unregister-app"))
    }

    @Test(arguments: [false, true])
    func anAppThatTakesThePlaceOfTheLauncherAfterTheCheckIsKept(uninstalls: Bool) throws {
        let mac = try PkgMac()
        #expect(try mac.install(.earlier, manifest: false).status == 0)
        mac.unregisterDaemon()
        try mac.write("swap-launcher", "")
        let run = try uninstalls ? mac.uninstallRoot() : mac.install(.new)
        #expect(run.status == 0, "\(run.output)")
        let kept = uninstalls ? PkgMac.launcher : "Applications/Shisa Debug (other).app"
        #expect(mac.text(kept + "/Contents/file") == "an app of somebody\n", "\(run.output)")
        #expect(mac.exists("Library/Shisa Debug") != uninstalls)
    }

    @Test func aFailedCheckKeepsTheEarlierVersionWhenTheWorkFolderStays() throws {
        let mac = try PkgMac()
        #expect(try mac.install(.earlier, manifest: false).status == 0)
        try mac.write("no-clear", "")
        let run = try mac.install(.badSignature)
        #expect(run.output.contains("the verified version stays installed"), "\(run.output)")
        #expect(mac.version == "earlier")
    }

    @Test func theUninstallDoesNotDeleteAnAppThatItCannotPutBack() throws {
        let mac = try PkgMac()
        #expect(try mac.install(.new, manifest: false).status == 0)
        mac.unregisterDaemon()
        let old = "Library/Shisa Debug/.launcher/old/Contents/file"
        try mac.write(old, "an app of somebody")
        try mac.write("no-put-back", "")
        let run = try mac.uninstallRoot()
        #expect(run.status == 1)
        #expect(run.output.contains("An app that is not ours is in"))
        #expect(mac.text(old) == "an app of somebody")
        #expect(!mac.exists(PkgMac.installed))
    }

    @Test func theManualLinkIsNotMadeThroughALinkedFolder() throws {
        let mac = try PkgMac()
        try FileManager.default.removeItem(atPath: mac.path("man"))
        try FileManager.default.createDirectory(atPath: mac.path("victim"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: mac.path("man"), withDestinationPath: mac.path("victim"))
        #expect(try mac.install(.new, manifest: false).status == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: mac.path("victim")).isEmpty)
    }

    @Test func aPendingManifestMustBeAFileOfNormalSize() throws {
        let mac = try PkgMac()
        #expect(try mac.install(.earlier, manifest: false).status == 0)
        let pending = "home/Library/Application Support/tech.samma.apps.shisa.debug/pending-manifest.json"
        func copy() throws -> PkgMac.Run {
            try mac.write("copy.sh", ". \"$T/scripts/pkg/postinstall-lib.sh\"; shisa_layout debug DUH2FZN555 tech.samma.apps.shisa; script_name=t; user=me\ncopy_manifest \"$T/\(pending)\" \"$T/copy\"\n")
            return try mac.run("copy.sh", [])
        }
        try mac.write(pending, "{}")
        #expect(try copy().status == 0)
        #expect(mac.text("copy") == "{}")

        try mac.write(pending, String(repeating: "x", count: 1 << 20))
        #expect(try copy().status == 0)
        try mac.write(pending, String(repeating: "x", count: (1 << 20) + 1))
        let large = try copy()
        #expect(large.status == 1)
        #expect(large.output.contains("is larger than"))

        try FileManager.default.removeItem(atPath: mac.path(pending))
        #expect(mkfifo(mac.path(pending), 0o600) == 0)
        #expect(try copy().status == 1)
    }

    @Test func anInstallOnAnotherVolumeChangesNothing() throws {
        let mac = try PkgMac()
        #expect(try mac.install(.earlier, manifest: false).status == 0)
        let before = try mac.installedFiles()
        #expect(try mac.run("scripts/pkg/postinstall", ["x.pkg", "/", "/Volumes/Other"]).status == 1)
        #expect(try mac.installedFiles() == before)
        #expect(mac.loaded == [PkgMac.daemon, PkgMac.app])
    }

    @Test func aHomeFolderCanHaveASpace() throws {
        #expect(try PkgScripts.run(#"dscl() { echo "NFSHomeDirectory: /Users/me"; }; home_of me"#).output == "/Users/me")
        #expect(try PkgScripts.run(#"dscl() { printf 'NFSHomeDirectory:\n /Volumes/My Disk/me\n'; }; home_of me"#).output == "/Volumes/My Disk/me")
    }
}
