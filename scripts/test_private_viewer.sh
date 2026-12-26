#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
scratch="$(mktemp -d)"
trap 'rm "$scratch/PrivateProtocol.swift" "$scratch/private-viewer-tests" "$scratch/CameraGate.swift" \
  "$scratch/camera-gate-tests" "$scratch/trust-tests" "$scratch/LiveRules.swift" \
  "$scratch/live-rules-tests" 2>/dev/null || true; rmdir "$scratch"' EXIT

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

# Live Activity rules: the production section, checked against every status the viewers send.
{
  printf '%s\n' 'import Foundation'
  sed -n '/^\/\/ MARK: Rules/,/^\/\/ MARK: End rules/p' "$root/PairhopLive.swift"
  printf '%s\n' 'let sent: [String] = ['
  {
    sed -n '/private var liveState: LiveState? {/,/^  }/p' "$root/MenuViewer.swift"
    sed -n '/private var privateLiveState: LiveState? {/,/^  }/p' "$root/Pairhop.swift"
  } | grep -v '^ *//' | grep -o '"[^"][^"]*"' | sed 's/$/,/'
  grep -o '\.notice("[^"]*")' "$root/MenuViewer.swift" | grep -o '"[^"]*"' | sed 's/$/,/'
  grep -A1 'stopTalking(' "$root/MenuViewer.swift" | grep -o 'notice: "[^"]*"' |
    sed 's/^notice: //; s/$/,/'
  cat <<'SWIFT'
]
final class Session {}
@main
struct LiveRulesTests {
  static func main() {
    precondition(Set(sent).count >= 18, "found the viewers' statuses")
    for status in sent {
      precondition(PairhopLiveRules.generic(status, connecting: false) == status, "not allowed: \(status)")
    }
    for raw in ["", "Connected to Sam's Mac", "Connecting to 100.64.0.1", "Mic on: 123456"] {
      precondition(PairhopLiveRules.generic(raw, connecting: false) == "Open Pairhop to check", raw)
      precondition(PairhopLiveRules.generic(raw, connecting: true) == "Connecting", raw)
    }
    for on in ["Connected. Mic on", "Starting mic", "Mic on. Waiting for Skydive", "Skydive is listening"] {
      precondition(PairhopLiveRules.muted(on) == "Stopping", on)
    }
    precondition(PairhopLiveRules.muted("Reconnecting") == "Reconnecting")
    precondition(PairhopLiveRules.generic("Stopping", connecting: false) == "Stopping")

    var sessions = LiveSessions<Session>()
    let first = Session()
    sessions["a"] = first
    precondition(sessions["a"] === first, "a live button reaches its session")
    precondition(sessions["b"] == nil, "unknown ID")
    sessions["a"] = nil
    sessions["b"] = first
    precondition(sessions["a"] == nil, "a button from an ended activity does nothing")
    var released: Session? = Session()
    sessions["c"] = released
    released = nil
    precondition(sessions["c"] == nil, "a released session is not kept alive")
    print("PASS: live activity rules")
  }
}
SWIFT
} > "$scratch/LiveRules.swift"
swiftc -parse-as-library "$scratch/LiveRules.swift" -o "$scratch/live-rules-tests"
"$scratch/live-rules-tests"

# Pairing trust and app-switch grace tests.
trust_tests=()
for file in "$root"/Tests/iphone/*.swift; do
  [[ "$file" == */PrivateViewerTests.swift ]] || trust_tests+=("$file")
done
swiftc -parse-as-library "$root/MenuInvite.swift" "${trust_tests[@]}" -o "$scratch/trust-tests"
"$scratch/trust-tests"
