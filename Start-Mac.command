#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-only
set -eu
cd "$(dirname "$0")"
if [[ ! -x ./PairhopHost-Mac ]]; then (cd Host && go build -trimpath -o ../PairhopHost-Mac .); fi
./PairhopHost-Mac
echo "Type the private IP to allow paired phones to view the main display and send voice."
echo "The QR and R1 code grant ongoing access. Keep this window private."
echo "Leave blank to cancel. Stop the server with Control-C."
read -r ip
[[ -n "$ip" ]] || exit 0
exec ./PairhopHost-Mac -ip "$ip" -pair
