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
check "unit: metrics on a Unix socket next to the gate's (1.22.67)" \
  line "$U" "Environment=METRICS_BIND=/run/anubis/metrics.sock METRICS_BIND_NETWORK=unix"
check "unit: the metrics totals are kept in the one directory it may write to (1.22.96)" \
  bash -c 'for l in StateDirectory=anubis StateDirectoryMode=0700 Environment=METRICS_STATE_FILE=/var/lib/anubis/metrics.prom; do grep -qxF "$l" <<<"$1" || exit 1; done' _ "$U"
check "unit: the uptimes cover Anubis, nginx, every PHP version, MariaDB and Valkey (1.22.96)" \
  line "$U" 'Environment="METRICS_UNITS=anubis.service nginx.service php*-fpm.service mariadb.service valkey-server.service"'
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
# 1.22.70: ranges wider than /8 (IPv4) or /32 (IPv6) are dropped.
printf '%s' '{"prefixes":[{"ipv4Prefix":"0.0.0.0/0"},{"ipv4Prefix":"10.0.0.0/7"},{"ipv4Prefix":"10.0.0.0/8"},{"ipv6Prefix":"::/0"},{"ipv6Prefix":"2001:db8::/31"},{"ipv6Prefix":"2001:db8::/32"}]}' > "$TMP/wide.json"
SEO=$(tool seo_extract "$TMP/wide.json" 2>/dev/null || true)
check "seo: 0.0.0.0/0, ::/0 and other too-wide ranges are dropped (1.22.70)" \
  test "$(printf '%s,' $SEO)" = "10.0.0.0/8,2001:db8::/32,"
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

# seed_state: totals of a build that kept them in memory only (1.22.96)
seed() { # DIR: a fake curl prints DIR/answer
  ( export ANUBIS_BUILD_STATE_DIR=$1/state ANUBIS_BUILD_METRICS_SOCK=$1/sock ANUBIS_BUILD_UNIT_LINKS=$1 SEED=$1
    tool eval 'getent() { :; }; install() { mkdir -p "${!#}"; }; runuser() { shift 3; "$@"; }
      curl() { [[ -s $SEED/answer ]] && cat "$SEED/answer"; }; seed_state' ) 2>/dev/null
}
SD=$TMP/seed; mkdir -p "$SD"; touch -d @1700000000 "$SD/invocation:anubis.service"
seed "$SD"; check "seed: no running build, nothing written" test ! -e "$SD/state/metrics.prom"
perl -MIO::Socket::UNIX -e 'IO::Socket::UNIX->new(Local => $ARGV[0], Listen => 1) or die' "$SD/sock"
seed "$SD"; check "seed: no answer, nothing written" test ! -e "$SD/state"
printf '%s\n' '# HELP anubis_x X' '# TYPE anubis_x counter' 'anubis_x{a="b"} 5' '# TYPE go_x gauge' 'go_x 1' > "$SD/answer"
seed "$SD"; check "seed: only Anubis totals, with the time they began" \
  test "$(grep -v "^#" "$SD/state/metrics.prom" | tr '\n' ',')" = 'anubis_x{a="b"} 5,anubis_metrics_since_timestamp_seconds 1700000000,'
printf 'anubis_x{a="b"} 9\n' > "$SD/answer"
seed "$SD"; check "seed: totals already kept are never replaced" grep -qxF 'anubis_x{a="b"} 5' "$SD/state/metrics.prom"
check "seed: the file is written as the service user, not as root" \
  bash -c 'f=$(sed -n "/^seed_state()/,/^}/p" "$1"); grep -q "runuser -u anubis --" <<<"$f" && ! grep -qE "chown|chmod|mktemp|>> " <<<"$f"' _ "$ROOT/tools/anubis-build.sh"

# ------------------------------------------------------------ lib/anubis.sh
export SETUP_TEST_SOURCE_ONLY=1 SETUP_STATE_DIR=$TMP/state SETUP_TUNING_FILE=$TMP/setup-tuning
export SETUP_TEST_ANUBIS_METRICS_CRED=$TMP/anubis-metrics.txt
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
# 1.22.73: no daily refresh.  Every --optimize (and --nginx) with the gate on
# runs the tool's ensure (a rebuild when stale: missing binary, another
# commit or a CPU without its GOAMD64 level) and refreshes the crawler list.
check "optimize: anubis_apply rebuilds when stale (ensure), then refreshes the crawler list (seo)" \
  bash -c 'b=$(sed -n "/^anubis_apply() {/,/^}/p" "$1/lib/anubis.sh"); e=$(grep -n "ANUBIS_BUILD_TOOL\" ensure" <<<"$b" | cut -d: -f1); s=$(grep -n "ANUBIS_BUILD_TOOL\" seo" <<<"$b" | cut -d: -f1); [[ -n $e && -n $s ]] && (( e < s ))' _ "$ROOT"
check "optimize: --optimize runs anubis_apply" has "$(declare -f optimize_nginx 2>/dev/null; grep -h "anubis_apply opt_report_live" "$ROOT/lib/service-optimizers.sh")" "anubis_apply opt_report_live"
check "refresh: no daily Anubis refresh is left (tool or chain)" \
  bash -c '! grep -qE "^[[:space:]]+refresh\)" "$1/tools/anubis-build.sh" && ! grep -q "BUILD_TOOL_ANUBIS" "$1/tools/build-common.sh"' _ "$ROOT"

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

# 1.22.64: the CDN check (a CDN that drops the pass cookie loops visitors).
CD=$TMP/cdn; mkdir -p "$CD/conf.d"
printf 'server {\n  server_name forum.example.com www.forum.example.com;\n  include h5bp/php_xf.conf;\n}\nserver {\n  server_name _;\n  return 444;\n}\n' > "$CD/conf.d/xf.conf"
printf 'server {\n  server_name  WP.example.org *.wp.example.org;\n  # server_name hidden.example.com;\n  include h5bp/php_wp.conf;\n}\n' > "$CD/conf.d/wp.conf"
printf 'server {\n  server_name proxy.example.net;\n  include h5bp/proxy_pass.conf;\n}\n' > "$CD/conf.d/proxy.conf"
printf 'server {\n  server_name xf.test.local localhost 192.0.2.1 ~^re\\.example\\.com$ example.com;\n  include h5bp/php.conf;\n}\n' > "$CD/conf.d/t.conf"
check "cdn names: every gated vhost's public names; wildcards, regexes, IPs, test domains, comments and ungated vhosts left out" \
  test "$(ANUBIS_NGINX_DIR=$CD anubis_gated_names all | tr '\n' ' ')" = "forum.example.com wp.example.org www.forum.example.com "
check "cdn names: XenForo only -> XenForo's vhosts only" \
  test "$(ANUBIS_NGINX_DIR=$CD anubis_gated_names xf | tr '\n' ' ')" = "forum.example.com www.forum.example.com "
check "cdn names: no conf.d -> nothing, status 0" \
  test "$(ANUBIS_NGINX_DIR=$TMP/none anubis_gated_names all; echo "rc=$?")" = "rc=0"
probe() { # getent-out curl-headers [own-address]
  ( G=$1 H=$2 O=${3:-}
    anubis_resolve() { [[ -n $G ]] && printf '%s STREAM x\n' $G; return 0; }
    ip() { [[ -n $O ]] && printf '2: eno1    inet6 %s/64 scope global\n' "$O"; return 0; }
    curl() { printf '%b' "$H"; }
    anubis_cdn_probe forum.example.com )
}
P302='HTTP/2 302\r\ncache-control: no-store\r\n'
check "cdn probe: marker and cookie -> ok" test "$(probe 203.0.113.5 "${P302}Set-Cookie: uss_cdn_probe=1; Path=/x\r\nX-Uss-Cdn-Probe: 1\r\n")" = ok
check "cdn probe: marker without the cookie -> dropped" test "$(probe 203.0.113.5 "${P302}x-uss-cdn-probe: 1\r\ncf-cache-status: MISS\r\n")" = dropped
check "cdn probe: another cookie is not the probe's -> dropped" test "$(probe 203.0.113.5 "${P302}set-cookie: __cf_bm=a\r\nx-uss-cdn-probe: 1\r\n")" = dropped
check "cdn probe: Cloudflare challenge -> challenged" test "$(probe 203.0.113.5 'HTTP/2 403\r\ncf-mitigated: challenge\r\nserver: cloudflare\r\n')" = challenged
check "cdn probe: a name resolving to loopback only -> local (nothing in front tested)" test "$(probe '127.0.0.1 ::1' "${P302}x-uss-cdn-probe: 1\r\n")" = local
check "cdn probe: 127.0.1.1 (the hostname line) -> local" test "$(probe 127.0.1.1 "${P302}x-uss-cdn-probe: 1\r\n")" = local
check "cdn probe: a name pinned to this server's own address (/etc/hosts) -> local, not a false pass" \
  test "$(probe '203.0.113.5 2001:db8::5' "${P302}Set-Cookie: uss_cdn_probe=1\r\nX-Uss-Cdn-Probe: 1\r\n" 2001:db8::5)" = local
check "cdn probe: no DNS -> none" test "$(probe '' "${P302}x-uss-cdn-probe: 1\r\n")" = none
check "cdn probe: an answer without the marker (no gate, a redirect host) -> none" test "$(probe 203.0.113.5 'HTTP/2 301\r\nlocation: https://www.example.com/\r\n')" = none
check "cdn probe: no answer at all -> none" test "$(probe 203.0.113.5 '')" = none
AGG=$( ANUBIS_NGINX_DIR=$CD; anubis_cdn_wait() { return 0; }
       anubis_cdn_probe() { case $1 in forum.*) echo dropped ;; wp.*) echo challenged ;; www.*) echo local ;; *) echo ok ;; esac; }
       anubis_cdn_check all; printf '%s|%s|%s|%s|%s' "$ANUBIS_CDN_DROPPED" "$ANUBIS_CDN_CHALLENGED" "$ANUBIS_CDN_OK" "$ANUBIS_CDN_LOCAL" "$ANUBIS_CDN_SKIPPED" )
check "cdn check: names sorted into dropped, challenged, passed and local" test "$AGG" = "forum.example.com|wp.example.org||www.forum.example.com|0"
SK=$( anubis_cdn_wait() { return 0; }; anubis_gated_names() { seq -f 'h%g.example.com' 1 20; }
      anubis_cdn_probe() { echo ok; }
      anubis_cdn_check all; printf '%s %s' "$(wc -w <<<"$ANUBIS_CDN_OK" | tr -d ' ')" "$ANUBIS_CDN_SKIPPED" )
check "cdn check: 16 names per run, the rest counted as not checked" test "$SK" = "16 4"
# The whole apply with a CDN that drops the cookie: the gate goes off again,
# the run is not failed (no /etc/nginx rollback) and the report names the rule.
AP=$TMP/ap; mkdir -p "$AP/ng/h5bp/anubis/available" "$AP/ng/conf.d" "$AP/bin"
cp "$CD/conf.d/xf.conf" "$AP/ng/conf.d/"
for f in http.conf xf_server.conf xf_page_limit.conf; do printf '%s\n' "$f" > "$AP/ng/h5bp/anubis/available/$f"; done
printf '#!/bin/sh\n[ "$1" = -V ] && echo "--with-http_auth_request_module"\nexit 0\n' > "$AP/bin/nginx"
printf '#!/bin/sh\n[ "$1" = status ] && echo "anubis: stub"\nexit 0\n' > "$AP/bin/anubis-build.sh"
chmod 755 "$AP/bin/nginx" "$AP/bin/anubis-build.sh"
apply_cdn() { # probe-result
  ( R=$1; ANUBIS=1 ANUBIS_PERSIST=0 ANUBIS_NGINX_DIR=$AP/ng NGINX_BIN=$AP/bin/nginx ANUBIS_BUILD_TOOL=$AP/bin/anubis-build.sh
    anubis_install_support() { return 0; }; systemctl() { return 1; }
    anubis_cdn_probe() { echo "$R"; }; anubis_cdn_wait() { [[ $R != notready ]]; }
    anubis_apply echo; echo "rc=$? enabled=$(ls "$AP/ng/h5bp/anubis/enabled" 2>/dev/null | wc -l | tr -d ' ')" )
}
A1=$(apply_cdn dropped)
check "apply: a CDN that drops the cookie -> gate off again, run not failed" has "$A1" "rc=0 enabled=0"
check "apply: ... the report names the sites and the Cloudflare rule" \
  bash -c '[[ $1 == *"off: the CDN in front of forum.example.com www.forum.example.com drops the pass cookie"* && $1 == *"URI Path starts with /.within.website/x/cmd/anubis/api/"* ]]' _ "$A1"
A2=$(apply_cdn challenged)
check "apply: Cloudflare challenges the server -> gate on, the report asks to check the rule" \
  bash -c '[[ $1 == *"rc=0 enabled=3"* && $1 == *"CDN check not possible for forum.example.com"* ]]' _ "$A2"
A3=$(apply_cdn ok)
check "apply: the cookie arrives -> gate on, sites listed as passed" \
  bash -c '[[ $1 == *"rc=0 enabled=3"* && $1 == *"CDN check passed: forum.example.com www.forum.example.com"* ]]' _ "$A3"
A4=$(apply_cdn none)
check "apply: nothing answered (no public DNS yet) -> gate on, no CDN note" \
  bash -c '[[ $1 == *"rc=0 enabled=3"* && $1 != *"CDN check"* ]]' _ "$A4"
A5=$(apply_cdn local)
check "apply: names pinned to this server -> gate on, reported as not checked" \
  bash -c '[[ $1 == *"rc=0 enabled=3"* && $1 == *"CDN not checked for forum.example.com www.forum.example.com: the name resolves to this server"* ]]' _ "$A5"
A6=$(apply_cdn notready)
check "apply: the reload never served the probe -> gate on, check reported as not run" \
  bash -c '[[ $1 == *"rc=0 enabled=3"* && $1 == *"CDN check not run"* ]]' _ "$A6"
# The reload wait: a loopback answer with the marker ends it at once; answers
# without it for 10 s -> 1 (old workers); no loopback answer -> 0 after 2 s.
wait_case() { # curl-headers
  ( H=$1; SL=0
    curl() { printf '%b' "$H"; }; sleep() { SL=$((SL + 1)); }
    anubis_cdn_wait forum.example.com; printf 'rc=%s sleeps=%s' "$?" "$SL" )
}
check "cdn wait: the probe already served -> 0 at once" test "$(wait_case "${P302}x-uss-cdn-probe: 1\r\n")" = "rc=0 sleeps=0"
check "cdn wait: nginx answers without the probe for 10 s -> 1" test "$(wait_case 'HTTP/2 404\r\n')" = "rc=1 sleeps=40"
check "cdn wait: not served on loopback -> 0 after one short sleep" test "$(wait_case '')" = "rc=0 sleeps=1"

# ------------------------------------------------------------ metrics (1.22.67)
mtest() { # runs the login helpers against a private nginx dir and cred file
  ( ANUBIS_NGINX_DIR=$TMP/mx/nginx ANUBIS_METRICS_CRED=$TMP/mx/cred
    nginx_auth_group() { printf '%s' "$(id -gn)"; }
    chown() { [[ ${MX_CHOWN_FAIL:-0} == 0 ]]; }   # root: is not ours to give here
    warn() { printf 'WARN %s\n' "$*"; }
    "$@" )
}
mkdir -p "$TMP/mx/nginx"
mtest anubis_metrics_auth_ensure
MX_PW=$(sed -n 's/^password=//p' "$TMP/mx/cred")
MX_H=$(cat "$TMP/mx/nginx/htpasswd/anubis-metrics" 2>/dev/null)
check "metrics: a 24-character password in a 0600 credentials file" \
  bash -c '[[ $1 =~ ^[A-Za-z0-9]{24}$ ]] && [[ $(stat -c %a "$2") == 600 ]] && grep -qx "user=metrics" "$2"' _ "$MX_PW" "$TMP/mx/cred"
check "metrics: the password file holds only a SHA-512 crypt hash, mode 0640" \
  bash -c '[[ $1 == metrics:\$6\$* && $1 != *"$2"* ]] && [[ $(stat -c %a "$3") == 640 ]]' _ "$MX_H" "$MX_PW" "$TMP/mx/nginx/htpasswd/anubis-metrics"
check "metrics: the hash matches the password" \
  bash -c 's=$(sed -n "s/^metrics:\\\$6\\\$\\([^\$]*\\)\\\$.*/\\1/p" <<<"$1"); [[ "metrics:$(printf %s "$2" | openssl passwd -6 -salt "$s" -stdin)" == "$1" ]]' _ "$MX_H" "$MX_PW"
mtest anubis_metrics_auth_ensure
check "metrics: a second run keeps password and hash (no churn)" \
  test "$(sed -n 's/^password=//p' "$TMP/mx/cred")|$(cat "$TMP/mx/nginx/htpasswd/anubis-metrics")" = "$MX_PW|$MX_H"
rm -f "$TMP/mx/nginx/htpasswd/anubis-metrics"; mtest anubis_metrics_auth_ensure
check "metrics: a lost password file is rebuilt from the kept password" \
  bash -c 'h=$(cat "$1"); s=$(sed -n "s/^metrics:\\\$6\\\$\\([^\$]*\\)\\\$.*/\\1/p" <<<"$h"); [[ $(sed -n "s/^password=//p" "$2") == "$3" && "metrics:$(printf %s "$3" | openssl passwd -6 -salt "$s" -stdin)" == "$h" ]]' _ "$TMP/mx/nginx/htpasswd/anubis-metrics" "$TMP/mx/cred" "$MX_PW"
printf 'metrics:$6$x$stale\n' > "$TMP/mx/nginx/htpasswd/anubis-metrics"; mtest anubis_metrics_auth_ensure
check "metrics: a password file that does not match the password is rewritten" \
  bash -c '! grep -q stale "$1"' _ "$TMP/mx/nginx/htpasswd/anubis-metrics"
MX_GOOD=$(cat "$TMP/mx/nginx/htpasswd/anubis-metrics")
sed -i 's/^password=.*/password=AAAAAAAAAAAAAAAAAAAAAAAA/' "$TMP/mx/cred"
MX_OUT=$(MX_CHOWN_FAIL=1 mtest anubis_metrics_auth_ensure 2>&1; printf 'rc=%s' "$?")
check "metrics: a failed write (chown) keeps the working password file and reports it" \
  bash -c '[[ $1 == *"could not write"*"rc=1" ]]' _ "$MX_OUT"
MX_FAILED_KEEP=$(cat "$TMP/mx/nginx/htpasswd/anubis-metrics")
check "metrics: ... and no temporary file is left" \
  bash -c '[[ $1 == "$2" ]] && ! compgen -G "$3/htpasswd/anubis-metrics.*" >/dev/null' _ "$MX_FAILED_KEEP" "$MX_GOOD" "$TMP/mx/nginx"
mtest anubis_metrics_auth_remove
check "metrics: off removes the password file and the credentials" \
  bash -c '[[ ! -e $1 && ! -e $2 ]]' _ "$TMP/mx/nginx/htpasswd/anubis-metrics" "$TMP/mx/cred"
check "metrics: off and --purge nginx both remove the login" \
  bash -c '[[ $(grep -c "anubis_metrics_auth_remove" "$1") -ge 3 ]]' _ "$ROOT/lib/anubis.sh"
check "metrics: the login exists before the gate reaches nginx" \
  bash -c 'a=$(grep -n "anubis_metrics_auth_ensure ||" "$1" | cut -d: -f1); b=$(grep -n "anubis_includes_sync on \"\$scope\"" "$1" | cut -d: -f1); (( a > 0 && b > a ))' _ "$ROOT/lib/anubis.sh"
rm -rf "$TMP/mx"; mkdir -p "$TMP/mx/nginx"
check "metrics: a first run under errexit + pipefail completes (no credentials file yet)" \
  test "$( set -Eeuo pipefail; mtest anubis_metrics_auth_ensure >/dev/null 2>&1; printf ok )" = ok
check "env: an exported SETUP_TEST_ANUBIS_METRICS_CRED is ignored outside the tests" \
  test "$(SETUP_TEST_ANUBIS_METRICS_CRED=/bogus bash -c "SETUP_TEST_SOURCE_ONLY=0; source '$ROOT/lib/anubis.sh'; printf %s \"\$ANUBIS_METRICS_CRED\"")" = /root/anubis-metrics.txt
if [[ -n ${NGINX_TREE:-} ]]; then SCN_T=$NGINX_TREE
elif [[ -d $ROOT/server-configs-nginx/h5bp ]]; then SCN_T=$ROOT/server-configs-nginx
else SCN_T=$ROOT/../server-configs-nginx; fi
SCN_LOC=$SCN_T/h5bp/anubis/locations.conf
if [[ -f $SCN_LOC ]]; then
  MP=$(awk '/^location = \/setup-anubis-metrics \{/,/^\}/' "$SCN_LOC")
  MD=$(awk '/^location = \/setup-anubis-metrics\/data \{/,/^\}/' "$SCN_LOC")
  MC=$(cat "$SCN_T/h5bp/anubis/metrics-common.conf" 2>/dev/null)
  MUI=$SCN_T/h5bp/anubis/metrics-ui.html
  for l in "limit_except GET { deny all; }" "auth_basic_user_file htpasswd/anubis-metrics;" "auth_basic \"Anubis monitor\";" "access_log off;" \
           "limit_req zone=limit_req_health burst=30 nodelay;" "add_header Cache-Control \"no-store, no-transform\" always;" \
           "add_header X-Accel-Expires 0 always;" "expires off;" \
           "include h5bp/security/strict-transport-security.conf;" \
           "include h5bp/security/x-content-type-options.conf;" "include h5bp/security/x-frame-options.conf;"; do
    check "nginx monitor (shared): $l" bash -c 'grep -qxF -- "$2" <<<"$1"' _ "$MC" "$l"
  done
  for b in "$MP" "$MD"; do
    check "nginx monitor: $(head -1 <<<"$b" | cut -d" " -f3) includes the shared login and headers" \
      bash -c 'grep -qxF "    include h5bp/anubis/metrics-common.conf;" <<<"$1"' _ "$b"
  done
  check "nginx monitor: the page is the dashboard file, as HTML" \
    bash -c 'grep -qxF "    alias /etc/nginx/h5bp/anubis/metrics-ui.html;" <<<"$1" && grep -qxF "    default_type text/html;" <<<"$1" && ! grep -q proxy_pass <<<"$1"' _ "$MP"
  check "nginx monitor: the data comes from Anubis's metrics socket, without the visitor's credentials or cookies" \
    bash -c 'grep -qxF "    proxy_pass http://unix:/run/anubis/metrics.sock:/metrics;" <<<"$1" && grep -qxF "    proxy_set_header Authorization \"\";" <<<"$1" && grep -qxF "    proxy_set_header Cookie \"\";" <<<"$1"' _ "$MD"
  # The CSP pins the page's inline style and script by SHA-256: an edit to
  # either without new hashes would leave the page unstyled or dead.
  mhash() { perl -0ne 'print $1 if /<'"$1"'(?:\s[^>]*)?>(.*?)<\/'"$1"'>/s' "$MUI" | openssl dgst -sha256 -binary | openssl base64 -A; }
  check "nginx monitor: the CSP hash of the page's style matches metrics-ui.html" \
    bash -c 'grep -qF "style-src '"'"'sha256-$2'"'"';" <<<"$1"' _ "$MP" "$(mhash style)"
  check "nginx monitor: the CSP hash of the page's script matches metrics-ui.html" \
    bash -c 'grep -qF "script-src '"'"'sha256-$2'"'"';" <<<"$1"' _ "$MP" "$(mhash script)"
  # 1.22.75: with `always` the policy also went out with nginx's own 401 and
  # 403 pages and the browser dropped their inline style.
  check "nginx monitor: the page's CSP is not sent with error answers" \
    bash -c '[[ $(grep -c "add_header Content-Security-Policy " <<<"$1") == 1 ]] && grep -qE "^    add_header Content-Security-Policy \"[^\"]+\";$" <<<"$1" && ! grep -q "Content-Security-Policy" <<<"$2"' _ "$MP" "$MC"
  check "nginx monitor: one style and one script block (opted out of Rocket Loader), no inline handlers or styles" \
    bash -c '[[ $(grep -c "<style" "$1") == 1 && $(grep -c "<script" "$1") == 1 ]] && grep -qx "<script data-cfasync=\"false\">" "$1" && ! grep -qE " on[a-z]+=| style=\"|<script src|<link " "$1"' _ "$MUI"
  check "nginx monitor: the page loads nothing from another site" \
    bash -c '! grep -qE "(src|href)=\"(https?:)?//" "$1"' _ "$MUI"
  check "nginx monitor: the XenForo proxy cache skips both URLs" \
    grep -q "setup-anubis-metrics" "$SCN_T/http.d/fastcgi_cache.conf"
fi

printf -- '---------------- t-anubis: %s passed, %s failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
