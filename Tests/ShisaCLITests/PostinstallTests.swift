import Foundation
import ShisaCore
import ShisaTestSupport
import Testing

enum PkgScripts {
    static let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let folder = repository.appending(path: "Sources/scripts/pkg")
    static let library = folder.appending(path: "postinstall-lib.sh").path(percentEncoded: false)

    static func run(_ script: String, input: String = "") throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = ["-c", ". \"$0\"; \(script)", library]
        let output = Pipe()
        let stdin = Pipe()
        process.standardOutput = output
        process.standardError = output
        process.standardInput = stdin
        try process.run()
        stdin.fileHandleForWriting.write(Data(input.utf8))
        try stdin.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines))
    }

    static func text(_ name: String) throws -> String {
        try String(contentsOf: folder.appending(path: name), encoding: .utf8)
    }
}

@Suite struct PostinstallTests {
    @Test(arguments: [BuildFlavor.release, BuildFlavor.debug], [false, true])
    func layoutMatchesTheSwiftLayout(flavor: BuildFlavor, contributor: Bool) throws {
        let identity = contributor
            ? BuildIdentity(flavor: flavor, team: "TEST123456", baseBundle: "com.example.shisa")
            : BuildIdentity.officialFixture(flavor)
        let layout = InstallLayout(identity: identity)
        let signing = contributor ? " TEST123456 com.example.shisa" : " DUH2FZN555 tech.samma.apps.shisa"
        let printed = try PkgScripts.run(
            #"shisa_layout \#(flavor.rawValue)\#(signing) && printf '%s\n' "$app" "$(command_link shisa)" "$(command_target shisa)" "$install_log" "$install_result" "$agent_label" "$pkg_id" "$sparkle_rule" "$app_requirement" "$app_executable" "$folder" "$log_folder" "$manual_link" "$manual_target" "$launcher" "$bundle_launcher" "$launcher_requirement" "$app_agent_label" "$app_agent_plist""#
        )
        #expect(printed.status == 0)
        #expect(printed.output.split(separator: "\n").map(String.init) == [
            layout.appPath, layout.cliLink, layout.cliInBundle, layout.installLog, layout.installResult, layout.agentLabel, layout.packageID,
            layout.sparkleAuthorizationRule, layout.identity.requirement(for: [layout.identity.app]), layout.appExecutable,
            layout.folder, layout.logFolder, layout.manualLink, layout.manualInBundle, layout.launcherPath, layout.launcherInBundle,
            layout.identity.requirement(for: [layout.identity.launcher]), layout.appAgentLabel,
            layout.appPath + "/Contents/Library/LaunchAgents/" + layout.identity.appAgentPlistName,
        ])
        #expect(try PkgScripts.run("shisa_layout other\(signing)").status != 0)
        #expect(try PkgScripts.run("shisa_layout \(flavor.rawValue)").status != 0)
        if contributor {
            let paths = VaultPaths(home: URL(filePath: "/Users/me"), identity: identity)
            #expect(paths.supportDirectory.lastPathComponent == identity.base)
            #expect(paths.mountPoint.deletingLastPathComponent().lastPathComponent == "." + identity.base)
            let official = InstallLayout(identity: .officialFixture(flavor))
            #expect(layout.appPath != official.appPath)
            #expect(layout.launcherPath != official.launcherPath)
            #expect(layout.cliLink != official.cliLink)
        }
    }

    @Test(arguments: [
        "flavor=debug\n",
        "flavor=release\nteam_id=\nbundle_id=tech.samma.apps.shisa\n",
        "flavor=debug\nteam_id=DUH2FZN555\nbundle_id=\n",
        "flavor=debug\nteam_id=TEST123456\n",
        "flavor=release\nteam_id=TEST123456\nbundle_id=tech.samma.apps.shisa\n",
        "flavor=release\nteam_id=TEST123456\nbundle_id=com.example.shisa.debug\n",
        "flavor=release\nteam_id=TEST123456\nbundle_id=local.swiftpm.shisa\n",
        "flavor=debug\nteam_id=TEST123456\nbundle_id=local.swiftpm.shisa.custom\n",
        "flavor=debug\nteam_id=TEST123456\nteam_id=TEST654321\nbundle_id=com.example.shisa\n",
    ])
    func packageConfigurationRejectsAnInvalidIdentity(configuration: String) throws {
        #expect(try PkgScripts.run("shisa_pkg_layout /dev/stdin", input: configuration).status != 0)
    }

    static let developerID = """
        Package "Shisa-0.1.0-1.pkg":
           Status: signed by a developer certificate issued by Apple for distribution
           Notarization: trusted by the Apple notary service
           Signed with a trusted timestamp on: 2026-12-11 10:00:00 +0000
           Certificate Chain:
            1. Developer ID Installer: SAMMA AI LLC (DUH2FZN555)
               Expires: 2031-12-11 10:00:00 +0000
               SHA256 Fingerprint:
                   00 11 22
               ------------------------------------------------------------------------
            2. Developer ID Certification Authority
               Expires: 2031-09-17 00:00:00 +0000
            3. Apple Root CA
               Expires: 2035-02-09 21:40:36 +0000
        """

    @Test func theManualLinkPointsIntoTheBundleAndAMissingPageOnlyWarns() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "shisa-man-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let page = root.appending(path: "Shisa.app/Contents/Resources/shisa.1").path(percentEncoded: false)
        let link = root.appending(path: "share/man/man1/shisa.1").path(percentEncoded: false)
        try FileManager.default.createDirectory(atPath: (page as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let setup = #"script_name=t install_log="$1/log" command_suffix="" manual_target="$2" manual_link="$3"; "#
        func linkManual() throws -> (status: Int32, output: String) {
            try PkgScripts.run(setup.replacingOccurrences(of: "$1", with: root.path(percentEncoded: false))
                .replacingOccurrences(of: "$2", with: page).replacingOccurrences(of: "$3", with: link) + "link_manual")
        }

        let missing = try linkManual()
        #expect(missing.status == 0)
        #expect(missing.output.contains("warning: no manual page"))
        #expect(!FileManager.default.fileExists(atPath: link))

        FileManager.default.createFile(atPath: page, contents: Data(".Dt SHISA 1\n".utf8))
        let made = try linkManual()
        #expect(made.status == 0, "\(made.output)")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link) == page)
        #expect(try linkManual().status == 0, "a second install replaces the link")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link) == page)
    }

    @Test func pkgSignatureNeedsDeveloperIDInstallerOfOurTeamAndNotarization() throws {
        let check = "shisa_layout release DUH2FZN555 tech.samma.apps.shisa && pkg_signature_ok"
        #expect(try PkgScripts.run(check, input: Self.developerID).status == 0)
        let otherTeam = Self.developerID.replacingOccurrences(of: "(DUH2FZN555)", with: "(AAAAAAAAAA)")
        #expect(try PkgScripts.run(check, input: otherTeam).status != 0)
        let teamInName = Self.developerID.replacingOccurrences(of: "SAMMA AI LLC (DUH2FZN555)", with: "Evil (DUH2FZN555) Corp (AAAAAAAAAA)")
        #expect(try PkgScripts.run(check, input: teamInName).status != 0)
        let application = Self.developerID.replacingOccurrences(of: "Developer ID Installer", with: "Developer ID Application")
        #expect(try PkgScripts.run(check, input: application).status != 0)
        let notNotarized = Self.developerID.replacingOccurrences(of: "   Notarization: trusted by the Apple notary service\n", with: "")
        #expect(try PkgScripts.run(check, input: notNotarized).status != 0)
        let development = Self.developerID.replacingOccurrences(
            of: "signed by a developer certificate issued by Apple for distribution", with: "signed by a certificate trusted by macOS")
        #expect(try PkgScripts.run(check, input: development).status != 0)
        #expect(try PkgScripts.run(check, input: "Package \"x.pkg\":\n   Status: no signature\n").status != 0)
        #expect(try PkgScripts.run(check, input: "").status != 0)
    }

    @Test func manifestDecisionFollowsD6() throws {
        let cases: [(String, String, String, String)] = [
            ("no", "found", "present", "verify"),
            ("yes", "found", "present", "verify"),
            ("unknown", "found", "present", "verify"),
            ("no", "missing", "present", "continue"),
            ("no", "found", "missing", "continue"),
            ("yes", "missing", "present", "fail"),
            ("yes", "found", "missing", "fail"),
            ("unknown", "missing", "present", "fail"),
            ("unknown", "missing", "missing", "fail"),
        ]
        for (previous, manifest, tool, expected) in cases {
            let decision = try PkgScripts.run("manifest_decision \(previous) \(manifest) \(tool)")
            #expect(decision.output == expected, "\(previous) \(manifest) \(tool)")
        }
    }

    @Test func verifyExit78CountsAsNoManifestOnlyInDebug() throws {
        #expect(try PkgScripts.run("verify_outcome 0 release").output == "ok")
        #expect(try PkgScripts.run("verify_outcome 0 debug").output == "ok")
        #expect(try PkgScripts.run("verify_outcome 78 debug").output == "no-manifest")
        #expect(try PkgScripts.run("verify_outcome 78 release").output == "fail")
        #expect(try PkgScripts.run("verify_outcome 1 debug").output == "fail")
        #expect(try PkgScripts.run("verify_outcome 65 release").output == "fail")
    }

    @Test func registrationUserPrefersSparklesUserThenTheConsole() throws {
        #expect(try PkgScripts.run("registration_user alice bob").output == "alice")
        #expect(try PkgScripts.run("registration_user root bob").output == "bob")
        #expect(try PkgScripts.run("registration_user '' bob").output == "bob")
        #expect(try PkgScripts.run("registration_user _installer bob").output == "bob")
        #expect(try PkgScripts.run("registration_user root loginwindow").status != 0)
        #expect(try PkgScripts.run("registration_user '' root").status != 0)
    }

    @Test func rootOnlyFolders() throws {
        #expect(try PkgScripts.run("root_only 0 755").status == 0)
        #expect(try PkgScripts.run("root_only 0 775").status != 0)
        #expect(try PkgScripts.run("root_only 0 757").status != 0)
        #expect(try PkgScripts.run("root_only 501 755").status != 0)
    }

    @Test func postinstallChecksTheBundleWithARequirementStringBeforeItRunsAppCode() throws {
        let text = try PkgScripts.text("postinstall")
        let codesign = try #require(text.range(of: #"codesign --verify --deep --strict -R "=$app_requirement" "$incoming_app""#))
        let pkgutil = try #require(text.range(of: #"pkgutil --check-signature "$pkg""#))
        #expect(pkgutil.lowerBound < codesign.lowerBound)
        for appCode in [#""$verify_tool" --manifest"#, "register_agents", "start_app", "open_setup", "finish_bundle"] {
            let use = try #require(text.range(of: appCode), "\(appCode)")
            #expect(codesign.upperBound < use.lowerBound, "\(appCode) runs before the codesign check")
        }
        #expect(text.contains("PATH=/usr/bin:/bin:/usr/sbin:/sbin"))
        let preinstall = try PkgScripts.text("preinstall")
        #expect(preinstall.contains("copy_manifest"))
    }

    static func order(_ text: String, _ steps: [String]) throws -> Bool {
        var last = text.startIndex
        for step in steps {
            guard let found = text.range(of: step, range: last..<text.endIndex) else { return false }
            last = found.upperBound
        }
        return true
    }

    @Test func theUpdateKeepsACopyOfTheModuleRegisteredAndTheDaemonRemovesIt() throws {
        let preinstall = try PkgScripts.text("preinstall")
        #expect(try Self.order(preinstall, ["find_user", "recover_install", "remove_incoming", "copy_manifest"]))
        #expect(!preinstall.contains("stop_app") && !preinstall.contains("stop_agent"))
        let postinstall = try PkgScripts.text("postinstall")
        #expect(try Self.order(postinstall, [
            "prepare_incoming_app", "pkgutil --check-signature", "codesign --verify", #"--app "$incoming_app""#,
            #"link_commands "$incoming_app""#, "remove_legacy_hold", "remove_hold", "stop_app", "stop_agent",
            "hold_installed_copy", "commit_incoming_app", "set_installed_app_date", "finish_bundle",
            "if register_installed_app; then", "register_agents", "the hold copy stays until the daemon", "start_app",
        ]))
        #expect(!postinstall.contains("trap remove_hold EXIT"))
        #expect(!postinstall.contains("trap 'remove_hold; exit 1'"))
        let success = try #require(postinstall.range(of: "if register_installed_app; then"))
        #expect(!postinstall[success.upperBound...].contains("remove_hold"))
        #expect(!postinstall.contains(#""$app_executable" --unregister >"#))
        let library = try PkgScripts.text("postinstall-lib.sh")
        #expect(try Self.order(library, ["hold_installed_copy() {", #"module_listed "$app""#, #"as_user ditto "$app" "$hold_app""#, #"register_copy "$hold_app""#]))
        #expect(try Self.order(library, ["remove_hold() {", #"as_user rm -rf "$hold_folder""#]))
        #expect(try Self.order(library, ["run_register() {", "run_agent_command --register", "register_agents() {", "run_register", "--unregister-agent", "start_previous_app() {", "register_agents"]))
        #expect(try Self.order(library, ["register_installed_app() {", #"register_copy "$app""#]))
        #expect(try Self.order(library, ["register_copy() {", #""$lsregister" -f "$1""#, #""$pluginkit" -a "$1/$module_suffix""#, #"module_listed "$1""#]))
    }

    @Test(arguments: [BuildFlavor.release, BuildFlavor.debug])
    func holdPathsMatchTheSwiftLayout(flavor: BuildFlavor) throws {
        let layout = InstallLayout(identity: .officialFixture(flavor))
        let printed = try PkgScripts.run(#"shisa_layout \#(flavor.rawValue) DUH2FZN555 tech.samma.apps.shisa && home=/Users/me && set_hold_paths && printf '%s\n' "$hold_folder" "$hold_app" "$legacy_hold_folder" "$fs_id" "$lsregister" "$hold_marker""#)
        #expect(printed.output.split(separator: "\n").map(String.init) == [
            layout.holdFolder(home: "/Users/me"), layout.holdAppPath(home: "/Users/me"), layout.legacyHoldFolder,
            layout.identity.fileSystemModule, ModuleRegistration.lsregister, layout.holdMarker,
        ])
    }

    static func holdRig(_ body: String) throws -> (status: Int32, output: String, calls: [String], root: URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: "shisa-hold-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let script = #"""
            T="$1"
            shisa_layout debug DUH2FZN555 tech.samma.apps.shisa
            script_name=test
            install_log="$T/log"
            folder="$T/folder"
            app="$folder/Shisa.app"
            hold_folder="$folder/.update-hold"
            hold_app="$hold_folder/Shisa.app"
            hold_marker="$folder/update-hold.marker"
            hold_process="$folder/update-hold.process"
            ps() { echo "Mon Dec 21 12:00:00 2026"; }
            previous_folder="$folder/.previous"
            previous_app="$previous_folder/Shisa"
            app_agent_plist="$app/agent.plist"
            app_executable="$app/Contents/MacOS/Shisa"
            bundle_launcher="$app/Contents/Helpers/ShisaLauncher.app"
            launcher_work="$folder/.launcher"
            launcher="$T/Applications/Shisa Debug.app"
            command_folder="$T/bin"
            manual_link="$T/shisa.1"
            root_uid=$(id -u)
            mkdir -p "$command_folder" "$T/Applications"
            launchctl() { echo "launchctl $*" >>"$T/calls"; }
            user=me
            uid=501
            register_tries=0
            mkdir -p "$app/$module_suffix"
            echo "$app" >"$T/registered"
            chown() { :; }
            sleep() { echo "sleep $1" >>"$T/sleeps"; }
            as_user() {
              echo "$*" >>"$T/calls"
              case "$1 $2" in
                "$pluginkit -m")
                  state=U0
                  if [ -s "$T/seq" ]; then
                    state=$(sed -n 1p "$T/seq")
                    sed 1d "$T/seq" >"$T/seq.next"
                    mv "$T/seq.next" "$T/seq"
                  fi
                  while read -r a; do
                    uuid=HOLD
                    if [ "$a" = "$app" ]; then
                      [ "$state" = - ] && continue
                      uuid=$state
                    fi
                    printf '     %s((null))\n\t            Path = %s/%s\n\t            UUID = %s\n\t       Timestamp = 2026-12-12\n\n' "$fs_id" "$a" "$module_suffix" "$uuid"
                  done <"$T/registered"
                  ;;
                "$pluginkit -a") [ -n "${no_add:-}" ] || echo "${3%/$module_suffix}" >>"$T/registered" ;;
                "$pluginkit -r") grep -vxF "${3%/$module_suffix}" "$T/registered" >"$T/left"; mv "$T/left" "$T/registered" ;;
                *) case "$1" in "$pluginkit"|"$lsregister") ;; *) "$@" ;; esac ;;
              esac
            }
            """# + "\n" + body
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = ["-c", ". \"\(PkgScripts.library)\"; set -- \"$0\"; \(script)", root.path(percentEncoded: false)]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let calls = (try? String(contentsOf: root.appending(path: "calls"), encoding: .utf8)) ?? ""
        return (process.terminationStatus, String(decoding: data, as: UTF8.self), calls.split(separator: "\n").map(String.init), root)
    }

    @Test func preinstallHoldsTheInstalledCopyAndPostinstallRemovesIt() throws {
        let rig = try Self.holdRig(#"""
            hold_installed_copy
            [ -d "$hold_app/$module_suffix" ] && echo held
            module_listed "$hold_app" && echo listed
            remove_hold
            [ -e "$hold_folder" ] || echo gone
            module_listed "$hold_app" || echo unlisted
            """#)
        defer { try? FileManager.default.removeItem(at: rig.root) }
        let hold = rig.root.appending(path: "folder/.update-hold/Shisa.app").path(percentEncoded: false)
        let lsregister = ModuleRegistration.lsregister
        #expect(rig.output.contains("hold copy registered: \(hold)/Contents/Extensions/ShisaFS.appex"))
        for line in ["held", "listed", "gone", "unlisted"] { #expect(rig.output.contains("\n\(line)\n") || rig.output.hasSuffix("\n\(line)\n"), "\(line)") }
        #expect(rig.calls.contains("\(lsregister) -f \(hold)"))
        #expect(rig.calls.contains("/usr/bin/pluginkit -a \(hold)/Contents/Extensions/ShisaFS.appex"))
        #expect(rig.calls.contains("/usr/bin/pluginkit -r \(hold)/Contents/Extensions/ShisaFS.appex"))
        #expect(rig.calls.contains("\(lsregister) -u \(hold)"))
        let added = try #require(rig.calls.firstIndex(of: "\(lsregister) -f \(hold)"))
        let plugin = try #require(rig.calls.firstIndex(of: "/usr/bin/pluginkit -a \(hold)/Contents/Extensions/ShisaFS.appex"))
        #expect(added < plugin)
    }

    @Test func theHoldGetsARootMarkerThatNamesItAndTheMarkerGoesWithTheHold() throws {
        let rig = try Self.holdRig(#"""
            before=$(date +%s)
            hold_installed_copy
            cat "$hold_marker"
            [ "$(sed -n 's/^started=//p' "$hold_marker")" -ge "$before" ] && echo recent
            remove_hold
            [ -e "$hold_marker" ] || echo "marker gone"
            """#)
        defer { try? FileManager.default.removeItem(at: rig.root) }
        let folder = rig.root.appending(path: "folder/.update-hold").path(percentEncoded: false)
        #expect(rig.output.contains("hold=\(folder)\nstarted="))
        let marker = try #require(UpdateHoldMarker.parse(rig.output.components(separatedBy: "\n")
            .filter { $0.hasPrefix("hold=") || $0.hasPrefix("started=") }.joined(separator: "\n")))
        #expect(marker.hold == folder)
        #expect(rig.output.contains("recent\n"))
        #expect(rig.output.hasSuffix("marker gone\n"))
    }

    @Test func withoutAMarkerThereIsNoHold() throws {
        let rig = try Self.holdRig(#"""
            hold_marker="$T/missing-folder/update-hold.marker"
            hold_installed_copy
            [ -e "$hold_folder" ] || echo "no hold"
            """#)
        defer { try? FileManager.default.removeItem(at: rig.root) }
        #expect(rig.output.contains("cannot write"))
        #expect(rig.output.hasSuffix("no hold\n"))
        #expect(!rig.calls.contains { $0.contains("ditto") })
    }

    @Test func theRootUninstallRemovesTheUsersHoldAsTheUser() throws {
        let script = try String(contentsOf: PkgScripts.folder.deletingLastPathComponent().appending(path: "uninstall-root.sh"), encoding: .utf8)
        #expect(try Self.order(script, ["refuse_while_the_daemon_runs", "set_hold_paths", "remove_hold", "unregister_app", "remove_install_folder\n"]))
        let library = try PkgScripts.text("postinstall-lib.sh")
        #expect(try Self.order(library, ["remove_hold() {", #"rm -f "$hold_marker""#, "unregister_copy", #"as_user rm -rf "$hold_folder""#]))
    }

    @Test func nothingIsHeldWhenTheInstalledModuleIsNotRegistered() throws {
        let rig = try Self.holdRig(#"""
            : >"$T/registered"
            hold_installed_copy
            [ -e "$hold_folder" ] || echo none
            """#)
        defer { try? FileManager.default.removeItem(at: rig.root) }
        #expect(rig.output.contains("is not registered for me: nothing to hold"))
        #expect(rig.output.hasSuffix("none\n"))
        #expect(!rig.calls.contains { $0.contains(" -a ") })
    }

    @Test func aCopyThatPluginkitDoesNotListIsNotRegistered() throws {
        let rig = try Self.holdRig(#"""
            no_add=1
            hold_installed_copy
            register_copy "$hold_app" || echo "not registered"
            remove_hold
            [ -e "$hold_folder" ] || echo gone
            """#)
        defer { try? FileManager.default.removeItem(at: rig.root) }
        #expect(rig.output.contains("warning: the hold copy is not registered"))
        #expect(rig.output.contains("not registered\n"))
        #expect(rig.output.hasSuffix("gone\n"))
    }

    @Test func theRootHoldFolderOfAnEarlierUpdateIsRemovedWithoutAUser() throws {
        let rig = try Self.holdRig(#"""
            legacy_hold_folder="$folder/.legacy-hold"
            mkdir -p "$legacy_hold_folder/Shisa.app"
            user=""
            remove_hold
            remove_legacy_hold
            [ -e "$legacy_hold_folder" ] || echo gone
            """#)
        defer { try? FileManager.default.removeItem(at: rig.root) }
        #expect(rig.output.hasSuffix("gone\n"))
        #expect(rig.calls.isEmpty)
    }

    @Test func theHoldCopyStaysAfterANormalEndAndGoesWhenPostinstallIsStopped() throws {
        let rig = try Self.holdRig(#"""
            hold_installed_copy
            ( trap 'remove_hold; exit 1' HUP INT TERM; exit 0 )
            [ -e "$hold_folder" ] && echo "kept after a normal end"
            ( trap 'remove_hold; exit 1' HUP INT TERM; /bin/sh -c 'kill -TERM $PPID'; echo "not reached" )
            [ -e "$hold_folder" ] || echo "gone after TERM"
            """#)
        defer { try? FileManager.default.removeItem(at: rig.root) }
        #expect(rig.output.contains("kept after a normal end\n"))
        #expect(rig.output.hasSuffix("gone after TERM\n"))
        #expect(!rig.output.contains("not reached"))
    }

    @Test func noCheckCanRejectTheAppAfterTheSwap() throws {
        let postinstall = try PkgScripts.text("postinstall")
        let swap = try #require(postinstall.range(of: "commit_incoming_app || fail"))
        #expect(!postinstall[swap.upperBound...].contains("|| fail "))
    }
}
