#!/usr/bin/env bash
# Unit tests for the 1.22.5 nginx/network lane: kTLS stays removed (the
# 16384 tcp_notsent_lowat stays managed), the ipfrag purge order, the
# qdisc report, nginx CPU pinning guards (cpuset, NUMA), SETUP_WP_GUEST_CACHE=0 undoing the marked include, and the
# server-configs-nginx changes (XenForo search/contact limiter, HTTP/3
# removed in 1.22.47, XenForo private trees, cloudflare.sh).
# No root, no services and no system changes are required: every function
# that would touch the host runs in a subshell with stubs, and scratch data
# stays under /tmp.
# Usage: bash tests/unit/t-net.sh   (NGINX_TREE: server-configs-nginx checkout;
# default ./server-configs-nginx (CI) or ../server-configs-nginx; the tree
# checks are skipped without one)
# The stubs are called indirectly by the functions under test.
# shellcheck disable=SC2034,SC2317,SC2329
set -Eeuo pipefail

if [[ -n ${SCRIPT_VERSION:-} ]]; then
  exec bash "${BASH_SOURCE[0]}"
fi

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
# CI checks the tree out inside the workspace (server-configs-nginx/); a
# developer keeps it next to this repository.
if [[ -n ${NGINX_TREE:-} ]]; then SCN=$NGINX_TREE
elif [[ -d $ROOT/server-configs-nginx/h5bp ]]; then SCN=$ROOT/server-configs-nginx
else SCN=$ROOT/../server-configs-nginx; fi
PASS=0
FAIL=0
TMP=$(mktemp -d /tmp/setup-test-net.XXXXXX)

export SETUP_TEST_SOURCE_ONLY=1
export SETUP_STATE_DIR="$TMP/state"
unset SETUP_MEM_TOTAL_MB SETUP_WP_GUEST_CACHE
# shellcheck disable=SC1090,SC1091
source "$ROOT/setup.sh"
trap - ERR

t_pass() { PASS=$((PASS + 1)); printf 'PASS  %s\n' "$*"; }
t_fail() {
  FAIL=$((FAIL + 1))
  printf 'FAIL  %s\n' "$*"
  printf '::error file=tests/unit/t-net.sh,title=Net test failed::%s\n' "$*"
}
check() {
  local desc=$1
  shift
  if "$@"; then t_pass "$desc"; else t_fail "$desc"; fi
}
has() { [[ $1 == *"$2"* ]]; }
lacks() { [[ $1 != *"$2"* ]]; }

# Fake sysctl: live values in $LIVE/<key>, every write appended to $LIVE.log.
# A write the kernel would reject (ipfrag low above the live high, or high
# below the live low) fails like EINVAL.
fake_sysctl() {
  local key val
  case $1 in
    -n) cat "$LIVE/$2" 2>/dev/null || return 1 ;;
    -w)
      key=${2%%=*}; val=${2#*=}
      case $key in
        *frag_low_thresh)
          local hk=${key/low/high}
          [[ -f $LIVE/$hk ]] && (( val > $(<"$LIVE/$hk") )) && { echo "REJECT $key=$val" >> "$LIVE.log"; return 1; } ;;
        *frag_high_thresh)
          local lk=${key/high/low}
          [[ -f $LIVE/$lk ]] && (( val < $(<"$LIVE/$lk") )) && { echo "REJECT $key=$val" >> "$LIVE.log"; return 1; } ;;
      esac
      printf '%s' "$val" > "$LIVE/$key"
      echo "$key=$val" >> "$LIVE.log" ;;
    *) return 0 ;;
  esac
}

# ---------------------------------------------------------------------------
# A8: --purge restores each ipfrag pair in an order the kernel accepts
# ---------------------------------------------------------------------------
frag_case() { # rec_high rec_low live_high live_low -> write log
  (
    LIVE=$TMP/frag-$1-$3; mkdir -p "$LIVE" "$STATE_DIR"; : > "$LIVE.log"
    rm -f "$STATE_DIR"/sysctl-orig-*
    printf '%s' "$1" > "$STATE_DIR/sysctl-orig-net.ipv4.ipfrag_high_thresh"
    printf '%s' "$2" > "$STATE_DIR/sysctl-orig-net.ipv4.ipfrag_low_thresh"
    printf '%s' "$3" > "$LIVE/net.ipv4.ipfrag_high_thresh"
    printf '%s' "$4" > "$LIVE/net.ipv4.ipfrag_low_thresh"
    sysctl() { fake_sysctl "$@"; }
    warn() { echo "WARN $*" >> "$LIVE.log"; }
    restore_frag_pair net.ipv4.ipfrag_high_thresh net.ipv4.ipfrag_low_thresh
    paste -sd' ' "$LIVE.log"
  )
}
# Large host: tuned low (6 MB) above the recorded 4 MB high -> low first.
out=$(frag_case 4194304 3145728 8388608 6291456)
check "restore_frag_pair: lowering below the live low writes the low mark first" \
  test "$out" = "net.ipv4.ipfrag_low_thresh=3145728 net.ipv4.ipfrag_high_thresh=4194304"
# Usual host: recorded high above the live low -> high first, no rejection.
out=$(frag_case 4194304 3145728 5000000 3500000)
check "restore_frag_pair: the usual case writes the high mark first" \
  test "$out" = "net.ipv4.ipfrag_high_thresh=4194304 net.ipv4.ipfrag_low_thresh=3145728"
# Raising (tune was below the defaults): high first as well.
out=$(frag_case 4194304 3145728 2000000 1000000)
check "restore_frag_pair: raising writes the high mark first" \
  test "$out" = "net.ipv4.ipfrag_high_thresh=4194304 net.ipv4.ipfrag_low_thresh=3145728"
check "restore_frag_pair: no write is rejected in either direction" \
  bash -c '! grep -q REJECT "$1"/frag-*.log' _ "$TMP"
check "restore_sysctl_values: the ipfrag pairs go through restore_frag_pair (IPv4 and IPv6)" \
  bash -c 'b=$(sed -n "/^restore_sysctl_values()/,/^}/p" "$1"); grep -q "restore_frag_pair net.ipv4.ipfrag_high_thresh net.ipv4.ipfrag_low_thresh" <<<"$b" && grep -q "restore_frag_pair net.ipv6.ip6frag_high_thresh net.ipv6.ip6frag_low_thresh" <<<"$b"' _ "$ROOT/lib/os.sh"
check "generated sysctl block: the ipfrag comment says high mark first" \
  bash -c 'grep -q "^# High mark first: at boot the change is upward" "$1" && ! grep -q "write the low mark first and the high mark second" "$1"' _ "$ROOT/lib/os.sh"
check "generated sysctl block: tcp_challenge_ack_limit cites CVE-2016-5696, value kept" \
  bash -c 'grep -q "CVE-2016-5696" "$1" && ! grep -q "CVE-2019-11479" "$1" && grep -qx "net.ipv4.tcp_challenge_ack_limit = 1000" "$1"' _ "$ROOT/lib/os.sh"

# ---------------------------------------------------------------------------
# kTLS removed (1.22.5): no runtime path, no build option; the base
# profile's tcp_notsent_lowat = 16384 (HTTP/2 prioritisation) stays managed.
# ---------------------------------------------------------------------------
check "sysctl profile keeps tcp_notsent_lowat = 16384 (one definition, no kTLS wording)" \
  bash -c '[[ $(grep -c "tcp_notsent_lowat" "$1") -eq 2 ]] && grep -qx "net.ipv4.tcp_notsent_lowat = 16384" "$1" && ! grep -qi ktls "$1"' _ "$ROOT/configs/system/sysctl.conf"
check "SYSCTL_MANAGED_KEYS lists tcp_notsent_lowat (recorded for --purge)" has " ${SYSCTL_MANAGED_KEYS[*]} " " net.ipv4.tcp_notsent_lowat "
check "no kTLS code in setup.sh, lib/, configs/ or nginx-build.conf" \
  bash -c 'cd "$1" && ! grep -rniE "ktls|tls_stat|ssl_conf_command|modules-load.d/setup-ktls" setup.sh lib configs nginx-build.conf' _ "$ROOT"
check "tools/: kTLS survives only as the frozen ' ktls=0' text of the build key" \
  bash -c 'cd "$1" && ! grep -niE "ktls|tls_stat|ssl_conf_command" tools/*.sh | grep -vE "ktls=0|KTLS=1 option keys differently"' _ "$ROOT"
check "no code writes tcp_notsent_lowat (only the profile sets it; the key list names it once)" \
  bash -c '[[ $(cat "$1"/setup.sh "$1"/lib/*.sh "$1"/tools/*.sh | grep -c "tcp_notsent_lowat") -eq 1 ]]' _ "$ROOT"

# ---------------------------------------------------------------------------
# B17: qdisc report (report only)
# ---------------------------------------------------------------------------
mkdir -p "$TMP/net/eth0/device" "$TMP/net/eth1/device" "$TMP/net/lo" "$TMP/net/veth9"
out=$(
  SETUP_SYS_CLASS_NET=$TMP/net
  OPT_REPORT=()
  tc() {
    case $4 in
      eth0) printf 'qdisc mq 0: root\nqdisc fq_codel 0: parent :1 limit 10240p\n' ;;
      eth1) printf 'qdisc mq 0: root\nqdisc fq 0: parent :1 limit 10000p\n' ;;
      *) printf 'qdisc noqueue 0: root\n' ;;
    esac
  }
  info() { :; }
  net_qdisc_report fq
  printf '%s\n' "${OPT_REPORT[@]}"
)
check "net_qdisc_report: a NIC still on fq_codel is reported (fq after the next reboot)" \
  has "$out" "eth0: fq applies after the next reboot (live: fq_codel"
check "net_qdisc_report: a NIC already on fq, lo and virtual links are not reported" \
  bash -c '! grep -qE "eth1|lo:|veth9" <<<"$1"' _ "$out"
out=$(
  SETUP_SYS_CLASS_NET=$TMP/net; OPT_REPORT=()
  tc() { echo "tc $*" >&2; printf 'qdisc fq_codel 0: root\n'; }
  info() { :; }
  net_qdisc_report fq_codel; printf '%s\n' "${OPT_REPORT[@]}"
)
check "net_qdisc_report: nothing to report when the wanted qdisc is not fq" test -z "$out"
check "net_qdisc_report never changes a qdisc (no tc replace/add/change)" \
  bash -c '! sed -n "/^net_qdisc_report()/,/^}/p" "$1" | grep -qE "tc qdisc (replace|add|change|del)"' _ "$ROOT/lib/os.sh"
check "configure_sysctl calls the qdisc report exactly once" \
  test "$(sed -n '/^configure_sysctl()/,/^}/p' "$ROOT/lib/os.sh" | grep -c 'net_qdisc_report')" = 1

# ---------------------------------------------------------------------------
# A12: worker_cpu_affinity guard (quota, cpuset, NUMA)
# ---------------------------------------------------------------------------
check "cpu_list_count 0-3,8-11 = 8" test "$(cpu_list_count 0-3,8-11)" = 8
check "cpu_list_count 0 = 1" test "$(cpu_list_count 0)" = 1
check "cpu_list_count rejects junk" test -z "$(cpu_list_count abc)"
pin_case() { # mask online-list nodes eff [memory-only nodes]
  (
    d=$TMP/pin-$RANDOM; mkdir -p "$d/node"
    printf '%s\n' "$2" > "$d/online"
    for ((i = 0; i < $3; i++)); do mkdir -p "$d/node/node$i"; printf '%s\n' "$i" > "$d/node/node$i/cpulist"; done
    for ((i = $3; i < $3 + ${5:-0}; i++)); do mkdir -p "$d/node/node$i"; printf '\n' > "$d/node/node$i/cpulist"; done
    SETUP_SYS_CPU_ONLINE=$d/online SETUP_SYS_NODE_DIR=$d/node
    nproc() { echo "$MASK"; }
    MASK=$1
    nginx_cpu_pin_block_reason "$4"
  )
}
check "pinning kept on a normal host (12 of 12 CPUs, one node)" test -z "$(pin_case 12 0-11 1 12)"
check "pinning off under a cgroup CPU quota" test "$(pin_case 12 0-11 1 4)" = "cgroup CPU quota"
check "pinning off in a cpuset (nproc honours the mask; online counts all)" test "$(pin_case 4 0-11 1 4)" = "cpuset of 4 of 12 CPUs"
check "pinning off with two NUMA nodes" test "$(pin_case 32 0-31 2 32)" = "2 NUMA nodes"
check "F29: a CPU-less (memory-only) node does not disable pinning" test -z "$(pin_case 16 0-15 1 16 1)"
check "F29: two CPU nodes plus a memory-only node count as 2" test "$(pin_case 32 0-31 2 32 1)" = "2 NUMA nodes"
check "tune_nginx_configs uses nginx_cpu_pin_block_reason and names the reason" \
  bash -c 'b=$(sed -n "/^tune_nginx_configs()/,/^}/p" "$1"); grep -q "nginx_cpu_pin_block_reason" <<<"$b" && grep -q "worker_cpu_affinity disabled (\${pin_why})" <<<"$b"' _ "$ROOT/lib/web.sh"

# ---------------------------------------------------------------------------
# A11: SETUP_WP_GUEST_CACHE=0 removes the include setup.sh added
# ---------------------------------------------------------------------------
mkdir -p "$TMP/wp/conf.d"
cat > "$TMP/wp/conf.d/site.conf" <<EOF
server {
    include h5bp/wordpress_cache.conf;
    ${WP_GUEST_CACHE_MARKED_INCLUDE}
    include h5bp/php_wp.conf;
}
EOF
cat > "$TMP/wp/conf.d/own.conf" <<'EOF'
server {
    include h5bp/wordpress_cache.conf; # mine
    include h5bp/php_wp.conf;
}
EOF
cp "$TMP/wp/conf.d/own.conf" "$TMP/wp/own.orig"
out=$(
  TUNE_CHANGES=()
  wp_guest_cache_remove_marked "$TMP/wp" "$TMP/wp/conf.d/site.conf" "$TMP/wp/conf.d/own.conf" >/dev/null
  printf '%s\n' "${TUNE_CHANGES[@]}"
)
check "SETUP_WP_GUEST_CACHE=0: the marked include is removed and reported" \
  bash -c '! grep -qF "added by setup.sh" "$1" && grep -q "conf.d/site.conf: wordpress_cache include added by setup.sh removed" <<<"$2"' _ "$TMP/wp/conf.d/site.conf" "$out"
check "SETUP_WP_GUEST_CACHE=0: an unmarked include (template or operator) stays" \
  bash -c 'grep -qx "    include h5bp/wordpress_cache.conf;" "$1" && cmp -s "$2" "$3"' _ "$TMP/wp/conf.d/site.conf" "$TMP/wp/conf.d/own.conf" "$TMP/wp/own.orig"
check "optimize_wordpress_cache inserts exactly the line the =0 path removes" \
  bash -c 'sed -n "/^optimize_wordpress_cache()/,/^}/p" "$1" | grep -qF "\"    \${WP_GUEST_CACHE_MARKED_INCLUDE}\""' _ "$ROOT/lib/optimize.sh"

# F31: SETUP_WP_GUEST_CACHE=0 with no vhost left on the cache reports it as
# disabled and installs no zone, map or snippet (a source tree is offered,
# so the old code path would have installed them).
wp31_case() { # 0|1 -> report lines, then the files present
  (
    local t=$TMP/wp31-$1 s=$TMP/wp31-src
    rm -rf "$t"; mkdir -p "$t/conf.d" "$t/http.d" "$t/h5bp" "$t/root" "$s/h5bp" "$s/http.d"
    : > "$t/root/wp-config.php"
    printf 'http {\n  include http.d/*.conf;\n}\n' > "$t/nginx.conf"
    printf '# limits\n' > "$t/http.d/limits.conf"
    printf 'location ~ \\.php$ { }\n' > "$t/h5bp/php_wp.conf"
    printf 'server {\n    root %s;\n    %s\n    include h5bp/php_wp.conf;\n}\n' "$t/root" "$WP_GUEST_CACHE_MARKED_INCLUDE" > "$t/conf.d/wp.conf"
    printf 'fastcgi_cache fastcgicache;\n' > "$s/h5bp/wordpress_cache.conf"
    printf 'map $request_uri $skip_cache { default 0; }\n' > "$s/http.d/wordpress_cache_map.conf"
    printf 'fastcgi_cache_path /tmp/x keys_zone=fastcgicache:1m;\n' > "$s/http.d/fastcgi_cache.conf"
    OPT_REPORT=(); TUNE_CHANGES=()
    ensure_fastcgi_cache_zone() { touch "$1/http.d/ZONE-CREATED"; return 0; }
    CONFIG_SOURCE_DIR=$s SETUP_WP_GUEST_CACHE=$1
    optimize_wordpress_cache "$t" >/dev/null 2>&1
    printf '%s\n' "${OPT_REPORT[@]}" "${TUNE_CHANGES[@]}"
    (cd "$t" && find . -type f | sort)
  )
}
out=$(wp31_case 0)
check "F31: SETUP_WP_GUEST_CACHE=0 reports the guest cache as disabled, not 'already enabled for 0'" \
  bash -c 'grep -qF "FastCGI guest cache disabled (SETUP_WP_GUEST_CACHE=0)" <<<"$1" && ! grep -q "already enabled" <<<"$1" && grep -qF "\`conf.d/wp.conf\` has no wordpress_cache include" <<<"$1"' _ "$out"
check "F31: SETUP_WP_GUEST_CACHE=0 creates no zone, map or wordpress_cache.conf" \
  bash -c '! grep -qE "ZONE-CREATED|zz-setup-wordpress-cache-map|h5bp/wordpress_cache.conf" <<<"$1"' _ "$out"
check "F31: SETUP_WP_GUEST_CACHE=0 still removes the marked include" \
  bash -c '! grep -qF "added by setup.sh" "$1"' _ "$TMP/wp31-0/conf.d/wp.conf"
out=$(wp31_case 1)
check "F31: the default (=1) still installs zone, map and snippet (fixture is live)" \
  bash -c 'grep -q ZONE-CREATED <<<"$1" && grep -q zz-setup-wordpress-cache-map <<<"$1" && grep -q "h5bp/wordpress_cache.conf" <<<"$1"' _ "$out"

# ---------------------------------------------------------------------------
# HTTP/3 removed (1.22.47, tune_vhost_http3_remove): deployed vhosts lose the
# http3.conf include, QUIC listens, http3/quic_* and Alt-Svc lines before the
# build without the HTTP/3 module is fitted, tested or activated
# ---------------------------------------------------------------------------
Q=$TMP/h3rm
mkdir -p "$Q/conf.d/templates" "$Q/h5bp/tls" "$Q/ssl/x"; : > "$Q/nginx.conf"
h3rm_tree() {
  cat > "$Q/conf.d/site.conf" <<EOF
server {
    listen      443 ssl;
    listen [::]:443 ssl;
    ${NGINX_HTTP3_MARK}
    include h5bp/tls/http3.conf;
    server_name a.example.com;
}
server {
    listen 443 ssl;
    #include h5bp/tls/http3.conf;
    server_name off.example.com;
}
server {
    listen 443 ssl;
    ${NGINX_QUIC_OPTS_MARK}listen 443 quic reuseport;
    listen 443 quic;
    listen [::]:443 quic; # h3
    # listen 443 quic reuseport;
    listen 8443 quic reuseport;
    http3 on;
    http3_hq off;
    quic_gso on;
    quic_retry on;
    add_header Alt-Svc 'h3=":443"; ma=86400';
    add_header X-Quic-Note "quic";
    listen 443 ssl reuseport;
    server_name own.example.com;
}
EOF
  printf 'server {\n    listen 443 ssl;\n    server_name clean.example.com;\n    add_header X-Frame-Options SAMEORIGIN;\n}\n' > "$Q/conf.d/clean.conf"
  printf 'listen 443 quic;\nquic_gso on;\n' > "$Q/h5bp/tls/op-snippet.conf"
  printf 'listen 443 quic;\n' > "$Q/ssl/x/not-a-vhost.conf"
  printf '# HTTP/3 (QUIC): removed\n# do not add quic directives here\n' > "$Q/h5bp/tls/http3.conf"
  cp "$Q/conf.d/clean.conf" "$Q/clean.orig"
  cp "$Q/h5bp/tls/http3.conf" "$Q/stub.orig"
}
h3rm_run() ( # nginx -t result after the edit (0 = pass), then the notes and warnings
  tune_note() { printf 'NOTE %s\n' "$*"; }
  info() { printf 'INFO %s\n' "$*"; }
  warn() { printf 'WARN %s\n' "$*"; }
  H3_RC=${1:-0}
  nginx_test_tree() { return "$H3_RC"; }
  tune_vhost_http3_remove "$Q"
)
h3rm_tree; h3_ino=$(stat -c %i "$Q/conf.d/site.conf")
h3_out=$(h3rm_run 0)
S=$Q/conf.d/site.conf; h3_body=$(cat "$S")
check "HTTP/3 removal: the http3.conf include and the setup.sh marker above it are deleted" \
  bash -c '! grep -q "http3.conf" <<<"$1" && ! grep -qF "$2" <<<"$1"' _ "$h3_body" "$NGINX_HTTP3_MARK"
check "HTTP/3 removal: a commented-out include goes too" \
  bash -c '! grep -q "#include h5bp/tls/http3.conf" <<<"$1"' _ "$h3_body"
check "HTTP/3 removal: the old QUIC-options comment lines are deleted" \
  bash -c '! grep -qF "$2" <<<"$1"' _ "$h3_body" "$NGINX_QUIC_OPTS_MARK"
check "HTTP/3 removal: every active QUIC listen is commented out (any port, trailing comment kept)" \
  bash -c 'grep -qxF "    $2listen 443 quic;" <<<"$1" && grep -qxF "    $2listen [::]:443 quic; # h3" <<<"$1" && grep -qxF "    $2listen 8443 quic reuseport;" <<<"$1" && ! grep -qE "^[[:space:]]*listen[^#]*quic" <<<"$1"' _ "$h3_body" "$NGINX_HTTP3_OFF"
check "HTTP/3 removal: http3*, quic_* and Alt-Svc lines are commented out" \
  bash -c 'for l in "http3 on;" "http3_hq off;" "quic_gso on;" "quic_retry on;"; do grep -qxF "    $2$l" <<<"$1" || exit 1; done; grep -qF "    $2add_header Alt-Svc " <<<"$1" && [[ $(grep -cF "    $2" <<<"$1") -eq 8 ]]' _ "$h3_body" "$NGINX_HTTP3_OFF"
check "HTTP/3 removal: the marker is not the build-off one (nginx-build.sh restore must not bring it back)" \
  bash -c '! grep -q "setup-nginx-build-off" <<<"$1"' _ "$h3_body"
check "HTTP/3 removal: TCP listens, an already commented line and other headers stay" \
  bash -c 'grep -qx "    listen 443 ssl reuseport;" <<<"$1" && grep -qx "    listen      443 ssl;" <<<"$1" && grep -qx "    # listen 443 quic reuseport;" <<<"$1" && grep -qx "    add_header X-Quic-Note \"quic\";" <<<"$1"' _ "$h3_body"
check "HTTP/3 removal: operator snippets outside conf.d are cleaned too" \
  bash -c '! grep -qE "^(listen|quic_gso)" "$1"' _ "$Q/h5bp/tls/op-snippet.conf"
check "HTTP/3 removal: ssl/ is never read, the empty stub and a clean vhost are untouched" \
  bash -c 'grep -qx "listen 443 quic;" "$1/ssl/x/not-a-vhost.conf" && cmp -s "$1/h5bp/tls/http3.conf" "$1/stub.orig" && cmp -s "$1/conf.d/clean.conf" "$1/clean.orig"' _ "$Q"
check "HTTP/3 removal: the file keeps its inode" test "$(stat -c %i "$S")" = "$h3_ino"
check "HTTP/3 removal: each changed file is reported, the clean ones are not" \
  bash -c 'grep -q "NOTE conf.d/site.conf: HTTP/3 removed" <<<"$1" && grep -q "NOTE h5bp/tls/op-snippet.conf: HTTP/3 removed" <<<"$1" && ! grep -qE "clean.conf|http3.conf: HTTP/3" <<<"$1"' _ "$h3_out"
h3_before=$(cat "$S"); h3_out=$(h3rm_run 0)
check "HTTP/3 removal: a second run changes nothing and reports nothing" \
  bash -c '[[ "$1" == "$2" && -z $3 ]]' _ "$h3_before" "$(cat "$S")" "$h3_out"
check "HTTP/3 removal: nginx_http3_leftovers is empty afterwards" test -z "$(nginx_http3_leftovers "$Q")"
h3rm_tree; h3_orig=$(cat "$S"); h3_out=$(h3rm_run 1)
check "HTTP/3 removal: nginx -t failing afterwards puts every file back" \
  bash -c '[[ "$1" == "$2" ]] && grep -qx "listen 443 quic;" "$3"' _ "$h3_orig" "$(cat "$S")" "$Q/h5bp/tls/op-snippet.conf"
check "HTTP/3 removal: and warns with the file names" \
  bash -c 'grep -q "WARN nginx: removing HTTP/3 made nginx -t fail; 2 file(s)" <<<"$1" && grep -q "conf.d/site.conf" <<<"$1"' _ "$h3_out"
check "deploy_nginx_tree removes HTTP/3 after the rsync and before the build fit and nginx -t" \
  bash -c 'b=$(sed -n "/^deploy_nginx_tree()/,/^}/p" "$1"); m=$(grep -n "tune_vhost_http3_remove \"\$target\"" <<<"$b" | cut -d: -f1); r=$(grep -n "^  rsync -a" <<<"$b" | cut -d: -f1); f=$(grep -n "nginx_build_fit info" <<<"$b" | head -1 | cut -d: -f1); t=$(grep -n "if ! nginx_test_tree" <<<"$b" | cut -d: -f1); [[ -n $m && -n $r && -n $f && -n $t ]] && (( r < m && m < f && f < t ))' _ "$ROOT/lib/web.sh"
check "the HTTP/3 default and the QUIC listen-option migration are gone" \
  bash -c '! grep -qE "tune_vhost_http3_default|tune_vhost_quic_listen_options|nginx_quic_listen_conflicts|_nginx_http3_include_awk" "$1"/lib/*.sh' _ "$ROOT"
check "--basic opens TCP 80/443 only and replaces the any-protocol rules" \
  bash -c 'b=$(sed -n "/^configure_ufw()/,/^}/p" "$1"); grep -q "ufw allow \"\${web_port}/tcp\"" <<<"$b" && grep -q "ufw delete allow \"\$web_port\"" <<<"$b" && ! grep -qE "ufw allow (80|443)( |\$)" <<<"$b"' _ "$ROOT/lib/os.sh"
# 1.22.57: --purge basic removes only the rules setup.sh added.
UL=$TMP/ufw-ledger; mkdir -p "$UL"
printf '' > "$UL/b1"
printf 'ufw allow 443/tcp\nufw allow 80/tcp\nufw limit 22/tcp\n' > "$UL/a1"
ufw_ledger_update "$UL/b1" "$UL/a1" "$UL/ledger" 22
check "ufw ledger: the first run records its own rules" \
  test "$(tr '\n' , < "$UL/ledger")" = "ufw allow 443/tcp,ufw allow 80/tcp,ufw limit 22/tcp,"
# The operator adds a database client rule; the next --optimize runs.
printf 'ufw allow 443/tcp\nufw allow 80/tcp\nufw allow from 203.0.113.7 to any port 3306\nufw limit 22/tcp\n' > "$UL/a2"
ufw_ledger_update "$UL/a2" "$UL/a2" "$UL/ledger" 22
check "ufw ledger: a rule the operator added between runs is never recorded" \
  bash -c '! grep -q 3306 "$1" && [[ $(wc -l < "$1") -eq 3 ]]' _ "$UL/ledger"
# An older release recorded the operator rule; the next run drops it.
printf 'ufw allow 443/tcp\nufw allow 80/tcp\nufw allow from 203.0.113.7 to any port 3306\nufw limit 22/tcp\n' > "$UL/ledger"
ufw_ledger_update "$UL/a2" "$UL/a2" "$UL/ledger" 22
check "ufw ledger: an operator rule an older release recorded is dropped" \
  bash -c '! grep -q 3306 "$1" && grep -qx "ufw allow 80/tcp" "$1"' _ "$UL/ledger"
# A rule setup.sh removed (the any-protocol 80) leaves the ledger.
printf 'ufw allow 80\nufw allow 80/tcp\n' > "$UL/ledger"
ufw_ledger_update "$UL/a2" "$UL/a2" "$UL/ledger" 22
check "ufw ledger: an entry no longer present is dropped" bash -c '! grep -qx "ufw allow 80" "$1"' _ "$UL/ledger"
check "configure_ufw snapshots each run's start and updates the ledger" \
  bash -c 'b=$(sed -n "/^configure_ufw()/,/^}/p" "$1"); grep -q "run_before" <<<"$b" && grep -q "ufw_ledger_update \"\$run_before\"" <<<"$b" && ! grep -q "comm -13 \"\${STATE_DIR}/ufw-added-before\"" <<<"$b"' _ "$ROOT/lib/os.sh"

# ---------------------------------------------------------------------------
# server-configs-nginx
# ---------------------------------------------------------------------------
if [[ -f $SCN/http.d/limit_req.conf ]]; then
  LR=$SCN/http.d/limit_req.conf
  re_uri=$(grep -F '|misc/contact)' "$LR" | sed -n '1s/^[[:space:]]*"~\*\(.*\)" \$limit_req_login_key;$/\1/p')
  re_raw=$(grep -F '|misc/contact)' "$LR" | sed -n '2s/^[[:space:]]*"~\*\(.*\)" \$limit_req_login_key;$/\1/p')
  m() { [[ -n $1 ]] && printf '%s\n' "$2" | grep -qiP -- "$1"; }
  not_m() { [[ -n $1 ]] && ! m "$@"; }
  check "limit_req: both route alternations carry search/search and misc/contact" \
    bash -c '[[ -n $1 && -n $2 && $(grep -cF "search/search|misc/contact" "$3") -eq 2 ]]' _ "$re_uri" "$re_raw" "$LR"
  check "limit_req \$uri map: POST /search/search (XenForo friendly URL) is limited" m "$re_uri" 'POST:/index.php?/search/search&'
  check "limit_req \$uri map: POST /misc/contact is limited" m "$re_uri" 'POST:/index.php?/misc/contact&'
  check "limit_req \$uri map: a board in /forum/ is limited too" m "$re_uri" 'POST:/forum/index.php?/search/search&'
  check "limit_req \$uri map: the login route still matches" m "$re_uri" 'POST:/index.php?/login/login&'
  check "limit_req \$uri map: GET search is never limited" not_m "$re_uri" 'GET:/index.php?/search/search&'
  check "limit_req raw map: POST /search/search" m "$re_raw" 'POST:/search/search'
  check "limit_req raw map: POST index.php?misc/contact" m "$re_raw" 'POST:/index.php?misc/contact'
  check "limit_req raw map: search result page POST /search/123/ is not limited" not_m "$re_raw" 'POST:/search/123/'
  check "limit_req raw map: /search/member is not limited" not_m "$re_raw" 'POST:/search/member?user_id=1'
  check "limit_req raw map: /misc/contact-us is not a match" not_m "$re_raw" 'POST:/misc/contact-us'
  check "limit_req: the credential zone at 20r/m plus the 403/404 (1.7.9), GET search (1.7.15) and health endpoint (1.7.22) zones" \
    bash -c '[[ $(grep -cE "^[[:space:]]*limit_req_zone" "$1") -eq 5 ]] && grep -qF "limit_req_zone \$xf_search_key zone=limit_req_search:10m rate=20r/m;" "$1" && grep -q "zone=limit_req_login:16m rate=20r/m;" "$1" && grep -q "zone=limit_req_403:10m rate=20r/m;" "$1" && grep -q "zone=limit_req_404:10m rate=20r/m;" "$1" && grep -q "zone=limit_req_health:1m rate=60r/m;" "$1"' _ "$LR"
  check "limit_req: the uss fixture mirrors server-configs-nginx" cmp -s "$LR" "$ROOT/tests/fixtures/nginx/http.d/limit_req.conf"
  # 1.7.22: /setup-health.php, an uptime-monitor endpoint in each app's
  # server-level PHP include (php_chev.conf may sit inside another location,
  # so Chevereto's lives in php_chev_cache.conf), never stored by the
  # XenForo proxy cache, and with a script that ships in the same tree.
  sh_loc() { # file app
    sed -e 's/#.*//' "$1" | tr '\n' ' ' | tr -s ' ' \
      | grep -qF "location = /setup-health.php { fastcgi_param SETUP_HEALTH_APP $2; include h5bp/setup-health/location.conf; }"
  }
  check "setup-health: the location is in the XenForo, WordPress, Chevereto (cache) and Flarum includes, and not in php_chev.conf or php.conf" \
    bash -c "$(declare -f sh_loc); sh_loc \"\$1/h5bp/php_xf.conf\" xf && sh_loc \"\$1/h5bp/php_wp.conf\" wp && sh_loc \"\$1/h5bp/php_chev_cache.conf\" chev && sh_loc \"\$1/h5bp/php_flarum.conf\" flarum && ! grep -q setup-health \"\$1/h5bp/php_chev.conf\" \"\$1/h5bp/php.conf\"" _ "$SCN"
  check "setup-health: GET only, its own limit zone, the script from this tree, no fastcgi.conf (one SCRIPT_FILENAME), cache off (WordPress sets its page cache per server)" \
    bash -c 'f=$1/h5bp/setup-health/location.conf; grep -qx "limit_except GET { deny all; }" "$f" && grep -qx "limit_req zone=limit_req_health burst=30 nodelay;" "$f" && grep -qE "^fastcgi_param SCRIPT_FILENAME +/etc/nginx/h5bp/setup-health/health.php;" "$f" && [[ $(grep -cE "^[[:space:]]*fastcgi_param[[:space:]]+SCRIPT_FILENAME[[:space:]]" "$f") -eq 1 ]] && grep -qx "fastcgi_cache off;" "$f" && ! grep -qE "^[[:space:]]*include[[:space:]]+fastcgi" "$f" && [[ $(grep -cE "^[[:space:]]*fastcgi_cache[[:space:]]" "$f") -eq 1 ]] && [[ -f $1/h5bp/setup-health/health.php ]]' _ "$SCN"
  sh_nc=$(sed -n '/^map \$request_uri \$xf_nocache_uri {/,/^}/p' "$SCN/http.d/fastcgi_cache.conf" | sed -n 's/^[[:space:]]*"~\*\(.*\)"[[:space:]]*1;$/\1/p')
  check "setup-health: \$xf_nocache_uri keeps the XenForo proxy cache away from /setup-health.php (and not from /setup-health.phpx)" \
    bash -c 'printf "%s\n" /setup-health.php | grep -qiP -- "$1" && ! printf "%s\n" /setup-health.phpx | grep -qiP -- "$1"' _ "$sh_nc"

  D=$SCN/conf.d/1.https.default.conf
  # 1.7.7 (ubuntu-setup-script 1.22.47): no HTTP/3 anywhere in the tree.
  check "no HTTP/3: the catch-all has no QUIC listen and still refuses unknown SNI" \
    bash -c '! grep -qE "^[[:space:]]*listen[^#;]*quic" "$1" && grep -qx "  ssl_reject_handshake on;" "$1" && grep -qE "^[[:space:]]*listen[[:space:]]+443 ssl default_server" "$1"' _ "$D"
  check "no HTTP/3: no template includes http3.conf" \
    bash -c '! grep -rq "http3.conf" "$1/conf.d"' _ "$SCN"
  check "no HTTP/3: no QUIC listen, http3/quic_* directive or Alt-Svc header in the tree" \
    bash -c '! grep -rhE "^[[:space:]]*(listen[[:space:]][^;#]*[[:space:]]quic([[:space:];]|\$)|(http3|quic)_?[a-z_]*[[:space:]]|add_header[[:space:]]+Alt-Svc)" "$1/nginx.conf" "$1/conf.d" "$1/h5bp" "$1/http.d" "$1/snippets"' _ "$SCN"
  check "no HTTP/3: the CI guard rejects HTTP/3 lines" \
    grep -q 'HTTP/3 (QUIC) directive' "$SCN/scripts/ci-guards.sh"
  # 1.7.7: an encoded route in the query string (XenForo's default URL
  # style) is an encoded request too, and the XenForo gate keeps encoded
  # requests on the uncached path (Set-Cookie intact).
  FC=$SCN/http.d/fastcgi_cache.conf
  enc_res=$(sed -n '/^map \$request_uri \$req_encoded_path {/,/^}/p' "$FC" | sed -n 's/^[[:space:]]*"~\(.*\)"[[:space:]]*1;$/\1/p')
  enc_m() { local r; while IFS= read -r r; do [[ -n $r ]] && printf '%s\n' "$1" | grep -qP -- "$r" && return 0; done <<<"$enc_res"; return 1; }
  check "req_encoded_path: an encoded route in the query string is encoded (/index.php?%6cogin/, /?%72egister)" \
    bash -c "$(declare -f enc_m); enc_res=\$1; enc_m '/index.php?%6cogin/' && enc_m '/?%72egister/' && enc_m '/%77hats-new/'" _ "$enc_res"
  check "req_encoded_path: encoded parameter values and plain routes are not (?q=%20, &x=%41, ?threads/x.1/)" \
    bash -c "$(declare -f enc_m); enc_res=\$1; ! enc_m '/search/?q=%20a' && ! enc_m '/index.php?threads/x.1/&x=%41' && ! enc_m '/index.php?threads/x.1/' && ! enc_m '/'" _ "$enc_res"
  check "XenForo gate: a percent-encoded request is never sent to @xf_guest_cache" \
    bash -c 'grep -qF ":\$xf_xhr:\$req_encoded_path\" \$xf_guest_cacheable {" "$1" && grep -qx "    \"1:0:0:0:0:0\" 1;" "$1"' _ "$FC"
  X=$SCN/h5bp/xf2.conf
  check "xf2.conf: private trees keep a trailing slash plus exact matches" \
    bash -c 'for l in "location ^~ /internal_data/ { internal; }" "location = /internal_data { internal; }" "location ^~ /src/ { internal; }" "location = /src { internal; }"; do grep -qF "$l" "$1" || exit 1; done; ! grep -qE "location \^~ /(src|internal_data) \{" "$1"' _ "$X"
  # 1.7.15: XenForo's private trees at any depth, GET searches limited.
  XD=$(sed -n 's/^location ~\* "\(.*\)" {$/\1/p' "$SCN/h5bp/location/security_xf.conf")
  xd() { perl -e 'my ($r, $u) = @ARGV; exit(($u =~ /$r/i) ? 0 : 1)' "$XD" "$1"; }
  check "security_xf: a board in /forum/ refuses src/ and internal_data/ files" \
    bash -c "$(declare -f xd); XD=\$1; xd /forum/src/vendor/composer/installed.json && xd /forum/src/addons/SV/RedisCache/addon.json && xd /forum/src/XF/Template/x.tpl && xd /forum/internal_data/attachments/0/1-abc.data" _ "$XD"
  check "security_xf: routes and add-on assets that only contain src/ stay served" \
    bash -c "$(declare -f xd); XD=\$1; ! xd /tags/src/ && ! xd /js/vendor/lib/src/x.js && ! xd /styles/x/src/y.css && ! xd /threads/src.1/ && ! xd /forum/" _ "$XD"
  check "security_xf: tier 1 and 3 still answer (data/x.php, x.php/y) and tier 2 still denies .git" \
    bash -c "$(declare -f xd); XD=\$1; xd /data/x.php && xd /x.php/y && xd /.git/config" _ "$XD"
  # 1.7.30: the search limit is keyed on the route in every URL form, where
  # $args carries it (after try_files), and applied in the one uncached
  # handler; the guest cache never takes a search, or it would skip it.
  check "limit_req_search: applied once, in php_xf_handler.conf" \
    bash -c 'grep -qx "limit_req zone=limit_req_search burst=10 nodelay;" "$1/h5bp/php_xf_handler.conf" && [[ $(grep -rl "zone=limit_req_search" "$1/h5bp" "$1/conf.d" | wc -l) -eq 1 ]]' _ "$SCN"
  sk() { # METHOD:ARGS -> 0 when the request is counted
    perl -e 'my $u = pop; my $in = 0; while (<STDIN>) { $in = 1 if /^map .*xf_search_key \{/; last if $in && /^\}/; next unless $in && /^\s*"~\*(.*)" \$limit_req_login_key;/; exit 0 if $u =~ /$1/i } exit 1' "$1" < "$LR"
  }
  sk_all() { local u; for u; do sk "$u" || { echo "not counted: $u"; return 1; }; done; }
  sk_none() { local u; for u; do ! sk "$u" || { echo "counted: $u"; return 1; }; done; }
  check "xf_search_key: path, index.php? and /? forms, a board in /forum/, member and older searches" \
    sk_all 'GET:/search/search&keywords=a' 'GET:search/search&keywords=a' 'GET:/search/search' 'HEAD:search/search/' \
      'GET:/forum/search/search&keywords=a' 'GET:/search/member&user_id=1' 'GET:search/member&user_id=1' 'GET:/search/12/older&before=3' 'GET:SEARCH/Search&q=1'
  check "xf_search_key: _xfRoute and %-encoded spellings" \
    sk_all 'GET:_xfRoute=search/search&keywords=a' 'GET:/&_xfRoute=search/search' 'GET:x=1&%5FxfRoute=%73earch/search' \
      'GET:x=1&_xf%52oute=search%2Fsearch' 'GET:x=1&_xfRoute%00y=search/search' 'GET:+_xfRoute=search/search' 'GET:%73earch/search&keywords=a' 'GET:search/%73earch&keywords=a'
  check "xf_search_key: forms, result pages and other pages are not counted" \
    sk_none 'POST:/search/search&' 'GET:/search/123/&q=a' 'GET:/search/&type=post' 'GET:/threads/search-search.1/' 'GET:/threads/x.1/&page=2' \
      'GET:threads/%C3%BC.1/' 'GET:page=2&x=%41' 'GET:/&ref=https%3A%2F%2Fsearch.example' 'GET:/search/searching' 'GET:' 'GET:/whats-new/posts/&skip=1'
  nocache_re=$(sed -n '/^map \$request_uri \$xf_nocache_uri {/,/^}/p' "$SCN/http.d/fastcgi_cache.conf" | sed -n 's/^[[:space:]]*"~\*\(.*\)"[[:space:]]*1;$/\1/p')
  nc_all() { local u; for u; do printf '%s\n' "$u" | grep -qiP -- "$nocache_re" || { echo "cacheable: $u"; return 1; }; done; }
  nc_none() { local u; for u; do ! printf '%s\n' "$u" | grep -qiP -- "$nocache_re" || { echo "not cacheable: $u"; return 1; }; done; }
  check "guest cache: searches and every _xfRoute request stay out of it" \
    nc_all '/search/search?keywords=a' '/index.php?search/search&keywords=a' '/?search/member&user_id=1' '/search/12/older?before=1' '/forum/search/search' \
      '/?_xfRoute=register' '/index.php?threads/x.1/&_xfRoute=misc/style' '/?a=1&_XFROUTE=login' '/whats-new/?x=1&%5FxfRoute=login' '/?.xfRoute=login' '/?%20_xfRoute=login' '/?_xf%52oute=login' '/?_xf%72oute=login' '/?_xfRoute%00x=login'
  check "guest cache: result pages, threads and the front page stay in it" nc_none '/search/123/?q=a' '/threads/x.1/' '/' '/?threads/x.1/' '/forums/search.2/' '/forums/x.1/?prefix_id%5B0%5D=2' '/?ref=_xfRoute' '/?my_xfRoute=1'
  # 1.7.30: what skips the Anubis challenge is narrow and limited.
  AH=$SCN/h5bp/anubis/available/http.conf
  axr() { # override:METHOD:URI -> 0 when XenForo's resource list exempts it
    perl -e 'my $u = pop; my $in = 0; while (<STDIN>) { $in = 1 if /^map .*anubis_resource_xf \{/; last if $in && /^\}/; next unless $in && /^\s*"~(.*)" 1;/; exit 0 if $u =~ /$1/ } exit 1' "$1" < "$AH"
  }
  ax_all() { local u; for u; do axr "$u" || { echo "challenged: $u"; return 1; }; done; }
  ax_none() { local u; for u; do ! axr "$u" || { echo "exempt: $u"; return 1; }; done; }
  check "anubis: numbered attachments and feeds are exempt in both URL forms" \
    ax_all '0:GET:/attachments/photo-jpg.123/' '0:GET:/attachments/123/' '0:HEAD:/attachments/a.b.9' '0:GET:/attachments/x.1/?hash=ab' \
      '0:GET:/index.php?attachments/probe.1/' '0:GET:/forums/-/index.rss' '0:GET:/forums/x.2/index.rss?order=post_date'
  check "anubis: other paths below /attachments/ are challenged" \
    ax_none '0:GET:/attachments/' '0:GET:/attachments/upload?type=post' '0:GET:/attachments/x/threads/y.1/' '0:GET:/attachments/x.1/edit' '1:GET:/attachments/x.1/' '0:POST:/attachments/x.1/'
  check "anubis: XenForo's resources are limited per address (anubis_res), in the page limit and the cached location" \
    bash -c 'grep -q "^limit_req_zone \$anubis_res_key zone=anubis_res:10m rate=10r/s;" "$1/http.conf" && grep -qx "limit_req zone=anubis_res burst=600 nodelay;" "$1/xf_page_limit.conf" && grep -qx "    limit_req zone=anubis_res burst=600 nodelay;" "$1/xf_server.conf"' _ "${AH%/*}"
  check "ssl_engine.conf: keepalive_timeout stays 60s with a matching comment" \
    bash -c 'grep -qx "keepalive_timeout 60s;" "$1" && grep -q "60 s for TLS servers" "$1"' _ "$SCN/h5bp/tls/ssl_engine.conf"
  # 1.22.5: the TLS 1.3 0-RTT opt-in and its always-on plumbing are removed
  # (unmeasured; origins sit behind Cloudflare, which never sends 0-RTT to the
  # origin, and session tickets are off).  No snippet, template or policy may
  # carry ssl_early_data, the Early-Data proxy header or HTTP_EARLY_DATA.
  check "0-RTT removed: no ssl_early_data, Early-Data header or HTTP_EARLY_DATA in the tree" \
    bash -c '! grep -rqE "ssl_early_data|Early-Data|HTTP_EARLY_DATA" "$1/nginx.conf" "$1/h5bp" "$1/snippets" "$1/conf.d" "$1/http.d"' _ "$SCN"
  check "0-RTT removed: the proxy snippets keep their other forwarded headers" \
    bash -c 'for f in proxy_pass xf_proxy_pass proxy_non_php proxy_ws; do grep -qE "^proxy_set_header X-Forwarded-Proto[[:space:]]+\\\$app_scheme;" "$1/h5bp/$f.conf" || exit 1; done' _ "$SCN"
  check "proxy_pass.conf: the measured upstream keepalive example stays" \
    bash -c 'grep -qF "#       keepalive 16;" "$1" && grep -qx "proxy_http_version 1.1;" "$1"' _ "$SCN/h5bp/proxy_pass.conf"
  check "proxy_non_php.conf: no commented proxy_request_buffering opt-in; proxy_ws.conf keeps its live one" \
    bash -c '! grep -q "proxy_request_buffering" "$1/h5bp/proxy_non_php.conf" && grep -qx "proxy_request_buffering off;" "$1/h5bp/proxy_ws.conf"' _ "$SCN"
  check "templates: no FreeBSD accept_filter listen variants" \
    bash -c '! grep -rq "accept_filter" "$1/conf.d"' _ "$SCN"

  # cloudflare.sh with a fake curl, nginx and systemctl.
  CF=$SCN/scripts/cloudflare.sh
  check "cloudflare.sh: no Cloudflare-only firewall or AOP code" \
    bash -c '! grep -qE "CF_ORIGIN_SYNC|cf-origin-sync|CF_ONLY_ORIGIN|SETUP_CF_AOP" "$1"' _ "$CF"
  check "cloudflare.sh: the generated header says http level, not 'in your vhost'" \
    bash -c '! grep -q "Include this file in your vhost" "$1" && grep -q "Loaded at http level" "$1"' _ "$CF"
  cf_run() { # v4count v6count nginx_t_rc [preexisting] -> rc, then the event log
    local d=$TMP/cf-$1-$2-$3-${4:-0}
    rm -rf "$d"; mkdir -p "$d/bin" "$d/http.d"
    local i
    for ((i = 1; i <= $1; i++)); do printf '192.0.2.%s/32\r\n' "$i"; done > "$d/v4"
    for ((i = 1; i <= $2; i++)); do printf '2001:db8:%x::/48\n' "$i"; done > "$d/v6"
    [[ -z ${CF_EXTRA4:-} ]] || printf '%s\n' "$CF_EXTRA4" >> "$d/v4"
    [[ -z ${CF_EXTRA6:-} ]] || printf '%s\n' "$CF_EXTRA6" >> "$d/v6"
    printf '#!/bin/sh\nfor a; do u=$a; done\ncase $u in *ips-v4) cat %s/v4 ;; *ips-v6) cat %s/v6 ;; *) exit 22 ;; esac\n' "$d" "$d" > "$d/bin/curl"
    printf '#!/bin/sh\necho "nginx $*" >> %s/log\nexit %s\n' "$d" "$3" > "$d/nginx"
    printf '#!/bin/sh\necho "systemctl $*" >> %s/log\nexit 0\n' "$d" > "$d/systemctl"
    chmod +x "$d/bin/curl" "$d/nginx" "$d/systemctl"
    if [[ ${4:-0} == 1 ]]; then
      printf 'OLD\n' > "$d/http.d/cloudflare.conf"
      printf 'OLDRANGES\n' > "$d/http.d/cloudflare_ranges_conf"
    fi
    local rc=0
    PATH="$d/bin:$PATH" CLOUDFLARE_FILE_PATH=$d/http.d/cloudflare.conf NGINX_BIN=$d/nginx \
      NGINX_CONF=$d/nginx.conf SYSTEMCTL=$d/systemctl CF_IPS_URL=https://cf.example \
      bash "$CF" >/dev/null 2>"$d/err" || rc=$?
    printf 'rc=%s\n' "$rc"
    cat "$d/log" 2>/dev/null || true
  }
  out=$(cf_run 15 7 0 1)
  d=$TMP/cf-15-7-0-1
  check "cloudflare.sh: a full list installs, passes nginx -t and reloads" \
    bash -c 'grep -qx rc=0 <<<"$1" && grep -q "^nginx -t" <<<"$1" && grep -q "systemctl reload nginx.service" <<<"$1"' _ "$out"
  check "cloudflare.sh: 15 IPv4 + 7 IPv6 ranges (CR stripped) and the CF header" \
    bash -c '[[ $(grep -c "^set_real_ip_from" "$1") -eq 22 ]] && ! grep -q $'"'"'\r'"'"' "$1" && grep -qx "real_ip_header CF-Connecting-IP;" "$1"' _ "$d/http.d/cloudflare.conf"
  check "cloudflare.sh: no temporary or backup file is left in http.d" \
    bash -c '[[ $(ls -A "$1" | wc -l) -eq 2 ]]' _ "$d/http.d"
  check "cloudflare.sh: cloudflare_ranges_conf has the 22 ranges and no header directive" \
    bash -c '[[ $(grep -c "^set_real_ip_from" "$1") -eq 22 ]] && ! grep -q "^real_ip_header" "$1" && [[ $(stat -c %a "$1") == 644 ]]' _ "$d/http.d/cloudflare_ranges_conf"
  check "cloudflare.sh: the ranges file is not loaded by the http.d/*.conf glob" \
    bash -c '[[ $1 != *.conf ]]' _ "$d/http.d/cloudflare_ranges_conf"
  cf_same_text() { cmp -s "$1" <(cf_ranges_file_text "$2"); }
  check "cloudflare.sh: the --optimize tuner derives the same ranges file byte for byte" \
    cf_same_text "$d/http.d/cloudflare_ranges_conf" "$d/http.d/cloudflare.conf"
  out=$(cf_run 3 7 0 1)
  check "cloudflare.sh: a truncated IPv4 list (3 < 10) changes nothing" \
    bash -c 'grep -qx rc=1 <<<"$1" && grep -qx OLD "$2" && ! grep -q "systemctl reload" <<<"$1"' _ "$out" "$TMP/cf-3-7-0-1/http.d/cloudflare.conf"
  out=$(cf_run 15 2 0 1)
  check "cloudflare.sh: a truncated IPv6 list (2 < 5) changes nothing" \
    bash -c 'grep -qx rc=1 <<<"$1" && grep -qx OLD "$2"' _ "$out" "$TMP/cf-15-2-0-1/http.d/cloudflare.conf"
  check "cloudflare.sh: a truncated IPv4 list leaves the ranges file alone too" \
    bash -c 'grep -qx OLDRANGES "$1" && [[ $(ls -A "${1%/*}" | wc -l) -eq 2 ]]' _ "$TMP/cf-3-7-0-1/http.d/cloudflare_ranges_conf"
  # 1.7.30: one implausibly wide range refuses the whole list.
  cf_wide() { # v4-line v6-line -> 0 when refused and nothing changed
    local o
    o=$(CF_EXTRA4=$1 CF_EXTRA6=$2 cf_run 15 7 0 1)
    grep -qx rc=1 <<<"$o" && grep -qx OLD "$TMP/cf-15-7-0-1/http.d/cloudflare.conf" \
      && grep -qx OLDRANGES "$TMP/cf-15-7-0-1/http.d/cloudflare_ranges_conf" && ! grep -q "systemctl reload" <<<"$o"
  }
  check "cloudflare.sh: 0.0.0.0/0 in the list changes nothing" cf_wide 0.0.0.0/0 ""
  check "cloudflare.sh: a /8, a /33, ::/0 and a /16 IPv6 range are refused too" \
    eval 'cf_wide 198.51.100.0/8 "" && cf_wide 198.51.100.0/33 "" && cf_wide "" ::/0 && cf_wide "" 2001::/16'
  out=$(CF_EXTRA4=198.51.100.0/12 CF_EXTRA6=2001:db8::/29 cf_run 15 7 0 1)
  check "cloudflare.sh: the widest ranges Cloudflare announces (/12, /29) are accepted" grep -qx rc=0 <<<"$out"
  out=$(cf_run 15 7 1 1)
  check "cloudflare.sh: nginx -t failure restores the previous file, no reload" \
    bash -c 'grep -qx rc=1 <<<"$1" && grep -qx OLD "$2" && ! grep -q "systemctl reload" <<<"$1"' _ "$out" "$TMP/cf-15-7-1-1/http.d/cloudflare.conf"
  check "cloudflare.sh: nginx -t failure restores the previous ranges file" \
    bash -c 'grep -qx OLDRANGES "$1" && [[ $(ls -A "${1%/*}" | wc -l) -eq 2 ]]' _ "$TMP/cf-15-7-1-1/http.d/cloudflare_ranges_conf"
  out=$(cf_run 15 7 1 0)
  check "cloudflare.sh: nginx -t failure on a first run leaves no file" \
    bash -c 'grep -qx rc=1 <<<"$1" && [[ ! -e $2 && ! -e ${2%/*}/cloudflare_ranges_conf ]]' _ "$out" "$TMP/cf-15-7-1-0/http.d/cloudflare.conf"
else
  printf 'SKIP  server-configs-nginx checks (no tree at %s; set NGINX_TREE)\n' "$SCN"
fi

# tools/diff_configs.sh compares only files the tree still ships (1.22.5
# deleted http.d/ppa_eilander_conf, http_trim_filter_conf, reverse_proxy_conf).
check "diff_configs.sh: no removed http.d perf files in the comparison list" \
  bash -c '! grep -qE "ppa_eilander|http_trim_filter|reverse_proxy_conf" "$1"' _ "$ROOT/tools/diff_configs.sh"

# ---------------------------------------------------------------------------
# Docs
# ---------------------------------------------------------------------------
check "README: CONFIG_REPO_REF defaults to the pinned commit (1.22.70)" \
  bash -c 'grep -q "git ref (default: the pinned commit)" "$1" && grep -q "Pinned trees (1.22.70)" "$1"' _ "$ROOT/README.md"
check "README: reserved ports include 9000" grep -q '3306, 6379, 8000, 8001, 9000, 9200, 9300' "$ROOT/README.md"
check "README: no HTTP/3, TCP 80/443 only" bash -c 'grep -q "No HTTP/3" "$1" && ! grep -q "443/udp is already open" "$1"' _ "$ROOT/README.md"
check "SECURITY-PERFORMANCE: no HTTP/3, UDP 443 closed" bash -c 'grep -q "no HTTP/3 since 1.22.47" "$1" && ! grep -q "HTTP/3 (on by default" "$1"' _ "$ROOT/SECURITY-PERFORMANCE.md"

# ---------------------------------------------------------------------------
# Compiled-in error page takeover (nginx_error_page_takeover, 1.22.45)
# ---------------------------------------------------------------------------
EP=$TMP/ep; mkdir -p "$EP/conf.d/templates"; : > "$EP/nginx.conf"
printf '#!/bin/sh\n# aria-label="Error page actions"\n' > "$TMP/ep-nginx-new"; chmod 755 "$TMP/ep-nginx-new"
printf '#!/bin/sh\n# stock pages\n' > "$TMP/ep-nginx-old"; chmod 755 "$TMP/ep-nginx-old"
ep_site() { cat > "$EP/conf.d/site.conf" <<'EOS'
server {
    listen 443 ssl;
    error_page 500 502 503 504 =503 /5xx.html;
    error_page 404 /404.html;
    error_page 403 /errors/denied.htm; # operator page
    location ^~ /images/ {
        error_page 404 /content/images/system/default/404.png;
    }
    error_page 404 = @backend;
    error_page 404 /index.php;
    error_page 404 =200 /empty.html;
    error_page 404 = /fallback.html;
    error_page 418 = @xf_guest_cache;
    error_page 429 /busy.html;
    error_page 404 418 /mixed.html;
    error_page 502 https://status.example.com/;
    error_page 404 /$host.html;
    error_page 401 /login.html; # keep
    #error_page 404 /old.html;
    error_page 503
        /split.html;
}
EOS
  printf 'server {\n    error_page 404 /x.html;\n}\n' > "$EP/conf.d/1.https.default.conf"
  printf 'server {\n    error_page 404 /x.html;\n}\n' > "$EP/conf.d/templates/t.conf"; }
ep_run() ( # binary nginx-t-status
  info() { printf 'OUT %s\n' "$*"; }
  systemctl() { printf 'SYSTEMCTL %s\n' "$*"; return 1; }
  EP_RC=$2
  nginx_test_tree() { return "$EP_RC"; }
  nginx_error_page_takeover info "$EP" "$1"
)
ep_site; ep_ino=$(stat -c %i "$EP/conf.d/site.conf"); ep_orig=$(cat "$EP/conf.d/site.conf")
ep_out=$(ep_run "$TMP/ep-nginx-old" 0)
check "error page takeover: nothing changes while the running binary has nginx's stock pages" \
  bash -c '[[ "$1" == "$2" && -z $3 ]]' _ "$ep_orig" "$(cat "$EP/conf.d/site.conf")" "$ep_out"
ep_out=$(ep_run "$TMP/ep-nginx-new" 0)
ep_body=$(cat "$EP/conf.d/site.conf")
ep_off() { grep -qxF -- "$2" <<<"$1"; }
check "error page takeover: cosmetic static pages for the seven codes are commented out (=503 override, .html/.htm/.png, location level)" \
  bash -c 'for l in "    # setup-error-page-off: error_page 500 502 503 504 =503 /5xx.html;" "    # setup-error-page-off: error_page 404 /404.html;" "    # setup-error-page-off: error_page 403 /errors/denied.htm; # operator page" "        # setup-error-page-off: error_page 404 /content/images/system/default/404.png;"; do grep -qxF -- "$l" <<<"$1" || exit 1; done' _ "$ep_body"
check "error page takeover: routing and other codes stay (@named, /index.php, =200, bare =, 418, 429, mixed codes, redirect URL, variables, # keep, split lines)" \
  bash -c '[[ $(grep -c "^ *error_page" <<<"$1") == 11 ]] && ! grep -q "setup-error-page-off: error_page \(404 =\|404 /index\|404 =200\|418\|429\|404 418\|502 https\|404 /\$host\|401\|503$\)" <<<"$1"' _ "$ep_body"
check "error page takeover: an already commented line is left as it was" ep_off "$ep_body" "    #error_page 404 /old.html;"
check "error page takeover: the file keeps its inode" test "$(stat -c %i "$EP/conf.d/site.conf")" = "$ep_ino"
check "error page takeover: each commented line is reported with file and line number" \
  bash -c '[[ $(grep -c "^OUT - nginx: conf.d/site.conf:[0-9]*: error_page .* commented out" <<<"$1") == 4 ]]' _ "$ep_out"
check "error page takeover: catch-all and templates are never edited" \
  bash -c '! grep -q setup-error-page-off "$1/conf.d/1.https.default.conf" "$1/conf.d/templates/t.conf"' _ "$EP"
ep_before=$(cat "$EP/conf.d/site.conf"); ep_out=$(ep_run "$TMP/ep-nginx-new" 0)
check "error page takeover: a second run changes and reports nothing" \
  bash -c '[[ "$1" == "$2" && -z $3 ]]' _ "$ep_before" "$(cat "$EP/conf.d/site.conf")" "$ep_out"
ep_site; ep_out=$(ep_run "$TMP/ep-nginx-new" 1)
check "error page takeover: nginx -t failing afterwards puts the vhost back and says so" \
  bash -c '[[ "$1" == "$2" ]] && grep -q "made nginx -t fail" <<<"$3"' _ "$ep_orig" "$(cat "$EP/conf.d/site.conf")" "$ep_out"
check "error page takeover: runs after the build in --optimize and in --nginx" \
  bash -c 'grep -A6 "nginx_build_ensure full optimize opt_report_live" "$1" | grep -q nginx_error_page_takeover && grep -q "^  nginx_error_page_takeover info /etc/nginx" "$2"' _ "$ROOT/lib/service-optimizers.sh" "$ROOT/lib/services.sh"
if [[ -d $SCN/conf.d/templates ]]; then
  check "error page takeover: no tree template keeps an active error_page line" \
    bash -c '! grep -rqE "^[[:space:]]*error_page[[:space:]]" "$1/conf.d/templates"' _ "$SCN"
fi


# ---------------------------------------------------------------------------
# 1.22.58 / tree 1.7.16: catch-all certificate name, private files in
# /etc/nginx, WordPress cache scope, SVG sandbox, Flarum login guard
# ---------------------------------------------------------------------------
dn_body=$(sed -n '/^deploy_nginx_tree()/,/^}/p' "$ROOT/lib/web.sh")
oc_body=$(sed -n '/^nginx_origin_cert_ensure()/,/^}/p' "$ROOT/lib/web.sh")
check "catch-all cert: generated as CN=origin, never the hostname" \
  bash -c 'grep -qF "self_signed_pair_write \"\$dir\" origin \"DNS:origin\"" <<<"$1" && ! grep -qF "hostname_fqdn" <<<"$1"' _ "$oc_body"
check "catch-all cert: deploy_nginx_tree makes it through nginx_origin_cert_ensure" \
  has "$dn_body" "nginx_origin_cert_ensure \"\$target/ssl/default\""

# 1.22.60: ECDSA P-256 origin certificate (forced, no RSA option).  Each
# run is a subshell so no variable leaks into the next case.
if command -v openssl >/dev/null 2>&1; then
  OC=$TMP/origin-cert
  oc_sum() { cat "$1/fullchain.pem" "$1/privkey.pem" | cksum; }
  oc_rsa() { # dir subject: a 2048-bit RSA self-signed pair, as before 1.22.60
    mkdir -p "$1"
    openssl req -x509 -nodes -newkey rsa:2048 -days 397 -subj "$2" \
      -keyout "$1/privkey.pem" -out "$1/fullchain.pem" >/dev/null 2>&1
    chmod 600 "$1/privkey.pem"
  }

  ( unset SETUP_ORIGIN_CERT_KEY ORIGIN_CERT_KEY; nginx_origin_cert_ensure "$OC/new" ) >/dev/null 2>&1
  check "origin cert: a new certificate has an EC key by default" \
    test "$(cert_key_type "$OC/new/fullchain.pem")" = ec
  oc_text=$(openssl pkey -in "$OC/new/privkey.pem" -noout -text 2>/dev/null || true)
  check "origin cert: the new key is P-256" has "$oc_text" prime256v1
  oc_text=$(openssl x509 -in "$OC/new/fullchain.pem" -noout -text 2>/dev/null || true)
  check "origin cert: signed with SHA-256" has "$oc_text" ecdsa-with-SHA256
  check "origin cert: the new certificate is CN=origin" \
    has "$(openssl x509 -noout -subject -in "$OC/new/fullchain.pem" 2>/dev/null || true)" "CN=origin"
  check "origin cert: key mode 600, certificate 644" \
    test "$(stat -c %a "$OC/new/privkey.pem"):$(stat -c %a "$OC/new/fullchain.pem")" = 600:644
  check "origin cert: no .new leftovers" \
    test ! -e "$OC/new/privkey.pem.new" -a ! -e "$OC/new/fullchain.pem.new"
  oc_before=$(oc_sum "$OC/new")
  ( unset SETUP_ORIGIN_CERT_KEY ORIGIN_CERT_KEY; nginx_origin_cert_ensure "$OC/new" ) >/dev/null 2>&1
  check "origin cert: an EC certificate is kept on the next run" \
    test "$(oc_sum "$OC/new")" = "$oc_before"

  # Operator certificates are never touched: another name, or CN=origin
  # issued by a CA rather than self-signed.
  oc_rsa "$OC/operator" "/CN=site-a.example"
  oc_before=$(oc_sum "$OC/operator")
  ( unset SETUP_ORIGIN_CERT_KEY ORIGIN_CERT_KEY; nginx_origin_cert_ensure "$OC/operator" ) >/dev/null 2>&1
  check "origin cert: an operator RSA certificate with another name is untouched" \
    test "$(oc_sum "$OC/operator")" = "$oc_before"
  oc_rsa "$OC/ca" "/CN=Example Test CA"
  mkdir -p "$OC/casigned"
  openssl req -new -nodes -newkey rsa:2048 -subj "/CN=origin" \
    -keyout "$OC/casigned/privkey.pem" -out "$OC/casigned/req.csr" >/dev/null 2>&1
  openssl x509 -req -days 2 -in "$OC/casigned/req.csr" \
    -CA "$OC/ca/fullchain.pem" -CAkey "$OC/ca/privkey.pem" -set_serial 1 \
    -out "$OC/casigned/fullchain.pem" >/dev/null 2>&1
  oc_before=$(oc_sum "$OC/casigned")
  ( unset SETUP_ORIGIN_CERT_KEY ORIGIN_CERT_KEY; nginx_origin_cert_ensure "$OC/casigned" ) >/dev/null 2>&1
  check "origin cert: a CA-issued CN=origin RSA certificate is untouched" \
    test "$(oc_sum "$OC/casigned")" = "$oc_before"

  # Forced ECDSA (1.22.60, operator decision): no RSA option is read.
  ( ORIGIN_CERT_KEY=rsa SETUP_ORIGIN_CERT_KEY=rsa nginx_origin_cert_ensure "$OC/forced" ) >/dev/null 2>&1
  check "origin cert: an old ORIGIN_CERT_KEY=rsa is ignored (always P-256)" \
    test "$(cert_key_type "$OC/forced/fullchain.pem")" = ec
  check "origin cert: origin_cert_key_type is ec whatever the environment says" \
    test "$(ORIGIN_CERT_KEY=rsa SETUP_ORIGIN_CERT_KEY=rsa origin_cert_key_type)" = ec

  DC=$TMP/domain-certs
  mkdir -p "$DC/new"
  ( self_signed_pair_write "$DC/new" site-e.example "DNS:site-e.example,DNS:www.site-e.example" ) >/dev/null 2>&1
  check "domain certs: self_signed_pair_write makes a P-256 pair (create_domains' path)" \
    bash -c '[[ $(openssl pkey -in "$1/privkey.pem" -noout -text 2>/dev/null) == *prime256v1* ]]' _ "$DC/new"
fi
check "no RSA certificate is generated anywhere (1.22.60)" \
  bash -c '! grep -rqE "newkey rsa|genrsa" "$1"/lib "$1"/setup.sh "$1"/tools' _ "$ROOT"
check "tree modes: the 644 pass skips custom.d and private keys" \
  bash -c 'b=$(grep -B6 -- "-type f -exec chmod 644" <<<"$1"); grep -qF "\$target/custom.d\" -prune" <<<"$b" && grep -qF "*.key" <<<"$b" && grep -qF "*privkey*" <<<"$b"' _ "$dn_body"
if [[ -f $SCN/h5bp/php_wp.conf ]]; then
  check "WordPress: scripts other than index.php never use the guest cache" \
    perl -0ne 'exit(/^location ~ \[\^\/\]\\\.php\$ \{\n(?:[^}\n].*\n|\n)*?fastcgi_cache off;\n/m ? 0 : 1)' "$SCN/h5bp/php_wp.conf"
  check "WordPress: the front controller keeps the server-level cache" \
    perl -0ne 'exit(/^location = \/index\.php \{\n(?:[^}\n].*\n|\n)*?fastcgi_cache off/m ? 1 : 0)' "$SCN/h5bp/php_wp.conf"
  check "WordPress Anubis: only /index.php takes the cache lookup" \
    grep -qF '"0:/index.php" 1;' "$SCN/h5bp/anubis/available/http.conf"
  for dn_f in basic basic_headers basic_flarum basic_flarum_headers basic_xf basic_xf_headers; do
    check "SVG sandbox: h5bp/${dn_f}.conf sends the SVG-only CSP" \
      grep -q '^include h5bp/security/svg-sandbox.conf;' "$SCN/h5bp/${dn_f}.conf"
  done
  check "Flarum: a remember-me login response is never stored" \
    grep -qE '^fastcgi_no_cache .*\$flarum_upstream_login;' "$SCN/h5bp/php_flarum.conf"
  dn_re=$(sed -nE 's/^[[:space:]]*"~\*(.*flarum\[\._\]remember=.*)" 1;$/\1/p' "$SCN/http.d/fastcgi_cache_flarum.conf")
  check "Flarum: login map matches a remember cookie, not a deletion or a session" \
    perl -e 'my $r = qr/$ARGV[0]/i;
      exit 1 unless "flarum_remember=abc; Path=/; HttpOnly" =~ $r;
      exit 1 unless "flarum_session=x; path=/, flarum_remember=abc; path=/" =~ $r;
      exit 1 if "flarum_remember=; expires=Thu, 01 Jan 1970 00:00:00 GMT" =~ $r;
      exit 1 if "flarum_session=abc; path=/" =~ $r; exit 0' "$dn_re"
fi

# 1.22.60: a new --domain self-signed pair is written by self_signed_pair_write (P-256).
check "domain cert: create_domains writes its pair through self_signed_pair_write" \
  bash -c 'b=$(sed -n "/^create_domains() {/,/^}/p" "$1"); grep -qF "self_signed_pair_write \"\$certdir\" \"\$d\"" <<<"$b" && ! grep -qF "openssl req" <<<"$b"' _ "$ROOT/lib/services.sh"

# ---------------------------------------------------------------------------
# 1.22.61: a server-level set_real_ip_from replaced the http-level Cloudflare
# list; --optimize adds the ranges include where that is safe.
# ---------------------------------------------------------------------------
cfr=$TMP/cfr
mkdir -p "$cfr/http.d" "$cfr/conf.d"
{
  echo "# Generated by scripts/cloudflare.sh - do not edit by hand."
  echo
  for i in $(seq 1 15); do echo "set_real_ip_from 198.51.100.$i/32;"; done
  for i in $(seq 1 7); do printf 'set_real_ip_from 2001:db8:%x::/48;\n' "$i"; done
  echo
  echo "real_ip_header CF-Connecting-IP;"
} > "$cfr/http.d/cloudflare.conf"
# X-Forwarded-For, not recursive: nginx takes the entry Cloudflare appended.
cat > "$cfr/conf.d/xff.conf" <<'EOF'
server {
    listen 443 ssl;
    server_name site-a.example;
    include h5bp/tls/ssl_engine.conf;

    set_real_ip_from 192.0.2.10;
    set_real_ip_from 2001:db8::10;
    real_ip_header X-Forwarded-For;
    #if ($realip_remote_addr !~ "^192\.0\.2\.10$") { return 444; }

    location = /old { return 301 /new#frag; }
    location / { try_files $uri =404; }
}
EOF
# The live case: X-Forwarded-For with real_ip_recursive on.
cat > "$cfr/conf.d/xffrec.conf" <<'EOF'
server {
    listen 443 ssl;
    server_name site-g.example;
    set_real_ip_from 192.0.2.17;
    real_ip_header X-Forwarded-For;
    real_ip_recursive on;
}
EOF
cat > "$cfr/conf.d/xrealip.conf" <<'EOF'
server {
    listen 443 ssl;
    server_name site-b.example;
    set_real_ip_from 192.0.2.11;
    real_ip_header X-Real-IP;
}
EOF
cat > "$cfr/conf.d/gate.conf" <<'EOF'
server {
    listen 443 ssl;
    server_name site-c.example;
    set_real_ip_from 192.0.2.12;
    real_ip_header X-Forwarded-For;
    if ($realip_remote_addr != "192.0.2.12") { return 444; }
}
EOF
cat > "$cfr/conf.d/covered.conf" <<'EOF'
server {
    listen 443 ssl;
    server_name site-d.example;
    set_real_ip_from 192.0.2.13;
    set_real_ip_from 198.51.100.1/32;
    real_ip_header X-Forwarded-For;
}
EOF
cat > "$cfr/conf.d/two.conf" <<'EOF'
server {
    listen 80;
    server_name site-e.example;
    # set_real_ip_from 192.0.2.99;
    return 301 https://site-e.example$request_uri;
}

server {
	listen 443 ssl;
	server_name site-e.example;
	set_real_ip_from 192.0.2.14;
	location /x {
	    return 204;
	}
}

server {
    listen 443 ssl;
    server_name site-h.example;
    set_real_ip_from 192.0.2.18;
}
EOF
cat > "$cfr/conf.d/nested.conf" <<'EOF'
server {
    listen 443 ssl;
    server_name site-f.example;
    set_real_ip_from 192.0.2.15;
    location /api {
        set_real_ip_from 192.0.2.16;
    }
}
EOF
cat > "$cfr/conf.d/nesthdr.conf" <<'EOF'
server {
    listen 443 ssl;
    server_name site-i.example;
    set_real_ip_from 192.0.2.19;
    location /api/ { real_ip_header X-Real-IP; }
}
EOF
cat > "$cfr/conf.d/opinc.conf" <<'EOF'
server {
    listen 443 ssl;
    server_name site-j.example;
    include snippets/realip.conf;
    set_real_ip_from 192.0.2.20;
}
EOF
cat > "$cfr/conf.d/onlynested.conf" <<'EOF'
server {
    listen 443 ssl;
    server_name site-k.example;
    location / {
        set_real_ip_from 192.0.2.21;
    }
}
EOF
cat > "$cfr/conf.d/quoted.conf" <<'EOF'
server {
    listen 443 ssl;
    server_name site-l.example;
    add_header X-Note "a { b # c";
    set_real_ip_from 192.0.2.22;
}
server {
    listen 443 ssl;
    server_name site-m.example;
    set_real_ip_from 192.0.2.23;
}
EOF
cp -a "$cfr/conf.d" "$TMP/cfr-before"
cfr_tune() { TUNE_CHANGES=(); TUNE_DIRTY=0; tune_vhost_cloudflare_ranges "$1"; printf '%s\n' "${TUNE_CHANGES[@]}"; }
cfr_out=$(cfr_tune "$cfr")
cfr_inc='include http.d/cloudflare_ranges_conf;'
cfr_unchanged() { cmp -s "$cfr/conf.d/$1" "$TMP/cfr-before/$1"; }
cfr_after() { # file anchor-line: the include follows the anchor line, indent kept
  local next
  next=$(grep -A1 -F -- "$2" "$cfr/conf.d/$1" | sed -n 2p)
  [[ $next == "$3include http.d/cloudflare_ranges_conf;  # setup.sh: "* ]]
}
check "realip: the ranges file is derived from cloudflare.conf (22 ranges, no header, 644)" \
  bash -c '[[ $(grep -c "^set_real_ip_from" "$1") -eq 22 ]] && ! grep -q "^real_ip_header" "$1" && [[ $(stat -c %a "$1") == 644 ]]' _ "$cfr/http.d/cloudflare_ranges_conf"
check "realip: X-Forwarded-For (not recursive) gets the include after its last set_real_ip_from" \
  cfr_after xff.conf "set_real_ip_from 2001:db8::10;" "    "
check "realip: X-Forwarded-For vhost gets one include and keeps every other line (a '#' inside a token is no comment)" \
  bash -c '[[ $(grep -cF "$3" "$1") -eq 1 ]] && diff <(grep -vF "$3" "$1") "$2" >/dev/null' _ "$cfr/conf.d/xff.conf" "$TMP/cfr-before/xff.conf" "$cfr_inc"
check "realip: X-Forwarded-For with real_ip_recursive on is reported, file unchanged (Worker forgery)" \
  bash -c 'cmp -s "$1" "$2" && grep -q "xffrec.conf: server block 1 reads X-Forwarded-For with real_ip_recursive on" <<<"$3"' _ "$cfr/conf.d/xffrec.conf" "$TMP/cfr-before/xffrec.conf" "$cfr_out"
cp -a "$cfr" "$TMP/cfr-an"
cfr_an=$( ANUBIS=1; warn() { printf 'WARN %s\n' "$*"; }; cfr_tune "$TMP/cfr-an" )
check "realip: with the Anubis gate on the X-Forwarded-For + recursive block is a warning and a review line" \
  bash -c '[[ $1 == *"WARN xffrec.conf: server block 1 reads X-Forwarded-For"*"share one challenge)"* && $1 == *"(review: if the Anubis gate serves this vhost"* ]]' _ "$cfr_an"
check "realip: without the gate the same block stays a plain report line" \
  bash -c '[[ $1 != *"Anubis gate"* ]]' _ "$cfr_out"
check "realip: no real_ip_header (http-level CF-Connecting-IP) gets it, tab indent kept" \
  cfr_after two.conf "set_real_ip_from 192.0.2.14;" $'\t'
check "realip: the third block of the same file gets its own include" \
  cfr_after two.conf "set_real_ip_from 192.0.2.18;" "    "
check "realip: the port-80 block with only a commented set_real_ip_from is untouched" \
  bash -c '[[ $(grep -cF "$2" "$1") -eq 2 ]] && grep -q "^    # set_real_ip_from 192.0.2.99;$" "$1"' _ "$cfr/conf.d/two.conf" "$cfr_inc"
check "realip: an X-Real-IP vhost is not changed and is reported" \
  bash -c 'cmp -s "$1" "$2" && grep -q "xrealip.conf: server block 1 reads real_ip_header x-real-ip" <<<"$3"' _ "$cfr/conf.d/xrealip.conf" "$TMP/cfr-before/xrealip.conf" "$cfr_out"
check "realip: a vhost gating \$realip_remote_addr is not changed" cfr_unchanged gate.conf
check "realip: a vhost that lists a Cloudflare range itself is not changed" cfr_unchanged covered.conf
check "realip: a set_real_ip_from inside a location is reported, file unchanged" \
  bash -c 'cmp -s "$1" "$2" && grep -q "nested.conf: server block 1 has a set_real_ip_from below its own level" <<<"$3"' _ "$cfr/conf.d/nested.conf" "$TMP/cfr-before/nested.conf" "$cfr_out"
check "realip: a real_ip_header inside a location is reported, file unchanged" \
  bash -c 'cmp -s "$1" "$2" && grep -q "nesthdr.conf: server block 1 has a real_ip_header below its own level" <<<"$3"' _ "$cfr/conf.d/nesthdr.conf" "$TMP/cfr-before/nesthdr.conf" "$cfr_out"
check "realip: an include outside h5bp/ is reported, file unchanged" \
  bash -c 'cmp -s "$1" "$2" && grep -q "opinc.conf: server block 1 includes snippets/realip.conf" <<<"$3"' _ "$cfr/conf.d/opinc.conf" "$TMP/cfr-before/opinc.conf" "$cfr_out"
check "realip: a block whose only set_real_ip_from is in a location is reported" \
  bash -c 'cmp -s "$1" "$2" && grep -q "onlynested.conf: server block 1 has a set_real_ip_from below its own level" <<<"$3"' _ "$cfr/conf.d/onlynested.conf" "$TMP/cfr-before/onlynested.conf" "$cfr_out"
check "realip: braces and '#' inside quotes do not shift the blocks (both get the include)" \
  bash -c '[[ $(grep -cF "$2" "$1") -eq 2 ]]' _ "$cfr/conf.d/quoted.conf" "$cfr_inc"
check "realip: the changed vhosts are reported" \
  bash -c 'grep -q "^xff.conf: Cloudflare ranges added" <<<"$1" && grep -q "^two.conf: Cloudflare ranges added" <<<"$1"' _ "$cfr_out"
cp -a "$cfr/conf.d" "$TMP/cfr-after"
cfr_out2=$(cfr_tune "$cfr")
check "realip: a second run changes nothing" \
  bash -c 'diff -r "$1" "$2" >/dev/null && ! grep -q "ranges added\|cloudflare_ranges_conf: Cloudflare" <<<"$3"' _ "$TMP/cfr-after" "$cfr/conf.d" "$cfr_out2"
# An operator file that sets X-Real-IP at http level: a block without its own
# header reads that, so it is reported instead.
cfh=$TMP/cfh
mkdir -p "$cfh/http.d" "$cfh/conf.d"
cp "$cfr/http.d/cloudflare.conf" "$cfh/http.d/"
printf 'real_ip_header X-Real-IP;\n' > "$cfh/http.d/zz-operator.conf"
printf 'server {\n    listen 443 ssl;\n    set_real_ip_from 192.0.2.30;\n}\n' > "$cfh/conf.d/plain.conf"
cp "$cfh/conf.d/plain.conf" "$TMP/cfh-plain.conf"
cfh_out=$(cfr_tune "$cfh")
check "realip: an http-level X-Real-IP from an operator file is honoured (reported, unchanged)" \
  bash -c 'cmp -s "$1" "$2" && grep -q "plain.conf: server block 1 reads real_ip_header x-real-ip" <<<"$3"' _ "$cfh/conf.d/plain.conf" "$TMP/cfh-plain.conf" "$cfh_out"
# A cloudflare.conf that cloudflare.sh did not write (too few ranges): nothing.
cfs=$TMP/cfs
mkdir -p "$cfs/http.d" "$cfs/conf.d"
printf 'set_real_ip_from 198.51.100.1/32;\nreal_ip_header CF-Connecting-IP;\n' > "$cfs/http.d/cloudflare.conf"
cp "$TMP/cfr-before/xff.conf" "$cfs/conf.d/"
TUNE_CHANGES=(); tune_vhost_cloudflare_ranges "$cfs"
check "realip: a short cloudflare.conf writes no ranges file and changes no vhost" \
  bash -c '[[ ! -e $1/http.d/cloudflare_ranges_conf ]] && cmp -s "$1/conf.d/xff.conf" "$2"' _ "$cfs" "$TMP/cfr-before/xff.conf"
cfn=$TMP/cfn
mkdir -p "$cfn/conf.d"
cp "$TMP/cfr-before/xff.conf" "$cfn/conf.d/"
TUNE_CHANGES=(); tune_vhost_cloudflare_ranges "$cfn"
check "realip: no cloudflare.conf (no Cloudflare in front) changes nothing" \
  cmp -s "$cfn/conf.d/xff.conf" "$TMP/cfr-before/xff.conf"
check "realip: tune_nginx_configs runs the tuner" \
  bash -c 'sed -n "/^tune_nginx_configs() {/,/^}/p" "$1" | grep -qx "  tune_vhost_cloudflare_ranges \"\$target\""' _ "$ROOT/lib/web.sh"
if [[ -d $SCN/h5bp ]]; then
  check "realip: no h5bp/ file sets real-IP directives (the tuner trusts h5bp/ includes)" \
    bash -c '! grep -rqE "^[^#]*(real_ip_header|set_real_ip_from|real_ip_recursive)[[:space:]]" "$1/h5bp"' _ "$SCN"
fi
check "realip: the tuner and every awk in it run under mawk too" \
  bash -c 'command -v mawk >/dev/null || exit 0; d=$(mktemp -d); cp -a "$1" "$d/t"; rm -f "$d/t/http.d/cloudflare_ranges_conf"; cp -a "$2/." "$d/t/conf.d/"; mkdir -p "$d/bin"; ln -s "$(command -v mawk)" "$d/bin/awk"; PATH="$d/bin:$PATH" bash -c "source \"\$1\" >/dev/null 2>&1; TUNE_CHANGES=(); tune_vhost_cloudflare_ranges \"\$2\"" _ "$3" "$d/t"; diff -r "$d/t/conf.d" "$4" >/dev/null; rc=$?; rm -rf "$d"; exit $rc' _ "$cfr" "$TMP/cfr-before" "$ROOT/setup.sh" "$TMP/cfr-after"

# ---------------------------------------------------------------------------
# 1.22.102: --domain.  create_domains and its helpers run with their paths
# moved below $CD; mariadb, nginx and systemctl are stubs.
# ---------------------------------------------------------------------------
CD=$TMP/create-domains
cd_run() ( # DOMAIN... -> output, then rc=N
  eval "$(declare -f domain_render_vhost domain_name_taken create_domains \
    | sed -e "s#/etc/nginx#$CD/nginx#g" -e "s#/var/www#$CD/www#g" -e "s#\${LOG_ROOT}#$CD/log#g")"
  DOMAINS=("$@")
  NGINX_BIN=${CD_NGINX:-true}
  ensure_log_dirs() { :; }
  chown() { :; }
  systemctl() { printf 'SYSTEMCTL %s\n' "$*"; return "${CD_SYSTEMCTL_RC:-0}"; }
  domain_php_extensions() { :; }
  php_active_version() { :; }
  rc=0
  ( set -e; create_domains ) 2>&1 || rc=$?
  printf 'rc=%s\n' "$rc"
)
declare -A DOMAIN_APP=() DOMAIN_DB=() DOMAIN_DB_USER=() DOMAIN_DB_PASS=() DOMAIN_SQL=()
if [[ -f $SCN/conf.d/templates/example.com.conf ]] && command -v openssl >/dev/null 2>&1; then
  mkdir -p "$CD/nginx/conf.d" "$CD/log"
  cp -R "$SCN/conf.d/templates" "$CD/nginx/conf.d/"
  for cd_app in basic xf wordpress flarum pingvin chevereto polr lychee shlink sfs php node; do
    ( eval "$(declare -f domain_render_vhost | sed -e "s#/etc/nginx#$CD/nginx#g" -e "s#/var/www#$CD/www#g")"
      domain_render_vhost "$cd_app" site-a.example /x/ssl "$TMP/cd-$cd_app.conf" ) >/dev/null 2>&1 || true
    check "domain: the ${cd_app} vhost has one port-80 server block" \
      test "$(grep -cE '^[[:space:]]*listen[[:space:]]+80;' "$TMP/cd-$cd_app.conf" 2>/dev/null || true)" = 1
  done
  # A tree synced before the basic template had the redirect still gets it.
  cp "$CD/nginx/conf.d/templates/example.com.conf" "$TMP/cd-tpl"
  sed -i -E '/^[[:space:]]*listen[[:space:]]+(\[::\]:)?80;/d' "$CD/nginx/conf.d/templates/example.com.conf"
  ( eval "$(declare -f domain_render_vhost | sed "s#/etc/nginx#$CD/nginx#g")"
    domain_render_vhost basic site-a.example /x/ssl "$TMP/cd-old.conf" ) >/dev/null 2>&1 || true
  check "domain: a basic template without a port-80 listener still gets the redirect" \
    test "$(grep -cE '^[[:space:]]*listen[[:space:]]+80;' "$TMP/cd-old.conf")" = 1
  cp "$TMP/cd-tpl" "$CD/nginx/conf.d/templates/example.com.conf"

  out=$(cd_run site-a.example)
  check "domain: a new site is created" \
    bash -c '[[ $1 == *"rc=0" && -s $2/nginx/conf.d/site-a.example.conf ]]' _ "$out" "$CD"
  out=$(cd_run site-a.example)
  check "domain: the same command again keeps the vhost and is no conflict with itself" \
    bash -c '[[ $1 == *"keeping "*"rc=0" ]]' _ "$out"
  out=$(cd_run site-b.example www.site-a.example)
  check "domain: a www name an existing vhost serves is refused, with the name and the file" \
    bash -c '[[ $1 == *"/conf.d/site-a.example.conf already serves www.site-a.example"*"rc=1" ]]' _ "$out"
  check "domain: ... before any site of the command is created" \
    test ! -e "$CD/nginx/conf.d/site-b.example.conf" -a ! -e "$CD/www/site-b.example" -a ! -e "$CD/nginx/ssl/www.site-a.example"
  printf 'server {\n  listen 443 ssl;\n  # server_name commented.example;\n  server_name\n    "Other.Example"\n    .wild.example *.sub.example;\n}\n' \
    > "$CD/nginx/conf.d/operator.conf"
  for cd_n in other.example wild.example; do
    check "domain: ${cd_n} in an operator's vhost is refused" has "$(cd_run "$cd_n")" "operator.conf already serves ${cd_n}"
  done
  : > "$CD/nginx/conf.d/commented.example.conf"
  out=$(cd_run commented.example blog.site-a.example sub.example)
  check "domain: a commented name, a subdomain and a wildcard's parent are no conflict, an empty placeholder is filled" \
    bash -c '[[ $1 == *"rc=0" && -s $2/nginx/conf.d/commented.example.conf ]]' _ "$out" "$CD"

  # The account check runs before anything is created, for every domain.
  out=$( domain_db_account_check() { [[ $1 != site-d.example ]] || die "ACCOUNT REFUSED"; }
         cd_run site-c.example site-d.example )
  check "domain: an account refused for the second site stops before the first is created" \
    bash -c '[[ $1 == *"ACCOUNT REFUSED"*"rc=1" && ! -e $2/www/site-c.example && ! -e $2/nginx/conf.d/site-c.example.conf ]]' _ "$out" "$CD"

  # 1.22.106: a run that dies between writing a vhost and the reload leaves a
  # record, so the re-run (which keeps the vhost) or --optimize reloads once.
  cd_pend=$STATE_DIR/nginx-reload-pending
  check "domain: a finished run leaves no reload record" test ! -e "$cd_pend"
  lacks "$(cd_run site-a.example)" SYSTEMCTL && rc=0 || rc=1
  check "domain: a no-change re-run does not reload nginx" test "$rc" = 0
  out=$( domain_provision_database() { die "IMPORT FAILED"; }; cd_run site-e.example )
  check "domain: a run that dies after the vhost does not reload" \
    bash -c '[[ $1 == *"IMPORT FAILED"*"rc=1" && $1 != *SYSTEMCTL* && -s $2/nginx/conf.d/site-e.example.conf ]]' _ "$out" "$CD"
  out=$(CD_NGINX=false cd_run site-e.example)
  check "domain: a failing nginx -t keeps the re-run from reloading or restarting" \
    bash -c '[[ $1 == *"was not reloaded"*"rc=0" && $1 != *SYSTEMCTL* ]]' _ "$out"
  out=$(CD_SYSTEMCTL_RC=1 cd_run site-e.example)
  check "domain: a failed reload keeps the record" \
    bash -c '[[ $1 == *"Could not reload nginx"*"rc=0" && -e $2 ]]' _ "$out" "$cd_pend"
  out=$(cd_run site-e.example)
  check "domain: the corrected re-run keeps the vhost and reloads nginx" \
    bash -c '[[ $1 == *"keeping "*"SYSTEMCTL reload nginx"*"rc=0" ]]' _ "$out"
  out=$(cd_run site-e.example)
  check "domain: ... once: the run after it does not" bash -c '[[ $1 == *"rc=0" && $1 != *SYSTEMCTL* ]]' _ "$out"
  out=$(CD_NGINX=false cd_run site-f.example)
  check "domain: a rejected vhost, moved away, leaves no reload record" \
    bash -c '[[ $1 == *"nginx rejected"*"rc=1" && ! -e $2 ]]' _ "$out" "$cd_pend"
  out=$( ensure_state() { return 1; }; cd_run site-g.example )
  check "domain: a record that cannot be written only warns" \
    bash -c '[[ $1 == *"Could not write "*"SYSTEMCTL reload nginx"*"rc=0" ]]' _ "$out"

  on_run() ( # -> report lines and systemctl calls of optimize_nginx, tree unchanged
    opt_nginx_bin() { printf 'true'; }
    config_tree_digest() { printf 'same'; }
    for f in opt_backup sync_nginx_repo_configs nginx_apply_profile cloudflare_tls_migrate cloudflare_tls_finish \
             nginx_inert_cache_files nginx_build_ensure nginx_error_page_takeover anubis_apply; do
      eval "$f() { :; }"
    done
    opt_report() { printf '%s\n' "$*"; }
    systemctl() { [[ $1 == is-active ]] || printf 'SYSTEMCTL %s\n' "$*"; }
    optimize_nginx 2>&1
  )
  mkdir -p "$STATE_DIR"; : > "$cd_pend"
  out=$(on_run)
  check "optimize: a vhost an interrupted --domain run left is loaded" has "$out" "SYSTEMCTL reload nginx"
  out=$(on_run)
  check "optimize: ... once; an unchanged tree is not reloaded" \
    bash -c '[[ $1 == *"already optimized"* && $1 != *SYSTEMCTL* ]]' _ "$out"

  # X.509 limits a CN to 64 characters; the SAN holds the whole name.
  cd_l64=$(printf 'a%.0s' {1..49}).site-a.example
  cd_l65=a$cd_l64
  for cd_n in "$cd_l64" "$cd_l65"; do
    self_signed_pair_write "$CD/c${#cd_n}" "$cd_n" "DNS:${cd_n},DNS:www.${cd_n}" >/dev/null 2>&1 || true
  done
  check "domain cert: a 64-character name stays the CN" \
    bash -c '[[ ${#2} == 64 && $(openssl x509 -noout -subject -in "$1" 2>/dev/null) == *"$2" ]]' _ "$CD/c64/fullchain.pem" "$cd_l64"
  check "domain cert: a 65-character name gets CN=origin and is valid for the full name" \
    bash -c '[[ ${#2} == 65 && $(openssl x509 -noout -subject -in "$1" 2>/dev/null) == *origin ]] && openssl verify -CAfile "$1" -verify_hostname "$2" "$1" >/dev/null 2>&1' \
    _ "$CD/c65/fullchain.pem" "$cd_l65"
else
  printf 'SKIP  domain: no nginx tree with templates, or no openssl\n'
fi

printf '\nTOTAL pass=%d fail=%d\n' "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]]
