#!/bin/bash
# get-vpngate-ip-mac-v2.sh — run LOCALLY on your Mac (Terminal, no SSH).
# VPN Gate (SoftEther public relays, free, no token): picks a relay, spins ONE
# disposable worker container through its OpenVPN tunnel, proves its public IP
# is different from yours, destroys the container.
# Usage:  bash get-vpngate-ip-mac-v2.sh [max-attempts, default 6]
#
# v2 changes vs the first script (verified, not guessed):
#  1. apk now installs iproute2 too. Plain alpine:3.20 has NO `ip` command —
#     the old run.sh waited on `ip addr show tun0`, which could never succeed,
#     burning 25s per attempt and curling before slow relays were up.
#     OpenVPN itself also prefers `ip` for route setup on Linux.
#  2. tun0 wait now checks /sys/class/net/tun0 (needs no binary at all) and
#     waits up to 60s for "Initialization Sequence Completed" before curling,
#     so a slow relay isn't marked dead just because it took >28s.
#  3. Relay ranking is speed/(ping+10), not raw speed alone, so a huge
#     self-reported speed with a bad ping doesn't crowd out nearer relays.
#  4. Base64 decode goes through a file first (macOS -D / GNU -d, whichever
#     works), instead of relying on a failed decoder not having eaten stdin.
#  5. The candidates loop reads on FD 3 and docker gets </dev/null, so nothing
#     inside the loop can eat the candidate list.
set -uo pipefail
export PATH="/opt/homebrew/bin:/usr/local/bin:/Applications/Docker.app/Contents/Resources/bin:$PATH"
ATTEMPTS="${1:-6}"
IMAGE="alpine:3.20"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
cd "$WORK"

HOST_IP="$(curl -4 -fsS --max-time 10 https://ifconfig.me)" || { echo "no internet?"; exit 1; }
echo "HOST IP: $HOST_IP"

echo "fetching VPN Gate relay list (free, no token)..."
curl -fsSL --max-time 40 "https://www.vpngate.net/api/iphone/" -o vpngate.csv \
  || { echo "VPN Gate fetch failed — it sometimes drops IPs; just run again"; exit 1; }

# Parse CSV: IP=$2, Ping=$4, Speed=$5, Country=$7, config base64=LAST field
# (Operator/Message fields contain commas, so only early fields + last are safe.)
# Rank by speed/(ping+10), take the 40 best, shuffle them.
tr -d '\r' < vpngate.csv | awk -F, '$1 !~ /^[*#]/ && NF>14 && length($NF)>100 && $5+0>0 {score=$5/($4+10); print score, $5, $2, $7, $NF}' \
  | sort -nr | head -40 \
  | perl -MList::Util=shuffle -e 'print shuffle <>' > candidates.txt
TOTAL=$(wc -l < candidates.txt | tr -d ' ')
echo "relays available (top-40 by speed/(ping+10), shuffled): $TOTAL"
[ "$TOTAL" -gt 0 ] || { echo "no relays parsed — list format may have changed"; exit 1; }

# --- in-container runner: install openvpn, connect, report exit IP ---
cat > run.sh <<'EOS'
#!/bin/sh
apk add --no-cache openvpn curl iproute2 >/dev/null 2>&1 || { echo "WORKER_IP=FAIL (apk)"; exit 2; }
openvpn --config /vpn/client.ovpn --daemon --log /vpn/ovpn.log
# Wait for the tunnel itself, not for a binary that may not exist:
# tun0 appears in /sys as soon as OpenVPN creates it.
for i in $(seq 1 60); do
  [ -d /sys/class/net/tun0 ] && grep -qi "initialization sequence completed" /vpn/ovpn.log 2>/dev/null && break
  sleep 1
done
sleep 2
WIP="$(curl -4 -fsS --max-time 15 https://ifconfig.me 2>/dev/null || echo FAIL)"
echo "WORKER_IP=$WIP"
grep -i "initialization sequence completed" /vpn/ovpn.log >/dev/null 2>&1 || tail -3 /vpn/ovpn.log
EOS

a=0; DONE=0
while IFS=' ' read -r score speed rip cc cfg <&3 && [ "$a" -lt "$ATTEMPTS" ]; do
  a=$((a+1))
  cand="$WORK/c$a"; mkdir -p "$cand"; cp run.sh "$cand/run.sh"
  printf '%s' "$cfg" > "$cand/client.b64"
  # NOTE: macOS base64 takes NO positional input file (v2 bug, live-run proven) — use stdin.
  base64 -D < "$cand/client.b64" > "$cand/client.ovpn" 2>/dev/null \
    || base64 -d < "$cand/client.b64" > "$cand/client.ovpn" 2>/dev/null \
    || { echo "attempt $a: bad config, skip"; continue; }
  rm -f "$cand/client.b64"
  grep -q '^remote ' "$cand/client.ovpn" || { echo "attempt $a: bad config, skip"; continue; }
  # auth: VPN Gate's credential is vpn/vpn — configs ship with auth-user-pass
  # commented out (#auth-user-pass), which caused AUTH_FAILED on every relay
  # in the live v1 run (observed 2026-12-07). Force it on.
  printf 'vpn\nvpn\n' > "$cand/auth.txt"
  sed -i '' -e '/^[#;]*auth-user-pass/d' "$cand/client.ovpn" 2>/dev/null \
    || sed -i -e '/^[#;]*auth-user-pass/d' "$cand/client.ovpn"
  echo 'auth-user-pass /vpn/auth.txt' >> "$cand/client.ovpn"
  grep -q '^data-ciphers-fallback' "$cand/client.ovpn" || echo 'data-ciphers-fallback AES-128-CBC' >> "$cand/client.ovpn"
  echo 'connect-timeout 15' >> "$cand/client.ovpn"
  echo "attempt $a: relay $rip ($cc, speed $speed) — connecting (up to ~90s)..."
  docker run --rm --name "vgw-$a" --cap-add NET_ADMIN --device /dev/net/tun:/dev/net/tun \
    -v "$cand:/vpn" "$IMAGE" sh /vpn/run.sh < /dev/null > "$cand/out.log" 2>&1 &
  pid=$!
  for t in $(seq 1 90); do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
  if kill -0 "$pid" 2>/dev/null; then docker rm -f "vgw-$a" >/dev/null 2>&1; kill "$pid" 2>/dev/null; fi
  wait "$pid" 2>/dev/null
  WIP="$(grep -o 'WORKER_IP=[^ ]*' "$cand/out.log" | head -1 | cut -d= -f2)"
  if [ -n "$WIP" ] && [ "$WIP" != "FAIL" ] && [ "$WIP" != "$HOST_IP" ]; then
    echo ""
    echo "================ PROOF ================"
    echo "HOST            $HOST_IP"
    echo "WORKER (VPN Gate $cc, relay $rip)  $WIP  ✓ full-tunnel, different from host, container destroyed"
    echo "======================================="
    DONE=1; break
  fi
  echo "  relay failed/died (worker IP: ${WIP:-none}) — trying next"
  tail -2 "$cand/out.log" | sed 's/^/    /'
done 3< candidates.txt

echo "containers left: $(docker ps -q -f name=vgw- | wc -l | tr -d ' ')"
[ "$DONE" = 1 ] || { echo "no relay connected in $ATTEMPTS attempts — run again, relays churn fast"; exit 1; }
