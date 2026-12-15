#!/usr/bin/env bash
# Unit tests for manual-only updates (1.22.73): there is no automatic-updates
# option, unattended-upgrades is switched off on every --basic and --optimize
# (never installed), and no build refresh timer is written.
# No root, no services and no system changes: systemctl, dpkg and apt are
# stubs; 20auto-upgrades and the units live under /tmp.
# Usage: bash tests/unit/t-manual-updates.sh
# The suites assign globals the sourced helpers read; ShellCheck cannot
# follow that across the source boundary.  The stubs are called indirectly.
# shellcheck disable=SC2034,SC2317,SC2329
set -Eeuo pipefail

# tests/test-tuning.sh sources every unit file in a subshell after it has
# sourced setup.sh itself; setup.sh cannot be sourced twice, so run this
# file in a fresh shell instead.
if [[ -n ${SCRIPT_VERSION:-} ]]; then
  exec bash "${BASH_SOURCE[0]}"
fi

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
PASS=0
FAIL=0
TMP=$(mktemp -d /tmp/setup-test-manual-updates.XXXXXX)
trap 'rm -rf "$TMP"' EXIT

export SETUP_TEST_SOURCE_ONLY=1
export SETUP_STATE_DIR="$TMP/state"
unset AUTO_UPDATES SETUP_TUNING_FILE
export APT_AUTO_UPGRADES_FILE="$TMP/apt/20auto-upgrades"
export NGINX_SYSTEMD_DIR="$TMP/units"
# validate_all runs in full below; the CI runner is no setup.sh 1.21 host.
export SETUP_LEGACY_121_CHECK=0
# shellcheck disable=SC1090,SC1091
source "$ROOT/setup.sh"
trap - ERR
trap 'rm -rf "$TMP"' EXIT
set +e
mkdir -p "$SETUP_STATE_DIR"

t_pass() { PASS=$((PASS + 1)); printf 'PASS  %s\n' "$*"; }
t_fail() {
  FAIL=$((FAIL + 1))
  printf 'FAIL  %s\n' "$*"
  printf '::error file=tests/unit/t-manual-updates.sh,title=manual-updates test failed::%s\n' "$*"
}
check() {
  local desc=$1
  shift
  if "$@"; then t_pass "$desc"; else t_fail "$desc"; fi
}
has() { [[ $1 == *"$2"* ]]; }
lacks() { [[ $1 != *"$2"* ]]; }
eq() { [[ $1 == "$2" ]]; }
one_line() { [[ -n $1 && $1 != *$'\n'* ]]; }

OFF_TEXT=$'APT::Periodic::Update-Package-Lists "0";\nAPT::Periodic::Unattended-Upgrade "0";\nAPT::Periodic::AutocleanInterval "7";'
ON_TEXT=$'APT::Periodic::Update-Package-Lists "1";\nAPT::Periodic::Unattended-Upgrade "1";\nAPT::Periodic::AutocleanInterval "7";'
OFF_LINE="- OS updates: manual (unattended-upgrades off; update each server with setup.sh --optimize)"

# ---------------------------------------------------------------------------
# MU1: there is no automatic-updates option
# ---------------------------------------------------------------------------
refused() { # args... -> "rc|message"
  local rc=0 out
  out=$( ( parse_args "$@" && validate_all ) 2>&1 ) || rc=$?
  printf '%s|%s' "$rc" "$out"
}
for args in "--basic auto_updates=on" "--basic host=x.example auto_updates=off" "--optimize auto_updates=on" \
            "--optimize auto_updates=" "--optimize --dry-run auto_updates=off" "--optimize ext=imagick auto_updates=yes"; do
  # shellcheck disable=SC2086 # the words are the arguments
  r=$(refused $args)
  check "refuse: '$args' fails" eq "${r%%|*}" 1
done
check "--help no longer documents an automatic-updates option" lacks "$(usage)" "auto_updates"
# 1.22.52: anubis= and ext= after --dry-run too; --purge refuses install options.
loose() { ( parse_args "$@" >/dev/null 2>&1 || exit 9; printf '%s|%s' "${ANUBIS_CLI:--}" "${OPT[php.ext]:--}" ); }
check "cli: --optimize --dry-run anubis=on is accepted" eq "$(loose --optimize --dry-run anubis=on)" "on|-"
check "cli: --optimize --dry-run ext=imagick is accepted" eq "$(loose --optimize --dry-run ext=imagick)" "-|imagick"
rc=0; out=$( ( parse_args --dry-run anubis=on; validate_all ) 2>&1 ) || rc=$?
check "cli: anubis= without --nginx or --optimize is refused" eq "$rc:$(has "$out" "anubis= is only valid with --nginx or --optimize" && echo y)" "1:y"
rc=0; out=$( ( parse_args --dry-run ext=imagick; validate_all ) 2>&1 ) || rc=$?
check "cli: ext= without --php or --optimize is refused" eq "$rc:$(has "$out" "ext= is only valid with --php or --optimize" && echo y)" "1:y"
rc=0; out=$( ( parse_args --dry-run --purge --mariadb user=demo pass=x; validate_all ) 2>&1 ) || rc=$?
check "purge: an install option is refused" eq "$rc:$(has "$out" "--purge --mariadb " && has "$out" "= is not a purge option" && echo y)" "1:y"

# ---------------------------------------------------------------------------
# MU2: AUTO_UPDATES is no tuning key
# ---------------------------------------------------------------------------
check "keys: AUTO_UPDATES is not a kept pin" lacks " ${RESET_KEEP_PINS[*]} " " AUTO_UPDATES "
check "keys: AUTO_UPDATES is not read from the host file" lacks "$SETUP_TUNING_KEYS" " AUTO_UPDATES "
TF=$TMP/tuning-load
pwned=$TMP/pwned
printf 'PHP_PGO=0\nAUTO_UPDATES=1\nexport AUTO_UPDATES="$(touch %s)"\n' "$pwned" > "$TF"
out=$( SETUP_TUNING_REFUSED=""; unset AUTO_UPDATES PHP_PGO; setup_tuning_load "$TF"
       printf '%s|%s|%s' "${SETUP_TUNING_REFUSED:--}" "${AUTO_UPDATES-unset}" "${PHP_PGO-unset}" )
check "load: an old AUTO_UPDATES line is skipped without a warning (nothing refused, nothing set)" eq "$out" "-|unset|0"
check "load: ... and never run" test ! -e "$pwned"
check "reset: no SETUP_ tuning variable of the old knob is listed" lacks "$(declare -f optimize_ignore_tuning_env)" "AUTO_UPDATES"

# ---------------------------------------------------------------------------
# MU3: unattended-upgrades is always switched off, never installed
# ---------------------------------------------------------------------------
# systemctl stub: SC_STATE holds "enabled:UNIT" / "active:UNIT" lines;
# enable/disable/stop/daemon-reload/reset-failed are logged to SC_LOG.
SC_STATE=$TMP/sc-state
SC_LOG=$TMP/sc-log
systemctl() {
  local a=$1 now=0 u
  shift
  case $a in
    is-enabled|is-active)
      [[ $1 == --quiet ]] && shift
      grep -qx "${a#is-}:$1" "$SC_STATE" 2>/dev/null ;;
    enable|disable)
      [[ $1 == --now ]] && { now=1; shift; }
      u=$1
      printf '%s%s %s\n' "$a" "$( (( now )) && printf ' --now')" "$u" >> "$SC_LOG"
      grep -vx -e "enabled:$u" -e "active:$u" "$SC_STATE" > "$SC_STATE.t" 2>/dev/null || true
      mv -f "$SC_STATE.t" "$SC_STATE"
      if [[ $a == enable ]]; then
        printf 'enabled:%s\n' "$u" >> "$SC_STATE"
        (( now )) && printf 'active:%s\n' "$u" >> "$SC_STATE"
      fi
      return 0 ;;
    stop|reset-failed) printf '%s %s\n' "$a" "$*" >> "$SC_LOG" ;;
    daemon-reload) printf 'daemon-reload\n' >> "$SC_LOG" ;;
    *) return 0 ;;
  esac
}
T_PKG=1
pkg_ok() { [[ $1 == unattended-upgrades && $T_PKG == 1 ]]; }
apt_install() { printf 'apt_install %s\n' "$*" >> "$SC_LOG"; }
NOTES=$TMP/notes
harden_note() { printf '%s\n' "$*" >> "$NOTES"; }
harden_warn() { printf 'WARN %s\n' "$*" >> "$NOTES"; }

mu_reset() { # initial unit state lines...
  rm -rf "$TMP/apt" "$SETUP_STATE_DIR" "$NGINX_SYSTEMD_DIR"
  mkdir -p "$TMP/apt" "$SETUP_STATE_DIR" "$NGINX_SYSTEMD_DIR"
  : > "$SC_LOG"; : > "$NOTES"
  printf '%s\n' "$@" > "$SC_STATE"
  # Ubuntu's shipped file: both updaters on.
  printf '%s\n' "$ON_TEXT" > "$APT_AUTO_UPGRADES_FILE"
  T_PKG=1
}
mu_inode() { ls -i "$1" | awk '{print $1}'; }

# An Ubuntu image: the unit enabled and running.
mu_reset enabled:unattended-upgrades active:unattended-upgrades
apt_auto_upgrades_off
check "off: 20auto-upgrades says Update-Package-Lists 0 / Unattended-Upgrade 0" eq "$(cat "$APT_AUTO_UPGRADES_FILE")" "$OFF_TEXT"
check "off: unattended-upgrades is disabled and stopped" grep -qx "disable --now unattended-upgrades" "$SC_LOG"
check "off: nothing is enabled and no package is installed" bash -c '! grep -qE "^(enable|apt_install)" "$1"' _ "$SC_LOG"
check "off: the original file is recorded for --purge basic" grep -qx present "$BACKUP_DIR/apt-20auto-upgrades.recorded"
check "off: the recorded original is Ubuntu's file" eq "$(cat "$BACKUP_DIR/apt-20auto-upgrades")" "$ON_TEXT"
check "off: the unit was enabled before setup.sh (was-enabled marker)" test -f "$SETUP_STATE_DIR/unattended-upgrades-was-enabled"
check "off: the report line" grep -qxF -- "$OFF_LINE" "$NOTES"
# Idempotence: a second run rewrites nothing and touches no unit.
ino=$(mu_inode "$APT_AUTO_UPGRADES_FILE"); : > "$SC_LOG"; : > "$NOTES"
apt_auto_upgrades_off
check "off again: 20auto-upgrades is not rewritten" eq "$(mu_inode "$APT_AUTO_UPGRADES_FILE")" "$ino"
check "off again: no unit is touched" test ! -s "$SC_LOG"
check "off again: the same report line" grep -qxF -- "$OFF_LINE" "$NOTES"
# Without the package the disabled file is still written (apt-daily reads it).
mu_reset
T_PKG=0
apt_auto_upgrades_off
check "off without the package: the disabled file is written" eq "$(cat "$APT_AUTO_UPGRADES_FILE")" "$OFF_TEXT"
check "off without the package: nothing installed, no unit touched, no warning" \
  bash -c '[[ ! -s $1 ]] && ! grep -q "^WARN" "$2"' _ "$SC_LOG" "$NOTES"
check "setup.sh never installs unattended-upgrades" \
  bash -c '! grep -rnE "apt_install[^#]*unattended-upgrades" "$1"/lib "$1"/setup.sh' _ "$ROOT"
check "harden_system switches it off on every run" has "$(declare -f harden_system)" "apt_auto_upgrades_off"
check "plan text: manual updates" has "$(apt_updates_plan_text)" "updates are manual: setup.sh --optimize"
check "plan text: never names the removed --others package" lacks "$(apt_updates_plan_text)" "unattended"
check "--optimize plan shows it" has "$(declare -f optimize_plan)" "apt_updates_plan_text"
check "--basic plan shows it" has "$(declare -f print_plan)" "apt_updates_plan_text"

# --purge basic: back to the state before setup.sh.
check "--purge basic restores through apt_auto_upgrades_purge_restore" \
  has "$(declare -f purge_basic)" "apt_auto_upgrades_purge_restore"
mu_reset enabled:unattended-upgrades active:unattended-upgrades
apt_auto_upgrades_off
: > "$SC_LOG"
apt_auto_upgrades_purge_restore >/dev/null 2>&1
check "purge: a unit enabled before setup.sh is enabled again" eq "$(cat "$SC_LOG")" "enable --now unattended-upgrades"
check "purge: the original 20auto-upgrades is back" eq "$(cat "$APT_AUTO_UPGRADES_FILE")" "$ON_TEXT"
# Enabled by an older setup.sh (the 1.22.38-1.22.72 opt-in left this marker).
mu_reset enabled:unattended-upgrades active:unattended-upgrades
touch "$SETUP_STATE_DIR/unattended-upgrades-enabled"
apt_auto_upgrades_purge_restore >/dev/null 2>&1
check "purge: a unit an older setup.sh enabled is disabled" eq "$(cat "$SC_LOG")" "disable --now unattended-upgrades"
mu_reset
apt_auto_upgrades_purge_restore >/dev/null 2>&1
check "purge: a unit that was never enabled is not touched" test ! -s "$SC_LOG"

# ---------------------------------------------------------------------------
# MU4: wiring
# ---------------------------------------------------------------------------
check "wiring: every --purge step's failure is counted" \
  bash -c 'for s in basic nginx php mariadb valkey centrifugo elastic others; do [[ $1 == *"purge_$s || rc=1"* ]] || exit 1; done' _ "$(declare -f run_purge)"
check "wiring: --optimize runs harden_system (status counted)" has "$(declare -f run_optimize)" "harden_system 0 || rc=1"
check "wiring: --basic runs harden_system" has "$(declare -f main)" "harden_system 1 ||"

# ---------------------------------------------------------------------------
# MU5: no automatic rebuild path is left
# ---------------------------------------------------------------------------
mu_reset
U=$NGINX_SYSTEMD_DIR
SETUP_BUILD_CPU_UNIT=$U/setup-build-cpu.service
setup_build_install_shared_units
check "units: only the CPU-change unit is written" eq "$(ls "$U" | tr '\n' ' ')" "setup-build-cpu.service "
check "units: nothing is enabled" bash -c '! grep -q "^enable" "$1"' _ "$SC_LOG"
check "units: the refresh unit texts are gone" \
  test -z "$(declare -F setup_build_refresh_unit_text setup_build_refresh_timer_text)"
out=$(bash -c '. "$1/tools/build-common.sh"; declare -F build_chain_refresh build_chain_recover build_auto_updates refresh_backoff_wait refresh_backoff_ok' _ "$ROOT" 2>/dev/null)
check "build-common: the refresh chain, its recovery and backoff are gone" eq "$out" ""
out=$(bash -c '. "$1/tools/build-common.sh"; declare -F build_tuning_word build_tuning_value build_chain_cpu' _ "$ROOT" 2>/dev/null | tr '\n' ' ')
check "build-common: the tuning reader and the CPU chain stay" eq "$out" "build_tuning_word build_tuning_value build_chain_cpu "
rc=0; out=$(bash "$ROOT/tools/build-common.sh" chain refresh 2>&1) || rc=$?
check "build-common: 'chain refresh' is no longer a command" bash -c '[[ $1 != 0 && $2 == *"usage:"*"chain cpu"* ]]' _ "$rc" "$out"
for t in nginx php valkey centrifugo anubis; do
  check "$t-build.sh: no refresh subcommand" bash -c '! grep -qE "^[[:space:]]+refresh\)" "$1"' _ "$ROOT/tools/$t-build.sh"
done
for t in nginx php valkey; do
  check "$t-build.sh: retune stays a command" grep -qE '^[[:space:]]+retune\)' "$ROOT/tools/$t-build.sh"
done

printf '\nTOTAL: %d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
