#!/usr/bin/env bash
# Unit tests for the optional Anubis gate (1.22.51): tools/anubis-build.sh
# (the GOAMD64 level from the CPU flags, the runtime sizing from the
# hardware, the hardened unit text, the staleness check, the crawler-list
# validation) and lib/anubis.sh (option precedence and parsing, the memory
# booking, the available/ -> enabled/ include sync, the dry-run plan line).
# No root, no network, no services: every path is a test hook under a
# private /tmp directory and the tool runs sourced in subshells.
# Usage: bash tests/unit/t-anubis.sh
# shellcheck disable=SC1090,SC1091,SC2034,SC2016
set -Eeuo pipefail
# tests/test-tuning.sh sources unit files after setup.sh; run fresh instead.
if [[ -n ${SCRIPT_VERSION:-} ]]; then
  exec bash "${BASH_SOURCE[0]}"
fi

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
PASS=0
FAIL=0
TMP=$(mktemp -d /tmp/setup-test-anubis.XXXXXX)
trap 'rm -rf -- "$TMP"' EXIT
t_pass() { PASS=$((PASS + 1)); printf 'PASS  %s\n' "$*"; }
t_fail() {
  FAIL=$((FAIL + 1))
  printf 'FAIL  %s\n' "$*"
  printf '::error file=tests/unit/t-anubis.sh,title=Anubis test failed::%s\n' "$*"
}
check() { local d=$1; shift; if "$@"; then t_pass "$d"; else t_fail "$d"; fi; }
has() { [[ $1 == *"$2"* ]]; }
lacks() { [[ $1 != *"$2"* ]]; }
line() { grep -qxF -- "$2" <<<"$1"; }

# ------------------------------------------------------------ the tool
CPU=$ROOT/tests/fixtures/cpuinfo
sed 's/ avx2//; s/ bmi2//' "$CPU/x86-a" > "$TMP/cpu-v2"
sed 's/ avx2//; s/ bmi2//; s/ sse4_2//; s/ popcnt//' "$CPU/x86-a" > "$TMP/cpu-v1"
printf 'MemTotal:       %s kB\n' 1048576 > "$TMP/mem-1g"
printf 'MemTotal:       %s kB\n' 8388608 > "$TMP/mem-8g"
printf 'MemTotal:       %s kB\n' 67108864 > "$TMP/mem-64g"

# tool CMD... : runs CMD in a subshell with the tool sourced and its paths
# under TMP (env vars of the caller pass through).
tool() {
  ( export ANUBIS_BUILD_SOURCE_ONLY=1 ANUBIS_BUILD_ROOT=$TMP/root ANUBIS_BUILD_CACHE=$TMP/cache \
      ANUBIS_BUILD_ETC=$TMP/etc ANUBIS_BUILD_UNIT_DIR=$TMP/units ANUBIS_BUILD_NGINX=$TMP/nginx \
      ANUBIS_BUILD_CONF=$ROOT/anubis-build.conf ANUBIS_BUILD_ARCH=${ARCH:-amd64}
    . "$ROOT/tools/anubis-build.sh"; set +eE; trap - ERR
    say() { printf '%s\n' "$*" >&2; }
    "$@" )
}
lvl() { SETUP_CPUINFO=$1 tool cpu_level 2>/dev/null; }
check "cpu_level: AVX2/BMI2/FMA CPU builds GOAMD64 v3" test "$(lvl "$CPU/x86-a")" = v3
check "cpu_level: no AVX2 -> v2" test "$(lvl "$TMP/cpu-v2")" = v2
check "cpu_level: no SSE4.2/POPCNT -> v1" test "$(lvl "$TMP/cpu-v1")" = v1
check "cpu_level: arm64 has no GOAMD64 level" test "$(ARCH=arm64 lvl "$CPU/arm64")" = -
check "every x86 fixture of the suite (real CPUs) is v3" \
  bash -c 'for f in "$1"/x86-*; do [[ $(SETUP_CPUINFO=$f ANUBIS_BUILD_SOURCE_ONLY=1 ANUBIS_BUILD_ARCH=amd64 ANUBIS_BUILD_CONF=$2 bash -c ". \"\$0\"; cpu_level" "$3") == v3 ]] || exit 1; done' _ "$CPU" "$ROOT/anubis-build.conf" "$ROOT/tools/anubis-build.sh"

memlim() { SETUP_MEMINFO=$1 tool rt_memlimit_mb; }
check "GOMEMLIMIT is RAM/32 clamped to 64..512 MiB (1, 8, 64 GiB)" \
  test "$(memlim "$TMP/mem-1g"),$(memlim "$TMP/mem-8g"),$(memlim "$TMP/mem-64g")" = "64,256,512"
procs() { local n=$1; tool eval "build_cpus() { printf $n; }; rt_gomaxprocs"; }
check "GOMAXPROCS is half the CPUs, 1..4 (1, 6, 12 CPUs)" test "$(procs 1),$(procs 6),$(procs 12)" = "1,3,4"

U=$(SETUP_MEMINFO=$TMP/mem-8g tool eval 'build_cpus() { printf 6; }; unit_text')
check "unit: marker line first (ownership)" test "$(head -1 <<<"$U")" = "# setup-anubis-unit 1.22"
check "unit: sized from the hardware (GOMAXPROCS 3, GOMEMLIMIT 256MiB, MemoryMax 512M)" \
  bash -c 'grep -qx "Environment=SOCKET_MODE=0660 GOMAXPROCS=3 GOMEMLIMIT=256MiB GOGC=200" <<<"$1" && grep -qx "MemoryMax=512M" <<<"$1"' _ "$U"
for l in User=anubis RuntimeDirectory=anubis RuntimeDirectoryMode=0750 RestrictAddressFamilies=AF_UNIX \
         NoNewPrivileges=yes CapabilityBoundingSet= ProtectSystem=strict MemoryDenyWriteExecute=yes \
         SystemCallFilter=@system-service SystemCallFilter=~@privileged SystemCallErrorNumber=EPERM; do
  check "unit: $l" line "$U" "$l"
done
check "unit: no network family, no writable path, no capability" \
  bash -c '! grep -qE "AF_INET|ReadWritePaths|AmbientCapabilities=.+|CapabilityBoundingSet=.+" <<<"$1"' _ "$U"

# check: 10 when stale, 0 when current
mkdir -p "$TMP/root/bin"
COMMIT=$(sed -n 's/^ANUBIS_COMMIT=//p' "$ROOT/anubis-build.conf")
printf '#!/bin/sh\n' > "$TMP/root/bin/anubis-x-v3"; chmod 755 "$TMP/root/bin/anubis-x-v3"
ln -sfn bin/anubis-x-v3 "$TMP/root/anubis"
SUM=$(sha256sum "$TMP/root/bin/anubis-x-v3" | awk '{print $1}')
info() { printf 'commit=%s\nlevel=%s\nsha256=%s\nversion=1.28.2-uss\n' "$1" "$2" "$3" > "$TMP/root/build.info"; }
ck() { local rc=0; SETUP_CPUINFO=${1:-$CPU/x86-a} tool cmd_check >/dev/null 2>&1 || rc=$?; printf %s "$rc"; }
info "$COMMIT" v3 "$SUM"; check "check: pinned commit, CPU level and hash -> current (0)" test "$(ck)" = 0
info deadbeef v3 "$SUM"; check "check: another commit -> stale (10)" test "$(ck)" = 10
info "$COMMIT" v3 "$SUM"; check "check: a v3 binary on a v2 CPU (moved host) -> stale" test "$(ck "$TMP/cpu-v2")" = 10
info "$COMMIT" v2 "$SUM"; check "check: a v2 binary on a v3 CPU -> rebuilt for v3" test "$(ck)" = 10
info "$COMMIT" v3 0000;   check "check: binary hash differs from build.info -> stale" test "$(ck)" = 10
rm -f "$TMP/root/anubis"; check "check: no binary -> stale" test "$(ck)" = 10

# seo_extract: strict CIDRs only
cat > "$TMP/seo.json" <<'EOF'
{"creationTime":"x","prefixes":[{"ipv4Prefix":"192.0.2.0/24"},{"ipv6Prefix":"2001:DB8:1::/48"},
 {"ipv4Prefix":"198.51.100.0/33"},{"ipv4Prefix":"256.1.1.0/24"},{"ipv4Prefix":"203.0.113.0/24; deny all"},
 {"ipv6Prefix":"2001:db8::/129"},{"ipv6Prefix":"include /etc/passwd"},{"ipv4Prefix":"example.com/24"},
 {"ipv6Prefix":"2001:::1/64"},{"ipv6Prefix":"2001:db8::1::/64"},{"ipv6Prefix":"2001:db8:1/48"},
 {"ipv6Prefix":"2001:db8:0:0:0:0:0:1/128"},{"ipv4Prefix":"203.0.113.0/24"}]}
EOF
SEO=$(tool seo_extract "$TMP/seo.json" 2>/dev/null || true)
# (an invalid range reaching the geo file fails nginx -t, and the whole
# update is rolled back: one bad entry must not cost the fresh list)
check "seo: valid ranges kept, IPv6 lower-cased, malformed IPv6 (:::, two ::, too few groups) dropped" \
  test "$(printf '%s,' $SEO)" = "192.0.2.0/24,2001:db8:1::/48,2001:db8:0:0:0:0:0:1/128,203.0.113.0/24,"
printf '{"prefixes":[]}' > "$TMP/empty.json"; printf 'not json' > "$TMP/bad.json"
r1=0; tool seo_extract "$TMP/empty.json" >/dev/null 2>&1 || r1=$?
r2=0; tool seo_extract "$TMP/bad.json" >/dev/null 2>&1 || r2=$?
check "seo: an empty or malformed list fails (the last good list stays)" test "$r1,$r2" = "1,1"
check "seo: a failed engine keeps its cached list (no drop to zero)" \
  bash -c 'grep -q "keeping its last list" "$1"' _ "$ROOT/tools/anubis-build.sh"
check "build: the Go build is deprioritized like the other builds (OOM score, ionice)" \
  bash -c 'grep -q "^    build_deprioritize$" "$1"' _ "$ROOT/tools/anubis-build.sh"
check "ensure: a rollback restores the previous build.info with the binary" \
  bash -c 'grep -q "cp -pf \"\$INFO\" \"\$INFO.prev\"" "$1" && grep -q "mv -f \"\$INFO.prev\" \"\$INFO\"" "$1"' _ "$ROOT/tools/anubis-build.sh"

# ------------------------------------------------------------ lib/anubis.sh
export SETUP_TEST_SOURCE_ONLY=1 SETUP_STATE_DIR=$TMP/state SETUP_TUNING_FILE=$TMP/setup-tuning
unset ANUBIS SETUP_ANUBIS ANUBIS_CLI
source "$ROOT/setup.sh"
trap - ERR
trap 'rm -rf -- "$TMP"' EXIT
set +e

check "option: off by default" test "$( unset ANUBIS SETUP_ANUBIS; anubis_opts_load; printf %s "$ANUBIS$ANUBIS_PERSIST" )" = 00
check "option: SETUP_ANUBIS=on wins over the host file and is recorded" \
  test "$( ANUBIS=0 SETUP_ANUBIS=on; anubis_opts_load; printf %s "$ANUBIS$ANUBIS_PERSIST" )" = 11
check "option: a bad SETUP_ANUBIS is reported, not guessed" \
  test "$( SETUP_ANUBIS=maybe; anubis_opts_load; printf %s "$ANUBIS:$ANUBIS_INVALID" )" = "0:maybe"
check "option: the host file's ANUBIS=1 is kept, not re-recorded" \
  test "$( unset SETUP_ANUBIS; ANUBIS=1; anubis_opts_load; printf %s "$ANUBIS$ANUBIS_PERSIST" )" = 10
check "option: anubis= of the command line wins and is recorded" \
  test "$( ANUBIS=0 ANUBIS_CLI=on; anubis_cli_apply; printf %s "$ANUBIS$ANUBIS_PERSIST" )" = 11
check "reset: the profile reset keeps ANUBIS (RESET_KEEP_PINS)" has " ${RESET_KEEP_PINS[*]} " " ANUBIS "
check "env: an exported ANUBIS_CACHE_DIR never steers the off path's rm -rf" \
  test "$(ANUBIS_CACHE_DIR=/bogus ANUBIS_NGINX_DIR=/bogus bash -c "SETUP_TEST_SOURCE_ONLY=1; source '$ROOT/lib/anubis.sh'; printf %s \"\$ANUBIS_CACHE_DIR \$ANUBIS_NGINX_DIR\"")" = "/home/anubis_cache /etc/nginx"
check "env: a bare exported ANUBIS is dropped before the host file is read" \
  bash -c 'grep -q "|| unset ANUBIS$" "$1"' _ "$ROOT/setup.sh"
check "option: anubis=bogus dies" bash -c '! ( "$@" ) >/dev/null 2>&1' _ bash -c "source '$ROOT/setup.sh'; ANUBIS_CLI=bogus; anubis_cli_apply"
pa() { ( ANUBIS_CLI=""; parse_args "$@" >/dev/null 2>&1; printf '%s' "${ANUBIS_CLI:-none}" ); }
check "parse: --nginx anubis=on" test "$(pa --nginx anubis=on)" = on
check "parse: --nginx anubis=off" test "$(pa --nginx anubis=off)" = off
check "parse: --optimize anubis=on" test "$(pa --optimize anubis=on)" = on
check "parse: plain --nginx leaves the option alone" test "$(pa --nginx)" = none
U=$(usage 2>&1)
check "help: --nginx [anubis=on|off] documented" has "$U" "--nginx [anubis=on|off]"
check "help: --optimize ... anubis=on|off documented" has "${U#*--optimize}" "anubis=on|off"

check "memory: nothing booked when off" test "$( ANUBIS=0; anubis_mem_mb 65536 )" = 0
check "memory: GOMEMLIMIT booked when on (2, 16, 64 GiB)" \
  test "$( ANUBIS=1; printf '%s,%s,%s' "$(anubis_mem_mb 2048)" "$(anubis_mem_mb 16384)" "$(anubis_mem_mb 65536)" )" = "64,512,512"
check "memory: the plan's formula matches the tool's" \
  bash -c 'grep -q "m / 32" "$1/lib/anubis.sh" && grep -q "mem_total_mb) / 32" "$1/tools/anubis-build.sh"' _ "$ROOT"

# includes sync: available -> enabled, only the shipped files
ANUBIS_NGINX_DIR=$TMP/ng
mkdir -p "$TMP/ng/h5bp/anubis/available"
printf 'a\n' > "$TMP/ng/h5bp/anubis/available/http.conf"
printf 'b\n' > "$TMP/ng/h5bp/anubis/available/xf_server.conf"
anubis_includes_sync on; r1=$?
anubis_includes_sync on; r2=$?
check "sync on: copies available/ (changed), then nothing to do" test "$r1,$r2,$(ls "$TMP/ng/h5bp/anubis/enabled" | tr '\n' ' ')" = "0,1,http.conf xf_server.conf "
printf 'stale\n' > "$TMP/ng/h5bp/anubis/enabled/old.conf"; printf 'c\n' > "$TMP/ng/h5bp/anubis/available/http.conf"
anubis_includes_sync on; r3=$?
check "sync on: an updated file is replaced, a file no longer shipped removed" \
  test "$r3,$(cat "$TMP/ng/h5bp/anubis/enabled/http.conf"),$([[ -e $TMP/ng/h5bp/anubis/enabled/old.conf ]] && echo kept || echo gone)" = "0,c,gone"
anubis_includes_sync off; r4=$?; anubis_includes_sync off; r5=$?
check "sync off: removes the includes once, then reports nothing to do" test "$r4,$r5,$(ls "$TMP/ng/h5bp/anubis/enabled" | wc -l | tr -d ' ')" = "0,1,0"

# 1.22.52: the nginx tree sync refreshes an enabled gate before nginx -t
mkdir -p "$TMP/rf/h5bp/anubis/available" "$TMP/rf/h5bp/anubis/enabled"
printf 'zones v2\n' > "$TMP/rf/h5bp/anubis/available/http.conf"
printf 'zones v1\n' > "$TMP/rf/h5bp/anubis/enabled/http.conf"
printf 'gone\n' > "$TMP/rf/h5bp/anubis/enabled/retired.conf"
anubis_includes_refresh "$TMP/rf"
check "refresh: an enabled gate takes the tree's new copy and drops a retired one" \
  test "$(cat "$TMP/rf/h5bp/anubis/enabled/http.conf"),$(ls "$TMP/rf/h5bp/anubis/enabled" | tr '\n' ' ')" = "zones v2,http.conf "
mkdir -p "$TMP/rf2/h5bp/anubis/available"; printf 'x\n' > "$TMP/rf2/h5bp/anubis/available/http.conf"
anubis_includes_refresh "$TMP/rf2"
check "refresh: a gate that is off stays off" test "$(ls "$TMP/rf2/h5bp/anubis/enabled" 2>/dev/null | wc -l | tr -d ' ')" = 0
# 1.22.56: WordPress, Chevereto and generic PHP gates beside XenForo's
ANUBIS_NGINX_DIR=$TMP/sc
mkdir -p "$TMP/sc/h5bp/anubis/available"
for f in http.conf xf_server.conf xf_page_limit.conf server.conf wp_page_limit.conf php_page_limit.conf; do
  printf '%s\n' "$f" > "$TMP/sc/h5bp/anubis/available/$f"
done
anubis_includes_sync on xf; r1=$?
check "sync on xf: only the http file and XenForo's gate" \
  test "$r1,$(ls "$TMP/sc/h5bp/anubis/enabled" | tr '\n' ' ')" = "0,http.conf xf_page_limit.conf xf_server.conf "
anubis_includes_sync on all; r2=$?
check "sync on all: every available file" \
  test "$r2,$(ls "$TMP/sc/h5bp/anubis/enabled" | wc -l | tr -d ' ')" = "0,6"
anubis_includes_sync on; r3=$?
check "sync on: all is the default (nothing to do)" test "$r3" = 1
anubis_includes_sync on xf; r4=$?
check "sync on xf: the other applications' files go again" \
  test "$r4,$(ls "$TMP/sc/h5bp/anubis/enabled" | tr '\n' ' ')" = "0,http.conf xf_page_limit.conf xf_server.conf "
printf 'new\n' > "$TMP/sc/h5bp/anubis/available/xf_extra.conf"
printf 'v2\n' > "$TMP/sc/h5bp/anubis/available/xf_server.conf"
anubis_includes_refresh "$TMP/sc"
check "refresh: a new XenForo file and an update follow the tree, the others are not added" \
  test "$(cat "$TMP/sc/h5bp/anubis/enabled/xf_server.conf"),$(ls "$TMP/sc/h5bp/anubis/enabled" | tr '\n' ' ')" = "v2,http.conf xf_extra.conf xf_page_limit.conf xf_server.conf "
anubis_includes_sync on all >/dev/null; printf 'wp v2\n' > "$TMP/sc/h5bp/anubis/available/wp_page_limit.conf"
anubis_includes_refresh "$TMP/sc"
check "refresh: an enabled file of the other applications follows the tree" \
  test "$(cat "$TMP/sc/h5bp/anubis/enabled/wp_page_limit.conf")" = "wp v2"
mkdir -p "$TMP/sc/conf.d"
printf 'server {\n  include h5bp/php_wp.conf;\n  include h5bp/basic_headers.conf;\n}\n' > "$TMP/sc/conf.d/wp.conf"
printf 'server {\n  include h5bp/php_xf.conf;\n  include h5bp/basic_xf_headers.conf;\n}\n' > "$TMP/sc/conf.d/xf.conf"
printf 'server {\n  include h5bp/proxy_pass.conf;\n}\n' > "$TMP/sc/conf.d/proxy.conf"
check "vhosts: templates with a basic*.conf are hooked" test -z "$(anubis_vhosts_unhooked)"
printf 'server {\n  include h5bp/php_xf.conf;\n  location /legacy/ { include h5bp/php.conf; }\n  include h5bp/basic_xf_headers.conf;\n}\n' > "$TMP/sc/conf.d/xf2.conf"
printf 'server {\n  include h5bp/php.conf;\n  # include h5bp/basic.conf;\n}\n' > "$TMP/sc/conf.d/bare.conf"
check "vhosts: a nested php.conf beside XenForo's gate, or a PHP vhost without basic*.conf, is reported" \
  test "$(anubis_vhosts_unhooked | tr '\n' ' ')" = "bare.conf xf2.conf "
ANUBIS_NGINX_DIR=$TMP/ng

check "refresh: deploy_nginx_tree refreshes after the rsync and before nginx -t" \
  bash -c 'b=$(sed -n "/^deploy_nginx_tree()/,/^}/p" "$1"); r=$(grep -n "^  rsync -a" <<<"$b" | cut -d: -f1); a=$(grep -n "anubis_includes_refresh \"\$target\"" <<<"$b" | cut -d: -f1); t=$(grep -n "if ! nginx_test_tree" <<<"$b" | cut -d: -f1); [[ -n $r && -n $a && -n $t ]] && (( r < a && a < t ))' _ "$ROOT/lib/web.sh"

check "plan: on names the first-page rule" has "$( ANUBIS=1; anubis_plan_text )" "challenged on the first uncached page"
check "plan: off on a host without it says off" test "$( ANUBIS=0; anubis_present() { return 1; }; anubis_plan_text )" = "Anubis challenge off"
check "apply: refuses an nginx without auth_request and leaves the gate off" \
  bash -c 'grep -q -- "--with-http_auth_request_module" "$1/lib/anubis.sh" && grep -q -- "--with-http_auth_request_module" "$1/tools/nginx-build.sh"' _ "$ROOT"
check "refresh: the daily chain refreshes the crawler list whatever AUTO_UPDATES says" \
  bash -c 'b=$(sed -n "/^build_chain_refresh()/,/^}/p" "$1/tools/build-common.sh"); [[ $b == *BUILD_TOOL_ANUBIS*refresh* ]]' _ "$ROOT"

# 1.22.60: the daily refresh runs Anubis only where the gate is on and
# stands; a tool left by a failed install, or anubis=off, built Go daily.
W=$TMP/want; mkdir -p "$W/units" "$W/nginx/h5bp/anubis/enabled" "$W/tool"
printf '#!/bin/sh\n: > "%s/ran-$1"\n' "$W" > "$W/tool/anubis-build.sh"
wanted() { # tuning-line unit(0|1) gate(0|1)
  rm -f "$W"/ran-* "$W/units/anubis.service" "$W"/nginx/h5bp/anubis/enabled/*.conf
  printf '%s\n' "$1" > "$W/tuning"
  if [[ $2 == 1 ]]; then printf '# setup-anubis-unit 1.22\n[Unit]\n' > "$W/units/anubis.service"; fi
  if [[ $3 == 1 ]]; then : > "$W/nginx/h5bp/anubis/enabled/http.conf"; fi
  SETUP_BUILD_TUNING_FILE=$W/tuning SETUP_BUILD_UNIT_DIR=$W/units SETUP_BUILD_ANUBIS_NGINX=$W/nginx \
    SETUP_BUILD_TOOL_ANUBIS=$W/tool/anubis-build.sh SETUP_BUILD_TOOL_NGINX=$W/none SETUP_BUILD_TOOL_PHP=$W/none \
    SETUP_BUILD_TOOL_VALKEY=$W/none SETUP_BUILD_TOOL_CENTRIFUGO=$W/none LOG_TAG=t \
    bash -c '. "$1/tools/build-common.sh"; set +eE; trap - ERR; logger() { :; }; say() { :; }
      setup_run_active() { return 1; }; build_chain_recover() { return 0; }
      build_chain_refresh' _ "$ROOT" >/dev/null 2>&1
  if [[ -e $W/ran-refresh ]]; then printf y; else printf n; fi
}
check "refresh: ANUBIS=1, our unit and an enabled gate -> the tool refreshes" test "$(wanted ANUBIS=1 1 1)" = y
check "refresh: ANUBIS=\"on\" in the host file counts as on" test "$(wanted 'ANUBIS="on"' 1 1)" = y
check "refresh: a host set to anubis=off is skipped (no Go build)" test "$(wanted ANUBIS=0 1 1)" = n
check "refresh: no ANUBIS line and no unit (a tool left by a failed install) is skipped" test "$(wanted PHP_PGO=1 0 0)" = n
check "refresh: ANUBIS=1 without our unit is skipped" test "$(wanted ANUBIS=1 0 1)" = n
check "refresh: ANUBIS=1 with the gate off (an ensure that failed) is skipped" test "$(wanted ANUBIS=1 1 0)" = n

# 1.22.60: anubis=off removes a tool that a failed install left without a unit.
mkdir -p "$TMP/to"
printf '#!/bin/sh\n[ "$1" = remove ] && : > "%s/removed"\nexit 0\n' "$TMP/to" > "$TMP/to/anubis-build.sh"
chmod 755 "$TMP/to/anubis-build.sh"
check "present: the tool alone counts" \
  test "$( anubis_unit_is_ours() { return 1; }; ANUBIS_NGINX_DIR=$TMP/none; ANUBIS_BUILD_TOOL=$TMP/to/anubis-build.sh
           if anubis_present; then echo y; else echo n; fi )" = y
check "present: no unit, gate or tool -> absent" \
  test "$( anubis_unit_is_ours() { return 1; }; ANUBIS_NGINX_DIR=$TMP/none; ANUBIS_BUILD_TOOL=$TMP/none/anubis-build.sh
           if anubis_present; then echo y; else echo n; fi )" = n
OFF=$( anubis_unit_is_ours() { return 1; }; ANUBIS=0 ANUBIS_PERSIST=0 ANUBIS_NGINX_DIR=$TMP/none
       ANUBIS_CACHE_DIR=$TMP/to-cache ANUBIS_BUILD_TOOL=$TMP/to/anubis-build.sh
       anubis_apply echo; echo "rc=$?" )
check "off: a tool left without a unit is removed (anubis-build.sh remove ran)" test -e "$TMP/to/removed"
check "off: ... and reported" has "$OFF" "removed"

printf -- '---------------- t-anubis: %s passed, %s failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
