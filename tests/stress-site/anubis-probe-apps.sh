#!/usr/bin/env bash
# Probes for the Anubis gate on WordPress, Chevereto and generic PHP vhosts
# (server-configs-nginx 1.7.14; anubis-probe.sh covers XenForo).  Each check
# sources its requests from its own 2001:db8 /64 on lo, so the per-address
# page counter (4 a minute after a burst of 3) starts empty:
#
#   static files are never counted;
#   4 uncached PHP requests pass and the 5th answers the challenge (429);
#   WordPress and Chevereto: a cache HIT is never counted, a MISS is;
#   a solved challenge sets uss_pass-auth and the next pages pass; a forged
#   cookie gets the challenge;
#   a missing .php file meets only the 404 limiter;
#   generic PHP: a PATH_INFO URL (/index.php/x) still reaches PHP;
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
# src: a fresh address in its own /64, in $SRC (not a subshell: the counter
# must advance)
src() { N=$((N + 1)); SRC=$NET:$(printf %x "$N")::1; ip -6 addr add "$SRC/128" dev lo nodad 2>/dev/null || true; ADDRS+=("$SRC"); }
sleep 1

# req HOST SRC PATH [curl args...] -> status code; body in $T/body
req() {
  local h=$1 s=$2 p=$3; shift 3
  [[ $p == @BUST ]] && p="${BUST:-/}?probe=$RANDOM$RANDOM"
  curl -sk --max-time 20 --path-as-is --interface "$s" --resolve "$h:443:[$DST]" \
       -o "$T/body" -D "$T/hdr" -w '%{http_code}' "$@" "https://$h$p"
}
codes() {
  local h=$1 s=$2 n=$3 p=$4 i out=; shift 4
  for (( i = 0; i < n; i++ )); do out+="$(req "$h" "$s" "$p" "$@") "; done
  printf %s "${out% }"
}
is_challenge() { grep -q 'id="anubis_challenge"' "$T/body"; }
x_cache() { awk 'tolower($1) == "x-cache-status:" { gsub(/\r/, "", $2); print $2 }' "$T/hdr"; }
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
  src; s=$SRC; c=$(codes "$h" "$s" 12 "$STATIC")
  [[ $c != *429* && $c == 200* ]] && ok "$label: 12 static requests, none limited" || bad "$label: static requests limited" "$c"
  c=$(codes "$h" "$s" 4 / "${U[@]}")
  [[ $c == "200 200 200 200" ]] && ok "$label: 4 uncached pages pass" || bad "$label: 4 uncached pages" "$c"
  c=$(req "$h" "$s" / "${U[@]}")
  if [[ $c == 429 ]] && is_challenge; then ok "$label: the 5th answers the challenge (429)"; else bad "$label: 5th page" "got $c"; fi
  c=$(req "$h" "$s" "$STATIC"); [[ $c != 429 ]] && ok "$label: a limited address still gets static files ($c)" || bad "$label: static file limited" "$c"

  src; s=$SRC; c=$(codes "$h" "$s" 8 /probe-missing.php)
  [[ $c == "$(printf '404 %.0s' {1..7})404" ]] && ok "$label: 8 missing .php requests answer 404, never counted" || bad "$label: missing .php" "$c"
  c=$(codes "$h" "$s" 4 / "${U[@]}")
  [[ $c == "200 200 200 200" ]] && ok "$label: 4 pages after them still pass" || bad "$label: missing .php was counted" "$c"

  src; s=$SRC; codes "$h" "$s" 4 / "${U[@]}" >/dev/null
  if pass=$(solve "$h" "$s") && [[ -n $pass ]]; then
    ok "$label: a solved challenge sets uss_pass-auth"
    c=$(codes "$h" "$s" 10 / "${U[@]}" -H "Cookie: uss_pass-auth=$pass")
    [[ $c != *429* ]] && ok "$label: 10 pages pass with the cookie" || bad "$label: pass holder limited" "$c"
  else
    bad "$label: solving the challenge" "no pass cookie"
  fi
  src; s=$SRC
  c=$(req "$h" "$s" / "${U[@]}" -H 'Cookie: uss_pass-auth=eyJhbGciOiJFZERTQSJ9.e30.AAAA')
  [[ $c == 429 ]] && is_challenge && ok "$label: a forged cookie gets the challenge at once" || bad "$label: forged cookie" "got $c"
  c=$(for i in 1 2 3 4 5 6 7 8; do curl -sk -o /dev/null -w '%{http_code} ' --resolve "$h:443:127.0.0.1" "${U[@]}" "https://$h/"; done)
  [[ $c != *429* ]] && ok "$label: loopback is never challenged" || bad "$label: loopback limited" "$c"
}

# probe_cache LABEL HOST PATH -- a guest cache HIT of PATH (cacheable) is not
# counted, a MISS is
probe_cache() {
  local label=$1 h=$2 s w c i; BUST=$3
  src; s=$SRC; c=$(codes "$h" "$s" 4 @BUST)
  [[ $c == "200 200 200 200" ]] && ok "$label: 4 guest MISSes pass" || bad "$label: 4 guest MISSes" "$c"
  c=$(req "$h" "$s" @BUST)
  if [[ $c == 429 ]] && is_challenge; then ok "$label: the 5th guest MISS answers the challenge"; else bad "$label: 5th guest MISS" "got $c"; fi
  src; w=$SRC; for i in 1 2 3 4; do req "$h" "$w" "${BUST}?warm=1" >/dev/null; done
  c=$(codes "$h" "$s" 8 "${BUST}?warm=1")
  if [[ $c == "200 200 200 200 200 200 200 200" && $(x_cache) == HIT ]]; then ok "$label: 8 cache HITs pass for a limited address"
  else bad "$label: cache HITs for a limited address" "$c (X-Cache-Status $(x_cache))"; fi
}

if [[ -n $WP ]]; then
  probe_app WordPress "$WP" -H 'Cookie: wordpress_logged_in_probe=1'
  probe_cache WordPress "$WP" /
  src; s=$SRC
  c=$(codes "$WP" "$s" 6 /wp-login.php)
  [[ $c == *429* ]] && ok "WordPress: wp-login.php is counted ($c)" || bad "WordPress: wp-login.php not counted" "$c"
  src; s=$SRC
  c=$(req "$WP" "$s" /wp-cron.php -H 'Cookie: uss_pass-auth=junk')
  [[ $c == 403 ]] && ok "WordPress: wp-cron.php stays 403 from outside with a pass cookie" || bad "WordPress: wp-cron.php from outside" "got $c"
  codes "$WP" "$s" 6 / -H 'Cookie: wordpress_logged_in_probe=1' >/dev/null
  c=$(req "$WP" "$s" /wp-cron.php)
  [[ $c == 403 ]] && ok "WordPress: wp-cron.php stays 403 from a limited address" || bad "WordPress: wp-cron.php from a limited address" "got $c"
fi
if [[ -n $CHEV ]]; then
  probe_app Chevereto "$CHEV" -H 'Cookie: PHPSESSID=probe'
  probe_cache Chevereto "$CHEV" /explore/
fi
if [[ -n $PHPD ]]; then
  probe_app PHP "$PHPD"
  src; s=$SRC; c=$(req "$PHPD" "$s" /index.php/path/info)
  [[ $c == 200 ]] && ok "PHP: a PATH_INFO URL reaches PHP" || bad "PHP: PATH_INFO URL" "got $c"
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
