#!/usr/bin/env bash
# ARM_CMD for ab-rounds.sh (1.22.58): OPcache tracing-JIT trace limits.
#   base      the managed profile (no drop-in)
#   r8k       jit_max_root_traces 8192, side 512, exit counters 32768
#   r32k      jit_max_root_traces 32768, side 1024, exit counters 65536
# Each arm restarts php-fpm (the JIT buffer starts empty in every arm) and
# warms it for WARM_S seconds (default 40) with the uncached guest, member
# home and member thread pages, so traces are compiled before the tiers run.
set -Eeuo pipefail
ARM=${1:?arm}
V=$(tr -d '[:space:]' < /etc/php/setup-active)
D=/etc/php/$V/fpm/conf.d/zzz-audit.ini
case $ARM in
  base) rm -f "$D" ;;
  r8k)  printf '; audit arm r8k\nopcache.jit_max_root_traces = 8192\nopcache.jit_max_side_traces = 512\nopcache.jit_max_exit_counters = 32768\n' > "$D" ;;
  r32k) printf '; audit arm r32k\nopcache.jit_max_root_traces = 32768\nopcache.jit_max_side_traces = 1024\nopcache.jit_max_exit_counters = 65536\n' > "$D" ;;
  *) echo "unknown arm $ARM" >&2; exit 2 ;;
esac
[[ -f $D ]] && chmod 644 "$D"
systemctl restart "php$V-fpm"
for _ in $(seq 1 30); do curl -sk -o /dev/null -w '%{http_code}' https://xf.test.local/ | grep -q 200 && break; sleep 1; done
T=$(cat /root/audit/cookies/xf-thread.url)
M=$(awk -F'\t' '$1 == "xf-member" { print $2 }' /root/audit/cookies/cookies.tsv)
W=${WARM_S:-40}
wrk -t2 -c32 -d"${W}s" -H 'Accept-Encoding: gzip, br' -H 'Cookie: xf_session=bench-bypass' https://xf.test.local/ >/dev/null 2>&1 &
wrk -t2 -c32 -d"${W}s" -H 'Accept-Encoding: gzip, br' -H "Cookie: $M" https://xf.test.local/ >/dev/null 2>&1 &
wrk -t2 -c32 -d"${W}s" -H 'Accept-Encoding: gzip, br' -H "Cookie: $M" "$T" >/dev/null 2>&1 &
wait
echo "arm $ARM ready"
