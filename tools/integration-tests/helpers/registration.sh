# Registration of app copies with pluginkit and LaunchServices, for test scripts that build, copy or launch Shisa.app.
# Source it. Only one copy of the FSKit module may be registered: a script removes
# every copy it made, and the build-folder copy too when that copy was not registered before the script started.
# Launching an app registers it, and so does an Xcode build (its RegisterWithLaunchServices step).

lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
pluginkit=/usr/bin/pluginkit
module_suffix=Contents/Extensions/ShisaFS.appex

real_path() {
    if [ -d "$1" ]; then (cd "$1" && pwd -P); else echo "$1"; fi
}

registered_module_paths() {
    "$pluginkit" -m -A -D -vvv -i "$1" 2>/dev/null | sed -n 's/^[[:space:]]*Path = //p'
}

# module_registered FS_ID APP: true when pluginkit lists the module of APP.
module_registered() {
    registered_module_paths "$1" | grep -qxF "$(real_path "$2")/$module_suffix"
}

# unregister_apps APP...: removes each app's module from pluginkit and the app from LaunchServices. Call it before
# deleting the app.
unregister_apps() {
    local app real helper
    for app in "$@"; do
        [ -n "$app" ] && [ -d "$app" ] || continue
        real=$(real_path "$app")
        "$pluginkit" -r "$real/$module_suffix" >/dev/null 2>&1 || true
        "$lsregister" -u "$real/$module_suffix" >/dev/null 2>&1 || true
        for helper in ShisaDaemon ShisaLauncher; do
            [ ! -d "$real/Contents/Helpers/$helper.app" ] || "$lsregister" -u "$real/Contents/Helpers/$helper.app" >/dev/null 2>&1 || true
        done
        "$lsregister" -u "$real" >/dev/null 2>&1 || true
    done
}

# still_registered FS_ID PATH...: prints each PATH (an app, or a folder that held apps) under which pluginkit still
# lists a module.
still_registered() {
    local id=$1 listed path real
    shift
    listed=$(registered_module_paths "$id")
    for path in "$@"; do
        [ -n "$path" ] || continue
        real=$(real_path "$path")
        echo "$listed" | grep -qF "$real/" && echo "$path"
    done
    return 0
}
