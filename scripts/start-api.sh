#!/usr/bin/env bash
# Migrates and seeds the database, then starts the API (4000) and the test network proxy (4001) in the background.
# Needs DATABASE_URL and installed server packages. Logs and process ids go to server/var.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../server"
mkdir -p var
npm run -s migrate >/dev/null
npm run -s seed >/dev/null
node --import tsx src/server.ts >var/api.log 2>&1 &
echo $! >var/api.pid
node --import tsx scripts/network-proxy.ts >var/proxy.log 2>&1 &
echo $! >var/proxy.pid
for _ in $(seq 60); do
  if curl -sf http://127.0.0.1:4001/health >/dev/null; then
    echo "API on 4000, proxy on 4001"
    exit 0
  fi
  sleep 0.5
done
tail -20 var/api.log var/proxy.log >&2
exit 1
