#!/usr/bin/env bash
# Unit tests for the 1.22.38 automatic-updates knob (AUTO_UPDATES, off by
# default): unattended-upgrades is disabled and the daily build refresh
# installs no newer release (it only retries a failed CPU-change rebuild)
# unless the host opts in with AUTO_UPDATES=1, SETUP_AUTO_UPDATES=1 or
# --basic/--optimize auto_updates=on; every run converges the host, a
# repeated run changes nothing, and the profile reset keeps the choice.
# No root, no services and no system changes: systemctl, dpkg and apt are
# stubs, 20auto-upgrades, the timer and the host tuning file live under /tmp.
# Usage: bash tests/unit/t-auto-updates.sh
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
TMP=$(mktemp -d /tmp/setup-test-auto-updates.XXXXXX)
trap 'rm -rf "$TMP"' EXIT

export SETUP_TEST_SOURCE_ONLY=1
export SETUP_STATE_DIR="$TMP/state"
# Hermetic against the host's own Centrifugo (1.22.48): the chain runs every
# installed build tool, so the real one would fetch and rewrite system files.
export SETUP_BUILD_TOOL_CENTRIFUGO="$TMP/no-centrifugo-build.sh"
export CENTRIFUGO_BUILD_ROOT="$TMP/no-setup-centrifugo" CENTRIFUGO_BUILD_SYSTEMD_DIR="$TMP/no-systemd" CENTRIFUGO_BUILD_UNIT_DIR="$TMP/no-systemd" CENTRIFUGO_BUILD_LINK_DIR="$TMP/no-bin"
# A runner with the knob set would change every default below.
unset SETUP_AUTO_UPDATES AUTO_UPDATES
export APT_AUTO_UPGRADES_FILE="$TMP/apt/20auto-upgrades"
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
  printf '::error file=tests/unit/t-auto-updates.sh,title=auto-updates test failed::%s\n' "$*"
}
check() {
  local desc=$1
  shift
  if "$@"; then t_pass "$desc"; else t_fail "$desc"; fi
}
has() { [[ $1 == *"$2"* ]]; }
lacks() { [[ $1 != *"$2"* ]]; }
eq() { [[ $1 == "$2" ]]; }

OFF_TEXT=$'APT::Periodic::Update-Package-Lists "0";\nAPT::Periodic::Unattended-Upgrade "0";\nAPT::Periodic::AutocleanInterval "7";'
ON_TEXT=$'APT::Periodic::Update-Package-Lists "1";\nAPT::Periodic::Unattended-Upgrade "1";\nAPT::Periodic::AutocleanInterval "7";'
OFF_LINE="- OS updates: automatic updates off (unattended-upgrades disabled; the daily build refresh installs no new release, only retries a failed CPU-change rebuild and the missing PGO/BOLT passes; AUTO_UPDATES=1 or --optimize auto_updates=on enables them)"

# ---------------------------------------------------------------------------
# AU1: the knob (environment, host file, validation)
# ---------------------------------------------------------------------------
au_load() { ( AUTO_UPDATES_PERSIST=0; AUTO_UPDATES_INVALID=""; auto_updates_opts_load; printf '%s %s %s' "$AUTO_UPDATES" "$AUTO_UPDATES_PERSIST" "${AUTO_UPDATES_INVALID:--}" ); }
check "opts: default off, nothing to persist" eq "$(unset SETUP_AUTO_UPDATES AUTO_UPDATES; au_load)" "0 0 -"
check "opts: the sourced default is off" eq "$AUTO_UPDATES:$AUTO_UPDATES_PERSIST" "0:0"
check "opts: SETUP_AUTO_UPDATES=1 turns it on and persists" eq "$(unset AUTO_UPDATES; SETUP_AUTO_UPDATES=1 au_load)" "1 1 -"
check "opts: SETUP_AUTO_UPDATES=0 records the opt-out" eq "$(unset AUTO_UPDATES; SETUP_AUTO_UPDATES=0 au_load)" "0 1 -"
check "opts: the host file's AUTO_UPDATES=1 is honoured, not re-persisted" eq "$(unset SETUP_AUTO_UPDATES; AUTO_UPDATES=1 au_load)" "1 0 -"
check "opts: the environment wins over the host file" eq "$(AUTO_UPDATES=1 SETUP_AUTO_UPDATES=off au_load)" "0 1 -"
for v in off OFF no false 0; do
  check "opts: SETUP_AUTO_UPDATES=$v means off" eq "$(unset AUTO_UPDATES; SETUP_AUTO_UPDATES=$v au_load)" "0 1 -"
done
for v in on ON yes true 1; do
  check "opts: SETUP_AUTO_UPDATES=$v means on" eq "$(unset AUTO_UPDATES; SETUP_AUTO_UPDATES=$v au_load)" "1 1 -"
done
check "opts: an unknown environment value is recorded, off and not persisted" \
  eq "$(unset AUTO_UPDATES; SETUP_AUTO_UPDATES=maybe au_load)" "0 0 maybe"
check "opts: an empty environment value is refused too" \
  eq "$(unset AUTO_UPDATES; SETUP_AUTO_UPDATES='' au_load)" "0 0 (empty)"
check "opts: an unknown host-file value means the default (off)" eq "$(unset SETUP_AUTO_UPDATES; AUTO_UPDATES=sometimes au_load)" "0 0 -"
rc=0; out=$( AUTO_UPDATES_INVALID=maybe; validate_all 2>&1 ) || rc=$?
check "opts: validate_all refuses an unknown SETUP_AUTO_UPDATES" eq "$rc" 1
check "opts: ... and names the accepted words" has "$out" "SETUP_AUTO_UPDATES='maybe' is invalid (use 0/off/no/false or 1/on/yes/true)"

# ---------------------------------------------------------------------------
# AU2: auto_updates= on --basic and --optimize
# ---------------------------------------------------------------------------
au_cli() { ( parse_args "$@" >/dev/null 2>&1 || exit 9; AUTO_UPDATES=0 AUTO_UPDATES_PERSIST=0; auto_updates_cli_apply >/dev/null 2>&1 || exit 8; printf '%s %s %s' "${AUTO_UPDATES_CLI:--}" "$AUTO_UPDATES" "$AUTO_UPDATES_PERSIST" ); }
check "cli: --basic auto_updates=on turns it on and persists" eq "$(au_cli --basic auto_updates=on)" "on 1 1"
check "cli: --basic host=x.example auto_updates=off records the opt-out" eq "$(au_cli --basic host=x.example auto_updates=off)" "off 0 1"
check "cli: --optimize auto_updates=on" eq "$(au_cli --optimize auto_updates=on)" "on 1 1"
check "cli: --optimize auto_updates=yes ext=imagick" eq "$(au_cli --optimize auto_updates=yes ext=imagick)" "yes 1 1"
check "cli: any order (--optimize --dry-run auto_updates=off)" eq "$(au_cli --optimize --dry-run auto_updates=off)" "off 0 1"
check "cli: without the option nothing is recorded" eq "$(au_cli --optimize)" "- 0 0"
check "cli: the option wins over the environment" \
  eq "$( ( SETUP_AUTO_UPDATES=1; auto_updates_opts_load; parse_args --optimize auto_updates=off >/dev/null 2>&1; auto_updates_cli_apply; printf '%s %s' "$AUTO_UPDATES" "$AUTO_UPDATES_PERSIST" ) )" "0 1"
rc=0; out=$( ( parse_args --basic auto_updates=maybe; auto_updates_cli_apply ) 2>&1 ) || rc=$?
check "cli: --basic auto_updates=maybe is refused" eq "$rc:$(has "$out" "auto_updates= accepts on or off (got 'maybe')" && echo y)" "1:y"
rc=0; out=$( ( parse_args --optimize auto_updates=; auto_updates_cli_apply ) 2>&1 ) || rc=$?
check "cli: an empty --optimize auto_updates= is refused" eq "$rc:$(has "$out" "accepts on or off" && echo y)" "1:y"
rc=0; out=$( ( parse_args --dry-run auto_updates=on; validate_all ) 2>&1 ) || rc=$?
check "cli: auto_updates= without --basic or --optimize is refused" eq "$rc:$(has "$out" "only valid with --basic or --optimize" && echo y)" "1:y"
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
rc=0; out=$( ( parse_args --dry-run --purge --valkey ram=1g; validate_all ) 2>&1 ) || rc=$?
check "purge: --valkey ram= is refused" eq "$rc:$(has "$out" "is not a purge option" && echo y)" "1:y"
vbody=$(declare -f validate_all)
check "cli: validate_all applies the option" has "$vbody" "auto_updates_cli_apply"

# ---------------------------------------------------------------------------
# AU3: the profile reset keeps an explicit AUTO_UPDATES
# ---------------------------------------------------------------------------
check "reset: RESET_KEEP_PINS keeps AUTO_UPDATES" has " ${RESET_KEEP_PINS[*]} " " AUTO_UPDATES "
check "reset: SETUP_AUTO_UPDATES is not an ignored tuning variable" lacks "$(declare -f optimize_ignore_tuning_env)" "SETUP_AUTO_UPDATES"

# ---------------------------------------------------------------------------
# AU4: unattended-upgrades and 20auto-upgrades
# ---------------------------------------------------------------------------
# systemctl stub: SC_STATE holds "enabled:UNIT" / "active:UNIT" lines;
# enable/disable/daemon-reload are logged to SC_LOG.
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
persist_tuning_var() { printf '%s=%s\n' "$1" "$2" >> "$TMP/tuning"; }

au_reset() { # initial unit state lines...
  rm -rf "$TMP/apt" "$SETUP_STATE_DIR" "$TMP/units"
  mkdir -p "$TMP/apt" "$SETUP_STATE_DIR" "$TMP/units"
  : > "$SC_LOG"; : > "$NOTES"; : > "$TMP/tuning"
  printf '%s\n' "$@" > "$SC_STATE"
  # Ubuntu's shipped file: both updaters on.
  printf '%s\n' "$ON_TEXT" > "$APT_AUTO_UPGRADES_FILE"
  SETUP_BUILD_REFRESH_TIMER=$TMP/units/setup-build-refresh.timer
  SETUP_BUILD_REFRESH_UNIT=$TMP/units/setup-build-refresh.service
  SETUP_BUILD_CPU_UNIT=$TMP/units/setup-build-cpu.service
  T_PKG=1 AUTO_UPDATES_PERSIST=0
}
au_inode() { ls -i "$APT_AUTO_UPGRADES_FILE" | awk '{print $1}'; }

# Default (off) on an Ubuntu image: unit and timer enabled.
au_reset enabled:unattended-upgrades active:unattended-upgrades \
  enabled:setup-build-refresh.timer active:setup-build-refresh.timer
: > "$SETUP_BUILD_REFRESH_TIMER"
AUTO_UPDATES=0 auto_updates_apply 0
check "off: 20auto-upgrades says Update-Package-Lists 0 / Unattended-Upgrade 0" eq "$(cat "$APT_AUTO_UPGRADES_FILE")" "$OFF_TEXT"
check "off: unattended-upgrades is disabled and stopped" grep -qx "disable --now unattended-upgrades" "$SC_LOG"
check "off: setup-build-refresh.timer is left enabled (it only recovers)" bash -c '! grep -q "setup-build-refresh" "$1"' _ "$SC_LOG"
check "off: nothing is enabled and no package is installed" bash -c '! grep -qE "^(enable|apt_install)" "$1"' _ "$SC_LOG"
check "off: the timer unit file stays" test -f "$SETUP_BUILD_REFRESH_TIMER"
check "off: the original file is recorded for --purge basic" grep -qx present "$BACKUP_DIR/apt-20auto-upgrades.recorded"
check "off: the recorded original is Ubuntu's file" eq "$(cat "$BACKUP_DIR/apt-20auto-upgrades")" "$ON_TEXT"
check "off: the unit was enabled before setup.sh (was-enabled marker)" test -f "$SETUP_STATE_DIR/unattended-upgrades-was-enabled"
check "off: the report line" grep -qxF -- "$OFF_LINE" "$NOTES"
check "off: nothing is persisted without an explicit choice" test ! -s "$TMP/tuning"

# Idempotence: a second run rewrites nothing and calls no enable/disable.
ino=$(au_inode); : > "$SC_LOG"; : > "$NOTES"
AUTO_UPDATES=0 auto_updates_apply 0
check "off again: 20auto-upgrades is not rewritten" eq "$(au_inode)" "$ino"
check "off again: no unit is touched" test ! -s "$SC_LOG"
check "off again: the same report line" grep -qxF -- "$OFF_LINE" "$NOTES"

# Without the package, off still writes the disabled file (apt-daily reads it).
au_reset
T_PKG=0
AUTO_UPDATES=0 auto_updates_apply 0
check "off without the package: the disabled file is written" eq "$(cat "$APT_AUTO_UPGRADES_FILE")" "$OFF_TEXT"
check "off without the package: no unit is touched, no warning" \
  bash -c '[[ ! -s $1 ]] && ! grep -q "^WARN" "$2"' _ "$SC_LOG" "$NOTES"

# AUTO_UPDATES=1: today's behaviour.
au_reset
printf '%s\n' "$OFF_TEXT" > "$APT_AUTO_UPGRADES_FILE"
: > "$SETUP_BUILD_REFRESH_TIMER"
AUTO_UPDATES=1 auto_updates_apply 1
check "on: 20auto-upgrades says 1 / 1" eq "$(cat "$APT_AUTO_UPGRADES_FILE")" "$ON_TEXT"
check "on: --basic installs unattended-upgrades" grep -qx "apt_install unattended-upgrades" "$SC_LOG"
check "on: unattended-upgrades is enabled" grep -qx "enable --now unattended-upgrades" "$SC_LOG"
check "on: setup.sh enabled the unit (enabled marker for --purge basic)" test -f "$SETUP_STATE_DIR/unattended-upgrades-enabled"
check "on: the report says on" grep -qF -- "- OS updates: automatic updates on" "$NOTES"
ino=$(au_inode); : > "$SC_LOG"
AUTO_UPDATES=1 auto_updates_apply 0
check "on again: nothing rewritten, no unit touched" eq "$(au_inode):$(wc -c < "$SC_LOG" | tr -d ' ')" "$ino:0"

au_reset
AUTO_UPDATES=1 auto_updates_apply 0
check "on (--optimize): no package is installed" bash -c '! grep -q "^apt_install" "$1"' _ "$SC_LOG"
au_reset
T_PKG=0
AUTO_UPDATES=1 auto_updates_apply 0
check "on without the package: warned, the file left alone" \
  bash -c 'grep -q "^WARN.*unattended-upgrades is not installed" "$1" && [[ $(cat "$2") == "$3" ]]' _ "$NOTES" "$APT_AUTO_UPGRADES_FILE" "$ON_TEXT"
check "on without the package: the report says on for the compiled builds only" \
  grep -qF -- "- OS updates: automatic updates on for the compiled builds only (unattended-upgrades is not installed" "$NOTES"
check "on without the package: the report never claims unattended-upgrades runs" \
  bash -c '! grep -qF "automatic updates on (unattended-upgrades" "$1"' _ "$NOTES"

# An explicit choice is persisted.
au_reset
AUTO_UPDATES=1 AUTO_UPDATES_PERSIST=1 auto_updates_apply 0
check "persist: an explicit AUTO_UPDATES=1 is recorded" grep -qx "AUTO_UPDATES=1" "$TMP/tuning"
au_reset
AUTO_UPDATES=0 AUTO_UPDATES_PERSIST=1 auto_updates_apply 0
check "persist: an explicit opt-out is recorded" grep -qx "AUTO_UPDATES=0" "$TMP/tuning"

# ---------------------------------------------------------------------------
# AU5: the build refresh: the timer stays enabled, AUTO_UPDATES decides
# whether a run installs releases or only recovers a failed CPU change (R13)
# ---------------------------------------------------------------------------
au_reset
setup_build_install_shared_units
check "units: the default enables the refresh timer (CPU-change recovery)" \
  bash -c '[[ -f $1 ]] && grep -qx "enable --now setup-build-refresh.timer" "$2" && ! grep -q "^disable" "$2"' _ "$SETUP_BUILD_REFRESH_TIMER" "$SC_LOG"
au_reset
AUTO_UPDATES=1 setup_build_install_shared_units
check "units: AUTO_UPDATES=1 enables it the same way" grep -qx "enable --now setup-build-refresh.timer" "$SC_LOG"
check "auto_updates_apply never touches the refresh timer" lacks "$(declare -f auto_updates_apply)" "refresh"

# build-common.sh's chain driver with fake tools (each logs its arguments;
# `check` prints CHECK_<tool>) and a systemctl on PATH that logs starts.
CH=$TMP/chain
mkdir -p "$CH/bin"
for c in nginx php valkey; do
  cat > "$CH/$c.sh" <<'TOOL'
#!/usr/bin/env bash
n=${0##*/}; n=${n%.sh}
printf '%s %s\n' "$n" "$*" >> "$CHAIN_LOG"
if [[ $1 == check ]]; then v=CHECK_$n; printf '%s\n' "${!v:-current}"; [[ ${!v:-current} == current ]] || exit 10; fi
exit 0
TOOL
done
cat > "$CH/bin/systemctl" <<'SC'
#!/usr/bin/env bash
case $1 in
  is-enabled) echo enabled ;;
  start) printf 'start %s\n' "$2" >> "$CHAIN_LOG" ;;
esac
exit 0
SC
chmod +x "$CH"/*.sh "$CH/bin/systemctl"
printf '8.5\n' > "$CH/php-active"
au_chain() { # tuning-line [CHECK_x=...]... -> the chain log
  : > "$CH/log"
  printf '%s\n' "$1" > "$CH/tuning"
  shift
  env "$@" PATH="$CH/bin:$PATH" CHAIN_LOG="$CH/log" LOG_TAG=t-auto-updates \
    SETUP_BUILD_TUNING_FILE="$CH/tuning" SETUP_PHP_ACTIVE_FILE="$CH/php-active" \
    SETUP_BUILD_TOOL_NGINX="$CH/nginx.sh" SETUP_BUILD_TOOL_PHP="$CH/php.sh" SETUP_BUILD_TOOL_VALKEY="$CH/valkey.sh" \
    SETUP_RUN_LOCK="$CH/no-run-lock" \
    bash -c '. "$1/tools/build-common.sh"; set +eE; trap - ERR; build_cpus() { echo 100000; }; build_chain_refresh' _ "$ROOT" >/dev/null 2>&1
  tr '\n' ';' < "$CH/log"
}
# 1.22.50: off still runs each tool's `retune` (the PGO/BOLT passes a
# serving build lacks, from its recorded versions; never an update).
check "refresh: no AUTO_UPDATES line means checks and retunes only, nothing rebuilt" \
  eq "$(au_chain "")" "nginx check;php check 8.5;valkey check;nginx retune;php retune;valkey retune;"
check "refresh: AUTO_UPDATES=0 ignores a newer upstream release" \
  eq "$(au_chain AUTO_UPDATES=0 'CHECK_nginx=stale: nginx 1.31.1 -> 1.31.2' 'CHECK_php=stale: php 8.5.1 -> 8.5.2, extensions a -> a,b')" \
  "nginx check;php check 8.5;valkey check;nginx retune;php retune;valkey retune;"
check "refresh: AUTO_UPDATES=0 rebuilds a CPU-stale PHP from its recorded versions and starts it" \
  eq "$(au_chain AUTO_UPDATES=0 'CHECK_php=stale: php 8.5.1 -> 8.5.2, cpu old -> new')" \
  "nginx check;php check 8.5;php rebuild-cpu 8.5;start php8.5-fpm.service;valkey check;"
check "refresh: AUTO_UPDATES=0 recovers nginx and Valkey too (no retune the day a CPU rebuild ran, 1.22.50)" \
  eq "$(au_chain AUTO_UPDATES=0 'CHECK_nginx=stale: cpu old -> new' 'CHECK_valkey=stale: recipe 3 -> 4, cpu a -> b')" \
  "nginx check;nginx rebuild-cpu;start nginx.service;php check 8.5;valkey check;valkey rebuild-cpu;start valkey-server.service;"
check "refresh: AUTO_UPDATES=1 runs each tool's refresh (updates)" \
  eq "$(au_chain AUTO_UPDATES=1)" "nginx refresh;php refresh;valkey refresh;"
check "refresh: AUTO_UPDATES=on (a word setup.sh accepts) also updates" \
  eq "$(au_chain "AUTO_UPDATES='on'")" "nginx refresh;php refresh;valkey refresh;"
check "refresh: an unknown host-file value means off" \
  eq "$(au_chain AUTO_UPDATES=sometimes)" "nginx check;php check 8.5;valkey check;nginx retune;php retune;valkey retune;"
# Hand-edited opt-ins that bash reads as on are on for the refresh too.
for l in 'export AUTO_UPDATES=1' 'AUTO_UPDATES=1   # security fixes' '  AUTO_UPDATES=on ' \
         $'\texport  AUTO_UPDATES="yes" # c'; do
  check "refresh: '$l' updates" eq "$(au_chain "$l")" "nginx refresh;php refresh;valkey refresh;"
done
check "refresh: the last AUTO_UPDATES line wins (as when sourced)" \
  eq "$(au_chain $'AUTO_UPDATES=1\nexport AUTO_UPDATES=0')" "nginx check;php check 8.5;valkey check;nginx retune;php retune;valkey retune;"

# AU5b: one reading of the host file.  setup.sh sources it; the refresh
# (build_auto_updates) and setup.sh's own check (auto_updates_file_value)
# parse it.  For every form bash reads as a plain word the three agree; for
# a value bash reads differently (an expansion, a command after the value, a
# CR) the parsers say off; for that and for a later `unset` the run's
# auto_updates_file_sync rewrites the file so all three agree afterwards.
au_src() { # file -> 0|1 as setup.sh gets it (sourced, then auto_updates_word)
  local v
  v=$(env -i bash -c '. "$1" >/dev/null 2>&1; printf %s "${AUTO_UPDATES:-0}"' _ "$1")
  auto_updates_word "$v" 2>/dev/null || printf '0'
}
au_bld() { SETUP_BUILD_TUNING_FILE=$1 bash -c '. "$2/tools/build-common.sh"; set +eE; trap - ERR; build_auto_updates' _ "$1" "$ROOT"; }
AUF=$TMP/au-file
for l in 'AUTO_UPDATES=1' 'AUTO_UPDATES=0' 'export AUTO_UPDATES=1' 'AUTO_UPDATES=1 # c' 'AUTO_UPDATES=1#c' \
         '  AUTO_UPDATES=on ' "AUTO_UPDATES='true'" 'AUTO_UPDATES="1"' 'AUTO_UPDATES="1 # x"' 'AUTO_UPDATES="1"x' \
         'AUTO_UPDATES=' 'XAUTO_UPDATES=1' '#AUTO_UPDATES=1' 'AUTO_UPDATES=off # was on'; do
  printf '%s\n' "$l" > "$AUF"
  check "parse: '$l' reads the same sourced, in the refresh and in setup.sh" \
    eq "$(au_src "$AUF") $(au_bld "$AUF") $(auto_updates_file_value "$AUF")" \
       "$(au_src "$AUF") $(au_src "$AUF") $(au_src "$AUF")"
done
for l in $'AUTO_UPDATES=1\r' 'AUTO_UPDATES=$(echo 1)' 'AUTO_UPDATES=1; true' 'AUTO_UPDATES=1 true' \
         $'AUTO_UPDATES=1\nunset AUTO_UPDATES' 'AUTO_UPDATES=${X:-1}'; do
  printf '%s\n' "$l" > "$AUF"
  [[ $l == *unset* ]] \
    || check "parse: '${l//$'\r'/\\r}' is never on for the refresh" eq "$(au_bld "$AUF"):$(auto_updates_file_value "$AUF")" "0:0"
  sv=$(au_src "$AUF")
  ( SETUP_TUNING_FILE=$AUF AUTO_UPDATES=$sv; : > "$NOTES"; auto_updates_file_sync ) >/dev/null 2>&1
  check "sync: '${l//$'\r'/\\r}' (sourced $sv) converges the file" \
    eq "$(au_src "$AUF") $(au_bld "$AUF") $(auto_updates_file_value "$AUF")" "$sv $sv $sv"
done

# auto_updates_file_sync: what the run applied is what the refresh reads.
au_sync() { # file-content AUTO_UPDATES -> file after the sync
  printf '%s' "$1" > "$AUF"
  ( SETUP_TUNING_FILE=$AUF AUTO_UPDATES=$2 AUTO_UPDATES_PERSIST=0; auto_updates_persist ) >/dev/null 2>&1
  cat "$AUF"
}
check "sync: AUTO_UPDATES=1 from the environment alone is recorded for the refresh" \
  eq "$(au_sync $'TCP_CC=bbr\n' 1)" $'TCP_CC=bbr\nAUTO_UPDATES=1'
check "sync: the default off adds no line" eq "$(au_sync $'TCP_CC=bbr\n' 0)" "TCP_CC=bbr"
check "sync: an opt-in with a comment is left as written" \
  eq "$(au_sync $'AUTO_UPDATES=1   # security fixes\n' 1)" "AUTO_UPDATES=1   # security fixes"
check "sync: an exported opt-in is left as written" \
  eq "$(au_sync $'export AUTO_UPDATES=1\n' 1)" "export AUTO_UPDATES=1"
check "sync: a stale on line is replaced when the run applies off" \
  eq "$(au_sync $'export AUTO_UPDATES=1\nTCP_CC=bbr\n' 0)" $'TCP_CC=bbr\nAUTO_UPDATES=0'
rm -f "$AUF.read"
( unset SETUP_TUNING_FILE; AUTO_UPDATES=0
  auto_updates_file_value() { : > "$AUF.read"; printf '1'; }
  auto_updates_file_sync ) >/dev/null 2>&1
check "sync: unit tests never touch the real host file (no SETUP_TUNING_FILE)" test ! -e "$AUF.read"
# setup.sh end to end: the host file is sourced, the knob loaded, the run
# converges it (AUTO_UPDATES=1 from the environment on a host with no line).
printf 'TCP_CC=bbr\n' > "$AUF"
out=$( SETUP_TUNING_FILE=$AUF AUTO_UPDATES=1; unset SETUP_AUTO_UPDATES
       # shellcheck disable=SC1090
       . "$AUF"; AUTO_UPDATES_PERSIST=0; auto_updates_opts_load; auto_updates_persist >/dev/null 2>&1
       printf '%s' "$AUTO_UPDATES" )
check "env: AUTO_UPDATES=1 ./setup.sh is applied and the refresh then reads 1" eq "$out:$(au_bld "$AUF")" "1:1"
check "reset: an 'export KEY=' line names KEY (RESET_KEEP_PINS still matches)" \
  has "$(declare -f reset_operator_overrides)" "export[[:space:]]+"
cc() { bash -c '. "$1/tools/build-common.sh"; set +eE; trap - ERR; chain_cpu_stale "$2"' _ "$ROOT" "$1"; }
r=""
for x in "stale: cpu a -> b" "stale: llvm 20 -> 21, cpu a -> b" "stale: llvm 20 -> 21" "current" "no build" "stale: staged cpu a -> b"; do
  if cc "$x"; then r+="1"; else r+="0"; fi
done
check "chain_cpu_stale: only a cpu piece of an active build counts" eq "$r" "110000"

# ---------------------------------------------------------------------------
# AU6: wiring, plans and purge
# ---------------------------------------------------------------------------
check "harden_system applies the setting" has "$(declare -f harden_system)" "auto_updates_apply"
check "harden_system no longer writes 20auto-upgrades itself" lacks "$(declare -f harden_system)" "20auto-upgrades"
check "plan text: off by default" has "$(AUTO_UPDATES=0 auto_updates_plan_text)" "automatic updates off"
check "plan text: on" has "$(AUTO_UPDATES=1 auto_updates_plan_text)" "automatic updates on"
check "plan text: never names the removed --others package" \
  bash -c '[[ $1 != *unattended* && $2 != *unattended* ]]' _ "$(AUTO_UPDATES=0 auto_updates_plan_text)" "$(AUTO_UPDATES=1 auto_updates_plan_text)"
check "--optimize plan shows the setting" has "$(declare -f optimize_plan)" "auto_updates_plan_text"
check "--purge basic restores the unit state through auto_updates_purge_restore" \
  has "$(declare -f purge_basic)" "auto_updates_purge_restore"
# Enabled before setup.sh, switched off by the default: purge re-enables it
# and puts Ubuntu's file back.
au_reset enabled:unattended-upgrades active:unattended-upgrades
AUTO_UPDATES=0 auto_updates_apply 0
: > "$SC_LOG"
auto_updates_purge_restore >/dev/null 2>&1
check "purge: a unit enabled before setup.sh is enabled again" eq "$(cat "$SC_LOG")" "enable --now unattended-upgrades"
check "purge: the original 20auto-upgrades is back" eq "$(cat "$APT_AUTO_UPGRADES_FILE")" "$ON_TEXT"
# Enabled by setup.sh (AUTO_UPDATES=1): purge disables it.
au_reset
AUTO_UPDATES=1 auto_updates_apply 0
: > "$SC_LOG"
auto_updates_purge_restore >/dev/null 2>&1
check "purge: a unit setup.sh enabled is disabled" eq "$(cat "$SC_LOG")" "disable --now unattended-upgrades"
# Enabled before and still enabled (AUTO_UPDATES=1): nothing to do.
au_reset enabled:unattended-upgrades active:unattended-upgrades
AUTO_UPDATES=1 auto_updates_apply 0
: > "$SC_LOG"
auto_updates_purge_restore >/dev/null 2>&1
check "purge: a unit that is already enabled is not touched" test ! -s "$SC_LOG"
check "--help documents auto_updates=" has "$(usage)" "auto_updates=on|off"

printf '\nTOTAL: %d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
