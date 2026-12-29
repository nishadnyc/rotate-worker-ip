#!/usr/bin/env bash
# get-proxy.sh — hand out the NEXT proxy from the pool. One job only.
#
#   ./get-proxy.sh            # called by the Node.js backend, no arguments
#
# Prints exactly one JSON object on stdout and nothing else there
# (all logs go to stderr), e.g.:
#   {"proxy":"http://1.2.3.4:8080","http_proxy":"http://1.2.3.4:8080",
#    "https_proxy":"http://1.2.3.4:8080","HTTP_PROXY":"http://1.2.3.4:8080",
#    "HTTPS_PROXY":"http://1.2.3.4:8080","exit_ip":"1.2.3.4","host_ip":"5.6.7.8"}
# Node passes http_proxy/https_proxy straight into the environment of the
# container it spawns, so that worker exits through this proxy.
#
# Rotation: the pool (proxies.live.txt, one proxy per unique exit IP) is
# handed out in order — call 1 gets proxy 1, call 2 gets proxy 2, ... and
# after the last one it wraps back to the first. This script remembers
# where it left off in its OWN state file (get-proxy.state, next to this
# script): the last proxy handed out. A lock directory (get-proxy.lockdir)
# makes read-pick-update atomic, so two calls at the same time can never
# take the same "next" proxy.
#
# A proxy is verified BEFORE hand-out: a test request through it to
# https://ifconfig.me must return an exit IP that is not the host IP.
# A dead or leaking proxy is skipped — the next one in rotation is tried
# instead, and the state file ends up pointing at the one actually given.
#
# The pool auto-refreshes exactly like spawn-worker.sh: when
# proxies.live.txt is missing, has <3 live entries, or is older than 600s,
# fetch-proxies.sh + check-proxies.sh run first. No manual preparation.
#
# Exit codes: 0 = JSON on stdout. 1 = no working proxy (error on stderr,
# NO JSON on stdout). 2 = bad arguments.
set -uo pipefail
cd "$(dirname "$0")"

log() { echo "get-proxy: $*" >&2; }

[ $# -eq 0 ] || { log "takes no arguments (got: $*)"; exit 2; }

STATE="get-proxy.state"
LOCKDIR="get-proxy.lockdir"

file_age() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo 0; }

# --- lock: mkdir is atomic on macOS and Linux (flock is not on macOS) ---
acquire_lock() {
  local tries=0
  while ! mkdir "$LOCKDIR" 2>/dev/null; do
    # steal a stale lock left by a crashed run (older than 180s)
    if [ -d "$LOCKDIR" ] && [ $(( $(date +%s) - $(file_age "$LOCKDIR") )) -gt 180 ]; then
      rmdir "$LOCKDIR" 2>/dev/null || true
      continue
    fi
    tries=$((tries+1))
    [ "$tries" -gt 300 ] && { log "could not acquire lock after 30s"; exit 1; }
    sleep 0.1
  done
  trap 'rmdir "$LOCKDIR" 2>/dev/null || true' EXIT
}

ensure_pool() {
  local live=0 age=999999
  [ -f proxies.live.txt ] && live=$(wc -l < proxies.live.txt | tr -d ' ')
  [ -f proxies.live.txt ] && age=$(( $(date +%s) - $(file_age proxies.live.txt) ))
  if [ "$live" -lt 3 ] || [ "$age" -gt 600 ]; then
    log "pool stale/low (live=$live age=${age}s) — auto fetch + check..."
    ./fetch-proxies.sh >&2 && ./check-proxies.sh >&2 || true
  fi
}

json_escape() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }

acquire_lock
ensure_pool
[ -s proxies.live.txt ] || { log "no live proxies after auto-refresh"; exit 1; }

HOST_IP="$(curl -4 -fsS --max-time 10 --noproxy '*' https://ifconfig.me 2>/dev/null | tr -d ' \r\n' || true)"
case "$HOST_IP" in
  *.*.*.*) : ;;
  *) log "could not determine host IP — refusing to hand out an unverified proxy"; exit 1 ;;
esac

# --- rotation: find where the last hand-out sits in the current pool ---
mapfile -t POOL < <(grep -v '^$' proxies.live.txt) 2>/dev/null || POOL=()
if [ "${#POOL[@]}" -eq 0 ]; then  # macOS bash 3.2 has no mapfile
  POOL=()
  while IFS= read -r line; do [ -n "$line" ] && POOL+=("$line"); done < proxies.live.txt
fi
N=${#POOL[@]}
[ "$N" -gt 0 ] || { log "pool is empty"; exit 1; }

LAST=""
[ -f "$STATE" ] && LAST="$(tr -d ' \r\n' < "$STATE")"
START=0
if [ -n "$LAST" ]; then
  for i in "${!POOL[@]}"; do
    if [ "${POOL[$i]}" = "$LAST" ]; then START=$(( (i + 1) % N )); break; fi
  done
fi

# --- walk the rotation from START, verify, hand out the first that works ---
tried=0
while [ "$tried" -lt "$N" ]; do
  IDX=$(( (START + tried) % N ))
  PROXY="${POOL[$IDX]}"
  tried=$((tried+1))
  EXIT_IP="$(curl -4 -fsS --max-time 6 -x "$PROXY" https://ifconfig.me 2>/dev/null | tr -d ' \r\n' || true)"
  case "$EXIT_IP" in
    *.*.*.*) : ;;
    *) log "skip $PROXY (no answer)"; continue ;;
  esac
  if [ "$EXIT_IP" = "$HOST_IP" ]; then
    log "skip $PROXY (exits via host IP $HOST_IP — leak)"
    continue
  fi
  # verified: record it as the last hand-out, then print the JSON contract
  printf '%s\n' "$PROXY" > "$STATE"
  P="$(json_escape "$PROXY")"
  printf '{"proxy":"%s","http_proxy":"%s","https_proxy":"%s","HTTP_PROXY":"%s","HTTPS_PROXY":"%s","exit_ip":"%s","host_ip":"%s"}\n' \
    "$P" "$P" "$P" "$P" "$P" "$(json_escape "$EXIT_IP")" "$(json_escape "$HOST_IP")"
  exit 0
done

log "no working proxy in the pool right now (tried $tried) — try again shortly"
exit 1
