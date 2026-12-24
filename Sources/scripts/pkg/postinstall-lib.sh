# shellcheck shell=sh

shisa_swiftpm_bundle_id=local.swiftpm.shisa
shisa_official_team=DUH2FZN555
shisa_official_bundle_id=tech.samma.apps.shisa
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
pluginkit=/usr/bin/pluginkit
module_suffix=Contents/Extensions/ShisaFS.appex
bundle_commands="shisa"
manifest_limit=1048576

shisa_valid_identity() {
  (
    LC_ALL=C
    export LC_ALL
    [ "$#" -eq 2 ] && [ "${#1}" -eq 10 ] && [ "${#2}" -le 150 ] || exit 1
    case "$1" in
      *[!A-Z0-9]*) exit 1 ;;
    esac
    case "$2" in
      *[!a-z0-9.-]* | *.debug) exit 1 ;;
      "$shisa_official_bundle_id") [ "$1" = "$shisa_official_team" ] || exit 1 ;;
      "$shisa_official_bundle_id".* | "$shisa_swiftpm_bundle_id" | "$shisa_swiftpm_bundle_id".*) exit 1 ;;
    esac
    printf '%s\n' "$2" | grep -qxE '[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?){2,}'
  )
}

shisa_layout() {
  [ "$#" -eq 3 ] || return 1
  shisa_valid_identity "$2" "$3" || return 1
  team=$2
  base_bundle_id=$3
  app_id=$base_bundle_id
  case "$1" in
    release)
      signer="anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = \"$team\""
      install_name=Shisa
      command_suffix=""
      ;;
    debug)
      signer="anchor apple generic and certificate leaf[subject.OU] = \"$team\""
      app_id="$app_id.debug"
      install_name="Shisa Debug"
      command_suffix=-debug
      ;;
    *) return 1 ;;
  esac
  flavor=$1
  if [ "$3" != "$shisa_official_bundle_id" ]; then
    install_name="Shisa ($app_id)"
    command_suffix="-$app_id"
  fi
  folder="/Library/Application Support/$install_name"
  launcher="/Applications/$install_name.app"
  log_folder="/Library/Logs/$install_name"
  manual_link="/usr/local/share/man/man1/shisa$command_suffix.1"
  app="$folder/Shisa.app"
  installed_app_date=202001010000
  root_uid=0
  command_folder=/usr/local/bin
  manual_target="$app/Contents/Resources/shisa.1"
  app_executable="$app/Contents/MacOS/Shisa"
  install_log="$log_folder/install.log"
  install_result="$log_folder/last-install"
  agent_label="$app_id.daemon"
  app_agent_label="$app_id.app"
  app_agent_plist="$app/Contents/Library/LaunchAgents/$app_agent_label.plist"
  bundle_launcher="$app/Contents/Helpers/ShisaLauncher.app"
  launcher_work="$folder/.launcher"
  fs_id="$app_id.fs"
  legacy_hold_folder="$folder/.update-hold"
  hold_marker="$folder/update-hold.marker"
  hold_process="$folder/update-hold.process"
  incoming_folder="$folder/.incoming"
  incoming_app="$incoming_folder/Shisa.app"
  previous_folder="$folder/.previous"
  previous_app="$previous_folder/Shisa"
  hold_folder=""
  hold_app=""
  pkg_id="$app_id.pkg"
  sparkle_rule="$app_id.sparkle2-auth"
  app_requirement="$signer and (identifier \"$app_id\")"
  launcher_requirement="$signer and (identifier \"$app_id.launcher\")"
}

shisa_pkg_layout() {
  unset conf_flavor conf_team conf_bundle_id
  while IFS= read -r entry || [ -n "$entry" ]; do
    case "$entry" in
      flavor=*)
        [ -z "${conf_flavor+x}" ] || return 1
        conf_flavor=${entry#*=}
        ;;
      team_id=*)
        [ -z "${conf_team+x}" ] || return 1
        conf_team=${entry#*=}
        ;;
      bundle_id=*)
        [ -z "${conf_bundle_id+x}" ] || return 1
        conf_bundle_id=${entry#*=}
        ;;
    esac
  done <"$1" || return 1
  [ -n "${conf_flavor-}" ] && [ -n "${conf_team-}" ] && [ -n "${conf_bundle_id-}" ] || return 1
  shisa_layout "$conf_flavor" "$conf_team" "$conf_bundle_id"
}

shisa_plist_string() {
  plutil -extract "$1" raw -expect string -n "$info_plist" 2>/dev/null && printf .
}

shisa_read_app_identity() {
  info_plist="$1/Contents/Info.plist"
  [ -f "$info_plist" ] && [ ! -L "$info_plist" ] || return 1
  bundle_id=$(shisa_plist_string CFBundleIdentifier) || return 1
  bundle_team=$(shisa_plist_string ShisaTeamIdentifier) || return 1
  bundle_base=$(shisa_plist_string ShisaBaseBundleIdentifier) || return 1
  bundle_id=${bundle_id%.}
  bundle_team=${bundle_team%.}
  bundle_base=${bundle_base%.}
}

shisa_app_matches_layout() {
  shisa_read_app_identity "$1" &&
    [ "$bundle_id" = "$app_id" ] && [ "$bundle_team" = "$team" ] && [ "$bundle_base" = "$base_bundle_id" ]
}

pkg_signature_ok() {
  awk -v team="$team" '
    /^ *Status: signed by a developer certificate issued by Apple for distribution$/ { status = 1 }
    /^ *Notarization: trusted by the Apple notary service$/ { notarized = 1 }
    /^ *1\. Developer ID Installer: / { tail = "(" team ")"; if (substr($0, length($0) - length(tail) + 1) == tail) leaf = 1 }
    END { exit (status && notarized && leaf) ? 0 : 1 }
  '
}

manifest_decision() {
  if [ "$2" = found ] && [ "$3" = present ]; then
    echo verify
  elif [ "$1" = no ]; then
    echo continue
  else
    echo fail
  fi
}

registration_user() {
  for candidate in "$1" "$2"; do
    case "$candidate" in
      "" | root | loginwindow | _*) continue ;;
    esac
    echo "$candidate"
    return 0
  done
  return 1
}

root_only() {
  [ "$1" = "${3:-0}" ] && [ $((0$2 & 022)) -eq 0 ]
}

copy_manifest() {
  sudo -u "$user" /bin/sh -c '[ -f "$1" ] && exec /usr/bin/head -c "$2" "$1"' sh "$1" "$((manifest_limit + 1))" >"$2" 2>/dev/null || return 1
  [ "$(stat -f %z "$2")" -le "$manifest_limit" ] && return 0
  say "the pending manifest is larger than $manifest_limit bytes: not used"
  return 1
}

verify_outcome() {
  if [ "$1" = 0 ]; then
    echo ok
  elif [ "$1" = 78 ] && [ "$2" = debug ]; then
    echo no-manifest
  else
    echo fail
  fi
}

prepare_log() {
  if [ -L "$log_folder" ] || { [ -e "$log_folder" ] && [ ! -d "$log_folder" ]; }; then
    rm -f "$log_folder"
  fi
  mkdir -p "$log_folder"
  chown root:wheel "$log_folder"
  chmod 755 "$log_folder"
  if [ -L "$install_log" ]; then
    rm -f "$install_log"
  fi
  touch "$install_log"
  chown root:wheel "$install_log"
  chmod 644 "$install_log"
}

result_folder_secure() {
  [ -d "$log_folder" ] && [ ! -L "$log_folder" ] &&
    root_only "$(stat -f %u "$log_folder")" "$(stat -f %Lp "$log_folder")" "$root_uid"
}

save_install_result() {
  if ! (
    result_folder_secure || exit 1
    if [ -d "$install_result" ] && [ ! -L "$install_result" ]; then
      exit 1
    fi
    result_temp=$(mktemp "$log_folder/.last-install.XXXXXX") || exit 1
    trap 'rm -f "$result_temp"' EXIT
    printf '%s\t%s\n%s' "$install_result_state" "$install_result_time" "$install_result_entries" >"$result_temp" &&
      chmod 644 "$result_temp" &&
      mv -fh "$result_temp" "$install_result"
  ); then
    say "warning: cannot write $install_result"
  fi
}

begin_install_result() {
  install_result_state=started
  install_result_time=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  install_result_entries=
  save_install_result
}

resume_install_result() {
  if result_folder_secure && [ ! -L "$install_result" ] && [ -f "$install_result" ] &&
    root_only "$(stat -f %u "$install_result")" "$(stat -f %Lp "$install_result")" "$root_uid" &&
    [ "$(head -n 1 "$install_result" | cut -f 1)" = started ]; then
    install_result_state=started
    install_result_time=$(head -n 1 "$install_result" | cut -f 2)
    install_result_entries=$(sed -n '2,$p' "$install_result")
    [ -z "$install_result_entries" ] || install_result_entries="$install_result_entries
"
  else
    begin_install_result
  fi
}

record_install_entry() {
  [ -n "${install_result_state:-}" ] || return 0
  result_detail=$(printf '%s' "$2" | LC_ALL=C tr '[:cntrl:]' ' ')
  result_fix=$(printf '%s' "$3" | LC_ALL=C tr '[:cntrl:]' ' ')
  result_entry=$(printf '%s\t%s\t%s' "$1" "$result_detail" "$result_fix")
  install_result_entries="$install_result_entries$result_entry
"
  save_install_result
}

warn_install() {
  say "warning: $1. $2"
  record_install_entry warning "$1" "$2"
}

fail_install_result() {
  say "FAILED: $1"
  install_result_time=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  install_result_state=failed
  record_install_entry failure "$1" "${2:-Check $install_log for details before you try again}"
}

finish_install_result() {
  install_result_time=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  install_result_state=ok
  save_install_result
}

say() {
  line="$(date -u +%Y-%m-%dT%H:%M:%SZ) $script_name: $*"
  echo "$line"
  echo "$line" >>"$install_log"
}

home_of() {
  dscl . -read "/Users/$1" NFSHomeDirectory 2>/dev/null | sed -n -e 's/^NFSHomeDirectory: //p' -e 's/^ //p'
}

find_user() {
  console=$(stat -f %Su /dev/console 2>/dev/null || true)
  user=$(registration_user "${USER:-}" "$console") || user=""
  uid=""
  home=""
  if [ -n "$user" ]; then
    uid=$(id -u "$user" 2>/dev/null) || uid=""
    home=$(home_of "$user")
    [ -n "$uid" ] && [ -n "$home" ] || { say "user $user has no uid or home"; user=""; }
  fi
  [ -z "$user" ] || set_hold_paths
  say "user: ${user:-none} (USER=${USER:-}, console=$console)"
}

set_hold_paths() {
  hold_folder="$home/Library/Application Support/$app_id/update-hold"
  hold_app="$hold_folder/Shisa.app"
}

as_user() {
  launchctl asuser "$uid" sudo -u "$user" "$@"
}

job_loaded() {
  launchctl print "gui/$uid/$1" >/dev/null 2>&1
}

stop_job() {
  job_loaded "$1" || return 0
  say "stopping $1 of $user"
  launchctl bootout "gui/$uid/$1" >>"$install_log" 2>&1
  say "bootout exit $?"
  tries=0
  while job_loaded "$1" && [ "$tries" -lt 20 ]; do
    sleep 0.5
    tries=$((tries + 1))
  done
  ! job_loaded "$1"
}

agent_loaded() {
  job_loaded "$agent_label"
}

stop_agent() {
  stop_job "$agent_label"
}

app_process_pattern() {
  printf '^%s\n' "$(printf '%s' "$app_executable" | sed 's/[][\\.^$*+?(){}|]/\\&/g')"
}

app_copies_run() {
  as_user pgrep -u "$uid" -f "$(app_process_pattern)" >/dev/null 2>&1
}

stop_app() {
  stop_job "$app_agent_label" || return 1
  app_copies_run || return 0
  say "stopping the copies of the app that launchd did not start"
  as_user pkill -u "$uid" -f "$(app_process_pattern)" >>"$install_log" 2>&1
  tries=0
  while app_copies_run && [ "$tries" -lt 10 ]; do
    sleep 0.5
    tries=$((tries + 1))
  done
  ! app_copies_run
}

has_app_agent() {
  [ -f "$app_agent_plist" ]
}

run_agent_command() (
  set -m
  as_user "$app_executable" "$@" &
  command_pid=$!
  trap 'kill -KILL -- "-$command_pid" 2>/dev/null; wait "$command_pid"; exit 124' HUP INT TERM
  ticks=0
  while kill -0 "$command_pid" 2>/dev/null; do
    if [ "$ticks" -ge "${register_wait_ticks:-64}" ]; then
      kill -KILL -- "-$command_pid" 2>/dev/null
      wait "$command_pid"
      return 124
    fi
    sleep 0.25
    ticks=$((ticks + 1))
  done
  wait "$command_pid"
)

registration_result() {
  printf '%s\n' "$register_output" | awk -F '\t' -v label="$1" '
    $1 == "register-result" && $2 == label { result = $3 }
    $0 == label ": requiresApproval" ||
      (index($0, "shisa-app: " label ": ") == 1 && /[(]status requiresApproval[)]$/) { result = "requiresApproval" }
    END { print result }
  '
}

check_registered_agent() {
  result=$(registration_result "$1")
  if [ "$result" = requiresApproval ]; then
    echo requiresApproval
  elif [ "$result" != failed ] && job_loaded "$1"; then
    echo loaded
  else
    echo failed
  fi
}

run_register() {
  register_output=$(run_agent_command --register 2>&1)
  register_status=$?
  printf '%s\n' "$register_output" >>"$install_log"
  say "register exit $register_status"
  daemon_registration=$(check_registered_agent "$agent_label")
  app_registration=absent
  if has_app_agent; then
    app_registration=$(check_registered_agent "$app_agent_label")
  fi
}

report_agent_registration() {
  case "$2" in
    loaded) say "$1 registration: loaded" ;;
    requiresApproval)
      warn_install "$1 registration waits for approval" "Allow Shisa in System Settings > General > Login Items & Extensions"
      ;;
    failed)
      warn_install "$1 registration failed" "Open Shisa and check its background items in Doctor"
      ;;
  esac
}

register_agents() {
  run_register
  if [ "$register_status" != 124 ] && [ "$register_status" != 142 ] &&
    [ "$daemon_registration" != requiresApproval ] && [ "$app_registration" != requiresApproval ] &&
    { [ "$daemon_registration" = failed ] || [ "$app_registration" = failed ]; }; then
    say "an agent did not load; unregister the agents and register once more"
    run_agent_command --unregister-agent >>"$install_log" 2>&1
    case $? in
      124 | 142) warn_install "unregistering the agents timed out" "Open Shisa and check its background items in Doctor" ;;
      *) run_register ;;
    esac
  fi
  case "$register_status" in
    124 | 142) warn_install "registration timed out" "Open Shisa and check its background items in Doctor" ;;
  esac
  report_agent_registration "$agent_label" "$daemon_registration"
  report_agent_registration "$app_agent_label" "$app_registration"
}

start_app() {
  has_app_agent && job_loaded "$app_agent_label" || return 0
  launchctl kickstart "gui/$uid/$app_agent_label" >>"$install_log" 2>&1
  kickstart_status=$?
  if [ "$kickstart_status" -eq 0 ]; then
    say "the app is started: gui/$uid/$app_agent_label"
  else
    warn_install "the app did not start (kickstart exit $kickstart_status)" "Allow Shisa in System Settings > General > Login Items & Extensions"
  fi
}

open_setup() {
  as_user open -n -a "$app" --args --setup >>"$install_log" 2>&1
  setup_status=$?
  say "setup assistant: open exit $setup_status"
  if [ "$setup_status" -ne 0 ]; then
    warn_install "the setup did not open" "Open Shisa from the Applications folder"
  fi
}

module_listed() {
  as_user "$pluginkit" -m -A -D -vvv -i "$fs_id" 2>/dev/null | sed -n 's/^[[:space:]]*Path = //p' | grep -qxF "$1/$module_suffix"
}

register_copy() {
  as_user "$lsregister" -f "$1" >>"$install_log" 2>&1
  say "lsregister -f $1: exit $?"
  as_user "$pluginkit" -a "$1/$module_suffix" >>"$install_log" 2>&1
  say "pluginkit -a $1/$module_suffix: exit $?"
  tries=0
  until module_listed "$1"; do
    [ "$tries" -lt "${register_tries:-10}" ] || return 1
    sleep 0.5
    tries=$((tries + 1))
  done
}

set_installed_app_date() {
  app_date=$(sed -n 's/^installed_app_date=//p' "${here:-/nonexistent}/pkg.conf" 2>/dev/null)
  TZ=UTC touch -m -t "${app_date:-$installed_app_date}" "$app" ||
    warn_install "cannot set the date of $app" "Open Shisa and run its checks after the daemon starts"
}

register_installed_app() {
  register_copy "$app"
}

unregister_copy() {
  as_user "$pluginkit" -r "$1/$module_suffix" >>"$install_log" 2>&1
  as_user "$lsregister" -u "$1/$module_suffix" >>"$install_log" 2>&1
  as_user "$lsregister" -u "$1/Contents/Helpers/ShisaDaemon.app" >>"$install_log" 2>&1
  as_user "$lsregister" -u "$1/Contents/Helpers/ShisaLauncher.app" >>"$install_log" 2>&1
  as_user "$lsregister" -u "$1" >>"$install_log" 2>&1
  say "unregistered $1"
}

write_hold_process() {
  hold_started=$1
  started_text=$(LC_ALL=C TZ=UTC ps -p "$$" -o lstart=) || return 1
  process_started=$(LC_ALL=C TZ=UTC date -j -f '%a %b %e %T %Y' "$started_text" +%s) || return 1
  (umask 022 && printf '%s %s %s\n' "$hold_started" "$$" "$process_started" >"$hold_process") &&
    chown root:wheel "$hold_process" && chmod 644 "$hold_process"
}

write_hold_marker() {
  hold_started=$(date +%s) || return 1
  rm -f "$hold_marker" || return 1
  (umask 022 && printf 'hold=%s\nstarted=%s\n' "$hold_folder" "$hold_started" >"$hold_marker") &&
    chown root:wheel "$hold_marker" && chmod 644 "$hold_marker" || return 1
  if ! { rm -f "$hold_process" && write_hold_process "$hold_started"; }; then
    rm -f "$hold_process"
    say "could not identify this postinstall process; the hold uses the installer check"
  fi
  return 0
}

remove_hold() {
  rm -f "$hold_process"
  if [ -e "$hold_marker" ] || [ -L "$hold_marker" ]; then
    rm -f "$hold_marker"
    say "removed the hold marker $hold_marker"
  fi
  [ -n "$hold_folder" ] && [ -n "${user:-}" ] || return 0
  as_user test -e "$hold_folder" || as_user test -L "$hold_folder" || return 0
  if ! as_user test -L "$hold_folder" && as_user test -d "$hold_app"; then
    unregister_copy "$hold_app"
  fi
  as_user rm -rf "$hold_folder"
  say "removed the hold copy $hold_folder"
}

remove_legacy_hold() {
  [ -e "$legacy_hold_folder" ] || [ -L "$legacy_hold_folder" ] || return 0
  if [ -n "${user:-}" ] && [ ! -L "$legacy_hold_folder" ] && [ -d "$legacy_hold_folder/Shisa.app" ]; then
    unregister_copy "$legacy_hold_folder/Shisa.app"
  fi
  rm -rf "$legacy_hold_folder"
  say "removed the hold copy of an earlier update $legacy_hold_folder"
}

hold_installed_copy() {
  if [ ! -d "$app" ]; then
    say "no earlier app at $app: nothing to hold"
    return 0
  fi
  if ! module_listed "$app"; then
    say "the module of $app is not registered for $user: nothing to hold"
    return 0
  fi
  if ! write_hold_marker; then
    warn_install "cannot write $hold_marker; the module can turn off during the update" "If Shisa FS turns off, turn it on again in System Settings > General > Login Items & Extensions > File System Extensions"
    rm -f "$hold_marker" "$hold_process"
    return 0
  fi
  if ! { as_user mkdir -p "$(dirname "$hold_folder")" && as_user mkdir -m 700 "$hold_folder" && as_user ditto "$app" "$hold_app"; }; then
    warn_install "cannot copy $app to $hold_folder; the module can turn off during the update" "If Shisa FS turns off, turn it on again in System Settings > General > Login Items & Extensions > File System Extensions"
    as_user rm -rf "$hold_folder"
    rm -f "$hold_marker" "$hold_process"
    return 0
  fi
  if register_copy "$hold_app"; then
    say "hold copy registered: $hold_app/$module_suffix"
  else
    warn_install "the hold copy is not registered; the module can turn off during the update" "If Shisa FS turns off, turn it on again in System Settings > General > Login Items & Extensions > File System Extensions"
  fi
}

remove_incoming() {
  [ -e "$incoming_folder" ] || [ -L "$incoming_folder" ] || return 0
  rm -rf "$incoming_folder" || return 1
  say "removed $incoming_folder"
}

prepare_incoming_app() {
  if [ -L "$incoming_folder" ] || [ -L "$incoming_app" ] || [ ! -d "$incoming_app" ]; then
    say "the installer put no app at $incoming_app"
    return 1
  fi
  chown -R root:wheel "$incoming_folder" && chmod -R go-w "$incoming_folder"
}

commit_incoming_app() {
  if [ "$previous" = yes ]; then
    mv "$app" "$previous_app" || return 1
  fi
  mv "$incoming_app" "$app"
}

repair_swap() {
  [ ! -L "$folder" ] && [ ! -L "$previous_folder" ] && [ ! -L "$app" ] || return 1
  if [ -e "$app" ]; then
    [ -d "$app" ] && return 0
    return 1
  fi
  [ ! -L "$previous_app" ] || return 1
  [ -e "$previous_app" ] || return 0
  [ -d "$previous_app" ] && mv "$previous_app" "$app" || return 1
  say "put the earlier bundle back at $app"
}

finish_bundle() {
  link_commands || warn_install "cannot finish the command links" "Run the command link check in Doctor"
  link_manual
  place_launcher
}

recover_install() {
  repair_swap || return 1
  [ -d "$previous_folder" ] || return 0
  if [ -d "$app" ]; then
    codesign --verify --deep --strict -R "=$app_requirement" "$app" >>"$install_log" 2>&1 || return 1
    set_installed_app_date
    finish_bundle
    if [ -f "$previous_folder/first" ]; then
      [ -z "$user" ] || open_setup
    elif [ -f "$previous_folder/quiet" ]; then
      remove_hold
      start_previous_app
    fi
  else
    unlink_commands
  fi
  rm -rf "$previous_folder"
}

forget_receipt() {
  pkgutil --pkg-info "$pkg_id" >/dev/null 2>&1 || return 0
  pkgutil --forget "$pkg_id" >/dev/null && say "forgot the pkg receipt $pkg_id"
}

other_users_of_bundle() {
  [ -d "$app" ] || return 0
  lsof -w -n -P -l -a -d txt -F u +D "$app" 2>/dev/null | sed -n 's/^u//p' | sort -un | while read -r other; do
    [ "$other" = 0 ] || [ "$other" = "${uid:-}" ] || id -un "$other"
  done
}

warn_about_other_users() {
  others=$(other_users_of_bundle)
  [ -z "$others" ] || warn_install "Shisa also runs for $others and this install handles only ${user:-no user}" "Ask the other users to log out and log in again"
}

start_previous_app() {
  remove_legacy_hold
  if [ -z "$user" ]; then
    say "no user at the console: after login, run '$app_executable' --register"
    return 0
  fi
  register_installed_app || warn_install "the earlier module is not registered" "Open Shisa to start the daemon, then check Shisa FS"
  register_agents
  start_app
  if [ -n "$hold_folder" ] && as_user test -d "$hold_folder"; then
    say "the hold copy stays until the daemon sees no installer and a stable registration: $hold_folder"
  fi
}

command_link() {
  echo "$command_folder/$1$command_suffix"
}

command_target() {
  echo "$app/Contents/Helpers/$1"
}

link_stage() {
  printf '%s/.shisa-%s.new' "$(dirname "$1")" "$(basename "$1")"
}

clear_link_stage() {
  staged=$(link_stage "$1")
  if [ -L "$staged" ] && [ "$(readlink "$staged")" = "$2" ] &&
     { [ "$(id -u)" != 0 ] || [ "$(stat -f %u "$staged")" = "$root_uid" ]; }; then
    rm -f "$staged"
  fi
}

replace_link() (
  destination=$1
  target_file=$2
  scratch=$(link_stage "$destination")
  clear_link_stage "$destination" "$target_file" || return 1
  if [ -L "$destination" ] && [ "$(readlink "$destination")" = "$target_file" ] &&
     { [ "$(id -u)" != 0 ] || [ "$(stat -f %u "$destination")" = "$root_uid" ]; }; then
    return 0
  fi
  if { [ -d "$destination" ] && [ ! -L "$destination" ]; } ||
     [ -e "$scratch" ] || [ -L "$scratch" ]; then
    return 1
  fi
  ln -sh "$target_file" "$scratch" || return 1
  trap 'rm -f "$scratch"' EXIT
  if [ "$(id -u)" = 0 ]; then
    chown -h root:wheel "$scratch" || return 1
  fi
  mv -fh "$scratch" "$destination" &&
    [ -L "$destination" ] && [ "$(readlink "$destination")" = "$target_file" ]
)

link_commands() {
  command_app=${1:-$app}
  for command in $bundle_commands; do
    link=$(command_link "$command")
    command_file=$(command_target "$command")
    if [ ! -x "$command_app/Contents/Helpers/$command" ]; then
      if [ "$command_app" = "$app" ]; then
        remove_our_link "$link" "$command_file"
        say "no command $command in this version: no link $link"
      fi
      continue
    fi
    if { [ -L "$link" ] || [ -e "$link" ]; } && [ "$(readlink "$link")" != "$command_file" ]; then
      say "replacing $(stat -f '%HT of %Su' "$link") at $link"
    fi
    if ! replace_link "$link" "$command_file"; then
      say "cannot make $link"
      return 1
    fi
    say "command link: $link -> $(readlink "$link"), owner $(stat -f '%Su:%Sg' "$link")"
  done
}

unlink_commands() {
  for command in $bundle_commands; do
    clear_link_stage "$(command_link "$command")" "$(command_target "$command")"
    remove_our_link "$(command_link "$command")" "$(command_target "$command")"
  done
}

unlink_manual() {
  clear_link_stage "$manual_link" "$manual_target"
  remove_our_link "$manual_link" "$manual_target"
}

remove_our_link() {
  if [ -L "$1" ] && [ "$(readlink "$1")" = "$2" ]; then
    rm -f "$1" && say "removed $1"
  elif [ -L "$1" ] || [ -e "$1" ]; then
    say "left $1: it is not a link to $2, so it is not ours"
  fi
}

launcher_exists() {
  [ -L "$launcher" ] || [ -e "$launcher" ]
}

is_shisa_launcher() {
  [ ! -L "$1" ] && [ -d "$1" ] && [ "$(stat -f %u "$1")" = "$root_uid" ] \
    && codesign --verify --strict -R "=$launcher_requirement" "$1" >/dev/null 2>&1
}

make_launcher_work() {
  [ -d "$folder" ] || mkdir -m 755 "$folder" || return 1
  put_launcher_back
  ! has_old_launcher || return 1
  rm -rfx "$launcher_work" && mkdir -m 711 "$launcher_work"
}

take_launcher_away() {
  launcher_exists || return 0
  mv -f "$launcher" "$launcher_work/old"
}

has_old_launcher() {
  [ -L "$launcher_work/old" ] || [ -e "$launcher_work/old" ]
}

discard_old_launcher() {
  rm -rfx "$launcher_work/discard"
  mv -h "$launcher_work/old" "$launcher_work/discard" && rm -rfx "$launcher_work/discard"
}

put_launcher_back() {
  has_old_launcher || return 0
  if launcher_exists && is_shisa_launcher "$launcher_work/old"; then
    discard_old_launcher
  elif ! launcher_exists && mv -h "$launcher_work/old" "$launcher"; then
    say "put back what was at $launcher"
  else
    keep_old_launcher
  fi
}

keep_old_launcher() {
  number=1
  kept="${launcher%.app} (other).app"
  while [ -L "$kept" ] || [ -e "$kept" ]; do
    number=$((number + 1))
    kept="${launcher%.app} (other $number).app"
  done
  if mv -h "$launcher_work/old" "$kept"; then
    say "kept what was at $launcher, which is not the Shisa launcher, as $kept"
  else
    warn_install "what was at $launcher is in $launcher_work/old" "Ask an administrator to move the saved app to the folder where you want it"
  fi
}

clear_launcher_work() {
  has_old_launcher || rm -rfx "$launcher_work"
}

place_launcher() {
  if [ ! -d "$bundle_launcher" ]; then
    say "this version has no launcher"
    remove_launcher
    return 0
  fi
  if ! put_launcher_back || has_old_launcher; then
    warn_install "cannot recover the saved launcher in $launcher_work" "Ask an administrator to check the saved launcher"
    return 0
  fi
  if is_shisa_launcher "$launcher" && diff -qr "$bundle_launcher" "$launcher" >/dev/null 2>&1; then
    clear_launcher_work
    say "launcher unchanged: $launcher"
    return 0
  fi
  if ! { make_launcher_work && ditto "$bundle_launcher" "$launcher_work/new.app"; }; then
    warn_install "cannot copy the launcher to $launcher_work" "Open Shisa with: open -a '$app'"
    return 0
  fi
  if ! codesign --verify --strict -R "=$launcher_requirement" "$launcher_work/new.app" >>"$install_log" 2>&1; then
    warn_install "the launcher does not meet the signature requirement" "Open Shisa with: open -a '$app'"
    rm -rfx "$launcher_work"
    return 0
  fi
  inode=$(stat -f %i "$launcher_work/new.app")
  if take_launcher_away && mv -h "$launcher_work/new.app" "$launcher" && [ "$(stat -f %i "$launcher" 2>/dev/null)" = "$inode" ]; then
    say "launcher: $launcher"
    put_launcher_back
  else
    warn_install "cannot put the launcher at $launcher" "Open Shisa with: open -a '$app'"
    put_launcher_back
  fi
  clear_launcher_work
  return 0
}

remove_launcher() {
  launcher_exists || return 0
  if ! is_shisa_launcher "$launcher"; then
    say "left $launcher: it is not the Shisa launcher"
    return 0
  fi
  if ! { make_launcher_work && take_launcher_away; }; then
    warn_install "cannot remove $launcher" "Move it to the Trash in Finder"
    return 1
  fi
  if ! is_shisa_launcher "$launcher_work/old"; then
    put_launcher_back
    clear_launcher_work
    say "left $launcher: it is not the Shisa launcher"
    return 0
  fi
  discard_old_launcher
  clear_launcher_work
  say "removed $launcher"
}

link_manual() {
  if [ ! -f "$manual_target" ]; then
    warn_install "no manual page at $manual_target" "Use the Shisa User Guide for command help"
    return 0
  fi
  manual_folder=$(dirname "$manual_link")
  if [ -L "$manual_folder" ]; then
    warn_install "$manual_folder is a link" "Ask an administrator to check $manual_folder"
    return 0
  fi
  if [ ! -d "$manual_folder" ] && ! (umask 022 && mkdir -p "$manual_folder"); then
    warn_install "cannot make $manual_folder" "Ask an administrator to check $manual_folder"
    return 0
  fi
  if ! replace_link "$manual_link" "$manual_target"; then
    warn_install "cannot make $manual_link" "Ask an administrator to check the manual link"
    return 0
  fi
  say "manual link: $manual_link -> $manual_target"
}
