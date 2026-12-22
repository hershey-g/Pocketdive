#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/../.."
scratch=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/meta-lens.XXXXXXXX")
device=
console_pid=
bundle=local.pocketdive.metalenssmoke
cleanup() {
  if [[ -n "$console_pid" ]]; then
    kill "$console_pid" 2>/dev/null || true
    wait "$console_pid" 2>/dev/null || true
  fi
  if [[ -n "$device" ]]; then
    xcrun simctl shutdown "$device" >/dev/null 2>&1 || true
    xcrun simctl delete "$device" >/dev/null 2>&1 || true
  fi
  rm -r "$scratch"
}
trap cleanup EXIT

# Select an installed iPhone runtime rather than relying on the runner's preset devices.
runtime_device=$(xcrun simctl list -j runtimes | python3 -c '
import json, sys
runtimes = json.load(sys.stdin)["runtimes"]
for runtime in sorted(runtimes, key=lambda item: tuple(map(int, item["version"].split("."))), reverse=True):
    if not runtime["isAvailable"] or runtime["platform"] != "iOS" or int(runtime["version"].split(".")[0]) < 18:
        continue
    for device in runtime["supportedDeviceTypes"]:
        if device["productFamily"] == "iPhone":
            print(runtime["identifier"], device["identifier"])
            sys.exit(0)
')

destination='generic/platform=iOS Simulator'
if [[ -n "$runtime_device" ]]; then
  read -r runtime model <<< "$runtime_device"
  device=$(xcrun simctl create 'Meta lens smoke' "$model" "$runtime")
  destination="platform=iOS Simulator,id=$device"
fi

xcodebuild -quiet -project Tests/MetaLensSmoke/MetaLensSmoke.xcodeproj \
  -scheme MetaLensSmoke -configuration Debug -destination "$destination" \
  -derivedDataPath "$scratch/build" build

if [[ -z "$device" ]]; then
  echo '::warning::MetaLensSmoke compiled. Runtime checks require an installed iPhone simulator runtime.'
  exit 0
fi

xcrun simctl bootstatus "$device" -b
xcrun simctl install "$device" "$scratch/build/Build/Products/Debug-iphonesimulator/MetaLensSmoke.app"
xcrun simctl launch --console "$device" "$bundle" >"$scratch/smoke.log" 2>&1 &
console_pid=$!

for ((second=0; second<100; second++)); do
  if grep -qsE 'META TEST (PASS|FAIL|CONFIG FAIL)' "$scratch/smoke.log"; then
    grep 'META TEST' "$scratch/smoke.log"
    grep -q 'META TEST PASS' "$scratch/smoke.log"
    exit
  fi
  if ! kill -0 "$console_pid" 2>/dev/null; then
    cat "$scratch/smoke.log"
    echo 'MetaLensSmoke exited before reporting a result.' >&2
    exit 1
  fi
  sleep 1
done

grep -s 'META TEST' "$scratch/smoke.log" || true
echo 'MetaLensSmoke timed out.' >&2
exit 1
