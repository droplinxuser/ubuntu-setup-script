#!/usr/bin/env bash
# A/B of the Anubis gate (setup.sh --nginx anubis=on, 1.22.51) on the
# XenForo audit vhost: the same nginx, PHP and Anubis, with the gate's nginx
# includes present (on), removed (off) or taken from another set (ARMS),
# the arm order rotated every round.  Anubis keeps running in every arm;
# only nginx's path changes.
#
#   T1 guest cached /        loopback; a HIT is served before the gate
#   T2 guest uncached /      loopback (trusted: never challenged), so the
#                            gate's maps and limit_req run but never limit
#   T3 pass holder uncached  loopback with a solved uss_pass-auth cookie: one
#                            auth_request to Anubis per page, the path of
#                            every visitor who passed the challenge (the
#                            cookie is routed to the gate before any limit;
#                            the check URL itself is internal: 404 outside
#                            the auth_request, checked once)
# Each tier: gate (status and marker), warm-up, wrk -t4 -c<C> -d<S>s
# --latency.  Output: OUTDIR/results-STAMP.tsv (arm round tier rps p50 p99
# non2xx) and the per-arm medians on stdout.
#
#   T4 member + pass       loopback, a logged-in member (MEMBER_COOKIE:
#                            xf_user/xf_session from a real login) with the
#                            pass cookie: the gate path of a member
#   T5 member, no pass     the same member without the pass cookie
#                            (loopback: exempt, so maps only)
# ARMS (default "off on"): "on" copies available/, "off" empties enabled/,
# any other NAME copies available-NAME/ (e.g. the previous release's gate
# files for an old-vs-new A/B).  The arm order rotates every round.
#
# Usage (root, on the bench host; wrk installed; PLAIN=1 deploy-xf.sh):
#   ROUNDS=5 CONNS=100 SECS=10 [ARMS="off old on"] [MEMBER_COOKIE=...] bench-anubis.sh
set -Eeuo pipefail
export LC_ALL=C
(( EUID == 0 )) || { echo "run as root" >&2; exit 1; }
command -v wrk >/dev/null || { echo "wrk is not installed" >&2; exit 1; }
XF=${XF_DOMAIN:-xf.test.local}
ROUNDS=${ROUNDS:-5}
CONNS=${CONNS:-100}
SECS=${SECS:-10}
ARMS=${ARMS:-off on}
MEMBER_COOKIE=${MEMBER_COOKIE:-}
OUTDIR=${OUTDIR:-/root/audit/bench-anubis}
NGINX_DIR=${NGINX_DIR:-/etc/nginx}
NGINX=${NGINX:-nginx}
D=$NGINX_DIR/h5bp/anubis
STAMP=$(date -u +%Y%m%d-%H%M%S)
RES=$OUTDIR/results-$STAMP.tsv
mkdir -p "$OUTDIR"
[[ -d $D/available ]] || { echo "no $D/available: nginx tree without the gate" >&2; exit 1; }
systemctl is-active --quiet anubis || { echo "anubis.service is not running" >&2; exit 1; }
getent hosts "$XF" | grep -q '^127\.0\.0\.1' || { echo "$XF must resolve to 127.0.0.1 (/etc/hosts)" >&2; exit 1; }

WAS_ON=0; compgen -G "$D/enabled/*.conf" >/dev/null && WAS_ON=1
T=$(mktemp -d)
restore() {
  if (( WAS_ON )); then arm on; else arm off; fi
  rm -rf "$T"
}
arm() { # on|off|NAME (available-NAME/)
  rm -f "$D"/enabled/*.conf
  case $1 in
    off) ;;
    on) install -d "$D/enabled"; cp "$D"/available/*.conf "$D/enabled/" ;;
    *) [[ -d $D/available-$1 ]] || { echo "no $D/available-$1" >&2; exit 1; }
       install -d "$D/enabled"; cp "$D/available-$1"/*.conf "$D/enabled/" ;;
  esac
  "$NGINX" -t -q && "$NGINX" -s reload; sleep 2
}
trap restore EXIT
trap 'exit 130' INT TERM
systemctl stop setup-build-refresh.timer >/dev/null 2>&1 || true

# The pass cookie for 127.0.0.1 (solved once, bound to it).  Loopback never
# counts, but a pass cookie is routed to the gate before any counter, so a
# loopback pass holder takes the same path as any other (auth_request).
arm on
c6() { curl -sk --max-time 20 -c "$T/jar" -b "$T/jar" -o "$T/body" -w '%{http_code}' "$@"; }
PASS=""
for _ in 1 2 3; do
  c6 "https://$XF/.within.website/?redir=%2F" >/dev/null
  read -r ID RAND DIFF < <(perl -0ne 'm{id="anubis_challenge" type="application/json">(.*?)</script>}s or exit 1; $j=$1; ($i)=$j=~/"id":"([^"]+)"/; ($r)=$j=~/"randomData":"([^"]+)"/; ($d)=$j=~/"difficulty":(\d+)/; print "$i $r $d\n"' "$T/body") || true
  read -r NONCE HASH < <(perl -MDigest::SHA=sha256_hex -e '($r,$d)=@ARGV; $z="0"x$d; for($n=0;;$n++){ $h=sha256_hex($r.$n); if(substr($h,0,$d) eq $z){print "$n $h\n"; last} }' "$RAND" "$DIFF") || true
  c6 "https://$XF/.within.website/x/cmd/anubis/api/pass-challenge?id=$ID&response=$HASH&nonce=$NONCE&redir=%2F&elapsedTime=900" >/dev/null
  PASS=$(awk '$6=="uss_pass-auth"{print $7}' "$T/jar")
  [[ -n $PASS ]] && break
  sleep 1
done
[[ -n $PASS ]] || { echo "could not obtain a pass cookie" >&2; exit 1; }
code=$(curl -sk --max-time 20 -o /dev/null -w '%{http_code}' -H "Cookie: uss_pass-auth=$PASS" \
  "https://$XF/.within.website/x/cmd/anubis/api/check")
[[ $code == 404 ]] || { echo "the check URL answered $code from outside (want 404: internal)" >&2; exit 1; }

# tier LABEL URL MARKER CONNECT [header...]
TIERS=(
  "T1|https://$XF/|id=\"XF\"|127.0.0.1"
  "T2|https://$XF/|data-logged-in=\"false\"|127.0.0.1|Cookie: xf_session=bench-bypass"
  "T3|https://$XF/|data-logged-in=\"false\"|127.0.0.1|Cookie: xf_session=bench-bypass; uss_pass-auth=$PASS"
)
if [[ -n $MEMBER_COOKIE ]]; then
  TIERS+=("T4|https://$XF/|data-logged-in=\"true\"|127.0.0.1|Cookie: $MEMBER_COOKIE; uss_pass-auth=$PASS"
          "T5|https://$XF/|data-logged-in=\"true\"|127.0.0.1|Cookie: $MEMBER_COOKIE")
fi
# wrk connects to the URL's host: T2/T3 use the address with a Host header.
run_tier() { # arm round spec
  local a=$1 r=$2 label url marker conn hdr code out wurl rps p50 p99 non2xx
  IFS='|' read -r label url marker conn hdr <<<"$3"
  local args=(); [[ -n $hdr ]] && args=(-H "$hdr")
  code=$(curl -sk --max-time 20 ${conn:+--resolve "$XF:443:$conn"} "${args[@]}" -o "$T/g" -w '%{http_code}' "$url")
  if [[ $code != 200 ]] || { [[ -n $marker ]] && ! grep -qF "$marker" "$T/g"; }; then
    printf '%s\t%s\t%s\t0\t0\t0\tGATE-%s\n' "$a" "$r" "$label" "$code" >> "$RES"; return 0
  fi
  wurl=$url
  local hargs=(); [[ -n $hdr ]] && hargs=(-H "$hdr")
  for _ in $(seq 50); do curl -sk -o /dev/null ${conn:+--resolve "$XF:443:$conn"} "${hargs[@]}" "$url"; done
  out=$(wrk -t4 -c"$CONNS" -d"${SECS}s" --latency "${args[@]}" "$wurl" 2>&1)
  rps=$(awk '/^Requests\/sec/ { print $2 }' <<<"$out")
  p50=$(awk '$1 == "50%" { print $2 }' <<<"$out")
  p99=$(awk '$1 == "99%" { print $2 }' <<<"$out")
  non2xx=$(awk '/Non-2xx/ { print $NF }' <<<"$out"); non2xx=${non2xx:-0}
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$a" "$r" "$label" "$rps" "$p50" "$p99" "$non2xx" >> "$RES"
  printf '%-4s r%s %s  %10s req/s  p50 %-8s p99 %-8s non2xx %s\n' "$a" "$r" "$label" "$rps" "$p50" "$p99" "$non2xx"
}
printf 'arm\tround\ttier\trps\tp50\tp99\tnon2xx\n' > "$RES"
for (( r = 1; r <= ROUNDS; r++ )); do
  read -ra al <<<"$ARMS"; order=()
  for (( i = 0; i < ${#al[@]}; i++ )); do order+=("${al[(i + r - 1) % ${#al[@]}]}"); done
  for a in "${order[@]}"; do
    arm "$a"
    for spec in "${TIERS[@]}"; do run_tier "$a" "$r" "$spec"; done
  done
done

echo "== medians ($ROUNDS rounds, -c$CONNS, ${SECS}s; $RES)"
awk -F'\t' 'NR > 1 && $7 == "0" {
  k = $3 "\t" $1; n[k]++; rps[k, n[k]] = $4
  v = $6; ms = v + 0; if (v ~ /us$/) ms /= 1000; else if (v ~ /[^m]s$/) ms *= 1000; p99[k, n[k]] = ms
}
function med(a, k, c,   i, j, t, x) { for (i = 1; i <= c; i++) x[i] = a[k, i]
  for (i = 1; i <= c; i++) for (j = i + 1; j <= c; j++) if (x[j] < x[i]) { t = x[i]; x[i] = x[j]; x[j] = t }
  return (c % 2) ? x[(c + 1) / 2] : (x[c / 2] + x[c / 2 + 1]) / 2 }
END { for (k in n) printf "%s\t%.0f req/s\tp99 %.2f ms\t(n=%d)\n", k, med(rps, k, n[k]), med(p99, k, n[k]), n[k] }' "$RES" | sort
