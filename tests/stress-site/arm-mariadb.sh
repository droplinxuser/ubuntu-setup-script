#!/usr/bin/env bash
# Arm switcher for MariaDB IO A/B runs (1.22.58): writes one [mariadbd]
# drop-in that loads after setup.sh's own file, restarts MariaDB and waits
# for it.  Pair with bench-slap.sh, for example:
#   for r in 1 2 3; do for a in base wa4096; do
#     arm-mariadb.sh $a; bench-slap.sh /root/audit/slap-ab.tsv 1 $a; done; done
# Arms:
#   base       no drop-in (setup.sh's configuration)
#   wa4096     innodb_log_write_ahead_size = 4096
#   lwm10      innodb_max_dirty_pages_pct_lwm = 10 (pre-flushing starts at
#              10 % dirty pages instead of at the adaptive-flushing point)
#   lfs1g      innodb_log_file_size = 1G (redo 4x the 256M default: fewer
#              checkpoint flushes under writes; 1.22.60)
#   ahi        innodb_adaptive_hash_index = ON (1.22.60)
#   none       remove the drop-in (same as base, without the restart check)
set -Eeuo pipefail
ARM=${1:?arm}
D=/etc/mysql/mariadb.conf.d/zzz-audit.cnf
case $ARM in
  base|none) rm -f "$D" ;;
  wa4096) printf '[mariadbd]\ninnodb_log_write_ahead_size = 4096\n' > "$D" ;;
  lwm10)  printf '[mariadbd]\ninnodb_max_dirty_pages_pct_lwm = 10\n' > "$D" ;;
  lfs1g)  printf '[mariadbd]\ninnodb_log_file_size = 1G\n' > "$D" ;;
  ahi)    printf '[mariadbd]\ninnodb_adaptive_hash_index = ON\n' > "$D" ;;
  *) echo "unknown arm $ARM" >&2; exit 2 ;;
esac
[[ -f $D ]] && chmod 644 "$D"
[[ $ARM == none ]] && exit 0
systemctl restart mariadb
for _ in $(seq 1 60); do mariadb -e 'SELECT 1' >/dev/null 2>&1 && break; sleep 1; done
mariadb -N -e "SELECT CONCAT('arm ${ARM}: write_ahead=', @@innodb_log_write_ahead_size, ' lwm=', @@innodb_max_dirty_pages_pct_lwm, ' redo=', @@innodb_log_file_size, ' ahi=', @@innodb_adaptive_hash_index)"
