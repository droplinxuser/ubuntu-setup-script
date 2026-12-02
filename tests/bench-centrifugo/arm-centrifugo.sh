#!/usr/bin/env bash
# Put one Centrifugo binary behind centrifugo.service and prove it serves.
#
# Usage: arm-centrifugo.sh release|src-v3|src-v3-pgo|src-ARM
#   release  the verified release binary setup.sh installed
#            (/usr/local/lib/setup-centrifugo/centrifugo)
#   src-*    /opt/centrifugo-arms/<arm>/centrifugo (build-centrifugo-arm.sh)
#
# Same config.json, secrets, ports, user and hardening for every arm; only
# the binary systemd starts changes, through a runtime drop-in
# (/run/systemd/system/centrifugo.service.d), so a reboot always returns to
# the release binary.  Every switch restarts, release included, so each arm
# starts cold (open sockets drop).  Switch back to release before setup.sh
# --optimize or --centrifugo runs: they judge the unit by its own file and
# would restart into the arm.  setup-build-refresh.timer can restart the
# unit too (a new upstream release): stop the timer for the bench window.
# ARM_CMD= in the bench drivers takes this.
set -Eeuo pipefail
export LC_ALL=C

ARM=${1:?usage: arm-centrifugo.sh release|src-v3|src-v3-pgo}
UNIT=centrifugo
UNIT_FILE=/etc/systemd/system/$UNIT.service
DROPIN_DIR=/run/systemd/system/$UNIT.service.d
DROPIN=$DROPIN_DIR/zz-bench-centrifugo.conf
ARMS=/opt/centrifugo-arms
RELEASE=/usr/local/lib/setup-centrifugo/centrifugo
CF_CONFIG=/etc/centrifugo/config.json
HEALTH_URL=http://127.0.0.1:8001/health
MARKER='# setup-centrifugo-unit 1.22'

[[ $EUID -eq 0 ]] || { echo "run as root" >&2; exit 1; }
grep -qxF "$MARKER" "$UNIT_FILE" 2>/dev/null || { echo "$UNIT_FILE is not setup.sh's unit" >&2; exit 1; }

exec_line() { # key binary: the unit's KEY= line with another binary
  local l
  l=$(grep -m1 "^$1=" "$UNIT_FILE") || { echo "$UNIT_FILE has no $1=" >&2; exit 1; }
  sed -E "s#^$1=[^ ]+#$1=$2#" <<<"$l"
}

case $ARM in
  release)
    rm -f "$DROPIN"
    WANT=$(readlink -f "$RELEASE") ;;
  src-*)
    BIN=$ARMS/$ARM/centrifugo
    [[ -x $BIN ]] || { echo "no $BIN (build-centrifugo-arm.sh build $ARM)" >&2; exit 1; }
    # Refuse here rather than leave the unit failing in ExecStartPre.
    "$BIN" checkconfig -c "$CF_CONFIG" >/dev/null || { echo "$ARM rejects $CF_CONFIG" >&2; exit 1; }
    WANT=$(readlink -f "$BIN")
    mkdir -p "$DROPIN_DIR"
    # The unit executes only from ExecPaths= (NoExecPaths=/; ExecPaths= is
    # ROOT/bin): add the arms tree or systemd answers "Permission denied".
    # Empty ExecStartPre=/ExecStart= first: both are lists in systemd.
    PRE=$(exec_line ExecStartPre "$BIN"); START=$(exec_line ExecStart "$BIN")
    printf '[Service]\nExecPaths=%s\nExecStartPre=\n%s\nExecStart=\n%s\n' "$ARMS" "$PRE" "$START" > "$DROPIN" ;;
  *) echo "unknown arm $ARM (release, src-v3, src-v3-pgo)" >&2; exit 1 ;;
esac

systemctl is-active --quiet setup-build-refresh.timer 2>/dev/null \
  && echo "note: setup-build-refresh.timer is active; a Centrifugo update would restart the unit mid-run" >&2
systemctl daemon-reload
systemctl reset-failed "$UNIT" >/dev/null 2>&1 || true
systemctl restart "$UNIT"
for _ in $(seq 1 50); do
  [[ $(curl -s -m 2 -o /dev/null -w '%{http_code}' "$HEALTH_URL" 2>/dev/null) == 200 ]] && break
  sleep 0.2
done
[[ $(curl -s -m 2 -o /dev/null -w '%{http_code}' "$HEALTH_URL" 2>/dev/null) == 200 ]] \
  || { echo "centrifugo did not answer $HEALTH_URL for $ARM (journalctl -u $UNIT)" >&2; exit 1; }
pid=$(systemctl show -p MainPID --value "$UNIT")
[[ $pid =~ ^[1-9][0-9]*$ ]] || { echo "$UNIT has no main process" >&2; exit 1; }
exe=$(readlink -f "/proc/$pid/exe")
[[ $exe == "$WANT" ]] || { echo "$UNIT runs $exe, not $WANT" >&2; exit 1; }
echo "$ARM serving: $exe sha256 $(sha256sum "$exe" | cut -d' ' -f1) ($("$exe" version 2>&1 | head -1))"
