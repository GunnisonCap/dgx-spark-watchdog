#!/usr/bin/env bash
# install.sh — install the DGX Spark watchdog suite for the current user.
#   ./install.sh              install user units + bin, enable core timers
#   ./install.sh --all        also enable wifi-watchdog + health-probe timers
#   ./install.sh --uninstall  stop/disable timers and remove installed files
#
# The system-level GPU-clock unit and the sudoers rules need root; the script
# prints exact commands for those two steps instead of guessing at sudo.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN_DIR="${HOME}/.local/bin"
USER_UNIT_DIR="${HOME}/.config/systemd/user"
CONF="${HOME}/.config/spark-watchdog.conf"
MODE="${1:---install}"

USER_UNITS="spark-watchdog.service spark-watchdog.timer spark-heal.service spark-heal.timer thermal-audit.service thermal-audit.timer thermal-audit-sync.service thermal-audit-sync.timer"
OPT_UNITS="wifi-watchdog.service wifi-watchdog.timer"
ALL_UNITS="$USER_UNITS $OPT_UNITS"

banner() { echo; echo "== $* =="; }

if [ "$MODE" = "--uninstall" ]; then
    banner "Stopping and disabling timers"
    for u in spark-watchdog.timer spark-heal.timer wifi-watchdog.timer thermal-audit.timer thermal-audit-sync.timer; do
        systemctl --user disable --now "$u" 2>/dev/null || true
    done
    rm -f "$USER_UNIT_DIR"/spark-watchdog.{service,timer} "$USER_UNIT_DIR"/spark-heal.{service,timer} \
          "$USER_UNIT_DIR"/wifi-watchdog.{service,timer} "$USER_UNIT_DIR"/thermal-audit{,-sync}.{service,timer}
    systemctl --user daemon-reload
    echo "User units removed. The system unit (dgx-spark-power-limit) and sudoers rules, if installed, stay — remove them with:"
    echo "  sudo systemctl disable --now dgx-spark-power-limit.service && sudo rm /etc/systemd/system/dgx-spark-power-limit.service"
    echo "  sudo rm /etc/sudoers.d/spark-watchdog"
    exit 0
fi

[ "$MODE" = "--all" ] && UNITS="$ALL_UNITS" || UNITS="$USER_UNITS"

banner "Binaries -> $BIN_DIR"
mkdir -p "$BIN_DIR"
install -m 755 "$HERE"/bin/* "$BIN_DIR"/

banner "Configuration"
if [ -f "$CONF" ]; then
    echo "keeping existing $CONF"
else
    install -m 644 "$HERE/spark-watchdog.conf.example" "$CONF"
    echo "installed default config to $CONF"
    echo "  -> EDIT IT: set WATCHDOG_ENDPOINT / HEAL_CMD / WIFI_CON / THERMAL_PEER for your box"
fi

banner "User units -> $USER_UNIT_DIR"
mkdir -p "$USER_UNIT_DIR"
install -m 644 $HERE/systemd/user/*.service $HERE/systemd/user/*.timer "$USER_UNIT_DIR"/
systemctl --user daemon-reload

banner "Enabling timers"
systemctl --user enable --now spark-watchdog.timer spark-heal.timer thermal-audit.timer thermal-audit-sync.timer
if [ "$MODE" = "--all" ]; then
    systemctl --user enable --now wifi-watchdog.timer
fi
systemctl --user list-timers 'spark*' 'thermal*' 'wifi*' --no-pager

banner "Root steps (not done automatically)"
cat <<EOF
1. GPU clock cap at boot (re-applies the conf value on every restart):
     sudo install -m 644 $HERE/systemd/system/dgx-spark-power-limit.service /etc/systemd/system/
     sudo cp $HERE/bin/gpu-limit /usr/local/bin/
     sudo systemctl daemon-reload && sudo systemctl enable --now dgx-spark-power-limit.service

2. Passwordless reboot / NetworkManager restart for the watchdogs:
     sudo install -m 440 $HERE/sudoers/spark-watchdog.conf.example /etc/sudoers.d/spark-watchdog
     # then edit <user> in that file to your username, and validate:
     sudo visudo -cf /etc/sudoers.d/spark-watchdog

Until step 1 is done, 'gpu-limit set' still works immediately — it just will
not survive a reboot.
EOF

banner "Done. Smoke test:"
echo "  $BIN_DIR/spark-doctor   # proves sudoers, endpoint, dry-run ladder, timers"
echo "  $BIN_DIR/health-probe"
echo "  $BIN_DIR/gpu-limit show"
