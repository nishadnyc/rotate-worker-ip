#!/bin/bash
# get-vpngate-ip-mac-v3.sh — run LOCALLY on your Mac (Terminal, no SSH).
# VPN Gate (SoftEther public relays, free, no token): disposable worker through
# an OpenVPN tunnel, proves a different public IP, destroyed after.
# Usage:  bash get-vpngate-ip-mac-v3.sh [max-relays, default 6]
#
# v3 (from two live v1/v2 runs):
#  - Auth is PER-RELAY: some relays want vpn/vpn, the public-vpn (219.100.37.x)
#    cert-only relays REJECT vpn/vpn with AUTH_FAILED. So: try as-shipped first;
#    only on AUTH_FAILED, retry the SAME relay with vpn/vpn added.
#  - Post-tunnel DNS breaks (tunnel up, curl FAIL): pre-resolve ifconfig.me
#    before connecting, then curl --resolve after the tunnel is up.
#  - run.sh bails early on AUTH_FAILED instead of waiting out the full wait.
set -uo pipefail
export PATH="/opt/homebrew/bin:/usr/local/bin:/Applications/Docker.app/Contents/Resources/bin:$PATH"
RELAYS="${1:-6}"
IMAGE="alpine:3.20"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
cd "$WORK"

HOST_IP="$(curl -4 -fsS --max-time 10 https://ifconfig.me)" || { echo "no internet?"; exit 1; }
echo "HOST IP: $HOST_IP"
echo "fetching VPN Gate relay list (free, no token)..."
curl -fsSL --max-time 40 "https://www.vpngate.net/api/iphone/" -o vpngate.csv \
  || { echo "VPN Gate fetch failed — just run again"; exit 1; }
tr -d '\r' < vpngate.csv | awk -F, '$1 !~ /^[*#]/ && NF>14 && length($NF)>100 && $5+0>0 {score=$5/($4+10); print score, $5, $2, $7, $NF}' \
  | sort -nr | head -40 \
  | perl -MList::Util=shuffle -e 'print shuffle <>' > candidates.txt
TOTAL=$(wc -l < candidates.txt | tr -d ' ')
echo "relays available (top-40 ranked, shuffled): $TOTAL"
[ "$TOTAL" -gt 0 ] || { echo "no relays parsed"; exit 1; }

cat > run.sh <<'EOS'
#!/bin/sh
apk add --no-cache openvpn curl iproute2 >/dev/null 2>&1 || { echo "WORKER_IP=FAIL (apk)"; exit 2; }
RESIP="$(nslookup ifconfig.me 2>/dev/null | awk '/^Address 1:/{print $3}' | head -1)"
[ -z "$RESIP" ] && RESIP="$(getent hosts ifconfig.me 2>/dev/null | awk '{print $1}' | head -1)"
openvpn --config /vpn/client.ovpn --daemon --log /vpn/ovpn.log
STATUS="timeout"
for i in $(seq 1 60); do
  if grep -qi "initialization sequence completed" /vpn/ovpn.log 2>/dev/null; then STATUS="up"; break; fi
  if grep -q "AUTH_FAILED" /vpn/ovpn.log 2>/dev/null; then STATUS="auth_failed"; break; fi
  if grep -q "TLS Error" /vpn/ovpn.log 2>/dev/null; then STATUS="tls_error"; break; fi
  sleep 1
done
echo "TUNNEL=$STATUS"
WIP="FAIL"
if [ "$STATUS" = "up" ]; then
  sleep 2
  if [ -n "$RESIP" ]; then
    WIP="$(curl -4 -fsS --max-time 15 --resolve "ifconfig.me:443:$RESIP" https://ifconfig.me 2>/dev/null || echo FAIL)"
  fi
  [ "$WIP" = "FAIL" ] && WIP="$(curl -4 -fsS --max-time 15 https://ifconfig.me 2>/dev/null || echo FAIL)"
fi
echo "WORKER_IP=$WIP"
[ "$STATUS" != "up" ] && tail -3 /vpn/ovpn.log
EOS

run_variant() { # $1=canddir $2=name ; sets WIP, returns 0 on success
  local cand="$1" name="$2"
  docker run --rm --name "$name" --cap-add NET_ADMIN --device /dev/net/tun:/dev/net/tun \
    -v "$cand:/vpn" "$IMAGE" sh /vpn/run.sh < /dev/null > "$cand/out.log" 2>&1 &
  local pid=$!
  for t in $(seq 1 120); do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
  if kill -0 "$pid" 2>/dev/null; then docker rm -f "$name" >/dev/null 2>&1; kill "$pid" 2>/dev/null; fi
  wait "$pid" 2>/dev/null
  WIP="$(grep -o 'WORKER_IP=[^ ]*' "$cand/out.log" | head -1 | cut -d= -f2)"
  [ -n "$WIP" ] && [ "$WIP" != "FAIL" ] && [ "$WIP" != "$HOST_IP" ]
}

a=0; DONE=0
while IFS=' ' read -r score speed rip cc cfg <&3 && [ "$a" -lt "$RELAYS" ]; do
  a=$((a+1))
  base="$WORK/r$a"; mkdir -p "$base"; cp run.sh "$base/run.sh"
  printf '%s' "$cfg" > "$base/client.b64"
  base64 -D < "$base/client.b64" > "$base/client.raw" 2>/dev/null \
    || base64 -d < "$base/client.b64" > "$base/client.raw" 2>/dev/null \
    || { echo "relay $a: bad config, skip"; continue; }
  grep -q '^remote ' "$base/client.raw" || { echo "relay $a: bad config, skip"; continue; }

  for variant in noauth auth; do
    cand="$base-$variant"; mkdir -p "$cand"; cp run.sh "$cand/run.sh"; cp "$base/client.raw" "$cand/client.ovpn"
    # strip any auth-user-pass (commented or not); re-add only for the auth variant
    sed -i '' -e '/^[#;]*auth-user-pass/d' "$cand/client.ovpn" 2>/dev/null \
      || sed -i -e '/^[#;]*auth-user-pass/d' "$cand/client.ovpn"
    if [ "$variant" = "auth" ]; then
      printf 'vpn\nvpn\n' > "$cand/auth.txt"
      echo 'auth-user-pass /vpn/auth.txt' >> "$cand/client.ovpn"
    fi
    grep -q '^data-ciphers-fallback' "$cand/client.ovpn" || echo 'data-ciphers-fallback AES-128-CBC' >> "$cand/client.ovpn"
    echo 'connect-timeout 15' >> "$cand/client.ovpn"
    echo "relay $a: $rip ($cc) [$variant] — connecting..."
    if run_variant "$cand" "vgw-$a-$variant"; then
      echo ""
      echo "================ PROOF ================"
      echo "HOST            $HOST_IP"
      echo "WORKER (VPN Gate $cc, relay $rip, $variant)  $WIP  ✓ full-tunnel, different from host, container destroyed"
      echo "======================================="
      DONE=1; break 2
    fi
    echo "  failed (worker IP: ${WIP:-none}, tunnel: $(grep -o 'TUNNEL=[a-z_]*' "$cand/out.log" | head -1 | cut -d= -f2))"
    if [ "$variant" = "noauth" ] && grep -q "AUTH_FAILED" "$cand/out.log"; then
      echo "  → AUTH_FAILED, retrying same relay with vpn/vpn"
      continue
    fi
    break
  done
done 3< candidates.txt

echo "containers left: $(docker ps -q -f name=vgw- | wc -l | tr -d ' ')"
[ "$DONE" = 1 ] || { echo "no relay worked in $RELAYS relays — relays churn fast, run again"; exit 1; }
