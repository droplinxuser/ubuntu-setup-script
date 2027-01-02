# shellcheck shell=bash
# Sourced by setup.sh (not executed directly).  Variables defined here are
# consumed by other modules, so SC2034 (unused) is not meaningful in a module.
# shellcheck disable=SC2034
# =============================================================================
# --optimize: scan installed services and tune their live configuration
# =============================================================================
OPT_BACKUP_DIR=""
OPT_REPORT=()
OPT_DETECTED=()
OPT_START_TS=""
# The OPT_REPORT index of the "still running an upgraded library" line
# (system_packages_update), and each watched unit's ActiveEnterTimestamp
# when the run started (opt_unit_mark), for opt_report_system_health.
OPT_OUTDATED_IDX=""
declare -gA OPT_UNIT_START=()
# The OPT_REPORT index of the service-watchdog line and the units it named
# (opt_report_watchdog_refresh).
OPT_WATCHDOG_IDX=""
OPT_WATCHDOG_UNITS=""
# 1 when the watchdog could not be installed or refreshed in this run.
OPT_WATCHDOG_FAILED=0
OPT_REPORT_STARTED=0
OPT_REPORT_WRITTEN=0
# Set when any service actually reloaded/restarted during this run.  Cache
# objects written during a cutover window are only counted and reported; they
# are never deleted, and an idempotent run does not touch the live cache.
OPT_CUTOVER=0
# Web frontends paused while MariaDB restarts.  Stopping nginx and PHP-FPM
# first prevents a thundering herd of reconnects while InnoDB preloads a new
# buffer pool.
OPT_WEB_PAUSED_NGINX=0
OPT_WEB_PAUSED_PHP=()
# 1.22: services are detected from our builds, never from dpkg.
# OPT_DETECT_NOTES holds the report lines for what was found but is not
# tuned (leftover packages, the small-host gate).
OPT_DETECT_NOTES=()

opt_report() { OPT_REPORT+=("$*"); }
# The source-build steps (nginx, PHP, Valkey) also go to the terminal and the
# run log as they happen (1.22.41): a stale build compiles for minutes, and
# --optimize used to show nothing until the report was written.
opt_report_live() {
  opt_report "$@"
  local line=$*
  line=${line//\*\*/}
  line=${line#- }
  case $line in
    FAILED*) warn "$line" ;;
    *) info "$line" ;;
  esac
}

# Absolute paths of our builds (R2.1: every binary from one variable).  The
# defaults match lib/nginx-build.sh and lib/valkey-build.sh, so a caller that
# has not sourced them (tests, the dry run) still never reaches a dpkg path.
opt_nginx_bin() { printf '%s' "${NGINX_BIN:-/usr/local/lib/setup-nginx/sbin/nginx}"; }
opt_valkey_server_bin() { printf '%s' "${VALKEY_SERVER_BIN:-/usr/local/lib/setup-valkey/bin/valkey-server}"; }
# Our valkey-cli.
opt_valkey_cli() { printf '%s' "${VALKEY_CLI_BIN:-/usr/local/lib/setup-valkey/bin/valkey-cli}"; }

opt_backup() {
  local path=$1 name=$2
  [[ -n $OPT_BACKUP_DIR ]] || OPT_BACKUP_DIR=$(tmp_dir setup-optimize.XXXXXX)
  [[ -n $OPT_BACKUP_DIR ]] || die "Could not create an optimize backup directory"
  # Copies include /etc/nginx/ssl/*/privkey.pem and /etc/mysql/debian.cnf.
  # 0700 keeps the rollback tree (and its filenames) private to root.
  install -d -m 700 "$OPT_BACKUP_DIR"
  [[ -e "$OPT_BACKUP_DIR/${name}" || -e "$OPT_BACKUP_DIR/${name}.absent" ]] && return 0
  if [[ -e $path ]]; then
    # A failed copy used to leave a partial (or missing) snapshot and the
    # rollback then restored nothing.  Stop before the change instead.
    if ! cp -a "$path" "$OPT_BACKUP_DIR/${name}"; then
      rm -rf "${OPT_BACKUP_DIR:?}/${name}"
      die "Could not back up ${path} to ${OPT_BACKUP_DIR}/${name}; nothing was changed"
    fi
    opt_report "Backup: \`${path}\` -> \`${OPT_BACKUP_DIR}/${name}\`"
  else
    : > "$OPT_BACKUP_DIR/${name}.absent"
  fi
}

# Returns 1 when the snapshot could not be put back completely; the report
# says so (1.22.50: a failed restore was reported as "restored", because the
# FAILED line was written in a process substitution's subshell and never
# reached the report, and a failed plain-file copy was not checked).  Callers
# go on with their restart either way: the restored part is still better
# than the failed tune.
opt_restore() {
  local path=$1 name=$2
  local src="${OPT_BACKUP_DIR}/${name}" moved rc=0
  [[ -n $OPT_BACKUP_DIR ]] || return 1
  if [[ -e $src ]]; then
    # Overwrite in place; never unlink the live path before restoring it.
    # A file the tune created (a drop-in such as 99-setup-optimize.cnf or
    # zz-setup-optimize.options on a host that had none) is not in the
    # snapshot and would win again on the rollback restart; the shared
    # restore moves such files to /tmp like the single-file `.absent` path.
    if [[ -d $src ]]; then
      local line extra out
      out=$(tmp_file) || return 1
      restore_snapshot_dir "$src" "$path" > "$out" || rc=1
      while IFS= read -r line; do
        [[ $line == moved\ * ]] || continue
        extra=${line#moved }
        moved=${extra##* }
        extra=${extra% *}
        opt_report "ROLLBACK: moved new \`${extra}\` to \`${moved}\` (not deleted)"
      done < "$out"
    else
      cp -a "$src" "$path" || rc=1
    fi
    if (( rc )); then
      opt_report "ROLLBACK: **FAILED** to fully restore \`${path}\` from \`${src}\`; restore it by hand"
      warn "Rollback could not fully restore ${path} from ${src}"
      return 1
    fi
    opt_report "ROLLBACK: restored \`${path}\` from backup"
  elif [[ -e "${OPT_BACKUP_DIR}/${name}.absent" ]]; then
    # The file did not exist before tuning.  Move the generated file to /tmp
    # instead of deleting it, so the original state is restored without loss.
    moved=$(preserve_to_tmp "$path") || return 1
    [[ -n $moved ]] && opt_report "ROLLBACK: moved \`${path}\` to \`${moved}\` (not deleted)"
  fi
}

# Undo a failed service tune: restore its configuration tree and systemd
# drop-in from the optimize backup, reload systemd and start it again on the
# previous files.  Shared by the MariaDB, Valkey and Elasticsearch paths.
opt_rollback_restart() {
  local unit=$1 conf_dir=$2 conf_name=$3 dropin_name=$4
  opt_restore "$conf_dir" "$conf_name" || true
  opt_restore "/etc/systemd/system/${unit}.service.d" "$dropin_name" || true
  systemctl daemon-reload || true
  systemctl restart "$unit" 2>/dev/null || true
}

# Restart UNIT and run PROBE (a command; it may set OPT_RESTART_FAIL_NOTE).
# A failed restart or probe is reported and rolled back to the --optimize
# snapshot (CONF_DIR plus the unit drop-in); the caller only adds its own
# service-specific follow-up.  Shared by the MariaDB, Valkey and
# Elasticsearch tuners so the three restart paths cannot drift apart.
opt_restart_service() {
  local unit=$1 conf_dir=$2 conf_name=$3 dropin_name=$4
  shift 4
  OPT_RESTART_FAIL_NOTE=""
  if ! systemctl restart "$unit" 2>/dev/null; then
    opt_report "- Restart: **FAILED**; rolling back"
    opt_rollback_restart "$unit" "$conf_dir" "$conf_name" "$dropin_name"
    return 1
  fi
  OPT_CUTOVER=1
  if "$@"; then
    opt_report "- Restart: **OK**${OPT_RESTART_OK_NOTE:+ ${OPT_RESTART_OK_NOTE}}"
    OPT_RESTART_OK_NOTE=""
    return 0
  fi
  opt_report "- Restart: **FAILED**${OPT_RESTART_FAIL_NOTE:+ (${OPT_RESTART_FAIL_NOTE})}; rolling back"
  opt_rollback_restart "$unit" "$conf_dir" "$conf_name" "$dropin_name"
  return 1
}
OPT_RESTART_FAIL_NOTE=""
OPT_RESTART_OK_NOTE=""

mariadb_restart_probe() {
  mariadb_wait_ready 300 && return 0
  OPT_RESTART_FAIL_NOTE="SQL probe"
  return 1
}

# PING the cache where it really listens: the Unix socket the config names
# when it exists, else the client default (127.0.0.1:6379).  An adopted
# configuration may keep an operator bind or port, so the TCP default is not
# always this server.  Usage: valkey_endpoint_pong CLI [SOCKET]
valkey_endpoint_pong() {
  local cli=$1 sock=${2:-}
  if [[ -n $sock && -S $sock ]]; then
    valkey_pong "$cli" -s "$sock"
  else
    valkey_pong "$cli"
  fi
}

valkey_restart_probe() {
  wait_for_cmd 20 valkey_endpoint_pong "$1" "${2:-}" && return 0
  OPT_RESTART_FAIL_NOTE="PING"
  return 1
}

# Wait for the Elasticsearch HTTP endpoint after a (re)start.  Returns 0 when
# it answers 200, 2 when the unit is active and owns the configured listener
# but this host cannot reach it (firewall/NAT or a client-only allow rule),
# 1 otherwise.  ES_WAIT_LAST_CODE keeps the last HTTP code for the report.
elasticsearch_wait_http() {
  local url=$1 attempts=${2:-300} i code=""
  ES_WAIT_LAST_CODE=""
  if ! command -v curl >/dev/null 2>&1; then
    elasticsearch_listener_on "$url" && return 2
    return 1
  fi
  for (( i = 0; i < attempts; i++ )); do
    code=$(curl -sS --max-time 3 -o /dev/null -w '%{http_code}' "$url" 2>/dev/null || true)
    [[ $code == 200 ]] && return 0
    ES_WAIT_LAST_CODE=$code
    if ! systemctl is-active --quiet elasticsearch; then
      ES_WAIT_LAST_CODE="unit-inactive"
      return 1
    fi
    if [[ $code == 000 || -z $code ]] && elasticsearch_listener_on "$url"; then
      return 2
    fi
    sleep 1
  done
  return 1
}
ES_WAIT_LAST_CODE=""

elasticsearch_restart_probe() {
  local url=$1 rc=0
  elasticsearch_wait_http "$url" 300 || rc=$?
  case $rc in
    0) return 0 ;;
    2)
      # The unit restarted and owns the configured listener, but this host
      # cannot reach that address.  Do not roll back a healthy tune.
      OPT_RESTART_OK_NOTE="(unit active and listening on \`${url#*://}\`; HTTP probe from this host was unavailable — verify from the XenForo client)"
      return 0 ;;
  esac
  OPT_RESTART_FAIL_NOTE="HTTP probe to \`${url}\` returned ${ES_WAIT_LAST_CODE:-no response}"
  return 1
}

# The small-host gate (section 7: the 4 GB class, MemTotal >= 3500 MB) is
# defined once, in lib/validate.sh (mem_class_mb, mem_gate_allows), which
# setup.sh sources before this file.  Tests that source this module alone
# must source lib/validate.sh too.

# 0 when PHP X.Y is served by our build: the compiled php-fpm and its
# build.info under the build root, and our phpX.Y-fpm unit.  Never runs the
# binary (R60).
php_fpm_is_ours() {
  local ver=$1 bin
  bin=$(php_fpm_bin "$ver")
  [[ -x $bin && -f ${bin%/sbin/php-fpm}/build.info ]] || return 1
  php_build_unit_is_ours "$ver" || return 1
  return 0
}

# 0 when Valkey is our build: the binary, its config and our
# valkey-server.service.
valkey_is_ours() {
  [[ -x $(opt_valkey_server_bin) && -f /etc/valkey/valkey.conf ]] || return 1
  valkey_unit_is_ours || return 1
  return 0
}

# 0 when the redis-server package unit is up (a masked unit, as the
# migration leaves it after the Valkey switch, is not).
redis_package_serving() {
  systemctl is-active --quiet redis-server.service 2>/dev/null
}

# The live maxmemory in MB of a serving redis-server, read-only through
# redis-cli (its socket from redis.conf or the Debian defaults, else
# 127.0.0.1:6379) with a short timeout; fails when nothing answers or no
# limit is set.
redis_live_maxmemory_mb() {
  local cli out bytes sock="" s
  cli=$(command -v redis-cli 2>/dev/null) || return 1
  s=$(awk '$1 == "unixsocket" { print $2; exit }' /etc/redis/redis.conf 2>/dev/null || true)
  for s in "$s" /run/redis/redis-server.sock /run/redis/redis.sock; do
    if [[ -n $s && -S $s ]]; then sock=$s; break; fi
  done
  if [[ -n $sock ]]; then
    out=$(timeout 3 "$cli" -s "$sock" config get maxmemory 2>/dev/null || true)
  else
    out=$(timeout 3 "$cli" -h 127.0.0.1 -p 6379 config get maxmemory 2>/dev/null || true)
  fi
  bytes=${out##*$'\n'}
  [[ $bytes =~ ^[0-9]+$ ]] && (( bytes > 0 )) || return 1
  printf '%s' $(( bytes / 1048576 ))
}

# detect_installed_services
# Fills OPT_DETECTED with what --optimize tunes: nginx, php:X.Y, mariadb,
# valkey, centrifugo, elastic (the tags the planner, the cache budget and
# the restart code match).  nginx, PHP and Valkey count only as our builds,
# Centrifugo only as setup.sh's unit and binary (--centrifugo).
# "redis" (a redis-server package still serving) is never tuned: it only
# reserves the cache budget.
detect_installed_services() {
  local ver legacy=""
  OPT_DETECTED=()
  OPT_DETECT_NOTES=()
  OPT_GATED_PHP=0
  OPT_GATED_VALKEY=0
  if [[ -x $(opt_nginx_bin) && -f /etc/nginx/nginx.conf ]]; then
    OPT_DETECTED+=(nginx)
  fi
  # A stale /etc/php/<ver>/fpm directory survives a purge on some hosts.  Only
  # treat a version as installed when it still has a pool config; otherwise
  # --optimize would create systemd drop-ins for a service that does not exist.
  if ! mem_gate_allows php; then
    legacy=$(php_fpm_versions | paste -sd' ' - || true)
    if [[ -n $legacy ]]; then
      OPT_DETECT_NOTES+=("PHP-FPM ${legacy}: not tuned or migrated (under the 4 GB class this host runs nginx only); its memory is reserved as measured")
      OPT_GATED_PHP=1
    fi
  else
    while IFS= read -r ver; do
      [[ -n $ver ]] && OPT_DETECTED+=("php:${ver}")
    done < <(php_fpm_versions)
  fi
  # The server binary, not the client: a web node with mariadb-client and a
  # remote database is not a local MariaDB host (it was planned a buffer pool,
  # 1.0 PHP workers per core and a systemd drop-in for a unit it lacks).
  # A purged MariaDB keeps its packages (purge_mariadb): not a MariaDB host
  # until it runs again or setup.sh installs it (1.22.50).
  if command -v mariadbd >/dev/null 2>&1 && [[ -d /etc/mysql ]]; then
    if service_purged mariadb mariadb; then
      OPT_DETECT_NOTES+=("MariaDB: purged (--purge mariadb; packages and data kept), not tuned")
    else
      OPT_DETECTED+=(mariadb)
    fi
  fi
  # A valkey.conf with no Valkey server left (`--purge valkey` keeps the
  # configuration) is not a Valkey host.
  local valkey_present=0
  if [[ -f /etc/valkey/valkey.conf ]]; then
    if command -v valkey-server >/dev/null 2>&1 || [[ -x $(opt_valkey_server_bin) ]] \
      || systemctl cat valkey-server.service >/dev/null 2>&1; then
      valkey_present=1
    fi
  fi
  if (( valkey_present )); then
    if ! mem_gate_allows valkey; then
      OPT_DETECT_NOTES+=("Valkey: not tuned or migrated (under the 4 GB class this host runs nginx only); its maxmemory is reserved")
      OPT_GATED_VALKEY=1
    elif valkey_is_ours; then
      OPT_DETECTED+=(valkey)
    else
      OPT_DETECT_NOTES+=("Valkey: the server is not the 1.22 build (compiled binary and our valkey-server.service), not tuned")
    fi
  fi
  # A redis-server package a finished migration left serving (refused or
  # deferred) is never tuned, but its memory is real: the "redis" tag only
  # reserves its cache budget (plan_memory_budget).
  if [[ " ${OPT_DETECTED[*]} " != *" valkey "* ]] && redis_package_serving; then
    OPT_DETECTED+=(redis)
    OPT_DETECT_NOTES+=("Redis: the redis-server package still serves; not tuned, its memory is reserved")
  fi
  if declare -F centrifugo_unit_is_ours >/dev/null && centrifugo_unit_is_ours && [[ -x $CENTRIFUGO_BIN ]]; then
    OPT_DETECTED+=(centrifugo)
  fi
  if [[ -f /etc/elasticsearch/elasticsearch.yml ]]; then
    if service_purged elastic elasticsearch; then
      OPT_DETECT_NOTES+=("Elasticsearch: purged (--purge elastic; package and data kept), not tuned")
    else
      OPT_DETECTED+=(elastic)
    fi
  fi
  return 0
}

# Node.js services (1.22.50).  setup.sh installs Node but no Node service of
# its own; operators run soketi, Pingvin-style file shares, build workers or
# a pm2 daemon as systemd services, and the planner gave their memory to PHP,
# MariaDB and the cache.  Every process whose executable is node (or nodejs)
# and that lives in a systemd service's cgroup is measured (an interactive
# npm in a login session is not a service).  Prints "processes rss-MB".
# NODE_PROC_ROOT is a test hook (a fake /proc).
node_services_rss() {
  local root=${NODE_PROC_ROOT:-/proc} d exe cg rss n=0 kb=0
  for d in "$root"/[0-9]*; do
    [[ -d $d ]] || continue
    exe=$(readlink "$d/exe" 2>/dev/null || true)
    exe=${exe% (deleted)}
    case ${exe##*/} in node|nodejs) ;; *) continue ;; esac
    cg=$(cat "$d/cgroup" 2>/dev/null || true)
    [[ $cg == *.service* ]] || continue
    [[ $cg == */user@*.service/* || $cg == *session-*.scope* ]] && continue
    rss=$(awk '/^VmRSS:/ {print $2; exit}' "$d/status" 2>/dev/null || true)
    [[ $rss =~ ^[0-9]+$ ]] || continue
    n=$(( n + 1 ))
    kb=$(( kb + rss ))
  done
  printf '%s %s\n' "$n" $(( (kb + 1023) / 1024 ))
}

# Memory booked for the Node services: the measured RSS plus a quarter (V8's
# heap grows with traffic and a quiet moment is when --optimize runs), and
# 64 MB a process at least.  0 without a Node service.
node_mem_mb() {
  local n rss mb
  read -r n rss < <(node_services_rss)
  [[ $n =~ ^[0-9]+$ && $rss =~ ^[0-9]+$ ]] || { printf '0'; return 0; }
  (( n > 0 )) || { printf '0'; return 0; }
  mb=$(( (rss * 5 + 3) / 4 ))
  (( mb < n * 64 )) && mb=$(( n * 64 ))
  printf '%s' "$mb"
}

# ---------------------------------------------------------------------------
# Shared memory budget
# ---------------------------------------------------------------------------
# Each service used to choose its own slice of RAM (MariaDB 40%, PHP workers
# 50%, Valkey 10%, Elasticsearch 25%).  With three or four services installed
# that adds up to 100-125% before the kernel, nginx and page cache get a byte,
# so the first traffic spike ends in the OOM killer.  Allocate once, from a
# single budget, and leave 20% of RAM for the OS and the web server.
OPT_MEM_TOTAL_MB=0
OPT_DB_SIZE_MB=0
OPT_ES_SIZE_MB=0
OPT_MEM_BUDGET_MB=0
OPT_PHP_BUDGET_MB=0
OPT_PHP_CHILDREN=0
# The worker allowance measured just before this run paused PHP-FPM for a
# MariaDB package upgrade (0: it did not; 1.22.106).
OPT_PHP_WARM_MB=0
OPT_MARIADB_BUDGET_MB=0
OPT_MARIADB_KEPT_MB=0
# The pool live before this run (0 = unknown); the report names a shrink.
OPT_MARIADB_LIVE_MB=0
# MariaDB memory outside the buffer pool booked by the plan (1.22.5):
# fixed buffers + active queries x (session buffers + tmp_table_size/2);
# the part that did not fit the room PHP leaves; the tmp_table_size cap the
# plan set to make it fit (0 = none, read by mariadb_compute_profile); the
# resulting tmp_table_size; the active-query estimate (thread_pool_size).
OPT_MARIADB_NONPOOL_MB=0
OPT_MARIADB_NONPOOL_SHORT_MB=0
OPT_MARIADB_TMP_CAP_MB=0
OPT_MARIADB_TMP_MB=0
OPT_MARIADB_ACTIVE_THREADS=0
OPT_VALKEY_BUDGET_MB=0
OPT_VALKEY_LIVE_MB=0
# maxmemory in force before this run when the plan lowers it (else 0).
OPT_VALKEY_PREV_MB=0
# RAM outside every booked service and the 10% OS floor, for the RDB
# snapshot fork's worst-case copy-on-write (report only, 1.22.5).
OPT_VALKEY_COW_ROOM_MB=0
# Why the plan chose the cache size (valkey_guard_maxmemory_mb): plan, live,
# full, raised, capped or explicit.  Read by the report and the dry run.
OPT_VALKEY_GUARD=""
OPT_ES_BUDGET_MB=0
OPT_ES_KEPT_MB=0
# Memory booked inside OPT_MEM_BUDGET_MB that no service setting names.
# OPT_ES_DIRECT_MB: the Elasticsearch direct (off-heap) ceiling, an operator
# -XX:MaxDirectMemorySize or the JVM's own heap/2; OPT_ES_DIRECT_BOOKED_MB:
# the part of it booked in the budget (less than the ceiling only below
# 4 GB, where part sits in the OS headroom); OPT_HUGEPAGES_MB: the OPcache
# huge-page reservation.
OPT_ES_DIRECT_MB=0
OPT_ES_DIRECT_BOOKED_MB=0
OPT_ES_DIRECT_OPERATOR=0
# OPT_ES_CACHE_MB: index store kept in the page cache; OPT_ES_CACHE_FREE_MB:
# RAM left for it after the booked services and the OS floor;
# OPT_ES_PRELOAD=1 when it fits (index.store.preload: ["*"]).
OPT_ES_CACHE_MB=0
OPT_ES_CACHE_FREE_MB=0
OPT_ES_PRELOAD=0

# Preload decision with hysteresis: STORE MB of index, FREE MB of RAM left,
# ON=1 when the managed block preloads already.  Switching on needs 5%
# growth room (the same data+5% rule as MariaDB); staying on only needs the index itself to fit.
es_direct_credit_used_mb() {
  # The part of the sub-4 GB direct-memory credit the ceiling really uses:
  # direct (operator value, else heap/2) minus what is booked, within the
  # credit.  Arguments: heap op_direct booked credit.
  local heap=$1 op=$2 booked=$3 credit=$4 dir used
  if (( op > 0 )); then dir=$op; else dir=$(( (heap + 1) / 2 )); fi
  used=$(( dir - booked ))
  (( used < 0 )) && used=0
  (( used > credit )) && used=$credit
  printf '%s' "$used"
}

es_preload_fits() {
  local store=$1 free=$2 on=${3:-0}
  (( store > 0 )) || return 1
  if (( on )); then
    (( store <= free ))
  else
    (( store + store / 20 <= free ))
  fi
}
OPT_HUGEPAGES_MB=0
# Centrifugo (1.22.48): booked like the huge pages, off the services'
# share, from its expected sockets (centrifugo_mem_mb); 0 without it.
OPT_CENTRIFUGO_MB=0
# Node.js services (1.22.50): their measured RSS plus a quarter, booked the
# same way (node_mem_mb); 0 without one.
OPT_NODE_MB=0
# The Anubis challenge (1.22.51): its GOMEMLIMIT, booked the same way
# (anubis_mem_mb); 0 when ANUBIS is off.
OPT_ANUBIS_MB=0
# Below the 4 GB class a PHP-FPM or Valkey still running from an earlier
# install is never tuned (mem_gate_allows) but still uses memory (1.22.58):
# detect_installed_services flags it and the plan reserves it read-only
# (PHP: the pool's measured RSS; Valkey: its live maxmemory), as for a
# redis-server package.  It used to book nothing, so MariaDB and
# Elasticsearch were sized into memory the running pool already held.
OPT_GATED_PHP=0
OPT_GATED_VALKEY=0
OPT_GATED_PHP_MB=0
# Set while plan_install_budget() runs.  A fresh install has no live database
# or index to measure, so the planner must use the same empty-data floors that
# --optimize applies instead of the larger "unmeasured" fallbacks.
OPT_INSTALL_PLAN=0
# Set by optimize_plan (--optimize --dry-run).  The real --optimize moves
# explicit-options.conf to /tmp (reset_operator_overrides) before it plans,
# so its planner never sees --php children= or --mariadb size=; the preview
# leaves the file in place and must plan as if it were already gone, or it
# prints the operator sizes while the run writes the hardware profile.
OPT_PLAN_RESET_PENDING=0

# explicit_option as the planner must see it: nothing while a profile reset
# is pending (see OPT_PLAN_RESET_PENDING).  Every planner read goes through
# here so the preview and the run cannot diverge key by key.
plan_explicit_option() {
  (( ${OPT_PLAN_RESET_PENDING:-0} )) && return 1
  explicit_option "$@"
}

# RAM available to this host in MB.  Like effective_cpus, honour a cgroup
# memory limit: inside a container or an LXC-class VPS /proc/meminfo reports
# the hypervisor's RAM, which would size PHP workers, the buffer pool and the
# kernel limits for memory this guest cannot use.
mem_total_mb() {
  local mb limit=""
  mb=$(awk '/^MemTotal:/{printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || true)
  [[ $mb =~ ^[0-9]+$ ]] && (( mb > 0 )) || mb=1024
  if [[ -r /sys/fs/cgroup/memory.max ]]; then
    limit=$(< /sys/fs/cgroup/memory.max)
  elif [[ -r /sys/fs/cgroup/memory/memory.limit_in_bytes ]]; then
    limit=$(< /sys/fs/cgroup/memory/memory.limit_in_bytes)
  fi
  if [[ $limit =~ ^[0-9]+$ ]] && (( limit > 0 )); then
    limit=$(( limit / 1024 / 1024 ))
    (( limit > 0 && limit < mb )) && mb=$limit
  fi
  printf '%s' "$mb"
}

# Directory size in whole MB (0 when missing).  The optional patterns are
# passed to du --exclude so log/undo/temp files are not counted as data.
dir_size_mb() {
  local dir=$1 mb=""
  shift
  [[ -d $dir ]] || { printf '0'; return 0; }
  local -a excl=()
  local pat
  for pat in "$@"; do excl+=("--exclude=${pat}"); done
  mb=$(du -sm "${excl[@]}" "$dir" 2>/dev/null | awk 'NR==1 { print $1 }' || true)
  [[ $mb =~ ^[0-9]+$ ]] || mb=0
  printf '%s' "$mb"
  return 0
}

# Data + index bytes for user schemas as whole MB.  The InnoDB buffer pool
# should be able to hold this working set when the RAM budget permits.
mariadb_data_size_mb() {
  local bytes
  command -v mariadb >/dev/null 2>&1 || return 0
  bytes=$(mariadb -N -B -e "
    SELECT COALESCE(SUM(data_length + index_length), 0)
    FROM information_schema.tables
    WHERE table_schema NOT IN
      ('mysql','information_schema','performance_schema','sys');" 2>/dev/null || true)
  [[ $bytes =~ ^[0-9]+$ ]] || return 0
  printf '%s' $(( bytes / 1024 / 1024 ))
}

# Fallback when SQL is unavailable (served stopped): estimate the live store
# from the data directory.  Used only when the exact query cannot run.
mariadb_data_dir_size_mb() {
  local dir
  dir=$(mariadb -N -B -e 'SELECT @@datadir' 2>/dev/null | head -n1 || true)
  if [[ -z $dir || ! -d $dir ]]; then
    for dir in /var/lib/mariadb /var/lib/mysql; do
      [[ -d $dir ]] && break
    done
  fi
  # Redo/undo logs, temp tablespaces and binlogs are not data+index; counting
  # them made the fallback disagree with the information_schema measurement
  # (a fresh install was sized from 300 MB of log files, then shrunk by the
  # first --optimize).
  dir_size_mb "$dir" 'ib_logfile*' 'ibtmp*' 'undo*' 'aria_log*' '*.log' \
    '*-bin.*' 'ddl_recovery*' 'ib_buffer_pool' 'tc.log'
  return 0
}

# The live buffer pool, in MB.  Used to avoid shrinking a pool an operator
# already sized for this host.
mariadb_current_pool_mb() {
  local bytes
  command -v mariadb >/dev/null 2>&1 || return 0
  bytes=$(mariadb -N -B -e 'SELECT @@innodb_buffer_pool_size' 2>/dev/null || true)
  [[ $bytes =~ ^[0-9]+$ ]] || return 0
  printf '%s' $(( bytes / 1024 / 1024 ))
}

# innodb_buffer_pool_chunk_size in MB: an online resize rounds the pool up
# to whole chunks.  0 or unknown (10.11.12+ and 11.8 have no chunks) -> 0.
mariadb_current_chunk_mb() {
  local bytes
  command -v mariadb >/dev/null 2>&1 || return 0
  bytes=$(mariadb -N -B -e 'SELECT @@innodb_buffer_pool_chunk_size' 2>/dev/null || true)
  [[ $bytes =~ ^[0-9]+$ ]] || return 0
  printf '%s' $(( bytes / 1024 / 1024 ))
}

# Elasticsearch may intentionally listen on a non-loopback address (for
# example an IPv4 address used by a XenForo instance on another host).
# Resolve the endpoint the node is configured to use instead of assuming
# 127.0.0.1:9200.  http.host wins over network.host, matching Elasticsearch.
# Every address of a host KEY (http.host, network.host) in an
# elasticsearch.yml, one per line: a scalar, a comma string, a flow list
# ([a, "b"], on one or more lines) or block items (- a) below, quotes and comments
# stripped.  Only the first occurrence of the key counts.
elasticsearch_yaml_hosts() { # yml key-regex
  awk -v k="$2" -v q="'" '
    function emit(v) {
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
      gsub("^[\"" q "]|[\"" q "]$", "", v)
      if (v != "") print v
    }
    function items(v,   n, i, a) {
      sub(/^\[/, "", v); sub(/\]$/, "", v)
      n = split(v, a, ",")
      for (i = 1; i <= n; i++) emit(a[i])
    }
    flow {
      v = $0; sub(/^[[:space:]]*#.*$/, "", v); sub(/[[:space:]]+#.*$/, "", v)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
      acc = acc v
      if (v ~ /\]$/) { items(acc); exit }
      next
    }
    block {
      if ($0 ~ /^[[:space:]]*(#|$)/) next
      if ($0 !~ /^[[:space:]]*-[[:space:]]/) exit
      v = $0; sub(/^[[:space:]]*-[[:space:]]*/, "", v); sub(/[[:space:]]+#.*$/, "", v)
      emit(v); next
    }
    $0 ~ ("^[[:space:]]*" k "[[:space:]]*:") {
      v = $0; sub("^[[:space:]]*" k "[[:space:]]*:", "", v)
      sub(/[[:space:]]+#.*$/, "", v); sub(/^[[:space:]]*#.*$/, "", v)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
      if (v == "") { block = 1; next }
      if (v ~ /^\[/ && v !~ /\]$/) { flow = 1; acc = v; next }
      # A list that setup.sh before 1.22.102 wrote back as one string.
      if (v ~ ("^[\"" q "][[].*,.*[]][\"" q "]$")) v = substr(v, 2, length(v) - 2)
      items(v); exit
    }
  ' "$1" 2>/dev/null || true
}

# shellcheck disable=SC2120  # default argument; callers may pass a path
elasticsearch_http_url() {
  local yml=${1:-/etc/elasticsearch/elasticsearch.yml}
  local raw host="" port="" hosts="" item first="" special=""

  if [[ -r $yml ]]; then
    hosts=$(elasticsearch_yaml_hosts "$yml" 'http[.]host')
    [[ -n $hosts ]] || hosts=$(elasticsearch_yaml_hosts "$yml" 'network[.]host')
    raw=$(sed -nE 's/^[[:space:]]*http\.port[[:space:]]*:[[:space:]]*//p' "$yml" 2>/dev/null | head -n1)
    port=$(printf '%s' "$raw" | tr -dc '0-9')
  fi

  if [[ ! $port =~ ^[0-9]+$ ]] || (( port < 1 || port > 65535 )); then
    port=9200
  fi

  # A list binds every entry: a loopback or wildcard entry is probed on
  # loopback, else the first concrete address, else a _site_/_global_
  # address.  Interface names (_eth0_) cannot be resolved here.
  while IFS= read -r item; do
    case $item in
      0.0.0.0|localhost|_local_|_local:ipv4_) host=127.0.0.1; break ;;
      127.*) host=$item; break ;;
      "::"|"[::]"|"::1"|"[::1]"|_local:ipv6_) host="[::1]"; break ;;
      _site_|_global_|_site:*_|_global:*_) [[ -n $special ]] || special=$item ;;
      _*_|"") ;;
      *) [[ -n $first ]] || first=$item ;;
    esac
  done <<<"$hosts"
  [[ -n $host ]] || host=$first
  if [[ -z $host && -n $special ]]; then
    host=$(detect_local_ipv4 2>/dev/null || true)
  fi
  [[ -n $host ]] || host=127.0.0.1

  host=${host#\[}
  host=${host%\]}
  [[ $host == *:* ]] && host="[${host}]"
  printf 'http://%s:%s' "$host" "$port"
}

# True when the exact HTTP endpoint appears in the kernel listener table.
# Used as a fallback when a firewall or NAT prevents the host from probing
# its own non-loopback address, so a healthy restart is not rolled back.
# First numeric / string value of KEY in a flat Elasticsearch JSON reply (no
# jq dependency; the replies are filter_path-trimmed and small).
es_json_num() {
  printf '%s\n' "$1" | sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p" | head -n1
}
es_json_str() {
  printf '%s\n' "$1" | sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" | head -n1
}

elasticsearch_listener_on() {
  local url=$1 hostport port
  hostport=${url#*://}
  port=${hostport##*:}
  command -v ss >/dev/null 2>&1 || return 0
  if ss -H -ltn 2>/dev/null | awk '{print $4}' | grep -qxF -- "$hostport"; then
    return 0
  fi
  # A wildcard bind is reachable on every local address, including a specific
  # non-loopback address; ss prints it as 0.0.0.0, [::] or *.
  ss -H -ltn 2>/dev/null | awk '{print $4}' \
    | grep -qE "^(0\\.0\\.0\\.0|\\[::\\]|\\*):${port}$"
}

# Allocated index store size (primary + replicas) in whole MB.
elasticsearch_data_size_mb() {
  local bytes resp url
  command -v curl >/dev/null 2>&1 || return 0
  for url in "$(elasticsearch_http_url)" "http://127.0.0.1:9200"; do
    resp=$(curl -fsS --max-time 3 \
      "${url}/_cluster/stats?filter_path=indices.store.size_in_bytes" \
      2>/dev/null || true)
    [[ -n $resp ]] && break
  done
  [[ -n $resp ]] || return 0
  bytes=$(es_json_num "$resp" size_in_bytes)
  [[ $bytes =~ ^[0-9]+$ ]] || bytes=0
  printf '%s' $(( bytes / 1024 / 1024 ))
}

# Fallback when the HTTP API is unavailable: estimate the index store from
# the Elasticsearch data directory.
elasticsearch_data_dir_size_mb() {
  dir_size_mb /var/lib/elasticsearch 'translog' '*.log'
  return 0
}

# Current JVM heap in MB.  Prefer the live node stats, then the last -Xmx
# from jvm.options and its drop-ins (the JVM applies them in that order, so
# the managed zz-setup-optimize.options wins).  The planner may still shrink
# a heap that is grossly above the store-derived target.
elasticsearch_current_heap_mb() {
  local bytes val file mb url
  if command -v curl >/dev/null 2>&1; then
    for url in "$(elasticsearch_http_url)" "http://127.0.0.1:9200"; do
      bytes=$(curl -fsS --max-time 3 \
        "${url}/_nodes/stats/jvm?filter_path=nodes.*.jvm.mem.heap_max_in_bytes" \
        2>/dev/null \
        | sed -n 's/.*"heap_max_in_bytes"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' \
        | sort -n | tail -n1 || true)
      if [[ $bytes =~ ^[0-9]+$ ]]; then
        printf '%s' $(( bytes / 1024 / 1024 ))
        return 0
      fi
    done
  fi
  for file in /etc/elasticsearch/jvm.options /etc/elasticsearch/jvm.options.d/*.options; do
    [[ -f $file ]] || continue
    val=$(sed -n 's/^-Xmx\([0-9][0-9]*[kKmMgG]\)$/\1/p' "$file" | tail -n1)
    [[ -n $val ]] || continue
    case ${val: -1} in
      k|K) mb=$(( ${val%?} / 1024 )) ;;
      m|M) mb=${val%?} ;;
      g|G) mb=$(( ${val%?} * 1024 )) ;;
      *) continue ;;
    esac
  done
  [[ -n ${mb:-} ]] && printf '%s' "$mb"
  return 0
}

# Major version of the JDK bundled with Elasticsearch (21 when unknown: every
# supported 8.x/9.x release bundles 21 or newer).
elasticsearch_jdk_major() {
  local v
  v=$(sed -nE 's/^JAVA_VERSION="?([0-9]+).*/\1/p' "${1:-/usr/share/elasticsearch/jdk/release}" 2>/dev/null | head -n1 || true)
  [[ $v =~ ^[0-9]+$ ]] || v=21
  printf '%s' "$((10#$v))"
}

# An operator's -XX:MaxDirectMemorySize in MB, or nothing.  Reads the main
# jvm.options, then the jvm.options.d drop-ins, in the order the JVM applies
# them (the last active line wins).  The stock jvm.options never sets the
# flag, so a fresh install (no file yet) and the next --optimize read the
# same nothing.  zz-setup-optimize.options is ours and never sets it.  A JDK
# version prefix ("17:", "17-:", "9-16:") is honoured against the bundled
# JDK, as the JVM options parser does; commented lines are ignored.  Sizes
# are decimal (HotSpot reads "08m" as 8 MB), so bash never sees an octal.
elasticsearch_operator_direct_mb() {
  local dir=${1:-/etc/elasticsearch/jvm.options.d} main=${2:-/etc/elasticsearch/jvm.options}
  local jdk=${3:-} file line pre num unit lo hi mb=""
  [[ -n $jdk ]] || jdk=$(elasticsearch_jdk_major)
  for file in "$main" "$dir"/*.options; do
    [[ -f $file ]] || continue
    [[ ${file##*/} == zz-setup-optimize.options ]] && continue
    while IFS= read -r line; do
      [[ $line =~ ^(([0-9]+)(-([0-9]*))?:)?-XX:MaxDirectMemorySize=([0-9]+)([kKmMgG]?)[[:space:]]*$ ]] || continue
      pre=${BASH_REMATCH[1]}; num=$((10#${BASH_REMATCH[5]})); unit=${BASH_REMATCH[6]}
      if [[ -n $pre ]]; then
        lo=$((10#${BASH_REMATCH[2]}))
        if [[ -z ${BASH_REMATCH[3]} ]]; then hi=$lo          # "N:"   exactly N
        elif [[ -z ${BASH_REMATCH[4]} ]]; then hi=999        # "N-:"  N or newer
        else hi=$((10#${BASH_REMATCH[4]})); fi               # "N-M:" N..M
        (( jdk >= lo && jdk <= hi )) || continue
      fi
      case $unit in
        k|K) mb=$(( (num + 1023) / 1024 )) ;;
        m|M) mb=$num ;;
        g|G) mb=$(( num * 1024 )) ;;
        *)   mb=$(( (num + 1048575) / 1048576 )) ;;
      esac
    done < <(cat "$file"; [[ -z $(tail -c1 "$file") ]] || echo)
  done
  [[ -n $mb ]] && printf '%s' "$mb"
  return 0
}

# Direct memory booked for a heap: the operator value, or the JVM ergonomic
# heap/2 rounded up (an odd 913 MB heap gets 457, never 456), minus the OS
# headroom credit (non-zero only below 4 GB), never below 0.
es_direct_booked_mb() {
  local heap=${1:-0} op=${2:-0} credit=${3:-0} d
  [[ $op =~ ^[0-9]+$ ]] || op=0
  if (( op > 0 )); then d=$op; else d=$(( (heap + 1) / 2 )); fi
  d=$(( d - credit )); (( d < 0 )) && d=0
  printf '%s' "$d"
}

plan_memory_budget() {
  local total usable
  local has_php=0 has_maria=0 has_cache=0 has_es=0
  # A fresh install has no pool to measure.  It plans at the 64 MB floor that
  # php_worker_allowance_mb measures for a freshly started, idle pool, so the
  # first --optimize after the install reserves the same PHP budget.
  local cpu=1 allowance=64 php_capacity=0 php_floor=0 php_budget=0 children=0
  local maria_target=0 valkey_target=0 es_target=0
  local maria_alloc=0 valkey_alloc=0 es_alloc=0
  local maria_fixed=0 valkey_fixed=0 es_fixed=0
  local data="" current_pool=0 kept_pool=0 maria_capped=0
  local cache_used="" cache_current=0 cache_evicts=1 cache_evicted=-1 cache_cap=0 cache_plan="" cache_keep_mb=0 cache_min_mb=0
  local es_store="" es_kept=0 current_heap=0 es_cap=0
  local remaining data_pool targets_sum alloc_total excess dec
  local explicit=""
  local hp_mb=0 svc_usable=0 es_credit=0 es_op_direct=0 es_book=0
  local es_book_target=0 es_fp_target=0 maria_plan_target=0 es_plan_target=0 over=0 booked=0

  total=$(mem_total_mb)
  (( total > 0 )) || total=1024
  OPT_MEM_TOTAL_MB=$total
  usable=$(( total * 80 / 100 ))
  OPT_MEM_BUDGET_MB=$usable
  OPT_ES_DIRECT_MB=0
  OPT_ES_DIRECT_BOOKED_MB=0
  OPT_ES_DIRECT_OPERATOR=0
  OPT_HUGEPAGES_MB=0
  # Memory pinned outside every service setting.  OPcache huge pages are
  # reserved at boot inside MemTotal, never swapped and not in worker RSS,
  # so they come off the services' share; OPT_MEM_BUDGET_MB and the cache
  # cap keep the plain 80% figure.
  hp_mb=$(hugepages_reserved_mb "$total")
  [[ $hp_mb =~ ^[0-9]+$ ]] || hp_mb=0
  OPT_HUGEPAGES_MB=$hp_mb
  # Centrifugo's sockets (a Go heap that grows with members online) come
  # off the same share; PHP, MariaDB and the cache split what is left.
  OPT_CENTRIFUGO_MB=0
  if [[ " ${OPT_DETECTED[*]} " == *" centrifugo "* ]]; then
    OPT_CENTRIFUGO_MB=$(centrifugo_mem_mb 2>/dev/null || true)
    [[ $OPT_CENTRIFUGO_MB =~ ^[0-9]+$ ]] || OPT_CENTRIFUGO_MB=0
  fi
  # Node.js services (soketi, file shares, pm2) the operator runs: 1.22.50.
  OPT_NODE_MB=$(node_mem_mb 2>/dev/null || true)
  [[ $OPT_NODE_MB =~ ^[0-9]+$ ]] || OPT_NODE_MB=0
  OPT_ANUBIS_MB=$(anubis_mem_mb "$total" 2>/dev/null || true)
  [[ $OPT_ANUBIS_MB =~ ^[0-9]+$ ]] || OPT_ANUBIS_MB=0
  svc_usable=$(( usable - hp_mb - OPT_CENTRIFUGO_MB - OPT_NODE_MB - OPT_ANUBIS_MB ))
  (( svc_usable < 0 )) && svc_usable=0
  # Below the 4 GB class (MEM_GATE_MIN_MB; no huge pages) the Elasticsearch
  # direct ceiling first uses the headroom above a 10% OS floor.  It is a
  # ceiling that a small forum index rarely touches, and booking all of it
  # cut a 2 GB all-in-one's buffer pool by 256 MB.  From the 4 GB class up
  # it is booked in full.
  if (( total < ${MEM_GATE_MIN_MB:-3500} )); then
    es_credit=$(( total - usable - total / 10 ))
    (( es_credit < 0 )) && es_credit=0
  fi
  OPT_PHP_BUDGET_MB=0
  OPT_PHP_CHILDREN=0
  OPT_MARIADB_BUDGET_MB=0
  OPT_MARIADB_KEPT_MB=0
  OPT_MARIADB_LIVE_MB=0
  OPT_VALKEY_BUDGET_MB=0
  OPT_VALKEY_LIVE_MB=0
  OPT_VALKEY_PREV_MB=0
  OPT_VALKEY_COW_ROOM_MB=0
  OPT_VALKEY_GUARD=""
  OPT_ES_BUDGET_MB=0
  OPT_ES_KEPT_MB=0
  OPT_DB_SIZE_MB=0
  OPT_ES_SIZE_MB=0

  [[ " ${OPT_DETECTED[*]} " == *" php:"* ]] && has_php=1
  [[ " ${OPT_DETECTED[*]} " == *" mariadb "* ]] && has_maria=1
  [[ " ${OPT_DETECTED[*]} " == *" valkey "* ]] && has_cache=1
  # A redis-server package still serving (detect_installed_services) is
  # reserved read-only: its live maxmemory, else the Valkey floor, kept
  # verbatim like an explicit size.  It is never tuned.
  local redis_reserve=0
  if (( ! has_cache )) && [[ " ${OPT_DETECTED[*]} " == *" redis "* ]]; then
    has_cache=1
    redis_reserve=1
  elif (( ! has_cache && ${OPT_GATED_VALKEY:-0} )); then
    has_cache=1
    redis_reserve=2
  fi
  # A gated PHP-FPM's pool (OPT_GATED_PHP): its measured RSS, off the
  # services' share like Node.js; nothing is planned for it.
  OPT_GATED_PHP_MB=0
  if (( ! ${OPT_INSTALL_PLAN:-0} && ${OPT_GATED_PHP:-0} )); then
    OPT_GATED_PHP_MB=$(php_fpm_rss_total_mb 2>/dev/null || true)
    [[ $OPT_GATED_PHP_MB =~ ^[0-9]+$ ]] || OPT_GATED_PHP_MB=0
    svc_usable=$(( svc_usable - OPT_GATED_PHP_MB ))
    (( svc_usable < 0 )) && svc_usable=0
  fi
  [[ " ${OPT_DETECTED[*]} " == *" elastic "* ]] && has_es=1
  cpu=$(effective_cpus)
  (( cpu > 0 )) || cpu=1

  # PHP is sized last, but keep a small floor so a database-heavy host still
  # serves requests.  A live pool's measured worker RSS sets the allowance.
  if (( has_php )); then
    if (( ! OPT_INSTALL_PLAN )); then
      local ver php_allowance
      ver=$(php_primary_version 2>/dev/null || true)
      if [[ -n $ver ]]; then
        php_allowance=$(php_worker_allowance_mb 2>/dev/null || true)
        [[ $php_allowance =~ ^[0-9]+$ ]] && allowance=$php_allowance
        # Workers this run restarted read cold: plan with the warm value (1.22.106).
        if (( ${OPT_PHP_WARM_MB:-0} > allowance )); then allowance=$OPT_PHP_WARM_MB; fi
      fi
    fi
    local php_floor_children
    # The pool is always the hardware target (no worker-count option since
    # 1.22.41): the writer starts exactly php_children_floor workers.
    php_floor_children=$(php_children_floor "$total" "$cpu")
    php_capacity=$php_floor_children
    php_floor=$(( php_floor_children * allowance ))
    (( php_floor < 256 )) && php_floor=256
    # The half-budget cap keeps the hardware floor from starving the data
    # tier.
    if (( php_floor > svc_usable / 2 )); then
      php_floor=$(( svc_usable / 2 ))
    fi
  fi

  # MariaDB target: live data+index plus 5%.  Nothing is added for an empty
  # database beyond a small operational minimum, so spare RAM is not wasted
  # on an idle buffer pool.
  # The InnoDB full-text caches (XenForo's MySQL search and any other
  # FULLTEXT table of 64 MB or more, 1.22.60) are measured first:
  # they are fixed non-pool memory (mariadb_fixed_nonpool_mb, 1.22.50).
  MARIADB_FTS_TABLES=0 MARIADB_FTS_MAX_INDEX_MB=0
  if (( has_maria )); then
    mariadb_fts_plan "${MARIADB_FTS_PREDICT:-${OPTIMIZE:-0}}"
    explicit=$(plan_explicit_option mariadb_size_mb 2>/dev/null || true)
    if [[ $explicit =~ ^[0-9]+$ ]] && (( explicit >= 128 )); then
      # An explicit size recorded before 1.22.58 may exceed the budget: it
      # is held to the 80% budget like the installer's check.
      if (( explicit > usable && usable >= 128 )); then
        warn "MariaDB: the recorded size= of ${explicit} MB is above the ${usable} MB memory budget; planning ${usable} MB"
        explicit=$usable
      fi
      maria_target=$explicit
      maria_fixed=1
    else
      data=""
      # A service that is not installed yet has nothing to measure; the
      # directory fallback would count a previous installation's files.
      # An installed one is measured on the install path too, so a re-run
      # of the installer and --optimize plan the same pool for the same data
      # (an empty database: 128 MB on both, not RAM/16 on one of them).
      if (( ! OPT_INSTALL_PLAN )) || pkg_ok mariadb-server; then
        data=$(mariadb_data_size_mb)
        [[ $data =~ ^[0-9]+$ ]] || data=$(mariadb_data_dir_size_mb)
      fi
      [[ $data =~ ^[0-9]+$ ]] || data=0
      OPT_DB_SIZE_MB=$data
      # A live database is sized from its own data: the current data+index
      # size plus 5% for growth.  The buffer pool is the database's page
      # cache, and a pool smaller than the working set turns random reads
      # into disk I/O; measured on this host with a 935 MB table, a 128 MB
      # pool answered 71 k point queries/s with 92% physical reads, while a
      # pool larger than the table answered 212 k/s with none.  The whole
      # database is meant to fit whenever RAM allows (operator rule,
      # 1.22.22): the ceiling is the shared budget itself (80% of total
      # RAM), and the fit below gives PHP, Valkey, Elasticsearch, HugePages
      # and the non-pool memory their reservations first, trimming only when
      # all of them together do not fit.  Until 1.22.22 a host that also ran
      # PHP, Valkey or Elasticsearch capped the pool at half of RAM even with
      # room to spare: a 71 GB database on a 125 GB host got a 64 GB pool
      # while ~25 GB of the budget stayed unbooked.  An empty database, on
      # a fresh install or an existing host, gets the 128 MB operational
      # minimum (1.22.50: a fresh install used to book RAM/16, up to 4 GB,
      # which the first --optimize then shrank online to 128 MB, so the two
      # paths left the same host in two states).  An import (--domain ...
      # sql=) re-plans from the loaded data in its closing pass.
      if (( data > 0 )); then
        maria_target=$(( data + data / 20 ))
        local pool_cap=$(( total * 80 / 100 ))
        (( pool_cap < 256 )) && pool_cap=256
        (( maria_target > pool_cap )) && maria_target=$pool_cap maria_capped=1
        (( maria_target < 128 )) && maria_target=128
      else
        maria_target=128
      fi
    fi
    # The data/floor target before the keep band (kept-pool trim).
    maria_plan_target=$maria_target
    current_pool=$(mariadb_current_pool_mb)
    [[ $current_pool =~ ^[0-9]+$ ]] && OPT_MARIADB_LIVE_MB=$current_pool
    # A target clamped to the RAM cap has no band: the cap is the ceiling.
    if (( ! maria_fixed && ! maria_capped )) && [[ $current_pool =~ ^[0-9]+$ ]] && (( current_pool > 0 )); then
      # A live pool a little above the target is kept: up to one more 5% step
      # plus one chunk (an online resize rounds the pool up to whole chunks;
      # 128 MB, or the live chunk when larger: 10.11 before .12 sizes it
      # pool/64 for a large startup pool, 1 GB on a 64 GB one).
      local chunk_mb
      chunk_mb=$(mariadb_current_chunk_mb)
      [[ $chunk_mb =~ ^[0-9]+$ ]] && (( chunk_mb >= 128 )) || chunk_mb=128
      # Without the band every run would resize the pool by a few MB as the
      # data grows.  A larger pool is shrunk to data+5%: the RAM it held
      # beyond the data was booked for nothing and squeezed PHP and the page
      # cache.  The resize is online (SET GLOBAL), so it costs no restart.
      if (( current_pool > maria_target \
            && current_pool <= maria_target + maria_target / 20 + chunk_mb )); then
        maria_target=$current_pool
        kept_pool=$current_pool
      fi
    fi
  fi

  # Valkey target: twice its data (used_memory, or the peak since start),
  # 128 MB minimum; see valkey_guard_maxmemory_mb for full and
  # non-evicting caches.  The RAM-proportional floor only when no maxmemory
  # is in force and nothing can be measured.
  if (( redis_reserve == 2 )); then
    valkey_target=$(valkey_current_maxmemory_mb 2>/dev/null || true)
    [[ $valkey_target =~ ^[0-9]+$ ]] && (( valkey_target > 0 )) || valkey_target=$(valkey_floor_mb "$total")
    valkey_fixed=1
  elif (( redis_reserve )); then
    valkey_target=$(redis_live_maxmemory_mb 2>/dev/null || true)
    [[ $valkey_target =~ ^[0-9]+$ ]] && (( valkey_target > 0 )) || valkey_target=$(valkey_floor_mb "$total")
    valkey_fixed=1
  elif (( has_cache )); then
    explicit=$(plan_explicit_option valkey_mb 2>/dev/null || true)
    if [[ $explicit =~ ^[0-9]+$ ]] && (( explicit >= 1 )); then
      # An explicit --valkey ram= is the operator's decision: the live-data
      # guard never changes it.
      valkey_target=$explicit
      valkey_fixed=1
      OPT_VALKEY_GUARD=explicit
    else
      # A cache that is not installed yet has nothing to measure.  One that
      # is installed is measured on the install path too, so a re-run of
      # --valkey and the next --optimize write the same maxmemory.
      # cache_measured: the running cache answered, so there is existing data
      # to size from.  Its data is max(used_memory, used_memory_peak): the
      # peak since start covers the busy hours, so a quiet-hour sample never
      # cuts a cache below what its daily load needs.  cache_young: it
      # started less than a day ago, so that peak has not seen a full day yet
      # (or the cache is still refilling); it may grow but not shrink.
      local cache_measured=0 cache_young=0 cache_uptime cache_peak
      if (( ! OPT_INSTALL_PLAN )) || [[ -n $(valkey_active_conf) ]]; then
        cache_used=$(valkey_live_used_mb 2>/dev/null || true)
        cache_current=$(valkey_current_maxmemory_mb 2>/dev/null || true)
        cache_evicts=$(valkey_policy_evicts 2>/dev/null || true)
        if [[ $cache_used =~ ^[0-9]+$ ]]; then
          cache_measured=1
          cache_peak=$(valkey_live_peak_mb 2>/dev/null || true)
          [[ $cache_peak =~ ^[0-9]+$ ]] && (( cache_peak > cache_used )) && cache_used=$cache_peak
          cache_uptime=$(valkey_live_uptime_s 2>/dev/null || true)
          cache_evicted=$(valkey_live_evicted_keys 2>/dev/null || true)
          [[ $cache_evicted =~ ^[0-9]+$ ]] || cache_evicted=-1
          [[ $cache_uptime =~ ^[0-9]+$ ]] && (( cache_uptime < 86400 )) && cache_young=1
          # INFO evicted_keys counts from the last start, and a full cache
          # reloads its RDB at the limit: 0 means "not full" only after a day.
          if (( cache_young )); then cache_evicted=-1; fi
        fi
      fi
      # A stopped cache falls back to its snapshot.  dump.rdb is compressed
      # and smaller than the loaded data, so it may raise maxmemory (guard)
      # but never shrinks it: the floor below keeps the current size.
      [[ $cache_used =~ ^[0-9]+$ ]] || cache_used=$(valkey_data_size_mb)
      [[ $cache_used =~ ^[0-9]+$ ]] || cache_used=0
      [[ $cache_current =~ ^[0-9]+$ ]] || cache_current=0
      [[ $cache_evicts =~ ^[01]$ ]] || cache_evicts=1
      if (( cache_used > 0 )); then
        OPT_VALKEY_LIVE_MB=$cache_used
      fi
      # The most the host can give the cache: the whole usable budget.
      cache_cap=$usable
      (( cache_cap < 256 )) && cache_cap=256
      # Existing data is sized as twice its peak (the guard below) with a 128 MB
      # minimum, so an idle cache no longer holds RAM/64 it does not use.
      # A cache that cannot be measured, or started less than a day ago,
      # keeps its current maxmemory (it may still be raised); with no
      # maxmemory in force (nothing installed yet) it
      # gets the RAM-proportional floor, which gives it room before the
      # operator has to size it.
      local floor_mb=128
      if (( ! cache_measured || cache_young )); then
        if (( cache_current > 0 )); then
          floor_mb=$cache_current
          (( floor_mb > cache_cap )) && floor_mb=$cache_cap
          (( floor_mb < 128 )) && floor_mb=128
          cache_keep_mb=$floor_mb
        else
          floor_mb=$(valkey_floor_mb "$total")
        fi
      fi
      # 1.22.70: an evicting cache that has evicted keys over a full day
      # gets at least the RAM-proportional floor an install gives it.  The
      # guard keeps a full cache at its current size, so one sized down to
      # its target on a quiet day and filled later stayed at that size for
      # good, evicting, unless the operator ran --valkey ram=.  It now
      # regrows to RAM/64 (128 MB to 1 GB); above that `ram=` still decides.
      if (( cache_measured && ! cache_young && cache_evicts && cache_evicted > 0 \
            && cache_current > 0 && cache_used * 100 >= cache_current * 83 )); then
        local ram_floor
        ram_floor=$(valkey_floor_mb "$total")
        (( ram_floor > cache_cap )) && ram_floor=$cache_cap
        (( ram_floor > floor_mb )) && floor_mb=$ram_floor
      fi
      cache_min_mb=$(( cache_used * 120 / 100 ))
      (( cache_min_mb < floor_mb )) && cache_min_mb=$floor_mb
      cache_plan=$(valkey_guard_maxmemory_mb "$floor_mb" "$cache_used" "$cache_current" "$cache_cap" "$cache_evicts" 1 "$cache_evicted")
      valkey_target=${cache_plan%% *}
      OPT_VALKEY_GUARD=${cache_plan##* }
      # Above the floor, twice the data is the ordinary target, not a rescue.
      if [[ $OPT_VALKEY_GUARD == raised ]]; then
        OPT_VALKEY_GUARD=live
      fi
      # The current size was kept because the cache is young or could not
      # be measured, not because its data asked for it: name that, or the
      # report says "twice the peak ... up to 10% above that is kept" next to a
      # 998 MB maxmemory holding 20 MB (a cache apt had just restarted).
      if [[ $OPT_VALKEY_GUARD == plan ]] && (( cache_keep_mb > 0 && valkey_target == cache_keep_mb )); then
        if (( ! cache_measured )); then
          OPT_VALKEY_GUARD=unmeasured
        elif (( cache_young )); then
          OPT_VALKEY_GUARD=young
        fi
      fi
    fi
    (( valkey_target < 128 )) && valkey_target=128
  fi

  # Elasticsearch heap: a quarter of the live index store, with a 512 MB
  # operational minimum; the store itself (+5%) is reserved as page cache
  # further down.
  if (( has_es )); then
    explicit=$(plan_explicit_option elastic_mb 2>/dev/null || true)
    if [[ $explicit =~ ^[0-9]+$ ]] && (( explicit >= 1 )); then
      es_target=$explicit
      es_fixed=1
    else
      es_store=""
      if (( ! OPT_INSTALL_PLAN )) || pkg_ok elasticsearch; then
        es_store=$(elasticsearch_data_size_mb)
        [[ $es_store =~ ^[0-9]+$ ]] || es_store=$(elasticsearch_data_dir_size_mb)
      fi
      [[ $es_store =~ ^[0-9]+$ ]] || es_store=0
      OPT_ES_SIZE_MB=$es_store
      # The heap does not hold the index: the OS page cache serves the store
      # and the heap holds fielddata, aggregations and request buffers.  A
      # quarter of the store (rounded up to 512 MB) is ample for forum/blog
      # search; sizing the heap to the store took RAM from the page cache
      # and MariaDB.  Capped at 25% of RAM like the stand-alone fallback.
      es_target=$(( es_store / 4 ))
      (( es_target < 512 )) && es_target=512
      es_cap=$(( total * 25 / 100 ))
      (( es_cap < 512 )) && es_cap=512
      (( es_target > es_cap )) && es_target=$es_cap
    fi
    # The page-cache reservation below needs the store size with an explicit
    # heap too.
    if [[ -z $es_store ]] && { (( ! OPT_INSTALL_PLAN )) || pkg_ok elasticsearch; }; then
      es_store=$(elasticsearch_data_size_mb)
      [[ $es_store =~ ^[0-9]+$ ]] || es_store=$(elasticsearch_data_dir_size_mb)
      [[ $es_store =~ ^[0-9]+$ ]] || es_store=0
      OPT_ES_SIZE_MB=$es_store
    fi
    (( es_target < 512 )) && es_target=512
    (( es_target > 31744 )) && es_target=31744
    # Round the target up once, before the live-heap comparison, so the 2%
    # drift window is measured against the value that will be written.
    es_target=$(( (es_target + 511) / 512 * 512 ))
    (( es_target > 31744 )) && es_target=31744
    # The grid never lifts an automatic heap past its 25% cap (1.22.58): a
    # 3.9 GB host with a 4 GB index was given 1024 MB (26% of RAM) plus
    # its direct memory.  It rounds down there, to the 512 MB floor at least.
    if (( ! es_fixed && es_cap > 0 && es_target > es_cap )); then
      es_target=$(( es_cap / 512 * 512 ))
      (( es_target < 512 )) && es_target=512
    fi
    # The target before the keep band (a kept heap that does not fit, below).
    es_plan_target=$es_target
    current_heap=$(elasticsearch_current_heap_mb)
    # 1.22.53: a live heap on the 512 MB grid at the target or
    # one step above the target is kept too.  An index store that hovers
    # around a 2 GB boundary (merges shrink it, new posts grow it) moved the
    # target 512 MB back and forth, and every --optimize restarted
    # Elasticsearch for it.  Only a heap at or above the target: one the
    # fit trimmed below it is planned from the target again.
    # 1.22.70: neither keep rule lifts an automatic heap past the 25% cap:
    # a 1024 MB heap written before 1.22.58 on a 3.9 GB host (cap 975 MB,
    # target 512) sat inside the one-step band and was kept for ever.
    if [[ $current_heap =~ ^[0-9]+$ ]] && (( current_heap > 0 )) \
       && (( es_fixed || es_cap <= 0 || current_heap <= es_cap || current_heap <= es_target )); then
      if (( current_heap * 100 <= es_target * 102 \
            && current_heap * 100 >= es_target * 98 )) \
         || (( current_heap % 512 == 0 && current_heap >= es_target \
            && current_heap <= es_target + 512 && current_heap <= 31744 )); then
        es_target=$current_heap
        es_kept=$current_heap
      fi
    fi
    es_op_direct=$(elasticsearch_operator_direct_mb 2>/dev/null || true)
    [[ $es_op_direct =~ ^[0-9]+$ ]] || es_op_direct=0
    (( es_op_direct > 0 )) && OPT_ES_DIRECT_OPERATOR=1
    # Direct (off-heap) memory: Elasticsearch sets MaxDirectMemorySize to
    # heap/2 when no operator file sets it, so the node can use ~1.5x the
    # heap.  It is booked, not capped: write_es_jvm_options never writes the
    # flag.  Metaspace, code cache and thread stacks (~100-300 MB) are not
    # booked; they stay inside the 20% OS margin.
    es_book_target=$(es_direct_booked_mb "$es_target" "$es_op_direct" "$es_credit")
    es_fp_target=$(( es_target + es_book_target ))
  fi

  # Reserve the live data services first.  PHP keeps only its 8-worker floor
  # during this pass so the data tier can fit; the remainder goes to PHP and
  # finally to the OS page cache.  If all targets cannot fit, scale them
  # proportionally and trim Elasticsearch first, then Valkey, then MariaDB.
  data_pool=$(( svc_usable - php_floor ))
  (( data_pool < 0 )) && data_pool=0
  # Explicit operator sizes are never scaled: the installer writes them
  # verbatim, so the plan reserves them verbatim too; otherwise the next
  # --optimize would shrink what the operator asked for.  An explicit heap
  # still carries its direct share.
  local fixed_sum=0 flex_pool flex_sum
  (( maria_fixed ))  && fixed_sum=$(( fixed_sum + maria_target ))
  (( valkey_fixed )) && fixed_sum=$(( fixed_sum + valkey_target ))
  (( es_fixed ))     && fixed_sum=$(( fixed_sum + es_fp_target ))
  # A kept live pool (keep band) that no longer fits gives up its
  # surplus over the data target first, and only as much as the plan is
  # over.  Splitting from the kept value instead lands on a pool that the
  # next run keeps and splits again (two or more restarts for one input);
  # this way the result either fits and is kept next time, or equals the
  # data target, which is where the next run splits from too.  It never goes
  # below the 256 MB operational floor the split itself lifts to: a small
  # all-in-one keeps the install's 256 MB pool when an empty database makes
  # the data target 128 MB.
  local trim_floor=$maria_target cache_floor=$valkey_target
  if (( kept_pool > 0 && ! maria_fixed && maria_plan_target > 0 )); then
    trim_floor=$maria_plan_target
    (( trim_floor < 256 )) && trim_floor=$(( maria_target < 256 ? maria_target : 256 ))
  fi
  # A kept heap one step above its target goes back to the target when the
  # plan does not fit even after the two trims below.  Split from the kept
  # value, the heap lost 512 MB on this run and 512 MB more on the next: two
  # Elasticsearch restarts for one input.  Decided before the trims, so they
  # take only what the plan is over with the real target.
  (( has_cache && ! valkey_fixed && cache_min_mb > 0 && cache_min_mb < cache_floor )) && cache_floor=$cache_min_mb
  if (( es_kept > 0 && ! es_fixed && es_kept != es_plan_target \
        && trim_floor + cache_floor + es_fp_target > data_pool )); then
    es_target=$es_plan_target
    es_kept=0
    es_book_target=$(es_direct_booked_mb "$es_target" "$es_op_direct" "$es_credit")
    es_fp_target=$(( es_target + es_book_target ))
  fi
  if (( kept_pool > 0 && ! maria_fixed && maria_plan_target > 0 )); then
    over=$(( maria_target + valkey_target + es_fp_target - data_pool ))
    if (( over > 0 )); then
      dec=$(( maria_target - trim_floor )); (( dec > over )) && dec=$over
      (( dec > 0 )) && maria_target=$(( maria_target - dec ))
    fi
  fi
  # Data larger than the budget would take the whole pool in the
  # proportional split and push Elasticsearch and Valkey to their floors.
  # An uncapped explicit PHP reservation can leave less than MariaDB's 256 MB
  # operational floor (or nothing); capping there would book a buffer pool
  # below the floor the split itself enforces, so the floor wins and the
  # overcommit check reports the difference.
  local maria_cap=$data_pool
  (( maria_fixed == 0 && maria_target > maria_cap )) && maria_target=$maria_cap
  # 1.22.95: the cache's room above its data +20% (the doubling, the keep
  # band) is a wish, not a need.  When the targets do not fit it goes first,
  # and only as much as the plan is over, so doubling never costs MariaDB or
  # Elasticsearch memory they had under the +20% rule.
  if (( has_cache && ! valkey_fixed && cache_min_mb > 0 && valkey_target > cache_min_mb )); then
    over=$(( maria_target + valkey_target + es_fp_target - data_pool ))
    if (( over > 0 )); then
      dec=$(( valkey_target - cache_min_mb )); (( dec > over )) && dec=$over
      valkey_target=$(( valkey_target - dec ))
    fi
  fi
  flex_pool=$(( data_pool - fixed_sum ))
  (( flex_pool < 0 )) && flex_pool=0
  targets_sum=$(( maria_target + valkey_target + es_fp_target ))
  if (( targets_sum <= data_pool )); then
    maria_alloc=$maria_target
    valkey_alloc=$valkey_target
    es_alloc=$es_target
    es_book=$es_book_target
  elif (( targets_sum > 0 )); then
    flex_sum=$(( targets_sum - fixed_sum ))
    (( flex_sum > 0 )) || flex_sum=1
    maria_alloc=$maria_target
    valkey_alloc=$valkey_target
    es_alloc=$es_target
    (( maria_fixed ))  || maria_alloc=$(( maria_target * flex_pool / flex_sum ))
    (( valkey_fixed )) || valkey_alloc=$(( valkey_target * flex_pool / flex_sum ))
    (( es_fixed ))     || es_alloc=$(( es_target * flex_pool / flex_sum ))
    # The floors lift a scaled-down share only: they never raise a service
    # above its own target (Valkey's can be 128 MB) or change an explicit size.
    (( has_maria && ! maria_fixed && maria_alloc < 256 && maria_alloc < maria_target )) \
      && maria_alloc=$(( maria_target < 256 ? maria_target : 256 ))
    (( has_cache && ! valkey_fixed && valkey_alloc < 256 && valkey_alloc < valkey_target )) \
      && valkey_alloc=$(( valkey_target < 256 ? valkey_target : 256 ))
    (( has_es && es_alloc < 512 )) && es_alloc=512
    (( has_es )) && es_book=$(es_direct_booked_mb "$es_alloc" "$es_op_direct" "$es_credit")
    alloc_total=$(( maria_alloc + valkey_alloc + es_alloc + es_book ))
    excess=$(( alloc_total - data_pool ))
    while (( excess > 0 )); do
      if (( has_es && ! es_fixed && es_alloc > 512 )); then
        # Each heap MB frees up to 1.5 MB (heap + heap/2 direct); take 2/3
        # of the excess and recompute.  With an operator or credited direct
        # share the next pass takes the rest.  Over-frees at most 1 MB,
        # which goes to PHP.
        dec=$(( (2 * excess + 2) / 3 )); (( dec > es_alloc - 512 )) && dec=$(( es_alloc - 512 ))
        es_alloc=$(( es_alloc - dec ))
        es_book=$(es_direct_booked_mb "$es_alloc" "$es_op_direct" "$es_credit")
        excess=$(( maria_alloc + valkey_alloc + es_alloc + es_book - data_pool ))
      elif (( has_cache && ! valkey_fixed && valkey_alloc > 256 )); then
        dec=$(( valkey_alloc - 256 )); (( dec > excess )) && dec=$excess
        valkey_alloc=$(( valkey_alloc - dec )); excess=$(( excess - dec ))
      elif (( has_maria && ! maria_fixed && maria_alloc > 256 )); then
        dec=$(( maria_alloc - 256 )); (( dec > excess )) && dec=$excess
        maria_alloc=$(( maria_alloc - dec )); excess=$(( excess - dec ))
      else
        break
      fi
    done
  fi
  # The split may have scaled the cache below the data it already holds.
  # Applying that would mass-evict on the next restart, so the same guard
  # runs again on the scaled share.  PHP cannot absorb what the guard gives
  # back: this branch is only reached when the data tier already fills its
  # pool, so PHP sits at its floor.  The amount is therefore taken from the
  # other flexible data services, in the trim order used above
  # (Elasticsearch, then MariaDB); only what their floors cannot give up is
  # left for the overcommit check below.
  if (( has_cache && ! valkey_fixed && valkey_alloc < valkey_target )); then
    # A stopped or just-started cache keeps its size here too (cache_keep_mb):
    # its reading cannot justify a cut, whatever the split took.
    local second_floor=$valkey_alloc
    (( cache_keep_mb > second_floor )) && second_floor=$cache_keep_mb
    cache_plan=$(valkey_guard_maxmemory_mb "$second_floor" "$cache_used" "$cache_current" "$cache_cap" "$cache_evicts" 0 "$cache_evicted")
    valkey_alloc=${cache_plan%% *}
    OPT_VALKEY_GUARD=${cache_plan##* }
    excess=$(( maria_alloc + valkey_alloc + es_alloc + es_book - data_pool ))
    while (( excess > 0 && has_es && ! es_fixed && es_alloc > 512 )); do
      dec=$(( (2 * excess + 2) / 3 )); (( dec > es_alloc - 512 )) && dec=$(( es_alloc - 512 ))
      es_alloc=$(( es_alloc - dec ))
      es_book=$(es_direct_booked_mb "$es_alloc" "$es_op_direct" "$es_credit")
      excess=$(( maria_alloc + valkey_alloc + es_alloc + es_book - data_pool ))
    done
    if (( excess > 0 && has_maria && ! maria_fixed && maria_alloc > 256 )); then
      dec=$(( maria_alloc - 256 )); (( dec > excess )) && dec=$excess
      maria_alloc=$(( maria_alloc - dec )); excess=$(( excess - dec ))
    fi
  fi
  # A pool trimmed below its data target (the database does not fit beside
  # the other services) books MariaDB's memory outside the pool from its own
  # share (1.22.22 review): with the whole budget given to the pool, the
  # room PHP leaves was ~0, tmp_table_size fell to its 16 MB floor and the
  # session buffers spilled into the 20% OS margin.  The share moves out of
  # the pool and is held for MariaDB, not handed to PHP below.  A database
  # that fits keeps the old order (PHP first, non-pool from what is left).
  # Only the part of the pool above half of RAM (the pre-1.22.22 cap) is
  # used for it: below that the pool is what earlier releases wrote, and the
  # 1.22.5 rule (the short part stays in the 20% OS margin, the pool is not
  # cut for it) still holds, so small hosts keep their pools.
  local maria_np_reserve=0
  if (( has_maria && ! maria_fixed && maria_alloc < maria_target && maria_alloc > total / 2 )); then
    local np_threads=$cpu np_above=$(( maria_alloc - total / 2 ))
    (( np_threads > 64 )) && np_threads=64
    maria_np_reserve=$(mariadb_nonpool_mb "$total" "$np_threads" "$(mariadb_tmp_table_mb "$total" "$maria_alloc")")
    [[ $maria_np_reserve =~ ^[0-9]+$ ]] || maria_np_reserve=0
    (( maria_np_reserve > np_above )) && maria_np_reserve=$np_above
    maria_alloc=$(( maria_alloc - maria_np_reserve ))
    # The trimmed share moves with PHP's measured worker allowance and
    # Valkey's data from run to run; without a band every --optimize would
    # resize the live pool by a few hundred MB (online, but each shrink
    # evicts hot pages).  A live pool within one 5% step plus one chunk of
    # the new share is kept, as for an untrimmed pool; what it holds above
    # the share comes off PHP's flexible part below (remaining).
    local live_pool chunk2
    live_pool=$(mariadb_current_pool_mb 2>/dev/null || true)
    chunk2=$(mariadb_current_chunk_mb 2>/dev/null || true)
    [[ $chunk2 =~ ^[0-9]+$ ]] && (( chunk2 >= 128 )) || chunk2=128
    if [[ $live_pool =~ ^[0-9]+$ ]] && (( live_pool > 0 )); then
      local band=$(( maria_alloc / 20 + chunk2 ))
      if (( live_pool >= maria_alloc - band && live_pool <= maria_alloc + band && live_pool < maria_target )); then
        maria_alloc=$live_pool
        kept_pool=$live_pool
      fi
    fi
  fi
  # A "kept" live value that the split then changed is no longer kept: the
  # heap must be normalised below, or this run writes an odd size (913 MB)
  # and the next run rewrites it (two restarts for the same inputs).
  (( es_kept != 0 && es_alloc != es_kept )) && es_kept=0
  (( kept_pool != 0 && maria_alloc != kept_pool )) && kept_pool=0
  # PHP gets what the data tier did not need, bounded by CPU and the 50%-RAM
  # ceiling.  Eight workers are always kept when PHP is installed.
  remaining=$(( svc_usable - maria_alloc - valkey_alloc - es_alloc - es_book - maria_np_reserve ))
  (( remaining < 0 )) && remaining=0
  # The whole Elasticsearch index should sit in RAM: the heap holds no index
  # data, the OS page cache does, and index.store.preload loads every file
  # into it when the index opens (after each restart and boot).  The 20%
  # outside the service budget is page cache already; above a 10% kernel/OS
  # floor that leaves 10% of RAM.  Only the part of the index (plus 5%
  # growth room) that does not fit there comes off PHP's share, never off the
  # data services, and PHP keeps its worker floor below.
  local es_cache_room es_cache_need
  OPT_ES_CACHE_MB=0
  OPT_ES_CACHE_FREE_MB=0
  OPT_ES_PRELOAD=0
  if (( has_es && OPT_ES_SIZE_MB > 0 )); then
    es_cache_need=$(( OPT_ES_SIZE_MB + OPT_ES_SIZE_MB / 20 ))
    # Below 4 GB part of the 10% OS share is already credited to the direct-memory
    # ceiling (the unbooked part of it); it must not be counted twice.
    es_cache_room=$(( total - usable - total / 10 - $(es_direct_credit_used_mb "$es_alloc" "$es_op_direct" "$es_book" "$es_credit") ))
    (( es_cache_room < 0 )) && es_cache_room=0
    if (( es_cache_need > es_cache_room )); then
      remaining=$(( remaining - (es_cache_need - es_cache_room) ))
      (( remaining < 0 )) && remaining=0
    fi
    OPT_ES_CACHE_MB=$OPT_ES_SIZE_MB
  fi
  if (( has_php )); then
    local floor_children=$php_floor_children
    children=$(( remaining / allowance ))
    (( children > php_capacity )) && children=$php_capacity
    (( children < floor_children )) && children=$floor_children
    (( children > 512 && children > floor_children )) && children=512
    php_budget=$(( children * allowance ))
    if (( php_budget > remaining && children > floor_children )); then
      children=$(( remaining / allowance ))
      (( children < floor_children )) && children=$floor_children
      php_budget=$(( children * allowance ))
    fi
  fi

  # MariaDB memory outside the buffer pool (1.22.5): the fixed buffers (log
  # buffer, Aria page cache, key_buffer) plus, per active query
  # (thread_pool_size), the session buffers and half of tmp_table_size.  It
  # is booked from the room PHP leaves inside the budget, never by cutting
  # workers: the pool is already at its hardware target (php_children_floor)
  # and the writer never goes below it.  When that room is too small,
  # tmp_table_size/max_heap_table_size are capped to fit (16 MB steps, never
  # below MariaDB's 16 MB default); what still does not fit is reported
  # (OPT_MARIADB_NONPOOL_SHORT_MB) and stays in the 20% OS margin, where it
  # lived before 1.22.5: the overcommit check, the snapshot room and the
  # Elasticsearch preload estimate keep their figures (transient per-query
  # buffers; no new "host too small" warning, no pool or worker change).
  local maria_nonpool=0 maria_short=0
  OPT_MARIADB_NONPOOL_MB=0
  OPT_MARIADB_NONPOOL_SHORT_MB=0
  OPT_MARIADB_TMP_CAP_MB=0
  OPT_MARIADB_TMP_MB=0
  OPT_MARIADB_ACTIVE_THREADS=0
  if (( has_maria )); then
    local m_threads=$cpu m_tmp m_room m_avail m_fit
    (( m_threads > 64 )) && m_threads=64
    m_tmp=$(mariadb_tmp_table_mb "$total" "$maria_alloc")
    maria_nonpool=$(mariadb_nonpool_mb "$total" "$m_threads" "$m_tmp")
    # The reserve is MariaDB's: a PHP floor or Elasticsearch page-cache
    # deficit in remaining must not use it up.
    m_room=$(( remaining - php_budget ))
    (( m_room < 0 )) && m_room=0
    m_room=$(( m_room + maria_np_reserve ))
    if (( maria_nonpool > m_room )); then
      m_avail=$(( m_room - $(mariadb_fixed_nonpool_mb "$total") - (m_threads * 5 + 1) / 2 ))
      m_fit=0
      (( m_avail > 0 )) && m_fit=$(( m_avail * 2 / m_threads / 16 * 16 ))
      (( m_fit < 16 )) && m_fit=16
      if (( m_fit < m_tmp )); then
        OPT_MARIADB_TMP_CAP_MB=$m_fit
        m_tmp=$(mariadb_tmp_table_mb "$total" "$maria_alloc" "$m_fit")
        maria_nonpool=$(mariadb_nonpool_mb "$total" "$m_threads" "$m_tmp")
      fi
      (( maria_nonpool > m_room )) && maria_short=$(( maria_nonpool - m_room ))
    fi
    OPT_MARIADB_NONPOOL_MB=$maria_nonpool
    OPT_MARIADB_NONPOOL_SHORT_MB=$maria_short
    OPT_MARIADB_TMP_MB=$m_tmp
    OPT_MARIADB_ACTIVE_THREADS=$m_threads
  fi

  # Normalise the search heap to a 512 MB boundary unless it is a preserved
  # live value.
  if (( has_es && es_alloc > 0 && es_kept == 0 )); then
    es_alloc=$(( es_alloc / 512 * 512 ))
    (( es_alloc < 512 )) && es_alloc=512
  fi
  # The direct share follows the heap that is written.
  if (( has_es )); then
    if (( es_op_direct > 0 )); then
      OPT_ES_DIRECT_MB=$es_op_direct
    else
      OPT_ES_DIRECT_MB=$(( (es_alloc + 1) / 2 ))
    fi
    es_book=$(es_direct_booked_mb "$es_alloc" "$es_op_direct" "$es_credit")
    OPT_ES_DIRECT_BOOKED_MB=$es_book
  fi

  # The operational floors (256 MB MariaDB/Valkey, 512 MB Elasticsearch, the
  # PHP worker floor) cannot be trimmed; on a 1 GB host running every service
  # they exceed the budget.  Record the overcommit so the plan and the report
  # say so instead of printing allocations that look as if they fit.  The
  # comparison uses the PHP budget that is actually reserved (the earlier
  # hardware php_floor is capped at half the budget for the data-tier split) and
  # includes the booked Elasticsearch direct memory and OPcache huge pages.
  OPT_MEM_OVERCOMMIT_MB=0
  booked=$(( maria_alloc + valkey_alloc + es_alloc + es_book + php_budget + hp_mb + OPT_CENTRIFUGO_MB + OPT_NODE_MB + OPT_ANUBIS_MB + OPT_GATED_PHP_MB ))
  # The snapshot fork of the cache may copy up to its maxmemory (1.22.5):
  # report the room left for it; the plan does not shrink the cache for it.
  OPT_VALKEY_COW_ROOM_MB=$(( total - booked - total / 10 ))
  (( OPT_VALKEY_COW_ROOM_MB < 0 )) && OPT_VALKEY_COW_ROOM_MB=0
  # Preload only when the index (plus 5% growth) fits the RAM left after
  # every booked service and the 10% kernel/OS floor; preloading an index
  # that cannot stay resident would only evict MariaDB's and PHP's pages.
  # Hysteresis: switching preload on needs the 5% growth room, staying on
  # only needs the index itself to fit, so a store hovering at the edge does
  # not flip the static setting (an Elasticsearch restart) on every run.
  # PHP is counted at the 64 MB-per-worker floor here, not at the live
  # allowance: the allowance swings between cold and warm pools (64-192 MB
  # per worker), far more than the 5% band, and page cache is reclaimable,
  # so an optimistic PHP figure costs a few cache misses, not an OOM.
  if (( OPT_ES_CACHE_MB > 0 )); then
    local php_floor_mb=$(( children * 64 ))
    (( php_floor_mb > php_budget )) && php_floor_mb=$php_budget
    OPT_ES_CACHE_FREE_MB=$(( total - (booked - php_budget + php_floor_mb) - total / 10 \
      - $(es_direct_credit_used_mb "$es_alloc" "$es_op_direct" "$es_book" "$es_credit") ))
    (( OPT_ES_CACHE_FREE_MB < 0 )) && OPT_ES_CACHE_FREE_MB=0
    local es_on=0
    elasticsearch_preload_active && es_on=1
    es_preload_fits "$OPT_ES_CACHE_MB" "$OPT_ES_CACHE_FREE_MB" "$es_on" && OPT_ES_PRELOAD=1
  fi
  if (( booked > usable )); then
    OPT_MEM_OVERCOMMIT_MB=$(( booked - usable ))
    # With many CPUs and little RAM the PHP workers alone can be over the half
    # of the budget held for them while a data service is still above its
    # floor.  That host is not too small, so the cause is named.
    if (( php_budget > svc_usable / 2 )) \
       && (( (has_maria && ! maria_fixed && maria_alloc > 256) \
             || (has_cache && ! valkey_fixed && valkey_alloc > 256 && valkey_alloc > cache_min_mb) \
             || (has_es && ! es_fixed && es_alloc > 512) )); then
      warn "Memory plan: the PHP worker floor (${children} workers x ${allowance} MB, shared pages counted in each) goes ${OPT_MEM_OVERCOMMIT_MB} MB above the ${usable} MB budget, into the 20% of RAM kept for the OS; no service was cut for it"
    else
      warn "Memory plan: service floors and reserved memory (Elasticsearch direct ${es_book} MB, huge pages ${hp_mb} MB, Centrifugo ${OPT_CENTRIFUGO_MB} MB, Node.js ${OPT_NODE_MB} MB, Anubis ${OPT_ANUBIS_MB} MB) exceed the ${usable} MB budget by ${OPT_MEM_OVERCOMMIT_MB} MB; this host is too small for the selected services"
    fi
  fi

  OPT_MARIADB_BUDGET_MB=$maria_alloc
  OPT_MARIADB_KEPT_MB=$kept_pool
  OPT_VALKEY_BUDGET_MB=$valkey_alloc
  # A computed size below the maxmemory in force is a shrink, whichever
  # guard branch produced it (the scaled second pass reports "raised" for
  # a value that is still lower than today's); name it for the report.
  if (( has_cache && ! valkey_fixed && cache_current > 0 && valkey_alloc < cache_current )) \
     && [[ $OPT_VALKEY_GUARD != capped ]]; then
    OPT_VALKEY_GUARD=shrunk
    OPT_VALKEY_PREV_MB=$cache_current
  fi
  OPT_ES_BUDGET_MB=$es_alloc
  OPT_ES_KEPT_MB=$es_kept
  OPT_PHP_CHILDREN=$children
  OPT_PHP_BUDGET_MB=$php_budget
  return 0
}

# PHP-FPM worker count for this host.  One formula for the memory plan, the
# pool writer and the dry run so a fresh install, --optimize and the preview
# always agree.  Arguments: cpus, total RAM MB, an optional live pool count
# (accepted for signature compatibility and reported by the pool writer, but
# never used to size the pool) and an explicit --php children= value.
#
#   * target: working threads per logical CPU, in tenths, follows the
#     blocking profile of the host (php_workers_per_cpu_tenths).  When PHP
#     and a local MariaDB share a flash-backed bare-metal host the pool is
#     one worker per core (the page is CPU-bound).  A host that can
#     block instead of compute (spinning disk, remote database, shared
#     virtual CPU) gets 1.5-2.0 workers per core.
#   * explicit value: `--php children=` wins, clamped to floor..max(512,
#     2 x CPUs) so a typo cannot create a 10 000-process pool.
#   * RAM: at the 96 MB reservation divisor the target still wins, so a
#     small host is not under-provisioned; the reservation is a planning
#     estimate, not a hard limit.
# SETUP_PHP_WORKERS_PER_CPU (e.g. 1.0, 1.5, 2.0) pins the factor for an
# operator or a test that wants the old two-per-core profile.
php_workers_per_cpu_tenths() {
  local disk class pin=${SETUP_PHP_WORKERS_PER_CPU:-}
  if [[ -n $pin ]]; then
    local tenths
    tenths=$(awk -v v="$pin" 'BEGIN{ if (v+0 > 0) printf "%d", (v*10)+0.5 }' 2>/dev/null || true)
    if [[ $tenths =~ ^[0-9]+$ ]] && (( tenths > 0 )); then
      printf '%s' "$tenths"
      return 0
    fi
  fi
  disk=$(storage_class 2>/dev/null || true)
  [[ -n $disk ]] || disk=ssd
  # A spinning disk (or a database on another machine) blocks; the pool needs
  # a slot to switch to while a worker waits.
  [[ $disk == hdd ]] && { printf 20; return 0; }
  host_has_local_db || { printf 15; return 0; }
  class=$(host_server_type 2>/dev/null || true)
  [[ $class == vps ]] && { printf 15; return 0; }
  printf 10
}

# True when a MariaDB instance runs on this host, whether it is already
# installed (--optimize) or is part of this install run.  Both paths must
# answer the same way or a fresh install and the next --optimize would size
# the pool differently.
host_has_local_db() {
  [[ ${ENABLED[mariadb]:-0} -eq 1 ]] && return 0
  [[ " ${OPT_DETECTED[*]:-} " == *" mariadb "* ]] && return 0
  pkg_ok mariadb-server 2>/dev/null && return 0
  return 1
}

# Workers for CPU cores at a tenths-of-a-worker factor.  Pure: the tests pin
# the factor, the tuner derives it from the hardware profile.
php_children_from_tenths() {
  local cpu=$1 tenths=$2 n
  [[ $cpu =~ ^[0-9]+$ ]] && (( cpu > 0 )) || cpu=1
  [[ $tenths =~ ^[0-9]+$ ]] && (( tenths > 0 )) || tenths=10
  n=$(( (cpu * tenths + 9) / 10 ))
  (( n < 2 )) && n=2
  # At most 512 workers (1.22.58).  The plan's 512 clamp sat below the
  # capacity cap and the floor, so it never applied: a 256-thread host on
  # HDD got 512, a 384-thread one 768 static workers (about 144 GB at
  # 192 MB each).  The writer and the plan read the same value.
  (( n > 512 )) && n=512
  printf '%s' "$n"
}

# Minimum pool size: the hardware target, never below two workers (a pool of
# one cannot answer a second request while the first is in the database).
# 1.22.76: held to what half the RAM carries at the plan's largest worker
# allowance (192 MB, php_worker_allowance_mb), so one worker per 384 MB.  The
# memory plan already capped PHP's share at half, but the writer started
# every worker of a host with many CPUs and little RAM (16 on 4 GB).
# From 384 MB per worker up nothing changes.
php_children_floor() {
  local ram_mb=$1 cpu=${2:-0} tenths n cap
  [[ $cpu =~ ^[0-9]+$ ]] && (( cpu > 0 )) || cpu=$(effective_cpus)
  (( cpu > 0 )) || cpu=1
  tenths=$(php_workers_per_cpu_tenths)
  n=$(php_children_from_tenths "$cpu" "$tenths")
  if [[ $ram_mb =~ ^[1-9][0-9]*$ ]]; then
    cap=$(( ram_mb / 384 ))
    (( cap < 2 )) && cap=2
    (( n > cap )) && n=$cap
  fi
  printf '%s' "$n"
}

# listen.backlog of a PHP-FPM pool: how many requests may wait for a worker
# (1.22.77, pool writer and dry run).  128 per worker on a Unix socket: about
# 4 s of XenForo pages.  It was the host-wide backlog (49152 on 12 CPUs):
# under more load than PHP can serve the wait then grew past what visitors
# stay for, and every page was rendered for someone who had left.  At 1.5x
# capacity the short queue answered 2.6 times as many pages and the site was
# normal again after 4 s, not 34 (tests/stress-site/overload.py).  Past it
# nginx answers 502 at once (connect() gives EAGAIN).  A TCP listener keeps
# the host-wide value: a full TCP queue drops the SYN, so the client hangs in
# retries instead of getting an answer.
php_listen_backlog() { # workers listen
  local host n
  host=$(effective_backlog)
  [[ ${2:-} == /* && $1 =~ ^[1-9][0-9]*$ ]] || { printf '%s' "$host"; return 0; }
  n=$(( $1 * 128 ))
  (( n > host )) && n=$host
  printf '%s' "$n"
}

# nginx worker limits shared by tune_nginx_configs and the dry run.
# worker_processes is two thirds of the effective CPU count (nginx's "auto"
# counts the affinity mask, not a cgroup quota).
nginx_worker_limits() {
  local nproc=$1 per_core_conn=2048 per_core_fds=8192
  # Two workers per three CPUs, floor 2.  A worker's only job on a cached
  # guest hit is TLS termination, and every extra worker competes with PHP
  # and MariaDB for the same cores.  On the 12-thread EPYC audit host this
  # served ~11% more cached req/s than `auto` (= nproc).
  # Proxy-only hosts (no PHP or MariaDB) keep the same rule (1.22.66,
  # measured on the Xeon test host: a proxy on 4 threads, 2 vs 4 workers,
  # 5 rounds).  At 10 connections both served the same 21k cached req/s
  # at the same p99; saturated, 4 workers served 55-60 % more cache hits
  # but p99 rose 2.7x (6.4 -> 17 ms at 200 connections); at 50
  # connections 4 workers were 20 % slower in 2 of 5 rounds.  Below
  # saturation the extra workers gain nothing.
  NGINX_WORKER_PROCESSES=$(( nproc * 2 / 3 ))
  (( NGINX_WORKER_PROCESSES < 2 )) && NGINX_WORKER_PROCESSES=2
  # A VPS shares its NIC queue and hypervisor with neighbours; the kernel
  # backlogs are already halved there (sysctl_target_somaxconn), so the
  # per-worker connection table follows (1024/core, 4096 fds/core).
  if host_is_vps; then
    per_core_conn=1024
    per_core_fds=4096
  fi
  NGINX_WORKER_RLIMIT=$(tune_clamp $(( nproc * per_core_fds )) 65536 524288)
  # 1.22.70: the per-worker table is also held to a 262144-slot total over
  # all workers.  It grew with the CPU count per worker while the worker
  # count grew too: 42 workers x 65535 slots on 64 CPUs, 170 x 65535 on
  # 256, about 0.45 KB each that nginx touches at start (1.2-5 GB nobody
  # booked).  Hosts up to 12 CPUs (8 workers, 24576 each) are unchanged.
  # The 8192 floor per worker wins from 49 CPUs up (33 workers or more), on
  # purpose: connections are not spread evenly, and a worker that runs out
  # refuses clients while others idle.  The total then passes 262144 (344064
  # on 64 CPUs, about 150 MB).
  local per_conn=$(( nproc * per_core_conn )) total_cap=262144
  (( per_conn > total_cap / NGINX_WORKER_PROCESSES )) && per_conn=$(( total_cap / NGINX_WORKER_PROCESSES ))
  NGINX_WORKER_CONNECTIONS=$(tune_clamp "$per_conn" 8192 65535)
  (( NGINX_WORKER_CONNECTIONS > NGINX_WORKER_RLIMIT - 1024 )) && NGINX_WORKER_CONNECTIONS=$(( NGINX_WORKER_RLIMIT - 1024 ))
  (( NGINX_WORKER_CONNECTIONS < 1024 )) && NGINX_WORKER_CONNECTIONS=1024
  # Centrifugo (1.22.48): every member WebSocket holds two nginx connections
  # (the browser's and the upstream to 127.0.0.1:8000) for as long as the
  # page is open, on top of the request load above.  They are spread over
  # the workers with a quarter of headroom for an uneven spread; the
  # rlimit follows (a power of two, at most 524288, the unit floor).  Only
  # a host running it pays the larger connection table (~0.5 KB a slot).
  local ws per
  ws=$(nginx_centrifugo_sockets)
  if [[ $ws =~ ^[1-9][0-9]*$ ]]; then
    per=$(( (ws * 2 * 5 / 4 + NGINX_WORKER_PROCESSES - 1) / NGINX_WORKER_PROCESSES ))
    NGINX_WORKER_CONNECTIONS=$(( NGINX_WORKER_CONNECTIONS + per ))
    while (( NGINX_WORKER_RLIMIT < NGINX_WORKER_CONNECTIONS + 1024 && NGINX_WORKER_RLIMIT < 524288 )); do
      NGINX_WORKER_RLIMIT=$(( NGINX_WORKER_RLIMIT * 2 ))
    done
    (( NGINX_WORKER_RLIMIT > 524288 )) && NGINX_WORKER_RLIMIT=524288
    (( NGINX_WORKER_CONNECTIONS > NGINX_WORKER_RLIMIT - 1024 )) && NGINX_WORKER_CONNECTIONS=$(( NGINX_WORKER_RLIMIT - 1024 ))
  fi
  # nginx must NOT keep idle FastCGI connections to PHP-FPM.  Every idle
  # keepalive slot pins one FPM worker (FPM waits on the same socket for the
  # next request) and the cache is per nginx worker.  On the dev host that produced
  # 16 idle connections for 16 workers; any request that landed on an nginx
  # worker without a cached connection then waited for the upstream
  # keepalive_timeout (60 s default) for a worker to be freed.  Measured on
  # the live 8 CPU host: 4-7 of every 64 non-cacheable /login requests took
  # 60-112 s; after removing the cache, 3 x 128 requests had p99 33-38 ms and
  # no request above 93 ms, with identical p50 (24-25 ms) and sequential
  # latency (14 ms).  A Unix-socket connect is cheaper than any keepalive
  # benefit here.
  return 0
}

# Expected Centrifugo member sockets nginx proxies (0 without Centrifugo):
# setup.sh's unit, or --centrifugo in this run (an install sizes nginx for
# it from the start).  NGINX_CENTRIFUGO_CONNS is the test hook.
nginx_centrifugo_sockets() {
  if [[ -n ${NGINX_CENTRIFUGO_CONNS+x} ]]; then printf '%s' "${NGINX_CENTRIFUGO_CONNS:-0}"; return 0; fi
  declare -F centrifugo_conns >/dev/null || { printf 0; return 0; }
  if (( ${ENABLED[centrifugo]:-0} )) || centrifugo_unit_is_ours; then
    centrifugo_conns
  else
    printf 0
  fi
}

# gzip level 4, 3 on 1-2 CPUs (Brotli: nginx_brotli_level).  There is
# no override (SETUP_GZIP_LEVEL was removed in 1.22.5 and is not read).
nginx_gzip_level() {
  # gzip is the fallback for the few clients without Brotli.
  local level=4
  (( $(effective_cpus) <= 2 )) && level=3
  printf '%s' "$level"
}

# open_file_cache max for a host: RAM-proportional (8 entries per MB,
# 10000..200000) but never more than the descriptors a worker keeps after its
# connections, since every cached entry is an open fd.  Shared by the tuner
# and the dry run.  Arguments: RAM MB, worker_rlimit_nofile, worker_connections.
nginx_open_file_cache_max() {
  local mem_mb=$1 rlimit=$2 conns=$3 open_files fd_room
  open_files=$(tune_clamp $(( mem_mb * 8 )) 10000 200000)
  fd_room=$(( rlimit - conns - 1024 ))
  (( fd_room < 1000 )) && fd_room=1000
  (( open_files > fd_room )) && open_files=$fd_room
  printf '%s' "$open_files"
}
# worker_rlimit_nofile that covers a worker's worst case: a client and an
# upstream socket per connection, the open-file cache and 1024 spare (logs,
# temp files).  RLIMIT CONNS OFC -> RLIMIT raised to a power of two when the
# worst case does not fit (never lowered, at most 524288, the unit floor).
# Only a limit: nothing is allocated, so a higher value costs nothing.
nginx_worker_rlimit_fit() {
  local rlimit=$1 conns=$2 ofc=$3 need p=65536
  need=$(( conns * 2 + ofc + 1024 ))
  (( need <= rlimit )) && { printf '%s' "$rlimit"; return 0; }
  while (( p < need && p < 524288 )); do p=$(( p * 2 )); done
  (( p < rlimit )) && p=$rlimit
  printf '%s' "$p"
}
NGINX_WORKER_PROCESSES=""
NGINX_WORKER_RLIMIT=""
NGINX_WORKER_CONNECTIONS=""

# ---------------------------------------------------------------------------
# File-descriptor plan: every managed service's systemd LimitNOFILE, sized
# together in one place (1.22.5).
# ---------------------------------------------------------------------------
# A unit's limit is that service's own need with headroom, rounded up to a
# power of two, never below the value 1.22.4 wrote (no service may lose
# capacity) and never above fs.nr_open (systemd refuses to start a unit whose
# LimitNOFILE is above it).  The limit each service applies inside its unit
# (nginx worker_rlimit_nofile, PHP-FPM rlimit_files, Valkey maxclients + 32,
# MariaDB open_files_limit, Elasticsearch's 65535 bootstrap minimum) is always
# <= its unit's value.  RLIMIT_NOFILE is per process: the sum of the unit
# limits is checked against fs.file-max (configure_sysctl raises file-max
# within its clamp when the sum is larger; --optimize reports both).
# With today's clamps every need is below its floor, so the units keep the
# 1.22.4 values; the plan guards the invariants when a sizing rule changes.
NOFILE_FLOOR_NGINX=524288
NOFILE_FLOOR_PHP=524288
NOFILE_FLOOR_VALKEY=524288
NOFILE_FLOOR_MARIADB=1048576
NOFILE_FLOOR_ELASTIC=1048576
# Centrifugo (1.22.48): a fresh unit with no 1.22.4 value to keep; 65536
# covers the RAM-class default sockets of a mid-size host.
NOFILE_FLOOR_CENTRIFUGO=65536
# Internal limits that are constants today (php-fpm.conf, the [www] pool,
# 50-server.cnf); the writers read these so the plan and the files agree.
NOFILE_PHP_RLIMIT_FILES=524288
NOFILE_MARIADB_OPEN_FILES_FLOOR=524288
NOFILE_ELASTIC_MIN=65535

NOFILE_PLAN_NGINX_UNIT=""
NOFILE_PLAN_NGINX_INTERNAL=""
NOFILE_PLAN_NGINX_NEED=""
NOFILE_PLAN_NGINX_WORKERS=""
NOFILE_PLAN_PHP_UNIT=""
NOFILE_PLAN_PHP_INTERNAL=""
NOFILE_PLAN_VALKEY_UNIT=""
NOFILE_PLAN_VALKEY_INTERNAL=""
NOFILE_PLAN_MARIADB_UNIT=""
NOFILE_PLAN_MARIADB_INTERNAL=""
NOFILE_PLAN_MARIADB_NEED=""
NOFILE_PLAN_ELASTIC_UNIT=""
NOFILE_PLAN_ELASTIC_INTERNAL=""
NOFILE_PLAN_CENTRIFUGO_UNIT=""
NOFILE_PLAN_CENTRIFUGO_INTERNAL=""

# Smallest power of two >= N (at least 1024).
nofile_pow2() {
  local n=${1:-0} p=1024
  [[ $n =~ ^[0-9]+$ ]] || n=0
  while (( p < n )); do p=$(( p * 2 )); done
  printf '%s' "$p"
}

# Live fs.nr_open, empty when unreadable.  NOFILE_NR_OPEN is the test hook.
nofile_nr_open() {
  local v=${NOFILE_NR_OPEN:-}
  if [[ -z $v && -r /proc/sys/fs/nr_open ]]; then v=$(< /proc/sys/fs/nr_open); fi
  if [[ $v =~ ^[0-9]+$ ]]; then printf '%s' "$v"; fi
  return 0
}

# Unit limit from FLOOR, NEED and the nr_open CAP (optional).  A cap below
# the floor (a kernel ceiling lower than what 1.22.4 already wrote) keeps the
# floor: the service keeps its capacity, and configure_sysctl raises nr_open.
nofile_unit_value() {
  local floor=$1 need=$2 cap=${3:-} v
  v=$(nofile_pow2 "$need")
  if (( v < floor )); then v=$floor; fi
  if [[ $cap =~ ^[0-9]+$ ]] && (( v > cap && cap >= floor )); then v=$cap; fi
  printf '%s' "$v"
}

# Compute the plan into NOFILE_PLAN_*.  Inputs: the effective CPU count and
# RAM (NOFILE_CPUS / NOFILE_RAM_MB override), Valkey maxclients
# (valkey_maxclients; NOFILE_VALKEY_MAXCLIENTS overrides), MariaDB
# max_connections / table_open_cache (MARIADB_PROFILE_*, else their caps).
nofile_plan() {
  local cpus=${NOFILE_CPUS:-} ram=${NOFILE_RAM_MB:-} cap conns ofc rlimit need maxc max_conn open_cache internal
  local saved_wp=$NGINX_WORKER_PROCESSES saved_wr=$NGINX_WORKER_RLIMIT saved_wc=$NGINX_WORKER_CONNECTIONS
  [[ $cpus =~ ^[1-9][0-9]*$ ]] || cpus=$(effective_cpus 2>/dev/null || printf 1)
  [[ $cpus =~ ^[1-9][0-9]*$ ]] || cpus=1
  [[ $ram =~ ^[1-9][0-9]*$ ]] || ram=$(mem_total_mb 2>/dev/null || printf 1024)
  [[ $ram =~ ^[1-9][0-9]*$ ]] || ram=1024
  cap=$(nofile_nr_open)

  # nginx, per worker: a client and an upstream socket per connection, the
  # open_file_cache entries and the log files.
  nginx_worker_limits "$cpus"
  rlimit=$NGINX_WORKER_RLIMIT conns=$NGINX_WORKER_CONNECTIONS
  NOFILE_PLAN_NGINX_WORKERS=$NGINX_WORKER_PROCESSES
  NGINX_WORKER_PROCESSES=$saved_wp NGINX_WORKER_RLIMIT=$saved_wr NGINX_WORKER_CONNECTIONS=$saved_wc
  ofc=$(nginx_open_file_cache_max "$ram" "$rlimit" "$conns")
  NOFILE_PLAN_NGINX_NEED=$(( conns * 2 + ofc + 1024 ))
  # tune_nginx_configs raises worker_rlimit_nofile the same way.
  rlimit=$(nginx_worker_rlimit_fit "$rlimit" "$conns" "$ofc")
  need=$NOFILE_PLAN_NGINX_NEED
  if (( need < rlimit )); then need=$rlimit; fi
  NOFILE_PLAN_NGINX_INTERNAL=$rlimit
  NOFILE_PLAN_NGINX_UNIT=$(nofile_unit_value "$NOFILE_FLOOR_NGINX" "$need" "$cap")

  # PHP-FPM: the master applies rlimit_files to every worker.
  NOFILE_PLAN_PHP_INTERNAL=$NOFILE_PHP_RLIMIT_FILES
  NOFILE_PLAN_PHP_UNIT=$(nofile_unit_value "$NOFILE_FLOOR_PHP" "$NOFILE_PHP_RLIMIT_FILES" "$cap")

  # Valkey: one descriptor per client plus the 32 it reserves for itself.
  maxc=${NOFILE_VALKEY_MAXCLIENTS:-}
  if ! [[ $maxc =~ ^[0-9]+$ ]]; then
    maxc=$(valkey_maxclients 2>/dev/null || true)
  fi
  [[ $maxc =~ ^[0-9]+$ ]] || maxc=100000
  NOFILE_PLAN_VALKEY_INTERNAL=$maxc
  NOFILE_PLAN_VALKEY_UNIT=$(nofile_unit_value "$NOFILE_FLOOR_VALKEY" $(( maxc + 32 )) "$cap")

  # MariaDB raises open_files_limit itself to at least
  # max(10 + max_connections + 2 x table_open_cache, 5 x max_connections);
  # unknown inputs take their caps (100000 connections, 32768 tables).
  max_conn=${MARIADB_PROFILE_MAX_CONN:-}
  open_cache=${MARIADB_PROFILE_OPEN_CACHE:-}
  [[ $max_conn =~ ^[0-9]+$ ]] || max_conn=100000
  [[ $open_cache =~ ^[0-9]+$ ]] || open_cache=32768
  need=$(( 10 + max_conn + 2 * open_cache ))
  if (( max_conn * 5 > need )); then need=$(( max_conn * 5 )); fi
  NOFILE_PLAN_MARIADB_NEED=$need
  internal=$(nofile_pow2 "$need")
  if (( internal < NOFILE_MARIADB_OPEN_FILES_FLOOR )); then internal=$NOFILE_MARIADB_OPEN_FILES_FLOOR; fi
  NOFILE_PLAN_MARIADB_UNIT=$(nofile_unit_value "$NOFILE_FLOOR_MARIADB" "$internal" "$cap")
  if (( internal > NOFILE_PLAN_MARIADB_UNIT )); then internal=$NOFILE_PLAN_MARIADB_UNIT; fi
  NOFILE_PLAN_MARIADB_INTERNAL=$internal

  # Elasticsearch's bootstrap check wants at least 65535.
  NOFILE_PLAN_ELASTIC_INTERNAL=$NOFILE_ELASTIC_MIN
  NOFILE_PLAN_ELASTIC_UNIT=$(nofile_unit_value "$NOFILE_FLOOR_ELASTIC" "$NOFILE_ELASTIC_MIN" "$cap")

  # Centrifugo: one descriptor per socket plus a quarter and 4096
  # (centrifugo_nofile_need); client.connection_limit is the unit's value
  # minus those 4096, an EMFILE guard only.
  need=$(centrifugo_nofile_need 2>/dev/null || true)
  [[ $need =~ ^[0-9]+$ ]] || need=$NOFILE_FLOOR_CENTRIFUGO
  NOFILE_PLAN_CENTRIFUGO_UNIT=$(nofile_unit_value "$NOFILE_FLOOR_CENTRIFUGO" "$need" "$cap")
  NOFILE_PLAN_CENTRIFUGO_INTERNAL=$(( NOFILE_PLAN_CENTRIFUGO_UNIT - 4096 ))
  return 0
}

# One value of the plan: nofile_unit SERVICE / nofile_internal SERVICE
# (nginx|php|valkey|mariadb|elastic|centrifugo).  Falls back to the 1.22.4 value, so a
# unit writer never gets an empty LimitNOFILE.
nofile_unit() {
  local v="" floor
  nofile_plan >/dev/null 2>&1 || true
  case $1 in
    nginx)   v=$NOFILE_PLAN_NGINX_UNIT;   floor=$NOFILE_FLOOR_NGINX ;;
    php)     v=$NOFILE_PLAN_PHP_UNIT;     floor=$NOFILE_FLOOR_PHP ;;
    valkey)  v=$NOFILE_PLAN_VALKEY_UNIT;  floor=$NOFILE_FLOOR_VALKEY ;;
    mariadb) v=$NOFILE_PLAN_MARIADB_UNIT; floor=$NOFILE_FLOOR_MARIADB ;;
    elastic) v=$NOFILE_PLAN_ELASTIC_UNIT; floor=$NOFILE_FLOOR_ELASTIC ;;
    centrifugo) v=$NOFILE_PLAN_CENTRIFUGO_UNIT; floor=$NOFILE_FLOOR_CENTRIFUGO ;;
    *) return 1 ;;
  esac
  [[ $v =~ ^[0-9]+$ ]] || v=$floor
  printf '%s' "$v"
}

nofile_internal() {
  local v="" floor
  nofile_plan >/dev/null 2>&1 || true
  case $1 in
    nginx)   v=$NOFILE_PLAN_NGINX_INTERNAL;   floor=65536 ;;
    php)     v=$NOFILE_PLAN_PHP_INTERNAL;     floor=$NOFILE_PHP_RLIMIT_FILES ;;
    valkey)  v=$NOFILE_PLAN_VALKEY_INTERNAL;  floor=10000 ;;
    mariadb) v=$NOFILE_PLAN_MARIADB_INTERNAL; floor=$NOFILE_MARIADB_OPEN_FILES_FLOOR ;;
    elastic) v=$NOFILE_PLAN_ELASTIC_INTERNAL; floor=$NOFILE_ELASTIC_MIN ;;
    centrifugo) v=$NOFILE_PLAN_CENTRIFUGO_INTERNAL; floor=$(( NOFILE_FLOOR_CENTRIFUGO - 4096 )) ;;
    *) return 1 ;;
  esac
  [[ $v =~ ^[0-9]+$ ]] || v=$floor
  printf '%s' "$v"
}

# Managed services present on this host, one word per unit (php once per
# installed phpX.Y-fpm unit; centrifugo only for setup.sh's unit, which
# carries its marker line).  NOFILE_PRESENT (space-separated) and
# NOFILE_UNIT_DIRS are test hooks.
nofile_present_services() {
  local d f
  local -a dirs
  if [[ -n ${NOFILE_PRESENT+x} ]]; then
    for f in $NOFILE_PRESENT; do printf '%s\n' "$f"; done
    return 0
  fi
  read -r -a dirs <<< "${NOFILE_UNIT_DIRS:-/etc/systemd/system /lib/systemd/system /usr/lib/systemd/system}"
  for d in "${dirs[@]}"; do
    [[ -d $d ]] || continue
    for f in "$d"/nginx.service "$d"/php*-fpm.service "$d"/valkey-server.service \
             "$d"/mariadb.service "$d"/elasticsearch.service; do
      [[ -f $f && ! -L $f ]] && printf '%s\n' "${f##*/}"
    done
    # An if, not &&: the loop's status is the pipeline's (pipefail), and a
    # host without the unit must not fail the caller.
    f="$d/centrifugo.service"
    if [[ -f $f && ! -L $f ]] && grep -qxF '# setup-centrifugo-unit 1.22' "$f" 2>/dev/null; then printf '%s\n' "${f##*/}"; fi
  done | sort -u | while IFS= read -r f; do
    case $f in
      nginx.service) printf 'nginx\n' ;;
      php*-fpm.service) printf 'php\n' ;;
      valkey-server.service) printf 'valkey\n' ;;
      mariadb.service) printf 'mariadb\n' ;;
      elasticsearch.service) printf 'elastic\n' ;;
      centrifugo.service) printf 'centrifugo\n' ;;
    esac
  done | awk '$0 != "valkey" || !v++'
}

# Sum of the unit limits of the present services (for fs.file-max).
nofile_plan_sum() {
  local s sum=0
  nofile_plan >/dev/null 2>&1 || true
  while IFS= read -r s; do
    [[ -n $s ]] || continue
    sum=$(( sum + $(nofile_unit "$s") ))
  done < <(nofile_present_services)
  printf '%s' "$sum"
}

# --optimize report lines: one per present service (unit limit / internal
# limit), then fs.file-max against the sum.  NOFILE_FILE_MAX is the test hook.
nofile_plan_report_lines() {
  local s seen=" " sum fmax=${NOFILE_FILE_MAX:-} php_n=0
  nofile_plan >/dev/null 2>&1 || true
  while IFS= read -r s; do
    [[ $s == php ]] && php_n=$(( php_n + 1 ))
    [[ -n $s && $seen != *" $s "* ]] || continue
    seen+="$s "
  done < <(nofile_present_services)
  [[ $seen == " " ]] && return 0
  [[ $seen == *" nginx "* ]] && printf 'LimitNOFILE nginx: unit %s / worker_rlimit_nofile %s (per-worker need %s, %s workers)\n' \
    "$NOFILE_PLAN_NGINX_UNIT" "$NOFILE_PLAN_NGINX_INTERNAL" "$NOFILE_PLAN_NGINX_NEED" "$NOFILE_PLAN_NGINX_WORKERS"
  [[ $seen == *" php "* ]] && printf 'LimitNOFILE php-fpm (%s unit%s): unit %s / rlimit_files %s\n' \
    "$php_n" "$( (( php_n > 1 )) && printf s)" "$NOFILE_PLAN_PHP_UNIT" "$NOFILE_PLAN_PHP_INTERNAL"
  [[ $seen == *" valkey "* ]] && printf 'LimitNOFILE valkey: unit %s / maxclients %s (+32 reserved)\n' \
    "$NOFILE_PLAN_VALKEY_UNIT" "$NOFILE_PLAN_VALKEY_INTERNAL"
  [[ $seen == *" mariadb "* ]] && printf 'LimitNOFILE mariadb: unit %s / open_files_limit %s (need %s)\n' \
    "$NOFILE_PLAN_MARIADB_UNIT" "$NOFILE_PLAN_MARIADB_INTERNAL" "$NOFILE_PLAN_MARIADB_NEED"
  [[ $seen == *" elastic "* ]] && printf 'LimitNOFILE elasticsearch: unit %s / bootstrap minimum %s\n' \
    "$NOFILE_PLAN_ELASTIC_UNIT" "$NOFILE_PLAN_ELASTIC_INTERNAL"
  [[ $seen == *" centrifugo "* ]] && printf 'LimitNOFILE centrifugo: unit %s / connection_limit %s (%s expected sockets)\n' \
    "$NOFILE_PLAN_CENTRIFUGO_UNIT" "$NOFILE_PLAN_CENTRIFUGO_INTERNAL" "$(centrifugo_conns 2>/dev/null || printf '?')"
  sum=$(nofile_plan_sum)
  if [[ -z $fmax && -r /proc/sys/fs/file-max ]]; then fmax=$(< /proc/sys/fs/file-max); fi
  if [[ $fmax =~ ^[0-9]+$ ]] && (( fmax < sum )); then
    printf 'WARN fs.file-max %s is below the sum of the unit limits %s\n' "$fmax" "$sum"
  else
    printf 'fs.file-max %s covers the sum of the unit limits %s\n' "${fmax:-unknown}" "$sum"
  fi
  return 0
}

# Disk basis of the cache budget in MB: the size of the cache filesystem,
# capped at 10x its free space (so a 5% share never exceeds half of what is
# free).  Free space alone moved with the install itself: nginx is tuned
# before PHP, MariaDB and Elasticsearch take ~2 GB, so on a small disk the
# first --optimize rewrote every max_size/keys_zone and broke
# install/optimize parity.
nginx_disk_free_mb() {
  local mb
  # The cache zones live under /home (nginx_cache_dirs), which can be its
  # own filesystem; measure that one, not the web root.
  local dir=/home
  [[ -d $dir ]] || dir=/var/www
  local basis='NR==2{s=$2; f=$4*10; print (f < s ? f : s)}'
  mb=$(df -Pm "$dir" 2>/dev/null | awk "$basis" || true)
  [[ $mb =~ ^[0-9]+$ ]] || mb=$(df -Pm / 2>/dev/null | awk "$basis" || true)
  [[ $mb =~ ^[0-9]+$ ]] || mb=10240
  printf '%s' "$mb"
}

# Record (or clear) the explicit operator sizes of this run before the memory
# plan is built, so the plan reserves them and a later --optimize keeps them.
# The installers used to write these after tuning, which left the first
# install's plan blind to --mariadb size=, --valkey ram= and --elastic ram=
# and made the next --optimize re-split RAM.
record_explicit_options() {
  local v mb
  if [[ ${ENABLED[mariadb]:-0} -eq 1 ]]; then
    v=${OPT[mariadb.size]:-auto}
    if [[ ${v,,} != auto ]] && mb=$(size_to_mb "$v") && [[ -n $mb ]]; then
      explicit_option_set mariadb_size_mb "$mb"
    else
      explicit_option_unset mariadb_size_mb
    fi
  fi
  if [[ ${ENABLED[valkey]:-0} -eq 1 ]]; then
    v=${OPT[valkey.ram]:-auto}
    if [[ ${v,,} != auto ]] && mb=$(size_to_mb "$v") && [[ -n $mb ]]; then
      explicit_option_set valkey_mb "$mb"
    else
      explicit_option_unset valkey_mb
    fi
  fi
  if [[ ${ENABLED[elastic]:-0} -eq 1 ]]; then
    v=${OPT[elastic.ram]:-auto}
    if [[ ${v,,} != auto ]] && mb=$(size_to_mb "$v") && [[ -n $mb ]]; then
      explicit_option_set elastic_mb "$mb"
    else
      explicit_option_unset elastic_mb
    fi
  fi
}

# Planned memory for a data service, or the stand-alone fallback when no plan
# exists (a direct helper call or a unit test).  One owner for the fallback
# formulas so a fresh install and --optimize cannot disagree.
service_mem_mb() {
  local svc=$1 mb ram
  ram=$(mem_total_mb)
  case $svc in
    mariadb)
      mb=${OPT_MARIADB_BUDGET_MB:-0}
      # Stand-alone fallback (no plan): the planner's empty-database
      # minimum, so a helper call cannot size the pool differently from an
      # install or --optimize.
      (( mb > 0 )) || mb=128 ;;
    valkey)
      mb=${OPT_VALKEY_BUDGET_MB:-0}
      (( mb > 0 )) || mb=$(valkey_floor_mb "$ram") ;;
    elastic)
      # The plan already normalises its value to a 512 MB step and may keep
      # an operator heap unrounded; never round it again here.
      mb=${OPT_ES_BUDGET_MB:-0}
      if (( mb <= 0 )); then
        mb=$(( ram * 25 / 100 )); (( mb > 31744 )) && mb=31744
        mb=$(( mb / 512 * 512 )); (( mb < 512 )) && mb=512
      fi ;;
    *) return 1 ;;
  esac
  printf '%s' "$mb"
}

# Build the same shared memory plan for a fresh install that --optimize builds
# for an existing host.  Services that are about to be installed are treated as
# present so PHP/MariaDB/Valkey/Elasticsearch are sized against one budget from
# the first write instead of each claiming its own percentage of RAM.
plan_install_budget() {
  # Start from what is already on the host, then add this run's services: a
  # later `--php --mariadb` on an nginx host must size the data tier exactly
  # like the next --optimize will.  The nginx cache is only re-sized when
  # --nginx is part of the run (its tuner needs the repository sync, nginx -t
  # and a rollback); the check below names the gap instead.
  detect_installed_services
  local -a host_services=("${OPT_DETECTED[@]}")
  [[ ${ENABLED[nginx]:-0} -eq 1   && " ${OPT_DETECTED[*]} " != *" nginx "*   ]] && OPT_DETECTED+=(nginx)
  [[ ${ENABLED[php]:-0} -eq 1     && " ${OPT_DETECTED[*]} " != *" php:"*     ]] && OPT_DETECTED+=("php:${OPT[php.ver]:-auto}")
  [[ ${ENABLED[mariadb]:-0} -eq 1 && " ${OPT_DETECTED[*]} " != *" mariadb "* ]] && OPT_DETECTED+=(mariadb)
  [[ ${ENABLED[valkey]:-0} -eq 1  && " ${OPT_DETECTED[*]} " != *" valkey "*  ]] && OPT_DETECTED+=(valkey)
  [[ ${ENABLED[elastic]:-0} -eq 1 && " ${OPT_DETECTED[*]} " != *" elastic "* ]] && OPT_DETECTED+=(elastic)
  [[ ${ENABLED[centrifugo]:-0} -eq 1 && " ${OPT_DETECTED[*]} " != *" centrifugo "* ]] && OPT_DETECTED+=(centrifugo)
  # The services do not exist yet, so their size probes cannot return data.
  # Let the planner use the empty-data floors instead of the unmeasured
  # fallbacks; a re-run on an installed host still uses the measured values.
  OPT_INSTALL_PLAN=1
  plan_memory_budget
  OPT_INSTALL_PLAN=0
  info "$(memory_plan_summary)"
  # nginx_cache_budget_mb gives an nginx-only host 50% of RAM (10% of the
  # cache disk) and a host with PHP or a data tier 30% or 25%: adding PHP or
  # MariaDB to an installed nginx without --nginx leaves the larger cache in
  # place, and that RAM is now booked for the new services too.
  if [[ ${ENABLED[nginx]:-0} -ne 1 && " ${host_services[*]} " == *" nginx "* ]]; then
    local -a run_services=("${OPT_DETECTED[@]}")
    local ram_mb disk_mb cache_was cache_now
    ram_mb=$(mem_total_mb)
    disk_mb=$(nginx_disk_free_mb)
    cache_now=$(nginx_cache_budget_mb "$ram_mb" "$disk_mb")
    OPT_DETECTED=("${host_services[@]}")
    cache_was=$(nginx_cache_budget_mb "$ram_mb" "$disk_mb")
    OPT_DETECTED=("${run_services[@]}")
    if (( cache_now < cache_was )); then
      warn "nginx cache budget stays at ${cache_was} MB (sized for the previous service set) until the next --optimize or --nginx run, which sets ${cache_now} MB for these services"
    fi
  fi
  # The PHP worker factor depends on a local database (1.5 per CPU without
  # one, 1.0 with one on a dedicated SSD host).  A --mariadb run on a host
  # whose PHP was installed earlier does not touch the pool (only the named
  # services are), so it keeps the larger count until --optimize; say so,
  # as for the nginx cache above.
  if [[ ${ENABLED[mariadb]:-0} -eq 1 && ${ENABLED[php]:-0} -ne 1 \
        && " ${host_services[*]} " == *" php:"* && " ${host_services[*]} " != *" mariadb "* ]]; then
    local pool_now pool_plan
    pool_now=$(php_pool_max_children)
    pool_plan=$(php_children_floor "$(mem_total_mb)" "$(effective_cpus)")
    if [[ $pool_now =~ ^[0-9]+$ && $pool_plan =~ ^[0-9]+$ ]] && (( pool_now != pool_plan )); then
      warn "PHP-FPM keeps ${pool_now} workers (sized without a local database) until the next --optimize or --php run, which sets ${pool_plan} for this host"
    fi
  fi
}

# MariaDB non-pool memory booked by plan_memory_budget (1.22.5), one line for
# the --optimize report and the dry run.  Nothing when MariaDB is not planned.
mariadb_nonpool_summary() {
  (( ${OPT_MARIADB_NONPOOL_MB:-0} > 0 )) || return 0
  local fixed
  fixed=$(mariadb_fixed_nonpool_mb "${OPT_MEM_TOTAL_MB:-0}")
  printf 'non-pool memory booked %sMB (fixed %sMB + %s active queries x (2.5MB session buffers + tmp_table_size %sMB/2)); PHP workers changed: 0' \
    "$OPT_MARIADB_NONPOOL_MB" "$fixed" "${OPT_MARIADB_ACTIVE_THREADS:-0}" "${OPT_MARIADB_TMP_MB:-0}"
  if (( ${OPT_MARIADB_TMP_CAP_MB:-0} > 0 )); then
    printf '; tmp_table_size/max_heap_table_size capped at %sMB to fit the room PHP leaves' "$OPT_MARIADB_TMP_MB"
  fi
  if (( ${OPT_MARIADB_NONPOOL_SHORT_MB:-0} > 0 )); then
    printf '; %sMB does not fit the room PHP leaves and stays in the 20%% OS margin' "$OPT_MARIADB_NONPOOL_SHORT_MB"
  fi
  return 0
}

# The one-line memory-plan summary used by the installer, --optimize and the
# report.  Four copies of this string used to drift whenever a field was
# added; the label stays a parameter ("Memory plan" vs "Memory budget").
# shellcheck disable=SC2120
memory_plan_summary() {
  local label=${1:-Memory plan}
  printf '%s: %sMB usable of %sMB (PHP=%sMB MariaDB=%sMB Cache=%sMB Elasticsearch=%sMB' \
    "$label" \
    "${OPT_MEM_BUDGET_MB:-0}" "${OPT_MEM_TOTAL_MB:-0}" \
    "${OPT_PHP_BUDGET_MB:-0}" "${OPT_MARIADB_BUDGET_MB:-0}" \
    "${OPT_VALKEY_BUDGET_MB:-0}" "${OPT_ES_BUDGET_MB:-0}"
  # Booked memory no service setting names; a host without any of them
  # prints the old string byte for byte.
  if (( ${OPT_ES_DIRECT_MB:-0} > 0 )); then
    printf ' ES-direct=%sMB' "$OPT_ES_DIRECT_MB"
    if (( ${OPT_ES_DIRECT_BOOKED_MB:-0} != OPT_ES_DIRECT_MB )); then
      printf ' (%sMB booked)' "${OPT_ES_DIRECT_BOOKED_MB:-0}"
    fi
  fi
  if (( ${OPT_HUGEPAGES_MB:-0} > 0 )); then
    printf ' HugePages=%sMB' "$OPT_HUGEPAGES_MB"
  fi
  if (( ${OPT_CENTRIFUGO_MB:-0} > 0 )); then
    printf ' Centrifugo=%sMB' "$OPT_CENTRIFUGO_MB"
  fi
  if (( ${OPT_NODE_MB:-0} > 0 )); then
    printf ' Node.js=%sMB' "$OPT_NODE_MB"
  fi
  if (( ${OPT_ANUBIS_MB:-0} > 0 )); then
    printf ' Anubis=%sMB' "$OPT_ANUBIS_MB"
  fi
  if (( ${OPT_GATED_PHP_MB:-0} > 0 )); then
    printf ' PHP-FPM(untuned)=%sMB' "$OPT_GATED_PHP_MB"
  fi
  printf ')'
  return 0
}

# PHP versions --optimize tunes: a pool under /etc/php/X.Y/fpm/pool.d and
# our compiled build for X.Y (php_fpm_is_ours).  A leftover directory with
# no pool (common after `--purge --php ver=X`) is not an installed service,
# and a php-fpm package is never counted (1.22 is source-only).
php_fpm_versions() {
  local d ver
  for d in /etc/php/*/fpm; do
    [[ -d $d ]] || continue
    ver=$(basename "$(dirname "$d")")
    [[ $ver =~ ^[0-9]+\.[0-9]+$ ]] || continue
    compgen -G "${d}/pool.d/*.conf" >/dev/null 2>&1 || continue
    if php_fpm_is_ours "$ver"; then
      printf '%s\n' "$ver"
    fi
  done | sort -V
}

# Value of the first active `key = value` line in an ini-style file (pool,
# php.ini), trimmed; nothing when absent.  One reader for every pool/ini
# directive the tuners inspect.
ini_get() {
  local file=$1 key=$2
  [[ -f $file ]] || return 0
  awk -F= -v key="$key" '
    index($0, key) && $1 ~ ("^[[:space:]]*" key "[[:space:]]*$") {
      v = $2; sub(/^[^=]*=/, "", $0); v = $0
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", v); print v; exit
    }' "$file"
}

php_pool_listen() {
  local ver=$1 pool="/etc/php/${1}/fpm/pool.d/www.conf"
  ini_get "$pool" listen
}

# Versions whose php<ver>-fpm unit is running.  A second version left on the
# shared socket cannot bind it and is not counted.
php_fpm_active_versions() {
  local ver
  while IFS= read -r ver; do
    [[ -n $ver ]] || continue
    systemctl is-active --quiet "php${ver}-fpm" 2>/dev/null && printf '%s\n' "$ver"
  done < <(php_fpm_versions)
  return 0
}

php_pool_children_of() {
  local pool="/etc/php/${1}/fpm/pool.d/www.conf" cur
  [[ -f $pool ]] || return 0
  cur=$(awk -F= '/^[[:space:]]*pm\.max_children[[:space:]]*=/{v=$2; gsub(/[^0-9]/,"",v); print v; exit}' "$pool")
  [[ $cur =~ ^[0-9]+$ ]] && printf '%s' "$cur"
  return 0
}

# One running version's share of the planned pool when N run at once.
php_split_children() {
  local total=$1 n=$2 each
  (( n > 1 )) || { printf '%s' "$total"; return 0; }
  each=$(( total / n ))
  (( each < 2 )) && each=2
  printf '%s' "$each"
}

# Workers the host can run at once: the sum over every running FPM version
# (each runs its own static pool), or the largest configured pool when none is
# running (install plan, PHP stopped).  MariaDB max_connections, Valkey
# maxclients and the memory plan all count clients, so two running versions
# must count twice; the largest single pool undercounted them (1.21.66).
php_pool_max_children() {
  local ver cur max=0 sum=0 active=0
  while IFS= read -r ver; do
    [[ -n $ver ]] || continue
    cur=$(php_pool_children_of "$ver")
    [[ $cur =~ ^[0-9]+$ ]] || continue
    sum=$(( sum + cur )); active=1
  done < <(php_fpm_active_versions)
  if (( active )); then printf '%s' "$sum"; return 0; fi
  while IFS= read -r ver; do
    [[ -n $ver ]] || continue
    cur=$(php_pool_children_of "$ver")
    [[ $cur =~ ^[0-9]+$ ]] || continue
    (( cur > max )) && max=$cur
  done < <(php_fpm_versions)
  printf '%s' "$max"
}

# Per-worker memory allowance used to size the PHP-FPM pool and to reserve
# RAM for it in the shared plan.  When a pool is already running, measure it
# (1.5x the average RSS) clamped to a conservative 64-192 MB range; real
# workers are commonly 20-50 MB.  When nothing can be measured (PHP-FPM is
# stopped, or only the master is visible) the answer is the same 64 MB a
# fresh install plans with (plan_memory_budget), which is also what an idle
# new pool measures.  It used to be 96 MB here, so --optimize on a host with
# PHP-FPM stopped planned a smaller buffer pool than the install had written.
# Resident memory of every php-fpm process in MB (0: none running).
php_fpm_rss_total_mb() {
  local out
  out=$(ps -o rss= -C php-fpm 2>/dev/null || true)
  printf '%s\n' "$out" | awk '{ s += $1 } END { printf "%d\n", int(s / 1024) }'
}

php_worker_allowance_mb() {
  local out="" avg=0 n=0 allowance=64
  # Our build's processes are named php-fpm (ROOT/X.Y/sbin/php-fpm).
  out=$(ps -o rss= -C php-fpm 2>/dev/null || true)
  if [[ -n ${out:-} ]]; then
    read -r avg n < <(printf '%s\n' "$out" | awk '
      { sum += $1; n++ }
      END { if (n) printf "%d %d\n", int(sum / n / 1024), n }
    ') || true
  fi
  # One process is just the master; it says nothing about worker memory.
  if [[ ${n:-0} =~ ^[0-9]+$ ]] && (( n >= 2 && avg > 0 )); then
    # Average RSS already includes shared pages (OPcache, libraries) that are
    # counted once per worker in a naive sum.  1.5x the average leaves room
    # for a heavier request without turning a transient peak into a permanent
    # multi-GB reservation.
    allowance=$(( avg * 3 / 2 ))
    (( allowance < 64 )) && allowance=64
    (( allowance > 192 )) && allowance=192
  fi
  printf '%s\n' "$allowance"
}

php_primary_version() {
  local ver listen nginx_socket="" active=""
  # 1.22 keeps one active version (/etc/php/setup-active, R61): it owns the
  # shared socket and every other version of ours is disabled.
  active=$(php_active_version 2>/dev/null || true)
  if [[ -n $active ]] && php_fpm_versions | grep -qxF -- "$active"; then
    printf '%s' "$active"; return 0
  fi
  # Prefer the pool that already owns the socket nginx talks to.
  if [[ -f /etc/nginx/nginx.conf ]]; then
    nginx_socket=$(awk '/^[[:space:]]*server[[:space:]]+unix:/{
        sub(/^[[:space:]]*server[[:space:]]+unix:/, ""); sub(/;.*/, ""); print; exit
      }' /etc/nginx/nginx.conf)
  fi
  while IFS= read -r ver; do
    listen=$(php_pool_listen "$ver")
    if [[ -n $nginx_socket && $listen == "$nginx_socket" ]]; then
      printf '%s' "$ver"; return 0
    fi
    if [[ $listen == /run/php/php-fpm.sock ]]; then
      printf '%s' "$ver"; return 0
    fi
  done < <(php_fpm_versions)

  # Otherwise use the newest active version (not the oldest, which is what a
  # plain ascending scan used to select when several were installed).
  local newest=""
  while IFS= read -r ver; do
    systemctl is-active --quiet "php${ver}-fpm" 2>/dev/null && newest=$ver
  done < <(php_fpm_versions)
  [[ -n $newest ]] && { printf '%s' "$newest"; return 0; }
  php_fpm_versions | tail -n1
}

# WordPress guest-cache support: the nginx repository owns the templates.
nginx_wordpress_vhosts() {
  local target=$1 file root
  for file in "$target"/conf.d/*.conf; do
    [[ -f $file ]] || continue
    grep -qE '^[[:space:]]*include[[:space:]]+h5bp/(php_wp|wordpress)\.conf;' "$file" || continue
    root=$(nginx_vhost_root "$file")
    if [[ -n $root && -f "${root}/wp-config.php" ]]; then printf '%s\n' "$file"; fi
  done
}

# A XenForo vhost includes h5bp/php_xf.conf (the PHP/cache snippet) or the
# xf2.conf location set, and its document root contains src/XF.php.
nginx_xenforo_vhosts() {
  local target=$1 file root
  for file in "$target"/conf.d/*.conf; do
    [[ -f $file ]] || continue
    grep -qE '^[[:space:]]*include[[:space:]]+h5bp/(php_xf|xf2)\.conf;' "$file" || continue
    root=$(nginx_vhost_root "$file")
    if [[ -n $root && -f "${root}/src/XF.php" ]]; then printf '%s\n' "$file"; fi
  done
}

# Rewrite one `include h5bp/<from>;` of a vhost file, but only at the given
# nesting level: "server" (directly inside a server block) or "nested"
# (inside a location).  Brace depth is counted outside comments; a quoted
# regex quantifier such as "{3}" opens and closes on the same line, so it
# does not move the depth.  Prints nothing; returns 0 when the file changed.
nginx_rewrite_include_at_level() {
  local file=$1 from=$2 to=$3 level=$4 tmp
  [[ -f $file ]] || return 1
  grep -qE "include[[:space:]]+h5bp/${from//./\\.};" "$file" || return 1
  tmp=$(tmp_file) || return 1
  awk -v from="$from" -v to="$to" -v level="$level" '
    {
      line = $0
      code = line
      sub(/#.*/, "", code)
      if (code ~ ("include[[:space:]]+h5bp/" from ";")) {
        # depth 1 = server block, 2+ = inside a location.  A one-line
        # `location /x/ { include ...; }` is still nested even though the
        # brace counter has not entered the block yet, so an include that
        # follows an opening brace on the same line counts as nested too.
        incl = index(code, "include")
        brace = index(code, "{")
        nested = (depth >= 2) || (brace > 0 && brace < incl)
        if ((level == "server" && depth == 1 && !nested) \
            || (level == "nested" && nested)) {
          sub("h5bp/" from ";", "h5bp/" to ";", line)
        }
      }
      print line
      n = split(code, ch, "")
      for (i = 1; i <= n; i++) {
        if (ch[i] == "{") depth++
        else if (ch[i] == "}") depth--
      }
    }
  ' "$file" > "$tmp" || return 1
  commit_if_changed "$file" "$tmp"
}

# One value from a Chevereto app/env.php (`'KEY' => 'value'`).
chevereto_env_value() {
  sed -nE "s/.*['\"]$2['\"][[:space:]]*=>[[:space:]]*['\"]([^'\"]*)['\"].*/\1/p" "$1" 2>/dev/null | tail -n1 || true
}

# Whether a Chevereto site lets guests upload: prints 1, 0, or nothing when
# it cannot be determined (no env.php, environment-only configuration, or
# MariaDB not reachable as root).  Read-only: one SELECT on the settings table.
chevereto_guest_uploads() {
  local root=$1 env db prefix value
  env="${root}/app/env.php"
  [[ -f $env ]] || return 0
  db=$(chevereto_env_value "$env" CHEVERETO_DB_NAME)
  prefix=$(chevereto_env_value "$env" CHEVERETO_DB_TABLE_PREFIX)
  [[ -n $prefix ]] || prefix=chv_
  [[ $db =~ ^[A-Za-z0-9_]+$ && $prefix =~ ^[A-Za-z0-9_]+$ ]] || return 0
  command -v mariadb >/dev/null 2>&1 || return 0
  value=$(mariadb -N -B -e "SELECT setting_value FROM \`${db}\`.\`${prefix}settings\` WHERE setting_name = 'guest_uploads'" 2>/dev/null || true)
  [[ $value == 0 || $value == 1 ]] && printf '%s' "$value"
  return 0
}

# The guest caches for XenForo and Chevereto live in a named location, which
# nginx only accepts at the server level, once per server:
#   * Chevereto: h5bp/php_chev.conf is now the plain (never cached) PHP
#     location and may stay nested; the server-level include moves to
#     h5bp/php_chev_cache.conf.  A vhost that is not migrated keeps working,
#     it just serves guests uncached.
#     Chevereto embeds the session's auth_token in every page and cannot
#     refresh it from the browser, so a cookie-less guest on a cached page
#     has no valid token: with guest uploads enabled the first upload from
#     such a page is rejected until the page is reloaded (measured).  A site
#     that allows guest uploads therefore keeps the uncached include;
#     SETUP_CHEV_GUEST_CACHE=1 forces the cache on, =0 forces it off.
#   * XenForo: h5bp/php_xf.conf carries the named location itself, so a copy
#     nested inside a location (never in the template, but possible in a
#     hand-written vhost) is pointed at the generic h5bp/php.conf.
# Deployed vhosts are otherwise left alone.
nginx_migrate_guest_cache_includes() {
  local target=${1:-/etc/nginx} vhost rel root guest want
  [[ -d "${target}/conf.d" ]] || return 0
  for vhost in "$target"/conf.d/*.conf; do
    [[ -f $vhost ]] || continue
    rel=${vhost#"${target}"/}
    if [[ -f "${target}/h5bp/php_chev_cache.conf" ]] \
       && grep -qE '^[[:space:]]*include[[:space:]]+h5bp/php_chev(_cache)?\.conf;' "$vhost"; then
      want=cache
      case "${SETUP_CHEV_GUEST_CACHE:-}" in
        0) want=plain ;;
        1) want=cache ;;
        *)
          # A vhost without a root directive makes the helper's pipeline fail.
          root=$(nginx_vhost_root "$vhost" || true)
          guest=""
          if [[ -n $root ]]; then guest=$(chevereto_guest_uploads "$root" || true); fi
          if [[ $guest == 1 ]]; then want=plain; fi
          ;;
      esac
      if [[ $want == cache ]]; then
        if nginx_rewrite_include_at_level "$vhost" php_chev.conf php_chev_cache.conf server; then
          tune_note "${rel}: Chevereto guest cache include is h5bp/php_chev_cache.conf (cookie-safe)"
        fi
      elif nginx_rewrite_include_at_level "$vhost" php_chev_cache.conf php_chev.conf server; then
        tune_note "${rel}: Chevereto guest cache turned off (guest uploads are enabled or SETUP_CHEV_GUEST_CACHE=0)"
      elif [[ ${SETUP_CHEV_GUEST_CACHE:-} != 0 ]]; then
        opt_report "- Chevereto: \`${rel}\` allows guest uploads, so guest pages are not cached (a cached page cannot carry the visitor's upload token; SETUP_CHEV_GUEST_CACHE=1 overrides)"
      fi
    fi
    if grep -qE '^[[:space:]]*location[[:space:]]+@xf_guest_cache' "${target}/h5bp/php_xf.conf" 2>/dev/null \
       && nginx_rewrite_include_at_level "$vhost" php_xf.conf php.conf nested; then
      tune_note "${rel}: nested h5bp/php_xf.conf include replaced by h5bp/php.conf (the guest cache is server-level only)"
    fi
    # server-configs-nginx 1.6.48: php_wp.conf has exact `= /index.php` and
    # `= /wp-cron.php` locations, which nginx refuses inside another
    # location ("/index.php is outside location /blog/").  A subdirectory
    # install that nested it gets the generic, nestable php.conf, which
    # keeps its own deny rules.
    if grep -qE '^[[:space:]]*location[[:space:]]+=[[:space:]]*/index\.php' "${target}/h5bp/php_wp.conf" 2>/dev/null \
       && nginx_rewrite_include_at_level "$vhost" php_wp.conf php.conf nested; then
      tune_note "${rel}: nested h5bp/php_wp.conf include replaced by h5bp/php.conf (php_wp.conf is server-level only)"
    fi
  done
  return 0
}

# Download the cache templates from the nginx config repository.  Kept
# separate from the installer fetch path so a failed download is a reported
# miss instead of aborting --optimize.
wordpress_cache_templates() {
  local base=${CONFIG_REPO_URL%.git} repo raw temp file
  case "$base" in
    https://github.com/*) ;;
    *) return 1 ;;
  esac
  repo=${base#https://github.com/}
  raw="https://raw.githubusercontent.com/${repo}/${CONFIG_REPO_REF}"
  command -v curl >/dev/null 2>&1 || return 1
  temp=$(tmp_dir) || return 1
  for file in h5bp/wordpress_cache.conf \
              http.d/wordpress_cache_map.conf \
              http.d/fastcgi_cache.conf; do
    mkdir -p "${temp}/$(dirname "$file")"
    if ! retry 3 2 curl -fsSL --proto '=https' --tlsv1.2 \
         "${raw}/${file}" -o "${temp}/${file}" 2>/dev/null; then
      # Leave the partial download in /tmp; it expires on its own.
      return 1
    fi
  done
  printf '%s' "$temp"
}

# Install the shared FastCGI cache zone (and its $nocacheuri map) when no
# active http.d file defines fastcgicache.  WordPress and XenForo both use
# it; a single owner avoids a second, inert cache_path.
ensure_fastcgi_cache_zone() {
  local target=${1:-/etc/nginx} file active_zone=0 src="" temp=""
  while IFS= read -r file; do
    [[ -n $file ]] || continue
    grep -qE 'fastcgi_cache_path.*keys_zone=fastcgicache:' "$file" && active_zone=1
  done < <(nginx_active_http_files "$target")
  (( active_zone )) && return 0

  install -d -m 700 /home/nginx_cache 2>/dev/null || mkdir -p /home/nginx_cache
  chown www-data:www-data /home/nginx_cache 2>/dev/null || true

  if [[ -n ${CONFIG_SOURCE_DIR:-} \
        && -f ${CONFIG_SOURCE_DIR}/http.d/fastcgi_cache.conf ]]; then
    src=$CONFIG_SOURCE_DIR
  else
    temp=$(wordpress_cache_templates) || {
      tune_miss "FastCGI cache: no local template and the repository download failed"
      return 1
    }
    src=$temp
  fi
  install -m 644 "${src}/http.d/fastcgi_cache.conf" \
    "${target}/http.d/zz-setup-fastcgi-cache.conf" || return 1
  tune_note "FastCGI cache: zone and no-cache map installed"
  return 0
}

# The include line optimize_wordpress_cache inserts by default (the marker
# is what SETUP_WP_GUEST_CACHE=0 removes again).
WP_GUEST_CACHE_MARKED_INCLUDE='include h5bp/wordpress_cache.conf; # added by setup.sh (SETUP_WP_GUEST_CACHE=0 disables)'
wp_guest_cache_remove_marked() { # target vhost...
  local target=$1 vhost tmp
  shift
  for vhost in "$@"; do
    [[ -f $vhost ]] || continue
    grep -qF -- "$WP_GUEST_CACHE_MARKED_INCLUDE" "$vhost" || continue
    tmp=$(tmp_file) || return 0
    awk -v m="$WP_GUEST_CACHE_MARKED_INCLUDE" '
      { line = $0; sub(/^[[:space:]]+/, "", line); sub(/[[:space:]]+$/, "", line) }
      line == m { next }
      { print }
    ' "$vhost" > "$tmp" || continue
    if commit_if_changed "$vhost" "$tmp"; then
      tune_note "${vhost#"${target}"/}: wordpress_cache include added by setup.sh removed (SETUP_WP_GUEST_CACHE=0)"
    fi
  done
  return 0
}

optimize_wordpress_cache() {
  local target=${1:-/etc/nginx}
  local -a wp_vhosts=()
  mapfile -t wp_vhosts < <(nginx_wordpress_vhosts "$target")
  (( ${#wp_vhosts[@]} > 0 )) || return 0
  # SETUP_WP_GUEST_CACHE=0 undoes what an earlier default run added: only
  # the exact marked line setup.sh inserts goes, never an operator's own
  # include (or the template's unmarked one).
  if [[ ${SETUP_WP_GUEST_CACHE:-1} == 0 ]]; then
    wp_guest_cache_remove_marked "$target" "${wp_vhosts[@]}"
  fi

  local -a wp_active=()
  mapfile -t wp_active < <(nginx_active_http_files "$target")
  if (( ${#wp_active[@]} == 0 )); then
    tune_miss "WordPress cache: no active http.d include pattern"
    return 0
  fi

  local has_php_wp=0
  [[ -f "${target}/h5bp/php_wp.conf" ]] && has_php_wp=1
  if (( has_php_wp == 0 )) \
     && ! grep -qRE 'include[[:space:]]+h5bp/wordpress_cache\.conf;' "${target}/conf.d" 2>/dev/null; then
    tune_miss "WordPress cache: no h5bp/php_wp.conf or server-level cache include"
    return 0
  fi

  local file active_zone=0 active_map=0
  for file in "${wp_active[@]}"; do
    grep -qE 'fastcgi_cache_path.*keys_zone=fastcgicache:' "$file" && active_zone=1
    grep -qE 'map[[:space:]].*\$skip_cache' "$file" && active_map=1
  done

  # Decide per vhost.  The template carries `include h5bp/wordpress_cache.conf;`
  # in the server block.  A vhost without it gets the include added by default
  # (inserted before the php_wp include so the cache directives precede the PHP
  # location); SETUP_WP_GUEST_CACHE=0 keeps it off and reports the vhost.
  # The shared php_wp.conf include, when present, already covers every vhost.
  local -a wp_enabled=() wp_optout=()
  local shared_include=0 vhost
  if (( has_php_wp )) \
     && grep -qE '^[[:space:]]*include[[:space:]]+h5bp/wordpress_cache\.conf;' "${target}/h5bp/php_wp.conf"; then
    shared_include=1
  fi
  for vhost in "${wp_vhosts[@]}"; do
    if (( shared_include )) \
       || grep -qE '^[[:space:]]*include[[:space:]]+h5bp/wordpress_cache\.conf;' "$vhost"; then
      wp_enabled+=("$vhost")
    else
      wp_optout+=("$vhost")
    fi
  done
  local include_ready=0
  (( ${#wp_enabled[@]} > 0 )) && include_ready=1
  # Opted out and no vhost still includes the cache: report it and stop
  # before the zone, map and snippet installs (the opt-out never creates
  # them on a host that lacks them; existing ones stay, inert).
  if [[ ${SETUP_WP_GUEST_CACHE:-1} == 0 ]] && (( include_ready == 0 )); then
    opt_report "- WordPress: FastCGI guest cache disabled (SETUP_WP_GUEST_CACHE=0)"
    for vhost in "${wp_optout[@]}"; do
      opt_report "- WordPress: \`${vhost#"${target}"/}\` has no wordpress_cache include (guest cache disabled by SETUP_WP_GUEST_CACHE=0)"
    done
    return 0
  fi

  if (( active_zone && active_map && include_ready )) \
     && [[ -f "${target}/h5bp/wordpress_cache.conf" ]] \
     && { (( ${#wp_optout[@]} == 0 )) || [[ ${SETUP_WP_GUEST_CACHE:-1} != 1 ]]; }; then
    opt_report "- WordPress: FastCGI guest cache already enabled for ${#wp_enabled[@]} vhost(s)"
    for vhost in "${wp_optout[@]}"; do
      opt_report "- WordPress: \`${vhost#"${target}"/}\` has no wordpress_cache include (guest cache disabled by SETUP_WP_GUEST_CACHE=0)"
    done
    return 0
  fi

  local src="" temp="" changed=0
  if [[ -n ${CONFIG_SOURCE_DIR:-} \
        && -f ${CONFIG_SOURCE_DIR}/h5bp/wordpress_cache.conf \
        && -f ${CONFIG_SOURCE_DIR}/http.d/wordpress_cache_map.conf \
        && -f ${CONFIG_SOURCE_DIR}/http.d/fastcgi_cache.conf ]]; then
    src=$CONFIG_SOURCE_DIR
  else
    temp=$(wordpress_cache_templates) || {
      tune_miss "WordPress cache templates could not be downloaded"
      return 0
    }
    src=$temp
  fi

  local map_file="${target}/http.d/zz-setup-wordpress-cache-map.conf"
  if (( active_zone == 0 )); then
    if ensure_fastcgi_cache_zone "$target"; then
      changed=1
    fi
  fi
  if (( active_map == 0 )); then
    install -m 644 "${src}/http.d/wordpress_cache_map.conf" "$map_file"
    changed=1
  fi
  if ! cmp -s "${src}/h5bp/wordpress_cache.conf" \
       "${target}/h5bp/wordpress_cache.conf" 2>/dev/null; then
    install -m 644 "${src}/h5bp/wordpress_cache.conf" \
      "${target}/h5bp/wordpress_cache.conf"
    changed=1
  fi
  # Per-vhost include, on by default: inserted in the server block right
  # before the php_wp include so the cache directives precede the PHP
  # location, exactly where the template puts them.  SETUP_WP_GUEST_CACHE=0
  # leaves the vhost uncached and reports it.  A vhost with no php_wp include
  # (a fully hand-written PHP location) has no safe anchor: the insertion is
  # skipped and reported separately, instead of claiming the operator
  # disabled the cache.
  local -a wp_failed=()
  if [[ ${SETUP_WP_GUEST_CACHE:-1} == 1 ]]; then
    for vhost in "${wp_optout[@]}"; do
      if tune_insert_before "$vhost" '^[[:space:]]*include[[:space:]]+h5bp/php_wp\.conf;' \
           "    ${WP_GUEST_CACHE_MARKED_INCLUDE}" \
           "${vhost#"${target}"/}: wordpress_cache include added"; then
        wp_enabled+=("$vhost")
        changed=1
      else
        wp_failed+=("$vhost")
      fi
    done
    wp_optout=()
  fi

  if (( changed )); then
    tune_note "WordPress: FastCGI guest cache enabled for ${#wp_enabled[@]} vhost(s)"
  else
    opt_report "- WordPress: FastCGI guest cache already enabled for ${#wp_enabled[@]} vhost(s)"
  fi
  for vhost in "${wp_optout[@]}"; do
    opt_report "- WordPress: \`${vhost#"${target}"/}\` has no wordpress_cache include (guest cache disabled by SETUP_WP_GUEST_CACHE=0)"
  done
  for vhost in "${wp_failed[@]}"; do
    opt_report "- WordPress: \`${vhost#"${target}"/}\` has no h5bp/php_wp.conf include to anchor the guest cache; add one (or include h5bp/wordpress_cache.conf by hand)"
  done
  return 0
}

# Insert LINE before the first line matching PATTERN (ERE) in FILE; no-op
# when the file has no match or LINE is already present.  Returns 0 only
# when the file changed.
tune_insert_before() {
  local file=$1 pattern=$2 line=$3 note=$4 n tmp
  [[ -f $file ]] || return 1
  grep -qF -- "${line%% #*}" "$file" && return 1
  n=$(grep -nE -- "$pattern" "$file" | head -n1 | cut -d: -f1 || true)
  [[ -n $n ]] || return 1
  tmp=$(tmp_file) || return 1
  {
    head -n "$(( n - 1 ))" "$file"
    printf '%s\n' "$line"
    tail -n "+${n}" "$file"
  } > "$tmp"
  cat -- "$tmp" > "$file"
  tune_note "$note"
  return 0
}

# The cache status add_header inside php_xf.conf / php_xf_proxy.conf replaces
# the server-level add_header set from basic_xf.conf, so PHP responses lost
# HSTS and Referrer-Policy (measured on a fresh vhost).  Re-include the same
# snippets inside the location when the server block carries them.
tune_xf_location_security_headers() {
  local target=$1 file=$2 snippet pattern
  [[ -f $file ]] || return 0
  grep -qE '^[[:space:]]*add_header[[:space:]]' "$file" || return 0
  for snippet in security/strict-transport-security.conf security/referrer-policy.conf; do
    [[ -f "${target}/h5bp/${snippet}" ]] || continue
    grep -qE "^[[:space:]]*include[[:space:]]+h5bp/${snippet//./\\.};" "${target}/h5bp/basic_xf.conf" 2>/dev/null || continue
    pattern="^[[:space:]]*include[[:space:]]+h5bp/${snippet//./\\.};"
    tune_ensure_in_location "$file" "$pattern" "include h5bp/${snippet};" \
      "$(basename "$file"): ${snippet##*/} kept on PHP responses"
  done
  return 0
}

# XenForo guest cache cookie bypass is decided in a map, never with `if`.
# `map` lives in the http context; the result is consumed by
# fastcgi_no_cache/fastcgi_cache_bypass.  Keeping it in its own managed file
# lets --optimize repair old hosts without editing the repository template.
ensure_xf_cookie_bypass_map() {
  local target=${1:-/etc/nginx} file
  file="${target}/http.d/zz-setup-fastcgi-cache-map.conf"
  if [[ ! -f $file ]] || ! grep -qE 'map[[:space:]]+\$http_cookie[[:space:]]+\$setup_xf_guest_bypass' "$file" \
     || ! grep -qE 'map[[:space:]]+\$http_accept_encoding[[:space:]]+\$setup_cache_enc' "$file" \
     || ! grep -qE 'map[[:space:]]+\$setup_cache_enc[[:space:]]+\$setup_cache_ae' "$file" \
     || grep -qE '^[[:space:]]*~\*gzip[[:space:]]+gzip;' "$file" \
     || grep -qE '^[[:space:]]*~\*xf_session=' "$file" \
     || ! grep -qE 'map[[:space:]]+\$cookie_xf_language_id[[:space:]]+\$setup_xf_key_language' "$file" \
     || ! grep -qF '=0*[1-9][0-9]{6}" 1;' "$file"; then
    cat > "$file" <<'EOF'
# BEGIN setup.sh XenForo cookie bypass map
# Authenticated/session cookies bypass the guest cache.  This is a map (http
# context) so no `if` is needed inside a location block in nginx.
# PHP turns ".", " " and "[" in a cookie name into "_", so "xf.session=<sid>"
# logs the visitor in as $_COOKIE['xf_session'] while a literal xf_session=
# test sees a guest, and the member's page was stored for every guest
# (reproduced on the 1.21.58 audit host).  Any separator PHP folds counts; a
# cookie name holding a percent sign also bypasses, as a margin.
# The xf_ prefix is not part of the test, so a forum with its own
# $config['cookie']['prefix'] is covered too.
map $http_cookie $setup_xf_guest_bypass {
    default 0;
    ""      0;
    "~*[._ \[](?:session(?:[._ \[]admin)?|user|tfa[._ \[]trust)=" 1;
    "~(?:^|;)\s*[^=;]*%[^=;]*=" 1;
    # A style/language value the key maps below cannot read stays uncached:
    # PHP decodes cookie values ("%32", "+2") and XenForo casts "0000002" to
    # 2, which would otherwise store that page under the default key.
    "~(?:^|;)[ \t]*xf_(?:style_id|language_id)=[^;]*[^0-9;]" 1;
    "~(?:^|;)[ \t]*xf_style_variation=[^;]*[^A-Za-z0-9_;-]" 1;
    "~(?:^|;)[ \t]*xf_(?:style_id|language_id)=0*[1-9][0-9]{6}" 1;
}
# XenForo gzips its own output when the client accepts gzip.  The cache key
# must vary on that, otherwise the first visitor's encoding is served to
# everyone for the TTL: an identity body is then Brotli-compressed by nginx on
# every hit (measured 42% of 16 cores at 8k req/s), and a gzip body would
# reach a client that did not ask for it.  Two variants only: gzip or plain.
# The gzip token counts only without a q-value: "gzip;q=0" refuses gzip, and
# a positive q-value falls back to the plain entry, which every client takes
# (the same rule as $guest_cache_enc in http.d/fastcgi_cache.conf).
map $http_accept_encoding $setup_cache_enc {
    default "";
    "gzip, deflate, br, zstd" gzip;
    "gzip, deflate, br"       gzip;
    "gzip, br"                gzip;
    "gzip"                    gzip;
    "~*(?:^|,)\s*gzip\s*(?:,|$)" gzip;
}
# The Accept-Encoding PHP is given in the cached location: exactly the key's
# encoding, so the stored body follows the key (XenForo compresses whenever
# the header contains "gzip", "gzip;q=0" included, which has a plain key).
# The same rule as $guest_cache_ae in http.d/fastcgi_cache.conf.
map $setup_cache_enc $setup_cache_ae {
    gzip    gzip;
    default "";
}
# Cache-key tokens: the style, style-variation and language cookies are
# visitor-controlled, so only a well-formed value enters the key.
map $cookie_xf_style_variation $setup_xf_key_variation {
    default "";
    "~^[A-Za-z0-9_-]{1,32}$" $cookie_xf_style_variation;
}
map $cookie_xf_style_id $setup_xf_key_style {
    default "";
    "~^0*(?<setup_xf_style_n>[0-9]{1,6})$" $setup_xf_style_n;
}
map $cookie_xf_language_id $setup_xf_key_language {
    default "";
    "~^0*(?<setup_xf_language_n>[0-9]{1,6})$" $setup_xf_language_n;
}
# END setup.sh XenForo cookie bypass map
EOF
    chmod 644 "$file"
    tune_note "XenForo: cookie bypass map installed (${file##*/})"
  fi
  if ! nginx_active_http_files "$target" | grep -qx "$file"; then
    tune_miss "XenForo cache: ${file} is not included by nginx.conf"
    return 1
  fi
  return 0
}

# Replace the old direct-cookie bypass with the map variable.  The URI map
# ($nocacheuri) remains from the shared fastcgi_cache.conf.
# Only a legacy line that tests raw $cookie_xf_* values is rewritten.  The
# repository's own lines (h5bp/php_xf.conf) also carry $req_encoded_path and
# $cache_uri_tracking; rewriting every line used to drop both on each run, so
# a percent-encoded route or a tracking-parameter URL (whose key is the clean
# URL) could store the wrong page under another URL's key.
tune_xf_cache_bypass_var() {
  local file=$1 tmp
  [[ -f $file ]] || return 0
  tmp=$(tmp_file) || return 1
  awk '
    /^[[:space:]]*fastcgi_no_cache[[:space:]]/ && /\$cookie_xf_/ {
      print "fastcgi_no_cache $setup_xf_guest_bypass $nocacheuri $req_encoded_path $cache_uri_tracking $guest_cookie_unlisted;"
      next
    }
    /^[[:space:]]*fastcgi_cache_bypass[[:space:]]/ && /\$cookie_xf_/ {
      print "fastcgi_cache_bypass $setup_xf_guest_bypass $nocacheuri $req_encoded_path $guest_cookie_unlisted;"
      next
    }
    { print }
  ' "$file" > "$tmp"
  commit_if_changed "$file" "$tmp" \
    && tune_note "XenForo: cookie bypass moved to a map"
  return 0
}

# A host tuned by an earlier release has fastcgi_no_cache / cache_bypass
# lines that list only the session map.  The unknown-cookie rule
# ($guest_cookie_unlisted, http.d/fastcgi_cache.conf) must join them, or a
# plugin/SSO cookie keeps being stored for every guest.  Idempotent: a line
# that already names the variable is left alone.
tune_xf_cache_default_deny() {
  local file=$1 tmp
  [[ -f $file ]] || return 0
  tmp=$(tmp_file) || return 1
  sed -E '/^[[:space:]]*fastcgi_(no_cache|cache_bypass)[[:space:]].*(\$setup_xf_guest_bypass|\$xf_guest_cookie)/ { /\$guest_cookie_unlisted/! s/;[[:space:]]*$/ $guest_cookie_unlisted;/ }' "$file" > "$tmp"
  commit_if_changed "$file" "$tmp" \
    && tune_note "XenForo: unknown cookies now bypass the guest cache"
  return 0
}

# ---------------------------------------------------------------------------
# XenForo guest cache
# ---------------------------------------------------------------------------
# Fresh app=xf vhosts include h5bp/php_xf.conf, which ships the FastCGI cache
# block.  Older or hand-written hosts may lack the block or one of its
# directives, so --optimize repairs the include in place: zone/map, cache key
# varied on style and language, session-cookie bypass, lock/background update,
# error-response policy and the 5-minute TTL.  Idempotent; a file that already
# has the full block only receives the key/background-update repairs.
ensure_xf_guest_cache() {
  local target=${1:-/etc/nginx}
  local -a xf_vhosts=()
  mapfile -t xf_vhosts < <(nginx_xenforo_vhosts "$target")
  (( ${#xf_vhosts[@]} > 0 )) || return 0

  local file="${target}/h5bp/php_xf.conf"
  if [[ ! -f $file ]]; then
    tune_miss "XenForo cache: h5bp/php_xf.conf is missing (${#xf_vhosts[@]} vhost(s) cannot be cached)"
    return 0
  fi
  if ! ensure_xf_cookie_bypass_map "$target"; then
    tune_miss "XenForo cache: cookie bypass map unavailable; leaving the include unchanged"
    return 0
  fi
  ensure_fastcgi_cache_zone "$target" || true
  local changes_before=${#TUNE_CHANGES[@]}
  # One cache-status header name everywhere: the old include reported
  # X-5m-Cache while WordPress used X-Cache-Status.  Rename the legacy line
  # before the repair so the file cannot carry two different status headers.
  if grep -qE '^[[:space:]]*add_header[[:space:]]+X-5m-Cache[[:space:]]' "$file"; then
    sed_in_place -E 's/^([[:space:]]*add_header[[:space:]]+)X-5m-Cache([[:space:]])/\1X-Cache-Status\2/' "$file"
    tune_note "XenForo: cache status header renamed to X-Cache-Status"
  fi
  # The proxy include (css.php, proxy.php, sitemap.php) is repaired on both
  # paths below; php_xf.conf gets its headers with the injected block or
  # from the repair at the end.
  tune_xf_location_security_headers "$target" "${target}/h5bp/php_xf_proxy.conf"

  # Same tests as the repository include: a percent-encoded route is never
  # cached, and a tracking-parameter URL (keyed on its clean URL) never stored.
  local lock='$setup_xf_guest_bypass $nocacheuri $req_encoded_path $guest_cookie_unlisted'
  local nostore="${lock} \$cache_uri_tracking"
  # The repository include serves cacheable guests from the named location
  # @xf_guest_cache, where Set-Cookie is hidden, so the cache may ignore it.
  # An older or hand-written include has one location for guests and members:
  # hiding the header there would break logins, and ignoring it would replay
  # the first visitor's cookies to every guest.  Such a file must not store
  # a response that sets a cookie at all.
  local split=0 ignore='fastcgi_ignore_headers Cache-Control Expires;'
  if grep -qE '^[[:space:]]*location[[:space:]]+@xf_guest_cache' "$file"; then
    split=1
    ignore='fastcgi_ignore_headers Cache-Control Expires Set-Cookie;'
  fi
  # One source of truth for the guest-cache block: "match-pattern<TAB>line".
  # A fresh include gets the whole block injected; an existing one is
  # repaired line by line from the same list, so the two paths cannot drift
  # (the repair list used to lack the 301/302/any TTLs, the status header and
  # background_update, and wrote a shorter cache key).
  local -a directives=(
    $'fastcgi_cache_methods[[:space:]]\tfastcgi_cache_methods GET HEAD;'
    "fastcgi_cache_key[[:space:]]"$'\t'"fastcgi_cache_key ${XF_CACHE_KEY};"
    $'fastcgi_cache_lock[[:space:]]+on;\tfastcgi_cache_lock on;'
    $'fastcgi_cache_background_update[[:space:]]\tfastcgi_cache_background_update on;'
    $'fastcgi_cache_use_stale[[:space:]]\tfastcgi_cache_use_stale error timeout invalid_header updating http_503;'
    "fastcgi_ignore_headers[[:space:]]"$'\t'"${ignore}"
    $'fastcgi_cache[[:space:]]+fastcgicache;\tfastcgi_cache fastcgicache;'
    $'fastcgi_param[[:space:]]+HTTP_ACCEPT_ENCODING[[:space:]]\tfastcgi_param HTTP_ACCEPT_ENCODING $setup_cache_ae;'
    "fastcgi_no_cache[[:space:]]"$'\t'"fastcgi_no_cache ${nostore};"
    "fastcgi_cache_bypass[[:space:]]"$'\t'"fastcgi_cache_bypass ${lock};"
    $'fastcgi_cache_valid[[:space:]]+200[[:space:]]\tfastcgi_cache_valid 200 5m;'
    $'fastcgi_cache_valid[[:space:]]+500([[:space:]]+[0-9]+)+[[:space:]]+0s;\tfastcgi_cache_valid 500 502 503 504 0s;'
    $'fastcgi_cache_valid[[:space:]]+(301[[:space:]]+)?302[[:space:]]\tfastcgi_cache_valid 302 1h;'
    $'fastcgi_cache_valid[[:space:]]+301[[:space:]]\tfastcgi_cache_valid 301 1h;'
    $'fastcgi_cache_valid[[:space:]]+([0-9]+[[:space:]]+)*404[[:space:]]\tfastcgi_cache_valid 404 1m;'
    $'fastcgi_cache_valid[[:space:]]+any[[:space:]]\tfastcgi_cache_valid any 5s;'
    $'add_header[[:space:]]+X-Cache-Status[[:space:]]\tadd_header X-Cache-Status $upstream_cache_status always;'
  )
  local entry pattern line
  if ! grep -qE '^[[:space:]]*fastcgi_cache[[:space:]]+fastcgicache;' "$file"; then
    # The block belongs inside the include's `location ~ \.php`; appended
    # after its closing brace it would land in the server context and also
    # cache the admin/login locations that include plain php.conf.
    local block last tmp
    block=$'\n# BEGIN setup.sh XenForo guest cache\n'
    for entry in "${directives[@]}"; do
      block+="${entry#*$'\t'}"$'\n'
    done
    block+=$'# add_header in a location drops the server-level security headers.\n'
    block+=$'include h5bp/security/strict-transport-security.conf;\n'
    block+=$'include h5bp/security/referrer-policy.conf;\n'
    block+='# END setup.sh XenForo guest cache'
    last=$(grep -nE '^[[:space:]]*\}[[:space:]]*$' "$file" | tail -n1 | cut -d: -f1 || true)
    if [[ -n $last ]]; then
      # head/tail rather than awk -v: mawk and BSD awk reject newlines in -v.
      tmp=$(tmp_file) || return 1
      {
        head -n "$(( last - 1 ))" "$file"
        printf '%s\n' "$block"
        tail -n "+${last}" "$file"
      } > "$tmp"
      cat -- "$tmp" > "$file"
    else
      printf '%s\n' "$block" >> "$file"
    fi
    tune_note "XenForo: FastCGI guest cache enabled for ${#xf_vhosts[@]} vhost(s)"
    return 0
  fi

  for entry in "${directives[@]}"; do
    pattern=${entry%%$'\t'*}
    line=${entry#*$'\t'}
    tune_ensure_in_location "$file" "^[[:space:]]*${pattern}" "$line" \
      "XenForo: ${line%% *} added to the guest cache"
  done
  if (( split )); then
    tune_ensure_in_location "$file" '^[[:space:]]*fastcgi_hide_header[[:space:]]+Set-Cookie;' \
      'fastcgi_hide_header Set-Cookie;' \
      "XenForo: cached guest pages no longer replay Set-Cookie"
  elif grep -qE '^[[:space:]]*fastcgi_ignore_headers[[:space:]].*Set-Cookie' "$file"; then
    sed_in_place -E '/^[[:space:]]*fastcgi_ignore_headers[[:space:]]/ s/[[:space:]]+Set-Cookie//' "$file"
    tune_note "XenForo: single-location include no longer caches responses that set a cookie"
  fi
  tune_xf_cache_bypass_var "$file"
  tune_xf_cache_default_deny "$file"
  # Run the key/background repair last: it needs the lock line above to exist
  # before it can decide whether background_update is missing.
  tune_xf_cache_vary "$file"
  tune_xf_location_security_headers "$target" "$file"
  if (( ${#TUNE_CHANGES[@]} == changes_before )); then
    opt_report "- XenForo: FastCGI guest cache already enabled for ${#xf_vhosts[@]} vhost(s)"
  fi
  return 0
}

# ---------------------------------------------------------------------------
# WordPress / XenForo connection audit
# ---------------------------------------------------------------------------
# --optimize reports, but never edits, application config.  The admin owns
# wp-config.php and XenForo's src/config.php, so the report gives the exact
# settings needed for persistent MariaDB connections and the local Valkey
# socket.
# The configured unixsocket of valkey.conf comes first
# (1.22.5): an operator socket such as /run/valkey/cache.sock was flagged as
# "not the local socket" and the report pointed at a path that did not
# exist.  APP_CACHE_CONFS is a test hook.
APP_CACHE_CONFS=${APP_CACHE_CONFS:-/etc/valkey/valkey.conf}
app_cache_socket_hint() {
  local conf s
  for conf in $APP_CACHE_CONFS; do
    s=$(valkey_conf_get "$conf" unixsocket 2>/dev/null || true)
    if [[ $s == /* ]]; then printf '%s' "$s"; return 0; fi
  done
  printf '/run/valkey/valkey.sock'
}

# The default socket names, the configured socket (app_cache_socket_hint)
# or any path that is a live Unix socket.
app_is_socket_path() {
  local p=${1#unix://}
  case "$1" in
    */valkey.sock|*/redis.sock|unix://*) return 0 ;;
  esac
  [[ $p == /* ]] || return 1
  [[ $p == "$(app_cache_socket_hint)" || -S $p ]]
}

wp_db_host_from_config() {
  sed -nE "s/^[[:space:]]*define[[:space:]]*\([[:space:]]*['\"]DB_HOST['\"][[:space:]]*,[[:space:]]*['\"]([^'\"]*)['\"].*/\1/p" "$1" 2>/dev/null | head -n1 || true
}

wp_redis_path_from_config() {
  sed -nE "s/^[[:space:]]*define[[:space:]]*\([[:space:]]*['\"]WP_REDIS_PATH['\"][[:space:]]*,[[:space:]]*['\"]([^'\"]*)['\"].*/\1/p" "$1" 2>/dev/null | head -n1 || true
}

wp_redis_host_from_config() {
  sed -nE "s/^[[:space:]]*define[[:space:]]*\([[:space:]]*['\"]WP_REDIS_HOST['\"][[:space:]]*,[[:space:]]*['\"]([^'\"]*)['\"].*/\1/p" "$1" 2>/dev/null | head -n1 || true
}

wp_redis_persistent_from_config() {
  grep -qE "^[[:space:]]*define[[:space:]]*\([[:space:]]*['\"]WP_REDIS_PERSISTENT['\"][[:space:]]*,[[:space:]]*(true|TRUE|True|1)[[:space:]]*\)" "$1" 2>/dev/null
}

# XenForo's config.php is plain PHP assignments, so the LAST assignment of a
# key is the live one (a site-specific override appended below the installer's
# block is common).  WordPress define() is the opposite: the first one wins.
xf_db_host_from_config() {
  sed -nE "s/^[[:space:]]*\\\$config\[['\"]db['\"]\]\[['\"]host['\"]\][[:space:]]*=[[:space:]]*['\"]([^'\"]*)['\"].*/\1/p" "$1" 2>/dev/null | tail -n1 || true
}

# The array-literal form from the XenForo manual, joined onto one line:
#   $config['cache']['config'] = [
#       'host' => '/run/valkey/valkey.sock',
#       'port' => 0,
#   ];
# Prints the last such statement, or nothing.
xf_cache_config_literal() {
  awk '
    /^[[:space:]]*\$config\[[\047"]cache[\047"]\]\[[\047"]config[\047"]\][[:space:]]*=[[:space:]]*(\[|array[[:space:]]*\()/ { buf = ""; on = 1 }
    on { buf = buf " " $0; if ($0 ~ /;[[:space:]]*((\/\/|#).*)?$/) { on = 0; last = buf } }
    END { if (last != "") print last }
  ' "$1" 2>/dev/null || true
}

xf_cache_host_from_config() {
  local value
  value=$(sed -nE "s/^[[:space:]]*\\\$config\[['\"]cache['\"]\]\[['\"]config['\"]\]\[['\"]host['\"]\][[:space:]]*=[[:space:]]*['\"]([^'\"]*)['\"].*/\1/p" "$1" 2>/dev/null | tail -n1 || true)
  if [[ -z $value ]]; then
    value=$(xf_cache_config_literal "$1" \
      | sed -nE "s/.*['\"]host['\"][[:space:]]*=>[[:space:]]*['\"]([^'\"]*)['\"].*/\1/p" || true)
  fi
  printf '%s' "$value"
}

xf_cache_port_from_config() {
  local value
  value=$(sed -nE "s/^[[:space:]]*\\\$config\[['\"]cache['\"]\]\[['\"]config['\"]\]\[['\"]port['\"]\][[:space:]]*=[[:space:]]*['\"]?([0-9]+).*/\1/p" "$1" 2>/dev/null | tail -n1 || true)
  if [[ -z $value ]]; then
    value=$(xf_cache_config_literal "$1" \
      | sed -nE "s/.*['\"]port['\"][[:space:]]*=>[[:space:]]*['\"]?([0-9]+).*/\1/p" || true)
  fi
  printf '%s' "$value"
}

# One /var/www walk per --optimize run.  Every finder used to walk to depth
# 6 on its own, and XenForo attachment trees sit at depth 5-6: on a forum
# with 3.7M entries at that depth each walk took 4-5 s and a run made about
# eight of them, a silent ~45 s pause between the sysctl and cron steps.
# app_config_scan_prime records both lists once in the main shell; the
# finders, usually called inside a process substitution, read the copy.
# Only --optimize primes it (it never creates or removes a site); the dry
# run makes no such walk, and the install path keeps walking live, since it
# adds sites as it runs.
APP_CONFIG_SCAN_PRIMED=0
APP_CONFIG_SCAN_LIST=""
app_config_scan_walk() {
  find "${SETUP_WWW_ROOT:-/var/www}" -maxdepth 6 -type f \( -name wp-config.php -o -path '*/src/config.php' \) \
    2>/dev/null | sort -u || true
}
app_config_scan_prime() {
  APP_CONFIG_SCAN_LIST=$(app_config_scan_walk)
  APP_CONFIG_SCAN_PRIMED=1
}
app_config_scan() {
  if (( APP_CONFIG_SCAN_PRIMED )); then
    [[ -z $APP_CONFIG_SCAN_LIST ]] || printf '%s\n' "$APP_CONFIG_SCAN_LIST"
  else
    app_config_scan_walk
  fi
}

# Same depth as the managed wp-cron entry and the XenForo finder, so a site
# that is hardened here is also the site whose wp-cron.php the cron runs.
app_find_wordpress_configs() {
  app_config_scan | grep -E '(^|/)wp-config\.php$' || true
}

app_find_xenforo_configs() {
  local conf
  while IFS= read -r conf; do
    if [[ -f "${conf%/config.php}/XF.php" ]]; then
      printf '%s\n' "$conf"
    fi
  done < <(app_config_scan | grep -E '/src/config\.php$' || true)
}


