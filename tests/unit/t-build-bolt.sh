#!/usr/bin/env bash
# Unit tests for the BOLT profile of the compiled builds (tools/build-common.sh,
# tools/nginx-build.sh, tools/php-build.sh, lib/php-build.sh,
# lib/nginx-build.sh):
#   - bolt_record: branch records only; "branch sampling unsupported"
#     (perf's words AND a failing probe) is told apart from a transient
#     failure, and no sampling at all is noperf;
#   - bolt_retry_due and the --optimize gates: nolbr / noperf are not retried
#     until the next build;
#   - info_put;
#   - 1.22.5 removal of BOLT_NOLBR (the plain-cycles perf2bolt -nl profile):
#     neither tool reads it any more and the gates ignore it.
# No root, no network, no perf: perf is a fake script driven by FAKE_PERF.
# Usage: bash tests/unit/t-build-bolt.sh
# shellcheck disable=SC2016,SC2034,SC2317,SC2329
if [[ ${BASH_SOURCE[0]} != "$0" ]]; then
  bash "${BASH_SOURCE[0]}"
  return
fi
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
PASS=0
FAIL=0
TMP=$(mktemp -d "${TMPDIR:-/tmp}/setup-test-build-bolt.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
# bolt_record's free-disk floor (1.22.60) is tested on its own below; the
# other checks must not depend on the test host's disk.
export SETUP_BOLT_MIN_FREE_MB=0 SETUP_BUILD_MIN_ROOT_MB=0

t_pass() { PASS=$((PASS + 1)); printf 'PASS  %s\n' "$*"; }
t_fail() {
  FAIL=$((FAIL + 1))
  printf 'FAIL  %s\n' "$*"
  printf '::error file=tests/unit/t-build-bolt.sh,title=build BOLT test failed::%s\n' "$*"
}
check() {
  local desc=$1
  shift
  if "$@"; then t_pass "$desc"; else t_fail "$desc"; fi
}
not() { ! "$@"; }

# A fake perf.  FAKE_PERF: ok (everything records), nolbr (-j fails with
# perf's unsupported-branch words), noperf (every record fails, unsupported),
# busy (-a records fail with a transient error, the probe works), liar (the
# log says "not supported" but the probe records fine).  Every call's
# arguments go to $FAKE_PERF_LOG.
cat > "$TMP/perf" <<'EOS'
#!/bin/bash
printf '%s\n' "$*" >> "$FAKE_PERF_LOG"
j=0; a=0
for x in "$@"; do [[ $x == -j ]] && j=1; [[ $x == -a ]] && a=1; done
case $FAKE_PERF in
  ok) exit 0 ;;
  nolbr) if (( j )); then echo "Error: cycles:u: PMU Hardware or event type doesn't support branch stack sampling." >&2; exit 1; fi; exit 0 ;;
  noperf) echo "Error: The cycles:u event is not supported." >&2; exit 1 ;;
  busy) if (( a )); then echo "Error: failed to mmap with 12 (Cannot allocate memory)" >&2; exit 1; fi; exit 0 ;;
  liar) if (( a )); then echo "event not supported right now" >&2; exit 1; fi; exit 0 ;;
  noevents) echo "Failure to open any events for recording." >&2; exit 1 ;;
  noevents-once) if (( a )); then echo "Failure to open any events for recording." >&2; exit 1; fi; exit 0 ;;
esac
exit 1
EOS
chmod 755 "$TMP/perf"

# bolt_record PERF-MODE -> BR_OUT=rc (and the calls in $TMP/calls-<n>)
n=0
BR_OUT=""
br() {
  n=$((n + 1))
  BR_OUT=$(br_run "$@")
}
br_run() {
  FAKE_PERF=$1 FAKE_PERF_LOG=$TMP/calls-$n bash -c '. "$1/tools/build-common.sh"; set +eE; trap - ERR
    say() { :; }
    rc=0; bolt_record "$2" "$3/data" "$3/log-$4" 1 || rc=$?
    printf "%s" "$rc"' _ "$ROOT" "$TMP/perf" "$TMP" "$n"
}
calls() { cat "$TMP/calls-$n" 2>/dev/null || true; }

br ok; out=$BR_OUT
check "bolt_record: branch records work (0)" test "$out" = 0
check "bolt_record: branch records are tried with -j any,u" bash -c '[[ $1 == *"-j any,u"* ]]' _ "$(calls)"
check "bolt_record: a working host records exactly once (no probe)" test "$(calls | wc -l | tr -d ' ')" = 1
br nolbr; out=$BR_OUT
check "bolt_record: no branch sampling returns 4 (record bolt=nolbr)" test "$out" = 4
check "bolt_record: the unsupported verdict was confirmed by a probe (-- true)" bash -c 'grep -q -- "-- true" <<<"$1"' _ "$(calls)"
check "bolt_record: no plain-cycles profile follows (the removed BOLT_NOLBR mode)" \
  bash -c '! grep -E -- "-a -- sleep" <<<"$1" | grep -qv -- "-j any,u"' _ "$(calls)"
br noperf; out=$BR_OUT
check "bolt_record: no sampling at all returns 5 (record bolt=noperf)" test "$out" = 5
br busy; out=$BR_OUT
check "bolt_record: a transient failure returns 1 (die, retried by the next --optimize)" test "$out" = 1
br liar; out=$BR_OUT
check "bolt_record: perf's words alone are not enough (the probe records): transient" test "$out" = 1
br noevents; out=$BR_OUT
check "bolt_record: perf's \"Failure to open any events\" with failing probes returns 5 (bolt=noperf, not retried every run)" test "$out" = 5
br noevents-once; out=$BR_OUT
check "bolt_record: \"Failure to open any events\" while the probe records stays transient (1)" test "$out" = 1
check "bolt_record: a fifth argument (the removed BOLT_NOLBR=1) changes nothing" \
  test "$(FAKE_PERF=nolbr FAKE_PERF_LOG=$TMP/calls-x bash -c '. "$1/tools/build-common.sh"; set +eE; trap - ERR; say() { :; }
    rc=0; bolt_record "$2" "$3/d" "$3/l" 1 1 nolbr || rc=$?; echo "$rc"' _ "$ROOT" "$TMP/perf" "$TMP")" = 4

# 1.22.60: BOLT steps run deprioritised (nice 19, idle IO, OOM score 900,
# the build's file-size cap) and are skipped below a free-disk floor.
pre=$(bash -c '. "$1/tools/build-common.sh"; set +eE; trap - ERR; bolt_prefix' _ "$ROOT" | tr '\n' ' ')
check "bolt_prefix: nice 19 first" bash -c '[[ $1 == "nice -n 19 "* ]]' _ "$pre"
check "bolt_prefix: the OOM score step execs the command last (900)" \
  bash -c '[[ $1 == *"sh -c "*"/proc/self/oom_score_adj"*"exec \"\$@\" 900 " ]]' _ "$pre"
check "bolt_prefix: idle IO only when ionice works here" \
  bash -c 'if ionice -c 3 true >/dev/null 2>&1; then [[ $1 == *"ionice -c 3 "* ]]; else [[ $1 != *ionice* ]]; fi' _ "$pre"
if [[ -r /proc/self/oom_score_adj ]]; then
  got=$(bash -c '. "$1/tools/build-common.sh"; set +eE; trap - ERR
    bolt_run bash -c "printf \"%s %s %s\" \"\$(cat /proc/self/oom_score_adj)\" \"\$(nice)\" \"\$(ulimit -f)\""' _ "$ROOT")
  check "bolt_run: the step runs at OOM score 900, nice 19, with the 20 GB file cap" test "$got" = "900 19 $(( 20 * 1024 * 1024 ))"
fi
check "bolt_run: the command's status comes back" \
  test "$(bash -c '. "$1/tools/build-common.sh"; set +eE; trap - ERR; bolt_run sh -c "exit 7"; echo $?' _ "$ROOT")" = 7
# free_mb stub: MB free per path (the profile's directory, then /).
sp() { # dir-MB root-MB floor -> bolt_record rc|perf calls|log
  : > "$TMP/calls-sp"
  SETUP_BOLT_MIN_FREE_MB=$3 SETUP_BUILD_MIN_ROOT_MB=2048 FAKE_PERF=ok FAKE_PERF_LOG=$TMP/calls-sp \
    bash -c '. "$1/tools/build-common.sh"; set +eE; trap - ERR; say() { :; }
      stub_dir_mb=$3 stub_root_mb=$4
      free_mb() { if [[ $1 == / ]]; then echo "$stub_root_mb"; else echo "$stub_dir_mb"; fi; }
      rc=0; bolt_record "$2" "$5/d" "$5/l-sp" 1 || rc=$?
      printf "%s|%s|%s" "$rc" "$(wc -l < "$5/calls-sp" | tr -d " ")" "$(cat "$5/l-sp" 2>/dev/null)"' _ "$ROOT" "$TMP/perf" "$1" "$2" "$TMP"
}
out=$(sp 100 50000 4096)
check "bolt_record: below the floor on the profile's filesystem returns 6 and never starts perf" \
  bash -c '[[ $1 == "6|0|"* ]]' _ "$out"
check "bolt_record: ... with a clear 'BOLT skipped: low disk' reason in the log" \
  bash -c '[[ $1 == *"BOLT skipped: low disk (100 MB free"* ]]' _ "$out"
out=$(sp 50000 100 4096)
check "bolt_record: too little free on / is skipped too" bash -c '[[ $1 == "6|0|"*"MB free on /"* ]]' _ "$out"
out=$(sp 50000 50000 4096)
check "bolt_record: enough free disk records as before" bash -c '[[ $1 == "0|1|"* ]]' _ "$out"
out=$(sp x 50000 4096)
check "bolt_record: an unreadable df never blocks" bash -c '[[ $1 == "0|1|"* ]]' _ "$out"

rd() { bash -c '. "$1/tools/build-common.sh"; set +eE; trap - ERR; bolt_retry_due "$2" "$3"' _ "$ROOT" "$1" "${2:-}"; }
check "bolt_retry_due: bolt=0 is due" rd 0
check "bolt_retry_due: no bolt= at all is due" rd ""
check "bolt_retry_due: bolt=1 is not" not rd 1
check "bolt_retry_due: bolt=nolbr is not" not rd nolbr
check "bolt_retry_due: bolt=nolbr is not, even with the removed BOLT_NOLBR=1 as a second argument" not rd nolbr 1
check "bolt_retry_due: bolt=noperf never is" not rd noperf

# info_put
printf 'a=1\nbolt=0\nz=2\n' > "$TMP/info"; chmod 640 "$TMP/info"
bash -c '. "$1/tools/build-common.sh"; set +eE; trap - ERR; info_put "$2" bolt nolbr; info_put "$2" extra lbr' _ "$ROOT" "$TMP/info"
check "info_put: replaces in place and appends a new key" test "$(cat "$TMP/info")" = $'a=1\nbolt=nolbr\nz=2\nextra=lbr'
check "info_put: keeps the file mode" bash -c '[[ $(stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1") == 640 ]]' _ "$TMP/info"

# nginx tool, sourced with a conf
tnb() { # conf-text code
  local d=$TMP/ngx-$RANDOM
  mkdir -p "$d/root/build" "$d/cache"
  printf '%s\n' "$1" > "$d/nginx-build.conf"
  NGINX_BUILD_SOURCE_ONLY=1 NGINX_BUILD_ROOT="$d/root" NGINX_BUILD_CACHE="$d/cache" NGINX_BUILD_CONF="$d/nginx-build.conf" \
    NGINX_BUILD_UNIT_DIR="$d/units" SETUP_BUILD_MIRROR=off NGINX_BUILD_PIDFILE="$d/nginx.pid" \
    NGINX_BUILD_NGINX_CONF="${NGINX_BUILD_NGINX_CONF:-$d/etc/nginx.conf}" NGINX_BUILD_TMPFILES="$d/tmpfiles.conf" \
    bash -c 'source "$1/tools/nginx-build.sh"; set +eE; trap - ERR; eval "$2"' _ "$ROOT" "$2" 2>&1
}

# Static wiring: the tools record nolbr / noperf, run perf2bolt in its one
# (branch-record) mode, keep the rollback, and the retune / --optimize
# gates skip what cannot work.
for t in nginx php; do
  f=$ROOT/tools/$t-build.sh
  b=$(sed -n '/^cmd_bolt() {/,/^}/p' "$f")
  check "$t cmd_bolt: profiles through bolt_record and records nolbr / noperf" \
    bash -c 'grep -q "bolt_record " <<<"$1" && grep -q "4) .*nolbr" <<<"$1" && grep -q "5) .*noperf" <<<"$1"' _ "$b"
  check "$t cmd_bolt: bolt_record gets no BOLT_NOLBR option" \
    bash -c 'grep -qF "bolt_record \"\$perf\" \"\$work/perf.data\" \"\$work/perf.log\" \"\$secs\" || rc=\$?" <<<"$1"' _ "$b"
  check "$t cmd_bolt: perf2bolt has no -nl mode (no P2B_MODE)" bash -c 'grep -qF "\"\$p2b\" -p \"\$work/perf.data\"" <<<"$1" && ! grep -q "P2B_MODE\|-nl" <<<"$1"' _ "$b"
  check "$t cmd_bolt: no BOLT_MODE" bash -c '! grep -q "BOLT_MODE" <<<"$1"' _ "$b"
  check "$t cmd_bolt: the GNU_STACK check stays" bash -c 'grep -q bolt_stack_check <<<"$1"' _ "$b"
  # No live build records bolt_mode= any more (php 1.22.36, nginx 1.22.43).
  check "$t: no bolt_mode= handling is left in the tool" bash -c '! grep -q "bolt_mode" "$1"' _ "$f"
  check "$t retune: retries only when bolt_retry_due (one argument)" \
    bash -c 'sed -n "/^cmd_retune() {/,/^}/p;/^retune_ver() {/,/^}/p" "$1" | grep -qE "bolt_retry_due \"\\\$\(info_get .*bolt\)\" &&"' _ "$f"
done
# PHP PGO (1.22.48) and BOLT: the PGO pass comes first, BOLT then works on
# the PGO binary; a host without branch records stays PGO-only (sampled,
# non-LBR BOLT on top of PGO measured slower on the EPYC 7401P).
rb=$(sed -n '/^retune_ver() {/,/^}/p' "$ROOT/tools/php-build.sh")
check "php retune: the PGO retry precedes the BOLT retry" \
  bash -c '(( $(grep -n "bash \"\$SELF\" pgo " <<<"$1" | cut -d: -f1) < $(grep -n "bash \"\$SELF\" bolt " <<<"$1" | cut -d: -f1) ))' _ "$rb"
# `retune` (1.22.50; queued by --upgrade-php): the PGO/BOLT retries, never
# a build of a newer release, never on another CPU.
check "php retune runs retune_ver" \
  bash -c 'sed -n "/^cmd_retune() {/,/^}/p" "$1" | grep -qx "  retune_ver \"\$ver\""' _ "$ROOT/tools/php-build.sh"
for f in "$ROOT"/tools/nginx-build.sh "$ROOT"/tools/php-build.sh "$ROOT"/tools/valkey-build.sh; do
  rt=$(sed -n '/^cmd_retune() {/,/^}/p' "$f")
  check "${f##*/} retune: gated on the CPU fingerprint" bash -c 'grep -q cpu_fingerprint_matches <<<"$1"' _ "$rt"
  check "${f##*/} retune: never builds, rebuilds or refreshes" bash -c '! grep -qE "self (build|rebuild)|SELF\" (build|rebuild|refresh)|cmd_build|setup-.*-build@" <<<"$1"' _ "$rt"
done
ab=$(sed -n '/^cmd_activate_pgo() {/,/^}/p' "$ROOT/tools/php-build.sh")
check "php activate-pgo: nolbr / noperf carry over, anything else is BOLT-due (bolt=0)" \
  bash -c '[[ $1 == *"nolbr|noperf) info_put \"\$st/build.info\" bolt \"\$b\" ;;"* && $1 == *"*) info_put \"\$st/build.info\" bolt 0 ;;"* ]]' _ "$ab"
check "php activate-pgo: never swaps the CLI" bash -c '! grep -qE "(^|[^s])bin/php" <<<"$1"' _ "$ab"
check "php: the PGO pass never samples with perf (no non-LBR BOLT path)" \
  bash -c '! sed -n "/^cmd_pgo_run() {/,/^}/p" "$1" | grep -qE "perf|bolt_record|-nl"' _ "$ROOT/tools/php-build.sh"
check "php cmd_bolt: still only branch records (-j any,u through bolt_record)" \
  bash -c 'grep -q "\"\$perf\" record -q -e cycles:u -j any,u" "$1"' _ "$ROOT/tools/build-common.sh"
check "no BOLT_NOLBR variable, P2B_MODE or BOLT_MODE is left in the tools or the lib gates" \
  bash -c '! grep -nE "\\\$\{?BOLT_NOLBR|P2B_MODE|BOLT_MODE" "$1"/tools/build-common.sh "$1"/tools/nginx-build.sh "$1"/tools/php-build.sh "$1"/lib/nginx-build.sh "$1"/lib/php-build.sh' _ "$ROOT"
check "conf files no longer ship BOLT_NOLBR" \
  bash -c '! grep -q "^BOLT_NOLBR=" "$1/php-build.conf" && ! grep -q "^BOLT_NOLBR=" "$1/nginx-build.conf"' _ "$ROOT"

# lib/php-build.sh: the --optimize gate
pbd() { # bolt-value conf-text
  local d=$TMP/pbd-$RANDOM
  mkdir -p "$d/8.5"
  printf 'bolt=%s\n' "$1" > "$d/8.5/build.info"
  printf '%s\n' "$2" > "$d/php-build.conf"
  bash -c 'eval "$(sed -n "/^php_build_bolt_state()/p; /^php_build_bolt_due()/,/^}/p" "$1/lib/php-build.sh")"
    PHP_BUILD_ROOT=$2 PHP_BUILD_CONF_FILE=$2/php-build.conf; php_build_bolt_due 8.5' _ "$ROOT" "$d"
}
check "lib php_build_bolt_due: bolt=0 is due" pbd 0 ""
check "lib php_build_bolt_due: bolt=nolbr is not" not pbd nolbr ""
check "lib php_build_bolt_due: bolt=nolbr is not, even with a leftover BOLT_NOLBR=1" not pbd nolbr 'BOLT_NOLBR="1" # opt-in'
check "lib php_build_bolt_due: bolt=nolbr is not, even with env PHP_BUILD_BOLT_NOLBR=1" \
  not env PHP_BUILD_BOLT_NOLBR=1 bash -c "$(declare -f pbd); TMP=\$1 ROOT=\$2 pbd nolbr BOLT_NOLBR=0" _ "$TMP" "$ROOT"
check "lib php_build_bolt_due: bolt=noperf is not" not pbd noperf ""
nbg() { # bolt-state conf-text [env NOLBR] -> report lines, "tool bolt" when the tool ran
  local d=$TMP/nbg-$RANDOM
  mkdir -p "$d/build"
  printf 'bolt=%s\n' "$1" > "$d/build/build.info"
  printf '%s\n' "$2" > "$d/nginx-build.conf"
  env ${3+NGINX_BUILD_BOLT_NOLBR="$3"} bash -c 'eval "$(sed -n "/^nginx_build_bolted()/p; /^_nginx_build_bolt_state()/p; /^_nginx_build_bolt() {/,/^}/p" "$1/lib/nginx-build.sh")"
    NGINX_ROOT=$2 NGINX_BUILD_CONF_FILE=$2/nginx-build.conf
    systemctl() { return 0; }
    nginx_build_run_tool() { echo "tool $2"; NGINX_BUILD_LAST_OUT=""; return 0; }
    rep() { echo "report $*"; }
    _nginx_build_bolt rep' _ "$ROOT" "$d"
}
check "lib nginx BOLT gate: bolt=nolbr does not run the tool" \
  bash -c '[[ $1 == *"BOLT not possible"* && $1 == *"bolt=nolbr"* && $1 != *"tool bolt"* ]]' _ "$(nbg nolbr "")"
check "lib nginx BOLT gate: a leftover BOLT_NOLBR=1 in the conf does not run it either" \
  bash -c '[[ $1 != *"tool bolt"* && $1 != *BOLT_NOLBR* ]]' _ "$(nbg nolbr BOLT_NOLBR=1)"
check "lib nginx BOLT gate: nor does env NGINX_BUILD_BOLT_NOLBR=1" \
  bash -c '[[ $1 != *"tool bolt"* ]]' _ "$(nbg nolbr "" 1)"
check "lib nginx BOLT gate: bolt=noperf does not run the tool" \
  bash -c '[[ $1 == *"bolt=noperf"* && $1 != *"tool bolt"* ]]' _ "$(nbg noperf "")"
check "lib nginx BOLT gate: bolt=0 runs the tool" bash -c '[[ $1 == *"tool bolt"* ]]' _ "$(nbg 0 "")"

# ---------------------------------------------------------------------------
# nginx check: a BOLT state the build recorded keeps the build current.
# ---------------------------------------------------------------------------
nck() { # conf-text build.info-extra -> cmd_check output
  tnb "$1" 'resolve_all() { :; }; cpu_fingerprint_matches() { return 0; }
    { printf "recipe=%s\ntls_opts=%s\n" "$BUILD_RECIPE" "$(tls_key aws-lc)"; printf "%b" "'"$2"'"; } > "$STATE/build.info"; ( cmd_check ); echo "rc=$?"'
}
check "nginx check: a branch-record BOLT (bolt=1) is current" \
  bash -c '[[ $1 == *current* && $1 == *rc=0* ]]' _ "$(nck '' 'bolt=1\n')"
check "nginx check: a build marked bolt=nolbr is current" \
  bash -c '[[ $1 == *current* && $1 == *rc=0* ]]' _ "$(nck '' 'bolt=nolbr\n')"

# ---------------------------------------------------------------------------
# F10: an invalid TLS_LIB never makes pre/status die; build and check refuse
# it; a CPU rebuild uses the recorded values.  A KTLS= line left in an
# operator's conf (the option was removed in 1.22.5) is ignored.
# ---------------------------------------------------------------------------
out=$(tnb $'TLS_LIB=libressl\nKTLS=1' 'printf "loaded %s|%s\n" "$TLS_LIB" "${COMPONENTS[*]}"; printf "invalid=%s\n" "$CONF_INVALID"')
check "nginx conf: an invalid TLS_LIB loads with the default (no die at source time)" \
  bash -c 'l=$(grep "^loaded" <<<"$1"); [[ $l == "loaded aws-lc|"* ]]' _ "$out"
check "nginx conf: the invalid value is recorded; a leftover KTLS= line is not" \
  bash -c '[[ $1 == *"TLS_LIB=libressl: expected aws-lc"* && $1 != *KTLS* ]]' _ "$out"
out=$(tnb 'TLS_LIB=libressl' 'printf "nginx=1.29.0\nllvm=20\nrecipe=1\nbolt=0\n" > "$STATE/build.info"; master_pid() { return 1; }; cpu_fingerprint_matches() { return 0; }; ( cmd_status ); echo "rc=$?"')
check "nginx status: an invalid TLS_LIB only warns (exit 0)" \
  bash -c '[[ $1 == *"TLS_LIB=libressl: expected aws-lc"* && $1 == *rc=0* ]]' _ "$out"
out=$(tnb 'TLS_LIB=libressl' 'mkdir -p "$SBIN"; printf "#!/bin/sh\nexit 0\n" > "$SBIN/nginx"; chmod +x "$SBIN/nginx"; : > "$STATE/build.info"
  cpu_fingerprint_matches() { return 0; }; apply_tmpfiles() { :; }; conf_test() { return 0; }
  ( cmd_pre ); echo "rc=$?"')
check "nginx pre (ExecStartPre): an invalid TLS_LIB warns and nginx starts (exit 0)" \
  bash -c '[[ $1 == *"TLS_LIB=libressl"* && $1 == *rc=0* ]]' _ "$out"
out=$(tnb 'TLS_LIB=libressl' 'printf "recipe=%s\n" "$BUILD_RECIPE" > "$STATE/build.info"; resolve_all() { :; }; cpu_fingerprint_matches() { return 0; }; ( cmd_check ); echo "rc=$?"')
check "nginx check: an invalid TLS_LIB is refused (exit 1, not 0 or 10)" \
  bash -c '[[ $1 == *"ERROR: nginx-build.conf: TLS_LIB=libressl"* && $1 == *rc=1* ]]' _ "$out"
out=$(NGINX_BUILD_CI=1 tnb 'TLS_LIB=libressl' 'ensure_packages() { :; }; build_deprioritize() { echo deprioritized; }; ( cmd_build normal ); echo "rc=$?"')
check "nginx build: an invalid TLS_LIB stops the build before any work" \
  bash -c '[[ $1 == *"ERROR: nginx-build.conf: TLS_LIB=libressl"* && $1 == *rc=1* && $1 != *deprioritized* ]]' _ "$out"
out=$(NGINX_BUILD_CI=1 tnb 'TLS_LIB=libressl' 'printf "tls_lib=aws-lc\n" > "$STATE/build.info"; ensure_packages() { :; }; build_deprioritize() { echo "deprioritized $TLS_LIB"; exit 0; }; ( cmd_build cpu ); echo "rc=$?"')
check "nginx build cpu: a CPU rebuild ignores the invalid conf and builds aws-lc" \
  bash -c '[[ $1 == *"deprioritized aws-lc"* && $1 != *ERROR* ]]' _ "$out"
check "php: an invalid PHP_BUILD_MALLOC does not stop the tool from loading (pre/status keep working)" \
  bash -c 'PHP_BUILD_MALLOC=tcmalloc PHP_BUILD_SOURCE_ONLY=1 PHP_BUILD_ROOT=$2 bash -c "source \"\$1\"; echo loaded" _ "$1/tools/php-build.sh" 2>&1 | grep -qx loaded' _ "$ROOT" "$TMP/php-root"
# lib: a `check` exit other than 0/10 is a FAILED line, not "build is current".
nbe() { # check-exit -> report lines
  local d=$TMP/nbe-$RANDOM
  mkdir -p "$d/build" "$d/sbin"
  : > "$d/build/build.info"; printf '#!/bin/sh\nexit 0\n' > "$d/sbin/nginx"; chmod +x "$d/sbin/nginx"
  printf '#!/bin/sh\ncase $1 in check) [ "%s" = 1 ] && { echo "ERROR: nginx-build.conf: TLS_LIB=libressl: expected aws-lc" >&2; exit 1; }; [ "%s" = 10 ] && echo "stale: nginx 1.29.0 -> 1.29.1"; exit %s ;; status) echo "nginx: build 1.29.0" ;; esac\nexit 0\n' "$1" "$1" "$1" > "$d/tool"
  chmod +x "$d/tool"
  bash -c 'eval "$(sed -n "/^nginx_build_ensure() {/,/^}/p" "$1/lib/nginx-build.sh")"
    eval "$(sed -n "/^build_reason_line() {/,/^}/p" "$1/lib/common.sh")"
    NGINX_ROOT=$2 NGINX_BIN=$2/sbin/nginx NGINX_BUILD_TOOL=$2/tool
    for f in nginx_build_install_tools _nginx_build_lock _nginx_build_report_disabled nginx_build_install_units \
      _nginx_build_enable_if_running _nginx_build_disabled_seen _nginx_build_unlock _nginx_build_bolt _nginx_build_unit_limits; do eval "$f() { :; }"; done
    _nginx_build_ensure_running() { :; }
    _nginx_build_stage() { echo "report STAGE"; }
    rep() { echo "report $*"; }
    nginx_build_ensure full optimize rep; echo "rc=$?"' _ "$ROOT" "$d"
}
out=$(nbe 1)
check "lib nginx_build_ensure: a failing check is reported as FAILED with the tool's reason" \
  bash -c '[[ $1 == *"FAILED: nginx: the build check failed (exit 1: nginx-build.conf: TLS_LIB=libressl"* && $1 != *STAGE* ]]' _ "$out"
check "lib nginx_build_ensure: a current build (check 0) reports no failure" \
  bash -c '[[ $1 != *FAILED* && $1 == *"build is current"* ]]' _ "$(nbe 0)"
check "lib nginx_build_ensure: check 2 (current, a lookup failed) is current, not FAILED (1.22.47)" \
  bash -c '[[ $1 != *FAILED* && $1 == *"a release lookup failed"* && $1 != *STAGE* && $1 == *rc=0* ]]' _ "$(nbe 2)"
out=$(nbe 10)
check "lib nginx_build_ensure: a stale build names the serving version and the reason (1.22.41)" \
  bash -c '[[ $1 == *"report - nginx: rebuilding (now: build 1.29.0) because nginx 1.29.0 -> 1.29.1"* && $1 == *STAGE* ]]' _ "$out"

# 1.22.106: a changed unit limit together with a new build.  nul CASE...:
#   limit  LimitNOFILE changed      umask  UMask changed too    same   nothing changed
#   nobuild  the build is current   failbuild  the build fails  refuse prlimit fails   down  nginx is stopped
# -> the calls that matter, in order, and the status.
nul() {
  local d=${NUL_DIR:-$(mktemp -d "$TMP/nul.XXXXXX")}
  mkdir -p "$d/build" "$d/sbin"; : > "$d/build/build.info"; : > "$d/log"; [[ -f $d/since ]] || echo 100 > "$d/since"
  printf '#!/bin/sh\nexit 0\n' > "$d/sbin/nginx"
  printf '#!/bin/sh\n[ "$1" = check ] && exit %s\nexit 0\n' "$([[ " $* " == *" nobuild "* ]] && echo 0 || echo 10)" > "$d/tool"
  chmod +x "$d/sbin/nginx" "$d/tool"
  [[ -f $d/unit ]] || printf 'Type=forking\nLimitNOFILE=524288\nUMask=0027\n' > "$d/unit"
  # shellcheck disable=SC2016
  bash -c 'set -uo pipefail; M=" $3 "; D=$2
    for f in nginx_build_install_units _nginx_unit_restart_done _nginx_build_unit_limits _nginx_build_activate nginx_build_ensure _nginx_build_ensure_running; do
      eval "$(sed -n "/^$f() {/,/^}/p" "$1/lib/nginx-build.sh")"; done
    for f in nginx_build_install_tools _nginx_build_lock _nginx_build_report_disabled _nginx_build_enable_if_running build_reason_line \
      _nginx_build_disabled_seen _nginx_build_unlock _nginx_build_bolt _nginx_build_report_notes setup_build_install_shared_units \
      nginx_build_unit_text; do eval "$f() { :; }"; done
    rep() { [[ $* != *"wait for the next successful run or nginx restart"* ]] || echo waits >> "$D/log"; }
    NGINX_ROOT=$D NGINX_BIN=$D/sbin/nginx NGINX_BUILD_TOOL=$D/tool NGINX_UNIT_FILE=$D/unit NGINX_BUILD_UNIT=$D/bunit NGINX_BUILD_LAST_OUT=""
    : > "$D/bunit"
    nginx_unit_text() { case $M in *" limit "*) printf "Type=forking\nLimitNOFILE=1048576\nUMask=0027\n" ;;
      *" umask "*) printf "Type=forking\nLimitNOFILE=1048576\nUMask=0022\n" ;;
      *" limit2 "*) printf "Type=forking\nLimitNOFILE=2097152\nUMask=0022\n" ;; *) cat "$D/unit" ;; esac; }
    setup_build_write() { cmp -s "$1" <(printf "%s\n" "$2") && return 1; printf "%s\n" "$2" > "$1"; }
    systemctl() { case $* in
      "is-active -q nginx.service") [[ $M != *" down "* ]] ;;
      *ActiveEnter*) cat "$D/since" ;; *MainPID*) echo 4242 ;; *LimitNOFILESoft*|*LimitNOFILE*) echo 1048576 ;;
      restart*|start*) echo "$1" >> "$D/log"; echo 200 > "$D/since" ;; esac; }
    prlimit() { [[ $M != *" refuse "* ]] || return 1; echo "prlimit $*" >> "$D/log"; }
    _nginx_build_stage() { echo build >> "$D/log"; [[ $M != *" failbuild "* ]]; }
    nginx_build_run_tool() { echo activate >> "$D/log"; }
    rc=0; nginx_build_ensure full optimize rep || rc=1
    printf "%s rc=%s" "$(paste -sd, "$D/log")" "$rc"' _ "$ROOT" "$d" "$*" 2>/dev/null
}
check "unit limit + new build: set on the running master before the upgrade, no restart" \
  test "$(nul limit)" = "prlimit --pid 4242 --nofile=1048576:1048576,build,activate rc=0"
check "unit limit + new build: a refused prlimit restarts once, as without a build" test "$(nul limit refuse)" = "build,activate,restart rc=0"
check "unit limit + failed build: the limit is not lost, nothing restarts" \
  test "$(nul limit failbuild)" = "prlimit --pid 4242 --nofile=1048576:1048576,build rc=1"
check "unit UMask + new build: one restart after the activation" test "$(nul umask)" = "build,activate,restart rc=0"
check "unit UMask + failed build: no restart, the report says the change waits" test "$(nul umask failbuild)" = "build,waits rc=1"
# 1.22.107: the change a failed build left waiting is applied by the next run.
NUL_DIR=$TMP/nul-pend; nul umask failbuild >/dev/null
check "unit UMask + failed build: still waiting after another failed build" test "$(NUL_DIR=$NUL_DIR nul umask failbuild)" = "build,waits rc=1"
check "... the next run with a build restarts once after it" test "$(NUL_DIR=$NUL_DIR nul umask)" = "build,activate,restart rc=0"
check "... and the one after that not" test "$(NUL_DIR=$NUL_DIR nul umask nobuild)" = " rc=0"
NUL_DIR=$TMP/nul-pend2; nul umask failbuild >/dev/null
check "unit UMask + failed build: a current build next time restarts once" test "$(NUL_DIR=$NUL_DIR nul umask nobuild)" = "restart rc=0"
NUL_DIR=$TMP/nul-pend3; nul umask failbuild >/dev/null; echo 300 > "$NUL_DIR/since"
check "unit UMask + failed build: an nginx restarted since needs no other restart" \
  bash -c '[[ $1 == " rc=0" && ! -e $2/unit-restart-pending ]]' _ "$(NUL_DIR=$NUL_DIR nul umask nobuild)" "$NUL_DIR"
NUL_DIR=$TMP/nul-pend4; nul umask failbuild >/dev/null
check "unit UMask + failed build: then the limit changes too: one restart, no prlimit" test "$(NUL_DIR=$NUL_DIR nul limit2)" = "build,activate,restart rc=0"
NUL_DIR=$TMP/nul-pend5; nul limit failbuild >/dev/null
check "unit limit + failed build: set at once, nothing waits" bash -c '[[ $1 == " rc=0" ]]' _ "$(NUL_DIR=$NUL_DIR nul limit nobuild)"
unset NUL_DIR
check "unit unchanged + failed build: no such line" test "$(nul same failbuild)" = "build rc=1"
check "unit unchanged + new build: no prlimit, no restart" test "$(nul same)" = "build,activate rc=0"
check "unit limit + stopped nginx: neither" test "$(nul limit down)" = "build,activate rc=0"
check "unit limit, current build: the one restart, as before" test "$(nul limit nobuild)" = "restart rc=0"

brl() { bash -c 'eval "$(sed -n "/^build_reason_line() {/,/^}/p" "$1/lib/common.sh")"; build_reason_line "$2" "$3" "$4"' _ "$ROOT" "$@"; }
check "build_reason_line: a fresh host says none installed" test "$(brl "PHP 8.5" "" "stale: no build")" = "PHP 8.5: building (none installed)"
check "build_reason_line: a stale build names what serves and why" \
  test "$(brl Valkey "valkey 9.0.4" "stale: valkey 9.0.4 -> 9.0.5")" = "Valkey: rebuilding (now: valkey 9.0.4) because valkey 9.0.4 -> 9.0.5"
check "build_reason_line: the serving line drops its own prefix and the extension list" \
  test "$(brl "PHP 8.5" "PHP 8.5: build 8.5.13 (clang 23), bolt=1, exts=ctype,curl" "stale: redis none -> 6.3.0")" = "PHP 8.5: rebuilding (now: build 8.5.13 (clang 23), bolt=1) because redis none -> 6.3.0"

# 1.22.41: the heartbeat prints while a long step runs, stops at once, and a
# caller inside $(...) does not wait for it.  The first tick may read 1-3 s: the
# elapsed time is whole seconds from `date +%s`, and a busy CI runner adds
# its own delay (1.22.66 CI).  Stop is tried with a 30 s tick and may take a few
# seconds: one second passed by chance when the clock moved on in between.
hb() {
  bash -c '_timestamp() { :; }; C_BLUE=; C_RESET=
    eval "$(sed -n "/^info() /p" "$1/lib/common.sh")"
    eval "$(awk "/^HEARTBEAT_PID=/{f=1} f{print} f&&/^heartbeat_stop\\(\\)/{g=1} g&&/^}/{exit}" "$1/lib/common.sh")"
    SETUP_HEARTBEAT_SECS=1
    x=$( heartbeat_start "PHP 8.5: build" /x.log; sleep 2.5; heartbeat_stop; echo captured )
    SETUP_HEARTBEAT_SECS=30
    echo "x=$x"; t=$(date +%s); heartbeat_start t; heartbeat_stop; t=$(( $(date +%s) - t )); echo "stop=$(( t < 10 ? 0 : t ))"' _ "$ROOT" 2>&1
}
out=$(hb)
check "heartbeat: prints the label, elapsed seconds and log while running" \
  bash -c '[[ $1 == *"PHP 8.5: build: still running ("[1-3]" s; log: /x.log)"* ]]' _ "$out"
check "heartbeat: a caller in \$(...) returns its own output" bash -c '[[ $1 == *"x=captured"* ]]' _ "$out"
check "heartbeat: stop returns at once" bash -c '[[ $1 == *"stop=0"* ]]' _ "$out"
# 1.22.107: a kill -9 of the run: the ticker holds neither lock and ends.
hb_kill() { # -> locks= and ticker=
  local d=$TMP/hbk p
  mkdir -p "$d"
  cat > "$d/run.sh" <<'EOF'
_timestamp() { :; }; C_BLUE=; C_RESET=
eval "$(sed -n "/^info() /p" "$1/lib/common.sh")"
eval "$(awk '/^HEARTBEAT_PID=/{f=1} f{print} f&&/^heartbeat_stop\(\)/{g=1} g&&/^}/{exit}' "$1/lib/common.sh")"
exec 9>"$2/run"; flock 9
exec {NGINX_BUILD_LOCK_FD}>"$2/build"; flock "$NGINX_BUILD_LOCK_FD"
SETUP_HEARTBEAT_SECS=1
heartbeat_start test; echo "$HEARTBEAT_PID" > "$2/pid"; sleep 0.3
kill -9 $$
EOF
  bash "$d/run.sh" "$ROOT" "$d" >/dev/null 2>&1 || true
  p=$(cat "$d/pid")
  printf 'locks=%s ' "$(flock -n "$d/run" flock -n "$d/build" echo free || echo held)"
  for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$p" 2>/dev/null || { printf 'ticker=ended'; return 0; }; sleep 0.5; done
  kill "$p"; printf 'ticker=runs'
}
check "heartbeat: after a kill -9 of the run no lock is held and the ticker ends" test "$(hb_kill 2>/dev/null)" = "locks=free ticker=ended"
check "--optimize passes the live reporter to the three build ensures" \
  test "$(grep -cE '(nginx_build_ensure full|php_build_ensure "\$ver" full|valkey_build_ensure full) optimize opt_report_live' "$ROOT/lib/service-optimizers.sh")" -eq 3

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
