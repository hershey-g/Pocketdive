#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
scratch="$(mktemp -d)"
trap 'rm "$scratch/PrivateProtocol.swift" "$scratch/private-viewer-tests" "$scratch/CameraGate.swift" \
  "$scratch/camera-gate-tests" "$scratch/trust-tests" 2>/dev/null || true; rmdir "$scratch"' EXIT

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

# Camera start gate: the production struct, checked against late completions.
{
  sed -n '/^struct MenuCameraGate {/,/^}/p' "$root/MenuViewer.swift"
  cat <<'SWIFT'
@main
struct CameraGateTests {
  static func main() {
    var gate = MenuCameraGate()
    var ticket = gate.ticket
    precondition(gate.allows(ticket, active: true), "a normal start commits")
    precondition(!gate.allows(ticket, active: false), "never commit while not active")
    gate.stop()
    precondition(!gate.allows(ticket, active: true), "stopped, then returned: stays off")
    precondition(gate.survivesPrompt(ticket), "the permission prompt may stop capture")
    precondition(gate.allows(gate.ticket, active: true), "first use starts after the prompt")
    ticket = gate.ticket
    gate.background()
    precondition(!gate.survivesPrompt(ticket), "backgrounded during the prompt")
    precondition(!gate.allows(ticket, active: true), "backgrounded, then returned: stays off")
    print("PASS: camera start gate")
  }
}
SWIFT
} > "$scratch/CameraGate.swift"
swiftc -parse-as-library "$scratch/CameraGate.swift" -o "$scratch/camera-gate-tests"
"$scratch/camera-gate-tests"

# Pairing trust and app-switch grace tests.
trust_tests=()
for file in "$root"/Tests/iphone/*.swift; do
  [[ "$file" == */PrivateViewerTests.swift ]] || trust_tests+=("$file")
done
swiftc -parse-as-library "$root/MenuInvite.swift" "${trust_tests[@]}" -o "$scratch/trust-tests"
"$scratch/trust-tests"
