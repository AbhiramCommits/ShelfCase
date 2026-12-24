#!/usr/bin/env bash
# Two simulated phones sync with the real API while macOS slows, delays and drops the packets between them.
# The rules use dummynet, the part of macOS that Apple's Network Link Conditioner controls, and the values
# of its presets. Changes the firewall rules with sudo and restores them, so run it on a spare Mac or in CI.
# Needs the API from scripts/start-api.sh.   usage: scripts/bad-networks.sh [seconds per network]
set -euo pipefail
SECONDS_EACH="${1:-60}"
cd "$(dirname "${BASH_SOURCE[0]}")/.."
OUT="$PWD/results/networks"
mkdir -p "$OUT"
(cd ShelfCaseKit && swift build -c release --product ShelfCaseSyncSoak)
SOAK="$(cd ShelfCaseKit && swift build -c release --show-bin-path)/ShelfCaseSyncSoak"

restore() {
  sudo pfctl -q -f /etc/pf.conf 2>/dev/null || true
  sudo dnctl -q flush || true
}
trap restore EXIT

shape() { # down-kbit up-kbit down-delay-ms up-delay-ms loss
  sudo dnctl pipe 1 config bw "$1Kbit/s" delay "$3" plr "$5"
  sudo dnctl pipe 2 config bw "$2Kbit/s" delay "$4" plr "$5"
}

shape 780 330 100 100 0
{
  cat /etc/pf.conf
  echo 'dummynet-anchor "shelfcase"'
  echo 'anchor "shelfcase"'
} | sudo pfctl -q -f - 2>/dev/null
printf '%s\n' \
  'dummynet out quick on lo0 proto tcp from any port 4000 to any pipe 1' \
  'dummynet out quick on lo0 proto tcp from any to any port 4000 pipe 2' |
  sudo pfctl -q -a shelfcase -f - 2>/dev/null
sudo pfctl -q -E 2>/dev/null || true

failed=0
run() {
  local ms
  ms=$(curl -so /dev/null -w '%{time_total}' --max-time 20 http://127.0.0.1:4000/health || true)
  echo "== $1: one /health request takes ${ms}s"
  "$SOAK" --scenario live --seconds "$SECONDS_EACH" --network "$1" | tail -1 | tee "$OUT/$1.json" || failed=1
}

run 3g
shape 240 200 400 440 0
run edge
shape 1000 1000 500 500 0.1
run very-bad-network

# A tunnel: the very bad network disappears completely for 8 of every 16 seconds, until the test ends.
( while sleep 8; do shape 1000 1000 500 500 1; sleep 8; shape 1000 1000 500 500 0.1; done ) >/dev/null &
TUNNEL=$!
run dropouts
kill "$TUNNEL"
exit "$failed"
