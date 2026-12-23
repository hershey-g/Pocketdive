#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-only
set -eu
cd "$(dirname "$0")"
if [[ ! -x ./PocketdiveHost-Mac ]]; then (cd Host && go build -trimpath -o ../PocketdiveHost-Mac .); fi
tmp=$(mktemp -d)
./PocketdiveHost-Mac -demo >"$tmp/session" 2>&1 & pid=$!
trap 'kill "$pid" 2>/dev/null || true; rm -f "$tmp/session"; rmdir "$tmp"' EXIT
sleep 0.5
kill -0 "$pid" 2>/dev/null || { echo 'Cannot start the demo. Close other Pairhop demos and try again.'; exit 1; }
./run.command "$(head -1 "$tmp/session")"
echo 'Synthetic screen only. Pinch to zoom or double-tap to fill. Press Return here to stop.'
read -r answer
