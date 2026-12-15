#!/usr/bin/env bash
# Unit tests for manual-only updates (1.22.73): auto_updates= and
# SETUP_AUTO_UPDATES are refused, unattended-upgrades is switched off on
# every --basic and --optimize (never installed), no build refresh timer is
# written, and the one migration (auto_updates_retire_1_22_73) removes the
# 1.22.38-1.22.72 setup-build-refresh units and the AUTO_UPDATES host-file
# line: dry runs change nothing and a second run changes nothing.
# No root, no services and no system changes: systemctl, dpkg and apt are
# stubs; 20auto-upgrades, the units and the host tuning file live under /tmp.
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
# A runner that still exports the removed variable would fail every check.
unset SETUP_AUTO_UPDATES AUTO_UPDATES SETUP_TUNING_FILE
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
# MU1: the removed option and environment variable are refused early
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
  check "refuse: '$args' says removed in 1.22.73 and names --optimize" \
    bash -c '[[ $1 == *"was removed in 1.22.73"* && $1 == *"setup.sh --optimize"* ]]' _ "${r#*|}"
  check "refuse: '$args' is one line" one_line "${r#*|}"
done
for v in 0 1 off on ""; do
  rc=0; out=$( ( SETUP_AUTO_UPDATES=$v; export SETUP_AUTO_UPDATES; parse_args --optimize --dry-run; validate_all ) 2>&1 ) || rc=$?
  check "refuse: SETUP_AUTO_UPDATES='$v' fails" eq "$rc" 1
  check "refuse: SETUP_AUTO_UPDATES='$v' names the variable and the manual update" \
    bash -c '[[ $1 == *"SETUP_AUTO_UPDATES was removed in 1.22.73"* && $1 == *"setup.sh --optimize"* && $1 == *"unset it"* ]]' _ "$out"
  check "refuse: SETUP_AUTO_UPDATES='$v' is one line" one_line "$out"
done
rc=0; out=$( ( SETUP_AUTO_UPDATES=1; export SETUP_AUTO_UPDATES; parse_args --basic --dry-run; validate_all ) 2>&1 ) || rc=$?
check "refuse: SETUP_AUTO_UPDATES with --basic fails too" eq "$rc" 1
check "refuse: the refusals carry the migration tag" \
  bash -c 'grep -B1 "basic:auto_updates)" "$1/lib/cli.sh" | grep -q "MIGRATION 1.22.73" && grep -B3 "SETUP_AUTO_UPDATES+x" "$1/lib/validate.sh" | grep -q "MIGRATION 1.22.73"' _ "$ROOT"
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
# MU2: AUTO_UPDATES is no tuning key; an old line is read and reported by
# nobody but the migration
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
check "reset: the profile reset leaves the line for the migration (tagged)" \
  bash -c '[[ $1 == *"AUTO_UPDATES ]]"*"kept+="* ]] && grep -B3 "key == AUTO_UPDATES" "$2/lib/overrides.sh" | grep -q "MIGRATION 1.22.73"' _ "$(declare -f reset_operator_overrides)" "$ROOT"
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
# MU4: the 1.22.73 migration
# ---------------------------------------------------------------------------
export SETUP_TUNING_FILE=$TMP/setup-tuning
U=$NGINX_SYSTEMD_DIR
mu_old_host() { # [state lines...]: what 1.22.72 left behind
  mu_reset "$@"
  mkdir -p "$U/timers.target.wants" "$U/setup-build-refresh.service.d"
  printf '[Timer]\nOnCalendar=daily\n' > "$U/setup-build-refresh.timer"
  printf '[Service]\nExecStart=/bin/true\n' > "$U/setup-build-refresh.service"
  printf '[Service]\nNice=5\n' > "$U/setup-build-refresh.service.d/override.conf"
  ln -sfn "$U/setup-build-refresh.timer" "$U/timers.target.wants/setup-build-refresh.timer"
  printf '[Service]\n' > "$U/setup-build-cpu.service"
  printf 'PHP_PGO=0\nexport AUTO_UPDATES=1\nANUBIS=1\n  AUTO_UPDATES=0 # was on\n' > "$SETUP_TUNING_FILE"
}
mu_left() { # -> what of the old units is left
  local p l=""
  for p in setup-build-refresh.timer setup-build-refresh.service setup-build-refresh.service.d timers.target.wants/setup-build-refresh.timer; do
    if [[ -e $U/$p || -L $U/$p ]]; then l+="$p "; fi
  done
  printf '%s' "${l% }"
}

# Dry runs change nothing.
mu_old_host enabled:setup-build-refresh.timer active:setup-build-refresh.timer
before=$(cat "$SETUP_TUNING_FILE")
plan=$(auto_updates_retire_1_22_73 plan); rc=$?
check "plan: status 0" eq "$rc" 0
check "plan: names the units and the host-file line" \
  has "$plan" "automatic updates retired (1.22.73): would remove setup-build-refresh.timer/.service and the AUTO_UPDATES line of ${SETUP_TUNING_FILE}"
check "plan: one line" one_line "$plan"
check "plan: nothing removed, nothing called, nothing reported" \
  eq "$(mu_left)|$(cat "$SC_LOG")|$(cat "$NOTES")|$(cat "$SETUP_TUNING_FILE")" \
     "setup-build-refresh.timer setup-build-refresh.service setup-build-refresh.service.d timers.target.wants/setup-build-refresh.timer|||$before"
( DRY_RUN=1; auto_updates_retire_1_22_73 ) >/dev/null 2>&1; rc=$?
check "dry run: a run under --dry-run changes nothing either" \
  eq "$rc|$(mu_left)|$(cat "$SC_LOG")|$(cat "$NOTES")|$(cat "$SETUP_TUNING_FILE")" \
     "0|setup-build-refresh.timer setup-build-refresh.service setup-build-refresh.service.d timers.target.wants/setup-build-refresh.timer|||$before"
check "plan wiring: --basic and --optimize previews show it" \
  bash -c '[[ $1 == *"auto_updates_retire_1_22_73 plan"* && $2 == *"auto_updates_retire_1_22_73 plan"* ]]' _ "$(declare -f print_plan)" "$(declare -f optimize_plan)"

# The real run.
auto_updates_retire_1_22_73; rc=$?
check "run: status 0" eq "$rc" 0
check "run: the timer is disabled and stopped" grep -qx "disable --now setup-build-refresh.timer" "$SC_LOG"
check "run: both units, the drop-in and the wants link are removed" eq "$(mu_left)" ""
check "run: the CPU-change unit stays" test -f "$U/setup-build-cpu.service"
check "run: one daemon-reload" eq "$(grep -c '^daemon-reload$' "$SC_LOG")" 1
check "run: failed state reset for both units" grep -qx "reset-failed setup-build-refresh.timer setup-build-refresh.service" "$SC_LOG"
check "run: every AUTO_UPDATES line leaves the host file, the rest stays" eq "$(cat "$SETUP_TUNING_FILE")" $'PHP_PGO=0\nANUBIS=1'
check "run: one report line" \
  eq "$(cat "$NOTES")" "- Automatic updates retired (1.22.73): removed setup-build-refresh.timer/.service and the AUTO_UPDATES line of ${SETUP_TUNING_FILE}; update each server with setup.sh --optimize"
check "run: no write failure recorded" eq "$(write_fail_count)" 0
# Idempotent: the converted host changes and reports nothing.
ino=$(mu_inode "$SETUP_TUNING_FILE"); : > "$SC_LOG"; : > "$NOTES"
auto_updates_retire_1_22_73; rc=$?
check "again: status 0, no call, no report, the host file untouched" \
  eq "$rc|$(cat "$SC_LOG")|$(cat "$NOTES")|$(mu_inode "$SETUP_TUNING_FILE")" "0|||$ino"
check "again: the plan is empty" eq "$(auto_updates_retire_1_22_73 plan)" ""

# Only the host-file line left (units already gone): no systemd call.
mu_reset
printf 'AUTO_UPDATES=0\nPHP_PGO=1\n' > "$SETUP_TUNING_FILE"
auto_updates_retire_1_22_73
check "line only: removed without touching systemd" eq "$(cat "$SETUP_TUNING_FILE")|$(cat "$SC_LOG")" "PHP_PGO=1|"
check "line only: the report names only the line" \
  eq "$(cat "$NOTES")" "- Automatic updates retired (1.22.73): removed the AUTO_UPDATES line of ${SETUP_TUNING_FILE}; update each server with setup.sh --optimize"
# Units only (no host file at all).
mu_old_host
rm -f "$SETUP_TUNING_FILE"
auto_updates_retire_1_22_73
check "units only: removed, no host file created" eq "$(mu_left)|$([[ -e $SETUP_TUNING_FILE ]] && echo created)" "|"
# A refresh run already in progress is not killed.
mu_old_host enabled:setup-build-refresh.timer active:setup-build-refresh.service
auto_updates_retire_1_22_73
check "in progress: the running refresh is not stopped" bash -c '! grep -q "^stop .*setup-build-refresh.service" "$1"' _ "$SC_LOG"
check "in progress: ... and that is reported" grep -q "already in progress finishes on its own" "$NOTES"
check "in progress: the unit files are removed all the same" eq "$(mu_left)" ""
# A failed rewrite of the host file fails the step (write_failed path).
mu_reset
printf 'AUTO_UPDATES=1\n' > "$SETUP_TUNING_FILE"
rc=0; ( commit_if_changed() { return 2; }; auto_updates_retire_1_22_73 ) >/dev/null 2>&1 || rc=$?
check "write failure: status 1" eq "$rc" 1
check "write failure: warned, the line is still there for the next run" \
  bash -c 'grep -q "^WARN - Automatic updates retired (1.22.73): could not remove" "$1" && grep -qx "AUTO_UPDATES=1" "$2"' _ "$NOTES" "$SETUP_TUNING_FILE"
# Unit tests without SETUP_TUNING_FILE never look at the real host file.
mu_reset
check "test hook: without SETUP_TUNING_FILE the real host file is not read" \
  eq "$( unset SETUP_TUNING_FILE; auto_updates_retire_1_22_73 plan )" ""

# Wiring: one call site, reached by --basic and --optimize alike.
check "wiring: harden_system runs the migration and keeps its status" \
  has "$(declare -f harden_system)" "auto_updates_retire_1_22_73 || hrc=1"
check "wiring: harden_system and run_purge are its only callers in the run paths" \
  eq "$(grep -rn 'auto_updates_retire_1_22_73' "$ROOT"/lib "$ROOT"/setup.sh | grep -v 'plan)' | grep -vE ':[0-9]+:[[:space:]]*#' | grep -vE 'auto_updates_retire_1_22_73\(\) ' | wc -l | tr -d ' ')" 2
check "wiring: --purge runs the migration after its steps and counts it" \
  has "$(declare -f run_purge)" "auto_updates_retire_1_22_73 || rc=1"
check "wiring: every --purge step's failure is counted" \
  bash -c 'for s in basic nginx php mariadb valkey centrifugo elastic others; do [[ $1 == *"purge_$s || rc=1"* ]] || exit 1; done' _ "$(declare -f run_purge)"
check "wiring: --optimize runs harden_system (status counted)" has "$(declare -f run_optimize)" "harden_system 0 || rc=1"
check "wiring: --basic runs harden_system" has "$(declare -f main)" "harden_system 1 ||"
check "wiring: the function carries the removal tag" \
  bash -c 'grep -B30 "^auto_updates_retire_1_22_73()" "$1/lib/security.sh" | grep -q "^# MIGRATION 1.22.73 -> remove in 1.22.74 once every host ran --optimize on 1.22.73$"' _ "$ROOT"
unset SETUP_TUNING_FILE

# ---------------------------------------------------------------------------
# MU5: no automatic rebuild path is left
# ---------------------------------------------------------------------------
mu_reset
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
