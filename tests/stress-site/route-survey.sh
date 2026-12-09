#!/usr/bin/env bash
# Route survey of the XenForo audit vhost (1.22.58): one short loopback wrk
# per route, so a route much slower than its class (static file, cached
# page, nginx-answered deny or redirect) stands out.  Each row: status and
# X-Cache-Status of one request, response bytes, req/s, p99.
#
# Usage (root, on the bench host): route-survey.sh [CONNS] [SECS] [EXTRA_URL...]
#   Defaults: 32 connections, 5 s.  SURVEY_AE="gzip, deflate, br, zstd"
#   sends a browser Accept-Encoding with every request (default: none).  The thread URL comes from
#   /root/audit/cookies/xf-thread.url (seed-xf.sh).  Pin the clock first.
set -Eeuo pipefail
C=${1:-32}; S=${2:-5}; shift 2 2>/dev/null || shift $#
B=https://xf.test.local
T=$(cat /root/audit/cookies/xf-thread.url 2>/dev/null || echo "$B/threads/missing.1/")
command -v wrk >/dev/null || { echo "wrk is not installed" >&2; exit 1; }
ae=(); [[ -n ${SURVEY_AE:-} ]] && ae=(-H "Accept-Encoding: $SURVEY_AE")
css=$(curl -sk "$B/" | grep -o '/css\.php?css=[^"]*' | head -n1 | sed 's/&amp;/\&/g')
js=$(curl -sk "$B/" | grep -o '/js/[^"?]*\.js' | head -n1)
routes=(
  "home (cached)|$B/"
  "thread (cached)|$T"
  "thread page 2 (cached)|${T%/}/page-2"
  "forum list (cached)|$B/forums/"
  "whats-new (cached)|$B/whats-new/"
  "members (cached)|$B/members/"
  "css.php (cached)|$B${css:-/css.php}"
  "static js|$B${js:-/js/xf/preamble.min.js}"
  "static missing js|$B/js/xf/nope-$RANDOM.js"
  "robots.txt|$B/robots.txt"
  "favicon.ico|$B/favicon.ico"
  "webmanifest.php|$B/webmanifest.php"
  "sitemap.xml redirect|$B/sitemap.xml"
  "unknown page (XF 404)|$B/no-such-page/"
  "login (never cached)|$B/login/"
  "search form|$B/search/"
  "denied src/|$B/src/config.php"
  "denied dotfile|$B/.env"
  "denied wp-login probe|$B/wp-login.php"
  "http->https redirect|http://xf.test.local/"
)
for u in "$@"; do routes+=("extra|$u"); done
printf '| Route | Status | Cache | Bytes | req/s | p99 |\n|---|---|---|---:|---:|---:|\n'
for r in "${routes[@]}"; do
  label=${r%%|*}; url=${r#*|}
  # Prime twice (fastcgi_cache_min_uses 2), then read status and cache state.
  curl -sk "${ae[@]}" -o /dev/null "$url" || true; curl -sk "${ae[@]}" -o /dev/null "$url" || true
  hdr=$(curl -sk "${ae[@]}" -o /dev/null -D - -w 'BYTES %{size_download}\n' "$url" 2>/dev/null || true)
  st=$(awk 'NR == 1 { print $2 }' <<<"$hdr")
  cs=$(awk 'tolower($1) == "x-cache-status:" { gsub(/\r/, ""); print $2 }' <<<"$hdr")
  by=$(awk '$1 == "BYTES" { print $2 }' <<<"$hdr")
  out=$(wrk -t4 -c"$C" -d"${S}s" --latency "${ae[@]}" "$url" 2>&1 || true)
  rps=$(awk '/^Requests\/sec/ { printf "%.0f", $2 }' <<<"$out")
  p99=$(awk '$1 == "99%" { print $2 }' <<<"$out")
  printf '| %s | %s | %s | %s | %s | %s |\n' "$label" "${st:--}" "${cs:--}" "${by:--}" "${rps:-0}" "${p99:--}"
done
