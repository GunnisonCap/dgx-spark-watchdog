# dgx-spark-watchdog

Self-healing watchdog suite for the NVIDIA DGX Spark (works on any Linux box
with systemd + nvidia-smi). Battle-tested on a two-Spark tensor-parallel
inference pair running 24/7.

## The DGX Spark failure modes this encodes

The code is deliberately boring; the value is the machine-specific failure
lore it answers. On this hardware, in practice:

- **It hangs, it doesn't crash.** Unified memory means an OOM doesn't raise a
  tidy CUDA error — the whole host goes unresponsive ("zombie"), and the
  standard remedy on the NVIDIA forums is a power cycle. For a headless box
  a reboot watchdog *is* the remote hard-reset: five missed probes and
  `spark-watchdog` does the unplug-and-replug for you, from anywhere.
- **rank0 lies.** On a two-box tensor-parallel pair, the peer rank's death
  leaves `/v1/models` answering HTTP 200 while every real request fails on
  the dead rank's all-gather. Endpoint checks alone can't see it;
  `spark-heal` also verifies the peer's container over SSH.
- **The thermal lever that actually works.** `nvidia-smi` power-limit
  readings and enforcement are N/A on GB10 — the practical throttle is a
  graphics-clock cap (`nvidia-smi -lgc`), which `gpu-limit` makes a
  one-command, persists-across-reboot setting.
- **Reboot is not user-space.** Bare `reboot` walks polkit and is denied
  whenever any login session is active — exactly when a watchdog runs. The
  scripts go through `sudo -n` with a scoped sudoers rule instead.
- **WiFi stalls, silently.** NetworkManager/wpa_supplicant can stop retrying
  after an AP blip and never recover on its own (observed: a 76-minute
  outage). `wifi-watchdog` forces the reconnect — and resolves the target
  connection per run, because a hardcoded SSID reconnects nothing after the
  box moves to a new AP (2026-12-10: stale name, watchdog flailing at a
  profile the box no longer uses).
- **Memory thrash precedes the zombie.** A heavy build beside the live
  unified-memory pin leaves ~15-20G for userland; when that goes, the box
  thrashes toward the unresponsive state for hours while the endpoint stays
  HTTP 200 - every watchdog except a memory-aware one reports healthy. Worse,
  the OOM killer eats the management layer first when it carries a higher
  `oom_score_adj` than the build, leaving nothing alive to steer recovery
  (2026-12-10: ~60 kills in 2h, gateway restart #18, then a manual power
  cycle). `spark-watchdog` therefore carries a memory-pressure guard (notify,
  then hog-kill, engine/management pids protected), and management units
  should pin a LOW oom_score_adj — see `examples/hermes-oom-drop-in.conf`.
- **Liveness is not generation.** A TP pair can answer `/v1/models` with
  HTTP 200 while the completion path is wedged — every probe stays green
  and no guard ever fires (2026-12-11: 16h of zero served generations
  after a green cutover, ended by a manual power cycle; the rank logs
  froze at the smoke-pass with no error at all). The endpoint guard
  therefore appends one real greedy chat completion to the
  liveness check — set `WATCHDOG_GEN_PROBE_MODEL` to the served model to
  enable it; unset keeps liveness-only behaviour. Mind the ping blind spot the
  same outage exposed: 1-token probes kept passing while long streams hung, so
  the probe's ask is tunable — `WATCHDOG_GEN_PROBE_TOKENS` for depth,
  `WATCHDOG_GEN_PROBE_STREAM=1` to exercise the streaming path that wedged,
  `WATCHDOG_GEN_PROBE_TIMEOUT` to bound it.
- **Rehearse the exec chain, not the syntax.** Every self-heal restart that
  night passed `bash -n` and still failed: the recover path execed
  `boot.sh start` while the start scripts only accept bare or restart —
  `E_CONFIG` on every attempt, invisible until the layer was needed.
  `spark-doctor` therefore runs `HEAL_CMD` for real (check 4b; it is
  contractually idempotent). Keep the guard/boot/start verb contracts
  literally identical, and re-run `spark-doctor` after ANY change to the
  chain.
- **Engine stdout dies with the container.** The wedge's in-engine cause went
  unrecorded because container stdout died with the container. Snapshot it
  before anything restarts the stack: `HEAL_LOG_DUMP_CMD` (spark-heal, every
  unhealthy pass) and `WATCHDOG_PRE_REBOOT_CMD` (watchdog, pre-reboot) both
  land engine log tails in boot-surviving state/log files.
- **Pin client endpoints to loopback or the tailnet, never the LAN IP.**
  The box roams APs and DHCP re-homes it, across subnets and across
  towns; every client pinned to a home-LAN address dies silently at the
  roam while loopback and tailnet addresses keep working (2026-12-11: a
  wifi roam to a new subnet killed every `192.168.1.x` endpoint ref
  mid-cutover and looked like an engine outage).

## The layers

Failure handling is deliberately split by response time — fast heals are
cheap, reboots are last resort:

```
 every 3 min            every 10 min            after N failures
 spark-heal      -->    spark-watchdog     -->  reboot
 restart the stack      probe endpoint;         systemd timer +
 in place (no reboot);  count consecutive       sudo -n reboot
 covers the dead-peer   failures; reboot at
 rank the endpoint      the threshold
 probe can't see
```

Why both: on a tensor-parallel pair, rank0 alone can keep answering
`GET /v1/models` with HTTP 200 after rank1 dies — the endpoint looks healthy
while every real request fails on the dead rank's all-gather. `spark-heal`
checks the peer's container over SSH and restarts the stack in minutes.
`spark-watchdog` is the hammer: N consecutive probe failures means the box
itself is wedged, so it reboots. Its reboot goes through `sudo -n` because
bare `reboot` walks polkit and is denied while any login session is active.

Fuse math from the 2026-12-11 wedge: first generation-probe failure 00:42Z,
reboot 01:26Z — ~45 minutes lost because the fast layer's exec chain was
broken (see the exec-rehearsal lore above). With a working `spark-heal`/
recover timer the same failure folds to ~10 minutes. That gap is the whole
argument for the fast layer — and for rehearsing it with a real exec, not a
syntax check.

| Component | Cadence | What it does |
|---|---|---|
| `spark-heal` | 3 min | Restarts the inference stack if the API is down or the peer rank container is missing |
| `spark-watchdog` | 10 min | Probes the endpoint; 5 consecutive failures -> reboot (optional pre-reboot diagnostics hook) |
| `gpu-limit` | on demand + boot | View/set/clear a GPU max-clock cap (`nvidia-smi -lgc`); re-applied at every boot by a system unit |
| `wifi-watchdog` | 5 min | Forces reconnect when NetworkManager stalls (`nmcli up` at 10 min, NM restart at 60 min) |
| `health-probe` | on demand | key=value metrics snapshot for log-diff alerting |
| `thermal-audit` | 5 min | Hash-chained temperature ledger (tamper-evident, `sha256(prev\|ts\|gpu\|min\|max)`) |
| `thermal-audit-verify` | on demand | Recomputes every chain, reports the exact break point |
| `thermal-audit-sync` | daily | rsync-mirrors the ledger to a peer box, so forging history takes edits on both machines |

## Install

```bash
git clone https://github.com/GunnisonCap/dgx-spark-watchdog.git
cd dgx-spark-watchdog
./install.sh            # user units; core timers on
./install.sh --all      # also wifi-watchdog
```

Then edit `~/.config/spark-watchdog.conf` — at minimum `WATCHDOG_ENDPOINT`,
`HEAL_CMD`, and (if you use them) `WIFI_CON` / `THERMAL_PEER`. The two root
steps (GPU-cap boot unit, sudoers rules) are printed at the end of the
install and take a minute.

`./install.sh --uninstall` reverses the user-side parts.

## The GPU limiter

The Spark's GPU clocks to 3000 MHz by default; the thermal tail is what
kills sustained inference on a passively cooled box. Cap it:

```bash
gpu-limit show          # configured cap vs current + max hardware clock
gpu-limit set 2200      # persist to the conf AND apply now
gpu-limit clear         # back to hardware default
```

`set` writes `GPU_MAX_CLOCK_MHZ=` into the conf file, so the boot unit
(`dgx-spark-power-limit.service`) re-applies the same cap after every
restart. The cap costs single-digit-percent throughput and buys real
temperature headroom — tune `show` against your own thermals via
`thermal-audit`'s ledger.

## Configuration

Everything lives in one shell-fragment conf,
`~/.config/spark-watchdog.conf` (see `spark-watchdog.conf.example`):
endpoints, failure thresholds, reboot/preflight commands, peer-rank SSH
check, WiFi connection name, thermal peer, clock cap. The systemd units are
dumb on purpose — all policy is in the conf.

## Testing it without waiting an hour

`spark-doctor` proves the whole chain in one command — passwordless-reboot
grant, endpoint, dry-run of the full failure→reboot ladder in a sandbox,
timers, tools:

```bash
spark-doctor
```

The reboot path is also directly rehearsable against a dead port:

```bash
# Rehearse: point the watchdog at a port nothing listens on, dry-run the reboot
conf=$(mktemp)
printf 'WATCHDOG_ENDPOINT="http://127.0.0.1:9/v1/models"\nWATCHDOG_THRESHOLD=2\nWATCHDOG_DRY_RUN=1\n' > "$conf"
XDG_STATE_HOME=/tmp/wdtest SPARK_WATCHDOG_CONF="$conf" ~/.local/bin/spark-watchdog
XDG_STATE_HOME=/tmp/wdtest SPARK_WATCHDOG_CONF="$conf" ~/.local/bin/spark-watchdog
tail -3 ~/.local/state/spark-watchdog/watchdog.log   # ... DRY-RUN: would run: sudo -n /sbin/reboot

# 2. For real: same, without DRY_RUN, and watch the state machine climb to reboot
```

## Notifications

The watchdogs are quiet until they have something to say; `NOTIFY_CMD` in
the conf turns state changes into push messages, fire-and-forget, with the
text in `$NOTIFY_MSG`:

| Event | Fired by |
|---|---|
| stack unhealthy, heal dispatched | `spark-heal` |
| endpoint recovered after failures | `spark-watchdog` |
| threshold reached, rebooting | `spark-watchdog` |

```bash
# ntfy.sh (phone push, no account)
NOTIFY_CMD='curl -fsS -m 5 -d "$NOTIFY_MSG" https://ntfy.sh/my-spark'

# Telegram
NOTIFY_CMD='curl -fsS -m 5 https://api.telegram.org/bot<TOKEN>/sendMessage -d chat_id=<ID> -d text="$NOTIFY_MSG"'

# Slack-style webhook
NOTIFY_CMD='curl -fsS -m 5 -X POST -H "Content-type: application/json" -d "{\"text\":\"$NOTIFY_MSG\"}" https://hooks.example/...'
```

Dry-runs (and `spark-doctor`) never notify, so testing stays silent.

## sudoers

Two scoped NOPASSWD grants, see `sudoers/spark-watchdog.conf.example`:
`reboot`/`shutdown` for the watchdog's escalation, and
`systemctl restart NetworkManager` for the WiFi last resort. Validate with
`visudo -cf` before relying on it.

## Multi-box notes

- The watchdog/heal pair runs on every box that serves; each instance only
  ever reboots itself.
- `spark-heal`'s peer check is what makes a two-node tensor-parallel pair
  self-heal the "healthy endpoint, dead collective" state.
- The thermal ledger's cross-mirror (`THERMAL_PEER`) gives each box a copy of
  the other's hash chain — history edits must happen twice to stay silent.
- Keys, tokens and hostnames stay in each box's conf / ssh config; nothing
  in the scripts needs them baked in.

## License

MIT.
