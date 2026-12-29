#!/usr/bin/env bash
# check-proxies.sh — test proxies.txt in parallel, keep only live ones with a
# UNIQUE exit IP (not the host IP). Writes proxies.live.txt (one proxy per line).
# Auto-fetches a fresh candidate list when proxies.txt is missing.
set -uo pipefail
cd "$(dirname "$0")"
[ -f proxies.txt ] || ./fetch-proxies.sh
export HOST_IP="$(curl -4 -fsS --max-time 10 https://ifconfig.me || echo unknown)"
echo "host IP: $HOST_IP"
OUT="$(mktemp -d)"; trap 'rm -rf "$OUT"' EXIT
# xargs -P 24 parallel checks (portable macOS/Linux)
tr -d '\r' < proxies.txt | grep -v '^#' | grep -v '^$' \
  | xargs -P 32 -I{} ./check-one.sh {} "$OUT"
# dedup by exit IP: one proxy per unique IP
cat "$OUT"/*.txt 2>/dev/null | sort -u -k1,1 | awk '{print $2}' > proxies.live.txt.tmp
mv proxies.live.txt.tmp proxies.live.txt
# keep the ip<->proxy map for debugging / uniqueness checks
cat "$OUT"/*.txt 2>/dev/null | sort -u -k1,1 > proxies.live.map || true
echo "live unique-IP proxies: $(wc -l < proxies.live.txt | tr -d ' ')"
[ -s proxies.live.txt ]
