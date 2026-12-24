#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
helpers="$root/tools/build/helpers"

case "$#:${1:-}" in
    0:) configuration=Debug; build_flavor=debug ;;
    1:--release) configuration=Release; build_flavor=release ;;
    *)
        printf 'Usage: tools/build/compile.sh [--release]\n' >&2
        exit 64
        ;;
esac

. "$helpers/signing-config.sh"
. "$helpers/app-settings.sh"
. "$helpers/generate-project.sh"
. "$helpers/security-epoch.sh"

load_security_epoch
select_project_settings

project="$projects/ShisaCompile.xcodeproj"
products="$derived_data/compile"
generate_project project-compile.yml "$project"

xcode_options=(
  -quiet
  -project "$project"
  -scheme Shisa
  -configuration "$configuration"
  -destination 'generic/platform=macOS'
  -derivedDataPath "$products"
  -onlyUsePackageVersionsFromResolvedFile
  CODE_SIGN_IDENTITY=
  DEVELOPMENT_TEAM=
  PROVISIONING_PROFILE=
  PROVISIONING_PROFILE_SPECIFIER=
)

printf 'Resolving Swift packages for %s\n' "$configuration"
xcodebuild "${xcode_options[@]}" -resolvePackageDependencies

printf 'Building %s without signing\n' "$configuration"
DisableExecutionPolicyExceptionRegistration=YES /usr/bin/sandbox-exec -p '
(version 1)
(allow default)
(deny mach-lookup (global-name "com.apple.lsd.modifydb"))
' /usr/bin/xcodebuild -IDEPackageSupportDisableManifestSandbox=YES "${xcode_options[@]}" \
  'OTHER_SWIFT_FLAGS=$(inherited) -disable-sandbox' build

printf 'Compile-only %s app: %s\n' "$configuration" "$products/Build/Products/$configuration/Shisa.app"
