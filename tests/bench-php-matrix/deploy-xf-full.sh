#!/usr/bin/env bash
# The audit forum in one run (1.22.41): XenForo with Valkey cache and
# sessions, the SV Redis add-ons, XFMG, XFES on the local Elasticsearch, the
# Hampel seed (20k users, 10k threads, ~100k posts) and the search index.
# Run as root after `setup.sh ... --domain xf.test.local app=xf`; the archives
# are in /root/work/pkg (xenforo_*_full.zip, xfes_*_full.zip, xfmg_*_full.zip,
# SV-StandardLib-*.zip, xenforo_addon_*.zip).
set -Eeuo pipefail
export LC_ALL=C.UTF-8
D=$(cd "$(dirname "$0")" && pwd)
ROOT=/var/www/xf.test.local/public
PKG=/root/work/pkg
PHP=${PHP:-/usr/local/bin/php}
WORK=$(mktemp -d /tmp/xf-full.XXXXXX)
trap 'rm -rf "$WORK"' EXIT
mkdir -p /root/audit
xf() { runuser -u www-data -- "$PHP" "$ROOT/cmd.php" "$@"; }

bash "$D/deploy-xf.sh"

echo "== bundled add-ons without the xenforo_addon_ prefix"
for zip in "$PKG"/SV-StandardLib-*.zip "$PKG"/Hampel-Seeder-*.zip "$PKG"/xfes_*_full.zip "$PKG"/xfmg_*_full.zip; do
  [[ -f $zip ]] || continue
  d="$WORK/$(basename "$zip" .zip)"; mkdir -p "$d"; unzip -q "$zip" -d "$d"
  if [[ -d $d/upload ]]; then cp -a "$d/upload/." "$ROOT/"; else cp -a "$d/." "$ROOT/"; fi
done
chown -R www-data:www-data "$ROOT"

bash "$D/install-addons.sh" Hampel/Seeder SV/StandardLib SV/RedisCache SV/RedisFloodCheck SV/RedisViewCounter XFMG XFES

echo "== cache on (Valkey, db 1) once the provider add-on is installed"
sed -i "s/^\$config\['cache'\]\['enabled'\] = false;/\$config['cache']['enabled'] = true;/" "$ROOT/src/config.php"
grep -q "\['cache'\]\['enabled'\] = true" "$ROOT/src/config.php"

bash "$D/seed-xf.sh"

echo "== XFES"
# On stdin: www-data cannot read the checkout under /root.
runuser -u www-data -- "$PHP" -- "$ROOT" xfbench < "$D/setup-xfes.php"
xf xf-rebuild:search
curl -s "http://127.0.0.1:9200/xfbench/_count"; echo
