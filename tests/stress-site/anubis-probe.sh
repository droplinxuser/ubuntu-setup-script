#!/usr/bin/env bash
# Probes for the optional Anubis gate (setup.sh --nginx anubis=on) on the
# XenForo audit vhost (1.22.63: the challenge on the first uncached page).
# Each scenario sources its requests from its own 2001:db8 /64 on lo, so
# every address starts without a pass cookie and an empty AJAX limit:
#
#   static files and cache HITs never see the challenge;
#   the first uncached PHP page (member page, guest MISS) answers the
#   challenge (429) at once;
#   AJAX, form POSTs, attachments, RSS, oembed.php, the API and login POSTs
#   are never challenged; AJAX reads are limited (anubis_aux: 60 at once,
#   then 30 a minute), POSTs too (anubis_post: 200, then 60 a minute), and a
#   look-alike X-Requested-With value is challenged;
#   a solved challenge sets uss_pass-auth (IPv6: uss_pass-auth6) and the next pages pass;
#   the cookie is bound to its /64 (it survives privacy-address rotation,
#   not a move to another network) and a forged one is refused; one live
#   challenge per /64;
#   a missing .php file meets only the 404 limiter;
#   an address in the SEO list, loopback and /job.php are exempt;
#   a pass holder's login POSTs still meet the credential limit.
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
DST4=198.51.100.1
SRC4=198.51.100.7
cleanup() {
  local a
  # by prefix: src runs in a subshell and cannot keep a list
  for a in "$DST/128" $(ip -6 -o addr show dev lo | awk -v n="$NET:" 'index($4, n) == 1 { print $4 }'); do ip -6 addr del "$a" dev lo 2>/dev/null || true; done
  for a in "$DST4" "$SRC4"; do ip addr del "$a/32" dev lo 2>/dev/null || true; done
  if [[ -f $NGINX_DIR/h5bp/anubis/seo-bots-probe.geo ]]; then
    rm -f "$NGINX_DIR/h5bp/anubis/seo-bots-probe.geo"; "$NGINX" -s reload 2>/dev/null || true
  fi
  [[ -n ${ANUBIS_STOPPED:-} ]] && systemctl start "$ANUBIS_STOPPED"
  rm -rf "$T"
}
trap cleanup EXIT
ip -6 addr add "$DST/128" dev lo nodad 2>/dev/null || true
for a in "$DST4" "$SRC4"; do ip addr add "$a/32" dev lo 2>/dev/null || true; done
# src N -> a fresh address in its own /64 (scenario N)
src() { local a; a=$NET:$(printf %x "$1")::1; ip -6 addr add "$a/128" dev lo nodad 2>/dev/null || true; printf %s "$a"; }
sleep 1

# req SRC PATH [curl args...] -> prints the status code; body in $T/body
# --compressed everywhere: like a browser.  Anubis denies 1 in 64 challenged
# clients that do not accept gzip (randomChance(64) in its RenderIndex), a
# 403 test flake; the guest cache key holds the encoding, so warm-ups must
# ask the same way as the checks.
req() {
  local s=$1 p=$2 d="[$DST]"; shift 2
  [[ $s == *:* ]] || d=$DST4
  # @BUST: a new cache-busting query string per request (a guest MISS)
  [[ $p == @BUST ]] && p="/?probe=$RANDOM$RANDOM"
  curl -sk --compressed --max-time 20 --interface "$s" --resolve "$XF:443:$d" \
       -o "$T/body" -D "$T/hdr" -w '%{http_code}' "$@" "https://$XF$p"
}
# solve SRC JAR -> solves the challenge from SRC with the browser's cookie
# jar JAR (kept between addresses, like a browser's); prints the status
solve() {
  local s=$1 jar=$2 id rand diff nonce hash
  req "$s" "/.within.website/?redir=%2Findex.php" -c "$jar" -b "$jar" >/dev/null
  read -r id rand diff < <(perl -0ne 'm{id="anubis_challenge" type="application/json">(.*?)</script>}s or exit 1; $j=$1; ($i)=$j=~/"id":"([^"]+)"/; ($r)=$j=~/"randomData":"([^"]+)"/; ($d)=$j=~/"difficulty":(\d+)/; print "$i $r $d\n"' "$T/body") || return 0
  read -r nonce hash < <(perl -MDigest::SHA=sha256_hex -e '($r,$d)=@ARGV; $z="0"x$d; for($n=0;;$n++){ $h=sha256_hex($r.$n); if(substr($h,0,$d) eq $z){print "$n $h\n"; last} }' "$rand" "$diff")
  req "$s" "/.within.website/x/cmd/anubis/api/pass-challenge?id=$id&response=$hash&nonce=$nonce&redir=%2Findex.php&elapsedTime=900" -c "$jar" -b "$jar"
}
jar_val() { awk -v n="$2" '$6 == n { print $7 }' "$1"; }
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
# first429 SRC N PATH [curl args...] -> how many requests passed before the
# first 429 (N when none); $T/body then holds that 429's body
first429() {
  local s=$1 n=$2 p=$3 i c; shift 3
  for (( i = 0; i < n; i++ )); do c=$(req "$s" "$p" "$@"); [[ $c == 429 ]] && break; done
  printf %s "$i"
}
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
nginx_has=$("$NGINX" -T 2>/dev/null | grep -c 'zone=anubis_aux' || true)
(( nginx_has > 0 )) || { echo "anubis gate not enabled in nginx"; exit 2; }

# 1. Static files never see the challenge; the first uncached page does.
s=$(src 1); c=$(codes "$s" 12 "$STATIC")
[[ $c == "$(printf '200 %.0s' {1..11})200" ]] && ok "12 static requests, none limited" || bad "static requests are limited" "$c"
c=$(req "$s" / "${MEMBER[@]}")
if [[ $c == 429 ]] && is_challenge; then ok "first uncached member page answers the challenge (429)"; else bad "first member page" "got $c"; fi
grep -qi '^cache-control:.*no-store' "$T/hdr" && ok "challenge is no-store" || bad "challenge cache-control" "$(grep -i '^cache-control' "$T/hdr")"
c=$(req "$s" "$STATIC"); [[ $c == 200 ]] && ok "a challenged address still gets static files" || bad "static file after the challenge" "$c"

# 2. Guest cache: a MISS is challenged, a HIT is not.
s=$(src 3); c=$(req "$s" @BUST)
if [[ $c == 429 ]] && is_challenge; then ok "first guest MISS answers the challenge"; else bad "first guest MISS" "got $c"; fi
# Warm a page from loopback (exempt), then read it from the challenged one.
w="/?warm=$RANDOM$RANDOM"
for i in 1 2 3 4; do curl -sk --compressed -o /dev/null --resolve "$XF:443:127.0.0.1" "https://$XF$w"; done
c=$(codes "$s" 8 "$w")
if [[ $c == "200 200 200 200 200 200 200 200" && $(x_cache) == HIT ]]; then ok "8 cache HITs pass without a pass cookie"
else bad "cache HITs challenged" "$c  (X-Cache-Status $(x_cache))"; fi
# An expired entry: served as is to a visitor the gate would challenge, and
# renewed in the background by that same visit (1.22.80; before, only pass
# holders, crawlers and loopback renewed it, so it could stay hours old).
if expire "${w#/}"; then
  s=$(src 22); c=$(req "$s" "$w")
  if [[ $c == 200 && $(x_cache) == STALE ]] && ! is_challenge; then ok "an expired entry is served (STALE) instead of the challenge"
  else bad "expired entry" "$c (X-Cache-Status $(x_cache))"; fi
  sleep 2; s=$(src 24); c=$(req "$s" "$w")
  [[ $c == 200 && $(x_cache) == HIT ]] && ok "that visit renewed it: the next visitor gets a HIT" || bad "refresh after expiry" "$c (X-Cache-Status $(x_cache))"
  expire "${w#/}"; c=$(req "$s" "$w&utm_source=probe"); sleep 2; c2=$(req "$s" "$w&utm_source=probe")
  [[ $c == 200 && $c2 == 200 && $(x_cache) == STALE ]] && ok "a tracking link gets the old copy and renews nothing" || bad "tracking link on an expired entry" "$c $c2 (X-Cache-Status $(x_cache))"
else bad "no cache file found for $w"; fi

# 3. Never challenged: AJAX, resources, the API, login POSTs.
XHR=(-H 'X-Requested-With: XMLHttpRequest')
s=$(src 16)
c=$(req "$s" "/index.php?members/1/tooltip" "${XHR[@]}"); [[ $c != 429 ]] && ok "guest AJAX tooltip is not challenged ($c)" || bad "AJAX tooltip challenged" "$c"
c=$(req "$s" "/login/keep-alive" -X POST "${XHR[@]}" -H 'Content-Type: application/json' -d '{"_xfResponseType":"json"}')
[[ $c != 429 ]] && ok "keep-alive POST is not challenged ($c)" || bad "keep-alive challenged" "$c"
c=$(req "$s" "/" "${MEMBER[@]}" "${XHR[@]}"); [[ $c != 429 ]] && ok "member AJAX page request is not challenged ($c)" || bad "member AJAX challenged" "$c"
for p in /attachments/probe.1/ "/index.php?attachments/probe.1/" /forums/-/index.rss /featured/index.rss /media/albums/probe.1/index.rss "/index.php?sw/cache.json" "/index.php?sw/offline" "/oembed.php?provider=youtube&id=x" /api/ /job.php; do
  c=$(req "$s" "$p"); if [[ $c != 429 ]] || ! is_challenge; then ok "$p is not challenged ($c)"; else bad "$p challenged" "$c"; fi
done
c=$(req "$s" /login/login -X POST -d 'login=probe&password=probe')
[[ $c != 429 ]] && ok "guest login POST reaches XenForo ($c)" || bad "login POST challenged" "$c"
s=$(src 17)
for p in "XMLHttpRequest, x" "xmlhttprequest" "XMLHttpRequest /login/keep-alive"; do
  c=$(req "$s" / -H "X-Requested-With: $p")
  [[ $c == 429 ]] && is_challenge && ok "look-alike X-Requested-With '$p' is challenged" || bad "look-alike header '$p'" "$c"
done
for p in "/attachments/?_xfRoute=threads/1/" "/attachments/?%5FxfRoute=threads/1/" "/?threads/1/&feed=rss2" "/feed/" "/wp-sitemap.xml" "/oembed/"; do
  c=$(req "$s" "$p"); [[ $c == 429 ]] && is_challenge && ok "$p is challenged (no route override, no other app's route)" || bad "$p not challenged" "$c"
done
c=$(req "$s" "/index.php?threads/1/&x=/attachments/"); [[ $c == 429 ]] && is_challenge && ok "a look-alike attachment URL is challenged" || bad "look-alike attachment URL" "$c"
# 1.22.76 (nginx tree 1.7.30): only numbered attachments are resources, and
# an address gets 600 resources at once, then 10 a second, then the challenge.
for p in /attachments/ /attachments/probe/ "/attachments/probe.1/edit" "/index.php?attachments/x/threads/1/"; do
  c=$(req "$s" "$p"); [[ $c == 429 ]] && is_challenge && ok "$p is challenged (not a numbered attachment)" || bad "$p not challenged" "$c"
done
s=$(src 23)
# random numbers: a 404 cached by an earlier run is a HIT and never limited
r=$(( (RANDOM % 8000 + 1000) * 10000 ))
curl -sk --compressed --max-time 120 --parallel --parallel-max 30 --interface "$s" --resolve "$XF:443:[$DST]" \
  -o /dev/null -w '%{http_code}\n' "https://$XF/attachments/probe.[$r-$((r + 1199))]/" > "$T/res" 2>/dev/null
n=$(grep -vc '^429$' "$T/res"); m=$(grep -c '^429$' "$T/res")
if (( n >= 600 && m > 0 )); then ok "attachments over the limit get the challenge ($n of 1200 passed)"; else bad "attachment limit" "$n passed, $m challenged"; fi
c=$(req "$s" "$STATIC"); [[ $c == 200 ]] && ok "... static files still load" || bad "static files over the attachment limit" "$c"
# AJAX limit: 60 at once, then 30 a minute; over it, the challenge.
s=$(src 18); n=$(first429 "$s" 80 "/index.php?members/1/tooltip" "${XHR[@]}")
if (( n >= 60 && n < 80 )) && is_challenge; then ok "AJAX over the limit gets the challenge (after $n)"; else bad "AJAX limit" "first 429 after $n"; fi

# 4. Solving the challenge sets the pass cookie.
s=$(src 4); S4=$s; req "$s" / "${MEMBER[@]}" >/dev/null
redir=%2Findex.php
code=$(req "$s" "/.within.website/?redir=$redir" -c "$T/jar" -b "$T/jar")
read -r ID RAND DIFF < <(perl -0ne 'm{id="anubis_challenge" type="application/json">(.*?)</script>}s or exit 1; $j=$1; ($i)=$j=~/"id":"([^"]+)"/; ($r)=$j=~/"randomData":"([^"]+)"/; ($d)=$j=~/"difficulty":(\d+)/; print "$i $r $d\n"' "$T/body") \
  || bad "challenge page parses" "code $code"
read -r NONCE HASH < <(perl -MDigest::SHA=sha256_hex -e '($r,$d)=@ARGV; $z="0"x$d; for($n=0;;$n++){ $h=sha256_hex($r.$n); if(substr($h,0,$d) eq $z){print "$n $h\n"; last} }' "${RAND:-x}" "${DIFF:-1}")
c=$(req "$s" "/.within.website/x/cmd/anubis/api/pass-challenge?id=${ID:-}&response=$HASH&nonce=$NONCE&redir=$redir&elapsedTime=900" -c "$T/jar" -b "$T/jar")
PASS=$(jar_val "$T/jar" uss_pass-auth6)
[[ $c == 302 && -n $PASS ]] && ok "solved challenge sets uss_pass-auth6 for an IPv6 client (302)" || bad "pass-challenge" "got $c"
c=$(codes "$s" 10 / -H "Cookie: xf_session=probe; uss_pass-auth=$PASS")
[[ $c != *429* ]] && ok "10 pages pass with the cookie" || bad "pass holder limited" "$c"
c=$(codes "$s" 3 @BUST -H "Cookie: uss_pass-auth=$PASS")
[[ $c != *429* ]] && ok "guest pass holder passes on MISSes" || bad "guest pass holder" "$c"
# IPv6 privacy addresses rotate inside the /64: the cookie still holds.
s4b=${s%::1}::2; ip -6 addr add "$s4b/128" dev lo nodad 2>/dev/null || true
c=$(codes "$s4b" 6 / -H "Cookie: xf_session=probe; uss_pass-auth=$PASS")
[[ $c != *429* ]] && ok "cookie holds for another address of the same /64" || bad "cookie lost on /64 rotation" "$c"

# 4b. A dual-stack browser (1.22.77): one cookie jar, the connection's
# address changes between IPv4 and IPv6.  One challenge per address family,
# then none; each pass stays valid for its own address only.
s=$(src 30); J=$T/dual; : > "$J"
c=$(solve "$s" "$J")/$(solve "$SRC4" "$J")
V6=$(jar_val "$J" uss_pass-auth6); V4=$(jar_val "$J" uss_pass-auth)
[[ $c == 302/302 && -n $V4 && -n $V6 && $V4 != "$V6" ]] && ok "dual stack: a pass per address family in one browser" || bad "dual-stack passes" "got $c"
out=
for a in "$s" "$SRC4" "$s" "$SRC4" "$s" "$SRC4"; do out+="$(req "$a" / -b "$J" -c "$J" -H 'Cookie: xf_session=probe') $(req "$a" / -H "Cookie: xf_session=probe; uss_pass-auth=$V4; uss_pass-auth6=$V6") "; done
[[ $out != *429* ]] && ok "dual stack: no challenge while the address changes 6 times" || bad "dual stack: challenged again" "$out"
c=$(req "$s" / -H "Cookie: xf_session=probe; uss_pass-auth=$V4")
[[ $c == 429 ]] && is_challenge && ok "dual stack: the IPv4 pass is refused from IPv6" || bad "IPv4 pass used from IPv6" "got $c"
c=$(req "$SRC4" / -H "Cookie: xf_session=probe; uss_pass-auth=$V6; uss_pass-auth6=$V6")
[[ $c == 429 ]] && is_challenge && ok "dual stack: the IPv6 pass is refused from IPv4" || bad "IPv6 pass used from IPv4" "got $c"
c=$(req "$SRC4" / -H "Cookie: xf_session=probe; uss_pass-auth6=$V6" -H 'X-Pass-Family: 6')
[[ $c == 429 ]] && ok "dual stack: a client's own X-Pass-Family is ignored" || bad "X-Pass-Family from a client" "got $c"
# A pass an IPv6 client got under the one old name (before the update).
c=$(codes "$s" 2 / -H "Cookie: xf_session=probe; uss_pass-auth=$V6")
[[ $c != *429* ]] && ok "an IPv6 pass under the old cookie name still counts" || bad "old-name IPv6 pass" "$c"

# 4c. An open page whose browser moves from IPv4 to IPv6 (1.22.81): only the
# IPv4 pass is in the jar, so its POST and AJAX requests count as those of a
# visitor without a pass; before, each one got the challenge.
s=$(src 31); J=$T/move; : > "$J"; c=$(solve "$SRC4" "$J")
c+=" $(codes "$s" 5 '/index.php?misc/style' -X POST -d a=b -H 'X-Requested-With: XMLHttpRequest' -b "$J" -c "$J")"
[[ $c == 302* && $c != *429* && -n $(jar_val "$J" uss_pass-auth) ]] && ok "IPv4 to IPv6: the open page's POSTs are not challenged" || bad "POST after a move to IPv6" "$c"
c=$(codes "$s" 3 "/index.php?members/1/tooltip" -H 'X-Requested-With: XMLHttpRequest' -b "$J" -c "$J")
[[ $c != *429* ]] && ok "IPv4 to IPv6: nor are its AJAX reads" || bad "AJAX after a move to IPv6" "$c"
c=$(req "$s" / -b "$J" -c "$J" -H 'Cookie: xf_session=probe')
[[ $c == 429 ]] && is_challenge && ok "IPv4 to IPv6: the next page gets the challenge once" || bad "page after a move to IPv6" "$c"
c="$(solve "$s" "$J") $(codes "$s" 3 / -b "$J" -c "$J") $(codes "$s" 3 '/index.php?misc/style' -X POST -d a=b -b "$J" -c "$J") $(codes "$SRC4" 3 / -b "$J" -c "$J")"
[[ $c == 302* && $c != *429* ]] && ok "IPv4 to IPv6: once solved, both addresses pass" || bad "both passes after the move" "$c"

# 5. The cookie is bound to its address; a forged one is refused.
s5=$(src 5)
c=$(req "$s5" / -H "Cookie: xf_session=probe; uss_pass-auth=$PASS")
[[ $c == 429 ]] && is_challenge && ok "cookie from another address gets the challenge" || bad "cookie replayed from another address" "got $c"
chal_id() { req "$1" "/.within.website/?redir=%2F" >/dev/null; perl -0ne 'print $1 if /"id":"([^"]+)"/' "$T/body"; }
s5b=${s5%::1}::2; ip -6 addr add "$s5b/128" dev lo nodad 2>/dev/null || true
i1=$(chal_id "$s5"); i2=$(chal_id "$s5b")
[[ -n $i1 && $i1 == "$i2" ]] && ok "one live challenge per /64 (no store entry per rotated address)" || bad "challenge per /64" "$i1 vs $i2"
s6=$(src 6)
c=$(req "$s6" / -H 'Cookie: xf_session=probe; uss_pass-auth=eyJhbGciOiJFZERTQSJ9.e30.AAAA')
[[ $c == 429 ]] && is_challenge && ok "forged cookie gets the challenge at once" || bad "forged cookie" "got $c"

# 6. A form POST without a pass cookie is not challenged (the challenge
# would drop the form) but limited like AJAX; a POST with a forged cookie
# gets the challenge at once.  The auth_request check once waited for a POST
# body and failed open after 5 s, so the time is shown.
s=$(src 10)
c=$(req "$s" '/index.php?misc/style' -X POST -d a=b)
if [[ $c != 429 ]] || ! is_challenge; then ok "guest form POST is not challenged ($c)"; else bad "guest form POST challenged" "$c"; fi
s11=$(src 11)
t0=$(date +%s%N); c=$(req "$s11" '/index.php?misc/style' -X POST -d a=b -H 'Cookie: uss_pass-auth6=eyJhbGciOiJFZERTQSJ9.e30.AAAA'); t1=$(date +%s%N)
if [[ $c == 429 ]] && is_challenge; then ok "POST with a forged cookie gets the challenge ($(( (t1 - t0) / 1000000 )) ms)"
else bad "forged cookie on POST" "got $c after $(( (t1 - t0) / 1000000 )) ms"; fi
s19=$(src 19); n=$(first429 "$s19" 260 '/index.php?misc/style' -X POST -d a=b)
if (( n >= 200 && n < 260 )) && is_challenge; then ok "form POSTs over the limit (200 at once, 60 a minute) get the challenge (after $n)"; else bad "form POST limit" "first 429 after $n"; fi

# 7. A pass holder still meets the credential limit (20/min after 10).
n=$(first429 "$S4" 15 /login/login -X POST -d 'login=probe&password=probe' -H "Cookie: uss_pass-auth=$PASS")
if (( n >= 10 && n < 15 )) && ! is_challenge; then ok "pass holder's login POSTs meet the credential limit (429 after $n)"; else bad "credential limit for pass holder" "first 429 after $n"; fi
# and without a cookie: 429, not the challenge
s=$(src 20); n=$(first429 "$s" 15 /login/login -X POST -d 'login=probe&password=probe')
(( n >= 10 && n < 15 )) && ! is_challenge && ok "guest login POSTs meet the credential limit (429 after $n)" || bad "guest credential limit" "first 429 after $n"

# 8. A missing script is nginx's 404, not a page: it meets the 404 limiter
# only (security-probe.sh), never the challenge.
s=$(src 12); c=$(codes "$s" 8 '/probe-missing.php')
[[ $c == "$(printf '404 %.0s' {1..7})404" ]] && ok "8 missing .php requests: 404, never challenged" || bad "missing .php challenged" "$c"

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

# 10b. The CDN probe (1.22.64, setup.sh's Cloudflare check) answers like a
# solved challenge for any address: 302, no-store, its cookie, its marker.
s=$(src 23); c=$(req "$s" "/.within.website/x/cmd/anubis/api/uss-cdn-probe?r=$RANDOM")
h=$(tr -d '\r' < "$T/hdr")
if [[ $c == 302 ]] && grep -qi '^cache-control: no-store' <<<"$h" && grep -qi '^set-cookie: uss_cdn_probe=1;' <<<"$h" && grep -qi '^x-uss-cdn-probe: 1' <<<"$h"; then
  ok "CDN probe: 302, no-store, its cookie and marker"
else bad "CDN probe answer" "$c $(grep -ciE '^(cache-control|set-cookie|x-uss-cdn-probe):' <<<"$h") of 3 headers"; fi

# 11. Loopback is exempt (local health checks).
c=$(for i in $(seq 8); do curl -sk --compressed -o /dev/null -w '%{http_code} ' --resolve "$XF:443:127.0.0.1" -H 'Cookie: xf_session=probe' "https://$XF/"; done)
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
  # a request over the AJAX limit is refused, not served unchecked
  s=$(src 21); n=$(first429 "$s" 80 "/index.php?members/1/tooltip" -H 'X-Requested-With: XMLHttpRequest')
  (( n >= 60 && n < 80 )) && ok "Anubis down: AJAX over its limit still gets 429 (after $n)" || bad "Anubis down: AJAX limit" "first 429 after $n"
  systemctl start "$ANUBIS_UNIT"; ANUBIS_STOPPED=""; sleep 1
else
  bad "Anubis fail-open scenario" "unit $ANUBIS_UNIT is not active"
fi

echo "---------------- $P passed, $F failed"
(( F == 0 ))
