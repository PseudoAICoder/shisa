#!/bin/sh
set -u
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH

here="$(cd "$(dirname "$0")" && pwd -P)" || exit 1
. "$here/pkg/postinstall-lib.sh"

say() {
  echo "$*"
}

remove() {
  if [ -e "$1" ] || [ -L "$1" ]; then
    if rm -rf "$1"; then say "removed $1"; else status=1; fi
  fi
}

find_installed_user() {
  user=$(registration_user "${SUDO_USER:-}" "$(stat -f %Su /dev/console 2>/dev/null)") || user=""
  [ -n "$user" ] || return 0
  uid=$(id -u "$user") || { user=""; return 0; }
  home=$(home_of "$user")
}

refuse_while_the_daemon_runs() {
  [ -n "$user" ] && agent_loaded || return 0
  say "The Shisa daemon ($agent_label) still runs for $user."
  say "Run \`shisa$command_suffix uninstall\` as $user first: it restores the protected files and unregisters the daemon."
  exit 1
}

refuse_while_another_user_runs_shisa() {
  others=$(other_users_of_bundle)
  [ -n "$others" ] || return 0
  say "Shisa still runs for these other users of this Mac:" $others
  say "Each of them must log in and run \`shisa$command_suffix uninstall\` first: it restores their protected files. Nothing was removed."
  exit 1
}

unregister_app() {
  [ -n "$user" ] || return 0
  if [ -x "$app_executable" ]; then
    as_user "$app_executable" --unregister-app
  fi
  stop_app || say "The Shisa app still runs for $user. Quit it, or log out."
}

remove_app_settings() {
  [ -n "$user" ] || return 0
  if as_user defaults delete "$app_id" >/dev/null 2>&1; then say "removed the settings of the app ($app_id)"; fi
}

remove_install_folder() {
  if has_old_launcher; then
    say "An app that is not ours is in $launcher_work/old. Move it to the folder that you want, then delete $folder."
    status=1
    remove "$incoming_folder"
  else
    remove "$folder"
  fi
}

uninstall_layout() {
  case "$here" in
    */Contents/Resources) installed_bundle=${here%/Contents/Resources} ;;
    *) return 1 ;;
  esac
  shisa_read_app_identity "$installed_bundle" || return 1
  shisa_layout "$1" "$bundle_team" "$bundle_base" || return 1
  [ "$bundle_id" = "$app_id" ] && [ ! -L "$folder" ] && [ ! -L "$app" ] || return 1
  uninstall_target=$app
  if [ ! -e "$app" ]; then
    [ ! -L "$incoming_folder" ] && [ ! -L "$incoming_app" ] || return 1
    uninstall_target=$incoming_app
  fi
  [ "$installed_bundle" = "$(cd "$uninstall_target" && pwd -P)" ] &&
    codesign --verify --deep --strict -R "=$app_requirement" "$installed_bundle"
}

main() {
  case "${1:-}" in
    --release | --debug) ;;
    *) echo "usage: sudo $0 --release | --debug" >&2; exit 64 ;;
  esac
  if [ "$(id -u)" -ne 0 ]; then
    echo "Run this as root: sudo '$0' $1" >&2
    exit 1
  fi
  if ! uninstall_layout "${1#--}"; then
    say "Cannot verify the identity of the installed Shisa app."
    exit 1
  fi
  install_log=/dev/null
  repair_swap || { say "Cannot repair the interrupted swap."; exit 1; }
  if [ "$uninstall_target" = "$incoming_app" ] && [ -d "$app" ]; then
    shisa_app_matches_layout "$app" && codesign --verify --deep --strict -R "=$app_requirement" "$app" ||
      { say "Cannot verify the identity of the restored Shisa app."; exit 1; }
  fi
  find_installed_user
  refuse_while_the_daemon_runs
  refuse_while_another_user_runs_shisa
  trap '' PIPE HUP

  if [ -n "$user" ] && [ -n "$home" ]; then
    set_hold_paths
    remove_hold
  fi
  status=0
  put_launcher_back
  remove_launcher || status=1
  unlink_commands
  unlink_manual
  forget_receipt
  if security authorizationdb read "$sparkle_rule" >/dev/null 2>&1; then
    security authorizationdb remove "$sparkle_rule" >/dev/null 2>&1 && say "removed the authorization rule $sparkle_rule"
  fi
  unregister_app
  remove_app_settings
  remove "$log_folder"
  if [ -d "$app" ]; then
    remove_incoming && mkdir -m 700 "$incoming_folder" && mv "$app" "$incoming_app" || exit 1
  fi
  remove_install_folder
  say "The vault (vault.sqlite in the user's Library/Application Support) and its keychain items were not touched. The audit log in the user's Library/Logs stays too."
  exit "$status"
}

main "$@"
