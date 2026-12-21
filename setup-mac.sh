#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-only
# Build only. Never install a driver, change permissions or start sharing here.
set -euo pipefail
cd "$(dirname "$0")"
root="$PWD"
[[ "$(uname -sm)" == "Darwin arm64" ]] || { echo "Use an Apple silicon Mac." >&2; exit 1; }
for tool in go swiftc xcrun curl pkgutil ditto codesign; do command -v "$tool" >/dev/null || { echo "Missing $tool" >&2; exit 1; }; done
xcrun --sdk macosx --show-sdk-path >/dev/null || { echo "Install the macOS Command Line Tools." >&2; exit 1; }
(cd Host && go mod download && go mod verify && go test ./... && go vet ./...)
mkdir -p "$root/.build" "$root/dist"
driver="${BLACKHOLE_PKG:-$root/.build/BlackHole2ch-0.7.1.pkg}"
if [[ ! -f "$driver" ]]; then
  [[ -z "${BLACKHOLE_PKG:-}" ]] || { echo "Missing BLACKHOLE_PKG file" >&2; exit 1; }
  tmp=$(mktemp "$root/.build/download.XXXXXX")
  trap 'rm -f "$tmp"' EXIT
  curl --proto '=https' --proto-redir '=https' --retry 2 -fsSL https://existential.audio/downloads/BlackHole2ch-0.7.1.pkg -o "$tmp"
  echo "57b540f27a3e29c37e310e01bee0fdfab76733087e47f997ef9dccf851400dcf  $tmp" | shasum -a 256 -c -
  mv "$tmp" "$driver"
fi
echo "57b540f27a3e29c37e310e01bee0fdfab76733087e47f997ef9dccf851400dcf  $driver" | shasum -a 256 -c -
pkgutil --check-signature "$driver" | grep -F 'Developer ID Installer: Existential Audio Inc. (Q5C99V536K)' >/dev/null
out=$(mktemp -d "$root/dist/release.XXXXXX")
bash Mac/build.sh "$driver" "$out" "${POCKETDIVE_SIGNER:--}"
if lsof -nP -iTCP:49721 -iTCP:49877 -sTCP:LISTEN >/dev/null 2>&1; then
  echo "A Pairhop test port is in use. Leave the running host alone and run the self-test later." >&2
  exit 1
fi
"$out/Pocketdive.app/Contents/MacOS/Pocketdive" --self-test
echo "Build passed. Open Pocketdive.app in $out"
