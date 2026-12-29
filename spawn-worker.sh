#!/usr/bin/env bash
# spawn-worker.sh — FULLY AUTOMATED: one worker, one fresh unique public IP.
#   ./spawn-worker.sh --job "curl -s https://example.com"                    # proxy mode (default, free, HTTP-only)
#   ./spawn-worker.sh --mode vpngate --job "curl -s https://example.com"      # VPN Gate mode (free, full tunnel, no token)
#   ./spawn-worker.sh --mode vpn --country random --job "..."                 # paid VPN mode (needs .env)
# Auto: refreshes the proxy pool when missing/stale/<3 live, retries dead or
# duplicate exits, verifies worker IP != host IP and != any IP in used-ips.log,
# runs the job, logs the run, tears the pair down.
#
# VPN Gate mode (new): free SoftEther public relays from vpngate.net/api/iphone/
# — no signup, no token. Proven live on Mac 2026-12-07 (host 47.17.92.236 ->
# worker 121.161.33.240, Korea relay, full OpenVPN tunnel). Lessons baked in:
# auth is per-relay (try as-shipped first, vpn/vpn only on AUTH_FAILED),
# pre-resolve ifconfig.me before the tunnel goes up (post-tunnel DNS breaks),
# Alpine needs iproute2 for the tunnel-wait to work.
# DNS fix: worker runs with --dns 1.1.1.1/8.8.8.8 so job commands resolve
# hostnames THROUGH the tunnel instead of via Docker's embedded DNS (127.0.0.11),
# which the tunnel reroute kills — jobs returned blank without it.
set -uo pipefail
cd "$(dirname "$0")"

MODE="proxy"; COUNTRY=""; JOB="curl -s https://ifconfig.me"; RETRIES=10; RELAYS=6
while [ $# -gt 0 ]; do
  case "$1" in
    --mode) MODE="$2"; shift 2;;
    --country) COUNTRY="$2"; MODE="vpn"; shift 2;;
    --job) JOB="$2"; shift 2;;
    --retries) RETRIES="$2"; shift 2;;
    --relays) RELAYS="$2"; shift 2;;
    *) echo "unknown arg: $1" >&2; exit 2;;
  esac
done

HOST_IP="$(curl -4 -fsS --max-time 10 https://ifconfig.me || echo unknown)"
echo "host IP: $HOST_IP"
touch used-ips.log runs.log
JOB_ID="$(date +%s)-$RANDOM"
COMPOSE=""

teardown() { [ -n "$COMPOSE" ] && docker compose -p "worker-$JOB_ID" -f "$COMPOSE" down -v >/dev/null 2>&1; }
trap teardown EXIT

file_age() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo 0; }

ensure_pool() {
  local live=0 age=999999
  [ -f proxies.live.txt ] && live=$(wc -l < proxies.live.txt | tr -d ' ')
  [ -f proxies.live.txt ] && age=$(( $(date +%s) - $(file_age proxies.live.txt) ))
  if [ "$live" -lt 3 ] || [ "$age" -gt 600 ]; then
    echo "pool stale/low (live=$live age=${age}s) — auto fetch + check..."
    ./fetch-proxies.sh && ./check-proxies.sh || true
  fi
}

run_job() { # $1 = verified worker ip
  echo "worker IP: $1"
  echo "--- job output ---"
  docker exec "worker-$JOB_ID" sh -c "$JOB"; local rc=$?
  echo "--- job exit: $rc ---"
  printf '%s job=%s mode=%s ip=%s host=%s rc=%s\n' "$(date '+%F %T')" "$JOB_ID" "$MODE" "$1" "$HOST_IP" "$rc" >> runs.log
  echo "$1" >> used-ips.log
  return $rc
}

# ---- VPN Gate mode: free full-tunnel exit, no token, no .env ----
if [ "$MODE" = "vpngate" ]; then
  trap 'docker rm -f "worker-$JOB_ID" >/dev/null 2>&1; rm -rf "$VGWORK" 2>/dev/null' EXIT
  VGWORK="$(mktemp -d)"; cd "$VGWORK" || exit 1
  IMAGE="alpine:3.20"
  echo "fetching VPN Gate relay list (free, no token)..."
  curl -fsSL --max-time 40 "https://www.vpngate.net/api/iphone/" -o vpngate.csv \
    || { echo "ABORT: VPN Gate fetch failed — run again (it drops datacenter IPs; residential Mac should fetch fine)" >&2; exit 1; }
  tr -d '\r' < vpngate.csv | awk -F, '$1 !~ /^[*#]/ && NF>14 && length($NF)>100 && $5+0>0 {score=$5/($4+10); print score, $5, $2, $7, $NF}' \
    | sort -nr | head -40 \
    | perl -MList::Util=shuffle -e 'print shuffle <>' > candidates.txt
  TOTAL=$(wc -l < candidates.txt | tr -d ' ')
  echo "relays available (top-40 ranked, shuffled): $TOTAL"
  [ "$TOTAL" -gt 0 ] || { echo "ABORT: no relays parsed" >&2; exit 1; }

  cat > entry.sh <<'EOS'
#!/bin/sh
apk add --no-cache openvpn curl iproute2 >/dev/null 2>&1 || exit 2
RESIP="$(nslookup ifconfig.me 2>/dev/null | awk '/^Address 1:/{print $3}' | head -1)"
[ -z "$RESIP" ] && RESIP="$(getent hosts ifconfig.me 2>/dev/null | awk '{print $1}' | head -1)"
echo "$RESIP" > /vpn/resip
openvpn --config /vpn/client.ovpn --daemon --log /vpn/ovpn.log
STATUS="timeout"
for i in $(seq 1 60); do
  if grep -qi "initialization sequence completed" /vpn/ovpn.log 2>/dev/null; then STATUS="up"; break; fi
  if grep -q "AUTH_FAILED" /vpn/ovpn.log 2>/dev/null; then STATUS="auth_failed"; break; fi
  if grep -q "TLS Error" /vpn/ovpn.log 2>/dev/null; then STATUS="tls_error"; break; fi
  sleep 1
done
echo "$STATUS" > /vpn/status
[ "$STATUS" = "up" ] || exit 3
sleep infinity
EOS

  a=0
  while IFS=' ' read -r score speed rip cc cfg <&3 && [ "$a" -lt "$RELAYS" ]; do
    a=$((a+1))
    base="$VGWORK/r$a"; mkdir -p "$base"; cp entry.sh "$base/entry.sh"
    printf '%s' "$cfg" > "$base/client.b64"
    base64 -D < "$base/client.b64" > "$base/client.raw" 2>/dev/null \
      || base64 -d < "$base/client.b64" > "$base/client.raw" 2>/dev/null \
      || { echo "relay $a: bad config, skip"; continue; }
    grep -q '^remote ' "$base/client.raw" || { echo "relay $a: bad config, skip"; continue; }

    for variant in noauth auth; do
      cand="$base-$variant"; mkdir -p "$cand"; cp entry.sh "$cand/entry.sh"; cp "$base/client.raw" "$cand/client.ovpn"
      sed -i '' -e '/^[#;]*auth-user-pass/d' "$cand/client.ovpn" 2>/dev/null \
        || sed -i -e '/^[#;]*auth-user-pass/d' "$cand/client.ovpn"
      if [ "$variant" = "auth" ]; then
        printf 'vpn\nvpn\n' > "$cand/auth.txt"
        echo 'auth-user-pass /vpn/auth.txt' >> "$cand/client.ovpn"
      fi
      grep -q '^data-ciphers-fallback' "$cand/client.ovpn" || echo 'data-ciphers-fallback AES-128-CBC' >> "$cand/client.ovpn"
      echo 'connect-timeout 15' >> "$cand/client.ovpn"
      echo "relay $a: $rip ($cc) [$variant] — connecting..."
      docker run -d --rm --name "worker-$JOB_ID" --cap-add NET_ADMIN --device /dev/net/tun:/dev/net/tun \
        --dns 1.1.1.1 --dns 8.8.8.8 \
        -v "$cand:/vpn" "$IMAGE" sh /vpn/entry.sh >/dev/null 2>&1 || { echo "  docker start failed"; continue; }
      STATUS="timeout"
      for t in $(seq 1 75); do
        if docker exec "worker-$JOB_ID" test -f /vpn/status 2>/dev/null; then
          STATUS="$(docker exec "worker-$JOB_ID" cat /vpn/status 2>/dev/null | tr -d ' \r\n')"
          break
        fi
        sleep 1
      done
      if [ "$STATUS" != "up" ]; then
        echo "  tunnel $STATUS — retry"
        docker rm -f "worker-$JOB_ID" >/dev/null 2>&1
        if [ "$variant" = "noauth" ] && [ "$STATUS" = "auth_failed" ]; then
          echo "  → AUTH_FAILED, retrying same relay with vpn/vpn"
          continue
        fi
        break
      fi
      RESIP="$(docker exec "worker-$JOB_ID" cat /vpn/resip 2>/dev/null | tr -d ' \r\n')"
      if [ -n "$RESIP" ]; then
        WIP="$(docker exec "worker-$JOB_ID" curl -4 -fsS --max-time 15 --resolve "ifconfig.me:443:$RESIP" https://ifconfig.me 2>/dev/null || echo FAIL)"
      else
        WIP=FAIL
      fi
      [ "$WIP" = "FAIL" ] && WIP="$(docker exec "worker-$JOB_ID" curl -4 -fsS --max-time 15 https://ifconfig.me 2>/dev/null || echo FAIL)"
      if [ "$WIP" = "FAIL" ] || [ "$WIP" = "$HOST_IP" ]; then
        echo "  exit invalid ($WIP) — retry"; docker rm -f "worker-$JOB_ID" >/dev/null 2>&1; break
      fi
      if grep -qx "$WIP" used-ips.log 2>/dev/null || grep -qx "$WIP" "$OLDPWD/used-ips.log" 2>/dev/null; then
        echo "  exit IP $WIP already used — retry for a unique one"; docker rm -f "worker-$JOB_ID" >/dev/null 2>&1; break
      fi
      echo "VPN Gate relay: $rip ($cc) [$variant]"
      cd "$OLDPWD" || exit 1
      run_job "$WIP"; rc=$?
      docker rm -f "worker-$JOB_ID" >/dev/null 2>&1
      exit $rc
    done
  done 3< candidates.txt
  echo "ABORT: no VPN Gate relay worked in $RELAYS relays — relays churn fast, run again" >&2
  exit 1
fi

if [ "$MODE" = "vpn" ]; then
  COMPOSE=docker-compose.gluetun.yml
  [ -f .env ] || { echo ".env missing — VPN mode needs VPN creds (see .env.example)" >&2; exit 1; }
  if [ -z "$COUNTRY" ] || [ "$COUNTRY" = "random" ]; then
    COUNTRY="$(printf 'NL\nDE\nUS\nGB\nFR\nCH\nSE\nES\nIT\nCA\n' | awk -v s="$$$(date +%s)" 'BEGIN{srand(s)} {a[NR]=$0} END{print a[int(rand()*NR)+1]}')"
  fi
  echo "VPN country: $COUNTRY"
  JOB_ID="$JOB_ID" VPN_COUNTRY="$COUNTRY" docker compose -p "worker-$JOB_ID" -f "$COMPOSE" up -d || exit 1
  sleep 6
  WIP="$(docker exec "worker-$JOB_ID" curl -4 -fsS --max-time 15 https://ifconfig.me 2>/dev/null || echo FAILED)"
  if [ "$WIP" = "FAILED" ] || [ "$WIP" = "$HOST_IP" ] || grep -qx "$WIP" used-ips.log; then
    echo "ABORT: VPN exit invalid/duplicate ($WIP)" >&2; exit 1
  fi
  run_job "$WIP"; exit $?
fi

# ---- proxy mode ----
ensure_pool
[ -s proxies.live.txt ] || { echo "ABORT: no live proxies after auto-refresh" >&2; exit 1; }
COMPOSE=docker-compose.proxy.yml
TRIED="$(mktemp)"; trap 'rm -f "$TRIED"; teardown' EXIT
attempt=1
while [ "$attempt" -le "$RETRIES" ]; do
  PROXY="$(grep -vxFf "$TRIED" proxies.live.txt 2>/dev/null | awk -v s="$$$(date +%s)$attempt" 'BEGIN{srand(s)} {a[NR]=$0} END{if(NR)print a[int(rand()*NR)+1]}')"
  [ -n "$PROXY" ] || { echo "pool exhausted, re-checking..."; ./check-proxies.sh || true; : > "$TRIED"; PROXY="$(head -1 proxies.live.txt)"; }
  echo "$PROXY" >> "$TRIED"
  echo "attempt $attempt: proxy ${PROXY%%@*}"
  JOB_ID="$JOB_ID" PROXY_URL="$PROXY" docker compose -p "worker-$JOB_ID" -f "$COMPOSE" up -d >/dev/null 2>&1
  sleep 2
  WIP="$(docker exec "worker-$JOB_ID" curl -4 -fsS --max-time 15 https://ifconfig.me 2>/dev/null || echo FAILED)"
  if [ "$WIP" = "FAILED" ] || [ "$WIP" = "$HOST_IP" ]; then
    echo "  exit invalid ($WIP) — retry"; teardown; attempt=$((attempt+1)); continue
  fi
  if grep -qx "$WIP" used-ips.log; then
    echo "  exit IP $WIP already used — retry for a unique one"; teardown; attempt=$((attempt+1)); continue
  fi
  run_job "$WIP"; exit $?
done
echo "ABORT: no unique live exit after $RETRIES attempts" >&2
exit 1
