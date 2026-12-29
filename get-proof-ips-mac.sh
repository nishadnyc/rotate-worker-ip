#!/bin/bash
# get-proof-ips-mac.sh — run LOCALLY on your Mac (double-click / Terminal, no SSH).
# Gets 2-3 disposable workers, each with a DIFFERENT public IP, prints proof, destroys them.
# Usage:  bash get-proof-ips-mac.sh [how-many-workers, default 3]
set -uo pipefail
export PATH="/opt/homebrew/bin:/usr/local/bin:/Applications/Docker.app/Contents/Resources/bin:$PATH"
N="${1:-3}"
IMAGE="nicolaka/netshoot:latest"
docker image inspect "$IMAGE" >/dev/null 2>&1 || IMAGE="curlimages/curl:latest"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
cd "$WORK"

HOST_IP="$(curl -4 -fsS --max-time 10 https://ifconfig.me)" || { echo "no internet?"; exit 1; }
echo "HOST IP: $HOST_IP"
echo "fetching free proxy candidates..."
for url in \
  "https://api.proxyscrape.com/v4/free-proxy-list/get?request=display_proxies&protocol=http&proxy_format=ipport&format=text&timeout=20000" \
  "https://raw.githubusercontent.com/monosans/proxy-list/main/proxies/http.txt" \
  "https://raw.githubusercontent.com/TheSpeedX/PROXY-List/master/http.txt" \
  "https://raw.githubusercontent.com/mmpx12/proxy-list/master/http.txt" ; do
  curl -fsSL --max-time 30 "$url" >> all.txt 2>/dev/null || true
done
grep -Eo '(https?|socks5)://[0-9A-Za-z@.:_-]+|[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]+' all.txt \
  | sed -E 's#^(https?|socks5)://##; s#^#http://#' | sort -u | head -300 > proxies.txt
echo "candidates: $(wc -l < proxies.txt | tr -d ' ') — testing in parallel..."

mkdir out
check_one() {
  p="$1"
  ip="$(curl -4 -fsS --max-time 6 --proxy "$p" https://ifconfig.me 2>/dev/null || echo FAILED)"
  if [ "$ip" != "FAILED" ] && [ -n "$ip" ] && [ "$ip" != "$HOST_IP" ]; then
    printf '%s %s\n' "$ip" "$p" > "out/$(printf '%s' "$p" | cksum | cut -d' ' -f1).txt"
  fi
}
export HOST_IP; export -f check_one
xargs -P 32 -I{} bash -c 'check_one "$@"' _ {} < proxies.txt
cat out/*.txt 2>/dev/null | sort -u -k1,1 > live.txt
LIVE=$(wc -l < live.txt | tr -d ' ')
echo "live unique-IP proxies: $LIVE"
[ "$LIVE" -ge "$N" ] || { echo "not enough live proxies right now — run again in a bit"; exit 1; }

echo ""
echo "================ PROOF ================"
echo "HOST            $HOST_IP"
i=0
while IFS=' ' read -r ip proxy && [ "$i" -lt "$N" ]; do
  # one disposable worker: runs once through its own proxy, then --rm destroys it
  WIP="$(docker run --rm -e http_proxy="$proxy" -e https_proxy="$proxy" -e HTTP_PROXY="$proxy" -e HTTPS_PROXY="$proxy" "$IMAGE" curl -4 -fsS --max-time 15 https://ifconfig.me 2>/dev/null || echo FAILED)"
  if [ "$WIP" = "$ip" ]; then
    i=$((i+1)); echo "WORKER $i        $WIP   (via $proxy)  ✓ different from host, container destroyed"
  else
    echo "skip: proxy died between check and run ($proxy -> $WIP)"
  fi
done < live.txt
echo "======================================="
echo "containers left: $(docker ps -q | wc -l | tr -d ' ') from this script (all workers were --rm)"
