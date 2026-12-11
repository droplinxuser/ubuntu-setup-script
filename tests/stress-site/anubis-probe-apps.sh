#!/usr/bin/env bash
# Probes for the Anubis gate on WordPress, Chevereto and generic PHP vhosts
# (server-configs-nginx 1.7.14; anubis-probe.sh covers XenForo).  Each check
# sources its requests from its own 2001:db8 /64 on lo, so every address
# starts without a pass cookie (1.22.63: the challenge on the first page):
#
#   static files never see the challenge;
#   the first uncached PHP page answers the challenge (429);
#   AJAX, form POSTs, API, feed, oEmbed and login routes are never
#   challenged (AJAX and POSTs are limited per address);
#   WordPress and Chevereto: a cache HIT is never challenged, a MISS is;
#   a solved challenge sets uss_pass-auth and the next pages pass; a forged
#   cookie gets the challenge;
#   a missing .php file meets only the 404 limiter;
#   generic PHP: a PATH_INFO URL (/index.php/x) reaches PHP once passed;
#   WordPress: wp-cron.php stays loopback-only, whatever the cookie;
#   Anubis down: the gate fails open, limited per address.
#
# The vhosts must serve a PHP front controller at / (any content), the
# file STATIC and, for WordPress, wp-login.php.
#
# Usage (as root on the host that serves the vhosts):
#   WP=wp.test.local CHEV=chev.test.local PHPD=php.test.local \
#     bash anubis-probe-apps.sh
# An empty WP=, CHEV= or PHPD= skips that application.  Adds and removes
# 2001:db8 addresses on lo.
set -u
WP=${WP-wp.test.local}; CHEV=${CHEV-chev.test.local}; PHPD=${PHPD-php.test.local}
STATIC=${STATIC:-/robots.txt}
NGINX=${NGINX:-nginx}
ANUBIS_UNIT=${ANUBIS_UNIT:-anubis}
(( EUID == 0 )) || { echo "run as root" >&2; exit 2; }
T=$(mktemp -d); P=0; F=0
ok()  { P=$((P+1)); printf 'PASS  %s\n' "$1"; }
bad() { F=$((F+1)); printf 'FAIL  %s   [%s]\n' "$1" "$2"; }

NET=2001:db8:$(printf %x $((RANDOM % 65536)))
DST=2001:db8:fffe::1
ADDRS=("$DST"); N=0
cleanup() {
  local a
  for a in "${ADDRS[@]}"; do ip -6 addr del "$a/128" dev lo 2>/dev/null || true; done
  [[ -n ${ANUBIS_STOPPED:-} ]] && systemctl start "$ANUBIS_STOPPED"
  rm -rf "$T"
}
trap cleanup EXIT
ip -6 addr add "$DST/128" dev lo nodad 2>/dev/null || true
# src: a fresh address in its own /64, in $SRC (not a subshell: the list
# of addresses must grow)
src() { N=$((N + 1)); SRC=$NET:$(printf %x "$N")::1; ip -6 addr add "$SRC/128" dev lo nodad 2>/dev/null || true; ADDRS+=("$SRC"); }
sleep 1

# req HOST SRC PATH [curl args...] -> status code; body in $T/body
# --compressed everywhere: like a browser.  Anubis denies 1 in 64 challenged
# clients that do not accept gzip (randomChance(64) in its RenderIndex), a
# 403 test flake; the guest cache key holds the encoding, so warm-ups must
# ask the same way as the checks.
req() {
  local h=$1 s=$2 p=$3; shift 3
  [[ $p == @BUST ]] && p="${BUST:-/}?probe=$RANDOM$RANDOM"
  curl -sk --compressed --max-time 20 --path-as-is --interface "$s" --resolve "$h:443:[$DST]" \
       -o "$T/body" -D "$T/hdr" -w '%{http_code}' "$@" "https://$h$p"
}
codes() {
  local h=$1 s=$2 n=$3 p=$4 i out=; shift 4
  for (( i = 0; i < n; i++ )); do out+="$(req "$h" "$s" "$p" "$@") "; done
  printf %s "${out% }"
}
is_challenge() { grep -q 'id="anubis_challenge"' "$T/body"; }
x_cache() { awk 'tolower($1) == "x-cache-status:" { gsub(/\r/, "", $2); print $2 }' "$T/hdr"; }
# expire MARK -> makes every guest-cache entry whose key holds MARK expired
# two minutes ago (rewrites valid_sec, offset 8 of the cache file header)
expire() {
  local f n=0
  while IFS= read -r f; do
    perl -e 'open my $h, "+<", $ARGV[0] or die; binmode $h; seek $h, 8, 0; print $h pack("q<", time - 120); close $h' "$f" && n=$((n + 1))
  done < <(grep -rlaF -- "KEY: " /home/nginx_cache /home/nginx_cache_chev 2>/dev/null | xargs -r grep -laF -- "$1")
  (( n > 0 ))
}
# solve HOST SRC -> prints the uss_pass-auth value for SRC's /64
solve() {
  local h=$1 s=$2 id rand diff nonce hash c redir=%2F
  rm -f "$T/jar"
  req "$h" "$s" "/.within.website/?redir=$redir" -c "$T/jar" -b "$T/jar" >/dev/null
  read -r id rand diff < <(perl -0ne 'm{id="anubis_challenge" type="application/json">(.*?)</script>}s or exit 1; $j=$1; ($i)=$j=~/"id":"([^"]+)"/; ($r)=$j=~/"randomData":"([^"]+)"/; ($d)=$j=~/"difficulty":(\d+)/; print "$i $r $d\n"' "$T/body") || return 1
  read -r nonce hash < <(perl -MDigest::SHA=sha256_hex -e '($r,$d)=@ARGV; $z="0"x$d; for($n=0;;$n++){ $h=sha256_hex($r.$n); if(substr($h,0,$d) eq $z){print "$n $h\n"; last} }' "$rand" "$diff")
  c=$(req "$h" "$s" "/.within.website/x/cmd/anubis/api/pass-challenge?id=$id&response=$hash&nonce=$nonce&redir=$redir&elapsedTime=900" -c "$T/jar" -b "$T/jar")
  [[ $c == 302 ]] || return 1
  awk '$6 == "uss_pass-auth" { print $7 }' "$T/jar"
}

"$NGINX" -T 2>/dev/null | grep -q '^location @anubis_gate_wp' \
  || { echo "the WordPress/Chevereto/PHP gate is not enabled in nginx"; exit 2; }

# probe_app LABEL HOST UNCACHED-ARGS... -- the checks every application shares
probe_app() {
  local label=$1 h=$2 s c pass; shift 2
  local -a U=("$@")
  echo "################ $label ($h)"
  src; s=$SRC; c=$(codes "$h" "$s" 12 "${PSTATIC:-$STATIC}")
  [[ $c != *429* && $c == 200* ]] && ok "$label: 12 static requests, none limited" || bad "$label: static requests limited" "$c"
  c=$(req "$h" "$s" / "${U[@]}")
  if [[ $c == 429 ]] && is_challenge; then ok "$label: the first uncached page answers the challenge (429)"; else bad "$label: first page" "got $c"; fi
  grep -qi '^cache-control:.*no-store' "$T/hdr" && ok "$label: the challenge is no-store" || bad "$label: challenge cache-control" "$(grep -i '^cache-control' "$T/hdr")"
  c=$(req "$h" "$s" "${PSTATIC:-$STATIC}"); [[ $c == 200 ]] && ok "$label: a challenged address still gets static files" || bad "$label: static file after the challenge" "$c"
  c=$(req "$h" "$s" / "${U[@]}" -H 'X-Requested-With: XMLHttpRequest'); [[ $c != 429 ]] && ok "$label: AJAX is not challenged ($c)" || bad "$label: AJAX challenged" "$c"
  c=$(req "$h" "$s" / "${U[@]}" -H 'X-Requested-With: XMLHttpRequest, x'); [[ $c == 429 ]] && is_challenge && ok "$label: a look-alike X-Requested-With is challenged" || bad "$label: look-alike header" "$c"
  c=$(req "$h" "$s" / "${U[@]}" -X POST -d a=b)
  if [[ $c != 429 ]] || ! is_challenge; then ok "$label: a form POST is not challenged ($c)"; else bad "$label: form POST challenged" "$c"; fi
  c=$(req "$h" "$s" / "${U[@]}" -X POST -d a=b -H 'Cookie: uss_pass-auth=eyJhbGciOiJFZERTQSJ9.e30.AAAA')
  [[ $c == 429 ]] && is_challenge && ok "$label: a form POST with a forged cookie gets the challenge" || bad "$label: forged-cookie POST" "got $c"

  src; s=$SRC; c=$(codes "$h" "$s" 8 /probe-missing.php)
  [[ $c == "$(printf '404 %.0s' {1..7})404" ]] && ok "$label: 8 missing .php requests answer 404, never challenged" || bad "$label: missing .php" "$c"

  src; s=$SRC; req "$h" "$s" / "${U[@]}" >/dev/null
  if pass=$(solve "$h" "$s") && [[ -n $pass ]]; then
    ok "$label: a solved challenge sets uss_pass-auth"
    c=$(codes "$h" "$s" 10 / "${U[@]}" -H "Cookie: uss_pass-auth=$pass")
    [[ $c != *429* ]] && ok "$label: 10 pages pass with the cookie" || bad "$label: pass holder limited" "$c"
    PASS_SRC=$s PASS_VAL=$pass
  else
    bad "$label: solving the challenge" "no pass cookie"; PASS_SRC='' PASS_VAL=''
  fi
  src; s=$SRC
  c=$(req "$h" "$s" / "${U[@]}" -H 'Cookie: uss_pass-auth=eyJhbGciOiJFZERTQSJ9.e30.AAAA')
  [[ $c == 429 ]] && is_challenge && ok "$label: a forged cookie gets the challenge at once" || bad "$label: forged cookie" "got $c"
  c=$(for i in 1 2 3 4 5 6 7 8; do curl -sk --compressed -o /dev/null -w '%{http_code} ' --resolve "$h:443:127.0.0.1" "${U[@]}" "https://$h/"; done)
  [[ $c != *429* ]] && ok "$label: loopback is never challenged" || bad "$label: loopback limited" "$c"
}

# probe_cache LABEL HOST PATH -- a guest cache HIT of PATH (cacheable) is not
# challenged, a MISS is
probe_cache() {
  local label=$1 h=$2 s c i; BUST=$3
  src; s=$SRC; c=$(req "$h" "$s" @BUST)
  if [[ $c == 429 ]] && is_challenge; then ok "$label: the first guest MISS answers the challenge"; else bad "$label: first guest MISS" "got $c"; fi
  # warmed from loopback (never challenged)
  local w="${BUST}?warm=$RANDOM$RANDOM"
  for i in 1 2 3 4; do curl -sk --compressed -o /dev/null --resolve "$h:443:127.0.0.1" "https://$h$w"; done
  c=$(codes "$h" "$s" 8 "$w")
  if [[ $c == "200 200 200 200 200 200 200 200" && $(x_cache) == HIT ]]; then ok "$label: 8 cache HITs pass without a pass cookie"
  else bad "$label: cache HITs without a pass cookie" "$c (X-Cache-Status $(x_cache))"; fi
  # an expired entry: served as is to a visitor the gate would challenge,
  # refreshed by a trusted visitor (loopback here; pass holders, crawlers)
  if expire "${w#/}"; then
    src; s=$SRC; c=$(req "$h" "$s" "$w")
    if [[ $c == 200 && $(x_cache) == STALE ]] && ! is_challenge; then ok "$label: an expired entry is served (STALE) instead of the challenge"
    else bad "$label: expired entry" "$c (X-Cache-Status $(x_cache))"; fi
    curl -sk --compressed -o /dev/null --resolve "$h:443:127.0.0.1" "https://$h$w"; sleep 1
    c=$(req "$h" "$s" "$w")
    [[ $c == 200 && $(x_cache) == HIT ]] && ok "$label: a loopback visit refreshes it (HIT again)" || bad "$label: refresh after expiry" "$c (X-Cache-Status $(x_cache))"
  else bad "$label: no cache file found for $w"; fi
}

# never LABEL HOST SRC PATH [curl args...] -- PATH is never challenged
never() {
  local label=$1 h=$2 s=$3 p=$4 c; shift 4
  c=$(req "$h" "$s" "$p" "$@")
  if [[ $c != 429 ]] || ! is_challenge; then ok "$label: $p ${*:+($*) }is not challenged ($c)"; else bad "$label: $p challenged" "$c"; fi
}

if [[ -n $WP ]]; then
  probe_app WordPress "$WP" -H 'Cookie: wordpress_logged_in_probe=1'
  WP_PASS_SRC=$PASS_SRC WP_PASS_VAL=$PASS_VAL
  probe_cache WordPress "$WP" /
  src; s=$SRC
  c=$(req "$WP" "$s" /wp-login.php)
  [[ $c == 429 ]] && is_challenge && ok "WordPress: the wp-login.php page is challenged" || bad "WordPress: wp-login.php page" "$c"
  never WordPress "$WP" "$s" /robots.txt
  never WordPress "$WP" "$s" /favicon.ico
  never WordPress "$WP" "$s" /wp-login.php -X POST -d 'log=probe&pwd=probe'
  for p in /feed/ /feed/atom/ /comments/feed/ "/?feed=rss2" /wp-sitemap.xml /sitemap_index.xml /post-sitemap.xml /hello-world/embed/ "/?p=1&embed=true" "/?wc-api=probe" /wp-json/ "/?rest_route=/" "/wp-admin/admin-ajax.php?action=probe"; do
    never WordPress "$WP" "$s" "$p"
  done
  never WordPress "$WP" "$s" /wp-comments-post.php -X POST -d 'comment=probe&comment_post_ID=1'
  # look-alikes and other apps' routes are challenged
  for p in "/?p=1&feed=" "/?s=probe&feed=rss2" /attachments/probe.1/ "/index.php?sw/offline" /oembed/; do
    c=$(req "$WP" "$s" "$p"); [[ $c == 429 ]] && is_challenge && ok "WordPress: $p is challenged" || bad "WordPress: $p not challenged" "$c"
  done
  # an expired cookie on a login POST: still never the challenge
  never WordPress "$WP" "$s" /wp-login.php -X POST -d 'log=probe&pwd=probe' -H 'Cookie: uss_pass-auth=eyJhbGciOiJFZERTQSJ9.e30.AAAA'
  src; s=$SRC
  # a pass holder still meets the credential limit (429, never served)
  if [[ -n ${WP_PASS_SRC:-} ]]; then
    for i in $(seq 15); do c=$(req "$WP" "$WP_PASS_SRC" /wp-login.php -X POST -d 'log=probe&pwd=probe' -H "Cookie: uss_pass-auth=$WP_PASS_VAL"); [[ $c == 429 ]] && break; done
    [[ $c == 429 ]] && ! is_challenge && ok "WordPress: a pass holder's login POSTs meet the credential limit (429 after $((i - 1)))" || bad "WordPress: pass holder credential limit" "last $c"
  fi
  src; s=$SRC
  c=$(req "$WP" "$s" /wp-cron.php -H 'Cookie: uss_pass-auth=junk')
  [[ $c == 403 ]] && ok "WordPress: wp-cron.php stays 403 from outside with a pass cookie" || bad "WordPress: wp-cron.php from outside" "got $c"
  c=$(req "$WP" "$s" /wp-cron.php)
  [[ $c == 403 ]] && ok "WordPress: wp-cron.php stays 403 without a cookie" || bad "WordPress: wp-cron.php without a cookie" "got $c"
fi
if [[ -n $CHEV ]]; then
  PSTATIC=/chevere.svg probe_app Chevereto "$CHEV" -H 'Cookie: PHPSESSID=probe'
  src; never Chevereto "$CHEV" "$SRC" /robots.txt
  probe_cache Chevereto "$CHEV" /explore/
  src; s=$SRC
  never Chevereto "$CHEV" "$s" "/oembed/?url=x"
  never Chevereto "$CHEV" "$s" /api/1/upload -X POST -d 'key=probe'
  never Chevereto "$CHEV" "$s" /login -X POST -d 'login-subject=probe&password=probe'
fi
if [[ -n $PHPD ]]; then
  probe_app PHP "$PHPD"
  if [[ -n ${PASS_VAL:-} ]]; then
    c=$(req "$PHPD" "$PASS_SRC" /index.php/path/info -H "Cookie: uss_pass-auth=$PASS_VAL")
    [[ $c == 200 ]] && ok "PHP: a PATH_INFO URL reaches PHP" || bad "PHP: PATH_INFO URL" "got $c"
  fi
  src; s=$SRC
  never PHP "$PHPD" "$s" /api/probe
  never PHP "$PHPD" "$s" /rest/v3/short-urls -H 'X-Api-Key: probe'
  never PHP "$PHPD" "$s" /rest/v3/short-urls -X OPTIONS -H 'Origin: https://app.example' -H 'Access-Control-Request-Method: GET'
  for p in /feed/ /attachments/probe.1/ "/?feed=rss2" /oembed/; do
    c=$(req "$PHPD" "$s" "$p"); [[ $c == 429 ]] && is_challenge && ok "PHP: $p is challenged (no other app's route)" || bad "PHP: $p not challenged" "$c"
  done
fi
# Anubis down: fail open, limited (2/s after 30 per address).
first=${WP:-${CHEV:-$PHPD}}
if systemctl is-active --quiet "$ANUBIS_UNIT"; then
  systemctl stop "$ANUBIS_UNIT"; ANUBIS_STOPPED=$ANUBIS_UNIT
  src; s=$SRC
  c=$(codes "$first" "$s" 3 / -H 'Cookie: wordpress_logged_in_probe=1; PHPSESSID=probe; uss_pass-auth=junk')
  [[ $c == "200 200 200" ]] && ok "Anubis down: the gate fails open on $first (200)" || bad "fail-open with Anubis down" "$c"
  c=$(codes "$first" "$s" 40 / -H 'Cookie: wordpress_logged_in_probe=1; PHPSESSID=probe; uss_pass-auth=junk')
  [[ $c == *429* ]] && ok "Anubis down: a flood meets the fail-open limiter (429)" || bad "fail-open flood unlimited" "$c"
  systemctl start "$ANUBIS_UNIT"; ANUBIS_STOPPED=""; sleep 1
else
  bad "Anubis fail-open scenario" "unit $ANUBIS_UNIT is not active"
fi

echo "---------------- $P passed, $F failed"
(( F == 0 ))
