# Build and package Shisa

Use Xcode with the macOS 27 SDK or later, XcodeGen, and Python 3. Run these commands from the repository root. The scripts also find the root when you run them from another directory.

| Command | Result |
|---|---|
| `tools/build/compile.sh` | Compile-only Debug app in `DerivedData/compile/Build/Products/Debug/`. No Apple Developer identity is required. |
| `tools/build/compile.sh --release` | Compile-only Release app in `DerivedData/compile/Build/Products/Release/`. Uses Release optimization with signing disabled. |
| `tools/build/build.sh` | Signed Debug app in `DerivedData/debug/Build/Products/Debug/`. |
| `tools/build/build.sh --release` | Signed Release app in `DerivedData/release/Build/Products/Release/`. |
| `tools/build/pkg.sh` | Package the existing signed Debug app into `build/pkg/`. |
| `tools/build/pkg.sh --release` | Package the existing signed Release app into `build/pkg/` and sign the installer for notarization. |

## Signing

Signed builds read the team and bundle IDs from the app or executable. Standalone SwiftPM tools use a separate development identity and vault.

The signed Debug build needs a Developer ID Application identity and matching Debug profiles for the daemon and file system extension. The Release build needs a Developer ID Application identity and matching Release profiles for the main app, daemon, and file system extension. Release packaging also needs a Developer ID Installer identity. The Release installer requires notarization before installation.

The `[keychains]` section of [signing.conf](signing.conf) names the keychain for each signing step. The checked-in value `login` selects your macOS login keychain. Use a full path, such as `~/Library/Keychains/shisa-build.keychain-db`, to use a different keychain.

| Keychain setting | Signs |
|---|---|
| `debug_application` | Debug app |
| `release_application` | Release app |
| `release_installer` | Release package |

### Use your own Apple team

Copy [signing.conf](signing.conf) and set your Apple Team ID, a lowercase reverse-DNS bundle ID that you can register, and all five profile names. The commands use the checked-in file when `SHISA_SIGNING_CONFIG` is unset. A selected file must contain every required setting with a value. Use the same file for project generation, building, and packaging.

```sh
cp tools/build/signing.conf /path/to/my-shisa-signing.conf
# Edit the copy with your team ID, bundle ID, and profile names.
export SHISA_SIGNING_CONFIG=/path/to/my-shisa-signing.conf

tools/build/build.sh
tools/build/pkg.sh

tools/build/build.sh --release
tools/build/pkg.sh --release
```

For a base bundle ID of `com.example.shisa`, register the App IDs below in **Certificates, Identifiers & Profiles**. Create a Developer ID Application provisioning profile for each App ID in the table and give it the name in the selected file. The profiles for one build must authorize the same Developer ID Application signing identity. Install the profiles in Xcode before running that signed build.

| Configuration section | Profile setting | App ID to register |
|---|---|---|
| `debug_profiles` | `daemon` | `com.example.shisa.debug.daemon` |
| `debug_profiles` | `file_system_extension` | `com.example.shisa.debug.fs` |
| `release_profiles` | `app` | `com.example.shisa` |
| `release_profiles` | `daemon` | `com.example.shisa.daemon` |
| `release_profiles` | `file_system_extension` | `com.example.shisa.fs` |

Xcode also uses `com.example.shisa.debug` for the Debug app. The Debug app, launcher, CLI, and release verifier have no provisioning profile. The unsigned compile commands use the file for identifiers and require no installed profiles. Packaging uses the selected identity settings and checks the built app's signature.

The daemon profile must allow its keychain access group, which for Debug is `AB12CD34EF.com.example.shisa.debug.e1`. Use the matching app group for each configuration and enable FSKit for the file system extension.

Contributor builds use `DerivedData/contributor/<bundle-id>/` and package output goes in `build/pkg/<bundle-id>/`. The system support and log folders use `Shisa (<effective-bundle-id>)` as their name. The vault, launcher, and command links also use the effective bundle ID. For example, the Debug command is `shisa-com.example.shisa.debug`. Leave the `[official_updates]` section in your copy. Contributor builds ignore these settings and disable update checks. To replace a contributor build in a VM, uninstall it first and then use the new package for a fresh install. Release installation still requires notarization.

## Official update channels

An official build has the production and staging appcast URLs in its signed property list. The production URL comes from the selected configuration. The staging URL adds `staging/` before `appcast.xml`. The default channel is production. To build for staging, set `SHISA_RELEASE_CHANNEL=staging` for both the build and package commands. Use the same numeric version and build number format for both channels. The installed app accepts only the two URLs in its signed configuration.

## Build outputs

XcodeGen writes one signed project for Debug and Release and a separate compile-only project. It writes both projects and their generated property lists and entitlements under `build/projects/`. Contributor projects go in `build/projects/contributor/<bundle-id>/`. Before Xcode builds, the tools check the generated project settings, Info.plists, and entitlements against the selected configuration. The build copies `tools/build/helpers/Xcode.Package.resolved` into each project so Xcode uses the pinned Swift packages, including Sparkle. Xcode builds the app in `DerivedData/`. The build generates the manual page, CLI reference, and command JSON from the built command. It copies the authored HTML Help from `docs/user-guide.html` into the app.

Packaging uses the app you already built. It stages the installer source from `Sources/scripts/` and writes the package configuration. The scripts remove their temporary signing and packaging directories on exit. Git ignores the generated projects, `DerivedData/`, and `build/`. Installation runs separately on the chosen Mac or VM.

## Artifact checks and security epochs

A signed build verifies the app and its components and writes a source and settings stamp next to the app. The integration harness uses this stamp when it tests a local build. Packaging repeats the app checks on the staged copy and checks the expanded installer archive before signing the installer.

The release epoch settings are in [security-epoch.sh](helpers/security-epoch.sh). Epoch 1 has no previous epoch. A later Release must retain the immediately preceding epoch. The build selects the daemon entitlements from these values.

For a Debug rehearsal, set `SHISA_EPOCH` and `SHISA_PREVIOUS_EPOCH` when compiling, building, or packaging. For example, `SHISA_EPOCH=2 SHISA_PREVIOUS_EPOCH=1 tools/build/compile.sh` generates the entitlements for a move from epoch 1 to 2. Set `SHISA_PREVIOUS_EPOCH=` to rehearse a Debug build that only uses its current epoch.
