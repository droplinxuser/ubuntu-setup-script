#!/usr/bin/env bash
# ARM_CMD for one-knob A/B runs (ab-rounds.sh), 1.22.41.  Each arm sets one
# value on the live host; `restore` puts every knob back.
#   ngw-N      nginx worker_processes N (setup.sh writes 2/3 of the CPUs)
#   db-pool    MariaDB thread_handling=pool-of-threads (setup.sh default)
#   db-thread  MariaDB thread_handling=one-thread-per-connection
#   restore    nginx.conf and the MariaDB drop-in from their saved copies
# The original files are saved once under /root/audit/arm-tune.
set -Eeuo pipefail
ARM=${1:?arm}
K=/root/audit/arm-tune; mkdir -p "$K"
NG=/etc/nginx/nginx.conf
DB=/etc/mysql/mariadb.conf.d/zz-arm-tune.cnf
[[ -f $K/nginx.conf ]] || cp "$NG" "$K/nginx.conf"
ok() {
  local code
  code=$(curl -sk -o /dev/null -w '%{http_code}' https://xf.test.local/)
  [[ $code == 200 ]] || { echo "arm $ARM: home answers $code" >&2; exit 1; }
}
db_restart() {
  systemctl restart mariadb
  for _ in $(seq 1 60); do mariadb -e 'SELECT 1' >/dev/null 2>&1 && break; sleep 1; done
  # Persistent PHP connections pointed at the old server.
  systemctl restart "php$(tr -d '[:space:]' < /etc/php/setup-active)-fpm"
}
case $ARM in
  ngw-*)
    cp "$K/nginx.conf" "$NG"
    sed -i -E "s/^([[:space:]]*worker_processes)[[:space:]]+[^;]+;/\1 ${ARM#ngw-};/" "$NG"
    # A fixed affinity list must match the worker count: let the kernel place them.
    sed -i -E 's/^([[:space:]]*worker_cpu_affinity[[:space:]].*)$/# (arm-tune) \1/' "$NG"
    nginx -t -q; systemctl reload nginx; sleep 2 ;;
  db-pool|db-thread)
    want=pool-of-threads; [[ $ARM == db-thread ]] && want=one-thread-per-connection
    have=$(mariadb -N -B -e "SELECT @@thread_handling")
    if [[ $have != "$want" ]]; then
      printf '[mysqld]\nthread_handling = %s\n' "$want" > "$DB"
      db_restart
    fi ;;
  restore)
    cp "$K/nginx.conf" "$NG"; nginx -t -q; systemctl reload nginx
    if [[ -f $DB ]]; then rm -f "$DB"; db_restart; fi ;;
  *) echo "unknown arm $ARM" >&2; exit 1 ;;
esac
ok
