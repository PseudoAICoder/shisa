select_project_settings() {
    debug_display_name='Shisa Debug'
    release_display_name=Shisa
    debug_fs_name=shisafsdebug
    release_fs_name=shisafs
    debug_manifest_keys="$root/Apps/ReleaseKeys/Debug.json"
    release_manifest_keys="$root/Apps/ReleaseKeys/Release.json"
    if [ "$signing_bundle_id" != "$shisa_official_bundle_id" ]; then
        debug_display_name="Shisa ($signing_bundle_id.debug)"
        release_display_name="Shisa ($signing_bundle_id)"
        debug_fs_name="shisa$(printf '%s' "$signing_bundle_id.debug" | shasum -a 256 | cut -c1-10)"
        release_fs_name="shisa$(printf '%s' "$signing_bundle_id" | shasum -a 256 | cut -c1-10)"
        debug_feed_url=
        release_feed_url=
        debug_feed_key=
        release_feed_key=
        release_manifest_keys=$debug_manifest_keys
    fi
    release_channel=${SHISA_RELEASE_CHANNEL:-production}
    debug_production_url=$debug_feed_url
    release_production_url=$release_feed_url
    debug_staging_url=${debug_feed_url:+${debug_feed_url%/appcast.xml}/staging/appcast.xml}
    release_staging_url=${release_feed_url:+${release_feed_url%/appcast.xml}/staging/appcast.xml}
    case "$release_channel" in
        production) ;;
        staging)
            debug_feed_url=$debug_staging_url
            release_feed_url=$release_staging_url
            ;;
        *)
            printf 'SHISA_RELEASE_CHANNEL must be production or staging.\n' >&2
            return 64
            ;;
    esac
    if [ -z "$release_production_url" ]; then release_channel=; fi
}

check_signed_app() (
    checked_app=$1
    shift
    verify_built_epoch "$checked_app" || return 1
    case "$build_flavor" in
        debug)
            fs_name=$debug_fs_name
            feed_url=$debug_feed_url
            production_url=$debug_production_url
            staging_url=$debug_staging_url
            feed_key=$debug_feed_key
            manifest_keys=$debug_manifest_keys
            ;;
        release)
            fs_name=$release_fs_name
            feed_url=$release_feed_url
            production_url=$release_production_url
            staging_url=$release_staging_url
            feed_key=$release_feed_key
            manifest_keys=$release_manifest_keys
            ;;
    esac
    python3 "$helpers/check-app.py" "$checked_app" "$build_flavor" "$signing_team" "$signing_bundle_id" \
        "$epoch" "$previous_epoch" --feed-url "$feed_url" --feed-key "$feed_key" --fs-name "$fs_name" \
        --channel "$release_channel" --production-url "$production_url" --staging-url "$staging_url" \
        --manifest-keys "$manifest_keys" "$@"
)
