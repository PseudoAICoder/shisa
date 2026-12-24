#!/bin/sh
set -eu
export COPYFILE_DISABLE=1

root="$(cd "$(dirname "$0")/../.." && pwd)"
helpers="$root/tools/build/helpers"
source_scripts="$root/Sources/scripts"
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
        printf 'Usage: tools/build/pkg.sh [--release]\n' >&2
        exit 64
        ;;
esac

. "$helpers/signing-config.sh"
. "$helpers/security-epoch.sh"
. "$helpers/app-settings.sh"
load_security_epoch
select_project_settings
built="$derived_data/$build_flavor/Build/Products/$configuration/Shisa.app"
if [ ! -d "$built" ]; then
    printf 'Build the signed %s app before packaging: %s\n' "$configuration" "$built" >&2
    exit 1
fi
mkdir -p "$root/build/pkg"
stage=$(mktemp -d "$root/build/pkg/stage.XXXXXX")
trap 'rm -rf "$stage"' EXIT
incoming=$(basename "$incoming_folder")
payload_app="$stage/root/$incoming/Shisa.app"
mkdir -p "$stage/root/$incoming" "$stage/scripts"
ditto --norsrc --noextattr --noqtn "$built" "$payload_app"
find "$stage/root" -name '._*' -delete
chmod -R a+rX,go-w "$stage/root"
check_signed_app "$payload_app"
info="$payload_app/Contents/Info.plist"
version=$(plutil -extract CFBundleShortVersionString raw -o - "$info")
build=$(plutil -extract CFBundleVersion raw -o - "$info")
minimum_macos=$(plutil -extract LSMinimumSystemVersion raw -o - "$info")
name="Shisa-$version-$build"
if [ "$flavor" = debug ]; then name="Shisa-Debug-$version-$build"; fi
output_folder="$root/build/pkg"
if [ "$signing_bundle_id" != "$shisa_official_bundle_id" ]; then
    output_folder="$output_folder/$signing_bundle_id"
fi
output="$output_folder/$name.pkg"
mkdir -p "$(dirname "$output")"

pkgbuild --analyze --root "$stage/root" "$stage/component.plist" >/dev/null
plutil -replace 0.BundleIsRelocatable -bool NO "$stage/component.plist"
plutil -replace 0.BundleIsVersionChecked -bool NO "$stage/component.plist"
plutil -replace 0.BundleOverwriteAction -string upgrade "$stage/component.plist"

install -m 755 "$source_scripts/pkg/preinstall" "$source_scripts/pkg/postinstall" "$stage/scripts"
install -m 644 "$source_scripts/pkg/postinstall-lib.sh" "$stage/scripts"
printf 'flavor=%s\nminimum_macos=%s\ninstalled_app_date=%s\nteam_id=%s\nbundle_id=%s\n' \
    "$flavor" "$minimum_macos" "$installed_app_date" "$signing_team" "$signing_bundle_id" > "$stage/scripts/pkg.conf"
chmod 644 "$stage/scripts/pkg.conf"

unsigned="$stage/unsigned.pkg"
pkgbuild --root "$stage/root" --component-plist "$stage/component.plist" --install-location "$folder" \
    --scripts "$stage/scripts" --ownership recommended --identifier "$pkg_id" --version "$version.$build" \
    --min-os-version "$minimum_macos" --compression legacy "$unsigned"

expanded="$stage/expanded"
pkgutil --expand "$unsigned" "$expanded"
appledouble='(^|/)\._'
tar -tf "$expanded/Payload" > "$stage/payload.txt"
find "$expanded/Scripts" -name '._*' -print > "$stage/script-sidecars.txt"
lsbom "$expanded/Bom" > "$stage/bom.txt"
if grep -qE "$appledouble" "$stage/payload.txt" "$stage/bom.txt" || [ -s "$stage/script-sidecars.txt" ]; then
    tar -czf "$stage/Payload" --format odc --no-mac-metadata --no-xattrs --exclude '._*' "@$expanded/Payload"
    mv "$stage/Payload" "$expanded/Payload"
    awk -F '\t' '$1 !~ /(^|\/)\._/' "$stage/bom.txt" > "$stage/bom-clean.txt"
    mkbom -i "$stage/bom-clean.txt" "$expanded/Bom"
    count=$(awk 'END {print NR}' "$stage/bom-clean.txt")
    sed -i '' -E "s/(<payload numberOfFiles=\")[0-9]+/\\1$count/" "$expanded/PackageInfo"
    find "$expanded/Scripts" -name '._*' -delete
    pkgutil --flatten "$expanded" "$stage/clean.pkg"
    mv "$stage/clean.pkg" "$unsigned"
    rm -rf "$expanded"
    pkgutil --expand "$unsigned" "$expanded"
fi

python3 "$helpers/validate-archive.py" "$expanded" "$stage/scripts" "$source_scripts/pkg" \
    "$pkg_id" "$folder" "$minimum_macos" "$version.$build" "$incoming" "$app_agent_label" "$agent_label" "$bundle_commands"

package="$unsigned"
if [ "$flavor" = release ]; then
    keychain=$release_installer_keychain
    identities=$(security find-identity -v -p basic "$keychain")
    identity=$(printf '%s\n' "$identities" | awk -v team="$team" '
        $0 ~ "\"Developer ID Installer: .+ \\(" team "\\)\"$" {
            sub(/^[^"]*"/, ""); sub(/"$/, ""); print; matches++
        }
        END { if (matches != 1) exit 1 }
    ') || { printf 'The keychain needs exactly one valid Developer ID Installer identity for %s.\n' "$team" >&2; exit 1; }
    package="$stage/signed.pkg"
    productsign --timestamp --keychain "$keychain" --sign "$identity" "$unsigned" "$package"
    signature=$(pkgutil --check-signature "$package")
    printf '%s\n' "$signature" | grep -Eq '^[[:space:]]*Signed with a trusted timestamp on:'
    printf '%s\n' "$signature" | grep -Fq "1. $identity"
fi

mv "$package" "$output"
if [ "$flavor" = release ]; then
    printf 'Signed package for notarization: %s\n' "$output"
else
    printf 'Debug package: %s\n' "$output"
fi
