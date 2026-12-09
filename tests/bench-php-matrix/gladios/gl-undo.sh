#!/usr/bin/env bash
# Undo setup-gladios.sh and build-njs.sh: nginx back to its own files, no
# Gladios, no njs.  ANUBIS_REMOVE=1 also removes the Anubis this run
# installed (the host had none before; anubis-build.sh remove).
set -Eeuo pipefail
G=/root/gl; NG=/etc/nginx
XFV=${XFV:-$NG/conf.d/xf.test.local.conf}
rm -f $NG/h5bp/anubis/enabled/*.conf
[[ -f $G/nginx.conf.orig ]] && cat $G/nginx.conf.orig > $NG/nginx.conf
[[ -f $G/xfvhost.orig ]] && cat $G/xfvhost.orig > "$XFV"
[[ -f $G/fastcgi_cache.conf.orig ]] && cat $G/fastcgi_cache.conf.orig > $NG/http.d/fastcgi_cache.conf
rm -rf $NG/gl $NG/snippets/gladios.conf $NG/snippets/gladios-server.conf $NG/snippets/gladios-protect.conf /opt/gladios /etc/gladios
rm -f /var/log/nginx/gladios.log /var/log/nginx/gladios-strikes.log
[[ -f $G/varlognginx.created ]] && rmdir /var/log/nginx 2>/dev/null || true
nginx -t
systemctl restart nginx    # a reload keeps a loaded module mapped
if [[ ${ANUBIS_REMOVE:-0} == 1 && -x /usr/local/lib/setup-anubis/anubis-build.sh ]]; then
  bash /usr/local/lib/setup-anubis/anubis-build.sh remove
  rm -rf /usr/local/lib/setup-anubis
fi
rm -rf "$G"
echo undo ok
