#!/usr/bin/env bash
# Security probes for the three audit vhosts.  Every check names the rule it
# exercises and the code it must answer, so a regression in the nginx
# configuration (a deny rule that no longer wins against the PHP location, a
# cache key that accepts a forged header, an internal directory that becomes
# reachable) fails the run instead of quietly shipping.
#
# Usage: IP=<host address> bash security-probe.sh
# With the Anubis gate off: with it on, three XenForo checks from a
# non-loopback address meet the challenge (429) and fail.
# Read-only apart from the IPv6 /64 limiter probe, which (as root, when the
# vhosts run on this machine) adds and removes 2001:db8 addresses on lo.
set -u
IP=${IP:?set IP to the test host address}
WP=${WP_DOMAIN:-wp.test.local}
XF=${XF_DOMAIN:-xf.test.local}
CH=${CH_DOMAIN:-chev.test.local}
# APPS: the audit apps on this host (default all three).  A XenForo-only host
# runs APPS=xf: the WordPress and Chevereto sections are skipped and the
# host-level probes (methods, forwarded host, the IPv6 login limiter) target
# XenForo and its /login/login endpoint.
APPS=${APPS:-xf chev wp}
has() { [[ " $APPS " == *" $1 "* ]]; }
GEN=$WP; LOGIN_PATH=/wp-login.php; LOGIN_DATA='log=probe&pwd=probe'
if ! has wp; then GEN=$XF; LOGIN_PATH=/login/login; LOGIN_DATA='login=probe&password=probe'; fi
T=$(mktemp -d); P=0; F=0
ok()  { P=$((P+1)); printf 'PASS  %s\n' "$1"; }
bad() { F=$((F+1)); printf 'FAIL  %s   [%s]\n' "$1" "$2"; }
# probe NAME HOST PATH EXPECTED_CODES...
# PROBE_IP can override the address that is connected to, which changes the
# source address nginx sees (used for the loopback-only wp-cron rule).
# A 429 is the 403/404 limiter of nginx 1.7.9 (h5bp/errors/limit_req_errors.conf,
# 20 denials a minute per address after 10 since 1.7.13): the probe waits for
# the next token and asks again, so the code checked is the rule's, not the limiter's.
LIMITED=0
probe() {
  local name=$1 host=$2 path=$3; shift 3
  local code ip=${PROBE_IP:-$IP} _try
  for _try in 1 2 3 4; do
    code=$(curl -sk --max-time 20 --path-as-is --resolve "$host:443:$ip" \
             -o "$T/body" -D "$T/hdr" -w '%{http_code}' "https://$host$path")
    [[ $code == 429 ]] || break
    LIMITED=$((LIMITED + 1)); sleep 3.2
  done
  local c
  for c in "$@"; do
    if [[ $code == "$c" ]]; then ok "$name ($code)"; return 0; fi
  done
  bad "$name" "got $code want $*"
}
# The host's own non-loopback address, so a request does not arrive from
# 127.0.0.1 (curl against the LAN address of the same host sources it).
EXT_IP=${EXT_IP:-$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' || true)}
[[ -n $EXT_IP ]] || EXT_IP=$IP
# nginx tree 1.7.28: refused paths answer `return 404`, which logs nothing;
# `deny all` logged "access forbidden by rule" for every probe.  The error
# logs are measured around the path probes (as root on the host itself).
NGX_LOGS=${NGX_LOGS:-/var/www/logs/nginx}
forbidden_lines() { cat "$NGX_LOGS"/*error.log 2>/dev/null | grep -c 'access forbidden by rule' || true; }
FORBIDDEN_BEFORE=-1
[[ -r $NGX_LOGS && $EUID -eq 0 ]] && FORBIDDEN_BEFORE=$(forbidden_lines)
if has wp; then
echo "################ WordPress ($WP)"
# Hidden files, dumps and editor backup copies
probe "wp .env is hidden"                 "$WP" /.env 404
probe "wp .git/config is hidden"          "$WP" /.git/config 404
probe "wp wp-config.php is not served"    "$WP" /wp-config.php 404
probe "wp wp-config.php.bak is denied"    "$WP" /wp-config.php.bak 404
probe "wp wp-config.php~ is denied"       "$WP" /wp-config.php~ 404
probe "wp wp-config.php.swp is denied"    "$WP" /wp-config.php.swp 404
probe "wp root dump is denied"            "$WP" /backup.zip 404
probe "wp root sql dump is denied"        "$WP" /site.sql 404
# Compressed dumps below the root (1.21.66): only .sql/.sql.gz were denied at
# any depth, so /wp-content/x.sql.zip was served.  The deny location answers
# 404 whether or not the file exists (nginx tree 1.7.28: no 403 any more);
# the planted-file section below proves the rule with a file that exists.
probe "wp nested .sql.zip dump is denied"  "$WP" /wp-content/audit.sql.zip 404
probe "wp nested .sql.bz2 dump is denied"  "$WP" /wp-content/uploads/audit.sql.bz2 404
probe "wp nested .sql.zst dump is denied"  "$WP" /wp-content/audit.sql.zst 404
probe "wp uploads are not executable"     "$WP" /wp-content/uploads/audit.php 404
probe "wp uploads PHP suffix is denied"   "$WP" /wp-content/uploads/audit.php.jpg 404
probe "wp cache directory is not PHP"     "$WP" /wp-content/cache/audit.php 404
# 1.6.59: bundled libraries are never entry points (CVE-2017-9841, PHPUnit's
# eval-stdin.php shipped inside plugins).  The rule answers 404 whether or not
# the file exists; the old tree reached try_files and ran existing files.
probe "wp plugin vendor/ PHP is denied"  "$WP" /wp-content/plugins/audit/vendor/phpunit/phpunit/src/Util/PHP/eval-stdin.php 404
probe "wp theme node_modules/ PHP is denied" "$WP" /wp-content/themes/audit/node_modules/x/index.php 404
# WooCommerce/EDD paid files rely on an Apache .htaccess nginx never reads;
# they must be internal-only.  Needs a fixture (a missing file is 404 anyway).
WPROOT=/var/www/$WP/public
if [[ -w $WPROOT/wp-content/uploads ]]; then
  for d in woocommerce_uploads edd; do
    mkdir -p "$WPROOT/wp-content/uploads/$d"; echo paid > "$WPROOT/wp-content/uploads/$d/audit-paid.txt"
    probe "wp $d/ is internal-only" "$WP" "/wp-content/uploads/$d/audit-paid.txt" 404
    rm -f "$WPROOT/wp-content/uploads/$d/audit-paid.txt"; rmdir "$WPROOT/wp-content/uploads/$d" 2>/dev/null || true
  done
else
  printf 'SKIP  wp protected download folders (needs a writable local %s)\n' "$WPROOT"
fi
probe "wp debug.log is hidden"            "$WP" /wp-content/debug.log 404
probe "wp xmlrpc.php is denied"           "$WP" /xmlrpc.php 404
# WordPress's own scheduler posts to wp-cron.php from the loopback address,
# so the endpoint must answer the server itself and nothing else.
PROBE_IP=$EXT_IP probe "wp wp-cron.php is denied from the network" "$WP" /wp-cron.php 404
PROBE_IP=127.0.0.1 probe "wp wp-cron.php is reachable from loopback" "$WP" /wp-cron.php 200
probe "wp install.php is denied"          "$WP" /wp-admin/install.php 404
probe "wp setup-config.php is denied"     "$WP" /wp-admin/setup-config.php 404
probe "wp PATH_INFO is not executed"      "$WP" /index.php/foo 404
probe "wp dot segments are rejected"      "$WP" "/%2e%2e/%2e%2e/etc/passwd" 400 404
probe "wp encoded dot segment is rejected" "$WP" "/index.php/%2e%2e/wp-config.php" 400 404
probe "wp login page still works"         "$WP" /wp-login.php 200
probe "wp REST API is reachable"          "$WP" /wp-json/ 200
probe "wp admin-ajax works"                "$WP" /wp-admin/admin-ajax.php 200 400

fi
echo "################ XenForo ($XF)"
probe "xf internal_data is internal"      "$XF" /internal_data/attachments/1.data 404
probe "xf internal_data PHP is not run"   "$XF" /internal_data/audit.php 404
probe "xf nested .sql.xz dump is denied"   "$XF" /data/audit.sql.xz 404
probe "xf nested .sql.7z dump is denied"   "$XF" /styles/audit.sql.7z 404
# Archives at any depth (1.22.50): only the document root was covered, so
# /data/x.zip or /backups/x.tar.gz was served when the file existed.  The
# rule answers 404 whether or not the file exists (planted files below).
probe "xf nested zip is denied"           "$XF" /styles/audit.zip 404
probe "xf nested tar.gz is denied"        "$XF" /backups/audit.tar.gz 404
probe "xf nested 7z is denied"            "$XF" /data/audit.7z 404
probe "xf nested wpress is denied"        "$XF" /install/audit.wpress 404
probe "xf static JavaScript still served" "$XF" /js/xf/core-compiled.js 200
probe "xf src is internal"                "$XF" /src/config.php 404
probe "xf src PHP is not served"          "$XF" /src/XF.php 404
probe "xf library PHP is not served"      "$XF" /library/audit.php 404
probe "xf data PHP is not executed"       "$XF" /data/audit.php 404
probe "xf js PHP is not executed"         "$XF" /js/audit.php 404
probe "xf styles PHP is not executed"     "$XF" /styles/audit.php 404
# The upgrader is intentionally reachable (a site upgrade needs it); its
# login POST is throttled by limit_req_login, see http.d/limit_req.conf.
probe "xf upgrader redirects to its login" "$XF" /install/ 303 403 404
# 1.22.52 (nginx tree 1.7.11): another letter case of .php was sent as source
probe "xf .PHP (upper case) is denied"     "$XF" /audit.PHP 404
probe "xf .Php in data/ is not served"     "$XF" /data/audit.Php 404
# 1.22.57 (nginx tree 1.7.15): XenForo installed below the document root
# (/forum/) had its src/ and internal_data/ trees served as static files.
probe "xf src/ below the root is denied"            "$XF" /forum/src/vendor/composer/installed.json 404
probe "xf internal_data/ below the root is denied"  "$XF" /forum/internal_data/attachments/1.data 404
probe "xf a route named src is still a page"        "$XF" /forums/src/ 200 301 303 404
# ... and an SVG opened directly runs no script on the site's origin
probe "xf SVG asset is served"             "$XF" /styles/default/xenforo/xenforo-logo.svg 200
if grep -qiE '^content-security-policy:.*sandbox' "$T/hdr"; then ok "xf SVG carries the sandbox Content-Security-Policy"
else bad "xf SVG carries the sandbox Content-Security-Policy" "$(grep -i '^content-security-policy' "$T/hdr" | tr -d '\r')"; fi
probe "xf .git/config is hidden"          "$XF" /.git/config 404
probe "xf PATH_INFO is not executed"      "$XF" /index.php/foo 404
probe "xf dot segments are rejected"      "$XF" "/%2e%2e/%2e%2e/etc/passwd" 400 404
probe "xf encoded dot segment is rejected" "$XF" "/threads/%2e%2e/login" 400 404
probe "xf css.php works"                  "$XF" /css.php 200 400
probe "xf sitemap.xml redirects"          "$XF" /sitemap.xml 302

if has chev; then
echo "################ Chevereto ($CH)"
probe "chev app/env.php is denied"        "$CH" /app/env.php 404
probe "chev app PHP is not served"        "$CH" /app/audit.php 404
probe "chev vendor PHP is not served"     "$CH" /app/vendor/audit.php 404
probe "chev nested .sql.zip dump is denied" "$CH" /images/audit.sql.zip 404
probe "chev importing is denied"          "$CH" /importing/audit.php 404
probe "chev content PHP is not executed"  "$CH" /content/audit.php 404
probe "chev sdk PHP is not served"        "$CH" /sdk/audit.php 404
probe "chev .env is hidden"               "$CH" /.env 404
probe "chev .git/config is hidden"        "$CH" /.git/config 404
probe "chev PATH_INFO is not executed"    "$CH" /index.php/foo 404
probe "chev dot segments are rejected"    "$CH" "/%2e%2e/%2e%2e/etc/passwd" 400 404
probe "chev explore works"                "$CH" /explore 200

fi
echo "################ Refused files that exist (nginx tree 1.7.28)"
# A refused path answers 404 like a missing file, so the probes above cannot
# tell a rule from an absent file.  Here each file exists (planted in the
# local document root, then removed): 404 proves the rule, 200 means the
# file is served, and a PHP file must never run (its body would say RAN).
planted() { # name host docroot path
  local name=$1 host=$2 root=$3 path=$4 f code
  if [[ $EUID -ne 0 || ! -d $root ]]; then printf 'SKIP  %s (needs root and a local %s)\n' "$name" "$root"; return 0; fi
  f=$root$path
  if [[ -e $f ]]; then printf 'SKIP  %s (%s already exists)\n' "$name" "$f"; return 0; fi
  mkdir -p "${f%/*}"
  printf '<?php echo "RAN";\n' > "$f"
  probe "$name" "$host" "$path" 404
  if grep -q RAN "$T/body" 2>/dev/null; then bad "$name never runs PHP" "body said RAN"; fi
  rm -f "$f"
}
if has xf; then
  XFROOT=/var/www/$XF/public
  planted "xf existing nested zip is refused"      "$XF" "$XFROOT" /styles/audit-planted.zip
  planted "xf existing nested .sql.xz is refused"  "$XF" "$XFROOT" /data/audit-planted.sql.xz
  planted "xf existing dotfile is refused"         "$XF" "$XFROOT" /.audit-planted
  planted "xf existing .PHP copy is refused"       "$XF" "$XFROOT" /audit-planted.PHP
  planted "xf existing data/ PHP is not run"       "$XF" "$XFROOT" /data/audit-planted.php
  planted "xf existing src/ file below the root is refused" "$XF" "$XFROOT" /forum/src/XF/audit-planted.json
  rmdir "$XFROOT/forum/src/XF" "$XFROOT/forum/src" "$XFROOT/forum" 2>/dev/null || true
fi
if has wp; then
  WPPROOT=/var/www/$WP/public
  planted "wp existing nested .sql.zip is refused" "$WP" "$WPPROOT" /wp-content/audit-planted.sql.zip
  planted "wp existing uploads PHP is not run"     "$WP" "$WPPROOT" /wp-content/uploads/audit-planted.php
  planted "wp existing PHP backup copy is refused" "$WP" "$WPPROOT" /audit-planted.php.bak
fi
if has chev; then
  CHPROOT=/var/www/$CH/public
  planted "chev existing nested .sql.zip is refused" "$CH" "$CHPROOT" /images/audit-planted.sql.zip
  planted "chev existing dotfile is refused"         "$CH" "$CHPROOT" /.audit-planted
fi
if (( FORBIDDEN_BEFORE >= 0 )); then
  n=$(( $(forbidden_lines) - FORBIDDEN_BEFORE ))
  if (( n == 0 )); then ok "refused paths logged nothing (no new \"access forbidden by rule\" line)"
  else bad "refused paths logged nothing" "$n new \"access forbidden by rule\" lines in $NGX_LOGS"; fi
else
  printf 'SKIP  error-log check (needs root and a readable %s)\n' "$NGX_LOGS"
fi

echo "################ Request smuggling / cache-key forgery"
# An unknown Host must land on the default server (or be rejected), never on
# a managed vhost with attacker-controlled content.
code=$(curl -sk --max-time 20 -o /dev/null -w '%{http_code}' --resolve "evil.example:443:$IP" "https://evil.example/")
case $code in 000|404|421|444) ok "unknown Host is not served ($code)";; *) bad "unknown Host is not served" "got $code";; esac
# A valid SNI with a foreign Host (1.22.76): the certificate handshake of a
# managed site must not open its pages under another name, nor store one.
hostname_probe() { # [path] -> status; body in $T/body
  curl -sk --max-time 20 -o "$T/body" -w '%{http_code}' --resolve "$GEN:443:$IP" \
    -H 'Host: evil.example' "https://$GEN${1:-/}"
}
code=$(hostname_probe)
if [[ $code =~ ^(000|400|404|421|444)$ ]] && ! grep -q 'evil\.example' "$T/body" 2>/dev/null; then ok "a valid SNI with a foreign Host is not served ($code)"
else bad "a valid SNI with a foreign Host is not served" "got $code"; fi
mark="/?fh=$RANDOM$RANDOM"
hostname_probe "$mark" >/dev/null
curl -sk --max-time 20 -o "$T/body" --resolve "$GEN:443:$IP" "https://$GEN$mark"
if grep -q 'evil\.example' "$T/body"; then bad "a foreign Host leaves nothing in the site's cache" "evil.example in the page"
else ok "a foreign Host leaves nothing in the site's cache"; fi
# An absolute-form request target must not bypass the vhost router.
code=$(curl -sk --max-time 20 -o /dev/null -w '%{http_code}' --resolve "$GEN:443:$IP" \
         "https://$GEN/" -H 'X-Forwarded-Host: evil.example' -H 'X-Real-IP: 127.0.0.1')
if [[ $code == 200 ]]; then ok "X-Forwarded-Host does not change the vhost ($code)"
else bad "X-Forwarded-Host does not change the vhost" "got $code"; fi
# Client-address headers (nginx tree 1.7.12): a visitor that reaches the origin
# directly must not choose the CF-Connecting-IP PHP sees, nor send
# True-Client-IP, Client-IP or X-Cluster-Client-IP.  The fixture comes from
# seed-guest-cache-fixtures.sh; the request leaves from the host's own
# address, which is not a trusted forwarder (loopback is).
if has xf; then
  body=$(curl -sk --max-time 20 --resolve "$XF:443:$EXT_IP" "https://$XF/audit-client-ip.php" \
           -H 'CF-Connecting-IP: 203.0.113.66' -H 'True-Client-IP: 203.0.113.67' \
           -H 'Client-IP: 203.0.113.68' -H 'X-Cluster-Client-IP: 203.0.113.69' | tr -d '\r')
  if [[ $body != *REMOTE_ADDR=* ]]; then
    bad "client-address headers (fixture)" "audit-client-ip.php missing: run seed-guest-cache-fixtures.sh"
  else
    ra=$(sed -n 's/^REMOTE_ADDR=//p' <<<"$body")
    cf=$(sed -n 's/^HTTP_CF_CONNECTING_IP=//p' <<<"$body")
    if [[ -n $ra && $cf == "$ra" ]]; then ok "forged CF-Connecting-IP is replaced by the peer ($cf)"
    else bad "forged CF-Connecting-IP is replaced by the peer" "REMOTE_ADDR=$ra CF=$cf"; fi
    if [[ $body == *203.0.113.* ]]; then bad "True-Client-IP/Client-IP/X-Cluster-Client-IP are blanked" "$(grep 203.0.113 <<<"$body" | tr '\n' ' ')"
    else ok "True-Client-IP/Client-IP/X-Cluster-Client-IP are blanked"; fi
  fi
  # A trusted forwarder (loopback) keeps its header: the proxy-to-origin hop.
  body=$(curl -sk --max-time 20 --resolve "$XF:443:127.0.0.1" "https://$XF/audit-client-ip.php" \
           -H 'CF-Connecting-IP: 203.0.113.70' | tr -d '\r')
  if [[ $body == *HTTP_CF_CONNECTING_IP=203.0.113.70* ]]; then ok "a trusted forwarder's CF-Connecting-IP passes"
  else bad "a trusted forwarder's CF-Connecting-IP passes" "$(grep CF_CONNECTING <<<"$body")"; fi
fi
# Methods that must not be answered by a cache or a static handler.
code=$(curl -sk --max-time 20 -o /dev/null -w '%{http_code}' --resolve "$GEN:443:$IP" -X PUT "https://$GEN/")
case $code in 405|403|400|501) ok "PUT is rejected ($code)";; *) bad "PUT is rejected" "got $code";; esac
code=$(curl -sk --max-time 20 -o /dev/null -w '%{http_code}' --resolve "$GEN:443:$IP" -X TRACE "https://$GEN/")
case $code in 405|403|400|501) ok "TRACE is rejected ($code)";; *) bad "TRACE is rejected" "got $code";; esac
# A request with a body on GET must not poison the guest cache: the key is the
# validated host/URI, so a second request without the body sees the same page.
curl -sk --max-time 20 --resolve "$WP:443:$IP" -o /dev/null -D "$T/p1" "https://$WP/?audit=1"
curl -sk --max-time 20 --resolve "$WP:443:$IP" -o /dev/null -D "$T/p2" "https://$WP/?audit=1"
if grep -qi '^set-cookie:' "$T/p1" && grep -qi '^set-cookie:' "$T/p2"; then
  bad "wordpress does not replay a Set-Cookie from the cache" "both responses set a cookie"
else ok "wordpress does not replay a Set-Cookie from the cache"; fi

# Each security header exactly once.  The applications send some of these
# themselves (XenForo X-Content-Type-Options, WordPress X-Frame-Options and
# Referrer-Policy on wp-login.php and the REST API, Chevereto
# Permissions-Policy); the vhost hides the upstream copy so only its own
# `always` header remains.  Two copies were shipped up to 1.6.48.
once() {
  local host=$1 path=$2 dup
  curl -sk --max-time 20 --resolve "$host:443:$IP" -o /dev/null -D "$T/h" "https://$host$path"
  dup=$(tr -d '\r' < "$T/h" | cut -d: -f1 | tr '[:upper:]' '[:lower:]' \
        | grep -xE 'x-content-type-options|x-frame-options|referrer-policy|permissions-policy|strict-transport-security|content-security-policy' \
        | sort | uniq -d | tr '\n' ' ')
  if [[ -z $dup ]]; then ok "$host$path sends each security header once"
  else bad "$host$path sends each security header once" "duplicated: $dup"; fi
}
once "$XF" /
once "$XF" '/index.php?login/'
once "$XF" '/css.php?css=public:normalize.css'
once "$WP" /
once "$WP" /wp-login.php
once "$WP" /wp-json/
once "$CH" /explore
once "$CH" /login

# Passkeys: XenForo 2.3 login and two-step call navigator.credentials.get().
# `publickey-credentials-get=()` in Permissions-Policy denies WebAuthn to the
# page itself and the "Use passkey or security key" button silently does
# nothing (server-configs-nginx 1.6.35 to 1.6.48).
passkeys() {
  local host=$1 path=$2 pp
  pp=$(curl -sk --max-time 20 --resolve "$host:443:$IP" -o /dev/null -D - "https://$host$path" \
       | tr -d '\r' | sed -n 's/^[Pp]ermissions-[Pp]olicy: *//p')
  if [[ -z $pp || $pp == *'publickey-credentials-get=(self)'* || $pp == *'publickey-credentials-get=*'* ]] \
     && [[ $pp != *'publickey-credentials-get=()'* ]]; then
    ok "$host$path allows passkeys (WebAuthn get) for the site"
  else bad "$host$path allows passkeys (WebAuthn get) for the site" "${pp:-no header}"; fi
}
passkeys "$XF" /login/
passkeys "$WP" /wp-login.php
passkeys "$CH" /login

echo "################ Guest-cache guards after --optimize"
# A tracking-parameter URL is keyed on its clean URL, so it must never be
# stored (XenForo routes "index.php?utm_x=1&threads/..." to the home page);
# a percent-encoded route is never cached at all.  Before 1.21.58 every
# --optimize rewrote the XenForo bypass lines and dropped both guards.
# From loopback (1.22.57): these probes test the guest cache, not the client
# address, and loopback is exempt from the opt-in Anubis gate, whose
# challenge (no X-Cache-Status) let the "never stored" checks pass vacuously
# and failed the BYPASS ones once a probe run had spent the 4-a-minute budget.
cache_status() { # HOST PATH -> X-Cache-Status of one request
  curl -sk --max-time 20 --path-as-is --resolve "$1:443:127.0.0.1" -o /dev/null -D - "https://$1$2" \
    | tr -d '\r' | sed -n 's/^[Xx]-[Cc]ache-[Ss]tatus: *//p'
}
trk="/index.php?utm_source=probe$RANDOM&threads/x.1/"
s1=$(cache_status "$XF" "$trk"); s2=$(cache_status "$XF" "$trk"); s3=$(cache_status "$XF" "$trk")
if [[ "$s1$s2$s3" != *HIT* ]]; then ok "xf tracking-parameter URL is never stored ($s1/$s2/$s3)"
else bad "xf tracking-parameter URL is never stored" "$s1/$s2/$s3"; fi
enc="/%77hats-new/?probe=$RANDOM"
s1=$(cache_status "$XF" "$enc"); s2=$(cache_status "$XF" "$enc")
if [[ $s1 == BYPASS && $s2 == BYPASS ]]; then ok "xf percent-encoded route bypasses the guest cache"
else bad "xf percent-encoded route bypasses the guest cache" "$s1/$s2"; fi
# 1.22.47: a route encoded in the query string (XenForo's default URL style,
# /index.php?%6cogin/ is the login page) is never stored either; before, only
# "?login" was known and the guest login page was cached under that URL.
qenc="/index.php?%6cogin/&probe=$RANDOM"
s1=$(cache_status "$XF" "$qenc"); s2=$(cache_status "$XF" "$qenc"); s3=$(cache_status "$XF" "$qenc")
if [[ "$s1$s2$s3" != *HIT* && "$s1$s2$s3" != *MISS* ]]; then ok "xf query-string encoded route is never cached ($s1/$s2/$s3)"
else bad "xf query-string encoded route is never cached" "$s1/$s2/$s3"; fi
# 1.22.76: _xfRoute overrides XenForo's route, so a page asked for with it is
# another page than its URL says: never stored, in any position or case.
for r in "/?_xfRoute=login/&probe=$RANDOM" "/index.php?threads/x.1/&_xfRoute=login/&probe=$RANDOM" "/whats-new/?probe=$RANDOM&_xfRoute=misc/style"; do
  s1=$(cache_status "$XF" "$r"); s2=$(cache_status "$XF" "$r"); s3=$(cache_status "$XF" "$r")
  if [[ $s1$s2$s3 == BYPASSBYPASSBYPASS ]]; then ok "xf ${r%%probe=*}... is never cached"
  else bad "xf ${r%%probe=*}... is never cached" "$s1/$s2/$s3"; fi
done
# ... and an encoded request is rendered on the uncached path, which keeps
# XenForo's Set-Cookie (the guest-cache location hides it).
sc=$(curl -sk --max-time 20 --path-as-is --resolve "$XF:443:127.0.0.1" -o /dev/null -D - "https://$XF/%77hats-new/?probe=$RANDOM" | tr -d '\r' | grep -ci '^set-cookie: [^=]*csrf=')
if (( sc >= 1 )); then ok "xf percent-encoded route keeps XenForo's CSRF cookie (uncached path)"
else bad "xf percent-encoded route keeps XenForo's CSRF cookie (uncached path)" "no csrf Set-Cookie"; fi

echo "################ Credential limiter per IPv6 /64 (1.21.67)"
# Keyed on the full 16-byte address, one /64 rotated through 2^64 buckets of
# 20 attempts a minute.  Documentation-prefix addresses on lo (destination
# and sources), so the probe needs no public IPv6 and nothing leaves the host;
# root only, removed afterwards.  40 login POSTs, each from another address
# of the same /64: the limiter (burst 10) must answer 429 well before the end.
# The probe adds addresses on this machine's lo, so it only means something
# when the vhosts under test run here (IP is a local address).
if [[ $EUID -eq 0 ]] && command -v ip >/dev/null 2>&1 \
   && ip -o addr show 2>/dev/null | grep -qwF -- "$IP"; then
  V6NET=2001:db8:6464:$(printf %x $((RANDOM % 65536)))
  V6DST=2001:db8:6465::1
  ip -6 addr add "$V6DST/128" dev lo nodad 2>/dev/null || true
  for i in $(seq 1 40); do ip -6 addr add "$V6NET::$i/128" dev lo nodad 2>/dev/null || true; done
  first429=0
  for i in $(seq 1 40); do
    code=$(curl -sk -6 --max-time 10 --interface "$V6NET::$i" --resolve "$GEN:443:[$V6DST]" \
             -o /dev/null -w '%{http_code}' -X POST --data "$LOGIN_DATA" "https://$GEN$LOGIN_PATH" || true)
    if [[ $code == 429 ]]; then first429=$i; break; fi
    [[ $code == 000 ]] && { bad "one IPv6 /64 shares a login bucket" "address $V6NET::$i could not connect"; first429=-1; break; }
  done
  for i in $(seq 1 40); do ip -6 addr del "$V6NET::$i/128" dev lo 2>/dev/null || true; done
  ip -6 addr del "$V6DST/128" dev lo 2>/dev/null || true
  if (( first429 < 0 )); then :
  elif (( first429 > 0 && first429 <= 25 )); then ok "one IPv6 /64 shares a login bucket (429 at attempt $first429)"
  else bad "one IPv6 /64 shares a login bucket" "no 429 in 40 attempts from one /64"; fi
else
  printf 'SKIP  IPv6 /64 login bucket (needs root and iproute2)\n'
fi

# 403 / 404 limiter (nginx tree 1.7.9): from the host's network address a
# run of denied or missing paths turns into 429 once the burst is spent
# (10 each since nginx tree 1.7.13); loopback is exempt.  A missing .php file
# is the 404 nginx itself answers (try_files $uri =404) on WordPress and XenForo alike;
# a pretty URL would reach PHP, whose own 404 page is not limited.
burst_first429() { # ip host path count -> attempt of the first 429 (0: none)
  local i code
  for (( i = 1; i <= $4; i++ )); do
    code=$(curl -sk --max-time 10 --path-as-is --resolve "$2:443:$1" -o /dev/null -w '%{http_code}' "https://$2$3?n=$i" || true)
    [[ $code == 429 ]] && { printf '%s' "$i"; return 0; }
  done
  printf 0
}
LGEN=$GEN
# The probes above spent this address's buckets: 60 s refills both.
sleep 61
# Refused paths answer 404 since nginx tree 1.7.28 and spend the 404 bucket,
# so the missing-file run waits for it to refill.
n=$(burst_first429 "$EXT_IP" "$LGEN" /.git/config 60)
if (( n > 8 && n <= 20 )); then ok "refused paths (404) are rate-limited per address (429 at attempt $n)"
else bad "refused paths (404) are rate-limited per address" "first 429 at attempt $n of 60 (want 9-20)"; fi
sleep 61
n=$(burst_first429 "$EXT_IP" "$LGEN" /audit-missing.php 60)
if (( n > 8 && n <= 20 )); then ok "404 answers are rate-limited per address (429 at attempt $n)"
else bad "404 answers are rate-limited per address" "first 429 at attempt $n of 60 (want 9-20)"; fi
n=$(burst_first429 127.0.0.1 "$LGEN" /.git/config 60)
if (( n == 0 )); then ok "loopback is exempt from the 403/404 limiter (60 denials, no 429)"
else bad "loopback is exempt from the 403/404 limiter" "429 at attempt $n"; fi
if has xf; then
  # 1.22.57 (nginx tree 1.7.15): XenForo searches sent as a GET
  # (/search/search?keywords=...) are limited like the POST form, 20 a
  # minute per address after a burst of 10; loopback is exempt.
  n=$(burst_first429 "$EXT_IP" "$XF" "/search/search?keywords=probe&t=post" 40)
  if (( n > 8 && n <= 20 )); then ok "xf GET searches are rate-limited per address (429 at attempt $n)"
  else bad "xf GET searches are rate-limited per address" "first 429 at attempt $n of 40 (want 9-20)"; fi
  # 1.22.76 (nginx tree 1.7.30): the same search in XenForo's other URL forms
  # draws on the same, now empty, bucket; other pages do not.
  for p in '/index.php?search/search&keywords=probe' '/?search/search&keywords=probe' '/?_xfRoute=search/search&keywords=probe' \
           '/whats-new/?x=1&%5FxfRoute=search%2Fsearch&keywords=probe' '/%73earch/search?keywords=probe' '/search/member?user_id=1'; do
    c=
    for _ in 1 2 3; do
      c=$(curl -sk --max-time 10 --path-as-is --resolve "$XF:443:$EXT_IP" -o /dev/null -w '%{http_code}' "https://$XF$p")
      [[ $c == 429 ]] && break
    done
    if [[ $c == 429 ]]; then ok "xf $p shares the search limit"; else bad "xf $p shares the search limit" "got $c"; fi
  done
  c=$(curl -sk --max-time 10 --resolve "$XF:443:$EXT_IP" -o /dev/null -w '%{http_code}' "https://$XF/whats-new/posts/?x=$RANDOM")
  if [[ $c != 429 ]]; then ok "xf other pages stay reachable over the search limit ($c)"; else bad "xf other pages stay reachable over the search limit" "$c"; fi
  n=$(burst_first429 127.0.0.1 "$XF" "/search/search?keywords=probe&t=post" 30)
  if (( n == 0 )); then ok "loopback is exempt from the search limiter (30 searches, no 429)"
  else bad "loopback is exempt from the search limiter" "429 at attempt $n"; fi
fi
printf 'INFO  probes that waited for the 403/404 limiter: %s\n' "$LIMITED"

echo
echo "TOTAL pass=$P fail=$F"
rm -rf "$T"
[[ $F -eq 0 ]]
