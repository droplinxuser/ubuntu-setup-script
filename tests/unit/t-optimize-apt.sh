#!/usr/bin/env bash
# Unit tests for the 1.22.44 OS package step of every install (--basic) and
# of --optimize (system_packages_update install|optimize): apt-get update, upgrade, dist-upgrade,
# autoremove --purge, autoclean, clean and systemctl daemon-reload, in that
# order, before any source build; non-interactive with the shared APT_OPTS;
# needrestart suspended and nothing restarted (services on upgraded libraries
# and a pending reboot are only reported); a failed upgrade is repaired once
# and retried; SETUP_OPTIMIZE_APT=0 skips it.
# No root, no services and no system changes: apt-get, dpkg, needrestart and
# systemctl are stubs that log their arguments.
# Usage: bash tests/unit/t-optimize-apt.sh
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
TMP=$(mktemp -d /tmp/setup-test-optimize-apt.XXXXXX)
trap 'rm -rf "$TMP"' EXIT

export SETUP_TEST_SOURCE_ONLY=1
export SETUP_STATE_DIR="$TMP/state"
unset SETUP_OPTIMIZE_APT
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
  printf '::error file=tests/unit/t-optimize-apt.sh,title=optimize apt test failed::%s\n' "$*"
}
check() {
  local desc=$1
  shift
  if "$@"; then t_pass "$desc"; else t_fail "$desc"; fi
}
has() { [[ $1 == *"$2"* ]]; }
lacks() { [[ $1 != *"$2"* ]]; }

LOG=$TMP/calls.log
# run_step [MODE...]: system_packages_update ${MODE_ARG:-optimize} with stubs; prints "rc=N" and
# the report, and leaves every stub call in $LOG.
#   MODE fail-update   apt_update fails
#   MODE fail-upgrade  the first dist-upgrade fails (the retry succeeds)
#   MODE fail-always   every dist-upgrade fails
#   MODE outdated      needrestart lists two services and kernel status 3
run_step() (
  MODES=" $* "
  : > "$LOG"
  OPT_REPORT=()
  step() { :; }; info() { :; }; warn() { echo "WARN $*" >> "$LOG"; }
  apt_update() { echo "apt_update" >> "$LOG"; [[ $MODES != *" fail-update "* ]]; }
  apt_update_failure_hint() { printf 'hint'; }
  wait_for_systemd() { return 0; }
  restart_outdated_services() { echo "restart_outdated_services" >> "$LOG"; }
  die() { echo "DIE $*" >> "$LOG"; exit 1; }
  apt-get() {
    echo "apt-get NRS=${NEEDRESTART_SUSPEND:-} $*" >> "$LOG"
    case " $* " in
      *" -s dist-upgrade "*) printf 'Inst libc6 [2.43-2] (2.43-3 Ubuntu)\nInst openssl [3.5.1] (3.5.2 Ubuntu)\nConf libc6\n' ;;
      *" dist-upgrade "*)
        if [[ $MODES == *" fail-always "* ]]; then return 100; fi
        if [[ $MODES == *" fail-upgrade "* && ! -f $TMP/failed-once ]]; then : > "$TMP/failed-once"; return 100; fi ;;
    esac
    return 0
  }
  dpkg() { echo "dpkg $*" >> "$LOG"; }
  systemctl() { echo "systemctl $*" >> "$LOG"; }
  needrestart() {
    echo "needrestart NRS=${NEEDRESTART_SUSPEND-unset} $*" >> "$LOG"
    if [[ $MODES == *" outdated "* ]]; then
      printf 'NEEDRESTART-VER: 3.8\nNEEDRESTART-KSTA: 3\nNEEDRESTART-SVC: nginx.service\nNEEDRESTART-SVC: ssh.service\n'
    else
      printf 'NEEDRESTART-VER: 3.8\nNEEDRESTART-KSTA: 1\n'
    fi
  }
  rm -f "$TMP/failed-once"
  rc=0; system_packages_update ${MODE_ARG:-optimize} || rc=$?
  printf 'rc=%s\n' "$rc"
  printf '%s\n' "${OPT_REPORT[@]}"
)

# ---------------------------------------------------------------------------
# The normal run
# ---------------------------------------------------------------------------
out=$(run_step); calls=$(grep -vE '^(WARN|needrestart)' "$LOG" | grep -v -- ' -s dist-upgrade' | sed -E 's/ NRS=[^ ]*//; s/^apt-get (-o [^ ]+ )?([a-z-]+).*/apt-get \2/' | tr '\n' ',')
check "the steps run in the operator's order" \
  test "$calls" = "apt_update,apt-get upgrade,apt-get dist-upgrade,apt-get autoremove,apt-get autoclean,apt-get clean,systemctl daemon-reload,"
check "a normal run succeeds" has "$out" "rc=0"
check "upgrade, dist-upgrade and autoremove use the shared non-interactive APT_OPTS" \
  bash -c '(( $(grep -cE "apt-get NRS=1 (upgrade|dist-upgrade|autoremove --purge) -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold " "$1") == 3 ))' _ "$LOG"
check "autoremove purges (--purge)" grep -qE 'apt-get NRS=1 autoremove --purge -y' "$LOG"
check "needrestart is suspended for upgrade, dist-upgrade and autoremove" \
  bash -c '! grep -qE "apt-get NRS= (upgrade|dist-upgrade|autoremove) " "$1"' _ "$LOG"
check "needrestart is only asked to list (-b -r l), never to restart" \
  bash -c 'grep -q "^needrestart NRS=unset -b -r l$" "$1" && ! grep -qE "needrestart .*-r a" "$1"' _ "$LOG"
check "the report counts the packages due (simulated dist-upgrade)" has "$out" "2 package(s) installed or upgraded"
check "a normal run reports no reboot" lacks "$out" "Reboot needed"

# ---------------------------------------------------------------------------
# Reporting what still runs on old libraries
# ---------------------------------------------------------------------------
out=$(run_step outdated)
check "services on upgraded libraries are listed, not restarted" \
  has "$out" "Services still running an upgraded library (not restarted by this run): nginx.service ssh.service"
check "a pending kernel (KSTA 3) reports a reboot" has "$out" "**Reboot needed**"
check "no systemctl restart is issued" bash -c '! grep -q "^systemctl restart" "$1"' _ "$LOG"

# ---------------------------------------------------------------------------
# Failures
# ---------------------------------------------------------------------------
out=$(run_step fail-upgrade)
check "a failed upgrade repairs dpkg and retries" \
  bash -c 'grep -q "^dpkg --configure -a$" "$1" && grep -qE "apt-get NRS=1 -f install --no-remove" "$1" && (( $(grep -cE "apt-get NRS=1 dist-upgrade " "$1") == 2 ))' _ "$LOG"
check "... and succeeds when the retry does" has "$out" "rc=0"
out=$(run_step fail-always)
check "a failure that persists returns 1 and says FAILED" bash -c '[[ $1 == *rc=1* && $1 == *"**FAILED** apt-get"* ]]' _ "$out"
check "... and the clean-up still runs" grep -qE 'apt-get NRS=[^ ]* -o DPkg::Lock::Timeout=300 clean$' "$LOG"
out=$(run_step fail-update)
check "a failed apt-get update stops the step with FAILED" bash -c '[[ $1 == *rc=1* && $1 == *"**FAILED** apt-get update (hint)"* ]]' _ "$out"
check "... before anything is upgraded" bash -c '! grep -qE "apt-get NRS=1 (upgrade|dist-upgrade) " "$1"' _ "$LOG"

# ---------------------------------------------------------------------------
# The opt-out, the plan and the order inside --optimize
# ---------------------------------------------------------------------------
out=$(SETUP_OPTIMIZE_APT=0 run_step)
check "SETUP_OPTIMIZE_APT=0 skips the step" bash -c '[[ $1 == *rc=0* && $1 == *"Skipped for this run (SETUP_OPTIMIZE_APT=0)"* ]] && [[ ! -s $2 ]]' _ "$out" "$LOG"
plan=$(apt-get() { [[ " $* " == *" -s dist-upgrade "* ]] && printf 'Inst a\nInst b\nInst c\n'; }; system_packages_update_plan_text)
check "the dry run names the steps and the packages due" \
  bash -c '[[ $1 == *"autoremove --purge"* && $1 == *"3 package(s) due"* && $1 == *"not restarted"* ]]' _ "$plan"
check "the dry run says when the step is skipped" has "$(SETUP_OPTIMIZE_APT=0 system_packages_update_plan_text)" "skipped for this run"
check "optimize_plan prints the OS package line" \
  has "$(declare -f optimize_plan)" "system_packages_update_plan_text"
body=$(declare -f run_optimize)
check "--optimize upgrades the OS packages before detecting and building anything" \
  bash -c 'a=$(grep -n "system_packages_update" <<<"$1" | head -1 | cut -d: -f1); b=$(grep -n "detect_installed_services" <<<"$1" | head -1 | cut -d: -f1); [[ -n $a && -n $b ]] && (( a < b ))' _ "$body"
check "--optimize records a failed package step without aborting the tuning" has "$body" "system_packages_update optimize || rc=1"
check "SETUP_OPTIMIZE_APT is not dropped as a tuning variable" lacks "$(declare -f optimize_ignore_tuning_env)" "SETUP_OPTIMIZE_APT"
check "--help documents the step and SETUP_OPTIMIZE_APT=0" has "$(usage)" "SETUP_OPTIMIZE_APT=0 skips that step"

# ---------------------------------------------------------------------------
# Install mode (--basic, every install)
# ---------------------------------------------------------------------------
out=$(MODE_ARG=install run_step); calls=$(grep -vE '^(WARN|needrestart)' "$LOG" | grep -v -- ' -s dist-upgrade' | sed -E 's/ NRS=[^ ]*//; s/^apt-get (-o [^ ]+ )?([a-z-]+).*/apt-get \2/' | tr '\n' ',')
check "install: the same steps, then the outdated services are restarted" \
  test "$calls" = "apt_update,apt-get upgrade,apt-get dist-upgrade,apt-get autoremove,apt-get autoclean,apt-get clean,systemctl daemon-reload,restart_outdated_services,"
check "install: needrestart is not used for a report list" bash -c '! grep -q "^needrestart" "$1"' _ "$LOG"
out=$(MODE_ARG=install run_step fail-update)
check "install: a failed apt-get update stops the install" \
  bash -c '[[ $1 != *rc=0* ]] && grep -q "^DIE apt-get update failed: hint" "$2"' _ "$out" "$LOG"
out=$(MODE_ARG=install run_step fail-always)
check "install: a persistent upgrade failure warns and the install goes on" \
  bash -c '[[ $1 == *rc=0* ]] && grep -q "^WARN apt upgrade still failing; continuing with a partially upgraded system" "$2"' _ "$out" "$LOG"
out=$(SETUP_OPTIMIZE_APT=0 MODE_ARG=install run_step)
check "install: SETUP_OPTIMIZE_APT=0 does not skip an install" grep -q "^apt-get NRS=1 dist-upgrade " "$LOG"
check "--basic calls the install mode" has "$(declare -f install_basic)" "system_packages_update install"

printf '\nTOTAL: %d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
