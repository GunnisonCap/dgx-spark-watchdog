# dgx-spark-watchdog

Self-healing watchdog suite for the NVIDIA DGX Spark (works on any Linux box
with systemd + nvidia-smi). Battle-tested on a two-Spark tensor-parallel
inference pair running 24/7.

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

The reboot path is dry-run-able, and the whole escalation can be exercised in
seconds against a dead endpoint:

```bash
# 1. Rehearse: point the watchdog at a port nothing listens on, dry-run the reboot
conf=$(mktemp)
printf 'WATCHDOG_ENDPOINT="http://127.0.0.1:9/v1/models"\nWATCHDOG_THRESHOLD=2\nWATCHDOG_DRY_RUN=1\n' > "$conf"
XDG_STATE_HOME=/tmp/wdtest SPARK_WATCHDOG_CONF="$conf" ~/.local/bin/spark-watchdog
XDG_STATE_HOME=/tmp/wdtest SPARK_WATCHDOG_CONF="$conf" ~/.local/bin/spark-watchdog
tail -3 ~/.local/state/spark-watchdog/watchdog.log   # ... DRY-RUN: would run: sudo -n /sbin/reboot

# 2. For real: same, without DRY_RUN, and watch the state machine climb to reboot
```

Also worth a one-time manual check that your sudoers rule actually allows
non-interactive reboot while you have an SSH session open — that polkit
denial is the failure mode that sends people back to "the watchdog didn't".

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
