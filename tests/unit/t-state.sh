#!/usr/bin/env bash
# Unit tests for state that has to survive a failed write or a second run:
# the recorded originals (record_original, restore_original), root's crontab
# (cron_install and its callers), vm.min_free_kbytes below the 4 GB class,
# the Elasticsearch heap of a plan that does not fit, the overcommit warning,
# and the names after --purge --others.
# No root, no services and no system changes: every probe is a stub, /etc is
# a fixture and the crontab is a shell variable.
# Usage: bash tests/unit/t-state.sh
# shellcheck disable=SC2034,SC2317,SC2329
set -Eeuo pipefail

if [[ -n ${SCRIPT_VERSION:-} ]]; then
  exec bash "${BASH_SOURCE[0]}"
fi

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
PASS=0
FAIL=0
TMP=$(mktemp -d /tmp/setup-test-state.XXXXXX)

export SETUP_TEST_SOURCE_ONLY=1
export SETUP_STATE_DIR="$TMP/state"
# shellcheck disable=SC1090,SC1091
source "$ROOT/setup.sh"
trap - ERR
trap 'rm -rf "$TMP"' EXIT
set +e

t_pass() { PASS=$((PASS + 1)); printf 'PASS  %s\n' "$*"; }
t_fail() {
  FAIL=$((FAIL + 1))
  printf 'FAIL  %s\n' "$*"
  printf '::error file=tests/unit/t-state.sh,title=State test failed::%s\n' "$*"
}
check() {
  local desc=$1
  shift
  if "$@"; then t_pass "$desc"; else t_fail "$desc"; fi
}
eq() { [[ $1 == "$2" ]] || { printf 'INFO  got "%s", expected "%s"\n' "$1" "$2"; return 1; }; }
has() { [[ $1 == *"$2"* ]]; }
lacks() { [[ $1 != *"$2"* ]]; }
mkdir -p "$BACKUP_DIR"

# Run a command with file writes cut at N blocks of 1 kB, as on a full disk
# (EFBIG instead of ENOSPC).  In a subshell: the limit cannot be raised again.
on_full_disk() { # BLOCKS COMMAND...
  local blocks=$1
  shift
  ( trap '' XFSZ; ulimit -f "$blocks"; "$@" ) 2>/dev/null
}

# ---------------------------------------------------------------------------
# record_original / restore_original
# ---------------------------------------------------------------------------
L=$TMP/live; mkdir -p "$L"
head -c 9000 /dev/zero | tr '\0' 'a' > "$L/f"
cp "$L/f" "$TMP/f.orig"
rc=0; on_full_disk 4 record_original "$L/f" f || rc=$?
check "record: a cut copy is reported" test "$rc" != 0
check "record: ... and leaves no marker" test ! -e "$BACKUP_DIR/f.recorded"
check "record: ... and no partial copy" test ! -e "$BACKUP_DIR/f" -a ! -e "$BACKUP_DIR/f.new"
rc=0; record_original "$L/f" f || rc=$?
check "record: the next run records the whole file" \
  bash -c '[[ $1 == 0 && $(<"$2/f.recorded") == present ]] && cmp -s "$2/f" "$3"' _ "$rc" "$BACKUP_DIR" "$TMP/f.orig"
echo changed > "$L/f"
record_original "$L/f" f
check "record: a second call keeps the first copy" cmp -s "$BACKUP_DIR/f" "$TMP/f.orig"
restore_original "$L/f" f >/dev/null
check "restore: the original is back" cmp -s "$L/f" "$TMP/f.orig"

# An empty marker (the marker itself was cut) says nothing about the original.
echo live > "$L/g"; : > "$BACKUP_DIR/g.recorded"
restore_original "$L/g" g >/dev/null 2>&1
check "restore: an empty marker leaves the live file alone" eq "$(cat "$L/g" 2>/dev/null)" live
record_original "$L/g" g
check "record: an empty marker is recorded again" \
  eq "$(cat "$BACKUP_DIR/g.recorded" "$BACKUP_DIR/g" 2>/dev/null)" $'present\nlive'

# Markers written by earlier versions stay valid; directories, links and a
# missing path are recorded as before.
printf 'present\n' > "$BACKUP_DIR/h.recorded"; echo old > "$BACKUP_DIR/h"; echo new > "$L/h"
record_original "$L/h" h
check "record: an earlier version's marker stays valid" eq "$(cat "$BACKUP_DIR/h")" old
mkdir "$L/d"; echo x > "$L/d/x"; ln -s f "$L/l"
record_original "$L/d" d; record_original "$L/l" l; record_original "$L/none" none
check "record: a directory, a link and a missing path" \
  eq "$(cat "$BACKUP_DIR/d/x" "$BACKUP_DIR"/{d,l,none}.recorded; readlink "$BACKUP_DIR/l")" $'x\npresent\npresent\nabsent\nf'

# The distribution's 99-sysctl.conf is a relative link: its copy dangles in
# BACKUP_DIR, and --purge basic moved the live link to /tmp as generated
# (1.22.106).  One made by setup.sh itself (recorded absent) still goes.
tmp_dir() { mktemp -d "$TMP/tmp.XXXXXX"; }
sysctl_link_case() ( # NAME LIVE(link|other|file|none) -> what restore leaves
  p=$L/sysctl.d/$1; mkdir -p "$L/sysctl.d"; rm -f "$p"
  ln -s ../sysctl.conf "$p"; record_original "$p" "$1"
  case $2 in
    other) ln -sfn elsewhere "$p" ;;
    file) rm "$p"; echo operator > "$p" ;;
    none) rm "$p" ;;
  esac
  restore_original "$p" "$1" >/dev/null 2>&1
  readlink "$p"
)
echo ours > "$L/sysctl.conf"
for live in link other file none; do
  check "restore: a relative link is back (live: $live)" eq "$(sysctl_link_case "99-$live" "$live")" ../sysctl.conf
done
check "restore: ... and nothing was written through it" eq "$(cat "$L/sysctl.conf")" ours
check "restore: ... and the file in its place is kept in /tmp" \
  bash -c 'grep -rqx operator --include=99-file "$1"/tmp.*' _ "$TMP"
p=$L/sysctl.d/99-own
record_original "$p" 99-own; ln -s ../sysctl.conf "$p"
restore_original "$p" 99-own >/dev/null 2>&1
check "restore: a link setup.sh made goes" test ! -L "$p"
# "present" without its copy says nothing about the content: hands off.
echo live > "$L/nocopy"; printf 'present\n' > "$BACKUP_DIR/nocopy.recorded"
out=$(restore_original "$L/nocopy" nocopy 2>&1)
check "restore: a lost copy leaves the live file alone" \
  bash -c '[[ $(cat "$1" 2>/dev/null) == live && $2 == *"copy of "*" is missing"* ]]' _ "$L/nocopy" "$out"

# ---------------------------------------------------------------------------
# crontab
# ---------------------------------------------------------------------------
OPERATOR='15 2 * * * /usr/local/bin/operator-job'
CRON=$OPERATOR
# An install prints the size of the staged file, so nothing has to be written.
crontab() {
  if [[ ${1:-} == -l ]]; then printf '%s\n' "$CRON"; return 0; fi
  printf 'INSTALLED %s\n' "$(stat -c %s "$1")" >&3
  CRON=$(<"$1")
}
opt_report() { printf 'REPORT %s\n' "$*" >&3; }
cron_nginx_configured() { return 1; }
cron_mariadb_configured() { return 0; }
app_find_wordpress_configs() { :; }
app_find_xenforo_configs() { :; }
persist_xf_job_cron() { :; }

out=$(on_full_disk 0 optimize_cron 3>&1 >/dev/null)
check "cron: --optimize on a full disk installs nothing" lacks "$out" INSTALLED
check "cron: ... and reports the failure" has "$out" 'Cron: **FAILED**'
CRON=$OPERATOR$'\n3 3 * * * /usr/local/bin/mysqlbkup.sh'
out=$(on_full_disk 0 cron_remove_line /usr/local/bin/mysqlbkup.sh 3>&1 >/dev/null)
check "cron: a purge step on a full disk installs nothing" lacks "$out" INSTALLED
# purge_basic's own crontab block.
purge_cron=$(sed -n '/^purge_basic()/,/^}/p' "$ROOT/lib/purge.sh" | sed -n '/cur=\$(crontab -l/,/^  fi$/p')
check "cron: purge_basic's crontab block is found" has "$purge_cron" cron_strip_legacy_jobs
eval "purge_basic_cron() { local cur new tmp rc=0
$purge_cron
return \$rc; }"
rc=0; out=$(on_full_disk 0 purge_basic_cron 3>&1 >/dev/null) || rc=$?
check "cron: --purge basic on a full disk installs nothing and fails" \
  bash -c '[[ $1 != *INSTALLED* && $2 == 1 ]]' _ "$out" "$rc"

# The stage alone fails (/tmp full, the state directory writable).
out=$( tmp_file() { printf '%s/missing/stage' "$TMP"; }; cron_remove_line /usr/local/bin/mysqlbkup.sh 3>&1 >/dev/null 2>&1; printf 'rc=%s' "$?" )
check "cron: a failed stage installs nothing" eq "$out" rc=1

# A working disk: the block is added, the copy is whole, 0600 and named in the
# report, and the same content is not installed again.
CRON=$OPERATOR
optimize_cron 3> "$TMP/out" >/dev/null
check "cron: the operator's job stays beside the managed block" \
  bash -c '[[ $1 == "$2"* && $1 == *"$3" ]]' _ "$CRON" "$OPERATOR" "$CRON_END"
check "cron: the report names the saved crontab" has "$(cat "$TMP/out")" "previous crontab saved to \`$STATE_DIR/crontab.previous\`"
check "cron: the saved crontab is the previous one, mode 600" \
  eq "$(stat -c %a "$STATE_DIR/crontab.previous") $(cat "$STATE_DIR/crontab.previous")" "600 $OPERATOR"
optimize_cron 3> "$TMP/out" >/dev/null
check "cron: a second run installs nothing" lacks "$(cat "$TMP/out")" INSTALLED
purge_basic_cron 3>/dev/null >/dev/null
check "cron: --purge basic leaves the operator's job only" eq "$CRON" "$OPERATOR"
check "cron: a later change in the same run keeps the first copy" eq "$(cat "$STATE_DIR/crontab.previous")" "$OPERATOR"
CRON=$CRON_BEGIN$'\n3 3 * * * /usr/local/bin/mysqlbkup.sh\n'$CRON_END
purge_basic_cron 3> "$TMP/out" >/dev/null
check "cron: a crontab that becomes empty is installed empty" eq "$CRON $(cat "$TMP/out")" " INSTALLED 0"

# ---------------------------------------------------------------------------
# vm.min_free_kbytes below the 4 GB class
# ---------------------------------------------------------------------------
E=$TMP/etc; mkdir -p "$E/sysctl.d" "$E/systemd/system"
cat > "$TMP/zoneinfo" <<'EOF'
Node 0, zone      DMA
        managed  3840
Node 0, zone    DMA32
        managed  500000
Node 0, zone   Normal
        managed  0
Node 0, zone  Movable
        managed  4096
Node 0, zone   Device
        managed  0
EOF
# configure_sysctl against the fixture /etc.  The kernel is a file: `sysctl
# -p` takes the written value, and the THP setting that follows raises it to
# its own figure (45056 kB with two zones) when it is lower.
min_free_runs() ( # RAM_MB RUNS FIRST_LIVE -> "value value ..."
  eval "$(declare -f configure_sysctl tuning_ours_value | sed "s#/etc/#$E/#g")"
  if declare -F thp_min_free_kb >/dev/null; then
    eval "$(declare -f thp_min_free_kb | sed "s#/proc/zoneinfo#$TMP/zoneinfo#")"
  fi
  ram=$1 i=0
  rm -f "$E/sysctl.conf"; printf '%s\n' "$3" > "$TMP/live-min-free"
  mem_total_mb() { printf '%s' "$ram"; }
  effective_cpus() { printf 2; }
  host_is_vps() { return 0; }
  storage_class() { printf ssd; }
  hugepages_php_present() { return 1; }
  sshd_listen_ports() { printf 22; }
  sysctl() {
    case "$*" in
      '-n vm.min_free_kbytes') cat "$TMP/live-min-free" ;;
      '-n '*) printf 0 ;;
      '-e -p '*) sysctl_file_value "$E/sysctl.conf" vm.min_free_kbytes > "$TMP/live-min-free" ;;
    esac
  }
  systemctl() { :; }; modprobe() { :; }; ufw_align_sysctl() { :; }; net_qdisc_report() { :; }
  record_sysctl_values() { :; }
  for (( i = 0; i < $2; i++ )); do
    configure_sysctl >/dev/null 2>&1
    printf '%s\n' "$(sysctl_file_value "$E/sysctl.conf" vm.min_free_kbytes)"
    (( $(<"$TMP/live-min-free") >= 45056 )) || echo 45056 > "$TMP/live-min-free"
  done | paste -sd' ' -
)
check "min_free: four runs on a 2 GB host write the same value" eq "$(min_free_runs 2000 4 45056)" "45056 45056 45056 45056"
check "min_free: ... whatever the first run found" eq "$(min_free_runs 2000 3 8192)" "45056 45056 45056"
check "min_free: the 4 GB class keeps its 66 MB floor" eq "$(min_free_runs 3900 3 45056)" "67584 67584 67584"
check "min_free: a tiny host is held to 5% of RAM" eq "$(thp_min_free_kb 512 "$TMP/zoneinfo")" 26214
check "min_free: unreadable zones add nothing" eq "$(thp_min_free_kb 2000 "$TMP/missing")" 0

# ---------------------------------------------------------------------------
# Memory plan: a kept heap that does not fit, and the overcommit warning
# ---------------------------------------------------------------------------
# state_plan RAM CPUS DB_MB ES_MB WORKER_MB HEAP POOL CACHE_USED CACHE_MAX
#   -> "heap pool cache"; the warning goes to $TMP/plan-warn.
state_plan() (
  ram=$1 cpus=$2 db=$3 es=$4 worker=$5 heap=$6 pool=$7 cused=$8 cmax=$9
  mem_total_mb() { printf '%s' "$ram"; }
  effective_cpus() { printf '%s' "$cpus"; }
  php_primary_version() { printf 8.5; }
  php_worker_allowance_mb() { printf '%s' "$worker"; }
  php_workers_per_cpu_tenths() { printf '%s' "${TENTHS:-20}"; }
  mariadb_data_size_mb() { printf '%s' "$db"; }
  mariadb_current_pool_mb() { printf '%s' "$pool"; }
  mariadb_current_chunk_mb() { printf 128; }
  mariadb_data_dir_size_mb() { printf 0; }
  mariadb_fts_plan() { :; }
  elasticsearch_data_size_mb() { printf '%s' "$es"; }
  elasticsearch_data_dir_size_mb() { printf 0; }
  elasticsearch_current_heap_mb() { printf '%s' "$heap"; }
  elasticsearch_operator_direct_mb() { :; }
  elasticsearch_preload_active() { return 1; }
  valkey_active_conf() { printf x; }
  valkey_live_used_mb() { printf '%s' "$cused"; }
  valkey_live_peak_mb() { printf '%s' "$cused"; }
  valkey_live_uptime_s() { printf 999999; }
  valkey_live_evicted_keys() { printf 0; }
  valkey_current_maxmemory_mb() { printf '%s' "$cmax"; }
  valkey_policy_evicts() { printf 1; }
  valkey_data_size_mb() { printf 0; }
  hugepages_reserved_mb() { printf 0; }
  node_mem_mb() { printf 0; }
  anubis_mem_mb() { printf 0; }
  warn() { printf '%s\n' "$*" >> "$TMP/plan-warn"; }
  : > "$TMP/plan-warn"
  OPT_INSTALL_PLAN=0
  OPT_DETECTED=(nginx php:8.5 mariadb valkey elastic)
  (( es > 0 )) || OPT_DETECTED=(nginx php:8.5 mariadb valkey)
  plan_memory_budget >/dev/null 2>&1
  printf '%s %s %s' "$OPT_ES_BUDGET_MB" "$OPT_MARIADB_BUDGET_MB" "$OPT_VALKEY_BUDGET_MB"
)
# Planned twice, the first result fed back as the live sizes.
twice() { # RAM CPUS DB ES WORKER HEAP POOL CACHE_USED CACHE_MAX
  local p1 p2 h p c
  p1=$(state_plan "$@")
  read -r h p c <<<"$p1"
  p2=$(state_plan "${@:1:5}" "$h" "$p" "$8" "$c")
  printf 'INFO  plan %s: %s -> %s\n' "$*" "$p1" "$p2"
  [[ $p1 == "$p2" ]]
}
check "heap: a kept heap that does not fit settles in one run" twice 15900 8 10500 3900 128 1536 11025 20 128
# Fits only after the cache's spare room is given up with the heap at its
# target: the trim must not count the surplus heap.
check "heap: ... and the cache gets its final size in that run" twice 15900 8 7000 3900 128 1536 0 900 1800
check "heap: a kept heap that fits is still kept" eq "$(state_plan 32000 8 2000 3900 64 1536 0 20 128 | cut -d' ' -f1)" 1536

state_plan 3815 8 1144 0 192 0 0 20 128 >/dev/null
check "warning: a worker floor over its share is named" has "$(cat "$TMP/plan-warn")" 'PHP worker floor (9 workers x 192 MB'
check "warning: ... and the host is not called too small" lacks "$(cat "$TMP/plan-warn")" 'too small'
state_plan 1024 1 0 500 64 0 0 20 128 >/dev/null
check "warning: a host with every service at its floor is too small" has "$(cat "$TMP/plan-warn")" 'too small for the selected services'

# ---------------------------------------------------------------------------
# --purge --others NAME
# ---------------------------------------------------------------------------
purge_others_plan() { # NAME...
  ( PURGE_TARGETS=() OTHERS=("$@"); ENABLED=(["others"]=1); build_purge_order && printf '%s' "${PURGE_ORDER[*]}" ) 2>&1
}
for name in smartmon typo; do
  rc=0; out=$(purge_others_plan "$name") || rc=$?
  check "purge: --others $name is refused" bash -c '[[ $1 != 0 && $2 == *"takes no names"* ]]' _ "$rc" "$out"
done
check "purge: --others and --others all select the target" eq "$(purge_others_plan) $(purge_others_plan all)" "others others"

printf '\nTOTAL pass=%d fail=%d\n' "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]]
