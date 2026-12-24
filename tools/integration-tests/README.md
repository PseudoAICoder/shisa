# Run the integration tests

The integration tests run the signed Debug app, its command-line tool, its daemon, and its file system extension together in a macOS virtual machine (VM). The runner prepares the app and test bundle on your Mac, then copies and runs them in the VM with temporary test vaults.

## On your Mac

- Use an Apple silicon Mac with Xcode selected as the active developer directory. Xcode must include the macOS 27 SDK or later. Install XcodeGen and Python 3.
- Install [Tart](https://tart.run/) and make sure `tart` is on your `PATH`. To install it with Homebrew, run `brew install cirruslabs/cli/tart`.
- Put your team's **Developer ID Application** certificate and private key in the keychain named by `debug_application` in your signing configuration. Install two matching **Developer ID Application provisioning profiles**, one for `<prefix>.debug.daemon` and one for `<prefix>.debug.fs`. The daemon needs its Debug keychain access group, and the extension needs the FSKit capability. Follow the [build signing instructions](../build/README.md#use-your-own-apple-team) to register the IDs and set up your configuration.
- If you use your own Apple team, set `SHISA_SIGNING_CONFIG` to the absolute path of your copy of `signing.conf`. Fill in every required setting. For this run, only the two Debug profiles need to be installed.

The runner builds or reuses a signed Debug app. You do not need a package, a Developer ID Installer identity, or notarization.

## In the VM

- Use a Tart image with macOS 27.0 or later. Run `tart list` to find a local image. The runner can also clone an image from a registry.
- The VM must have a user logged in to the desktop, passwordless `sudo` for that user, and **Remote Login** with **Allow full disk access for remote users** turned on. The runner uses SSH to copy the app and enable the file system extension.
- The runner defaults to the user `admin` and the password `admin` used by the disposable Cirrus Labs vanilla images. For a different VM account, set `SHISA_VM_USER` and `SHISA_VM_PASSWORD`. Use a test VM and a test account. Xcode is required only on your Mac.

## Run one test

From the repository root, substitute your Tart image name for `shisa-base`:

```sh
tools/integration-tests/integration-vm.sh --image shisa-base \
  --filter initProtectCatListStatusLockUnprotectRoundTrip
```

This test checks that the command-line tool can protect, read, and unprotect a file in a test vault. Use the name of any test in [Tests/ShisadIntegrationTests](../../Tests/ShisadIntegrationTests) as a filter. You can repeat `--filter` to select more tests.

- Omit `--filter` to run the default suite.
- Add `--live` to test the Trash and a second volume. The iCloud Drive test also runs if iCloud Drive is available in the VM.
- With `--image`, the runner deletes its clone at the end. Add `--keep` to leave the clone running for inspection. Use `--vm NAME` to run in an existing test VM instead. The runner replaces the test files in `~/shisa-integration` in that VM.
- Use `--help` for all options. When the guest produces a timing log, the runner copies it to `build/vm/integration-timings.tsv`.
