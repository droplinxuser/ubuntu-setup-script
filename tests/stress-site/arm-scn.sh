#!/usr/bin/env bash
# ARM_CMD for the 1.22.40 -> 1.22.41 nginx tree A/B (ab-rounds.sh).
#   new   the installed tree (1.22.41: only /index.php feeds the guest cache,
#         X-Requested-With bypasses it, $xf_upstream_session in no_cache)
#   old   the same tree with those three 1.22.41 conditions reverted
# The new files are kept in /root/audit/scn-new on the first call and every
# arm starts from them, so the arms differ only in those lines.
set -Eeuo pipefail
ARM=${1:?arm}
N=/etc/nginx; K=/root/audit/scn-new
F1=h5bp/php_xf.conf; F2=http.d/fastcgi_cache.conf
if [[ ! -d $K ]]; then mkdir -p "$K/h5bp" "$K/http.d"; cp "$N/$F1" "$K/$F1"; cp "$N/$F2" "$K/$F2"; fi
cp "$K/$F1" "$N/$F1"; cp "$K/$F2" "$N/$F2"
if [[ $ARM == old ]]; then
  # shellcheck disable=SC2016  # nginx variables
  perl -0pi -e 's/(location ~ \[\^\/\]\\\.php\$ \{\n)/$1if (\$xf_guest_cacheable) { return 418; }\n/; s/ \$xf_upstream_session;/;/' "$N/$F1"
  # shellcheck disable=SC2016
  perl -0pi -e 's/:\$xf_xhr" \$xf_guest_cacheable/" \$xf_guest_cacheable/; s/"1:0:0:0:0" 1;/"1:0:0:0" 1;/' "$N/$F2"
  [[ $(grep -c 'return 418' "$N/$F1") == 2 ]] || { echo "old arm: 418 not restored" >&2; exit 1; }
fi
nginx -t -q
systemctl reload nginx
sleep 2
code=$(curl -sk -o /dev/null -w '%{http_code}' https://xf.test.local/)
[[ $code == 200 ]] || { echo "arm $ARM: home answers $code" >&2; exit 1; }
