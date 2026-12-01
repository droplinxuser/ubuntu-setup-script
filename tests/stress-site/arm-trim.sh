#!/usr/bin/env bash
# ARM_CMD for the trim-filter A/B (ab-rounds.sh), 1.22.41.
#   ctl          /opt/nginx-ctl, the configuration as installed (XenForo
#                gzips guest pages, nginx compresses member pages)
#   trim         /opt/nginx-trim with `trim on`: trims what nginx compresses
#                (member pages, PHP-rendered guest pages with a session)
#   ctl-gzoff    ctl with XenForo's own gzip off for everyone: nginx
#                compresses every page, cache hits included
#   trim-gzoff   trim with XenForo's gzip off: the only arm where cached
#                guest pages are trimmed (on every hit)
# Both binaries come from build-nginx-trim.sh (same recipe, no BOLT).
set -Eeuo pipefail
ARM=${1:?arm}
R=$(cd "$(dirname "$0")" && pwd)
CONF=/var/www/xf.test.local/public/src/config.php
MARK='// bench: XenForo gzip off (arm-trim.sh)'
tmp=$(mktemp); grep -vF -- "$MARK" "$CONF" > "$tmp" || true; cat "$tmp" > "$CONF"; rm -f "$tmp"
case $ARM in
  *-gzoff) printf "%s\n" "\$config['enableGzip'] = false; $MARK" >> "$CONF" ;;
esac
php -l "$CONF" >/dev/null
bin=${ARM%-gzoff}
bash "$R/../bench-php-matrix/switch-nginx-arm.sh" "src-$bin" >/dev/null
systemctl reload "php$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;')-fpm"
sleep 2
code=$(curl -sk -o /dev/null -w '%{http_code}' https://xf.test.local/)
[[ $code == 200 ]] || { echo "arm $ARM: home answers $code" >&2; exit 1; }
