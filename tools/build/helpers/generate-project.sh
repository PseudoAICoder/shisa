generate_project() (
    spec="$root/$1"
    project_file="$2"
    output="$(dirname "$project_file")"
    pins="$project_file/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"

    mkdir -p "$output"
    export SHISA_PACKAGE_ROOT="$root" SHISA_GENERATED_SETTINGS="${project_file%.xcodeproj}-settings" \
    SHISA_GEN_DEBUG_EPOCH="$debug_epoch" SHISA_GEN_DEBUG_PREVIOUS_EPOCH="$debug_previous_epoch" \
    SHISA_GEN_RELEASE_EPOCH="$release_epoch" SHISA_GEN_RELEASE_PREVIOUS_EPOCH="$release_previous_epoch" \
    SHISA_GEN_DEBUG_DAEMON_ENTITLEMENTS="$debug_daemon_entitlements" \
    SHISA_GEN_RELEASE_DAEMON_ENTITLEMENTS="$release_daemon_entitlements" \
    SHISA_GEN_TEAM="$signing_team" SHISA_GEN_BUNDLE_ID="$signing_bundle_id" \
    SHISA_GEN_DEBUG_DAEMON_PROFILE="$debug_daemon_profile" SHISA_GEN_DEBUG_FS_PROFILE="$debug_fs_profile" \
    SHISA_GEN_RELEASE_APP_PROFILE="$release_app_profile" SHISA_GEN_RELEASE_DAEMON_PROFILE="$release_daemon_profile" \
    SHISA_GEN_RELEASE_FS_PROFILE="$release_fs_profile" \
    SHISA_GEN_DEBUG_APPLICATION_KEYCHAIN="$debug_application_keychain" \
    SHISA_GEN_RELEASE_APPLICATION_KEYCHAIN="$release_application_keychain" \
    SHISA_GEN_DEBUG_DISPLAY_NAME="$debug_display_name" SHISA_GEN_RELEASE_DISPLAY_NAME="$release_display_name" \
    SHISA_GEN_DEBUG_FS_NAME="$debug_fs_name" SHISA_GEN_RELEASE_FS_NAME="$release_fs_name" \
    SHISA_GEN_CHANNEL="$release_channel" \
    SHISA_GEN_DEBUG_PRODUCTION_URL="$debug_production_url" SHISA_GEN_RELEASE_PRODUCTION_URL="$release_production_url" \
    SHISA_GEN_DEBUG_STAGING_URL="$debug_staging_url" SHISA_GEN_RELEASE_STAGING_URL="$release_staging_url" \
    SHISA_GEN_DEBUG_FEED_URL="$debug_feed_url" SHISA_GEN_RELEASE_FEED_URL="$release_feed_url" \
    SHISA_GEN_DEBUG_FEED_KEY="$debug_feed_key" SHISA_GEN_RELEASE_FEED_KEY="$release_feed_key" \
    SHISA_GEN_DEBUG_MANIFEST_KEYS="$debug_manifest_keys" SHISA_GEN_RELEASE_MANIFEST_KEYS="$release_manifest_keys"
    xcodegen generate --quiet --spec "$spec" --project-root "$root" --project "$output" || return
    python3 "$root/tools/build/helpers/validate-project.py" "$project_file" || return
    mkdir -p "$(dirname "$pins")"
    cp "$root/tools/build/helpers/Xcode.Package.resolved" "$pins"
)
