#!/usr/bin/env bash
# Unit tests for server-configs-nginx 1.7.28 (ubuntu-setup-script 1.22.73):
# every path the tree refuses answers 404 with `return 404`, never 403 from
# `deny all`.  nginx logs "access forbidden by rule" at error level for each
# `deny` hit, so scanner probes filled the error log; a `return 404` logs
# nothing and is still counted by the 404 limiter.  Method restrictions
# (limit_except ... { deny all; }) are not paths and keep their 403; the two
# Centrifugo locations answer 405 with `return` instead (1.7.38).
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

printf '\nTOTAL pass=%d fail=%d\n' "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]]
