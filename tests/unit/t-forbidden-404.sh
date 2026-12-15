#!/usr/bin/env bash
# Unit tests for server-configs-nginx 1.7.28 (ubuntu-setup-script 1.22.73):
# every path the tree refuses answers 404 with `return 404`, never 403 from
# `deny all`.  nginx logs "access forbidden by rule" at error level for each
# `deny` hit, so scanner probes filled the error log; a `return 404` logs
# nothing and is still counted by the 404 limiter.  Method restrictions
# (limit_except ... { deny all; }) are not paths and keep their 403.
# No root, no services and no system changes are required.
# Usage: bash tests/unit/t-forbidden-404.sh   (NGINX_TREE: server-configs-nginx
# checkout; default ./server-configs-nginx (CI) or ../server-configs-nginx;
# skipped without one)
set -Eeuo pipefail
# tests/test-tuning.sh sources unit files after setup.sh; run fresh instead.
if [[ -n ${SCRIPT_VERSION:-} ]]; then
  exec bash "${BASH_SOURCE[0]}"
fi

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
if [[ -n ${NGINX_TREE:-} ]]; then SCN=$NGINX_TREE
elif [[ -d $ROOT/server-configs-nginx/h5bp ]]; then SCN=$ROOT/server-configs-nginx
else SCN=$ROOT/../server-configs-nginx; fi
PASS=0
FAIL=0

t_pass() { PASS=$((PASS + 1)); printf 'PASS  %s\n' "$*"; }
t_fail() {
  FAIL=$((FAIL + 1))
  printf 'FAIL  %s\n' "$*"
  printf '::error file=tests/unit/t-forbidden-404.sh,title=Forbidden-404 test failed::%s\n' "$*"
}
check() {
  local desc=$1
  shift
  if "$@"; then t_pass "$desc"; else t_fail "$desc"; fi
}

if [[ ! -d $SCN/h5bp ]]; then
  printf 'SKIP  no server-configs-nginx tree at %s (set NGINX_TREE)\n' "$SCN"
  printf '\nTOTAL pass=%d fail=%d\n' "$PASS" "$FAIL"
  exit 0
fi

L=$SCN/h5bp/location

# Statements outside comments: `deny all;` anywhere except inside a
# limit_except block (a refused method, not a refused path).
path_denies() { # file...
  perl -ne 'next if /^\s*#/; s/limit_except\b[^{]*\{[^}]*\}//g; print "$ARGV:$.: $_" if /\bdeny\s+all\s*;/; close ARGV if eof' "$@"
}

check "no security_*.conf rule refuses a path with deny all" \
  bash -c "$(declare -f path_denies); [[ -z \$(path_denies \"\$1\"/security_*.conf) ]]" _ "$L"
check "no h5bp/ or conf.d/ file refuses a path with deny all (limit_except and the 403 limiter's own handler aside)" \
  bash -c "$(declare -f path_denies); out=\$(cd \"\$1\" && grep -rlE 'deny[[:space:]]+all' --include='*.conf' h5bp conf.d | grep -vx 'h5bp/errors/limit_req_errors.conf' | while read -r f; do path_denies \"\$f\"; done); [[ -z \$out ]] || { printf '%s\n' \"\$out\"; exit 1; }" _ "$SCN"
check "every security_*.conf location answers 404 (return 404, or internal)" \
  bash -c 'for f in "$1"/security_*.conf; do n=$(grep -c "^[[:space:]]*location " "$f"); r=$(grep -cE "^[[:space:]]*(return 404|internal);" "$f"); [[ $n -eq $r ]] || { echo "$f: $n locations, $r return 404"; exit 1; }; done' _ "$L"
check "the per-app combined rules no longer test a deny_nf capture (one answer for every tier)" \
  bash -c '! grep -qE "deny_nf|if \(" "$1"/security_xf.conf "$1"/security_wp.conf "$1"/security_chev.conf "$1"/security_flarum.conf' _ "$L"
check "no shipped file answers return 403" \
  bash -c '! grep -rqE "^[^#]*return[[:space:]]+403;" --include="*.conf" "$1/h5bp" "$1/conf.d"' _ "$SCN"
check "wp-cron.php: loopback only through the geo, others get 404" \
  bash -c 'b=$(sed -n "/^location = \/wp-cron.php {/,/^}/p" "$1"); [[ $b == *"if (\$login_req_whitelist = 0) { return 404; }"* && $b != *"deny all"* && $b != *"allow "* ]]' _ "$SCN/h5bp/php_wp.conf"
check "the geo wp-cron.php relies on still marks loopback" \
  bash -c 'b=$(sed -n "/^geo \$login_req_whitelist {/,/^}/p" "$1"); [[ $b == *"127.0.0.0/8 1;"* && $b == *"::1/128     1;"* ]]' _ "$SCN/http.d/limit_req.conf"
check "the 404 handler stays unlogged (log_not_found off) and limited" \
  bash -c 'b=$(sed -n "/^location @limit_req_404 {/,/^}/p" "$1"); [[ $b == *"limit_req zone=limit_req_404"* && $b == *"log_not_found off;"* ]] && grep -qx "error_page 404 = @limit_req_404;" "$1"' _ "$SCN/h5bp/errors/limit_req_errors.conf"

# The uploader accept-list rule (/threads/1/.aac,.png) was folded into the
# dotfile rule, which answers the same 404 now.
DOT=$(sed -n 's/^location ~\* \(\/\\\.(?!well-known\/)\) {$/\1/p' "$L/security_file_access.conf")
dot() { perl -e 'my ($r, $u) = @ARGV; exit(($u =~ /$r/i) ? 0 : 1)' "$DOT" "$1"; }
check "dotfile rule covers uploader accept-lists and keeps /.well-known/ open" \
  bash -c "$(declare -f dot); DOT=\$1; [[ -n \$DOT ]] && dot '/threads/123/.aac,.apng,.webp' && dot '/.env' && ! dot '/.well-known/acme-challenge/x'" _ "$DOT"

# The XenForo regex still covers what every tier covered.
XD=$(sed -n 's/^location ~\* "\(.*\)" {$/\1/p' "$L/security_xf.conf")
xd() { perl -e 'my ($r, $u) = @ARGV; exit(($u =~ /$r/i) ? 0 : 1)' "$XD" "$1"; }
check "security_xf: tiers 1-3 still match (data/x.php, .git, backup.zip, x.php/y, x.log) and pages do not" \
  bash -c "$(declare -f xd); XD=\$1; xd /data/x.php && xd /.git/config && xd /backup.zip && xd /x.php/y && xd /internal_data/a.data && xd /forum/x.log && ! xd /threads/a.1/ && ! xd /index.php && ! xd /sitemap.xml.gz" _ "$XD"

# tune_vhost_forbidden_404 (MIGRATION 1.22.73): existing PHP and Chevereto
# vhosts from the old templates.  Needs bash 4+ to source setup.sh.
if (( BASH_VERSINFO[0] >= 4 )); then
  TMP=$(mktemp -d /tmp/setup-test-f404.XXXXXX)
  trap 'rm -rf "$TMP"' EXIT
  export SETUP_TEST_SOURCE_ONLY=1 SETUP_STATE_DIR="$TMP/state"
  # shellcheck disable=SC1090,SC1091
  source "$ROOT/setup.sh"
  trap - ERR
  set +e
  V=$TMP/nginx
  mkdir -p "$V/conf.d"
  : > "$V/nginx.conf"
  # The exact lines the old templates wrote (server-configs-nginx 1.7.27).
  # shellcheck disable=SC2016
  {
    printf 'server {\n    server_name php.site-a.example;\n'
    printf '    location ~* (?:^|/)(?:uploads|sym|storage|dist|vendor)/.*\\.(?:php|phtml|phar)(?:/|$) { deny all; }\n'
    printf '    location ~* (?:^|/)(?:composer\\.(?:json|lock)|\\.env(?:\\..*)?)$ { deny all; }\n'
    printf '    location /admin/ { allow 192.0.2.10; deny all; }\n}\n'
  } > "$V/conf.d/php.conf"
  {
    printf 'server {\n    server_name chev.site-a.example;\n'
    printf '    # dotfiles, unknown types) falls through to `return 403`.  (?s): nginx\n'
    printf '    location ^~ /images/ {\n        location ~* "x" {\n        break;\n        }\n    return 403;\n    }\n'
    printf '    location /private/ { return 403; }\n}\n'
  } > "$V/conf.d/chev.conf"
  printf 'server {\n    server_name op.site-a.example;\n    location /x { deny all; }\n    return 403;\n}\n' > "$V/conf.d/op.conf"
  cp "$V/conf.d/op.conf" "$TMP/op.orig"
  cp "$V/conf.d/php.conf" "$TMP/php.orig"; cp "$V/conf.d/chev.conf" "$TMP/chev.orig"
  f404_run() ( # nginx -t result (0 = pass)
    tune_note() { printf 'NOTE %s\n' "$*"; }
    warn() { printf 'WARN %s\n' "$*"; }
    F_RC=${1:-0}
    nginx_test_tree() { return "$F_RC"; }
    tune_vhost_forbidden_404 "$V"
  )
  out=$(f404_run 1)
  check "vhost 404 rewrite: nginx -t failing puts every file back and warns" \
    bash -c 'cmp -s "$1/conf.d/php.conf" "$2/php.orig" && cmp -s "$1/conf.d/chev.conf" "$2/chev.orig" && [[ $3 == *WARN*"left unchanged"* ]]' _ "$V" "$TMP" "$out"
  out=$(f404_run 0)
  php=$(cat "$V/conf.d/php.conf"); chev=$(cat "$V/conf.d/chev.conf")
  check "vhost 404 rewrite: both PHP template locations answer return 404" \
    bash -c '[[ $(grep -c "{ return 404; }$" <<<"$1") -eq 2 ]]' _ "$php"
  check "vhost 404 rewrite: an operator allow/deny location in the same vhost stays" \
    bash -c 'grep -qxF "    location /admin/ { allow 192.0.2.10; deny all; }" <<<"$1"' _ "$php"
  check "vhost 404 rewrite: the Chevereto uploads fallback answers 404, its comment follows" \
    bash -c 'grep -qF "falls through to \`return 404\`" <<<"$1" && grep -qx "    return 404;" <<<"$1"' _ "$chev"
  check "vhost 404 rewrite: another return 403 in the Chevereto vhost stays" \
    bash -c 'grep -qxF "    location /private/ { return 403; }" <<<"$1"' _ "$chev"
  check "vhost 404 rewrite: a vhost without template lines is not touched" \
    cmp -s "$V/conf.d/op.conf" "$TMP/op.orig"
  check "vhost 404 rewrite: one note per rewritten vhost" \
    bash -c '[[ $(grep -c "^NOTE .*answer 404" <<<"$1") -eq 2 ]]' _ "$out"
  cp "$V/conf.d/php.conf" "$TMP/php.after"
  out=$(f404_run 0)
  check "vhost 404 rewrite: a second run changes nothing and says nothing" \
    bash -c 'cmp -s "$1/conf.d/php.conf" "$2/php.after" && [[ -z $3 ]]' _ "$V" "$TMP" "$out"
  check "vhost 404 rewrite: deploy_nginx_tree runs it after the CDN canonical rewrite" \
    bash -c 'b=$(sed -n "/^deploy_nginx_tree()/,/^}/p" "$1"); c=$(grep -n "tune_vhost_cdn_canonical \"\$target\"" <<<"$b" | cut -d: -f1); f=$(grep -n "tune_vhost_forbidden_404 \"\$target\"" <<<"$b" | cut -d: -f1); [[ -n $c && -n $f ]] && (( c < f ))' _ "$ROOT/lib/web.sh"
else
  printf 'SKIP  tune_vhost_forbidden_404 (bash %s; needs 4+)\n' "$BASH_VERSION"
fi

printf '\nTOTAL pass=%d fail=%d\n' "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]]
