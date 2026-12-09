#!/usr/bin/env bash
# Gladios (gladios.dev, nginx + njs) against the shipped Anubis gate on the
# XenForo audit vhost: the same nginx binary (njs loaded as a dynamic module
# in every arm), PHP and XenForo.  Arms, rotated every round:
#
#   off       no gate
#   anubis    the shipped gate (h5bp/anubis/enabled = available)
#   gl-gate   the shipped gate with Gladios as the verifier: same counter,
#             cache hand-off and exemptions; auth_request goes to Gladios's
#             njs HMAC check instead of Anubis, the challenge is Gladios's
#             static page
#   gl-stock  Gladios as its README installs it: include snippets/gladios.conf
#             in the server (every request without a pass gets the page);
#             loopback without a pass is bypassed like the gate's exemption
#
# Tiers (loopback wrk -t4 -c$CONNS -d${SECS}s, body marker checked first):
#   T1  guest cached /                  no cookie
#   T2  guest uncached /                xf_session=bench-bypass (exempt)
#   T3  pass holder uncached /          + the arm's pass cookie
#   T1p pass holder cached /            pass cookie only
#   T4  the challenge page              anubis: /.within.website/?redir=%2F
#                                       gl-stock: / as a non-exempt visitor
#   T5  new puzzle                      gl-stock: GET /.gladios/api/challenge
#   T6  verify a solution               anubis: pass-challenge; gl: POST verify
# CPU: cgroup usage_usec of nginx, PHP-FPM and Anubis per request.
set -Eeuo pipefail
export LC_ALL=C
(( EUID == 0 )) || { echo "run as root" >&2; exit 1; }
XF=${XF_DOMAIN:-xf.test.local}
ROUNDS=${ROUNDS:-5}
CONNS=${CONNS:-100}
SECS=${SECS:-10}
ARMS=${ARMS:-"off anubis gl-gate gl-stock"}
OUTDIR=${OUTDIR:-/root/gl/out}
G=/root/gl
NG=/etc/nginx
AD=$NG/h5bp/anubis
STAMP=$(date -u +%Y%m%d-%H%M%S)
RES=$OUTDIR/results-$STAMP.tsv
mkdir -p "$OUTDIR"
T=$(mktemp -d)
CG=/sys/fs/cgroup/system.slice
UNITS=${UNITS:-"nginx.service php8.5-fpm.service anubis.service"}

arm() { # name
  rm -f "$AD"/enabled/*.conf "$NG"/gl/http/*.conf "$NG"/gl/server/*.conf
  case $1 in
    off) ;;
    anubis) install -d "$AD/enabled"; cp "$AD"/available/*.conf "$AD/enabled/" ;;
    gl-gate)
      install -d "$AD/enabled"; cp "$G"/glgate/*.conf "$AD/enabled/"
      cp "$G/conf/http-gladios.conf" "$NG/gl/http/gladios.conf"
      cp "$G/conf/settings-gate.conf" /etc/gladios/settings.conf
      printf "include snippets/gladios-server.conf;\n" > "$NG/gl/server/gladios.conf" ;;
    gl-stock)
      cp "$G/conf/http-gladios.conf" "$NG/gl/http/gladios.conf"
      cp "$G/conf/settings-stock.conf" /etc/gladios/settings.conf
      cp "$G/conf/server-stock.conf" "$NG/gl/server/gladios.conf" ;;
  esac
  nginx -t -q 2>"$T/t" || { cat "$T/t" >&2; return 1; }
  nginx -s reload; sleep 3
}
restore() { arm off || true; rm -rf "$T"; }
trap restore EXIT
trap 'exit 130' INT TERM

cpu_usec() { local u s=0 v; for u in $UNITS; do v=$(awk '$1=="usage_usec"{print $2}' "$CG/$u/cpu.stat" 2>/dev/null || echo 0); s=$((s + v)); done; echo "$s"; }
unit_usec() { awk '$1=="usage_usec"{print $2}' "$CG/$1/cpu.stat" 2>/dev/null || echo 0; }

c6() { curl -sk --max-time 20 --resolve "$XF:443:127.0.0.1" -c "$T/jar" -b "$T/jar" -o "$T/body" -w '%{http_code}' "$@"; }

# Anubis pass for 127.0.0.1 (as bench-anubis.sh) and the solved pass-challenge URL
anubis_pass() {
  local ID RAND DIFF NONCE HASH
  rm -f "$T/jar"
  for _ in 1 2 3; do
    c6 "https://$XF/.within.website/?redir=%2F" >/dev/null
    read -r ID RAND DIFF < <(perl -0ne 'm{id="anubis_challenge" type="application/json">(.*?)</script>}s or exit 1; $j=$1; ($i)=$j=~/"id":"([^"]+)"/; ($r)=$j=~/"randomData":"([^"]+)"/; ($d)=$j=~/"difficulty":(\d+)/; print "$i $r $d\n"' "$T/body") || true
    read -r NONCE HASH < <(perl -MDigest::SHA=sha256_hex -e '($r,$d)=@ARGV; $z="0"x$d; for($n=0;;$n++){ $h=sha256_hex($r.$n); if(substr($h,0,$d) eq $z){print "$n $h\n"; last} }' "$RAND" "$DIFF") || true
    A_VERIFY="https://$XF/.within.website/x/cmd/anubis/api/pass-challenge?id=$ID&response=$HASH&nonce=$NONCE&redir=%2F&elapsedTime=900"
    c6 "$A_VERIFY" >/dev/null
    A_PASS=$(awk '$6=="uss_pass-auth"{print $7}' "$T/jar")
    [[ -n $A_PASS ]] && { A_DIFF=$DIFF; return 0; }
    sleep 1
  done
  return 1
}
# Gladios puzzle -> solution body "expires=..&nonce=.." and pass cookie
gl_pass() {
  local j ch d ex nonce code
  j=$(curl -sk --max-time 20 --resolve "$XF:443:127.0.0.1" "https://$XF/.gladios/api/challenge")
  read -r ch d ex < <(perl -e '$_=shift; ($c)=/"challenge":"([^"]+)"/; ($d)=/"difficulty":(\d+)/; ($e)=/"expires":(\d+)/; print "$c $d $e\n"' "$j")
  [[ -n $ch && -n $d ]] || { echo "no puzzle: ${j:0:80}" >&2; return 1; }
  nonce=$(perl -MDigest::SHA=sha256 -e '($c,$d)=@ARGV; sub b36{my $n=shift; my $s=""; do { $s=(0..9,"a".."z")[$n%36].$s; $n=int($n/36) } while $n; $s}
    for($n=0;;$n++){ $x=b36($n); $h=sha256($c.$x); $b=unpack("B*",$h); if($b=~/^0{$d}/){print $x; last} }' "$ch" "$d")
  G_BODY="expires=$ex&nonce=$nonce"; G_DIFF=$d
  rm -f "$T/gjar"
  code=$(curl -sk --max-time 20 --resolve "$XF:443:127.0.0.1" -c "$T/gjar" -o /dev/null -w '%{http_code}' -X POST --data "$G_BODY" "https://$XF/.gladios/api/verify")
  G_PASS=$(awk '$6=="gladios"{print $7}' "$T/gjar")
  [[ $code == 204 && -n $G_PASS ]]
}

# wrk Lua for the verify POST
cat > "$T/post.lua" <<'EOF'
wrk.method = "POST"
wrk.headers["Content-Type"] = "application/x-www-form-urlencoded"
wrk.body = os.getenv("G_BODY")
EOF

# run_tier arm round label url marker expect_code [header]
run_tier() {
  local a=$1 r=$2 label=$3 url=$4 marker=$5 want=$6 hdr=${7:-} lua=${8:-} code out rps p50 p99 non2xx c0 c1 n0 n1 p0 p1 a0 a1 reqs
  local args=(); [[ -n $hdr ]] && args=(-H "$hdr")
  local cargs=(); [[ -n $lua ]] && cargs=(-X POST --data "$G_BODY")
  code=$(curl -sk --max-time 20 --resolve "$XF:443:127.0.0.1" "${args[@]}" "${cargs[@]}" -o "$T/g" -w '%{http_code}' "$url")
  if [[ $code != "$want" ]] || { [[ -n $marker ]] && ! grep -qF -- "$marker" "$T/g"; }; then
    printf '%s\t%s\t%s\t0\t0\t0\tGATE-%s\t0\t0\t0\t0\t%s\n' "$a" "$r" "$label" "$code" "$(stat -c %s "$T/g")" >> "$RES"
    printf '%-8s r%s %-3s GATE: got %s (want %s, marker %s)\n' "$a" "$r" "$label" "$code" "$want" "$marker"; return 0
  fi
  for _ in $(seq 30); do curl -sk -o /dev/null --resolve "$XF:443:127.0.0.1" "${args[@]}" "${cargs[@]}" "$url"; done
  local wargs=(); [[ -n $lua ]] && wargs=(-s "$T/post.lua")
  c0=$(cpu_usec); n0=$(unit_usec nginx.service); p0=$(unit_usec php8.5-fpm.service); a0=$(unit_usec anubis.service)
  out=$(G_BODY=${G_BODY:-} wrk -t4 -c"$CONNS" -d"${SECS}s" --latency "${args[@]}" "${wargs[@]}" "$url" 2>&1)
  c1=$(cpu_usec); n1=$(unit_usec nginx.service); p1=$(unit_usec php8.5-fpm.service); a1=$(unit_usec anubis.service)
  rps=$(awk '/^Requests\/sec/ { print $2 }' <<<"$out")
  reqs=$(awk '/requests in/ { print $1 }' <<<"$out")
  p50=$(awk '$1 == "50%" { print $2 }' <<<"$out")
  p99=$(awk '$1 == "99%" { print $2 }' <<<"$out")
  non2xx=$(awk '/Non-2xx/ { print $NF }' <<<"$out"); non2xx=${non2xx:-0}
  # CPU microseconds per request: all three units, then nginx, php, anubis
  local us=$(( (c1 - c0) / (reqs > 0 ? reqs : 1) )) usn usp usa
  usn=$(awk -v a="$n0" -v b="$n1" -v q="$reqs" 'BEGIN{printf "%.1f", (b-a)/q}')
  usp=$(awk -v a="$p0" -v b="$p1" -v q="$reqs" 'BEGIN{printf "%.1f", (b-a)/q}')
  usa=$(awk -v a="$a0" -v b="$a1" -v q="$reqs" 'BEGIN{printf "%.1f", (b-a)/q}')
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$a" "$r" "$label" "$rps" "$p50" "$p99" "$non2xx" "$us" "$usn" "$usp" "$usa" "$(stat -c %s "$T/g")" >> "$RES"
  printf '%-8s r%s %-3s %10s req/s  p50 %-8s p99 %-8s non2xx %-6s cpu %s us/req (nginx %s php %s anubis %s)\n' "$a" "$r" "$label" "$rps" "$p50" "$p99" "$non2xx" "$us" "$usn" "$usp" "$usa"
}

tiers_for() { # arm round
  local a=$1 r=$2 P
  run_tier "$a" "$r" T1 "https://$XF/" 'id="XF"' 200
  run_tier "$a" "$r" T2 "https://$XF/" 'data-logged-in="false"' 200 "Cookie: xf_session=bench-bypass"
  case $a in
    anubis) P="uss_pass-auth=$A_PASS" ;;
    gl-*)   P="gladios=$G_PASS" ;;
    *)      P="" ;;
  esac
  if [[ -n $P ]]; then
    run_tier "$a" "$r" T3 "https://$XF/" 'data-logged-in="false"' 200 "Cookie: xf_session=bench-bypass; $P"
    run_tier "$a" "$r" T1p "https://$XF/" 'id="XF"' 200 "Cookie: $P"
  fi
  case $a in
    anubis)
      run_tier "$a" "$r" T4 "https://$XF/.within.website/?redir=%2F" 'id="anubis_challenge"' 429 ;;
    gl-stock)
      run_tier "$a" "$r" T4 "https://$XF/" '/.gladios/gladios.js' 200 "X-Gl-Visitor: 1"
      run_tier "$a" "$r" T5 "https://$XF/.gladios/api/challenge" '"challenge":' 200
      run_tier "$a" "$r" T6 "https://$XF/.gladios/api/verify" '' 204 "" lua ;;
  esac
}

echo "# bench-gladios $STAMP rounds=$ROUNDS conns=$CONNS secs=$SECS arms=$ARMS" | tee "$OUTDIR/run-$STAMP.log"
printf 'arm\tround\ttier\trps\tp50\tp99\tnon2xx\tcpu_us\tnginx_us\tphp_us\tanubis_us\tbytes\n' > "$RES"
systemctl stop setup-build-refresh.timer >/dev/null 2>&1 || true
arm anubis; anubis_pass || { echo "no Anubis pass" >&2; exit 1; }
echo "anubis difficulty $A_DIFF"
arm gl-stock; gl_pass || { echo "no Gladios pass" >&2; exit 1; }
echo "gladios difficulty $G_DIFF"
read -ra A <<<"$ARMS"; n=${#A[@]}
for (( r = 1; r <= ROUNDS; r++ )); do
  for (( i = 0; i < n; i++ )); do
    a=${A[$(( (i + r - 1) % n ))]}
    arm "$a"
    # puzzles live 300 s and Anubis challenges are per round: renew before use
    [[ $a == gl-* ]] && gl_pass
    [[ $a == anubis ]] && anubis_pass
    tiers_for "$a" "$r"
  done
done 2>&1 | tee -a "$OUTDIR/run-$STAMP.log"

echo "== medians (min-max) over $ROUNDS rounds; $RES"
awk -F'\t' 'NR > 1 && $7 !~ /GATE/ {
  k = $3 "\t" $1; n[k]++; rps[k, n[k]] = $4; cpu[k, n[k]] = $8
  v = $6; ms = v + 0; if (v ~ /us$/) ms /= 1000; else if (v ~ /[^m]s$/) ms *= 1000; p99[k, n[k]] = ms
}
function sorta(a, k, c, x,   i, j, t) { for (i = 1; i <= c; i++) x[i] = a[k, i]
  for (i = 1; i <= c; i++) for (j = i + 1; j <= c; j++) if (x[j] < x[i]) { t = x[i]; x[i] = x[j]; x[j] = t } }
function med(a, k, c,   x) { sorta(a, k, c, x); return (c % 2) ? x[(c + 1) / 2] : (x[c / 2] + x[c / 2 + 1]) / 2 }
function mn(a, k, c,   x) { sorta(a, k, c, x); return x[1] }
function mx(a, k, c,   x) { sorta(a, k, c, x); return x[c] }
END { for (k in n) printf "%s\t%.0f (%.0f-%.0f) req/s\tp99 %.2f (%.2f-%.2f) ms\tcpu %.0f us/req\t(n=%d)\n", k,
  med(rps, k, n[k]), mn(rps, k, n[k]), mx(rps, k, n[k]), med(p99, k, n[k]), mn(p99, k, n[k]), mx(p99, k, n[k]), med(cpu, k, n[k]), n[k] }' "$RES" | sort | tee -a "$OUTDIR/run-$STAMP.log"
