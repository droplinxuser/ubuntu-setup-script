#!/usr/bin/env bash
# After bench-gladios.sh: verify cost (3 rotated rounds), behaviour probes,
# memory.  Output: /root/gl/post.out
set -uo pipefail
G=/root/gl; NG=/etc/nginx; AD=$NG/h5bp/anubis
arm() {
  rm -f "$AD"/enabled/*.conf "$NG"/gl/http/*.conf "$NG"/gl/server/*.conf
  case $1 in
    anubis) install -d "$AD/enabled"; cp "$AD"/available/*.conf "$AD/enabled/" ;;
    gl-gate) install -d "$AD/enabled"; cp "$G"/glgate/*.conf "$AD/enabled/"
      cp "$G/conf/http-gladios.conf" "$NG/gl/http/gladios.conf"; cp "$G/conf/settings-gate.conf" /etc/gladios/settings.conf
      printf 'include snippets/gladios-server.conf;\n' > "$NG/gl/server/gladios.conf" ;;
    gl-stock) cp "$G/conf/http-gladios.conf" "$NG/gl/http/gladios.conf"; cp "$G/conf/settings-stock.conf" /etc/gladios/settings.conf
      cp "$G/conf/server-stock.conf" "$NG/gl/server/gladios.conf" ;;
  esac
  nginx -t -q && nginx -s reload; sleep 3
}
rss() { ps -o rss= -C nginx | awk '{s+=$1} END {printf "%.1f", s/1024}'; }
echo "## verify cost (K=200 sequential round trips, 3 rounds)"
for r in 1 2 3; do
  if (( r % 2 )); then o="anubis gladios"; else o="gladios anubis"; fi
  for a in $o; do
    if [[ $a == anubis ]]; then arm anubis; else arm gl-stock; fi
    K=200 bash $G/verify-cost.sh "$a" | sed "s/^/r$r /"
  done
done
echo "## anubis-probe.sh (shipped gate)"
arm anubis; bash /root/work/ubuntu-setup-script/tests/stress-site/anubis-probe.sh 2>&1 | tail -n 40
echo "## gl-probe gl-gate"; arm gl-gate; bash $G/gl-probe.sh gl-gate
echo "## gl-probe gl-stock"; arm gl-stock; bash $G/gl-probe.sh gl-stock
echo "## memory"
arm off 2>/dev/null; arm anubis
printf 'anubis RSS %s MiB (memory.current %s MiB)\n' "$(ps -o rss= -C anubis | awk '{s+=$1} END {printf "%.1f", s/1024}')" \
  "$(awk '{printf "%.1f", $1/1048576}' /sys/fs/cgroup/system.slice/anubis.service/memory.current)"
printf 'nginx RSS, anubis arm, njs loaded: %s MiB over %s processes\n' "$(rss)" "$(pgrep -c -x nginx)"
arm gl-stock; printf 'nginx RSS, gl-stock arm: %s MiB\n' "$(rss)"
arm gl-gate; printf 'nginx RSS, gl-gate arm: %s MiB\n' "$(rss)"
arm off; printf 'nginx RSS, off, njs loaded: %s MiB\n' "$(rss)"
cp -p $NG/nginx.conf $G/nginx.conf.withnjs
sed -i '/^load_module \/opt\/gladios\/modules\/ngx_http_js_module.so;/d' $NG/nginx.conf
nginx -t -q && systemctl restart nginx; sleep 3
printf 'nginx RSS, off, no njs (restart): %s MiB\n' "$(rss)"
cat $G/nginx.conf.withnjs > $NG/nginx.conf; nginx -t -q && systemctl restart nginx; sleep 3
printf 'nginx RSS, off, njs loaded (restart): %s MiB\n' "$(rss)"
ls -la /opt/gladios/modules/ngx_http_js_module.so
echo POST-DONE
