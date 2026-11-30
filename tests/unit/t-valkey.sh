#!/usr/bin/env bash
# Unit tests for the 1.22.5 Valkey/Redis changes: RDB snapshots by default
# (save 300 1) and the version policy that follows from it, socket-only
# Valkey (port 0) with its keep-TCP safety checks, the Redis 6.0 directive
# set, the removal of maxmemory-policy noeviction, the application cache
# audit (custom socket, per-site prefixes, XenForo sessions) and the BOLT
# profile on a private server.
# No root, no services and no system changes are required: every function
# that would touch the host runs with stubs, and scratch data stays under
# /tmp.
# Usage: bash tests/unit/t-valkey.sh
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
TMP=$(mktemp -d /tmp/setup-test-valkey.XXXXXX)

export SETUP_TEST_SOURCE_ONLY=1
export SETUP_STATE_DIR="$TMP/state"
# shellcheck disable=SC1090,SC1091
source "$ROOT/setup.sh"
trap - ERR
set +e

t_pass() { PASS=$((PASS + 1)); printf 'PASS  %s\n' "$*"; }
t_fail() {
  FAIL=$((FAIL + 1))
  printf 'FAIL  %s\n' "$*"
  printf '::error file=tests/unit/t-valkey.sh,title=Valkey test failed::%s\n' "$*"
}
check() {
  local desc=$1
  shift
  if "$@"; then t_pass "$desc"; else t_fail "$desc"; fi
}
not() { ! "$@"; }
has() { [[ $1 == *"$2"* ]]; }
lacks() { [[ $1 != *"$2"* ]]; }
line_in() { grep -qxF -- "$2" "$1"; }
no_line() { ! grep -qxF -- "$2" "$1"; }

# Every sourced function body, for the structural checks.
ALL_SRC_FILE=$TMP/all-source.sh
cat "$ROOT/setup.sh" "$ROOT"/lib/*.sh > "$ALL_SRC_FILE"

# Host-independent sizing for the writer.
php_pool_max_children() { printf '64'; }
effective_backlog() { printf '4096'; }
# The live checks never see this host's sockets, PHP or systemd units.
SS_FLOWS="" SS_LISTEN=0 SS_CALLS=$TMP/ss.calls
valkey_ss_flows() { printf 'x\n' >> "$SS_CALLS"; [[ -n $SS_FLOWS ]] && printf '%s\n' "$SS_FLOWS"; return 0; }
valkey_ss_listening() { [[ $SS_LISTEN == 1 ]]; }
export VALKEY_SCAN_PHP_ETC=$TMP/php VALKEY_TCP_SAMPLE_SLEEP=0 VALKEY_SYSTEMD_DIR=$TMP/systemd
mkdir -p "$VALKEY_SCAN_PHP_ETC" "$VALKEY_SYSTEMD_DIR"

# ---------------------------------------------------------------------------
# A2: adopted Redis 6.0 gets only directives it knows
# ---------------------------------------------------------------------------
redis_case() { # version kind -> the writer's output for that redis-server
  (
    RV=$1
    redis-server() { printf 'Redis server v=%s sha=00000000:0 malloc=jemalloc-5.2.1 bits=64 build=0\n' "$RV"; }
    VALKEY_REDIS_VERSION_CACHE=""
    f=$TMP/redis-$1-$2.conf
    printf 'port 6379\n' > "$f"
    valkey_apply_config "$f" "$2" 512 allkeys-lru "/run/$2/$2.sock" adopt socket
    cat "$f"
  ) 2>/dev/null
}
out=$(redis_case 6.0.16 redis)
check "Redis 6.0.16: no lazyfree-lazy-user-flush (added in 6.2)" lacks "$out" "lazyfree-lazy-user-flush"
check "Redis 6.0.16: bind without the '-' optional prefix" has "$out" $'\nbind 127.0.0.1 ::1\n'
check "Redis 6.0.16: lazyfree-lazy-user-del is kept (6.0 has it)" has "$out" "lazyfree-lazy-user-del yes"
check "Redis 6.0.16: the RDB snapshot keys are written (all exist in 6.0)" \
  has "$out" $'save 300 1\nappendonly no\nrdbcompression yes\nrdb-save-incremental-fsync yes\nstop-writes-on-bgsave-error no'
out=$(redis_case 7.2.4 redis)
check "Redis 7.2: lazyfree-lazy-user-flush and the optional ::1 bind" \
  bash -c '[[ $1 == *"lazyfree-lazy-user-flush yes"* && $1 == *"bind 127.0.0.1 -::1"* ]]' _ "$out"
out=$(redis_case 6.2.0 redis)
check "Redis 6.2.0 counts as current" has "$out" "lazyfree-lazy-user-flush yes"
out=$(redis_case 6.0.16 valkey)
check "kind valkey is never treated as old Redis" has "$out" "lazyfree-lazy-user-flush yes"
out=$( ( redis-server() { printf 'Redis server v=6.0.16 sha=0\n'; }; VALKEY_REDIS_VERSION_CACHE=""; valkey_runtime_settings 512 allkeys-lru redis ) )
check "Redis 6.0.16: the online CONFIG SET list has no lazyfree-lazy-user-flush" lacks "$out" "lazyfree-lazy-user-flush"
out=$( ( redis-server() { return 127; }; VALKEY_REDIS_VERSION_CACHE=""; valkey_tuning_lines 512 allkeys-lru redis ) )
check "an unreadable Redis version counts as current" has "$out" "lazyfree-lazy-user-flush yes"

# ---------------------------------------------------------------------------
# V1: RDB snapshots every 5 minutes
# ---------------------------------------------------------------------------
# The rest never depends on a redis-server the test host may have.
VALKEY_REDIS_VERSION_CACHE=none
vf=$TMP/v1.conf
printf 'port 6379\ndir /var/lib/valkey\nsave ""\nappendonly no\ndaemonize no\n' > "$vf"
valkey_apply_config "$vf" valkey 512 allkeys-lru /run/valkey/valkey.sock adopt socket
check "V1: save 300 1 replaces save \"\"" line_in "$vf" 'save 300 1'
check "V1: no save \"\" is left" no_line "$vf" 'save ""'
check "V1: appendonly no" line_in "$vf" 'appendonly no'
check "V1: rdbcompression yes" line_in "$vf" 'rdbcompression yes'
check "V1: rdb-save-incremental-fsync yes" line_in "$vf" 'rdb-save-incremental-fsync yes'
check "V1: a failed snapshot never stops writes" line_in "$vf" 'stop-writes-on-bgsave-error no'
check "V1: dump.rdb in the existing persistent dir" \
  bash -c 'grep -qx "dir /var/lib/valkey" "$1" && grep -qx "dbfilename dump.rdb" "$1" && [[ $(grep -c "^dir " "$1") == 1 ]]' _ "$vf"
cp "$vf" "$vf.1"
valkey_apply_config "$vf" valkey 512 allkeys-lru /run/valkey/valkey.sock adopt socket
check "V1: the writer is idempotent" cmp -s "$vf" "$vf.1"
vf=$TMP/v1-redis.conf
printf 'dir /srv/redis-data\ndbfilename cache.rdb\nsave 900 1\nsave 300 10\n' > "$vf"
valkey_apply_config "$vf" redis 512 allkeys-lru /run/redis/redis.sock adopt socket
check "V1 adopt: an adopted server keeps its own dir and dbfilename (data kept)" \
  bash -c 'grep -qx "dir /srv/redis-data" "$1" && grep -qx "dbfilename cache.rdb" "$1"' _ "$vf"
check "V1 adopt: an adopted RDB schedule becomes the 5-minute snapshot, not save \"\"" \
  bash -c 'grep -qx "save 300 1" "$1" && ! grep -qE "^save (900|300 10|\"\")" "$1"' _ "$vf"
vf=$TMP/v1-nodir.conf
printf 'port 6379\n' > "$vf"
valkey_apply_config "$vf" redis 512 allkeys-lru /run/redis/redis.sock adopt socket
check "V1: a conf without dir gets /var/lib/KIND" line_in "$vf" 'dir /var/lib/redis'
vf=$TMP/v1-aof.conf
printf 'appendonly yes\nsave 900 1\nstop-writes-on-bgsave-error yes\n' > "$vf"
valkey_apply_config "$vf" redis 512 allkeys-lru /run/redis/redis.sock adopt socket
check "V1: an operator AOF setup is still kept as it is" \
  bash -c 'grep -qx "appendonly yes" "$1" && grep -qx "save 900 1" "$1" && grep -qx "stop-writes-on-bgsave-error yes" "$1" && ! grep -qx "save 300 1" "$1"' _ "$vf"
out=$(valkey_persist_runtime_settings)
check "V1: the online snapshot settings never touch appendonly" lacks "$out" "appendonly"
check "V1: the online snapshot settings carry save 300 1" has "$out" "save 300 1"
live_log=$TMP/live.log
fake_live_cli() { printf '%s\n' "$*" >> "$live_log"; printf 'OK\n'; }
: > "$live_log"
check "V1: valkey_live_persist_on sends every snapshot setting" valkey_live_persist_on fake_live_cli -s /run/x.sock
check "V1: CONFIG SET save carries the schedule as one argument" line_in "$live_log" '-s /run/x.sock CONFIG SET save 300 1'
check "V1: the restart paths set the schedule on the live server first" \
  bash -c 'sed -n "/^optimize_valkey_tune()/,/^}/p" "$1" | grep -q "valkey_live_persist_on \"\$cli\" --kind=\"\$kind\" \"\${live_ep\[@\]}\"" && sed -n "/^install_valkey()/,/^}/p" "$1" | grep -q "valkey_live_persist_on"' _ "$ALL_SRC_FILE"
fake_loading_cli() { printf 'LOADING Valkey is loading the dataset in memory\n'; }
check "V1: a server loading its snapshot counts as up for the restart probe" valkey_pong fake_loading_cli -s /run/x.sock
fake_err_cli() { printf 'ERR unknown\n'; }
check "V1: another error does not" not valkey_pong fake_err_cli

# COW headroom is reported, never acted on.
OPT_REPORT=()
OPT_MEM_TOTAL_MB=16000 OPT_VALKEY_COW_ROOM_MB=2000
valkey_cow_report 512
check "V1 COW: a cache that fits the room outside the plan says so" has "${OPT_REPORT[*]}" "copy-on-write 512 MB fits the 2000 MB"
OPT_REPORT=()
OPT_VALKEY_COW_ROOM_MB=100
valkey_cow_report 512
check "V1 COW: a cache larger than the room is reported, not cut" has "${OPT_REPORT[*]}" "maxmemory is not cut"
check "V1 COW: the plan books the room without touching the cache size" \
  bash -c 'grep -q "OPT_VALKEY_COW_ROOM_MB=\$(( total - booked - total / 10 ))" "$1"' _ "$ROOT/lib/optimize.sh"
OPT_REPORT=()

# ---------------------------------------------------------------------------
# A14 + V1(2): persists() and the series pin
# ---------------------------------------------------------------------------
vk_tool() { # conf-text [build.info valkey] -> "persists:series"
  (
    T=$TMP/vkt; rm -rf "$T"; mkdir -p "$T/root" "$T/etc"
    export VALKEY_BUILD_ROOT="$T/root" VALKEY_BUILD_UNIT_DIR="$T/units" VALKEY_BUILD_SOURCE_ONLY=1 \
           VALKEY_BUILD_VALKEY_CONF="$T/etc/valkey.conf" VALKEY_BUILD_CACHE="$T/cache" \
           VALKEY_BUILD_DATA_DIR="$T/data" VALKEY_BUILD_SERVER_LOG_DIR="$T/log" \
           VALKEY_BUILD_LINK_DIR="$T/links" VALKEY_BUILD_LEGACY_APT_HOOK="$T/none"
    # shellcheck disable=SC1090,SC1091
    source "$ROOT/tools/valkey-build.sh"
    set +eE; trap - ERR
    pkg_version() { :; }
    printf 'valkey=%s\n' "${2:-9.0.6}" > "$T/root/build.info"
    printf '%b' "$1" > "$T/etc/valkey.conf"
    printf '%s:%s' "$(persists && echo 1 || echo 0)" "$(series)"
  ) 2>/dev/null
}
check "A14: a conf with no save line persists (Valkey's default RDB schedule)" test "$(vk_tool 'port 6379\n')" = "1:"
check "A14: an explicit save \"\" with appendonly no does not persist" test "$(vk_tool 'save ""\nappendonly no\n')" = "0:"
check "V1: RDB-only (save 300 1) persists but does not pin the series" test "$(vk_tool 'save 300 1\nappendonly no\n')" = "1:"
check "V1: AOF still pins the series of the server that wrote it" test "$(vk_tool 'save 300 1\nappendonly yes\n')" = "1:9.0"
check "V1: with persistence the build never goes below the data writer (downgrade refused)" \
  bash -c 'b=$(sed -n "/^cmd_build()/,/^}/p" "$1"); grep -q "persists && w=\$(data_writer)" <<<"$b" && grep -q "is older than" <<<"$b"' _ "$ROOT/tools/valkey-build.sh"
check "V1: the BOLT private server and verify_binary keep --save ''" \
  bash -c 'grep -q -- "--save \"\" --appendonly no" "$1" && [[ $(grep -c -- "--save \"\"" "$1") -ge 2 ]]' _ "$ROOT/tools/valkey-build.sh"

# ---------------------------------------------------------------------------
# A1: BOLT profiles a private server, never the live instance
# ---------------------------------------------------------------------------
bolt_args() (
  export VALKEY_BUILD_SOURCE_ONLY=1 VALKEY_BUILD_ROOT=$TMP/vb VALKEY_BUILD_UNIT_DIR=$TMP/vb/u
  # shellcheck disable=SC1090,SC1091
  source "$ROOT/tools/valkey-build.sh" >/dev/null 2>&1
  bolt_private_args /w | paste -sd' ' -
)
out=$(bolt_args)
check "A1: the private server has no TCP port, its own socket and no persistence" \
  test "$out" = "--port 0 --unixsocket /w/bolt.sock --unixsocketperm 700 --save  --appendonly no --dir /w --maxmemory 512mb --maxmemory-policy allkeys-lru --daemonize no --logfile /w/server.log"
bolt_body=$(sed -n '/^cmd_bolt()/,/^}/p' "$ROOT/tools/valkey-build.sh")
check "A1: cmd_bolt never flushes or targets the live server" \
  bash -c '! grep -qE "flushdb|live_target|MainPID" <<<"$1"' _ "$bolt_body"
check "A1: perf samples the private server's pid and the benchmark uses its socket" \
  bash -c 'grep -q -- "-p \"\$BOLT_PID\"" <<<"$1" && grep -q "\"\$bench\" -s \"\$sock\"" <<<"$1"' _ "$bolt_body"
check "A1: the EXIT trap kills the private server" \
  bash -c 'grep -q "trap bolt_cleanup EXIT" <<<"$1" && sed -n "/^bolt_cleanup()/,/^}/p" "$2" | grep -q "kill \"\$BOLT_PID\""' _ "$bolt_body" "$ROOT/tools/valkey-build.sh"
check "A1: the private server runs the LTO binary (the build ID perf2bolt maps)" \
  grep -q '"$base" "${args\[@\]}"' <<<"$bolt_body"

# ---------------------------------------------------------------------------
# C23: socket only (port 0) and the keep-TCP conditions
# ---------------------------------------------------------------------------
vf=$TMP/c23.conf
printf 'port 6380\n' > "$vf"
valkey_apply_config "$vf" valkey 512 allkeys-lru /run/valkey/valkey.sock adopt socket
check "C23: socket mode writes port 0" bash -c '[[ $(grep -c "^port " "$1") == 1 ]] && grep -qx "port 0" "$1"' _ "$vf"
check "C23: socket mode remembers the TCP port" line_in "$vf" '# setup.sh socket-only: tcp port 6380'
check "C23: the remembered port is read back" test "$(valkey_conf_tcp_port "$vf")" = 6380
check "C23: valkey_conf_socket_only" valkey_conf_socket_only "$vf"
cp "$vf" "$vf.1"
valkey_apply_config "$vf" valkey 512 allkeys-lru /run/valkey/valkey.sock adopt socket
check "C23: socket mode is idempotent" cmp -s "$vf" "$vf.1"
valkey_apply_config "$vf" valkey 512 allkeys-lru /run/valkey/valkey.sock adopt tcp
check "C23: tcp mode restores the remembered port" \
  bash -c 'grep -qx "port 6380" "$1" && ! grep -q "socket-only" "$1"' _ "$vf"
printf '# setup.sh valkey tcp=on\nport 6380\n' > "$vf"
valkey_apply_config "$vf" valkey 512 allkeys-lru /run/valkey/valkey.sock adopt socket
check "1.22.28: an old tcp=on marker is dropped and socket mode closes TCP" \
  bash -c '! grep -q "tcp=on" "$1" && grep -qx "port 0" "$1"' _ "$vf"
vf=$TMP/c23-bind.conf
printf 'bind 10.0.0.5 127.0.0.1\nport 6379\n' > "$vf"
valkey_apply_config "$vf" redis 512 allkeys-lru /run/redis/redis.sock adopt socket
check "C23(3): a kept operator bind always keeps TCP, even when socket mode was asked" \
  bash -c 'grep -qx "port 6379" "$1" && grep -qx "bind 10.0.0.5 127.0.0.1" "$1"' _ "$vf"
vf=$TMP/c23-legacy.conf
printf 'port 6379\n' > "$vf"
valkey_apply_config "$vf" valkey 512 allkeys-lru /run/valkey/valkey.sock
check "C23: a caller that passes no TCP mode leaves the port line alone" line_in "$vf" 'port 6379'

# The decision.  App configs come from stubs; the live client list from a
# fake CLI on a real (perl-made) Unix socket.
WWW=$TMP/www; mkdir -p "$WWW"
APP_WP=() APP_XF=() APP_CHEV=()
app_find_wordpress_configs() { local c; for c in "${APP_WP[@]}"; do printf '%s\n' "$c"; done; }
app_find_xenforo_configs() { local c; for c in "${APP_XF[@]}"; do printf '%s\n' "$c"; done; }
nginx_chevereto_roots() { local c; for c in "${APP_CHEV[@]}"; do printf '%s\n' "$c"; done; }
mk_wp() { # name define-lines [dropin-text]
  mkdir -p "$WWW/$1/wp-content"
  printf '<?php\n%b\n' "$2" > "$WWW/$1/wp-config.php"
  [[ -n ${3:-} ]] && printf '<?php\n// %s\n' "$3" > "$WWW/$1/wp-content/object-cache.php"
  printf '%s' "$WWW/$1/wp-config.php"
}
mk_xf() { # name config-lines
  mkdir -p "$WWW/$1/src"; : > "$WWW/$1/src/XF.php"
  printf '<?php\n%b\n' "$2" > "$WWW/$1/src/config.php"
  printf '%s' "$WWW/$1/src/config.php"
}
mk_chev() { # name env-body
  mkdir -p "$WWW/$1/app"
  printf "<?php\nreturn [\n%b\n];\n" "$2" > "$WWW/$1/app/env.php"
  printf '%s' "$WWW/$1"
}
SOCK=$TMP/live.sock
perl -MIO::Socket::UNIX -e 'IO::Socket::UNIX->new(Type=>SOCK_STREAM(),Local=>$ARGV[0],Listen=>1) or exit 1' "$SOCK" 2>/dev/null || true
FAKE_CLIENTS=""
fake_cli() { [[ "$*" == "-s $SOCK CLIENT LIST" ]] && printf '%s' "$FAKE_CLIENTS"; return 0; }
dconf=$TMP/decide.conf
decide() { # [tcp-option] -> mode
  VALKEY_TCP_MODE="" VALKEY_TCP_NOTES=()
  valkey_tcp_decide "$dconf" valkey fake_cli "$SOCK" "${1:-}"
  printf '%s' "$VALKEY_TCP_MODE"
}
printf 'port 6379\nunixsocket %s\n' "$SOCK" > "$dconf"
check "C23: default with no app and no TCP client is socket only" test "$(decide)" = socket
decide >/dev/null; valkey_tcp_decide "$dconf" valkey fake_cli "$SOCK" ""
check "1.22.28: the socket-only note no longer offers tcp=on" lacks "${VALKEY_TCP_NOTES[*]}" "tcp=on"
check "1.22.28: a tcp=on argument is ignored (socket only)" test "$(decide on)" = socket
printf '# setup.sh valkey tcp=on\nport 6379\n' > "$dconf"
check "1.22.28: a persisted tcp=on no longer keeps TCP" test "$(decide)" = socket
valkey_tcp_decide "$dconf" valkey fake_cli "$SOCK" ""
check "1.22.28: ... and the report says it was dropped" has "${VALKEY_TCP_NOTES[*]}" "persisted \`--valkey tcp=on\` was dropped"
printf 'bind 192.0.2.10\nport 6379\n' > "$dconf"
check "C23(3): an operator bind keeps TCP" test "$(decide)" = tcp
printf 'port 6379\n' > "$dconf"
APP_WP=("$(mk_wp tcp1 "define('WP_REDIS_HOST', '127.0.0.1');\ndefine('WP_REDIS_PORT', 6379);" 'Redis Object Cache Drop-In')")
check "C23(1): a WordPress config on 127.0.0.1:6379 keeps TCP" test "$(decide)" = tcp
valkey_tcp_decide "$dconf" valkey fake_cli "$SOCK" ""
check "C23(1): the report names the config and how to switch" \
  bash -c '[[ $1 == *"tcp1/wp-config.php"* && $1 == *"WP_REDIS_SCHEME"* ]]' _ "${VALKEY_TCP_NOTES[*]}"
APP_WP=("$(mk_wp dflt "define('DB_HOST', 'localhost');" 'Redis Object Cache Drop-In')")
check "C23(1): a Redis drop-in with no endpoint uses the plugin default 127.0.0.1:6379" test "$(decide)" = tcp
APP_WP=("$(mk_wp sock "define('WP_REDIS_SCHEME', 'unix');\ndefine('WP_REDIS_PATH', '/run/valkey/valkey.sock');" 'Redis Object Cache Drop-In')")
check "C23(1): WP_REDIS_SCHEME unix + WP_REDIS_PATH is the socket" test "$(decide)" = socket
APP_WP=("$(mk_wp noscheme "define('WP_REDIS_PATH', '/run/valkey/valkey.sock');" 'Redis Object Cache Drop-In')")
check "C23(1): WP_REDIS_PATH without the unix scheme (Redis Object Cache) is still TCP" test "$(decide)" = tcp
APP_WP=("$(mk_wp remote "define('WP_REDIS_HOST', '192.0.2.20');" 'Redis Object Cache Drop-In')")
check "C23(1): a remote Redis host is not this cache's TCP user" test "$(decide)" = socket
APP_WP=("$(mk_wp other "define('WP_REDIS_HOST', 'localhost');\ndefine('WP_REDIS_PORT', 6390);" 'Redis Object Cache Drop-In')")
check "C23(1): loopback on another port is another server" test "$(decide)" = socket
APP_WP=("$(mk_wp ocp "define('WP_REDIS_CONFIG', [\n  'host' => '127.0.0.1',\n  'port' => 6379,\n]);" 'Object Cache Pro redis')")
check "C23(1): Object Cache Pro WP_REDIS_CONFIG on 127.0.0.1 is TCP" test "$(decide)" = tcp
APP_WP=("$(mk_wp nocache "define('DB_HOST', 'localhost');")")
check "C23(1): a WordPress without a Redis cache does not count" test "$(decide)" = socket
APP_WP=()
APP_XF=("$(mk_xf xftcp "\$config['cache']['enabled'] = true;\n\$config['cache']['provider'] = 'Redis';\n\$config['cache']['config'] = ['host' => '127.0.0.1', 'port' => 6379];")")
check "C23(1): a XenForo cache on 127.0.0.1:6379 keeps TCP" test "$(decide)" = tcp
APP_XF=("$(mk_xf xfsock "\$config['cache']['enabled'] = true;\n\$config['cache']['provider'] = 'Redis';\n\$config['cache']['config'] = ['host' => '/run/valkey/valkey.sock', 'port' => 0];")")
check "C23(1): a XenForo cache on the socket is fine" test "$(decide)" = socket
APP_XF=("$(mk_xf xfoff "\$config['cache']['enabled'] = false;\n\$config['cache']['provider'] = 'Redis';\n\$config['cache']['config'] = ['host' => '127.0.0.1', 'port' => 6379];")")
check "C23(1): a disabled XenForo cache does not count" test "$(decide)" = socket
APP_XF=()
APP_CHEV=("$(mk_chev chtcp "  'CHEVERETO_CACHE_DRIVER' => 'redis', 'CHEVERETO_CACHE_HOST' => '127.0.0.1', 'CHEVERETO_CACHE_PORT' => '6379',")")
check "C23(1): a Chevereto cache on 127.0.0.1 keeps TCP" test "$(decide)" = tcp
APP_CHEV=("$(mk_chev chsess "  'CHEVERETO_SESSION_SAVE_HANDLER' => 'redis', 'CHEVERETO_SESSION_SAVE_PATH' => 'tcp://127.0.0.1:6379',")")
check "C23(1): Chevereto sessions over tcp://127.0.0.1:6379 keep TCP" test "$(decide)" = tcp
APP_CHEV=("$(mk_chev chsock "  'CHEVERETO_CACHE_DRIVER' => 'redis', 'CHEVERETO_CACHE_HOST' => '/run/valkey/valkey.sock', 'CHEVERETO_CACHE_PORT' => '0',\n  'CHEVERETO_SESSION_SAVE_HANDLER' => 'redis', 'CHEVERETO_SESSION_SAVE_PATH' => 'unix:///run/valkey/valkey.sock',")")
check "C23(1): Chevereto on the socket is fine" test "$(decide)" = socket
APP_CHEV=()
if [[ -S $SOCK ]]; then
  FAKE_CLIENTS=$'id=3 addr=/run/valkey/valkey.sock:0 laddr=/run/valkey/valkey.sock:0 fd=8 name= cmd=get\nid=4 addr=127.0.0.1:52344 laddr=127.0.0.1:6379 fd=9 name=cron cmd=set\n'
  check "C23(2): a connected TCP client keeps TCP" test "$(decide)" = tcp
  valkey_tcp_decide "$dconf" valkey fake_cli "$SOCK" ""
  check "C23(2): the report names the client" has "${VALKEY_TCP_NOTES[*]}" "addr=127.0.0.1:52344 name=cron"
  FAKE_CLIENTS=$'id=3 addr=/run/valkey/valkey.sock:0 fd=8 name= cmd=client|list\n'
  check "C23(2): socket clients only (our own CLI included) allow port 0" test "$(decide)" = socket
  # Valkey 9.2 as seen on a real host: bracketed unix address, flags=U.
  FAKE_CLIENTS=$'id=6456 addr=[/run/valkey/valkey.sock:0]:0 laddr=[/run/valkey/valkey.sock:0]:0 fd=12 name= age=0 idle=0 flags=U db=0 cmd=mget\nid=6457 addr=[/run/valkey/valkey.sock:0]:0 fd=13 name= flags=N cmd=get\n'
  check "C23(2): Valkey 9 bracketed socket clients are not TCP" test "$(decide)" = socket
  FAKE_CLIENTS=$'id=7 addr=[::1]:52344 laddr=[::1]:6379 fd=9 name= flags=N cmd=set\n'
  check "C23(2): an IPv6 loopback TCP client keeps TCP" test "$(decide)" = tcp
  FAKE_CLIENTS='NOAUTH Authentication required.'
  check "C23(2): a server that requires AUTH keeps TCP (clients cannot be checked)" test "$(decide)" = tcp
  FAKE_CLIENTS=""
else
  printf 'SKIP  C23(2) client-list cases (no AF_UNIX helper)\n'
fi
tcp_cli() { [[ "$*" == "-h 127.0.0.1 -p 6379 CLIENT LIST" ]] && printf '%s' "$TCP_CLIENTS"; return 0; }
TCP_CLIENTS=$'id=5 addr=127.0.0.1:40000 fd=9 name= cmd=get\nid=6 addr=127.0.0.1:40002 fd=10 name= cmd=client|list\n'
check "C23(2): a server without a live socket is asked over loopback TCP (all its clients are TCP)" \
  test "$(valkey_live_tcp_clients tcp_cli $TMP/no.sock 6379)" = "addr=127.0.0.1:40000 name= cmd=get"
TCP_CLIENTS=$'id=6 addr=127.0.0.1:40002 fd=10 name= cmd=client|list\n'
check "C23(2): ... and our own CLIENT LIST connection does not count" test -z "$(valkey_live_tcp_clients tcp_cli $TMP/no.sock 6379)"
check "C23: install_valkey and optimize_valkey_tune pass the decision to the writer" \
  bash -c 'sed -n "/^install_valkey()/,/^}/p" "$1" | grep -q "adopt \"\$tcp_mode\"" && sed -n "/^optimize_valkey_tune()/,/^}/p" "$1" | grep -q "adopt \"\$VALKEY_TCP_MODE\""' _ "$ALL_SRC_FILE"
check "C23: the online path applies the port with CONFIG SET (no restart on Valkey 7.2+)" \
  bash -c 'sed -n "/^optimize_valkey_tune()/,/^}/p" "$1" | grep -q "valkey_online_port \"\$cli\" \"\$conf\""' _ "$ALL_SRC_FILE"
port_log=$TMP/port.log
port_cli() { printf '%s\n' "$*" >> "$port_log"; case "$*" in *"CONFIG GET port") printf 'port\n6379\n' ;; *"CONFIG SET port 0") printf 'OK\n' ;; esac; }
printf 'port 0\n' > "$TMP/port.conf"; : > "$port_log"; OPT_REPORT=()
check "C23: valkey_online_port closes TCP online" valkey_online_port port_cli "$TMP/port.conf" -s /run/x.sock
check "C23: ... with CONFIG SET port 0 on the socket" line_in "$port_log" '-s /run/x.sock CONFIG SET port 0'
port_cli() { case "$*" in *"CONFIG GET port") printf 'port\n6379\n' ;; *) printf 'ERR Unsupported CONFIG parameter: port\n' ;; esac; }
check "C23: a server that refuses CONFIG SET port (Redis 6) needs the restart" not valkey_online_port port_cli "$TMP/port.conf"
OPT_REPORT=()

# Loopback endpoint parsing.
check "endpoint: 127.0.0.1 is loopback" valkey_loopback_endpoint 127.0.0.1 "" 6379
check "endpoint: tcp://localhost:6379 is loopback" valkey_loopback_endpoint tcp://localhost:6379 "" 6379
check "endpoint: [::1]:6379 is loopback" valkey_loopback_endpoint '[::1]:6379' "" 6379
check "endpoint: redis://user:pw@127.0.0.1:6379/0 is loopback" valkey_loopback_endpoint 'redis://user:pw@127.0.0.1:6379/0' "" 6379
check "endpoint: the configured port counts" valkey_loopback_endpoint 127.0.0.1 6380 6380
check "endpoint: another host is not" not valkey_loopback_endpoint 192.0.2.5 "" 6379
check "endpoint: unix:// is a socket" valkey_socket_endpoint unix:///run/valkey/valkey.sock

# ---------------------------------------------------------------------------
# B19: shared-cache audit (report only)
# ---------------------------------------------------------------------------
report_of() { OPT_REPORT=(); VALKEY_APP_SCAN=$(valkey_app_cache_scan 6379); valkey_app_cache_report /run/valkey/valkey.sock; printf '%s\n' "${OPT_REPORT[@]}"; }
APP_WP=("$(mk_wp b1 "define('WP_REDIS_SCHEME', 'unix');\ndefine('WP_REDIS_PATH', '/run/valkey/valkey.sock');" 'Redis Object Cache Drop-In')"
        "$(mk_wp b2 "define('WP_REDIS_SCHEME', 'unix');\ndefine('WP_REDIS_PATH', '/run/valkey/valkey.sock');\ndefine('WP_REDIS_PREFIX', 'b2:');" 'Redis Object Cache Drop-In')")
APP_XF=("$(mk_xf bx "\$config['cache']['enabled'] = true;\n\$config['cache']['provider'] = 'Redis';\n\$config['cache']['config'] = ['host' => '/run/valkey/valkey.sock', 'port' => 0];\n\$config['cache']['sessions'] = true;")")
out=$(report_of)
check "B19(a): a shared cache and a WordPress without a prefix is reported" has "$out" "b1/wp-config.php\`: 3 sites share this cache"
check "B19(a): a WordPress with WP_REDIS_PREFIX is not" lacks "$out" "b2/wp-config.php\`: 3 sites"
check "B19(a): a XenForo without a namespace is reported" has "$out" "has no \`\$config['cache']['namespace']\`"
check "B19(b): XenForo sessions in the cache are reported" has "$out" "['sessions'] = true"
check "B19(b): ... with the RDB snapshot and ram= guidance" \
  bash -c '[[ $1 == *"5-minute RDB snapshot"* && $1 == *"--valkey ram="* ]]' _ "$out"
APP_WP=("${APP_WP[0]}") APP_XF=()
out=$(report_of)
check "B19(a): a single site needs no prefix" lacks "$out" "share this cache"
APP_WP=()
OPT_REPORT=()
chevereto_session_dirs() { :; }
chevereto_session_hint /run/valkey/valkey.sock
check "B19(c): the Chevereto hint carries the RDB + allkeys-lru guidance" \
  bash -c '[[ $1 == *"5-minute RDB snapshot"* && $1 == *"allkeys-lru may evict"* && $1 != *noeviction* && $1 != *"volatile-lru"* ]]' _ "${OPT_REPORT[*]}"
OPT_REPORT=()

# ---------------------------------------------------------------------------
# A9: a custom socket is recognised
# ---------------------------------------------------------------------------
cconf=$TMP/custom.conf
printf 'unixsocket /run/valkey/cache.sock\n' > "$cconf"
check "A9: the socket hint is the configured unixsocket" \
  test "$(APP_CACHE_CONFS=$cconf app_cache_socket_hint)" = /run/valkey/cache.sock
a9_custom() ( APP_CACHE_CONFS=$cconf; app_is_socket_path /run/valkey/cache.sock )
check "A9: the configured socket counts as the local socket" a9_custom
if [[ -S $SOCK ]]; then
  check "A9: any existing socket path counts" app_is_socket_path "$SOCK"
fi
check "A9: a TCP host is still not a socket" not app_is_socket_path 127.0.0.1
check "A9: a missing non-default path is not a socket" not app_is_socket_path /nonexistent/cache.sock

# ---------------------------------------------------------------------------
# V2: noeviction is gone
# ---------------------------------------------------------------------------
kv_probe() ( OPT=(); kv_set valkey "$1" "$2"; printf '%s' "${OPT[valkey.$1]}" )
out=$(kv_probe policy noeviction 2>&1) && rc=0 || rc=$?
check "V2: --valkey policy=noeviction is rejected" test "$rc" -ne 0
check "V2: ... with a message that names the replacement guidance" \
  bash -c '[[ $1 == *"removed in 1.22.5"* && $1 == *"--valkey ram="* && $1 == *"volatile-*"* ]]' _ "$out"
check "V2: other policies keep working" test "$(kv_probe policy allkeys-lfu 2>/dev/null)" = allkeys-lfu
check "V2: volatile-lru is still accepted (not recommended)" test "$(kv_probe policy volatile-lru 2>/dev/null)" = volatile-lru
out=$(kv_probe tcp ON 2>&1) && rc=0 || rc=$?
check "1.22.28: tcp=ON (any case) is refused" test "$rc" -ne 0
check "1.22.28: tcp=auto stores nothing (socket only is the only mode)" test -z "$(kv_probe tcp AUTO 2>/dev/null)"
out=$(kv_probe tcp off 2>&1) && rc=0 || rc=$?
check "tcp=: anything else is refused" test "$rc" -ne 0
check "V2: --optimize migrates a persisted noeviction to allkeys-lru with a report line" \
  bash -c 'b=$(sed -n "/^optimize_valkey_tune()/,/^}/p" "$1"); grep -q "\$policy == noeviction" <<<"$b" && grep -q "migrated to allkeys-lru" <<<"$b"' _ "$ALL_SRC_FILE"
check "V2: --valkey on a host with noeviction moves it to allkeys-lru" \
  bash -c 'sed -n "/^install_valkey()/,/^}/p" "$1" | grep -q "\$policy == noeviction"' _ "$ALL_SRC_FILE"
check "V2: no user-facing text recommends noeviction or volatile-lru for sessions" \
  bash -c '! grep -nE "use .?noeviction|noeviction.?/.?volatile-lru|or volatile-lru when" "$1/README.md" "$1/SECURITY-PERFORMANCE.md" "$1/lib/cli.sh" "$1/lib/service-optimizers.sh"' _ "$ROOT"

# ---------------------------------------------------------------------------
# V3: the io_threads opt-in is gone (1.22.5); io-threads is pinned to 1
# ---------------------------------------------------------------------------
v3_kv() ( OPT=(); RETIRED_VALKEY_IO_THREADS=""; kv_set valkey io_threads "$1"; printf '%s|%s' "${OPT[valkey.io_threads]:-}" "$RETIRED_VALKEY_IO_THREADS" )
out=$(v3_kv 4 2>&1) && rc=0 || rc=$?
check "V3: --valkey io_threads=4 is not fatal" test "$rc" -eq 0
check "V3: ... is not stored and is recorded for the warning" test "$out" = "|--valkey io_threads=4"
out=$(v3_kv 0 2>&1) && rc=0 || rc=$?
check "V3: an out-of-range io_threads=0 is ignored too, never refused" test "$rc,$out" = "0,|--valkey io_threads=0"
check "V3: validate_all warns 'Ignored (removed in 1.22.5; ...)' for it" \
  bash -c 'sed -n "/^validate_all()/,/^}/p" "$1" | grep -q "Ignored (removed in 1.22.5; io-threads above 1 measured no gain.*RETIRED_VALKEY_IO_THREADS"' _ "$ALL_SRC_FILE"
check "V3: the writer always writes io-threads 1" has "$(valkey_tuning_lines 512 allkeys-lru)" $'\nio-threads 1\n'
vf=$TMP/v3.conf
printf '# setup.sh managed valkey\nport 0\nio-threads 4\nio-threads-do-reads yes\n' > "$vf"
check "V3: a managed file from an earlier --valkey io_threads=4 still reads 4" test "$(valkey_conf_get "$vf" io-threads)" = 4
valkey_apply_config "$vf" valkey 512 allkeys-lru /run/valkey/valkey.sock adopt socket
check "V3: the writer migrates io-threads 4 back to 1 (one line)" \
  bash -c 'grep -qx "io-threads 1" "$1" && [[ $(grep -c "^io-threads " "$1") == 1 ]]' _ "$vf"
cp "$vf" "$vf.1"; valkey_apply_config "$vf" valkey 512 allkeys-lru /run/valkey/valkey.sock adopt socket
check "V3: the migrated file is stable on the next run" cmp -s "$vf" "$vf.1"
check "V3: --optimize reports the reset once (only while the file differs from 1)" \
  bash -c 'b=$(sed -n "/^optimize_valkey_tune()/,/^}/p" "$1"); grep -q "file_io != 1" <<<"$b" && grep -q "reset to 1: the .*io_threads=.* option was removed in 1.22.5" <<<"$b"' _ "$ALL_SRC_FILE"
check "V3: --valkey on a host with io-threads above 1 says so" \
  bash -c 'sed -n "/^install_valkey()/,/^}/p" "$1" | grep -q "reset to 1 (the io_threads option was removed in 1.22.5"' _ "$ALL_SRC_FILE"
check "V3: no io_threads option, clamp or OPT key is left in the program" \
  bash -c '! grep -nE "valkey_clamp_io_threads|OPT\[valkey\.io_threads\]|io_threads extra socket" "$1"' _ "$ALL_SRC_FILE"

# ---------------------------------------------------------------------------
# Port 0 everywhere that talks to Valkey
# ---------------------------------------------------------------------------
mig_case() ( # conf-text -> the target valkey-cli gets
  MIGRATE_VALKEY_ETC=$TMP/mig; mkdir -p "$MIGRATE_VALKEY_ETC"
  printf '%b' "$1" > "$MIGRATE_VALKEY_ETC/valkey.conf"
  vcli=$TMP/vcli; printf '#!/bin/sh\necho "$@"\n' > "$vcli"; chmod +x "$vcli"
  timeout() { shift; "$@"; }
  migrate_valkey_cmd "$vcli" PING
)
check "migrate: a socket-only conf is asked on the default socket" \
  test "$(mig_case 'port 0\n')" = "-s /run/valkey/valkey.sock PING"
check "migrate: a TCP conf keeps the TCP target" \
  test "$(mig_case 'port 6380\n')" = "-h 127.0.0.1 -p 6380 PING"
lt_case() (
  export VALKEY_BUILD_SOURCE_ONLY=1 VALKEY_BUILD_ROOT=$TMP/vl VALKEY_BUILD_UNIT_DIR=$TMP/vl/u VALKEY_BUILD_VALKEY_CONF=$TMP/vl.conf
  printf '%b' "$1" > "$TMP/vl.conf"
  # shellcheck disable=SC1090,SC1091
  source "$ROOT/tools/valkey-build.sh" >/dev/null 2>&1
  live_target | paste -sd' ' -
)
check "valkey-build live_target: port 0 without a socket line asks the default socket" \
  test "$(lt_case 'port 0\n')" = "-s /run/valkey/valkey.sock"
check "valkey-build live_target: a configured socket wins" \
  test "$(lt_case 'port 0\nunixsocket /run/valkey/c.sock\n')" = "-s /run/valkey/c.sock"
check "stress-site and appsim talk to Valkey over the socket" \
  bash -c '! grep -nE "pconnect\(.127\.0\.0\.1., 6379|valkey-cli INFO|cli\" INFO" "$1"/tests/stress-site/php-appsim/lib.php "$1"/tests/stress-site/run-stress.sh "$1"/tests/stress-site/collect-metrics.sh' _ "$ROOT"

# ---------------------------------------------------------------------------
# F2/F17: an adopted store that keeps its AOF persistence keeps noeviction
# ---------------------------------------------------------------------------
pf=$TMP/f2.conf
printf 'appendonly yes\nmaxmemory-policy noeviction\n' > "$pf"
check "F2: an unmanaged appendonly yes store keeps its persistence" valkey_conf_keeps_persist "$pf"
check "F2: ... and its noeviction" test "$(valkey_policy_migrate "$pf" noeviction)" = noeviction
valkey_apply_config "$pf" redis 512 "$(valkey_policy_migrate "$pf" noeviction)" /run/redis/redis.sock adopt socket
check "F2: the writer keeps appendonly yes and noeviction together" \
  bash -c 'grep -qx "appendonly yes" "$1" && grep -qx "maxmemory-policy noeviction" "$1" && grep -qx "# setup.sh kept operator persistence" "$1"' _ "$pf"
check "F2: the next run (managed file with the marker) still keeps noeviction" test "$(valkey_policy_migrate "$pf" noeviction)" = noeviction
printf 'appendonly no\nmaxmemory-policy noeviction\n' > "$pf"
check "F2: a plain cache still migrates noeviction to allkeys-lru" test "$(valkey_policy_migrate "$pf" noeviction)" = allkeys-lru
printf '# setup.sh managed valkey\nappendonly yes\n' > "$pf"
check "F2: a managed file without the marker is not an operator store" not valkey_conf_keeps_persist "$pf"
check "F2: other policies pass through unchanged" test "$(valkey_policy_migrate "$pf" allkeys-lfu)" = allkeys-lfu
check "F2: --optimize and --valkey share the predicate and report the kept policy" \
  bash -c 'o=$(sed -n "/^optimize_valkey_tune()/,/^}/p" "$1"); i=$(sed -n "/^install_valkey()/,/^}/p" "$1"); grep -q "valkey_policy_migrate" <<<"$o" && grep -q "noeviction kept" <<<"$o" && grep -q "valkey_policy_migrate" <<<"$i" && grep -q "valkey_conf_keeps_persist" <<<"$i" && sed -n "/^valkey_apply_config()/,/^}/p" "$1" | grep -q "valkey_conf_keeps_persist"' _ "$ALL_SRC_FILE"

# ---------------------------------------------------------------------------
# F5: finite stop timeout and a shutdown save that never blocks the exit
# ---------------------------------------------------------------------------
check "F5: Valkey gets shutdown-on-sigterm default force" has "$(valkey_persist_lines valkey)" "shutdown-on-sigterm default force"
f5_redis() ( redis-server() { printf 'Redis server v=%s sha=0\n' "$f5_rv"; }; VALKEY_REDIS_VERSION_CACHE=""; valkey_persist_lines redis )
f5_rv=6.0.16; check "F5: Redis 6.0 does not get it (unknown directive)" lacks "$(f5_redis "$f5_rv")" "shutdown-on-sigterm"
f5_rv=7.0.15; check "F5: Redis 7 gets it" has "$(f5_redis "$f5_rv")" "shutdown-on-sigterm default force"
out=$( ( redis-server() { return 127; }; VALKEY_REDIS_VERSION_CACHE=""; valkey_persist_lines redis ) )
check "F5: an unreadable Redis version does not get it" lacks "$out" "shutdown-on-sigterm"
out=$(redis_case 6.0.16 redis)
check "F5: the Redis 6.0 writer output has no shutdown-on-sigterm" lacks "$out" "shutdown-on-sigterm"
out=$(redis_case 7.2.4 redis)
check "F5: the Redis 7.2 writer writes it once" test "$(grep -c '^shutdown-on-sigterm ' <<<"$out")" = 1
: > "$live_log"
valkey_live_persist_on fake_live_cli --kind=valkey -s /run/x.sock
check "F5: the live server gets it with the snapshot settings" line_in "$live_log" '-s /run/x.sock CONFIG SET shutdown-on-sigterm default force'
vf=$TMP/f5.conf
printf 'port 6379\n' > "$vf"
valkey_apply_config "$vf" valkey 512 allkeys-lru /run/valkey/valkey.sock adopt socket
cp "$vf" "$vf.1"; valkey_apply_config "$vf" valkey 512 allkeys-lru /run/valkey/valkey.sock adopt socket
check "F5: the managed line is idempotent" bash -c 'cmp -s "$1" "$2" && [[ $(grep -c "^shutdown-on-sigterm" "$1") == 1 ]]' _ "$vf" "$vf.1"
ut=$( export VALKEY_BUILD_SOURCE_ONLY=1 VALKEY_BUILD_ROOT=$TMP/vu VALKEY_BUILD_UNIT_DIR=$TMP/vu/u VALKEY_BUILD_TOOL_PATH=/T/valkey-build.sh
      # shellcheck disable=SC1090,SC1091
      source "$ROOT/tools/valkey-build.sh" >/dev/null 2>&1; unit_text )
check "F5: the unit stops within 300 s (no TimeoutStopSec=0)" \
  bash -c 'grep -qx "TimeoutStopSec=300" <<<"$1" && ! grep -q "TimeoutStopSec=0" <<<"$1"' _ "$ut"
check "F4: the unit records a clean stop (ExecStopPost=+TOOL post)" grep -qx 'ExecStopPost=+/T/valkey-build.sh post' <<<"$ut"

# ---------------------------------------------------------------------------
# F4: the snapshot loads only after a clean stop (tools/valkey-build.sh)
# ---------------------------------------------------------------------------
G=$TMP/guard; mkdir -p "$G/data" "$G/units" "$G/root"
printf '# setup-valkey-unit 1.22\n' > "$G/units/valkey-server.service"
printf 'dir %s\ndbfilename dump.rdb\nappendonly no\n' "$G/data" > "$G/valkey.conf"
gtool() ( # pre|post [SERVICE_RESULT EXIT_CODE]
  export VALKEY_BUILD_SOURCE_ONLY=1 VALKEY_BUILD_ROOT=$G/root VALKEY_BUILD_UNIT_DIR=$G/units \
         VALKEY_BUILD_VALKEY_CONF=$G/valkey.conf VALKEY_BUILD_DATA_DIR=$G/data
  # shellcheck disable=SC1090,SC1091
  source "$ROOT/tools/valkey-build.sh" >/dev/null 2>&1
  set +eE; trap - ERR
  if [[ $1 == pre ]]; then rdb_guard_pre 2>/dev/null; else SERVICE_RESULT=$2 EXIT_CODE=$3 cmd_post 2>/dev/null; fi
)
unclean_n() { find "$1" -maxdepth 1 -name "${2:-dump.rdb}.unclean-*" | wc -l | tr -d ' '; }
printf 'data' > "$G/data/dump.rdb"
gtool pre
check "F4: the first start under the guard keeps the snapshot (migration, upgrade)" test -f "$G/data/dump.rdb"
check "F4: ... and arms the guard" test -e "$G/data/.setup-started"
touch "$G/data/dump.rdb"
gtool post success exited
check "F4: a clean stop with a fresh shutdown save is recorded" test -e "$G/data/.setup-clean-stop"
gtool pre
check "F4: after a clean stop (normal reboot) the snapshot is loaded" bash -c '[[ -f $1/dump.rdb && ! -e $1/.setup-clean-stop ]]' _ "$G/data"
gtool post signal killed
gtool pre
check "F4: after kill -9 / a crash the snapshot is moved aside (start empty)" \
  bash -c '[[ ! -e $1/dump.rdb && $(find "$1" -name "dump.rdb.unclean-*" | wc -l) -eq 1 ]]' _ "$G/data"
printf 'data' > "$G/data/dump.rdb"
gtool pre
check "F4: a power loss (no post at all) also starts empty" test ! -e "$G/data/dump.rdb"
printf 'old' > "$G/data/dump.rdb"; touch -d '-10 minutes' "$G/data/dump.rdb"
gtool post success exited
check "F4: a clean exit whose shutdown save failed (stale snapshot) is not clean" test ! -e "$G/data/.setup-clean-stop"
for _ in 1 2 3; do printf 'x' > "$G/data/dump.rdb"; gtool pre; sleep 1; done
check "F4: at most the 2 newest unclean snapshots are kept" test "$(unclean_n "$G/data")" -le 2
printf 'appendonly yes\ndir %s\n' "$G/data" > "$G/valkey.conf"
printf 'aof' > "$G/data/dump.rdb"; rm -f "$G/data/.setup-clean-stop"
gtool pre
check "F4: an AOF store (operator persistence) is never touched" test -f "$G/data/dump.rdb"
check "F4: pre runs the guard only after the CPU gate passed" \
  bash -c 'sed -n "/^cmd_pre()/,/^}/p" "$1" | grep -q "if cpu_fingerprint_matches \"\$built\" .*; then rdb_guard_pre"' _ "$ROOT/tools/valkey-build.sh"

# F9 (fc): Valkey records cpu_info= and its gates compare it as a set, like
# nginx/PHP: a flag a newer kernel starts to name keeps the build valid.  cx16 (outside
# the 1.22.4 V1 list) keeps the V1 fallback from matching the no-text case.
VC=$TMP/vcpu; mkdir -p "$VC/root" "$VC/units"
cpuinfo_x86() { printf 'processor\t: 0\nvendor_id\t: GenuineIntel\ncpu family\t: 6\nmodel\t\t: 143\nmodel name\t: Test CPU\nstepping\t: 8\nflags\t\t: fpu sse3 avx avx2 %s\n\n' "$1"; }
cpuinfo_x86 "cx16" > "$VC/a"; cpuinfo_x86 "cx16 avx_ifma" > "$VC/b"; cpuinfo_x86 "cx16" | sed 's/ avx2//' > "$VC/c"
vk_status() ( # cpuinfo-at-build cpuinfo-now [no-text]
  export VALKEY_BUILD_SOURCE_ONLY=1 VALKEY_BUILD_ROOT=$VC/root VALKEY_BUILD_UNIT_DIR=$VC/units
  # shellcheck disable=SC1090,SC1091
  source "$ROOT/tools/valkey-build.sh" >/dev/null 2>&1
  set +eE; trap - ERR
  { printf 'cpu=%s\n' "$(SETUP_CPUINFO=$1 cpu_fingerprint)"
    [[ -n ${3:-} ]] || printf 'cpu_info=%s\n' "$(SETUP_CPUINFO=$1 cpu_fingerprint_text)"; } > "$VC/root/build.info"
  SETUP_CPUINFO=$2 cmd_status 2>/dev/null | grep -o 'cpu match=[a-z]*'
)
check "F9 valkey: the build records cpu_info=" grep -qF 'printf '"'"'cpu_info=%s\n'"'"' "$(cpu_fingerprint_text)"' "$ROOT/tools/valkey-build.sh"
check "F9 valkey: same CPU matches" test "$(vk_status "$VC/a" "$VC/a")" = "cpu match=yes"
check "F9 valkey: a flag a newer kernel names still matches (cpu_info)" test "$(vk_status "$VC/a" "$VC/b")" = "cpu match=yes"
check "F9 valkey: ... but not without the recorded text" test "$(vk_status "$VC/a" "$VC/b" notext)" = "cpu match=no"
check "F9 valkey: a flag that disappears is a mismatch" test "$(vk_status "$VC/a" "$VC/c")" = "cpu match=no"
check "F9 valkey: every gate passes cpu_info" \
  test "$(grep -c 'cpu_fingerprint_matches .*cpu_info' "$ROOT/tools/valkey-build.sh")" -eq 4

# The same guard as an adopted redis-server drop-in.
R=$TMP/rguard; mkdir -p "$R/data"
printf 'dir %s\ndbfilename dump.rdb\n' "$R/data" > "$R/redis.conf"
check "F4 redis: the drop-in is written" valkey_write_rdb_guard redis-server "$R/redis.conf" redis
rd=$VALKEY_SYSTEMD_DIR/redis-server.service.d/$VALKEY_RDB_GUARD_DROPIN
check "F4 redis: unchanged on the next run" not valkey_write_rdb_guard redis-server "$R/redis.conf" redis
check "F4/F5 redis: TimeoutStopSec=300 and both hooks (root, failure ignored)" \
  bash -c 'grep -qx "TimeoutStopSec=300" "$1" && grep -q "^ExecStartPre=-+/bin/sh -c " "$1" && grep -q "^ExecStopPost=-+/bin/sh -c " "$1"' _ "$rd"
check "F4 redis: systemd specifiers are escaped (\$\$, %%)" \
  bash -c 'grep -q "\$\$SERVICE_RESULT" "$1" && grep -q "%%Y" "$1" && ! grep -qE "[^$]\\\$[a-zA-Z({]" <(sed "s/\\\$\\\$//g" "$1")' _ "$rd"
rhook() { # Pre|Post -> the shell line systemd runs
  sed -nE "s/^Exec(Start${1}|Stop${1})=-\\+\\/bin\\/sh -c '(.*)'\$/\\2/p" "$rd" | sed -e 's/\$\$/$/g' -e 's/%%/%/g'
}
rpre() { sh -c "$(rhook Pre)" 2>/dev/null; }
rpost() { SERVICE_RESULT=$1 EXIT_CODE=$2 sh -c "$(rhook Post)"; }
printf 'data' > "$R/data/dump.rdb"
rpre
check "F4 redis: the first start keeps the snapshot" test -f "$R/data/dump.rdb"
touch "$R/data/dump.rdb"; rpost success exited; rpre
check "F4 redis: a clean stop keeps the snapshot" test -f "$R/data/dump.rdb"
rpost exit-code exited; rpre
check "F4 redis: an unclean stop moves it aside" bash -c '[[ ! -e $1/dump.rdb && -n $(find "$1" -name "dump.rdb.unclean-*") ]]' _ "$R/data"
printf 'old' > "$R/data/dump.rdb"; touch -d '-10 minutes' "$R/data/dump.rdb"; rpost success exited
check "F4 redis: a stale snapshot after a clean exit is not clean" test ! -e "$R/data/.setup-clean-stop"
for _ in 1 2 3; do printf 'x' > "$R/data/dump.rdb"; rpre; sleep 1; done
check "F4 redis: at most 2 unclean snapshots are kept" test "$(unclean_n "$R/data")" -le 2
check "F4 redis: --optimize writes the drop-in for an adopted redis-server and reports it" \
  bash -c 'sed -n "/^optimize_valkey_tune()/,/^}/p" "$1" | grep -q "valkey_write_rdb_guard \"\$unit\" \"\$conf\" redis"' _ "$ALL_SRC_FILE"
check "F4: the report says a crash starts empty" \
  bash -c 'sed -n "/^optimize_valkey_tune()/,/^}/p" "$1" | grep -q "Snapshot loaded only after a clean stop"' _ "$ALL_SRC_FILE"

# ---------------------------------------------------------------------------
# F15/F30: --purge valkey restores TCP and names a snapshot a package cannot read
# ---------------------------------------------------------------------------
P=$TMP/purge; mkdir -p "$P/data"
printf 'dir %s\ndbfilename dump.rdb\n# setup.sh socket-only: tcp port 6380\nport 0\n# setup.sh valkey tcp=on\n' "$P/data" > "$P/valkey.conf"
printf 'rdb' > "$P/data/dump.rdb"; : > "$P/data/.setup-started"
out=$(valkey_purge_cache_conf "$P/valkey.conf" valkey 9.0.6 2>&1)
check "F30: the remembered TCP port is restored" \
  bash -c 'grep -qx "port 6380" "$1" && ! grep -q "^port 0" "$1" && ! grep -q "socket-only" "$1"' _ "$P/valkey.conf"
check "F30: the tcp=on marker goes" no_line "$P/valkey.conf" '# setup.sh valkey tcp=on'
check "F15: the kept dump.rdb is named with the build version and how to move it" \
  bash -c '[[ $1 == *"Valkey 9.0.6"* && $1 == *"mv $2/dump.rdb $2/dump.rdb.9.0.6"* ]]' _ "$out" "$P/data"
check "F15: the data stays" test -f "$P/data/dump.rdb"
check "F4: the guard state goes with the purge" test ! -e "$P/data/.setup-started"
out=$(valkey_purge_cache_conf "$P/valkey.conf" valkey "" 2>&1)
check "F15: no warning without a source build" lacks "$out" "cannot load"
printf 'port 6379\n' > "$P/plain.conf"; cp "$P/plain.conf" "$P/plain.1"
valkey_purge_cache_conf "$P/plain.conf" redis >/dev/null 2>&1
check "F30: a conf that was never socket-only is left alone" cmp -s "$P/plain.conf" "$P/plain.1"
check "F4: --purge removes the redis-server guard drop-in" test ! -e "$rd"
check "F15/F30: purge_valkey reads build.info before the build goes and runs this after the stops" \
  bash -c 'b=$(sed -n "/^purge_valkey()/,/^}/p" "$1"); [[ $(grep -n "vk_built=\$(valkey_build_info_get valkey)" <<<"$b" | cut -d: -f1) -lt $(grep -n "^    valkey_build_purge" <<<"$b" | cut -d: -f1) ]] && [[ $(grep -n "Stopped adopted cache service" <<<"$b" | cut -d: -f1) -lt $(grep -n "valkey_purge_cache_conf /etc/valkey" <<<"$b" | cut -d: -f1) ]]' _ "$ROOT/lib/purge.sh"

# ---------------------------------------------------------------------------
# F23: the private BOLT server holds no build lock and dies with the tool
# ---------------------------------------------------------------------------
bolt_body=$(sed -n '/^cmd_bolt()/,/^}/p' "$ROOT/tools/valkey-build.sh")
check "F23: fd 9 is closed for the private server" \
  bash -c '[[ $(grep -c "\"\$base\" \"\${args\[@\]}\" 9>&-" <<<"$1") == 2 ]]' _ "$bolt_body"
check "F23: it dies with the tool (setpriv --pdeathsig KILL)" grep -q 'setpriv --pdeathsig KILL -- "$base"' <<<"$bolt_body"
f23_fd() ( exec 9>"$TMP/f23.lock"; sh -c 'ls /proc/$$/fd' 9>&- | grep -qx 9 && echo held || echo closed )
[[ -d /proc/self/fd ]] && check "F23: '9>&-' leaves the child without the lock fd" test "$(f23_fd)" = closed

# ---------------------------------------------------------------------------
# Socket-only safety (F3/F7/F11/F13/F18/F19/F22/F32)
# ---------------------------------------------------------------------------
printf 'port 6379\n' > "$dconf"
APP_WP=() APP_XF=() APP_CHEV=()
# (a) XenForo
APP_XF=("$(mk_xf xfarr "\$config['cache'] = [\n  'enabled' => true,\n  'provider' => 'Redis',\n  'config' => ['host' => '127.0.0.1', 'port' => 6379],\n];")")
check "XF array form with Redis on 127.0.0.1 keeps TCP" test "$(decide)" = tcp
APP_XF=("$(mk_xf xfctx "\$config['cache']['enabled'] = true;\n\$config['cache']['context']['sessions']['provider'] = 'Redis';")")
check "XF context provider only (no endpoint) keeps TCP" test "$(decide)" = tcp
APP_XF=("$(mk_xf xfctxs "\$config['cache']['context']['sessions'] = [\n  'provider' => 'Redis',\n  'config' => ['host' => '/run/valkey/valkey.sock', 'port' => 0],\n];")")
check "XF context on the socket is fine" test "$(decide)" = socket
APP_XF=("$(mk_xf xfdb "\$config['db']['unix_socket'] = '/run/mysqld/mysqld.sock';\n\$config['cache']['enabled'] = true;\n\$config['cache']['provider'] = 'Redis';\n\$config['cache']['config']['host'] = '127.0.0.1';")")
check "XF: a database socket does not make a TCP cache look like a socket" test "$(decide)" = tcp
APP_XF=("$(mk_xf xfcomm "// \$config['cache']['provider'] = 'Redis';\n\$config['cache']['enabled'] = true;")")
check "XF: a commented-out Redis provider does not count" test "$(decide)" = socket
APP_XF=()
# (b) WordPress
mk_w3() { mkdir -p "$WWW/$1/wp-content/w3tc-config"; printf '<?php\nreturn array(\n%b\n);\n' "$2" > "$WWW/$1/wp-content/w3tc-config/master.php"; }
APP_WP=("$(mk_wp w3tcp "define('DB_HOST', 'localhost');" 'W3 Total Cache Object Cache')")
mk_w3 w3tcp "\t'objectcache.engine' => 'redis',\n\t'objectcache.redis.servers' => array(\n\t\t0 => '127.0.0.1:6379',\n\t),\n\t'memcached.servers' => array(0 => '127.0.0.1:11211'),"
check "W3 Total Cache on Redis 127.0.0.1:6379 keeps TCP" test "$(decide)" = tcp
APP_WP=("$(mk_wp w3sock "define('DB_HOST', 'localhost');" 'W3 Total Cache Object Cache')")
mk_w3 w3sock "\t'pgcache.engine' => 'redis',\n\t'pgcache.redis.servers' => array(\n\t\t0 => '/run/valkey/valkey.sock',\n\t),"
check "W3 Total Cache on the socket is fine" test "$(decide)" = socket
APP_WP=("$(mk_wp w3pg "define('DB_HOST', 'localhost');")")
mk_w3 w3pg "\t'pgcache.engine' => 'redis',"
check "W3TC page cache on Redis (no drop-in, default servers) keeps TCP" test "$(decide)" = tcp
APP_WP=("$(mk_wp w3file "define('DB_HOST', 'localhost');" 'W3 Total Cache Object Cache')")
mk_w3 w3file "\t'objectcache.engine' => 'file',"
check "W3TC without Redis does not count" test "$(decide)" = socket
# W3TC 0.9.5+ stores master.php as '<?php exit; ?>' + JSON (pretty or one line).
mk_w3j() { mkdir -p "$WWW/$1/wp-content/w3tc-config"; printf '<?php exit; ?>%b' "$2" > "$WWW/$1/wp-content/w3tc-config/master.php"; }
APP_WP=("$(mk_wp w3j "define('DB_HOST', 'localhost');" 'W3 Total Cache Object Cache')")
mk_w3j w3j '{\n    "objectcache.engine": "redis",\n    "objectcache.redis.servers": [\n        "127.0.0.1:6379"\n    ],\n    "memcached.servers": [\n        "127.0.0.1:11211"\n    ]\n}'
check "W3TC JSON config on Redis 127.0.0.1:6379 keeps TCP" test "$(decide)" = tcp
mk_w3j w3j '{"dbcache.engine":"redis","dbcache.redis.servers":["\\/run\\/valkey\\/valkey.sock"],"objectcache.engine":"file","x.path":"\\/tmp\\/a.sock"}'
check "W3TC one-line JSON on the socket is fine" test "$(decide)" = socket
mk_w3j w3j '{"pgcache.engine":"redis","pgcache.redis.servers":["localhost:6379","\\/run\\/valkey\\/valkey.sock"],"z":"\\/tmp\\/b.sock"}'
check "W3TC one-line JSON with a loopback server keeps TCP" test "$(decide)" = tcp
mk_w3j w3j '{"objectcache.engine":"file","pgcache.engine":"disk"}'
check "W3TC JSON without Redis does not count" test "$(decide)" = socket
APP_WP=("$(mk_wp lsc "define('DB_HOST', 'localhost');" 'LiteSpeed Cache object cache')")
printf '{"object":true,"object-kind":true,"object-host":"localhost","object-port":6379}' > "$WWW/lsc/wp-content/.litespeed_conf.dat"
check "LiteSpeed Cache on Redis localhost keeps TCP" test "$(decide)" = tcp
printf '{"object":true,"object-kind":true,"object-host":"\\/run\\/valkey\\/valkey.sock","object-port":0}' > "$WWW/lsc/wp-content/.litespeed_conf.dat"
check "LiteSpeed Cache on the socket is fine" test "$(decide)" = socket
APP_WP=("$(mk_wp unk "define('DB_HOST', 'localhost');" 'Some Object Cache drop-in')")
check "an unknown object-cache.php drop-in counts as TCP" test "$(decide)" = tcp
APP_WP=("$(mk_wp bare "define('WP_REDIS_SERVERS', ['127.0.0.1:6379']);" 'Redis Object Cache Drop-In')")
check "WP_REDIS_SERVERS bare host:port keeps TCP" test "$(decide)" = tcp
APP_WP=("$(mk_wp rsrv "define('WP_REDIS_SERVERS', ['tcp://192.0.2.30:6379']);" 'Redis Object Cache Drop-In')")
check "WP_REDIS_SERVERS on another host is not this cache" test "$(decide)" = socket
APP_WP=()
# (c) PHP session handlers
PH=$VALKEY_SCAN_PHP_ETC/8.3; mkdir -p "$PH/fpm/pool.d" "$PH/fpm/conf.d" "$PH/cli"
printf '[www]\nphp_admin_value[session.save_handler] = redis\nphp_admin_value[session.save_path] = "tcp://127.0.0.1:6379?persistent=1"\n' > "$PH/fpm/pool.d/www.conf"
check "PHP pool session handler on tcp://127.0.0.1 keeps TCP" test "$(decide)" = tcp
valkey_tcp_decide "$dconf" valkey fake_cli "$SOCK" ""
check "... the report names the pool and the unix:// fix" \
  bash -c '[[ $1 == *"php-sessions \`"*"pool.d/www.conf"* && $1 == *"session.save_path = \"unix://"* ]]' _ "${VALKEY_TCP_NOTES[*]}"
printf '[www]\nphp_value[session.save_handler] = redis\nphp_value[session.save_path] = "unix:///run/valkey/valkey.sock"\n' > "$PH/fpm/pool.d/www.conf"
check "PHP sessions on unix:// are fine" test "$(decide)" = socket
rm -f "$PH/fpm/pool.d/www.conf"
printf '[Session]\nsession.save_handler = redis\nsession.save_path = "127.0.0.1:6379"\n' > "$PH/cli/php.ini"
check "php.ini with a schemeless loopback save_path keeps TCP" test "$(decide)" = tcp
printf '[Session]\n;session.save_handler = redis\nsession.save_handler = files\n' > "$PH/cli/php.ini"
check "a commented-out redis handler does not count" test "$(decide)" = socket
printf 'session.save_handler = redis\nsession.save_path = "tcp://192.0.2.40:6379"\n' > "$PH/fpm/conf.d/20-redis.ini"
check "PHP sessions on another host do not count" test "$(decide)" = socket
rm -rf "${VALKEY_SCAN_PHP_ETC:?}"/*
# (d) recent TCP flows, sampled
SS_FLOWS='tcp TIME-WAIT 127.0.0.1:41000 -> 127.0.0.1:6379'
check "a TIME-WAIT flow on the port keeps TCP" test "$(decide)" = tcp
valkey_tcp_decide "$dconf" valkey fake_cli "$SOCK" ""
check "... with a note naming it" has "${VALKEY_TCP_NOTES[*]}" "recent TCP connection on the port (TIME-WAIT 127.0.0.1:41000"
SS_FLOWS=""
if [[ -S $SOCK ]]; then
  : > "$SS_CALLS"; SS_LISTEN=1
  late_cli() { local n; n=$(wc -l < "$SS_CALLS"); [[ "$*" == "-s $SOCK CLIENT LIST" ]] || return 0
    if (( n >= 3 )); then printf 'id=9 addr=127.0.0.1:50000 fd=9 name= cmd=get\n'; else printf 'id=3 addr=%s:0 fd=8 name= cmd=client|list\n' "$SOCK"; fi; }
  VALKEY_TCP_MODE="" ; valkey_tcp_decide "$dconf" valkey late_cli "$SOCK" "" 1
  check "a client seen only in the 3rd sample keeps TCP" test "$VALKEY_TCP_MODE" = tcp
  check "... after 3 samples" test "$(wc -l < "$SS_CALLS" | tr -d ' ')" = 3
  : > "$SS_CALLS"; SS_LISTEN=0
  valkey_tcp_decide "$dconf" valkey late_cli "$SOCK" "" 1
  check "no listener on the port: one sample is enough" bash -c '[[ $1 == socket && $(wc -l < "$2" | tr -d " ") == 1 ]]' _ "$VALKEY_TCP_MODE" "$SS_CALLS"
  # (e) an active server whose clients cannot be listed keeps TCP
  FAKE_CLIENTS='LOADING Valkey is loading the dataset in memory'
  valkey_tcp_decide "$dconf" valkey fake_cli "$SOCK" "" 1
  check "an active server still LOADING keeps TCP (UNKNOWN)" test "$VALKEY_TCP_MODE" = tcp
  check "... with the re-check note" has "${VALKEY_TCP_NOTES[*]}" "could not be listed"
  FAKE_CLIENTS='ERR unknown command'
  check "an active server with a renamed CLIENT keeps TCP" test "$(VALKEY_TCP_MODE=""; valkey_tcp_decide "$dconf" valkey fake_cli "$SOCK" "" 1; printf '%s' "$VALKEY_TCP_MODE")" = tcp
  check "an inactive server (fresh install) still defaults to socket" test "$(decide)" = socket
  FAKE_CLIENTS=""
fi
check "an active server without a client binary keeps TCP" \
  test "$(valkey_live_tcp_clients /nonexistent/cli "$SOCK" 6379 1)" = UNKNOWN
check "callers pass the unit's active state" \
  bash -c 'sed -n "/^optimize_valkey_tune()/,/^}/p" "$1" | grep -q "valkey_tcp_decide \"\$conf\" \"\$kind\" \"\$cli\" \"\$socket_path\" \"\" \"\$active\"" && sed -n "/^install_valkey()/,/^}/p" "$1" | grep -q "valkey_tcp_decide \"\$conf\" valkey \"\$VALKEY_CLI_BIN\" \"\$socket\" \"\" \"\$vk_active\""' _ "$ALL_SRC_FILE"
# (f) 1.22.28: --valkey tcp= is gone, also for an adopted redis-server
rc=$TMP/redis-tcp.conf; printf 'port 6379\n# setup.sh valkey tcp=on\n' > "$rc"
VALKEY_TCP_MODE=""; valkey_tcp_decide "$rc" redis fake_cli "$SOCK" ""
check "1.22.28: an adopted Redis's tcp=on marker no longer keeps TCP" test "$VALKEY_TCP_MODE" = socket
check "1.22.28: the tcp option recorder is gone" not declare -F valkey_redis_record_tcp
check "1.22.28: install_valkey no longer reads OPT[valkey.tcp]" \
  bash -c '! grep -q "OPT\[valkey.tcp\]" "$1"' _ "$ALL_SRC_FILE"
out=$( (kv_set valkey tcp on) 2>&1 ); rcode=$?
check "1.22.28: --valkey tcp=on stops before a change" bash -c '[[ $1 != 0 && $2 == *"removed in 1.22.28"* && $2 == *"Nothing was changed"* ]]' _ "$rcode" "$out"
RETIRED_VALKEY_TCP=""; kv_set valkey tcp auto
check "1.22.28: --valkey tcp=auto is ignored with a note (it is the only behaviour now)" \
  bash -c '[[ $1 == "--valkey tcp=auto" && -z $2 ]]' _ "$RETIRED_VALKEY_TCP" "${OPT[valkey.tcp]:-}"
RETIRED_VALKEY_TCP=""

# (f2) 1.22.28: the known applications move to the socket
if [[ -S $SOCK ]]; then
(
  MS=$TMP/move; mkdir -p "$MS"; WWW=$MS/www; mkdir -p "$WWW"
  export VALKEY_SOCKET_BACKUP_ROOT=$MS/backup
  VALKEY_SOCKET_BACKUP_DIR=""
  valkey_pong() { return 0; }
  valkey_ensure_www_group() { return 1; }
  POOLGRP=1
  valkey_ensure_pool_groups() { return "$POOLGRP"; }
  RELOADS=$MS/reloads; : > "$RELOADS"
  restart_php_workers_for_group() { printf 'reload %s\n' "$1" >> "$RELOADS"; }
  php_cli_path() { return 1; }              # no PHP CLI here: lint skipped
  php_fpm_test() { return 0; }
  OPT_REPORT=()
  opt_report() { OPT_REPORT+=("$*"); }
  mv_run() { VALKEY_SOCKET_BACKUP_DIR=""; OPT_REPORT=(); valkey_socket_migrate_apps valkey "$SOCK" fake_cli 6379; }
  scan_t() { valkey_app_cache_scan 6379 | awk -F'\t' -v f="$1" '$2 == f { print $3 }' | head -n1; }

  # WordPress, Redis Object Cache with HOST/PORT
  w=$(mk_wp mw "define('DB_HOST', 'localhost');\ndefine( 'WP_REDIS_HOST', '127.0.0.1' );\ndefine('WP_REDIS_PORT', 6379);\ndefine('WP_REDIS_PREFIX', 'mw:');\n/* That's all, stop editing! Happy publishing. */\nrequire_once ABSPATH . 'wp-settings.php';" 'Redis Object Cache Drop-In')
  chmod 640 "$w"; ino=$(ls -i "$w" | awk '{print $1}')
  APP_WP=("$w"); APP_XF=(); APP_CHEV=()
  mv_run
  check "move: WordPress Redis Object Cache now reads socket" test "$(scan_t "$w")" = socket
  check "move: ... WP_REDIS_HOST/PORT are gone, the socket pair is written before 'That's all'" \
    bash -c '! grep -q "WP_REDIS_HOST\|WP_REDIS_PORT" "$1" && [[ $(grep -n "WP_REDIS_PATH" "$1" | cut -d: -f1) -lt $(grep -n "That.s all" "$1" | cut -d: -f1) ]] && grep -q "WP_REDIS_SCHEME., .unix" "$1" && grep -q "WP_REDIS_PREFIX" "$1"' _ "$w"
  check "move: ... the file keeps its inode and mode" bash -c '[[ $(ls -i "$1" | awk "{print \$1}") == $2 && $(stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1") == 640 ]]' _ "$w" "$ino"
  check "move: ... the original is backed up under its path" bash -c 'f=$(find "$1" -path "*$2" -type f | head -n1); [[ -n $f ]] && grep -q "WP_REDIS_HOST" "$f"' _ "$VALKEY_SOCKET_BACKUP_ROOT" "/mw/wp-config.php"
  check "move: ... PHP-FPM reloaded once" test "$(grep -c reload "$RELOADS")" = 1
  check "move: ... reported" has "${OPT_REPORT[*]}" "wordpress \`$w\` -> \`$SOCK\`"
  check "move: ... and counted" test "$VALKEY_SOCKET_MOVED" = 1
  : > "$RELOADS"; mv_run
  check "move: a second run changes nothing (idempotent)" bash -c '[[ $1 == 0 && ! -s $2 ]]' _ "$VALKEY_SOCKET_MOVED" "$RELOADS"
  # The plugin default (drop-in, no defines)
  w2=$(mk_wp mw2 "define('DB_HOST', 'localhost');\nrequire_once ABSPATH . 'wp-settings.php';" 'Redis Object Cache Drop-In')
  APP_WP=("$w2"); mv_run
  check "move: a drop-in on the plugin default 127.0.0.1:6379 gets the socket pair" test "$(scan_t "$w2")" = socket
  # Not moved: W3TC-style unknown drop-in, WP_REDIS_SERVERS, multi-line define, no anchor
  w3=$(mk_wp mw3 "define('DB_HOST', 'localhost');\nrequire_once ABSPATH . 'wp-settings.php';" 'Some Object Cache drop-in')
  w4=$(mk_wp mw4 "define('WP_REDIS_SERVERS', ['127.0.0.1:6379']);\nrequire_once ABSPATH . 'wp-settings.php';" 'Redis Object Cache Drop-In')
  w5=$(mk_wp mw5 "define('WP_REDIS_HOST',\n  '127.0.0.1');\nrequire_once ABSPATH . 'wp-settings.php';" 'Redis Object Cache Drop-In')
  w6=$(mk_wp mw6 "define('WP_REDIS_HOST', '127.0.0.1');" 'Redis Object Cache Drop-In')
  for f in "$w3" "$w4" "$w5" "$w6"; do cp "$f" "$f.before"; done
  APP_WP=("$w3" "$w4" "$w5" "$w6"); mv_run
  check "move: an unknown drop-in, WP_REDIS_SERVERS, a multi-line define and a file without an anchor stay untouched" \
    bash -c 'for f; do cmp -s "$f" "$f.before" || exit 1; done' _ "$w3" "$w4" "$w5" "$w6"
  check "move: ... each with a warning naming the file and the reason" \
    bash -c '[[ $1 == *"mw3/wp-config.php\` kept on TCP: its object cache is not the Redis Object Cache"* && $1 == *"mw4/wp-config.php\` kept on TCP: it defines WP_REDIS_SERVERS"* && $1 == *"mw5/wp-config.php\` kept on TCP: a WP_REDIS_ define spans"* && $1 == *"mw6/wp-config.php\` kept on TCP: it has no"* ]]' _ "${VALKEY_SOCKET_NOTES[*]}"
  APP_WP=()
  # A failed lint puts the original back
  php_cli_path() { printf '%s' "$MS/badphp"; }
  printf '#!/bin/sh\nexit 255\n' > "$MS/badphp"; chmod +x "$MS/badphp"
  w7=$(mk_wp mw7 "define('WP_REDIS_HOST', '127.0.0.1');\nrequire_once ABSPATH . 'wp-settings.php';" 'Redis Object Cache Drop-In')
  cp "$w7" "$w7.before"; APP_WP=("$w7"); mv_run
  check "move: a rewrite that fails php -l is put back" bash -c 'cmp -s "$1" "$1.before" && [[ $2 == *"did not pass php -l"* ]]' _ "$w7" "${VALKEY_SOCKET_NOTES[*]}"
  php_cli_path() { return 1; }
  APP_WP=()

  # XenForo: array form and the ['host'] form (+ SV/RedisCache 'server')
  x1=$(mk_xf mx1 "\$config['cache']['enabled'] = true;\n\$config['cache']['provider'] = 'SV\\\\\\\\RedisCache\\\\\\\\Redis';\n\$config['cache']['config'] = [\n  'server' => '127.0.0.1',\n  'port' => 6379,\n  'database' => 1,\n];\n\$config['db']['host'] = 'localhost';\n\$config['db']['port'] = 3306;")
  x2=$(mk_xf mx2 "\$config['cache']['enabled'] = true;\n\$config['cache']['provider'] = 'Redis';\n\$config['cache']['config']['host'] = 'localhost';\n\$config['cache']['config']['port'] = '6379';")
  APP_XF=("$x1" "$x2"); mv_run
  check "move: XenForo array form ('server' + port) reads socket" test "$(scan_t "$x1")" = socket
  check "move: ... server is the socket, port 0, database kept" \
    bash -c 'grep -qxF "$2" "$1" && grep -qxF "$3" "$1" && grep -qxF "$4" "$1"' _ "$x1" "  'server' => '$SOCK'," "  'port' => 0," "  'database' => 1,"
  check "move: ... the DB host and port outside the cache block are untouched" \
    bash -c 'grep -qxF "$2" "$1" && grep -qxF "$3" "$1"' _ "$x1" "\$config['db']['host'] = 'localhost';" "\$config['db']['port'] = 3306;"
  check "move: XenForo ['host'] form reads socket with port 0" \
    bash -c 'grep -qxF "$2" "$1" && grep -qxF "$3" "$1"' _ "$x2" "\$config['cache']['config']['host'] = '$SOCK';" "\$config['cache']['config']['port'] = 0;"
  APP_XF=()

  # Chevereto cache + sessions (query kept)
  c1=$(mk_chev mc1 "  'CHEVERETO_CACHE_DRIVER' => 'redis', 'CHEVERETO_CACHE_HOST' => '127.0.0.1', 'CHEVERETO_CACHE_PORT' => '6379',\n  'CHEVERETO_SESSION_SAVE_HANDLER' => 'redis', 'CHEVERETO_SESSION_SAVE_PATH' => 'tcp://127.0.0.1:6379?database=2',")
  APP_CHEV=("$c1"); mv_run
  sc=$(valkey_app_cache_scan 6379)
  check "move: Chevereto cache and sessions read socket" \
    bash -c '[[ $1 == *"chevereto-cache	$2	socket"* && $1 == *"chevereto-sessions	$2	socket"* ]]' _ "$sc" "$c1/app/env.php"
  check "move: ... session path keeps its query" has "$(cat "$c1/app/env.php")" "'unix://$SOCK?database=2'"
  check "move: ... cache port is '0'" has "$(cat "$c1/app/env.php")" "'CHEVERETO_CACHE_PORT' => '0'"
  APP_CHEV=()

  # PHP sessions in an FPM pool and php.ini; a missing save_path stays
  PH=$VALKEY_SCAN_PHP_ETC/8.4; mkdir -p "$PH/fpm/pool.d" "$PH/cli"
  printf '[www]\nphp_admin_value[session.save_handler] = redis\nphp_admin_value[session.save_path] = "tcp://127.0.0.1:6379?persistent=1&database=3"\n' > "$PH/fpm/pool.d/www.conf"
  printf '[Session]\nsession.save_handler = redis\n' > "$PH/cli/php.ini"; cp "$PH/cli/php.ini" "$MS/php.ini.before"
  mv_run
  check "move: an FPM pool's session.save_path becomes unix:// (query kept)" \
    line_in "$PH/fpm/pool.d/www.conf" "php_admin_value[session.save_path] = \"unix://$SOCK?persistent=1&database=3\""
  check "move: a redis handler without a save_path is left alone, with a warning" \
    bash -c 'cmp -s "$1" "$2" && [[ $3 == *"cli/php.ini\` kept on TCP: the rewrite did not take"* ]]' _ "$PH/cli/php.ini" "$MS/php.ini.before" "${VALKEY_SOCKET_NOTES[*]}"
  php_fpm_test() { return 1; }
  printf '[www]\nphp_value[session.save_handler] = redis\nphp_value[session.save_path] = "127.0.0.1:6379"\n' > "$PH/fpm/pool.d/www.conf"; cp "$PH/fpm/pool.d/www.conf" "$MS/pool.before"
  mv_run
  check "move: a pool that fails php-fpm -t after the rewrite is put back" \
    bash -c 'cmp -s "$1" "$2" && [[ $3 == *"php-fpm 8.4 -t failed"* ]]' _ "$PH/fpm/pool.d/www.conf" "$MS/pool.before" "${VALKEY_SOCKET_NOTES[*]}"
  php_fpm_test() { return 0; }
  rm -rf "${VALKEY_SCAN_PHP_ETC:?}"/*

  # A pool user that had to join the socket group: PHP-FPM reloads BEFORE the edit
  POOLGRP=0; : > "$RELOADS"
  w9=$(mk_wp mw9 "define('WP_REDIS_HOST', '127.0.0.1');\nrequire_once ABSPATH . 'wp-settings.php';" 'Redis Object Cache Drop-In')
  APP_WP=("$w9"); mv_run
  rep=$(printf '%s\n' "${OPT_REPORT[@]}")
  check "move: a new group member makes PHP-FPM reload before the edit, and once after" \
    bash -c '[[ $(grep -c reload "$1") == 2 ]] && f=$(grep -n "reloaded first" <<<"$2" | cut -d: -f1) && m=$(grep -n "mw9/wp-config.php\` -> " <<<"$2" | cut -d: -f1) && [[ $f -lt $m ]]' _ "$RELOADS" "$rep"
  POOLGRP=1; APP_WP=()
  # Pingvin: with and without socket support; a backend that does not come back
  PV=$MS/pv; mkdir -p "$PV/a/backend/dist/src/cache" "$PV/b/backend"
  printf '{"name":"pingvin-share-backend"}\n' | tee "$PV/a/backend/package.json" > "$PV/b/backend/package.json"
  : > "$PV/a/backend/dist/src/cache/redisOptions.util.js"
  printf 'PORT=8080\nCACHE_REDIS_ENABLED=true\nCACHE_REDIS_URL=redis://:p%%40w@127.0.0.1:6379/2\n' > "$PV/a/backend/.env"; chmod 600 "$PV/a/backend/.env"
  printf 'CACHE_REDIS_ENABLED=true\nCACHE_REDIS_URL="redis://127.0.0.1:6379"\n' > "$PV/b/backend/.env"; cp "$PV/b/backend/.env" "$MS/pvb.before"
  export VALKEY_SCAN_PINGVIN_GLOB="$PV/*/backend/.env"
  sc=$(valkey_app_cache_scan 6379)
  check "scan: a Pingvin .env on 127.0.0.1 is a TCP user; one without socket support is flagged" \
    bash -c 's=$3; [[ $s == *"pingvin	$1	tcp	"* && $s == *"pingvin	$2	tcp	nosocket"* ]]' _ "$PV/a/backend/.env" "$PV/b/backend/.env" "$sc"
  plan=$(valkey_socket_plan Valkey)
  check "dry run: the plan lists the Pingvin move and the one that stays on TCP" \
    bash -c '[[ $1 == *"socket only (port 0)"* && $1 == *"$2: CACHE_REDIS_URL -> unix://"* && $1 == *"$3: stays on TCP (this Pingvin build has no Unix socket support"* ]]' _ "$plan" "$PV/a/backend/.env" "$PV/b/backend/.env"
  RESTARTS=$MS/restarts; : > "$RESTARTS"
  valkey_units_for_env() { [[ $1 == */a/backend/.env ]] && printf 'pingvin-back.service\n'; return 0; }
  ON_SOCKET=1; : > "$RELOADS"
  valkey_unit_on_socket() { [[ $ON_SOCKET == 1 ]]; }
  systemctl() { [[ $1 == restart ]] && printf 'restart %s\n' "$2" >> "$RESTARTS"; return 0; }
  mv_run
  check "move: Pingvin with socket support gets unix:// (credentials and db kept)" \
    line_in "$PV/a/backend/.env" "CACHE_REDIS_URL=unix://:p%40w@$SOCK?db=2"
  check "move: ... its backend restarted and was seen on the socket" \
    bash -c '[[ $(cat "$1") == "restart pingvin-back.service" && $2 == *"pingvin-back.service restarted: connected to"* ]]' _ "$RESTARTS" "${OPT_REPORT[*]}"
  check "move: ... the .env keeps mode 600" bash -c '[[ $(stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1") == 600 ]]' _ "$PV/a/backend/.env"
  check "move: ... no PHP-FPM reload for a Pingvin-only move" bash -c '! grep -q reload "$1"' _ "$RELOADS"
  check "move: a Pingvin without socket support is left alone and named" \
    bash -c 'cmp -s "$1" "$2" && [[ $3 == *"b/backend/.env\` kept on TCP: this Pingvin build cannot reach a Unix socket"* ]]' _ "$PV/b/backend/.env" "$MS/pvb.before" "${VALKEY_SOCKET_NOTES[*]}"
  printf 'CACHE_REDIS_ENABLED=true\nCACHE_REDIS_URL=redis://127.0.0.1:6379\n' > "$PV/a/backend/.env"; cp "$PV/a/backend/.env" "$MS/pva.before"
  ON_SOCKET=0; VALKEY_PINGVIN_WAIT=3; : > "$RESTARTS"
  sleep() { :; }
  mv_run
  check "move: a backend that does not come back on the socket gets its .env back and restarts on it" \
    bash -c 'cmp -s "$1" "$2" && [[ $(grep -c "restart pingvin-back.service" "$3") == 2 && $4 == *"did not connect to"* ]]' _ "$PV/a/backend/.env" "$MS/pva.before" "$RESTARTS" "${VALKEY_SOCKET_NOTES[*]}"
  # A backend that fails to restart: the same unit is restarted again on the old .env
  printf 'CACHE_REDIS_ENABLED=true\nCACHE_REDIS_URL=redis://127.0.0.1:6379\n' > "$PV/a/backend/.env"
  : > "$RESTARTS"; FAILFIRST=1
  systemctl() { if [[ $1 == restart ]]; then printf 'restart %s\n' "$2" >> "$RESTARTS"; if (( FAILFIRST )); then FAILFIRST=0; return 1; fi; fi; return 0; }
  mv_run
  check "move: a backend that fails to restart gets its .env back and the same unit restarted" \
    bash -c 'cmp -s "$1" "$2" && [[ $(grep -c "restart pingvin-back.service" "$3") == 2 && $4 == *"pingvin-back.service failed to restart"* ]]' _ "$PV/a/backend/.env" "$MS/pva.before" "$RESTARTS" "${VALKEY_SOCKET_NOTES[*]}"
  unset -f sleep systemctl
  check "pingvin url: plain loopback -> unix://SOCKET" test "$(valkey_pingvin_socket_url redis://127.0.0.1:6379 /run/valkey/valkey.sock)" = "unix:///run/valkey/valkey.sock"
  check "pingvin url: db 0 adds no query" test "$(valkey_pingvin_socket_url redis://localhost:6379/0 /s.sock)" = "unix:///s.sock"
  unset VALKEY_SCAN_PINGVIN_GLOB

  # Not live yet: nothing is touched
  valkey_pong() { return 1; }
  w8=$(mk_wp mw8 "define('WP_REDIS_HOST', '127.0.0.1');\nrequire_once ABSPATH . 'wp-settings.php';" 'Redis Object Cache Drop-In')
  cp "$w8" "$w8.before"; APP_WP=("$w8"); mv_run
  check "move: nothing moves while the socket does not answer" \
    bash -c 'cmp -s "$1" "$1.before" && [[ $2 == *"does not answer yet"* ]]' _ "$w8" "${VALKEY_SOCKET_NOTES[*]}"
  printf 'PASSCOUNT %d %d\n' "$PASS" "$FAIL" > "$MS/counts"
)
read -r _ PASS FAIL < "$TMP/move/counts"
else
  printf 'SKIP  1.22.28 move cases (no AF_UNIX helper)\n'
fi
# (f4) every PHP-FPM pool user joins the socket group
(
  PG=$TMP/poolgrp; mkdir -p "$PG/php/8.4/fpm/pool.d" "$PG/php/8.5/fpm/pool.d"
  printf '[a]\nuser = site1\ngroup = site1\n' > "$PG/php/8.4/fpm/pool.d/a.conf"
  printf '[b]\nuser = "www-data"\n' > "$PG/php/8.5/fpm/pool.d/b.conf"
  printf '[c]\nuser = member\n' > "$PG/php/8.5/fpm/pool.d/c.conf"
  export VALKEY_SCAN_PHP_ETC=$PG/php
  getent() { return 0; }
  id() { case "$1" in -u) return 0 ;; -nG) [[ $2 == member ]] && printf 'member valkey\n' || printf '%s\n' "$2" ;; esac; }
  usermod() { printf '%s\n' "$*" >> "$PG/usermod"; }
  OPT_REPORT=(); opt_report() { OPT_REPORT+=("$*"); }
  valkey_ensure_pool_groups valkey; r=$?
  printf '%s\n' "$r" > "$PG/rc"
  usermod() { return 0; }; id() { case "$1" in -u) return 0 ;; -nG) printf 'x valkey\n' ;; esac; }
  valkey_ensure_pool_groups valkey; printf '%s\n' "$?" >> "$PG/rc"
)
check "pool groups: www-data and each pool user outside the group join it (members are left alone)" \
  bash -c '[[ $(sort "$1") == $'"'"'-aG valkey site1\n-aG valkey www-data'"'"' ]]' _ "$TMP/poolgrp/usermod"
check "pool groups: 0 when someone joined, 1 when all were members" test "$(tr '\n' ' ' < "$TMP/poolgrp/rc")" = "0 1 "
# (f3) valkey_unit_on_socket reads ss -Hx as a real host prints it
(
  US=$TMP/unitsock; mkdir -p "$US/cg/system.slice/pv.service" "$US/proc/4242/fd"
  printf '4242\n' > "$US/cg/system.slice/pv.service/cgroup.procs"
  ln -s 'socket:[85689438]' "$US/proc/4242/fd/3"; ln -s '/dev/null' "$US/proc/4242/fd/1"
  export VALKEY_CGROUP_ROOT=$US/cg VALKEY_PROC_ROOT=$US/proc
  systemctl() { [[ "$*" == "show -p ControlGroup --value pv.service" ]] && printf '/system.slice/pv.service\n'; return 0; }
  SSX=$'u_str ESTAB 0      0      /run/valkey/valkey.sock 85690396 * 85689438\nu_str ESTAB 0      0      /run/other.sock 1 * 2'
  ss() { [[ $1 == -Hx ]] && printf '%s\n' "$SSX"; return 0; }
  r1=no; valkey_unit_on_socket pv.service /run/valkey/valkey.sock && r1=yes
  SSX=$'u_str ESTAB 0      0      /run/valkey/valkey.sock 85690396 * 99999999\nu_str ESTAB 0      0      * 85689438 * 85690396'
  r2=no; valkey_unit_on_socket pv.service /run/valkey/valkey.sock && r2=yes
  printf '%s %s\n' "$r1" "$r2" > "$US/result"
)
read -r r1 r2 < "$TMP/unitsock/result"
check "socket check: a unit process holding the peer of an accepted socket connection is on the socket" test "$r1" = yes
check "socket check: ... a connection of another client (or the client's own line) does not count" test "$r2" = no
check "move: optimize_valkey_tune moves the apps before deciding, and samples live connections after a move" \
  bash -c 'b=$(sed -n "/^optimize_valkey_tune()/,/^}/p" "$1"); m=$(grep -n "valkey_socket_migrate_apps \"" <<<"$b" | head -n1 | cut -d: -f1); d=$(grep -n "valkey_tcp_decide \"\$conf" <<<"$b" | head -n1 | cut -d: -f1); [[ -n $m && $m -lt $d ]] && grep -q "VALKEY_TCP_ESTAB_ONLY=1" <<<"$b"' _ "$ALL_SRC_FILE"
# (g) online port only on a live socket without a forced restart
check "F22/F32: CONFIG SET port runs only over a live socket and without a forced restart" \
  bash -c 'sed -n "/^optimize_valkey_tune()/,/^}/p" "$1" | grep -B1 "valkey_online_port \"\$cli\" \"\$conf\"" | grep -q "if (( \${#live_ep\[@\]} )) && (( ! socket_changed && ! unit_changed )); then"' _ "$ALL_SRC_FILE"
check "F22: the snapshot settings go first and a refusal is reported" \
  bash -c 'b=$(sed -n "/^optimize_valkey_tune()/,/^}/p" "$1"); p=$(grep -n "! valkey_live_persist_on" <<<"$b" | head -n1 | cut -d: -f1); o=$(grep -n "valkey_online_port \"\$cli\"" <<<"$b" | cut -d: -f1); [[ -n $p && $p -lt $o ]] && [[ $(grep -c "refused the snapshot settings\|did not take the snapshot settings" <<<"$b") == 2 ]] && ! grep -q "valkey_live_persist_on.*|| true" <<<"$b"' _ "$ALL_SRC_FILE"


# ---------------------------------------------------------------------------
# Chevereto sessions check (1.22.5): warn when a site's sessions are not in Valkey
# ---------------------------------------------------------------------------
CS=$TMP/chevsess; mkdir -p "$CS/nginx/conf.d" "$CS/php/8.5/fpm/pool.d" "$CS/a/app" "$CS/b/app" "$CS/c/app" "$CS/d/app"
printf 'unixsocket /run/valkey/valkey.sock\nport 0\n' > "$CS/valkey.conf"
printf "<?php\nreturn [\n  'CHEVERETO_DB_NAME' => 'x',\n];\n" > "$CS/a/app/env.php"
printf "<?php\nreturn [\n  'CHEVERETO_SESSION_SAVE_HANDLER' => 'redis', 'CHEVERETO_SESSION_SAVE_PATH' => 'unix:///run/valkey/valkey.sock?prefix=chv:SESSION:',\n];\n" > "$CS/b/app/env.php"
printf "<?php\nreturn [\n  // 'CHEVERETO_SESSION_SAVE_HANDLER' => 'redis',\n  'CHEVERETO_SESSION_SAVE_HANDLER' => 'files', 'CHEVERETO_SESSION_SAVE_PATH' => '/var/lib/chev-sess',\n];\n" > "$CS/c/app/env.php"
printf "<?php\nreturn [];\n" > "$CS/d/app/env.php"
printf 'server {\n    root %s;\n    fastcgi_param CHEVERETO_SESSION_SAVE_HANDLER redis;\n    fastcgi_param CHEVERETO_SESSION_SAVE_PATH "tcp://127.0.0.1:6379";\n}\n' "$CS/d" > "$CS/nginx/conf.d/d.conf"
cs_run() ( # roots... -> report + warnings
  OPT_REPORT=()
  warn() { printf 'WARN %s\n' "$*"; }
  nginx_vhost_root() { sed -nE 's/^[[:space:]]*root[[:space:]]+([^;]+);.*/\1/p' "$1" | head -n1; }
  APP_CHEV=("$@")
  CHEV_SESSION_CACHE_CONFS=${CS_CONFS-$CS/valkey.conf}
  chevereto_session_check "$CS/nginx" "$CS/php"
  printf '%s\n' "${OPT_REPORT[@]}"
)
out=$(cs_run "$CS/a")
check "Chevereto sessions: default (no handler set) warns: files in /tmp" \
  bash -c '[[ $1 == *"WARN Chevereto"*"/a: PHP sessions are files in /tmp, not Valkey"* && $1 == *"**WARNING**"* ]]' _ "$out"
check "Chevereto sessions: the warning gives the env.php lines with the local socket" \
  has "$out" "'CHEVERETO_SESSION_SAVE_PATH' => 'unix:///run/valkey/valkey.sock'"
out=$(cs_run "$CS/b")
check "Chevereto sessions: redis on the local socket is reported as fine, no warning" \
  bash -c '[[ $1 == *"sessions in Valkey over the local socket"* && $1 != *WARN* ]]' _ "$out"
out=$(cs_run "$CS/c")
check "Chevereto sessions: an explicit files handler warns with its path (commented lines ignored)" \
  bash -c '[[ $1 == *"files in /var/lib/chev-sess"* && $1 == *WARN* ]]' _ "$out"
out=$(cs_run "$CS/d")
check "Chevereto sessions: a vhost fastcgi_param redis counts (TCP noted, no warning)" \
  bash -c '[[ $1 == *"sessions in Valkey/Redis at \`tcp://127.0.0.1:6379\`"* && $1 == *"fastcgi_param"* && $1 != *WARN* ]]' _ "$out"
printf "<?php\nreturn ['CHEVERETO_SESSION_SAVE_HANDLER' => 'files'];\n" > "$CS/d/app/env.php"
out=$(cs_run "$CS/d")
check "Chevereto sessions: env.php files vs fastcgi_param redis is a conflict warning" \
  bash -c '[[ $1 == *"set differently"* && $1 == *WARN* ]]' _ "$out"
printf "<?php\nreturn [];\n" > "$CS/d/app/env.php"; rm -f "$CS/nginx/conf.d/d.conf"
printf '[www]\nenv[CHEVERETO_SESSION_SAVE_HANDLER] = redis\nenv[CHEVERETO_SESSION_SAVE_PATH] = "unix:///run/valkey/valkey.sock"\n' > "$CS/php/8.5/fpm/pool.d/www.conf"
out=$(cs_run "$CS/d")
check "Chevereto sessions: an FPM pool env[] redis counts" \
  bash -c '[[ $1 == *"over the local socket"* && $1 == *"env[]"* && $1 != *WARN* ]]' _ "$out"
rm -f "$CS/php/8.5/fpm/pool.d/www.conf"
out=$(CS_CONFS="$CS/none.conf" cs_run "$CS/a")
check "Chevereto sessions: without Valkey the warning says to install it" has "$out" "setup.sh --valkey"
out=$(cs_run)
check "Chevereto sessions: no Chevereto site, no section" test -z "$out"
out=$(cs_run "$CS/a" "$CS/b")
check "Chevereto sessions: one section, one line per site" \
  bash -c '[[ $(grep -c "^## Chevereto sessions" <<<"$1") -eq 1 && $(grep -c "^- " <<<"$1") -eq 2 ]]' _ "$out"
check "Chevereto sessions: --optimize runs the check whenever nginx is managed" \
  grep -q 'chevereto_session_check /etc/nginx /etc/php' "$ROOT/lib/restart.sh"

# Review fixes: pool scope, single quotes, redis without a path.
mkdir -p "$CS/php/8.4/fpm/pool.d"
printf "<?php\nreturn [];\n" > "$CS/d/app/env.php"
printf '[a]\nchdir = %s\nenv[CHEVERETO_SESSION_SAVE_HANDLER] = redis\nenv[CHEVERETO_SESSION_SAVE_PATH] = "unix:///run/valkey/valkey.sock"\n' "$CS/b" > "$CS/php/8.5/fpm/pool.d/a.conf"
printf '[other]\nchdir = /srv/other\n' > "$CS/php/8.4/fpm/pool.d/other.conf"
out=$(cs_run "$CS/d")
check "Chevereto sessions: another site's pool env[] does not count for this site" \
  bash -c '[[ $1 == *"files in /tmp"* && $1 == *WARN* ]]' _ "$out"
rm -f "$CS/php/8.5/fpm/pool.d/a.conf" "$CS/php/8.4/fpm/pool.d/other.conf"
printf "server {\n    root %s;\n    fastcgi_param CHEVERETO_SESSION_SAVE_HANDLER 'redis';\n    fastcgi_param CHEVERETO_SESSION_SAVE_PATH 'unix:///run/valkey/valkey.sock';\n}\n" "$CS/d" > "$CS/nginx/conf.d/d.conf"
out=$(cs_run "$CS/d")
check "Chevereto sessions: single-quoted fastcgi_param values are understood" \
  bash -c '[[ $1 == *"over the local socket"* && $1 != *WARN* ]]' _ "$out"
printf "server {\n    root %s;\n    fastcgi_param CHEVERETO_SESSION_SAVE_HANDLER redis;\n}\n" "$CS/d" > "$CS/nginx/conf.d/d.conf"
out=$(cs_run "$CS/d")
check "Chevereto sessions: redis with no save path warns instead of 'socket /tmp'" \
  bash -c '[[ $1 == *"no CHEVERETO_SESSION_SAVE_PATH is set"* && $1 == *WARN* && $1 != *"socket \`/tmp\`"* ]]' _ "$out"
rm -f "$CS/nginx/conf.d/d.conf"

# ---------------------------------------------------------------------------
# 1.22.34: one Valkey restart per --optimize (the BOLT swap carries the
# tuner's and the activate's restarts) and bolt=nolbr / noperf for Valkey
# ---------------------------------------------------------------------------
RS=$TMP/onerestart; mkdir -p "$RS"
# tools/valkey-build.sh on a stubbed host: systemctl restarts are counted in
# $T/restarts (one line each), $T/active and $T/restart_ok steer the unit.
rs_tool() ( # shell code
  T=$RS/tool
  export VALKEY_BUILD_SOURCE_ONLY=1 VALKEY_BUILD_ROOT=$T/root VALKEY_BUILD_UNIT_DIR=$T/units \
         VALKEY_BUILD_CACHE=$T/cache VALKEY_BUILD_VALKEY_CONF=$T/valkey.conf VALKEY_BUILD_LINK_DIR=$T/links \
         VALKEY_BUILD_LOG_DIR=$T/logs VALKEY_BUILD_LEGACY_APT_HOOK=$T/none
  # shellcheck disable=SC1090,SC1091
  source "$ROOT/tools/valkey-build.sh" >/dev/null 2>&1
  set +eE; trap - ERR
  need_root() { :; }; unit_is_ours() { return 0; }; pkg_installed() { return 1; }
  cmd_layout() { :; }; answers() { return 0; }; logger() { :; }
  cpu_fingerprint_matches() { return 0; }
  systemctl() {
    case $1 in
      is-active) [[ $(cat "$T/active") == 1 ]] ;;
      is-enabled) printf 'enabled\n' ;;
      show) cat "$T/pid" 2>/dev/null || true ;;
      # $T/restart_ok: one answer per restart ("0 1"); the last one stays.
      start|restart) printf '%s\n' "$1" >> "$T/restarts"
        local ok rest=""; read -r ok rest < "$T/restart_ok"
        [[ -n $rest ]] && printf '%s\n' "$rest" > "$T/restart_ok"
        [[ $ok == 1 ]] ;;
      *) return 0 ;;
    esac
  }
  eval "$1"
)
rs_setup() { # -> an active build 9.0.1 (bin "old") and a staged 9.0.2 (bin "new")
  local T=$RS/tool
  rm -rf "$T"; mkdir -p "$T/root/bin" "$T/root/lto" "$T/root/staging/bin" "$T/root/staging/lto" "$T/cache" "$T/logs" "$T/llvm"
  printf 'old\n' > "$T/root/bin/valkey-server"
  printf 'valkey=9.0.1\nbolt=1\n' > "$T/root/build.info"
  printf 'new\n' > "$T/root/staging/bin/valkey-server"
  printf 'lto\n' > "$T/root/staging/lto/valkey-server.lto"
  printf 'valkey=9.0.2\nbolt=0\n' > "$T/root/staging/build.info"
  chmod 755 "$T/root/bin/valkey-server" "$T/root/staging/bin/valkey-server"
  printf '1\n' > "$T/active"; printf '1\n' > "$T/restart_ok"; : > "$T/restarts"; rm -f "$T/pid"
}
rs_n() { grep -c . "$1" 2>/dev/null || true; }
T1=$RS/tool

rs_setup
out=$(rs_tool 'VALKEY_BUILD_DEFER_RESTART=1 cmd_activate 2>&1')
check "one restart: activate with VALKEY_BUILD_DEFER_RESTART=1 on a running unit does not restart" \
  bash -c '[[ $(grep -c . "$1") == 0 && $2 == *"restart deferred"* ]]' _ "$T1/restarts" "$out"
check "one restart: ... the new build is installed and PREV is kept as its rollback copy" \
  bash -c '[[ $(cat "$1/bin/valkey-server") == new && $(cat "$1/prev/bin/valkey-server") == old && ! -d $1/staging ]]' _ "$T1/root"
check "one restart: ... the marker says the new build never ran (prev)" grep -qw prev "$T1/root/restart-pending"
out=$(rs_tool 'printf "0\n" > "$T/restart_ok"; ( cmd_restart ) 2>&1; echo "rc=$?"')
check "one restart: a failed 'restart' puts the previous build back and says so" \
  bash -c '[[ $2 == *"the previous build is back"* && $2 == *"rc=1"* && $(cat "$1/bin/valkey-server") == old && $(grep -c "^valkey=9.0.1" "$1/build.info") == 1 && ! -e $1/restart-pending ]]' _ "$T1/root" "$out"
check "one restart: ... restart, then the restart on the previous build (2)" test "$(rs_n "$T1/restarts")" = 2
rs_setup
rs_tool 'VALKEY_BUILD_DEFER_RESTART=1 cmd_activate >/dev/null 2>&1'
out=$(rs_tool '( cmd_restart ) 2>&1; echo "rc=$?"')
check "one restart: 'restart' after a deferred activate: one restart, marker cleared, new build stays" \
  bash -c '[[ $2 == *"rc=0"* && $(grep -c . "$3") == 1 && $(cat "$1/bin/valkey-server") == new && ! -e $1/restart-pending ]]' _ "$T1/root" "$out" "$T1/restarts"
rs_setup
printf 'unit\n' > "$T1/root/restart-pending"; rm -rf "$T1/root/staging"
mkdir -p "$T1/root/prev/bin"; printf 'older\n' > "$T1/root/prev/bin/valkey-server"
out=$(rs_tool 'printf "0\n" > "$T/restart_ok"; ( cmd_restart ) 2>&1; echo "rc=$?"')
check "one restart: a marker for a unit change only never restores an older PREV" \
  bash -c '[[ $2 == *"rc=1"* && $2 != *"previous build is back"* && $(cat "$1/bin/valkey-server") == old ]]' _ "$T1/root" "$out"
rs_setup
rs_tool 'cmd_activate >/dev/null 2>&1'
check "one restart: without the flag a staged build restarts the running unit as before (1, no marker)" \
  bash -c '[[ $(grep -c . "$1") == 1 && ! -e $2/restart-pending ]]' _ "$T1/restarts" "$T1/root"
rs_setup; printf '0\n' > "$T1/active"
rs_tool 'VALKEY_BUILD_DEFER_RESTART=1 cmd_activate >/dev/null 2>&1'
check "one restart: a unit that is down starts despite the flag (fresh install, CPU chain)" \
  bash -c '[[ $(grep -c . "$1") == 1 && ! -e $2/restart-pending ]]' _ "$T1/restarts" "$T1/root"
rs_setup; rm -rf "$T1/root/staging"; printf 'prev\n' > "$T1/root/restart-pending"
rs_tool 'cmd_activate >/dev/null 2>&1'
check "one restart: a marker left by an interrupted run makes the next activate restart (and clears it)" \
  bash -c '[[ $(grep -c . "$1") == 1 && ! -e $2/restart-pending ]]' _ "$T1/restarts" "$T1/root"
rs_setup; rm -rf "$T1/root/staging"; printf 'conf pid=100\n' > "$T1/root/restart-pending"; printf '100\n' > "$T1/pid"
out=$(rs_tool 'cmd_status 2>&1')
check "one restart: status shows a live marker as ', restart pending'" has "$out" ", restart pending"
rs_tool 'cmd_activate >/dev/null 2>&1'
check "one restart: the tuner's marker (conf) of the serving process makes the activate restart" \
  bash -c '[[ $(grep -c . "$1") == 1 && ! -e $2/restart-pending ]]' _ "$T1/restarts" "$T1/root"
rs_setup; rm -rf "$T1/root/staging"; printf 'prev pid=100\n' > "$T1/root/restart-pending"; printf '107\n' > "$T1/pid"
mkdir -p "$T1/root/prev/bin"; printf 'older\n' > "$T1/root/prev/bin/valkey-server"
out=$(rs_tool 'cmd_status 2>&1')
check "one restart: a marker of a process that no longer serves (reboot, manual restart) is stale: status says nothing" \
  bash -c '[[ $1 != *"restart pending"* ]]' _ "$out"
rs_tool 'cmd_activate >/dev/null 2>&1'
check "one restart: ... and the next activate drops it without a restart" \
  bash -c '[[ $(grep -c . "$1") == 0 && ! -e $2/restart-pending && $(cat "$2/bin/valkey-server") == old ]]' _ "$T1/restarts" "$T1/root"
check "one restart: dispatch, main and the usage know 'restart'" \
  bash -c 'grep -qE "^    restart\)[[:space:]]+cmd_restart ;;" "$1" && grep -q "build|activate|restart|bolt|bolt-tolerant|rebuild|rebuild-cpu|fetch) need_root; run_locked" "$1" && grep -q "usage: \$0 build \[--cpu-only\]|activate|restart|" "$1"' _ "$ROOT/tools/valkey-build.sh"

# cmd_bolt on a host without branch samples: perf (a stub) fails with perf's
# words and the probes confirm it; bolt=nolbr / noperf, exit 3, and the next
# pass stops before perf.
rs_bolt_setup() { # nolbr|noperf
  rs_setup; rm -rf "$T1/root/staging"
  printf 'valkey=9.0.1\nbolt=0\n' > "$T1/root/build.info"
  printf '#!/bin/sh\nexec sleep 30\n' > "$T1/root/lto/valkey-server.lto"
  printf '#!/bin/sh\necho PONG\n' > "$T1/root/bin/valkey-cli"
  printf '#!/bin/sh\nexit 0\n' | tee "$T1/root/bin/valkey-benchmark" "$T1/llvm/perf2bolt" > "$T1/llvm/llvm-bolt"
  chmod 755 "$T1/root/lto/valkey-server.lto" "$T1/root/bin/valkey-cli" "$T1/root/bin/valkey-benchmark" "$T1/llvm/perf2bolt" "$T1/llvm/llvm-bolt"
  printf '%s\n' "$1" > "$T1/perf_mode"; : > "$T1/perf.calls"
}
RS_BOLT='
  llvm_install() { LLVM_BIN=$T/llvm; }; setpriv() { return 1; }
  perf() {
    printf "%s\n" "$*" >> "$T/perf.calls"
    [[ $1 == --version ]] && return 0
    if [[ " $* " == *" -j "* || $(cat "$T/perf_mode") == noperf ]]; then
      printf "Error: branch stack sampling not supported by this PMU\n"; return 1
    fi
    return 0
  }
  ( cmd_bolt ) 2>&1; echo "rc=$?"'
rs_bolt_setup nolbr
out=$(rs_tool "$RS_BOLT")
check "cmd_bolt: no branch samples (perf's words and a failing -j probe) -> bolt=nolbr, exit 3" \
  bash -c '[[ $2 == *"rc=3"* && $(grep -x "bolt=nolbr" "$1") == bolt=nolbr ]]' _ "$T1/root/build.info" "$out"
check "cmd_bolt: ... the line says 'BOLT skipped until the next build'" has "$out" "BOLT skipped until the next build (bolt=nolbr)"
check "cmd_bolt: ... the live server was not restarted" test "$(rs_n "$T1/restarts")" = 0
n=$(rs_n "$T1/perf.calls")
out=$(rs_tool "$RS_BOLT")
check "cmd_bolt: the next pass on a bolt=nolbr build stops before perf (exit 3, no perf call)" \
  bash -c '[[ $1 == *"rc=3"* && $1 == *"BOLT skipped until the next build"* && $(grep -c . "$2") == "$3" ]]' _ "$out" "$T1/perf.calls" "$n"
rs_bolt_setup noperf
out=$(rs_tool "$RS_BOLT")
check "cmd_bolt: not even cycle samples -> bolt=noperf, exit 3" \
  bash -c '[[ $2 == *"rc=3"* && $(grep -x "bolt=noperf" "$1") == bolt=noperf ]]' _ "$T1/root/build.info" "$out"
printf '#!/bin/sh\nexit 3\n' > "$RS/fail-bolt.sh"
rs_tool "SELF=$RS/fail-bolt.sh; bolt_tolerant"
check "bolt_tolerant keeps bolt=noperf (no 'skipped' over the recorded reason)" grep -qx 'bolt=noperf' "$T1/root/build.info"
printf 'valkey=9.0.1\nbolt=0\n' > "$T1/root/build.info"
rs_tool "SELF=$RS/fail-bolt.sh; bolt_tolerant"
check "bolt_tolerant still records bolt=skipped for a transient failure" grep -qx 'bolt=skipped' "$T1/root/build.info"
check "cmd_bolt keeps one perf_record_die (transient failures) and cmd_refresh retries only bolt=0" \
  bash -c 'b=$(sed -n "/^cmd_refresh()/,/^}/p" "$1"); [[ $(grep -c perf_record_die "$1") == 1 && $b == *"[[ \$(info_get \"\$INFO\" bolt) == 0 ]]"* ]]' _ "$ROOT/tools/valkey-build.sh"

# The real cmd_bolt past perf: perf2bolt and llvm-bolt stubs write their -o
# file, so the swap and its one restart run.  The marker from a deferred
# activate says the new build never ran (prev, PREV = 9.0.0).
rs_bolt_swap_setup() { # marker-word
  rs_bolt_setup nolbr
  printf 'ok\n' > "$T1/perf_mode"
  printf '#!/bin/sh\nwhile [ $# -gt 0 ]; do [ "$1" = -o ] && { shift; echo out > "$1"; }; shift; done\necho "BOLT-INFO: 900 out of 1000 functions in the binary"\n' > "$T1/llvm/perf2bolt"
  cp "$T1/llvm/perf2bolt" "$T1/llvm/llvm-bolt"
  mkdir -p "$T1/root/prev/bin"; printf 'older\n' > "$T1/root/prev/bin/valkey-server"; printf 'valkey=9.0.0\nbolt=1\n' > "$T1/root/prev/build.info"
  printf '%s pid=\n' "$1" > "$T1/root/restart-pending"
}
RS_SWAP='
  llvm_install() { LLVM_BIN=$T/llvm; }; setpriv() { return 1; }
  perf() { [[ $1 == --version ]] && return 0; [[ $1 == record ]] && return 0; return 0; }
  install_stripped() { cp "$1" "$2"; chmod 755 "$2"; }; bolt_stack_check() { :; }; verify_binary() { :; }
  ( cmd_bolt ) 2>&1; echo "rc=$?"'
rs_bolt_swap_setup prev
out=$(rs_tool "$RS_SWAP")
check "cmd_bolt: the swap carries the deferred activate: exactly 1 restart, marker cleared, bolt=1" \
  bash -c '[[ $2 == *"rc=0"* && $2 == *"BOLT applied from 900"* && $(grep -c . "$3") == 1 && ! -e $1/restart-pending && $(grep -x "bolt=1" "$1/build.info") == bolt=1 && $(cat "$1/bin/valkey-server") == out ]]' _ "$T1/root" "$out" "$T1/restarts"
rs_bolt_swap_setup prev; printf '0\n' > "$T1/restart_ok"
out=$(rs_tool "$RS_SWAP")
check "cmd_bolt: BOLT and LTO restarts fail with a never-run build: the previous build is back (3 restarts)" \
  bash -c '[[ $2 == *"rc=1"* && $2 == *"the previous build is back"* && $(grep -c . "$3") == 3 && $(cat "$1/bin/valkey-server") == older && $(grep -c "^valkey=9.0.0" "$1/build.info") == 1 && ! -e $1/restart-pending ]]' _ "$T1/root" "$out" "$T1/restarts"
rs_bolt_swap_setup unit; printf '0\n' > "$T1/restart_ok"
out=$(rs_tool "$RS_SWAP")
check "cmd_bolt: ... with a unit-only marker PREV is never restored (BOLT, then LTO: 2 restarts)" \
  bash -c '[[ $2 == *"rc=1"* && $2 != *"previous build is back"* && $(grep -c . "$3") == 2 && $(cat "$1/bin/valkey-server") != older && -d $1/prev/bin && $(grep -x "bolt=0" "$1/build.info") == bolt=0 ]]' _ "$T1/root" "$out" "$T1/restarts"
rs_bolt_swap_setup prev; printf '0\n' > "$T1/restart_ok"
out=$(rs_tool "VALKEY_BUILD_CONFIG_PENDING=1; $RS_SWAP")
check "cmd_bolt: with the tuner's configuration pending a failed restart exits 4, binaries and marker untouched" \
  bash -c 'm=$(cat "$1/restart-pending"); [[ $2 == *"rc=4"* && $2 == *"the configuration goes back first"* && $(grep -c . "$3") == 1 && $(cat "$1/bin/valkey-server") == out && -d $1/prev/bin && $m == *prev* && $m == *bolt* ]]' _ "$T1/root" "$out" "$T1/restarts"
out=$(rs_tool '( cmd_restart ) 2>&1; echo "rc=$?"')
check "cmd_restart after that falls back: the BOLT binary to its LTO build, then the previous build" \
  bash -c '[[ $2 == *"rc=1"* && $2 == *"the previous build is back"* && $(cat "$1/bin/valkey-server") == older && ! -e $1/restart-pending ]]' _ "$T1/root" "$out"

# 1.22.35: a fresh install BOLTs the unit it left down (VALKEY_BUILD_NO_START=1):
# swap, marker "bolt", no start and no restart; its caller starts it once.
rs_bolt_swap_setup x; rm -f "$T1/root/restart-pending" "$T1/root/bin/valkey-server"; rm -rf "$T1/root/prev"; printf '0\n' > "$T1/active"
out=$(rs_tool "VALKEY_BUILD_NO_START=1; $RS_SWAP")
check "fresh install: cmd_bolt on a unit that is down swaps to BOLT without any start or restart, marker 'bolt'" \
  bash -c '[[ $2 == *"rc=0"* && $2 == *"left down for the caller"* && $(grep -c . "$3") == 0 && $(cat "$1/bin/valkey-server") == out && $(grep -x "bolt=1" "$1/build.info") == bolt=1 && $(cat "$1/restart-pending") == "bolt pid=" ]]' _ "$T1/root" "$out" "$T1/restarts"
printf '0 1\n' > "$T1/restart_ok"
out=$(rs_tool '( cmd_restart ) 2>&1; echo "rc=$?"')
check "fresh install: the BOLT binary does not start: 'restart' puts the LTO build back and starts it (2 restarts)" \
  bash -c '[[ $2 == *"back on the LTO build"* && $(grep -c . "$3") == 2 && $(head -n1 "$1/bin/valkey-server") == "#!/bin/sh" && $(grep -x "bolt=0" "$1/build.info") == bolt=0 && ! -e $1/restart-pending ]]' _ "$T1/root" "$out" "$T1/restarts"
rs_bolt_swap_setup x; printf '0\n' > "$T1/active"
out=$(rs_tool "$RS_SWAP")
check "cmd_bolt without VALKEY_BUILD_NO_START still refuses a unit that is down (refresh, rebuild unchanged)" \
  bash -c '[[ $2 == *"rc=1"* && $2 == *"not running on the compiled unit"* && $(grep -c . "$3") == 0 && $(cat "$1/bin/valkey-server") != out ]]' _ "$T1/root" "$out" "$T1/restarts"
rs_setup; printf '0\n' > "$T1/active"
rs_tool 'VALKEY_BUILD_NO_START=1 cmd_activate >/dev/null 2>&1'
check "fresh install: a no-start activate of a staged build marks 'prev' (rollback copy), no start or restart" \
  bash -c '[[ $(grep -c . "$1") == 0 && $(cat "$2/bin/valkey-server") == new && $(grep -cw prev "$2/restart-pending" 2>/dev/null) == 1 ]]' _ "$T1/restarts" "$T1/root"
rs_setup; printf '0\n' > "$T1/active"
rs_tool 'VALKEY_BUILD_NO_START=1 VALKEY_BUILD_CUTOVER=1 cmd_activate >/dev/null 2>&1'
check "migration cutover: the no-start activate writes no marker (lib/migrate.sh owns the rollback)" \
  bash -c '[[ $(grep -c . "$1") == 0 && $(cat "$2/bin/valkey-server") == new && ! -e $2/restart-pending ]]' _ "$T1/restarts" "$T1/root"

# optimize_valkey with a fake tool (it mirrors the tool's restart rules,
# tested above): every live restart, the tuner's, the tool's and a
# rollback, is one line in $L/restarts.
rm -f "$RS/counts"
(
  L=$RS/lib; mkdir -p "$L"; export L
  VALKEY_BUILD_ROOT=$L/root VALKEY_BUILD_TOOL=$L/tool VALKEY_BUILD_INFO=$L/root/build.info
  VALKEY_BUILD_LOG_DIR=$L/root/logs VALKEY_BUILD_RESTART_MARKER=$L/root/restart-pending
  cat > "$L/tool" <<'EOF'
#!/usr/bin/env bash
R=$L/root I=$L/root/build.info S=$L/root/staging M=$L/root/restart-pending
live_restart() { printf 'restart valkey-server (tool %s)\n' "$1" >> "$L/restarts"; echo $(( $(cat "$L/pid") + 1 )) > "$L/pid"; echo 1 > "$L/active"; }
setbolt() { grep -v '^bolt=' "$I" > "$I.new"; printf 'bolt=%s\n' "$1" >> "$I.new"; mv -f "$I.new" "$I"; }
case $1 in
  check) cat "$L/check_out"; exit "$(cat "$L/check_rc")" ;;
  status) printf 'Valkey: build %s, bolt=%s\n' "$(sed -n 's/^valkey=//p' "$I")" "$(sed -n 's/^bolt=//p' "$I")" ;;
  build) [[ $(cat "$L/build_rc") == 0 ]] || { echo "ERROR: compile failed"; exit 1; }
         mkdir -p "$S"; printf 'valkey=9.0.2\nbolt=0\n' > "$S/build.info" ;;
  activate)
    staged=0; echo "activate NO_START=${VALKEY_BUILD_NO_START:-0}" >> "$L/tool.calls"
    if [[ -f $S/build.info ]]; then mv -f "$S/build.info" "$I"; rm -rf "$S"; staged=1; echo "prev pid=$(cat "$L/pid")" >> "$M"; fi
    [[ $(cat "$L/activate_rc") == 0 ]] || { echo "ERROR: layout failed"; exit 1; }
    [[ ${VALKEY_BUILD_NO_START:-0} == 1 ]] && exit 0
    if [[ -e $M || $(cat "$L/active") == 0 ]]; then
      if [[ ${VALKEY_BUILD_DEFER_RESTART:-0} == 1 && $(cat "$L/active") == 1 ]]; then echo "restart deferred"
      else live_restart activate; rm -f "$M"; fi
    fi ;;
  bolt)
    echo bolt >> "$L/bolt.calls"
    if [[ $(cat "$L/active") == 0 && $(cat "$L/bolt_mode") == ok ]]; then
      [[ ${VALKEY_BUILD_NO_START:-0} == 1 ]] || { echo "ERROR: valkey-server is not running on the compiled unit"; exit 1; }
      setbolt 1; echo "bolt pid=0" >> "$M"; echo "Valkey: BOLT applied; left down for the caller's start"; exit 0
    fi
    case $(cat "$L/bolt_mode") in
      ok) setbolt 1; live_restart bolt; rm -f "$M"; echo "Valkey: BOLT applied from 900 profiled functions" ;;
      nolbr) setbolt nolbr
             echo "Valkey: no branch samples on this host (a VM or a CPU without LBR); BOLT skipped until the next build (bolt=nolbr)"; exit 3 ;;
      swapfail) setbolt 1; echo bolt >> "$M"; live_restart bolt
             [[ ${VALKEY_BUILD_CONFIG_PENDING:-0} == 1 ]] && { echo "the configuration goes back first"; exit 4; }
             live_restart lto; setbolt 0; rm -f "$M"; echo "ERROR: Valkey did not restart on the BOLT build; back on the LTO build"; exit 1 ;;
      *) echo "ERROR: llvm-bolt failed"; exit 1 ;;
    esac ;;
  restart)
    echo "restart CONFIG_PENDING=${VALKEY_BUILD_CONFIG_PENDING:-0}" >> "$L/tool.calls"
    live_restart restart
    if [[ $(cat "$L/restart_rc") != 0 ]]; then
      [[ ${VALKEY_BUILD_CONFIG_PENDING:-0} == 1 ]] && { echo "the configuration goes back first"; exit 4; }
      live_restart fallback; rm -f "$M"; echo "ERROR: Valkey 9.0.2 did not answer after the restart; the previous build is back"; exit 1
    fi
    rm -f "$M" ;;
esac
exit 0
EOF
  chmod 755 "$L/tool"
  OPT_REPORT=(); opt_report() { OPT_REPORT+=("$*"); }
  warn() { :; }
  valkey_unit_is_ours() { return 0; }; valkey_pkg_installed() { return 1; }
  valkey_build_retire_legacy() { :; }; valkey_build_install_support() { return 0; }
  valkey_build_retire_legacy_layout() { :; }; valkey_ensure_www_group() { return 1; }
  nofile_unit() { printf '524288'; }
  systemctl() {
    case $1 in
      is-active) [[ $(cat "$L/active") == 1 ]] ;;
      show) cat "$L/pid" ;;
      is-enabled) cat "$L/enabled" 2>/dev/null || true ;;
      restart) printf 'restart %s\n' "$2" >> "$L/restarts"; echo $(( $(cat "$L/pid") + 1 )) > "$L/pid" ;;
      start) printf 'start %s\n' "$2" >> "$L/starts"; [[ $(cat "$L/start_rc" 2>/dev/null) != 1 ]] || return 1; echo 1 > "$L/active" ;;
      *) return 0 ;;
    esac
  }
  # $L/probe: one answer per probe ("fail ok"); the last one stays.
  valkey_restart_probe() {
    local p rest=""
    read -r p rest < "$L/probe"
    [[ -n $rest ]] && printf '%s\n' "$rest" > "$L/probe"
    [[ $p == ok ]] && return 0
    OPT_RESTART_FAIL_NOTE=PING; return 1
  }
  # valkey_build_start's PING: $L/ping, one answer per probe ("fail ok").
  valkey_build_answers() {
    local p rest=""
    read -r p rest < "$L/ping"
    [[ -n $rest ]] && printf '%s\n' "$rest" > "$L/ping"
    [[ $p == ok ]]
  }
  wait_for_cmd() { shift; "$@"; }
  opt_rollback_restart() { printf 'rollback %s\n' "$*" >> "$L/rollbacks"; systemctl restart "$1"; }
  # The tuner: the real restart decision (valkey_tune_restart), when this
  # run's configuration needs a restart.
  optimize_valkey_tune() {
    local k=${1:-valkey}
    opt_report "## Valkey"
    if [[ $(cat "$L/tune") == restart ]]; then
      valkey_tune_restart "${k}-server" "/etc/${k}" "$k" "${k}-systemd" valkey_restart_probe cli "/run/${k}/${k}.sock" || return 1
    else
      opt_report "- Restart: skipped (configuration already optimized)"
    fi
    return 0
  }
  rs_run() { # bolt=(value|keep) tune(restart|none) check-rc bolt-mode [staged]
    [[ $1 == keep ]] || { rm -rf "$L/root"; mkdir -p "$L/root"; printf 'valkey=9.0.1\nbolt=%s\n' "$1" > "$L/root/build.info"; }
    if [[ ${5:-} == staged ]]; then
      mkdir -p "$L/root/staging"; printf 'valkey=9.0.2\nbolt=0\n' > "$L/root/staging/build.info"
      printf 'staged build 9.0.2 is current (waiting for activate)\n' > "$L/check_out"
    elif [[ $3 == 10 ]]; then printf 'stale: valkey 9.0.1 -> 9.0.2\n' > "$L/check_out"
    else printf 'current\n' > "$L/check_out"
    fi
    printf '%s\n' "$2" > "$L/tune"; printf '%s\n' "$3" > "$L/check_rc"; printf '%s\n' "$4" > "$L/bolt_mode"
    printf '%s\n' "${RS_BUILD_RC:-0}" > "$L/build_rc"; printf '%s\n' "${RS_PROBE:-ok}" > "$L/probe"
    printf '%s\n' "${RS_ACTIVATE_RC:-0}" > "$L/activate_rc"; printf '%s\n' "${RS_RESTART_RC:-0}" > "$L/restart_rc"
    printf '1\n' > "$L/active"; printf '100\n' > "$L/pid"; : > "$L/restarts"; : > "$L/bolt.calls"; : > "$L/rollbacks"; : > "$L/tool.calls"
    OPT_REPORT=(); RC=0
    optimize_valkey "${RS_KIND:-valkey}" 2>/dev/null || RC=$?
    REP=$(printf '%s\n' "${OPT_REPORT[@]}")
    NR=$(rs_n "$L/restarts")
  }

  rs_run 0 restart 0 ok
  check "optimize: tuner restart + BOLT due + BOLT applied -> exactly 1 live restart" test "$NR" = 1
  check "optimize: ... the tuner reports its restart as deferred to the BOLT swap" has "$REP" "- Restart: deferred to the BOLT swap"
  check "optimize: ... one restart (the BOLT swap) applied the configuration and BOLT, probed OK" \
    bash -c '[[ $1 == *"one restart (the BOLT swap) applied the new configuration and the BOLT binary"* && $1 == *"- Restart: **OK** (applied by the build step"* && $2 == 0 ]]' _ "$REP" "$RC"
  check "optimize: ... nothing left pending" bash -c '[[ $1 == 0 && ! -e $2 ]]' _ "$VALKEY_RESTART_PENDING" "$VALKEY_BUILD_RESTART_MARKER"

  rs_run 1 restart 0 ok staged
  check "optimize: tuner restart + a staged build + BOLT -> 1 restart (activate deferred too)" \
    bash -c '[[ $1 == 1 && $2 == *"applied the new configuration and build and the BOLT binary"* && $(grep -c "tool activate" "$3") == 0 ]]' _ "$NR" "$REP" "$L/restarts"

  rs_run 1 restart 10 ok
  check "optimize: tuner restart + a build compiled in this run + BOLT -> 1 restart" \
    bash -c '[[ $1 == 1 && $2 == *"Restart: deferred to the BOLT swap"* && $2 == *"and build and the BOLT binary"* ]]' _ "$NR" "$REP"

  rs_run 1 none 0 ok staged
  check "optimize: no tuner restart, a staged build + BOLT -> 1 restart (the BOLT swap)" \
    bash -c '[[ $1 == 1 && $2 == *"applied the new build and the BOLT binary"* && $2 != *"Restart: deferred"* ]]' _ "$NR" "$REP"

  rs_run 0 restart 0 nolbr
  check "optimize: BOLT due but no branch samples -> exactly 1 restart, through the tool's restart" \
    bash -c '[[ $1 == 1 && $(grep -c "tool restart" "$3") == 1 && $2 == *"restarted once for the new configuration (BOLT did not run: no branch samples"* ]]' _ "$NR" "$REP" "$L/restarts"
  check "optimize: ... bolt=nolbr is recorded and reported as not retried" \
    bash -c '[[ $(grep -x "bolt=nolbr" "$1") == bolt=nolbr && $2 == *"BOLT not possible on this host (no branch samples"*"not retried until the next build"* ]]' _ "$L/root/build.info" "$REP"
  rs_run keep restart 0 nolbr
  check "optimize: next run on bolt=nolbr: BOLT not due, the tuner restarts itself (1), no BOLT pass" \
    bash -c '[[ $1 == 1 && $2 != *"Restart: deferred"* && $2 == *"- Restart: **OK**"* && $2 == *"BOLT not possible on this host (bolt=nolbr); the LTO build serves"* && $(grep -c . "$3") == 0 ]]' _ "$NR" "$REP" "$L/bolt.calls"

  rs_run 1 restart 0 ok
  check "optimize: BOLT not due (bolt=1): the tuner restarts as before (1), no deferral, no BOLT" \
    bash -c '[[ $1 == 1 && $2 != *"deferred"* && $2 == *"- Restart: **OK**"* && $(grep -c . "$3") == 0 && $(grep -c "^restart valkey-server$" "$4") == 1 ]]' _ "$NR" "$REP" "$L/bolt.calls" "$L/restarts"

  RS_BUILD_RC=1 rs_run 1 restart 10 ok
  check "optimize: the build fails: the deferred restart still runs through opt_restart_service (1)" \
    bash -c '[[ $1 == 1 && $3 == 1 && $2 == *"did not apply the deferred restart; restarting now"* && $2 == *"- Restart: **OK**"* ]]' _ "$NR" "$REP" "$RC"
  RS_BUILD_RC=1 RS_PROBE=fail rs_run 1 restart 10 ok
  check "optimize: ... and a failed probe there rolls the configuration back" \
    bash -c '[[ $2 == *"- Restart: **FAILED** (PING); rolling back"* && $(grep -c "^rollback valkey-server /etc/valkey valkey valkey-systemd" "$1") == 1 ]]' _ "$L/rollbacks" "$REP"

  RS_PROBE=fail rs_run 0 restart 0 ok
  check "optimize: a failed probe after the BOLT swap's restart rolls the configuration back (rc 1)" \
    bash -c '[[ $2 == *"- Restart: **FAILED** (PING); rolling back"* && $(grep -c "^rollback " "$1") == 1 && $3 == 1 ]]' _ "$L/rollbacks" "$REP" "$RC"

  rs_run 0 restart 0 fail
  check "optimize: BOLT fails before the swap: the tool's restart applies the configuration (1)" \
    bash -c '[[ $1 == 1 && $2 == *"BOLT not applied (ERROR: llvm-bolt failed)"* && $2 == *"restarted once for the new configuration (BOLT did not run: BOLT failed"* ]]' _ "$NR" "$REP"

  # The deferral is on disk as soon as the tuner defers: an interrupted run
  # still restarts on the next activate (the tool's marker rules above).
  rm -rf "$L/root"; mkdir -p "$L/root"; printf 'valkey=9.0.1\nbolt=0\n' > "$L/root/build.info"
  printf '1\n' > "$L/active"; printf '100\n' > "$L/pid"; : > "$L/restarts"; OPT_REPORT=()
  ( VALKEY_RESTART_DEFER=1; valkey_tune_restart valkey-server /etc/valkey valkey valkey-systemd valkey_restart_probe cli sock
    [[ $VALKEY_RESTART_PENDING == 1 ]] ) >/dev/null 2>&1
  r=$?
  check "optimize: a deferring tuner writes the marker (conf, with the serving MainPID) and does not restart" \
    bash -c '[[ $3 == 0 && $(cat "$1") == "conf pid=100" && $(grep -c . "$2") == 0 ]]' _ "$L/root/restart-pending" "$L/restarts" "$r"

  rs_run 1 restart 0 swapfail staged
  check "optimize: the new configuration does not start: it goes back first, the BOLT and new builds stay (2 restarts)" \
    bash -c '[[ $1 == 2 && $(grep -c "^rollback valkey-server" "$3") == 1 && $(grep -c "^restart " "$4") == 0 && $2 == *"rolling back the configuration first"* && $2 == *"the previous configuration serves; the new build stays"* && $5 == 1 && ! -e $6 ]]' \
    _ "$NR" "$REP" "$L/rollbacks" "$L/tool.calls" "$RC" "$VALKEY_BUILD_RESTART_MARKER"
  check "optimize: ... the BOLT build stays recorded (bolt=1) and the report does not blame the build as failed" \
    bash -c '[[ $(grep -x "bolt=1" "$1") == bolt=1 && $2 != *"BOLT not applied"* ]]' _ "$L/root/build.info" "$REP"
  RS_PROBE="fail ok" RS_RESTART_RC=1 rs_run 1 restart 0 swapfail staged
  check "optimize: ... and when the old configuration does not answer either, the tool's fallback (previous build) runs" \
    bash -c '[[ $(grep -c "^restart CONFIG_PENDING=0" "$1") == 1 && $2 == *"answers again after the build fallback"* && $3 == 1 ]]' _ "$L/tool.calls" "$REP" "$RC"

  RS_RESTART_RC=1 rs_run 0 restart 0 nolbr
  check "optimize: the build step's one restart fails: FAILED in the report, configuration rolled back once, rc 1" \
    bash -c '[[ $2 == *"the restart for the new configuration **FAILED**"* && $(grep -c "^rollback " "$1") == 1 && $3 == 1 && $(grep -c "^restart CONFIG_PENDING=1" "$4") == 1 && $2 != *"applied by the build step"* ]]' _ "$L/rollbacks" "$REP" "$RC" "$L/tool.calls"

  RS_ACTIVATE_RC=1 rs_run 1 restart 0 ok staged
  check "optimize: activate dies after the swap: the deferred restart goes through the tool (PREV rollback), 1 restart" \
    bash -c '[[ $1 == 1 && $(grep -c "^restart CONFIG_PENDING=1" "$3") == 1 && $(grep -c "^restart valkey-server$" "$4") == 0 && $2 == *"- Restart: **OK** (applied by the build step"* ]]' _ "$NR" "$REP" "$L/tool.calls" "$L/restarts"

  RS_KIND=redis rs_run 0 restart 0 ok
  check "optimize: Redis never defers: its own restart (1), no build step" \
    bash -c '[[ $1 == 1 && $2 != *"deferred"* && $2 == *"- Restart: **OK**"* && $(grep -c "^restart redis-server$" "$3") == 1 && $(grep -c . "$4") == 0 && ! -e $5 ]]' _ "$NR" "$REP" "$L/restarts" "$L/bolt.calls" "$L/root/restart-pending"

  # 1.22.35: a fresh install (unit down): valkey_build_ensure full install
  # builds, installs and BOLTs without starting; valkey_build_start (the
  # start of install_valkey) is the one start.  $L/starts counts starts.
  rs_fresh() { # bolt-mode [start-fails] [restart-rc]
    rm -rf "$L/root"; mkdir -p "$L/root"
    printf 'stale: no build -> 9.0.2\n' > "$L/check_out"; printf '10\n' > "$L/check_rc"; printf '%s\n' "$1" > "$L/bolt_mode"
    printf '0\n' > "$L/build_rc"; printf '0\n' > "$L/activate_rc"; printf '%s\n' "${2:-0}" > "$L/start_rc"; printf '%s\n' "${3:-0}" > "$L/restart_rc"
    printf '0\n' > "$L/active"; printf '0\n' > "$L/pid"; : > "$L/restarts"; : > "$L/starts"; : > "$L/bolt.calls"; : > "$L/tool.calls"
    printf '%s\n' "${RS_PING:-ok}" > "$L/ping"; printf '%s\n' "${RS_ENABLED:-enabled}" > "$L/enabled"
    OPT_REPORT=(); RC=0
    { valkey_build_ensure full install opt_report && { [[ -z ${RS_NOMARK:-} ]] || rm -f "$VALKEY_BUILD_RESTART_MARKER"; } \
      && valkey_build_start opt_report sock; } 2>/dev/null || RC=$?
    REP=$(printf '%s\n' "${OPT_REPORT[@]}")
    NR=$(rs_n "$L/restarts"); NS=$(rs_n "$L/starts")
  }
  rs_fresh ok
  check "fresh install: exactly 1 start and 0 restarts, BOLT applied (bolt=1), marker cleared" \
    bash -c '[[ $1 == 1 && $2 == 0 && $3 == 0 && $(grep -x "bolt=1" "$4") == bolt=1 && ! -e $5 && $(cat "$6") == 1 && $7 == *"BOLT applied"* && $(grep -c "^activate NO_START=1" "$8") == 1 ]]' \
    _ "$NS" "$NR" "$RC" "$L/root/build.info" "$VALKEY_BUILD_RESTART_MARKER" "$L/active" "$REP" "$L/tool.calls"
  rs_fresh nolbr
  check "fresh install: BOLT not possible (nolbr): 1 start, 0 restarts, the LTO build serves" \
    bash -c '[[ $1 == 1 && $2 == 0 && $3 == 0 && $(grep -x "bolt=nolbr" "$4") == bolt=nolbr ]]' _ "$NS" "$NR" "$RC" "$L/root/build.info"
  rs_fresh ok 1 1
  check "fresh install: the first start fails on the BOLT binary: the tool's restart falls back and Valkey runs" \
    bash -c '[[ $1 == 1 && $3 == 0 && $(grep -c "^restart CONFIG_PENDING=0" "$4") == 1 && $(grep -c "tool fallback" "$5") == 1 && $(cat "$6") == 1 && ! -e $7 && $2 == *"falls back"* ]]' \
    _ "$NS" "$REP" "$RC" "$L/tool.calls" "$L/restarts" "$L/active" "$VALKEY_BUILD_RESTART_MARKER"
  RS_PING="fail ok" rs_fresh ok
  check "fresh install: the BOLT binary starts but does not answer: the tool's restart falls back (no FAILED line)" \
    bash -c '[[ $1 == 1 && $3 == 0 && $(grep -c "^restart CONFIG_PENDING=0" "$4") == 1 && $2 == *"falls back"* && $2 != *"FAILED"* && ! -e $5 ]]' \
    _ "$NS" "$REP" "$RC" "$L/tool.calls" "$VALKEY_BUILD_RESTART_MARKER"
  RS_NOMARK=1 rs_fresh nolbr 1
  check "fresh install: a start that fails with no new binary (no bolt/prev marker) returns 1, no tool restart" \
    bash -c '[[ $1 == 1 && $2 == 1 && $(grep -c "^restart CONFIG_PENDING" "$3") == 0 && $(grep -c . "$4") == 0 ]]' _ "$NS" "$RC" "$L/tool.calls" "$L/restarts"
  RS_ENABLED=masked rs_fresh nolbr
  check "fresh install: a masked unit is activated as before (no NO_START), never the no-start path" \
    bash -c '[[ $(grep -c "^activate NO_START=0" "$1") == 1 ]]' _ "$L/tool.calls"
  check "install_valkey: a unit that is down gets valkey_build_start (one start), a running one a restart on change" \
    bash -c 'b=$(sed -n "/^install_valkey()/,/^}/p" "$1"); [[ $b == *"if ! systemctl is-active --quiet valkey-server; then"*"valkey_build_start info \"\$socket\" ||"*"elif [[ \$(file_md5 \"\$conf\") != \"\$before\" ]]; then"* ]]' _ "$ALL_SRC_FILE"

  out=$( ( valkey_build_info_get() { case $1 in (valkey) printf 9.0.1 ;; (bolt) printf 0 ;; esac; }; valkey_build_plan ) )
  check "dry run: the plan says one restart carries a due BOLT swap (one line)" \
    bash -c '[[ $1 == *"BOLT due: its one restart also applies the configuration and build"* && $(grep -c . <<<"$1") == 1 ]]' _ "$out"
  out=$( ( valkey_build_info_get() { case $1 in (valkey) printf 9.0.1 ;; (bolt) printf nolbr ;; esac; }; valkey_build_plan ) )
  check "dry run: a bolt=nolbr build: 'BOLT not possible on this host', no BOLT due" \
    bash -c '[[ $1 == *"; BOLT not possible on this host"* && $1 != *"BOLT due"* ]]' _ "$out"
  printf 'PASSCOUNT %d %d\n' "$PASS" "$FAIL" > "$RS/counts"
)
if [[ -f $RS/counts ]]; then read -r _ PASS FAIL < "$RS/counts"
else t_fail "one restart: the optimize_valkey cases did not finish"
fi
check "optimize_valkey keeps the Valkey-only build call (tests/test-tuning.sh greps it)" \
  bash -c 'b=$(sed -n "/^optimize_valkey()/,/^}/p" "$1"); [[ $b == *"== valkey ]] && (( rc == 0 )) && ! valkey_build_ensure full optimize"* ]]' _ "$ALL_SRC_FILE"

printf '\nTOTAL pass=%d fail=%d\n' "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]]
