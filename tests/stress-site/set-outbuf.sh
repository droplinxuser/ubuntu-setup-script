#!/usr/bin/env bash
# ab-rounds.sh arm for nginx output_buffers (1.22.53, finding 9).
# Usage: set-outbuf.sh N-SIZE   (2-512k, 2-64k, 1-128k)
# Rewrites the directive in the live tree's
# h5bp/web_performance/cache-file-descriptors.conf, tests, reloads and waits
# until the site answers.  The tree's value is put back with the shipped arm.
set -Eeuo pipefail
ARM=${1:?N-SIZE}
[[ $ARM =~ ^([0-9]+)-([0-9]+[km])$ ]] || { echo "arm N-SIZE, e.g. 2-512k" >&2; exit 2; }
F=${NGINX_DIR:-/etc/nginx}/h5bp/web_performance/cache-file-descriptors.conf
sed -i -E "s/^output_buffers [0-9]+ [0-9]+[km];/output_buffers ${BASH_REMATCH[1]} ${BASH_REMATCH[2]};/" "$F"
grep -qx "output_buffers ${BASH_REMATCH[1]} ${BASH_REMATCH[2]};" "$F"
nginx -t -q
systemctl reload nginx
for _ in $(seq 50); do
  curl -sk -o /dev/null --max-time 2 --resolve xf.test.local:443:127.0.0.1 https://xf.test.local/ && break
  sleep 0.2
done
# Workers of the old generation finish their connections first.
sleep 2
