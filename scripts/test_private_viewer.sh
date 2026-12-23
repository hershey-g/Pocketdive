#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
scratch="$(mktemp -d)"
trap 'rm "$scratch/PrivateProtocol.swift" "$scratch/private-viewer-tests" 2>/dev/null || true; rmdir "$scratch"' EXIT

# These declarations are platform independent. Compile the production code without the iOS UI.
{
  printf '%s\n' 'import Foundation' '#if canImport(CoreGraphics)' 'import CoreGraphics' '#endif'
  sed -n '/^enum PrivateDisplay:/,/^\/\/ Serialize audio submission/{ /^\/\/ Serialize audio submission/!p; }' \
    "$root/Link.swift"
  sed -n '/^struct TouchPoint {/,/^\/\/ Local navigation/{ /^\/\/ Local navigation/!p; }' \
    "$root/Pairhop.swift"
} > "$scratch/PrivateProtocol.swift"
swiftc "$scratch/PrivateProtocol.swift" "$root/Tests/iphone/PrivateViewerTests.swift" \
  -o "$scratch/private-viewer-tests"
"$scratch/private-viewer-tests"
