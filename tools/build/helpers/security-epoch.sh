positive_epoch() {
    case "$1" in
        '' | 0* | *[!0-9]*) return 1 ;;
    esac
    [ "$1" -le 9223372036854775807 ] 2>/dev/null
}

release_epoch_error() {
    if ! positive_epoch "$1"; then
        printf "The security epoch '%s' must be a positive integer.\n" "$1"
    elif [ "$1" -eq 1 ]; then
        if [ -n "$2" ]; then
            printf "Epoch 1 has no previous epoch. Got '%s'.\n" "$2"
        fi
    elif [ "$2" != "$(($1 - 1))" ]; then
        printf "A release at epoch %s must keep epoch %s. Got '%s'.\n" "$1" "$(($1 - 1))" "$2"
    fi
}

load_security_epoch() {
    release_epoch=1
    release_previous_epoch=
    refusal=$(release_epoch_error "$release_epoch" "$release_previous_epoch")
    if [ -n "$refusal" ]; then
        printf '%s\n' "$refusal" >&2
        return 64
    fi

    debug_epoch=$release_epoch
    debug_previous_epoch=$release_previous_epoch
    if [ "${SHISA_EPOCH+x}${SHISA_PREVIOUS_EPOCH+x}" != "" ]; then
        if [ "$build_flavor" != debug ]; then
            printf 'Security epoch overrides are only for Debug builds.\n' >&2
            return 64
        fi
        debug_epoch=${SHISA_EPOCH-$debug_epoch}
        debug_previous_epoch=${SHISA_PREVIOUS_EPOCH-$debug_previous_epoch}
        if [ -n "$debug_previous_epoch" ] || ! positive_epoch "$debug_epoch"; then
            refusal=$(release_epoch_error "$debug_epoch" "$debug_previous_epoch")
            if [ -n "$refusal" ]; then
                printf '%s\n' "$refusal" >&2
                return 64
            fi
        fi
    fi

    debug_daemon_entitlements=ShisaDaemon
    release_daemon_entitlements=ShisaDaemon
    if [ -n "$debug_previous_epoch" ]; then debug_daemon_entitlements=ShisaDaemonEpochChange; fi
    if [ -n "$release_previous_epoch" ]; then release_daemon_entitlements=ShisaDaemonEpochChange; fi
    case "$build_flavor" in
        debug) epoch=$debug_epoch; previous_epoch=$debug_previous_epoch ;;
        release) epoch=$release_epoch; previous_epoch=$release_previous_epoch ;;
    esac
}

verify_built_epoch() (
    app=$1
    daemon_info="$app/Contents/Helpers/ShisaDaemon.app/Contents/Info.plist"
    for info in "$app/Contents/Info.plist" "$daemon_info"; do
        actual=$(plutil -extract ShisaSecurityEpoch raw -expect string -o - "$info") || return 1
        if [ "$actual" != "$epoch" ]; then
            printf '%s: expected security epoch %s, got %s. Rebuild before packaging.\n' "$info" "$epoch" "$actual" >&2
            return 1
        fi
    done
    actual_previous=$(plutil -extract ShisaPreviousSecurityEpoch raw -expect string -o - "$daemon_info") || return 1
    if [ "$actual_previous" != "$previous_epoch" ]; then
        printf "%s: expected previous security epoch '%s', got '%s'. Rebuild before packaging.\n" \
            "$daemon_info" "$previous_epoch" "$actual_previous" >&2
        return 1
    fi
)
