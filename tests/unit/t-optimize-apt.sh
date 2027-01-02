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
# The host's own reboot flag must not decide the "no reboot" checks.
export SETUP_REBOOT_REQUIRED_FILE="$TMP/reboot-required"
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
  apt_mirror_failover() { echo "apt_mirror_failover" >> "$LOG"; }
  configure_needrestart_ignore() { echo "configure_needrestart_ignore" >> "$LOG"; }
  restart_outdated_services() { echo "restart_outdated_services" >> "$LOG"; }
  host_serves_traffic() { [[ $MODES == *" live "* ]]; }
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
  # MariaDB counts as running only with the "db" mode (1.22.86).
  systemctl() {
    if [[ $1 == is-active ]]; then [[ $MODES == *" db "* ]]; return; fi
    echo "systemctl $*" >> "$LOG"
  }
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
  test "$calls" = "apt_mirror_failover,configure_needrestart_ignore,apt_update,apt-get upgrade,apt-get dist-upgrade,apt-get autoremove,apt-get autoclean,apt-get clean,systemctl daemon-reload,"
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
check "SETUP_OPTIMIZE_APT=0 skips the upgrade (the failover and the needrestart drop-in are still applied)" bash -c '[[ $1 == *rc=0* && $1 == *"Skipped for this run (SETUP_OPTIMIZE_APT=0)"* ]] && [[ $(tr "\n" , < "$2") == apt_mirror_failover,configure_needrestart_ignore, ]]' _ "$out" "$LOG"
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
  test "$calls" = "apt_mirror_failover,configure_needrestart_ignore,apt_update,apt-get upgrade,apt-get dist-upgrade,apt-get autoremove,apt-get autoclean,apt-get clean,systemctl daemon-reload,restart_outdated_services,"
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
# 1.22.52: a --basic re-run on a host that already serves (nginx, PHP-FPM,
# MariaDB... active) lists the outdated services like --optimize and restarts
# none of them.
out=$(MODE_ARG=install run_step live outdated)
check "install on a live host: no automatic restart of outdated services" \
  bash -c '! grep -q "^restart_outdated_services$" "$1"' _ "$LOG"
check "install on a live host: needrestart only lists (-b -r l)" grep -q '^needrestart NRS=unset -b -r l$' "$LOG"
check "install on a live host: the outdated services are reported" has "$out" "not restarted by this run): nginx.service ssh.service"
# The closing --optimize pass of --domain / --centrifugo upgrades nothing.
out=$(OPT_CLOSING_PASS=1 run_step)
check "closing pass: the OS upgrade is skipped and says so" \
  bash -c '[[ $1 == *rc=0* && $1 == *"Skipped in the closing pass"* ]] && ! grep -q "dist-upgrade -" "$2"' _ "$out" "$LOG"
check "closing pass: run_post_domain_optimize sets OPT_CLOSING_PASS" has "$(declare -f run_post_domain_optimize)" "OPT_CLOSING_PASS=1"

# ---------------------------------------------------------------------------
# MariaDB packages restart the server: they upgrade on their own, with the web
# tier paused (1.22.86)
# ---------------------------------------------------------------------------
SIM_MDB='Inst libc6 [2.43-2] (2.43-3 Ubuntu)
Inst mariadb-common [1:11.8.6-5] (1:11.8.8-0 Ubuntu) []
Inst mariadb-server [1:11.8.6-5] (1:11.8.8-0 Ubuntu)
Inst mysql-common [5.8] (5.9 Ubuntu)
Inst galera-4 [26.4.1] (26.4.2 Ubuntu)
Inst mariadb-plugin-new (1:11.8.8-0 Ubuntu)
Inst php-mysql-common-x [1] (2 Ubuntu)
Conf mariadb-server (1:11.8.8-0 Ubuntu)'
check "mariadb_packages_due: every installed package that can restart MariaDB, and nothing else" \
  test "$(mariadb_packages_due <<<"$SIM_MDB" | tr '\n' ' ')" = "mariadb-common mariadb-server mysql-common galera-4 "
# mdb_step [MODE...]: the whole package step with MariaDB packages due.
#   db           MariaDB is active        noweb         nothing to pause
#   fail-dl      the download fails       fail-once     the first upgrade fails
#   fail-mdb     every upgrade fails      dead          no answer afterwards
#   nologin      root cannot query it     fail-resume   the web tier stays down
mdb_step() (
  MODES=" $* "
  : > "$LOG"; rm -f "$TMP/upgraded" "$TMP/failed-once"
  OPT_REPORT=() OPT_CUTOVER=0
  step() { :; }; info() { :; }; warn() { echo "WARN $*" >> "$LOG"; }
  sleep() { :; }
  apt_update() { :; }; apt_mirror_failover() { :; }; configure_needrestart_ignore() { :; }
  wait_for_systemd() { :; }; host_serves_traffic() { :; }; needrestart() { :; }
  systemctl() {
    if [[ $1 == is-active ]]; then [[ $MODES == *" db "* ]]; return; fi
    echo "systemctl $*" >> "$LOG"
  }
  dpkg() { echo "dpkg $*" >> "$LOG"; }
  apt-mark() { echo "apt-mark $*" >> "$LOG"; if [[ $1 == showauto ]]; then printf 'mysql-common\ngalera-4\n'; fi; }
  mariadb_wait_ready() {
    echo "wait $1" >> "$LOG"
    [[ $MODES != *" nologin "* ]] || return 1
    [[ ! -f $TMP/upgraded || $MODES != *" dead "* ]]
  }
  opt_pause_web_frontends() {
    echo PAUSE >> "$LOG"
    OPT_WEB_PAUSED_NGINX=1 OPT_WEB_PAUSED_PHP=(php8.5-fpm)
    if [[ $MODES == *" noweb "* ]]; then OPT_WEB_PAUSED_NGINX=0 OPT_WEB_PAUSED_PHP=(); fi
  }
  opt_resume_web_frontends() { echo RESUME >> "$LOG"; [[ $MODES != *" fail-resume "* ]]; }
  apt-get() {
    case " $* " in
      *" -s dist-upgrade "*) printf '%s\n' "$SIM_MDB"; return 0 ;;
      *" --download-only "*) echo "download NRS=${NEEDRESTART_SUSPEND:-}" >> "$LOG"; [[ $MODES != *" fail-dl "* ]]; return ;;
      *" --only-upgrade "*)
        echo "mariadb-upgrade NRS=${NEEDRESTART_SUSPEND:-} ${*: -4}" >> "$LOG"
        if [[ $MODES == *" fail-mdb "* ]]; then return 100; fi
        if [[ $MODES == *" fail-once "* && ! -f $TMP/failed-once ]]; then : > "$TMP/failed-once"; return 100; fi
        : > "$TMP/upgraded"; return 0 ;;
    esac
    echo "apt-get $1" >> "$LOG"
  }
  rc=0; system_packages_update ${MODE_ARG:-optimize} || rc=$?
  printf 'rc=%s\n' "$rc"
  printf '%s\n' "${OPT_REPORT[@]}"
)
# The calls that matter, in order, on one line.
mdb_calls() { grep -E '^(download|PAUSE|RESUME|mariadb-upgrade|wait|apt-get (upgrade|dist-upgrade|autoremove))' "$LOG" | sed -E 's/ NRS=.*//' | tr '\n' ','; }

out=$(mdb_step db)
check "mariadb due: download, pause, upgrade, wait for the server, resume, then everything else" \
  test "$(mdb_calls)" = "download,wait 1,PAUSE,mariadb-upgrade,wait 300,RESUME,apt-get upgrade,apt-get dist-upgrade,apt-get autoremove,"
check "mariadb due: exactly the due MariaDB packages, needrestart suspended" \
  grep -qx 'mariadb-upgrade NRS=1 mariadb-common mariadb-server mysql-common galera-4' "$LOG"
check "mariadb due: dependencies stay marked as automatic" grep -qx 'apt-mark auto mysql-common galera-4' "$LOG"
check "mariadb due: the report names the packages and the pause" \
  bash -c '[[ $1 == *rc=0* && $1 == *"MariaDB packages upgraded (mariadb-common mariadb-server mysql-common galera-4); PHP-FPM and nginx were paused for "* ]]' _ "$out"
out=$(mdb_step)
check "mariadb not running: nothing is paused, the normal upgrade runs" \
  test "$(mdb_calls)" = "apt-get upgrade,apt-get dist-upgrade,apt-get autoremove,"
out=$(mdb_step db noweb)
check "database-only host: upgraded, and the report says there was no web tier to pause" has "$out" "no web tier to pause"
out=$(mdb_step db fail-dl)
check "a failed download never pauses the sites and upgrades nothing" test "$(mdb_calls)" = "download,"
check "... and the run reports it" bash -c '[[ $1 == *rc=1* && $1 == *"download failed"* ]]' _ "$out"
out=$(mdb_step db fail-once)
check "a failed upgrade is repaired and retried before the sites resume" \
  bash -c '[[ $1 == *rc=0* ]] && [[ $2 == "download,wait 1,PAUSE,mariadb-upgrade,mariadb-upgrade,wait 300,RESUME,apt-get upgrade,"* ]] && grep -qx "dpkg --configure -a" "$3"' _ "$out" "$(mdb_calls)" "$LOG"
out=$(mdb_step db fail-mdb)
check "an upgrade that keeps failing resumes the sites and leaves MariaDB alone" \
  test "$(mdb_calls)" = "download,wait 1,PAUSE,mariadb-upgrade,mariadb-upgrade,wait 300,RESUME,"
check "... and the run fails and says what was skipped" \
  bash -c '[[ $1 == *rc=1* && $1 == *"other upgrades were skipped"* ]]' _ "$out"
out=$(mdb_step db dead)
check "a server that does not come back: the sites resume and the run fails" \
  bash -c '[[ $1 == *rc=1* && $1 == *"does not answer after its package upgrade"* && $2 == *RESUME,* ]]' _ "$out" "$(mdb_calls)"
out=$(mdb_step db nologin)
check "a server root cannot query is not waited for with the sites down" \
  bash -c '[[ $1 == *rc=0* && $2 != *"wait 300"* ]]' _ "$out" "$(mdb_calls)"
out=$(mdb_step db fail-resume)
check "a web tier that does not resume fails the run" bash -c '[[ $1 == *rc=1* && $1 == *"FAILED** to resume"* ]]' _ "$out"
out=$(MODE_ARG=install mdb_step db)
check "--basic on a live host pauses the sites the same way" has "$(mdb_calls)" "PAUSE,mariadb-upgrade,wait 300,RESUME,"
# 1.22.106: the PHP allowance is read while the workers are warm, for the plan.
warm_step() { # MODE... -> OPT_PHP_WARM_MB after the step
  ( php_worker_allowance_mb() { if grep -q PAUSE "$LOG"; then printf 64; else printf 150; fi; }
    opt_warm_out() { printf '%s' "${OPT_PHP_WARM_MB:-unset}" > "$TMP/warm"; }
    eval "$(declare -f mdb_step | sed 's/printf .rc=%s.n. "$rc"/opt_warm_out/')"
    OPT_PHP_WARM_MB=0; mdb_step "$@" >/dev/null; cat "$TMP/warm" )
}
check "warm PHP: measured before the pause of a MariaDB upgrade" test "$(warm_step db)" = 150
check "warm PHP: no value when PHP-FPM was not restarted" test "$(warm_step db noweb),$(warm_step),$(warm_step db fail-dl)" = 0,0,0
plan=$(systemctl() { :; }; apt-get() { printf '%s\n' "$SIM_MDB"; }; system_packages_update_plan_text)
check "the dry run announces the pause" has "$plan" "PHP-FPM and nginx pause while they upgrade"
plan=$(systemctl() { return 1; }; apt-get() { printf '%s\n' "$SIM_MDB"; }; system_packages_update_plan_text)
check "... only where MariaDB runs" lacks "$plan" "pause while"

# No apt call of a run may restart services through needrestart (1.22.86).
check "setup.sh suspends needrestart for the whole run" test "$NEEDRESTART_SUSPEND $NEEDRESTART_MODE" = "1 l"
check "the suspension reaches child processes" test "$(bash -c 'echo "$NEEDRESTART_SUSPEND"')" = 1
: > "$LOG"
( wait_for_systemd() { :; }; needrestart() { echo "NRS=${NEEDRESTART_SUSPEND-unset} MODE=$NEEDRESTART_MODE $*" >> "$LOG"; }
  restart_outdated_services )
check "a fresh install still restarts outdated services on purpose" grep -qx 'NRS=unset MODE=a -r a -q' "$LOG"
check "... and the suspension is back afterwards" test "$NEEDRESTART_SUSPEND" = 1

# ---------------------------------------------------------------------------
# apt mirror failover (the real code on temp copies of both source formats)
# ---------------------------------------------------------------------------
MF=$TMP/mf; mkdir -p "$MF"
mf_reset() {
  rm -rf "${MF:?}"/* "${BACKUP_DIR:?}"/apt-*
  cat > "$MF/ubuntu.sources" <<'SRC'
Types: deb
URIs: http://cloud-mirror.example.org/ubuntu/
Suites: resolute resolute-updates resolute-backports
Components: main universe restricted multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg

Types: deb
URIs: http://security.ubuntu.com/ubuntu
Suites: resolute-security
Components: main universe restricted multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
SRC
  printf '# provider mirror\ndeb [arch=amd64] http://mirror.example.net/ubuntu jammy main\ndeb http://mirror.example.net/ubuntu jammy-security main\n' > "$MF/sources.list"
}
# mf_run [x86_64|aarch64] [ok|reject]: apt_mirror_failover on the fixtures.
mf_run() (
  APT_MIRROR_SOURCES="$MF/ubuntu.sources $MF/sources.list"
  APT_MIRROR_ARCHIVE_LIST=$MF/setup-mirrors-archive.list
  APT_MIRROR_SECURITY_LIST=$MF/setup-mirrors-security.list
  m=${1:-x86_64} verdict=${2:-ok}
  uname() { printf '%s\n' "$m"; }
  apt-cache() { [[ $verdict == ok ]] || { echo "E: Malformed entry 1 in sources file" >&2; return 100; }; }
  info() { :; }; warn() { echo "WARN $*"; }
  OPT_REPORT=()
  apt_mirror_failover
  printf '%s\n' "${OPT_REPORT[@]}"
)
mf_reset; out=$(mf_run)
check "failover: ubuntu.sources points the archive entry at the archive list" \
  grep -qx "URIs: mirror+file:$MF/setup-mirrors-archive.list" "$MF/ubuntu.sources"
check "failover: ... and the -security entry at the security list" \
  grep -qx "URIs: mirror+file:$MF/setup-mirrors-security.list" "$MF/ubuntu.sources"
check "failover: Suites, Components and Signed-By are kept" \
  bash -c '(( $(grep -c "^Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg$" "$1") == 2 )) && grep -qx "Suites: resolute-security" "$1"' _ "$MF/ubuntu.sources"
check "failover: a one-line sources.list keeps its options and comments" \
  bash -c 'grep -qx "deb \[arch=amd64\] mirror+file:$2/setup-mirrors-archive.list jammy main" "$1" && grep -qx "deb mirror+file:$2/setup-mirrors-security.list jammy-security main" "$1" && grep -qx "# provider mirror" "$1"' _ "$MF/sources.list" "$MF"
check "failover: the archive list has the configured mirrors first, then the fallbacks in order" \
  test "$(grep -v '^#' "$MF/setup-mirrors-archive.list" | tr '\t' ' ' | tr '\n' ,)" = "http://cloud-mirror.example.org/ubuntu/ priority:1,http://mirror.example.net/ubuntu/ priority:1,http://archive.ubuntu.com/ubuntu/ priority:2,http://mirrors.edge.kernel.org/ubuntu/ priority:3,"
check "failover: the security list has the configured security hosts first" \
  test "$(grep -v '^#' "$MF/setup-mirrors-security.list" | tr '\t' ' ' | head -n 2 | tr '\n' ,)" = "http://security.ubuntu.com/ubuntu/ priority:1,http://mirror.example.net/ubuntu/ priority:1,"
check "failover: the original sources are recorded for --purge basic" \
  bash -c 'grep -q "^URIs: http://cloud-mirror.example.org/ubuntu/$" "$1/apt-ubuntu.sources" && [[ $(cat "$1/apt-ubuntu.sources.recorded") == present ]]' _ "$BACKUP_DIR"
check "failover: the report says so" has "$out" "apt mirror failover: configured mirror first"
cp "$MF/ubuntu.sources" "$MF/u1"; cp "$MF/setup-mirrors-archive.list" "$MF/a1"
mf_run >/dev/null
check "failover: a second run changes nothing (the configured mirror comes from the record)" \
  bash -c 'cmp -s "$1/u1" "$1/ubuntu.sources" && cmp -s "$1/a1" "$1/setup-mirrors-archive.list"' _ "$MF"
sed -i 's#^URIs: mirror+file:.*setup-mirrors-archive.list$#URIs: http://de.archive.ubuntu.com/ubuntu/#' "$MF/ubuntu.sources"
sed -i 's#^URIs: mirror+file:.*setup-mirrors-security.list$#URIs: http://security.ubuntu.com/ubuntu/#' "$MF/ubuntu.sources"
mf_run >/dev/null
check "failover: a file the operator replaced becomes the new original" \
  bash -c 'grep -q "^http://de.archive.ubuntu.com/ubuntu/	priority:1$" "$1/setup-mirrors-archive.list" && grep -q "^URIs: http://de.archive.ubuntu.com/ubuntu/$" "$2/apt-ubuntu.sources"' _ "$MF" "$BACKUP_DIR"
# 1.22.57: an operator's edit after the conversion survives the next run.
mf_reset; mf_run >/dev/null
sed -i 's/^Components: main universe restricted multiverse$/Components: main universe restricted multiverse partner/' "$MF/ubuntu.sources"
printf '\nTypes: deb-src\nURIs: http://cloud-mirror.example.org/ubuntu/\nSuites: resolute\nComponents: main\nSigned-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg\n' >> "$MF/ubuntu.sources"
mf_run >/dev/null
check "failover: a component added after the conversion is kept (the live file is rewritten, not the original)" \
  bash -c '(( $(grep -c " partner$" "$1") == 2 ))' _ "$MF/ubuntu.sources"
check "failover: a stanza added after the conversion is converted too" \
  bash -c '[[ $(grep -A1 "^Types: deb-src$" "$1" | tail -n 1) == "URIs: mirror+file:$2/setup-mirrors-archive.list" ]]' _ "$MF/ubuntu.sources" "$MF"
check "failover: ... and no http URI is left in it" bash -c '! grep -q "^URIs: http" "$1"' _ "$MF/ubuntu.sources"
cp "$MF/ubuntu.sources" "$MF/u2"; mf_run >/dev/null
check "failover: the run after an edit changes nothing more" cmp -s "$MF/u2" "$MF/ubuntu.sources"
# Third-party lines in the distribution files are not Ubuntu mirrors.
mf_reset
cat >> "$MF/sources.list" <<'SRC'
deb http://ppa.launchpadcontent.net/ondrej/php/ubuntu jammy main
deb [signed-by=/etc/apt/keyrings/vendor.gpg] https://download.vendor.example/linux/ubuntu jammy stable
deb [arch=amd64 signed-by=/usr/share/keyrings/ubuntu-archive-keyring.gpg] http://mirror2.example.net/ubuntu jammy-updates main
SRC
cat >> "$MF/ubuntu.sources" <<'SRC'

Types: deb
URIs: https://repo.vendor.example/apt/ubuntu
Suites: resolute
Components: main
Signed-By: /etc/apt/keyrings/vendor.gpg
SRC
mf_run >/dev/null
check "failover: a PPA line in sources.list is left as it is and not listed" \
  bash -c 'grep -qx "deb http://ppa.launchpadcontent.net/ondrej/php/ubuntu jammy main" "$1/sources.list" && ! grep -q launchpad "$1/setup-mirrors-archive.list"' _ "$MF"
check "failover: a vendor line signed by its own key is left as it is and not listed" \
  bash -c 'grep -q "^deb \[signed-by=/etc/apt/keyrings/vendor.gpg\] https://download.vendor.example/linux/ubuntu jammy stable$" "$1/sources.list" && ! grep -q vendor "$1/setup-mirrors-archive.list"' _ "$MF"
check "failover: a deb822 vendor stanza is left as it is" \
  bash -c 'grep -qx "URIs: https://repo.vendor.example/apt/ubuntu" "$1/ubuntu.sources"' _ "$MF"
check "failover: a one-line mirror signed by the Ubuntu keyring is converted and listed" \
  bash -c 'grep -q "^deb \[arch=amd64 signed-by=/usr/share/keyrings/ubuntu-archive-keyring.gpg\] mirror+file:.*archive.list jammy-updates main$" "$1/sources.list" && grep -q "^http://mirror2.example.net/ubuntu/	priority:1$" "$1/setup-mirrors-archive.list"' _ "$MF"
mf_reset; out=$(mf_run x86_64 reject)
check "failover: sources apt rejects are put back at once" \
  bash -c 'grep -q "^URIs: http://cloud-mirror.example.org/ubuntu/$" "$1/ubuntu.sources" && grep -q "jammy main$" "$1/sources.list" && ! grep -q mirror+file "$1/sources.list"' _ "$MF"
check "failover: ... with a warning in the run and the report" bash -c '[[ $1 == *"WARN apt mirror failover: apt rejected"* && $1 == *"failover not applied"* ]]' _ "$out"
mf_reset; cp "$MF/ubuntu.sources" "$MF/u0"; mf_run aarch64 >/dev/null
check "failover: a non-x86 host (ports archive) is left as it is" \
  bash -c 'cmp -s "$1/u0" "$1/ubuntu.sources" && [[ ! -e $1/setup-mirrors-archive.list ]]' _ "$MF"
check "failover: purge_basic restores both sources files and both lists" \
  bash -c '[[ $1 == *"restore_original \"\$apt_src\" \"apt-\${apt_src##*/}\""* && $1 == *apt-setup-mirrors-archive.list* && $1 == *apt-setup-mirrors-security.list* ]]' _ "$(declare -f purge_basic)"
check "failover: the package step applies it before apt-get update" \
  bash -c 'a=$(grep -n "apt_mirror_failover" <<<"$1" | head -1 | cut -d: -f1); b=$(grep -n "apt_update" <<<"$1" | head -1 | cut -d: -f1); [[ -n $a && -n $b ]] && (( a < b ))' _ "$(declare -f system_packages_update)"

# ---------------------------------------------------------------------------
# needrestart drop-in (1.22.47): the OPcache JIT huge-page mapping is not a
# replaced library
# ---------------------------------------------------------------------------
NR=$TMP/needrestart; mkdir -p "$NR/conf.d"
NEEDRESTART_SETUP_CONF=$NR/conf.d/setup-anon-hugepage.conf configure_needrestart_ignore
NRF=$NR/conf.d/setup-anon-hugepage.conf
check "needrestart drop-in: written where needrestart is installed" test -s "$NRF"
nr_match() { # path -> 0 when the drop-in's pattern ignores it
  perl -e 'our %nrconf = (blacklist_mappings => []); do $ARGV[0] or die "load: $@ $!"; exit((grep { $ARGV[1] =~ $_ } @{$nrconf{blacklist_mappings}}) ? 0 : 1)' "$NRF" "$1"
}
check "needrestart drop-in: ignores the anonymous huge-page mapping (with and without '(deleted)')" \
  bash -c "$(declare -f nr_match); NRF=\$1; nr_match '/anon_hugepage (deleted)' && nr_match '/anon_hugepage'" _ "$NRF"
check "needrestart drop-in: still reports a replaced library or binary" \
  bash -c "$(declare -f nr_match); NRF=\$1; ! nr_match '/usr/lib/x86_64-linux-gnu/libssl.so.3 (deleted)' && ! nr_match '/usr/local/lib/setup-php/8.5/sbin/php-fpm (deleted)' && ! nr_match '/tmp/anon_hugepage (deleted)'" _ "$NRF"
nr_ino=$(stat -c %i "$NRF" 2>/dev/null || stat -f %i "$NRF")
NEEDRESTART_SETUP_CONF=$NRF configure_needrestart_ignore
check "needrestart drop-in: a second run leaves the file alone" \
  test "$(stat -c %i "$NRF" 2>/dev/null || stat -f %i "$NRF")" = "$nr_ino"
NEEDRESTART_SETUP_CONF=$TMP/none/conf.d/x.conf configure_needrestart_ignore
check "needrestart drop-in: nothing is written without needrestart" test ! -e "$TMP/none"
check "needrestart drop-in: --purge basic removes it" \
  bash -c '[[ $1 == *"rm -f \"\$NEEDRESTART_SETUP_CONF\""* ]]' _ "$(declare -f purge_basic)"

printf '\nTOTAL: %d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
