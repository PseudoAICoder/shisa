#!/bin/bash
# Runs ShisadIntegrationTests in a macOS virtual machine, so that nobody has to turn "Shisa Debug FS" on in System
# Settings on this Mac. The Debug app, its module switch and its test vaults exist only in the machine.
#
# usage: tools/integration-tests/integration-vm.sh --image IMAGE [--keep] [--live] [--filter PATTERN ...]
#        tools/integration-tests/integration-vm.sh --vm NAME [--live] [--filter PATTERN ...]
#
#   --image IMAGE  clone IMAGE (a local Tart machine or an OCI image), run the tests in the clone and delete the clone.
#                  IMAGE itself does not change.
#   --vm NAME      run the tests in the existing Tart machine NAME. A stopped machine is started, and stopped at the end.
#                  A running machine stays running. The test files stay in it, in ~/shisa-integration.
#   --keep         with --image: leave the clone running, to look into a failure.
#   --live         also run the tests of the Trash and of a disk image (SHISA_INTEGRATION_LIVE=1).
#   --filter       run only the tests whose name matches; can be repeated.
#
# For the full suite, use --live from the start. Only the iCloud Drive test is skipped then.
#
# There is no default machine. Whoever runs this script (a person or an agent) selects or makes one first:
#
#   1. Install Tart if it is missing: brew install cirruslabs/cli/tart
#   2. Look for a machine or an image that is on this Mac already: tart list
#      Prefer --image with one of them: the clone takes seconds and almost no disk space, and each run starts clean.
#      Use --vm only with a machine that is yours to change, and for one run at a time. Never use a machine that another
#      session works in.
#   3. Only if there is none, download one (about 35 GB; check the free disk space first), for example:
#      tart clone ghcr.io/cirruslabs/macos-golden-gate-vanilla:latest shisa-base
#      tools/integration-tests/integration-vm.sh --image shisa-base
#
# The machine must have:
#   - macOS 27.0 or later, on Apple silicon
#   - the user admin with the password admin, logged in on the screen (automatic login), with sudo without a password.
#     For another user, set SHISA_VM_USER and SHISA_VM_PASSWORD.
#   - Remote Login (SSH) on, with Full Disk Access for remote users: the script writes FSKit's enabledModules.plist
# The Cirrus Labs "vanilla" images have all of this. SIP can stay on. Xcode is not needed in the machine.
#
# Apple allows two running macOS machines on one Mac. When two run already, the script waits for one to stop.
# The signed Debug build uses the Developer ID profiles in tools/build/signing.conf.
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$script_dir/../.." && pwd)"
helpers="$root/tools/build/helpers"
guest_user=${SHISA_VM_USER:-admin}
export SHISA_VM_PASSWORD=${SHISA_VM_PASSWORD:-admin}
guest_folder=shisa-integration
slot_wait_seconds=3600
prefix=shisa-it-
export TART_NO_AUTO_PRUNE=1

image=""
machine=""
keep=no
live=0
filters=()
documentation() { sed -n '2,/^[^#]/s/^# \{0,1\}//p' "$0" >&2; }
usage_error() {
  echo "error: $*" >&2
  echo >&2
  documentation
  exit 64
}
while [ $# -gt 0 ]; do
  case "$1" in
    --image|--vm|--filter)
      [ $# -ge 2 ] && [ -n "$2" ] || usage_error "$1 needs a value"
      case "$1" in
        --image) image=$2 ;;
        --vm) machine=$2 ;;
        --filter) filters+=(--filter "$2") ;;
      esac
      shift 2 ;;
    --keep) keep=yes; shift ;;
    --live) live=1; shift ;;
    -h|--help) documentation; exit 0 ;;
    *) usage_error "unknown argument $1" ;;
  esac
done
[ -n "$image$machine" ] || usage_error "select the machine to test in: --image IMAGE or --vm NAME"
[ -z "$image" ] || [ -z "$machine" ] || usage_error "use --image or --vm, not both"
[ -z "$machine" ] || [ "$keep" = no ] || usage_error "--keep is only for --image; --vm never deletes the machine"
tart=$(command -v tart) || { echo "no Tart: brew install cirruslabs/cli/tart" >&2; exit 69; }

machine_state() { "$tart" get "$1" --format json 2>/dev/null | plutil -extract State raw -o - - 2>/dev/null; }
if [ -n "$machine" ] && [ -z "$(machine_state "$machine")" ]; then
  echo "no Tart machine is named $machine; see: $tart list" >&2
  exit 66
fi

build_flavor=debug
unset SHISA_EPOCH SHISA_PREVIOUS_EPOCH SHISA_RELEASE_CHANNEL
. "$helpers/signing-config.sh"
. "$helpers/security-epoch.sh"
load_security_epoch
app="$derived_data/debug/Build/Products/Debug/Shisa.app"
module=$fs_id

current_debug_build() {
  local sources
  [ -x "$app/Contents/MacOS/Shisa" ] && [ -x "$app/Contents/Helpers/shisa" ] || return 1
  shisa_app_matches_layout "$app" && verify_built_epoch "$app" || return 1
  sources=$(python3 "$helpers/build-stamp.py" snapshot "$root" "$signing_config") || return 1
  python3 - "$app.sources" "$sources" "$signing_team" "$signing_bundle_id" "$epoch" "$previous_epoch" <<'PY'
import json
import sys
from pathlib import Path

path, sources, team, bundle_id, epoch, previous_epoch = sys.argv[1:]
expected = {
    'schema': 1,
    'sources': sources,
    'configuration': 'Debug',
    'team': team,
    'bundleID': bundle_id,
    'epoch': int(epoch),
    'previousEpoch': int(previous_epoch) if previous_epoch else None,
    'overrides': [],
}
try:
    stamp = json.loads(Path(path).read_text(encoding='utf-8'))
except (OSError, ValueError):
    sys.exit(1)
sys.exit(stamp != expected)
PY
}

if ! current_debug_build; then
  "$root/tools/build/build.sh"
  current_debug_build || { echo "The Debug app does not match its build stamp: $app" >&2; exit 1; }
fi
swift build --package-path "$root" --build-tests
products=$(swift build --package-path "$root" --show-bin-path)

for old in $("$tart" list --source local --quiet | grep "^$prefix[0-9]*\$" || true); do
  if ! kill -0 "${old#"$prefix"}" 2>/dev/null && [ "$(machine_state "$old")" = stopped ]; then
    "$tart" delete "$old"
  fi
done
name=${machine:-$prefix$$}
work=$(mktemp -d "${TMPDIR:-/tmp}/shisa-it-vm.XXXXXX")
tart_pid=""
tests_pid=""
cleanup() {
  status=$?
  trap - EXIT
  [ -z "$tests_pid" ] || kill "$tests_pid" 2>/dev/null || true
  if [ "$keep" = yes ] && [ -n "$tart_pid" ] && kill -0 "$tart_pid" 2>/dev/null; then
    echo "The machine $name still runs (ssh $guest_user@$("$tart" ip "$name")). Remove it: tart stop $name; tart delete $name"
  else
    if [ -n "$tart_pid" ]; then
      [ -z "$machine" ] || "$tart" stop "$name" 2>/dev/null || true
      kill "$tart_pid" 2>/dev/null || true
      wait "$tart_pid" 2>/dev/null || true
    fi
    [ -n "$machine" ] || "$tart" delete "$name" 2>/dev/null || true
  fi
  rm -rf "$work"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

boot() {
  local deadline=$((SECONDS + slot_wait_seconds)) told=no
  while true; do
    "$tart" run --no-graphics --no-audio "$name" > "$work/tart.log" 2>&1 &
    tart_pid=$!
    while kill -0 "$tart_pid" 2>/dev/null; do
      ip=$("$tart" ip "$name" 2>/dev/null) && nc -z -G 2 "$ip" 22 2>/dev/null && return
      sleep 1
    done
    tart_pid=""
    if ! grep -qi "system limit" "$work/tart.log" || [ "$SECONDS" -ge "$deadline" ]; then
      cat "$work/tart.log" >&2
      echo "the machine did not start" >&2
      exit 1
    fi
    [ "$told" = yes ] || echo "Two macOS machines run already (Apple's limit); waiting for one to stop."
    told=yes
    sleep 15
  done
}

printf '#!/bin/sh\nprintf "%%s\\n" "$SHISA_VM_PASSWORD"\n' > "$work/askpass"
chmod 700 "$work/askpass"
export SSH_ASKPASS="$work/askpass" SSH_ASKPASS_REQUIRE=force
guest() {
  ssh -F /dev/null -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
    -o PubkeyAuthentication=no -o ServerAliveInterval=15 "$guest_user@$ip" "$@"
}

payload="$work/payload"
debug_products="$payload/build/DerivedData/Build/Products/Debug"
developer=$(xcode-select -p)
platform="$developer/Platforms/MacOSX.platform/Developer"
mkdir -p "$debug_products" "$payload/tests" "$payload/testing"
ditto "$app" "$debug_products/Shisa.app"
ditto "$products/ShisadIntegrationTests.xctest" "$payload/tests/ShisadIntegrationTests.xctest"
cp "$products/shisa-testvault" "$developer/Toolchains/XcodeDefault.xctoolchain/usr/libexec/swift/pm/swiftpm-testing-helper" "$payload/tests/"
for framework in "$platform"/Library/Frameworks/{Testing,_Testing_Foundation,XCTest,XCUIAutomation}.framework \
  "$platform"/Library/PrivateFrameworks/*.framework; do
  ditto "$framework" "$payload/testing/$(basename "$framework")"
done
cp "$platform"/usr/lib/{lib_TestingInterop,libXCTestSwiftSupport}.dylib "$payload/testing/"
cat > "$payload/run.sh" <<'GUEST'
#!/bin/bash
set -euo pipefail
module=$1
shift
cd "$(dirname "$0")"
root=$PWD
app="$root/build/DerivedData/Build/Products/Debug/Shisa.app"
extension="$app/Contents/Extensions/ShisaFS.appex"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$app"
pluginkit -a "$extension"
registration() { pluginkit -m -A -D -v -i "$module" | grep -F "$extension" || true; }
previous=none
quiet=0
for _ in $(seq 60); do
  current=$(registration)
  if [ -n "$current" ] && [ "$current" = "$previous" ]; then quiet=$((quiet + 1)); else quiet=0; fi
  [ "$quiet" -lt 5 ] || break
  previous=$current
  sleep 1
done
[ "$quiet" -ge 5 ] || { echo "the module registration did not settle in the machine" >&2; exit 1; }
settings="$HOME/Library/Group Containers/group.com.apple.fskit.settings"
mkdir -p "$settings"
enabled="$settings/enabledModules.plist"
[ -f "$enabled" ] || echo '<plist version="1.0"><array/></plist>' > "$enabled"
plutil -convert xml1 -o - "$enabled" | grep -qF "<string>$module</string>" || plutil -insert 0 -string "$module" "$enabled"
killall fskit_agent 2>/dev/null || true
sudo killall fskitd 2>/dev/null || true
export SHISA_INTEGRATION=1 SHISA_INTEGRATION_ON_THIS_MAC=1 SHISA_INTEGRATION_ROOT="$root" SHISA_APP="$app"
export DYLD_FRAMEWORK_PATH="$root/testing" DYLD_LIBRARY_PATH="$root/testing"
bundle="$root/tests/ShisadIntegrationTests.xctest/Contents/MacOS/ShisadIntegrationTests"
"$root/tests/swiftpm-testing-helper" --test-bundle-path "$bundle" "$@" "$bundle" --testing-library swift-testing
GUEST
chmod 755 "$payload/run.sh"

if [ -n "$image" ]; then "$tart" clone "$image" "$name"; fi
if [ "$(machine_state "$name")" = running ]; then
  echo "Using the running machine $name"
  ip=$("$tart" ip "$name")
else
  echo "Starting the machine $name"
  boot
fi
{
  cat "$script_dir/helpers/registration.sh"
  cat <<'GUEST'
guest_folder=$1
app="$guest_folder/build/DerivedData/Build/Products/Debug/Shisa.app"
old_app_id=$(plutil -extract CFBundleIdentifier raw -expect string -o - "$app/Contents/Info.plist" 2>/dev/null || true)
case "$old_app_id" in
  *.debug)
    launchctl bootout "gui/$(id -u)/$old_app_id.daemon" 2>/dev/null || true
    launchctl bootout "gui/$(id -u)/$old_app_id.app" 2>/dev/null || true
    ;;
esac
unregister_apps "$app" "$guest_folder/build/integration-hold/Shisa.app" "$guest_folder"/build/integration-hold/*/Shisa.app
rm -rf "$guest_folder" && mkdir "$guest_folder"
GUEST
} | guest "bash -s -- $guest_folder"
COPYFILE_DISABLE=1 tar -C "$payload" -czf - . | guest "tar -C $guest_folder -xzf -"
arguments=""
[ ${#filters[@]} -eq 0 ] || arguments=$(printf ' %q' "${filters[@]}")
result=0
guest "caffeinate -dimsu sudo launchctl asuser \$(id -u) sudo -u $guest_user SHISA_INTEGRATION_LIVE=$live ./$guest_folder/run.sh $module$arguments" < /dev/null &
tests_pid=$!
wait "$tests_pid" || result=$?
mkdir -p "$root/build/vm"
guest "cat $guest_folder/build/integration-timings.tsv" > "$root/build/vm/integration-timings.tsv" 2>/dev/null < /dev/null || true
exit "$result"
