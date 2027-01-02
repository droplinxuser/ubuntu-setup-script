#!/usr/bin/env bash
# Unit tests for the 1.22.5 MariaDB / Elasticsearch defaults:
#   DB1  MariaDB memory outside the buffer pool booked by the memory plan
#        (fixed buffers + active queries x (session buffers + tmp/2)) from the
#        room PHP leaves, tmp_table_size capped when it does not fit, PHP
#        workers never cut; shown in the --optimize report and the dry run.
#   DB2  the monthly mariadb-check always runs ANALYZE (-a), logs to
#        /var/www/logs/mariadb/check.log; the cron converges, and an old
#        OPTIMIZE (-Aos) job is rewritten to ANALYZE.
#   DB3  xpack.ml.enabled: false in the managed Elasticsearch block.
# (DB4, the fd ceilings, is covered in tests/unit/t-nofile.sh.)
#   DB6  1.22.50 InnoDB full-text caches sized from the XenForo search index
#        (none when XFES serves search), deferred to the next restart; the
#        11.0+ per-file flush knobs.  1.22.60: any InnoDB FULLTEXT table of
#        64 MB+, caches held to RAM/16; every deferred key read back; the
#        Elasticsearch URL from a YAML host list.
# No root, no services and no system changes: every probe is a stub, the
# crontab and the host tuning file are fixtures under /tmp.
# Usage: bash tests/unit/t-db.sh
# shellcheck disable=SC2034,SC2317,SC2329
set -Eeuo pipefail

if [[ -n ${SCRIPT_VERSION:-} ]]; then
  exec bash "${BASH_SOURCE[0]}"
fi

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
PASS=0
FAIL=0
TMP=$(mktemp -d /tmp/setup-test-db.XXXXXX)
trap 'rm -rf "$TMP"' EXIT

export SETUP_TEST_SOURCE_ONLY=1
export SETUP_STATE_DIR="$TMP/state"
# A runner with the query cache opt-out set would change every drop-in below.
unset SETUP_MARIADB_QUERY_CACHE MARIADB_QUERY_CACHE
# shellcheck disable=SC1090,SC1091
source "$ROOT/setup.sh"
trap - ERR
trap 'rm -rf "$TMP"' EXIT
set +e
mkdir -p "$SETUP_STATE_DIR"

t_pass() { PASS=$((PASS + 1)); printf 'PASS  %s\n' "$*"; }
t_fail() {
  FAIL=$((FAIL + 1))
  printf 'FAIL  %s\n' "$*"
  printf '::error file=tests/unit/t-db.sh,title=db test failed::%s\n' "$*"
}
check() {
  local desc=$1
  shift
  if "$@"; then t_pass "$desc"; else t_fail "$desc"; fi
}
has() { [[ $1 == *"$2"* ]]; }
lacks() { [[ $1 != *"$2"* ]]; }
eq() { [[ $1 == "$2" ]]; }
le() { (( $1 <= $2 )); }
ge() { (( $1 >= $2 )); }

# ---------------------------------------------------------------------------
# DB1: helpers
# ---------------------------------------------------------------------------
check "log buffer: RAM/256 within 16..64" eq "$(mariadb_log_buffer_mb 2048):$(mariadb_log_buffer_mb 8192):$(mariadb_log_buffer_mb 65536)" "16:32:64"
check "aria: RAM/128 within 16..256" eq "$(mariadb_aria_mb 1024):$(mariadb_aria_mb 8192):$(mariadb_aria_mb 65536)" "16:64:256"
check "tmp: RAM/256 within 32..256, never above pool/8" \
  eq "$(mariadb_tmp_table_mb 32768 8192):$(mariadb_tmp_table_mb 32768 512):$(mariadb_tmp_table_mb 4096 4096)" "128:64:32"
check "tmp: a plan cap lowers it" eq "$(mariadb_tmp_table_mb 32768 8192 48)" 48
check "tmp: the cap never goes below 16" eq "$(mariadb_tmp_table_mb 32768 8192 8)" 16
check "tmp: a cap above the value changes nothing" eq "$(mariadb_tmp_table_mb 32768 8192 512)" 128
check "tmp: a garbage cap is ignored" eq "$(mariadb_tmp_table_mb 32768 8192 x)" 128
check "fixed non-pool: log buffer + aria + 32 MB key buffer + 32 MB query cache (32 GB)" eq "$(mariadb_fixed_nonpool_mb 32768)" $(( 64 + 256 + 32 + 32 ))
check "fixed non-pool: the query cache opt-out books no query cache" eq "$(MARIADB_QUERY_CACHE=0 mariadb_fixed_nonpool_mb 32768)" $(( 64 + 256 + 32 ))
# 12 active queries x (2.5 + 128/2) = 30 + 768.
check "non-pool: fixed + threads x (2.5 MB + tmp/2)" eq "$(mariadb_nonpool_mb 32768 12 128)" $(( 384 + 30 + 768 ))
check "non-pool: odd thread count rounds the session share up" eq "$(mariadb_nonpool_mb 4096 3 32)" $(( 16 + 32 + 32 + 16 + 8 + 48 ))

# The profile writer uses the same helpers (no second formula).
profile_body=$(declare -f mariadb_compute_profile)
check "compute_profile: log buffer from the helper" has "$profile_body" 'log_buffer=$(mariadb_log_buffer_mb "$ram_mb")'
check "compute_profile: aria from the helper" has "$profile_body" 'aria_mb=$(mariadb_aria_mb "$ram_mb")'
check "compute_profile: tmp from the helper with the plan cap" has "$profile_body" '"${OPT_MARIADB_TMP_CAP_MB:-0}"'

# compute_profile writes the capped tmp_table_size (behaviour).
profile_tmp() { # ram pool cap -> MARIADB_PROFILE_TMP_MB
  (
    stub_ram=$1
    mem_total_mb() { printf '%s' "$stub_ram"; }
    effective_cpus() { printf '12'; }
    mariadb_storage_class() { printf 'nvme'; }
    mariadb_io_capacity() { printf '4000 8000'; }
    php_pool_max_children() { printf '12'; }
    app_persistent_db_configs() { printf '0'; }
    effective_backlog() { printf '4096'; }
    command() { [[ $1 == -v && $2 == mariadb ]] && return 1; builtin command "$@"; }
    OPT_MARIADB_TMP_CAP_MB=$3
    mariadb_compute_profile "$2"
    printf '%s' "$MARIADB_PROFILE_TMP_MB"
  )
}
check "profile: no cap -> 128 MB on 32 GB" eq "$(profile_tmp 32768 8192 0)" 128
check "profile: plan cap 64 -> 64 MB" eq "$(profile_tmp 32768 8192 64)" 64
out=$( OPT_MARIADB_TMP_CAP_MB=48; mem_total_mb() { printf '32768'; }; effective_cpus() { printf '12'; }
       mariadb_storage_class() { printf 'nvme'; }; mariadb_io_capacity() { printf '4000 8000'; }
       php_pool_max_children() { printf '12'; }; app_persistent_db_configs() { printf '0'; }
       effective_backlog() { printf '4096'; }; mariadb_server_version() { printf '11.8.3'; }
       command() { [[ $1 == -v && $2 == mariadb ]] && return 1; builtin command "$@"; }
       mariadb_performance_settings 8192 )
check "drop-in: tmp_table_size follows the cap" has "$out" $'tmp_table_size = 48M\nmax_heap_table_size = 48M'

# ---------------------------------------------------------------------------
# DB1: memory plans on the four host classes, before/after workers
# ---------------------------------------------------------------------------
plan_stubs() {
  php_primary_version() { printf '8.5'; }
  php_worker_allowance_mb() { printf '96'; }
  php_pool_max_children() { printf '0'; }
  php_workers_per_cpu_tenths() { printf '10'; }
  mariadb_current_pool_mb() { printf '0'; }
  mariadb_current_chunk_mb() { printf '128'; }
  mariadb_data_dir_size_mb() { printf '0'; }
  elasticsearch_data_dir_size_mb() { printf '0'; }
  elasticsearch_current_heap_mb() { printf '0'; }
  elasticsearch_operator_direct_mb() { :; }
  elasticsearch_preload_active() { return 1; }
  valkey_live_used_mb() { return 0; }
  valkey_current_maxmemory_mb() { printf '0'; }
  valkey_policy_evicts() { printf '1'; }
  valkey_active_conf() { :; }
  valkey_data_size_mb() { printf '0'; }
  hugepages_reserved_mb() { printf '0'; }
  warn() { :; }
  rm -f "$SETUP_STATE_DIR/explicit-options.conf"
  OPT_INSTALL_PLAN=0
  OPT_DETECTED=(nginx php:8.5 mariadb valkey elastic)
}
# host_plan RAM CPUS DB_MB ES_MB [before] -> "children php_budget maria tmpcap nonpool short overcommit"
# "before" stubs the non-pool helper to 0 (the 1.22.4 plan).
host_plan() {
  (
    plan_stubs
    stub_ram=$1 stub_cpus=$2 stub_db=$3 stub_es=$4
    mem_total_mb() { printf '%s' "$stub_ram"; }
    effective_cpus() { printf '%s' "$stub_cpus"; }
    mariadb_data_size_mb() { printf '%s' "$stub_db"; }
    elasticsearch_data_size_mb() { printf '%s' "$stub_es"; }
    if [[ ${5:-} == before ]]; then mariadb_nonpool_mb() { printf '0'; }; fi
    plan_memory_budget >/dev/null 2>&1
    printf '%s %s %s %s %s %s %s %s' "$OPT_PHP_CHILDREN" "$OPT_PHP_BUDGET_MB" "$OPT_MARIADB_BUDGET_MB" \
      "$OPT_MARIADB_TMP_CAP_MB" "$OPT_MARIADB_NONPOOL_MB" "$OPT_MARIADB_NONPOOL_SHORT_MB" "$OPT_MEM_OVERCOMMIT_MB" \
      "$OPT_VALKEY_BUDGET_MB/$OPT_ES_BUDGET_MB/$OPT_ES_PRELOAD"
  )
}
# name RAM CPUS DB ES
for host in "4GB 3900 2 1000 500" "8GB 7900 4 4000 8000" "32GB-EPYC 31500 12 2000 1000" "62GB-Xeon 63500 12 2000 1000"; do
  read -r hname hram hcpus hdb hes <<<"$host"
  read -r b_kids b_php b_maria _ _ _ b_over b_rest <<<"$(host_plan "$hram" "$hcpus" "$hdb" "$hes" before)"
  read -r a_kids a_php a_maria a_cap a_np a_short a_over a_rest <<<"$(host_plan "$hram" "$hcpus" "$hdb" "$hes")"
  printf 'INFO  %s: workers before=%s after=%s (changed %s); non-pool %s MB, tmp cap %s, short %s\n' \
    "$hname" "$b_kids" "$a_kids" $(( a_kids - b_kids )) "$a_np" "$a_cap" "$a_short"
  check "$hname: PHP workers unchanged ($b_kids -> $a_kids)" eq "$a_kids" "$b_kids"
  check "$hname: PHP budget unchanged" eq "$a_php" "$b_php"
  check "$hname: buffer pool unchanged" eq "$a_maria" "$b_maria"
  check "$hname: cache/heap/preload unchanged" eq "$a_rest" "$b_rest"
  check "$hname: overcommit figure unchanged" eq "$a_over" "$b_over"
  check "$hname: non-pool memory is booked" ge "$a_np" 64
  case $hname in
    32GB-EPYC|62GB-Xeon)
      check "$hname: room for the non-pool memory, tmp_table_size not capped" eq "$a_cap:$a_short" "0:0" ;;
  esac
done
# 8 GB data-bound all-in-one: the data tier fills its share, so the room PHP
# leaves is small; tmp_table_size is capped (and the rest named).
read -r _ _ _ cap8 np8 short8 _ _ <<<"$(host_plan 7900 4 4000 8000)"
check "8GB data-bound: tmp_table_size capped" ge "$cap8" 16
check "8GB data-bound: cap is a 16 MB step" eq $(( cap8 % 16 )) 0
check "8GB data-bound: capped below the uncapped 30 MB value" le "$cap8" 30
# A roomy host: the booked figure equals the helper's formula.
(
  plan_stubs
  mem_total_mb() { printf '31500'; }
  effective_cpus() { printf '12'; }
  mariadb_data_size_mb() { printf '2000'; }
  elasticsearch_data_size_mb() { printf '1000'; }
  plan_memory_budget >/dev/null 2>&1
  want=$(mariadb_nonpool_mb 31500 12 "$(mariadb_tmp_table_mb 31500 "$OPT_MARIADB_BUDGET_MB")")
  check "32GB: booked non-pool equals the formula ($want MB)" eq "$OPT_MARIADB_NONPOOL_MB" "$want"
  check "32GB: active queries = thread_pool_size (CPUs)" eq "$OPT_MARIADB_ACTIVE_THREADS" 12
  line=$(mariadb_nonpool_summary)
  check "summary: names the booked figure" has "$line" "non-pool memory booked ${want}MB"
  check "summary: reports the PHP worker change" has "$line" "PHP workers changed: 0"
  check "summary: no cap note on a roomy host" lacks "$line" "capped"
) > "$TMP/sub.out"
cat "$TMP/sub.out"
PASS=$(( PASS + $(grep -c '^PASS' "$TMP/sub.out") ))
FAIL=$(( FAIL + $(grep -c '^FAIL' "$TMP/sub.out") ))
# Tight host: the summary names the cap and the remainder.
(
  plan_stubs
  mem_total_mb() { printf '7900'; }
  effective_cpus() { printf '4'; }
  mariadb_data_size_mb() { printf '4000'; }
  elasticsearch_data_size_mb() { printf '8000'; }
  plan_memory_budget >/dev/null 2>&1
  line=$(mariadb_nonpool_summary)
  check "summary (8GB): names the tmp_table_size cap" has "$line" "capped at ${OPT_MARIADB_TMP_MB}MB"
  if (( OPT_MARIADB_NONPOOL_SHORT_MB > 0 )); then
    check "summary (8GB): names the part left in the OS margin" has "$line" "stays in the 20% OS margin"
  fi
  # The capped value reaches the drop-in.
  check "8GB: the profile writes the capped tmp_table_size" \
    eq "$(mariadb_tmp_table_mb 7900 "$OPT_MARIADB_BUDGET_MB" "$OPT_MARIADB_TMP_CAP_MB")" "$OPT_MARIADB_TMP_MB"
) > "$TMP/sub2.out"
cat "$TMP/sub2.out"
PASS=$(( PASS + $(grep -c '^PASS' "$TMP/sub2.out") ))
FAIL=$(( FAIL + $(grep -c '^FAIL' "$TMP/sub2.out") ))
# No MariaDB: nothing is booked, no line.
(
  plan_stubs
  OPT_DETECTED=(nginx php:8.5)
  mem_total_mb() { printf '8192'; }
  effective_cpus() { printf '4'; }
  plan_memory_budget >/dev/null 2>&1
  [[ $OPT_MARIADB_NONPOOL_MB == 0 && $OPT_MARIADB_TMP_CAP_MB == 0 && -z $(mariadb_nonpool_summary) ]]
)
check "no MariaDB: nothing booked, no summary line" eq "$?" 0
# Wiring: the --optimize report and the dry run print the line.
so_src=$(cat "$ROOT/lib/service-optimizers.sh")
check "optimize_mariadb reports the non-pool line" has "$(declare -f optimize_mariadb)" 'mariadb_nonpool_summary'
check "the dry run prints the non-pool line" has "$so_src" 'printf "  MariaDB: %s\n" "$nonpool_line"'
check "the plan resets the tmp cap on every run" has "$(declare -f plan_memory_budget)" 'OPT_MARIADB_TMP_CAP_MB=0'

# ---------------------------------------------------------------------------
# DB2: monthly maintenance cron
# ---------------------------------------------------------------------------
CRONF=$TMP/crontab
crontab() {
  if [[ ${1:-} == -l ]]; then [[ -f $CRONF ]] && cat "$CRONF"; return 0; fi
  cp "$1" "$CRONF"
}
cron_web_etc() { return 1; }
cron_mariadb_configured() { return 0; }
app_find_wordpress_configs() { :; }
app_find_xenforo_configs() { :; }
persist_xf_job_cron() { :; }
info() { :; }
tune_note() { :; }
export SETUP_TUNING_FILE=$TMP/setup-tuning
: > "$SETUP_TUNING_FILE"
cat > "$CRONF" <<EOF
MAILTO=""
${CRON_BEGIN}
3 3 * * * /usr/local/bin/mysqlbkup.sh 1>> ${LOG_ROOT}/mariadb/backup.log 2>> ${LOG_ROOT}/mariadb/backup-err.log
4 4 4 * * /usr/bin/mariadb-check -Aos --auto-repair > /dev/null 2>&1
${CRON_END}
EOF
write_cron
c=$(cat "$CRONF")
check "cron: the 1.22.4 OPTIMIZE line is replaced" lacks "$c" "-Aos"
check "cron: default is ANALYZE, logged to the setup log dir" has "$c" "4 4 4 * * /usr/bin/mariadb-check -Aas >> ${LOG_ROOT}/mariadb/check.log 2>&1"
check "cron: no /dev/null for the check any more" lacks "$(grep mariadb-check "$CRONF")" "/dev/null"
check "cron: exactly one mariadb-check line" eq "$(grep -c mariadb-check "$CRONF")" 1
check "cron: the backup line is kept" has "$c" "/usr/local/bin/mysqlbkup.sh"
check "cron: the backup runs at low CPU and disk priority (1.22.87)" has "$c" "3 3 * * * /usr/bin/nice -n 10 /usr/bin/ionice -c2 -n7 /usr/local/bin/mysqlbkup.sh 1>> "
check "cron: exactly one backup line after the priority change" eq "$(grep -c mysqlbkup.sh "$CRONF")" 1
check "cron: operator lines outside the block are kept" has "$c" 'MAILTO=""'
check "logrotate: error logs directly in /var/www and *error.log of a site are rotated (1.22.93)" \
  has "$(declare -f configure_logrotate)" '/var/www/error.log /var/www/*/*error.log'
check "cron: the check log is covered by the managed logrotate glob" \
  has "$(declare -f configure_logrotate)" '/var/www/logs/*/*.log'
write_cron
check "cron: a re-run converges (unchanged)" eq "$CRON_UPDATED" 0
check "cron: nothing persisted" eq "$(cat "$SETUP_TUNING_FILE")" ""
check "the cron line takes no OPTIMIZE form" lacks "$(declare -f mariadb_check_cron_line)" "-Aos"
# --purge still removes the managed line by its path.
check "purge removes the mariadb-check line by path" has "$(declare -f purge_mariadb)" "cron_remove_line '/usr/bin/mariadb-check'"
# A stray bare line outside the block is dropped (legacy strip).
printf '4 4 4 * * /usr/bin/mariadb-check -Aos --auto-repair > /dev/null 2>&1\n' >> "$CRONF"
write_cron
check "cron: a bare legacy line outside the block is dropped" eq "$(grep -c mariadb-check "$CRONF")" 1
# 1.22.57: --purge removes the managed job and a bare stray copy, never an
# operator's chained line that names the same tool.
cat > "$CRONF" <<EOF
MAILTO=""
3 3 * * * /usr/local/bin/mysqlbkup.sh && rsync -a /var/backups/db/ backup@203.0.113.5:db/
4 3 * * * /usr/local/bin/mysqlbkup.sh
${CRON_BEGIN}
5 4 1 * * /usr/bin/mariadb-check -Aos > /dev/null 2>&1
0 2 * * * /usr/local/bin/mysqlbkup.sh > /dev/null 2>&1
${CRON_END}
EOF
cron_remove_line '/usr/local/bin/mysqlbkup.sh'
c=$(cat "$CRONF")
check "cron purge: the operator's chained backup line stays" has "$c" "mysqlbkup.sh && rsync -a"
check "cron purge: the managed and the bare copies go" eq "$(grep -c mysqlbkup.sh "$CRONF")" 1
check "cron purge: other managed lines and MAILTO stay" bash -c '[[ $1 == *mariadb-check* && $1 == *MAILTO* && $1 == *"$2"* ]]' _ "$c" "$CRON_BEGIN"
cron_remove_line '/usr/bin/mariadb-check'
check "cron purge: an emptied managed block is dropped" lacks "$(cat "$CRONF")" "$CRON_BEGIN"

# ---------------------------------------------------------------------------
# DB3: xpack.ml.enabled: false
# ---------------------------------------------------------------------------
effective_cpus() { printf '12'; }
yml=$TMP/elasticsearch.yml
printf 'cluster.name: x\nxpack.ml.enabled: true\nnode.name: a\n' > "$yml"
OPT_ES_PRELOAD=0
elasticsearch_strip_managed "$yml"
elasticsearch_write_performance_block "$yml"
y=$(cat "$yml")
check "ES: the managed block disables machine learning" \
  has "$(sed -n '/^# BEGIN setup.sh optimize$/,/^# END setup.sh optimize$/p' "$yml")" "xpack.ml.enabled: false"
check "ES: an operator xpack.ml.enabled line is commented out" has "$y" "#xpack.ml.enabled: true"
check "ES: exactly one active xpack.ml.enabled" eq "$(grep -cE '^[[:space:]]*xpack\.ml\.enabled[[:space:]]*:' "$yml")" 1
check "ES: other operator keys stay" has "$y" $'\nnode.name: a\n'
before=$(md5sum < "$yml")
elasticsearch_strip_managed "$yml"
elasticsearch_write_performance_block "$yml"
check "ES: a re-run writes the same bytes (no extra restart)" eq "$(md5sum < "$yml")" "$before"
check "ES: the restart is the existing changed-block path" \
  has "$(declare -f optimize_elastic)" 'opt_restart_service elasticsearch'


# ---------------------------------------------------------------------------
# DB9 (1.22.14): table-locking application tables move to InnoDB
# ---------------------------------------------------------------------------
# The stub answers the candidate query from $TMP/innodb.rows and records
# every ALTER; $TMP/innodb.fail lists "table busy|refused" ALTERs that fail.
ic_run() { # dry -> report/plan lines ; ALTERs in $TMP/innodb.alters
  (
    : > "$TMP/innodb.alters"
    mariadb() {
      local sql=${*: -1}
      case $sql in
        *information_schema.tables*) [[ -f $TMP/innodb.down ]] && return 1; cat "$TMP/innodb.rows" ;;
        *information_schema.processlist*) if [[ -f $TMP/innodb.longq ]]; then echo 3; else echo 0; fi ;;
        *"ALTER TABLE"*)
          printf '%s\n' "$sql" >> "$TMP/innodb.alters"
          local f k; while read -r f k; do
            [[ -n $f && $sql == *"\`${f}\`"* ]] || continue
            case $k in
              late) sleep 1.2; echo 'ERROR 1205 (HY000) at line 1: Lock wait timeout exceeded; try restarting transaction' >&2 ;;
              busy) echo 'ERROR 1205 (HY000) at line 1: Lock wait timeout exceeded; try restarting transaction' >&2 ;;
              *)    printf -- '--------------\nSET SESSION lock_wait_timeout = 2; ALTER TABLE x\n--------------\n\nERROR 1075 (42000) at line 1: Incorrect table definition; there can be only one auto column and it must be defined as a key\nsecond line\n' >&2 ;;
            esac
            return 1
          done < <(cat "$TMP/innodb.fail" 2>/dev/null)
          return 0 ;;
      esac
    }
    OPT_REPORT=()
    opt_report() { printf 'R %s\n' "$*"; }
    mariadb_innodb_convert "$1"
  )
}
printf 'xf\txf_session_activity\tMEMORY\t33\t0\nxf\txf_search_index\tMyISAM\t300\t1\nwp\twp_fts\tMyISAM\t1\t1\nwp\twp_big\tMyISAM\t5000\t0\nwp\twp_opts\tAria\t2\t0\nchev\tchv_x\tMyISAM\t1\t0\n' > "$TMP/innodb.rows"
out=$(ic_run 0)
alters=$(cat "$TMP/innodb.alters")
check "innodb: MEMORY, Aria and MyISAM tables are altered to InnoDB" \
  bash -c '[[ $1 == *"\`xf\`.\`xf_session_activity\` ENGINE=InnoDB"* && $1 == *"\`wp\`.\`wp_opts\` ENGINE=InnoDB"* && $1 == *"\`chev\`.\`chv_x\` ENGINE=InnoDB"* ]]' _ "$alters"
check "innodb: a small table waits at most 2 s for its lock, a table over 64 MB 10 s" \
  bash -c '[[ $(grep -c "lock_wait_timeout = 2;" <<<"$1") == 3 && $(grep "lock_wait_timeout = 10;" <<<"$1") == *xf_search_index* ]]' _ "$alters"
check "innodb: a FULLTEXT table other than xf_search_index is not altered" lacks "$alters" "wp_fts"
check "innodb: XenForo's FULLTEXT xf_search_index is altered under its own cap (1.22.16)" has "$alters" "\`xf\`.\`xf_search_index\` ENGINE=InnoDB"
check "innodb: every ALTER keeps reads going (LOCK=SHARED)" bash -c '[[ $(grep -c "ALTER" <<<"$1") == $(grep -c "ROW_FORMAT=DEFAULT, LOCK=SHARED" <<<"$1") ]]' _ "$alters"
check "innodb: a table over the size cap is not altered" lacks "$alters" "wp_big"
check "innodb: the report names the moved tables" has "$out" "Moved to InnoDB (row locks instead of table locks): xf.xf_session_activity (MEMORY) xf.xf_search_index (MyISAM) wp.wp_opts (Aria) chev.chv_x (MyISAM)"
check "innodb: the report names the FULLTEXT table with the by-hand statement" \
  bash -c '[[ $1 == *"FULLTEXT index"*"ALTER TABLE <db>.<table> ENGINE=InnoDB"*"wp.wp_fts"* ]]' _ "$out"
check "innodb: the report names the big table with its size and cap" has "$out" "wp.wp_big (5000MB > 256MB)"
out=$(SETUP_MARIADB_INNODB_SEARCH_MAX_MB=200 ic_run 0)
check "innodb: xf_search_index over SETUP_MARIADB_INNODB_SEARCH_MAX_MB is left and reported" \
  bash -c '[[ $1 == *"over the size cap"*"xf.xf_search_index (300MB > 200MB)"* && $(cat "$2") != *xf_search_index* ]]' _ "$out" "$TMP/innodb.alters"
out=$(SETUP_MARIADB_INNODB_MAX_MB=10000 ic_run 0)
check "innodb: SETUP_MARIADB_INNODB_MAX_MB raises the cap" has "$(cat "$TMP/innodb.alters")" "\`wp\`.\`wp_big\` ENGINE=InnoDB"
check "innodb: the ALTER drops an inherited row format (ROW_FORMAT=DEFAULT)" \
  bash -c '[[ $(grep -c "ALTER" <<<"$1") == $(grep -c "ENGINE=InnoDB ROW_FORMAT=DEFAULT" <<<"$1") ]]' _ "$alters"
printf 'wp_opts busy\nchv_x refused\n' > "$TMP/innodb.fail"
out=$(ic_run 0); rm -f "$TMP/innodb.fail"
check "innodb: a lock timeout is reported as busy, retried next run" \
  bash -c '[[ $1 == *"Not moved this run (table busy; the next --optimize retries): wp.wp_opts"* && $1 != *"WARNING"*"wp.wp_opts"* ]]' _ "$out"
check "innodb: another refusal is a warning with MariaDB's first message line" \
  bash -c '[[ $1 == *"WARNING** MariaDB refused the move to InnoDB"*"chev.chv_x (ERROR 1075 (42000) at line 1: Incorrect table definition"* && $1 != *"second line"* ]]' _ "$out"
touch "$TMP/innodb.longq"; out=$(ic_run 0); rm -f "$TMP/innodb.longq"
check "innodb: a table over 64 MB with a 2 s+ query on it is skipped up front, not copied" \
  bash -c '[[ $1 == *"Not moved this run (table busy"*"xf.xf_search_index"* && $(cat "$2") != *xf_search_index* ]]' _ "$out" "$TMP/innodb.alters"
check "innodb: the long-query check is not run for a small table" has "$(cat "$TMP/innodb.alters")" "\`wp\`.\`wp_opts\`"
printf 'xf_search_index late\n' > "$TMP/innodb.fail"
out=$(MARIADB_INNODB_LATE_S=0 ic_run 0); rm -f "$TMP/innodb.fail"
check "innodb: a lock timeout after a copy is reported apart (copied, discarded at the swap)" \
  bash -c '[[ $1 == *"Copied but not moved"*"xf.xf_search_index ("*" s)"* && $1 != *"Not moved this run"*"xf_search_index"* ]]' _ "$out"
check "innodb: the other tables still move" has "$out" "Moved to InnoDB (row locks instead of table locks): xf.xf_session_activity (MEMORY)"
printf 'logs\tl2025\tMyISAM\t1\t0\t1\nlogs\tcache\tMEMORY\t1\t0\t1\n' > "$TMP/innodb.rows"
out=$(ic_run 0)
check "innodb: MyISAM tables of a schema with a MERGE table stay MyISAM" \
  bash -c '[[ $1 == *"MERGE table"*"logs.l2025"* && $(cat "$2") != *l2025* ]]' _ "$out" "$TMP/innodb.alters"
check "innodb: a MEMORY table next to a MERGE table still moves" has "$(cat "$TMP/innodb.alters")" "\`logs\`.\`cache\`"
printf 'xf\txf_session_activity\tMEMORY\t33\t0\t0\nxf\txf_search_index\tMyISAM\t300\t1\t0\nwp\twp_fts\tMyISAM\t1\t1\t0\nwp\twp_big\tMyISAM\t5000\t0\t0\nwp\twp_opts\tAria\t2\t0\t0\nchev\tchv_x\tMyISAM\t1\t0\t0\n' > "$TMP/innodb.rows"
out=$(ic_run 1)
check "innodb: the dry run lists the plan and alters nothing" \
  bash -c '[[ $1 == *"would move to InnoDB"*"xf.xf_session_activity (MEMORY)"* && ! -s $2 ]]' _ "$out" "$TMP/innodb.alters"
out=$(SETUP_MARIADB_INNODB=0 ic_run 0)
check "innodb: SETUP_MARIADB_INNODB=0 turns it off" \
  bash -c '[[ $1 == *"conversion off"* && ! -s $2 ]]' _ "$out" "$TMP/innodb.alters"
printf 'x`y\tt\tMyISAM\t1\t0\nok\tt;drop\tMyISAM\t1\t0\n' > "$TMP/innodb.rows"
out=$(ic_run 0)
check "innodb: unusual schema or table names are reported, never interpolated" \
  bash -c '[[ ! -s $2 && $1 == *"unusual names"* ]]' _ "$out" "$TMP/innodb.alters"
touch "$TMP/innodb.down"; out=$(ic_run 0); rm -f "$TMP/innodb.down"
check "innodb: a server that does not answer is reported, nothing altered" \
  bash -c '[[ $1 == *"not checked"* && ! -s $2 ]]' _ "$out" "$TMP/innodb.alters"
: > "$TMP/innodb.rows"; out=$(ic_run 0)
check "innodb: nothing to convert prints nothing" eq "$out" ""
ic_def=$(declare -f mariadb_innodb_candidates)
check "innodb: the candidate query skips MariaDB's own schemas" has "$ic_def" "NOT IN ('mysql', 'information_schema', 'performance_schema', 'sys')"
check "innodb: the candidate query skips views" has "$ic_def" "t.table_type = 'BASE TABLE'"
om_def=$(declare -f optimize_mariadb)
check "innodb: optimize_mariadb converts only on a running server, before the profile" \
  bash -c '[[ $1 == *"if (( active )); then"*"mariadb_innodb_convert"*"mariadb_compute_profile"* ]]' _ "$om_def"

# ---------------------------------------------------------------------------
# DB5: query cache on by default (1.22.36), SETUP_MARIADB_QUERY_CACHE=0 opts
#      out and persists; --optimize applies it online (size before type, the
#      ON/OFF read-back of query_cache_type counts as a match).
# ---------------------------------------------------------------------------
qc_stubs() {
  stub_ram=$1
  mem_total_mb() { printf '%s' "$stub_ram"; }
  effective_cpus() { printf '12'; }
  mariadb_storage_class() { printf 'nvme'; }
  mariadb_io_capacity() { printf '4000 8000'; }
  php_pool_max_children() { printf '12'; }
  app_persistent_db_configs() { printf '0'; }
  effective_backlog() { printf '4096'; }
  mariadb_server_version() { printf '11.8.6'; }
  command() { [[ $1 == -v && $2 == mariadb ]] && return 1; builtin command "$@"; }
  OPT_MARIADB_TMP_CAP_MB=0
}
qc_profile() { # ram [query-cache 0|1] -> MARIADB_PROFILE_QC_MB
  (
    qc_stubs "$1"
    MARIADB_QUERY_CACHE=${2:-1}
    mariadb_compute_profile 1024
    printf '%s' "$MARIADB_PROFILE_QC_MB"
  )
}
qc_dropin() { # ram [query-cache 0|1] -> performance settings
  (
    qc_stubs "$1"
    MARIADB_QUERY_CACHE=${2:-1}
    mariadb_performance_settings 1024
  )
}
check "qc: RAM/1024 clamped to 16..64 MB" eq "$(mariadb_query_cache_mb 4096):$(mariadb_query_cache_mb 32768):$(mariadb_query_cache_mb 65536):$(mariadb_query_cache_mb 262144)" "16:32:64:64"
# 8 MB steps: MemTotal a few MB either side of a GB boundary gives one value.
check "qc: 8 MB steps (31500/32700/40000/63500 MB RAM)" \
  eq "$(mariadb_query_cache_mb 31500):$(mariadb_query_cache_mb 32700):$(mariadb_query_cache_mb 40000):$(mariadb_query_cache_mb 63500)" "24:24:32:56"
check "qc profile: 4 GB -> 16 MB" eq "$(qc_profile 4096)" 16
check "qc profile: 64 GB -> 64 MB" eq "$(qc_profile 65536)" 64
check "qc profile: 256 GB -> 64 MB (cap)" eq "$(qc_profile 262144)" 64
check "qc profile: opted out -> 0" eq "$(qc_profile 65536 0)" 0
out=$(qc_dropin 4096)
check "qc drop-in (4 GB): type 1, 16M, limit 1M" has "$out" $'query_cache_type = 1\nquery_cache_size = 16M\nquery_cache_limit = 1M'
out=$(qc_dropin 65536)
check "qc drop-in (64 GB): type 1, 64M, limit 1M" has "$out" $'query_cache_type = 1\nquery_cache_size = 64M\nquery_cache_limit = 1M'
out=$(qc_dropin 262144)
check "qc drop-in (256 GB): 64M cap" has "$out" $'query_cache_size = 64M\nquery_cache_limit = 1M'
out=$(qc_dropin 65536 0)
check "qc drop-in (opt-out): size 0 and type 0" has "$out" $'query_cache_size = 0\nquery_cache_type = 0'
check "qc drop-in (opt-out): no query_cache_limit, no type 1" \
  bash -c '[[ $1 != *query_cache_limit* && $1 != *"query_cache_type = 1"* ]]' _ "$out"
# Parity: install and --optimize both write the drop-in from one helper, and
# the base block in 50-server.cnf no longer carries the query cache.
check "qc: install writes the tuning drop-in (same bytes as --optimize)" \
  has "$(declare -f configure_mariadb)" 'write_mariadb_tuning_dropin "$size_mb"'
check "qc: --optimize writes the same drop-in" \
  has "$(declare -f optimize_mariadb)" 'write_mariadb_tuning_dropin "$size_mb" "$max_conn" "$cnf"'
# Same bytes: the install call (size only) and the --optimize call (size and
# the profile's max_connections) generate one file, cache on and opted out.
qc_parity() { # ram query-cache -> rc
  (
    qc_stubs "$1"
    MARIADB_QUERY_CACHE=$2
    mariadb_compute_profile 1024
    write_mariadb_tuning_dropin 1024 "" "$TMP/qc-install.cnf"
    write_mariadb_tuning_dropin 1024 "$MARIADB_PROFILE_MAX_CONN" "$TMP/qc-optimize.cnf"
    [[ -s $TMP/qc-install.cnf ]] && cmp -s "$TMP/qc-install.cnf" "$TMP/qc-optimize.cnf" \
      && grep -q '^query_cache_' "$TMP/qc-install.cnf"
  )
}
check "qc parity: install and --optimize drop-ins are byte-identical (cache on)" qc_parity 65536 1
check "qc parity: install and --optimize drop-ins are byte-identical (opted out)" qc_parity 65536 0
# 1.22.52: a re-run restarts MariaDB / Elasticsearch only when their
# configuration changed (service_conf_state before and after).
mkdir -p "$TMP/scs/a/sub" "$TMP/scs/b"
printf 'x\n' > "$TMP/scs/a/one.cnf"; printf 'y\n' > "$TMP/scs/a/sub/two.cnf"
s1=$(service_conf_state "$TMP/scs/a" "$TMP/scs/missing")
s2=$(service_conf_state "$TMP/scs/a" "$TMP/scs/missing")
printf 'z\n' > "$TMP/scs/a/sub/two.cnf"
s3=$(service_conf_state "$TMP/scs/a" "$TMP/scs/missing")
check "conf state: stable for unchanged files, a missing path counts as empty" test "$s1" = "$s2"
check "conf state: a changed file changes the state" test "$s1" != "$s3"
check "install_mariadb: an unchanged configuration is not restarted" \
  has "$(declare -f install_mariadb)" 'info "MariaDB: configuration unchanged; not restarted"'
check "install_elastic: an unchanged configuration is not restarted" \
  has "$(declare -f install_elastic)" 'info "Elasticsearch: configuration unchanged; not restarted"'
check "configure_dns: an unchanged drop-in does not restart systemd-resolved" \
  has "$(declare -f configure_dns)" 'info "DNS: drop-in unchanged"'
# 1.22.52: a write that fails (full disk: /dev/full) keeps the previous
# drop-in byte for byte, leaves no temporary file and returns 1.
dropin_full_disk() {
  (
    qc_stubs 65536
    warn() { :; }
    mariadb_compute_profile 1024
    printf 'OLD\n' > "$TMP/full.cnf"
    ln -sf /dev/full "$TMP/full.cnf.setup-new"
    if write_mariadb_tuning_dropin 1024 "" "$TMP/full.cnf"; then exit 1; fi
    [[ $(cat "$TMP/full.cnf") == OLD && ! -e $TMP/full.cnf.setup-new && ! -L $TMP/full.cnf.setup-new ]]
  )
}
check "drop-in: a failed write keeps the previous file and returns 1" dropin_full_disk
dropin_complete() {
  (
    qc_stubs 65536
    mariadb_compute_profile 1024
    write_mariadb_tuning_dropin 1024 "" "$TMP/ok.cnf" \
      && [[ $(tail -n 1 "$TMP/ok.cnf") == "# END setup.sh optimize" && ! -e $TMP/ok.cnf.setup-new ]]
  )
}
check "drop-in: a complete write ends with the END marker, no temporary left" dropin_complete
check "drop-in: --optimize stops (FAILED, no restart) when the write fails" \
  has "$(declare -f optimize_mariadb)" 'if ! write_mariadb_tuning_dropin "$size_mb" "$max_conn" "$cnf"; then'
printf '[mysqld]\nbind-address = 127.0.0.1\n' > "$TMP/qc-50.cnf"
( mkdir() { :; }; chown() { :; }; chmod() { :; }; nofile_internal() { printf '524288'; }
  mariadb_write_base_block "$TMP/qc-50.cnf" 127.0.0.1 ) >/dev/null 2>&1 || true
check "qc: the base block no longer writes the query cache" \
  bash -c '[[ -s $1 && $(cat "$1") == *skip_name_resolve* && $(cat "$1") != *query_cache* ]]' _ "$TMP/qc-50.cnf"
# An old base block with size=0/type=0 is stripped by the install-block
# cleanup (the keys now belong to the 99- drop-in).
cat > "$TMP/qc-old-50.cnf" <<EOF
[mysqld]
${MARIADB_BEGIN}
skip_name_resolve = 1
query_cache_size = 0
query_cache_type = 0
${MARIADB_END}
EOF
( qc_stubs 65536; info() { :; }; opt_report() { :; }
  mariadb_strip_install_block 1024 200 "$TMP/qc-old-50.cnf" ) >/dev/null 2>&1
check "qc: the old size=0/type=0 base lines are stripped from 50-server.cnf" \
  bash -c '[[ $(cat "$1") == *skip_name_resolve* && $(cat "$1") != *query_cache* ]]' _ "$TMP/qc-old-50.cnf"
# End to end, a 1.22.35 host: its managed block is today's plus the two
# lines after skip_name_resolve.  --optimize strips them before it takes
# base_before, so regenerating the block changes nothing (base_changed stays
# 0 and the online path is still open; no restart for the migration).
qc_base() { # file bind
  ( mkdir() { :; }; chown() { :; }; chmod() { :; }; nofile_internal() { printf '524288'; }
    mariadb_write_base_block "$1" "$2" ) >/dev/null 2>&1
}
printf '[mysqld]\nbind-address = 127.0.0.1\n' > "$TMP/qc-135.cnf"
qc_base "$TMP/qc-135.cnf" 127.0.0.1
awk '{ print } /^skip_name_resolve = 1$/ { print "query_cache_size = 0"; print "query_cache_type = 0" }' \
  "$TMP/qc-135.cnf" > "$TMP/qc-135.tmp" && cat "$TMP/qc-135.tmp" > "$TMP/qc-135.cnf"
check "qc 1.22.35 fixture: the old block carries size=0/type=0" \
  has "$(cat "$TMP/qc-135.cnf")" $'skip_name_resolve = 1\nquery_cache_size = 0\nquery_cache_type = 0\nopen_files_limit'
( qc_stubs 65536; info() { :; }; opt_report() { :; }
  mariadb_strip_install_block 1024 200 "$TMP/qc-135.cnf" ) >/dev/null 2>&1
qc_md5_before=$(file_md5 "$TMP/qc-135.cnf")
qc_base "$TMP/qc-135.cnf" 127.0.0.1
check "qc 1.22.35 host: strip then base block leaves 50-server.cnf unchanged (no restart)" \
  eq "$(file_md5 "$TMP/qc-135.cnf")" "$qc_md5_before"
check "qc 1.22.35 host: no query cache key is left in 50-server.cnf" \
  bash -c '[[ $(cat "$1") != *query_cache* ]]' _ "$TMP/qc-135.cnf"
# The order that makes it so: strip before base_before is taken.
om_body=$(declare -f optimize_mariadb)
check "qc: optimize_mariadb strips the old keys before it hashes 50-server.cnf" \
  bash -c '[[ $1 == *"mariadb_strip_install_block"*"base_before=\$(file_md5"* ]]' _ "$om_body"

# Opt-out load and persistence (same pattern as SETUP_PHP_OPCACHE_FILE_OVERRIDE).
qc_load() { ( unset MARIADB_QUERY_CACHE_PERSIST; mariadb_query_cache_opts_load; printf '%s %s' "$MARIADB_QUERY_CACHE" "${MARIADB_QUERY_CACHE_PERSIST:-0}" ); }
check "qc opts: default on, nothing to persist" eq "$(unset SETUP_MARIADB_QUERY_CACHE MARIADB_QUERY_CACHE; qc_load)" "1 0"
check "qc opts: SETUP_MARIADB_QUERY_CACHE=0 opts out and persists" eq "$(unset MARIADB_QUERY_CACHE; SETUP_MARIADB_QUERY_CACHE=0 qc_load)" "0 1"
check "qc opts: the persisted host value is honoured" eq "$(unset SETUP_MARIADB_QUERY_CACHE; MARIADB_QUERY_CACHE=0 qc_load)" "0 0"
check "qc opts: the environment wins over the host file" eq "$(MARIADB_QUERY_CACHE=0 SETUP_MARIADB_QUERY_CACHE=1 qc_load)" "1 1"
for v in off OFF no false 0; do
  check "qc opts: SETUP_MARIADB_QUERY_CACHE=$v means off" eq "$(unset MARIADB_QUERY_CACHE; SETUP_MARIADB_QUERY_CACHE=$v qc_load)" "0 1"
done
for v in on Yes true 1 ''; do
  check "qc opts: SETUP_MARIADB_QUERY_CACHE='$v' means on" eq "$(unset MARIADB_QUERY_CACHE; SETUP_MARIADB_QUERY_CACHE=$v qc_load)" "1 1"
done
check "qc opts: the host file's off is honoured" eq "$(unset SETUP_MARIADB_QUERY_CACHE; MARIADB_QUERY_CACHE=off qc_load)" "0 0"
check "qc opts: a valid value records nothing to refuse" \
  eq "$( MARIADB_QUERY_CACHE_INVALID=""; SETUP_MARIADB_QUERY_CACHE=no mariadb_query_cache_opts_load; printf '%s' "$MARIADB_QUERY_CACHE_INVALID" )" ""
check "qc opts: an unknown value is recorded for validate_all" \
  eq "$( unset MARIADB_QUERY_CACHE; SETUP_MARIADB_QUERY_CACHE=maybe mariadb_query_cache_opts_load; printf '%s' "$MARIADB_QUERY_CACHE_INVALID" )" "maybe"
rc=0; out=$( MARIADB_QUERY_CACHE_INVALID=maybe; validate_all 2>&1 ) || rc=$?
check "qc opts: validate_all refuses an unknown SETUP_MARIADB_QUERY_CACHE" test "$rc" = 1
check "qc opts: the refusal names the value and the accepted ones" \
  has "$out" "SETUP_MARIADB_QUERY_CACHE='maybe' is invalid (use 0/off/no/false or 1/on/yes/true)"
QCF=$TMP/qc-tuning
: > "$QCF"
( SETUP_TUNING_FILE=$QCF; tune_summary() { :; }; MARIADB_QUERY_CACHE=0; MARIADB_QUERY_CACHE_PERSIST=1; mariadb_query_cache_persist )
check "qc persist: the explicit opt-out is written" grep -qx "MARIADB_QUERY_CACHE=0" "$QCF"
( SETUP_TUNING_FILE=$QCF; tune_summary() { :; }; MARIADB_QUERY_CACHE=1; MARIADB_QUERY_CACHE_PERSIST=1; mariadb_query_cache_persist )
check "qc persist: =1 overwrites the opt-out" grep -qx "MARIADB_QUERY_CACHE=1" "$QCF"
: > "$QCF"
( SETUP_TUNING_FILE=$QCF; MARIADB_QUERY_CACHE=0; MARIADB_QUERY_CACHE_PERSIST=0; mariadb_query_cache_persist )
check "qc persist: a host opt-out lost to the profile reset is written back" grep -qx "MARIADB_QUERY_CACHE=0" "$QCF"
: > "$QCF"
( SETUP_TUNING_FILE=$QCF; MARIADB_QUERY_CACHE=1; MARIADB_QUERY_CACHE_PERSIST=0; mariadb_query_cache_persist )
check "qc persist: the default is not written" eq "$(cat "$QCF")" ""
check "qc: the profile reset keeps MARIADB_QUERY_CACHE" has " ${RESET_KEEP_PINS[*]} " " MARIADB_QUERY_CACHE "
check "qc: --optimize persists the choice" has "$(declare -f optimize_mariadb)" 'mariadb_query_cache_persist'
check "qc: install persists the choice" has "$(declare -f configure_mariadb)" 'mariadb_query_cache_persist'

# Online apply: limit, size and type are dynamic and follow the existing keys;
# the size comes before the type (MariaDB 11.8 started with type=0 enables
# the cache only in that order).
qc_index() { local i; for i in "${!MARIADB_ONLINE_ORDER[@]}"; do [[ ${MARIADB_ONLINE_ORDER[$i]} == "$1" ]] && { printf '%s' "$i"; return 0; }; done; printf '%s' -1; }
check "qc order: size and type follow the existing online keys" \
  bash -c '(( $1 > $3 && $2 > $3 ))' _ "$(qc_index query_cache_size)" "$(qc_index query_cache_type)" "$(qc_index innodb_flush_neighbors)"
check "qc order: query_cache_size before query_cache_type" \
  bash -c '(( $1 >= 0 && $1 < $2 ))' _ "$(qc_index query_cache_size)" "$(qc_index query_cache_type)"
check "qc order: query_cache_limit is applied online too" ge "$(qc_index query_cache_limit)" 0
printf '[mysqld]\nquery_cache_type = 1\nquery_cache_size = 64M\nquery_cache_limit = 1M\nquery_cache_off = 0\n' > "$TMP/qc-bytes.cnf"
check "qc: cnf_key_bytes reads 64M, 1M and a plain 1" \
  eq "$(cnf_key_bytes "$TMP/qc-bytes.cnf" query_cache_size):$(cnf_key_bytes "$TMP/qc-bytes.cnf" query_cache_limit):$(cnf_key_bytes "$TMP/qc-bytes.cnf" query_cache_type)" "67108864:1048576:1"
printf '[mysqld]\nquery_cache_size = 0\nquery_cache_type = 0\n' > "$TMP/qc-zero.cnf"
check "qc: cnf_key_bytes reads a plain 0" \
  eq "$(cnf_key_bytes "$TMP/qc-zero.cnf" query_cache_size):$(cnf_key_bytes "$TMP/qc-zero.cnf" query_cache_type)" "0:0"
printf '[mysqld]\ninnodb_buffer_pool_size = 1G\ninnodb_flush_method = fsync\n' > "$TMP/qc-old.cnf"
printf '[mysqld]\ninnodb_buffer_pool_size = 1G\ninnodb_flush_method = fsync\nquery_cache_type = 1\nquery_cache_size = 64M\nquery_cache_limit = 1M\n' > "$TMP/qc-new.cnf"
printf '[mysqld]\ninnodb_buffer_pool_size = 1G\ninnodb_flush_method = fsync\nquery_cache_size = 0\nquery_cache_type = 0\n' > "$TMP/qc-off.cnf"
check "qc: adding the query cache needs no restart" cnf_only_pool_changed "$TMP/qc-old.cnf" "$TMP/qc-new.cnf"
check "qc: the opt-out needs no restart" cnf_only_pool_changed "$TMP/qc-new.cnf" "$TMP/qc-off.cnf"
check "qc read-back: ON/OFF/DEMAND map to 1/0/2, numbers pass through" \
  eq "$(mariadb_live_numeric ON):$(mariadb_live_numeric OFF):$(mariadb_live_numeric DEMAND):$(mariadb_live_numeric off):$(mariadb_live_numeric 67108864)" "1:0:2:0:67108864"
# Stubbed server: SET stores the value, SELECT reads it back the way MariaDB
# does (query_cache_type as ON/OFF/DEMAND).  QC_REFUSE=key makes the SET of
# that key fail; QC_STUCK=key accepts it but keeps the old value (a type SET
# that reads back OFF).
qc_apply() { # old new -> rc, SET log in $TMP/qc-sets, report in $TMP/qc-report
  (
    # The server started with the cache off.
    qc_stub_server 'query_cache_size=0\nquery_cache_type=0\n'
    mariadb_apply_online_keys "$1" "$2"
  )
}
# qc_stub_server VARS: the stubbed server (call it inside a subshell) with
# VARS as its live variables.
qc_stub_server() {
    : > "$TMP/qc-sets"; : > "$TMP/qc-report"
    printf '%b' "$1" > "$TMP/qc-vars"
    opt_report() { printf '%s\n' "$*" >> "$TMP/qc-report"; }
    mariadb() {
      local sql=${*: -1} k v
      if [[ $sql =~ ^SET\ GLOBAL\ ([a-z_]+)\ =\ ([0-9]+)$ ]]; then
        k=${BASH_REMATCH[1]}; v=${BASH_REMATCH[2]}
        printf '%s=%s\n' "$k" "$v" >> "$TMP/qc-sets"
        [[ $k == "${QC_REFUSE:-}" ]] && return 1
        [[ $k == "${QC_STUCK:-}" ]] && return 0
        printf '%s=%s\n' "$k" "$v" >> "$TMP/qc-vars"
        return 0
      fi
      if [[ $sql =~ ^SELECT\ @@([a-z_]+)$ ]]; then
        k=${BASH_REMATCH[1]}
        v=$(sed -n "s/^${k}=//p" "$TMP/qc-vars" | tail -n1)
        if [[ $k == query_cache_type ]]; then
          case $v in 0) v=OFF ;; 1) v=ON ;; 2) v=DEMAND ;; esac
        fi
        printf '%s\n' "$v"
        return 0
      fi
      return 1
    }
}
qc_apply "$TMP/qc-old.cnf" "$TMP/qc-new.cnf"; rc=$?
check "qc apply: enabling succeeds online (ON read back is a match)" eq "$rc" 0
check "qc apply: SETs limit, size, then type" \
  eq "$(paste -sd' ' - < "$TMP/qc-sets")" "query_cache_limit=1048576 query_cache_size=67108864 query_cache_type=1"
qc_apply "$TMP/qc-new.cnf" "$TMP/qc-off.cnf"; rc=$?
check "qc apply: the opt-out succeeds online (OFF read back is a match)" eq "$rc" 0
check "qc apply: opt-out SETs size 0 before type 0" \
  eq "$(paste -sd' ' - < "$TMP/qc-sets")" "query_cache_size=0 query_cache_type=0"
# Re-enable on an opted-out host (old file 0/0): size before type again.
qc_apply "$TMP/qc-off.cnf" "$TMP/qc-new.cnf"; rc=$?
check "qc apply: re-enabling an opted-out host succeeds online" eq "$rc" 0
check "qc apply: re-enable SETs limit, size, then type" \
  eq "$(paste -sd' ' - < "$TMP/qc-sets")" "query_cache_limit=1048576 query_cache_size=67108864 query_cache_type=1"
# A refused or ineffective query cache SET is deferred, never a restart
# (performance-only key; the live enable is measured on 11.8 only).
QC_REFUSE=query_cache_size qc_apply "$TMP/qc-old.cnf" "$TMP/qc-new.cnf"; rc=$?
check "qc apply: a refused query_cache_size SET does not ask for a restart" eq "$rc" 0
check "qc apply: after a refused size, the type is not SET" \
  eq "$(paste -sd' ' - < "$TMP/qc-sets")" "query_cache_limit=1048576 query_cache_size=67108864"
check "qc apply: the refusal is reported as applying at the next restart" \
  has "$(cat "$TMP/qc-report")" "query_cache_size=67108864 did not take online; the query cache settings apply at the next MariaDB restart (no restart now)"
QC_STUCK=query_cache_type qc_apply "$TMP/qc-old.cnf" "$TMP/qc-new.cnf"; rc=$?
check "qc apply: a type SET that reads back OFF does not ask for a restart" eq "$rc" 0
check "qc apply: ... and is reported, not claimed as applied" \
  bash -c '[[ $1 == *"query_cache_type=1 did not take online"* && $1 != *"Applied query_cache_type"* ]]' _ "$(cat "$TMP/qc-report")"
# Only a refusal stops the live check's retry: a run whose online SETs took
# (for example only the size moved) leaves MARIADB_QC_ONLINE_TRIED at 0.
printf '[mysqld]\nquery_cache_type = 1\nquery_cache_size = 48M\nquery_cache_limit = 1M\n' > "$TMP/qc-48.cnf"
check "qc apply: a size-only change that takes leaves the live retry armed" \
  eq "$( ( qc_stub_server 'query_cache_size=0\nquery_cache_type=0\n'; MARIADB_QC_ONLINE_TRIED=0
          mariadb_apply_online_keys "$TMP/qc-48.cnf" "$TMP/qc-new.cnf" >/dev/null; printf '%s' "$MARIADB_QC_ONLINE_TRIED" ) )" 0
check "qc apply: a refused query cache SET disarms the live retry" \
  eq "$( ( qc_stub_server 'query_cache_size=0\nquery_cache_type=0\n'; MARIADB_QC_ONLINE_TRIED=0; QC_STUCK=query_cache_type
          mariadb_apply_online_keys "$TMP/qc-old.cnf" "$TMP/qc-new.cnf" >/dev/null; printf '%s' "$MARIADB_QC_ONLINE_TRIED" ) )" 1
# Other keys keep the strict rule: a refused SET still falls back to a restart.
printf '[mysqld]\ntable_open_cache = 4000\n' > "$TMP/qc-toc-old.cnf"
printf '[mysqld]\ntable_open_cache = 8000\nquery_cache_type = 1\nquery_cache_size = 64M\nquery_cache_limit = 1M\n' > "$TMP/qc-toc-new.cnf"
QC_REFUSE=table_open_cache qc_apply "$TMP/qc-toc-old.cnf" "$TMP/qc-toc-new.cnf"; rc=$?
check "qc apply: a refused non-query-cache SET still returns 1 (restart)" eq "$rc" 1
# The drop-in against the running server on a run without a restart
# (mariadb_query_cache_live_check): a server that refused the enable once,
# or never got it, is retried online every run; still off, the summary line
# stops claiming it is on and one line names the next restart.
qc_live() { # VARS [tried] -> SET log in $TMP/qc-sets, report and summary in $TMP/qc-report
  (
    qc_stub_server "$1"
    OPT_REPORT=("- query_cache=64M (type 1, limit 1M)")
    OPT_MARIADB_QC_LINE=0
    MARIADB_QC_ONLINE_TRIED=${2:-0}
    mariadb_query_cache_live_check "$TMP/qc-new.cnf"
    printf 'SUMMARY %s\n' "${OPT_REPORT[0]}" >> "$TMP/qc-report"
  )
}
qc_live 'query_cache_size=0\nquery_cache_type=0\n'
check "qc live: an off server is retried online with limit, size, then type" \
  eq "$(paste -sd' ' - < "$TMP/qc-sets")" "query_cache_limit=1048576 query_cache_size=67108864 query_cache_type=1"
check "qc live: a retry that takes reports no restart line" lacks "$(cat "$TMP/qc-report")" "OFF on the running server"
check "qc live: ... and keeps the summary" has "$(cat "$TMP/qc-report")" "SUMMARY - query_cache=64M (type 1, limit 1M)"
QC_STUCK=query_cache_type qc_live 'query_cache_size=0\nquery_cache_type=0\n'
check "qc live: a server that stays off gets the next-restart line" \
  has "$(cat "$TMP/qc-report")" "- MariaDB: query cache configured (64M) but OFF on the running server; it applies at the next MariaDB restart (no restart forced)"
check "qc live: the summary no longer claims the cache is on" \
  has "$(cat "$TMP/qc-report")" "SUMMARY - query_cache=64M (type 1, limit 1M) in the drop-in; OFF on the running server until the next restart"
qc_live 'query_cache_size=67108864\nquery_cache_type=1\n'
check "qc live: a server that matches the drop-in gets no SET" test ! -s "$TMP/qc-sets"
check "qc live: ... and no extra line" eq "$(cat "$TMP/qc-report")" "SUMMARY - query_cache=64M (type 1, limit 1M)"
QC_STUCK=query_cache_type qc_live 'query_cache_limit=1048576\nquery_cache_size=67108864\nquery_cache_type=0\n'
check "qc live: only the key that differs is SET again (no Applied line for unchanged keys)" \
  eq "$(paste -sd' ' - < "$TMP/qc-sets")" "query_cache_type=1"
check "qc live: ... and unchanged keys are not reported as applied" \
  lacks "$(cat "$TMP/qc-report")" "Applied query_cache_size"
qc_live 'query_cache_size=0\nquery_cache_type=0\n' 1
check "qc live: no second SET in a run where the server refused the keys" test ! -s "$TMP/qc-sets"
check "qc live: ... the difference is still reported" has "$(cat "$TMP/qc-report")" "OFF on the running server; it applies at the next MariaDB restart"
qc_live 'query_cache_type=0\n'
check "qc live: an unreadable server is left alone" test ! -s "$TMP/qc-sets"
om_body=$(declare -f optimize_mariadb)
check "qc live: every no-restart exit of optimize_mariadb checks the live server" \
  test "$(grep -c 'mariadb_query_cache_live_check' <<<"$om_body")" -ge 4
check "qc: the plan names the query cache" has "$so_src" "printf '  MariaDB: %s\n' \"\$(mariadb_query_cache_summary)\""
# ... from the profile computed for the planned pool (MARIADB_PROFILE_QC_MB).
plan_body=$(declare -f optimize_plan)
check "qc: the plan line follows the planned profile" \
  bash -c '[[ $1 == *"size_mb=\$OPT_MARIADB_BUDGET_MB"*"mariadb_compute_profile \"\$size_mb\""*"mariadb_query_cache_summary"* ]]' _ "$plan_body"
check "qc summary: on" eq "$(MARIADB_PROFILE_QC_MB=64 mariadb_query_cache_summary)" "query_cache=64M (type 1, limit 1M)"
check "qc summary: off" eq "$(MARIADB_PROFILE_QC_MB=0 mariadb_query_cache_summary)" "query_cache=off (SETUP_MARIADB_QUERY_CACHE=0)"

# ---------------------------------------------------------------------------
# DB6 (1.22.50): InnoDB full-text caches for XenForo MySQL search
# ---------------------------------------------------------------------------
check "fts cache: 100M/512M/4G index -> 8/16/76 MB" \
  eq "$(mariadb_fts_cache_mb 100 1 65536):$(mariadb_fts_cache_mb 512 1 65536):$(mariadb_fts_cache_mb 4096 1 65536)" "8:16:76"
# 1.22.60: all caches together held to RAM/16, never below the 8 MB default.
check "fts cache: small host, small index (2 GB RAM, 200 MB) -> 8 MB" eq "$(mariadb_fts_cache_mb 200 1 2048)" 8
check "fts cache: medium host (8 GB RAM, 1 GB index) -> 32 MB" eq "$(mariadb_fts_cache_mb 1024 1 8192)" 32
check "fts cache: large host (64 GB RAM, 20 GB index) -> the 76 MB maximum" eq "$(mariadb_fts_cache_mb 20480 1 65536)" 76
check "fts cache: 10 large tables on 4 GB are held to RAM/16 (24 MB each)" eq "$(mariadb_fts_cache_mb 4096 10 4096)" 24
check "fts cache: ... and the same tables on 64 GB keep 76 MB" eq "$(mariadb_fts_cache_mb 4096 10 65536)" 76
check "fts cache: the RAM cap never goes below the 8 MB default" eq "$(mariadb_fts_cache_mb 4096 40 2048)" 8
check "fts cache: MemTotal is the default RAM" \
  eq "$( mem_total_mb() { printf '4096'; }; mariadb_fts_cache_mb 4096 10 )" 24
check "fts total: the RAM cap keeps 10 tables on 4 GB under the default total" \
  eq "$(mariadb_fts_total_mb "$(mariadb_fts_cache_mb 4096 10 4096)" 10)" 0
check "fts booking: follows the RAM cap" \
  eq "$( mem_total_mb() { printf '4096'; }; MARIADB_FTS_TABLES=10 MARIADB_FTS_MAX_INDEX_MB=4096 mariadb_fts_booked_mb )" 240
check "fts cache: no searched table -> no key" eq "$(mariadb_fts_cache_mb 4096 0)" 0
check "fts cache: junk input -> no key" eq "$(mariadb_fts_cache_mb abc 1)" 0
check "fts total: 8 tables x 76 MB is under the 640 MB default -> no key" eq "$(mariadb_fts_total_mb 76 8)" 0
check "fts total: 9 tables x 76 MB -> 684 MB" eq "$(mariadb_fts_total_mb 76 9)" 684
check "fts total: capped at 1525 MB (MariaDB's 1,600,000,000-byte maximum)" eq "$(mariadb_fts_total_mb 76 40)" 1525
check "fts result limit: RAM/16 in 64 MB steps, 64..1907" \
  eq "$(mariadb_fts_result_limit_mb 512):$(mariadb_fts_result_limit_mb 4096):$(mariadb_fts_result_limit_mb 32768):$(mariadb_fts_result_limit_mb 65536)" "64:256:1907:1907"
check "fts booking: one cache per searched table" eq "$(MARIADB_FTS_TABLES=3 MARIADB_FTS_MAX_INDEX_MB=512 mariadb_fts_booked_mb)" 48
check "fts booking: none without a searched table" eq "$(MARIADB_FTS_TABLES=0 MARIADB_FTS_MAX_INDEX_MB=0 mariadb_fts_booked_mb)" 0
check "fts booking: part of the fixed non-pool memory" \
  eq "$(MARIADB_FTS_TABLES=2 MARIADB_FTS_MAX_INDEX_MB=512 mariadb_fixed_nonpool_mb 32768)" $(( 64 + 256 + 32 + 32 + 32 ))
fts_dropin() { # tables index-MB [version]
  ( MARIADB_FTS_TABLES=$1 MARIADB_FTS_MAX_INDEX_MB=$2 FTS_VER=${3:-11.8.3}
    mem_total_mb() { printf '32768'; }; effective_cpus() { printf '12'; }
    mariadb_storage_class() { printf 'nvme'; }; mariadb_io_capacity() { printf '4000 8000'; }
    php_pool_max_children() { printf '12'; }; app_persistent_db_configs() { printf '0'; }
    effective_backlog() { printf '4096'; }; mariadb_server_version() { printf '%s' "$FTS_VER"; }
    command() { [[ $1 == -v && $2 == mariadb ]] && return 1; builtin command "$@"; }
    mariadb_performance_settings 8192 )
}
out=$(fts_dropin 1 512)
check "fts drop-in: innodb_ft_cache_size for a searched table" has "$out" "innodb_ft_cache_size = 16M"
check "fts drop-in: no total key while the default covers it" lacks "$out" "innodb_ft_total_cache_size"
check "fts drop-in: result limit always written" has "$out" "innodb_ft_result_cache_limit = 1907M"
out=$(fts_dropin 0 0)
check "fts drop-in: XFES on or no search table -> no cache key" lacks "$out" "innodb_ft_cache_size"
out=$(fts_dropin 9 4096)
check "fts drop-in: many large tables raise the total" has "$out" "innodb_ft_total_cache_size = 684M"
check "fts: the cache keys are deferred, never a restart" \
  bash -c '[[ "|$1|" == *"|innodb_ft_cache_size|"* && "|$1|" == *"|innodb_ft_total_cache_size|"* ]]' _ "$MARIADB_DEFERRED_KEYS"
check "fts: the result limit is set online" \
  bash -c '[[ "|$1|" == *"|innodb_ft_result_cache_limit|"* ]]' _ "$MARIADB_ONLINE_KEYS"
printf '[mysqld]\ninnodb_buffer_pool_size = 1G\n' > "$TMP/fts-a.cnf"
printf '[mysqld]\ninnodb_buffer_pool_size = 1G\ninnodb_ft_cache_size = 16M\ninnodb_ft_result_cache_limit = 1907M\n' > "$TMP/fts-b.cnf"
check "fts: adding the keys alone needs no restart" cnf_only_pool_changed "$TMP/fts-a.cnf" "$TMP/fts-b.cnf"
check "fts: the summary names the cache" has "$(MARIADB_FTS_TABLES=1 MARIADB_FTS_MAX_INDEX_MB=512 mariadb_fts_summary)" "innodb_ft_cache_size=16M"
check "fts: the summary says when there is nothing to size" has "$(MARIADB_FTS_TABLES=0 mariadb_fts_summary)" "no searched FULLTEXT table (none, XFES, or under 64 MB)"
check "fts: the plan measures the search tables" has "$(declare -f plan_memory_budget)" "mariadb_fts_plan"
check "fts: XFES detection needs the add-on active and xfesEnabled" \
  bash -c '[[ $1 == *XFES* && $1 == *active* && $1 == *xfesEnabled* ]]' _ "$(declare -f mariadb_xf_uses_es)"
check "fts: InnoDB conversion skips a search index Elasticsearch serves" has "$(declare -f mariadb_innodb_convert)" "mariadb_xf_uses_es"
# 1.22.53: the --optimize plan counts the search tables the conversion will
# move; the drop-in is measured again after it.
fts_plan_rows() { # predict rows -> tables:max
  ( FTS_ROWS=$2
    command() { [[ $1 == -v && $2 == mariadb ]] && return 0; builtin command "$@"; }
    systemctl() { return 0; }
    mariadb_fulltext_tables() { printf '%b' "$FTS_ROWS"; }
    mariadb_fts_plan "$1"; printf '%s:%s' "$MARIADB_FTS_TABLES" "$MARIADB_FTS_MAX_INDEX_MB" )
}
rows='a\tInnoDB\t100\t1\t0\txf_search_index\nb\tMyISAM\t300\t1\t0\txf_search_index\nc\tMyISAM\t900\t1\t0\txf_search_index\nd\tMyISAM\t50\t1\t1\txf_search_index\n'
check "fts plan: measured, only InnoDB tables count" eq "$(fts_plan_rows 0 "$rows")" "1:100"
check "fts plan: predicted, a MyISAM table within the cap counts" eq "$(fts_plan_rows 1 "$rows")" "2:300"
check "fts plan: predicted, nothing when the conversion is off" \
  eq "$(SETUP_MARIADB_INNODB=0 fts_plan_rows 1 "$rows")" "1:100"
# 1.22.60: any InnoDB FULLTEXT table of 64 MB or more counts, not only
# xf_search_index on a board without XFES.
rows='wp\tInnoDB\t700\t1\t0\twp_relevance_index\n'
check "fts plan: a non-XenForo FULLTEXT table counts" eq "$(fts_plan_rows 0 "$rows")" "1:700"
rows='xf\tInnoDB\t120\t1\t1\txf_search_index\nxf\tInnoDB\t2048\t1\t0\txf_addon_ft\n'
check "fts plan: an add-on FULLTEXT table on an XFES board still counts" eq "$(fts_plan_rows 0 "$rows")" "1:2048"
rows='wp\tInnoDB\t63\t1\t0\tsmall_ft\nwp\tInnoDB\t64\t1\t0\tmid_ft\n'
check "fts plan: a non-XenForo table under 64 MB fits the default and is skipped" eq "$(fts_plan_rows 0 "$rows")" "1:64"
rows='wp\tMyISAM\t300\t1\t0\twp_ft\nwp\tAria\t300\t1\t0\twp_ft2\n'
check "fts plan: a non-InnoDB non-XenForo table is never predicted (the conversion leaves it)" eq "$(fts_plan_rows 1 "$rows")" "0:0"
rows='xf\tInnoDB\t300\t1\t0\txf_search_index\nxf\tInnoDB\t900\t1\t0\txf_other_ft\n'
check "fts plan: the largest table of either kind sizes the cache" eq "$(fts_plan_rows 0 "$rows")" "2:900"
# The list query: every FULLTEXT table in one statement, sizes joined once.
fts_list() {
  ( mariadb() { printf 'xf\tInnoDB\t300\txf_search_index\nxf\tInnoDB\t90\txf_addon_ft\nwp\tInnoDB\t5\twp_ft\n'; }
    mariadb_xf_uses_es() { printf '%s\n' "$1" >> "$TMP/fts-es.calls"; return 0; }
    mariadb_fulltext_tables )
}
rm -f "$TMP/fts-es.calls"
out=$(fts_list)
check "fts list: xf_search_index carries the XFES flag" has "$out" "$(printf 'xf\tInnoDB\t300\t1\t1\txf_search_index')"
check "fts list: another table is listed with es=0" has "$out" "$(printf 'xf\tInnoDB\t90\t1\t0\txf_addon_ft')"
check "fts list: XFES is asked once, for the xf_search_index schema only" eq "$(cat "$TMP/fts-es.calls")" "xf"
src=$(declare -f mariadb_fulltext_tables)
check "fts list: one query on FULLTEXT indexes, no table-name filter" \
  bash -c '[[ $1 == *"index_type = '"'"'FULLTEXT'"'"'"* && $1 == *"JOIN information_schema.tables"* && $1 != *"table_name = '"'"'xf_search_index'"'"'"* && $1 != *"EXISTS("* ]]' _ "$src"
check "fts: the 1525 MB total cap is what the comment says" lacks "$(sed -n '/^# InnoDB full-text search (1.22.50)/,/^MARIADB_FTS_TABLES=/p' "$ROOT/lib/services.sh")" "1600 MB"
check "fts plan: the memory plan predicts under --optimize" has "$(declare -f plan_memory_budget)" 'mariadb_fts_plan "${MARIADB_FTS_PREDICT:-${OPTIMIZE:-0}}"'
check "fts plan: optimize_mariadb measures again after the conversion" \
  bash -c '[[ $1 == *"mariadb_innodb_convert;"*"mariadb_fts_plan 0"*"mariadb_compute_profile"* ]]' _ "$(declare -f optimize_mariadb)"
check "fts summary: no unverified restart claim" lacks "$(MARIADB_FTS_TABLES=1 MARIADB_FTS_MAX_INDEX_MB=512 mariadb_fts_summary)" "applies at the next"
# Deferred (read-only) keys that differ from the running server are named.
deferred_live() { # live-vars cnf-body [ver] -> report
  ( printf '%b' "$2" > "$TMP/def.cnf"; DEF_VARS=$1 DEF_VER=${3:-11.8.3}
    OPT_REPORT=()
    mariadb_server_version() { printf '%s' "$DEF_VER"; }
    mariadb() { local q=${*: -1} k; k=${q#SELECT @@}; printf '%b' "$DEF_VARS" | sed -n "s/^${k}=//p"; }
    mariadb_deferred_live_check "$TMP/def.cnf"; printf '%s\n' "${OPT_REPORT[@]}" )
}
cnf='[mysqld]\ninnodb_log_buffer_size = 32M\naria_pagecache_buffer_size = 64M\ninnodb_ft_cache_size = 16M\ninnodb_log_file_size = 1024M\n'
out=$(deferred_live 'innodb_log_buffer_size=16777216\naria_pagecache_buffer_size=67108864\ninnodb_ft_cache_size=8000000\ninnodb_ft_total_cache_size=640000000\ninnodb_log_file_size=536870912\n' "$cnf")
check "deferred: differing keys are named live -> drop-in" has "$out" "pending restart (read at startup only; no restart forced): innodb_log_buffer_size 16M -> 32M; innodb_ft_cache_size 7M -> 16M"
check "deferred: a matching key is not named" lacks "$out" "aria_pagecache_buffer_size"
check "deferred: the redo log is resized online on 11.8, not named" lacks "$out" "innodb_log_file_size"
out=$(deferred_live 'innodb_log_buffer_size=33554432\naria_pagecache_buffer_size=67108864\ninnodb_ft_cache_size=16777216\ninnodb_ft_total_cache_size=640000000\ninnodb_log_file_size=536870912\n' "$cnf" 10.6.22)
check "deferred: 10.6 names a redo log that waits for the restart" has "$out" "innodb_log_file_size 512M -> 1024M"
out=$(MARIADB_REDO_REPORTED=1 deferred_live 'innodb_log_buffer_size=33554432\naria_pagecache_buffer_size=67108864\ninnodb_ft_cache_size=16777216\ninnodb_ft_total_cache_size=640000000\ninnodb_log_file_size=536870912\n' "$cnf" 10.6.22)
check "deferred: ... once (not again after the online-apply line)" eq "$out" ""
out=$(deferred_live 'innodb_ft_cache_size=16777216\ninnodb_ft_total_cache_size=640000000\n' '[mysqld]\n')
check "deferred: a removed full-text key means the default" has "$out" "innodb_ft_cache_size 16M -> 7M"
out=$(deferred_live 'innodb_ft_cache_size=8000000\n' '[mysqld]\ninnodb_ft_cache_size = 8M\n')
check "deferred: an 8M full-text cache is MariaDB's 8,000,000-byte default, not a pending restart (1.22.76)" eq "$out" ""
out=$(deferred_live 'innodb_ft_cache_size=8388608\ninnodb_ft_total_cache_size=640000000\n' '[mysqld]\n')
check "deferred: ... nor the other way round" eq "$out" ""
out=$(deferred_live '' "$cnf")
check "deferred: an unreadable server is left alone" eq "$out" ""
# 1.22.60: the list follows MARIADB_DEFERRED_KEYS, loose- keys included.
cnf='[mysqld]\nloose-innodb_log_write_ahead_size = 4096\ninnodb_open_files = 8000\nloose-innodb_buffer_pool_size_max = 6144M\n'
out=$(deferred_live 'innodb_log_write_ahead_size=512\ninnodb_open_files=4000\ninnodb_buffer_pool_size_max=6442450944\ninnodb_ft_cache_size=8000000\ninnodb_ft_total_cache_size=640000000\n' "$cnf")
check "deferred: a loose- write-ahead key is read back (512 -> 4096)" has "$out" "innodb_log_write_ahead_size 512 -> 4096"
check "deferred: innodb_open_files is read back as a count" has "$out" "innodb_open_files 4000 -> 8000"
check "deferred: SELECT uses the bare name, never loose-" lacks "$out" "loose-"
check "deferred: a matching pool ceiling is not named" lacks "$out" "innodb_buffer_pool_size_max"
out=$(deferred_live 'innodb_log_write_ahead_size=4096\ninnodb_open_files=8000\ninnodb_buffer_pool_size_max=6450839552\ninnodb_ft_cache_size=8000000\ninnodb_ft_total_cache_size=640000000\n' "$cnf")
check "deferred: a pool ceiling the server rounded up is not named" eq "$out" ""
out=$(deferred_live 'innodb_log_write_ahead_size=4096\ninnodb_open_files=8000\ninnodb_ft_cache_size=8000000\ninnodb_ft_total_cache_size=640000000\n' "$cnf" 10.11.9)
check "deferred: a key the server does not know is skipped" eq "$out" ""
out=$(deferred_live 'innodb_buffer_pool_size_max=4294967296\ninnodb_ft_cache_size=8000000\ninnodb_ft_total_cache_size=640000000\n' "$cnf")
check "deferred: a pool ceiling below the drop-in is named" has "$out" "innodb_buffer_pool_size_max 4096M -> 6144M"
check "cnf_key_bytes: a loose- line matches the bare key" \
  eq "$(cnf_key_bytes <(printf 'loose-innodb_log_write_ahead_size = 4096\n') innodb_log_write_ahead_size)" "4096"
check "cnf_key_bytes: the loose- name still matches its own line" \
  eq "$(cnf_key_bytes <(printf 'loose-innodb_buffer_pool_size_max = 2G\n') loose-innodb_buffer_pool_size_max)" "2147483648"
check "deferred: every no-restart exit of optimize_mariadb reports them" \
  test "$(grep -c 'mariadb_deferred_live_check' <<<"$(declare -f optimize_mariadb)")" -ge 4
# 1.22.53: a --mariadb re-run on a running server applies online what
# --optimize applies online, and restarts with the web tier paused.
iota() { # old-pool new-pool [other-file-differs] -> rc:SETs
  ( rm -rf "$TMP/iota"; mkdir -p "$TMP/iota/old" "$TMP/iota/new"
    printf '[mysqld]\ninnodb_buffer_pool_size = %s\ntable_open_cache = 4000\n' "$1" > "$TMP/iota/old/99-setup-optimize.cnf"
    printf '[mysqld]\ninnodb_buffer_pool_size = %s\ntable_open_cache = 8000\n' "$2" > "$TMP/iota/new/99-setup-optimize.cnf"
    printf 'base\n' > "$TMP/iota/old/50-server.cnf"
    printf 'base%s\n' "${3:-}" > "$TMP/iota/new/50-server.cnf"
    : > "$TMP/iota/sets"
    mariadb() {
      local q=${*: -1}
      case $q in
        "SET GLOBAL "*) printf '%s\n' "${q#SET GLOBAL }" >> "$TMP/iota/sets" ;;
        "SELECT @@innodb_buffer_pool_size") printf '2147483648\n' ;;
        "SELECT @@table_open_cache") printf '8000\n' ;;
        *) printf '\n' ;;
      esac
    }
    info() { :; }
    mariadb_install_online_apply "$TMP/iota/old" 2048 "$TMP/iota/new"; rc=$?
    printf '%s:%s' "$rc" "$(paste -sd' ' - < "$TMP/iota/sets")" )
}
check "install re-run: a pool and capacity change is applied online" \
  eq "$(iota 1G 2G)" "0:innodb_buffer_pool_size = 2147483648 table_open_cache = 8000"
check "install re-run: another file changed -> restart" eq "$(iota 1G 2G x)" "1:"
check "install re-run: the online path and the web pause are wired in" \
  bash -c '[[ $1 == *mariadb_install_online_apply*opt_pause_web_frontends*opt_resume_web_frontends* ]]' _ "$(declare -f install_mariadb)"
# 1.22.50: the per-file knobs exist from 11.0; innodb_flush_method is deprecated there.
out=$(fts_dropin 0 0 11.4.5)
check "flush: 11.4 gets the per-file knobs" has "$out" "innodb_data_file_buffering = OFF"
check "flush: ... and not the deprecated innodb_flush_method" lacks "$out" "innodb_flush_method"
out=$(fts_dropin 0 0 10.11.14)
check "flush: 10.11 keeps innodb_flush_method = O_DIRECT" has "$out" "innodb_flush_method = O_DIRECT"
check "flush: ... and no per-file knobs" lacks "$out" "innodb_data_file_buffering"
not_cnf_same() { ! cnf_only_pool_changed "$1" "$2"; }
printf '[mysqld]\ninnodb_buffer_pool_size = 1G\n# MariaDB 10.x uses the legacy flush method.\ninnodb_flush_method = O_DIRECT\nsort_buffer_size = 1M\n' > "$TMP/fl-old.cnf"
printf '[mysqld]\ninnodb_buffer_pool_size = 1G\n# MariaDB 11.0+ per-file buffering knobs (OFF = O_DIRECT).\ninnodb_data_file_buffering = OFF\ninnodb_data_file_write_through = OFF\ninnodb_log_file_buffering = OFF\ninnodb_log_file_write_through = OFF\nsort_buffer_size = 1M\n' > "$TMP/fl-new.cnf"
printf '[mysqld]\ninnodb_buffer_pool_size = 1G\ninnodb_flush_method = fsync\nsort_buffer_size = 1M\n' > "$TMP/fl-fsync.cnf"
check "flush: 10.x O_DIRECT -> the 11.0+ per-file knobs alone needs no restart" cnf_only_pool_changed "$TMP/fl-old.cnf" "$TMP/fl-new.cnf"
check "flush: fsync -> the per-file knobs is still a restart-only change" not_cnf_same "$TMP/fl-fsync.cnf" "$TMP/fl-new.cnf"

# 1.22.59: redo write-ahead 4096 on 11.0+, loose- and deferred to the next restart.
out=$(fts_dropin 0 0 11.8.6)
check "write-ahead: 11.8 gets loose-innodb_log_write_ahead_size = 4096" has "$out" "loose-innodb_log_write_ahead_size = 4096"
out=$(fts_dropin 0 0 10.11.14)
check "write-ahead: 10.11 does not" lacks "$out" "innodb_log_write_ahead_size"
printf '[mysqld]\ninnodb_buffer_pool_size = 1G\nloose-innodb_log_write_ahead_size = 4096\nsort_buffer_size = 1M\n' > "$TMP/wa-new.cnf"
printf '[mysqld]\ninnodb_buffer_pool_size = 1G\nsort_buffer_size = 1M\n' > "$TMP/wa-old.cnf"
check "write-ahead: adding the key alone needs no restart" cnf_only_pool_changed "$TMP/wa-old.cnf" "$TMP/wa-new.cnf"

# ---------------------------------------------------------------------------
# Elasticsearch HTTP URL from a YAML list (1.22.60): network.host / http.host
# as a flow list, block items or a comma string; the restart probe must hit
# a bound address, not http://_local_ or http://"127.0.0.1".
# ---------------------------------------------------------------------------
es_url() { # yml-body -> url
  ( printf '%b' "$1" > "$TMP/es-url.yml"
    detect_local_ipv4() { printf '203.0.113.7'; }
    elasticsearch_http_url "$TMP/es-url.yml" )
}
check "es url: flow list [_local_, _site_] probes loopback" eq "$(es_url 'network.host: [_local_, _site_]\n')" "http://127.0.0.1:9200"
check "es url: quoted flow list" eq "$(es_url 'network.host: ["127.0.0.1", "203.0.113.5"]\n')" "http://127.0.0.1:9200"
check "es url: single-quoted list without loopback takes the first address" \
  eq "$(es_url "network.host: ['203.0.113.5', '2001:db8::5']\nhttp.port: 9201\n")" "http://203.0.113.5:9201"
check "es url: block items, loopback preferred over an earlier _site_" \
  eq "$(es_url 'network.host:\n  - _site_\n  - "_local_"\ncluster.name: c\n')" "http://127.0.0.1:9200"
check "es url: block items with a comment line, first concrete address" \
  eq "$(es_url 'network.host:\n  - "203.0.113.5"\n  # second\n  - 203.0.113.6\nhttp.port: 9300\n')" "http://203.0.113.5:9300"
check "es url: an IPv6-only list is bracketed" eq "$(es_url 'network.host: ["2001:db8::9"]\n')" "http://[2001:db8::9]:9200"
check "es url: a quoted bracketed IPv6 scalar" eq "$(es_url 'network.host: "[2001:db8::9]"\n')" "http://[2001:db8::9]:9200"
check "es url: a comma string takes the first address" eq "$(es_url 'network.host: 203.0.113.5, 203.0.113.6\n')" "http://203.0.113.5:9200"
check "es url: _site_ alone resolves to the host address" eq "$(es_url 'network.host: _site_\n')" "http://203.0.113.7:9200"
check "es url: _local:ipv6_ probes [::1]" eq "$(es_url 'network.host: [_local:ipv6_]\n')" "http://[::1]:9200"
check "es url: an interface name alone falls back to loopback" eq "$(es_url 'network.host: [_eth0_]\n')" "http://127.0.0.1:9200"
check "es url: an http.host list wins over network.host" \
  eq "$(es_url 'network.host: 203.0.113.5\nhttp.host: [_local_]\n')" "http://127.0.0.1:9200"
check "es url: an empty http.host list falls back to network.host" \
  eq "$(es_url 'http.host: []\nnetwork.host: 203.0.113.4\n')" "http://203.0.113.4:9200"
check "es url: the scalar forms still work" \
  eq "$(es_url 'network.host: "203.0.113.5" # remote client\nhttp.port: "9201"\n')" "http://203.0.113.5:9201"
check "es url: no host key -> loopback" eq "$(es_url 'cluster.name: c\n')" "http://127.0.0.1:9200"

# 1.22.64: a pool's own slowlog outside /var/www/logs is rotated too.
LR=$TMP/lr; mkdir -p "$LR/pool.d" "$LR/rot.d" "$LR/log" "$LR/glob"
touch "$LR/log/www-slow.log" "$LR/log/forum-slow.log" "$LR/log/second-slow.log" "$LR/log/e-slow.log" "$LR/glob/g-slow.log"
printf '[www]\nslowlog = %s/log/www-slow.log\n' "$LR" > "$LR/pool.d/www.conf"
printf '[forum]\nslowlog = "%s/log/$pool-slow.log"\n[second]\nslowlog = %s/log/$pool-slow.log\n' "$LR" "$LR" > "$LR/pool.d/forum.conf"
printf '[a]\nslowlog = /var/www/logs/php/php-fpm-slow.log\n' > "$LR/pool.d/a.conf"
printf '[b]\n; slowlog = %s/log/www-slow.log\nslowlog = log/$pool.slow\n' "$LR" > "$LR/pool.d/b.conf"
printf '[c]\nslowlog = %s/log/$HOSTNAME-slow.log\n' "$LR" > "$LR/pool.d/c.conf"
printf '[d]\nlisten = /run/x.sock\nslowlog = %s/log/not-yet-written.log\n' "$LR" > "$LR/pool.d/d.conf"
check "fpm slow logs: existing paths outside /var/www/logs listed, \$pool per section; setup-logs' own, relative, other variables, comments and files not written yet left out" \
  eq "$(logrotate_fpm_slow_paths "$LR"/pool.d/*.conf | tr '\n' ' ')" "$LR/log/forum-slow.log $LR/log/second-slow.log $LR/log/www-slow.log "
mkdir -p "$TMP/deep"; touch "$TMP/deep/slow.log"
check "fpm slow logs: a path outside setup-logs' one-level glob is listed" \
  eq "$(printf '[x]\nslowlog = %s/deep/slow.log\n' "$TMP" > "$LR/x.conf"; logrotate_fpm_slow_paths "$LR/x.conf")" "$TMP/deep/slow.log"
if command -v logrotate >/dev/null 2>&1; then
  printf 'include %s/rot.d\n' "$LR" > "$LR/main.conf"
  kept=$(logrotate_fpm_slow_write "$LR/rot.d" "$LR/main.conf" "$LR/pool.d/forum.conf")
  check "fpm slow logs: one block per path is written" eq "$kept" "$LR/log/forum-slow.log $LR/log/second-slow.log"
  check "fpm slow logs: ... weekly copytruncate blocks logrotate accepts" \
    bash -c 'grep -qx "$2 {" "$1" && grep -qx "$3 {" "$1" && [[ $(grep -cx "    copytruncate" "$1") == 2 ]] && ! logrotate -s "$4.state" -d "$4" 2>&1 | grep -qiE "^error:"' \
    _ "$LR/rot.d/setup-php-fpm-slow" "$LR/log/forum-slow.log" "$LR/log/second-slow.log" "$LR/main.conf"
  printf '%s/log/*-slow.log {\n    weekly\n    missingok\n}\n' "$LR" > "$LR/rot.d/aaa-operator"
  kept=$(logrotate_fpm_slow_write "$LR/rot.d" "$LR/main.conf" "$LR/pool.d/forum.conf")
  check "fpm slow logs: paths an operator's glob rule rotates are left to it (no duplicate, file removed)" \
    eq "${kept:-none}|$(test -e "$LR/rot.d/setup-php-fpm-slow" && echo present || echo absent)" "none|absent"
  check "fpm slow logs: ... and logrotate reports no error" bash -c '! logrotate -s "$1.state" -d "$1" 2>&1 | grep -qiE "^error:"' _ "$LR/main.conf"
  rm -f "$LR/rot.d/aaa-operator"
  printf '[e]\nslowlog = %s/log/e-slow.log\n' "$LR" > "$LR/pool.d/e.conf"
  printf '%s/log/e-slow.log {\n    missingok\n}\n' "$LR" > "$LR/rot.d/zzz-operator"
  kept=$(logrotate_fpm_slow_write "$LR/rot.d" "$LR/main.conf" "$LR/pool.d/www.conf" "$LR/pool.d/e.conf")
  check "fpm slow logs: of two paths only the duplicated one is dropped" eq "$kept" "$LR/log/www-slow.log"
  rm -f "$LR/rot.d/zzz-operator"
  if [[ $(id -u) == 0 ]] && getent passwd nobody >/dev/null; then
    mkdir -p "$LR/gw"; chmod 775 "$LR/gw"; chgrp nogroup "$LR/gw" 2>/dev/null || chgrp nobody "$LR/gw"
    touch "$LR/gw/g-slow.log"; chown nobody "$LR/gw/g-slow.log"
    printf '[g]\nslowlog = %s/gw/g-slow.log\n' "$LR" > "$LR/pool.d/g.conf"
    kept=$(logrotate_fpm_slow_write "$LR/rot.d" "$LR/main.conf" "$LR/pool.d/g.conf")
    check "fpm slow logs: a group-writable folder gets su with the folder's owner and group, and logrotate accepts it" \
      bash -c '[[ $3 == "$4" ]] && grep -qE "^    su root (nogroup|nobody)$" "$1" && ! logrotate -s "$2.state" -d "$2" 2>&1 | grep -qiE "^error:"' \
      _ "$LR/rot.d/setup-php-fpm-slow" "$LR/main.conf" "$kept" "$LR/gw/g-slow.log"
  fi
  kept=$(logrotate_fpm_slow_write "$LR/rot.d" "$LR/main.conf" "$LR/pool.d/a.conf")
  check "fpm slow logs: nothing outside /var/www/logs -> the managed file is removed" \
    eq "${kept:-none}|$(test -e "$LR/rot.d/setup-php-fpm-slow" && echo present || echo absent)" "none|absent"
fi
check "fpm slow logs: configure_logrotate writes the extra rule for the PHP pools" \
  has "$(declare -f configure_logrotate)" 'logrotate_fpm_slow_write /etc/logrotate.d /etc/logrotate.conf /etc/php/*/fpm/pool.d/*.conf'
# 1.22.100: an unchanged drop-in and another live buffer pool.
printf '[mysqld]\ninnodb_buffer_pool_size = 4096M\n' > "$TMP/pool.cnf"
pool_probe() { # live MB, "ok" when SET works
  ( LIVE=$1; SETS=$2; OPT_REPORT=(); : > "$TMP/pool.sets"
    mariadb() { case "$*" in *"SET GLOBAL"*) printf '%s\n' "$*" >> "$TMP/pool.sets"; [[ $SETS == ok ]] || return 1 ;;
      *) if [[ -s $TMP/pool.sets && $SETS == ok ]]; then echo 4294967296; else echo $(( LIVE * 1048576 )); fi ;; esac; }
    my_print_defaults() { printf '%s\n' --innodb_buffer_pool_size=4096M ${LATER:+--innodb-buffer-pool-size=$LATER}; }
    mariadb_pool_live_check "$TMP/pool.cnf"
    printf '%s|%s' "$(wc -l < "$TMP/pool.sets")" "${OPT_REPORT[*]:-}" )
}
check "pool: a live pool that matches is left alone" bash -c '[[ $1 == "0|" ]]' _ "$(pool_probe 4096 ok)"
check "pool: ... within its chunk rounding" bash -c '[[ $1 == "0|" ]]' _ "$(pool_probe 4200 ok)"
check "pool: a larger live pool is set online" bash -c '[[ $1 == "1|"*"was 16384MB, not the 4096MB"*"no restart"* ]]' _ "$(pool_probe 16384 ok)"
check "pool: a size set by a later option file is kept" bash -c '[[ $1 == "0|"*"another MariaDB option file sets innodb_buffer_pool_size=32G"* ]]' _ "$(LATER=32G pool_probe 32768 ok)"
check "pool: ... also when the drop-in itself changed" bash -c 'sed -n "/^optimize_mariadb()/,/^}/p" "$1" | grep -A1 -F "if (( pool_set )) && mariadb_pool_overridden \"\$cnf\"; then pool_set=0; fi" | grep -qF "SET GLOBAL innodb_buffer_pool_size"' _ "$ROOT/lib/service-optimizers.sh"
check "pool: a refused SET is reported, no restart" bash -c '[[ $1 == "1|"*"is 1024MB"*"none forced"* ]]' _ "$(pool_probe 1024 no)"

# 1.22.106: the other online keys of an unchanged drop-in against the server.
printf '[mysqld]\nmax_connections = 500\ntmp_table_size = 64M\ntable_open_cache = 8000\nthread_pool_size = 8\ninnodb_flush_neighbors = 0\ninnodb_buffer_pool_size = 4096M\nquery_cache_size = 0\n' > "$TMP/onl.cnf"
ONL_OK='max_connections 500 CONFIG\ntmp_table_size 67108864 CONFIG\ntable_open_cache 8000 CONFIG\nthread_pool_size 8 CONFIG\ninnodb_flush_neighbors OFF CONFIG\n'
# onl ROWS [STUCK-KEY]: "SETs|report"; a stuck key keeps its value.
onl() {
  ( printf '%b' "$1" | tr ' ' '\t' > "$TMP/onl.live"; STUCK=${2:-}; OPT_REPORT=(); : > "$TMP/onl.sets"; : > "$TMP/onl.queries"
    mariadb_server_version() { printf '11.8.6'; }
    my_print_defaults() { sed -nE 's/^([a-z_]+) = (.*)/--\1=\2/p' "$TMP/onl.cnf"; if [[ -n ${LATER:-} ]]; then printf -- '--%s\n' "$LATER"; fi; }
    mariadb() {
      local q=${*: -1} k v
      printf 'q\n' >> "$TMP/onl.queries"
      case $q in
        *system_variables*) cat "$TMP/onl.live" ;;
        "SET GLOBAL "*) q=${q#SET GLOBAL }; k=${q%% = *} v=${q##* = }; printf '%s=%s ' "$k" "$v" >> "$TMP/onl.sets"
          [[ $k != "$STUCK" ]] || return 0
          awk -v k="$k" -v v="$v" '$1 == k { $2 = v; $3 = "SQL" } { print }' "$TMP/onl.live" > "$TMP/onl.n"; mv "$TMP/onl.n" "$TMP/onl.live" ;;
        "SELECT @@"*) k=${q#SELECT @@}; awk -v k="${k#global.}" '$1 == k { print $2 }' "$TMP/onl.live" ;;
      esac; }
    mariadb_online_live_check "$TMP/onl.cnf"
    printf '%s|%s' "$(cat "$TMP/onl.sets")" "${OPT_REPORT[*]:-}" )
}
rm -f "$SETUP_STATE_DIR/mariadb-online-refused"
check "online keys: a server that matches gets no SET and no report line" eq "$(onl "$ONL_OK")" "|"
check "online keys: ... at the cost of one query" eq "$(wc -l < "$TMP/onl.queries")" 1
out=$(onl "${ONL_OK/500 CONFIG/151 SQL}")
check "online keys: a SET GLOBAL by hand is brought back online and named" \
  bash -c '[[ $1 == "max_connections=500 |"*"no restart: max_connections 151 -> 500"*"Applied max_connections=500 online"* ]]' _ "$out"
check "online keys: a value from before a cut-off run is applied too" has "$(onl "${ONL_OK/67108864/33554432}")" "tmp_table_size=67108864 |"
check "online keys: an operator's later option file wins (dashes, loose-)" \
  eq "$(LATER=loose-max-connections=900 onl "${ONL_OK/500 CONFIG/900 CONFIG}")" "|"
check "online keys: a command-line value is left alone" eq "$(onl "${ONL_OK/500 CONFIG/900 COMMAND-LINE}")" "|"
check "online keys: a value the server cut to its file limit is left alone" eq "$(onl "${ONL_OK/8000 CONFIG/1995 AUTO}")" "|"
check "online keys: the buffer pool and the query cache are not touched here" \
  eq "$(onl "${ONL_OK}innodb_buffer_pool_size 1 SQL\nquery_cache_size 9 SQL\n")" "|"
out=$(onl "${ONL_OK/8000 CONFIG/4000 SQL}" table_open_cache)
check "online keys: one that does not take is reported, no restart" \
  bash -c '[[ $1 == "table_open_cache=8000 |"*"did not take online (the server runs 4000)"*"none forced"* ]]' _ "$out"
check "online keys: ... and not tried or reported again on the next run" eq "$(onl "${ONL_OK/8000 CONFIG/4000 SQL}" table_open_cache)" "|"
check "online keys: ... but again once the live value moves" has "$(onl "${ONL_OK/8000 CONFIG/3000 SQL}")" "table_open_cache=8000 |"
check "online keys: the record goes away with the difference" test ! -e "$SETUP_STATE_DIR/mariadb-online-refused"
check "online keys: a server that does not answer is left alone" eq "$(onl '')" "|"
check "online keys: every no-restart exit of optimize_mariadb checks them" \
  test "$(grep -c 'mariadb_online_live_check' <<<"$(declare -f optimize_mariadb)")" -eq 4
# 1.22.106: PHP-FPM restarted by this run reads cold; the plan keeps the warm value.
warm_plan() { # warm-MB -> pool MB
  ( plan_stubs
    mem_total_mb() { printf '7900'; }; effective_cpus() { printf '4'; }
    mariadb_data_size_mb() { printf '8000'; }; elasticsearch_data_size_mb() { printf '0'; }
    OPT_DETECTED=(nginx php:8.5 mariadb)
    php_worker_allowance_mb() { printf '%s' "${COLD:-64}"; }
    OPT_PHP_WARM_MB=$1
    plan_memory_budget >/dev/null 2>&1; printf '%s' "$OPT_MARIADB_BUDGET_MB" )
}
check "warm PHP: the pool is planned with the larger allowance (150 then cold 64 = a measured 150)" \
  eq "$(warm_plan 150)" "$(COLD=150 warm_plan 0)"
check "warm PHP: ... which does change this plan" test "$(warm_plan 150)" -lt "$(warm_plan 0)"
check "warm PHP: a later, larger reading wins" eq "$(COLD=150 warm_plan 100)" "$(COLD=150 warm_plan 0)"

# ---------------------------------------------------------------------------
# 1.22.102: --optimize keeps every address of network.host in the managed block
# ---------------------------------------------------------------------------
es_bind() { # network.host body -> the addresses, one line, after two runs; "changed" when run 2 differs
  ( f=$TMP/es-bind.yml
    printf 'node.name: a\n%s\ncluster.name: essearch\n%bhttp.port: 9200\n%s\n' "$ES_BEGIN" "$1" "$ES_END" > "$f"
    elasticsearch_write_managed_yaml "$f"; sum=$(md5sum < "$f")
    elasticsearch_write_managed_yaml "$f"; [[ $(md5sum < "$f") == "$sum" ]] || printf 'changed '
    printf '%s => %s' "$(grep '^network' "$f")" "$ES_MANAGED_HOST" )
}
check "ES bind: a quoted scalar stays one" eq "$(es_bind 'network.host: "localhost"\n')" 'network.host: "localhost" => localhost'
check "ES bind: a trailing comment is no part of the address" \
  eq "$(es_bind 'network.host: "192.0.2.5" # forum\n')" 'network.host: "192.0.2.5" => 192.0.2.5'
for es_form in '["127.0.0.1", "192.0.2.5"]' '\n  - 127.0.0.1\n  - "192.0.2.5"' '[127.0.0.1, 192.0.2.5] # forum'; do
  check "ES bind: a list keeps both addresses (${es_form})" \
    eq "$(es_bind "network.host: ${es_form}\n")" 'network.host: ["127.0.0.1", "192.0.2.5"] => 127.0.0.1, 192.0.2.5'
done
for es_form in '[\n  "127.0.0.1", # loopback\n  # forum\n  "192.0.2.5"\n]' '["127.0.0.1",\n  "192.0.2.5"]' '"[127.0.0.1, 192.0.2.5]"'; do
  check "ES bind: a list over several lines, or one an old version wrote as a string (${es_form})" \
    eq "$(es_bind "network.host: ${es_form}\n")" 'network.host: ["127.0.0.1", "192.0.2.5"] => 127.0.0.1, 192.0.2.5'
done
check "ES bind: an IPv6 address" eq "$(es_bind 'network.host: "::"\n')" 'network.host: "::" => ::'
check "ES bind: no value falls back to localhost" eq "$(es_bind '')" 'network.host: "localhost" => localhost'

# ---------------------------------------------------------------------------
# 1.22.102: --domain user=/pass= never changes an existing account's password.
# The stub server knows the accounts of $ACC ("host password" lines; a host of
# % matches every spelling) and, like bind=127.0.0.1, refuses ::1.
# ---------------------------------------------------------------------------
declare -A DOMAIN_DB=([site-a.example]=forum_a) DOMAIN_DB_USER=([site-a.example]=shared) DOMAIN_DB_PASS=()
acc_run() { # accounts pass -> check output, "|", statements of the provisioning; argv in $TMP/acc.argv
  ( ACC=$1; DOMAIN_DB_PASS[site-a.example]=$2; : > "$TMP/acc.argv"; : > "$TMP/acc.sql"
    mariadb() {
      local sql host=localhost h p want
      printf '%s\n' "$*" >> "$TMP/acc.argv"
      if [[ ${1:-} == --defaults-file=* ]]; then
        [[ $(stat -c %a "${1#*=}") == 600 ]] || { echo "ERROR 9999 (mode): defaults file" >&2; return 1; }
        [[ $2 == -h ]] && host=$3
        [[ $host != ::1 ]] || { echo "ERROR 2002 (HY000): Can't connect to server on '::1' (111)" >&2; return 1; }
        [[ -z ${ACC_DOWN:-} ]] || { echo "ERROR 1040 (08004): Too many connections" >&2; return 1; }
        want=$(sed -n 's/^password=//p' "${1#*=}")
        while read -r h p; do
          [[ $h == "$host" || $h == % ]] && [[ $want == "$p" ]] && { echo 1; return 0; }
        done <<<"$ACC"
        echo "ERROR 1045 (28000): Access denied for user 'shared'@'$host' (using password: YES)" >&2; return 1
      fi
      [[ $* == *-e* ]] && { [[ $* == *"SHOW DATABASES"* ]] && echo forum_a; return 0; }
      sql=$(cat)
      printf '%s\n' "$sql" >> "$TMP/acc.sql"
      case $sql in
        "SELECT Host FROM mysql.user"*)
          host=${sql#*AND \'}; host=${host%%\'*}
          { grep -E "^$host " <<<"$ACC" || grep '^% ' <<<"$ACC"; } | head -n1 | cut -d' ' -f1; return 0 ;;
        *"FROM mysql.user"*) for h in localhost 127.0.0.1 ::1; do grep -qE "^($h|%) " <<<"$ACC" && echo "$h"; done; return 0 ;;
        *@@socket*) printf '/run/mysqld/mysqld.sock\t3306\n' ;;
      esac
      return 0
    }
    ( domain_db_account_check site-a.example ) 2>&1 || exit 0
    domain_provision_database site-a.example 2>&1
    printf '|'; grep -E 'USER|GRANT' "$TMP/acc.sql" )
}
three() { printf '%s %s\n' localhost "$1" 127.0.0.1 "$1" ::1 "$1"; }
out=$(acc_run '' 'new-pw')
check "account: a new user is created for the three spellings with the grant" \
  bash -c '[[ $(grep -c "CREATE USER IF NOT EXISTS .*IDENTIFIED BY .new-pw.;" <<<"$1") == 3 && $(grep -c "GRANT ALL PRIVILEGES ON .forum\\\\_a..\* TO .shared.@" <<<"$1") == 3 ]]' _ "$out"
out=$(acc_run "$(three '"old-pw"')" 'old-pw')
check "account: the same command again works, with ::1 refused by the bind address" has "$out" "GRANT ALL PRIVILEGES"
check "account: ... and sends no ALTER USER" lacks "$out" "ALTER USER"
out=$(acc_run "$(three '"old-pw"')" 'wrong-pw')
check "account: another password is refused" has "$out" "already exists"
check "account: ... before any statement that changes the server, and without showing a password" \
  bash -c '[[ $2 != *-pw* ]] && ! grep -qE "CREATE|ALTER|GRANT" "$1"' _ "$TMP/acc.sql" "$out"
check "account: no password in an argument" lacks "$(cat "$TMP/acc.argv")" "-pw"
out=$(acc_run '% "old-pw"' 'wrong-pw')
check "account: a user@% account is not shadowed by a new user@localhost" has "$out" "already exists"
out=$(acc_run '% "old-pw"' 'old-pw')
check "account: ... which gets the grant itself, with no new account beside it" \
  bash -c '[[ $1 == *"TO '"'shared'@'%'"'"* && $1 != *"CREATE USER"* && $1 != *"@'"'localhost'"'"* ]]' _ "$out"
out=$(acc_run "$(three '"a\\b\"c#d"')" 'a\b"c#d')
check "account: backslash, quote and # in the password survive the option file" has "$out" "GRANT ALL PRIVILEGES"
out=$(ACC_DOWN=1 acc_run "$(three '"old-pw"')" 'old-pw')
check "account: an account that cannot be tested is refused" has "$out" "could not be checked"

printf '\nTOTAL: %d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
