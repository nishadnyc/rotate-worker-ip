#!/usr/bin/env bash
# fetch-proxies.sh — auto-download free HTTP proxy lists, dedup into proxies.txt
set -uo pipefail
cd "$(dirname "$0")"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
SOURCES="
https://api.proxyscrape.com/v4/free-proxy-list/get?request=display_proxies&protocol=http&proxy_format=ipport&format=text&timeout=20000
https://raw.githubusercontent.com/monosans/proxy-list/main/proxies/http.txt
https://raw.githubusercontent.com/TheSpeedX/PROXY-List/master/http.txt
https://raw.githubusercontent.com/mmpx12/proxy-list/master/http.txt
https://raw.githubusercontent.com/jetkai/proxy-list/main/online-proxies/txt/proxies-http.txt
"
for url in $SOURCES; do
  curl -fsSL --max-time 30 "$url" >> "$TMP/all.txt" 2>/dev/null || echo "source failed (skipped): $url" >&2
done
# Normalize: keep lines that look like [scheme://]host:port, force http:// scheme, dedup, cap 800
grep -Eo '(https?|socks5)://[0-9A-Za-z@.:_-]+|[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]+' "$TMP/all.txt" \
  | sed -E 's#^(https?|socks5)://##; s#^#http://#' \
  | sort -u | head -300 > proxies.txt
echo "candidates in proxies.txt: $(wc -l < proxies.txt | tr -d ' ')"
[ -s proxies.txt ]
