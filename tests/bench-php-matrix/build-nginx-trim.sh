#!/usr/bin/env bash
# Build the two nginx arms of the trim-filter A/B (1.22.41), with the
# installed recipe (tools/nginx-build.sh, same versions, flags and modules):
#   /opt/nginx-ctl/sbin/nginx    the recipe as installed (ThinLTO, no BOLT)
#   /opt/nginx-trim/sbin/nginx   the same plus Tengine's
#                                ngx_http_trim_filter_module
# Neither arm is BOLTed, so the pair differs only by the module.  Nothing that
# serves changes: each arm is built into its own scratch root.  Switch with
# switch-nginx-arm.sh src-ctl / src-trim (src-trim turns `trim on` on).
#
# The module comes from Tengine 3.1.0 (BSD-2-Clause), pinned by commit and
# SHA-256; the file is byte-identical on Tengine master (last module change
# 2019).
#
# Usage (root, on a host setup.sh installed nginx on): build-nginx-trim.sh
set -Eeuo pipefail
export LC_ALL=C

TOOL_DIR=/usr/local/lib/setup-nginx
REV=b856ba5763d87443dffebfa7c374b68a963da273
BASE="https://raw.githubusercontent.com/alibaba/tengine/${REV}/modules/ngx_http_trim_filter_module"
declare -A SUM=(
  [config]=8dfa91354c8c4ae4833d45476c6baab5525692fa83dd95e02e27a9007e3c5e11
  [ngx_http_trim_filter_module.c]=4739d1f877310e42635019eefde3cbef7037f99f47a2cd724bd466c9acc82e17
)

[[ $EUID -eq 0 ]] || { echo "run as root" >&2; exit 1; }
[[ -x $TOOL_DIR/nginx-build.sh ]] || { echo "no installed nginx build tool" >&2; exit 1; }

SRC=/opt/trim-src
rm -rf "$SRC"; install -d -m 755 "$SRC"
for f in "${!SUM[@]}"; do
  curl -fsSL --proto '=https' --proto-redir '=https' -o "$SRC/$f" "$BASE/$f"
  printf '%s  %s\n' "${SUM[$f]}" "$SRC/$f" | sha256sum -c --quiet -
done

for arm in ctl trim; do
  work=/opt/nginx-$arm-tool
  rm -rf "$work"; install -d "$work"
  cp "$TOOL_DIR/nginx-build.sh" "$TOOL_DIR/build-common.sh" "$work/"
  if [[ $arm == trim ]]; then
    # One more static module, after ngx_brotli (an HTTP_AUX_FILTER runs
    # before gzip and Brotli, so it sees the uncompressed body).
    sed -i "s|      --add-module=\"\$work/ngx_brotli/filter\"|      --add-module=\"\$work/ngx_brotli/filter\" --add-module=$SRC|" "$work/nginx-build.sh"
    grep -qF -- "--add-module=$SRC" "$work/nginx-build.sh" || { echo "could not add the module to the recipe" >&2; exit 1; }
  fi
  root=/opt/nginx-$arm-root
  rm -rf "$root"; install -d "$root"
  echo "== building $arm (log under $root/logs)"
  NGINX_BUILD_ROOT=$root NGINX_BUILD_CONF=$TOOL_DIR/nginx-build.conf \
    NGINX_BUILD_LIVE_TEST=0 NGINX_BUILD_NO_START=1 NGINX_BUILD_CONTEXT=install \
    bash "$work/nginx-build.sh" build
  install -D -m 755 "$root/staging/sbin/nginx" "/opt/nginx-$arm/sbin/nginx"
  "/opt/nginx-$arm/sbin/nginx" -V 2>&1 | tr ' ' '\n' | grep -E 'add-module|^nginx/' || true
done
/opt/nginx-trim/sbin/nginx -V 2>&1 | grep -q -- "--add-module=$SRC" || { echo "the trim arm lacks the module" >&2; exit 1; }
echo "built: /opt/nginx-ctl/sbin/nginx /opt/nginx-trim/sbin/nginx"
