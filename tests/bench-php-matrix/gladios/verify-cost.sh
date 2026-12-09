#!/usr/bin/env bash
# One challenge round trip per iteration, sequential, loopback: fetch the
# challenge, solve it (perl, not timed), send the answer (timed with curl,
# CPU of nginx and Anubis read around it).  ARM: anubis | gladios.
set -Eeuo pipefail
XF=${XF_DOMAIN:-xf.test.local}; K=${K:-200}; ARM=${1:?anubis|gladios}
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
CG=/sys/fs/cgroup/system.slice
u() { awk '$1=="usage_usec"{print $2}' "$CG/$1/cpu.stat"; }
c() { curl -sk --max-time 20 --resolve "$XF:443:127.0.0.1" "$@"; }
tv=(); cn=0; ca=0; ok=0
for (( i = 0; i < K; i++ )); do
  rm -f "$T/jar"
  if [[ $ARM == anubis ]]; then
    n0=$(u nginx.service); a0=$(u anubis.service)
    c -c "$T/jar" -b "$T/jar" -o "$T/body" "https://$XF/.within.website/?redir=%2F"
    n1=$(u nginx.service); a1=$(u anubis.service)
    read -r ID RAND DIFF < <(perl -0ne 'm{id="anubis_challenge" type="application/json">(.*?)</script>}s or exit 1; $j=$1; ($i)=$j=~/"id":"([^"]+)"/; ($r)=$j=~/"randomData":"([^"]+)"/; ($d)=$j=~/"difficulty":(\d+)/; print "$i $r $d\n"' "$T/body")
    read -r NONCE HASH < <(perl -MDigest::SHA=sha256_hex -e '($r,$d)=@ARGV; $z="0"x$d; for($n=0;;$n++){ $h=sha256_hex($r.$n); if(substr($h,0,$d) eq $z){print "$n $h\n"; last} }' "$RAND" "$DIFF")
    n2=$(u nginx.service); a2=$(u anubis.service)
    r=$(c -c "$T/jar" -b "$T/jar" -o /dev/null -w '%{http_code} %{time_total}' "https://$XF/.within.website/x/cmd/anubis/api/pass-challenge?id=$ID&response=$HASH&nonce=$NONCE&redir=%2F&elapsedTime=900")
    n3=$(u nginx.service); a3=$(u anubis.service)
    grep -q uss_pass-auth "$T/jar" && ok=$((ok+1))
  else
    n0=$(u nginx.service); a0=$(u anubis.service)
    j=$(c "https://$XF/.gladios/api/challenge")
    n1=$(u nginx.service); a1=$(u anubis.service)
    read -r ch d ex < <(perl -e '$_=shift; ($c)=/"challenge":"([^"]+)"/; ($d)=/"difficulty":(\d+)/; ($e)=/"expires":(\d+)/; print "$c $d $e\n"' "$j")
    nonce=$(perl -MDigest::SHA=sha256 -e '($c,$d)=@ARGV; sub b36{my $n=shift; my $s=""; do { $s=(0..9,"a".."z")[$n%36].$s; $n=int($n/36) } while $n; $s}
      for($n=0;;$n++){ $x=b36($n); $b=unpack("B*",sha256($c.$x)); if($b=~/^0{$d}/){print $x; last} }' "$ch" "$d")
    n2=$(u nginx.service); a2=$(u anubis.service)
    r=$(c -c "$T/jar" -o /dev/null -w '%{http_code} %{time_total}' -X POST --data "expires=$ex&nonce=$nonce" "https://$XF/.gladios/api/verify")
    n3=$(u nginx.service); a3=$(u anubis.service)
    grep -q $'\tgladios\t' "$T/jar" && ok=$((ok+1))
  fi
  tv+=("${r#* }")
  cn=$((cn + (n1 - n0) + (n3 - n2))); ca=$((ca + (a1 - a0) + (a3 - a2)))
done
med=$(printf '%s\n' "${tv[@]}" | sort -n | awk '{a[NR]=$1} END {printf "%.2f", a[int((NR+1)/2)]*1000}')
p90=$(printf '%s\n' "${tv[@]}" | sort -n | awk '{a[NR]=$1} END {printf "%.2f", a[int(NR*0.9)]*1000}')
printf '%s\tK=%d\tpasses=%d\tverify_ms_median=%s\tverify_ms_p90=%s\tcpu_us_per_roundtrip nginx=%d anubis=%d\n' "$ARM" "$K" "$ok" "$med" "$p90" $((cn / K)) $((ca / K))
