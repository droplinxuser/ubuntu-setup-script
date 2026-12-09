#!/usr/bin/env bash
# ARM_CMD for the 1.22.58 release A/B (ab-rounds.sh): the nginx tree of each
# release (arm-tree.sh snapshots) plus its PHP JIT trace limits.
#   ARM = a saved tree name (arm-tree.sh save NAME), with a suffix:
#     NAME:php-default  zzz-audit.ini pins PHP's own limits (1024/128/8192),
#                       the profile of 1.22.57 and earlier
#     NAME              no drop-in: the managed profile as --optimize wrote it
# php-fpm restarts in both arms (an empty JIT buffer each time) and
# arm-jit-limits.sh's warm-up runs, so neither arm starts warmer.
set -Eeuo pipefail
ARM=${1:?arm}
H=$(cd "$(dirname "$0")" && pwd)
TREE=${ARM%%:*}
V=$(tr -d '[:space:]' < /etc/php/setup-active)
D=/etc/php/$V/fpm/conf.d/zzz-audit.ini
bash "$H/arm-tree.sh" "$TREE"
if [[ $ARM == *:php-default ]]; then
  printf '; audit arm: PHP default trace limits\nopcache.jit_max_root_traces = 1024\nopcache.jit_max_side_traces = 128\nopcache.jit_max_exit_counters = 8192\n' > "$D"
  chmod 644 "$D"
else
  rm -f "$D"
fi
# arm-jit-limits.sh base: no drop-in of its own would remove ours, so call
# only its restart and warm-up part through a private copy of the logic.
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
