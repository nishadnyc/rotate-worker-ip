# Rotate worker IP — one unique public IP per disposable worker

You spawn a worker container, it does a job, it is destroyed. Docker alone
can't give each worker its own public IP — they all share the host's IP.

Fix: **one exit per worker, torn down with it.** Every mode in this project
follows the same contract:

1. Pick a fresh exit (public proxy, VPN Gate relay, or paid VPN server).
2. Start the disposable worker through that exit only.
3. **Verify before the job runs:** the worker's public IP must be different
   from the host IP *and* different from every IP already in `used-ips.log`.
   If that can't be proven, the run aborts or retries — a job never runs on
   the host IP by accident.
4. Run the job inside the worker.
5. Log the run (`runs.log`, `used-ips.log`), destroy the container(s).
   Nothing lingers.

Proven live on Nishad's Mac on 2026-12-07 (host `47.17.92.236`):

- Proxy mode: 3 workers on 3 fresh unique IPs in one run, 0 containers left.
- VPN Gate mode: workers via Korea and Japan relays, full OpenVPN tunnel,
  job output correct inside the tunnel, 0 containers left.

The paid-VPN (Gluetun) mode is built but **untested** — no VPN credentials
have ever been supplied for it.

---

## Using this in your own project (for agents)

**If you are an agent or a backend that just needs "give each worker I
spawn its own public IP", take only the plug-and-play module — you do not
need the PoC spawner.**

The project is two separate modules:

1. **The hand-off module (the reusable piece):** `get-proxy.sh` plus the
   three pool scripts it depends on. It does exactly one job: you call
   it, it gives you the next verified proxy as JSON. It never spawns
   anything.
2. **The PoC module (leave it behind):** `spawn-worker.sh`, the compose
   files, and the `get-*-ip-mac*.sh` proof scripts. That was the original
   proof of concept that spawns its own workers. A project that already
   spawns its own workers does not need any of it.

### What to copy

Copy these 4 files into your project, keeping them in one directory
(they find each other by relative path):

- `get-proxy.sh` — the hand-off script (call this)
- `fetch-proxies.sh`, `check-proxies.sh`, `check-one.sh` — the pool
  pipeline `get-proxy.sh` runs automatically when the pool is stale

Nothing else is required. The copied folder will grow its own runtime
files on first use (`proxies.txt`, `proxies.live.txt`,
`proxies.live.map`, `get-proxy.state`) — that is expected.

### Host requirements

- `bash` and `curl` on the host that runs the script (the same host your
  backend spawns workers from).
- A **residential internet connection**. From a datacenter IP the free
  proxies mostly time out and the pool check finds almost nothing —
  run it from the real host (e.g. the Mac), not from a cloud VM.
- **No Docker needed for `get-proxy.sh` itself.** Docker is only needed
  by your own worker spawning, which stays your project's business.
- HTTP(S) only: a proxy env var only routes HTTP(S) traffic. Raw TCP /
  UDP / DNS from the worker can still leave via the host IP.

### The call contract

```bash
./get-proxy.sh        # no arguments, ever
```

- **Success:** exit code 0 and exactly one JSON object on **stdout**
  (every log line goes to stderr, so stdout is always safe to parse):

  ```json
  {"proxy":"http://1.2.3.4:8080","http_proxy":"http://1.2.3.4:8080","https_proxy":"http://1.2.3.4:8080","HTTP_PROXY":"http://1.2.3.4:8080","HTTPS_PROXY":"http://1.2.3.4:8080","exit_ip":"1.2.3.4","host_ip":"5.6.7.8"}
  ```

- **Failure:** exit code 1, error on stderr, **nothing on stdout**.
  This means no proxy in the pool answered right now — wait a bit and
  call again; the pool also auto-refreshes on the next call if stale.
- **Rotation:** calls cycle through the pool in order — with 5 live
  proxies, calls return #1, #2, #3, #4, #5, then #1 again. No repeat
  within one full cycle. The script remembers the last hand-out in its
  own state file (`get-proxy.state`, next to the script); an internal
  lock makes simultaneous calls take different proxies.
- **Verified before hand-out:** each candidate is test-requested through
  the proxy at hand-out time; it is handed out only if it answers with
  an exit IP ≠ the host IP. Dead/leaking candidates are skipped
  automatically and the state file points at the one actually given.
- **Pool upkeep is automatic:** when `proxies.live.txt` is missing, has
  <3 live entries, or is older than 600s, the script fetches and checks
  a fresh pool first (that call takes longer — up to ~a minute). The
  pool is deduped by exit IP, so cycling proxies = cycling IPs.

### Node.js integration

```js
const { execFile } = require('child_process');
const { promisify } = require('util');
const execFileP = promisify(execFile);

// Call this BEFORE spawning each worker. Throws when no proxy is
// available (non-zero exit) — retry after a short wait, or spawn
// without a proxy only if your job tolerates the host IP.
async function getProxyForWorker() {
  const { stdout } = await execFileP('/path/to/get-proxy.sh', [], {
    timeout: 120000, // a call that refreshes the pool can take ~1 min
  });
  return JSON.parse(stdout); // { proxy, http_proxy, https_proxy, ..., exit_ip, host_ip }
}

// Then assign it to the worker you spawn, e.g. with Docker:
async function spawnWorker(jobArgs) {
  const p = await getProxyForWorker();
  await execFileP('docker', [
    'run', '--rm',
    '-e', `http_proxy=${p.http_proxy}`,
    '-e', `https_proxy=${p.https_proxy}`,
    '-e', `HTTP_PROXY=${p.HTTP_PROXY}`,
    '-e', `HTTPS_PROXY=${p.HTTPS_PROXY}`,
    'your-worker-image', ...jobArgs,
  ]);
}
```

That is the whole integration: one call per worker, before the spawn,
and the returned env vars go into the worker. Your spawner, your job
lifecycle, and teardown stay exactly as they already are.

---

## Run it

```bash
# A: free public proxy exit (default, HTTP(S) jobs only)
./spawn-worker.sh --job "curl -s https://ifconfig.me"

# B: free full-tunnel exit via VPN Gate (no setup, no token)
./spawn-worker.sh --mode vpngate --job "curl -s https://example.com"

# C: paid VPN exit (needs .env, see below)
./spawn-worker.sh --mode vpn --country NL --job "curl -s https://ifconfig.me"
./spawn-worker.sh --mode vpn --country random --job "..."
```

Useful flags (all modes): `--retries N` (proxy mode, default 10),
`--relays N` (VPN Gate mode, default 6 relays to try).

Requirements: Docker on the machine that runs it (this project was built
and proven on the Mac — pool/relay checks must run from a residential
connection; from a datacenter IP the free proxies mostly time out and
VPN Gate drops the list fetch). Images used: `nicolaka/netshoot:latest`
(proxy/VPN workers) and `alpine:3.20` (VPN Gate workers) — both were
already present on the Mac; pulling new images over SSH fails there
because the login keychain isn't reachable in an SSH session.

---

## How each mode works right now

### A. Proxy mode (default) — free, flaky, HTTP(S) only

`spawn-worker.sh` → `ensure_pool` → pick → verify → job → teardown.

1. **Pool check.** If `proxies.live.txt` is missing, has fewer than 3 live
   entries, or is older than 600 seconds, the pool is refreshed
   automatically — no manual preparation:
   - `fetch-proxies.sh` downloads fresh candidates from 5 public sources
     (ProxyScrape free-proxy-list API, plus the GitHub lists
     `monosans/proxy-list`, `TheSpeedX/PROXY-List`, `mmpx12/proxy-list`,
     `jetkai/proxy-list`), normalizes every entry to `http://host:port`,
     dedups, and caps the list at 300 candidates in `proxies.txt`.
   - `check-proxies.sh` tests every candidate in parallel (32 at a time,
     via `check-one.sh`, 6s timeout each) by curling `https://ifconfig.me`
     through it. A proxy survives only if it answers with an exit IP that
     is not the host IP. Results are deduped **by exit IP** — one proxy
     per unique public IP — into `proxies.live.txt`, with the
     IP↔proxy mapping kept in `proxies.live.map` for debugging.
2. **Spawn.** A random untried proxy from the live pool is handed to
   `docker-compose.proxy.yml` (unique compose project `worker-<job-id>`).
   The worker is a netshoot container that just sleeps; its only network
   personality is the `http_proxy` / `https_proxy` / `HTTP_PROXY` /
   `HTTPS_PROXY` environment variables pointing at that one proxy
   (`no_proxy` covers localhost).
3. **Verify.** The spawner curls `ifconfig.me` *inside* the worker. Dead
   proxy, failed check, host IP, or an IP already in `used-ips.log` →
   tear down and retry with another proxy, up to `--retries` times
   (default 10). If the pool runs dry mid-loop it is re-checked once.
4. **Job + teardown.** The job runs via `docker exec`, its exit code is
   the script's exit code, the run is appended to `runs.log`, the exit IP
   to `used-ips.log`, and an EXIT trap runs
   `docker compose -p worker-<id> down -v`.

**Leak warning:** only HTTP(S) traffic follows the proxy env vars. Raw
TCP, UDP, or DNS done outside the proxy can still leave from the host IP.
Use this mode only for web/API jobs. Free proxies are slow, die often
(sometimes between the pool check and the run — the retry loop exists
for exactly that), and are already blocked/captcha'd on many sites.

### B. VPN Gate mode (`--mode vpngate`) — free, full tunnel, no token

VPN Gate is the SoftEther public relay list run by the University of
Tsukuba (`vpngate.net`): volunteer relays, free, no signup, no API token.

1. **Fetch + rank.** The spawner downloads the relay list fresh from
   `https://www.vpngate.net/api/iphone/` (a CSV whose last field is a
   base64 OpenVPN config; the Operator/Message fields contain commas, so
   parsing uses only the early fields plus the last field). Relays are
   ranked by `speed / (ping + 10)`, the top 40 are taken and shuffled.
2. **Per-relay attempts.** For each relay (up to `--relays`, default 6)
   the embedded OpenVPN config is decoded and cleaned: any
   `auth-user-pass` line is stripped, `data-ciphers-fallback AES-128-CBC`
   and `connect-timeout 15` are appended. Each relay is tried **twice at
   most**: first exactly as shipped, and only if the tunnel log shows
   `AUTH_FAILED`, once more with VPN Gate's `vpn` / `vpn` credentials
   added. (Auth is per-relay: some relays demand `vpn/vpn`, cert-only
   relays reject it — forcing it on everyone, as an early version did,
   fails the cert-only ones.)
3. **In-container runner.** The worker is a plain `alpine:3.20` container
   started with `docker run` (not compose), `--cap-add NET_ADMIN`,
   `--device /dev/net/tun`, and `--dns 1.1.1.1 --dns 8.8.8.8`. Its entry
   script:
   - installs `openvpn curl iproute2` via apk (plain Alpine has no `ip`
     command, and OpenVPN's route setup and the tunnel wait need it),
   - **pre-resolves `ifconfig.me` before the tunnel goes up** and saves
     the address — after the tunnel reroutes traffic, normal DNS
     resolution of the check host breaks,
   - starts OpenVPN as a daemon and watches its log for up to 60s,
     bailing early on `AUTH_FAILED` or `TLS Error`, and writes the
     outcome (`up` / `auth_failed` / `tls_error` / `timeout`) to a
     status file the host polls with `docker exec` (up to 75s).
4. **Verify.** With the tunnel up, the worker curls `ifconfig.me` using
   `--resolve` with the pre-resolved address (falling back to a plain
   curl). Exit IP must differ from the host IP and from `used-ips.log`,
   same contract as every mode.
5. **Job + teardown.** The job runs via `docker exec` *inside the
   tunnel*, is logged like any other mode, and the container is removed
   with `docker rm -f`. All temp configs live in a `mktemp -d` directory
   that the EXIT trap deletes.

**DNS fix (why jobs work inside the tunnel):** the container is started
with `--dns 1.1.1.1 / 8.8.8.8` so job commands resolve hostnames through
the tunnel. Without it, jobs resolve via Docker's embedded DNS
(127.0.0.11), which the tunnel reroute kills — the tunnel was up and the
IP check passed, but job commands came back blank. Verified live after
the fix: a Japan-relay worker returned its IP for `curl https://ifconfig.me`
and real HTML for `curl https://example.com`, job exit 0.

**Privacy caveat:** relays are volunteers and VPN Gate logs connections
for anti-abuse. Traffic is hidden from your ISP/host IP, but it is *not*
private from the relay operator. Fine for ordinary jobs.

**Churn caveat:** relays die and time out constantly. A run may burn a
few relays (up to ~90s each) before one connects; if none of the tried
relays works, the script aborts with “run again” — that is normal, not a
bug. The list fetch itself fails from datacenter IPs (empty reply);
run it from the Mac's residential connection.

### C. Paid VPN mode (`--mode vpn`) — Gluetun, built but untested

1. Requires a `.env` (see `.env.example`): VPN provider, WireGuard
   private key + addresses, or OpenVPN user/password. No `.env` → the
   script refuses to start.
2. `--country random` picks from NL, DE, US, GB, FR, CH, SE, ES, IT, CA.
3. `docker-compose.gluetun.yml` starts a pair under one compose project:
   a `qmcgaw/gluetun:v3` container (NET_ADMIN, `/dev/net/tun`, provider
   and server country/city from the environment) and a worker with
   `network_mode: "service:gluetun"` — the worker has **no network of
   its own**, everything exits through Gluetun's tunnel, and Gluetun's
   firewall kill-switch blocks traffic if the tunnel drops. Any ports a
   job needs must be published on the Gluetun service, never the worker.
4. After a fixed 6-second wait, the exit IP is verified (≠ host, ∉
   `used-ips.log`) — a single attempt, no retry loop — then the job runs
   via `docker exec` and the pair is torn down like the other modes.

Cost: ~$5/mo for one paid VPN account (Mullvad, ProtonVPN, Surfshark,
PIA, … — anything Gluetun supports; WireGuard preferred over OpenVPN).
One account, many exits — pick a different country/city per job.

---

## State and log files (all in this directory)

| File | What it is |
|---|---|
| `proxies.txt` | Raw candidate pool from the last fetch (300 cap; the copy currently in this folder is an older 800-line fetch) |
| `proxies.live.txt` | Live proxies, one per unique exit IP — the pool the spawner actually draws from |
| `proxies.live.map` | `exit-ip proxy` pairs from the last check, for debugging |
| `used-ips.log` | Every exit IP ever handed to a job by `spawn-worker.sh`, one per line — the spawner's uniqueness guarantee reads this (the `get-proxy.sh` rotation does not use it) |
| `get-proxy.state` | `get-proxy.sh`'s own memory: the last proxy it handed out, one line — the rotation reads this to know which one is next. `get-proxy.lockdir` is its transient lock directory, present only while a call is running |
| `runs.log` | One line per finished job: timestamp, job id, mode, exit IP, host IP, job exit code |
| `.env` | Paid-VPN credentials for Gluetun mode only (never commit) |

`used-ips.log` grows forever by design — uniqueness is “never reuse an
exit”, so don't truncate it unless you accept repeats.

---

## Standalone proof scripts (kept as-is, not the entry point)

These predate the unified spawner and are how the PoC was proven. They
only *prove* an IP, they don't run a job:

- `get-proof-ips-mac.sh [N]` — the original proxy PoC, run locally on the
  Mac (it sets its own PATH to find Docker). Fetches + checks a pool
  inline (4 of the 5 sources, no jetkai), then starts N one-shot
  `docker run --rm` workers, each through its own proxy, and prints the
  proof table. This is the script Nishad ran himself on 2026-12-07:
  host `47.17.92.236`, 300 candidates, 28 live unique-IP proxies,
  workers `1.20.101.16`, `101.255.151.246`, `103.102.13.119`, 0 left.
  (Its final “containers left” count is `docker ps` overall, not just
  its own workers.)
- `get-vpngate-ip-mac.sh` — VPN Gate proof, v1. **Superseded, do not
  use:** forces `vpn/vpn` on every relay (fails cert-only relays) and
  waits on `ip addr` in an Alpine image with no `ip` binary.
- `get-vpngate-ip-mac-v2.sh` — v2. Fixes the ranking
  (`speed/(ping+10)`), adds `iproute2`, fixes a macOS `base64` bug
  (no positional input file — decode via stdin), reads candidates on
  FD 3 so the loop can't be eaten by docker. Still forces `vpn/vpn`,
  so still superseded.
- `get-vpngate-ip-mac-v3.sh` — v3, the working one: per-relay auth
  (as-shipped first, `vpn/vpn` only on `AUTH_FAILED`), pre-resolved
  check host, early bail on auth/TLS failure. Its lessons are what
  `spawn-worker.sh --mode vpngate` is built from.

## File map

| File | Role |
|---|---|
| `get-proxy.sh` | The plug-and-play hand-off module — call it, get the next verified proxy as JSON (see "Using this in your own project") |
| `spawn-worker.sh` | The unified spawner (original PoC module) — all 3 modes, verification, job run, logging, teardown |
| `fetch-proxies.sh` | Download + normalize + dedup the free proxy candidate list |
| `check-proxies.sh` | Parallel-test the candidate list → `proxies.live.txt` / `.map` |
| `check-one.sh` | Single-proxy tester used by `check-proxies.sh` under `xargs -P 32` |
| `docker-compose.proxy.yml` | One worker with its own proxy env vars |
| `docker-compose.gluetun.yml` | One Gluetun + one namespace-sharing worker |
| `get-proof-ips-mac.sh` | Standalone proxy proof (historical PoC) |
| `get-vpngate-ip-mac*.sh` | Standalone VPN Gate proofs v1/v2/v3 (v3 only is sound) |
| `proxies.example.txt` | Pool file format example |
| `.env.example` | Gluetun-mode credential template |

## Tradeoffs already accepted

Slower is fine: a proxy/VPN hop adds latency, Gluetun takes a few
seconds to bring its tunnel up, VPN Gate relays can cost ~90s per dead
attempt, and a dead free proxy costs a retry. For short-lived workers
that finish a job and destruct, that is the price of a fresh IP per job,
and the whole rotation — fetch, check, pick, verify — is automated:
no manual pool preparation, ever.
