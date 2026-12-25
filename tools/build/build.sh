#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
helpers="$root/tools/build/helpers"
case "$#:${1:-}" in
    0:)
        configuration=Debug
        build_flavor=debug
        ;;
    1:--release)
        configuration=Release
        build_flavor=release
        ;;
    *)
        printf 'Usage: tools/build/build.sh [--release]\n' >&2
        exit 64
        ;;
esac

stamp_helper="$helpers/build-stamp.py"
signing_config_path="${SHISA_SIGNING_CONFIG-$root/tools/build/signing.conf}"
sources_before=$(python3 "$stamp_helper" snapshot "$root" "$signing_config_path")
. "$helpers/signing-config.sh"
. "$helpers/app-settings.sh"
. "$helpers/generate-project.sh"
. "$helpers/security-epoch.sh"

load_security_epoch
select_project_settings

project="$projects/Shisa.xcodeproj"
products="$derived_data/$build_flavor"
app="$products/Build/Products/$configuration/Shisa.app"
case "$build_flavor" in
    debug)
        keychain=$debug_application_keychain
        app_profile=
        daemon_profile=$debug_daemon_profile
        fs_profile=$debug_fs_profile
        ;;
    release)
        keychain=$release_application_keychain
        app_profile=$release_app_profile
        daemon_profile=$release_daemon_profile
        fs_profile=$release_fs_profile
        ;;
esac

mkdir -p "$root/build"
isolated_home=$(mktemp -d "$root/build/$build_flavor-home.XXXXXX")
trap 'rm -rf "$isolated_home"' EXIT
profiles="$isolated_home/Library/Developer/Xcode/UserData/Provisioning Profiles"
mkdir -p "$profiles" "$isolated_home/module-cache"
signing_inputs=$(python3 "$helpers/signing-inputs.py" "$keychain" "$profiles" "$signing_team" "$app_id" \
    "$app_profile" "$daemon_profile" "$fs_profile")
IFS=' ' read -r identity certificate_sha256 <<< "$signing_inputs"

rm -f "$app.sources"
generate_project project.yml "$project"

export CFFIXED_USER_HOME="$isolated_home"
export SWIFTPM_MODULECACHE_OVERRIDE="$isolated_home/module-cache"
export CLANG_MODULE_CACHE_PATH="$isolated_home/module-cache"
xcode_options=(
  -quiet
  -project "$project"
  -scheme Shisa
  -configuration "$configuration"
  -destination 'generic/platform=macOS'
  -derivedDataPath "$products"
  -onlyUsePackageVersionsFromResolvedFile
)

printf 'Resolving Swift packages for %s\n' "$configuration"
xcodebuild "${xcode_options[@]}" -resolvePackageDependencies

printf 'Building signed %s app\n' "$configuration"
DisableExecutionPolicyExceptionRegistration=YES /usr/bin/sandbox-exec -p '
(version 1)
(allow default)
(deny mach-lookup (global-name "com.apple.lsd.modifydb"))
' /usr/bin/xcodebuild -IDEPackageSupportDisableManifestSandbox=YES "${xcode_options[@]}" \
  'OTHER_SWIFT_FLAGS=$(inherited) -disable-sandbox' \
  "CODE_SIGN_IDENTITY=$identity" build

check_signed_app "$app" --certificate-sha256 "$certificate_sha256"
sources_after=$(python3 "$stamp_helper" snapshot "$root" "$signing_config_path")
overrides=()
if [ "$release_channel" = staging ]; then overrides+=("SHISA_RELEASE_CHANNEL=$release_channel"); fi
if [ "$epoch" != "$release_epoch" ]; then overrides+=("SHISA_EPOCH=$epoch"); fi
if [ "$previous_epoch" != "$release_previous_epoch" ]; then overrides+=("SHISA_PREVIOUS_EPOCH=$previous_epoch"); fi
python3 "$stamp_helper" write "$app" "$sources_before" "$sources_after" "$configuration" \
    "$signing_team" "$signing_bundle_id" "$epoch" "$previous_epoch" ${overrides[@]+"${overrides[@]}"}
printf 'Signed %s app: %s\n' "$configuration" "$app"
