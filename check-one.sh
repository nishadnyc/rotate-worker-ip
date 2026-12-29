#!/usr/bin/env bash
# check-one.sh <proxy> <outdir> — internal helper for check-proxies.sh (parallel)
proxy="$1"; outdir="$2"
ip="$(curl -4 -fsS --max-time 6 --proxy "$proxy" https://ifconfig.me 2>/dev/null || echo FAILED)"
if [ "$ip" != "FAILED" ] && [ -n "$ip" ] && [ "$ip" != "${HOST_IP:-}" ]; then
  f="$outdir/$(printf '%s' "$proxy" | cksum | cut -d' ' -f1).txt"
  printf '%s %s\n' "$ip" "$proxy" > "$f"
fi
