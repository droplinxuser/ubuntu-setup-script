#!/usr/bin/env bash
# ARM_CMD for a whole-tree nginx A/B (ab-rounds.sh), 1.22.50.
#   save NAME   copy the live /etc/nginx to /root/audit/nginx-NAME (run once per
#               release: before and after the --optimize that deploys it)
#   NAME        put /root/audit/nginx-NAME back as /etc/nginx, test, reload
# Only the configuration moves: the binary, modules and PHP stay as installed,
# so the arms differ in the nginx tree alone.
set -Eeuo pipefail
ARM=${1:?arm}
N=/etc/nginx; K=/root/audit
if [[ $ARM == save ]]; then
  name=${2:?name}
  rm -rf "$K/nginx-$name"; cp -a "$N" "$K/nginx-$name"
  echo "saved $N as $K/nginx-$name"; exit 0
fi
[[ -d $K/nginx-$ARM ]] || { echo "no $K/nginx-$ARM: run '$0 save $ARM' first" >&2; exit 1; }
rsync -a --delete "$K/nginx-$ARM/" "$N/"
nginx -t -q
systemctl reset-failed nginx 2>/dev/null || true
systemctl reload nginx
sleep 2
code=$(curl -sk -o /dev/null -w '%{http_code}' https://xf.test.local/)
[[ $code == 200 ]] || { echo "arm $ARM: home answers $code" >&2; exit 1; }
