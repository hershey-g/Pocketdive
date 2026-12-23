#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-only
set -euo pipefail
cd "$(dirname "$0")"
driver="$1"
out="$2"
signer="${3:--}"
mkdir -p "$out"
echo "57b540f27a3e29c37e310e01bee0fdfab76733087e47f997ef9dccf851400dcf  $driver" | shasum -c -a 256
pkgutil --check-signature "$driver" >/dev/null
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
app="$tmp/Pairhop.app"
c="$app/Contents"
mkdir -p "$c"/{MacOS,Helpers,Resources} "$tmp/Pairhop.iconset"
cp Info.plist "$c/"
# Extract only the terms. The app fetches the pinned installer after consent.
pkgutil --expand "$driver" "$tmp/vendor"
cp "$tmp/vendor/Resources/LICENSE" "$c/Resources/MicrophoneLicense.txt"
cp ../Web/public/sky.webp "$c/Resources/"
cp ../ThirdParty.txt "$c/Resources/"
cp ../LICENSE "$c/Resources/PairhopLicense.txt"
cp Icon.swift.txt "$tmp/icon.swift"
swift "$tmp/icon.swift" "$tmp/Pairhop.iconset"
iconutil -c icns "$tmp/Pairhop.iconset" -o "$c/Resources/Pairhop.icns"
bash build-host.sh "$c/Helpers/pairhop-host"
target=$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' Info.plist)
swiftc -O -target "arm64-apple-macos$target" *.swift -o "$c/MacOS/Pairhop"
bash verify-target.sh "$c/MacOS/Pairhop" "$c/Helpers/pairhop-host"
sign_flags=(--timestamp=none)
if [[ "$signer" != "-" ]]; then sign_flags=(--timestamp --options runtime); fi
codesign --force --sign "$signer" "${sign_flags[@]}" --identifier local.pocketdive.mac.helper "$c/Helpers/pairhop-host"
codesign --force --sign "$signer" "${sign_flags[@]}" "$app"
codesign --verify --deep --strict "$app"
# File providers may attach FinderInfo to loose app bundles in synced folders.
# The archive preserves the signature from the clean temporary build.
ditto -c -k --keepParent --norsrc "$app" "$out/Pairhop-Mac.zip"
ditto "$app" "$out/Pairhop.app"
# Validate the exact download after extraction, including the bundled license.
ditto -x -k "$out/Pairhop-Mac.zip" "$tmp/check"
restored="$tmp/check/Pairhop.app"
codesign --verify --deep --strict "$restored"
[[ -z "$(find "$restored" -name '*.pkg' -print -quit)" ]]
cmp ../LICENSE "$restored/Contents/Resources/PairhopLicense.txt"
cmp ../ThirdParty.txt "$restored/Contents/Resources/ThirdParty.txt"
cmp "$tmp/vendor/Resources/LICENSE" "$restored/Contents/Resources/MicrophoneLicense.txt"
echo "Verified the Pairhop app archive and microphone terms without redistributing the installer"
