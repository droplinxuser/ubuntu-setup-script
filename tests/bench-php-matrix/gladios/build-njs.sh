#!/usr/bin/env bash
# Build njs 1.0.2 as a dynamic module with the exact recipe of the live nginx
# (a patched copy of tools/nginx-build.sh, build-arm into /root/gl/arm: never
# activated).  Output: /root/gl/ngx_http_js_module.so and the arm binary.
set -Eeuo pipefail
NJS=${NJS:-1.0.2}
G=/root/gl
SRC=${USS:-/root/work/ubuntu-setup-script}
mkdir -p "$G/tool"
cp "$SRC/tools/nginx-build.sh" "$SRC/tools/build-common.sh" "$G/tool/"
[[ -f $SRC/tools/nginx-build.conf ]] && cp "$SRC/tools/nginx-build.conf" "$G/tool/" || true
T=$G/tool/nginx-build.sh
# 1) fetch njs into the work tree before configure; 2) add it as a dynamic module
perl -0pi -e 's{(  build_deps "\$work" "\$j" "\$flags \$lto" \|\| \{[^\n]*\n)}{$1  curl -fsSL "https://github.com/nginx/njs/archive/refs/tags/'"$NJS"'.tar.gz" | tar xz -C "\$work" && mv "\$work/njs-'"$NJS"'" "\$work/njs" || die "njs fetch failed"\n  export NJS_LIBXSLT=NO NJS_ZLIB=NO NJS_QUICKJS=NO\n}' "$T"
perl -0pi -e 's{(      --add-module="\$work/ngx_brotli/filter")\n}{$1 --add-dynamic-module="\$work/njs/nginx"\n}' "$T"
grep -q 'add-dynamic-module="\$work/njs/nginx"' "$T" || { echo "patch 2 failed"; exit 1; }
grep -q 'njs fetch failed' "$T" || { echo "patch 1 failed"; exit 1; }
# keep the work tree so the .so can be copied out
perl -0pi -e 's{(  verify_binary "\$src/objs/nginx"\n)}{$1  cp "\$src/objs/ngx_http_js_module.so" /root/gl/ngx_http_js_module.so\n}' "$T"
grep -q 'cp "\$src/objs/ngx_http_js_module.so"' "$T" || { echo "patch 3 failed"; exit 1; }
rm -rf "$G/arm"
NGINX_BUILD_CONF=${NGINX_BUILD_CONF:-/usr/local/lib/setup-nginx/nginx-build.conf} bash "$T" build-arm "$G/arm"
ls -la "$G/ngx_http_js_module.so" "$G/arm/sbin/nginx"
cat "$G/arm/build.info"
