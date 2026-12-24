. "$root/Sources/scripts/pkg/postinstall-lib.sh"

signing_config="${SHISA_SIGNING_CONFIG-$root/tools/build/signing.conf}"
signing_values=$(python3 "$root/tools/build/helpers/read-signing-config.py" "$signing_config") || exit 64
{
    IFS= read -r signing_team
    IFS= read -r signing_bundle_id
    IFS= read -r debug_daemon_profile
    IFS= read -r debug_fs_profile
    IFS= read -r release_app_profile
    IFS= read -r release_daemon_profile
    IFS= read -r release_fs_profile
    IFS= read -r debug_application_keychain
    IFS= read -r release_application_keychain
    IFS= read -r release_installer_keychain
    IFS= read -r debug_feed_url
    IFS= read -r debug_feed_key
    IFS= read -r release_feed_url
    IFS= read -r release_feed_key
} <<EOF_VALUES
$signing_values
EOF_VALUES

if ! shisa_layout "$build_flavor" "$signing_team" "$signing_bundle_id"; then
    printf '%s: Invalid Apple team ID or app bundle ID prefix.\n' "$signing_config" >&2
    exit 64
fi

projects="$root/build/projects"
derived_data="$root/DerivedData"
if [ "$signing_bundle_id" != "$shisa_official_bundle_id" ]; then
    projects="$projects/contributor/$signing_bundle_id"
    derived_data="$derived_data/contributor/$signing_bundle_id"
fi
