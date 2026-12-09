#!/usr/bin/env bash
# Behaviour of Gladios on the XenForo audit vhost, in the arm that is active
# (gl-stock or gl-gate, bench-gladios.sh arm()), with anubis-probe.sh's
# method: each scenario from its own 2001:db8 /64 on lo.  Prints PASS/INFO
# lines: INFO records a behaviour (not a defect) for the comparison table.
set -u
XF=${XF_DOMAIN:-xf.test.local}
ARM=${1:?gl-stock|gl-gate}
T=$(mktemp -d); NET=2001:db8:$(printf %x $((RANDOM % 65536))); DST=2001:db8:fffe::1; ADDRS=("$DST")
cleanup() { local a; for a in "${ADDRS[@]}"; do ip -6 addr del "$a/128" dev lo 2>/dev/null || true; done; rm -rf "$T"; }
trap cleanup EXIT
ip -6 addr add "$DST/128" dev lo nodad 2>/dev/null || true
src() { local a; a=$NET:$(printf %x "$1")::1; ip -6 addr add "$a/128" dev lo nodad 2>/dev/null || true; ADDRS+=("$a"); printf %s "$a"; }
sleep 1
req() { local s=$1 p=$2; shift 2; [[ $p == @BUST ]] && p="/?probe=$RANDOM$RANDOM"
  curl -sk --max-time 20 --interface "$s" --resolve "$XF:443:[$DST]" -o "$T/body" -D "$T/hdr" -w '%{http_code}' "$@" "https://$XF$p"; }
isch() { grep -q '/.gladios/gladios.js' "$T/body" && echo CH || echo PAGE; }
codes() { local s=$1 n=$2 p=$3 i out=; shift 3; for (( i = 0; i < n; i++ )); do out+="$(req "$s" "$p" "$@")/$(isch) "; done; printf %s "${out% }"; }
say() { printf '%-5s %-58s %s\n' "$1" "$2" "$3"; }
MEMBER=(-H 'Cookie: xf_session=probe')
STATIC=/js/xf/action.min.js

solve() { # src -> sets PASS (cookie value) for that address's network
  local s=$1 j ch d ex nonce c
  j=$(curl -sk --interface "$s" --resolve "$XF:443:[$DST]" "https://$XF/.gladios/api/challenge")
  read -r ch d ex < <(perl -e '$_=shift; ($c)=/"challenge":"([^"]+)"/; ($d)=/"difficulty":(\d+)/; ($e)=/"expires":(\d+)/; print "$c $d $e\n"' "$j")
  [[ -n $ch && -n $d ]] || { echo "no puzzle: ${j:0:80}" >&2; return 1; }
  nonce=$(perl -MDigest::SHA=sha256 -e '($c,$d)=@ARGV; sub b36{my $n=shift; my $s=""; do { $s=(0..9,"a".."z")[$n%36].$s; $n=int($n/36) } while $n; $s}
    for($n=0;;$n++){ $x=b36($n); $b=unpack("B*",sha256($c.$x)); if($b=~/^0{$d}/){print "$x $n"; last} }' "$ch" "$d")
  HASHES=${nonce#* }; nonce=${nonce% *}
  rm -f "$T/jar"
  c=$(curl -sk --interface "$s" --resolve "$XF:443:[$DST]" -c "$T/jar" -D "$T/vh" -o /dev/null -w '%{http_code}' -X POST --data "expires=$ex&nonce=$nonce" "https://$XF/.gladios/api/verify")
  PASS=$(awk '$6=="gladios"{print $7}' "$T/jar")
  SETC=$(grep -i '^set-cookie' "$T/vh" | tr -d '\r')
  VCODE=$c
}

echo "################ Gladios behaviour, arm $ARM ($XF)"
s=$(src 1); say INFO "static file, fresh visitor x3" "$(codes "$s" 3 "$STATIC")"
s=$(src 2); say INFO "uncached member page x6 (no pass)" "$(codes "$s" 6 / "${MEMBER[@]}")"
grep -i '^cache-control' "$T/hdr" | tr -d '\r' | sed 's/^/      last answer: /'
s=$(src 3); say INFO "guest MISS x6 (no pass)" "$(codes "$s" 6 @BUST)"
w=$(src 30); req "$w" / >/dev/null; req "$w" / >/dev/null; req "$w" / >/dev/null
s=$(src 31); say INFO "guest cache HIT x4 (fresh visitor)" "$(codes "$s" 4 /)"
s=$(src 4); t0=$(date +%s%N); solve "$s"; t1=$(date +%s%N)
say INFO "solve (perl, 1 thread) + verify" "verify $VCODE, $HASHES hashes, $(( (t1 - t0) / 1000000 )) ms"
say INFO "pass cookie" "${SETC:0:160}"
say INFO "10 member pages with the pass" "$(codes "$s" 10 / -H "Cookie: xf_session=probe; gladios=$PASS")"
say INFO "3 guest MISSes with the pass" "$(codes "$s" 3 @BUST -H "Cookie: gladios=$PASS")"
s4b=${s%::1}::2; ip -6 addr add "$s4b/128" dev lo nodad 2>/dev/null || true; ADDRS+=("$s4b")
say INFO "pass from another address in the same /64 x3" "$(codes "$s4b" 3 / -H "Cookie: xf_session=probe; gladios=$PASS")"
s5=$(src 5); say INFO "pass replayed from another /64 x2" "$(codes "$s5" 2 / -H "Cookie: xf_session=probe; gladios=$PASS")"
s6=$(src 6); say INFO "forged pass-shaped cookie x2" "$(codes "$s6" 2 / -H "Cookie: xf_session=probe; gladios=9999999999.AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")"
say INFO "strike log lines for that /64" "$(grep -c "${s6%%::*}" /var/log/nginx/gladios-strikes.log 2>/dev/null)"
s7=$(src 7); say INFO "guest POST (no pass)" "$(codes "$s7" 1 '/index.php?misc/style' -X POST -d a=b)"
s8=$(src 8); say INFO "missing .php x3 (no pass)" "$(codes "$s8" 3 /probe-missing.php)"
s9=$(src 9); say INFO "/job.php x3 (no pass)" "$(codes "$s9" 3 /job.php)"
s10=$(src 10); c=$(for i in $(seq 40); do curl -sk -o /dev/null -w '%{http_code} ' --interface "$s10" --resolve "$XF:443:[$DST]" "https://$XF/.gladios/api/challenge"; done)
say INFO "/.gladios/api/challenge x40 (limiter 60/min burst 30)" "$(tr ' ' '\n' <<<"$c" | sort | uniq -c | tr -s ' \n' ' ')"
c=$(for i in $(seq 6); do curl -sk -o /dev/null -w '%{http_code} ' --resolve "$XF:443:127.0.0.1" -H 'Cookie: xf_session=probe' "https://$XF/"; done)
say INFO "loopback member pages x6" "$c"
# a search-engine crawler address (the gate's seo-bots geo list)
s12=$(src 12)
printf '%s::/64 1;\n' "${s12%%::*}" > /etc/nginx/h5bp/anubis/seo-bots-probe.geo; nginx -t -q && nginx -s reload; sleep 2
say INFO "address on the crawler list: member page x6" "$(codes "$s12" 6 / "${MEMBER[@]}")"
rm -f /etc/nginx/h5bp/anubis/seo-bots-probe.geo; nginx -s reload; sleep 1
# fail-closed: a broken setting (secret under 32 characters)
cp -p /etc/gladios/secret.conf "$T/secret"
printf 'js_var $gladios_secret "short";\n' > /etc/gladios/secret.conf; nginx -t -q && nginx -s reload; sleep 2
s11=$(src 11); say INFO "broken secret: member page with a valid pass" "$(codes "$s" 2 / -H "Cookie: xf_session=probe; gladios=$PASS")"
say INFO "broken secret: puzzle API" "$(curl -sk -o /dev/null -w '%{http_code}' --interface "$s11" --resolve "$XF:443:[$DST]" "https://$XF/.gladios/api/challenge")"
cat "$T/secret" > /etc/gladios/secret.conf; nginx -t -q && nginx -s reload; sleep 2
say INFO "secret restored: member page with the pass" "$(codes "$s" 1 / -H "Cookie: xf_session=probe; gladios=$PASS")"
ps -o rss=,cmd= -C nginx | awk '{s+=$1; n++} END {printf "      nginx RSS total %.1f MiB over %d processes\n", s/1024, n}'
