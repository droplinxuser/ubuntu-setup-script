#!/usr/bin/env bash
# Install Gladios (commit 202a57c, files only) next to the 1.22.57 stack and
# prepare the bench arms.  Not the curl|sh installer: it would apt-get
# Ubuntu's libnginx-mod-http-js (built for the distro nginx, pulls
# nginx-common) beside our compiled nginx.  njs comes from build-njs.sh.
# Every change is listed in /root/gl/UNDO for gl-undo.sh.
set -Eeuo pipefail
G=/root/gl
S=$G/src/gladios-main
NG=/etc/nginx
XFV=${XFV:?path of the XenForo vhost file}
[[ -f $G/ngx_http_js_module.so ]] || { echo "build-njs.sh first" >&2; exit 1; }
[[ -f $S/njs/gladios.js ]] || { echo "no gladios source in $S" >&2; exit 1; }
[[ -f $G/nginx.conf.orig ]] || cp -p $NG/nginx.conf $G/nginx.conf.orig
[[ -f $G/xfvhost.orig ]] || cp -p "$XFV" $G/xfvhost.orig

# files, as install.sh copy() lays them out
install -d /opt/gladios/njs /opt/gladios/public /opt/gladios/modules $NG/snippets $NG/gl/http $NG/gl/server /etc/gladios
install -m 0644 $S/njs/gladios.js /opt/gladios/njs/
install -m 0644 $S/public/index.html $S/public/gladios.js $S/public/worker.js $S/public/gladios.webp /opt/gladios/public/
install -m 0644 $S/nginx/snippets/gladios.conf $S/nginx/snippets/gladios-server.conf $S/nginx/snippets/gladios-protect.conf $NG/snippets/
install -m 0644 $G/ngx_http_js_module.so /opt/gladios/modules/
[[ -e /etc/gladios/secret.conf ]] || (umask 077 && printf 'js_var $gladios_secret "%s";\n' "$(head -c 48 /dev/urandom | base64 | tr -d '\n')" > /etc/gladios/secret.conf)
install -m 0644 $S/nginx/switch.conf /etc/gladios/switch.conf
install -m 0644 $S/nginx/settings.conf /etc/gladios/settings.conf

# conf/: the http-level file with one bench change (loopback exempt from the
# gladios API zone, as the gate's anubis_api key is empty for loopback)
install -d $G/conf
perl -pe 's{^limit_req_zone \$binary_remote_addr zone=gladios:}{map \$remote_addr \$gladios_api_key {\n    default   \$binary_remote_addr;\n    127.0.0.1 "";\n}\nlimit_req_zone \$gladios_api_key zone=gladios:}' \
  $S/nginx/conf.d/gladios.conf > $G/conf/http-gladios.conf
grep -q 'gladios_api_key zone=gladios' $G/conf/http-gladios.conf
cookie_maps='map $host $gladios_enabled { default 1; }
map $host $gladios_cookie_name { default gladios; }
map $host $gladios_cookie { default $cookie_gladios; }'
# gl-gate: the gate decides who is checked
printf '%s\nmap $request_uri $gladios_bypass { default 0; }\n' "$cookie_maps" > $G/conf/settings-gate.conf
# gl-stock: loopback without a pass cookie (and without the bench's
# X-Gl-Visitor header) is exempt, like the gate's loopback exemption;
# ACME paths as the shipped settings.conf
printf '%s\nmap "$remote_addr|$cookie_gladios|$http_x_gl_visitor" $gladios_bypass_addr { default 0; "127.0.0.1||" 1; }\nmap $request_uri $gladios_bypass { default $gladios_bypass_addr; ~^/\\.well-known/ 1; }\n' "$cookie_maps" > $G/conf/settings-stock.conf
printf 'include snippets/gladios.conf;\n' > $G/conf/server-stock.conf

# glgate/: the shipped gate's files with Gladios as the verifier
rm -rf $G/glgate; cp -r $NG/h5bp/anubis/available $G/glgate
sed -i -e 's#auth_request /.within.website/x/cmd/anubis/api/check;#auth_request /.gladios/auth;#' \
       -e 's#= @anubis_challenge;#= /.gladios/page;#' $G/glgate/*.conf
sed -i -e 's#uss_pass-auth=#gladios=#' $G/glgate/http.conf
grep -q 'gladios=' $G/glgate/http.conf
! grep -rq 'anubis/api/check;' $G/glgate/ || { echo "glgate: a check left"; exit 1; }

# The guest cache treats unknown cookies as uncacheable: list the pass cookie
# beside uss_pass- (without it every pass holder misses the cache).
F=$NG/http.d/fastcgi_cache.conf
[[ -f $G/fastcgi_cache.conf.orig ]] || cp -p "$F" $G/fastcgi_cache.conf.orig
grep -q "|gladios|xf_csrf|" "$F" || sed -i "s/|xf_csrf|/|gladios|xf_csrf|/" "$F"
grep -q "|gladios|xf_csrf|" "$F"

[[ -d /var/log/nginx ]] || { install -d /var/log/nginx; touch $G/varlognginx.created; }

# hooks: njs in every arm, two empty include dirs
grep -q '^load_module /opt/gladios/modules/ngx_http_js_module.so;' $NG/nginx.conf || \
  { { echo 'load_module /opt/gladios/modules/ngx_http_js_module.so;'; cat $NG/nginx.conf; } > $G/nc.new && cat $G/nc.new > $NG/nginx.conf; }
grep -q 'include /etc/nginx/gl/http/\*.conf;' $NG/nginx.conf || \
  sed -i "s#^include h5bp/anubis/enabled/http\*\.conf;\$#&\ninclude /etc/nginx/gl/http/*.conf;#" $NG/nginx.conf
grep -q 'include /etc/nginx/gl/http/\*.conf;' $NG/nginx.conf
grep -q 'include /etc/nginx/gl/server/\*.conf;' "$XFV" || \
  sed -i "s#^\(\s*\)server_name xf\.test\.local;\$#&\n\1include /etc/nginx/gl/server/*.conf;#" "$XFV"
grep -q 'include /etc/nginx/gl/server/\*.conf;' "$XFV"
nginx -t && nginx -s reload
echo setup ok
