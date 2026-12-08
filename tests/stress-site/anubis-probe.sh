#!/usr/bin/env bash
# Probes for the optional Anubis gate (setup.sh --nginx anubis=on) on the
# XenForo audit vhost.  Each scenario sources its requests from its own
# 2001:db8 /64 on lo, so the per-address page counter (4 a minute after a
# burst of 3 in nginx's anubis_page zone) starts empty for every check:
#
#   static files and cache HITs are never counted, even over the limit;
#   4 uncached PHP requests pass and the 5th answers the challenge (429);
#   a solved challenge sets uss_pass-auth and the next pages pass;
#   the cookie is bound to its /64 (it survives privacy-address rotation,
#   not a move to another network) and a forged one is refused; one live
#   challenge per /64;
#   a missing .php file meets only the 404 limiter;
#   an address in the SEO list and /job.php are exempt;
#   a POST over the limit gets the challenge, a pass holder's login POSTs
#   still meet the credential limit.
#
# Usage (as root on the host that serves the vhost):
#   bash anubis-probe.sh [XF_DOMAIN=xf.test.local]
# Adds and removes 2001:db8 addresses on lo and, for the SEO check, a
# temporary h5bp/anubis/seo-bots-probe.geo (removed with an nginx reload).
set -u
XF=${XF_DOMAIN:-xf.test.local}
NGINX_DIR=${NGINX_DIR:-/etc/nginx}
NGINX=${NGINX:-nginx}
(( EUID == 0 )) || { echo "run as root" >&2; exit 2; }
T=$(mktemp -d); P=0; F=0
ok()  { P=$((P+1)); printf 'PASS  %s\n' "$1"; }
bad() { F=$((F+1)); printf 'FAIL  %s   [%s]\n' "$1" "$2"; }

NET=2001:db8:$(printf %x $((RANDOM % 65536)))
DST=2001:db8:fffe::1
ADDRS=("$DST")
cleanup() {
  local a
  for a in "${ADDRS[@]}"; do ip -6 addr del "$a/128" dev lo 2>/dev/null || true; done
  if [[ -f $NGINX_DIR/h5bp/anubis/seo-bots-probe.geo ]]; then
    rm -f "$NGINX_DIR/h5bp/anubis/seo-bots-probe.geo"; "$NGINX" -s reload 2>/dev/null || true
  fi
  [[ -n ${ANUBIS_STOPPED:-} ]] && systemctl start "$ANUBIS_STOPPED"
  rm -rf "$T"
}
trap cleanup EXIT
ip -6 addr add "$DST/128" dev lo nodad 2>/dev/null || true
# src N -> a fresh address in its own /64 (scenario N)
src() { local a; a=$NET:$(printf %x "$1")::1; ip -6 addr add "$a/128" dev lo nodad 2>/dev/null || true; ADDRS+=("$a"); printf %s "$a"; }
sleep 1

# req SRC PATH [curl args...] -> prints the status code; body in $T/body
req() {
  local s=$1 p=$2; shift 2
  # @BUST: a new cache-busting query string per request (a guest MISS)
  [[ $p == @BUST ]] && p="/?probe=$RANDOM$RANDOM"
  curl -sk --max-time 20 --interface "$s" --resolve "$XF:443:[$DST]" \
       -o "$T/body" -D "$T/hdr" -w '%{http_code}' "$@" "https://$XF$p"
}
is_challenge() { grep -q 'id="anubis_challenge"' "$T/body"; }
# codes SRC N PATH [curl args...] -> N status codes, space-separated
codes() {
  local s=$1 n=$2 p=$3 i out=; shift 3
  for (( i = 0; i < n; i++ )); do out+="$(req "$s" "$p" "$@") "; done
  printf %s "${out% }"
}
# Members and other cookie holders skip the guest cache: an unlisted cookie
# makes every request an uncached PHP request.
MEMBER=(-H 'Cookie: xf_session=probe')
# A file XenForo ships: a missing one would be rendered by PHP (try_files
# falls back to index.php) and count like any page.
STATIC=${STATIC:-/js/xf/action.min.js}

echo "################ Anubis gate ($XF)"
nginx_has=$("$NGINX" -T 2>/dev/null | grep -c 'zone=anubis_page' || true)
(( nginx_has > 0 )) || { echo "anubis gate not enabled in nginx"; exit 2; }

# 1. Static files are never counted.
s=$(src 1); c=$(codes "$s" 12 "$STATIC")
[[ $c == "$(printf '200 %.0s' {1..11})200" ]] && ok "12 static requests, none limited" || bad "static requests are limited" "$c"
c=$(codes "$s" 4 / "${MEMBER[@]}")
[[ $c == "200 200 200 200" ]] && ok "4 PHP pages after the static burst still pass" || bad "static requests were counted" "$c"

# 2. The 5th uncached PHP page in a minute gets the challenge.
s=$(src 2); c=$(codes "$s" 4 / "${MEMBER[@]}")
[[ $c == "200 200 200 200" ]] && ok "4 uncached member pages pass" || bad "4 uncached member pages" "$c"
c=$(req "$s" / "${MEMBER[@]}")
if [[ $c == 429 ]] && is_challenge; then ok "5th page answers the challenge (429)"; else bad "5th page" "got $c"; fi
grep -qi '^cache-control:.*no-store' "$T/hdr" && ok "challenge is no-store" || bad "challenge cache-control" "$(grep -i '^cache-control' "$T/hdr")"
# a static file is still served to a limited address
c=$(req "$s" "$STATIC"); [[ $c != 429 ]] && ok "limited address still gets static files ($c)" || bad "static file limited" "$c"

# 3. Guest cache: MISSes count, HITs do not.
s=$(src 3); c=$(codes "$s" 4 @BUST)
[[ $c == "200 200 200 200" ]] && ok "4 guest MISSes pass" || bad "4 guest MISSes" "$c"
c=$(req "$s" @BUST)
if [[ $c == 429 ]] && is_challenge; then ok "5th guest MISS answers the challenge"; else bad "5th guest MISS" "got $c"; fi
# Warm a page from another address, then read it from the limited one.
w=$(src 30); req "$w" / >/dev/null; req "$w" / >/dev/null; req "$w" / >/dev/null
c=$(codes "$s" 8 /)
if [[ $c == "200 200 200 200 200 200 200 200" ]]; then ok "8 cache HITs pass for a limited address"
else bad "cache HITs limited" "$c  ($(grep -i '^x-cache' "$T/hdr" | tr -d '\r'))"; fi

# 4. Solving the challenge sets the pass cookie and resets the limit.
s=$(src 4); codes "$s" 4 / "${MEMBER[@]}" >/dev/null
redir=%2Findex.php
code=$(req "$s" "/.within.website/?redir=$redir" -c "$T/jar" -b "$T/jar")
read -r ID RAND DIFF < <(perl -0ne 'm{id="anubis_challenge" type="application/json">(.*?)</script>}s or exit 1; $j=$1; ($i)=$j=~/"id":"([^"]+)"/; ($r)=$j=~/"randomData":"([^"]+)"/; ($d)=$j=~/"difficulty":(\d+)/; print "$i $r $d\n"' "$T/body") \
  || bad "challenge page parses" "code $code"
read -r NONCE HASH < <(perl -MDigest::SHA=sha256_hex -e '($r,$d)=@ARGV; $z="0"x$d; for($n=0;;$n++){ $h=sha256_hex($r.$n); if(substr($h,0,$d) eq $z){print "$n $h\n"; last} }' "${RAND:-x}" "${DIFF:-1}")
c=$(req "$s" "/.within.website/x/cmd/anubis/api/pass-challenge?id=${ID:-}&response=$HASH&nonce=$NONCE&redir=$redir&elapsedTime=900" -c "$T/jar" -b "$T/jar")
[[ $c == 302 ]] && grep -q 'uss_pass-auth' "$T/jar" && ok "solved challenge sets uss_pass-auth (302)" || bad "pass-challenge" "got $c"
PASS=$(awk '$6=="uss_pass-auth"{print $7}' "$T/jar")
c=$(codes "$s" 10 / -H "Cookie: xf_session=probe; uss_pass-auth=$PASS")
[[ $c != *429* ]] && ok "10 pages pass with the cookie" || bad "pass holder limited" "$c"
c=$(codes "$s" 3 @BUST -H "Cookie: uss_pass-auth=$PASS")
[[ $c != *429* ]] && ok "guest pass holder passes on MISSes" || bad "guest pass holder" "$c"
# IPv6 privacy addresses rotate inside the /64: the cookie still holds.
s4b=${s%::1}::2; ip -6 addr add "$s4b/128" dev lo nodad 2>/dev/null || true; ADDRS+=("$s4b")
c=$(codes "$s4b" 6 / -H "Cookie: xf_session=probe; uss_pass-auth=$PASS")
[[ $c != *429* ]] && ok "cookie holds for another address of the same /64" || bad "cookie lost on /64 rotation" "$c"

# 5. The cookie is bound to its address; a forged one is refused.
s5=$(src 5); codes "$s5" 4 / "${MEMBER[@]}" >/dev/null
c=$(req "$s5" / -H "Cookie: xf_session=probe; uss_pass-auth=$PASS")
[[ $c == 429 ]] && is_challenge && ok "cookie from another address gets the challenge" || bad "cookie replayed from another address" "got $c"
chal_id() { req "$1" "/.within.website/?redir=%2F" >/dev/null; perl -0ne 'print $1 if /"id":"([^"]+)"/' "$T/body"; }
s5b=${s5%::1}::2; ip -6 addr add "$s5b/128" dev lo nodad 2>/dev/null || true; ADDRS+=("$s5b")
i1=$(chal_id "$s5"); i2=$(chal_id "$s5b")
[[ -n $i1 && $i1 == "$i2" ]] && ok "one live challenge per /64 (no store entry per rotated address)" || bad "challenge per /64" "$i1 vs $i2"
s6=$(src 6)
c=$(req "$s6" / -H 'Cookie: xf_session=probe; uss_pass-auth=eyJhbGciOiJFZERTQSJ9.e30.AAAA')
[[ $c == 429 ]] && is_challenge && ok "forged cookie gets the challenge at once" || bad "forged cookie" "got $c"

# 6. POST over the limit gets the challenge (no body forwarded).
s=$(src 7); codes "$s" 4 / "${MEMBER[@]}" >/dev/null
c=$(req "$s" /index.php?misc/style -X POST -d a=b "${MEMBER[@]}" -H 'X-Requested-With: XMLHttpRequest')
[[ $c == 429 ]] && ok "XHR POST over the limit gets 429" || bad "POST over the limit" "got $c"
# A guest POST and a POST with a forged cookie: each challenged, at once (the
# auth_request check once waited for a POST body and failed open after 5 s).
s=$(src 10); codes "$s" 4 @BUST >/dev/null
t0=$(date +%s%N); c=$(req "$s" '/index.php?misc/style' -X POST -d a=b); t1=$(date +%s%N)
if [[ $c == 429 ]] && is_challenge; then ok "guest POST over the limit gets the challenge ($(( (t1 - t0) / 1000000 )) ms)"
else bad "guest POST over the limit" "got $c after $(( (t1 - t0) / 1000000 )) ms"; fi
s11=$(src 11); codes "$s11" 4 @BUST >/dev/null
c=$(req "$s11" '/index.php?misc/style' -X POST -d a=b -H 'Cookie: uss_pass-auth=eyJhbGciOiJFZERTQSJ9.e30.AAAA')
[[ $c == 429 ]] && is_challenge && ok "POST with a forged cookie gets the challenge" || bad "forged cookie on POST" "got $c"

# 7. A pass holder still meets the credential limit (20/min after 10).
c=$(codes "$s" 13 /login/login -X POST -d 'login=probe&password=probe' -H "Cookie: uss_pass-auth=$PASS")
[[ $c == *429* ]] && ! is_challenge && ok "pass holder's login POSTs meet the credential limit" || bad "credential limit for pass holder" "$c"

# 8. A missing script is nginx's 404, not a page: it meets the 404 limiter
# only (security-probe.sh), never the page counter.
s=$(src 12); c=$(codes "$s" 8 '/probe-missing.php')
[[ $c == "$(printf '404 %.0s' {1..7})404" ]] && ok "8 missing .php requests: 404, never counted" || bad "missing .php counted" "$c"
c=$(codes "$s" 4 / "${MEMBER[@]}")
[[ $c == "200 200 200 200" ]] && ok "4 pages after them still pass" || bad "missing .php counted" "$c"

# 9. /job.php is exempt.
s=$(src 8); c=$(codes "$s" 8 /job.php)
[[ $c != *429* ]] && ok "8 /job.php requests, none limited ($c)" || bad "job.php limited" "$c"

# 10. An address in the SEO list is exempt.
s=$(src 9)
printf '%s::/64 1;\n' "${s%%::*}" > "$NGINX_DIR/h5bp/anubis/seo-bots-probe.geo"
"$NGINX" -t -q && "$NGINX" -s reload; sleep 1
c=$(codes "$s" 8 / "${MEMBER[@]}")
[[ $c != *429* ]] && ok "SEO-listed address is never challenged" || bad "SEO address limited" "$c"
rm -f "$NGINX_DIR/h5bp/anubis/seo-bots-probe.geo"; "$NGINX" -s reload

# 11. Loopback is exempt (local health checks).
c=$(for i in $(seq 8); do curl -sk -o /dev/null -w '%{http_code} ' --resolve "$XF:443:127.0.0.1" -H 'Cookie: xf_session=probe' "https://$XF/"; done)
[[ $c != *429* ]] && ok "loopback is never challenged" || bad "loopback limited" "$c"

# 12. The check location serves only the auth_request (1.22.52: internal).
s=$(src 13); c=$(req "$s" /.within.website/x/cmd/anubis/api/check -H "Cookie: uss_pass-auth=$PASS")
[[ $c == 404 ]] && ok "the check URL is not reachable from outside (404)" || bad "external check URL" "got $c"

# 13. Anubis's own pages are limited (5/s after a burst of 20; 1.22.52).
s=$(src 14); c=$(codes "$s" 40 "/.within.website/?redir=%2F")
[[ $c == *429* ]] && ok "a /.within.website flood meets the limiter (429)" || bad "/.within.website flood" "$c"

# 14. With Anubis down the gate fails open, but no longer without a limit:
# 2/s after a burst of 30 per address (1.22.52).  A junk cookie routes every
# request to the gate.
ANUBIS_UNIT=${ANUBIS_UNIT:-anubis}
if systemctl is-active --quiet "$ANUBIS_UNIT"; then
  systemctl stop "$ANUBIS_UNIT"; ANUBIS_STOPPED=$ANUBIS_UNIT
  s=$(src 15)
  c=$(codes "$s" 3 / -H 'Cookie: xf_session=probe; uss_pass-auth=junk')
  [[ $c == "200 200 200" ]] && ok "Anubis down: the gate fails open (200)" || bad "fail-open with Anubis down" "$c"
  c=$(codes "$s" 40 / -H 'Cookie: xf_session=probe; uss_pass-auth=junk')
  [[ $c == *429* ]] && ok "Anubis down: a flood meets the fail-open limiter (429)" || bad "fail-open flood unlimited" "$c"
  systemctl start "$ANUBIS_UNIT"; ANUBIS_STOPPED=""; sleep 1
else
  bad "Anubis fail-open scenario" "unit $ANUBIS_UNIT is not active"
fi

echo "---------------- $P passed, $F failed"
(( F == 0 ))
