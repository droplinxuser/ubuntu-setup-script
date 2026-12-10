#!/usr/bin/env bash
# Unit tests for the hardware-aware tuning helpers in setup.sh.
# No root, no services and no system changes are required.
# Usage: bash tests/test-tuning.sh
# The suites assign globals (ENABLED/OPT/...) that the sourced helpers read;
# ShellCheck cannot follow that across the source boundary.
# shellcheck disable=SC2034
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
FIXTURES="$ROOT/tests/fixtures/nginx"
# The paired server-configs-nginx checkout.  A few checks assert what the
# shipped nginx tree contains; they need a real tree, not the fixtures.  CI
# checks the pair out inside the workspace and sets NGINX_TREE; a developer
# keeps it next to this repository.  Without a tree those checks are skipped
# and counted, never passed: a negated grep over a missing directory used to
# pass, and a plain one failed every CI run.
NGINX_TREE=${NGINX_TREE:-$ROOT/../server-configs-nginx}

PASS=0
FAIL=0
SKIP=0
TMP=$(mktemp -d /tmp/setup-test-tuning.XXXXXX)
# Scratch data stays under /tmp and is allowed to expire there; the tests do
# not remove it, so a failed run remains inspectable.

# Source-level checks read the whole program: setup.sh is a thin driver and
# the implementation lives in lib/*.sh.  Concatenated so a function body can
# be extracted with sed without knowing which module owns it.
ALL_SRC="$TMP/all-source.sh"
cat "$ROOT/setup.sh" "$ROOT"/lib/*.sh > "$ALL_SRC"

# Load the helpers without running main().  Source first: setup.sh defines its
# own ok()/warn() logging helpers, so test helpers must be defined afterwards.
export SETUP_TEST_SOURCE_ONLY=1
# Never read the live host state (/var/lib/setup.sh): a recorded explicit
# --mariadb size= or --valkey ram= would silently change the planner results.
export SETUP_STATE_DIR="$TMP/state"
# Same for an operator pin in the calling shell: SETUP_STORAGE_CLASS would
# override every stubbed lsblk classification below.  (setup.sh skips
# /etc/default/setup-tuning itself in source-only mode.)
unset SETUP_STORAGE_CLASS STORAGE_CLASS
# The query cache opt-out changes the booked MariaDB non-pool memory.
unset SETUP_MARIADB_QUERY_CACHE MARIADB_QUERY_CACHE
# PHP PGO (1.22.48): an operator opt-out in the calling shell must not
# change the PHP plan lines checked below.
unset SETUP_PHP_PGO PHP_PGO SETUP_PHP_BUILD_PGO PHP_BUILD_PGO
# Pin the PHP-FPM pool factor for the sizing arithmetic.  The default is
# hardware-derived (1.0 worker per core on a local-DB flash host); the tests
# that exercise the derivation clear this variable themselves.
export SETUP_PHP_WORKERS_PER_CPU=2
# Hermetic against the host's own Centrifugo (1.22.48): a test host that
# runs setup.sh's centrifugo.service would otherwise add its sockets to the
# nginx sizing and count /usr/local/lib/setup-centrifugo as a build.  Tests
# that exercise either set these themselves.
export NGINX_CENTRIFUGO_CONNS=0
export CENTRIFUGO_BUILD_ROOT="$TMP/no-setup-centrifugo"
# The daily refresh chain (tools/build-common.sh) runs every installed build
# tool: without this a host running setup.sh's Centrifugo had its real tool
# run, which fetched a release and rewrote /etc/systemd/system/centrifugo.service
# and /usr/local/bin/centrifugo (1.22.48 live test).  Missing tool = skipped.
export SETUP_BUILD_TOOL_CENTRIFUGO="$TMP/no-centrifugo-build.sh"
export CENTRIFUGO_BUILD_SYSTEMD_DIR="$TMP/no-systemd" CENTRIFUGO_BUILD_UNIT_DIR="$TMP/no-systemd" CENTRIFUGO_BUILD_LINK_DIR="$TMP/no-bin"
# shellcheck disable=SC1090
source "$ROOT/setup.sh"
# setup.sh installs an ERR trap for production diagnostics.  These tests
# deliberately exercise failure paths, so drop the trap; set -e still catches
# genuinely unexpected errors.
trap - ERR
# The redo-log floor (1.22.52) reads the data directory's free space: fixed
# below the 4 GB threshold so the planner cases do not follow the test
# machine's disk; the floor checks set DATADIR_FREE_MB themselves.
DATADIR_FREE_MB=1024
mariadb_datadir_free_mb() { printf "%s" "$DATADIR_FREE_MB"; }
# The current redo file counts as free (1.22.53); fixed too.
REDO_FILE_MB=0
mariadb_redo_file_mb() { printf "%s" "$REDO_FILE_MB"; }
# The memory plan reads two live facts (1.22.50): the host's Node.js
# services and the InnoDB full-text tables of a running MariaDB.  The
# planner cases below are fixed host classes, so neither may leak in from
# the machine running the suite (tests/unit/t-glue.sh and t-db.sh cover
# both).
node_mem_mb() { printf 0; }
mariadb_fts_plan() { MARIADB_FTS_TABLES=0 MARIADB_FTS_MAX_INDEX_MB=0; return 0; }

t_pass() { PASS=$((PASS + 1)); printf 'PASS  %s\n' "$*"; }
t_skip() { SKIP=$((SKIP + 1)); printf 'SKIP  %s\n' "$*"; }
# check_tree DESC CMD...: run a check against NGINX_TREE, or skip it when the
# paired tree is not checked out.
check_tree() {
  local desc=$1
  shift
  if [[ -d $NGINX_TREE/h5bp && -d $NGINX_TREE/conf.d ]]; then check "$desc" "$@"
  else t_skip "$desc (no server-configs-nginx tree at $NGINX_TREE; set NGINX_TREE)"; fi
}
t_fail() {
  FAIL=$((FAIL + 1))
  printf 'FAIL  %s\n' "$*"
  # GitHub Actions turns this into a check annotation, so a CI-only failure
  # names the broken check without requiring the job log.
  printf '::error file=tests/test-tuning.sh,title=Tuning test failed::%s\n' "$*"
}
# Negate a shell function or command inside check (a new bash -c would not
# see the sourced functions and "! missing-command" would pass).
not() { ! "$@"; }

check() {
  local desc=$1
  shift
  if "$@"; then t_pass "$desc"; else t_fail "$desc"; fi
}
cron_contains()     { [[ $1 == *"$2"* ]]; }
cron_not_contains() { [[ $1 != *"$2"* ]]; }

# Scratch helpers must never place data outside /tmp, and sed_in_place must not
# leave a sibling scratch file next to the live target.
check_tmp_path() { case "$1" in /tmp/*) return 0 ;; *) return 1 ;; esac; }
check "tmp_file creates under /tmp" check_tmp_path "$(tmp_file)"
check "tmp_dir creates under /tmp" check_tmp_path "$(tmp_dir)"
check "run-log timestamps use UTC" \
  test "$(_timestamp | awk '{print $NF}')" = UTC
mkdir -p "$TMP/sed-in-place"
printf 'key = old\n' > "$TMP/sed-in-place/file.conf"
sed_in_place -E 's/^key = old$/key = new/' "$TMP/sed-in-place/file.conf"
check "sed_in_place rewrites the file" grep -qx 'key = new' "$TMP/sed-in-place/file.conf"
check "sed_in_place leaves no sibling scratch file" \
  test "$(find "$TMP/sed-in-place" -mindepth 1 ! -name file.conf | wc -l)" -eq 0

# ---------------------------------------------------------------------------
# Small pure helpers
# ---------------------------------------------------------------------------
check "tune_clamp lower bound"  test "$(tune_clamp 5 10 20)" = 10
check "tune_clamp upper bound"  test "$(tune_clamp 50 10 20)" = 20
check "tune_size_value whole GiB" test "$(tune_size_value 2048)" = 2G
check "tune_size_value MiB"       test "$(tune_size_value 1536)" = 1536M
check "mb_to_config whole GiB"    test "$(mb_to_config 4096)" = 4G
check "size_to_mb 2g"             test "$(size_to_mb 2g)" = 2048
check "cache budget rounds to 256 MB" test "$(tune_cache_total_mb 7747 19000)" = 768
# Half the free space is a hard ceiling, also over the 256 MB floor.
check "cache budget never exceeds half the free space" \
  test "$(tune_cache_total_mb 7747 59000 50 10 1000)" = 960
check "cache budget ceiling beats the 256 MB floor on a full disk" \
  test "$(tune_cache_total_mb 7747 900 25 5 90)" = 64
check "an absent ceiling leaves the budget unchanged" \
  test "$(tune_cache_total_mb 7747 59000 50 10 '')" = 3840
check "cache budget is stable across small disk changes" \
  test "$(tune_cache_total_mb 7747 19000)" = "$(tune_cache_total_mb 7747 17700)"

# systemd prints "● unit.service ..." in --failed output; the run-log header
# must contain the unit names, not a list of bullets.
check "failed unit parser strips the systemd bullet" \
  test "$(printf '● logrotate.service loaded failed failed Rotate log files\n' | failed_unit_names)" = "logrotate.service"
check "failed unit parser keeps older output without a bullet" \
  test "$(printf 'nginx.service loaded failed failed A high performance web server\n' | failed_unit_names)" = "nginx.service"
check "failed unit parser strips ANSI colour" \
  test "$(printf '\033[1;31m●\033[0m logrotate.service loaded failed failed Rotate log files\n' | failed_unit_names)" = "logrotate.service"

# The kernel needs low <= high after every single write.  systemd-sysctl
# starts from the kernel defaults (3 MB / 4 MB) and the profile never goes
# below them, so the high mark goes first; low-first failed
# systemd-sysctl.service on every boot of a 128 GB host (6178656 > 4194304).
ipfrag_block=$(ipfrag_sysctl_lines 8238208 6178656)
check "ipfrag tuning writes the high mark first" \
  test "$(printf '%s\n' "$ipfrag_block" | head -n1)" = "net.ipv4.ipfrag_high_thresh = 8238208"
check "ipfrag tuning writes the low mark second" \
  test "$(printf '%s\n' "$ipfrag_block" | tail -n1)" = "net.ipv4.ipfrag_low_thresh = 6178656"
# Boot simulation: kernel defaults, then the block in file order, for RAM
# sizes from the 4 MB clamp to the 16 MB cap.  Every write must be valid.
ipfrag_boot_ok() {
  local ram high low line key val cur_low=3145728 cur_high=4194304
  for ram in 2048 32768 65536 128722 262144 1048576; do
    high=$(( ram * 64 )); (( high < 4194304 )) && high=4194304; (( high > 16777216 )) && high=16777216
    low=$(( high * 3 / 4 ))
    cur_low=3145728; cur_high=4194304
    while IFS= read -r line; do
      key=${line%% =*}; val=${line##*= }
      case $key in
        *high_thresh) (( val >= cur_low )) || return 1; cur_high=$val ;;
        *low_thresh)  (( val <= cur_high )) || return 1; cur_low=$val ;;
      esac
    done < <(ipfrag_sysctl_lines "$high" "$low")
  done
}
check "ipfrag block applies cleanly from the kernel defaults at boot (2 GB-1 TB RAM)" ipfrag_boot_ok

# --domain app= names: aliases normalise, the default is the basic template.
check "normalize_app: omitted app is basic" test "$(normalize_app '')" = basic
check "normalize_app: blank is an alias of basic" test "$(normalize_app blank)" = basic
check "normalize_app: new templates are accepted" \
  test "$(normalize_app flarum)$(normalize_app shlink)$(normalize_app sfs)" = flarumshlinksfs
not_app() { ! normalize_app "$1" >/dev/null; }
check "normalize_app: unknown app is rejected" not_app bogus

# The managed-tree cleanup must move files out of the way, never unlink them.
mkdir -p "$TMP/retire"
printf 'stale\n' > "$TMP/retire/old.conf"
retire_out=$(retire_paths "$TMP/retire/old.conf" "$TMP/retire/missing.conf" 2>&1)
retire_dest=$(sed -n 's/.*-> \(\/tmp\/[^ ]*\) (not deleted)$/\1/p' <<<"$retire_out" | head -n1)
check "retire_paths moves the live file away" test ! -e "$TMP/retire/old.conf"
check "retire_paths preserves the content under /tmp" \
  test -n "$retire_dest" -a "$(cat "$retire_dest" 2>/dev/null)" = stale
check "retire_paths ignores a missing path" retire_paths "$TMP/retire/missing.conf"
deploy_body=$(sed -n '/^deploy_nginx_tree()/,/^}/p' "$ALL_SRC")
check "nginx tree deployer never deletes files" \
  bash -c '! grep -qE "(^|[[:space:]])rm -|-delete([[:space:]]|$)" <<<"$1"' _ "$deploy_body"
# --- audit 1.21.58: web-robustness

# Basic-auth password files the templates tell operators to keep in the tree
# came back root:root 0644 (world-readable) after every sync.  They get
# 0640 root:<nginx user group>; ordinary config files stay 0644.
au=$TMP/auth-tree
mkdir -p "$au/htpasswd" "$au/basic_auth" "$au/conf.d" "$au/custom"
printf 'user www-data;\n' > "$au/nginx.conf"
for f in htpasswd/xfadmin basic_auth/wp_auth conf.d/r3f_auth custom/pw custom/plain; do
  printf 'u:x\n' > "$au/$f"; chmod 644 "$au/$f"
done
printf 'u:x\n' > "$TMP/outside"; chmod 644 "$TMP/outside"
printf 'server {\n  auth_basic_user_file custom/pw;\n  #auth_basic_user_file custom/plain;\n  auth_basic_user_file ../outside;\n}\n' > "$au/conf.d/site.conf"
chmod 644 "$au/conf.d/site.conf"
: > "$TMP/auth-chown.log"
( chown() { printf '%s %s\n' "$1" "$2" >> "$TMP/auth-chown.log"; }
  nginx_secure_auth_files "$au" )
check "htpasswd/ password file is 0640" test "$(stat -c %a "$au/htpasswd/xfadmin")" = 640
check "basic_auth/ password file is 0640" test "$(stat -c %a "$au/basic_auth/wp_auth")" = 640
check "*_auth password file is 0640" test "$(stat -c %a "$au/conf.d/r3f_auth")" = 640
check "auth_basic_user_file target is 0640" test "$(stat -c %a "$au/custom/pw")" = 640
check "a commented auth_basic_user_file reference is ignored" test "$(stat -c %a "$au/custom/plain")" = 644
check "ordinary config files stay 0644" test "$(stat -c %a "$au/conf.d/site.conf")" = 644
check "a reference that leaves the tree is never touched" test "$(stat -c %a "$TMP/outside")" = 644
check "password files go to the nginx worker group" \
  test "$(cut -d' ' -f1 "$TMP/auth-chown.log" | sort -u)" = root:www-data
check "the worker group comes from the nginx.conf user directive" \
  test "$(nginx_auth_group "$au")" = www-data
printf 'user nginx nginxgrp;\n' > "$TMP/auth-grp.conf"; mkdir -p "$TMP/auth-grp"; mv "$TMP/auth-grp.conf" "$TMP/auth-grp/nginx.conf"
check "an explicit user group in nginx.conf is used" \
  test "$(nginx_auth_group "$TMP/auth-grp")" = nginxgrp
printf 'u:x\n' > "$au/htpasswd/new"; chmod 644 "$au/htpasswd/new"
( chown() { return 1; }; nginx_secure_auth_files "$au" )
check "a failed group change keeps the file readable (no root:root 0640)" \
  test "$(stat -c %a "$au/htpasswd/new")" = 644
# Securing after the 0644 normaliser left each password file world-readable
# for the length of the scan on every run.  They are secured first and the
# chown/chmod passes skip files already root:<group> 0640.
auth_before_normaliser() {
  local body s n
  body=$(sed -n '/^deploy_nginx_tree()/,/^}/p' "$ROOT/lib/web.sh")
  s=$(grep -n 'nginx_secure_auth_files "\$target"' <<<"$body" | head -1 | cut -d: -f1)
  n=$(grep -n 'exec chown root:root' <<<"$body" | head -1 | cut -d: -f1)
  [[ -n $s && -n $n && $s -lt $n ]] || return 1
  test "$(grep -B1 -E 'exec chown root:root|type f -exec chmod 644' <<<"$body" | grep -c keep_secured)" -eq 2
}
check "the deployer secures password files before the normaliser, which skips them" auth_before_normaliser

# Backup credentials never pass through a sed replacement or a command
# line, and are written as quoted option-file values ("#" would otherwise
# start a comment and "\" an escape).
printf '[mysql]\nuser=dba\npassword=dba_passwd\n\n[mysqldump]\nuser=dba\npassword=dba_passwd\n' \
  > "$TMP/mysqlbkup.cnf.sample"
write_mysqlbkup_credentials "$TMP/mysqlbkup.cnf.sample" 'demo_user' 'p&ss|w/o\rd$1'
check "mysqlbkup credentials: user replaced in both sections" \
  test "$(grep -c '^user="demo_user"$' "$TMP/mysqlbkup.cnf.sample")" -eq 2
check "mysqlbkup credentials: special characters written quoted and escaped" \
  test "$(grep -cxF 'password="p&ss|w/o\\rd$1"' "$TMP/mysqlbkup.cnf.sample")" -eq 2
check "mysqlbkup credentials: no placeholder remains" \
  bash -c '! grep -q "dba" "$1"' _ "$TMP/mysqlbkup.cnf.sample"
bkup_missing_fails() { ! write_mysqlbkup_credentials "$1" u p; }
check "mysqlbkup credentials: missing file is an error" \
  bkup_missing_fails "$TMP/no-such-sample"

# 1.22.40: the backup utility is downloaded from droplinxuser/mysqlbackup when
# MariaDB is installed; there is no embedded archive any more.  The fetch
# accepts only a complete tree whose script parses (MYSQLBACKUP_SOURCE_DIR
# exercises it offline), and a failed download never aborts the install.
mbk_tree() {  # mbk_tree DIR [file-to-drop] [broken]
  mkdir -p "$1"
  printf '#!/bin/bash\necho install\n' > "$1/install"
  printf '#!/bin/bash\nset -o pipefail\necho ok\n' > "$1/mysqlbkup.sh"
  printf '[mysql]\n' > "$1/mysqlbkup.cnf.sample"
  printf 'MAX_BACKUPS=5\n' > "$1/mysqlbkup.config.sample"
  if [[ -n ${2:-} ]]; then rm -f "$1/$2"; fi
  if [[ ${3:-} == broken ]]; then printf 'if then fi (\n' > "$1/mysqlbkup.sh"; fi
  return 0
}
mbk_fetch() { ( MYSQLBACKUP_SOURCE_DIR=$1; fetch_mysqlbackup >/dev/null 2>&1 && [[ $MYSQLBACKUP_SOURCE_DIR == "$1" ]] ); }
mbk_fetch_fails() { ! mbk_fetch "$1"; }
mbk_tree "$TMP/mbk-ok"
mbk_tree "$TMP/mbk-noinst" install
mbk_tree "$TMP/mbk-nosample" mysqlbkup.config.sample
mbk_tree "$TMP/mbk-broken" "" broken
check "mysqlbackup fetch: a complete local tree is accepted" mbk_fetch "$TMP/mbk-ok"
check "mysqlbackup fetch: a tree without the installer is refused" mbk_fetch_fails "$TMP/mbk-noinst"
check "mysqlbackup fetch: a tree without the config sample is refused" mbk_fetch_fails "$TMP/mbk-nosample"
check "mysqlbackup fetch: a mysqlbkup.sh that does not parse is refused" mbk_fetch_fails "$TMP/mbk-broken"
check "mysqlbackup fetch: a missing directory is refused" mbk_fetch_fails "$TMP/no-such-mbk"
mbk_fetch_src=$(sed -n '/^fetch_mysqlbackup()/,/^}/p' "$ALL_SRC")
check "mysqlbackup fetch: downloads the configured ref's archive" \
  grep -qF '${MYSQLBACKUP_REPO_URL}/archive/${MYSQLBACKUP_REPO_REF}.tar.gz' <<<"$mbk_fetch_src"
check "mysqlbackup fetch: HTTPS only, curl first, then wget, then git" \
  bash -c 'a=$(grep -n "curl -fsSL --proto .=https." <<<"$1" | cut -d: -f1); b=$(grep -n "wget -q --https-only" <<<"$1" | cut -d: -f1); c=$(grep -n "git clone --depth 1" <<<"$1" | cut -d: -f1); [[ -n $a && -n $b && -n $c && $a -lt $b && $b -lt $c ]]' _ "$mbk_fetch_src"
check "mysqlbackup defaults: droplinxuser/mysqlbackup, branch master" \
  bash -c 'grep -qF "MYSQLBACKUP_REPO_URL=\"\${MYSQLBACKUP_REPO_URL:-https://github.com/droplinxuser/mysqlbackup}\"" "$1" && grep -qF "MYSQLBACKUP_REPO_REF=\"\${MYSQLBACKUP_REPO_REF:-master}\"" "$1"' _ "$ROOT/setup.sh"
mbk_install_src=$(sed -n '/^install_mysqlbackup()/,/^}/p' "$ALL_SRC")
check "mysqlbackup install: uses the downloaded tree, no embedded payload" \
  bash -c 'grep -q "fetch_mysqlbackup" <<<"$1" && grep -qF "\$MYSQLBACKUP_SOURCE_DIR" <<<"$1" && ! grep -q "blob_mysqlbackup" <<<"$1"' _ "$mbk_install_src"
check "mysqlbackup install: a failed download returns before the installer runs" \
  bash -c 'r=$(grep -n "return 0" <<<"$1" | head -n1 | cut -d: -f1); i=$(grep -n "\./install" <<<"$1" | head -n1 | cut -d: -f1); [[ -n $r && -n $i && $r -lt $i ]]' _ "$mbk_install_src"
mbk_install_offline() {
  local out
  out=$( ensure_state() { :; }; apt_install() { :; }; dpkg-query() { return 0; }
         fetch_mysqlbackup() { return 1; }
         install_mysqlbackup u p 2>&1 ) || return 1
  grep -q "MariaDB backup utility NOT" <<<"$out"
}
check "mysqlbackup install: a failed download warns and does not abort" mbk_install_offline
check "mysqlbackup install: install_mariadb calls it" \
  grep -q '^  install_mysqlbackup "\$user" "\$pass"$' "$ALL_SRC"
# 1.22.40: a week of dumps (7) is the default; old defaults move to 7 and an
# operator's own count is kept.
check "mysqlbackup retention: MYSQLBKUP_KEEP is 7" test "$MYSQLBKUP_KEEP" -eq 7
check "mysqlbackup retention: a fresh install writes MYSQLBKUP_KEEP" \
  grep -qF 's/^MAX_BACKUPS=.*/MAX_BACKUPS=${MYSQLBKUP_KEEP}/" /etc/mysqlbkup.config' <<<"$mbk_install_src"
mbk_harden_src=$(sed -n '/^harden_system()/,/^}/p' "$ALL_SRC")
check "mysqlbackup retention: hardening no longer raises the count to 30" \
  bash -c '! grep -q "MAX_BACKUPS=30" <<<"$1"' _ "$mbk_harden_src"
mbk_keep_after() {  # mbk_keep_after VALUE -> MAX_BACKUPS after the hardening rule
  local cfgf="$TMP/mbk-keep.config" keep
  printf 'BACKUP_DIR=/x\nMAX_BACKUPS=%s\n' "$1" > "$cfgf"
  eval "$(sed -n '/^  for cfgf in \/etc\/mysqlbkup.config/,/^  done/p' "$ALL_SRC" \
           | sed '1s|.*|  for cfgf in "$cfgf"; do|')"
  grep '^MAX_BACKUPS=' "$cfgf" | cut -d= -f2
}
check "mysqlbackup retention: the old setup default 30 moves to 7" test "$(mbk_keep_after 30)" = 7
check "mysqlbackup retention: the upstream default 5 moves to 7" test "$(mbk_keep_after 5)" = 7
check "mysqlbackup retention: an operator's own count (14) is kept" test "$(mbk_keep_after 14)" = 14
check "mysqlbackup retention: 7 stays 7" test "$(mbk_keep_after 7)" = 7
# 1.22.40: --optimize refreshes an installed mysqlbkup.sh from the
# repository; credentials (/etc/mysqlbkup.cnf) and settings
# (/etc/mysqlbkup.config) are never written, and the installer never runs.
mbk_opt_src=$(sed -n '/^optimize_mysqlbackup()/,/^}/p' "$ALL_SRC")
check "mysqlbackup optimize: run_optimize calls it" \
  bash -c 'sed -n "/^run_optimize()/,/^}/p" "$1" | grep -q "^  optimize_mysqlbackup"' _ "$ALL_SRC"
check "mysqlbackup optimize: never writes the credentials or settings, never runs the installer" \
  bash -c '! grep -vE "^[[:space:]]*#" <<<"$1" | grep -qE "mysqlbkup\.(cnf|config)|\./install|write_mysqlbkup_credentials"' _ "$mbk_opt_src"
mbk_opt() {  # mbk_opt CASE -> runs optimize_mysqlbackup in a scratch layout
  local d="$TMP/mbk-opt-$1"
  rm -rf "$d"; mkdir -p "$d/bin" "$d/tools" "$d/prev"
  mbk_tree "$d/src"
  printf '#!/bin/bash\necho old\n' > "$d/bin/mysqlbkup.sh"
  case $1 in same) cp "$d/src/mysqlbkup.sh" "$d/bin/mysqlbkup.sh" ;; absent) rm -f "$d/bin/mysqlbkup.sh" ;; esac
  (
    opt_report() { :; }
    pgrep() { return 1; }
    if [[ $1 == busy ]]; then pgrep() { return 0; }; fi
    if [[ $1 == nofetch ]]; then fetch_mysqlbackup() { return 1; }; fi
    _MBK_BIN="$d/bin/mysqlbkup.sh" _MBK_TOOLS="$d/tools" _MBK_PREV_DIR="$d/prev" \
      MYSQLBACKUP_SOURCE_DIR="$d/src" optimize_mysqlbackup >/dev/null 2>&1
  )
}
mbk_opt_updates() {
  mbk_opt diff || return 1
  local d="$TMP/mbk-opt-diff"
  cmp -s "$d/src/mysqlbkup.sh" "$d/bin/mysqlbkup.sh" && [[ -x $d/bin/mysqlbkup.sh ]] \
    && grep -q '^echo old$' "$d/prev/setup-mysqlbkup.sh.prev" \
    && cmp -s "$d/src/mysqlbkup.sh" "$d/tools/mysqlbkup.sh" \
    && [[ ! -e $d/bin/mysqlbkup.sh.setup-new ]]
}
mbk_opt_same_untouched() {
  mbk_opt same || return 1
  [[ ! -e $TMP/mbk-opt-same/prev/setup-mysqlbkup.sh.prev ]]
}
mbk_opt_keeps_old() {  # CASE: the script stays the old one, nothing saved
  mbk_opt "$1" || return 1
  grep -q '^echo old$' "$TMP/mbk-opt-$1/bin/mysqlbkup.sh" && [[ ! -e $TMP/mbk-opt-$1/prev/setup-mysqlbkup.sh.prev ]]
}
mbk_opt_absent_noop() {
  mbk_opt absent || return 1
  [[ ! -e $TMP/mbk-opt-absent/bin/mysqlbkup.sh ]]
}
check "mysqlbackup optimize: a changed script is replaced, the old one saved" mbk_opt_updates
check "mysqlbackup optimize: an up-to-date script is not rewritten" mbk_opt_same_untouched
check "mysqlbackup optimize: a failed download keeps the installed script" mbk_opt_keeps_old nofetch
check "mysqlbackup optimize: a running dump defers the update" mbk_opt_keeps_old busy
check "mysqlbackup optimize: a host without the utility gets nothing" mbk_opt_absent_noop

# Third-party APT keys must be scoped to their repository, not globally
# trusted.  1.22 has no nginx or PHP repository at all: both are compiled.
elastic_repo_body=$(sed -n '/^configure_elastic_repo()/,/^}/p' "$ALL_SRC")
check "Elastic repository uses a signed-by keyring" \
  grep -qF 'signed-by=' <<<"$elastic_repo_body"
nodesource_repo_body=$(sed -n '/^configure_nodesource_repo()/,/^}/p' "$ALL_SRC")
check "NodeSource repository uses a Signed-By keyring" \
  grep -qF 'Signed-By: ' <<<"$nodesource_repo_body"
prep_repo_body=$(sed -n '/^prepare_repositories()/,/^}/p' "$ALL_SRC")
check "no nginx, Angie or Sury repository is configured (all compiled)" \
  bash -c '! grep -qiE "angie|sury|ondrej|configure_(nginx|php)_repo" <<<"$1"' _ "$prep_repo_body"

# Secrets must not be passed on a command line.
mariadb_body=$(sed -n '/^install_mariadb()/,/^}/p' "$ALL_SRC")
check "MariaDB account SQL is fed over stdin" \
  bash -c '! grep -qF "mariadb -e \"\$sql\"" <<<"$1"' _ "$mariadb_body"
wp_db_body=$(sed -n '/^harden_wordpress_db()/,/^}/p' "$ALL_SRC")
check "WordPress database password reaches the helper via the environment" \
  grep -qF 'WP_CFG_VALUE="$newpass"' <<<"$wp_db_body"

# The live TCP pool is always migrated.
php_body=$(sed -n '/^optimize_php_services()/,/^}/p' "$ALL_SRC")
check "optimize always calls the PHP socket migration" \
  grep -qF 'migrate_php_pool_to_socket "$ver" "$listen_path"' <<<"$php_body"
migrate_body=$(sed -n '/^migrate_php_pool_to_socket()/,/^}/p' "$ALL_SRC")
check "socket migration restarts PHP when reload cannot apply it" \
  grep -qF 'systemctl restart "php${ver}-fpm"' <<<"$migrate_body"

# Cron ownership job: it must leave the shared log tree, the backups and
# wp-config.php alone, and the strip must not touch unrelated operator entries.
check "safe cron chown excludes backups and log files" \
  cron_contains "$CRON_WWW_CHOWN" '/var/www/mysql_database'
check "safe cron chown excludes log files" \
  cron_contains "$CRON_WWW_CHOWN" '*.log'
check "safe cron chown uses -execdir, never -exec (parent-symlink race, 1.22.41)" \
  bash -c '[[ $1 == *" -execdir /usr/bin/chown -h "* && $1 != *" -exec /usr/bin/chown"* ]]' _ "$CRON_WWW_CHOWN"
check "safe cron chown only touches entries not already www-data" \
  cron_contains "$CRON_WWW_CHOWN" '! -user www-data -o ! -group www-data'
stripped_cron=$(printf '%s\n' \
  '1 2 * * * /etc/nginx/scripts/cloudflare.sh' \
  '2 2 * * * /bin/true' | cron_strip_legacy_jobs)
# /etc/nginx is the live tree.
check "an unmanaged /etc/nginx cloudflare cron line is kept" \
  cron_contains "$stripped_cron" '/etc/nginx/scripts/cloudflare.sh'
check "cron strip preserves unrelated entries" \
  cron_contains "$stripped_cron" '/bin/true'

# MariaDB logging must be part of both the installer block and the optimize
# drop-in, otherwise old hosts keep slow logging off forever.
check "MariaDB logging helper enables the slow log" \
  test "$(mariadb_logging_settings | grep -c '^slow_query_log = 1$')" -eq 1
check "MariaDB logging helper sets the central slow log" \
  test "$(mariadb_logging_settings | grep -c '^slow_query_log_file = /var/www/logs/mariadb/slow.log$')" -eq 1
check "MariaDB logging helper sets log_error" \
  test "$(mariadb_logging_settings | grep -c '^log_error = /var/www/logs/mariadb/error.log$')" -eq 1
# XenForo 2.3 does not retry MariaDB error 1020; snapshot isolation must stay
# off so REPEATABLE READ keeps MySQL's behaviour (MariaDB 11.6.2+ defaults it
# on, which produced xf_forum/xf_user write failures on a live board).
mariadb_base_body=$(sed -n '/^mariadb_write_base_block()/,/^}/p' "$ALL_SRC")
check "MariaDB base block writes snapshot isolation off" \
  grep -qx 'innodb_snapshot_isolation = 0' <<<"$mariadb_base_body"
no_slow_admin_alias() { ! mariadb_logging_settings | grep -q '^log_slow_admin_statements[[:space:]]*='; }
check "MariaDB logging helper omits the deprecated slow-admin alias" \
  no_slow_admin_alias

# The host's recorded pins must not reach the unit tests: STORAGE_CLASS= in
# /etc/default/setup-tuning on a provisioned host overrode every stubbed
# lsblk classification below.
check "source-only test mode does not read /etc/default/setup-tuning" \
  grep -qF 'if [[ ${SETUP_TEST_SOURCE_ONLY:-0} != 1 && -r /etc/default/setup-tuning ]]; then' "$ROOT/setup.sh"
check "a pin in the environment is cleared for the tests" \
  test -z "${SETUP_STORAGE_CLASS:-}${STORAGE_CLASS:-}"

# Disk classification must follow the device that actually backs /var/www.
findmnt() { printf '%s\n' "${FINDMNT_SRC:-/dev/null}"; }
lsblk() { printf '%s\n' "${LSBLK_OUT:-}"; }
# Real `lsblk -l` output: flat names, no tree glyphs.
LSBLK_OUT=$'nvme0n1p4 part\nnvme0n1   disk'
check "storage class follows the mounted NVMe parent" \
  test "$(storage_backing_class /var/www)" = nvme
LSBLK_OUT=$'sdzz1 part\nsdzz  disk'
check "storage class reports hdd for a spinning parent" \
  test "$(storage_backing_class /var/www)" = hdd
# md RAID: every member is classified, not only the last line of the tree.
LSBLK_OUT=$'md3       raid0\nnvme0n1p3 part\nnvme0n1   disk\nsdzz3     part\nsdzz      disk'
check "storage class sees every md member (NVMe listed first)" \
  test "$(storage_backing_class /var/www)" = nvme
check "storage_backing_class asks lsblk for list output" \
  grep -q 'lsblk -s -n -l -o NAME,TYPE' "$ROOT/lib/validate.sh"
unset -f findmnt lsblk

# Older releases wrote performance directives bare in 50-server.cnf, without
# the managed markers.  Once the 99- drop-in exists, all of them must leave
# 50-server.cnf while base settings remain.
cat > "$TMP/50-server.cnf" <<'EOF'
[mysqld]
max_connections = 1500
innodb_log_buffer_size = 2047M
innodb_log_file_size = 5120M
innodb_buffer_pool_size = 20480M
tmp_table_size = 256M
skip_name_resolve = 1
# BEGIN setup.sh managed mariadb
[mariadbd]
innodb_io_capacity = 3000
log_slow_admin_statements = 1
bind-address = 127.0.0.1
# END setup.sh managed mariadb
EOF
mariadb_strip_install_block 16351 1500 "$TMP/50-server.cnf" >/dev/null 2>&1
check "legacy bare max_connections is removed from 50-server" \
  bash -c "! grep -q '^max_connections[[:space:]]*=' '$TMP/50-server.cnf'"
check "legacy bare InnoDB sizes are removed from 50-server" \
  bash -c "! grep -qE '^(innodb_log_buffer_size|innodb_log_file_size|innodb_buffer_pool_size|innodb_io_capacity)[[:space:]]*=' '$TMP/50-server.cnf'"
check "legacy bare tmp_table_size is removed from 50-server" \
  bash -c "! grep -q '^tmp_table_size[[:space:]]*=' '$TMP/50-server.cnf'"
check "deprecated log_slow_admin_statements is removed from 50-server" \
  bash -c "! grep -q '^log_slow_admin_statements[[:space:]]*=' '$TMP/50-server.cnf'"
check "base MariaDB settings stay in 50-server" \
  grep -qx 'skip_name_resolve = 1' "$TMP/50-server.cnf"
check "managed base MariaDB settings stay in 50-server" \
  grep -qx 'bind-address = 127.0.0.1' "$TMP/50-server.cnf"
check "managed MariaDB markers are preserved" \
  grep -qx '# BEGIN setup.sh managed mariadb' "$TMP/50-server.cnf"
mariadb_hash=$(md5sum "$TMP/50-server.cnf" | awk '{print $1}')
mariadb_strip_install_block 16351 1500 "$TMP/50-server.cnf" >/dev/null 2>&1
check "MariaDB legacy-key cleanup is idempotent" \
  test "$mariadb_hash" = "$(md5sum "$TMP/50-server.cnf" | awk '{print $1}')"

# A managed JVM file (heap plus the fixed GC flags) is recognised; a richer
# operator file must be preserved (with a warning from write_es_jvm_options).
printf -- '-Xms4g\n-Xmx4g\n-XX:+UseG1GC\n-XX:MaxGCPauseMillis=200\n' > "$TMP/managed.options"
printf -- '-Xms4g\n-Xmx4g\n-XX:MaxDirectMemorySize=1g\n' > "$TMP/custom.options"
check "managed JVM options are detected" \
  es_jvm_options_is_managed "$TMP/managed.options"
not_managed() { ! es_jvm_options_is_managed "$1"; }
check "custom JVM options are not treated as managed" \
  not_managed "$TMP/custom.options"

# A --basic-only run must regenerate installed service entries even when the
# managed block is gone (for example after --purge basic).  Fake crontab and
# package checks keep the test off the real host state.
CRON_IN="$TMP/cron-in"
CRON_OUT="$TMP/cron-out"
fake_crontab() {
  if [[ ${1:-} == -l ]]; then
    cat "$CRON_IN" 2>/dev/null || true
  else
    cat "$1" > "$CRON_OUT"
  fi
}
: > "$CRON_IN"
(
  cron_nginx_configured() { return 0; }
  cron_mariadb_configured() { return 0; }
  crontab() { fake_crontab "$@"; }
  write_cron
) >/dev/null 2>&1
check "basic-only cron run restores installed service entries" \
  grep -q 'mysqlbkup' "$CRON_OUT"
check "basic-only cron run restores the log-safe chown" \
  grep -qF -- "$CRON_WWW_CHOWN" "$CRON_OUT"

# A service selected on the command line but not installed yet must not get a
# cron entry: install_basic calls write_cron before the installers run.  A
# failed or interrupted install would otherwise leave jobs pointing at
# missing binaries and log directories.
: > "$CRON_IN"
: > "$CRON_OUT"
(
  # Simulated command-line selection; write_cron must ignore it.
  # shellcheck disable=SC2034,SC2154
  ENABLED[nginx]=1
  # shellcheck disable=SC2034,SC2154
  ENABLED[mariadb]=1
  cron_nginx_configured() { return 1; }
  cron_mariadb_configured() { return 1; }
  crontab() { fake_crontab "$@"; }
  write_cron
) >/dev/null 2>&1
check "selected-but-uninstalled MariaDB gets no cron entry" \
  cron_not_contains "$(cat "$CRON_OUT")" 'mysqlbkup'
check "selected-but-uninstalled nginx gets no cron entry" \
  cron_not_contains "$(cat "$CRON_OUT")" '/etc/nginx/'

cat > "$CRON_IN" <<'EOF'
0 0 * * * /usr/bin/find /var/www -mindepth 1 -exec /usr/bin/chown -h www-data:www-data {} +
4 4 4 * * /usr/bin/mariadb-check -Aas
1 1 * * * /bin/true
EOF
(
  cron_nginx_configured() { return 0; }
  cron_mariadb_configured() { return 1; }
  crontab() { fake_crontab "$@"; }
  write_cron
) >/dev/null 2>&1
check "a bare chown job outside the block is removed" \
  cron_not_contains "$(cat "$CRON_OUT")" '-mindepth 1 -exec /usr/bin/chown'
# The managed web jobs name /etc/nginx once the compiled nginx is configured.
check "cron_web_etc: a configured compiled nginx serves /etc/nginx" \
  test "$( cron_nginx_configured() { return 0; }; cron_web_etc )" = /etc/nginx
cwe_none_fails() {
  local out rc=0
  out=$( cron_nginx_configured() { return 1; }; cron_web_etc ) || rc=$?
  [[ $rc -ne 0 && -z $out ]]
}
check "cron_web_etc: no configured web server prints nothing and fails" cwe_none_fails
check "cron_php_command: /usr/bin/php leaves the managed string unchanged" \
  test "$( php_cli_path() { printf /usr/bin/php; }; cron_php_command "$CRON_XF_JOBS" )" = "$CRON_XF_JOBS"
check "cron_php_command: a host with only /usr/local/bin/php gets that absolute path" \
  bash -c '[[ $0 == *"-- /usr/local/bin/php "* && $0 != *"/usr/bin/php "* ]]' \
  "$( php_cli_path() { printf /usr/local/bin/php; }; cron_php_command "$CRON_XF_JOBS" )"
check "a bare mariadb-check outside the block is removed" \
  cron_not_contains "$(cat "$CRON_OUT")" 'mariadb-check'
check "the bare chown is replaced by the safe managed line" \
  cron_contains "$(cat "$CRON_OUT")" "$CRON_WWW_CHOWN"
check "unrelated cron entry is preserved" \
  cron_contains "$(cat "$CRON_OUT")" '/bin/true'

# XenForo job runner: one managed entry while XF_JOB_CRON=1 and a root exists;
# a stale entry is dropped when the option is off or no root remains.
cat > "$CRON_IN" <<'EOF'
# BEGIN setup.sh managed cron
* * * * * /usr/bin/find /var/www -name stale-entry -exec php cmd.php xf:run-jobs \; >/dev/null 2>&1
# END setup.sh managed cron
EOF
(
  cron_nginx_configured() { return 1; }
  cron_mariadb_configured() { return 1; }
  app_find_xenforo_configs() { printf '%s\n' /var/www/xf.example/public/src/config.php; }
  php_cli_path() { printf '/usr/bin/php'; }
  XF_JOB_CRON=1
  crontab() { fake_crontab "$@"; }
  write_cron
) >/dev/null 2>&1
check "XenForo root gets the managed xf:run-jobs entry every minute" \
  cron_contains "$(cat "$CRON_OUT")" "* * * * * ${CRON_XF_JOBS}"
check "managed XF cron redirects the whole loop, not just true" \
  cron_contains "$(cat "$CRON_OUT")" "${CRON_XF_JOBS} >/dev/null 2>&1 || true"
check "stale xf:run-jobs entry is replaced, not duplicated" \
  test "$(grep -c 'xf:run-jobs' "$CRON_OUT")" = 1
(
  cron_nginx_configured() { return 1; }
  cron_mariadb_configured() { return 1; }
  app_find_xenforo_configs() { printf '%s\n' /var/www/xf.example/public/src/config.php; }
  php_cli_path() { printf '/usr/bin/php'; }
  XF_JOB_CRON=0
  crontab() { fake_crontab "$@"; }
  write_cron
) >/dev/null 2>&1
check "XF_JOB_CRON=0 drops the xf:run-jobs entry" \
  cron_not_contains "$(cat "$CRON_OUT")" 'xf:run-jobs'
(
  cron_nginx_configured() { return 1; }
  cron_mariadb_configured() { return 1; }
  app_find_xenforo_configs() { :; }
  XF_JOB_CRON=1
  crontab() { fake_crontab "$@"; }
  write_cron
) >/dev/null 2>&1
check "no XenForo root, no xf:run-jobs entry" \
  cron_not_contains "$(cat "$CRON_OUT")" 'xf:run-jobs'
check "CRON_XF_JOBS runs the queue as www-data with a per-run time limit" \
  bash -c '[[ $0 == *"runuser -u www-data -- /usr/bin/php"*"xf:run-jobs --max-execution-time=50"* ]]' "$CRON_XF_JOBS"
check "CRON_XF_JOBS contains no percent sign (crontab newline)" \
  bash -c '[[ $0 != *%* ]]' "$CRON_XF_JOBS"
check "CRON_XF_JOBS skips database dumps, backups and .old copies" \
  bash -c '[[ $0 == *mysql_database* && $0 == *backup* && $0 == *.old* ]]' "$CRON_XF_JOBS"
check "managed WordPress cron redirects the whole loop" \
  grep -qF 'cron_php_command "$CRON_WP_CRON") >/dev/null 2>&1 || true' "$ALL_SRC"
check "managed XF cron redirects the whole loop (source)" \
  grep -qF 'cron_php_command "$CRON_XF_JOBS") >/dev/null 2>&1 || true' "$ALL_SRC"
check "CRON_XF_JOBS no longer ends with its own || true" \
  bash -c '[[ $0 != *"done || true" ]]' "$CRON_XF_JOBS"

cat > "$CRON_IN" <<'EOF'
# BEGIN setup.sh managed cron
0 0 * * * /etc/nginx/scripts/cloudflare.sh
3 3 * * * /usr/local/bin/mysqlbkup.sh
# END setup.sh managed cron
EOF
(
  cron_nginx_configured() { return 1; }
  cron_mariadb_configured() { return 0; }
  crontab() { fake_crontab "$@"; }
  write_cron
) >/dev/null 2>&1
check "stale nginx cron entry is dropped" \
  cron_not_contains "$(cat "$CRON_OUT")" '/etc/nginx/'
check "MariaDB cron entry is kept" \
  cron_contains "$(cat "$CRON_OUT")" 'mysqlbkup'

# A second run with the same installed services must not reinstall an
# unchanged crontab (every reinstall rewrites the vixie header timestamp,
# which showed up as a changed file in every --optimize parity snapshot).
cp "$CRON_OUT" "$CRON_IN"
: > "$CRON_OUT"
(
  cron_nginx_configured() { return 1; }
  cron_mariadb_configured() { return 0; }
  crontab() { fake_crontab "$@"; }
  write_cron
) >/dev/null 2>&1
check "unchanged managed crontab is not reinstalled" \
  test ! -s "$CRON_OUT"

# A host with no root crontab at all is the common fresh-install case.  The
# optimize cron step must not read an unset `backup` under `set -u`; that
# aborted --optimize before any service was tuned.
: > "$CRON_IN"
empty_cron_repair_ok() {
  (
    cron_nginx_configured() { return 0; }
    cron_mariadb_configured() { return 1; }
    crontab() { fake_crontab "$@"; }
    optimize_cron
  ) >/dev/null 2>&1
}
check "optimize cron step handles an empty crontab" empty_cron_repair_ok
check "empty-crontab run still writes the managed block" \
  grep -qF "$CRON_BEGIN" "$CRON_OUT"

# Network profile selection (BBR can regress some proxy hosts).
check "network profile honours SETUP_TCP_CC/SETUP_QDISC" \
  test "$(SETUP_TCP_CC=cubic SETUP_QDISC=fq_codel bash -c 'source "$1"; printf "%s/%s" "$TCP_CC" "$QDISC"' _ "$ROOT/setup.sh")" = "cubic/fq_codel"
check "network profile falls back for unsafe values" \
  test "$(SETUP_TCP_CC='x;y' SETUP_QDISC='a/b' bash -c 'source "$1"; printf "%s/%s" "$TCP_CC" "$QDISC"' _ "$ROOT/setup.sh")" = "bbr/fq"

# MariaDB config diff: only the online-capable lines may be applied online.
cat > "$TMP/cnf-a" <<'EOF'
[mysqld]
innodb_buffer_pool_size = 1000M
max_connections = 500
innodb_flush_method = fsync
EOF
cat > "$TMP/cnf-b" <<'EOF'
[mysqld]
innodb_buffer_pool_size = 2000M
max_connections = 500
innodb_flush_method = fsync
EOF
cat > "$TMP/cnf-c" <<'EOF'
[mysqld]
innodb_buffer_pool_size = 2000M
max_connections = 600
innodb_flush_method = fsync
EOF
cat > "$TMP/cnf-d" <<'EOF'
[mysqld]
innodb_buffer_pool_size = 1000M
max_connections = 500
innodb_flush_method = O_DIRECT
EOF
check "cnf_only_pool_changed accepts a pool-only change" \
  cnf_only_pool_changed "$TMP/cnf-a" "$TMP/cnf-b"
check "cnf_only_pool_changed accepts max_connections (dynamic)" \
  cnf_only_pool_changed "$TMP/cnf-a" "$TMP/cnf-c"
cnf_other_changed() { ! cnf_only_pool_changed "$1" "$2"; }
check "cnf_only_pool_changed rejects a startup-only setting" \
  cnf_other_changed "$TMP/cnf-a" "$TMP/cnf-d"
# The open-file trio moves together with max_connections above 250: the two
# dynamic keys apply online, innodb_open_files waits for the next start.
printf '[mysqld]\nmax_connections = 370\ntable_open_cache = 5920\ntable_definition_cache = 5920\ninnodb_open_files = 5920\ninnodb_flush_method = fsync\n' > "$TMP/cnf-open-a"
printf '[mysqld]\nmax_connections = 690\ntable_open_cache = 11040\ntable_definition_cache = 11040\ninnodb_open_files = 11040\ninnodb_flush_method = fsync\n' > "$TMP/cnf-open-b"
check "a max_connections change with the open-file trio stays online" \
  cnf_only_pool_changed "$TMP/cnf-open-a" "$TMP/cnf-open-b"
# MemTotal moved by a few MB (kernel update, crashkernel): the RAM-derived
# read-only buffers change by 1 MB and must not restart the database.
printf '[mysqld]\ninnodb_log_buffer_size = 31M\naria_pagecache_buffer_size = 62M\ninnodb_flush_method = fsync\n' > "$TMP/cnf-ram-a"
printf '[mysqld]\ninnodb_log_buffer_size = 30M\naria_pagecache_buffer_size = 61M\ninnodb_flush_method = fsync\n' > "$TMP/cnf-ram-b"
check "a MemTotal jitter in the log/aria buffers waits for the next start (no restart)" \
  cnf_only_pool_changed "$TMP/cnf-ram-a" "$TMP/cnf-ram-b"
check "table_definition_cache is applied online and read back" \
  grep -qw table_definition_cache <<<"${MARIADB_ONLINE_ORDER[*]}"
check "nginx-only cache budget uses 50% RAM" \
  test "$(tune_cache_total_mb 7747 59000 50 10)" = 3840
check "nginx+PHP cache budget uses 30% RAM" \
  test "$(tune_cache_total_mb 7747 59000 30 5)" = 2304

# The shared helper must produce the same number the real tuner uses.
OPT_DETECTED=(nginx)
check "nginx-only cache budget uses 50% RAM" \
  test "$(nginx_cache_budget_mb 3815 57000)" = 1792
OPT_DETECTED=(nginx php:8.5)
check "nginx+PHP cache budget uses 30% RAM" \
  test "$(nginx_cache_budget_mb 3815 57000)" = 1024
OPT_DETECTED=(nginx php:8.5 mariadb valkey elastic)
check "full-stack cache budget uses 25% RAM" \
  test "$(nginx_cache_budget_mb 3815 57000)" = 768
OPT_DETECTED=()
check "no detected services uses the shared 25% default" \
  test "$(nginx_cache_budget_mb 3815 57000)" = 768

# ---------------------------------------------------------------------------
# PHP-FPM pool log paths
# ---------------------------------------------------------------------------
ensure_fpm_log_path "$TMP/fpm/logs/www-slow.log" www-data www-data
check "ensure_fpm_log_path creates the missing parent directory" \
  test -d "$TMP/fpm/logs"
check "ensure_fpm_log_path creates the slowlog file" \
  test -f "$TMP/fpm/logs/www-slow.log"
ensure_fpm_log_path "$TMP/fpm/logs/\$pool.access.log" www-data www-data
check "ensure_fpm_log_path does not create a literal runtime-variable file" \
  test ! -e "$TMP/fpm/logs/\$pool.access.log"

# ---------------------------------------------------------------------------
# PHP-FPM TCP -> socket migration preconditions
# ---------------------------------------------------------------------------
mkdir -p "$TMP/socket-ok/conf.d" "$TMP/socket-direct/conf.d" "$TMP/socket-off/conf.d"
printf 'fastcgi_pass local_php;\n' > "$TMP/socket-ok/conf.d/site.conf"
printf 'server 127.0.0.1:9000;\n' > "$TMP/socket-ok/nginx.conf"
check "socket migration allowed for the local_php upstream" \
  nginx_uses_local_php_upstream "$TMP/socket-ok"
printf 'fastcgi_pass 127.0.0.1:9000;\n' > "$TMP/socket-direct/conf.d/site.conf"
printf 'fastcgi_pass local_php;\n' > "$TMP/socket-direct/conf.d/other.conf"
socket_migration_refused() { ! nginx_uses_local_php_upstream "$1"; }
check "socket migration refused for a direct fastcgi_pass" \
  socket_migration_refused "$TMP/socket-direct"
printf 'fastcgi_pass local_php;\nfastcgi_next_upstream off;\n' > "$TMP/socket-off/conf.d/site.conf"
check "socket migration refused when next_upstream is off" \
  socket_migration_refused "$TMP/socket-off"

ssh_ports_ok() {
  local p n=0
  while IFS= read -r p; do
    [[ $p =~ ^[0-9]+$ ]] || return 1
    n=$((n + 1))
  done < <(sshd_listen_ports)
  (( n > 0 ))
}
check "sshd port discovery always returns at least one numeric port" ssh_ports_ok
# --- audit 1.21.58: os-purge
# The widened ephemeral range (1024-65535) must not hand a service port to an
# outbound connection before the service rebinds it.  The Anubis metrics port
# (8240) is no longer reserved: Anubis support was removed in 1.21.62.
check "ip_local_reserved_ports covers the service ports" \
  bash -c 'sed -n "/^configure_sysctl()/,/^}/p" "$1" | grep -E "^[[:space:]]*reserved_ports=" | grep -qF "3306 6379 9000 9200 9300"' _ "$ROOT/lib/os.sh"
check "ip_local_reserved_ports no longer reserves the Anubis metrics port" \
  bash -c 'sed -n "/^configure_sysctl()/,/^}/p" "$1" | grep -E "^[[:space:]]*reserved_ports=" | grep -q "8240" && exit 1; exit 0' _ "$ROOT/lib/os.sh"

# SSH must be rate-limited by UFW, and an older plain ALLOW rule must be
# removed so it cannot shadow the LIMIT rule.
ufw_body=$(sed -n '/^configure_ufw()/,/^}/p' "$ALL_SRC")
check "UFW inserts a rate-limited SSH rule" \
  grep -q 'insert 1 limit' <<<"$ufw_body"
check "UFW removes a plain SSH allow rule" \
  grep -q 'delete allow' <<<"$ufw_body"

# The probe must agree with sysfs; a VM that only offers powersave/schedutil
# must not make --optimize claim it set the performance governor.  Fixture
# trees, not the live /sys: a CI VM without cpufreq only ever ran the "no
# interface" branch and a bare-metal host only the "found" one.
gov=$TMP/cpufreq
mkdir -p "$gov/perf" "$gov/noperf"
echo "performance powersave" > "$gov/perf/scaling_available_governors"
echo "powersave schedutil" > "$gov/noperf/scaling_available_governors"
gov_probe() { SETUP_SYS_CPUFREQ=$1 cpu_performance_governor_available; }
check "CPU governor probe finds the performance governor" gov_probe "$gov/perf"
check "CPU governor probe ignores an unavailable performance governor" \
  not gov_probe "$gov/noperf"
check "CPU governor probe reports no cpufreq interface" not gov_probe "$gov/missing"

# /etc/hosts: the 127.0.1.1 line is replaced where it stands, so --basic
# followed by --purge basic gives back the provider's file byte for byte (the
# old delete-and-append moved it to the end; found on the OVH audit host).
hf=$TMP/hosts
printf '127.0.0.1\tlocalhost\n127.0.1.1\torig orig\n\n::1\tip6-localhost\n' > "$hf"
cp "$hf" "$TMP/hosts.orig"
hosts_set_loopback_line "$hf" "$(printf '127.0.1.1\tnew-host')"
check "hosts: the 127.0.1.1 line is replaced in place" \
  test "$(sed -n 2p "$hf")" = "$(printf '127.0.1.1\tnew-host')"
hosts_set_loopback_line "$hf" "$(printf '127.0.1.1\torig orig')"
check "hosts: setting the original line back restores the file byte for byte" \
  cmp -s "$hf" "$TMP/hosts.orig"
printf '127.0.0.1\tlocalhost\n' > "$hf"
hosts_set_loopback_line "$hf" "$(printf '127.0.1.1\tnew-host')"
check "hosts: a file without the line gets it appended" \
  test "$(tail -n 1 "$hf")" = "$(printf '127.0.1.1\tnew-host')"
printf '127.0.1.1\ta\n127.0.0.1\tlocalhost\n 127.0.1.1\tb\n' > "$hf"
hosts_set_loopback_line "$hf" "$(printf '127.0.1.1\tc')"
check "hosts: duplicate 127.0.1.1 lines collapse into the first position" \
  test "$(cat "$hf")" = "$(printf '127.0.1.1\tc\n127.0.0.1\tlocalhost')"
hosts_set_loopback_line "$hf" ""
check "hosts: an empty line removes the entry (the original had none)" \
  not grep -q '127\.0\.1\.1' "$hf"

# cloud-init (manage_etc_hosts from the provider's vendor-data) re-renders
# /etc/hosts at every boot from its own hostname: --basic pins ours in a
# cloud.cfg.d drop-in, and --optimize repairs hosts renamed before 1.22.4
# (found on a provider bare-metal EPYC host, 1.22.4).
ci_case() { # case -> prints the drop-in, the hosts file and the info lines
  local d=$TMP/ci-$1
  rm -rf "$d"; mkdir -p "$d/cloud.cfg.d"
  printf '127.0.1.1\tprovider-name provider-name\n127.0.0.1\tlocalhost\n' > "$d/hosts"
  (
    # STATE_DIR is the suite's (readonly); the marker is removed again below.
    SETUP_HOSTS_FILE=$d/hosts SETUP_CLOUD_HOSTNAME_CFG=$d/cloud.cfg.d/99-setup-hostname.cfg
    mkdir -p "$STATE_DIR"; rm -f "$STATE_DIR/applied-hostname"
    info() { printf 'INFO %s\n' "$*"; }
    hostnamectl() { printf 'web1\n'; }
    case $1 in
      pin) cloud_init_pin_hostname web1 ;;
      repair) printf 'web1\n' > "$STATE_DIR/applied-hostname"; repair_cloud_init_hostname ;;
      renamed) printf 'old1\n' > "$STATE_DIR/applied-hostname"; repair_cloud_init_hostname ;;
      nocloud) rm -rf "$d/cloud.cfg.d"; printf 'web1\n' > "$STATE_DIR/applied-hostname"; repair_cloud_init_hostname ;;
      again) printf 'web1\n' > "$STATE_DIR/applied-hostname"; repair_cloud_init_hostname >/dev/null; repair_cloud_init_hostname ;;
      fqdn) printf '127.0.1.1\tweb1.example.com web1\n127.0.0.1\tlocalhost\n' > "$d/hosts"; : > "$SETUP_CLOUD_HOSTNAME_CFG"
            printf 'web1\n' > "$STATE_DIR/applied-hostname"; repair_cloud_init_hostname ;;
    esac
    printf '== cfg\n'; cat "$SETUP_CLOUD_HOSTNAME_CFG" 2>/dev/null || printf 'none\n'
    printf '== hosts\n'; cat "$d/hosts"
    rm -f "$STATE_DIR/applied-hostname"
  )
}
out=$(ci_case pin)
check "cloud-init: --basic writes hostname and fqdn into the drop-in" \
  bash -c '[[ $1 == *"hostname: web1"* && $1 == *"fqdn: web1"* ]]' _ "$out"
out=$(ci_case repair)
check "cloud-init: --optimize pins the name --basic applied and fixes the reverted 127.0.1.1 line" \
  bash -c '[[ $1 == *"hostname: web1"* && $1 == *"$(printf "127.0.1.1\tweb1")"* && $1 != *provider-name* ]]' _ "$out"
out=$(ci_case renamed)
check "cloud-init: a host renamed since --basic is left alone" \
  bash -c '[[ $(sed -n "/^== cfg\$/{n;p;}" <<<"$1") == none && $1 == *provider-name* ]]' _ "$out"
out=$(ci_case nocloud)
check "cloud-init: no cloud.cfg.d (no cloud-init) writes no drop-in" \
  bash -c '[[ $(sed -n "/^== cfg\$/{n;p;}" <<<"$1") == none ]]' _ "$out"
out=$(ci_case again)
check "cloud-init: a second --optimize changes nothing and reports nothing" \
  bash -c '[[ $1 != *INFO* ]]' _ "$out"
out=$(ci_case fqdn)
check "cloud-init: a 127.0.1.1 line that lists the FQDN first is left alone" \
  bash -c '[[ $1 != *INFO* && $1 == *"$(printf "127.0.1.1\tweb1.example.com web1")"* ]]' _ "$out"
check "cloud-init: --purge basic removes the drop-in" \
  grep -qF 'rm -f "$SETUP_CLOUD_HOSTNAME_CFG"' "$ROOT/lib/purge.sh"
check "--optimize runs the cloud-init hostname repair with the OS tuners" \
  bash -c 'sed -n "/^run_os_tuning()/,/^}/p" "$1" | grep -q repair_cloud_init_hostname' _ "$ROOT/lib/restart.sh"
check "CPU governor: the original energy_performance_preference is recorded and restored" \
  bash -c 'grep -q "original-epp" "$1" && grep -q "original-epp" "$2"' _ "$ROOT/lib/os.sh" "$ROOT/lib/purge.sh"

# --purge php/nginx/valkey: the apt pin that holds the packaged builds back is
# narrowed, never rewritten from scratch, and goes when nothing is left.  The
# '*' patterns must not expand against file names in the current directory.
pin_case() {
  local d=$TMP/pin-$1
  mkdir -p "$d"
  printf '# managed by setup.sh\nPackage: %s\nPin: release *\nPin-Priority: -1\n' "$2" > "$d/pin"
  ( cd "$d" && : > php-x && : > nginx-y
    PURGE_APT_PIN=$d/pin
    info() { :; }
    purge_apt_pin_remove "$3" )
  if [[ -f $d/pin ]]; then sed -n 's/^Package: //p' "$d/pin"; else printf 'GONE'; fi
}
check "purge pin: nginx patterns go, the PHP families stay as written" \
  test "$(pin_case a 'nginx nginx-* php[0-9]* php-* valkey-server' 'nginx nginx-* libnginx-mod-* angie angie-*')" = 'php[0-9]* php-* valkey-server'
check "purge pin: the header and Pin lines are kept" \
  bash -c 'grep -qx "# managed by setup.sh" "$1" && grep -qx "Pin-Priority: -1" "$1"' _ "$TMP/pin-a/pin"
check "purge pin: the file is removed when no pattern is left" \
  test "$(pin_case b 'valkey-server valkey-tools' 'valkey-server valkey-tools')" = GONE
check "purge pin: the older bare php* pattern is dropped with the PHP families" \
  test "$(pin_case c 'php* nginx' 'php* php[0-9]* php-* libapache2-mod-php*')" = nginx
pp_body=$(sed -n '/^purge_php() {/,/^}/p' "$ALL_SRC")
check "--purge php keeps the pin while another compiled php-fpm is left (ver=)" \
  bash -c 'c=$(grep -n "compgen -G" <<<"$1" | head -1 | cut -d: -f1); p=$(grep -n "purge_apt_pin_remove" <<<"$1" | head -1 | cut -d: -f1); [[ -n $c && -n $p && $c -lt $p ]]' _ "$pp_body"
check "--purge php runs php_build_purge and never apt-get purges PHP packages" \
  bash -c 'grep -qF "php_build_purge \"\$ver\"" <<<"$1" && ! grep -qE "apt-get (purge|remove)|apt_purge" <<<"$1"' _ "$pp_body"
check "--purge php releases the shared build units with the last build" \
  grep -qF 'setup_build_remove_shared_units_if_last php' <<<"$pp_body"

# Web-root hygiene: one walk of the tree (a 7.7M-file XenForo host spent
# ~95 s in five separate walks plus a WordPress-only malware scan).
hw=$TMP/hygiene; mkdir -p "$hw/site/public/data" "$hw/site/mysql_database" "$hw/opendir"
mkdir -p "$hw/sticky"; chmod 1777 "$hw/sticky"
hw_foreign=0
if (( EUID == 0 )) && id -u nobody >/dev/null 2>&1; then
  mkdir -p "$hw/site/public/internal_data"; chmod 777 "$hw/site/public/internal_data"
  chown nobody "$hw/site/public/internal_data"; hw_foreign=1
fi
: > "$hw/site/public/ww.txt"; chmod 666 "$hw/site/public/ww.txt"; chmod 777 "$hw/opendir"
truncate -s 101M "$hw/site/public/dump.sql"
truncate -s 101M "$hw/site/public/data/ww-backup.zip"; chmod 666 "$hw/site/public/data/ww-backup.zip"
truncate -s 101M "$hw/site/mysql_database/db.sql"
hw_run() {
  (
    SETUP_WWW_ROOT=$hw
    HARDEN_WWW_USER=$(id -un)
    # Never the host's /etc/nginx: on a machine with nginx installed the
    # served-root filter turned the WARNINGs below into notes.
    HARDEN_NGINX_DIR=${HARDEN_NGINX_DIR:-$hw/no-nginx}
    : > "$TMP/hygiene.calls"; : > "$TMP/hygiene.report"
    find() { printf 'x' >> "$TMP/hygiene.calls"; command find "$@"; }
    harden_note() { printf 'NOTE %s\n' "$*" >> "$TMP/hygiene.report"; }
    harden_warn() { printf 'WARN %s\n' "$*" >> "$TMP/hygiene.report"; }
    harden_wordpress_files
  ) >/dev/null 2>&1
}
hw_run
check "hygiene walks the web root once (plus the depth-limited plugin check)" \
  test "$(wc -c < "$TMP/hygiene.calls")" -eq 2
check "hygiene fixes world-writable files and directories" \
  bash -c '! find "$1" -perm -0002 ! -perm -1000 ! -user nobody \( -type f -o -type d \) | grep -q .' _ "$hw"
check "hygiene counts every world-writable entry (file, dir, archive)" \
  grep -q 'NOTE .*world-writable entries fixed: 3' "$TMP/hygiene.report"
check "hygiene leaves sticky directories (1777) alone" \
  test "$(stat -c %a "$hw/sticky")" = 1777
if (( hw_foreign )); then
  check "hygiene keeps o+w on a directory the pool user does not own (data/ for a deploy user)" \
    test "$(stat -c %a "$hw/site/public/internal_data")" = 777
  check "hygiene reports world-writable entries it leaves" \
    grep -q 'NOTE .*not owned by .*: 1 under' "$TMP/hygiene.report"
fi
check "hygiene reports large archives, including a world-writable one" \
  bash -c 'grep -q "WARN .*public/dump.sql" "$1" && grep -q "WARN .*ww-backup.zip" "$1"' _ "$TMP/hygiene.report"
check "hygiene keeps mysql_database out of the archive report" \
  not grep -q 'mysql_database/db.sql' "$TMP/hygiene.report"
# With an nginx configuration only archives below a served root/alias are
# web-accessible (Pingvin's pingvin_data/uploads/shares/*/archive.zip was a
# false WARNING on a live host).
mkdir -p "$hw/nginx/conf.d" "$hw/app_data/shares/a1"
truncate -s 101M "$hw/app_data/shares/a1/archive.zip"
printf 'server {\n  root %s/site/public;\n  location /x/ { alias %s/static/; }\n  # root %s/app_data;\n}\n' "$hw" "$hw" "$hw" > "$hw/nginx/conf.d/site.conf"
hw_run_nginx() { HARDEN_NGINX_DIR=$hw/nginx hw_run; }
hw_run_nginx
check "hygiene: served roots come from root and alias, comments ignored" \
  test "$(HARDEN_NGINX_DIR=$hw/nginx harden_served_roots | paste -sd' ' -)" = "$hw/site/public $hw/static"
check "hygiene: an archive below a served root is still a WARNING" \
  grep -q "WARN .*$hw/site/public/dump.sql" "$TMP/hygiene.report"
check "hygiene: an archive outside every served root is a note, not a WARNING" \
  bash -c '! grep -q "WARN .*app_data" "$1" && grep -q "NOTE .*outside every served root (not web-accessible): 1" "$1"' _ "$TMP/hygiene.report"
check "hygiene: the served-root filter adds no tree walk" \
  test "$(wc -c < "$TMP/hygiene.calls")" -eq 2

# The webshell signatures are WordPress dropper families: no WordPress, no
# walk; with WordPress, only its roots (never a XenForo tree beside it).
mw=$TMP/mal; mkdir -p "$mw/wp/public/wp-content/plugins/seo-tools-0a1b2c3d4e" "$mw/xf/public/data"
: > "$mw/wp/public/wp-config.php"; : > "$mw/wp/public/wp-vcd.php"; : > "$mw/xf/public/data/wp-vcd.php"
mw_run() { # configs... -> report
  (
    SETUP_WWW_ROOT=$mw SETUP_PURGE_MALWARE=1
    local -a cfgs=("$@")
    app_find_wordpress_configs() { printf '%s\n' "${cfgs[@]}"; }
    harden_note() { printf 'NOTE %s\n' "$*"; }
    harden_warn() { printf 'WARN %s\n' "$*"; }
    scan_wordpress_malware
  ) 2>/dev/null
}
check "malware scan is skipped on a host without WordPress" \
  bash -c 'grep -q "malware scan: skipped (no WordPress install" <<<"$1"' _ "$(mw_run)"
check "malware scan without WordPress leaves every file alone" \
  bash -c 'test -f "$1/wp/public/wp-vcd.php" && test -f "$1/xf/public/data/wp-vcd.php"' _ "$mw"
mw_report=$(mw_run "$mw/wp/public/wp-config.php")
check "malware scan removes the dropper and the hex-suffixed plugin inside the WordPress root" \
  bash -c 'test ! -e "$1/wp/public/wp-vcd.php" && test ! -e "$1/wp/public/wp-content/plugins/seo-tools-0a1b2c3d4e" && grep -q "deleted 2" <<<"$2"' _ "$mw" "$mw_report"
check "malware scan never touches a same-named file outside the WordPress roots" \
  test -f "$mw/xf/public/data/wp-vcd.php"

# Foreign sysctl sources (Ubuntu 24.04 keeps 10-*.conf in /etc/sysctl.d): the
# run log lists only keys whose value differs from the profile this run
# wrote.  The old warning ran before the profile was written and listed
# equal keys too, so it fired on every --optimize of a 24.04 host.
fs=$TMP/foreign-sysctl; mkdir -p "$fs"
printf 'kernel.sysrq = 176\nkernel.kptr_restrict = 1\n' > "$fs/10-mixed.conf"
printf 'kernel.yama.ptrace_scope = 1\n' > "$fs/10-same.conf"
fs_run() {
  (
    tuning_managed_keys() { printf '%s\n' kernel.sysrq kernel.kptr_restrict kernel.yama.ptrace_scope; }
    tuning_ours_value() { case $1 in kernel.sysrq) printf 0 ;; *) printf 1 ;; esac; }
    SETUP_SYSCTL_SCAN_DIRS=$fs tuning_override_sources "$@"
  )
}
check "foreign sysctl report: conflicts mode lists only the differing key" \
  test "$(fs_run conflicts)" = "$fs/10-mixed.conf: kernel.sysrq(file=176 ours=0)"
check "foreign sysctl report: the full listing still shows equal keys" \
  test "$(fs_run | grep -c same)" -eq 2
check "foreign sysctl report runs after the profile is written" \
  bash -c 'grep -A1 "^  run_os_tuning$" "$1" | grep -qx "  report_foreign_sysctl_sources"' _ "$ROOT/lib/restart.sh"
check "the profile reset no longer warns about foreign sysctl sources" \
  not grep -q 'Still-defined foreign sysctl sources' "$ROOT/lib/overrides.sh"
# The dry run previews against the template it would install, not the
# current /etc/sysctl.conf (live host: rp_filter previewed as ours=1).
printf 'net.ipv4.conf.all.rp_filter = 2\n' > "$fs/profile.conf"
check "dry-run preview reads ours from the profile it would write" \
  test "$(TUNING_OURS_PROFILE=$fs/profile.conf tuning_ours_value net.ipv4.conf.all.rp_filter)" = 2
check "the shipped profile sets rp_filter 2 (Ubuntu's own value)" \
  test "$(sysctl_file_value "$ROOT/configs/system/sysctl.conf" net.ipv4.conf.all.rp_filter)" = 2

# Superseded legacy zz-setup-*_conf files (live host: zz-setup-wordpress-
# cache_conf redefined keys_zone=fastcgicache and map $nocacheuri).
ls_t=$TMP/legacy-zz; mkdir -p "$ls_t/http.d"
printf 'http {\n  include http.d/*.conf;\n}\n' > "$ls_t/nginx.conf"
printf 'map $request_uri $nocacheuri {\n  default 0;\n}\nfastcgi_cache_path /home/c levels=1:2 keys_zone=fastcgicache:512m max_size=1G;\n' > "$ls_t/http.d/fastcgi_cache.conf"
printf 'map $request_uri $nocacheuri {\n  default 0;\n}\n\nfastcgi_cache_path /home/c levels=1:2 keys_zone=fastcgicache:512m max_size=2G;\n' > "$ls_t/http.d/zz-setup-wordpress-cache_conf"
printf 'fastcgi_cache_path /home/o levels=1:2 keys_zone=onlyhere:16m;\n' > "$ls_t/http.d/zz-setup-unique_conf"
printf 'fastcgi_cache_path /home/c levels=1:2 keys_zone=fastcgicache:16m;\n' > "$ls_t/http.d/operator_conf"
( tune_reset_changes; tune_retire_superseded_setup_files "$ls_t" ) >/dev/null 2>&1
check "legacy zz-setup file whose zones/maps are all loaded elsewhere is retired" \
  test ! -e "$ls_t/http.d/zz-setup-wordpress-cache_conf"
check "legacy zz-setup file with a zone nothing else defines is kept" test -f "$ls_t/http.d/zz-setup-unique_conf"
check "an inactive file without the zz-setup- prefix (operator's) is kept" test -f "$ls_t/http.d/operator_conf"
check "loaded files are never touched by the legacy retirement" test -f "$ls_t/http.d/fastcgi_cache.conf"
legacy_before_test() {
  sed -n '/^deploy_nginx_tree()/,/^}/p' "$ROOT/lib/web.sh" \
    | grep -nE 'tune_retire_superseded_setup_files|nginx_test_tree ' | head -n 1 \
    | grep -q tune_retire_superseded_setup_files
}
check "the sync retires superseded legacy files before its first nginx -t" legacy_before_test

# Elasticsearch exposure through UFW (live host: network.host = public IP,
# X-Pack off, UFW admitting only the forum server).  The warning fired twice
# on that correctly firewalled host.
ufw_sample_restricted=$'Status: active\nLogging: on (low)\nDefault: deny (incoming), allow (outgoing), disabled (routed)\nNew profiles: skip\n\nTo                         Action      From\n--                         ------      ----\n22                         LIMIT IN    Anywhere\n80                         ALLOW IN    Anywhere\n443                        ALLOW IN    Anywhere\nAnywhere                   ALLOW IN    198.51.100.36\n22 (v6)                    LIMIT IN    Anywhere (v6)\n80 (v6)                    ALLOW IN    Anywhere (v6)'
check "ufw parser: 9200 admitted only from the remote client" \
  test "$(ufw_status_port_sources 9200 <<<"$ufw_sample_restricted")" = "198.51.100.36"
# "Anywhere ALLOW 198.51.100.36" admits that host on every port, 443 too.
check "ufw parser: 443 admitted from anywhere (and the all-ports host)" \
  test "$(ufw_status_port_sources 443 <<<"$ufw_sample_restricted" | paste -sd' ' -)" = "Anywhere 198.51.100.36"
check "ufw parser: a port range and comma list are honoured" \
  test "$(printf 'To                         Action      From\n--                         ------      ----\n9000:9400/tcp              ALLOW IN    10.0.0.5\n80,9300/tcp                ALLOW IN    Anywhere\n' | ufw_status_port_sources 9300 | paste -sd' ' -)" = "10.0.0.5 Anywhere"
es_exp() { ( ufw() { printf '%s\n' "$UFW_OUT"; }; es_ufw_exposure ); }
check "ES exposure: restricted to the remote client" \
  test "$(UFW_OUT=$ufw_sample_restricted es_exp)" = "restricted:198.51.100.36"
check "ES exposure: a rule opening 9200 to anywhere is open" \
  test "$(UFW_OUT="${ufw_sample_restricted}"$'\n9200/tcp                   ALLOW IN    Anywhere' es_exp)" = "open"
check "ES exposure: inactive UFW is unknown (warning stays)" \
  test "$(UFW_OUT='Status: inactive' es_exp)" = "unknown"
check "ES exposure: an allow-all default is unknown (warning stays)" \
  test "$(UFW_OUT="${ufw_sample_restricted/deny (incoming)/allow (incoming)}" es_exp)" = "unknown"
check "the Elasticsearch section no longer prints its own WARNING" \
  not grep -q 'WARNING\*\*: Elasticsearch network.host' "$ROOT/lib/service-optimizers.sh"

check "DNS drop-in routes every query to the global servers" \
  grep -qxF 'Domains=~.' "$ROOT/configs/system/dns_servers.conf"

# ---------------------------------------------------------------------------
# Optimize OS gate and fd-limit profile
# ---------------------------------------------------------------------------
check "optimize supports Ubuntu 22.04" optimize_os_supported 22.04
check "optimize supports Ubuntu 24.04" optimize_os_supported 24.04
check "optimize supports Ubuntu 26.04" optimize_os_supported 26.04
# 1.22.4: --purge was refused below 26.04, so a 24.04 host that --optimize
# had migrated could not be purged.
check "--purge passes the same OS gate as --optimize (22.04-26.04), not the fresh-install gate" \
  grep -qF 'if (( OPTIMIZE || RESTART_ALL || PURGE )) || [[ -n ${UPGRADE_PHP:-} ]]; then' "$ROOT/lib/restart.sh"
if optimize_os_supported 20.04; then
  t_fail "optimize rejects Ubuntu 20.04"
else
  t_pass "optimize rejects Ubuntu 20.04"
fi
check "PAM nofile does not exceed the minimum fs.nr_open" \
  bash -c "! grep -q '10485760' '$ROOT/configs/system/limits.conf'"

# ---------------------------------------------------------------------------
# tune_replace / tune_insert_after reporting
# ---------------------------------------------------------------------------
printf 'listen.owner = www-data\n' > "$TMP/pool.conf"
tune_reset_changes
tune_replace "$TMP/pool.conf" 'listen\.owner = www-data' 'listen.owner = nginx' "test replace"
check "tune_replace rewrites a matching directive" \
  grep -qx 'listen.owner = nginx' "$TMP/pool.conf"
check "tune_replace marks configuration dirty" test "$TUNE_DIRTY" -eq 1
check "tune_replace records the change" test "${#TUNE_CHANGES[@]}" -eq 1

# 1.22.12: a '#' in the replacement (the CPU-pinning comment) ended the sed
# command early; its " w..." tail ran as sed's w flag (a junk file in the
# working directory) and the directive was deleted instead of commented.
pin_cwd=$(mktemp -d "$TMP/pin-cwd.XXXXXX")
printf 'worker_processes 4;\n    worker_cpu_affinity auto;\nevents {}\n' > "$TMP/pin-nginx.conf"
( cd "$pin_cwd" && tune_replace "$TMP/pin-nginx.conf" '^([[:space:]]*)worker_cpu_affinity[[:space:]]+auto;' \
    "\\1# worker_cpu_affinity auto; # setup.sh: 2 NUMA nodes, no pinning" "nginx.conf: worker_cpu_affinity disabled (test)" )
check "tune_replace: a '#' in the replacement comments the directive out (not deleted)" \
  grep -qxF '    # worker_cpu_affinity auto; # setup.sh: 2 NUMA nodes, no pinning' "$TMP/pin-nginx.conf"
check "tune_replace: a '#' in the replacement writes no stray file (sed w flag)" \
  test -z "$(ls -A "$pin_cwd")"
printf 'a = 1 # old\n' > "$TMP/pin-hash.conf"
tune_replace "$TMP/pin-hash.conf" '^a = 1 # old$' 'a = 2 # new' "hash in pattern"
check "tune_replace: a '#' in the pattern matches literally" grep -qxF 'a = 2 # new' "$TMP/pin-hash.conf"

tune_reset_changes
tune_replace "$TMP/pool.conf" 'absent_directive = [0-9]+' 'absent_directive = 1' "missing test"
check "tune_replace records a miss instead of failing silently" \
  test "${#TUNE_MISSES[@]}" -eq 1
check "a miss does not mark configuration dirty" test "$TUNE_DIRTY" -eq 0

tune_reset_changes
tune_replace "$TMP/does-not-exist.conf" 'x = 1' 'x = 2' "missing file test"
check "tune_replace records a missing file as a miss" \
  test "${#TUNE_MISSES[@]}" -eq 1

check "tune_first_file prefers the current file name" \
  test "$(mkdir -p "$TMP/pick" && : > "$TMP/pick/fastcgi_cache.conf" && : > "$TMP/pick/fastcgi_cache_conf" && tune_first_file "$TMP/pick" fastcgi_cache.conf fastcgi_cache_conf)" = \
       "$TMP/pick/fastcgi_cache.conf"
mv "$TMP/pick/fastcgi_cache.conf" "$TMP/pick/fastcgi_cache.conf.hidden"
check "tune_first_file falls back to the legacy _conf layout" \
  test "$(tune_first_file "$TMP/pick" fastcgi_cache.conf fastcgi_cache_conf)" = \
       "$TMP/pick/fastcgi_cache_conf"

# ---------------------------------------------------------------------------
# tune_insert_after anchors on the block opener
# ---------------------------------------------------------------------------
printf 'http2 on;\nhttp {\n}\n' > "$TMP/anchor.conf"
tune_reset_changes
tune_insert_after "$TMP/anchor.conf" '^[[:space:]]*http[[:space:]]*[{]' \
  '  client_body_buffer_size 256k;' "test insert"
check "tune_insert_after inserts after the http block opener" \
  test "$(awk '/^http \{/{getline; print}' "$TMP/anchor.conf")" = \
       '  client_body_buffer_size 256k;'
check "tune_insert_after leaves http2 on intact" \
  grep -qx 'http2 on;' "$TMP/anchor.conf"

# ---------------------------------------------------------------------------
# Error-response cache policy (applies to old installs during --optimize)
# ---------------------------------------------------------------------------
cat > "$TMP/cache-policy.conf" <<'EOF'
fastcgi_cache fastcgicache;
fastcgi_cache_valid any 5s;
fastcgi_cache_use_stale error timeout updating http_500 http_503;
EOF
tune_reset_changes
tune_cache_error_policy "$TMP/cache-policy.conf" "test cache"
check "error policy removes http_500 from use_stale" \
  bash -c "! grep -q 'http_500' '$TMP/cache-policy.conf'"
check "error policy keeps http_503 stale handling" \
  grep -q 'http_503' "$TMP/cache-policy.conf"
check "error policy disables caching of 5xx responses" \
  grep -qx 'fastcgi_cache_valid 500 502 503 504 0s;' "$TMP/cache-policy.conf"
check "error policy records the change" test "${#TUNE_CHANGES[@]}" -eq 1

tune_reset_changes
tune_cache_error_policy "$TMP/cache-policy.conf" "test cache"
check "error policy is idempotent" test "${#TUNE_CHANGES[@]}" -eq 0
check "error policy keeps a single 5xx rule" \
  test "$(grep -c 'fastcgi_cache_valid 500' "$TMP/cache-policy.conf")" -eq 1

# ---------------------------------------------------------------------------
# XenForo guest-cache key (style and language variation)
# ---------------------------------------------------------------------------
cat > "$TMP/xf-cache.conf" <<'EOF'
fastcgi_cache_key       "$request_method$scheme$host$request_uri$cookie_xf_style_variation";
fastcgi_cache_lock      on;
fastcgi_cache_use_stale error timeout invalid_header updating http_503;
EOF
tune_reset_changes
tune_xf_cache_vary "$TMP/xf-cache.conf"
check "XF cache key includes the style id" \
  grep -q '|\$setup_xf_key_style|' "$TMP/xf-cache.conf"
check "XF cache key includes the language id" \
  grep -q '|\$setup_xf_key_language|' "$TMP/xf-cache.conf"
check "XF cache key keeps the style variation" \
  grep -q '|\$setup_xf_key_variation|' "$TMP/xf-cache.conf"
check "XF cache key varies on the normalised Accept-Encoding" \
  grep -q '|\$setup_cache_enc";' "$TMP/xf-cache.conf"
check "XF cache key carries no raw cookie value" \
  bash -c '! grep -q "cookie_xf_" "$1"' _ "$TMP/xf-cache.conf"
check "XF cache key separates the URI from the tokens" \
  grep -q '\$request_uri|' "$TMP/xf-cache.conf"
check "XF cache refreshes in the background" \
  grep -qx 'fastcgi_cache_background_update on;' "$TMP/xf-cache.conf"
check "XF cache repair is idempotent" \
  test "$(grep -c 'fastcgi_cache_key' "$TMP/xf-cache.conf")" -eq 1

tune_reset_changes
tune_xf_cache_vary "$TMP/xf-cache.conf"
check "XF cache repair records no second change" test "${#TUNE_CHANGES[@]}" -eq 0

# Static assets get one immutable, 30-day location block.
printf '    ### End Xenforo\n' > "$TMP/xf2.conf"
tune_reset_changes
tune_xf_static_assets "$TMP/xf2.conf"
check "XF static assets get a 30-day immutable cache" \
  grep -q 'public, max-age=2592000, immutable' "$TMP/xf2.conf"
check "XF static assets send one Cache-Control header and HSTS" \
  bash -c 'grep -q "expires off;" "$1" && grep -q "strict-transport-security.conf" "$1"' _ "$TMP/xf2.conf"
check "XF static asset repair is idempotent" \
  test "$(grep -c 'static asset cache' "$TMP/xf2.conf")" -eq 1
tune_reset_changes
tune_xf_static_assets "$TMP/xf2.conf"
check "XF static asset repair records no second change" test "${#TUNE_CHANGES[@]}" -eq 0

# ---------------------------------------------------------------------------
# FastCGI snippet and server-level index repair (pretty URLs)
# ---------------------------------------------------------------------------
mkdir -p "$TMP/fcgi-repair"
cat > "$TMP/fcgi-repair/fastcgi-php.conf" <<'EOF'
fastcgi_split_path_info ^(.+?\.php)(/.*)$;
try_files $fastcgi_script_name =404;
EOF
tune_reset_changes
tune_fastcgi_snippet "$TMP/fcgi-repair/fastcgi-php.conf"
check "FastCGI snippet makes PATH_INFO optional" \
  grep -qF 'fastcgi_split_path_info ^(.+?\.php)(/.*)?$;' "$TMP/fcgi-repair/fastcgi-php.conf"
check "FastCGI snippet keeps the try_files test" \
  grep -qF 'try_files $fastcgi_script_name =404;' "$TMP/fcgi-repair/fastcgi-php.conf"
check "FastCGI snippet repair marks configuration dirty" \
  test "$TUNE_DIRTY" -eq 1
tune_reset_changes
tune_fastcgi_snippet "$TMP/fcgi-repair/fastcgi-php.conf"
check "FastCGI snippet repair is idempotent" test "$TUNE_DIRTY" -eq 0

# ---------------------------------------------------------------------------
# Per-request open_basedir repair
# ---------------------------------------------------------------------------
mkdir -p "$TMP/basedir-repair/h5bp" "$TMP/basedir-repair/conf.d"
cat > "$TMP/basedir-repair/h5bp/php_polr.conf" <<'EOF'
location ~ [^/]\.php(/|$) {
    fastcgi_pass local_php;
    fastcgi_param PHP_ADMIN_VALUE open_basedir=/var/www/example.app/;
}
EOF
cat > "$TMP/basedir-repair/conf.d/site.conf" <<'EOF'
server {
  location ~ \.php$ {
    fastcgi_param PHP_ADMIN_VALUE "open_basedir=/var/www/inline.app/";
  }
}
EOF
cat > "$TMP/basedir-repair/h5bp/php.conf" <<'EOF'
location ~ [^/]\.php(/|$) {
    fastcgi_pass local_php;
    #fastcgi_param PHP_ADMIN_VALUE open_basedir=$document_root/:/tmp/;
}
EOF
tune_reset_changes
tune_strip_php_admin_open_basedir_all "$TMP/basedir-repair"
check "open_basedir param in an h5bp include is commented out" \
  grep -qx '    # fastcgi_param PHP_ADMIN_VALUE open_basedir=/var/www/example.app/;' \
  "$TMP/basedir-repair/h5bp/php_polr.conf"
check "open_basedir param inlined in conf.d is commented out" \
  grep -qx '    # fastcgi_param PHP_ADMIN_VALUE "open_basedir=/var/www/inline.app/";' \
  "$TMP/basedir-repair/conf.d/site.conf"
check "already-commented open_basedir line is left alone" \
  grep -qx '    #fastcgi_param PHP_ADMIN_VALUE open_basedir=$document_root/:/tmp/;' \
  "$TMP/basedir-repair/h5bp/php.conf"
check "open_basedir repair leaves no active param behind" \
  test "$(grep -rE '^[[:space:]]*fastcgi_param[[:space:]]+PHP_ADMIN_VALUE' "$TMP/basedir-repair" | wc -l | tr -d ' ')" -eq 0
check "open_basedir repair marks configuration dirty" test "$TUNE_DIRTY" -eq 1
tune_reset_changes
tune_strip_php_admin_open_basedir_all "$TMP/basedir-repair"
check "open_basedir repair is idempotent" test "$TUNE_DIRTY" -eq 0

# ---------------------------------------------------------------------------
# OPcache JIT: always the tracing JIT; the pool is always static
# ---------------------------------------------------------------------------
# SIGTERM killed workers mid-connection: one MariaDB "Aborted connection"
# warning per persistent connection on every restart.
# 1.22: the former limits drop-in (configs/php/php-fpm-limits.conf) is part
# of our own phpX.Y-fpm.service.
pb_unit=$(php_build_unit_text 8.5)
check "PHP-FPM unit stops gracefully (KillSignal=SIGQUIT)" \
  grep -qx 'KillSignal=SIGQUIT' <<<"$pb_unit"
check "PHP-FPM unit carries the former limits drop-in (LimitNOFILE, UMask 0027)" \
  bash -c 'grep -qx "LimitNOFILE=524288" <<<"$1" && grep -qx "UMask=0027" <<<"$1"' _ "$pb_unit"
check "PHP-FPM unit runs only our compiled binary (never /usr/sbin/php-fpmX.Y)" \
  bash -c 'grep -qE "^ExecStart=/[^ ]*/8\.5/sbin/php-fpm " <<<"$1" && ! grep -q "/usr/sbin/php-fpm" <<<"$1"' _ "$pb_unit"
check "the shipped pool template starts with the managed marker" \
  bash -c 'head -n 1 "$1" | grep -q "^; Managed by setup.sh"' _ "$ROOT/configs/php/www.conf"
check "shipped custom_dan.ini leaves opcache.jit to the managed ini" \
  test "$(grep -cE '^[[:space:]]*opcache\.jit[[:space:]]*=' "$ROOT/configs/php/custom_dan.ini")" -eq 0
check "shipped custom_dan.ini ships no JIT buffer" \
  test "$(grep -cE '^[[:space:]]*opcache\.jit_buffer_size[[:space:]]*=' "$ROOT/configs/php/custom_dan.ini")" -eq 0
check "shipped custom_dan.ini does not duplicate the managed memory_limit" \
  test "$(grep -cE '^[[:space:]]*memory_limit[[:space:]]*=' "$ROOT/configs/php/custom_dan.ini")" -eq 0
check "shipped custom_dan.ini does not duplicate the managed OPcache size" \
  test "$(grep -cE '^[[:space:]]*opcache\.(memory_consumption|interned_strings_buffer)[[:space:]]*=' "$ROOT/configs/php/custom_dan.ini")" -eq 0
check "the optimizer writes the JIT mode from php_jit_settings" \
  test "$(grep -cE '^opcache\.jit = \$\{jit_mode\}$' "$ALL_SRC")" -eq 1
check "the tracing JIT is always on (512M OPcache -> 64M buffer)" \
  test "$(php_jit_settings 512)" = "tracing 64"
check "the JIT buffer never drops below 32M" \
  test "$(php_jit_settings 64)" = "tracing 32"
check "the JIT buffer never exceeds 128M" \
  test "$(php_jit_settings 4096)" = "tracing 128"
check "a garbage OPcache size still yields the tracing JIT" \
  test "$(php_jit_settings garbage)" = "tracing 32"
check "the JIT buffer is a whole number of 2 MB (PHP 8.6 aborts on 61M: 495M OPcache -> 60M)" \
  test "$(php_jit_settings 495)|$(php_jit_settings 264)|$(php_jit_settings 1016)" = "tracing 60|tracing 32|tracing 126"
# A reload whose re-executed master dies right after `systemctl reload`
# returned (1.22.3: PHP 8.6 + a 61 MB JIT buffer) must not count as OK.
reload_case() { # active-after-reload(yes|no) -> rc
  (
    RL_ST=active RL_AFTER=$1
    systemctl() {
      case $1 in
        reload) [[ $RL_AFTER == yes ]] || RL_ST=failed; return 0 ;;
        is-active) [[ $RL_ST == active ]] ;;
        *) return 0 ;;
      esac
    }
    sleep() { :; }
    rc=0; php_fpm_reload_verified 8.6 || rc=$?; echo "rc=$rc"
  )
}
check "PHP reload: a master that dies after the reload is a failed reload" test "$(reload_case no)" = "rc=1"
check "PHP reload: a master that survives the re-exec is a good reload" test "$(reload_case yes)" = "rc=0"
ensure_case() (
  RL_ST=failed RL_CALLS=""
  systemctl() { case $1 in is-active) [[ $RL_ST == active ]] ;; restart) RL_ST=active; RL_CALLS+=restart ;; esac; }
  php_fpm_test() { return 0; }
  opt_report() { :; }
  rc=0; php_fpm_ensure_running 8.6 >/dev/null 2>&1 || rc=$?; echo "rc=$rc ${RL_CALLS}"
)
check "PHP rollback: a pool the failed reload took down is restarted on the restored files" test "$(ensure_case)" = "rc=0 restart"
check "PHP reload: the tuner and the post-nginx refresh both verify the re-exec" \
  bash -c 'test "$(grep -c "php_fpm_reload_verified \"\$v\"\|php_fpm_reload_verified \"\$ver\"" "$1")" -ge 2' _ "$ROOT/lib/service-optimizers.sh"
unset -f reload_case ensure_case
check "a huge-page reservation covers OPcache plus the JIT buffer" \
  php_hugepages_ok 479 512 64
check "an exact huge-page reservation is accepted" php_hugepages_ok 288 512 64
check "a partial huge-page reservation does not enable huge_code_pages" \
  not php_hugepages_ok 87 512 64
check "a non-numeric huge-page count is refused" not php_hugepages_ok bogus 512 64
check "huge pages: 12 GB PHP host covers OPcache plus JIT" \
  test "$(sysctl_hugepages_target 11955 1)" = 296
check "huge pages: 4 GB PHP host gets a smaller reservation" \
  test "$(sysctl_hugepages_target 4096 1)" = 152
check "huge pages: no reservation on a host without PHP" \
  test "$(sysctl_hugepages_target 31775 0)" = 0
check "huge pages: none below the 4 GB class (3400 MB)" test "$(sysctl_hugepages_target 3400 1)" = 0
check "huge pages: a 4 GB VM (3910 MB) gets them (MEM_GATE_MIN_MB, 1.22.50)" test "$(sysctl_hugepages_target 3910 1)" -gt 0
check "huge pages: capped for a 128 GB host" \
  test "$(sysctl_hugepages_target 131072 1)" = 296
# A --php run after a PHP-less --basic brings the managed line to the target.
hp_sync_out=$(
  host_is_container() { return 1; }
  mem_total_mb() { echo 11955; }
  sysctl() { :; }
  info() { :; }
  warn() { :; }
  f="$TMP/hp-sysctl.conf"
  printf '# BEGIN setup.sh tuning\nvm.swappiness = 10\nvm.nr_hugepages = 0\n# END setup.sh tuning\n' > "$f"
  sysctl_hugepages_sync "$f"; printf 'a=%s\n' "$(grep -c '^vm.nr_hugepages = 296$' "$f")"
  printf '# BEGIN setup.sh tuning\nvm.swappiness = 10\n# END setup.sh tuning\n' > "$f"
  sysctl_hugepages_sync "$f"; printf 'b=%s\n' "$(grep -c '^vm.nr_hugepages = 296$' "$f")"
  printf 'vm.nr_hugepages = 0\n' > "$f"
  sysctl_hugepages_sync "$f"; printf 'c=%s\n' "$(grep -c '^vm.nr_hugepages = 0$' "$f")"
  host_is_container() { return 0; }
  printf '# BEGIN setup.sh tuning\nvm.nr_hugepages = 0\n# END setup.sh tuning\n' > "$f"
  sysctl_hugepages_sync "$f"; printf 'd=%s\n' "$(grep -c '^vm.nr_hugepages = 0$' "$f")"
)
check "huge-page sync raises a managed 0 to the PHP target (--php after --basic)" grep -qx 'a=1' <<<"$hp_sync_out"
check "huge-page sync adds the line when the managed block lacks it" grep -qx 'b=1' <<<"$hp_sync_out"
check "huge-page sync leaves an unmanaged sysctl.conf alone" grep -qx 'c=1' <<<"$hp_sync_out"
check "huge-page sync is a no-op in a container" grep -qx 'd=1' <<<"$hp_sync_out"
unset hp_sync_out
check "4+ CPU hosts use PHP's default tracing thresholds" \
  test "$(php_jit_threshold_lines 16)" = "opcache.jit_hot_loop = 64
opcache.jit_hot_func = 127
opcache.jit_hot_return = 16
opcache.jit_hot_side_exit = 64
opcache.jit_max_root_traces = 8192
opcache.jit_max_side_traces = 512
opcache.jit_max_exit_counters = 32768"
check "1-2 CPU hosts keep PHP's trace limits (1.22.58)" \
  not grep -q 'jit_max_' <<<"$(php_jit_threshold_lines 2)"
check "3 CPU hosts get the raised trace limits (1.22.58)" \
  grep -qx 'opcache.jit_max_root_traces = 8192' <<<"$(php_jit_threshold_lines 3)"
check "1-2 CPU hosts use conservative tracing thresholds" \
  test "$(php_jit_threshold_lines 2)" = "opcache.jit_hot_loop = 128
opcache.jit_hot_func = 255
opcache.jit_hot_return = 32
opcache.jit_hot_side_exit = 128"
check "php_jit_threshold_lines reads no SETUP_PHP_JIT_HOT_* variable" \
  bash -c '! sed -n "/^php_jit_threshold_lines()/,/^}/p" "$1" | grep -q SETUP_PHP_JIT_HOT' _ "$ALL_SRC"
check "the managed ini writes the thresholds" \
  test "$(grep -c '^\$(php_jit_threshold_lines "\$nproc")$' "$ALL_SRC")" -eq 1
check "the pool is always static" \
  test "$(grep -c 'tune_pool_set "\$pool" pm static ' "$ALL_SRC")" -eq 1
check "no ondemand pool mode remains" \
  test "$(grep -c 'pm_mode=ondemand' "$ALL_SRC")" -eq 0
check "the OPcache file cache stays empty (restored scripts are never JIT-compiled)" \
  test "$(grep -cx 'opcache.file_cache =' "$ALL_SRC")" -eq 1
check "no opcache_file_cache variable or /var/cache/php/opcache directory code remains" \
  test "$(grep -cE 'opcache_file_cache|mkdir -p /var/cache/php/opcache' "$ALL_SRC")" -eq 0
# [PATH=] sections: the WordPress JIT opt-out was removed in 1.22.50, so a
# WordPress root never gets `opcache.jit = off`.
mkdir -p "$TMP/jit-nginx/conf.d" "$TMP/jit-wp/public" "$TMP/jit-xf/public/src"
: > "$TMP/jit-wp/public/wp-config.php"
: > "$TMP/jit-xf/public/src/XF.php"
printf 'server {\n    root %s/jit-wp/public;\n    include h5bp/php_wp.conf;\n}\n' "$TMP" > "$TMP/jit-nginx/conf.d/wp.conf"
printf 'server {\n    root %s/jit-xf/public;\n    include h5bp/php_xf.conf;\n}\n' "$TMP" > "$TMP/jit-nginx/conf.d/xf.conf"
check "WordPress roots never get the JIT turned off (1.22.50)" \
  test "$(SETUP_PHP_JIT_WORDPRESS=0 PHP_JIT_WORDPRESS=0 php_jit_path_sections "$TMP/jit-nginx" | grep -c '^opcache\.jit = off$')" -eq 0
check "no WordPress or page-gzip section without an encoding-aware cache" \
  test -z "$(php_jit_path_sections "$TMP/jit-nginx")"
check "the two removed options are read nowhere (1.22.50)" \
  test "$(cat "$ROOT/setup.sh" "$ROOT"/lib/*.sh | grep -vE '^[[:space:]]*#' | grep -cE '\(\( *!? *PHP_(JIT_WORDPRESS|PAGE_GZIP)|PHP_(JIT_WORDPRESS|PAGE_GZIP)_PERSIST')" -eq 0
printf 'TCP_CC=bbr\nPHP_JIT_WORDPRESS=0\nexport PHP_PAGE_GZIP=0\nXF_JOB_CRON=1\n' > "$TMP/retired-tuning"
( SETUP_TUNING_FILE="$TMP/retired-tuning"; tune_note() { :; }; persist_php_retired_opts )
check "an older release's PHP_JIT_WORDPRESS / PHP_PAGE_GZIP pins are dropped from the host file" \
  test "$(paste -sd' ' "$TMP/retired-tuning")" = "TCP_CC=bbr XF_JOB_CRON=1"

# Guest-cache page compression and Chevereto session GC ([PATH=] sections).
mkdir -p "$TMP/jit-nginx/h5bp" "$TMP/jit-chev/public/app"
: > "$TMP/jit-chev/public/app/env.php"
printf 'server {\n    root %s/jit-wp/public;\n    include h5bp/wordpress_cache.conf;\n    include h5bp/php_wp.conf;\n}\n' "$TMP" > "$TMP/jit-nginx/conf.d/wp.conf"
printf 'server {\n    root %s/jit-chev/public;\n    include h5bp/php_chev_cache.conf;\n}\n' "$TMP" > "$TMP/jit-nginx/conf.d/chev.conf"
printf 'fastcgi_cache_key "$scheme$request_method$host$request_uri";\n' > "$TMP/jit-nginx/h5bp/wordpress_cache.conf"
printf 'fastcgi_cache_key "$request_method$scheme$host$request_uri";\n' > "$TMP/jit-nginx/h5bp/php_chev_cache.conf"
check "a cache key without the encoding token gets no page compression" \
  test "$(php_jit_path_sections "$TMP/jit-nginx" | grep -c '^zlib\.output_compression = On$')" -eq 0
# 1.22.4: PHP's GC in requests scanned the whole session directory while the
# request held its session lock (EPYC replica: member p99 48 -> 457-753 ms);
# it is off for these roots and setup-php-sessionclean.timer removes the files.
check "a Chevereto root gets session GC off in requests" \
  test "$(php_jit_path_sections "$TMP/jit-nginx" | grep -A3 "^\[PATH=$TMP/jit-chev/public\]" | grep -c '^session\.gc_probability = 0$')" -eq 1
check "chevereto_session_dirs: the default file-session directory is /tmp, depth 0" \
  test "$(chevereto_session_dirs "$TMP/jit-nginx")" = "0 /tmp"
printf "<?php return ['CHEVERETO_SESSION_SAVE_PATH' => '2;/srv/chev-sess/'];\n" > "$TMP/jit-chev/public/app/env.php"
check "chevereto_session_dirs: the N;/path form keeps its depth (sessions live N levels below)" \
  test "$(chevereto_session_dirs "$TMP/jit-nginx")" = "2 /srv/chev-sess"
printf "<?php return ['CHEVERETO_SESSION_SAVE_HANDLER' => 'redis', 'CHEVERETO_SESSION_SAVE_PATH' => 'unix:///run/valkey/valkey.sock'];\n" > "$TMP/jit-chev/public/app/env.php"
check "chevereto_session_dirs: sessions in Valkey/Redis have no directory to clean" \
  test -z "$(chevereto_session_dirs "$TMP/jit-nginx")"
printf "<?php return [\n  // 'CHEVERETO_SESSION_SAVE_HANDLER' => 'redis',\n  'CHEVERETO_DB_HOST' => 'localhost',\n];\n" > "$TMP/jit-chev/public/app/env.php"
check "chevereto_session_dirs: a commented-out handler line does not count" \
  test "$(chevereto_session_dirs "$TMP/jit-nginx")" = "0 /tmp"
: > "$TMP/jit-chev/public/app/env.php"
sc_case() { # -> the timer files and list written by php_session_clean_timer_sync
  local d=$TMP/sessclean
  rm -rf "$d"; mkdir -p "$d/units" "$d/etc" "$d/php/8.5/fpm/pool.d"
  printf '[PHP]\nsession.gc_maxlifetime = 14400\n' > "$d/php.ini"
  [[ -n ${2:-} ]] && printf '[www]\nphp_admin_value[session.gc_maxlifetime] = %s\n' "$2" > "$d/php/8.5/fpm/pool.d/www.conf"
  (
    SETUP_PHP_SESSIONCLEAN_DIR=$d/units SETUP_PHP_SESSIONCLEAN_LIST=$d/etc/sessclean.dirs SETUP_PHP_SESSIONCLEAN_ETC=$d/php
    systemctl() { printf 'systemctl %s\n' "$*" >> "$d/calls"; }
    php_session_clean_timer_sync "$d/php.ini" "$1"
    printf 'rc=%s\n' "$?"
    cat "$d/etc/sessclean.dirs" 2>/dev/null || true
    ls "$d/units" || true
    grep -h '^ExecStart\|^OnUnitActiveSec\|^Nice\|^IOScheduling' "$d/units"/* 2>/dev/null || true
    cat "$d/calls" 2>/dev/null || true
  )
}
out=$(sc_case "$TMP/jit-nginx")
check "session clean timer: the list holds gc_maxlifetime in minutes, the depth and the directory" \
  bash -c 'grep -qx "240 0 /tmp" <<<"$1"' _ "$out"
check "session clean timer: a oneshot service and a 10-minute timer at idle priority" \
  bash -c 'grep -qx "setup-php-sessionclean.timer" <<<"$1" && grep -qx "OnUnitActiveSec=10min" <<<"$1" && grep -qx "Nice=19" <<<"$1" && grep -qx "IOSchedulingClass=idle" <<<"$1"' _ "$out"
check "session clean timer: it deletes only sess_* files older than the lifetime, down to the save-path depth" \
  bash -c 'grep -q "find \"\$\$d\" -xdev -maxdepth \"\$\$((\$\$n + 1))\" -type f -name \"sess_\*\" -mmin \"+\$\$m\" -delete" <<<"$1"' _ "$out"
check "session clean timer: enabled and started" \
  bash -c 'grep -q "systemctl enable --now setup-php-sessionclean.timer" <<<"$1"' _ "$out"
out=$(sc_case "$TMP/jit-nginx" 86400)
check "session clean timer: an operator's longer gc_maxlifetime (pool php_admin_value) wins" \
  bash -c 'grep -qx "1440 0 /tmp" <<<"$1"' _ "$out"
# The unit's shell line itself: a depth-2 save path is cleaned at depth 3.
sc_run() {
  local d=$TMP/sessrun line
  rm -rf "$d"; mkdir -p "$d/s/a/b"
  : > "$d/s/a/b/sess_old"; touch -d '2 hours ago' "$d/s/a/b/sess_old"
  : > "$d/s/a/b/sess_new"; : > "$d/s/a/b/keep_old"; touch -d '2 hours ago' "$d/s/a/b/keep_old"
  printf '24 2 %s\n' "$d/s" > "$d/list"
  line=$(sed -n 's/^ExecStart=\/bin\/sh -c //p' "$TMP/sessclean/units/setup-php-sessionclean.service")
  line=${line#\'}; line=${line%\'}; line=${line//\$\$/\$}; line=${line//$TMP\/sessclean\/etc\/sessclean.dirs/$d/list}
  sh -c "$line"
  ls "$d/s/a/b" | paste -sd' ' -
}
out=$(sc_case "$TMP/jit-nginx")
check "session clean timer: the unit's command deletes expired sess_* files at depth 2 and nothing else" \
  test "$(sc_run)" = "keep_old sess_new"
mkdir -p "$TMP/jit-empty/conf.d"
out=$(sc_case "$TMP/jit-empty")
check "session clean timer: no Chevereto file-session directory, no timer" \
  bash -c '! grep -q "setup-php-sessionclean" <<<"$(grep -v "^systemctl" <<<"$1")"' _ "$out"
check "--purge php removes the session clean timer with the last version" \
  grep -q 'setup-php-sessionclean.timer' "$ROOT/lib/purge.sh"
printf 'fastcgi_cache_key "$scheme$request_method$host$request_uri|$guest_cache_enc";\n' > "$TMP/jit-nginx/h5bp/wordpress_cache.conf"
printf 'fastcgi_cache_key "$request_method$scheme$host$request_uri|$guest_cache_enc";\n' > "$TMP/jit-nginx/h5bp/php_chev_cache.conf"
check "WordPress and Chevereto roots behind an encoding-aware cache compress in PHP" \
  test "$(php_jit_path_sections "$TMP/jit-nginx" | grep -c '^zlib\.output_compression = On$')" -eq 2
check "each document root gets exactly one [PATH=] section" \
  test "$(php_jit_path_sections "$TMP/jit-nginx" | grep -c '^\[PATH=')" -eq 2
# The stored page is compressed once per MISS and sent on every hit: level 6.
check "PHP page gzip for the guest cache uses level 6" \
  test "$(php_jit_path_sections "$TMP/jit-nginx" | grep -c '^zlib\.output_compression_level = 6$')" -eq 2
# --domain app=wordpress|chevereto creates the vhost before the files exist:
# the vhost alone decides (the section used to wait for the next --optimize).
mkdir -p "$TMP/jit-wp2/public" "$TMP/jit-chev2/public"
printf 'server {\n    root %s/jit-wp2/public;\n    include h5bp/wordpress_cache.conf;\n    include h5bp/php_wp.conf;\n}\n' "$TMP" > "$TMP/jit-nginx/conf.d/wp2.conf"
printf 'server {\n    root %s/jit-chev2/public;\n    include h5bp/php_chev_cache.conf;\n}\n' "$TMP" > "$TMP/jit-nginx/conf.d/chev2.conf"
check "an empty WordPress/Chevereto root behind an encoding-aware cache compresses in PHP" \
  test "$(php_jit_path_sections "$TMP/jit-nginx" | grep -A2 -E "^\[PATH=$TMP/jit-(wp2|chev2)/public\]" | grep -c '^zlib\.output_compression = On$')" -eq 2
rm -f "$TMP/jit-nginx/conf.d/wp2.conf" "$TMP/jit-nginx/conf.d/chev2.conf"
check "XenForo roots get no page compression (XenForo compresses itself)" \
  test "$(php_jit_path_sections "$TMP/jit-nginx" | grep -c 'jit-xf')" -eq 0
check "SETUP_PHP_PAGE_GZIP=0 no longer turns page compression off (1.22.50)" \
  test "$(SETUP_PHP_PAGE_GZIP=0 PHP_PAGE_GZIP=0 php_jit_path_sections "$TMP/jit-nginx" | grep -c '^zlib\.output_compression = On$')" -ge 1
rm -f "$TMP/jit-nginx/conf.d/chev.conf" "$TMP/jit-nginx/h5bp/wordpress_cache.conf"
printf 'server {\n    root %s/jit-wp/public;\n    include h5bp/php_wp.conf;\n}\n' "$TMP" > "$TMP/jit-nginx/conf.d/wp.conf"

# A systemd drop-in with unchanged content is not rewritten (no mtime bump,
# so systemd does not ask for a daemon-reload).
mkdir -p "$TMP/dropin"
check "a new drop-in is reported as changed" \
  write_service_limits_dropin "$TMP/dropin/limits.conf" $'[Service]\nLimitNOFILE=1'
touch -d '2001-01-01 00:00:00' "$TMP/dropin/limits.conf"
# Compare epochs, not a calendar year: the same instant renders as 2000 or
# 2001 depending on the host timezone (the audit host was used in UTC+8 and
# restored to UTC-8, which made this check fail without any code change).
dropin_mtime=$(stat -c %Y "$TMP/dropin/limits.conf")
check "an identical drop-in is reported as unchanged" \
  not write_service_limits_dropin "$TMP/dropin/limits.conf" $'[Service]\nLimitNOFILE=1'
check "an identical drop-in keeps its mtime" \
  test "$(stat -c %Y "$TMP/dropin/limits.conf")" = "$dropin_mtime"
check "a changed drop-in is rewritten" \
  write_service_limits_dropin "$TMP/dropin/limits.conf" $'[Service]\nLimitNOFILE=2'


mkdir -p "$TMP/index-repair"
cat > "$TMP/index-repair/wordpress.conf" <<'EOF'
location / {
  try_files $uri $uri/ /index.php?$args;
}
EOF
tune_reset_changes
tune_ensure_index "$TMP/index-repair/wordpress.conf"
check "WordPress include gains a server-level index" \
  test "$(head -n1 "$TMP/index-repair/wordpress.conf")" = 'index index.php index.html;'
check "index repair marks configuration dirty" test "$TUNE_DIRTY" -eq 1
tune_reset_changes
tune_ensure_index "$TMP/index-repair/wordpress.conf"
check "index repair is idempotent" test "$TUNE_DIRTY" -eq 0

printf 'index index.php index.html;\nlocation / {}\n' > "$TMP/index-repair/polr.conf"
tune_reset_changes
tune_ensure_index "$TMP/index-repair/polr.conf"
check "existing index is left untouched" test "$TUNE_DIRTY" -eq 0

# ---------------------------------------------------------------------------
# nginx tuning against the repository fixture
# ---------------------------------------------------------------------------
mkdir -p "$TMP/nginx"
cp -a "$FIXTURES/." "$TMP/nginx/"
OPT_PHP_OK=1
OPT_PHP_SOCKET=/run/php/php-fpm.sock
OPT_DETECTED=(nginx php:8.3 mariadb valkey elastic)
tune_reset_changes
tune_nginx_configs "$TMP/nginx"

check "nginx.conf FastCGI upstream moves to the shared socket" \
  grep -q 'server unix:/run/php/php-fpm.sock;' "$TMP/nginx/nginx.conf"
check "nginx.conf keeps exactly one client_body_buffer_size" \
  test "$(grep -c '^[[:space:]]*client_body_buffer_size' "$TMP/nginx/nginx.conf")" -eq 1
# Same basis as tune_nginx_configs: mem_total_mb is capped by a cgroup
# memory limit, which raw MemTotal is not (docker --memory=4g on a big host).
mem_kb=$(( $(mem_total_mb) * 1024 ))
if (( mem_kb < 2048 * 1024 )); then
  exp_body_buffer=64k
elif (( mem_kb < 8192 * 1024 )); then
  exp_body_buffer=128k
else
  exp_body_buffer=256k
fi
check "client_body_buffer_size is inside the http block and sized for RAM" \
  test "$(awk '/^http \{/{getline; print}' "$TMP/nginx/nginx.conf")" = \
       "  client_body_buffer_size ${exp_body_buffer};"
check "worker_rlimit_nofile is inserted after worker_processes" \
  test "$(awk '/^worker_processes/{getline; print}' "$TMP/nginx/nginx.conf")" = \
       "$(grep 'worker_rlimit_nofile' "$TMP/nginx/nginx.conf")"
# Idle FastCGI upstream connections pin PHP-FPM workers (see the live-origin
# audit): the tuner must remove the cache inside `upstream local_php` and
# leave the http-level keepalive_timeout alone.
check "PHP upstream keepalive cache is removed" \
  test "$(awk '/^upstream[[:space:]]+local_php/{f=1} f&&/^[[:space:]]*}[[:space:]]*$/{f=0} f&&/^[[:space:]]*keepalive([[:space:]]|_timeout)/{n++} END{print n+0}' "$TMP/nginx/nginx.conf")" -eq 0
check "the plan reports keepalive as off" grep -q "keepalive=off" <(declare -f optimize_plan)
check "fastcgi_keep_conn is forced off in every PHP include" \
  test "$(grep -h '^fastcgi_keep_conn on;' "$TMP/nginx"/h5bp/php*.conf | wc -l)" -eq 0
check "fastcgi_keep_conn off is present where it was on" \
  grep -q '^fastcgi_keep_conn off;' "$TMP/nginx/h5bp/php.conf"
# The current server-configs-nginx tree already ships `off`: a second pass
# has nothing to rewrite and must not report six "tune not applied" warnings
# on every fresh install.
tune_reset_changes
nginx_disable_php_keep_conn "$TMP/nginx"
check "fastcgi_keep_conn already off is not a missed tune" \
  test "${#TUNE_MISSES[@]}" -eq 0
check "fastcgi_keep_conn already off is not reported as a change" \
  test "${#TUNE_CHANGES[@]}" -eq 0
check "the Elasticsearch drop-in creates logs 0640 (UMask=0027)" \
  grep -q 'UMask=0027' <(declare -f elasticsearch_write_systemd_limits)
check "the CPU governor uses a native unit, not the SysV cpufrequtils package" \
  test "$(declare -f configure_cpu_governor | grep -c 'apt_install cpufrequtils')" -eq 0
check "the CPU governor unit escapes the shell variable for systemd" \
  grep -qF '"$$f"' <(declare -f configure_cpu_governor)
# ufw reloads its own sysctl file on every start; it must agree with the
# managed profile or install, --optimize and a reboot end with different
# log_martians values.
printf 'net/ipv4/icmp_echo_ignore_all=0\nnet/ipv4/conf/all/log_martians=0\nnet/ipv4/conf/default/log_martians=0\n' > "$TMP/ufw-sysctl.conf"
printf 'net.ipv4.conf.all.log_martians = 1\nnet.ipv4.conf.default.log_martians = 1\n' > "$TMP/profile-sysctl.conf"
ufw_align_sysctl "$TMP/ufw-sysctl.conf" "$TMP/profile-sysctl.conf" >/dev/null
check "ufw sysctl file follows the managed log_martians value" \
  test "$(grep -c 'log_martians=1$' "$TMP/ufw-sysctl.conf")" -eq 2
check "ufw sysctl alignment leaves unrelated keys alone" \
  grep -qx 'net/ipv4/icmp_echo_ignore_all=0' "$TMP/ufw-sysctl.conf"
cp "$TMP/ufw-sysctl.conf" "$TMP/ufw-sysctl.before"
ufw_align_sysctl "$TMP/ufw-sysctl.conf" "$TMP/profile-sysctl.conf" >/dev/null
check "ufw sysctl alignment is idempotent" \
  cmp -s "$TMP/ufw-sysctl.conf" "$TMP/ufw-sysctl.before"
printf '# no martian keys\n' > "$TMP/profile-empty.conf"
ufw_align_sysctl "$TMP/ufw-sysctl.conf" "$TMP/profile-empty.conf" >/dev/null
check "ufw sysctl alignment does nothing without a managed value" \
  cmp -s "$TMP/ufw-sysctl.conf" "$TMP/ufw-sysctl.before"
check "http-level keepalive_timeout is preserved" \
  grep -q '^[[:space:]]*keepalive_timeout 30s;' "$TMP/nginx/nginx.conf"

# Multi-line proxy_cache_path directives must have their max_size rewritten.
if grep -q 'max_size=16g' "$TMP/nginx/http.d/proxy_cache.conf"; then
  t_fail "proxy_cache.conf max_size is updated on continuation lines"
else
  t_pass "proxy_cache.conf max_size is updated on continuation lines"
fi
check "proxy_cache.conf keeps both cache paths" \
  test "$(grep -c '^proxy_cache_path' "$TMP/nginx/http.d/proxy_cache.conf")" -eq 2
check "fastcgi_cache zone is resized" \
  grep -qE 'keys_zone=fastcgicache:[0-9]+m max_size=[0-9]+[MG]' \
  "$TMP/nginx/http.d/fastcgi_cache.conf"
check "fastcgi_cache_chev gains a max_size" \
  grep -qE 'keys_zone=fastcgicache_chev:[0-9]+m max_size=[0-9]+[MG]' \
  "$TMP/nginx/http.d/fastcgi_cache_chev.conf"
check "tuning preserves use_temp_path=off on the FastCGI cache" \
  grep -q 'use_temp_path=off' "$TMP/nginx/http.d/fastcgi_cache.conf"
check "tuning preserves use_temp_path=off on the XenForo proxy cache" \
  grep -q 'use_temp_path=off' "$TMP/nginx/http.d/xf_proxy_cache.conf"
check "PHP fastcgi buffers are tuned" \
  grep -qE '^fastcgi_busy_buffers_size [0-9]+[mk];' "$TMP/nginx/h5bp/php.conf"

# A second identical run must not report any changes (idempotency).
tune_reset_changes
tune_nginx_configs "$TMP/nginx"
check "second tune run is a no-op" test "$TUNE_DIRTY" -eq 0
# --- audit 1.21.58: web-robustness

# --optimize that leaves the live pool on TCP (migration skipped or rolled
# back): the repository sync rewrote local_php to the Unix socket and nothing
# pointed it back, so every PHP site returned 502.  The helper follows the
# live listener in both directions and only inside `upstream local_php`.
lp=$TMP/local-php; mkdir -p "$lp"
printf 'upstream other {\n  server unix:/run/other.sock;\n}\nupstream local_php {\n  zone localphp_zone 256k;\n  server unix:/run/php/php-fpm.sock;\n}\n' > "$lp/nginx.conf"
tune_reset_changes
nginx_local_php_follow_pool "$lp/nginx.conf" 127.0.0.1:9000
check "local_php follows a live TCP pool after the sync" \
  grep -qx '  server 127.0.0.1:9000;' "$lp/nginx.conf"
check "local_php repoint leaves another upstream's socket alone" \
  grep -qx '  server unix:/run/other.sock;' "$lp/nginx.conf"
check "local_php TCP repoint is reported as a change" test "$TUNE_DIRTY" -eq 1
nginx_local_php_follow_pool "$lp/nginx.conf" 9001
check "a bare-port pool is dialled on loopback" \
  grep -qx '  server 127.0.0.1:9001;' "$lp/nginx.conf"
nginx_local_php_follow_pool "$lp/nginx.conf" '[::]:9002'
check "a wildcard IPv6 pool is dialled on ::1" \
  grep -qx '  server \[::1\]:9002;' "$lp/nginx.conf"
nginx_local_php_follow_pool "$lp/nginx.conf" /run/php/php-fpm.sock
check "local_php follows a socket pool back from TCP" \
  grep -qx '  server unix:/run/php/php-fpm.sock;' "$lp/nginx.conf"
tune_reset_changes
nginx_local_php_follow_pool "$lp/nginx.conf" /run/php/php-fpm.sock
nginx_local_php_follow_pool "$lp/nginx.conf" ""
nginx_local_php_follow_pool "$lp/nginx.conf" 'not a listener'
check "an unchanged, empty or unknown listener is a no-op" test "$TUNE_DIRTY" -eq 0
# No pipeline with an early-exiting reader: under `set -o pipefail` a writer
# killed by SIGPIPE after `awk ... exit` / `grep -q` fails the check even
# though the text is there (it failed once on CI with identical code).
local_php_live_gate() {
  local body seg
  body=$(sed -n '/^tune_nginx_configs()/,/^}/p' "$ROOT/lib/web.sh")
  seg=${body#*'elif [[ $target == /etc/nginx ]]; then'}
  [[ $seg != "$body" ]] || return 1
  seg=${seg%%$'\n  fi\n'*}
  [[ $seg == *'nginx_local_php_follow_pool "$nginx_conf" "$live_listen"'* ]]
}
check "the tuner follows the live pool only for the live tree without a socket handover" local_php_live_gate

# The deploy path validates the synced tree before nginx_apply_profile runs,
# so it must apply the nested-include migration first (a hand-written vhost
# may include php_xf.conf inside a location; the named location is
# server-level only and nginx -t fails otherwise).
deploy_body=$(declare -f deploy_nginx_tree)
check "the nginx deploy test migrates nested XF includes first" \
  bash -c 'a=$(grep -n "nginx_migrate_guest_cache_includes" <<<"$1" | head -1 | cut -d: -f1); b=$(grep -n "nginx_test_tree" <<<"$1" | head -1 | cut -d: -f1); [[ -n $a && -n $b && $a -lt $b ]]' _ "$deploy_body"

# A PHP include that only holds locations has no FastCGI buffers of its own:
# h5bp/php_wp.conf now includes h5bp/php_wp_handler.conf for the handler, so
# the buffer tuner must skip it instead of reporting three misses per install.
mkdir -p "$TMP/nginx-include"
cp -a "$FIXTURES/." "$TMP/nginx-include/"
printf 'location ~ \\.php$ { include h5bp/php_wp_handler.conf; }\n' \
  > "$TMP/nginx-include/h5bp/php_wp.conf"
printf 'fastcgi_pass local_php;\nfastcgi_buffer_size 1k;\nfastcgi_buffers 8 8k;\nfastcgi_busy_buffers_size 16k;\n' \
  > "$TMP/nginx-include/h5bp/php_wp_handler.conf"
tune_reset_changes
tune_nginx_configs "$TMP/nginx-include"
check "an include without fastcgi_pass is not a missed buffer tune" \
  test -z "$(printf '%s\n' "${TUNE_MISSES[@]}" | grep 'php_wp.conf' || true)"
check "the shared PHP handler fragment is still tuned" \
  not grep -q 'fastcgi_buffer_size 1k;' "$TMP/nginx-include/h5bp/php_wp_handler.conf"
# 1.22.53: the Anubis gate copies get the same buffers as php_xf.conf.
mkdir -p "$TMP/nginx-include/h5bp/anubis/available" "$TMP/nginx-include/h5bp/anubis/enabled"
for d in available enabled; do
  printf 'location @a {\n    fastcgi_pass local_php;\n    fastcgi_buffer_size 1k;\n    fastcgi_buffers 8 8k;\n    fastcgi_busy_buffers_size 16k;\n}\n' \
    > "$TMP/nginx-include/h5bp/anubis/$d/xf_server.conf"
done
tune_reset_changes
tune_nginx_configs "$TMP/nginx-include"
check "the Anubis gate copies get the tuned FastCGI buffers (available and enabled)" \
  test "$(cat "$TMP/nginx-include/h5bp/anubis/available/xf_server.conf")" = "$(cat "$TMP/nginx-include/h5bp/anubis/enabled/xf_server.conf")"
check "... and they match php_xf.conf's tuned value" \
  not grep -qE 'fastcgi_buffer(_size 1k|s 8 8k);' "$TMP/nginx-include/h5bp/anubis/enabled/xf_server.conf"

# A pool that stays on TCP must leave nginx's TCP upstream alone.
mkdir -p "$TMP/nginx-tcp"
cp -a "$FIXTURES/." "$TMP/nginx-tcp/"
OPT_PHP_SOCKET=""
tune_reset_changes
tune_nginx_configs "$TMP/nginx-tcp"
check "TCP FastCGI upstream is preserved when PHP stays on TCP" \
  grep -q '^[[:space:]]*server 127.0.0.1:9000;' "$TMP/nginx-tcp/nginx.conf"

# An active .conf file must win over an inert _conf leftover with the same zone.
mkdir -p "$TMP/active"
cp -a "$FIXTURES/." "$TMP/active/"
cat > "$TMP/active/http.d/fastcgi_cache.conf" <<'EOF'
fastcgi_cache_path /home/nginx_cache_test levels=1:2 keys_zone=fastcgicache:256m inactive=8h;
EOF
cat > "$TMP/active/http.d/fastcgi_cache_conf" <<'EOF'
fastcgi_cache_path /home/nginx_cache_test levels=1:2 keys_zone=fastcgicache:256m max_size=16g inactive=1h;
EOF
OPT_PHP_SOCKET=""
tune_reset_changes
tune_nginx_configs "$TMP/active"
# mb_to_config writes a whole GiB as G (a 4096 MB budget gives max_size=2G).
check "active fastcgi_cache.conf gains a max_size" \
  grep -qE 'keys_zone=fastcgicache:[0-9]+m max_size=[0-9]+[MG]' \
  "$TMP/active/http.d/fastcgi_cache.conf"
check "inert legacy fastcgi_cache_conf is left untouched" \
  grep -q 'max_size=16g' "$TMP/active/http.d/fastcgi_cache_conf"

# ---------------------------------------------------------------------------
# Custom cache zones in operator http.d files
# ---------------------------------------------------------------------------
mkdir -p "$TMP/custom"
cp -a "$FIXTURES/." "$TMP/custom/"
cat > "$TMP/custom/http.d/fastcgi_cache_custom.conf" <<'EOF'
fastcgi_cache_path /home/nginx_cache_custom levels=1:2 keys_zone=customcache:5120m inactive=30d;
EOF
cat > "$TMP/custom/http.d/proxy_cache_extra.conf" <<'EOF'
proxy_cache_path /home/proxy_extra levels=1:2 keys_zone=extracache:128m max_size=512g inactive=30d;
EOF
tune_reset_changes
tune_nginx_configs "$TMP/custom"
custom_zone=$(grep -oE 'keys_zone=customcache:[0-9]+m' \
  "$TMP/custom/http.d/fastcgi_cache_custom.conf" | head -n1 | sed 's/.*://; s/m$//')
check "custom 5G cache zone is capped" test "$custom_zone" -le 128
check "custom unbounded cache gains a max_size" \
  grep -qE 'keys_zone=customcache:[0-9]+m .*max_size=[0-9]+M' \
  "$TMP/custom/http.d/fastcgi_cache_custom.conf"
extra_max=$(grep -oE 'max_size=[0-9]+[mM]' \
  "$TMP/custom/http.d/proxy_cache_extra.conf" | head -n1 | sed 's/.*=//; s/[mM]$//')
check "custom proxy cache max_size is capped" test "$extra_max" -le 1024
tune_reset_changes
tune_nginx_configs "$TMP/custom"
check "custom cache zones: a second run is a no-op" test "$TUNE_DIRTY" -eq 0

# A host with only one active cache type gets the whole cache budget.
cache_mem_mb=$(mem_total_mb)
# Same RAM (cgroup-capped) and disk basis as the tuner (cache filesystem size,
# capped at 10x its free space).  The test used plain free space on /var/www: equal to the tuner's
# number only while RAM is the binding cap, so a CI runner with a small,
# fuller disk failed this check on every push.
cache_disk_mb=$(nginx_disk_free_mb)
expected_cache_nginx=$(tune_cache_total_mb "$cache_mem_mb" "$cache_disk_mb" 50 10)
expected_cache_php=$(tune_cache_total_mb "$cache_mem_mb" "$cache_disk_mb" 30 5)

mkdir -p "$TMP/xfonly/disabled"
cp -a "$FIXTURES/." "$TMP/xfonly/"
mv "$TMP/xfonly/http.d/fastcgi_cache.conf" \
   "$TMP/xfonly/http.d/fastcgi_cache_chev.conf" \
   "$TMP/xfonly/http.d/proxy_cache.conf" \
   "$TMP/xfonly/http.d/limit_req.conf" "$TMP/xfonly/disabled/"
OPT_PHP_SOCKET=""
OPT_DETECTED=(nginx)
tune_reset_changes
tune_nginx_configs "$TMP/xfonly"
check "proxy-only host gives the whole nginx-only budget to xfproxycache" \
  grep -q "max_size=$(tune_size_value "$expected_cache_nginx")" \
  "$TMP/xfonly/http.d/xf_proxy_cache.conf"

mkdir -p "$TMP/fcgionly/disabled"
cp -a "$FIXTURES/." "$TMP/fcgionly/"
mv "$TMP/fcgionly/http.d/fastcgi_cache_chev.conf" \
   "$TMP/fcgionly/http.d/proxy_cache.conf" \
   "$TMP/fcgionly/http.d/xf_proxy_cache.conf" \
   "$TMP/fcgionly/http.d/limit_req.conf" "$TMP/fcgionly/disabled/"
OPT_PHP_SOCKET=""
OPT_DETECTED=(nginx php:8.3)
tune_reset_changes
tune_nginx_configs "$TMP/fcgionly"
check "PHP-only host gives the whole nginx+PHP budget to fastcgicache" \
  grep -q "max_size=$(tune_size_value "$expected_cache_php")" \
  "$TMP/fcgionly/http.d/fastcgi_cache.conf"

# All five shipped cache paths stay defined (the repository tree carries
# them on every host); the budget follows the zones the vhosts store into.
cache_vhost_tree() { # dir, then the h5bp includes the vhost loads
  local dir=$1 inc
  shift
  mkdir -p "$dir"
  cp -a "$FIXTURES/." "$dir/"
  mkdir -p "$dir/conf.d" "$dir/h5bp/anubis/enabled"
  printf 'fastcgi_cache           fastcgicache;\n' > "$dir/h5bp/php_xf.conf"
  printf 'fastcgi_cache           fastcgicache_chev;\n' > "$dir/h5bp/php_chev_cache.conf"
  # The Anubis gate copies name other apps' zones; they must not count.
  printf 'location @x {\n    fastcgi_cache fastcgicache_chev;\n    proxy_cache proxy_cdn;\n}\n' \
    > "$dir/h5bp/anubis/enabled/server.conf"
  printf 'server {\n  listen 80 default_server;\n  return 444;\n}\n' \
    > "$dir/conf.d/1.http.default.conf"
  {
    printf 'server {\n  server_name site-a.example;\n'
    printf '  include h5bp/anubis/enabled/server*.conf;\n'
    for inc in "$@"; do printf '  include %s;\n' "$inc"; done
    printf '}\n'
  } > "$dir/conf.d/site-a.example.conf"
  if (( $# == 0 )); then rm -f "$dir/conf.d/site-a.example.conf"; fi
  return 0
}
cache_max_mb() { # file zone -> max_size in MB
  local v
  v=$(awk -v z="keys_zone=$2:" 'index($0, z) { f = 1 } f && match($0, /max_size=[0-9]+[mMgG]/) { print substr($0, RSTART + 9, RLENGTH - 9); exit }' "$1")
  case $v in
    *[gG]) printf '%s' $(( ${v%?} * 1024 )) ;;
    *[mM]) printf '%s' "${v%?}" ;;
    *) printf '0' ;;
  esac
}
cache_zone_mb() { # file zone -> keys_zone size in MB
  local v
  v=$(grep -oE "keys_zone=$2:[0-9]+m" "$1" | head -n1 || true)
  v=${v##*:}
  printf '%s' "${v%m}"
}
OPT_PHP_SOCKET=""
OPT_DETECTED=(nginx php:8.3)

cache_vhost_tree "$TMP/xfvhost" h5bp/php_xf.conf
stub_used=$(nginx_used_cache_zones "$TMP/xfvhost")
check "nginx_used_cache_zones finds the XF vhost's fastcgicache" \
  test "$stub_used" = fastcgicache
tune_reset_changes
tune_nginx_configs "$TMP/xfvhost"
check "XF vhost, all five cache paths defined: fastcgicache gets the whole budget" \
  grep -q "keys_zone=fastcgicache:[0-9]*m max_size=$(tune_size_value "$expected_cache_php") " \
  "$TMP/xfvhost/http.d/fastcgi_cache.conf"
check "XF vhost: unused fastcgicache_chev is cut to 64M" \
  test "$(cache_max_mb "$TMP/xfvhost/http.d/fastcgi_cache_chev.conf" fastcgicache_chev)" -eq 64
check "XF vhost: unused fastcgicache_chev keys_zone is 8m" \
  test "$(cache_zone_mb "$TMP/xfvhost/http.d/fastcgi_cache_chev.conf" fastcgicache_chev)" -eq 8
check "XF vhost: unused xfproxycache is cut to 64M" \
  test "$(cache_max_mb "$TMP/xfvhost/http.d/xf_proxy_cache.conf" xfproxycache)" -eq 64
check "XF vhost: unused proxy_cache and proxy_cdn are cut to 64M" \
  test "$(cache_max_mb "$TMP/xfvhost/http.d/proxy_cache.conf" proxy_cache):$(cache_max_mb "$TMP/xfvhost/http.d/proxy_cache.conf" proxy_cdn)" = 64:64
stub_report=$(printf '%s\n' "${TUNE_CHANGES[@]}")
check "XF vhost: the report names the unused zones" \
  cron_contains "$stub_report" 'no vhost uses fastcgicache_chev xfproxycache proxy_cache proxy_cdn;'
tune_reset_changes
tune_nginx_configs "$TMP/xfvhost"
check "XF vhost cache split: a second run is a no-op" test "$TUNE_DIRTY" -eq 0

cache_vhost_tree "$TMP/xfchev" h5bp/php_xf.conf h5bp/php_chev_cache.conf
tune_reset_changes
tune_nginx_configs "$TMP/xfchev"
check "XF+Chevereto vhosts: fastcgicache gets 50/75 of the budget" \
  grep -q "keys_zone=fastcgicache:[0-9]*m max_size=$(tune_size_value $(( expected_cache_php * 50 / 75 ))) " \
  "$TMP/xfchev/http.d/fastcgi_cache.conf"
check "XF+Chevereto vhosts: fastcgicache_chev gets 25/75 of the budget" \
  grep -q "keys_zone=fastcgicache_chev:[0-9]*m max_size=$(tune_size_value $(( expected_cache_php * 25 / 75 ))) " \
  "$TMP/xfchev/http.d/fastcgi_cache_chev.conf"
check "XF+Chevereto vhosts: unused xfproxycache is cut to 64M" \
  test "$(cache_max_mb "$TMP/xfchev/http.d/xf_proxy_cache.conf" xfproxycache)" -eq 64

# No vhost stores into any zone (a fresh tree): the pre-1.22.60 weighted
# split over every defined zone, untouched.
cache_vhost_tree "$TMP/novhost"
tune_reset_changes
tune_nginx_configs "$TMP/novhost"
check "no vhost uses a cache zone: fastcgicache keeps the 50/100 share" \
  grep -q "keys_zone=fastcgicache:[0-9]*m max_size=$(tune_size_value $(( expected_cache_php * 50 / 100 ))) " \
  "$TMP/novhost/http.d/fastcgi_cache.conf"
check "no vhost uses a cache zone: fastcgicache_chev keeps the 25/100 share" \
  grep -q "keys_zone=fastcgicache_chev:[0-9]*m max_size=$(tune_size_value $(( expected_cache_php * 25 / 100 ))) " \
  "$TMP/novhost/http.d/fastcgi_cache_chev.conf"

# A zone chosen by a variable can be any of them: no split at all.
cache_vhost_tree "$TMP/varzone" h5bp/php_xf.conf h5bp/php_var.conf
printf 'fastcgi_cache $stub_zone;\n' > "$TMP/varzone/h5bp/php_var.conf"
tune_reset_changes
tune_nginx_configs "$TMP/varzone"
check "a \$variable cache zone keeps the 50/100 split" \
  grep -q "keys_zone=fastcgicache:[0-9]*m max_size=$(tune_size_value $(( expected_cache_php * 50 / 100 ))) " \
  "$TMP/varzone/http.d/fastcgi_cache.conf"

# An unused zone whose directory already holds objects keeps them: live
# usage raises its max_size, and its keys_zone is not cut to 8m.
cache_vhost_tree "$TMP/xflive" h5bp/php_xf.conf
du() { # only the Chevereto cache directory holds objects (300 MB)
  case ${*: -1} in
    */nginx_cache_chev) printf '300\t%s\n' "${*: -1}" ;;
    *) printf '0\t%s\n' "${*: -1}" ;;
  esac
}
tune_reset_changes
tune_nginx_configs "$TMP/xflive"
unset -f du
check "XF vhost: an unused zone holding objects keeps a max_size above 64M" \
  test "$(cache_max_mb "$TMP/xflive/http.d/fastcgi_cache_chev.conf" fastcgicache_chev)" -gt 64
check "XF vhost: an unused zone holding objects keeps its normal keys_zone" \
  test "$(cache_zone_mb "$TMP/xflive/http.d/fastcgi_cache_chev.conf" fastcgicache_chev)" \
    -eq "$(tune_clamp $(( expected_cache_php / 8 )) 8 512)"
stub_report=$(printf '%s\n' "${TUNE_CHANGES[@]}")
check "XF vhost: a zone holding objects is not reported as unused" \
  cron_contains "$stub_report" 'no vhost uses xfproxycache proxy_cache proxy_cdn;'

# ---------------------------------------------------------------------------
# PHP pool helpers
# ---------------------------------------------------------------------------
cat > "$TMP/www.conf" <<'EOF'
[www]
pm.max_children = 5
rlimit_files = 1024
pm.max_children = 9
EOF
tune_reset_changes
tune_pool_set "$TMP/www.conf" pm.max_children 64 "test pool set"
check "tune_pool_set writes the new value" \
  grep -qx 'pm.max_children = 64' "$TMP/www.conf"
tune_pool_dedupe "$TMP/www.conf" pm.max_children rlimit_files
check "tune_pool_dedupe keeps one pm.max_children" \
  test "$(grep -c '^pm.max_children' "$TMP/www.conf")" -eq 1
check "tune_pool_dedupe keeps the value set by tune_pool_set" \
  grep -qx 'pm.max_children = 64' "$TMP/www.conf"

# --optimize keeps the managed ini performance-only.  The 1.8.39 global
# session hardening broke Joomla/Polr logins; the opt-in that replaced it
# (SETUP_PHP_SESSION_HARDENING=1) was removed in 1.22.5.
php_tune_body=$(sed -n '/^tune_php_fpm_version()/,/^}/p' "$ALL_SRC")

check "PHP optimize keeps the performance block" \
  grep -q '^memory_limit = ${memory_mb}M$' <<<"$php_tune_body"
check "PHP tuning writes no session overrides" \
  test -z "$(grep '^session\.' <<<"$php_tune_body")"
check "PHP tuning writes no cgi/expose hardening" \
  test -z "$(grep -E '^(cgi\.fix_pathinfo|expose_php|display_errors|log_errors) ' <<<"$php_tune_body")"
check "the shipped PHP template has no global session overrides" \
  test -z "$(grep '^session\.' "$ROOT/configs/php/custom_dan.ini")"
# --- audit 1.21.58: web-robustness

# 1.22.5: SETUP_PHP_JIT_HOT_* and SETUP_GZIP_LEVEL were removed.
check "--optimize no longer lists the removed knobs as tuning overrides" \
  bash -c '! sed -n "/^optimize_ignore_tuning_env()/,/^}/p" "$1" | grep -qE "SETUP_PHP_JIT_HOT|SETUP_GZIP_LEVEL"' _ "$ALL_SRC"
check "--optimize still ignores SETUP_BROTLI_LEVEL (kept)" \
  bash -c 'sed -n "/^optimize_ignore_tuning_env()/,/^}/p" "$1" | grep -q SETUP_BROTLI_LEVEL' _ "$ALL_SRC"

# --optimize refreshes a stale managed php.ini from the repo template while
# keeping the host's existing timezone.
mkdir -p "$TMP/php-ini"
cat > "$TMP/php-ini/template.ini" <<'EOF'
memory_limit = 512M
allow_url_fopen = Off
date.timezone = Asia/Manila
EOF
cat > "$TMP/php-ini/custom_dan.ini" <<'EOF'
memory_limit = 2048M
allow_url_fopen = Off
disable_functions = php_uname,curl_exec
date.timezone = Africa/Dar_es_Salaam
EOF
tune_reset_changes
sync_php_ini_template 8.3 "$TMP/php-ini/custom_dan.ini" "$TMP/php-ini/template.ini"
check "PHP optimize refreshes a stale custom_dan.ini" \
  grep -q '^memory_limit = 512M$' "$TMP/php-ini/custom_dan.ini"
check "PHP optimize removes stale disable_functions" \
  test -z "$(grep '^disable_functions' "$TMP/php-ini/custom_dan.ini")"
check "PHP optimize preserves the host timezone" \
  grep -qx 'date.timezone = Africa/Dar_es_Salaam' "$TMP/php-ini/custom_dan.ini"
check "custom_dan refresh marks configuration dirty" test "$TUNE_DIRTY" -eq 1
tune_reset_changes
sync_php_ini_template 8.3 "$TMP/php-ini/custom_dan.ini" "$TMP/php-ini/template.ini"
check "custom_dan refresh is idempotent" test "$TUNE_DIRTY" -eq 0

# An old template that still carries cgi.fix_pathinfo=0 must not be installed
# when the opt-in hardening is disabled.
cat > "$TMP/php-ini/cgi-template.ini" <<'EOF'
memory_limit = 512M
cgi.fix_pathinfo = 0
date.timezone = Asia/Manila
EOF
cat > "$TMP/php-ini/cgi-custom.ini" <<'EOF'
memory_limit = 2048M
cgi.fix_pathinfo = 0
date.timezone = Africa/Dar_es_Salaam
EOF
tune_reset_changes
sync_php_ini_template 8.3 "$TMP/php-ini/cgi-custom.ini" "$TMP/php-ini/cgi-template.ini"
check "custom_dan refresh drops global cgi.fix_pathinfo" \
  test -z "$(grep '^cgi\.fix_pathinfo' "$TMP/php-ini/cgi-custom.ini")"
check "custom_dan refresh keeps the performance block" \
  grep -qx 'memory_limit = 512M' "$TMP/php-ini/cgi-custom.ini"

check "--optimize calls the custom_dan refresh" \
  grep -q 'sync_php_ini_template "$ver"' \
  <<<"$(sed -n '/^optimize_php_services()/,/^}/p' "$ALL_SRC")"

check "default PHP template leaves cgi.fix_pathinfo unset" \
  test -z "$(grep '^cgi\.fix_pathinfo' "$ROOT/configs/php/custom_dan.ini")"

# cgi.fix_pathinfo=0 makes PHP-FPM prefer PATH_TRANSLATED.  The deployed
# includes must point it at the script, not at the empty path_info.
mkdir -p "$TMP/path-translated"
cat > "$TMP/path-translated/php_wp.conf" <<'EOF'
location ~ [^/]\.php(/|$) {
fastcgi_param HTTP_PROXY "";
fastcgi_param PATH_TRANSLATED $document_root$fastcgi_path_info;
}
EOF
tune_reset_changes
tune_fastcgi_path_translated "$TMP/path-translated/php_wp.conf"
check "PATH_TRANSLATED points at the PHP script" \
  grep -qF 'fastcgi_param PATH_TRANSLATED $document_root$fastcgi_script_name;' \
  "$TMP/path-translated/php_wp.conf"
check "PATH_TRANSLATED repair marks configuration dirty" \
  test "$TUNE_DIRTY" -eq 1
tune_reset_changes
tune_fastcgi_path_translated "$TMP/path-translated/php_wp.conf"
check "PATH_TRANSLATED repair is idempotent" test "$TUNE_DIRTY" -eq 0

check "--optimize repairs PATH_TRANSLATED in the PHP includes" \
  grep -q 'tune_fastcgi_path_translated_all "$target"' \
  <<<"$(sed -n '/^tune_nginx_configs()/,/^}/p' "$ALL_SRC")"

# Every php*.conf include is covered, including XenForo and future variants.
mkdir -p "$TMP/path-translated-all/h5bp"
for f in php.conf php_xf.conf php_xf_proxy.conf php_wp.conf php_future.conf; do
  printf 'fastcgi_param PATH_TRANSLATED $document_root$fastcgi_path_info;\n' \
    > "$TMP/path-translated-all/h5bp/$f"
done
printf '# no PHP location here\n' > "$TMP/path-translated-all/h5bp/notes.conf"
tune_reset_changes
tune_fastcgi_path_translated_all "$TMP/path-translated-all"
for f in php.conf php_xf.conf php_xf_proxy.conf php_wp.conf php_future.conf; do
  check "PATH_TRANSLATED repaired in ${f}" \
    grep -qF 'fastcgi_param PATH_TRANSLATED $document_root$fastcgi_script_name;' \
    "$TMP/path-translated-all/h5bp/$f"
done
check "PATH_TRANSLATED repair ignores unrelated includes" \
  grep -qF '# no PHP location here' "$TMP/path-translated-all/h5bp/notes.conf"
check "PATH_TRANSLATED repair covers all PHP includes" \
  test "${#TUNE_CHANGES[@]}" -eq 5
tune_reset_changes
tune_fastcgi_path_translated_all "$TMP/path-translated-all"
check "all-include PATH_TRANSLATED repair is idempotent" test "$TUNE_DIRTY" -eq 0

# ---------------------------------------------------------------------------
# Memory booked outside the service settings: ES direct memory, huge pages
# ---------------------------------------------------------------------------
esd=$TMP/esd; mkdir -p "$esd"
check "no jvm.options.d drop-in: no operator direct memory" \
  test -z "$(elasticsearch_operator_direct_mb "$esd" "$esd/no-main" 21)"
printf '%s\n' '-XX:MaxDirectMemorySize=768m' > "$esd/a.options"
printf '%s\n' '-XX:MaxDirectMemorySize=1g' > "$esd/b.options"
check "operator direct memory: the last drop-in wins (1g = 1024 MB)" \
  test "$(elasticsearch_operator_direct_mb "$esd" "$esd/no-main" 21)" = 1024
rm -f "$esd"/*.options
printf '%s\n' '17-:-XX:MaxDirectMemorySize=1048576k' > "$esd/a.options"
check "operator direct memory accepts a version prefix and k units" \
  test "$(elasticsearch_operator_direct_mb "$esd" "$esd/no-main" 21)" = 1024
printf '%s\n' '-XX:MaxDirectMemorySize=536870912' > "$esd/a.options"
check "operator direct memory in bytes is converted to MB" \
  test "$(elasticsearch_operator_direct_mb "$esd" "$esd/no-main" 21)" = 512
printf '%s\n' '# -XX:MaxDirectMemorySize=2g' > "$esd/a.options"
check "a commented MaxDirectMemorySize is ignored" \
  test -z "$(elasticsearch_operator_direct_mb "$esd" "$esd/no-main" 21)"
rm -f "$esd"/*.options
printf '%s\n' '-XX:MaxDirectMemorySize=4g' > "$esd/zz-setup-optimize.options"
check "the managed zz-setup-optimize.options is never an operator input" \
  test -z "$(elasticsearch_operator_direct_mb "$esd" "$esd/no-main" 21)"
rm -f "$esd"/*.options
printf '%s\n' '-XX:MaxDirectMemorySize=08m' > "$esd/a.options"
check "a leading zero is decimal (08m = 8 MB), never an octal or an abort" \
  test "$(elasticsearch_operator_direct_mb "$esd" "$esd/no-main" 21)" = 8
printf '%s\n' '-XX:MaxDirectMemorySize=1g' '9-16:-XX:MaxDirectMemorySize=4g' '8:-XX:MaxDirectMemorySize=6g' > "$esd/a.options"
check "a JDK-version line for another JDK is skipped (JDK 21: 1 GB stays)" \
  test "$(elasticsearch_operator_direct_mb "$esd" "$esd/no-main" 21)" = 1024
printf '%s\n' '17-:-XX:MaxDirectMemorySize=2g' >> "$esd/a.options"
check "an open JDK range that includes the running JDK applies (17-:)" \
  test "$(elasticsearch_operator_direct_mb "$esd" "$esd/no-main" 21)" = 2048
rm -f "$esd"/*.options
printf '%s\n' '-Xms2g' '-XX:MaxDirectMemorySize=4g' > "$esd/main.jvm"
check "the main jvm.options is read (an ES 7-era host keeps its ceiling there)" \
  test "$(elasticsearch_operator_direct_mb "$esd" "$esd/main.jvm" 21)" = 4096
printf '%s' '-XX:MaxDirectMemorySize=512m' > "$esd/b.options"
check "a drop-in overrides the main file, even without a final newline" \
  test "$(elasticsearch_operator_direct_mb "$esd" "$esd/main.jvm" 21)" = 512
rm -f "$esd"/*.options "$esd/main.jvm"
printf 'JAVA_VERSION="23.0.2"\n' > "$esd/release"
check "the bundled JDK major is read from its release file" \
  test "$(elasticsearch_jdk_major "$esd/release")" = 23
check "an unknown JDK counts as 21" test "$(elasticsearch_jdk_major "$esd/none")" = 21
for args in '512 0 0:256' '913 0 0:457' '1000 0 0:500' '512 0 206:50' '512 0 300:0' '2048 1024 0:1024'; do
  # shellcheck disable=SC2086
  check "es_direct_booked_mb ${args%%:*} = ${args##*:}" \
    test "$(es_direct_booked_mb ${args%%:*})" = "${args##*:}"
done
hp_case() { # ram predicate container -> MB
  (
    hp_php=$2 hp_ct=$3
    hugepages_php_present() { (( hp_php )); }
    host_is_container() { (( hp_ct )); }
    hugepages_reserved_mb "$1"
  ) 2>/dev/null
}
check "huge pages booked on a 128 GB host with PHP: 592 MB" test "$(hp_case 131072 1 0)" = 592
check "huge pages booked on a 62 GB host with PHP: 592 MB" test "$(hp_case 63488 1 0)" = 592
check "huge pages booked on a 4 GB host with PHP: 304 MB" test "$(hp_case 4096 1 0)" = 304
check "no huge pages below the 4 GB class (3400 MB)" test "$(hp_case 3400 1 0)" = 0
check "no huge pages without PHP" test "$(hp_case 131072 0 0)" = 0
check "no huge pages booked in a container" test "$(hp_case 131072 1 1)" = 0
check "the booking is the sysctl reservation (pages x 2 MB)" \
  test "$(hp_case 27812 1 0)" -eq $(( $(sysctl_hugepages_target 27812 1) * 2 ))
check "configure_sysctl and the plan share one PHP predicate" \
  bash -c 'b=$(sed -n "/^configure_sysctl()/,/^}/p" "$1"); grep -q hugepages_php_present <<<"$b" && ! grep -qF -- "-d /etc/php" <<<"$b"' _ "$ROOT/lib/os.sh"
check "the plan books from the helpers, never the live HugePages count" \
  bash -c 'b=$(sed -n "/^plan_memory_budget()/,/^}/p" "$1"); grep -q hugepages_reserved_mb <<<"$b" && grep -q es_direct_booked_mb <<<"$b" && ! grep -qE "nr_hugepages|HugePages_Total" <<<"$b"' _ "$ROOT/lib/optimize.sh"
check "write_es_jvm_options never writes MaxDirectMemorySize (booked, not capped)" \
  bash -c '! sed -n "/^write_es_jvm_options()/,/^}/p" "$1" | grep -q MaxDirectMemorySize' _ "$ROOT/lib/service-optimizers.sh"

# ---------------------------------------------------------------------------
# Shared memory budget
# ---------------------------------------------------------------------------
# Keep these tests independent of any PHP-FPM pool that happens to run on the
# machine executing the suite; the real helper measures the live pool, and a
# fixed 96 MB keeps the arithmetic asserted below stable.
php_primary_version() { printf '8.4'; }
php_worker_allowance_mb() { printf '96'; }
effective_cpus() { printf '16'; }
mem_total_mb() { printf '131072'; }
mariadb_data_size_mb() { printf '0'; }
mariadb_current_pool_mb() { printf '0'; }
elasticsearch_data_size_mb() { printf '0'; }
elasticsearch_current_heap_mb() { printf '0'; }
valkey_live_used_mb() { return 0; }
mariadb_data_dir_size_mb() { printf '0'; }
# No current maxmemory and no installed cache by default: the planner then
# never probes the machine running the suite (the cache-guard tests below
# set these explicitly).
valkey_current_maxmemory_mb() { printf '0'; }
valkey_policy_evicts() { printf '1'; }
valkey_active_conf() { :; }
elasticsearch_data_dir_size_mb() { printf '0'; }
valkey_data_size_mb() { printf '0'; }
# The suite runs on servers that have /etc/php and Elasticsearch drop-ins:
# no huge pages and no operator direct memory unless a case sets them.
hugepages_php_present() { return 1; }
host_is_container() { return 1; }
elasticsearch_operator_direct_mb() { :; }
OPT_DETECTED=(nginx php:8.4 mariadb valkey elastic)
plan_memory_budget
check "PHP budget is at most 50% of RAM" \
  test "$OPT_PHP_BUDGET_MB" -le $(( 131072 * 50 / 100 ))
check "service budgets stay under 95% of RAM" \
  test $(( OPT_PHP_BUDGET_MB + OPT_MARIADB_BUDGET_MB + OPT_VALKEY_BUDGET_MB + OPT_ES_BUDGET_MB + OPT_ES_DIRECT_BOOKED_MB + OPT_HUGEPAGES_MB )) \
       -le $(( 131072 * 95 / 100 ))
check "all fixed budgets are positive" \
  test "$OPT_MARIADB_BUDGET_MB" -gt 0 -a "$OPT_VALKEY_BUDGET_MB" -gt 0 -a "$OPT_ES_BUDGET_MB" -gt 0

# A redis-server package left serving (the "redis" tag) is never tuned, but
# its memory is reserved read-only: its live maxmemory verbatim, else the
# Valkey floor.  No tag, no reservation.
OPT_DETECTED=(nginx php:8.4 mariadb redis)
out=$( redis_live_maxmemory_mb() { printf '777'; }; plan_memory_budget >/dev/null 2>&1; printf '%s' "$OPT_VALKEY_BUDGET_MB" )
check "a serving redis-server reserves its live maxmemory" test "$out" = 777
out=$( redis_live_maxmemory_mb() { return 1; }; plan_memory_budget >/dev/null 2>&1; printf '%s' "$OPT_VALKEY_BUDGET_MB" )
check "an unreadable redis-server maxmemory reserves the Valkey floor" \
  test "$out" = "$(valkey_floor_mb 131072)"
OPT_DETECTED=(nginx php:8.4 mariadb)
out=$( redis_live_maxmemory_mb() { printf '777'; }; plan_memory_budget >/dev/null 2>&1; printf '%s' "$OPT_VALKEY_BUDGET_MB" )
check "no cache tag, no cache reservation" test "$out" = 0
OPT_DETECTED=(nginx php:8.4)
nc_php=$(nginx_cache_budget_mb 3815 57000)
OPT_DETECTED=(nginx php:8.4 valkey)
nc_valkey=$(nginx_cache_budget_mb 3815 57000)
OPT_DETECTED=(nginx php:8.4 redis)
nc_redis=$(nginx_cache_budget_mb 3815 57000)
check "the redis tag counts as a cache for the nginx cache budget (same as valkey)" \
  test "$nc_redis" = "$nc_valkey" -a "$nc_redis" = 768
check "... and differs from nginx+PHP without a cache" \
  test "$nc_redis" != "$nc_php"
OPT_DETECTED=(nginx redis)
check "nginx with only a serving redis-server is not nginx-only (25%, not 50%)" \
  test "$(nginx_cache_budget_mb 3815 57000)" = 768
OPT_DETECTED=(nginx php:8.4 mariadb valkey elastic)

# A live pool no longer overrides the plan: every host gets 2 workers per
# logical CPU, which is what makes the install and --optimize results
# identical on a host whose pool was sized by hand.
mem_total_mb() { printf '65536'; }
php_pool_max_children() { printf '128'; }
OPT_DETECTED=(nginx php:8.3 mariadb valkey elastic)
plan_memory_budget
check "PHP budget follows 2 workers per CPU, not the live pool" \
  test "$OPT_PHP_BUDGET_MB" -eq $(( 32 * 96 ))
check "PHP budget is still capped at 50% of RAM" \
  test "$OPT_PHP_BUDGET_MB" -le $(( 65536 * 50 / 100 ))
check "Valkey enables the shared cache budget" \
  test "$OPT_VALKEY_BUDGET_MB" -gt 0
check "PHP-first plan stays inside the 80% budget" \
  test $(( OPT_PHP_BUDGET_MB + OPT_MARIADB_BUDGET_MB + OPT_VALKEY_BUDGET_MB + OPT_ES_BUDGET_MB + OPT_ES_DIRECT_BOOKED_MB + OPT_HUGEPAGES_MB )) \
       -le $(( 65536 * 80 / 100 ))

# The planner uses the same 2-per-CPU floor as tune_php_fpm_version().
php_pool_max_children() { printf '6'; }
mariadb_data_size_mb() { printf '20000'; }
elasticsearch_data_size_mb() { printf '0'; }
OPT_DETECTED=(nginx php:8.3 mariadb)
plan_memory_budget
check "PHP budget uses the 2-per-CPU floor" \
  test "$OPT_PHP_BUDGET_MB" -eq $(( 32 * 96 ))
check "MariaDB gets the remaining budget after the PHP floor" \
  test "$OPT_MARIADB_BUDGET_MB" -gt 0

# Restore the 128-worker context used by the database/index cases below.
php_pool_max_children() { printf '128'; }
OPT_DETECTED=(nginx php:8.3 mariadb valkey elastic)

# The buffer pool is sized from the live data+index size plus 5% for growth
# (a working-set cache, not a mirror of the database).  Since 1.22.22 the
# whole database fits whenever the shared 80% budget allows, beside PHP,
# the cache and search (operator rule); it is trimmed only when they do not
# all fit.
# A 20 GB database therefore gets 21 GB (the cap is not reached on 64 GB).
mariadb_data_size_mb() { printf '20000'; }
plan_memory_budget
check "live pool is data+5% for a 20 GB database" \
  test "$OPT_MARIADB_BUDGET_MB" -eq 21000
check "database-fit plan stays inside the 80% budget" \
  test $(( OPT_PHP_BUDGET_MB + OPT_MARIADB_BUDGET_MB + OPT_VALKEY_BUDGET_MB + OPT_ES_BUDGET_MB + OPT_ES_DIRECT_BOOKED_MB + OPT_HUGEPAGES_MB )) \
       -le $(( 65536 * 80 / 100 ))

# Measured regression guard: a pool smaller than the working set turns random
# reads into disk I/O.  On the audit host a 935 MB table answered 71 k point
# queries/s with a 128 MB pool and 92% physical reads, 212 k/s with a pool
# that held the table (1.7 GB) and none.  A 935 MB database must therefore
# get a pool of at least its own size.
mem_total_mb() { printf '25600'; }
mariadb_current_pool_mb() { printf '0'; }
mariadb_data_size_mb() { printf '935'; }
OPT_DETECTED=(nginx php:8.5 mariadb)
plan_memory_budget
check "a 935 MB database is not under-sized" \
  test "$OPT_MARIADB_BUDGET_MB" -eq 981

# An empty database cannot be sized from data; the RAM-proportional floor
# gives the pool room before the next --optimize.  A live database with only
# a few MB of rows gets the 128 MB operational minimum instead.
mem_total_mb() { printf '262144'; }
mariadb_current_pool_mb() { printf '0'; }
mariadb_data_size_mb() { printf '81'; }
elasticsearch_data_size_mb() { printf '0'; }
php_pool_max_children() { printf '128'; }
OPT_DETECTED=(nginx php:8.4 mariadb valkey elastic)
plan_memory_budget
check "tiny live database uses the 128 MB minimum" \
  test "$OPT_MARIADB_BUDGET_MB" -eq 128
check "tiny database stays far below RAM/4" \
  test "$OPT_MARIADB_BUDGET_MB" -le $(( 262144 / 4 ))
check "tiny database floor stays inside the 80% budget" \
  test $(( OPT_PHP_BUDGET_MB + OPT_MARIADB_BUDGET_MB + OPT_VALKEY_BUDGET_MB + OPT_ES_BUDGET_MB + OPT_ES_DIRECT_BOOKED_MB + OPT_HUGEPAGES_MB )) \
       -le $(( 262144 * 80 / 100 ))

# Restore the 64 GB context for the oversized-database cases below.
mem_total_mb() { printf '65536'; }
mariadb_current_pool_mb() { printf '0'; }
php_pool_max_children() { printf '128'; }
OPT_DETECTED=(nginx php:8.3 mariadb valkey elastic)
# The database/heap assertions below are about the data tiers, so pin a small
# CPU count: the PHP pool now reserves 2 workers per logical CPU, and a large
# PHP floor would legitimately trim the database share on this 64 GB host.
effective_cpus() { printf '2'; }

# A 40 GB database on a 64 GB host with PHP, Valkey and Elasticsearch: the
# budget has room, so the whole database fits (1.22.22: it was capped at
# half of RAM, 32768 MB).
mariadb_data_size_mb() { printf '40960'; }
plan_memory_budget
check "a 40 GB database fits its pool beside PHP, Valkey and Elasticsearch (40960 + 5% = 43008 MB)" \
  test "$OPT_MARIADB_BUDGET_MB" -eq 43008
check "the fitted pool keeps the plan inside the 80% budget" \
  test $(( OPT_PHP_BUDGET_MB + OPT_MARIADB_BUDGET_MB + OPT_VALKEY_BUDGET_MB + OPT_ES_BUDGET_MB + OPT_ES_DIRECT_BOOKED_MB + OPT_HUGEPAGES_MB )) \
       -le $(( 65536 * 80 / 100 ))

# A pool far above the data+5% target is shrunk to it (online, no restart):
# the RAM it held beyond the data was booked for nothing.
mem_total_mb() { printf '262144'; }
mariadb_current_pool_mb() { printf '100000'; }
mariadb_data_size_mb() { printf '73599'; }
elasticsearch_data_size_mb() { printf '0'; }
OPT_DETECTED=(nginx php:8.4 mariadb valkey)
plan_memory_budget
check "a live pool far above data+5% shrinks to it (73599 MB + 5% = 77278 MB)" \
  test "$OPT_MARIADB_BUDGET_MB" -eq 77278
check "a shrunk pool is not marked as preserved" \
  test "$OPT_MARIADB_KEPT_MB" -eq 0
check "data-sized pool keeps the plan inside the 80% budget" \
  test $(( OPT_PHP_BUDGET_MB + OPT_MARIADB_BUDGET_MB + OPT_VALKEY_BUDGET_MB + OPT_ES_BUDGET_MB + OPT_ES_DIRECT_BOOKED_MB + OPT_HUGEPAGES_MB )) \
       -le $(( 262144 * 80 / 100 ))

# A pool within one 5% step plus one 128 MB chunk of the target is kept, so
# a few MB of data growth does not resize the pool on every run.
mariadb_current_pool_mb() { printf '81000'; }
plan_memory_budget
check "a live pool inside the keep band (81000 <= 77278 + 3863 + 128) is kept" \
  test "$OPT_MARIADB_BUDGET_MB:$OPT_MARIADB_KEPT_MB" = 81000:81000
mariadb_current_pool_mb() { printf '81300'; }
plan_memory_budget
check "a live pool just above the keep band shrinks to data+5%" \
  test "$OPT_MARIADB_BUDGET_MB:$OPT_MARIADB_KEPT_MB" = 77278:0
mariadb_current_chunk_mb() { printf '1024'; }
plan_memory_budget
check "a 1 GB live chunk widens the keep band (81300 MB is kept, no resize every run)" \
  test "$OPT_MARIADB_BUDGET_MB:$OPT_MARIADB_KEPT_MB" = 81300:81300
mariadb_current_chunk_mb() { printf '0'; }

# A live pool far above the plan is reduced (here by the data+5% rule; the
# 80%-of-RAM plan stays the hard ceiling either way).
mariadb_current_pool_mb() { printf '250000'; }
plan_memory_budget
check "pool above the shared budget is capped" \
  test "$OPT_MARIADB_BUDGET_MB" -lt 209715
check "capped pool is not marked as preserved" \
  test "$OPT_MARIADB_KEPT_MB" -eq 0

# A database larger than the shared budget receives the capped pool.
mariadb_current_pool_mb() { printf '0'; }
mariadb_data_size_mb() { printf '300000'; }
plan_memory_budget
# 207634 = 207698 before 1.22.36 minus the 64 MB query cache, now booked
# with the other non-pool memory.
check "a database larger than the shared budget gets all the budget leaves beside its non-pool memory (207634 MB, not half of RAM)" \
  test "$OPT_MARIADB_BUDGET_MB" -eq 207634
check "capped data-sized plan still fits the 80% budget" \
  test $(( OPT_PHP_BUDGET_MB + OPT_MARIADB_BUDGET_MB + OPT_VALKEY_BUDGET_MB + OPT_ES_BUDGET_MB + OPT_ES_DIRECT_BOOKED_MB + OPT_HUGEPAGES_MB )) \
       -le $(( 262144 * 80 / 100 ))

# 1.22.22 review: a database larger than its share (64 GB host, PHP + Valkey,
# 60 GB of data) books MariaDB's non-pool memory from the pool's share, so
# tmp_table_size keeps its RAM-scaled size and nothing spills into the OS
# margin; and the trimmed pool is not resized when PHP's measured worker
# allowance moves between runs.
mem_total_mb() { printf '65536'; }
effective_cpus() { printf '8'; }
php_pool_max_children() { printf '0'; }
mariadb_current_pool_mb() { printf '0'; }
mariadb_data_size_mb() { printf '60000'; }
elasticsearch_data_size_mb() { printf '0'; }
OPT_DETECTED=(nginx php:8.3 mariadb valkey)
plan_memory_budget
check "a trimmed pool leaves MariaDB its non-pool memory (no tmp_table_size cap)" \
  test "${OPT_MARIADB_TMP_CAP_MB:-0}" -eq 0
check "... and nothing of it spills into the OS margin" \
  test "${OPT_MARIADB_NONPOOL_SHORT_MB:-0}" -eq 0
check "... the pool is trimmed below data+5% (the database does not fit beside PHP and Valkey)" \
  test "$OPT_MARIADB_BUDGET_MB" -lt 63000
check "... and the plan stays inside the 80% budget" \
  test $(( OPT_PHP_BUDGET_MB + OPT_MARIADB_BUDGET_MB + OPT_VALKEY_BUDGET_MB + OPT_ES_BUDGET_MB + OPT_ES_DIRECT_BOOKED_MB + OPT_HUGEPAGES_MB )) \
       -le $(( 65536 * 80 / 100 ))
trimmed_first=$OPT_MARIADB_BUDGET_MB
mariadb_current_pool_mb() { printf '%s' "$trimmed_first"; }
out=$( php_worker_allowance_mb() { printf '96'; }; plan_memory_budget >/dev/null 2>&1; printf '%s:%s' "$OPT_MARIADB_BUDGET_MB" "$OPT_MARIADB_KEPT_MB" )
check "a trimmed live pool is kept when the worker allowance moves (no resize every run)" \
  test "$out" = "$trimmed_first:$trimmed_first"
mariadb_current_pool_mb() { printf '0'; }

# A MariaDB-only host reserves no PHP budget; the database pool is funded first.
mem_total_mb() { printf '65536'; }
php_pool_max_children() { printf '0'; }
mariadb_current_pool_mb() { printf '0'; }
mariadb_data_size_mb() { printf '60000'; }
OPT_DETECTED=(mariadb)
plan_memory_budget
check "MariaDB-only host reserves no PHP budget" \
  test "$OPT_PHP_BUDGET_MB" -eq 0
# 60 GB + 5% = 63 GB, above the 80%-of-64-GB cap (52 428 MB).
check "MariaDB-only host caps a 60 GB database at 80% of RAM" \
  test "$OPT_MARIADB_BUDGET_MB" -eq 52428

# Unknown data size (query failed) on a live service is treated like an empty
# database: the 128 MB minimum, never a RAM-sized guess.
mariadb_data_size_mb() { printf ''; }
OPT_DETECTED=(mariadb)
plan_memory_budget
check "MariaDB-only unknown data uses the 128 MB minimum" \
  test "$OPT_MARIADB_BUDGET_MB" -eq 128

# Valkey gets a larger share when no database/search tier shares the host.
mariadb_data_size_mb() { printf '0'; }
OPT_DETECTED=(valkey)
plan_memory_budget
check "Valkey-only empty cache uses the RAM floor (RAM/64, 128 MB..1 GB)" \
  test "$OPT_VALKEY_BUDGET_MB" -eq "$(valkey_floor_mb "$(mem_total_mb)")"
php_pool_max_children() { printf '128'; }
OPT_DETECTED=(nginx php:8.3 valkey)
plan_memory_budget
check "nginx+PHP+Valkey empty cache uses the RAM floor" \
  test "$OPT_VALKEY_BUDGET_MB" -eq "$(valkey_floor_mb "$(mem_total_mb)")"

# Elasticsearch-only fallback when the index size cannot be measured.
elasticsearch_data_size_mb() { printf ''; }
elasticsearch_current_heap_mb() { printf '0'; }
OPT_DETECTED=(elastic)
plan_memory_budget
check "Elasticsearch-only unknown index uses the 512 MB minimum" \
  test "$OPT_ES_BUDGET_MB" -eq 512

# A reachable but empty cluster is a measurement, not a failure: start from a
# RAM-scaled floor (total/16, 512 MB..4 GB) and give the spare budget to the
# only consumer.  This host is 64 GB, so the 50% heap cap applies.
elasticsearch_data_size_mb() { printf '0'; }
OPT_DETECTED=(elastic)
plan_memory_budget
check "measured empty Elasticsearch-only host uses the 512 MB minimum" \
  test "$OPT_ES_BUDGET_MB" -eq 512

mariadb_current_pool_mb() { printf '0'; }
mariadb_data_size_mb() { printf '20000'; }
php_pool_max_children() { printf '128'; }
mem_total_mb() { printf '65536'; }
OPT_DETECTED=(nginx php:8.3 mariadb valkey elastic)

# Elasticsearch heap follows a quarter of the live index store (the page
# cache serves the index), rounded up to 512 MB, within 25% of RAM.
mariadb_data_size_mb() { printf '20000'; }
elasticsearch_data_size_mb() { printf '4096'; }
elasticsearch_current_heap_mb() { printf '0'; }
plan_memory_budget
check "small Elasticsearch index uses store/4" \
  test "$OPT_ES_BUDGET_MB" -eq 1024
check "Elasticsearch index size is recorded" \
  test "$OPT_ES_SIZE_MB" -eq 4096

elasticsearch_data_size_mb() { printf '20000'; }
plan_memory_budget
check "large Elasticsearch index gets store/4 rounded to 512 MB" \
  test "$OPT_ES_BUDGET_MB" -eq 5120
check "Elasticsearch heap stays within 25% of RAM" \
  test "$OPT_ES_BUDGET_MB" -le $(( 65536 * 25 / 100 ))
check "Elasticsearch plan stays inside the 80% budget" \
  test $(( OPT_PHP_BUDGET_MB + OPT_MARIADB_BUDGET_MB + OPT_VALKEY_BUDGET_MB + OPT_ES_BUDGET_MB + OPT_ES_DIRECT_BOOKED_MB + OPT_HUGEPAGES_MB )) \
       -le $(( 65536 * 80 / 100 ))

# A huge index is capped at the 31 GB compressed-oops ceiling.
mem_total_mb() { printf '262144'; }
OPT_DETECTED=(nginx php:8.4 elastic)
elasticsearch_data_size_mb() { printf '200000'; }
plan_memory_budget
check "Elasticsearch heap is capped at 31 GB" \
  test "$OPT_ES_BUDGET_MB" -eq 31744
check "Elasticsearch index size is recorded for huge stores" \
  test "$OPT_ES_SIZE_MB" -eq 200000

# The heap is also capped at 25% of RAM on a small host.
mem_total_mb() { printf '8192'; }
elasticsearch_data_size_mb() { printf '40000'; }
plan_memory_budget
check "Elasticsearch heap is capped at 25% of RAM" \
  test "$OPT_ES_BUDGET_MB" -eq 2048

# A live heap grossly above the store target is reduced so the freed RAM can
# serve the other tiers.
mem_total_mb() { printf '65536'; }
OPT_DETECTED=(nginx php:8.4 mariadb valkey elastic)
mariadb_data_size_mb() { printf '20000'; }
elasticsearch_data_size_mb() { printf '13000'; }
elasticsearch_current_heap_mb() { printf '20000'; }
plan_memory_budget
check "oversized Elasticsearch heap is reduced to store/4" \
  test "$OPT_ES_BUDGET_MB" -eq 3584
check "shrunk Elasticsearch heap is not marked as preserved" \
  test "$OPT_ES_KEPT_MB" -eq 0

# Small statistics drift must not change the heap on every run.
elasticsearch_current_heap_mb() { printf '3600'; }
plan_memory_budget
check "Elasticsearch statistics drift keeps the live heap" \
  test "$OPT_ES_BUDGET_MB" -eq 3600
# 1.22.53: a store hovering at a 2 GB boundary moved the target one 512 MB
# step back and forth; a live heap on the grid one step above is kept, one
# step below (or two above) is not.
elasticsearch_current_heap_mb() { printf '4096'; }
plan_memory_budget
check "Elasticsearch heap one 512 MB step above the target is kept" \
  test "$OPT_ES_BUDGET_MB:$OPT_ES_KEPT_MB" = 4096:4096
elasticsearch_current_heap_mb() { printf '3072'; }
plan_memory_budget
check "Elasticsearch heap one step below the target grows to it" \
  test "$OPT_ES_BUDGET_MB:$OPT_ES_KEPT_MB" = 3584:0
elasticsearch_current_heap_mb() { printf '4608'; }
plan_memory_budget
check "Elasticsearch heap two steps above the target is reduced" \
  test "$OPT_ES_BUDGET_MB:$OPT_ES_KEPT_MB" = 3584:0

# A heap that would exceed the shared budget is capped.
mem_total_mb() { printf '65536'; }
OPT_DETECTED=(nginx php:8.3 mariadb valkey elastic)
mariadb_data_size_mb() { printf '40000'; }
elasticsearch_data_size_mb() { printf '4096'; }
elasticsearch_current_heap_mb() { printf '30000'; }
plan_memory_budget
check "Elasticsearch heap is capped to store/4" \
  test "$OPT_ES_BUDGET_MB" -eq 1024
# Restore the CPU stub for the sections that follow.
effective_cpus() { printf '16'; }

elasticsearch_current_heap_mb() { printf '0'; }
elasticsearch_data_size_mb() { printf '0'; }
mariadb_data_size_mb() { printf '20000'; }
OPT_DETECTED=(nginx php:8.3 mariadb valkey elastic)

# ---------------------------------------------------------------------------
# Install / --optimize parity
# ---------------------------------------------------------------------------
# A fresh install must reserve the same PHP budget as --optimize does on the
# host it just built; otherwise the database/search tiers are sized from two
# different numbers (and the heap changes on the first --optimize run).
nproc() { printf '16'; }
mem_total_mb() { printf '27812'; }
php_pool_max_children() { printf '32'; }
php_worker_allowance_mb() { printf '64'; }
php_primary_version() { printf '8.5'; }
mariadb_data_size_mb() { printf '0'; }
mariadb_current_pool_mb() { printf '0'; }
elasticsearch_data_size_mb() { printf '0'; }
elasticsearch_current_heap_mb() { printf '0'; }

# ENABLED is "declare -A" in lib/cli.sh (sourced at run time): the keys are
# strings, not arithmetic variables (ShellCheck 0.11 reads them as such).
# shellcheck disable=SC2154
ENABLED=([nginx]=1 [php]=1 [mariadb]=1 [valkey]=1 [elastic]=1)
plan_install_budget
install_php_budget=$OPT_PHP_BUDGET_MB
install_children=$OPT_PHP_CHILDREN
install_es_budget=$OPT_ES_BUDGET_MB
check "install plan derives the same worker count as the tuner" \
  test "$install_children" -eq 32
check "install plan reserves 64 MB per fresh worker, not 96 MB" \
  test "$install_php_budget" -eq $(( 32 * 64 ))
# --- audit 1.21.58: planner

# Adding PHP/MariaDB to an installed nginx without --nginx leaves the
# nginx-only cache budget in place until --optimize: the run says so (c10).
nginx_gap_case() {
  (
    detect_installed_services() { OPT_DETECTED=(nginx); }
    plan_memory_budget() { :; }
    memory_plan_summary() { :; }
    info() { :; }
    warn() { printf 'WARN %s\n' "$*"; }
    mem_total_mb() { printf '32768'; }
    nginx_disk_free_mb() { printf '400000'; }
    ENABLED=()
    ENABLED[php]=1
    ENABLED[mariadb]=1
    [[ ${1:-0} == 1 ]] && ENABLED[nginx]=1
    plan_install_budget 2>&1
    printf '\n'
  )
}
check "install: adding PHP/MariaDB to an nginx host warns that the cache keeps its nginx-only size" \
  bash -c 'grep -q "nginx cache budget stays at" <<<"$1"' _ "$(nginx_gap_case 0)"
check "install: no cache warning when --nginx is part of the run" \
  bash -c '! grep -q "nginx cache budget stays at" <<<"$1"' _ "$(nginx_gap_case 1)"
unset -f nginx_gap_case

# A --mariadb run on a host whose PHP was installed without a local database
# leaves the 1.5-per-CPU pool until --optimize: the run says so (1.21.68).
php_db_gap_case() { # live-pool php-enabled -> warnings
  (
    unset SETUP_PHP_WORKERS_PER_CPU
    detect_installed_services() { OPT_DETECTED=(nginx php:8.5); }
    plan_memory_budget() { :; }
    memory_plan_summary() { :; }
    info() { :; }
    warn() { printf 'WARN %s\n' "$*"; }
    mem_total_mb() { printf '32768'; }
    nginx_disk_free_mb() { printf '400000'; }
    effective_cpus() { printf '12'; }
    storage_class() { printf 'ssd'; }
    host_server_type() { printf 'dedi'; }
    host_has_local_db() { return 0; }
    php_pool_max_children() { printf '%s' "$stub_pool"; }
    stub_pool=$1
    ENABLED=()
    ENABLED[mariadb]=1
    [[ ${2:-0} == 1 ]] && ENABLED[php]=1
    plan_install_budget 2>&1
    printf '\n'
  )
}
check "install: --mariadb on a PHP host with an 18-worker pool says the pool stays until --optimize (plan 12)" \
  bash -c 'grep -q "PHP-FPM keeps 18 workers .* sets 12 " <<<"$1"' _ "$(php_db_gap_case 18 0)"
check "install: no PHP pool warning when the pool already matches the plan" \
  bash -c '! grep -q "PHP-FPM keeps" <<<"$1"' _ "$(php_db_gap_case 12 0)"
check "install: no PHP pool warning when --php is part of the run" \
  bash -c '! grep -q "PHP-FPM keeps" <<<"$1"' _ "$(php_db_gap_case 18 1)"
unset -f php_db_gap_case

# The same host, now sized by --optimize after the install ran (live pool of
# 32 workers measured at the 64 MB floor).
OPT_DETECTED=(nginx php:8.5 mariadb valkey elastic)
plan_memory_budget
check "install and --optimize reserve the same PHP budget" \
  test "$OPT_PHP_BUDGET_MB" -eq "$install_php_budget"
check "install and --optimize use the same worker count" \
  test "$OPT_PHP_CHILDREN" -eq "$install_children"
check "install and --optimize round the heap the same way" \
  test "$OPT_ES_BUDGET_MB" -eq "$install_es_budget"
check "Elasticsearch heap is a 512 MB multiple" \
  test $(( install_es_budget % 512 )) -eq 0

# ---------------------------------------------------------------------------
# Single-node Elasticsearch replica detection
# ---------------------------------------------------------------------------
check "single-node yellow replica issue is detected" \
  elasticsearch_single_node_replica_issue \
    '{"status":"yellow","number_of_nodes":1,"unassigned_shards":1,"unassigned_primary_shards":0}'
if elasticsearch_single_node_replica_issue \
     '{"status":"green","number_of_nodes":1,"unassigned_shards":0,"unassigned_primary_shards":0}'; then
  t_fail "green cluster is not treated as a replica issue"
else
  t_pass "green cluster is not treated as a replica issue"
fi
if elasticsearch_single_node_replica_issue \
     '{"status":"yellow","number_of_nodes":2,"unassigned_shards":1,"unassigned_primary_shards":0}'; then
  t_fail "multi-node yellow cluster is not auto-modified"
else
  t_pass "multi-node yellow cluster is not auto-modified"
fi
if elasticsearch_single_node_replica_issue \
     '{"status":"yellow","number_of_nodes":1,"unassigned_shards":1,"unassigned_primary_shards":1}'; then
  t_fail "unassigned primary shard is not treated as a replica issue"
else
  t_pass "unassigned primary shard is not treated as a replica issue"
fi

# Red health names the indices whose primary is unassigned (a live host's
# red came from two 2024 system data streams, every application index fine).
esred_shards='site_f_example                                  0 r UNASSIGNED
.ds-ilm-history-7-2024.12.03-000002           0 p UNASSIGNED
site_b_net                                  0 p STARTED
.ds-.logs-deprecation.elasticsearch-default-2024.11.26-000001 0 p UNASSIGNED
.ds-ilm-history-7-2024.12.03-000002           1 p UNASSIGNED'
check "unassigned primaries: only primaries, de-duplicated, sorted" \
  test "$(awk '{print $1, $3, $4}' <<<"$esred_shards" | elasticsearch_unassigned_primary_indices | tr '\n' ' ')" \
       = ".ds-.logs-deprecation.elasticsearch-default-2024.11.26-000001 .ds-ilm-history-7-2024.12.03-000002 "
esred_run() {
  (
    ESRED_SHARDS=$1
    elasticsearch_http_url() { printf 'http://127.0.0.1:9200'; }
    elasticsearch_wait_primaries() { :; }
    curl() {
      case "$*" in
        *_cluster/health*) printf '%s' '{"status":"red","number_of_nodes":1,"unassigned_shards":6,"unassigned_primary_shards":2}' ;;
        *_cat/shards*) printf '%s\n' "$ESRED_SHARDS" ;;
        *) return 22 ;;
      esac
    }
    OPT_REPORT=()
    elasticsearch_fix_single_node_replicas
    printf '%s\n' "${OPT_REPORT[@]}"
  )
}
out=$(esred_run "$(awk '{print $1, $3, $4}' <<<"$esred_shards")")
check "red health report names the indices with an unassigned primary" \
  grep -qF 'Cluster health: red; unassigned primary shard(s) in: .ds-.logs-deprecation.elasticsearch-default-2024.11.26-000001, .ds-ilm-history-7-2024.12.03-000002.' <<<"$out"
check "red health report leaves the cluster unchanged and points at allocation/explain" \
  bash -c 'grep -q "_cluster/allocation/explain" <<<"$1" && grep -q "(left unchanged)" <<<"$1"' _ "$out"
out=$(esred_run "$(for i in 1 2 3 4 5 6 7; do printf 'idx%s p UNASSIGNED\n' "$i"; done)")
check "red health report caps the list at five and counts the rest" \
  grep -qF 'idx1, idx2, idx3, idx4, idx5 (+2 more).' <<<"$out"
out=$(esred_run "")
check "red health without a shard list keeps the generic line" \
  grep -qF 'Cluster health: red (not a single-node replica issue; left unchanged)' <<<"$out"

# ---------------------------------------------------------------------------
# Elasticsearch HTTP endpoint resolution
# ---------------------------------------------------------------------------
# A node intentionally bound to a public IPv4 for a remote XenForo client must
# be probed on that address, not 127.0.0.1.
cat > "$TMP/es-http-public.yml" <<'EOF'
network.host: 192.0.2.10
http.port: 9200
EOF
check "Elasticsearch HTTP URL uses a public IPv4 network.host" \
  test "$(elasticsearch_http_url "$TMP/es-http-public.yml")" = "http://192.0.2.10:9200"

cat > "$TMP/es-http-quoted.yml" <<'EOF'
network.host: "192.0.2.10" # remote client
http.port: "9201"
EOF
check "Elasticsearch HTTP URL strips quotes, comments and honours http.port" \
  test "$(elasticsearch_http_url "$TMP/es-http-quoted.yml")" = "http://192.0.2.10:9201"

cat > "$TMP/es-http-explicit.yml" <<'EOF'
http.host: 127.0.0.1
network.host: 192.0.2.10
EOF
check "Elasticsearch HTTP URL prefers an explicit http.host" \
  test "$(elasticsearch_http_url "$TMP/es-http-explicit.yml")" = "http://127.0.0.1:9200"

cat > "$TMP/es-http-commented.yml" <<'EOF'
# http.host: 127.0.0.1
network.host: 192.0.2.10
EOF
check "Elasticsearch HTTP URL ignores a commented http.host" \
  test "$(elasticsearch_http_url "$TMP/es-http-commented.yml")" = "http://192.0.2.10:9200"

cat > "$TMP/es-http-wildcard.yml" <<'EOF'
http.host: 0.0.0.0
network.host: 192.0.2.10
EOF
check "Elasticsearch wildcard HTTP bind probes loopback" \
  test "$(elasticsearch_http_url "$TMP/es-http-wildcard.yml")" = "http://127.0.0.1:9200"

cat > "$TMP/es-http-ipv6.yml" <<'EOF'
network.host: 2001:db8:221:1be1::2
EOF
check "Elasticsearch HTTP URL brackets an IPv6 host" \
  test "$(elasticsearch_http_url "$TMP/es-http-ipv6.yml")" = "http://[2001:db8:221:1be1::2]:9200"

# ---------------------------------------------------------------------------
# WordPress vhost detection
# ---------------------------------------------------------------------------
mkdir -p "$TMP/wpnginx/conf.d" "$TMP/wpnginx/h5bp" "$TMP/wpnginx/www/site/public"
: > "$TMP/wpnginx/www/site/public/wp-config.php"
printf 'server {\n  root %s;\n  include h5bp/php_wp.conf;\n}\n' \
  "$TMP/wpnginx/www/site/public" > "$TMP/wpnginx/conf.d/site.conf"
check "WordPress vhost detection finds a real installation" \
  test "$(nginx_wordpress_vhosts "$TMP/wpnginx")" = "$TMP/wpnginx/conf.d/site.conf"
mv "$TMP/wpnginx/www/site/public/wp-config.php" \
   "$TMP/wpnginx/www/site/public/wp-config.php.hidden"
check "WordPress vhost detection ignores a missing wp-config" \
  test -z "$(nginx_wordpress_vhosts "$TMP/wpnginx")"

# ---------------------------------------------------------------------------
# WordPress / XenForo persistent-connection audit
# ---------------------------------------------------------------------------
cat > "$TMP/wp-config.php" <<'EOF'
<?php
define( 'DB_HOST', 'localhost' );
define( 'WP_REDIS_PATH', '/run/valkey/valkey.sock' );
define( 'WP_REDIS_PERSISTENT', true );
EOF
cat > "$TMP/xf-config.php" <<'EOF'
<?php
$config['db']['host'] = 'p:localhost';
$config['cache']['config']['host'] = '/run/valkey/valkey.sock';
$config['cache']['config']['port'] = 0;
EOF
check "WordPress DB host parser" \
  test "$(wp_db_host_from_config "$TMP/wp-config.php")" = localhost
check "WordPress Valkey path parser" \
  test "$(wp_redis_path_from_config "$TMP/wp-config.php")" = /run/valkey/valkey.sock
check "WordPress persistent flag parser" wp_redis_persistent_from_config "$TMP/wp-config.php"
check "XenForo DB host parser" \
  test "$(xf_db_host_from_config "$TMP/xf-config.php")" = p:localhost
check "XenForo cache host parser" \
  test "$(xf_cache_host_from_config "$TMP/xf-config.php")" = /run/valkey/valkey.sock
check "XenForo cache port parser" \
  test "$(xf_cache_port_from_config "$TMP/xf-config.php")" = 0
# The installer block followed by an operator override: PHP keeps the last
# assignment, and the cache block uses the manual's array-literal form.
cat > "$TMP/xf-config-override.php" <<'EOF'
<?php
$config['db']['host'] = 'localhost';
$config['db']['port'] = 3306;
$config["db"]["host"] = "p:localhost";
$config['cache']['enabled'] = true;
$config['cache']['provider'] = 'Redis';
$config['cache']['config'] = [
    'host' => '/run/valkey/valkey.sock',
    'port' => 0,
    'database' => 1,
];
EOF
check "XenForo DB host parser keeps the last assignment" \
  test "$(xf_db_host_from_config "$TMP/xf-config-override.php")" = p:localhost
check "XenForo cache host parser reads the array-literal form" \
  test "$(xf_cache_host_from_config "$TMP/xf-config-override.php")" = /run/valkey/valkey.sock
check "XenForo cache port parser reads the array-literal form" \
  test "$(xf_cache_port_from_config "$TMP/xf-config-override.php")" = 0
printf '<?php\n$config["cache"]["config"] = array("host" => "127.0.0.1", "port" => "6379");\n' > "$TMP/xf-config-tcp.php"
check "XenForo cache parser reads a one-line array() with a TCP endpoint" \
  test "$(xf_cache_host_from_config "$TMP/xf-config-tcp.php"):$(xf_cache_port_from_config "$TMP/xf-config-tcp.php")" = 127.0.0.1:6379
printf '<?php\n$config["db"]["host"] = "localhost";\n' > "$TMP/xf-config-nocache.php"
cat > "$TMP/xf-config-sv.php" <<'EOF'
<?php
$config['cache']['provider']  = 'SV\RedisCache\Redis';
$config['cache']['config']    = [
    'host'     => '/run/valkey/valkey.sock',
    'port'     => 0,
    'database' => 1
];
EOF
check "XenForo cache parser reads the SV RedisCache array form" \
  test "$(xf_cache_host_from_config "$TMP/xf-config-sv.php"):$(xf_cache_port_from_config "$TMP/xf-config-sv.php")" = /run/valkey/valkey.sock:0
check "XenForo cache parser reports no backend when none is configured" \
  test -z "$(xf_cache_host_from_config "$TMP/xf-config-nocache.php")"
check "Unix socket detector accepts a Valkey socket" \
  app_is_socket_path /run/valkey/valkey.sock
tcp_not_socket() { ! app_is_socket_path 127.0.0.1; }
check "Unix socket detector rejects TCP" tcp_not_socket

app_find_wordpress_configs() { printf '%s\n' "$TMP/wp-config.php"; }
app_find_xenforo_configs() { :; }
app_cache_socket_hint() { printf '/run/valkey/valkey.sock'; }
OPT_REPORT=()
audit_app_persistent_connections
check "audit does not flag a plain WordPress DB_HOST (core has no persistent option)" \
  grep -q 'no persistent-connection option' <<<"${OPT_REPORT[*]}"
check "audit recognizes a persistent Valkey socket" \
  grep -q 'with persistent connections' <<<"${OPT_REPORT[*]}"
check "audit counts no WordPress issue for a plain host" \
  test "$APP_CONNECTION_ISSUES" -eq 0
# wpdb::parse_db_host() turns "p:localhost" into host "p": flag it.
sed -i "s/DB_HOST., .localhost/DB_HOST', 'p:localhost/" "$TMP/wp-config.php"
OPT_REPORT=()
audit_app_persistent_connections
check "audit flags a p: WordPress DB_HOST as broken" \
  grep -q 'breaks WordPress' <<<"${OPT_REPORT[*]}"
check "audit counts the broken WordPress host" \
  test "$APP_CONNECTION_ISSUES" -eq 1
sed -i "s/DB_HOST., .p:localhost/DB_HOST', 'localhost/" "$TMP/wp-config.php"

opt_body=$(sed -n '/^optimize_nginx()/,/^}/p' "$ALL_SRC")
check "optimize_nginx synchronizes the nginx repository" \
  grep -q 'sync_nginx_repo_configs' <<<"$opt_body"
profile_body=$(sed -n "/^nginx_apply_profile()/,/^}/p" "$ALL_SRC")
check "the shared nginx profile enables the XenForo guest cache" \
  grep -q "ensure_xf_guest_cache" <<<"$profile_body"
check "optimize_nginx applies the shared nginx profile" \
  grep -q "nginx_apply_profile" <<<"$opt_body"
deploy_body=$(sed -n "/^deploy_nginx_configs()/,/^}/p" "$ALL_SRC")
check "the installer applies the same nginx profile" \
  grep -q "nginx_apply_profile" <<<"$deploy_body"
check "WordPress and XenForo share one FastCGI cache zone helper" \
  bash -c 'grep -q "ensure_fastcgi_cache_zone" "$1" && grep -q "ensure_fastcgi_cache_zone" <<<"$(sed -n "/^optimize_wordpress_cache()/,/^}/p" "$1")"' _ "$ALL_SRC"

# The WordPress guest cache is enabled by default: a vhost without the
# include gets it added before the php_wp include; SETUP_WP_GUEST_CACHE=0
# keeps it off and reports the vhost.
mkdir -p "$TMP/wpguest/conf.d" "$TMP/wpguest/h5bp" "$TMP/wpguest/http.d" \
         "$TMP/wpguest-root"
printf 'include http.d/*.conf;\n' > "$TMP/wpguest/nginx.conf"
printf 'fastcgi_cache_path /home/nginx_cache levels=1:2 keys_zone=fastcgicache:64m max_size=1g inactive=1h use_temp_path=off;\n' \
  > "$TMP/wpguest/http.d/fastcgi_cache.conf"
printf 'map $request_uri $skip_cache { default 0; }\n' \
  > "$TMP/wpguest/http.d/wordpress_cache_map.conf"
printf '# wordpress guest cache\n' > "$TMP/wpguest/h5bp/wordpress_cache.conf"
printf 'location ~ [^/]\\.php(/|$) { fastcgi_pass local_php; }\n' \
  > "$TMP/wpguest/h5bp/php_wp.conf"
printf '<?php\n' > "$TMP/wpguest-root/wp-config.php"
printf 'server {\n    root %s;\n    include h5bp/php_wp.conf;\n}\n' \
  "$TMP/wpguest-root" > "$TMP/wpguest/conf.d/blog.test.conf"
CONFIG_SOURCE_DIR="$TMP/wpguest"
tune_reset_changes
OPT_REPORT=()
optimize_wordpress_cache "$TMP/wpguest"
check "WordPress guest cache is added by default" \
  grep -q '^    include h5bp/wordpress_cache.conf;' "$TMP/wpguest/conf.d/blog.test.conf"
check "the default WordPress cache add is reported as a change" \
  test "${#TUNE_CHANGES[@]}" -gt 0
sed -i '/include h5bp\/wordpress_cache.conf;/d' "$TMP/wpguest/conf.d/blog.test.conf"
export SETUP_WP_GUEST_CACHE=0
tune_reset_changes
OPT_REPORT=()
optimize_wordpress_cache "$TMP/wpguest"
check "SETUP_WP_GUEST_CACHE=0 keeps the include off" \
  bash -c '! grep -q "include h5bp/wordpress_cache.conf" "$1"' _ "$TMP/wpguest/conf.d/blog.test.conf"
check "the WordPress cache opt-out is reported" \
  grep -q 'SETUP_WP_GUEST_CACHE=0' <<<"${OPT_REPORT[*]}"

# A hand-written vhost that includes only h5bp/wordpress.conf (its own PHP
# location, no php_wp include) has no safe anchor.  It must be reported as
# unanchored, not as an operator opt-out.
printf '# wordpress static rules\n' > "$TMP/wpguest/h5bp/wordpress.conf"
printf 'server {\n    root %s;\n    include h5bp/wordpress.conf;\n    location ~ [^/]\\.php(/|$) { fastcgi_pass local_php; }\n}\n' \
  "$TMP/wpguest-root" > "$TMP/wpguest/conf.d/manual.test.conf"
unset SETUP_WP_GUEST_CACHE
tune_reset_changes
OPT_REPORT=()
optimize_wordpress_cache "$TMP/wpguest"
check "an unanchorable WordPress vhost is not called an opt-out" \
  bash -c '! grep -q "SETUP_WP_GUEST_CACHE=0" <<<"$1"' _ "${OPT_REPORT[*]}"
check "an unanchorable WordPress vhost is reported" \
  grep -q 'no h5bp/php_wp.conf include' <<<"${OPT_REPORT[*]}"
check "the cache include is not inserted into an unanchorable vhost" \
  bash -c '! grep -q "include h5bp/wordpress_cache.conf" "$1"' _ "$TMP/wpguest/conf.d/manual.test.conf"
rm -f "$TMP/wpguest/conf.d/manual.test.conf" "$TMP/wpguest/h5bp/wordpress.conf"
unset SETUP_WP_GUEST_CACHE CONFIG_SOURCE_DIR

# A legacy XenForo include without any cache block must be completed by
# --optimize, and the second run must be a no-op.
mkdir -p "$TMP/xfguest/conf.d" "$TMP/xfguest/h5bp" "$TMP/xfguest/http.d" \
         "$TMP/xfroot/src"
printf 'include http.d/*.conf;\n' > "$TMP/xfguest/nginx.conf"
printf 'fastcgi_cache_path /home/nginx_cache levels=1:2 keys_zone=fastcgicache:512m max_size=1g inactive=1h use_temp_path=off;\nmap $request_uri $nocacheuri { default 0; }\n' \
  > "$TMP/xfguest/http.d/cache.conf"
printf 'server {\n    root %s;\n    include h5bp/php_xf.conf;\n}\n' "$TMP/xfroot" \
  > "$TMP/xfguest/conf.d/forum.test.conf"
printf '<?php\n' > "$TMP/xfroot/src/XF.php"
printf 'fastcgi_pass local_php;\n' > "$TMP/xfguest/h5bp/php_xf.conf"
tune_reset_changes
OPT_REPORT=()
ensure_xf_guest_cache "$TMP/xfguest"
check "XenForo guest cache block is injected when missing" \
  grep -q '^fastcgi_cache fastcgicache;' "$TMP/xfguest/h5bp/php_xf.conf"
check "XenForo guest cache key varies on style and language" \
  bash -c 'grep -q "setup_xf_key_style" "$1" && grep -q "setup_xf_key_language" "$1" && ! grep -q "cookie_xf_" "$1"' _ "$TMP/xfguest/h5bp/php_xf.conf"
check "XenForo guest cache bypasses session cookies" \
  grep -q 'fastcgi_cache_bypass.*setup_xf_guest_bypass' "$TMP/xfguest/h5bp/php_xf.conf"
check "XenForo guest cache bypasses unknown cookies" \
  grep -q 'fastcgi_cache_bypass.*guest_cookie_unlisted' "$TMP/xfguest/h5bp/php_xf.conf"
check "XenForo cookie bypass is a map, not an if" \
  bash -c 'grep -q "map \$http_cookie \$setup_xf_guest_bypass" "$1" && ! grep -qE "^[[:space:]]*if[[:space:]]*\(" "$2"' _ "$TMP/xfguest/http.d/zz-setup-fastcgi-cache-map.conf" "$TMP/xfguest/h5bp/php_xf.conf"
check "XenForo map excludes every session cookie" \
  bash -c 're=$(sed -n "s/^[[:space:]]*\"~\\*\\(.*\\)\"[[:space:]]*1;$/\\1/p" "$1" | head -n 1); [[ -n $re ]] || exit 1; for c in xf_session xf_user xf_session_admin xf_tfa_trust; do perl -e "exit((\$ARGV[1] =~ /\$ARGV[0]/i) ? 0 : 1)" "$re" "$c=1" || exit 1; done' _ "$TMP/xfguest/http.d/zz-setup-fastcgi-cache-map.conf"
# The encoding token of the key: "gzip;q=0" refuses gzip and must get the
# plain entry (the unanchored ~*gzip handed it a stored gzip body).
xf_enc_re=$(sed -n 's/^[[:space:]]*"~\*\(.*\)"[[:space:]]*gzip;$/\1/p' "$TMP/xfguest/http.d/zz-setup-fastcgi-cache-map.conf" | head -n 1)
check "XenForo encoding map has no unanchored ~*gzip" \
  bash -c '! grep -qE "^[[:space:]]*~\*gzip[[:space:]]" "$1" && [[ -n $2 ]]' _ "$TMP/xfguest/http.d/zz-setup-fastcgi-cache-map.conf" "$xf_enc_re"
check "XenForo encoding map: gzip;q=0 is not a gzip client" \
  bash -c '! perl -e "exit((\$ARGV[1] =~ /\$ARGV[0]/i) ? 0 : 1)" "$1" "gzip;q=0"' _ "$xf_enc_re"
check "XenForo encoding map: br;q=1, gzip;q=0 is not a gzip client" \
  bash -c '! perl -e "exit((\$ARGV[1] =~ /\$ARGV[0]/i) ? 0 : 1)" "$1" "br;q=1, gzip;q=0"' _ "$xf_enc_re"
check "XenForo encoding map: deflate, gzip is a gzip client" \
  bash -c 'perl -e "exit((\$ARGV[1] =~ /\$ARGV[0]/i) ? 0 : 1)" "$1" "deflate, gzip"' _ "$xf_enc_re"
# A map written by 1.21.57 or older (unanchored ~*gzip) is replaced.
printf 'map $http_cookie $setup_xf_guest_bypass { default 0; }\nmap $http_accept_encoding $setup_cache_enc {\n    default "";\n    ~*gzip  gzip;\n}\nmap $cookie_xf_language_id $setup_xf_key_language { default ""; }\n' \
  > "$TMP/xfguest/http.d/zz-setup-fastcgi-cache-map.conf"
ensure_xf_cookie_bypass_map "$TMP/xfguest" >/dev/null 2>&1
check "an old unanchored encoding map is rewritten" \
  bash -c '! grep -qE "^[[:space:]]*~\*gzip[[:space:]]" "$1" && grep -q "setup_xf_key_variation" "$1"' _ "$TMP/xfguest/http.d/zz-setup-fastcgi-cache-map.conf"
unset xf_enc_re
check "XenForo guest cache bounds the 200 TTL" \
  grep -q '^fastcgi_cache_valid 200 5m;' "$TMP/xfguest/h5bp/php_xf.conf"
check "XenForo guest cache repair reports a change" \
  test "${#TUNE_CHANGES[@]}" -gt 0
tune_reset_changes
OPT_REPORT=()
ensure_xf_guest_cache "$TMP/xfguest"
check "XenForo guest cache repair is idempotent" \
  test "${#TUNE_CHANGES[@]}" -eq 0
check "XenForo guest cache repair reports already enabled" \
  grep -q 'already enabled' <<<"${OPT_REPORT[*]}"

# A legacy include with direct cookie variables must be converted to the map.
printf 'fastcgi_cache fastcgicache;\nfastcgi_no_cache $cookie_xf_session $cookie_xf_user $nocacheuri;\nfastcgi_cache_bypass $cookie_xf_session $cookie_xf_user $nocacheuri;\n' \
  > "$TMP/xfguest/h5bp/php_xf.conf"
tune_reset_changes
ensure_xf_guest_cache "$TMP/xfguest"
check "legacy direct-cookie bypass is replaced by the map variable" \
  bash -c '! grep -q "fastcgi_no_cache.*cookie_xf_session" "$1" && grep -q "fastcgi_no_cache \$setup_xf_guest_bypass \$nocacheuri \$req_encoded_path \$cache_uri_tracking \$guest_cookie_unlisted;" "$1"' _ "$TMP/xfguest/h5bp/php_xf.conf"
check "legacy bypass conversion keeps the encoded-path guard" \
  grep -q 'fastcgi_cache_bypass \$setup_xf_guest_bypass \$nocacheuri \$req_encoded_path \$guest_cookie_unlisted;' "$TMP/xfguest/h5bp/php_xf.conf"
tune_reset_changes
ensure_xf_guest_cache "$TMP/xfguest"
check "second XenForo conversion records no change" \
  test "${#TUNE_CHANGES[@]}" -eq 0
# The repository's own lines carry the encoded-path and tracking-parameter
# guards; --optimize used to rewrite them to the bare map on every run.
printf 'location @xf_guest_cache {\nfastcgi_cache fastcgicache;\nfastcgi_no_cache        $xf_guest_cookie $nocacheuri $xf_api_request $req_encoded_path $cache_uri_tracking;\nfastcgi_cache_bypass    $xf_guest_cookie $nocacheuri $xf_api_request $req_encoded_path;\n}\n' \
  > "$TMP/xfguest/h5bp/php_xf.conf"
tune_reset_changes
ensure_xf_guest_cache "$TMP/xfguest" >/dev/null 2>&1
check "repository XenForo no_cache line keeps its tracking and encoded-path guards" \
  grep -q '^fastcgi_no_cache        \$xf_guest_cookie \$nocacheuri \$xf_api_request \$req_encoded_path \$cache_uri_tracking \$guest_cookie_unlisted;$' "$TMP/xfguest/h5bp/php_xf.conf"
check "repository XenForo bypass line keeps its encoded-path guard" \
  grep -q '^fastcgi_cache_bypass    \$xf_guest_cookie \$nocacheuri \$xf_api_request \$req_encoded_path \$guest_cookie_unlisted;$' "$TMP/xfguest/h5bp/php_xf.conf"
# PHP folds ".", " " and "[" in a cookie name into "_" (and a percent sign
# in a name bypasses as a margin): each of
# these logs a member in, so each must bypass the guest cache.
xf_ck_res=$(sed -n 's/^[[:space:]]*"~\*\{0,1\}\(.*\)"[[:space:]]*1;$/\1/p' "$TMP/xfguest/http.d/zz-setup-fastcgi-cache-map.conf")
xf_ck_match() { # cookie header -> 0 when any bypass pattern matches
  local re
  while IFS= read -r re; do
    [[ -n $re ]] || continue
    perl -e 'exit(($ARGV[1] =~ /$ARGV[0]/i) ? 0 : 1)' "$re" "$1" && return 0
  done <<<"$xf_ck_res"
  return 1
}
xf_ck_guest() { ! xf_ck_match "$1"; }
for ck in 'xf_session=abc' 'xf.session=abc' 'xf session=abc' 'xf[session=abc' 'xf%5Fsession=abc' 'forum_session=abc' 'forum.user=1' \
          'a=1; xf.user=1,tok' 'xf_session_admin=x' 'xf.tfa.trust=t' 'xf.session.admin=s' 'x%66_session=abc'; do
  check "XenForo bypass map treats '${ck}' as a member" xf_ck_match "$ck"
done
for ck in 'xf_csrf=abc' 'consent=a%2Cb; xf_csrf=x' '_hjSessionUser_12=x' 'ajs_user_id=7' '_pk_id.1.1fff=abc' 'xf_style_id=2; xf_language_id=1' '_ga=GA1.2.3' \
          'xf_language_id=0000002' 'xf_style_id=000123456' 'xf_language_id=123456'; do
  check "XenForo bypass map keeps '${ck}' a cacheable guest" xf_ck_guest "$ck"
done
# A style/language value the key maps cannot read must not reach the default
# key: PHP decodes "%32" and XenForo casts "0000002"/"+2" to 2 (1.22.2: a
# 7-character zero-padded value stored a language-2 page for every guest).
for ck in 'xf_language_id=%32' 'xf_style_id=+2' 'xf_language_id=1234567' 'a=1; xf_style_id=00012345678' 'xf_style_variation=%61lt'; do
  check "XenForo bypass map keeps '${ck}' out of the guest cache" xf_ck_match "$ck"
done
# The key maps strip leading zeros, so "0000002" and "2" share one entry.
xf_key_of() { # map file, map variable, cookie value -> key token
  local re
  re=$(sed -n "/map \\\$cookie_$2 /,/^}/s/^[[:space:]]*\"~\\(.*\\)\"[[:space:]].*/\\1/p" "$1")
  perl -e 'print(($ARGV[1] =~ /$ARGV[0]/) ? (values %+)[0] : "")' "$re" "$3"
}
check "legacy XenForo key map strips leading zeros (0000002 -> 2)" \
  test "$(xf_key_of "$TMP/xfguest/http.d/zz-setup-fastcgi-cache-map.conf" xf_language_id 0000002)" = 2
check "legacy XenForo key map keeps 0 for an all-zero value" \
  test "$(xf_key_of "$TMP/xfguest/http.d/zz-setup-fastcgi-cache-map.conf" xf_style_id 000)" = 0
check_tree "repository XenForo key map strips leading zeros (0000002 -> 2)" \
  test "$(xf_key_of "$NGINX_TREE/http.d/fastcgi_cache.conf" xf_language_id 0000002)" = 2
check_tree "repository XenForo key map keeps a six-digit id" \
  test "$(xf_key_of "$NGINX_TREE/http.d/fastcgi_cache.conf" xf_style_id 123456)" = 123456
xf_ck_res=$(sed -n 's/^[[:space:]]*"~\*\{0,1\}\(.*\)"[[:space:]]*1;$/\1/p' "$NGINX_TREE/http.d/fastcgi_cache.conf" 2>/dev/null || true)
check_tree "repository XenForo bypass map keeps 'xf_language_id=1234567' out of the guest cache" xf_ck_match 'xf_language_id=1234567'
check_tree "repository XenForo bypass map keeps 'xf_language_id=0000002' a cacheable guest" xf_ck_guest 'xf_language_id=0000002'
# The CDN proxy forwards the raw request line (proxy_pass with a variable),
# so its cache key must be $request_uri: the decoded $uri let
# "/proxy.php%3F..." store an error under the key of "/proxy.php?...".
check_tree "CDN proxy cache key uses the raw \$request_uri" \
  grep -qx 'proxy_cache_key "\$scheme|\$host|\$request_method|\$request_uri";' "$NGINX_TREE/h5bp/proxy_cdn.conf"
unset -f xf_ck_match xf_ck_guest xf_key_of; unset xf_ck_res ck

# A real include is one `location ~ \.php` block: the injected block must land
# inside the braces (server-context directives would also cache the admin and
# login locations), and the security headers the location-level add_header
# drops are re-included when basic_xf.conf carries them.
mkdir -p "$TMP/xfguest/h5bp/security"
printf 'location ~ [^/]\\.php(/|$) {\n    fastcgi_pass local_php;\n}\n' > "$TMP/xfguest/h5bp/php_xf.conf"
printf 'location ~ [^/]\\.php(/|$) {\n    fastcgi_pass local_php;\n    add_header X-Cache-Status $upstream_cache_status;\n}\n' > "$TMP/xfguest/h5bp/php_xf_proxy.conf"
printf 'include h5bp/security/strict-transport-security.conf;\ninclude h5bp/security/referrer-policy.conf;\n' > "$TMP/xfguest/h5bp/basic_xf.conf"
: > "$TMP/xfguest/h5bp/security/strict-transport-security.conf"
: > "$TMP/xfguest/h5bp/security/referrer-policy.conf"
tune_reset_changes
OPT_REPORT=()
ensure_xf_guest_cache "$TMP/xfguest"
check "injected XenForo cache block stays inside the location" \
  test "$(tail -n1 "$TMP/xfguest/h5bp/php_xf.conf")" = '}'
check "injected XenForo cache block is complete" \
  bash -c 'grep -q "^fastcgi_cache fastcgicache;" "$1" && grep -q "^fastcgi_cache_bypass" "$1"' _ "$TMP/xfguest/h5bp/php_xf.conf"
check "injected XenForo cache block gives PHP the key's encoding" \
  grep -qx 'fastcgi_param HTTP_ACCEPT_ENCODING $setup_cache_ae;' "$TMP/xfguest/h5bp/php_xf.conf"
check "the XenForo status header uses the shared X-Cache-Status name" \
  grep -q '^add_header X-Cache-Status \$upstream_cache_status always;$' "$TMP/xfguest/h5bp/php_xf.conf"
# Older includes used X-5m-Cache; the tuner renames it so every application
# reports the same header.
sed -i 's/add_header X-Cache-Status/add_header X-5m-Cache/' "$TMP/xfguest/h5bp/php_xf.conf"
tune_reset_changes
ensure_xf_guest_cache "$TMP/xfguest"
check "a legacy X-5m-Cache header is renamed to X-Cache-Status" \
  bash -c '! grep -q "X-5m-Cache" "$1" && grep -q "add_header X-Cache-Status" "$1"' _ "$TMP/xfguest/h5bp/php_xf.conf"
check "HSTS is re-included inside the cached PHP location" \
  grep -q '^include h5bp/security/strict-transport-security.conf;' "$TMP/xfguest/h5bp/php_xf.conf"
check "Referrer-Policy is re-included inside the proxy PHP location" \
  grep -q '^include h5bp/security/referrer-policy.conf;' "$TMP/xfguest/h5bp/php_xf_proxy.conf"
check "the proxy include keeps its closing brace last" \
  test "$(tail -n1 "$TMP/xfguest/h5bp/php_xf_proxy.conf")" = '}'
# Cookie safety.  A single-location include serves guests and members from
# the same block, so it must never store a response that sets a cookie
# (ignoring Set-Cookie there replayed the first visitor's xf_csrf to every
# guest); hiding the header is only possible in the split include.
check "single-location XenForo cache does not ignore Set-Cookie" \
  bash -c 'grep -q "^fastcgi_ignore_headers Cache-Control Expires;" "$1" && ! grep -q "fastcgi_hide_header" "$1"' _ "$TMP/xfguest/h5bp/php_xf.conf"
printf 'location ~ [^/]\\.php(/|$) {\nfastcgi_cache fastcgicache;\nfastcgi_ignore_headers  Cache-Control Expires Set-Cookie;\n}\n' > "$TMP/xfguest/h5bp/php_xf.conf"
tune_reset_changes
ensure_xf_guest_cache "$TMP/xfguest"
check "legacy single-location include stops ignoring Set-Cookie" \
  bash -c 'grep -q "^fastcgi_ignore_headers  Cache-Control Expires;" "$1" && ! grep -q "Set-Cookie" "$1"' _ "$TMP/xfguest/h5bp/php_xf.conf"
# The repository include: uncached PHP location plus @xf_guest_cache.
cat > "$TMP/xfguest/h5bp/php_xf.conf" <<'EOF'
error_page 418 = @xf_guest_cache;
location ~ [^/]\.php(/|$) {
if ($xf_guest_cacheable) { return 418; }
fastcgi_pass local_php;
}
location @xf_guest_cache {
fastcgi_pass local_php;
fastcgi_ignore_headers  Cache-Control Expires Set-Cookie;
fastcgi_cache           fastcgicache;
}
EOF
tune_reset_changes
ensure_xf_guest_cache "$TMP/xfguest"
check "split XenForo include keeps ignoring Set-Cookie for the cache" \
  grep -q '^fastcgi_ignore_headers  Cache-Control Expires Set-Cookie;' "$TMP/xfguest/h5bp/php_xf.conf"
check "split XenForo include hides Set-Cookie on cached guest pages" \
  test "$(grep -c '^fastcgi_hide_header Set-Cookie;' "$TMP/xfguest/h5bp/php_xf.conf")" -eq 1
check "the repaired cache directives land in @xf_guest_cache, not the member location" \
  test "$(awk '/^location @xf_guest_cache/{f=1} f && /^fastcgi_(hide_header|cache_key|no_cache|cache_valid)/{n++} !f && /^fastcgi_(hide_header|cache_key|no_cache|cache_valid|cache )/{bad++} END{print (n >= 4 && bad == 0) ? "ok" : "bad"}' "$TMP/xfguest/h5bp/php_xf.conf")" = ok
check "the member location still hands guests to the named location" \
  grep -q '^if (\$xf_guest_cacheable) { return 418; }' "$TMP/xfguest/h5bp/php_xf.conf"
tune_reset_changes
ensure_xf_guest_cache "$TMP/xfguest"
check "split XenForo include repair is idempotent" \
  test "${#TUNE_CHANGES[@]}" -eq 0

# Vhost include migration: the Chevereto server-level include moves to the
# cookie-safe cache variant, a nested one stays; a nested php_xf.conf include
# becomes php.conf (a named location is server-level only).
mkdir -p "$TMP/gcm/conf.d" "$TMP/gcm/h5bp"
: > "$TMP/gcm/h5bp/php_chev_cache.conf"
printf 'location @xf_guest_cache {\n}\n' > "$TMP/gcm/h5bp/php_xf.conf"
cat > "$TMP/gcm/conf.d/chev.conf" <<'EOF'
server {
    listen 80;
    return 301 https://chev.example$request_uri;
}
server {
    root /var/www/chev.example/public;
    location ~* \.(gif|jpg)$ { expires 365d; }
    location ~ "^/a{2}" { return 403; }
    location ~ ^/(dashboard|update) {
        include h5bp/php_chev.conf;
    }
    # include h5bp/php_chev.conf;
    include h5bp/php_chev.conf;
    include h5bp/basic.conf;
}
EOF
cat > "$TMP/gcm/conf.d/xf.conf" <<'EOF'
server {
    location ~ ^/(admin.php|install) {
        include h5bp/php_xf.conf;
    }
    include h5bp/php_xf.conf;
}
EOF
cp "$TMP/gcm/conf.d/chev.conf" "$TMP/gcm/chev.before"
tune_reset_changes
nginx_migrate_guest_cache_includes "$TMP/gcm"
check "Chevereto server-level include moves to php_chev_cache.conf" \
  grep -qx '    include h5bp/php_chev_cache.conf;' "$TMP/gcm/conf.d/chev.conf"
check "Chevereto nested include stays on the uncached php_chev.conf" \
  grep -qx '        include h5bp/php_chev.conf;' "$TMP/gcm/conf.d/chev.conf"
check "a commented-out include is left alone" \
  grep -qx '    # include h5bp/php_chev.conf;' "$TMP/gcm/conf.d/chev.conf"
check "the Chevereto migration changes exactly one line" \
  test "$(diff "$TMP/gcm/chev.before" "$TMP/gcm/conf.d/chev.conf" | grep -c '^>')" -eq 1
check "a nested php_xf.conf include becomes php.conf" \
  grep -qx '        include h5bp/php.conf;' "$TMP/gcm/conf.d/xf.conf"
check "the server-level php_xf.conf include is kept" \
  grep -qx '    include h5bp/php_xf.conf;' "$TMP/gcm/conf.d/xf.conf"
check "the include migration reports both vhosts" \
  test "${#TUNE_CHANGES[@]}" -eq 2
tune_reset_changes
nginx_migrate_guest_cache_includes "$TMP/gcm"
check "the include migration is idempotent" \
  test "${#TUNE_CHANGES[@]}" -eq 0

# A one-line `location /x/ { include ...; }` is nested too.  Without this the
# canonical php_xf.conf (server-level named location) makes `nginx -t` fail
# and the whole tree is rolled back.
cat > "$TMP/gcm/conf.d/xf1line.conf" <<'EOF'
server {
    location /legacy/ { include h5bp/php_xf.conf; }
    include h5bp/php_xf.conf;
}
EOF
tune_reset_changes
nginx_migrate_guest_cache_includes "$TMP/gcm"
check "a one-line nested php_xf.conf include becomes php.conf" \
  grep -q 'location /legacy/ { include h5bp/php.conf; }' "$TMP/gcm/conf.d/xf1line.conf"
check "the server-level include beside a one-line location is kept" \
  grep -qx '    include h5bp/php_xf.conf;' "$TMP/gcm/conf.d/xf1line.conf"
rm -f "$TMP/gcm/conf.d/xf1line.conf"
# A Chevereto site with guest uploads enabled keeps (or returns to) the
# uncached include: a cached page cannot carry the visitor's upload token.
cp "$TMP/gcm/chev.before" "$TMP/gcm/conf.d/chev.conf"
rm -f "$TMP/gcm/conf.d/xf.conf"
chevereto_guest_uploads() { printf 1; }
tune_reset_changes; OPT_REPORT=()
nginx_migrate_guest_cache_includes "$TMP/gcm"
check "guest uploads enabled: the Chevereto vhost stays uncached" \
  cmp -s "$TMP/gcm/chev.before" "$TMP/gcm/conf.d/chev.conf"
check "guest uploads enabled: the report explains why" \
  grep -q 'allows guest uploads' <<<"${OPT_REPORT[*]}"
SETUP_CHEV_GUEST_CACHE=1 nginx_migrate_guest_cache_includes "$TMP/gcm"
check "SETUP_CHEV_GUEST_CACHE=1 forces the Chevereto guest cache on" \
  grep -qx '    include h5bp/php_chev_cache.conf;' "$TMP/gcm/conf.d/chev.conf"
nginx_migrate_guest_cache_includes "$TMP/gcm"
check "guest uploads enabled later: the cache include is turned back off" \
  cmp -s "$TMP/gcm/chev.before" "$TMP/gcm/conf.d/chev.conf"
chevereto_guest_uploads() { printf 0; }
SETUP_CHEV_GUEST_CACHE=0 nginx_migrate_guest_cache_includes "$TMP/gcm"
check "SETUP_CHEV_GUEST_CACHE=0 keeps the Chevereto guest cache off" \
  cmp -s "$TMP/gcm/chev.before" "$TMP/gcm/conf.d/chev.conf"
chevereto_guest_uploads() { :; }
nginx_migrate_guest_cache_includes "$TMP/gcm"
check "unknown guest-upload setting: the cookie-safe cache is used" \
  grep -qx '    include h5bp/php_chev_cache.conf;' "$TMP/gcm/conf.d/chev.conf"
printf "<?php\nreturn [\n    'CHEVERETO_DB_NAME' => 'chevdb', 'CHEVERETO_DB_TABLE_PREFIX' => 'c1_',\n];\n" > "$TMP/chev-env.php"
check "Chevereto env.php parser reads the database name and prefix" \
  test "$(chevereto_env_value "$TMP/chev-env.php" CHEVERETO_DB_NAME):$(chevereto_env_value "$TMP/chev-env.php" CHEVERETO_DB_TABLE_PREFIX)" = chevdb:c1_
# Without the cache variant in the tree (an older config repository) nothing
# is rewritten: the vhost would otherwise point at a missing file.
mkdir -p "$TMP/gcm-old/conf.d" "$TMP/gcm-old/h5bp"
cp "$TMP/gcm/chev.before" "$TMP/gcm-old/conf.d/chev.conf"
nginx_migrate_guest_cache_includes "$TMP/gcm-old"
check "no migration without h5bp/php_chev_cache.conf" \
  cmp -s "$TMP/gcm/chev.before" "$TMP/gcm-old/conf.d/chev.conf"
# An include that does not cache has no error policy to repair.
printf 'location ~ [^/]\\.php(/|$) {\nfastcgi_pass local_php;\n}\n' > "$TMP/nocache.conf"
cp "$TMP/nocache.conf" "$TMP/nocache.before"
tune_cache_error_policy "$TMP/nocache.conf" "no cache"
check "cache error policy leaves a non-caching include untouched" \
  cmp -s "$TMP/nocache.conf" "$TMP/nocache.before"
tune_reset_changes
ensure_xf_guest_cache "$TMP/xfguest"
check "in-location repair is idempotent" test "${#TUNE_CHANGES[@]}" -eq 0
run_body=$(sed -n '/^run_optimize()/,/^}/p' "$ALL_SRC")
check "run_optimize calls the application connection audit" \
  grep -q 'audit_app_persistent_connections' <<<"$run_body"
audit_line=$(printf '%s\n' "$run_body" | grep -n 'audit_app_persistent_connections' | head -n1 | cut -d: -f1)
report_line=$(printf '%s\n' "$run_body" | grep -n 'write_optimize_report' | tail -n1 | cut -d: -f1)
check "application notices are added before the report is written" \
  test -n "$audit_line" -a -n "$report_line" -a "$audit_line" -lt "$report_line"

# ---------------------------------------------------------------------------
# Managed Elasticsearch heap file
# ---------------------------------------------------------------------------
cat > "$TMP/es-managed.options" <<'EOF'
-Xms8192m
-Xmx8192m
-XX:+UseG1GC
-XX:MaxGCPauseMillis=200
-XX:+HeapDumpOnOutOfMemoryError
-Dlog4j2.formatMsgNoLookups=true
EOF
check "es_jvm_options_is_managed accepts the generated heap file" \
  es_jvm_options_is_managed "$TMP/es-managed.options"
printf -- '-Xms1g\n-Xmx1g\n' > "$TMP/es-operator.options"
es_operator_refused() { ! es_jvm_options_is_managed "$1"; }
check "es_jvm_options_is_managed ignores a minimal operator file" \
  es_operator_refused "$TMP/es-operator.options"
{ cat "$TMP/es-managed.options"; printf -- '-Xmn1g\n'; } > "$TMP/es-mixed.options"
check "es_jvm_options_is_managed ignores a file with extra JVM flags" \
  es_operator_refused "$TMP/es-mixed.options"

mkdir -p "$TMP/esopt"
cp "$TMP/es-managed.options" "$TMP/esopt/jvm.options"
write_es_jvm_options 2048 "$TMP/esopt"
check "write_es_jvm_options writes the managed heap file" \
  grep -qx -- '-Xmx2048m' "$TMP/esopt/zz-setup-optimize.options"
check "write_es_jvm_options moves the legacy managed heap file out of the config directory" \
  test ! -e "$TMP/esopt/jvm.options"
printf -- '-Xms1g\n-Xmx1g\n' > "$TMP/esopt/jvm.options"
write_es_jvm_options 2048 "$TMP/esopt"
check "write_es_jvm_options preserves an operator heap file" \
  test -f "$TMP/esopt/jvm.options"

# ---------------------------------------------------------------------------
# sysctl duplicate keys
# ---------------------------------------------------------------------------
cat > "$TMP/sysctl.conf" <<'EOF'
# managed base profile
net.core.somaxconn = 524280
vm.swappiness = 10
net.core.somaxconn = 12288
# security
net.ipv4.tcp_challenge_ack_limit = 1000
vm.swappiness = 10
EOF
sysctl_dedupe_keys "$TMP/sysctl.conf"
check "sysctl dedupe keeps the last value" \
  grep -qx 'net.core.somaxconn = 12288' "$TMP/sysctl.conf"
check "sysctl dedupe keeps one definition per key" \
  test "$(grep -c '^net.core.somaxconn' "$TMP/sysctl.conf")" -eq 1
check "sysctl dedupe preserves comments" grep -qx '# security' "$TMP/sysctl.conf"
before_hash=$(md5sum "$TMP/sysctl.conf" | awk '{print $1}')
sysctl_dedupe_keys "$TMP/sysctl.conf"
check "sysctl dedupe is idempotent" \
  test "$before_hash" = "$(md5sum "$TMP/sysctl.conf" | awk '{print $1}')"

# ---------------------------------------------------------------------------
# Inert cache/limit files under http.d
# ---------------------------------------------------------------------------
mkdir -p "$TMP/inert/http.d"
printf 'include http.d/*.conf;\n' > "$TMP/inert/nginx.conf"
printf 'fastcgi_cache_path /tmp levels=1:2 keys_zone=live:1m;\n' \
  > "$TMP/inert/http.d/fastcgi_cache.conf"
printf 'fastcgi_cache_path /tmp levels=1:2 keys_zone=legacy:1m;\n' \
  > "$TMP/inert/http.d/fastcgi_cache_conf"
printf 'limit_req_zone $binary_remote_addr zone=legacy:1m rate=1r/s;\n' \
  > "$TMP/inert/http.d/limit_req_conf"
printf 'map $http_user_agent $x { default 0; }\n' > "$TMP/inert/http.d/map.conf"
check "inert detection reports only non-included cache/limit files" \
  test "$(nginx_inert_cache_files "$TMP/inert" | sort | paste -sd, -)" = \
       "$TMP/inert/http.d/fastcgi_cache_conf,$TMP/inert/http.d/limit_req_conf"

# ---------------------------------------------------------------------------
# Cache objects written during a restart window
# ---------------------------------------------------------------------------
mkdir -p "$TMP/cachetree/http.d" "$TMP/cache/sub"
printf 'include http.d/*.conf;\n' > "$TMP/cachetree/nginx.conf"
printf 'fastcgi_cache_path %s levels=1:2 keys_zone=live:1m;\n' "$TMP/cache" \
  > "$TMP/cachetree/http.d/fastcgi_cache.conf"
printf 'proxy_cache_path %s/proxy levels=1:2 keys_zone=px:1m;\n' "$TMP/cache" \
  > "$TMP/cachetree/http.d/proxy_cache.conf"
check "nginx_cache_dirs returns the included cache paths" \
  test "$(nginx_cache_dirs "$TMP/cachetree" | sort | paste -sd, -)" = \
       "$TMP/cache,$TMP/cache/proxy"
: > "$TMP/cache/old"
touch -d '1 hour ago' "$TMP/cache/old"
now=$(date +%s)
sleep 1
: > "$TMP/cache/sub/new"
cache_removed=$(count_optimize_cache_entries "$now" "$TMP/cachetree")
check "cache report counts objects written during the run" test "$cache_removed" -eq 1
check "cache report leaves the new object in place" test -f "$TMP/cache/sub/new"
check "cache report keeps older objects" test -f "$TMP/cache/old"

# ---------------------------------------------------------------------------
# Live disk-cache safety: never shrink max_size below current usage
# ---------------------------------------------------------------------------
mkdir -p "$TMP/cache-keep/objects"
dd if=/dev/zero of="$TMP/cache-keep/objects/obj" bs=1M count=5 status=none
cat > "$TMP/cache-keep/fastcgi_cache.conf" <<EOF
fastcgi_cache_path $TMP/cache-keep/objects levels=1:2 keys_zone=fastcgicache:16m inactive=1h;
EOF
nginx_cache_keep_mb "$TMP/cache-keep/fastcgi_cache.conf" 2
check "cache max_size is raised above live usage" test "$NGINX_CACHE_MB" = 256
check "cache keep records an explanatory note" test -n "$NGINX_CACHE_NOTE"
nginx_cache_keep_mb "$TMP/cache-keep/fastcgi_cache.conf" 512
check "cache max_size keeps a larger plan" test "$NGINX_CACHE_MB" = 512
check "cache keep is silent when the plan is larger" test -z "$NGINX_CACHE_NOTE"
cat > "$TMP/cache-keep/fastcgi_cache.conf" <<EOF
fastcgi_cache_path $TMP/cache-keep/objects levels=1:2 keys_zone=fastcgicache:16m max_size=1g inactive=1h;
EOF
nginx_cache_keep_mb "$TMP/cache-keep/fastcgi_cache.conf" 2
check "cache max_size keeps a configured value above live usage" test "$NGINX_CACHE_MB" = 1024
nginx_cache_keep_mb "$TMP/cache-keep/missing.conf" 128
check "cache keep tolerates a missing config" test "$NGINX_CACHE_MB" = 128

# ---------------------------------------------------------------------------
# Small-host budget floors
# ---------------------------------------------------------------------------
mem_total_mb() { printf '1024'; }
php_pool_max_children() { printf '8'; }
mariadb_data_size_mb() { printf '0'; }
mariadb_current_pool_mb() { printf '0'; }
elasticsearch_data_size_mb() { printf '0'; }
elasticsearch_current_heap_mb() { printf '0'; }
OPT_DETECTED=(nginx php:8.3 mariadb valkey elastic)
plan_memory_budget
check "small host keeps the cache at its 128 MB target, not above" test "$OPT_VALKEY_BUDGET_MB" -eq 128
check "small host keeps the 512 MB search floor" test "$OPT_ES_BUDGET_MB" -ge 512
OPT_DETECTED=(nginx)
plan_memory_budget
check "a host without cache/search keeps a zero budget" \
  test "$OPT_VALKEY_BUDGET_MB" -eq 0 -a "$OPT_ES_BUDGET_MB" -eq 0

# ---------------------------------------------------------------------------
# Failure diagnostics and OS-tuning order
# ---------------------------------------------------------------------------
err_out=$(bash -c 'set -E; source "$1"; trap - ERR; trap "on_error $LINENO" ERR; false' _ "$ROOT/setup.sh" 2>&1 || true)
check "ERR trap reports the failing command" grep -q 'false' <<<"$err_out"
check "ERR trap reports the failing line" grep -qE 'line [0-9]+' <<<"$err_out"

tuning_body=$(sed -n '/^run_os_tuning()/,/^}/p' "$ALL_SRC")
sysctl_line=$(printf '%s\n' "$tuning_body" | grep -n 'configure_sysctl' | head -n1 | cut -d: -f1)
limits_line=$(printf '%s\n' "$tuning_body" | grep -n 'configure_limits' | head -n1 | cut -d: -f1)
check "OS tuning applies sysctl before the PAM nofile limits" \
  test -n "$sysctl_line" -a -n "$limits_line" -a "$sysctl_line" -lt "$limits_line"

# MariaDB restart must pause the request tiers first, and apply unit changes
# before stopping them.
mariadb_body=$(sed -n '/^optimize_mariadb()/,/^}/p' "$ALL_SRC")
pause_line=$(printf '%s\n' "$mariadb_body" | grep -n 'opt_pause_web_frontends' | head -n1 | cut -d: -f1)
resume_line=$(printf '%s\n' "$mariadb_body" | grep -n 'opt_resume_web_frontends' | head -n1 | cut -d: -f1)
restart_line=$(printf '%s\n' "$mariadb_body" | grep -n 'opt_restart_service mariadb' | head -n1 | cut -d: -f1)
daemon_line=$(printf '%s\n' "$mariadb_body" | grep -n 'systemctl daemon-reload' | head -n1 | cut -d: -f1)
check "MariaDB restart pauses web frontends first" \
  test -n "$pause_line" -a -n "$restart_line" -a "$pause_line" -lt "$restart_line"
check "MariaDB restart resumes web frontends afterwards" \
  test -n "$resume_line" -a -n "$restart_line" -a "$restart_line" -lt "$resume_line"
check "MariaDB restart reloads systemd units before pausing web" \
  test -n "$daemon_line" -a -n "$pause_line" -a "$daemon_line" -lt "$pause_line"

# --restart-all must preserve the dependency order: stop nginx/PHP, restart
# cache/search, restart MariaDB, wait for SQL, then start PHP and nginx.
restart_body=$(sed -n '/^run_restart_all()/,/^}/p' "$ALL_SRC")
ra_daemon=$(printf '%s\n' "$restart_body" | grep -n 'systemctl daemon-reload' | head -n1 | cut -d: -f1)
ra_pause=$(printf '%s\n' "$restart_body" | grep -n 'opt_pause_web_frontends' | head -n1 | cut -d: -f1)
ra_restart_cache=$(printf '%s\n' "$restart_body" | grep -n 'systemctl restart "\$unit"' | head -n1 | cut -d: -f1)
ra_restart_es=$(printf '%s\n' "$restart_body" | grep -n 'systemctl restart elasticsearch' | head -n1 | cut -d: -f1)
ra_restart_db=$(printf '%s\n' "$restart_body" | grep -n 'systemctl restart mariadb' | head -n1 | cut -d: -f1)
ra_wait_db=$(printf '%s\n' "$restart_body" | grep -n 'mariadb_wait_ready 300' | head -n1 | cut -d: -f1)
ra_resume=$(printf '%s\n' "$restart_body" | grep -n 'opt_resume_web_frontends' | head -n1 | cut -d: -f1)
ra_wait_es=$(printf '%s\n' "$restart_body" | grep -n 'Elasticsearch did not answer HTTP' | head -n1 | cut -d: -f1)
check "restart-all reloads systemd before pausing the web tiers" \
  test -n "$ra_daemon" -a -n "$ra_pause" -a "$ra_daemon" -lt "$ra_pause"
check "restart-all pauses the web tiers before restarting cache/search" \
  test -n "$ra_pause" -a -n "$ra_restart_cache" -a "$ra_pause" -lt "$ra_restart_cache"
# The shared pause helper stops nginx first, then every PHP-FPM unit; the
# resume helper starts PHP first, then nginx.
pause_body=$(sed -n '/^opt_pause_web_frontends()/,/^}/p' "$ALL_SRC")
check "pause helper stops nginx before PHP-FPM" \
  test "$(printf '%s\n' "$pause_body" | grep -n 'systemctl stop nginx' | head -n1 | cut -d: -f1)" -lt \
       "$(printf '%s\n' "$pause_body" | grep -n 'systemctl stop "$unit"' | head -n1 | cut -d: -f1)"
resume_body=$(sed -n '/^opt_resume_web_frontends()/,/^}/p' "$ALL_SRC")
check "resume helper starts PHP-FPM before nginx" \
  test "$(printf '%s\n' "$resume_body" | grep -n 'systemctl start "$unit"' | head -n1 | cut -d: -f1)" -lt \
       "$(printf '%s\n' "$resume_body" | grep -n 'systemctl start nginx' | head -n1 | cut -d: -f1)"
check "restart-all restarts cache/search before MariaDB" \
  test -n "$ra_restart_cache" -a -n "$ra_restart_es" -a -n "$ra_restart_db" \
       -a "$ra_restart_cache" -lt "$ra_restart_db" -a "$ra_restart_es" -lt "$ra_restart_db"
check "restart-all waits for Elasticsearch before MariaDB" \
  test -n "$ra_restart_es" -a -n "$ra_wait_es" -a -n "$ra_restart_db" \
       -a "$ra_restart_es" -lt "$ra_wait_es" -a "$ra_wait_es" -lt "$ra_restart_db"
check "restart-all waits for MariaDB before resuming the web tiers" \
  test -n "$ra_restart_db" -a -n "$ra_wait_db" -a -n "$ra_resume" \
       -a "$ra_restart_db" -lt "$ra_wait_db" -a "$ra_wait_db" -lt "$ra_resume"

# ---------------------------------------------------------------------------
# Embedded payload integrity
# ---------------------------------------------------------------------------
for blob in blob_elastic_key blob_nodesource_key; do
  check "embedded ${blob} decodes" \
    bash -c 'source "$1"; "$2" >/dev/null' _ "$ROOT/setup.sh" "$blob"
done
check "MySQLTuner ships as configs/tools/mysqltuner.pl.gz, not a sourced blob (1.22.41)" \
  bash -c 'gzip -dc "$1/configs/tools/mysqltuner.pl.gz" | head -n 2 | grep -q "mysqltuner.pl - Version" && ! grep -q "^blob_mysqltuner()" "$1/lib/payloads.sh"' _ "$ROOT"
# 1.22.40: the backup utility is downloaded, never embedded.
check "the mysqlbackup payload is gone" \
  bash -c '! grep -q "^blob_mysqlbackup()" "$1"' _ "$ROOT/lib/payloads.sh"
# 1.22 compiles nginx and PHP: no Angie key and no Sury keyring package.
check "the Angie key and the Sury keyring payloads are gone" \
  bash -c '! grep -qE "^blob_(nginx_key|angie_key|sury_deb)\(\)" "$1"' _ "$ROOT/lib/payloads.sh"

# ---------------------------------------------------------------------------
# Shared install/--optimize tuning helpers
# ---------------------------------------------------------------------------
mariadb_compute_profile 2048
check "MariaDB shared profile sizes a 2G buffer pool" \
  test "$MARIADB_PROFILE_BUFFER" = 2G
check "MariaDB redo log is 25% of the pool" \
  test "$MARIADB_PROFILE_LOG_SIZE" = 512M
lb_2g=$MARIADB_PROFILE_LOG_BUFFER
check "MariaDB log buffer is RAM-sized (16..64 MB)" \
  bash -c "(( $(size_to_mb "$lb_2g") >= 16 && $(size_to_mb "$lb_2g") <= 64 ))"
# innodb_log_buffer_size is not dynamic: an online pool resize (300 MB -> 600
# MB) must not change it, or --optimize falls back to a full restart.
mariadb_compute_profile 512; lb_512=$MARIADB_PROFILE_LOG_BUFFER
mariadb_compute_profile 1024
check "the log buffer does not follow a 512 MB -> 1 GB pool resize" \
  test "$lb_512" = "$MARIADB_PROFILE_LOG_BUFFER"
# innodb_log_file_size must be at least innodb_log_buffer_size.  A small pool
# (128 MB, the data+5% minimum) lifts its redo log to the buffer instead of
# capping the buffer, so shrinking a 4 GB pool to 128 MB keeps the
# non-dynamic buffer and stays an online resize.
# A 64 GB host (64 MB buffer) is where the old cap bit: 128 MB / 4 = 32 MB
# redo log would have cut the buffer to 32 MB and forced a restart.
mem_total_mb() { printf '65536'; }
mariadb_compute_profile 4096; lb_4g=$MARIADB_PROFILE_LOG_BUFFER
mariadb_compute_profile 128
check "64 GB host: the 64 MB log buffer does not follow a 4 GB -> 128 MB shrink" \
  test "$lb_4g:$MARIADB_PROFILE_LOG_BUFFER" = 64M:64M
check "64 GB host: a 128 MB pool's redo log is lifted to the 64 MB buffer" \
  test "$MARIADB_PROFILE_LOG_SIZE" = 64M
mariadb_compute_profile 47104
check "64 GB host: a 46 GB pool's redo log is capped at 4 GB (1.22.52)" \
  test "$MARIADB_PROFILE_LOG_SIZE" = 4G
mariadb_compute_profile 8192
check "64 GB host: an 8 GB pool keeps its 25% (2 GB) redo log" \
  test "$MARIADB_PROFILE_LOG_SIZE" = 2G
mem_total_mb() { printf '1024'; }
mariadb_compute_profile 128
check "1 GB host: a 128 MB pool keeps its 25% (32 MB) redo log (under 4 GB free)" \
  test "$MARIADB_PROFILE_LOG_SIZE" = 32M
# The 256 MB floor (1.22.52) with 4 GB or more free in the data directory.
DATADIR_FREE_MB=4096; mariadb_compute_profile 128
check "redo floor: a 128 MB pool gets 256 MB with 4 GB free" test "$MARIADB_PROFILE_LOG_SIZE" = 256M
DATADIR_FREE_MB=4095; mariadb_compute_profile 128
check "redo floor: skipped with under 4 GB free" test "$MARIADB_PROFILE_LOG_SIZE" = 32M
DATADIR_FREE_MB=""; mariadb_compute_profile 128
check "redo floor: skipped when the free space is unknown" test "$MARIADB_PROFILE_LOG_SIZE" = 32M
DATADIR_FREE_MB=100000; mariadb_compute_profile 8192
check "redo floor: a 2 GB redo log is not lowered" test "$MARIADB_PROFILE_LOG_SIZE" = 2G
mem_total_mb() { printf '65536'; }; mariadb_compute_profile 128
check "redo floor: lifts the 64 GB host's 64 MB redo log to 256 MB" test "$MARIADB_PROFILE_LOG_SIZE" = 256M
# 1.22.53: the redo file being replaced counts as free, and a log that has
# the floor keeps it down to 3 GB free (no swing at the 4 GB line).
DATADIR_FREE_MB=3900; REDO_FILE_MB=200; mariadb_compute_profile 128
check "redo floor: the current redo file counts as free space" test "$MARIADB_PROFILE_LOG_SIZE" = 256M
DATADIR_FREE_MB=3000; REDO_FILE_MB=256; mariadb_compute_profile 128
check "redo floor: a log that has the floor keeps it down to 3 GB free" test "$MARIADB_PROFILE_LOG_SIZE" = 256M
DATADIR_FREE_MB=2500; REDO_FILE_MB=256; mariadb_compute_profile 128
check "redo floor: ... and drops it below 3 GB free" test "$MARIADB_PROFILE_LOG_SIZE" = 64M
DATADIR_FREE_MB=3500; REDO_FILE_MB=32; mariadb_compute_profile 128
check "redo floor: a log without the floor still needs 4 GB" test "$MARIADB_PROFILE_LOG_SIZE" = 64M
REDO_FILE_MB=0
mem_total_mb() { printf '1024'; }
DATADIR_FREE_MB=1024
mariadb_compute_profile 128
# The redo log resizes online from MariaDB 10.9 (1.22.52): 22.04's 10.6
# defers it to the next restart instead of restarting with the web paused.
redo_online_for() { ( RV=$1; mariadb_server_version() { printf "%s" "$RV"; }; mariadb_redo_resize_online && echo y || echo n ); }
check "redo log online: 10.6 no, 10.9 / 10.11 / 11.8 yes, unknown yes" \
  test "$(redo_online_for 10.6.21)$(redo_online_for 10.9.1)$(redo_online_for 10.11.13)$(redo_online_for 11.8.6)$(redo_online_for '')" = nyyyy
redo_apply_calls() {
  (
    RV=$1
    mariadb_server_version() { printf "%s" "$RV"; }
    stub_set_keys=""
    mariadb_set_global_verified() { stub_set_keys+="$1 "; return 0; }
    opt_report() { :; }
    mariadb_apply_online_keys "$TMP/cnf-online-a" "$TMP/cnf-online-b" >/dev/null 2>&1
    printf '%s' "$stub_set_keys"
  )
}
printf '[mysqld]\ninnodb_buffer_pool_size = 1G\ninnodb_log_file_size = 256M\ninnodb_io_capacity = 2000\n' > "$TMP/cnf-online-a"
printf '[mysqld]\ninnodb_buffer_pool_size = 2G\ninnodb_log_file_size = 512M\ninnodb_io_capacity = 2000\n' > "$TMP/cnf-online-b"
check "MariaDB 10.6: a redo-log change is not SET online (deferred, no restart)" \
  test "$(redo_apply_calls 10.6.21)" = ""
check "MariaDB 11.8: a redo-log change is SET online" \
  test "$(redo_apply_calls 11.8.6)" = "innodb_log_file_size "
# The online ceiling: 80% of RAM, written as loose- (older 10.11 lacks it),
# and ignored when deciding whether a restart is needed.
check "innodb_buffer_pool_size_max is 80% of RAM, never below the pool" \
  test "$(size_to_mb "$MARIADB_PROFILE_BUFFER_MAX")" -eq "$(( $(mem_total_mb) * 80 / 100 > 128 ? $(mem_total_mb) * 80 / 100 : 128 ))"
check "the pool ceiling is written as a loose- option" \
  grep -q '^loose-innodb_buffer_pool_size_max = ' "$ROOT/lib/services.sh"
cnf_a=$(mktemp); cnf_b=$(mktemp)
printf 'innodb_buffer_pool_size = 4011M\nthread_pool_size = 8\n' > "$cnf_a"
printf 'innodb_buffer_pool_size = 128M\nloose-innodb_buffer_pool_size_max = 51349M\nthread_pool_size = 8\n' > "$cnf_b"
check "adding the pool ceiling alone does not force a restart" cnf_only_pool_changed "$cnf_a" "$cnf_b"
printf 'innodb_buffer_pool_size = 128M\nloose-innodb_buffer_pool_size_max = 51349M\nthread_pool_size = 9\ninnodb_flush_method = fsync\n' > "$cnf_b"
check "a non-dynamic key still forces the restart path" not cnf_only_pool_changed "$cnf_a" "$cnf_b"
rm -f "$cnf_a" "$cnf_b"
check "redo log is never smaller than the log buffer" \
  test "$(size_to_mb "$MARIADB_PROFILE_LOG_SIZE")" -ge "$(size_to_mb "$MARIADB_PROFILE_LOG_BUFFER")"
mariadb_compute_profile 2048
# mysqltuner's 25% ratio has no upper cap: a 16 GB pool gets a 4 GB log on
# every disk class, instead of being silently reduced to 12.5%.
mariadb_compute_profile 16384
check "a 16 GB pool gets a 4 GB redo log (25%, uncapped)" \
  test "$MARIADB_PROFILE_LOG_SIZE" = 4G
check "a 16 GB pool keeps the same RAM-sized log buffer" \
  test "$MARIADB_PROFILE_LOG_BUFFER" = "$lb_2g"
check "MariaDB shared profile keeps a usable connection ceiling" \
  bash -c "(( $MARIADB_PROFILE_MAX_CONN >= 200 && $MARIADB_PROFILE_MAX_CONN <= 2000 ))"

# A XenForo config on a persistent (p:) host keeps one connection per PHP
# worker open for the worker's lifetime; a second site served by the same
# pool needs its own transient connection on top (measured "Too many
# connections" at the old workers*1.25+50 ceiling).
php_pool_max_children() { printf '144'; }
app_persistent_db_configs() { printf '0'; }
# Keep the unit test hermetic: on a host where MariaDB is already running,
# mariadb_compute_profile keeps the live @@max_connections when it is higher
# (a deliberate production rule), which would mask the formula under test.
mariadb() { return 1; }
mariadb_compute_profile 2048
check "max_connections is workers*1.25+50 without persistent applications" \
  test "$MARIADB_PROFILE_MAX_CONN" -eq 230
app_persistent_db_configs() { printf '1'; }
mariadb_compute_profile 2048
check "one persistent application doubles the per-worker connection allowance" \
  test "$MARIADB_PROFILE_MAX_CONN" -eq 410 -a "$MARIADB_PROFILE_PERSISTENT_APPS" -eq 1
# --- audit 1.21.58: planner
# The 2000 cap never falls below the connections persistent applications
# hold open by themselves (c14): 600 workers x (3 persistent + 1) + 50.
php_pool_max_children() { printf '600'; }
app_persistent_db_configs() { printf '3'; }
mariadb_compute_profile 2048
check "max_connections cap rises to the persistent connection need" \
  test "$MARIADB_PROFILE_MAX_CONN" -eq $(( 600 * 4 + 50 ))
# Without persistent applications the flat 2000 cap still applies.
php_pool_max_children() { printf '1600'; }
app_persistent_db_configs() { printf '0'; }
mariadb_compute_profile 2048
check "max_connections keeps the 2000 cap without persistent applications" \
  test "$MARIADB_PROFILE_MAX_CONN" -eq 2000
# 1.22.52: the floor is the observed peak (Max_used_connections) plus a
# quarter, at most the live ceiling; a live ceiling an earlier run wrote is
# no longer kept by itself (max_connections only ever rose).
mc_live() { # live-max max-used -> MARIADB_PROFILE_MAX_CONN
  (
    php_pool_max_children() { printf '144'; }
    app_persistent_db_configs() { printf '0'; }
    systemctl() { [[ $* == *is-active* ]]; }
    stub_live=$1 stub_used=$2
    mariadb() {
      case "$*" in
        *'@@max_connections'*) printf '%s\n' "$stub_live" ;;
        *Max_used_connections*) printf 'Max_used_connections\t%s\n' "$stub_used" ;;
        *) return 1 ;;
      esac
    }
    mariadb_compute_profile 2048
    printf '%s' "$MARIADB_PROFILE_MAX_CONN"
  )
}
check "max_connections: a stale larger live ceiling (3000, peak 40) falls back to the formula (230)" \
  test "$(mc_live 3000 40)" -eq 230
check "max_connections: a real peak (400) keeps peak*1.25 (500) above the formula" \
  test "$(mc_live 3000 400)" -eq 500
check "max_connections: the peak floor never exceeds the live ceiling (peak 900, live 1000)" \
  test "$(mc_live 1000 900)" -eq 1000
php_pool_max_children() { printf '144'; }
app_persistent_db_configs() { printf '1'; }
unset -f mariadb
app_persistent_db_configs() { printf '0'; }  # keep the stub: unset -f would drop the real function too
php_pool_max_children() { printf '128'; }

valkey_lines=$(valkey_tuning_lines 512 allkeys-lru)
check "Valkey shared lines keep maxmemory and policy" \
  grep -qx 'maxmemory 512mb' <<<"$valkey_lines"
# 1.22.5: the io_threads opt-in was removed; io-threads is pinned to 1.
check "Valkey shared lines pin io-threads 1" \
  grep -qx 'io-threads 1' <<<"$valkey_lines"

printf '# BEGIN setup.sh optimize\nbootstrap.memory_lock: true\n# END setup.sh optimize\ncluster.name: keep\n' \
  > "$TMP/es-strip.yml"
elasticsearch_strip_managed "$TMP/es-strip.yml"
check "Elasticsearch strip removes only the optimize block" \
  grep -qx 'cluster.name: keep' "$TMP/es-strip.yml"
check "Elasticsearch strip removes the old performance key" \
  bash -c "! grep -q '^bootstrap.memory_lock' '$TMP/es-strip.yml'"

# --optimize must not create/resize swap.
check "optimize leaves swap untouched" \
  bash -c '! grep -q "configure_swap_auto" <<< "$1"' _ "$tuning_body"
detect_body=$(sed -n '/^detect_installed_services()/,/^}/p' "$ALL_SRC")
check "a serving redis-server is only reserved, never tuned" \
  bash -c 'grep -q "OPT_DETECTED+=(redis)" <<<"$1" && grep -qF "not tuned, its memory is reserved" <<<"$1"' _ "$detect_body"
check "no tuner runs for the redis tag" \
  bash -c '! grep -qE "^OPTIMIZE_ORDER=.*redis" "$1"' _ "$ROOT/lib/cli.sh"
out=$( valkey_is_ours() { return 1; }; redis_package_serving() { return 0; }
       detect_installed_services >/dev/null 2>&1
       printf '%s|%s' "${OPT_DETECTED[*]}" "${OPT_DETECT_NOTES[*]}" )
check "a serving redis-server package is detected as the redis tag" \
  grep -qF " redis " <<<" ${out%%|*} "
check "the redis-server package gets the not-tuned note" \
  grep -qF "Redis: the redis-server package still serves; not tuned, its memory is reserved" <<<"$out"
out=$( redis_package_serving() { return 1; }
       detect_installed_services >/dev/null 2>&1
       printf '%s' "${OPT_DETECTED[*]}" )
check "no redis tag without a serving redis-server" not grep -qF " redis " <<<" $out "
check "a valkey.conf left without a Valkey server is not a Valkey host" \
  grep -qF 'systemctl cat valkey-server.service' <<<"$detect_body"

# Diagnostics must not present absent services as connection failures.
diag_body=$(sed -n '/^run_diagnostics()/,/^}/p' "$ALL_SRC")
check "diagnostics reports absent Valkey as not installed" \
  grep -q 'Valkey is not installed' <<<"$diag_body"
check "diagnostics does not call the Valkey client when none is reachable" \
  grep -q 'diag_redis_cli' <<<"$diag_body"
check "diagnostics skips allocation explain when no shards are unassigned" \
  grep -q 'No unassigned shards; allocation explain is not needed' "$ALL_SRC"
check "diagnostics reports absent Elasticsearch as not installed" \
  grep -q 'Elasticsearch is not installed' <<<"$diag_body"
check "diagnostics gates Elasticsearch probes on installation" \
  grep -q 'diag_elasticsearch_installed' <<<"$diag_body"
check "diagnostics gates MariaDB probes on installation" \
  grep -q 'diag_mariadb_installed' <<<"$diag_body"
check "diagnostics reports absent MariaDB as not installed" \
  grep -q 'MariaDB is not installed' <<<"$diag_body"

# ---------------------------------------------------------------------------
# Fresh-install memory plan
# ---------------------------------------------------------------------------
# A fresh full-stack install cannot measure an empty database or index.  The
# planner must use the same empty-data floors as --optimize, otherwise
# Elasticsearch reserves 25% of RAM and MariaDB is left on its 256 MB floor.
mem_total_mb() { printf '27812'; }
nproc() { printf '16'; }
php_pool_max_children() { printf '144'; }
mariadb_data_size_mb() { return 0; }
mariadb_current_pool_mb() { return 0; }
elasticsearch_data_size_mb() { return 0; }
elasticsearch_current_heap_mb() { return 0; }
eval "$(declare -f pkg_ok | sed '1s/^pkg_ok/pkg_ok_saved/')"
pkg_ok() { return 1; }
OPT_DETECTED=(nginx php:8.5 mariadb valkey elastic)
OPT_INSTALL_PLAN=1
plan_memory_budget
OPT_INSTALL_PLAN=0
check "fresh install plans an empty database at 128 MB, like --optimize (1.22.50)" \
  test "$OPT_MARIADB_BUDGET_MB" -eq 128
check "fresh install uses the empty-index minimum" \
  test "$OPT_ES_BUDGET_MB" -eq 512
check "fresh install keeps the empty-database minimum" \
  test "$OPT_MARIADB_BUDGET_MB" -eq 128
check "fresh install full-stack plan stays inside the 80% budget" \
  test $(( OPT_PHP_BUDGET_MB + OPT_MARIADB_BUDGET_MB + OPT_VALKEY_BUDGET_MB + OPT_ES_BUDGET_MB + OPT_ES_DIRECT_BOOKED_MB + OPT_HUGEPAGES_MB )) \
       -le $(( 27812 * 80 / 100 ))
# An installer re-run on a host where MariaDB is installed measures the
# (empty) database like --optimize does: both plan 128 MB, so neither path
# reverses the other (RAM/16 vs 128 MB on every alternate run).
pkg_ok() { [[ $1 == mariadb-server ]]; }
mariadb_data_size_mb() { printf '0'; }
OPT_INSTALL_PLAN=1
plan_memory_budget
OPT_INSTALL_PLAN=0
check "installer re-run on an installed empty database plans 128 MB, like --optimize" \
  test "$OPT_MARIADB_BUDGET_MB" -eq 128
plan_memory_budget
check "--optimize on the same empty database plans the same 128 MB" \
  test "$OPT_MARIADB_BUDGET_MB" -eq 128
# From here on the planner must not depend on whether the machine running
# the suite has MariaDB installed: report it absent, delegate the rest.
pkg_ok() { [[ $1 == mariadb-server ]] && return 1; pkg_ok_saved "$@"; }
mariadb_data_size_mb() { return 0; }

# A database that has just been initialised reports a few MB of system data.
# data+5% is below the operational minimum, so a live database with no
# real rows gets 128 MB.
mariadb_data_size_mb() { printf '4'; }
OPT_DETECTED=(nginx php:8.5 mariadb valkey elastic)
OPT_INSTALL_PLAN=0
plan_memory_budget
check "measured-empty live database uses the 128 MB minimum" \
  test "$OPT_MARIADB_BUDGET_MB" -eq 128

# ---------------------------------------------------------------------------
# Live-data protection
# ---------------------------------------------------------------------------
# A live MariaDB pool far above the data+5% target is shrunk to it (online),
# and an Elasticsearch heap above store/4 is reduced to free RAM.
valkey_live_used_mb() { return 0; }
mariadb_data_size_mb() { printf '2048'; }
mariadb_current_pool_mb() { printf '4096'; }
elasticsearch_data_size_mb() { printf '512'; }
elasticsearch_current_heap_mb() { printf '4096'; }
OPT_DETECTED=(nginx php:8.5 mariadb valkey elastic)
OPT_INSTALL_PLAN=0
plan_memory_budget
check "live MariaDB pool far above the data+5% target is shrunk" \
  test "$OPT_MARIADB_KEPT_MB" -eq 0 -a "$OPT_MARIADB_BUDGET_MB" -le 2150
check "live Elasticsearch heap is reduced to the store/4 minimum" \
  test "$OPT_ES_KEPT_MB" -eq 0 -a "$OPT_ES_BUDGET_MB" -eq 512

valkey_live_used_mb() { printf '5000'; }
mariadb_current_pool_mb() { printf '0'; }
elasticsearch_current_heap_mb() { printf '0'; }
OPT_DETECTED=(nginx php:8.5 mariadb valkey elastic)
plan_memory_budget
check "live Valkey working set raises the cache budget with headroom" \
  test "$OPT_VALKEY_LIVE_MB" -eq 5000 -a "$OPT_VALKEY_BUDGET_MB" -ge 5500
valkey_live_used_mb() { return 0; }

# Priority allocation adapts to the installed set: MariaDB+Valkey only has no
# PHP or Elasticsearch reservation, and the live targets still fit.
mem_total_mb() { printf '27812'; }
mariadb_data_size_mb() { printf '5000'; }
mariadb_current_pool_mb() { printf '0'; }
elasticsearch_data_size_mb() { return 0; }
elasticsearch_current_heap_mb() { return 0; }
valkey_live_used_mb() { printf '500'; }
OPT_DETECTED=(mariadb valkey)
OPT_INSTALL_PLAN=0
plan_memory_budget
check "MariaDB+Valkey host reserves no PHP or Elasticsearch budget" \
  test "$OPT_PHP_BUDGET_MB" -eq 0 -a "$OPT_ES_BUDGET_MB" -eq 0
check "MariaDB+Valkey host fits the live database target" \
  test "$OPT_MARIADB_BUDGET_MB" -eq 5250
check "MariaDB+Valkey plan stays inside the 80% budget" \
  test $(( OPT_PHP_BUDGET_MB + OPT_MARIADB_BUDGET_MB + OPT_VALKEY_BUDGET_MB + OPT_ES_BUDGET_MB + OPT_ES_DIRECT_BOOKED_MB + OPT_HUGEPAGES_MB )) \
       -le $(( 27812 * 80 / 100 ))

# Full stack: the data targets are reserved and PHP receives the remainder.
mariadb_data_size_mb() { printf '8000'; }
elasticsearch_data_size_mb() { printf '1000'; }
valkey_live_used_mb() { printf '1000'; }
OPT_DETECTED=(nginx php:8.5 mariadb valkey elastic)
plan_memory_budget
check "full stack reserves MariaDB, Valkey and Elasticsearch first" \
  test "$OPT_MARIADB_BUDGET_MB" -eq 8400 \
       -a "$OPT_VALKEY_BUDGET_MB" -ge 1100 \
       -a "$OPT_ES_BUDGET_MB" -ge 512
check "full stack still gets a viable PHP pool" \
  test "$OPT_PHP_BUDGET_MB" -ge 512 -a "$OPT_PHP_CHILDREN" -ge 8
check "full stack priority plan stays inside the 80% budget" \
  test $(( OPT_PHP_BUDGET_MB + OPT_MARIADB_BUDGET_MB + OPT_VALKEY_BUDGET_MB + OPT_ES_BUDGET_MB + OPT_ES_DIRECT_BOOKED_MB + OPT_HUGEPAGES_MB )) \
       -le $(( 27812 * 80 / 100 ))
valkey_live_used_mb() { return 0; }

# ---------------------------------------------------------------------------
# Supported service combinations
# ---------------------------------------------------------------------------
# Every documented host layout must reserve only the services it actually has
# and still stay inside the shared 80% budget.
mem_total_mb() { printf '32768'; }
nproc() { printf '16'; }
php_pool_max_children() { printf '64'; }
php_worker_allowance_mb() { printf '96'; }
mariadb_data_size_mb() { printf '2000'; }
mariadb_data_dir_size_mb() { printf '0'; }
mariadb_current_pool_mb() { printf '0'; }
elasticsearch_data_size_mb() { printf '1000'; }
elasticsearch_data_dir_size_mb() { printf '0'; }
elasticsearch_current_heap_mb() { printf '0'; }
valkey_live_used_mb() { printf '500'; }
valkey_data_size_mb() { printf '0'; }

check_combo() {
  local name=$1 spec=$2 want_php=$3 want_maria=$4 want_cache=$5 want_es=$6 ok=1
  read -r -a OPT_DETECTED <<< "$spec"
  OPT_INSTALL_PLAN=0
  plan_memory_budget
  local total=$(( OPT_PHP_BUDGET_MB + OPT_MARIADB_BUDGET_MB + OPT_VALKEY_BUDGET_MB + OPT_ES_BUDGET_MB + OPT_ES_DIRECT_BOOKED_MB + OPT_HUGEPAGES_MB ))
  if (( want_php )); then (( OPT_PHP_BUDGET_MB > 0 )) || ok=0; else (( OPT_PHP_BUDGET_MB == 0 )) || ok=0; fi
  if (( want_maria )); then (( OPT_MARIADB_BUDGET_MB > 0 )) || ok=0; else (( OPT_MARIADB_BUDGET_MB == 0 )) || ok=0; fi
  if (( want_cache )); then (( OPT_VALKEY_BUDGET_MB > 0 )) || ok=0; else (( OPT_VALKEY_BUDGET_MB == 0 )) || ok=0; fi
  if (( want_es )); then (( OPT_ES_BUDGET_MB > 0 )) || ok=0; else (( OPT_ES_BUDGET_MB == 0 )) || ok=0; fi
  check "${name}: reserves only installed services" test "$ok" -eq 1
  check "${name}: stays inside the 80% budget" test "$total" -le $(( 32768 * 80 / 100 ))
}

check_combo "nginx+PHP+MariaDB+Valkey+Elasticsearch" \
  "nginx php:8.5 mariadb valkey elastic" 1 1 1 1
check_combo "nginx+PHP+MariaDB+Elasticsearch" \
  "nginx php:8.5 mariadb elastic" 1 1 0 1
check_combo "nginx+PHP+MariaDB+Valkey" \
  "nginx php:8.5 mariadb valkey" 1 1 1 0
check_combo "nginx+PHP+Valkey" \
  "nginx php:8.5 valkey" 1 0 1 0
check_combo "nginx+PHP" \
  "nginx php:8.5" 1 0 0 0
check_combo "MariaDB alone" \
  "mariadb" 0 1 0 0
check_combo "Elasticsearch alone" \
  "elastic" 0 0 0 1
valkey_live_used_mb() { return 0; }

# An existing server may already allow more than the computed thread*32
# ceiling.  A tune must preserve it instead of rewriting it to 2000.
systemctl() { return 0; }
mariadb() { case "$*" in *Max_used*) printf "Max_used_connections\t4800\n" ;; *) printf "5000\n" ;; esac; }
mariadb_compute_profile 4096
check "existing max_connections above 2000 that traffic used is preserved" \
  test "$MARIADB_PROFILE_MAX_CONN" -eq 5000
unset -f mariadb systemctl

# A database-only host has no competing service, so it must keep the larger
# 80%-of-usable fallback instead of the shared-host floor.
mariadb_data_size_mb() { return 0; }
OPT_DETECTED=(mariadb)
OPT_INSTALL_PLAN=1
plan_memory_budget
OPT_INSTALL_PLAN=0
check "database-only fresh install plans 128 MB for an empty database, like --optimize" \
  test "$OPT_MARIADB_BUDGET_MB" -eq 128

# ---------------------------------------------------------------------------
# --restart-all plan de-duplicates the Valkey unit alias
# ---------------------------------------------------------------------------
systemctl() {
  case "$1 $2 $3" in
    "is-active --quiet valkey-server") return 0 ;;
    "is-active --quiet valkey") return 0 ;;
    *) return 1 ;;
  esac
}
detect_installed_services() { OPT_DETECTED=(nginx mariadb valkey); }
list_active_php_units() { return 0; }
plan_out=$(restart_all_plan 2>&1)
active_line=$(sed -n 's/^Active services: *//p' <<<"$plan_out")
check "restart-all plan lists the Valkey alias only once" \
  test "$(grep -o 'valkey' <<<"$active_line" | wc -l | tr -d ' ')" -eq 1

# ---------------------------------------------------------------------------
# Run-log robustness
# ---------------------------------------------------------------------------
run_log_body=$(sed -n '/^start_run_log()/,/^}/p' "$ALL_SRC")
check "run log name is unique per process" \
  grep -Fq 'setup_${stamp}-$$.log' <<<"$run_log_body"
on_error_body=$(sed -n '/^on_error()/,/^}/p' "$ALL_SRC")
check "on_error ignores SIGPIPE from a closed pipe" \
  grep -q 'rc == 141' <<<"$on_error_body"

# A stock Ubuntu image ships wget but not curl; --optimize must be able to
# fetch its nginx tree without installing a package.
fetch_body=$(declare -f fetch_server_configs)
check "config fetch falls back to wget when curl is absent" \
  grep -q 'wget -q --https-only' <<<"$fetch_body"
check "config fetch still prefers curl" \
  bash -c 'a=$(grep -n "curl -fsSL" <<<"$1" | cut -d: -f1); b=$(grep -n "wget -q" <<<"$1" | cut -d: -f1); [[ -n $a && -n $b && $a -lt $b ]]' _ "$fetch_body"


# ---------------------------------------------------------------------------
# 1.9.0: shared sizing helpers (install/optimize parity) and hardware rules
# ---------------------------------------------------------------------------
# The pool factor is hardware-derived; pin it here so the arithmetic below
# is deterministic on any test host.  The adaptive rule itself is covered
# separately at the end of this block.
export SETUP_PHP_WORKERS_PER_CPU=2
HOST_SERVER_TYPE=dedi
check "php_children_floor: 2 per core on dedicated hardware" \
  test "$(php_children_floor 65536 16)" -eq 32
HOST_SERVER_TYPE=vps
check "php_children_floor: the same 2-per-core pin on a VPS" \
  test "$(php_children_floor 65536 16)" -eq 32
check "php_children_floor: RAM does not lower the per-CPU count" \
  test "$(php_children_floor 2048 16)" -eq 32
check "php_children_floor: two workers per logical CPU" \
  test "$(php_children_floor 65536 16)" -eq 32
check "php_children_floor: a 1-2 core VPS keeps 2 per CPU" \
  test "$(php_children_floor 1024 2)" -eq 4

# --- --upgrade-php parsing and extension mapping (1.20.0) ------------------
check "upgrade parse: --upgrade-php=8.6" \
  test "$( UPGRADE_PHP=''; UPGRADE_PHP_SEEN=0; parse_args --upgrade-php=8.6; printf '%s' "$UPGRADE_PHP" )" = 8.6
check "upgrade parse: --upgrade-php 8.6" \
  test "$( UPGRADE_PHP=''; UPGRADE_PHP_SEEN=0; parse_args --upgrade-php 8.6; printf '%s' "$UPGRADE_PHP" )" = 8.6
check "upgrade parse: a second --upgrade-php fails" \
  test "$( UPGRADE_PHP=''; UPGRADE_PHP_SEEN=0; rc=0; ( parse_args --upgrade-php=8.6 --upgrade-php=8.5 ) >/dev/null 2>&1 || rc=$?; printf '%s' "$rc" )" -ne 0

# --- adaptive pool factor (1.19.0) -----------------------------------------
check "php_children_from_tenths: one worker per core" \
  test "$(php_children_from_tenths 16 10)" -eq 16
check "php_children_from_tenths: one and a half per core rounds up" \
  test "$(php_children_from_tenths 15 15)" -eq 23
check "php_children_from_tenths: two per core" \
  test "$(php_children_from_tenths 16 20)" -eq 32
check "php_children_from_tenths: never fewer than two workers" \
  test "$(php_children_from_tenths 1 10)" -eq 2
check "php_children_from_tenths: rejects a zero factor" \
  test "$(php_children_from_tenths 16 0)" -eq 16
check "pool factor: local database on flash bare metal is 1.0/core" \
  test "$( storage_class() { printf nvme; }; host_has_local_db() { return 0; }; host_server_type() { printf dedi; }; SETUP_PHP_WORKERS_PER_CPU='' php_workers_per_cpu_tenths )" -eq 10
check "pool factor: a spinning disk keeps 2.0/core of headroom" \
  test "$( storage_class() { printf hdd; }; host_has_local_db() { return 0; }; host_server_type() { printf dedi; }; SETUP_PHP_WORKERS_PER_CPU='' php_workers_per_cpu_tenths )" -eq 20
check "pool factor: a remote database keeps 1.5/core" \
  test "$( storage_class() { printf nvme; }; host_has_local_db() { return 1; }; host_server_type() { printf dedi; }; SETUP_PHP_WORKERS_PER_CPU='' php_workers_per_cpu_tenths )" -eq 15
check "pool factor: a shared vCPU keeps 1.5/core" \
  test "$( storage_class() { printf ssd; }; host_has_local_db() { return 0; }; host_server_type() { printf vps; }; SETUP_PHP_WORKERS_PER_CPU='' php_workers_per_cpu_tenths )" -eq 15
check "pool factor: SETUP_PHP_WORKERS_PER_CPU pins the factor" \
  test "$(SETUP_PHP_WORKERS_PER_CPU=1.5 php_workers_per_cpu_tenths)" -eq 15
check "pool factor: a local MariaDB in this install run counts as local" \
  test "$( storage_class() { printf nvme; }; OPT_DETECTED=(); ENABLED=([mariadb]=1); host_server_type() { printf dedi; }; SETUP_PHP_WORKERS_PER_CPU='' php_workers_per_cpu_tenths )" -eq 10
HOST_SERVER_TYPE=dedi

check "sysctl_target_somaxconn scales with CPUs on dedicated hardware" \
  test "$(effective_cpus() { printf '16'; }; sysctl_target_somaxconn)" -eq 65536
HOST_SERVER_TYPE=vps
check "sysctl_target_somaxconn is capped on a VPS" \
  test "$(effective_cpus() { printf '64'; }; sysctl_target_somaxconn)" -eq 65536
HOST_SERVER_TYPE=dedi

check "swap target has a 1 GiB floor" \
  test "$(swap_target_bytes $(( 512 * 1024 * 1024 )))" -eq $(( 1024 * 1024 * 1024 ))
check "swap target is capped at 8 GiB on dedicated hardware" \
  test "$(swap_target_bytes $(( 256 * 1024 * 1024 * 1024 )))" -eq $(( 8 * 1024 * 1024 * 1024 ))
HOST_SERVER_TYPE=vps
check "swap target is capped at 4 GiB on a VPS" \
  test "$(swap_target_bytes $(( 64 * 1024 * 1024 * 1024 )))" -eq $(( 4 * 1024 * 1024 * 1024 ))
HOST_SERVER_TYPE=dedi

mariadb_storage_class() { printf 'nvme'; }
check "innodb_io_capacity: NVMe on dedicated hardware" \
  test "$(mariadb_io_capacity)" = '10000 20000'
HOST_SERVER_TYPE=vps
check "innodb_io_capacity: NVMe on a VPS is held back by provider IOPS" \
  test "$(mariadb_io_capacity)" = '3000 6000'
HOST_SERVER_TYPE=dedi
mariadb_storage_class() { printf 'hdd'; }
check "innodb_io_capacity: rotational disk" \
  test "$(mariadb_io_capacity)" = '400 800'
check "innodb_io_capacity: SETUP_MARIADB_IO_CAPACITY pins a host" \
  test "$(SETUP_MARIADB_IO_CAPACITY='1500 3000' mariadb_io_capacity)" = '1500 3000'
mem_total_mb() { printf '65536'; }
effective_cpus() { printf '16'; }
php_pool_max_children() { printf '144'; }
OPT_PHP_CHILDREN=0
mariadb_compute_profile 4096
check "MariaDB profile: HDD flushes neighbours and keeps 4 I/O threads" \
  test "$MARIADB_PROFILE_FLUSH_NEIGHBORS" -eq 1 -a "$MARIADB_PROFILE_IO_THREADS" -eq 4
check "MariaDB profile: max_connections follows the PHP pool" \
  test "$MARIADB_PROFILE_MAX_CONN" -eq 230
check "MariaDB profile: tmp_table_size scales with RAM and stays under pool/8" \
  test "$MARIADB_PROFILE_TMP_MB" -eq 256
mariadb_storage_class() { printf 'nvme'; }
mariadb_compute_profile 1024
check "MariaDB profile: NVMe keeps flush_neighbors=0 and 8 I/O threads" \
  test "$MARIADB_PROFILE_FLUSH_NEIGHBORS" -eq 0 -a "$MARIADB_PROFILE_IO_THREADS" -eq 8
check "MariaDB profile: tmp_table_size is capped at pool/8" \
  test "$MARIADB_PROFILE_TMP_MB" -eq 128
# A 128 MB pool is smaller than the RAM/256 figure (256 MB on this 64 GB
# stub); the cap must still win, with 32 MB as the legal floor.
mariadb_compute_profile 128
check "MariaDB profile: tmp_table_size never exceeds a tiny pool" \
  test "$MARIADB_PROFILE_TMP_MB" -eq 32
mariadb_compute_profile 1024
check "MariaDB profile: thread_cache_size scales with CPUs" \
  test "$MARIADB_PROFILE_THREAD_CACHE" -eq 128
check "MariaDB profile: LRU scan depth follows io_capacity" \
  test "$MARIADB_PROFILE_LRU_DEPTH" -eq 2048
php_pool_max_children() { printf '0'; }
mariadb_compute_profile 1024
check "MariaDB profile: no PHP pool falls back to CPU x 32 connections" \
  test "$MARIADB_PROFILE_MAX_CONN" -eq 512

check "valkey_maxclients has a 10000 floor" \
  test "$(valkey_maxclients)" -eq 10000
# 512 children (4048 clients) stays under the 10000 floor, so the old
# "-eq 4048 -o -eq 10000" assertion could not see the growth it named.
php_pool_max_children() { printf '3000'; }
check "valkey_maxclients grows with the PHP pool (3000 x 4 + 2000)" \
  test "$(valkey_maxclients)" -eq 14000
php_pool_max_children() { printf '30000'; }
check "valkey_maxclients is capped at 100000" \
  test "$(valkey_maxclients)" -eq 100000
php_pool_max_children() { printf '0'; }
check "the removed valkey_clamp_io_threads is gone (1.22.5)" \
  not declare -F valkey_clamp_io_threads

# service_mem_mb: the planned value wins; a stand-alone call uses the same
# floors as the planner so an install and a later --optimize agree.
OPT_MARIADB_BUDGET_MB=0; OPT_VALKEY_BUDGET_MB=0; OPT_ES_BUDGET_MB=0
check "service_mem_mb mariadb fallback is the empty-database 128 MB (1.22.50)" test "$(service_mem_mb mariadb)" -eq 128
check "service_mem_mb valkey fallback is the RAM/64 planner floor (1 GB cap)" test "$(service_mem_mb valkey)" -eq 1024
check "service_mem_mb elastic fallback is 25% of RAM on a 512 MB step" test "$(service_mem_mb elastic)" -eq 16384
OPT_ES_BUDGET_MB=1000
check "service_mem_mb never re-rounds a planned Elasticsearch heap" test "$(service_mem_mb elastic)" -eq 1000
OPT_ES_BUDGET_MB=0

# Explicit sizes are reserved verbatim by the plan, never scaled.
mkdir -p "$SETUP_STATE_DIR"
printf 'mariadb_size_mb=20000\nvalkey_mb=4096\n' > "$SETUP_STATE_DIR/explicit-options.conf"
mem_total_mb() { printf '32768'; }
mariadb_data_size_mb() { printf '0'; }
elasticsearch_data_size_mb() { printf '0'; }
elasticsearch_current_heap_mb() { printf '0'; }
mariadb_current_pool_mb() { printf '0'; }
valkey_live_used_mb() { return 0; }
OPT_DETECTED=(nginx php:8.5 mariadb valkey elastic)
# 20000 + 4096 + the 512 MB heap and its 256 MB direct share no longer fit
# beside the PHP floor: the plan says so (stderr) instead of hiding it.
plan_memory_budget 2>/dev/null
check "explicit sizes that crowd out the ES direct share report an overcommit" test "$OPT_MEM_OVERCOMMIT_MB" -gt 0
check "explicit MariaDB size is reserved verbatim" test "$OPT_MARIADB_BUDGET_MB" -eq 20000
check "explicit Valkey size is reserved verbatim" test "$OPT_VALKEY_BUDGET_MB" -eq 4096
check "the flexible tiers absorb the squeeze" test "$OPT_ES_BUDGET_MB" -eq 512
# --- audit 1.21.58: planner

# 1.22.41: there is no --php children=; a php_children line an older release
# recorded is ignored by the planner (the pool is the hardware target).
# Arguments: reset pending (0/1), live MariaDB data MB.
explicit_php_plan() {
  (
    effective_cpus() { printf '8'; }
    hugepages_reserved_mb() { printf '0'; }
    php_primary_version() { printf '8.5'; }
    php_worker_allowance_mb() { printf '100'; }
    php_pool_max_children() { printf '0'; }
    maria_data_stub=${2:-0}
    mariadb_data_size_mb() { printf '%s' "$maria_data_stub"; }
    OPT_DETECTED=(php:8.5 mariadb)
    OPT_PLAN_RESET_PENDING=${1:-0}
    plan_memory_budget 2>/dev/null
    printf '%s %s %s %s' "$OPT_PHP_CHILDREN" "$OPT_PHP_BUDGET_MB" "$OPT_MEM_OVERCOMMIT_MB" "$OPT_MARIADB_BUDGET_MB"
  )
}
rm -f "$SETUP_STATE_DIR/explicit-options.conf"
read -r base_kids _ _ _ <<<"$(explicit_php_plan 0)"
printf 'php_children=200\nmariadb_size_mb=20000\n' > "$SETUP_STATE_DIR/explicit-options.conf"
read -r ex_kids _ _ ex_maria <<<"$(explicit_php_plan 0)"
check "plan: a stale php_children= from an older release is ignored" \
  test "$ex_kids" -eq "$base_kids" -a "$ex_kids" -ne 200
check "plan: an explicit MariaDB size beside it is still reserved" \
  test "$ex_maria" -eq 20000
# --optimize --dry-run: the real run moves explicit-options.conf away before
# planning, so the preview must plan without it (c8).
read -r _ _ _ dry_maria <<<"$(explicit_php_plan 1)"
check "plan: a pending profile reset hides explicit sizes from the preview" \
  test "$dry_maria" -ne 20000
check "plan_explicit_option returns nothing while a reset is pending" \
  test -z "$(OPT_PLAN_RESET_PENDING=1 plan_explicit_option mariadb_size_mb 2>/dev/null || true)"
check "plan_explicit_option reads the file when no reset is pending" \
  test "$(OPT_PLAN_RESET_PENDING=0 plan_explicit_option mariadb_size_mb)" = 20000
rm -f "$SETUP_STATE_DIR/explicit-options.conf"
unset -f explicit_php_plan
rm -f "$SETUP_STATE_DIR/explicit-options.conf"

# record_explicit_options writes the sizes the installers used to record.
ENABLED=([mariadb]=1 [valkey]=1 [elastic]=1 [php]=1)
OPT=([mariadb.size]=4gb [valkey.ram]=512m [elastic.ram]=2g)
record_explicit_options
check "record_explicit_options stores MariaDB size in MB" \
  test "$(explicit_option mariadb_size_mb)" = 4096
check "record_explicit_options stores Valkey and Elasticsearch sizes" \
  test "$(explicit_option valkey_mb)" = 512 -a "$(explicit_option elastic_mb)" = 2048
OPT=([mariadb.size]=auto)
record_explicit_options
check "record_explicit_options clears a value that is now auto" \
  bash -c "! grep -q '^mariadb_size_mb=' '$SETUP_STATE_DIR/explicit-options.conf'"
rm -f "$SETUP_STATE_DIR/explicit-options.conf"
ENABLED=()
OPT=()

# valkey_apply_config writes the same file from any starting point.
printf 'save 3600 1\nsave 300 100\nprotected-mode no\nmaxmemory 1gb\ndaemonize no\nio-threads 4\n' > "$TMP/valkey.conf"
valkey_apply_config "$TMP/valkey.conf" valkey 512 allkeys-lru /run/valkey/valkey.sock
check "valkey_apply_config replaces old RDB saves with the 5-minute snapshot and drops protected-mode no" \
  bash -c "! grep -qE '^(save 3600|save 300 100|protected-mode no)' '$TMP/valkey.conf' && grep -qx 'save 300 1' '$TMP/valkey.conf'"
check "valkey_apply_config keeps operator directives" grep -qx 'daemonize no' "$TMP/valkey.conf"
# 1.22.5: a file an earlier run wrote with io-threads 4 moves back to 1.
check "valkey_apply_config resets io-threads 4 to 1 (1.22.5)" \
  bash -c "grep -qx 'io-threads 1' '$TMP/valkey.conf' && [ \"\$(grep -c '^io-threads ' '$TMP/valkey.conf')\" -eq 1 ]"
valkey_hash=$(md5sum "$TMP/valkey.conf" | awk '{print $1}')
valkey_apply_config "$TMP/valkey.conf" valkey 512 allkeys-lru /run/valkey/valkey.sock
check "valkey_apply_config is idempotent" test "$valkey_hash" = "$(md5sum "$TMP/valkey.conf" | awk '{print $1}')"
no_startup_keys() { ! valkey_runtime_settings 512 allkeys-lru | grep -qE '^(tcp-backlog|io-threads) '; }
check "valkey_runtime_settings drops the startup-only keys" no_startup_keys
keeps_maxmemory() { valkey_runtime_settings 512 allkeys-lru | grep -qx 'maxmemory 512mb'; }
# The assertion used to sit outside check() (`check ... bash -c "true" && ...`),
# so the check always passed and a failure only tripped set -e.
check "valkey_runtime_settings keeps maxmemory" keeps_maxmemory

check "write_service_limits_dropin reports a change" \
  write_service_limits_dropin "$TMP/dropin/limits.conf" $'[Service]\nLimitNOFILE=1'
not_changed() { ! write_service_limits_dropin "$@"; }
check "write_service_limits_dropin is silent when identical" \
  not_changed "$TMP/dropin/limits.conf" $'[Service]\nLimitNOFILE=1'

hostname_valid() {
  validate_hostname web1 && validate_hostname web1.example.com && validate_hostname 16c-32g-1T
}
hostname_invalid() {
  ! validate_hostname a..b && ! validate_hostname a-.b && ! validate_hostname .a \
    && ! validate_hostname "$(printf 'a%.0s' {1..65})"
}
check "hostname validation accepts normal host and FQDN names" hostname_valid
check "hostname validation rejects empty labels, bad labels and >64 chars" hostname_invalid
# The host file is sourced as root: a value with a quote or a command
# substitution must stay data.
tune_file="$TMP/host-tuning"
inject_marker="$TMP/inject-ran"
SETUP_TUNING_FILE=$tune_file persist_tuning_var XF_MEMBER_GZIP \
  '192.0.2.50"; touch '"$inject_marker"'; echo "'
check "a persisted tuning value is shell-quoted, not executed when sourced" \
  bash -c '. "$1"; [[ ! -e $2 ]] && [[ $XF_MEMBER_GZIP == *"touch "* ]]' \
    _ "$tune_file" "$inject_marker"
cf_file="$TMP/cf-tuning"
( CF_SELF_SIGNED=0 CF_SELF_SIGNED_PERSIST=1 SETUP_TUNING_FILE="$cf_file" \
    cloudflare_tls_migrate /nonexistent 0 ) >/dev/null 2>&1
check "an explicit SETUP_CF_SELF_SIGNED is persisted for the next --optimize" \
  grep -qx 'CF_SELF_SIGNED=0' "$cf_file"
cf_file2="$TMP/cf-tuning-dry"
( CF_SELF_SIGNED=0 CF_SELF_SIGNED_PERSIST=1 SETUP_TUNING_FILE="$cf_file2" \
    cloudflare_tls_migrate /nonexistent 1 ) >/dev/null 2>&1
check "a dry run does not persist CF_SELF_SIGNED" test ! -e "$cf_file2"

mkdir -p "$TMP/datadir"
dd if=/dev/zero of="$TMP/datadir/ib_logfile0" bs=1M count=8 status=none
dd if=/dev/zero of="$TMP/datadir/data.ibd" bs=1M count=2 status=none
check "dir_size_mb excludes the given patterns" \
  test "$(dir_size_mb "$TMP/datadir" 'ib_logfile*')" -le 3
check "wait_for_cmd succeeds on the first good probe" wait_for_cmd 3 true
not_wait() { ! wait_for_cmd 1 false; }
check "wait_for_cmd fails after the last attempt" not_wait


# ---------------------------------------------------------------------------
# 1.11.0: shared helpers and hardware rules added by the audit
# ---------------------------------------------------------------------------
check "cgroup_quota_cpus rounds a fractional quota up to one CPU" \
  test "$(cgroup_quota_cpus 50000 100000)" = 1
check "cgroup_quota_cpus rounds 1.5 CPUs up to 2" \
  test "$(cgroup_quota_cpus 150000 100000)" = 2
check "cgroup_quota_cpus returns 0 without a numeric quota" \
  test "$(cgroup_quota_cpus max 100000)" = 0

# php_children_floor is the one rule for the pool writer and the dry run
# (1.22.41: no explicit count, no live-pool or budget override).
host_is_vps() { return 1; }
check "php_children_floor gives a 64-thread host 128 workers at the pinned factor" \
  test "$(php_children_floor 131072 64)" = 128
check "php_children_floor gives a 2-core box 4 workers at the pinned factor" \
  test "$(php_children_floor 2048 2)" = 4
check "the pool writer uses php_children_floor and no explicit option" \
  bash -c 'b=$(sed -n "/^tune_php_fpm_version()/,/^}/p" "$1"); grep -q "max_children=\$(php_children_floor " <<<"$b" && ! grep -q "explicit_option php_" <<<"$b"' _ "$ALL_SRC"

# Brotli level: explicit, else 1 (1.22.5) on every host size.
effective_cpus() { printf 16; }
check "nginx_brotli_level honours SETUP_BROTLI_LEVEL" \
  test "$(SETUP_BROTLI_LEVEL=7 nginx_brotli_level)" = 7
check "nginx_brotli_level ignores an invalid SETUP_BROTLI_LEVEL" \
  test "$(SETUP_BROTLI_LEVEL=99 nginx_brotli_level)" = 1
effective_cpus() { printf 2; }
check "nginx_brotli_level is 1 on a 2 CPU host too" \
  test "$(nginx_brotli_level)" = 1
effective_cpus() { printf 16; }
# 1.22: nginx is compiled with Brotli as a static module and without zstd.
# Compression installs nothing and writes no load_module.
zt_no_install() {
  local b; b=$(declare -f ensure_nginx_compression)
  [[ $b != *apt_install* && $b != *load_module* ]]
}
check "ensure_nginx_compression installs nothing and writes no load_module" zt_no_install
# nginx_static_brotli: a static ngx_brotli in nginx -V is 0, a dynamic or no
# Brotli is 1, a missing binary is 2.
nb_static()  { printf 'nginx version: nginx/1.29.4\nconfigure arguments: --prefix=/x --add-module=/build/ngx_brotli --with-threads\n' >&2; }
nb_dynamic() { printf 'nginx version: nginx/1.29.4\nconfigure arguments: --prefix=/x --add-dynamic-module=/build/ngx_brotli\n' >&2; }
nb_rc() { local rc=0; nginx_static_brotli "$1" || rc=$?; printf '%s' "$rc"; }
check "nginx_static_brotli: a static ngx_brotli is found in nginx -V" test "$(nb_rc nb_static)" = 0
check "nginx_static_brotli: a dynamic ngx_brotli does not count (no load_module is written)" test "$(nb_rc nb_dynamic)" = 1
check "nginx_static_brotli: a missing binary is status 2" test "$(nb_rc "$TMP/no-such-nginx")" = 2
nb_filter() { printf 'nginx version: nginx/1.31.10\nconfigure arguments: --prefix=/x --add-module=/build/ngx_brotli/filter --with-threads\n' >&2; }
check "nginx_static_brotli: the 1.22.1 filter-only form (--add-module=.../ngx_brotli/filter) is found" test "$(nb_rc nb_filter)" = 0
# brotli.conf is rebuilt from the template (dynamic Brotli at the profile
# level), or written from defaults when the template is missing.
bt=$TMP/brotli-static; rm -rf "$bt"; mkdir -p "$bt/http.d"
printf 'http {\n}\n' > "$bt/nginx.conf"
printf 'brotli on;\nbrotli_comp_level 5;\nbrotli_types text/css;\n' > "$bt/http.d/brotli_conf"
printf '# Managed by setup.sh: dynamic Brotli from http.d/brotli_conf.\nbrotli on;\nbrotli_comp_level 4;\n' > "$bt/http.d/brotli.conf"
( NGINX_TEST_BIN=nb_filter ensure_nginx_compression "$bt" ) >/dev/null 2>&1 || true
check "brotli.conf from the template keeps dynamic Brotli at the profile level" \
  bash -c 'grep -qx "brotli on;" "$1" && grep -qx "brotli_comp_level 1;" "$1"' _ "$bt/http.d/brotli.conf"
rm -f "$bt/http.d/brotli_conf"
( NGINX_TEST_BIN=nb_filter ensure_nginx_compression "$bt" ) >/dev/null 2>&1 || true
check "brotli.conf without a template has no brotli_static" not grep -q 'brotli_static' "$bt/http.d/brotli.conf"
check "brotli.conf without a template still turns dynamic Brotli on" grep -qx 'brotli on;' "$bt/http.d/brotli.conf"
unset bt; unset -f nb_filter
unset -f zt_no_install nb_static nb_dynamic nb_rc

# 1.22.41: no server= option; host_server_type always detects.
HOST_SERVER_TYPE=""
detect_server_type() { printf vps; }
check "host_server_type follows detection" test "$(host_server_type)" = vps
HOST_SERVER_TYPE=""
detect_server_type() { printf dedi; }
check "host_server_type maps anything but vps to dedi" test "$(host_server_type)" = dedi

# MariaDB profile: table caches follow max_connections, the redo log is 25%
# of the pool on every disk class (no cap).
php_pool_max_children() { printf 1000; }
mariadb_storage_class() { printf nvme; }
mariadb_io_capacity() { printf '10000 20000'; }
mariadb_compute_profile 32768
check "table_open_cache follows max_connections (1000 workers -> 1300 -> 20800)" \
  test "$MARIADB_PROFILE_OPEN_CACHE" -eq 20800
check "redo log is capped at 4 GB for a 32 GB pool on NVMe" \
  test "$(size_to_mb "$MARIADB_PROFILE_LOG_SIZE")" -eq 4096
mariadb_storage_class() { printf ssd; }
mariadb_compute_profile 32768
check "redo log is capped at 4 GB on SSD too (no disk-class cap)" \
  test "$(size_to_mb "$MARIADB_PROFILE_LOG_SIZE")" -eq 4096
php_pool_max_children() { printf 0; }
effective_cpus() { printf 4; }
mariadb_compute_profile 2048
check "table_open_cache keeps the 4000 floor on a small host (4 CPUs, 200 connections)" \
  test "$MARIADB_PROFILE_OPEN_CACHE" -eq 4000
effective_cpus() { printf 16; }

# Overcommit is reported when the service floors cannot fit.
nproc() { printf 1; }
mem_total_mb() { printf 1024; }
mariadb_data_size_mb() { printf 0; }
mariadb_current_pool_mb() { printf 0; }
elasticsearch_data_size_mb() { printf 0; }
elasticsearch_current_heap_mb() { printf 0; }
valkey_live_used_mb() { printf 0; }
OPT_DETECTED=(nginx php:8.5 mariadb valkey elastic)
plan_memory_budget 2>/dev/null
check "a 1 GB host running every service reports an overcommit" \
  test "${OPT_MEM_OVERCOMMIT_MB:-0}" -gt 0
mem_total_mb() { printf 27812; }
nproc() { printf 16; }
plan_memory_budget 2>/dev/null
check "a 27 GB host reports no overcommit" \
  test "${OPT_MEM_OVERCOMMIT_MB:-0}" -eq 0

# Source-level guards for rules that need root or /sys to exercise.
io_body=$(sed -n '/^configure_io_tuning()/,/^}/p' "$ALL_SRC")
check "udev I/O rule matches whole disks only" \
  bash -c "[[ \$(grep -c 'ENV{DEVTYPE}==\"disk\"' <<<\"\$0\") -eq 4 ]]" "$io_body"
check "md/dm arrays on flash get a readahead-only rule" \
  bash -c 'grep -q "KERNEL==\"md\*|dm-\*\", ATTR{bdi/read_ahead_kb}=\"128\"$" <<<"$1" && ! grep "KERNEL==\"md\*|dm-\*\"" <<<"$1" | grep -q scheduler' _ "$io_body"
check "the md/dm readahead rule is written only for nvme/ssd hosts" \
  bash -c 'grep -B4 "md\\*|dm-" <<<"$1" | grep -q "nvme|ssd)"' _ "$io_body"
check "udev re-trigger skips empty devices (BMC virtual floppies)" \
  grep -q -- "--attr-nomatch=size=0" <<<"$io_body"
check "udev re-trigger is limited to whole disks of the matched names" \
  bash -c 'grep -q -- "--property-match=DEVTYPE=disk" <<<"$1" && ! grep -q "udevadm trigger --subsystem-match=block --action=change" <<<"$1"' _ "$io_body"
check "PHP memory_limit drops to 128M under 2 GB" \
  grep -q '(( ram_mb < 2048 )) && PHP_PROFILE_MEMORY_MB=128' <<<"$(sed -n '/^php_ini_profile()/,/^}/p' "$ALL_SRC")"
sysctl_body=$(sed -n '/^configure_sysctl()/,/^}/p' "$ALL_SRC")
check "min_free_kbytes floor scales below 4 GB" \
  grep -q 'min_free < 16384' <<<"$sysctl_body"
check "min_free_kbytes: a live value our own profile wrote is not kept (1.22.52)" \
  grep -qF '$live_min_free != "$ours_min_free"' <<<"$sysctl_body"

# ---------------------------------------------------------------------------
# App-aware worker cap and asset precompression (1.11.0)
# ---------------------------------------------------------------------------
mkdir -p "$TMP/capsite/conf.d" "$TMP/capsite/xf/src" "$TMP/capsite/wp" "$TMP/capsite/other"
printf 'server {\n    root %s;\n    include h5bp/php_xf.conf;\n}\n' "$TMP/capsite/xf" > "$TMP/capsite/conf.d/xf.conf"
: > "$TMP/capsite/xf/src/XF.php"
printf "<?php\n\$config['db']['host'] = 'localhost';\n" > "$TMP/capsite/xf/src/config.php"
check "nginx_vhost_root reads the root directive" \
  test "$(nginx_vhost_root "$TMP/capsite/conf.d/xf.conf")" = "$TMP/capsite/xf"
# A generated vhost (a redirect-only block or a generated terminator) has no
# root directive.  The lookup must print nothing and return 0: under
# `set -e` + inherit_errexit the old grep pipeline returned 1 and the
# --upgrade-php preflight (which walks every conf.d file) printed false
# "[ERR] command failed" lines.
printf 'server {\n    listen 443 ssl;\n    server_name term.test;\n}\n' \
  > "$TMP/capsite/conf.d/terminator.conf"
rootless_vhost_ok() { [[ -z $(nginx_vhost_root "$TMP/capsite/conf.d/terminator.conf") ]]; }
check "nginx_vhost_root returns success with no root directive" rootless_vhost_ok
missing_file_ok() { [[ -z $(nginx_vhost_root "$TMP/capsite/conf.d/does-not-exist.conf") ]]; }
check "nginx_vhost_root returns success for a missing file" missing_file_ok

# One app detector for the --upgrade-php preflight and the tuners.
mkdir -p "$TMP/apptypes/wp/wp-includes" "$TMP/apptypes/xf/src" \
         "$TMP/apptypes/ch/app" "$TMP/apptypes/plain"
: > "$TMP/apptypes/wp/wp-config.php"; : > "$TMP/apptypes/wp/wp-includes/version.php"
: > "$TMP/apptypes/xf/src/XF.php"; : > "$TMP/apptypes/xf/src/config.php"
: > "$TMP/apptypes/ch/app/env.php"
check "app_type_at_root: wordpress" test "$(app_type_at_root "$TMP/apptypes/wp")" = wordpress
check "app_type_at_root: xenforo"  test "$(app_type_at_root "$TMP/apptypes/xf")" = xenforo
check "app_type_at_root: chevereto" test "$(app_type_at_root "$TMP/apptypes/ch")" = chevereto
check "app_type_at_root: unrelated tree is empty" test -z "$(app_type_at_root "$TMP/apptypes/plain")"
check "app_type_at_root: missing root is empty" test -z "$(app_type_at_root "$TMP/apptypes/nope")"

# Asset precompression was removed in 1.22.1 (no gzip_static/brotli_static);
# it never ran on a production host, so there is nothing to clean up.
check "deploy_nginx_tree fits the synced tree to the live build outside the migration (droppable directives added since activation)" \
  bash -c 'f=$(sed -n "/^deploy_nginx_tree()/,/^}/p" "$1"); grep -qF "elif [[ -z \${NGINX_TEST_BIN:-} && -x \${NGINX_BIN:-} ]]; then" <<<"$f" && grep -qF "nginx_build_fit info \"\" \"\$target/nginx.conf\"" <<<"$f"' _ "$ALL_SRC"
check "no precompression code is left (helper, pass, persistence, cron line)" \
  bash -c '! grep -qE "^(write_precompress_helper|configure_asset_precompression|precompress_static_assets|persist_precompress_assets|retire_asset_precompression)\(\)|CRON_PRECOMPRESS" "$1"' _ "$ALL_SRC"


# --purge restores paired sysctls in an order the kernel accepts: the
# foreground dirty keys before the background ones, ipfrag low last.
mkdir -p "$SETUP_STATE_DIR"
for k in vm.dirty_background_bytes:0 vm.dirty_bytes:0 vm.dirty_background_ratio:10 vm.dirty_ratio:20 net.ipv4.ipfrag_low_thresh:3145728 net.ipv4.ipfrag_high_thresh:4194304 net.ipv6.ip6frag_low_thresh:3145728 net.ipv6.ip6frag_high_thresh:4194304; do
  printf '%s\n' "${k#*:}" > "$SETUP_STATE_DIR/sysctl-orig-${k%%:*}"
done
: > "$TMP/sysctl-order"
sysctl() { [[ $1 == -w ]] && printf '%s\n' "${2%%=*}" >> "$TMP/sysctl-order"; return 0; }
restore_sysctl_values
unset -f sysctl
order_ok() {
  local o; o=$(tr '\n' ' ' < "$TMP/sysctl-order")
  [[ $o == *"vm.dirty_ratio "*"vm.dirty_background_ratio "* && $o != *"vm.dirty_bytes "* && $o != *"vm.dirty_background_bytes "* \
     && $o == *"net.ipv4.ipfrag_high_thresh "*"net.ipv4.ipfrag_low_thresh "* \
     && $o == *"net.ipv6.ip6frag_high_thresh "*"net.ipv6.ip6frag_low_thresh "* ]]
}
check "restore_sysctl_values writes the non-zero member of each dirty pair, ratios first, ipfrag_low last" order_ok

# ---------------------------------------------------------------------------
# 1.12.0 helpers: Valkey floor, nginx open_file_cache bound, ini reader,
# in-location insertion, ufw SSH rule matcher, tree digest, rollback of files
# created during a tune.
# ---------------------------------------------------------------------------
check "valkey_floor_mb keeps the 128 MB minimum on a small host" test "$(valkey_floor_mb 1024)" -eq 128
check "valkey_floor_mb is 1/64 of RAM (27812 MB -> 434)" test "$(valkey_floor_mb 27812)" -eq 434
check "valkey_floor_mb caps at 1 GB" test "$(valkey_floor_mb 131072)" -eq 1024
check "valkey_floor_mb tolerates garbage" test "$(valkey_floor_mb x)" -eq 128

check "open_file_cache follows RAM when the fd limit allows it" \
  test "$(nginx_open_file_cache_max 4096 131072 32768)" -eq 32768
check "open_file_cache is bounded by rlimit minus connections (4 CPU / 32 GB)" \
  test "$(nginx_open_file_cache_max 32768 65536 8192)" -eq 56320
check "open_file_cache keeps the 10000 floor on a small host" \
  test "$(nginx_open_file_cache_max 1024 65536 8192)" -eq 10000

printf 'user = www-data\n; group = x\ngroup=adm \nlisten = /run/php/php-fpm.sock\naccess.log = /x.log\npm.max_children = 64\n' > "$TMP/pool-ini.conf"
check "ini_get reads a trimmed value" test "$(ini_get "$TMP/pool-ini.conf" group)" = adm
check "ini_get skips commented lines" test "$(ini_get "$TMP/pool-ini.conf" user)" = www-data
check "ini_get handles dotted keys" test "$(ini_get "$TMP/pool-ini.conf" access.log)" = /x.log
check "ini_get does not match a key prefix" test "$(ini_get "$TMP/pool-ini.conf" pm)" = ""
check "ini_get prints nothing for an absent key" test -z "$(ini_get "$TMP/pool-ini.conf" missing)"

printf 'location ~ \\.php$ {\n    fastcgi_pass local_php;\n}\n' > "$TMP/loc.conf"
tune_reset_changes
tune_ensure_in_location "$TMP/loc.conf" '^[[:space:]]*fastcgi_cache[[:space:]]' 'fastcgi_cache fastcgicache;' "cache added"
check "tune_ensure_in_location inserts before the closing brace" \
  test "$(sed -n '3p' "$TMP/loc.conf")" = 'fastcgi_cache fastcgicache;'
check "tune_ensure_in_location keeps the brace last" test "$(tail -n1 "$TMP/loc.conf")" = '}'
tune_reset_changes
tune_ensure_in_location "$TMP/loc.conf" '^[[:space:]]*fastcgi_cache[[:space:]]' 'fastcgi_cache fastcgicache;' "cache added"
check "tune_ensure_in_location is idempotent" test "$TUNE_DIRTY" -eq 0

check "ufw_rule_ssh_port prints the matching SSH port" test "$(ufw_rule_ssh_port 'ufw allow 22/tcp' 22)" = 22
check "ufw_rule_ssh_port matches an alternate port" test "$(ufw_rule_ssh_port 'ufw limit 2222/tcp' 22 2222)" = 2222
not_ssh_rule() { ! ufw_rule_ssh_port "$@" >/dev/null; }
check "ufw_rule_ssh_port rejects a web rule" not_ssh_rule 'ufw allow 80/tcp' 22
check "ufw_rule_ssh_port does not match a port substring" not_ssh_rule 'ufw allow 2200/tcp' 22

mkdir -p "$TMP/digest/a"; printf 'x\n' > "$TMP/digest/a/one.conf"
d1=$(config_tree_digest "$TMP/digest"); d2=$(config_tree_digest "$TMP/digest")
check "config_tree_digest is stable" test "$d1" = "$d2"
printf 'y\n' > "$TMP/digest/a/one.conf"
check "config_tree_digest changes with the content" test "$d1" != "$(config_tree_digest "$TMP/digest")"
check "config_tree_digest reports an absent tree" test "$(config_tree_digest "$TMP/nope")" = absent

OPT_BACKUP_DIR="$TMP/optbk"; mkdir -p "$OPT_BACKUP_DIR" "$TMP/live/etc"
printf 'a\n' > "$TMP/live/etc/a.conf"
opt_backup "$TMP/live/etc" live-etc
printf 'changed\n' > "$TMP/live/etc/a.conf"; printf 'b\n' > "$TMP/live/etc/99-new.cnf"
opt_restore "$TMP/live/etc" live-etc
check "opt_restore puts back the recorded file" test "$(cat "$TMP/live/etc/a.conf")" = a
check "opt_restore moves a file created after the backup out of the tree" test ! -e "$TMP/live/etc/99-new.cnf"
check "a successful opt_restore reports the restore" bash -c 'grep -q "ROLLBACK: restored" <<<"$1"' _ "$(printf '%s\n' "${OPT_REPORT[@]}")"
# 1.22.50: a failed restore is reported as FAILED (not "restored") and
# returns 1; the FAILED line used to be written in a subshell and lost.
OPT_REPORT=()
restore_snapshot_dir() { return 1; }
rc=0; opt_restore "$TMP/live/etc" live-etc || rc=$?
check "a failed directory restore returns 1" test "$rc" -eq 1
check "a failed directory restore is reported as FAILED" bash -c 'grep -q "ROLLBACK: \*\*FAILED\*\* to fully restore" <<<"$1"' _ "$(printf '%s\n' "${OPT_REPORT[@]}")"
check "a failed directory restore is never reported as restored" bash -c '! grep -q "ROLLBACK: restored" <<<"$1"' _ "$(printf '%s\n' "${OPT_REPORT[@]}")"
eval "$(sed -n '/^restore_snapshot_dir() {/,/^}/p' "$ROOT/lib/common.sh")"
OPT_REPORT=()
printf 'f\n' > "$TMP/live/one.conf"; opt_backup "$TMP/live/one.conf" one-conf
cp() { return 1; }
rc=0; opt_restore "$TMP/live/one.conf" one-conf || rc=$?
unset -f cp
check "a failed single-file restore returns 1 and is reported as FAILED" \
  bash -c '[[ $1 == 1 ]] && grep -q "FAILED" <<<"$2"' _ "$rc" "$(printf '%s\n' "${OPT_REPORT[@]}")"
OPT_REPORT=()
OPT_BACKUP_DIR=""


# ---------------------------------------------------------------------------
# 1.13.0 helpers: MariaDB floor, block-device class, sed escaping, snapshot
# restore, PHP ini profile, gzip level, ES JSON readers, sysctl/cnf parsers,
# multi-zone cache keep.
# ---------------------------------------------------------------------------
check "the RAM/16 MariaDB floor is gone (1.22.50: install and --optimize plan 128 MB for an empty database)" \
  bash -c '! grep -q "mariadb_floor_mb" "$1"/lib/*.sh' _ "$ROOT"

# The nvme* name wins before any sysfs or lsblk probe; a device without a
# sysfs rotational flag is treated as spinning when the transport is not
# paravirtual.
lsblk() { printf 'sata\n'; }
check "classify_block_device reports nvme from the device name" \
  test "$(classify_block_device nvme0n1)" = nvme
check "classify_block_device falls back to hdd without a sysfs rotational flag" \
  test "$(classify_block_device setup-test-no-such-disk)" = hdd
unset -f lsblk

check "sed_replacement_escape escapes &, | and backslash" \
  test "$(sed_replacement_escape 'a&b|c\d')" = 'a\&b\|c\\d'

# explicit_option_set must round-trip values with sed-special characters and
# keep one line per key.  STATE_DIR is read-only once setup.sh is sourced,
# so the round-trip runs in a fresh shell on its own state directory.
explicit_rt=$(SETUP_STATE_DIR="$TMP/state2" bash -c '
  source "$1" || exit 1
  explicit_option_set demo_key "a&b|c"
  explicit_option_set demo_key "x&y"
  cat "$SETUP_STATE_DIR/explicit-options.conf"' _ "$ROOT/setup.sh" 2>/dev/null || true)
check "explicit_option_set keeps one line per key after a rewrite" \
  test "$(printf '%s\n' "$explicit_rt" | grep -c '^demo_key=')" -eq 1
check "explicit_option_set stores a value containing & and | literally" \
  test "$explicit_rt" = 'demo_key=x&y'

# restore_snapshot_dir copies the snapshot over the live tree and moves
# files that were not in the snapshot out of the way (never unlinks them).
mkdir -p "$TMP/snap-src" "$TMP/snap-dst"
printf 'src-a\n' > "$TMP/snap-src/a"
printf 'src-b\n' > "$TMP/snap-src/b"
printf 'dst-a\n' > "$TMP/snap-dst/a"
printf 'src-b\n' > "$TMP/snap-dst/b"
printf 'extra\n' > "$TMP/snap-dst/c"
snap_out=$(preserve_to_tmp() { mv "$1" "$TMP/moved-$(basename "$1")"; printf '%s' "$TMP/moved-$(basename "$1")"; }
           restore_snapshot_dir "$TMP/snap-src" "$TMP/snap-dst")
check "restore_snapshot_dir restores the snapshot content" \
  test "$(cat "$TMP/snap-dst/a")" = src-a
check "restore_snapshot_dir keeps an unchanged snapshot file" \
  test "$(cat "$TMP/snap-dst/b")" = src-b
check "restore_snapshot_dir moves a file absent from the snapshot out of the tree" \
  test ! -e "$TMP/snap-dst/c"
check "restore_snapshot_dir preserves the moved file" \
  test "$(cat "$TMP/moved-c" 2>/dev/null)" = extra
check "restore_snapshot_dir reports the moved file" \
  grep -qE "^moved $TMP/snap-dst/c " <<<"$snap_out"
snap_missing_fails() { ! restore_snapshot_dir "$TMP/no-such-snapshot" "$TMP/snap-dst"; }
check "restore_snapshot_dir fails on a missing snapshot" snap_missing_fails

# php_ini_profile: OPcache RAM/16 (128..512), memory_limit RAM/8 (256..512,
# 128 under 2 GB), realpath cache RAM*2 KB (4096..16384).
php_ini_profile 7935
check "php_ini_profile 7935 MB (an 8 GB VM): 256 MB steps, OPcache 480 (whole 2 MB)" test "$PHP_PROFILE_OPCACHE_MB" -eq 480
php_ini_profile 3797; pip_a="$PHP_PROFILE_OPCACHE_MB:$PHP_PROFILE_MEMORY_MB:$PHP_PROFILE_REALPATH_KB"
php_ini_profile 3800; pip_b="$PHP_PROFILE_OPCACHE_MB:$PHP_PROFILE_MEMORY_MB:$PHP_PROFILE_REALPATH_KB"
check "php_ini_profile: a few MB of MemTotal drift (3797 vs 3800) writes the same php.ini values" test "$pip_a" = "$pip_b"
php_ini_profile 1980
check "php_ini_profile: a 2 GB VM (1980 MB) keeps the 128M memory_limit" test "$PHP_PROFILE_MEMORY_MB" -eq 128
php_ini_profile 1024
check "php_ini_profile 1 GB: 128M OPcache, 128M memory_limit, 4096K realpath" \
  test "$PHP_PROFILE_OPCACHE_MB" -eq 128 -a "$PHP_PROFILE_MEMORY_MB" -eq 128 -a "$PHP_PROFILE_REALPATH_KB" -eq 4096
php_ini_profile 8192
check "php_ini_profile 8 GB: 512M OPcache, 512M memory_limit, 16384K realpath" \
  test "$PHP_PROFILE_OPCACHE_MB" -eq 512 -a "$PHP_PROFILE_MEMORY_MB" -eq 512 -a "$PHP_PROFILE_REALPATH_KB" -eq 16384
php_ini_profile 4096
check "php_ini_profile 4 GB: 256M OPcache, 512M memory_limit, 8192K realpath" \
  test "$PHP_PROFILE_OPCACHE_MB" -eq 256 -a "$PHP_PROFILE_MEMORY_MB" -eq 512 -a "$PHP_PROFILE_REALPATH_KB" -eq 8192
php_ini_profile garbage
check "php_ini_profile falls back to the 1 GB profile on garbage" \
  test "$PHP_PROFILE_OPCACHE_MB" -eq 128 -a "$PHP_PROFILE_MEMORY_MB" -eq 128 -a "$PHP_PROFILE_REALPATH_KB" -eq 4096

# gzip level: 4, or 3 on a 1-2 CPU host.  SETUP_GZIP_LEVEL was removed in
# 1.22.5 and no longer pins it.
check "nginx_gzip_level ignores a SETUP_GZIP_LEVEL pin (removed in 1.22.5)" \
  test "$(effective_cpus() { printf 8; }; SETUP_GZIP_LEVEL=7 nginx_gzip_level)" = 4
check "nginx_gzip_level drops to 3 on 2 CPUs" \
  test "$(effective_cpus() { printf 2; }; nginx_gzip_level)" = 3
check "nginx_gzip_level defaults to 4 on 8 CPUs" \
  test "$(effective_cpus() { printf 8; }; nginx_gzip_level)" = 4
check "nginx_gzip_level reads no SETUP_GZIP_LEVEL variable" \
  bash -c '! sed -n "/^nginx_gzip_level()/,/^}/p" "$1" | grep -q SETUP_GZIP_LEVEL' _ "$ALL_SRC"

es_json='{"cluster":{"number_of_nodes": 3,"status" : "green","x":{"size_in_bytes":123456}}}'
check "es_json_num reads a spaced numeric field" test "$(es_json_num "$es_json" number_of_nodes)" = 3
check "es_json_str reads a spaced string field" test "$(es_json_str "$es_json" status)" = green
check "es_json_num reads a nested numeric field" test "$(es_json_num "$es_json" size_in_bytes)" = 123456
check "es_json_num prints nothing for a missing key" test -z "$(es_json_num "$es_json" missing_key)"
check "es_json_str prints nothing for a missing key" test -z "$(es_json_str "$es_json" missing_key)"

cat > "$TMP/sysctl-keys.conf" <<'EOF'
# managed base profile
net.core.somaxconn = 1
vm.swappiness=10
net.core.somaxconn = 2
# commented.key = 1
EOF
check "sysctl_file_keys lists each active key once, sorted" \
  test "$(sysctl_file_keys "$TMP/sysctl-keys.conf" | paste -sd, -)" = "net.core.somaxconn,vm.swappiness"

cat > "$TMP/cnf-bytes.cnf" <<'EOF'
[mysqld]
innodb_buffer_pool_size = 2G
tmp_table_size=64M
max_heap_table_size = 1024
EOF
check "cnf_key_bytes converts a G suffix" test "$(cnf_key_bytes "$TMP/cnf-bytes.cnf" innodb_buffer_pool_size)" = 2147483648
check "cnf_key_bytes converts an M suffix without spaces" test "$(cnf_key_bytes "$TMP/cnf-bytes.cnf" tmp_table_size)" = 67108864
check "cnf_key_bytes keeps a bare byte count" test "$(cnf_key_bytes "$TMP/cnf-bytes.cnf" max_heap_table_size)" = 1024
check "cnf_key_bytes prints nothing for an absent key" test -z "$(cnf_key_bytes "$TMP/cnf-bytes.cnf" innodb_io_capacity)"

# Online-resizable keys: pool, redo log and the capacity keys may change
# without a restart; a key that the server only reads at startup may not.
printf '[mysqld]\ninnodb_buffer_pool_size = 1G\ninnodb_log_file_size = 256M\ninnodb_io_capacity = 2000\n' > "$TMP/cnf-online-a"
printf '[mysqld]\ninnodb_buffer_pool_size = 2G\ninnodb_log_file_size = 512M\ninnodb_io_capacity = 2000\n' > "$TMP/cnf-online-b"
printf '[mysqld]\ninnodb_buffer_pool_size = 1G\ninnodb_log_file_size = 256M\ninnodb_io_capacity = 4000\n' > "$TMP/cnf-online-c"
printf '[mysqld]\ninnodb_buffer_pool_size = 1G\ninnodb_log_file_size = 256M\ninnodb_flush_method = fsync\n' > "$TMP/cnf-online-d"
check "cnf_only_pool_changed accepts pool and redo-log changes together" \
  cnf_only_pool_changed "$TMP/cnf-online-a" "$TMP/cnf-online-b"
check "cnf_only_pool_changed accepts an innodb_io_capacity change (dynamic)" \
  cnf_only_pool_changed "$TMP/cnf-online-a" "$TMP/cnf-online-c"
check "cnf_only_pool_changed rejects a startup-only key" \
  cnf_other_changed "$TMP/cnf-online-a" "$TMP/cnf-online-d"

# nginx_cache_keep_mb must pick the directive for the named zone when a file
# carries several multi-line *_cache_path directives.
cat > "$TMP/multi-proxy_cache.conf" <<'EOF'
proxy_cache_path /tmp/pc-a levels=1:2 keys_zone=proxy_cache:64m
  max_size=16g inactive=1d;
proxy_cache_path /tmp/pc-b levels=1:2 keys_zone=proxy_cdn:64m
  max_size=8g inactive=1d;
EOF
du() { printf '0\tx\n'; }
nginx_cache_keep_mb "$TMP/multi-proxy_cache.conf" 100 proxy_cache
check "cache keep leaves the plan alone for an empty first zone" test "$NGINX_CACHE_MB" = 100
nginx_cache_keep_mb "$TMP/multi-proxy_cache.conf" 100 proxy_cdn
check "cache keep leaves the plan alone for an empty second zone" test "$NGINX_CACHE_MB" = 100
du() { printf '900\tx\n'; }
nginx_cache_keep_mb "$TMP/multi-proxy_cache.conf" 100 proxy_cdn
check "cache keep preserves the configured 8g that covers live usage" test "$NGINX_CACHE_MB" = 8192
check "cache keep note names the zone's own directory" grep -qF '/tmp/pc-b' <<<"$NGINX_CACHE_NOTE"
cache_note_not_first_zone() { ! grep -qF '/tmp/pc-a' <<<"$NGINX_CACHE_NOTE"; }
check "cache keep note does not name the other zone's directory" cache_note_not_first_zone
unset -f du


# Upstream preservation: a repository rename must not break a vhost that an
# operator still points at the old name (the live soketi host hit
# "host not found in upstream" and --optimize rolled back).
mkdir -p "$TMP/up-old/conf.d" "$TMP/up-old/http.d" "$TMP/up-snap"
cat > "$TMP/up-old/conf.d/site.conf" <<'EOF'
server { location / { proxy_pass http://legacy_ws; } }
EOF
cat > "$TMP/up-old/http.d/ws.conf" <<'EOF'
upstream legacy_ws {
    zone legacy_zone 64k;
    server 127.0.0.1:6001;
    keepalive_timeout 1h;
}
EOF
nginx_snapshot_upstreams "$TMP/up-old" "$TMP/up-snap"
check "upstream snapshot captures the named block" \
  grep -q '^upstream legacy_ws {' "$TMP/up-snap/legacy_ws.conf"
check "upstream snapshot does not capture host:port directives" \
  test -z "$(nginx_referenced_upstreams "$TMP/up-old" | grep -v '^legacy_ws$')"

mkdir -p "$TMP/up-new/conf.d" "$TMP/up-new/http.d"
cp "$TMP/up-old/conf.d/site.conf" "$TMP/up-new/conf.d/"
printf 'upstream new_ws {\n    server 127.0.0.1:6001;\n}\n' > "$TMP/up-new/http.d/ws.conf"
nginx_restore_upstreams "$TMP/up-new" "$TMP/up-snap"
check "upstream restore keeps a referenced block the new tree dropped" \
  grep -q '^upstream legacy_ws {' "$TMP/up-new/http.d/zz-setup-preserved-upstreams.conf"
check "upstream restore drops the old zone name" \
  test -z "$(grep -E '^[[:space:]]*zone[[:space:]]' "$TMP/up-new/http.d/zz-setup-preserved-upstreams.conf")"
check "upstream restore retains the server address" \
  grep -q '127.0.0.1:6001' "$TMP/up-new/http.d/zz-setup-preserved-upstreams.conf"
cp "$TMP/up-new/http.d/zz-setup-preserved-upstreams.conf" "$TMP/up-first.conf"
nginx_restore_upstreams "$TMP/up-new" "$TMP/up-snap"
check "upstream restore is idempotent on the second run" \
  cmp -s "$TMP/up-first.conf" "$TMP/up-new/http.d/zz-setup-preserved-upstreams.conf"
printf 'upstream legacy_ws {\n    server 127.0.0.1:6001;\n}\n' >> "$TMP/up-new/http.d/ws.conf"
nginx_restore_upstreams "$TMP/up-new" "$TMP/up-snap"
check "upstream restore removes the managed include once the tree defines it" \
  test ! -f "$TMP/up-new/http.d/zz-setup-preserved-upstreams.conf"


# Hardening must not fork one chmod process per world-writable file.  A live
# XenForo host had 598 757 of them and --optimize spent ~9 minutes in this
# loop, which looked like a hang; find now batches paths per chmod.
harden_files_body=$(sed -n '/^harden_wordpress_files()/,/^}/p' "$ALL_SRC")
check "world-writable fix uses a batched chmod (xargs -0 from the single walk)" \
  grep -q -- 'xargs -0 -r chmod o-w --' <<<"$harden_files_body"
check "world-writable fix does not fork chmod per path" \
  bash -c '! grep -q "chmod o-w \"\$f\"" <<< "$1"' _ "$harden_files_body"
ww_count_before_fix() {
  local n x
  n=$(grep -nF 'world-writable entries: ${count}' <<<"$harden_files_body" | head -n 1 | cut -d: -f1)
  x=$(grep -nF 'xargs -0 -r chmod o-w' <<<"$harden_files_body" | head -n 1 | cut -d: -f1)
  [[ -n $n && -n $x ]] && (( n < x ))
}
check "world-writable fix reports the count before fixing" ww_count_before_fix


# A custom http.d limit file can duplicate an http-context directive that the
# canonical limit_req.conf owns; nginx -t refuses to load until one copy is
# commented.  Keep the canonical file and mark the operator copy.
mkdir -p "$TMP/dedupe/http.d"
printf 'limit_req_status 429;\nlimit_req_log_level warn;\n' > "$TMP/dedupe/http.d/limit_req.conf"
printf 'limit_req_status 429;\nlimit_conn_status 429;\nlimit_req_log_level info;\n' > "$TMP/dedupe/http.d/zz-custom.conf"
tune_reset_changes
tune_nginx_dedupe_http "$TMP/dedupe"
check "duplicate http directive keeps the canonical file" \
  grep -qx 'limit_req_status 429;' "$TMP/dedupe/http.d/limit_req.conf"
check "duplicate http directive comments the operator copy" \
  grep -qx '# setup.sh: duplicate limit_req_status 429; (kept in http.d/limit_req.conf)' "$TMP/dedupe/http.d/zz-custom.conf"
check "duplicate http directive leaves a unique directive active" \
  grep -qx 'limit_conn_status 429;' "$TMP/dedupe/http.d/zz-custom.conf"
check "duplicate http log level is commented in the operator copy" \
  grep -qx '# setup.sh: duplicate limit_req_log_level info; (kept in http.d/limit_req.conf)' "$TMP/dedupe/http.d/zz-custom.conf"

# ---------------------------------------------------------------------------
# 1.21.0: cache error policy order, validated XenForo key, virtual disks
# ---------------------------------------------------------------------------
cat > "$TMP/cache-order.conf" <<'EOF'
location @c {
fastcgi_cache fastcgicache;
fastcgi_cache_valid 200 5m;
fastcgi_cache_valid any 5s;
fastcgi_cache_valid 500 502 503 504 0s;
}
EOF
tune_reset_changes
tune_cache_error_policy "$TMP/cache-order.conf" "order"
check "5xx rule is moved in front of the any rule" \
  test "$(grep -n 'fastcgi_cache_valid 500' "$TMP/cache-order.conf" | cut -d: -f1)" -lt "$(grep -n 'fastcgi_cache_valid any' "$TMP/cache-order.conf" | cut -d: -f1)"
check "moving the 5xx rule keeps a single copy" \
  test "$(grep -c 'fastcgi_cache_valid 500' "$TMP/cache-order.conf")" -eq 1
check "moving the 5xx rule keeps it inside the location" \
  test "$(tail -n1 "$TMP/cache-order.conf")" = "}"
tune_reset_changes
tune_cache_error_policy "$TMP/cache-order.conf" "order"
check "5xx rule order repair is idempotent" test "${#TUNE_CHANGES[@]}" -eq 0

cat > "$TMP/xf-key-old.conf" <<'EOF'
    fastcgi_cache_key "$request_method$scheme$host$request_uri$cookie_xf_style_variation$cookie_xf_style_id$cookie_xf_language_id$setup_cache_enc";
EOF
tune_xf_cache_vary "$TMP/xf-key-old.conf"
check "a deployed raw-cookie XF key is replaced" \
  bash -c '! grep -q "cookie_xf_" "$1" && grep -q "setup_xf_key_language" "$1"' _ "$TMP/xf-key-old.conf"
check "the replaced XF key keeps its indentation" \
  grep -q '^    fastcgi_cache_key "' "$TMP/xf-key-old.conf"
cat > "$TMP/xf-key-repo.conf" <<'EOF'
fastcgi_cache_key       "$request_method|$scheme|$host|$request_uri|$xf_key_variation|$xf_key_style|$xf_key_language|$xf_key_enc";
EOF
before_key=$(file_md5 "$TMP/xf-key-repo.conf")
tune_xf_cache_vary "$TMP/xf-key-repo.conf"
check "the repository's validated XF key is left alone" \
  test "$(file_md5 "$TMP/xf-key-repo.conf")" = "$before_key"

mkdir -p "$TMP/sysblock/sda/device" "$TMP/sysblock/sdb/device"
printf 'QEMU    \n' > "$TMP/sysblock/sda/device/vendor"
printf 'QEMU HARDDISK\n' > "$TMP/sysblock/sda/device/model"
printf 'ATA     \n' > "$TMP/sysblock/sdb/device/vendor"
printf 'ST4000NM0035\n' > "$TMP/sysblock/sdb/device/model"
SETUP_SYS_BLOCK="$TMP/sysblock"
check "a QEMU SCSI disk is recognised as virtual" block_device_is_virtual sda
check "a physical SATA disk is not virtual" not block_device_is_virtual sdb
unset SETUP_SYS_BLOCK
check "SETUP_STORAGE_CLASS pins the storage class" \
  test "$(SETUP_STORAGE_CLASS=hdd storage_class)" = hdd
check "SETUP_STORAGE_CLASS pins the data-path class too" \
  test "$(SETUP_STORAGE_CLASS=ssd storage_backing_class /var/www)" = ssd
check "an invalid SETUP_STORAGE_CLASS is ignored" \
  test "$(SETUP_STORAGE_CLASS=floppy storage_class)" != floppy



# ---------------------------------------------------------------------------
# Valkey maxmemory: a full cache keeps its size, the guard never ratchets
# ---------------------------------------------------------------------------
# Arguments: planned, used, current maxmemory, hard cap, evicting policy
# (allkeys-*), optional keep band.
check "cache guard: the plan stands when live data has its 20% headroom" \
  test "$(valkey_guard_maxmemory_mb 434 100 434 22249 1)" = "434 plan"
check "cache guard: a full evicting cache keeps its current maxmemory" \
  test "$(valkey_guard_maxmemory_mb 434 512 512 22249 1)" = "512 full"
check "cache guard: used_memory slightly above maxmemory still counts as full" \
  test "$(valkey_guard_maxmemory_mb 434 520 512 22249 1)" = "512 full"
check "cache guard: a full cache below the plan takes the plan, not used+20%" \
  test "$(valkey_guard_maxmemory_mb 434 400 400 22249 1)" = "434 plan"
check "cache guard: a full noeviction cache follows its data (keys cannot be evicted)" \
  test "$(valkey_guard_maxmemory_mb 434 512 512 22249 0)" = "614 raised"
check "cache guard: noeviction data above maxmemory still gets headroom" \
  test "$(valkey_guard_maxmemory_mb 434 600 512 22249 0)" = "720 raised"
check "cache guard: data above the current maxmemory is given headroom" \
  test "$(valkey_guard_maxmemory_mb 434 600 512 22249 1)" = "720 raised"
check "cache guard: an unlimited or unknown maxmemory follows live data" \
  test "$(valkey_guard_maxmemory_mb 434 3000 0 22249 1)" = "3600 raised"
check "cache guard: a half-empty cache is sized to live data, not kept" \
  test "$(valkey_guard_maxmemory_mb 434 1000 2000 22249 1)" = "1200 raised"
check "cache guard: live data beyond the host is capped" \
  test "$(valkey_guard_maxmemory_mb 434 30000 0 22249 0)" = "22249 capped"
check "cache guard: a maxmemory above the hard cap is not kept" \
  test "$(valkey_guard_maxmemory_mb 434 30000 30000 22249 1)" = "22249 capped"
check "cache guard: a scaled-down share never evicts a full cache" \
  test "$(valkey_guard_maxmemory_mb 300 1000 1000 1638 1)" = "1000 full"
check "cache guard: a maxmemory up to 10% above data+20% is kept (no drift rewrite)" \
  test "$(valkey_guard_maxmemory_mb 128 500 640 22249 1)" = "640 raised"
check "cache guard: a maxmemory up to 10% above the 128 MB minimum is kept" \
  test "$(valkey_guard_maxmemory_mb 128 10 140 22249 1)" = "140 plan"
check "cache guard: just above the keep band shrinks to data+20%" \
  test "$(valkey_guard_maxmemory_mb 128 500 661 22249 1)" = "600 raised"
check "cache guard: the scaled second pass (band off) never keeps a larger current" \
  test "$(valkey_guard_maxmemory_mb 128 500 640 22249 1 0)" = "600 raised"
check "cache guard: an evicting cache at 83%+ of maxmemory is full: kept, never raised" \
  test "$(valkey_guard_maxmemory_mb 128 115 128 22249 1)" = "128 full"
check "cache guard: noeviction growth past data+10% headroom is raised to data+20%" \
  test "$(valkey_guard_maxmemory_mb 128 120 128 22249 0)" = "144 raised"
check "cache guard: noeviction drift with 10%+ headroom left is not rewritten" \
  test "$(valkey_guard_maxmemory_mb 128 540 600 22249 0)" = "600 raised"
check "cache guard: an evicting cache sampled at 90% is not ratcheted up" \
  test "$(valkey_guard_maxmemory_mb 128 460 512 22249 1)" = "512 full"
check "cache guard: a cache at 98% of maxmemory is full" \
  test "$(valkey_guard_maxmemory_mb 128 490 500 22249 1)" = "500 full"
# Feeding the result back in must not move it: that is the "second run
# changes nothing" property (the old code grew 512 -> 614 -> 737 ...).
guard_stable() {
  local first second
  first=$(valkey_guard_maxmemory_mb "$@")
  second=$(valkey_guard_maxmemory_mb "${first%% *}" "$2" "${first%% *}" "$4" "$5")
  [[ ${second%% *} == "${first%% *}" ]]
}
check "cache guard: a second pass keeps a full cache's size" guard_stable 434 512 512 22249 1
check "cache guard: a second pass keeps a noeviction cache's data+20%" guard_stable 434 512 512 22249 0
check "cache guard: a second pass keeps a raised size" guard_stable 434 3000 0 22249 1
check "cache guard: a second pass keeps a capped size" guard_stable 434 30000 0 22249 0

# The real valkey_policy_evicts (the suite stubs it globally above), with the
# configuration and INFO stats stubbed: a volatile-* cache that has evicted
# TTL keys is an LRU-like cache and must not ratchet 512 -> 614 -> 736 ...
policy_evicts_case() {
  local stub_policy=$1 stub_evicted=$2
  (
    eval "$(sed -n '/^valkey_policy_evicts() {/,/^}/p' "$ROOT/lib/service-optimizers.sh")"
    valkey_active_conf() { printf '/stub/valkey.conf'; }
    valkey_conf_get() { printf "%s" "$stub_policy"; }
    valkey_live_cli() { [[ $stub_evicted == none ]] && return 1; printf "evicted_keys:%s\r\n" "$stub_evicted"; }
    valkey_policy_evicts
  )
}
check "cache policy: allkeys-lru evicts" test "$(policy_evicts_case allkeys-lru 0)" = 1
check "cache policy: noeviction does not evict" test "$(policy_evicts_case noeviction 5)" = 0
check "cache policy: volatile-lru that evicted keys counts as evicting" \
  test "$(policy_evicts_case volatile-lru 1234)" = 1
check "cache policy: volatile-lru with no evictions follows its data" \
  test "$(policy_evicts_case volatile-lru 0)" = 0
check "cache policy: volatile-ttl on a cache that does not answer follows its data" \
  test "$(policy_evicts_case volatile-ttl none)" = 0
check "cache guard: a full volatile cache that evicts keeps its size on a second pass" \
  guard_stable 434 512 512 22249 "$(policy_evicts_case volatile-lru 99)"

check "valkey_size_to_mb reads the writer's own unit" test "$(valkey_size_to_mb 512mb)" -eq 512
check "valkey_size_to_mb reads gigabytes" test "$(valkey_size_to_mb 2GB)" -eq 2048
check "valkey_size_to_mb reads Valkey's decimal g/m units (2g = 1907 MiB, 500m = 476 MiB)" \
  test "$(valkey_size_to_mb 2g)" -eq 1907 -a "$(valkey_size_to_mb 500m)" -eq 476
check "effective_cpus ignores OMP_NUM_THREADS / OMP_THREAD_LIMIT" \
  bash -c 'sed -n "/^effective_cpus()/,/^}/p" "$1" | grep -q "unset OMP_NUM_THREADS OMP_THREAD_LIMIT; nproc"' _ "$ALL_SRC"
check "valkey_size_to_mb reads plain bytes" test "$(valkey_size_to_mb 536870912)" -eq 512
check "valkey_size_to_mb treats no limit and garbage as 0" \
  test "$(valkey_size_to_mb 0)" -eq 0 -a "$(valkey_size_to_mb '')" -eq 0 -a "$(valkey_size_to_mb 5tb)" -eq 0

# The plan owns the decision, so the install path, --optimize and the dry run
# all read the same OPT_VALKEY_BUDGET_MB.
rm -f "$SETUP_STATE_DIR/explicit-options.conf"
effective_cpus() { printf '16'; }
mem_total_mb() { printf '27812'; }
php_primary_version() { printf '8.4'; }
php_worker_allowance_mb() { printf '64'; }
php_pool_max_children() { printf '16'; }
mariadb_data_size_mb() { printf '2000'; }
mariadb_data_dir_size_mb() { printf '0'; }
mariadb_current_pool_mb() { printf '0'; }
elasticsearch_data_size_mb() { printf '0'; }
elasticsearch_data_dir_size_mb() { printf '0'; }
elasticsearch_current_heap_mb() { printf '0'; }
valkey_data_size_mb() { printf '0'; }
valkey_live_used_mb() { printf '512'; }
valkey_current_maxmemory_mb() { printf '512'; }
valkey_live_uptime_s() { printf '86400'; }
valkey_live_peak_mb() { printf '0'; }
valkey_policy_evicts() { printf '1'; }
OPT_DETECTED=(nginx php:8.4 mariadb valkey elastic)
OPT_INSTALL_PLAN=0
plan_memory_budget
check "plan: a full 512 MB cache keeps 512 MB instead of growing to 614" \
  test "$OPT_VALKEY_BUDGET_MB" -eq 512 -a "$OPT_VALKEY_GUARD" = full
plan_memory_budget
check "plan: a second run changes nothing" test "$OPT_VALKEY_BUDGET_MB" -eq 512

valkey_policy_evicts() { printf '0'; }
plan_memory_budget
check "plan: a full noeviction cache follows its data (512 -> 614 MB)" \
  test "$OPT_VALKEY_BUDGET_MB" -eq 614
valkey_policy_evicts() { printf '1'; }

valkey_live_used_mb() { printf '100'; }
plan_memory_budget
check "plan: a mostly empty cache shrinks to data+20% (128 MB minimum), not the RAM floor" \
  test "$OPT_VALKEY_BUDGET_MB" -eq 128 -a "$OPT_VALKEY_GUARD" = shrunk
valkey_live_used_mb() { printf '400'; }
valkey_current_maxmemory_mb() { printf '900'; }
plan_memory_budget
check "plan: a half-empty 900 MB cache shrinks to 400 MB + 20% = 480 MB" \
  test "$OPT_VALKEY_BUDGET_MB:$OPT_VALKEY_GUARD:$OPT_VALKEY_PREV_MB" = 480:shrunk:900
valkey_live_uptime_s() { printf '600'; }
plan_memory_budget
check "plan: a cache restarted 10 minutes ago keeps its 900 MB (cold, not small)" \
  test "$OPT_VALKEY_BUDGET_MB" -eq 900
check "plan: the kept size of a young cache is reported as young, not as data+20%" \
  test "$OPT_VALKEY_GUARD" = young
valkey_live_uptime_s() { printf '86400'; }
valkey_live_used_mb() { return 1; }
plan_memory_budget
check "plan: a stopped cache keeps its configured 900 MB (no RAM-floor flip)" \
  test "$OPT_VALKEY_BUDGET_MB" -eq 900
check "plan: the kept size of an unmeasurable cache is reported as unmeasured" \
  test "$OPT_VALKEY_GUARD" = unmeasured
valkey_data_size_mb() { printf '1000'; }
plan_memory_budget
check "plan: a stopped cache whose snapshot needs more is raised (1000 MB + 20%)" \
  test "$OPT_VALKEY_BUDGET_MB" -eq 1200
valkey_data_size_mb() { printf '0'; }
# After a shrink to data+20%, a noeviction cache follows its growth; an
# evicting one fills its size and is kept (no ratchet).
valkey_live_used_mb() { printf '460'; }
valkey_current_maxmemory_mb() { printf '480'; }
plan_memory_budget
check "plan: an evicting cache refilled to 96% keeps its 480 MB" \
  test "$OPT_VALKEY_BUDGET_MB:$OPT_VALKEY_GUARD" = 480:full
valkey_policy_evicts() { printf '0'; }
plan_memory_budget
check "plan: a noeviction cache sized to data+20% follows growth (460 MB -> 552 MB)" \
  test "$OPT_VALKEY_BUDGET_MB" -eq 552
valkey_policy_evicts() { printf '1'; }
# The peak since start is the data: a quiet-hour sample does not cut a cache
# below its busy-hour need.
valkey_live_used_mb() { printf '100'; }
valkey_live_peak_mb() { printf '400'; }
valkey_current_maxmemory_mb() { printf '900'; }
plan_memory_budget
check "plan: data is the peak (400 MB), so 900 MB shrinks to 480 MB, not 128" \
  test "$OPT_VALKEY_BUDGET_MB" -eq 480
valkey_live_peak_mb() { printf '0'; }
valkey_live_used_mb() { printf '400'; }
valkey_current_maxmemory_mb() { printf '520'; }
plan_memory_budget
check "plan: 520 MB is inside the keep band (480 + 10%) and stays" \
  test "$OPT_VALKEY_BUDGET_MB" -eq 520
valkey_live_used_mb() { printf '0'; }
valkey_current_maxmemory_mb() { printf '0'; }
plan_memory_budget
check "plan: a running but empty cache gets the 128 MB minimum" \
  test "$OPT_VALKEY_BUDGET_MB" -eq 128
valkey_live_uptime_s() { printf '600'; }
plan_memory_budget
check "plan: a just-restarted cache with no maxmemory gets the RAM floor, not 128 MB" \
  test "$OPT_VALKEY_BUDGET_MB" -eq 434
valkey_live_uptime_s() { printf '86400'; }
valkey_live_used_mb() { return 1; }
plan_memory_budget
check "plan: a cache with nothing to measure keeps the RAM floor" \
  test "$OPT_VALKEY_BUDGET_MB" -eq 434

# An explicit --valkey ram= is never touched by the live-data guard.
valkey_live_used_mb() { printf '5000'; }
valkey_current_maxmemory_mb() { printf '5000'; }
printf 'valkey_mb=512\n' > "$SETUP_STATE_DIR/explicit-options.conf"
plan_memory_budget
check "plan: an explicit cache size ignores live data" \
  test "$OPT_VALKEY_BUDGET_MB" -eq 512 -a "$OPT_VALKEY_GUARD" = explicit
rm -f "$SETUP_STATE_DIR/explicit-options.conf"

# A re-run of the installer on a host that already has the cache measures it
# like --optimize; a cache that is not installed yet is not probed at all.
valkey_live_used_mb() { printf '512'; }
valkey_current_maxmemory_mb() { printf '512'; }
valkey_active_conf() { printf '/etc/valkey/valkey.conf'; }
OPT_INSTALL_PLAN=1
plan_memory_budget
check "install plan on an installed cache matches --optimize" test "$OPT_VALKEY_BUDGET_MB" -eq 512
valkey_active_conf() { :; }
plan_memory_budget
check "install plan for a new cache uses the RAM floor without probing" \
  test "$OPT_VALKEY_BUDGET_MB" -eq 434 -a "$OPT_VALKEY_LIVE_MB" -eq 0
OPT_INSTALL_PLAN=0

# A plan that cannot fit every target scales the cache share down; the guard
# then keeps a full cache at its current size instead of evicting it.
mem_total_mb() { printf '2048'; }
effective_cpus() { printf '2'; }
mariadb_data_size_mb() { printf '5000'; }
valkey_live_used_mb() { printf '1000'; }
valkey_current_maxmemory_mb() { printf '1000'; }
plan_memory_budget 2>/dev/null
check "a squeezed plan never shrinks a full cache below its data" \
  test "$OPT_VALKEY_BUDGET_MB" -eq 1000 -a "$OPT_VALKEY_GUARD" = full
# A database larger than RAM fills the data pool, so PHP is at its floor and
# cannot pay for what the guard gives back to the cache (400 MB used -> 480);
# MariaDB gives it up instead and the healthy host plans without overcommit.
mem_total_mb() { printf '27812'; }
effective_cpus() { printf '16'; }
mariadb_data_size_mb() { printf '40000'; }
valkey_live_used_mb() { printf '400'; }
valkey_current_maxmemory_mb() { printf '1024'; }
plan_memory_budget
check "a squeezed plan keeps live cache data +20% without overcommit" \
  test "$OPT_VALKEY_BUDGET_MB" -eq 480 -a "$OPT_MEM_OVERCOMMIT_MB" -eq 0
check "a squeezed plan with a re-raised cache still fits the budget" \
  test $(( OPT_PHP_BUDGET_MB + OPT_MARIADB_BUDGET_MB + OPT_VALKEY_BUDGET_MB + OPT_ES_BUDGET_MB + OPT_ES_DIRECT_BOOKED_MB + OPT_HUGEPAGES_MB )) \
       -le 22249
valkey_live_used_mb() { return 0; }
valkey_current_maxmemory_mb() { printf '0'; }
effective_cpus() { printf '16'; }
mem_total_mb() { printf '27812'; }
mariadb_data_size_mb() { printf '0'; }

valkey_opt_body=$(sed -n '/^optimize_valkey_tune()/,/^}/p' "$ALL_SRC")
check "optimize_valkey writes the planned size without re-deriving it" \
  bash -c '! grep -qE "needed_mb|hard_cap" <<< "$1"' _ "$valkey_opt_body"
check "optimize_valkey reports a full cache and how to grow it" \
  grep -q 'Cache is full.*--valkey ram=' <<<"$valkey_opt_body"
check "the dry run prints the same planned cache size" \
  grep -q 'max_mb=\$OPT_VALKEY_BUDGET_MB' <<<"$(sed -n '/^optimize_plan()/,/^}/p' "$ALL_SRC")"

# ---------------------------------------------------------------------------
# Overcommit uses the PHP budget that is really reserved
# ---------------------------------------------------------------------------
# 1 GB host with PHP and MariaDB: eight floor workers at 96 MB need 768 MB,
# but php_floor is capped at half the 819 MB budget (409 MB) for the
# data-tier split.  256 + 409 looked as if it fitted; 256 + 768 does not.
mem_total_mb() { printf '1024'; }
php_worker_allowance_mb() { printf '96'; }
php_children_floor() { printf '8'; }
OPT_DETECTED=(nginx php:8.4 mariadb)
plan_memory_budget 2>/dev/null
check "overcommit is measured against the real PHP reservation" \
  test "$OPT_PHP_BUDGET_MB" -eq 768 \
       -a "$OPT_MEM_OVERCOMMIT_MB" -eq $(( OPT_MARIADB_BUDGET_MB + 768 - 819 ))
mem_total_mb() { printf '27812'; }
plan_memory_budget 2>/dev/null
check "the 27 GB reference host still reports no overcommit" test "$OPT_MEM_OVERCOMMIT_MB" -eq 0
# The suite stubs php_children_floor above; put the real one back.
eval "$(sed -n '/^php_children_floor()/,/^}/p' "$ALL_SRC")"

# ---------------------------------------------------------------------------
# PHP worker allowance: the unmeasurable fallback equals the install value
# ---------------------------------------------------------------------------
# The suite stubs php_worker_allowance_mb, so load the real body in a subshell
# and feed it a fake `ps` (RSS in kB, one line per process).
real_worker_allowance() {
  (
    eval "$(sed -n '/^php_worker_allowance_mb()/,/^}/p' "$ALL_SRC")"
    ps() { printf '%s' "$FAKE_PS"; }
    php_worker_allowance_mb 8.4
  )
}
FAKE_PS=""
check "a stopped PHP-FPM plans at the install value (64 MB)" test "$(real_worker_allowance)" -eq 64
FAKE_PS=$'40960\n'
check "a lone master process plans at the install value (64 MB)" test "$(real_worker_allowance)" -eq 64
FAKE_PS=$'81920\n81920\n81920\n'
check "a running pool is measured (1.5x the 80 MB average)" test "$(real_worker_allowance)" -eq 120
FAKE_PS=$'20480\n20480\n'
check "a light pool keeps the 64 MB floor" test "$(real_worker_allowance)" -eq 64

# ---------------------------------------------------------------------------
# MariaDB: an online buffer-pool resize that the server clamped
# ---------------------------------------------------------------------------
check "a pool clamped at 1744 MB of 4096 MB is short" mariadb_pool_resize_short 1744 4096
check "a pool at the target is not short" not mariadb_pool_resize_short 4096 4096
check "chunk rounding within 2% is not short" not mariadb_pool_resize_short 4032 4096
check "a pool above the target is not short" not mariadb_pool_resize_short 4160 4096
check "an unreadable pool size is not treated as clamped" not mariadb_pool_resize_short "" 4096
maria_opt_body=$(sed -n '/^optimize_mariadb()/,/^}/p' "$ALL_SRC")
check "optimize_mariadb reads the pool back before reporting an online resize" \
  grep -q 'mariadb_pool_resize_short "\$online_mb" "\$size_mb"' <<<"$maria_opt_body"
check "1.22.39: an unchanged pool (only other online keys changed) is not SET again" \
  grep -q '(( pool_set == 0 )) || mariadb -e "SET GLOBAL innodb_buffer_pool_size' <<<"$maria_opt_body"
check "1.22.39: the skip needs the same pool in both drop-ins and the live pool at it" \
  bash -c 'grep -q "cnf_key_bytes \"\$cnf_old\" innodb_buffer_pool_size" <<<"$1" && grep -q "live_mb + 128 >= size_mb" <<<"$1"' _ "$maria_opt_body"
check "1.22.39: \"Applied buffer pool online\" is reported only for a pool SET" \
  bash -c 'grep -B1 "Applied buffer pool online" <<<"$1" | grep -q "if (( pool_set )); then"' _ "$maria_opt_body"
check "1.22.39: the clamp fallback still applies to a real pool SET" \
  grep -q '(( pool_set )) && mariadb_pool_resize_short' <<<"$maria_opt_body"
check "the tuning drop-in never sets innodb_buffer_pool_size_max" \
  bash -c '! grep -qE "^[[:space:]]*innodb_buffer_pool_size_max[[:space:]]*=" "$1"' _ "$ALL_SRC"

# ---------------------------------------------------------------------------
# Writeback thresholds on small hosts
# ---------------------------------------------------------------------------
check "dirty thresholds: 512 MB host is capped at RAM/20 and RAM/5" \
  test "$(sysctl_dirty_thresholds_mb 512 ssd)" = "25 102"
check "dirty thresholds: 1 GB host is capped at RAM/20 and RAM/5" \
  test "$(sysctl_dirty_thresholds_mb 1024 ssd)" = "51 204"
check "dirty thresholds: tiny host keeps 8 MB and twice the background mark" \
  test "$(sysctl_dirty_thresholds_mb 64 ssd)" = "8 16"
check "dirty thresholds: 2 GB host keeps the 64/256 MB floors" \
  test "$(sysctl_dirty_thresholds_mb 2048 ssd)" = "64 256"
check "dirty thresholds: 27 GB NVMe reference host is unchanged (278/1112)" \
  test "$(sysctl_dirty_thresholds_mb 27812 nvme)" = "278 1112"
check "dirty thresholds: large flash host keeps the 512 MB/2 GB caps" \
  test "$(sysctl_dirty_thresholds_mb 131072 nvme)" = "512 2048"
check "dirty thresholds: rotational disks keep the tighter caps" \
  test "$(sysctl_dirty_thresholds_mb 131072 hdd)" = "256 1024"
check "configure_sysctl takes both thresholds from the helper" \
  grep -q 'sysctl_dirty_thresholds_mb "\$ram_mb" "\$disk_class"' <<<"$sysctl_body"

# ---------------------------------------------------------------------------
# udev readahead follows the storage class
# ---------------------------------------------------------------------------
check "rotational readahead stays 1024 kB on an hdd-class host" \
  test "$(io_rotational_read_ahead_kb hdd)" -eq 1024
check "rotational readahead is the flash value on an ssd-class host" \
  test "$(io_rotational_read_ahead_kb ssd)" -eq 128
check "rotational readahead is the flash value on an nvme-class host" \
  test "$(io_rotational_read_ahead_kb nvme)" -eq 128
check "the rotational udev rule takes its readahead from the storage class" \
  grep -q 'ATTR{queue/rotational}=="1".*ATTR{bdi/read_ahead_kb}="\${rot_ra_kb}"' <<<"$io_body"
check "no udev rule hard-codes the 1024 kB readahead" \
  bash -c '! grep -q "read_ahead_kb}=\"1024\"" <<< "$1"' _ "$io_body"

# ---------------------------------------------------------------------------
# setup-network-tuning.service survives a container
# ---------------------------------------------------------------------------
net_unit=$(QDISC=fq TCP_CC=bbr network_tuning_unit_text nf_conntrack sch_fq tcp_bbr)
check "network unit: every ExecStart tolerates failure" \
  bash -c '! grep -qE "^ExecStart=[^-]" <<< "$1"' _ "$net_unit"
check "network unit: one modprobe line per module" \
  test "$(grep -c '^ExecStart=-/sbin/modprobe ' <<<"$net_unit")" -eq 3
check "network unit: the qdisc has its own sysctl line" \
  grep -qx 'ExecStart=-/sbin/sysctl -w net.core.default_qdisc=fq' <<<"$net_unit"
check "network unit: the congestion control has its own sysctl line" \
  grep -qx 'ExecStart=-/sbin/sysctl -w net.ipv4.tcp_congestion_control=bbr' <<<"$net_unit"
check "network unit: still a oneshot that stays active" \
  bash -c 'grep -qx "Type=oneshot" <<< "$1" && grep -qx "RemainAfterExit=yes" <<< "$1"' _ "$net_unit"
check "network unit: rewritten and reloaded only when its content changes" \
  grep -q 'if commit_if_changed "\$net_unit" "\$net_unit_tmp"; then' <<<"$sysctl_body"
check "network unit: re-applies the managed profile after systemd-sysctl" \
  grep -qx 'ExecStart=-/sbin/sysctl -e -p /etc/sysctl.conf' <<<"$net_unit"
check "network unit: ordered after systemd-sysctl" \
  grep -q 'After=.*systemd-sysctl.service' <<<"$net_unit"

# Late enforcement pass against old hand fixes that write a managed key
# after systemd-sysctl (tcp-bbr.service, rc.local, provider agents).
final_unit=$(QDISC=fq TCP_CC=bbr sysctl_final_unit_text tcp_bbr sch_fq)
check "late sysctl unit: runs after multi-user services" \
  grep -qx 'After=multi-user.target' <<<"$final_unit"
check "late sysctl unit: re-applies the full profile" \
  grep -qx 'ExecStart=-/sbin/sysctl -e -p /etc/sysctl.conf' <<<"$final_unit"
check "late sysctl unit: keeps the selected congestion control" \
  grep -qx 'ExecStart=-/sbin/sysctl -w net.ipv4.tcp_congestion_control=bbr' <<<"$final_unit"
final_timer=$(sysctl_final_timer_text)
check "late sysctl timer: fires 90 s after boot" \
  grep -qx 'OnBootSec=90s' <<<"$final_timer"
check "late sysctl timer: triggers the oneshot" \
  grep -qx 'Unit=setup-sysctl-final.service' <<<"$final_timer"
check "the managed sysctl.conf is not reported as a foreign source" \
  tuning_is_own_sysctl_file /etc/sysctl.conf
check "an unrelated sysctl drop-in is reported as foreign" \
  not tuning_is_own_sysctl_file /etc/sysctl.d/50-custom-performance.conf
check "reset keeps the Node pin" \
  test "$(printf '%s\n' "${RESET_KEEP_PINS[@]}" | grep -cE '^NODE_MAJOR$')" -eq 1

# --optimize always recomputes the profile: recorded pins/sizes are cleared
# and tuning environment variables are ignored, while feature choices stay.
reset_body=$(sed -n '/^reset_operator_overrides()/,/^}/p' "$ALL_SRC")
check "the profile reset sets bbr without honouring SETUP_TCP_CC" \
  bash -c '! grep -q "SETUP_TCP_CC+x" <<< "$1"' _ "$reset_body"
check "the profile reset sets fq without honouring SETUP_QDISC" \
  bash -c '! grep -q "SETUP_QDISC+x" <<< "$1"' _ "$reset_body"
ignored_env=$( (
  export SETUP_TCP_CC=cubic SETUP_PHP_WORKERS_PER_CPU=2.0 \
         SETUP_XF_JOB_CRON=0 SETUP_MARIADB_IO_CAPACITY=500
  optimize_ignore_tuning_env >/dev/null 2>&1
  printf '%s;%s;%s;%s\n' \
    "${SETUP_TCP_CC-none}" "${SETUP_PHP_WORKERS_PER_CPU-none}" \
    "${SETUP_XF_JOB_CRON-none}" "${SETUP_MARIADB_IO_CAPACITY-none}"
) )
check "optimize ignores tuning environment overrides but keeps feature choices" \
  test "$ignored_env" = "none;none;0;none"
optimize_body=$(sed -n '/^run_optimize()/,/^}/p' "$ALL_SRC")
# 1.21.67: the reset is skipped only for the closing pass of an install that
# also added a domain (OPT_KEEP_EXPLICIT, set by run_post_domain_optimize).
check "run_optimize resets recorded overrides unless it is a same-run closing pass" \
  bash -c 'grep -q "^    reset_operator_overrides$" <<<"$1" && grep -q "OPT_KEEP_EXPLICIT:-0" <<<"$1"' _ "$optimize_body"
check "run_optimize ignores tuning environment overrides unless it is a same-run closing pass" \
  grep -q '^    optimize_ignore_tuning_env$' <<<"$optimize_body"
# 1.22.48: the --centrifugo branch of the same pass sets it too.
post_domain_body=$(sed -n '/^run_post_domain_optimize()/,/^}/p' "$ALL_SRC")
check "only the post-domain pass sets OPT_KEEP_EXPLICIT" \
  bash -c 'n=$(grep -c "OPT_KEEP_EXPLICIT=\$keep" "$1"); (( n >= 1 )) && test "$(grep -c "OPT_KEEP_EXPLICIT=\$keep" <<<"$2")" = "$n"' _ "$ALL_SRC" "$post_domain_body"
check "the dry run previews the profile reset" \
  grep -q 'reset_operator_overrides 2' "$ALL_SRC"

# ---------------------------------------------------------------------------
# Swap file: containers and btrfs/ZFS must not abort --basic
# ---------------------------------------------------------------------------
swap_body=$(sed -n '/^create_swap_file()/,/^}/p' "$ALL_SRC")
check "a refused mkswap is handled, not fatal" \
  grep -q 'if ! mkswap "\$new" >/dev/null 2>&1; then' <<<"$swap_body"
check "the unusable swap file is removed" grep -q 'rm -f "\$new"' <<<"$swap_body"
check "a refused swap file is reported at INFO level" \
  grep -q 'info "Swap file not enabled' <<<"$swap_body"
check "no caller truncates the swap file after a failed swapoff" \
  bash -c '! grep -q "swapoff /swapfile 2>/dev/null || true" "$1"' _ "$ALL_SRC"
# The replacement is built beside the live file and stays inactive until it
# has taken the path: Linux refuses rename(2) on a file that is active swap.
check "the new swap file is built beside the live one" \
  grep -q 'new=/swapfile.new' <<<"$swap_body"
check "the live swap file is never truncated in place" \
  not bash -c 'grep -qE "^[[:space:]]*: > /swapfile" "$1"' _ <(printf '%s\n' "$swap_body")
check "the new file is never activated before it is renamed into place" \
  not grep -q 'swapon "\$new"' <<<"$swap_body"
check "mkswap validates the new file before the old one is released" \
  test "$(grep -n 'mkswap "\$new"' <<<"$swap_body" | cut -d: -f1)" \
     -lt "$(grep -n 'swapoff /swapfile' <<<"$swap_body" | cut -d: -f1)"
check "the old file is released before the new one is renamed" \
  test "$(grep -n 'swapoff /swapfile' <<<"$swap_body" | cut -d: -f1)" \
     -lt "$(grep -n 'mv -f "\$new" /swapfile' <<<"$swap_body" | cut -d: -f1)"
check "the old file is renamed aside for rollback" \
  grep -q 'mv -f /swapfile /swapfile.old' <<<"$swap_body"
check "a failed swapon puts the old file back" \
  grep -q 'mv -f "\$old" /swapfile' <<<"$swap_body"
check "the previous swap file is only removed after the new one is live" \
  test "$(grep -n 'rm -f "\$old"' <<<"$swap_body" | cut -d: -f1)" \
     -gt "$(grep -n 'swapon /swapfile' <<<"$swap_body" | tail -n1 | cut -d: -f1)"
# Automatic swap sizing (1.21.66): the new file is built beside the live one,
# so the old file gives no space back and a live file is never switched off
# before its replacement exists.
G=1073741824 M=1048576
swap_auto_rc() { local rc=0; swap_auto_new_size "$@" >/dev/null || rc=$?; echo "$rc"; }
check "auto swap: a target that fits is created in full" \
  test "$(swap_auto_new_size $(( 20 * G )) 0 0 $(( 4 * G )))" = $(( 4 * G ))
check "auto swap: an active file grows by what is missing" \
  test "$(swap_auto_new_size $(( 20 * G )) $(( 2 * G )) 1 $(( 2 * G )))" = $(( 4 * G ))
check "auto swap: the live file's space is not counted as free" \
  test "$(swap_auto_new_size $(( 3 * G )) $(( 2 * G )) 1 $(( 6 * G )))" = $(( 3 * G - 256 * M ))
check "auto swap: a reduced file is reported as reduced" \
  test "$(swap_auto_rc $(( 3 * G )) $(( 2 * G )) 1 $(( 6 * G )))" = 2
check "auto swap: a file no larger than the live one is skipped" \
  test "$(swap_auto_rc $(( 2 * G )) $(( 2 * G )) 1 $(( 6 * G )))" = 1
check "auto swap: under 64 MiB of room is skipped" \
  test "$(swap_auto_rc $(( 300 * M )) 0 0 $(( 4 * G )))" = 1
check "auto swap: an unreadable df keeps the full target" \
  test "$(swap_auto_new_size "" 0 0 $(( 4 * G )))" = $(( 4 * G ))
swap_auto_always_fits() {
  local a s rc
  for a in 1 2 3 5 9 17; do
    rc=0; s=$(swap_auto_new_size $(( a * G )) $(( 2 * G )) 1 $(( 6 * G ))) || rc=$?
    (( rc == 1 )) && continue
    (( s + 268435456 <= a * G )) || return 1
  done
}
check "auto swap: the sized file always fits beside the old one" swap_auto_always_fits

# ---------------------------------------------------------------------------
# 1.21.3: log files in service-owned directories are never followed as links
# ---------------------------------------------------------------------------
mkdir -p "$TMP/seclog"
printf 'root-owned\n' > "$TMP/seclog/target"
chmod 600 "$TMP/seclog/target"
ln -s "$TMP/seclog/target" "$TMP/seclog/php-error.log"
secure_log_file "$TMP/seclog/php-error.log" "$(id -un)" "$(id -gn)" >/dev/null 2>&1
check "a symlinked log file keeps its target's mode" \
  test "$(stat -c %a "$TMP/seclog/target")" = 600
check "a symlinked log file is reported" \
  bash -c 'grep -q "symbolic link" <<<"$1"' _ "$(secure_log_file "$TMP/seclog/php-error.log" root root 2>&1)"
secure_log_file "$TMP/seclog/new.log" "$(id -un)" "$(id -gn)"
check "a missing log file is created 0640" \
  test "$(stat -c %a "$TMP/seclog/new.log")" = 640
ln -s "$TMP/seclog/absent-target" "$TMP/seclog/dangling.log"
secure_log_file "$TMP/seclog/dangling.log" "$(id -un)" "$(id -gn)" >/dev/null 2>&1
check "a dangling link is not created through" test ! -e "$TMP/seclog/absent-target"
check "log_file goes through the symlink-safe helper" \
  bash -c 'sed -n "/^log_file()/,/^}/p" "$1" | grep -q secure_log_file' _ "$ALL_SRC"
check "no log path is chowned without -h" \
  bash -c '! grep -nE "chown (www-data:www-data|\"\\\$(owner|user):\\\$(grp|group)\") \"\\\$(log_dir/error.log|file|path)\"" "$1"' _ "$ALL_SRC"

# ---------------------------------------------------------------------------
# 1.21.3: backup credentials survive "#", quotes and backslashes
# ---------------------------------------------------------------------------
printf '[mysql]\nuser=dba\npassword=dba_passwd\n' > "$TMP/mysqlbkup.cnf"
write_mysqlbkup_credentials "$TMP/mysqlbkup.cnf" admin 'Ab#9x"Q\z'
check "backup password with # is written quoted" \
  grep -qxF 'password="Ab#9x\"Q\\z"' "$TMP/mysqlbkup.cnf"
check "backup user is written quoted" grep -qxF 'user="admin"' "$TMP/mysqlbkup.cnf"

# ---------------------------------------------------------------------------
# 1.21.3: an adopted cache keeps AOF persistence and a non-loopback bind
# ---------------------------------------------------------------------------
vk_adopt="$TMP/adopt.conf"
printf 'bind 10.0.0.5 127.0.0.1\nappendonly yes\nsave 900 1\nmaxmemory 1gb\n' > "$vk_adopt"
valkey_apply_config "$vk_adopt" valkey 512 allkeys-lru /run/valkey/valkey.sock adopt
check "adopted cache: appendonly yes is kept" grep -qx 'appendonly yes' "$vk_adopt"
check "adopted cache: the save schedule is kept" grep -qx 'save 900 1' "$vk_adopt"
check "adopted cache: persistence is not switched off" not grep -qx 'appendonly no' "$vk_adopt"
check "adopted cache: the private bind address is kept" grep -qx 'bind 10.0.0.5 127.0.0.1' "$vk_adopt"
cp "$vk_adopt" "$vk_adopt.first"
valkey_apply_config "$vk_adopt" valkey 512 allkeys-lru /run/valkey/valkey.sock adopt
check "adopted cache: the second run writes the same file" cmp -s "$vk_adopt" "$vk_adopt.first"
vk_plain="$TMP/plain.conf"
printf 'bind 127.0.0.1 -::1\nappendonly no\n' > "$vk_plain"
valkey_apply_config "$vk_plain" valkey 512 allkeys-lru /run/valkey/valkey.sock adopt
check "a default cache gets the 5-minute RDB snapshot (1.22.5)" grep -qx 'save 300 1' "$vk_plain"
check "a default cache keeps the loopback bind" grep -qx 'bind 127.0.0.1 -::1' "$vk_plain"
vk_inst="$TMP/valkey-install.conf"
printf 'bind 10.0.0.5\nappendonly yes\n' > "$vk_inst"
valkey_apply_config "$vk_inst" valkey 512 allkeys-lru /run/valkey/valkey.sock
check "a fresh --valkey install writes the cache profile" \
  bash -c 'grep -qx "appendonly no" "$1" && grep -qx "bind 127.0.0.1 -::1" "$1"' _ "$vk_inst"

# ---------------------------------------------------------------------------
# 1.21.3: --valkey without policy= keeps the previous value
# ---------------------------------------------------------------------------
validate_body=$(sed -n '/^validate_all()/,/^}/p' "$ALL_SRC")
check "validation does not write a default policy back" \
  bash -c '! grep -q "valkey.policy\]:-allkeys-lru" <<<"$1"' _ "$validate_body"
# 1.22.5: --valkey io_threads=N was removed: an unknown option.
vk_io_refused() ( kv_set valkey io_threads 4 ) >/dev/null 2>&1
check "--valkey io_threads=4 is refused as an unknown option" not vk_io_refused

# ---------------------------------------------------------------------------
# 1.21.3: generated vhosts get anchored route locations
# ---------------------------------------------------------------------------
va="$TMP/anchor"; mkdir -p "$va/conf.d" "$va/h5bp/location"
: > "$va/h5bp/location/security_leftover_files.conf"
printf 'server {\n    location ~ ^/(admin.php|install) {\n        include h5bp/php.conf;\n    }\n}\n' > "$va/conf.d/xf.conf"
printf 'server {\n    location ~ ^/(dashboard|update) {\n        include h5bp/php_chev.conf;\n    }\n}\n' > "$va/conf.d/chev.conf"
printf 'server {\n    location / { }\n}\n' > "$va/conf.d/other.conf"
cp "$va/conf.d/other.conf" "$va/other.orig"
tune_vhost_route_anchors "$va" >/dev/null 2>&1
check "XenForo admin/install location is anchored" \
  grep -qF 'location ~ ^/(?:admin\.php$|install(?:/|$)) {' "$va/conf.d/xf.conf"
check "Chevereto dashboard/update location is anchored" \
  grep -qF 'location ~ ^/(?:dashboard|update)(?:/|$) {' "$va/conf.d/chev.conf"
check "the leftover-file rule is included once" \
  test "$(grep -c security_leftover_files "$va/conf.d/xf.conf")" -eq 1
cp "$va/conf.d/xf.conf" "$va/xf.first"
tune_vhost_route_anchors "$va" >/dev/null 2>&1
check "anchoring is idempotent" cmp -s "$va/conf.d/xf.conf" "$va/xf.first"
check "an unrelated vhost is untouched" cmp -s "$va/conf.d/other.conf" "$va/other.orig"

# ---------------------------------------------------------------------------
# 1.21.3: interrupted runs, pool listeners, report mode, repeat --basic
# ---------------------------------------------------------------------------
check "a dropped SSH session unwinds through on_exit" grep -q "trap 'exit 129' HUP" "$ALL_SRC"
check "on_exit resumes a paused web tier" \
  bash -c 'sed -n "/^on_exit()/,/^}/p" "$1" | grep -q opt_resume_web_frontends' _ "$ALL_SRC"
# 1.21.66: a signal between purging the old PHP and the target serving left
# the host with no PHP at all; on_exit now rolls back while the flag is set.
php_exit_probe() {
  ( OPTIMIZE=0 PHP_UPGRADE_IN_FLIGHT=$1 PHP_UPGRADE_OLD_VERSION=8.4
    release_run_lock() { :; }; finish_run_log() { :; }
    warn() { :; }; php_upgrade_rollback() { echo rolled; }
    set +eE; trap - ERR
    (exit "$2"); on_exit ) 2>/dev/null || true
}
check "on_exit rolls back an interrupted --upgrade-php" test "$(php_exit_probe 1 143)" = rolled
check "on_exit leaves a completed --upgrade-php alone" test -z "$(php_exit_probe 0 143)"
check "on_exit does not roll back a run that succeeded" test -z "$(php_exit_probe 1 0)"
check "--upgrade-php raises the in-flight flag before it stops the old FPM" \
  bash -c 'sed -n "/^run_php_upgrade()/,/^}/p" "$1" | awk "/PHP_UPGRADE_PHASE=handover/{h=1} h && /PHP_UPGRADE_IN_FLIGHT=1/{f=1} /systemctl stop \"php\\\$\\{cur\\}-fpm\"/{exit !f}"' _ "$ALL_SRC"
rollback_body=$(sed -n '/^php_upgrade_rollback()/,/^}/p' "$ALL_SRC")
check "a rollback restarts FPM on the restored tree (postinst started the stock one)" \
  grep -qF 'systemctl restart "php${old}-fpm"' <<<"$rollback_body"
check "a rollback does not rely on enable --now for a unit that is already running" \
  not grep -qF 'enable --now "php${old}-fpm"' <<<"$rollback_body"
check "a rollback checks that the restored pool socket listens" \
  grep -qF 'test -S "$listen"' <<<"$rollback_body"
check "--upgrade-php ignores HUP while no PHP serves" \
  bash -c 'sed -n "/^run_php_upgrade()/,/^}/p" "$1" | grep -q "trap \"\" HUP PIPE"' _ "$ALL_SRC"
check "--upgrade-php keeps the listener of a carried pool" \
  bash -c 'sed -n "/^php_upgrade_rewrite_file()/,/^}/p" "$1" | grep -qF "/^[[:space:]]*listen[[:space:]]*=/! {"' _ "$ALL_SRC"
check "the optimize report is not world-readable" \
  bash -c 'sed -n "/^write_optimize_report()/,/^}/p" "$1" | grep -q "chmod 640 \"\$file\""' _ "$ALL_SRC"
mkdir -p "$SETUP_STATE_DIR"
: > "$SETUP_STATE_DIR/applied-hostname"
check "a first --basic has no applied hostname to keep" not basic_applied_value hostname
printf 'web1\n' > "$SETUP_STATE_DIR/applied-hostname"
hostnamectl() { printf 'web1-live\n'; }
check "a repeat --basic keeps the live hostname" test "$(basic_applied_value hostname)" = web1-live
unset -f hostnamectl
: > "$SETUP_STATE_DIR/applied-hostname"
check "the malware rule needs a hex letter in the plugin suffix" \
  grep -qF -- "-regex '.*-[0-9]*[a-f][0-9a-f]*\$'" "$ALL_SRC"
# 1.21.66: two running PHP-FPM versions each ran the full static pool while
# the plan, MariaDB max_connections and Valkey maxclients counted one.
saved_pool_fns=$(declare -f php_fpm_versions php_pool_children_of)
# Earlier sections leave a php_pool_max_children stub behind; test the real one.
saved_pmc_fn=$(declare -f php_pool_max_children)
eval "$(sed -n '/^php_pool_max_children()/,/^}/p' "$ALL_SRC")"
saved_sys_fn=$(declare -f systemctl || true)
stub_both=0
  php_fpm_versions() { printf '8.4\n8.5\n'; }
  php_pool_children_of() { case $1 in 8.4) printf 12 ;; 8.5) printf 20 ;; esac; }
  systemctl() { [[ $1 == is-active ]] || return 0; for a; do [[ $a == php8.5-fpm || ( $a == php8.4-fpm && ${stub_both:-0} == 1 ) ]] && return 0; done; return 1; }
  check "pool total: one running version counts only itself" test "$(php_pool_max_children)" = 20
  stub_both=1
  check "pool total: two running versions count both pools" test "$(php_pool_max_children)" = 32
  check "pool total: both running versions are listed" test "$(php_fpm_active_versions | tr '\n' ' ')" = "8.4 8.5 "
  systemctl() { return 1; }
  check "pool total: nothing running falls back to the largest pool" test "$(php_pool_max_children)" = 20
unset -f systemctl
[[ -z $saved_sys_fn ]] || eval "$saved_sys_fn"
eval "$saved_pool_fns"
eval "$saved_pmc_fn"
check "pool split: one version keeps the whole pool" test "$(php_split_children 24 1)" = 24
check "pool split: two versions share the planned pool" test "$(php_split_children 24 2)" = 12
check "pool split: a share never drops below two workers" test "$(php_split_children 3 4)" = 2
check "pool split: the FPM writer splits only when several versions run" \
  bash -c 'sed -n "/^tune_php_fpm_version()/,/^}/p" "$1" | grep -q "php_split_children \"\$max_children\" \"\$active_versions\""' _ "$ALL_SRC"
# 1.21.66: the nginx worker table and the shared listen backlog had no
# value checks; a change to the 2/3 ratio or the per-core constants
# passed the suite.
saved_wl_fns=$(declare -f host_is_vps sysctl_target_somaxconn)
nginx_wl() { stub_vps=$2; nginx_worker_limits "$1"; printf '%s/%s/%s' "$NGINX_WORKER_PROCESSES" "$NGINX_WORKER_RLIMIT" "$NGINX_WORKER_CONNECTIONS"; }
host_is_vps() { (( ${stub_vps:-0} )); }
check "nginx workers: 1 CPU dedicated"   test "$(nginx_wl 1 0)" = 2/65536/8192
check "nginx workers: 12 CPU dedicated"  test "$(nginx_wl 12 0)" = 8/98304/24576
check "nginx workers: 256 CPU dedicated" test "$(nginx_wl 256 0)" = 170/524288/65535
check "nginx workers: 2 vCPU VPS"        test "$(nginx_wl 2 1)" = 2/65536/8192
check "nginx workers: 64 vCPU VPS"       test "$(nginx_wl 64 1)" = 42/262144/65535
nginx_wl_invariant() {
  local n v r rl wc
  for v in 0 1; do for n in 1 2 3 4 6 8 12 16 24 32 48 64 96 128 256 512; do
    r=$(nginx_wl "$n" "$v")
    IFS=/ read -r _ rl wc <<<"$r"
    (( wc <= rl - 1024 && wc >= 1024 )) || return 1
  done; done
}
check "nginx workers: connections always leave 1024 fds of headroom" nginx_wl_invariant
sysctl_target_somaxconn() { printf '%s' "$stub_somax"; }
stub_somax=512;    check "listen backlog: floor 1024"       test "$(effective_backlog)" = 1024
stub_somax=8192;   check "listen backlog: follows somaxconn" test "$(effective_backlog)" = 8192
stub_somax=262144; check "listen backlog: capped at 65535"  test "$(effective_backlog)" = 65535
unset -f host_is_vps sysctl_target_somaxconn nginx_wl nginx_wl_invariant
eval "$saved_wl_fns"
# 1.21.66: a MariaDB that parsed the generated files but failed to start was
# left stopped with them live; the install now restores the copy it took.
mariadb_install_body=$(sed -n '/^install_mariadb()/,/^}/p' "$ALL_SRC")
check "a MariaDB install that cannot restart restores the previous config" \
  bash -c 'awk "/! systemctl restart mariadb$/{f=1} f && /mdb_bk\/mariadb.conf.d\" \/etc\/mysql\/mariadb.conf.d/{ok=1} f && /^  fi/{exit} END{exit !ok}" <<<"$1"' _ "$mariadb_install_body"
check "a MariaDB install waits as long as the optimizer before the grants" \
  grep -q 'mariadb_wait_ready 300' <<<"$mariadb_install_body"
# 1.21.66: the install health check pinged the default 127.0.0.1:6379 even
# when an adopted configuration kept an operator bind/port.
fake_cli() { [[ "$*" == "-s /run/test.sock ping" ]] && echo PONG; }
check "valkey_pong passes the endpoint arguments to the client" \
  valkey_pong fake_cli -s /run/test.sock
check "valkey_pong fails on another endpoint" not valkey_pong fake_cli
check "the Valkey install pings the socket it wrote" \
  bash -c 'sed -n "/^install_valkey()/,/^}/p" "$1" | grep -qF "wait_for_cmd 20 valkey_pong \"\$VALKEY_CLI_BIN\" -s \"\$socket\""' _ "$ALL_SRC"
# 1.21.67: --optimize still sent CONFIG SET/GET, the restart probe and the
# verify PING to 127.0.0.1:6379 (adopted bind/port: restart, rollback restart
# and FAILED on every run, each restart emptying the cache).
fake_sock=$TMP/valkey-test.sock
rm -f "$fake_sock"
python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])' "$fake_sock" 2>/dev/null \
  || perl -MIO::Socket::UNIX -e 'IO::Socket::UNIX->new(Type=>SOCK_STREAM(),Local=>$ARGV[0],Listen=>1) or exit 1' "$fake_sock" 2>/dev/null || true
if [[ -S $fake_sock ]]; then
  fake_cli() { [[ "$*" == "-s $fake_sock ping" ]] && echo PONG; }
  check "valkey_endpoint_pong uses the configured socket when it exists" \
    valkey_endpoint_pong fake_cli "$fake_sock"
else
  t_skip "valkey_endpoint_pong socket case (no AF_UNIX helper)" 2>/dev/null || true
fi
fake_cli() { [[ "$*" == "ping" ]] && echo PONG; }
check "valkey_endpoint_pong falls back to TCP when the socket is missing" \
  valkey_endpoint_pong fake_cli "$TMP/no-such.sock"
optimize_valkey_body=$(sed -n '/^optimize_valkey_tune()/,/^}/p' "$ALL_SRC")
check "every optimizer CONFIG call targets the live endpoint" \
  bash -c '! grep -E "\"\\\$cli\" CONFIG " <<<"$1" && grep -qF "\"\$cli\" \"\${live_ep[@]}\" CONFIG SET" <<<"$1"' _ "$optimize_valkey_body"
check "the optimizer restart probe pings the written socket" \
  grep -qF 'valkey_restart_probe "$cli" "$socket_path"' <<<"$optimize_valkey_body"
verify_body=$(sed -n '/^verify_optimized_services()/,/^}/p' "$ALL_SRC")
check "verification never pings the bare TCP default" \
  bash -c '! grep -qE "(valkey|redis)-cli ping" <<<"$1"' _ "$verify_body"
rm -f "$fake_sock"
unset -f fake_cli
swap_auto_body=$(sed -n '/^configure_swap_auto()/,/^}/p' "$ALL_SRC")
check "automatic swap never switches the live file off itself" \
  bash -c '! grep -qE "swapoff|release_swap" <<<"$1"' _ "$swap_auto_body"
# 1.22: the compiled PHP uses its own session GC (php.ini-production
# gc_probability=1, a 0700 www-data session directory); there is no
# php-common phpsessionclean timer to enable.
check "--php enables no phpsessionclean timer (PHP's own session GC)" \
  bash -c '! sed -n "/^install_php()/,/^}/p" "$1" | grep -q "^[^#]*systemctl enable --now phpsessionclean"' _ "$ALL_SRC"
check "the PHP tmpfiles keep the session directory www-data 0700" \
  bash -c 'grep -qE "^d [^ ]+ 0700 www-data www-data -$" <<<"$1"' _ "$(php_build_tmpfiles_text)"
check "--php applies the --php ext= request before the build" \
  bash -c 'b=$(sed -n "/^install_php()/,/^}/p" "$1"); a=$(grep -n "^[[:space:]]*php_ext_request_apply" <<<"$b" | head -1 | cut -d: -f1); e=$(grep -n "php_build_ensure \"\$ver\" full install" <<<"$b" | head -1 | cut -d: -f1); [[ -n $a && -n $e && $a -lt $e ]]' _ "$ALL_SRC"
check "--others sysstat re-enables the units a purge disabled" \
  grep -q 'systemctl enable sysstat.service sysstat-rotate.timer' "$ALL_SRC"

# ---------------------------------------------------------------------------
# 1.21.4: application-aware PHP extension preflight and extension accounting
# ---------------------------------------------------------------------------
mkdir -p "$TMP/apps/wp/public/wp-includes" "$TMP/apps/xf/public/src" \
         "$TMP/apps/chev/public/app/bin" "$TMP/apps/plain"
: > "$TMP/apps/wp/public/wp-config.php"
: > "$TMP/apps/wp/public/wp-includes/version.php"
: > "$TMP/apps/xf/public/src/XF.php"
: > "$TMP/apps/xf/public/src/config.php"
: > "$TMP/apps/chev/public/app/env.php"
: > "$TMP/apps/chev/public/app/bin/legacy"
app_roots=$(php_upgrade_app_roots "$TMP/apps")
has_ext() { "$@" | grep -qx redis; }
lacks_ext() { ! "$@" | grep -qx redis; }
check "app detection finds WordPress" grep -qx $'wordpress\t'"$TMP/apps/wp/public" <<<"$app_roots"
check "app detection finds XenForo" grep -qx $'xenforo\t'"$TMP/apps/xf/public" <<<"$app_roots"
check "app detection finds Chevereto" grep -qx $'chevereto\t'"$TMP/apps/chev/public" <<<"$app_roots"
check "app detection lists each document root once" test "$(wc -l <<<"$app_roots" | tr -d ' ')" = 3
check "app detection ignores an unrelated directory" not grep -q plain <<<"$app_roots"
# PHP 8.6 cautions (1.21.58 audit: XenForo 2.3.13 debug mode 500s, Braintree
# and laminas-mail do not compile): XenForo only, 8.6 and later, never a block.
php_upgrade_app_cautions 8.6 "$TMP/apps"
check "a XenForo root gets a PHP 8.6 caution" \
  test "${#PHP_UPGRADE_CAUTIONS[@]}" -eq 1 -a "${PHP_UPGRADE_CAUTIONS[0]:-}" = "xenforo|$TMP/apps/xf/public"
php_upgrade_app_cautions 8.7 "$TMP/apps"
check "the XenForo caution also applies above 8.6" test "${#PHP_UPGRADE_CAUTIONS[@]}" -eq 1
php_upgrade_app_cautions 8.5 "$TMP/apps"
check "PHP 8.5 carries no XenForo caution" test "${#PHP_UPGRADE_CAUTIONS[@]}" -eq 0
check "the caution names debug mode and the vendor libraries" \
  bash -c '[[ $1 == *"debug mode answers 500"* && $1 == *Braintree* && $1 == *laminas-mail* ]]' _ \
  "$(UPGRADE_PHP=8.6 php_upgrade_describe_caution "xenforo|$TMP/apps/xf/public")"
PHP_UPGRADE_CAUTIONS=()
rm -f "$TMP/apps/chev/public/app/bin/legacy"
app_roots=$(php_upgrade_app_roots "$TMP/apps")
check "Chevereto needs only app/env.php, like the --optimize detector" \
  grep -qx $'chevereto\t'"$TMP/apps/chev/public" <<<"$app_roots"
: > "$TMP/apps/chev/public/app/bin/legacy"
chev_no_imagick() { ! php_upgrade_app_required_extensions chevereto "$TMP/apps/chev/public" | grep -qx imagick; }
check "Chevereto requirements leave out imagick (GD serves its images)" chev_no_imagick
check "Chevereto requirements include redis" \
  has_ext php_upgrade_app_required_extensions chevereto "$TMP/apps/chev/public"
check "WordPress requirements skip redis without an object-cache drop-in" \
  lacks_ext php_upgrade_app_required_extensions wordpress "$TMP/apps/wp/public"
mkdir -p "$TMP/apps/wp/public/wp-content"
: > "$TMP/apps/wp/public/wp-content/object-cache.php"
check "WordPress: a drop-in that does not use Redis (W3TC, APCu, Memcached) needs no php-redis for --domain" \
  lacks_ext php_upgrade_app_required_extensions wordpress "$TMP/apps/wp/public" install
check "WordPress: a drop-in that does not use Redis blocks no upgrade" \
  lacks_ext php_upgrade_app_required_extensions wordpress "$TMP/apps/wp/public"
wpoc=$TMP/apps/wp/public/wp-content/object-cache.php
printf '<?php\n// Redis Object Cache\n$this->redis = new Redis();\n// fallback: new Predis\\Client($p);\n' > "$wpoc"
check "WordPress: --domain installs nothing for Redis Object Cache (bundles Predis)" \
  lacks_ext php_upgrade_app_required_extensions wordpress "$TMP/apps/wp/public" install
check "WordPress: the upgrade preflight still protects a loaded php-redis under Redis Object Cache" \
  has_ext php_upgrade_app_required_extensions wordpress "$TMP/apps/wp/public"
printf '<?php\nuse RedisCachePro\\Configuration\\Configuration;\n// Object Cache Pro\n' > "$wpoc"
check "WordPress: Object Cache Pro (phpredis or Relay) is a hard requirement for --domain" \
  has_ext php_upgrade_app_required_extensions wordpress "$TMP/apps/wp/public" install
printf '<?php\n$r = new \\Redis;\n' > "$wpoc"
check "WordPress: \`new \\Redis;\` without parentheses is a hard requirement" \
  has_ext php_upgrade_app_required_extensions wordpress "$TMP/apps/wp/public" install
printf '<?php\n$r = new RedisCluster();\n' > "$wpoc"
check "WordPress: a class merely starting with Redis is not \\Redis for --domain" \
  lacks_ext php_upgrade_app_required_extensions wordpress "$TMP/apps/wp/public" install
printf '<?php\n$redis = new \\Redis();\n$redis->connect("/run/valkey/valkey.sock");\n' > "$wpoc"
check "WordPress: a phpredis-only drop-in requires php-redis for --domain" \
  has_ext php_upgrade_app_required_extensions wordpress "$TMP/apps/wp/public" install
check "WordPress: a phpredis-only drop-in requires php-redis in the upgrade preflight" \
  has_ext php_upgrade_app_required_extensions wordpress "$TMP/apps/wp/public"
printf "// \$config['cache']['provider'] = 'Redis';\n" > "$TMP/apps/xf/public/src/config.php"
check "XenForo ignores a commented Redis example" \
  lacks_ext php_upgrade_app_required_extensions xenforo "$TMP/apps/xf/public"
printf "\$config['cache']['provider'] = 'Redis';\n" > "$TMP/apps/xf/public/src/config.php"
check "XenForo detects a configured Redis cache" \
  has_ext php_upgrade_app_required_extensions xenforo "$TMP/apps/xf/public"
# 1.22: the target build's extension set (PHP_UPGRADE_EXTS) decides, not
# which packages a repository publishes.
PHP_UPGRADE_EXTS=$'mysqli\ngd\ncurl\nmbstring'
check "a module PHP always compiles in is available with any set" php_upgrade_extension_available 9.9 date
check "an extension in the target's set is available" php_upgrade_extension_available 9.9 gd
check "mysqlnd comes with mysqli" php_upgrade_extension_available 9.9 mysqlnd
check "an extension outside the target's set is unavailable" not php_upgrade_extension_available 9.9 redis
check "OPcache is always built (core on every series)" php_upgrade_extension_available 8.4 'Zend OPcache'
php_upgrade_preflight_apps 9.9 "$TMP/apps" ""
check "the preflight blocks a target without redis" \
  test "$(printf '%s\n' "${PHP_UPGRADE_BLOCKERS[@]}" | grep -c '|redis$')" -eq 3
php_upgrade_preflight_apps 9.9 "$TMP/apps/plain"
check "the preflight is empty without an application" test "${#PHP_UPGRADE_BLOCKERS[@]}" -eq 0
blocker_desc=$(UPGRADE_PHP=9.9 php_upgrade_describe_blocker "chevereto|/var/www/chev|redis")
check "the blocker names the site, the extension and the ext= remedy" \
  bash -c 'grep -qF "chevereto at /var/www/chev requires the redis extension" <<<"$1" && grep -qF -- "--php ext=redis" <<<"$1"' _ "$blocker_desc"

# 1.21.56: php-redis is a hard requirement only where something needs it.
# XenForo's own Redis provider uses the \Redis class.  SV RedisCache's Credis
# client runs without the extension, but uses phpredis and igbinary when
# loaded and stores igbinary sessions, so since 1.22.13 it counts as needing
# them (removing them would log every member out).
printf "\$config['cache']['enabled'] = true;\n\$config['cache']['provider'] = 'SV\\\\RedisCache\\\\Redis';\n\$config['cache']['config'] = ['server' => '/run/valkey/valkey.sock', 'port' => 0];\n" > "$TMP/apps/xf/public/src/config.php"
check "XenForo with SV RedisCache (Credis, Valkey socket) requires php-redis (1.22.13)" \
  has_ext php_upgrade_app_required_extensions xenforo "$TMP/apps/xf/public"
printf "\$config['cache'] = ['enabled' => true, 'provider' => 'Redis', 'config' => ['host' => '127.0.0.1']];\n" > "$TMP/apps/xf/public/src/config.php"
check "XenForo's core Redis provider in array form requires php-redis" \
  has_ext php_upgrade_app_required_extensions xenforo "$TMP/apps/xf/public"
# The installed PHP decides what can be lost.  The module list is passed in.
pf_run() { # loaded-modules -> blockers ; not-loaded
  (
    local mods
    mods=$(tr ' ' '\n' <<<"$1" | sed '/^$/d')
    php_upgrade_preflight_apps 9.9 "$TMP/apps" "$mods"
    printf '%s\n' "B:${PHP_UPGRADE_BLOCKERS[*]}" "N:${PHP_UPGRADE_NOT_LOADED[*]}"
  )
}
pf_out=$(pf_run "mysqli gd curl mbstring xml zip imagick")
check "an extension the old PHP does not load never blocks the upgrade" \
  bash -c 'grep -q "^B:" <<<"$1" && ! grep "^B:" <<<"$1" | grep -q redis' _ "$pf_out"
check "a requirement the old PHP lacks is reported as not loaded" \
  bash -c 'test "$(grep "^N:" <<<"$1" | grep -o "|redis" | wc -l | tr -d " ")" -eq 3' _ "$pf_out"
pf_out=$(pf_run "mysqli gd curl mbstring xml zip imagick redis")
check "an extension the old PHP loads still blocks when the target lacks it" \
  bash -c 'test "$(grep "^B:" <<<"$1" | grep -o "|redis" | wc -l | tr -d " ")" -eq 3' _ "$pf_out"
pf_out=$(pf_run "")
check "an unknown module list keeps every requirement (conservative)" \
  bash -c 'test "$(grep "^B:" <<<"$1" | grep -o "|redis" | wc -l | tr -d " ")" -eq 3' _ "$pf_out"
# php_upgrade_loaded_modules reads our compiled php-fpm: -m up to the Zend
# section, lower-cased.
lm_bin=$TMP/lm-bin; mkdir -p "$lm_bin"
printf '#!/bin/sh\nprintf "[PHP Modules]\\nCore\\nredis\\nZend OPcache\\n\\n[Zend Modules]\\nZend OPcache\\n"\n' > "$lm_bin/php-fpm-ok"
printf '#!/bin/sh\nprintf "[PHP Modules]\\nCore\\n"\nexit 141\n' > "$lm_bin/php-fpm-bad"
chmod +x "$lm_bin/php-fpm-ok" "$lm_bin/php-fpm-bad"
lm_run() { # fpm-binary -> "rc|modules"
  ( LM_FPM=$1
    php_upgrade_fpm_bin() { printf '%s' "$LM_FPM"; }
    php_upgrade_cli_bin() { printf '%s' "$TMP/no-such-php"; }
    out=$(php_upgrade_loaded_modules 8.5); rc=$?
    printf '%s|%s' "$rc" "$(paste -sd' ' - <<<"$out")" )
}
check "the module list reads php-fpm -m up to the Zend section, lower-cased" \
  test "$(lm_run "$lm_bin/php-fpm-ok")" = "0|core redis zend_opcache"
check "a php -m that fails reads as unknown (empty), never as a partial list or an error" \
  test "$(lm_run "$lm_bin/php-fpm-bad")" = "0|"
check "a missing compiled php-fpm reads as unknown" \
  test "$(lm_run "$TMP/no-such-fpm")" = "0|"
check "the dry run and the real run read the same module list (no list passed in)" \
  bash -c 'for f in php_upgrade_plan run_php_upgrade; do sed -n "/^${f}()/,/^}/p" "$1" | grep -qE "^[[:space:]]*php_upgrade_preflight_apps \"\\\$target\"\$" || exit 1; done' _ "$ROOT/lib/php-upgrade.sh"
waived_desc=$(PHP_UPGRADE_LOADED_FROM=8.5 UPGRADE_PHP=8.6 php_upgrade_describe_waived "xenforo|/var/www/f|redis")
check "the waiver line names the site, the extension and the version read" \
  grep -qF 'xenforo at /var/www/f: the redis extension is not loaded by the current PHP-FPM (8.5) either' <<<"$waived_desc"
check "--php installs no PHP package (extensions are built in)" \
  bash -c '! sed -n "/^install_php() {/,/^}/p" "$1" | grep -qE "^[^#]*apt_install[^#]*php"' _ "$ALL_SRC"
# 1.22: create_domains hands the new sites' app types to one rebuild
# (domain_php_extensions -> PHP_BUILD_APPS), named as the requirement table
# names them.
check "--domain maps app=xf to the XenForo requirements" \
  bash -c '[[ $1 == xenforo && $2 == chevereto ]] && sed -n "/^create_domains()/,/^}/p" "$3" | grep -qxE "[[:space:]]*domain_php_extensions"' _ \
  "$(services_php_build_app xf)" "$(services_php_build_app chevereto)" "$ALL_SRC"
upg_body=$(sed -n '/^run_php_upgrade()/,/^}/p' "$ALL_SRC")
check "--upgrade-php refuses before the snapshot (refusals, conflicts)" \
  bash -c 'a=$(grep -n "php_upgrade_refusals" <<<"$1" | head -1 | cut -d: -f1); c=$(grep -n "php_upgrade_listen_conflicts" <<<"$1" | head -1 | cut -d: -f1); b=$(grep -n "php_upgrade_snapshot \"\$cur\"" <<<"$1" | head -1 | cut -d: -f1); [[ -n $a && -n $c && -n $b && $a -lt $b && $c -lt $b ]]' _ "$upg_body"
check "the dry run names the same source version as the real run" \
  bash -c 'for f in php_upgrade_plan run_php_upgrade; do sed -n "/^${f}()/,/^}/p" "$1" | grep -qF "cur=\$(php_upgrade_current_version)" || exit 1; done' _ "$ALL_SRC"
check "run_php_upgrade calls php_upgrade_optimize plainly (set -e stays active for every tuner)" \
  bash -c 'grep -qE "^[[:space:]]*php_upgrade_optimize[[:space:]]*$" <<<"$1" && ! grep -qE "php_upgrade_optimize[[:space:]]*\|\|" <<<"$1"' _ "$upg_body"
check "php_upgrade_optimize reports through PHP_UPGRADE_OPTIMIZE_OK and returns 0" \
  bash -c 'sed -n "/^php_upgrade_optimize()/,/^}/p" "$1" | tail -n 3 | grep -q "return 0"' _ "$ALL_SRC"
check "php_upgrade_optimize defers BOLT to the next --optimize" \
  bash -c 'sed -n "/^php_upgrade_optimize()/,/^}/p" "$1" | grep -qE "local -x SETUP_PHP_BUILD_BOLT=0"' _ "$ALL_SRC"
check "--upgrade-php plans the target's set (php_upgrade_effective_exts \"\$target\")" \
  bash -c 'for f in php_upgrade_plan run_php_upgrade; do sed -n "/^${f}()/,/^}/p" "$1" | grep -qF "php_upgrade_effective_exts \"\$target\"" || exit 1; done' _ "$ALL_SRC"
PHP_UPGRADE_EXTS=""

# apt_update: a repository mid-sync gets the long waits, anything else the
# three quick tries; the last failure names the reason.
au_run() { # script-of-results -> "rc calls reason"
  (
    # apt-get runs inside `apt-get | tee`, a subshell: count in a file.
    read -ra AU_SEQ <<<"$1"; echo 0 > "$TMP/au.calls"
    apt-get() { local n r; n=$(( $(cat "$TMP/au.calls") + 1 )); echo "$n" > "$TMP/au.calls"; r=${AU_SEQ[n-1]:-ok}
      case $r in ok) return 0 ;; sync) echo "E: Failed to fetch x  File has unexpected size (2 != 1). Mirror sync in progress?"; return 100 ;; *) echo "E: Could not resolve host"; return 100 ;; esac; }
    sleep() { :; }; warn() { :; }
    APT_UPDATE_SYNC_DELAYS="0 0 0"
    rc=0; apt_update >/dev/null 2>&1 || rc=$?
    printf '%s %s %s\n' "$rc" "$(cat "$TMP/au.calls")" "${APT_UPDATE_REASON:-none}"
  )
}
check "apt_update rides out a mirror sync" test "$(au_run 'sync sync ok')" = "0 3 mirror-sync"
check "apt_update gives up after the mirror-sync waits" test "$(au_run 'sync sync sync sync sync')" = "1 4 mirror-sync"
check "apt_update keeps three quick tries for other failures" test "$(au_run 'net net net net')" = "1 3 failed"
check "apt_update succeeds first time without waiting" test "$(au_run 'ok')" = "0 1 none"
# A stale signed index on one repository's CDN: that repository alone is
# refetched uncompressed, once, before any wait.
auu_run() { # result-of-uncompressed-call -> "rc full-calls uncompressed-calls parts reason"
  (
    mkdir -p "$TMP/auu/sources.list.d"; rm -f "$TMP/auu/sources.list.d/"* "$TMP/auu.parts"
    echo 'deb https://repo.example/php resolute main' > "$TMP/auu/sources.list.d/php.list"
    printf 'Types: deb\nURIs: http://archive.example/ubuntu\n' > "$TMP/auu/sources.list.d/ubuntu.sources"
    echo 0 > "$TMP/auu.full"; echo 0 > "$TMP/auu.unc"; AUU_RESULT=$1
    apt-get() {
      local a sp=""
      for a in "$@"; do [[ $a == Dir::Etc::SourceParts=* ]] && sp=${a#*=}; done
      if [[ -n $sp ]]; then
        echo $(( $(cat "$TMP/auu.unc") + 1 )) > "$TMP/auu.unc"; ls "$sp" | paste -sd, - > "$TMP/auu.parts"
        [[ " $* " == *" Acquire::CompressionTypes::xz=false "* && " $* " == *" APT::Get::List-Cleanup=false "* ]] || return 99
        [[ $AUU_RESULT == ok ]]; return
      fi
      echo $(( $(cat "$TMP/auu.full") + 1 )) > "$TMP/auu.full"
      (( $(cat "$TMP/auu.full") > 2 )) && return 0
      echo "E: Failed to fetch https://repo.example/php/dists/resolute/main/binary-amd64/Packages.xz  File has unexpected size (2 != 1). Mirror sync in progress?"
      return 100
    }
    sleep() { :; }; warn() { :; }; info() { :; }
    APT_UPDATE_SYNC_DELAYS="0 0" APT_SOURCES_ROOT="$TMP/auu"
    rc=0; apt_update >/dev/null 2>&1 || rc=$?
    printf '%s %s %s %s %s\n' "$rc" "$(cat "$TMP/auu.full")" "$(cat "$TMP/auu.unc")" "$(cat "$TMP/auu.parts" 2>/dev/null)" "${APT_UPDATE_REASON:-none}"
  )
}
check "a stale CDN index is refetched uncompressed for that repository only" \
  test "$(auu_run ok)" = "0 1 1 php.list none"
check "a failed uncompressed refetch falls back to the mirror-sync waits (once)" \
  test "$(auu_run fail)" = "0 3 1 php.list mirror-sync"
check "a failed apt-get update explains why (apt_update_failure_hint)" \
  grep -qF '[[ $mode == install ]] && die "apt-get update failed: $(apt_update_failure_hint)"' "$ALL_SRC"
check "the OpenSSH application profile counts as an SSH rule for port 22" \
  test "$(ufw_rule_ssh_port 'ufw allow OpenSSH' 22)" = 22
check "the OpenSSH application profile is not matched for another port" \
  not ufw_rule_ssh_port 'ufw allow OpenSSH' 2222

# ---------------------------------------------------------------------------
# --basic upgrade: needrestart runs after the upgrade, not from its APT hook
# ---------------------------------------------------------------------------
check "apt upgrade and dist-upgrade suspend the needrestart hook" \
  bash -c 'grep -q "NEEDRESTART_SUSPEND=1 apt-get upgrade" "$1" && grep -q "NEEDRESTART_SUSPEND=1 apt-get dist-upgrade" "$1"' _ "$ROOT/lib/os.sh"
check "--basic upgrades through the shared package step in install mode (1.22.44)" \
  bash -c 'sed -n "/^install_basic()/,/^}/p" "$1" | grep -q "^  system_packages_update install$"' _ "$ROOT/lib/os.sh"
check "install mode restarts outdated services after the upgrade" \
  bash -c 'sed -n "/^system_packages_update()/,/^}/p" "$1" | grep -q "^    restart_outdated_services$"' _ "$ROOT/lib/os.sh"
nr_log="$TMP/needrestart.calls"
: > "$nr_log"
(
  systemctl() { echo "systemctl $*" >> "$nr_log"; return 0; }
  needrestart() { echo "needrestart $*" >> "$nr_log"; return 0; }
  restart_outdated_services
)
check "restart pass waits for systemd then runs needrestart in auto mode" \
  bash -c 'head -n1 "$1" | grep -q "^systemctl show -p Version" && grep -q "^needrestart -r a -q$" "$1"' _ "$nr_log"
: > "$nr_log"
(
  systemctl() { return 1; }
  sleep() { :; }
  needrestart() { echo "needrestart $*" >> "$nr_log"; }
  warn() { echo "warn $*" >> "$nr_log"; }
  restart_outdated_services
)
check "restart pass is skipped with a warning while systemd is unreachable" \
  bash -c 'grep -q "^warn systemd did not answer" "$1" && ! grep -q "^needrestart" "$1"' _ "$nr_log"

# ---------------------------------------------------------------------------
# OPcache script table: written as the prime PHP rounds the value up to
# ---------------------------------------------------------------------------
check "OPcache table: the 16384 floor is written as 32531" test "$(php_opcache_table_size 16384)" = 32531
check "OPcache table: 19512 and 19518 files*1.5 give the same text" \
  test "$(php_opcache_table_size 19512)" = "$(php_opcache_table_size 19518)"
check "OPcache table: an exact prime is kept" test "$(php_opcache_table_size 65407)" = 65407
check "OPcache table: the 128256 ceiling is written as 130987" test "$(php_opcache_table_size 128256)" = 130987

# ---------------------------------------------------------------------------
# Flarum guest-cache gate migration (server-configs-nginx 1.6.43-1.6.45)
# ---------------------------------------------------------------------------
fl="$TMP/flarum-tree"
mkdir -p "$fl/h5bp" "$fl/http.d"
cat > "$fl/h5bp/php_flarum.conf" <<'EOF'
location ~ [^/]\.php(/|$) {
if ($flarum_guest_cacheable$req_encoded_path) { return 418; }
}
location @flarum_guest_cache {
fastcgi_cache_lock      on;
}
EOF
cat > "$fl/http.d/fastcgi_cache_flarum.conf" <<'EOF'
map "$guest_cache_method:$flarum_guest_cookie:$flarum_nocache_uri:$http_authorization" $flarum_guest_cacheable {
    default 0;
    "1:0:0:" 1;
}
EOF
tune_flarum_cache_gate "$fl"
check "Flarum gate: the if tests one variable" \
  grep -qx 'if ($flarum_guest_cacheable) { return 418; }' "$fl/h5bp/php_flarum.conf"
check "Flarum gate: the map carries the encoded-path flag" \
  grep -qF ':$flarum_nocache_uri:$req_encoded_path:$http_authorization" $flarum_guest_cacheable {' "$fl/http.d/fastcgi_cache_flarum.conf"
check "Flarum gate: the cacheable key gains the extra 0" \
  grep -qx '    "1:0:0:0:" 1;' "$fl/http.d/fastcgi_cache_flarum.conf"
check "Flarum gate: background cache update is added after the lock" \
  bash -c 'grep -A1 "fastcgi_cache_lock      on;" "$1" | grep -qx "fastcgi_cache_background_update on;"' _ "$fl/h5bp/php_flarum.conf"
fl_sum=$(cat "$fl/h5bp/php_flarum.conf" "$fl/http.d/fastcgi_cache_flarum.conf" | cksum)
tune_flarum_cache_gate "$fl"
check "Flarum gate: a second pass changes nothing" \
  test "$fl_sum" = "$(cat "$fl/h5bp/php_flarum.conf" "$fl/http.d/fastcgi_cache_flarum.conf" | cksum)"
printf 'map "$x" $flarum_guest_cacheable {\n    default 0;\n}\n' > "$fl/http.d/fastcgi_cache_flarum.conf"
printf 'if ($flarum_guest_cacheable$req_encoded_path) { return 418; }\n' > "$fl/h5bp/php_flarum.conf"
tune_flarum_cache_gate "$fl"
check "Flarum gate: an operator-edited map leaves the include untouched" \
  grep -qF 'if ($flarum_guest_cacheable$req_encoded_path)' "$fl/h5bp/php_flarum.conf"
check_tree "Flarum gate: the shipped tree has no joined-variable if" \
  bash -c '! grep -rqF "\$flarum_guest_cacheable\$req_encoded_path" "$1/h5bp" "$1/http.d"' _ "$NGINX_TREE"

# Guest-cache encoding (1.21.59).  With Vary honoured, nginx kept one entry
# per exact Accept-Encoding string (three for one XenForo thread: Chrome,
# Safari, Cloudflare).  Every encoding-keyed cache now ignores Vary, which is
# safe only because the application is given exactly the key's encoding.
ae_map() { # the value $guest_cache_ae gives for a $guest_cache_enc value
  awk -v want="$2" '/^map \$guest_cache_enc \$guest_cache_ae/ {f=1; next} f && /^}/ {exit}
    f && $1 == want { sub(/;$/, "", $2); print $2 }' "$1/http.d/fastcgi_cache.conf"
}
check_tree "guest cache: the application is given exactly gzip for a gzip key" \
  test "$(ae_map "$NGINX_TREE" gzip)" = gzip
check_tree "guest cache: the application is given nothing for a plain key" \
  test "$(ae_map "$NGINX_TREE" default)" = '""'
# Every FastCGI location that stores pages under an encoding key passes the
# key's encoding to PHP and ignores Vary (WordPress: the param sits in the PHP
# handler, the ignore in the server-level cache include).
cache_ae_ok() {
  local t=$1 f
  for f in php_xf.conf php_xf_proxy.conf php_chev_cache.conf php_flarum.conf; do
    grep -qE '^fastcgi_param HTTP_ACCEPT_ENCODING \$guest_cache_ae;' "$t/h5bp/$f" || { echo "no AE param: $f"; return 1; }
    grep -qE '^fastcgi_ignore_headers .*\bVary;' "$t/h5bp/$f" || { echo "Vary honoured: $f"; return 1; }
  done
  grep -qE '^fastcgi_param HTTP_ACCEPT_ENCODING \$guest_cache_ae;' "$t/h5bp/php_wp_handler.conf" || return 1
  grep -qE '^fastcgi_ignore_headers Vary;' "$t/h5bp/wordpress_cache.conf" || return 1
  # The param must sit after the snippet that sets the defaults, in the
  # same location (a server-level fastcgi_param would be dropped).
  ! grep -qE '^fastcgi_param HTTP_ACCEPT_ENCODING' "$t/h5bp/wordpress_cache.conf"
}
check_tree "guest cache: every encoding-keyed FastCGI cache passes the key's encoding and ignores Vary" cache_ae_ok "$NGINX_TREE"
check_tree "guest cache: no other encoding-keyed cache honours Vary" \
  bash -c 'for f in $(grep -lE "_cache_key .*\\\$guest_cache_enc" "$1"/h5bp/*.conf); do grep -qE "^(fastcgi|proxy)_ignore_headers .*\bVary;" "$f" || { [[ ${f##*/} == wordpress_cache.conf ]] && grep -q "^fastcgi_ignore_headers Vary;" "$f"; } || { echo "$f"; exit 1; }; done' _ "$NGINX_TREE"
check_tree "XenForo proxy cache: guests get the key's encoding, members keep their header" \
  bash -c 'grep -qE "^proxy_set_header Accept-Encoding +\\\$xf_proxy_ae;" "$1/h5bp/xf_proxy_pass.conf" && awk "/^map .*\\\$xf_proxy_ae/{f=1} f" "$1/http.d/fastcgi_cache.conf" | grep -qE "^ *default +\\\$http_accept_encoding;"' _ "$NGINX_TREE"
# 1.21.63: XenForo gzipped every uncached page at level 9 inside the PHP
# worker (12 % of PHP-FPM CPU on a member thread); the uncached handler now
# withholds Accept-Encoding so nginx compresses, on a new install too (the
# src/config.php block is only written by --optimize).  The param must sit
# after the fastcgi snippet, in the handler itself, and the guest cache
# location must keep passing the key's encoding.
xf_handler_ae_ok() {
  local f=$1/h5bp/php_xf_handler.conf
  awk '/^include snippets\/fastcgi-php-noinfo\.conf;/ { s = NR } /^fastcgi_param HTTP_ACCEPT_ENCODING "";$/ { p = NR } END { exit !(s && p > s) }' "$f" \
    && grep -qE '^fastcgi_param HTTP_ACCEPT_ENCODING \$guest_cache_ae;' "$1/h5bp/php_xf.conf"
}
check_tree "XenForo uncached handler: PHP gets no Accept-Encoding, nginx compresses" xf_handler_ae_ok "$NGINX_TREE"
# Ignoring Vary drops every header it names: a response that varies on
# anything but Accept-Encoding (a mobile plugin's User-Agent) must not be
# stored at all, so every guest cache lists $guest_cache_vary_other.
check_tree "guest cache: every encoding-keyed cache refuses to store a response that varies on more than Accept-Encoding" \
  bash -c 'for f in $(grep -lE "_cache_key .*\\\$guest_cache_enc" "$1"/h5bp/*.conf); do grep -qE "^(fastcgi|proxy)_no_cache .*\\\$guest_cache_vary_other( |;)" "$f" || { echo "$f"; exit 1; }; done' _ "$NGINX_TREE"
vary_map() { # the map value for an upstream Vary value
  local v=$1 re
  awk '/^map \$upstream_http_vary \$guest_cache_vary_other/ {f=1; next} f && /^}/ {exit} f' "$NGINX_TREE/http.d/fastcgi_cache.conf" > "$TMP/vary-map.txt"
  if grep -qF "\"$v\" " "$TMP/vary-map.txt"; then awk -v v="\"$v\"" '$1 == v { sub(/;$/, "", $2); print $2 }' "$TMP/vary-map.txt"; return; fi
  while read -r re; do
    perl -e 'exit(($ARGV[1] =~ /$ARGV[0]/i) ? 0 : 1)' "$re" "$v" && { echo 0; return; }
  done < <(sed -n 's/^ *"~\*\(.*\)" *0;$/\1/p' "$TMP/vary-map.txt")
  awk '$1 == "default" { sub(/;$/, "", $2); print $2 }' "$TMP/vary-map.txt"
}
check_tree "Vary guard: Accept-Encoding alone may be stored" test "$(vary_map 'Accept-Encoding')" = 0
check_tree "Vary guard: no Vary may be stored" test "$(vary_map '')" = 0
check_tree "Vary guard: User-Agent is never stored" test "$(vary_map 'User-Agent')" = 1
check_tree "Vary guard: Accept-Encoding plus Cookie is never stored" test "$(vary_map 'Accept-Encoding, Cookie')" = 1
# Storage-time check: a body whose Content-Encoding does not match the key is
# never stored, whichever PHP location rendered it (a WordPress subdirectory
# served by h5bp/php.conf passes the raw header).
check_tree "guest cache: every encoding-keyed cache refuses a body that does not match its key" \
  bash -c 'for f in $(grep -lE "_cache_key .*\\\$guest_cache_enc" "$1"/h5bp/*.conf); do grep -qE "^(fastcgi|proxy)_no_cache .*\\\$guest_cache_enc_mismatch( |;)" "$f" || { echo "$f"; exit 1; }; done' _ "$NGINX_TREE"
mm_map() { awk -v k="\"$1\"" '/^map "\$guest_cache_enc:\$upstream_http_content_encoding"/ {f=1; next} f && /^}/ {exit} f && ($1 == k || ($1 == "default" && d == "")) { if ($1 == "default") d = $2; else { sub(/;$/, "", $2); print $2; found = 1; exit } } END { if (!found) { sub(/;$/, "", d); print d } }' "$NGINX_TREE/http.d/fastcgi_cache.conf"; }
check_tree "mismatch guard: a plain body under the plain key is stored" test "$(mm_map ':')" = 0
check_tree "mismatch guard: a gzip body under the gzip key is stored" test "$(mm_map 'gzip:gzip')" = 0
check_tree "mismatch guard: a deflate body under the plain key is refused" test "$(mm_map ':deflate')" = 1
check_tree "mismatch guard: a gzip body under the plain key is refused" test "$(mm_map ':gzip')" = 1
unset -f ae_map cache_ae_ok vary_map mm_map
# The managed XenForo map (legacy includes) follows the same rule, and an
# injected cache block passes it to PHP.
# A managed map written by 1.21.58 (current otherwise, no $setup_cache_ae)
# is rewritten by the new trigger alone.
printf '%s\n' 'map $http_cookie $setup_xf_guest_bypass {' '    default 0;' '    "~*[._ \[](?:session(?:[._ \[]admin)?|user|tfa[._ \[]trust)=" 1;' '}' \
  'map $http_accept_encoding $setup_cache_enc {' '    default "";' '    "~*(?:^|,)\s*gzip\s*(?:,|$)" gzip;' '}' \
  'map $cookie_xf_language_id $setup_xf_key_language {' '    default "";' '}' > "$TMP/xfguest/http.d/zz-setup-fastcgi-cache-map.conf"
ensure_xf_cookie_bypass_map "$TMP/xfguest" >/dev/null 2>&1
check "a 1.21.58 managed map gains \$setup_cache_ae" \
  grep -qE '^map \$setup_cache_enc \$setup_cache_ae' "$TMP/xfguest/http.d/zz-setup-fastcgi-cache-map.conf"
check "managed XenForo map gives PHP exactly the key's encoding" \
  bash -c 'awk "/^map \\\$setup_cache_enc \\\$setup_cache_ae/{f=1} f" "$1" | grep -qE "^ +gzip +gzip;"' _ "$TMP/xfguest/http.d/zz-setup-fastcgi-cache-map.conf"

# Catch-all 443: unknown/missing SNI is refused before a certificate is sent.
tl="$TMP/tls-tree"
mkdir -p "$tl/conf.d"
cat > "$tl/conf.d/1.https.default.conf" <<'EOF'
server {
  listen      443 ssl default_server deferred backlog=16383 reuseport fastopen=256;
  server_name _;
  include h5bp/default_ssl.conf;
  return 444;
}
EOF
tune_default_tls_reject "$tl"
check "default TLS server: reject handshake inserted before the cert include" \
  bash -c 'grep -B1 "include h5bp/default_ssl.conf;" "$1" | grep -qx "  ssl_reject_handshake on;"' _ "$tl/conf.d/1.https.default.conf"
tl_sum=$(cksum < "$tl/conf.d/1.https.default.conf")
tune_default_tls_reject "$tl"
check "default TLS server: a second pass changes nothing" test "$tl_sum" = "$(cksum < "$tl/conf.d/1.https.default.conf")"
check_tree "default TLS server: the shipped tree already rejects" \
  grep -qx '  ssl_reject_handshake on;' "$NGINX_TREE/conf.d/1.https.default.conf"

# A reverse proxy outside Cloudflare that connects without the site's SNI
# had every handshake refused (site-d.example 502 behind 203.0.113.23).
mkdir -p "$tl/http.d"
printf 'set_real_ip_from 173.245.48.0/20;\nset_real_ip_from 2400:cb00::/32;\nreal_ip_header CF-Connecting-IP;\n' \
  > "$tl/http.d/cloudflare.conf"
printf 'server {\n  server_name cf.example;\n  set_real_ip_from 173.245.48.10;\n  set_real_ip_from 2400:cb00::1;\n  set_real_ip_from unix:;\n  # set_real_ip_from 9.9.9.9;\n}\n' \
  > "$tl/conf.d/cf.example.conf"
frag_high_first() {
  local fam=$1 hi lo
  hi=$(grep -nE "^net\.${fam}_high_thresh" "$ROOT/configs/system/sysctl.conf" | cut -d: -f1)
  lo=$(grep -nE "^net\.${fam}_low_thresh" "$ROOT/configs/system/sysctl.conf" | cut -d: -f1)
  [[ -n $hi && -n $lo ]] && (( hi < lo ))
}
check "sysctl template: IPv4 fragment high mark precedes the low mark (boot raises them)" \
  frag_high_first ipv4.ipfrag
check "sysctl template: IPv6 fragment high mark precedes the low mark (boot raises them)" \
  frag_high_first ipv6.ip6frag
check "TLS reject guard: Cloudflare sources, unix: and comments are not proxies" \
  test -z "$(tls_reject_front_proxies "$tl")"
tl_sum=$(cksum < "$tl/conf.d/1.https.default.conf")
tune_default_tls_reject "$tl"
check "TLS reject guard: a Cloudflare-only host keeps the rejection" \
  test "$tl_sum" = "$(cksum < "$tl/conf.d/1.https.default.conf")"
printf 'server {\n  server_name site-d.example;\n  set_real_ip_from 203.0.113.23;\n  real_ip_header X-Forwarded-For;\n}\n' \
  > "$tl/conf.d/site-d.example.conf"
check "TLS reject guard: a vhost trusting a non-Cloudflare proxy is found" \
  test "$(tls_reject_front_proxies "$tl")" = "site-d.example.conf:203.0.113.23"
TUNE_CHANGES=(); TUNE_DIRTY=0
tune_default_tls_reject "$tl"
check "TLS reject guard: behind such a proxy the rejection is commented out" \
  bash -c '! grep -qE "^[[:space:]]*ssl_reject_handshake[[:space:]]+on" "$1" && grep -qF "# ssl_reject_handshake on;  # setup.sh: off" "$1"' _ "$tl/conf.d/1.https.default.conf"
check "TLS reject guard: the report names the proxy and the override" \
  bash -c 'printf "%s\n" "${@}" | grep -q "203.0.113.23.*SSL_REJECT_UNKNOWN_SNI=1"' _ "${TUNE_CHANGES[@]}"
tl_sum=$(cksum < "$tl/conf.d/1.https.default.conf")
TUNE_DIRTY=0
tune_default_tls_reject "$tl"
check "TLS reject guard: a second pass changes nothing and is not dirty" \
  bash -c '[[ $1 == "$2" && $3 == 0 ]]' _ "$tl_sum" "$(cksum < "$tl/conf.d/1.https.default.conf")" "$TUNE_DIRTY"
SSL_REJECT_UNKNOWN_SNI=1 tune_default_tls_reject "$tl"
check "TLS reject guard: SSL_REJECT_UNKNOWN_SNI=1 restores the directive" \
  grep -qx '  ssl_reject_handshake on;' "$tl/conf.d/1.https.default.conf"
rm -f "$tl/conf.d/site-d.example.conf"
SSL_REJECT_UNKNOWN_SNI=0 tune_default_tls_reject "$tl"
check "TLS reject guard: SSL_REJECT_UNKNOWN_SNI=0 turns it off without a proxy" \
  grep -qF "# ssl_reject_handshake on;  # setup.sh: off" "$tl/conf.d/1.https.default.conf"
tune_default_tls_reject "$tl"
check "TLS reject guard: back on automatically once the proxy is gone" \
  grep -qx '  ssl_reject_handshake on;' "$tl/conf.d/1.https.default.conf"
rm -f "$tl/http.d/cloudflare.conf"
printf 'server {\n  set_real_ip_from 173.245.48.10;\n}\n' > "$tl/conf.d/cf.example.conf"
check "TLS reject guard: without the ranges file every source counts (fail safe)" \
  test -n "$(tls_reject_front_proxies "$tl")"
# Every other way a vhost names the proxy in front (review of 1.21.52).
tp="$TMP/tls-proxy-forms"
mkdir -p "$tp/conf.d" "$tp/http.d" "$tp/snippets" "$tp/custom.d"
printf 'set_real_ip_from 173.245.48.0/20;\nset_real_ip_from 2400:cb00::/32;\n' > "$tp/http.d/cloudflare.conf"
tls_proxies_for() { printf '%s\n' "$1" > "$tp/conf.d/site.conf"; tls_reject_front_proxies "$tp" | sort -u | paste -sd' ' -; }
check "TLS reject guard: allow ADDR (origin locked to the proxy) counts" \
  test "$(tls_proxies_for 'server { allow 203.0.113.23; deny all; }')" = "site.conf:203.0.113.23"
check "TLS reject guard: the Pingvin-style realip 444 gate counts" \
  test "$(tls_proxies_for 'server { if ($realip_remote_addr != "203.0.113.23") { return 444; } }')" = "site.conf:203.0.113.23"
check "TLS reject guard: set_real_ip_from after another directive on one line counts" \
  test "$(tls_proxies_for 'server { real_ip_header X-Forwarded-For; set_real_ip_from 10.0.0.5; }')" = "site.conf:10.0.0.5"
printf 'set_real_ip_from 198.51.100.7;\n' > "$tp/snippets/front-proxy.conf"
check "TLS reject guard: set_real_ip_from in an included snippet counts" \
  test "$(tls_proxies_for 'server { include snippets/front-*.conf; }')" = "front-proxy.conf:198.51.100.7"
rm -f "$tp/snippets/front-proxy.conf"
printf '"203.0.113.9:https" on;\n' > "$tp/custom.d/https_trusted_peers.map"
check "TLS reject guard: a trusted HTTPS peer in custom.d counts" \
  test "$(tls_proxies_for 'map "$realip_remote_addr:$http_x_forwarded_proto" $app_https { default ""; include custom.d/https_trusted_peers[.]map; }')" = "https_trusted_peers.map:203.0.113.9"
rm -f "$tp/custom.d/https_trusted_peers.map"
check "TLS reject guard: the shipped https_map key is not an address comparison" \
  test -z "$(tls_proxies_for 'map "$realip_remote_addr:$http_x_forwarded_proto" $app_https { default ""; }')"
printf 'geo $limit_req_whitelist {\n  default 0;\n  127.0.0.1 1;\n  203.0.113.23 1; # setup.sh exempt\n}\n' > "$tp/http.d/limit_req.conf"
check "TLS reject guard: a pre-1.21.71 rate-limit exemption counts, loopback does not" \
  test "$(tls_proxies_for 'server { }')" = "limit_req.conf:203.0.113.23"
rm -f "$tp/http.d/limit_req.conf"
check "TLS reject guard: loopback and allow all are not proxies" \
  test -z "$(tls_proxies_for 'server { allow 127.0.0.1; allow ::1; set_real_ip_from 127.0.0.1; allow all; }')"
check "TLS reject guard: a CIDR wider than the Cloudflare range it starts in counts" \
  test "$(tls_proxies_for 'server { set_real_ip_from 173.245.48.0/16; }')" = "site.conf:173.245.48.0/16"
check "TLS reject guard: a CIDR inside a Cloudflare range does not count" \
  test -z "$(tls_proxies_for 'server { set_real_ip_from 173.245.49.0/24; set_real_ip_from 2400:cb00:1::/48; }')"
# The sync re-copies the shipped (uncommented) catch-all before every run:
# the guard must land on the same file each time.
tlr="$TMP/tls-resync"
mkdir -p "$tlr/conf.d" "$tlr/http.d"
printf 'server {\n  listen 443 ssl default_server;\n  server_name _;\n  ssl_reject_handshake on;\n  include h5bp/default_ssl.conf;\n  return 444;\n}\n' > "$tlr/shipped.conf"
printf 'server { set_real_ip_from 203.0.113.23; }\n' > "$tlr/conf.d/site.conf"
cp "$tlr/shipped.conf" "$tlr/conf.d/1.https.default.conf"; tune_default_tls_reject "$tlr"
tl_sum=$(cksum < "$tlr/conf.d/1.https.default.conf")
cp "$tlr/shipped.conf" "$tlr/conf.d/1.https.default.conf"; tune_default_tls_reject "$tlr"
check "TLS reject guard: a re-synced catch-all ends identical to the first run" \
  test "$tl_sum" = "$(cksum < "$tlr/conf.d/1.https.default.conf")"
printf 'server {\n  listen 443 ssl default_server;\n  ssl_reject_handshake on;\n  return 403;\n}\n' > "$tlr/conf.d/1.https.default.conf"
SSL_REJECT_UNKNOWN_SNI=0 tune_default_tls_reject "$tlr"
check "TLS reject guard: an operator-edited catch-all is still switched off" \
  grep -qF "# ssl_reject_handshake on;  # setup.sh: off" "$tlr/conf.d/1.https.default.conf"
check_tree "TLS reject guard: the shipped tree names no front proxy (every plain host keeps the rejection)" \
  bash -c 'test -z "$1"' _ "$(tls_reject_front_proxies "$NGINX_TREE")"
check "SSL_REJECT_UNKNOWN_SNI survives a profile reset" \
  grep -qE '^  XF_MEMBER_GZIP .*SSL_REJECT_UNKNOWN_SNI' "$ROOT/lib/overrides.sh"

# --purge others leaves units that were enabled before setup.sh touched them.
unit_state_dir=$STATE_DIR
mkdir -p "$unit_state_dir"
rm -f "$unit_state_dir"/preenabled-unit-* "$unit_state_dir"/unit-state-recorded-*
(
  ensure_state() { :; }
  systemctl() { [[ $1 == is-enabled && $3 == sysstat-collect.timer ]]; }
  unit_record_preenabled sysstat-collect.timer smartd
  # a later run (after setup.sh enabled smartd) must not rewrite the record
  systemctl() { [[ $1 == is-enabled ]]; }
  unit_record_preenabled smartd
)
check "a unit enabled before setup.sh is recorded as the operator's" \
  test -f "$unit_state_dir/preenabled-unit-sysstat-collect.timer"
check "a unit setup.sh enabled is not recorded as pre-enabled on a re-run" \
  test ! -f "$unit_state_dir/preenabled-unit-smartd"
check "purge_others skips pre-enabled units" \
  bash -c 'sed -n "/^purge_others()/,/^}/p" "$1" | grep -q "unit_preenabled"' _ "$ROOT/lib/purge.sh"

check "MariaDB AppArmor block allows the sysfs dev reads (NVMe paths too)" \
  bash -c 'sed -n "/^configure_mariadb_apparmor()/,/^}/p" "$1" | grep -qF "/sys/devices/**/dev r,"' _ "$ROOT/lib/services.sh"

aa_tmp=$(mktemp)
printf "%s\n" "# operator rule" "/srv/x r," "# BEGIN setup.sh who nameservice" "include <abstractions/nameservice-strict>" "# END setup.sh who nameservice" > "$aa_tmp"
check "apparmor_local_strip drops only the managed block" \
  test "$(apparmor_local_strip "$aa_tmp" "who nameservice")" = "$(printf "%s\n" "# operator rule" "/srv/x r,")"
rm -f "$aa_tmp"
check "who(1) AppArmor override is written by --basic and --optimize and removed by --purge basic" \
  bash -c 'sed -n "/^install_basic()/,/^}/p" "$1" | grep -q configure_who_apparmor \
    && sed -n "/^run_os_tuning()/,/^}/p" "$2" | grep -q configure_who_apparmor \
    && sed -n "/^purge_basic()/,/^}/p" "$3" | grep -qF "apparmor_local_clear who"' \
  _ "$ROOT/lib/os.sh" "$ROOT/lib/restart.sh" "$ROOT/lib/purge.sh"

check "IPv4 fragment reassembly never goes below the kernel default (4 MB)" \
  bash -c 'grep -qF "(( ipfrag_high < 4194304 )) && ipfrag_high=4194304" "$1" && grep -qE "^net\.ipv6\.ip6frag_high_thresh = 4194304$" "$2"' \
  _ "$ROOT/lib/os.sh" "$ROOT/configs/system/sysctl.conf"

# ---------------------------------------------------------------------------
# Memory plan books Elasticsearch direct memory and OPcache huge pages
# ---------------------------------------------------------------------------
mem_plan_reset() {
  php_primary_version() { printf '8.4'; }
  php_worker_allowance_mb() { printf '64'; }
  mariadb_data_size_mb() { printf '0'; }
  mariadb_current_pool_mb() { printf '0'; }
  mariadb_data_dir_size_mb() { printf '0'; }
  elasticsearch_data_size_mb() { printf '0'; }
  elasticsearch_data_dir_size_mb() { printf '0'; }
  elasticsearch_current_heap_mb() { printf '0'; }
  valkey_live_used_mb() { return 0; }
  valkey_current_maxmemory_mb() { printf '0'; }
  valkey_policy_evicts() { printf '1'; }
  valkey_active_conf() { :; }
  valkey_data_size_mb() { printf '0'; }
  hugepages_php_present() { return 1; }
  host_is_container() { return 1; }
  elasticsearch_operator_direct_mb() { :; }
  rm -f "$SETUP_STATE_DIR/explicit-options.conf"
  OPT_INSTALL_PLAN=0
}
plan_snapshot() {
  printf '%s ' "$OPT_PHP_CHILDREN" "$OPT_PHP_BUDGET_MB" "$OPT_MARIADB_BUDGET_MB" \
    "$OPT_VALKEY_BUDGET_MB" "$OPT_ES_BUDGET_MB" "$OPT_ES_DIRECT_MB" \
    "$OPT_ES_DIRECT_BOOKED_MB" "$OPT_HUGEPAGES_MB" "$OPT_MEM_OVERCOMMIT_MB"
}

# (a) Huge pages come off the services' share; on a roomy host nothing moves.
mem_plan_reset
mem_total_mb() { printf '131072'; }
effective_cpus() { printf '16'; }
OPT_DETECTED=(nginx php:8.4 mariadb valkey elastic)
plan_memory_budget
hp_off=$(printf '%s ' "$OPT_PHP_CHILDREN" "$OPT_MARIADB_BUDGET_MB" "$OPT_VALKEY_BUDGET_MB" "$OPT_ES_BUDGET_MB")
hugepages_php_present() { return 0; }
plan_memory_budget
check "a 128 GB PHP host books 592 MB of OPcache huge pages" test "$OPT_HUGEPAGES_MB" -eq 592
check "booking the huge pages leaves a roomy host's allocations unchanged" \
  test "$(printf '%s ' "$OPT_PHP_CHILDREN" "$OPT_MARIADB_BUDGET_MB" "$OPT_VALKEY_BUDGET_MB" "$OPT_ES_BUDGET_MB")" = "$hp_off"
check "the 512 MB heap books its 256 MB direct ceiling" \
  test "$OPT_ES_DIRECT_MB:$OPT_ES_DIRECT_BOOKED_MB" = 256:256
check "the summary names ES direct memory and huge pages" \
  bash -c '[[ $1 == *" ES-direct=256MB HugePages=592MB)" ]]' _ "$(memory_plan_summary)"
OPT_DETECTED=(nginx php:8.4 mariadb valkey)
hugepages_php_present() { return 1; }
plan_memory_budget
check "without ES or huge pages the summary keeps its old form" \
  bash -c '[[ $1 == *" Elasticsearch=0MB)" && $1 != *ES-direct* && $1 != *HugePages* ]]' _ "$(memory_plan_summary)"

# (b) Direct memory follows the heap that is written, or the operator value.
mem_plan_reset
mem_total_mb() { printf '65536'; }
OPT_DETECTED=(nginx php:8.4 mariadb valkey elastic)
elasticsearch_data_size_mb() { printf '4096'; }
plan_memory_budget
check "a 1 GB heap books a 512 MB direct ceiling" \
  test "$OPT_ES_BUDGET_MB:$OPT_ES_DIRECT_MB:$OPT_ES_DIRECT_BOOKED_MB" = 1024:512:512
elasticsearch_operator_direct_mb() { printf '1024'; }
plan_memory_budget
check "an operator MaxDirectMemorySize is booked verbatim" \
  test "$OPT_ES_DIRECT_MB:$OPT_ES_DIRECT_BOOKED_MB:$OPT_ES_DIRECT_OPERATOR" = 1024:1024:1
elasticsearch_operator_direct_mb() { :; }
mkdir -p "$SETUP_STATE_DIR"
printf 'elastic_mb=1000\n' > "$SETUP_STATE_DIR/explicit-options.conf"
plan_memory_budget
check "an explicit heap books half of the heap that is written" \
  test "$OPT_ES_DIRECT_MB" -eq $(( (OPT_ES_BUDGET_MB + 1) / 2 ))
rm -f "$SETUP_STATE_DIR/explicit-options.conf"
# A tight host with an explicit heap: heap + heap/2 must fit beside MariaDB,
# so MariaDB gets 3225 MB (it got 4096 when the direct share was not booked
# at all).  The reservation (fixed_sum) or the trim pass may take the share;
# either way the plan must fit.
mem_total_mb() { printf '8192'; }
effective_cpus() { printf '2'; }
OPT_DETECTED=(nginx php:8.4 mariadb elastic)
mariadb_data_size_mb() { printf '8000'; }
elasticsearch_data_size_mb() { printf '0'; }
printf 'elastic_mb=2048\n' > "$SETUP_STATE_DIR/explicit-options.conf"
plan_memory_budget
check "explicit 2 GB heap on 8 GB: 1 GB direct booked beside it" \
  test "$OPT_ES_BUDGET_MB:$OPT_ES_DIRECT_BOOKED_MB" = 2048:1024
check "explicit 2 GB heap on 8 GB: MariaDB leaves room for the direct share (3225)" \
  test "$OPT_MARIADB_BUDGET_MB" -eq 3225
check "explicit 2 GB heap on 8 GB: everything booked fits, no overcommit" \
  test "$OPT_MEM_OVERCOMMIT_MB" -eq 0
rm -f "$SETUP_STATE_DIR/explicit-options.conf"

# (c) Below 4 GB the direct ceiling first uses the OS headroom above 10%.
#     2 GB all-in-one with a 1 GB database: usable 1638, credit 206, so a
#     512 MB heap books 50 MB; MariaDB 692 (742 before, 486 without credit).
mem_plan_reset
mem_total_mb() { printf '2048'; }
effective_cpus() { printf '2'; }
OPT_DETECTED=(nginx php:8.4 mariadb valkey elastic)
mariadb_data_size_mb() { printf '1000'; }
plan_memory_budget
small_first=$(plan_snapshot)
check "2 GB host: the 512 MB heap books 50 of its 256 MB direct ceiling" \
  test "$OPT_ES_DIRECT_MB:$OPT_ES_DIRECT_BOOKED_MB" = 256:50
check "2 GB host: MariaDB gives up 50 MB to the booked direct memory (692)" \
  test "$OPT_MARIADB_BUDGET_MB" -eq 692
check "2 GB host: the plan still fits (no overcommit)" test "$OPT_MEM_OVERCOMMIT_MB" -eq 0
mariadb_current_pool_mb() { printf '692'; }
plan_memory_budget
check "2 GB host: the next --optimize writes the same plan" test "$(plan_snapshot)" = "$small_first"
mem_plan_reset
mem_total_mb() { printf '1536'; }
plan_memory_budget 2>/dev/null
check "1.5 GB all-in-one does not newly report an overcommit" test "$OPT_MEM_OVERCOMMIT_MB" -eq 0
# The install writes the 256 MB RAM-floor pool; the first --optimize sees an
# empty database (target 128) and keeps that pool.  The kept-pool trim must
# not go below the split's 256 MB floor, or 1-1.5 GB all-in-ones would drop
# to 231/128 MB and restart MariaDB right after the install.
for small in 1024 1536; do
  mem_plan_reset
  # shellcheck disable=SC2329  # stub called by plan_memory_budget
  mem_total_mb() { printf '%s' "$small"; }
  effective_cpus() { printf '2'; }
  OPT_DETECTED=(nginx php:8.4 mariadb valkey elastic)
  OPT_INSTALL_PLAN=1
  plan_memory_budget 2>/dev/null
  small_install=$(plan_snapshot)
  small_pool=$OPT_MARIADB_BUDGET_MB
  OPT_INSTALL_PLAN=0
  # shellcheck disable=SC2329  # stub called by plan_memory_budget
  mariadb_current_pool_mb() { printf '%s' "$small_pool"; }
  plan_memory_budget 2>/dev/null
  check "${small} MB all-in-one: install and --optimize write the same plan (pool ${small_pool} MB)" \
    test "$(plan_snapshot)" = "$small_install"
done
mem_plan_reset

# (d) 8 GB host where the booking changes values: PHP + MariaDB (4 GB of
#     data) + Elasticsearch (8 GB index), 592 MB of huge pages.  Before:
#     MariaDB 4096 + heap 2048, a true footprint of ~7.9 GB against 6.5 GB.
mem_plan_reset
mem_total_mb() { printf '8192'; }
effective_cpus() { printf '2'; }
hugepages_php_present() { return 0; }
OPT_DETECTED=(nginx php:8.4 mariadb elastic)
mariadb_data_size_mb() { printf '4000'; }
elasticsearch_data_size_mb() { printf '8000'; }
plan_memory_budget
mid_first=$(plan_snapshot)
check "8 GB host: MariaDB is scaled to 3294 MB (its 4200 MB data+5% target, trimmed to fit beside the 8 GB index; 3260 under the old half-RAM cap)" test "$OPT_MARIADB_BUDGET_MB" -eq 3294
check "8 GB host: the heap is 1536 MB with 768 MB direct" \
  test "$OPT_ES_BUDGET_MB:$OPT_ES_DIRECT_MB:$OPT_ES_DIRECT_BOOKED_MB" = 1536:768:768
check "8 GB host: huge pages booked, no overcommit" \
  test "$OPT_HUGEPAGES_MB:$OPT_MEM_OVERCOMMIT_MB" = 592:0
check "8 GB host: everything booked stays inside the 80% budget" \
  test $(( OPT_PHP_BUDGET_MB + OPT_MARIADB_BUDGET_MB + OPT_ES_BUDGET_MB + OPT_ES_DIRECT_BOOKED_MB + OPT_HUGEPAGES_MB )) -le $(( 8192 * 80 / 100 ))
mariadb_current_pool_mb() { printf '3260'; }
elasticsearch_current_heap_mb() { printf '1536'; }
plan_memory_budget
check "8 GB host: the next --optimize writes the same plan" test "$(plan_snapshot)" = "$mid_first"

# (e) A pool far above its data target is shrunk to the target and then
#     scaled with the others in one run (5000 -> 3294 since 1.22.22).
mariadb_current_pool_mb() { printf '5000'; }
elasticsearch_current_heap_mb() { printf '0'; }
plan_memory_budget
check "a 5000 MB pool settles at 3294 MB in one run" \
  test "$OPT_MARIADB_BUDGET_MB:$OPT_MARIADB_KEPT_MB" = 3294:0
elasticsearch_data_size_mb() { printf '0'; }
mariadb_current_pool_mb() { printf '5500'; }
plan_memory_budget
check "a 5500 MB pool for 4000 MB of data shrinks to data+5% (4200 MB; it fits the budget)" \
  test "$OPT_MARIADB_BUDGET_MB:$OPT_MARIADB_KEPT_MB" = 4200:0
mariadb_current_pool_mb() { printf '4300'; }
plan_memory_budget
check "a 4300 MB pool inside the keep band of 4200 MB is kept (no resize every run)" \
  test "$OPT_MARIADB_BUDGET_MB:$OPT_MARIADB_KEPT_MB" = 4300:4300
mariadb_data_size_mb() { printf '3000'; }
mariadb_current_pool_mb() { printf '3400'; }
plan_memory_budget
check "a 3400 MB pool inside the keep band (3150 + 157 + 128) is kept" \
  test "$OPT_MARIADB_BUDGET_MB:$OPT_MARIADB_KEPT_MB" = 3400:3400
plan_memory_budget
check "the kept pool is kept by the next run" \
  test "$OPT_MARIADB_BUDGET_MB:$OPT_MARIADB_KEPT_MB" = 3400:3400
mariadb_data_size_mb() { printf '4000'; }

# (f) Install/--optimize parity: the install plan sees PHP through ENABLED,
#     --optimize through /etc/php; both book the same pages and direct share.
mem_plan_reset
mem_total_mb() { printf '27812'; }
effective_cpus() { printf '16'; }
OPT_DETECTED=(nginx php:8.5 mariadb valkey elastic)
ENABLED[php]=1
hugepages_php_present() { (( ${ENABLED[php]:-0} == 1 )); }
OPT_INSTALL_PLAN=1
plan_memory_budget
install_view="$OPT_HUGEPAGES_MB $OPT_ES_DIRECT_MB $OPT_ES_BUDGET_MB $OPT_PHP_CHILDREN"
unset 'ENABLED[php]'
OPT_INSTALL_PLAN=0
hugepages_php_present() { return 0; }
plan_memory_budget
check "install and --optimize book the same huge pages, direct share, heap and pool" \
  test "$OPT_HUGEPAGES_MB $OPT_ES_DIRECT_MB $OPT_ES_BUDGET_MB $OPT_PHP_CHILDREN" = "$install_view"
check "the parity host books 592 MB of huge pages and 256 MB direct" \
  test "$OPT_HUGEPAGES_MB:$OPT_ES_DIRECT_MB" = 592:256
mem_plan_reset
OPT_DETECTED=()

# 1.22.58: memory plan edges.
# (a) Below the 4 GB class a PHP-FPM and Valkey left running are not tuned
#     but are reserved read-only (they booked nothing, so MariaDB was sized
#     into their memory).
mem_plan_reset
mem_total_mb() { printf '3000'; }
effective_cpus() { printf '2'; }
OPT_DETECTED=(nginx mariadb)
mariadb_data_size_mb() { printf '4000'; }
OPT_GATED_PHP=0 OPT_GATED_VALKEY=0
plan_memory_budget 2>/dev/null
gate_free_pool=$OPT_MARIADB_BUDGET_MB
php_fpm_rss_total_mb() { printf '400'; }
valkey_current_maxmemory_mb() { printf '256'; }
OPT_GATED_PHP=1 OPT_GATED_VALKEY=1
plan_memory_budget 2>/dev/null
check "under 3500 MB: a running untuned PHP-FPM is reserved as measured (400 MB)" \
  test "$OPT_GATED_PHP_MB" -eq 400
check "under 3500 MB: a running untuned Valkey keeps its live maxmemory booked (256 MB)" \
  test "$OPT_VALKEY_BUDGET_MB" -eq 256
check "under 3500 MB: MariaDB is planned outside the reserved PHP-FPM and Valkey memory" \
  test "$OPT_MARIADB_BUDGET_MB" -le $(( gate_free_pool - 400 ))
check "under 3500 MB: the summary names the untuned PHP-FPM reservation" \
  grep -qF 'PHP-FPM(untuned)=400MB' <<<"$(memory_plan_summary)"
OPT_GATED_PHP=0 OPT_GATED_VALKEY=0
# (b) The 512 MB heap grid never lifts an automatic heap past 25% of RAM.
mem_plan_reset
mem_total_mb() { printf '3900'; }
effective_cpus() { printf '2'; }
OPT_DETECTED=(nginx elastic)
elasticsearch_data_size_mb() { printf '4096'; }
plan_memory_budget 2>/dev/null
check "3.9 GB host, 4 GB index: the Elasticsearch heap rounds down to 512 MB (cap 975)" \
  test "$OPT_ES_BUDGET_MB" -eq 512
mem_total_mb() { printf '65536'; }
elasticsearch_data_size_mb() { printf '20000'; }
plan_memory_budget 2>/dev/null
check "64 GB host, 20 GB index: the heap is a quarter of the store on the grid (5120)" \
  test "$OPT_ES_BUDGET_MB" -eq 5120
# (c) At most 512 PHP workers, on every path.
check "PHP workers: 384 threads at 1.5 per thread are held at 512" \
  test "$(php_children_from_tenths 384 15)" -eq 512
check "PHP workers: 256 threads at 2 per thread are held at 512" \
  test "$(php_children_from_tenths 256 20)" -eq 512
check "PHP workers: 128 threads at 1.5 per thread stay 192" \
  test "$(php_children_from_tenths 128 15)" -eq 192
mem_plan_reset
mem_total_mb() { printf '1048576'; }
effective_cpus() { printf '384'; }
OPT_DETECTED=(nginx php:8.5 mariadb)
plan_memory_budget 2>/dev/null
check "384-thread, 1 TB host: the planned pool is at most 512 workers" \
  test "$OPT_PHP_CHILDREN" -le 512
# (d) A recorded --mariadb size= above the 80% budget is held to it.
mem_plan_reset
mem_total_mb() { printf '8192'; }
effective_cpus() { printf '4'; }
OPT_DETECTED=(nginx mariadb)
printf 'mariadb_size_mb=65536\n' > "$SETUP_STATE_DIR/explicit-options.conf"
plan_memory_budget 2>/dev/null
check "a recorded size=64g on an 8 GB host is planned within the 6553 MB budget" \
  test "$OPT_MARIADB_BUDGET_MB" -le 6553
rm -f "$SETUP_STATE_DIR/explicit-options.conf"
check "--mariadb size= above 80% of RAM is clamped at validation" \
  grep -qF 'is above 80% of this host'"'"'s RAM; using ${maria_cap_mb}m' "$ROOT/lib/validate.sh"
# (e) The post-import re-plan books the full-text cache of the search table
#     optimize_mariadb is about to move to InnoDB.
check "post-import re-plan predicts the InnoDB full-text cache (MARIADB_FTS_PREDICT=1)" \
  bash -c 'b=$(sed -n "/^reoptimize_mariadb_after_import()/,/^}/p" "$1"); p=$(grep -n "MARIADB_FTS_PREDICT=1" <<<"$b" | cut -d: -f1); m=$(grep -n "^  plan_memory_budget" <<<"$b" | cut -d: -f1); [[ -n $p && -n $m ]] && (( p < m ))' _ "$ROOT/lib/services.sh"
mem_plan_reset
OPT_DETECTED=()


# ---------------------------------------------------------------------------
# CPU mitigations switch (GRUB drop-in)
# ---------------------------------------------------------------------------
check "the mitigations drop-in keeps the provider's kernel options" \
  bash -c 'GRUB_CMDLINE_LINUX_DEFAULT="quiet splash"; eval "$(grep "^GRUB_CMDLINE_LINUX_DEFAULT=" <<<"$1")"; [[ $GRUB_CMDLINE_LINUX_DEFAULT == "quiet splash mitigations=off" ]]' \
  _ "$(cpu_mitigations_dropin_text)"
check "the mitigations drop-in works on an empty default line" \
  bash -c 'GRUB_CMDLINE_LINUX_DEFAULT=""; eval "$(grep "^GRUB_CMDLINE_LINUX_DEFAULT=" <<<"$1")"; [[ $GRUB_CMDLINE_LINUX_DEFAULT == "mitigations=off" ]]' \
  _ "$(cpu_mitigations_dropin_text)"
mit_run() { # want -> "<file present 0/1> <update-grub calls>"
  (
    CPU_MITIGATIONS_DROPIN=$TMP/mit/grub.d/zz-setup-mitigations.cfg
    CPU_MITIGATIONS=$1
    SETUP_TUNING_FILE=$TMP/mit/setup-tuning
    host_is_container() { return 1; }
    harden_note() { printf 'NOTE %s\n' "$*" >> "$TMP/mit/report"; }
    info() { printf 'INFO %s\n' "$*" >> "$TMP/mit/report"; }
    CPU_MITIGATIONS_GRUBCFG=$TMP/mit/grub.cfg
    # A fake update-grub: count the calls and write the boot menu the drop-in
    # would produce (MIT_GRUB_FAIL=1 simulates a failing regeneration,
    # MIT_OVERRIDE=1 a provider drop-in that erases the option).
    update-grub() {
      printf x >> "$TMP/mit/calls"
      [[ ${MIT_GRUB_FAIL:-0} == 1 ]] && return 1
      if [[ -f $CPU_MITIGATIONS_DROPIN && ${MIT_OVERRIDE:-0} != 1 ]]; then
        echo "	linux /vmlinuz root=x ro mitigations=off" > "$CPU_MITIGATIONS_GRUBCFG"
      else
        echo "	linux /vmlinuz root=x ro" > "$CPU_MITIGATIONS_GRUBCFG"
      fi
    }
    harden_warn() { printf 'WARN %s\n' "$*" >> "$TMP/mit/report"; }
    [[ -f /etc/default/grub ]] || exit 3
    configure_cpu_mitigations >/dev/null 2>&1
    printf '%s %s' "$([[ -f $CPU_MITIGATIONS_DROPIN ]] && echo 1 || echo 0)" "$(wc -c < "$TMP/mit/calls")"
  )
}
if [[ -f /etc/default/grub ]]; then
  mkdir -p "$TMP/mit"; : > "$TMP/mit/calls"
  # 1.22.5: mitigations=off is the default; an unset choice applies it.
  check "an unset choice writes the default mitigations=off drop-in and runs update-grub once" test "$(mit_run '')" = "1 1"
  check "mitigations=off then changes nothing (no update-grub)" test "$(mit_run off)" = "1 1"
  # The drop-in is present but the boot menu lacks mitigations=off (an earlier
  # update-grub failed): the next run regenerates it.
  mit_run off >/dev/null; echo "	linux /vmlinuz root=x ro" > "$TMP/mit/grub.cfg"
  : > "$TMP/mit/calls"
  check "a boot menu without mitigations=off is regenerated on the next run" test "$(mit_run off)" = "1 1"
  rm -f "$TMP/mit/grub.d/zz-setup-mitigations.cfg"; : > "$TMP/mit/calls"
  check "a failing update-grub never fails the run" test "$(MIT_GRUB_FAIL=1 mit_run off)" = "1 1"
  # A provider drop-in sorted after ours erases the option: the run warns
  # and names it instead of reporting "off at the next reboot" (Hetzner).
  printf 'GRUB_CMDLINE_LINUX_DEFAULT="consoleblank=0"\n' > "$TMP/mit/grub.d/zzz-provider.cfg"
  # The menu update-grub generated with that provider file lacks the option.
  echo "	linux /vmlinuz root=x ro consoleblank=0" > "$TMP/mit/grub.cfg"
  : > "$TMP/mit/report"
  MIT_OVERRIDE=1 mit_run off >/dev/null
  check "an overridden boot menu is reported, naming the overriding drop-in" \
    grep -q "^WARN .*no mitigations=off.*zzz-provider.cfg" "$TMP/mit/report"
  check "an overridden boot menu is never reported as 'off at the next reboot'" \
    not grep -q "at the next reboot" "$TMP/mit/report"
  rm -f "$TMP/mit/grub.d/zzz-provider.cfg"
fi
# Drop-in order is what grub-mkconfig's glob gives: ours must come after the
# provider names seen on live hosts, in the C and the UTF-8 collation.
mit_sorts_last() {
  local loc first
  for loc in C C.UTF-8 en_US.UTF-8; do
    first=$(printf '%s\n' zz-setup-mitigations.cfg hetzner.cfg init-select.cfg 50-cloudimg-settings.cfg 99-setup-mitigations.cfg \
            | LC_ALL=$loc sort 2>/dev/null | tail -n 1)
    [[ $first == zz-setup-mitigations.cfg ]] || return 1
  done
}
check "the mitigations drop-in sorts after hetzner.cfg, init-select.cfg and 50-cloudimg-settings.cfg" mit_sorts_last
check "the drop-in path is zz-setup-mitigations.cfg" test "${CPU_MITIGATIONS_DROPIN##*/}" = zz-setup-mitigations.cfg
mo=$TMP/mit-over/grub.d; mkdir -p "$mo"
printf 'GRUB_CMDLINE_LINUX_DEFAULT="consoleblank=0"\n' > "$mo/hetzner.cfg"
printf 'GRUB_CMDLINE_LINUX_DEFAULT="${GRUB_CMDLINE_LINUX_DEFAULT} quiet"\n' > "$mo/zzz-extends.cfg"
printf 'GRUB_CMDLINE_LINUX_DEFAULT="nosplash"\n' > "$mo/zzzz-assigns.cfg"
check "overrider scan: only plain assignments sorted after ours are listed" \
  test "$(CPU_MITIGATIONS_DROPIN=$mo/zz-setup-mitigations.cfg cpu_mitigations_overriders)" = "$mo/zzzz-assigns.cfg"
check "XF_MEMBER_GZIP survives the --optimize pin reset" \
  bash -c 'printf "%s\n" "${@}" | grep -qx XF_MEMBER_GZIP' _ "${RESET_KEEP_PINS[@]}"
check "--purge basic removes the mitigations drop-in" \
  bash -c 'sed -n "/^purge_basic()/,/^}/p" "$1" | grep -qF "CPU_MITIGATIONS_DROPIN"' _ "$ROOT/lib/purge.sh"
check "--basic and --optimize both apply the mitigations choice" \
  bash -c 'sed -n "/^install_basic()/,/^}/p" "$1" | grep -q configure_cpu_mitigations && sed -n "/^run_os_tuning()/,/^}/p" "$2" | grep -q configure_cpu_mitigations' \
  _ "$ROOT/lib/os.sh" "$ROOT/lib/restart.sh"

# ---------------------------------------------------------------------------
# XenForo gzip handover (src/config.php managed block)
# ---------------------------------------------------------------------------
if command -v php >/dev/null 2>&1; then
  xfg=$TMP/xfgzip/src; mkdir -p "$xfg"; : > "$xfg/XF.php"
  printf '%s\n' '<?php' "\$config['db']['host'] = 'localhost';" "\$config['enableGzip'] = true;" > "$xfg/config.php"
  cp "$xfg/config.php" "$TMP/xfgzip/orig.php"
  xfg_run() { # mode -> md5 of config.php
    (
      XF_MEMBER_GZIP=$1 XF_MEMBER_GZIP_PERSIST=0
      app_find_xenforo_configs() { printf '%s\n' "$xfg/config.php"; }
      harden_note() { :; }
      harden_warn() { printf 'WARN %s\n' "$*" >&2; }
      tune_xenforo_gzip
    ) 2>/dev/null
    md5sum < "$xfg/config.php" | cut -d' ' -f1
  }
  first=$(xfg_run nginx)
  check "XenForo gzip: the managed block is appended and the operator's line commented out" \
    bash -c 'tail -n1 "$1" | grep -qF "// END setup.sh enableGzip" && grep -qF "$2" "$1" && grep -qxF "$3" "$1"' \
    _ "$xfg/config.php" "\$config['enableGzip'] = !isset(\$_COOKIE[" "${XF_GZIP_SUPERSEDED}\$config['enableGzip'] = true;"
  check "XenForo gzip: the result parses" php -l "$xfg/config.php"
  check "XenForo gzip: a second run changes nothing" test "$(xfg_run nginx)" = "$first"
  check "XenForo gzip: a guest renders with XenForo gzip on" \
    test "$(php -r '$config=[]; include $argv[1]; echo $config["enableGzip"] ? 1 : 0;' "$xfg/config.php")" = 1
  check "XenForo gzip: a session cookie turns XenForo gzip off" \
    test "$(php -r '$_COOKIE=["xf_session"=>"x"]; $config=[]; include $argv[1]; echo $config["enableGzip"] ? 1 : 0;' "$xfg/config.php")" = 0
  check "XenForo gzip: a custom cookie prefix is honoured" \
    test "$(php -r '$_COOKIE=["forum_session"=>"x"]; $config=["cookie"=>["prefix"=>"forum_"]]; include $argv[1]; echo $config["enableGzip"] ? 1 : 0;' "$xfg/config.php")" = 0
  xfg_run xenforo >/dev/null
  check "XenForo gzip: XF_MEMBER_GZIP=xenforo restores the file byte for byte" \
    cmp -s "$xfg/config.php" "$TMP/xfgzip/orig.php"
  # Older installs: `$config['enableGzip'] = false;` (often with a comment,
  # sometimes indented).  A line holding a second statement is left alone.
  printf '%s\n' '<?php' "\$config['enableGzip'] = false; // off for the CDN" \
    "  \$config [ \"enableGzip\" ]=0;" "\$config['debug'] = false; \$config['enableGzip'] = false;" > "$xfg/config.php"
  cp "$xfg/config.php" "$TMP/xfgzip/old.php"
  xfg_run nginx >/dev/null
  check "XenForo gzip: an old enableGzip = false line is commented out" \
    grep -qxF "${XF_GZIP_SUPERSEDED}\$config['enableGzip'] = false; // off for the CDN" "$xfg/config.php"
  check "XenForo gzip: an indented, double-quoted line is commented out too" \
    grep -qxF "${XF_GZIP_SUPERSEDED}  \$config [ \"enableGzip\" ]=0;" "$xfg/config.php"
  check "XenForo gzip: a line with a second statement is left as it is" \
    grep -qxF "\$config['debug'] = false; \$config['enableGzip'] = false;" "$xfg/config.php"
  check "XenForo gzip: with the old lines commented out a guest still gets gzip" \
    test "$(php -r '$config=[]; include $argv[1]; echo $config["enableGzip"] ? 1 : 0;' "$xfg/config.php")" = 1
  old_sum=$(xfg_run nginx)
  check "XenForo gzip: commenting out is idempotent" test "$(xfg_run nginx)" = "$old_sum"
  xfg_run xenforo >/dev/null
  check "XenForo gzip: XF_MEMBER_GZIP=xenforo un-comments the old lines byte for byte" \
    cmp -s "$xfg/config.php" "$TMP/xfgzip/old.php"
  printf '%s\n' '<?php' "\$config['db']['host'] = 'localhost';" '?>' '' > "$xfg/config.php"
  xfg_run nginx >/dev/null
  check "XenForo gzip: a closing ?> is removed so the block stays PHP" \
    bash -c '! grep -q "^?>" "$1" && php -l "$1" >/dev/null' _ "$xfg/config.php"
  printf '%s\n' '<?php' '$config = [' > "$xfg/config.php"
  cp "$xfg/config.php" "$TMP/xfgzip/broken.php"
  xfg_run nginx >/dev/null
  check "XenForo gzip: a config.php that would not parse is left untouched" \
    cmp -s "$xfg/config.php" "$TMP/xfgzip/broken.php"
fi


# ---------------------------------------------------------------------------
# Lean deny chain: vhost migration (server-configs-nginx 1.6.48)
# ---------------------------------------------------------------------------
lv=$TMP/leanvhost; mkdir -p "$lv/conf.d" "$lv/h5bp/location"
: > "$lv/h5bp/location/security_xf.conf"; : > "$lv/h5bp/basic_headers.conf"
cat > "$lv/conf.d/xf.conf" <<'EOF'
server {
    listen 443 ssl;
    server_name xf.test;
    include h5bp/xf2.conf;

    location ~ ^/(?:admin\.php$|install(?:/|$)) {
        #auth_basic "Private";
        #auth_basic_user_file htpasswd/xfadmin;
        include              h5bp/location/security_root_archives.conf;
        include              h5bp/location/security_leftover_files.conf;
        include              h5bp/php.conf;
    }

    include h5bp/php_xf.conf;
    include h5bp/basic_xf.conf;
}
EOF
cat > "$lv/conf.d/xfauth.conf" <<'EOF'
server {
    server_name xfauth.test;
    location ~ ^/(?:admin\.php$|install(?:/|$)) {
        auth_basic "Private";
        auth_basic_user_file htpasswd/xfadmin;
        include              h5bp/php.conf;
    }
    include h5bp/php_xf.conf;
    include h5bp/basic_xf.conf;
}
EOF
cat > "$lv/conf.d/nested.conf" <<'EOF'
server {
    server_name nested.test;
    location /forum/ {
        include h5bp/php.conf;
    }
    include h5bp/basic_xf.conf;
}
EOF
cat > "$lv/conf.d/chev.conf" <<'EOF'
server {
    server_name chev.test;
    # app/ and importing/ are "Require all denied" upstream (.htaccess).
    location ~ /(?:app|importing)/ { internal; }
    location ~* /(app|content|lib)/.*\.(po|php|lock|sql)$  { internal; }
    location ~* /(?:composer\.(?:json|lock)|\.gitignore)$ { internal; }

    location ^~ /images/ {
        # Nested deny: ^~ skips the server-level regex locations, so a file
        # such as /images/.env or /images/x.sql would otherwise be served.
        location ~* /\.(?!well-known/) { deny all; }
        location ~* \.(?:env|bak|old|orig|sql|sql\.gz|log|ini|conf|sh|php|phtml|phar)$ { deny all; }
        location ~* \.(gif|jpg|jpe|jpeg|png|ico|webp|avif|avifs|jxl|heic|heif|apng|bmp|svg|mov|mp4|webm|mkv|m4v|avi|mp3|ogg|oga|opus|m4a|wav)$ {
        break;
        }
    return 403;
    }
    location ~ ^/(?:dashboard|update)(?:/|$) {
        try_files $uri $uri/ /index.php$is_args$query_string;
        include h5bp/location/security_leftover_files.conf;
        #auth_basic "Private";
        include h5bp/php_chev.conf;
    }
    location /app/CHEVERETO_LICENSE_KEY {
      internal;
    }
    include h5bp/php_chev_cache.conf;
    include h5bp/basic.conf;
}
EOF
sed -e 's/chev.test/chevedit.test/' -e 's|location ~\* /\\.(?!well-known/) { deny all; }|location ~* /\\.(?!well-known/) { return 404; }|' "$lv/conf.d/chev.conf" > "$lv/conf.d/chevedit.conf"
TUNE_MISSES=()
tune_vhost_lean_locations "$lv" >/dev/null 2>&1
check "lean chain: a template XenForo vhost switches to basic_xf_headers.conf" \
  grep -qx '    include h5bp/basic_xf_headers.conf;' "$lv/conf.d/xf.conf"
check "lean chain: the template admin.php|install block is folded" \
  bash -c '! grep -q "admin\\\\.php" "$1"' _ "$lv/conf.d/xf.conf"
check "lean chain: an active auth_basic admin block is kept" \
  grep -q 'auth_basic "Private";' "$lv/conf.d/xfauth.conf"
check "lean chain: a vhost without a server-level app PHP include keeps basic_xf.conf" \
  grep -qx '    include h5bp/basic_xf.conf;' "$lv/conf.d/nested.conf"
check "lean chain: the kept vhost is reported" \
  bash -c 'printf "%s\n" "$@" | grep -q "nested.conf: deny rules kept server-wide"' _ "${TUNE_MISSES[@]}"
check "lean chain: Chevereto switches to basic_headers.conf and folds its template rules" \
  bash -c 'grep -qx "    include h5bp/basic_headers.conf;" "$1" && ! grep -qE "app\|importing|CHEVERETO_LICENSE_KEY|dashboard\|update" "$1"' _ "$lv/conf.d/chev.conf"
check "lean chain: Chevereto /images/ becomes one allowlist that refuses dot paths" \
  bash -c 'grep -qF "location ~* \"(?s)^(?!.*/\\.).*\\.(?:gif|" "$1" && ! grep -q "deny all; }" "$1"' _ "$lv/conf.d/chev.conf"
check "lean chain: an edited /images/ block keeps its nested denies" \
  bash -c 'grep -qF "{ return 404; }" "$1" && grep -qF "|sh|php|phtml|phar)\$ { deny all; }" "$1"' _ "$lv/conf.d/chevedit.conf"
lv_md5=$(cat "$lv"/conf.d/*.conf | md5sum)
tune_vhost_lean_locations "$lv" >/dev/null 2>&1
check "lean chain: a second run changes nothing" test "$(cat "$lv"/conf.d/*.conf | md5sum)" = "$lv_md5"


# Review findings: one-line blocks, the /images/ scope, non-app vhosts.
cat > "$lv/conf.d/oneline.conf" <<'EOF'
server {
    server_name oneline.test;
    location ~ ^/(?:admin\.php$|install(?:/|$)) { auth_basic "Private"; auth_basic_user_file htpasswd/xfadmin; include h5bp/php.conf; }
    client_max_body_size 20m;
    include h5bp/php_xf.conf;
    include h5bp/basic_xf.conf;
}
EOF
cat > "$lv/conf.d/chevone.conf" <<'EOF'
server {
    server_name chevone.test;
    location /app/CHEVERETO_LICENSE_KEY { internal; }
    include h5bp/php_chev_cache.conf;
    location ^~ /content/ {
        location ~* /\.(?!well-known/) { deny all; }
        location ~* \.(?:env|bak|old|orig|sql|sql\.gz|log|ini|conf|sh|php|phtml|phar)$ { deny all; }
    }
    location ^~ /images/ {
        location ~* /\.(?!well-known/) { deny all; }
        location ~* \.(?:env|bak|old|orig|sql|sql\.gz|log|ini|conf|sh|php|phtml|phar)$ { deny all; }
        location ~* \.(gif|jpg|jpe|jpeg|png|ico|webp|avif|avifs|jxl|heic|heif|apng|bmp|svg|mov|mp4|webm|mkv|m4v|avi|mp3|ogg|oga|opus|m4a|wav)$ {
        break;
        }
        location ~* \.pdf$ { break; }
    return 403;
    }
    include h5bp/basic.conf;
}
EOF
cat > "$lv/conf.d/plain.conf" <<'EOF'
server {
    server_name plain.test;
    location / { proxy_pass http://127.0.0.1:3000; }
    include h5bp/basic.conf;
}
EOF
TUNE_MISSES=()
tune_vhost_lean_locations "$lv" >/dev/null 2>&1
check "lean chain: a one-line admin block with auth_basic is kept" \
  grep -qF 'auth_basic "Private"; auth_basic_user_file' "$lv/conf.d/oneline.conf"
check "lean chain: the line after a one-line block is never dropped" \
  bash -c 'grep -qx "    client_max_body_size 20m;" "$1" && grep -qx "    include h5bp/php_chev_cache.conf;" "$2"' _ "$lv/conf.d/oneline.conf" "$lv/conf.d/chevone.conf"
check "lean chain: a one-line CHEVERETO_LICENSE_KEY block is folded" \
  bash -c '! grep -q CHEVERETO_LICENSE_KEY "$1"' _ "$lv/conf.d/chevone.conf"
check "lean chain: nested denies outside ^~ /images/ are never touched" \
  test "$(sed -n '/location ^~ \/content\//,/^    }/p' "$lv/conf.d/chevone.conf" | grep -c 'deny all; }')" = 2
check "lean chain: an /images/ block with an extra nested location is not folded" \
  test "$(sed -n '/location ^~ \/images\//,/^    }/p' "$lv/conf.d/chevone.conf" | grep -c 'deny all; }')" = 2
check "lean chain: a vhost without an application PHP include is not reported" \
  bash -c '! printf "%s\n" "$@" | grep -q "plain.conf"' _ "${TUNE_MISSES[@]}"
check "lean chain: a plain vhost keeps basic.conf" grep -qx '    include h5bp/basic.conf;' "$lv/conf.d/plain.conf"
check "a nested php_wp.conf is rewritten before the tree test (exact locations cannot nest)" \
  bash -c 'sed -n "/^nginx_migrate_guest_cache_includes()/,/^}/p" "$1" | grep -qF "nginx_rewrite_include_at_level \"\$vhost\" php_wp.conf php.conf nested"' _ "$ROOT/lib/optimize.sh"
if command -v php >/dev/null 2>&1; then
  printf '%s\n' '<?php' "\$config['cookie']['prefix'] = 'forum_'; ?>" > "$xfg/config.php"
  xfg_run nginx >/dev/null
  check "XenForo gzip: a ?> after code on the last line is removed (no text output)" \
    bash -c '! grep -q "?>" "$1" && [[ -z $(php -r "ob_start(); \$config=[]; include \$argv[1]; echo ob_get_clean();" "$1") ]]' _ "$xfg/config.php"
  printf '%s\n' '<?php' '// BEGIN setup.sh enableGzip (edited)' "\$config['db']['host'] = 'x';" > "$xfg/config.php"
  cp "$xfg/config.php" "$TMP/xfgzip/nobegin.php"
  xfg_run nginx >/dev/null
  check "XenForo gzip: a block without its END marker is left untouched" \
    cmp -s "$xfg/config.php" "$TMP/xfgzip/nobegin.php"
fi

# --- One /var/www walk per --optimize run (app_config_scan) ---
# Each WordPress/XenForo finder used to walk /var/www to depth 6 itself; a
# 3.7M-entry forum tree paid 4-5 s per walk, about eight times per run.
# Earlier sections stub the finders, so the real ones run in a subshell.
aw="$TMP/appscan"
mkdir -p "$aw/www/wp.test/public" "$aw/www/xf.test/public/src" "$aw/www/nox.test/src"
: > "$aw/www/wp.test/public/wp-config.php"
: > "$aw/www/xf.test/public/src/config.php"
: > "$aw/www/xf.test/public/src/XF.php"
: > "$aw/www/nox.test/src/config.php"
appscan_run() {
  (
    eval "$(sed -n '/^app_config_scan_walk()/,/^}/p;/^app_config_scan_prime()/,/^}/p;/^app_config_scan()/,/^}/p;/^app_find_wordpress_configs()/,/^}/p;/^app_find_xenforo_configs()/,/^}/p' "$ROOT/lib/optimize.sh")"
    eval "$(declare -f app_config_scan_walk | sed '1s/app_config_scan_walk/appscan_real_walk/')"
    app_config_scan_walk() { printf 'x\n' >> "$aw/walks"; appscan_real_walk; }
    SETUP_WWW_ROOT="$aw/www"; APP_CONFIG_SCAN_PRIMED=0; APP_CONFIG_SCAN_LIST=""
    rm -f "$aw/walks"
    "$@"
  )
}
appscan_primed() {
  app_config_scan_prime
  app_find_wordpress_configs; app_find_xenforo_configs
  mapfile -t _ < <(app_find_wordpress_configs)
  while IFS= read -r _; do :; done < <(app_find_xenforo_configs)
  printf 'walks=%s\n' "$(wc -l < "$aw/walks")"
}
appscan_unprimed() {
  app_find_wordpress_configs >/dev/null; app_find_xenforo_configs >/dev/null
  printf 'walks=%s\n' "$(wc -l < "$aw/walks")"
}
appscan_empty() {
  SETUP_WWW_ROOT="$aw/none"; app_config_scan_prime
  printf 'wp=[%s] xf=[%s] walks=%s\n' "$(app_find_wordpress_configs)" "$(app_find_xenforo_configs)" "$(wc -l < "$aw/walks")"
}
out=$(appscan_run appscan_primed)
check "app scan: a primed run walks /var/www once for every finder call" grep -qx 'walks=1' <<<"$out"
check "app scan: the WordPress finder returns only wp-config.php" \
  grep -qx "$aw/www/wp.test/public/wp-config.php" <<<"$out"
check "app scan: the XenForo finder returns a src/config.php with XF.php beside it" \
  grep -qx "$aw/www/xf.test/public/src/config.php" <<<"$out"
check "app scan: a src/config.php without XF.php is not XenForo" \
  bash -c '! grep -q nox.test <<<"$1"' _ "$out"
check "app scan: the WordPress list holds no XenForo config (and back)" \
  test "$(grep -c '/' <<<"$out")" = 2
out=$(appscan_run appscan_unprimed)
check "app scan: unprimed (install path) still walks live on every call" grep -qx 'walks=2' <<<"$out"
out=$(appscan_run appscan_empty)
check "app scan: a missing web root primes an empty list (no blank entries)" \
  grep -qx 'wp=\[\] xf=\[\] walks=1' <<<"$out"
check "app scan: --optimize primes the scan right after service detection" \
  bash -c 'grep -A3 "^  detect_installed_services$" "$1" | grep -q app_config_scan_prime' _ "$ROOT/lib/restart.sh"
# The dry run makes no depth-6 finder call (measured: 0 walks), so a prime
# there would add a walk; the install path adds sites while it runs.
check "app scan: neither the dry run nor the install path primes it" \
  bash -c '! grep -q app_config_scan_prime "$@"' _ "$ROOT/lib/service-optimizers.sh" "$ROOT/lib/services.sh" "$ROOT/lib/web.sh" "$ROOT/lib/runner.sh" "$ROOT/setup.sh"


# --- Cloudflare-proxied vhosts: self-signed origin instead of certbot ---
not() { ! "$@"; }
check "ipv4_in_cidr: inside a /20" ipv4_in_cidr 173.245.63.1 173.245.48.0/20
check "ipv4_in_cidr: just outside a /20" not ipv4_in_cidr 173.245.64.1 173.245.48.0/20
check "ipv4_in_cidr: malformed address is not inside" not ipv4_in_cidr 1.2.3 1.2.0.0/16
check "ipv4_in_cidr: leading zeros are decimal, not octal" ipv4_in_cidr 104.016.0.9 104.16.0.0/13
check "ipv6_expand: :: in the middle" \
  test "$(ipv6_expand 2606:4700::6810:84e5)" = 260647000000000000000000681084e5
check "ipv6_expand: full form" \
  test "$(ipv6_expand 2001:db8:2a:27e1:0:0:0:2)" = 20010db8002a27e10000000000000002
check "ipv6_expand: uppercase is accepted" \
  test "$(ipv6_expand 2606:4700::ABCD)" = 2606470000000000000000000000abcd
check "ipv6_expand: rejects two ::" not ipv6_expand 1::2::3
check "ipv6_expand: rejects a group over four digits" not ipv6_expand 2606:47000::1
check "ipv6_expand: rejects a zone id" not ipv6_expand fe80::1%eth0
check "ipv6_in_cidr: inside a /32" ipv6_in_cidr 2606:4700:3030::ac43:85bb 2606:4700::/32
check "ipv6_in_cidr: /29 bit boundary inside" ipv6_in_cidr 2a06:98c7::1 2a06:98c0::/29
check "ipv6_in_cidr: /29 bit boundary outside" not ipv6_in_cidr 2a06:98c8::1 2a06:98c0::/29
check "ipv6_in_cidr: other provider is outside" not ipv6_in_cidr 2001:db8:2a:27e1::2 2606:4700::/32

cft="$TMP/cftls"
mkdir -p "$cft/nginx/conf.d" "$cft/nginx/http.d" "$cft/nginx/ssl/default" "$cft/le/renewal" \
  "$cft/le/renewal-hooks/deploy" "$cft/etc/postfix" "$cft/www/app"
printf 'cert\n' > "$cft/nginx/ssl/default/fullchain.pem"
printf 'key\n'  > "$cft/nginx/ssl/default/privkey.pem"
cat > "$cft/nginx/http.d/cloudflare.conf" <<'EOF'
# Generated by scripts/cloudflare.sh - do not edit by hand.
set_real_ip_from 173.245.48.0/20;
set_real_ip_from 104.16.0.0/13;
set_real_ip_from 172.64.0.0/13;
set_real_ip_from 2606:4700::/32;
real_ip_header CF-Connecting-IP;
EOF
# A certbot block behind Cloudflare, a direct one and a port-80 block.
cat > "$cft/site.conf.in" <<'EOF'
server {
    listen 443 ssl;
    server_name cf.test
                www.cf.test;
    include h5bp/tls/ssl_engine.conf;
    ssl_certificate /etc/letsencrypt/live/cf.test/fullchain.pem; # managed by Certbot
    ssl_certificate_key /etc/letsencrypt/live/cf.test/privkey.pem; # managed by Certbot
    include /etc/letsencrypt/options-ssl-nginx.conf; # managed by Certbot
    ssl_dhparam /etc/letsencrypt/ssl-dhparams.pem; # managed by Certbot
    ssl_trusted_certificate /etc/letsencrypt/live/cf.test/chain.pem; proxy_ssl_trusted_certificate /etc/letsencrypt/live/up/chain.pem;
    location /api { proxy_pass https://up; proxy_ssl_certificate /etc/letsencrypt/live/cf.test/fullchain.pem; }
}
server {
    listen 443 ssl;
    server_name direct.test;
    ssl_certificate     /etc/letsencrypt/live/direct.test/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/direct.test/privkey.pem;
}
server {
    listen 80;
    server_name cf.test www.cf.test;
    return 301 https://$host$request_uri;
}
EOF
cp "$cft/site.conf.in" "$cft/nginx/conf.d/site.conf"
cat > "$cft/cfonly.orig" <<'EOF'
server {
    listen 443 ssl;
    server_name only.test;
    ssl_certificate /etc/letsencrypt/live/only.test/fullchain.pem; ssl_certificate_key /etc/letsencrypt/live/only.test/privkey.pem;
}
EOF
cp "$cft/cfonly.orig" "$cft/nginx/conf.d/cfonly.conf"
# Blocks that must never move although one exact name is behind Cloudflare.
cat > "$cft/never.conf.in" <<'EOF'
server {
    listen 443 ssl;
    server_name only.test *.only.test;
    ssl_certificate     /etc/letsencrypt/live/only.test/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/only.test/privkey.pem;
}
server {
    listen 443 ssl;
    server_name only.test ~^(?<sub>.+)\.grey\.test$;
    ssl_certificate     /etc/letsencrypt/live/only.test/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/only.test/privkey.pem;
}
server {
    listen 443 ssl;
    server_name .only.test;
    ssl_certificate     /etc/letsencrypt/live/only.test/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/only.test/privkey.pem;
}
server {
    listen 443 ssl;
    server_name only.test;
    ssl_certificate     /etc/letsencrypt/live/only.test/fullchain.pem;
    include snippets/ssl-key.conf;
}
server {
    listen 443 ssl;
    server_name only.test;
    ssl_certificate     /etc/letsencrypt/live/only.test/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/only.test/privkey.pem;
    ssl_certificate     /etc/nginx/ssl/rsa/fullchain.pem;
    ssl_certificate_key /etc/nginx/ssl/rsa/privkey.pem;
}
EOF
cp "$cft/never.conf.in" "$cft/nginx/conf.d/never.conf"
out=$(cf_tls_server_blocks "$cft/nginx/conf.d/site.conf")
check "server blocks: three top-level blocks, eligibility and names" \
  test "$out" = "$(printf '1\t1\tcf.test www.cf.test\n2\t1\tdirect.test\n3\t0\tcf.test www.cf.test')"
out=$(cf_tls_server_blocks "$cft/nginx/conf.d/never.conf" | cut -f2 | tr -d '\n')
check "server blocks: a cert without its key here, or a second pair, is not eligible" \
  test "$out" = 11100
printf 'server { listen 443 ssl; ssl_certificate /etc/letsencrypt/live/a/fullchain.pem;\n    ssl_certificate_key /etc/letsencrypt/live/a/privkey.pem;\n    server_name only.test;\n}\nserver {\n    location ~ x { } # setup-cf-tls probe\n    server_name only.test;\n    ssl_certificate /etc/letsencrypt/live/a/fullchain.pem;\n    ssl_certificate_key /etc/letsencrypt/live/a/privkey.pem;\n}\n' > "$TMP/cf-open.conf"
out=$(cf_tls_server_blocks "$TMP/cf-open.conf" | cut -f2 | tr -d '\n')
check "server blocks: directives on the server { line, or an existing probe, make it ineligible" \
  test "$out" = 00

# 1.22.8: /etc/hosts mapping a site to 127.0.1.1 must not hide Cloudflare.
# Fake getent/resolvectl executables (cf_tls_resolve runs resolvectl under
# timeout(1), which would bypass a shell function).
cfbin=$TMP/cf-res-bin; mkdir -p "$cfbin"
printf '#!/bin/sh\ncase "$2" in loop.test) printf "127.0.1.1 STREAM loop.test\\n127.0.1.1 DGRAM\\n" ;; mixed.test) printf "127.0.1.1 STREAM\\n104.21.5.1 STREAM\\n" ;; nodns.test) printf "127.0.1.1 STREAM\\n" ;; esac\n' > "$cfbin/getent"
printf '#!/bin/sh\nfor a; do n=$a; done\ncase "$n" in loop.test) printf "loop.test: 2606:4700:3031::7 -- link: eth0\\n           104.21.9.7 -- link: eth0\\n" ;; mixed.test) printf "mixed.test: 203.0.113.9 -- link: eth0\\n" ;; *) exit 1 ;; esac\n' > "$cfbin/resolvectl"
chmod +x "$cfbin/getent" "$cfbin/resolvectl"
check "cf resolve: a site that /etc/hosts maps to loopback uses the public DNS answer" \
  test "$(PATH="$cfbin:$PATH" cf_tls_resolve loop.test | tr '\n' ' ')" = "104.21.9.7 2606:4700:3031::7 "
check "cf resolve: a non-loopback local answer is kept (DNS not asked)" \
  test "$(PATH="$cfbin:$PATH" cf_tls_resolve mixed.test | tr '\n' ' ')" = "104.21.5.1 127.0.1.1 "
check "cf resolve: loopback stays when DNS has no answer (never counts as Cloudflare)" \
  test "$(PATH="$cfbin:$PATH" cf_tls_resolve nodns.test)" = "127.0.1.1"
printf 'set_real_ip_from 104.16.0.0/13;\nset_real_ip_from 2606:4700::/32;\n' > "$TMP/cf-ranges.conf"
cf_behind_with_fakes() ( PATH="$cfbin:$PATH"; cf_tls_name_behind_cloudflare loop.test "$TMP/cf-ranges.conf" )
check "cf resolve: the loopback-mapped Cloudflare site counts as behind Cloudflare" cf_behind_with_fakes
rm -rf "$cfbin"

cf_tls_resolve() {
  case $1 in
    cf.test)       printf '104.21.5.113\n2606:4700:3030::6815:571\n' ;;
    www.cf.test)   printf '172.67.133.91\n' ;;
    only.test)     printf '104.21.37.14\n' ;;
    direct.test)   printf '203.0.113.24\n' ;;
    *) : ;;
  esac
}
# The real probe against a stubbed curl: only the origin's echo of this
# request's own nonce is proof.
probe_real() (
  sleep() { :; }
  curl() {
    local url=${*: -1} nonce
    nonce=${url##*-}
    case $CURL_MODE in
      echo)      printf 'HTTP/2 204\r\ncf-ray: 1-MNL\r\nx-setup-cf-probe: %s\r\n\r\n' "$nonce" ;;
      stale)     printf 'HTTP/2 204\r\ncf-ray: 1-MNL\r\nx-setup-cf-probe: 12345\r\n\r\n' ;;
      challenge) printf 'HTTP/2 403\r\ncf-ray: 1-MNL\r\ncf-mitigated: challenge\r\n\r\n' ;;
      strict)    printf 'HTTP/2 526\r\ncf-ray: 1-MNL\r\n\r\n' ;;
      down)      return 7 ;;
    esac
  }
  CURL_MODE=$1 cf_tls_probe cf.test
)
check "probe: the origin echo of this nonce is proof" probe_real echo
check "probe: an echo of another nonce (old worker, cache) is not" not probe_real stale
check "probe: a Cloudflare challenge with cf-ray is not" not probe_real challenge
check "probe: a 526 is not" not probe_real strict
check "probe: no answer is not" not probe_real down
check "probe: the last status is printed for the report" test "$(probe_real strict || true)" = 526
# 1.22.20: the probe connects to the public (Cloudflare) address, not to
# what /etc/hosts says (a loopback line sent it back to this nginx: 000).
probe_args() ( # NAME -> the curl arguments of the first attempt
  sleep() { :; }
  curl() { printf '%s\n' "$*" >> "$TMP/probe-args"; return 7; }
  : > "$TMP/probe-args"
  cf_tls_probe "$1" >/dev/null 2>&1 || true
  head -n 1 "$TMP/probe-args"
)
check "probe: the first public IPv4 answer is used (--resolve)" \
  bash -c '[[ $1 == *"--resolve cf.test:443:104.21.5.113 "* ]]' _ "$(probe_args cf.test)"
check "probe: the address helper prefers IPv4" test "$(cf_tls_probe_addr cf.test)" = 104.21.5.113
v6res() ( cf_tls_resolve() { printf '2606:4700:3030::6815:571\n127.0.1.1\n'; }; cf_tls_probe_addr v6.test )
check "probe: an IPv6-only answer is bracketed and loopback skipped" test "$(v6res)" = "[2606:4700:3030::6815:571]"
lores() ( cf_tls_resolve() { printf '127.0.1.1\n'; }; cf_tls_probe_addr lo.test )
check "probe: a loopback-only answer gives no address (the resolver decides)" test -z "$(lores)"
check "probe: without an address no --resolve is passed" \
  bash -c '[[ $1 != *--resolve* ]]' _ "$( ( cf_tls_resolve() { :; }; probe_args nodns.test ) )"
cf_tls_probe() {
  printf '%s' "${CF_TEST_CODE:-200}"
  [[ ${CF_TEST_CODE:-200} != 52? && ${CF_TEST_CODE:-200} != 000 ]]
}
check "behind Cloudflare: v4 and v6 addresses all in ranges" \
  cf_tls_name_behind_cloudflare cf.test "$cft/nginx/http.d/cloudflare.conf"
check "behind Cloudflare: a direct address is not" \
  not cf_tls_name_behind_cloudflare direct.test "$cft/nginx/http.d/cloudflare.conf"
check "behind Cloudflare: a name that does not resolve is not" \
  not cf_tls_name_behind_cloudflare nxdomain.test "$cft/nginx/http.d/cloudflare.conf"

out=$(cloudflare_tls_migrate "$cft/nginx" 1)
check "dry run: lists both migratable files" \
  bash -c 'grep -q "would point conf.d/site.conf (cf.test www.cf.test)" <<<"$1" && grep -q "would point conf.d/cfonly.conf (only.test)" <<<"$1"' _ "$out"
check "dry run: changes nothing" cmp -s "$cft/nginx/conf.d/site.conf" "$cft/site.conf.in"
check "dry run: never lists the direct site or a wildcard/regex/.suffix block" \
  not grep -qE 'direct.test|never.conf' <<<"$out"

OPT_REPORT=()
cloudflare_tls_migrate "$cft/nginx" 0
check "migrate: records the two eligible files" test "${#CF_TLS_FILES[@]}" = 2
check "migrate: Cloudflare block uses the self-signed pair" \
  bash -c 'grep -qx "    ssl_certificate /etc/nginx/ssl/default/fullchain.pem;" "$1" && grep -qx "    ssl_certificate_key /etc/nginx/ssl/default/privkey.pem;" "$1"' _ "$cft/nginx/conf.d/site.conf"
check "migrate: certbot options include and dhparam are dropped" \
  not grep -qE 'options-ssl-nginx|ssl-dhparams|managed by Certbot' "$cft/nginx/conf.d/site.conf"
check "migrate: proxy_ssl_certificate is not an ssl_certificate" \
  grep -qF 'proxy_ssl_certificate /etc/letsencrypt/live/cf.test/fullchain.pem;' "$cft/nginx/conf.d/site.conf"
check "migrate: proxy_ssl_trusted_certificate on the same line as a removed directive survives" \
  grep -qxF '     proxy_ssl_trusted_certificate /etc/letsencrypt/live/up/chain.pem;' "$cft/nginx/conf.d/site.conf"
check "migrate: the probe location is the first line of each migrated block only" \
  bash -c 'awk "/^server \\{/{getline n; print n}" "$1" | grep -c "setup-cf-tls probe" | grep -qx 1 && [[ $(grep -c "setup-cf-tls probe" "$1") == 1 ]] && [[ $(sed -n 2p "$1") == "    $2" ]]' _ "$cft/nginx/conf.d/site.conf" "$CF_TLS_PROBE_LOCATION"
check "migrate: the probe echoes digits only, from a named capture" \
  bash -c '[[ $1 == *"(?<setup_cf_probe>[0-9]{1,40})"* && $1 == *"add_header X-Setup-CF-Probe \$setup_cf_probe always; return 204;"* ]]' _ "$CF_TLS_PROBE_LOCATION"
check "migrate: the direct block keeps its certbot certificate" \
  bash -c 'grep -q "/etc/letsencrypt/live/direct.test/fullchain.pem" "$1" && grep -q "/etc/letsencrypt/live/direct.test/privkey.pem" "$1"' _ "$cft/nginx/conf.d/site.conf"
check "migrate: the TLS policy include and other lines are kept byte for byte" \
  bash -c 'diff <(grep -vE "ssl_certificate|letsencrypt|setup-cf-tls probe" "$1") <(grep -vE "ssl_certificate|letsencrypt" "$2") >/dev/null' _ "$cft/nginx/conf.d/site.conf" "$cft/site.conf.in"
check "migrate: a one-line cert + key pair is rewritten together" \
  grep -qxF '    ssl_certificate /etc/nginx/ssl/default/fullchain.pem; ssl_certificate_key /etc/nginx/ssl/default/privkey.pem;' "$cft/nginx/conf.d/cfonly.conf"
check "migrate: wildcard, regex, .suffix and half-pair blocks are never touched" \
  cmp -s "$cft/nginx/conf.d/never.conf" "$cft/never.conf.in"

# Through-Cloudflare proof: anything but a clean answer puts the file back
# with the keep marker, and later runs skip it.
NGINX_BIN=true
systemctl() { :; }
dpkg-query() { return 1; }
CF_TEST_CODE=526
OPT_REPORT=()
cloudflare_tls_finish 0
check "finish: a 526 restores the vhost byte for byte below the keep marker" \
  bash -c 'head -n1 "$1" | grep -q "^# setup-cf-tls: keep" && cmp -s <(tail -n +2 "$1") "$2"' _ "$cft/nginx/conf.d/cfonly.conf" "$cft/cfonly.orig"
check "finish: the report names Full (strict)" \
  bash -c 'printf "%s\n" "$@" | grep -q "Full (strict)"' _ "${OPT_REPORT[@]}"
CF_TEST_CODE=200
cp "$cft/site.conf.in" "$cft/nginx/conf.d/site.conf"
OPT_REPORT=()
cloudflare_tls_migrate "$cft/nginx" 0
check "migrate: a file with the keep marker is skipped on later runs" \
  bash -c 'head -n1 "$1" | grep -q "^# setup-cf-tls: keep" && [[ ${#@} -ge 2 ]] && printf "%s\n" "${@:2}" | grep -q "keep marker"' _ "$cft/nginx/conf.d/cfonly.conf" "${OPT_REPORT[@]}"
CF_TEST_CODE=000
OPT_REPORT=()
cloudflare_tls_finish 0
check "finish: no answer through Cloudflare (000) also puts the file back" \
  bash -c 'head -n1 "$1" | grep -q "^# setup-cf-tls: keep"' _ "$cft/nginx/conf.d/site.conf"
CF_TEST_CODE=200
cp "$cft/site.conf.in" "$cft/nginx/conf.d/site.conf"
cp "$cft/cfonly.orig" "$cft/nginx/conf.d/cfonly.conf"

# CF_SELF_SIGNED=0 leaves every file alone.
CF_SELF_SIGNED=0 cloudflare_tls_migrate "$cft/nginx" 0
check "CF_SELF_SIGNED=0: no vhost is rewritten" cmp -s "$cft/nginx/conf.d/cfonly.conf" "$cft/cfonly.orig"
# No Cloudflare ranges file: skipped with a note.
mv "$cft/nginx/http.d/cloudflare.conf" "$cft/cf.ranges"
out=$(cloudflare_tls_migrate "$cft/nginx" 1)
check "no ranges file: skipped with the refresh hint" grep -q 'no Cloudflare ranges' <<<"$out"
mv "$cft/cf.ranges" "$cft/nginx/http.d/cloudflare.conf"

# certbot retirement.  Only fixture roots are scanned.
cf_tls_docker() { :; }   # never the host's Docker daemon
apt_calls="$cft/apt.calls"
apt-get() { printf '%s\n' "$*" >> "$apt_calls"; }
dpkg-query() {
  [[ $* == *python3-certbot-nginx* ]] && return 1
  printf 'certbot install ok installed\npython3-certbot install ok installed\npython3-certbot-dns-x deinstall ok config-files\n'
}
printf 'authenticator = nginx\n' > "$cft/le/renewal/direct.test.conf"
CERTBOT_DIR="$cft/le"; CERTBOT_ETC="$cft/etc"; CERTBOT_EXTRA_ROOTS=""; CERTBOT_WWW="$cft/www"
CERTBOT_BACKUP_ROOT="$cft/backups"; mkdir -p "$CERTBOT_BACKUP_ROOT"
nginx_dump() { printf '# configuration file %s:\n' "$cft/nginx/conf.d/site.conf"; cat "$cft/nginx/conf.d/site.conf"; }
NGINX_BIN=nginx_dump
certbot_users_contains() { local o; o=$(certbot_letsencrypt_users) && grep -qF -- "$1" <<<"$o"; }
OPT_REPORT=(); rm -f "$apt_calls"
certbot_retire_if_unused 0
check "certbot: kept while a loaded vhost still uses it" \
  bash -c '[[ ! -e $1 ]] && printf "%s\n" "${@:2}" | grep -q "certbot: kept; .* is still used by .*site.conf"' _ "$apt_calls" "${OPT_REPORT[@]}"
check "certbot: a renewal on the missing nginx plugin is a warning" \
  bash -c 'printf "%s\n" "$@" | grep -q "direct.test. renews with the nginx plugin"' _ "${OPT_REPORT[@]}"
nginx_fail() { return 1; }
NGINX_BIN=nginx_fail
OPT_REPORT=(); rm -f "$apt_calls"
certbot_retire_if_unused 0
check "certbot: kept when nginx -T fails (fail closed)" \
  bash -c '[[ ! -e $1 ]] && printf "%s\n" "${@:2}" | grep -q "nginx -T failed"' _ "$apt_calls" "${OPT_REPORT[@]}"
nginx_dump() { printf '# configuration file /etc/nginx/nginx.conf:\nhttp {}\n'; }
NGINX_BIN=nginx_dump
printf 'ssl_dh = </etc/letsencrypt/ssl-dhparams.pem\n' > "$cft/etc/postfix/dovecot.conf"
check "certbot users: a dhparam-only reference counts" certbot_users_contains postfix/dovecot.conf
rm -f "$cft/etc/postfix/dovecot.conf"
printf '# was /etc/letsencrypt/live/x/fullchain.pem\n' > "$cft/etc/postfix/old.cf"
check "certbot users: a commented reference does not count" not certbot_users_contains postfix/old.cf
ln -s "$cft/le/live" "$cft/etc/postfix/certs"
check "certbot users: a symlink into the tree counts" certbot_users_contains postfix/certs
rm -f "$cft/etc/postfix/certs"
printf '#!/bin/sh\ncp x y\n' > "$cft/le/renewal-hooks/deploy/haproxy.sh"
check "certbot users: a renewal hook counts" certbot_users_contains renewal-hooks/deploy/haproxy.sh
rm -f "$cft/le/renewal-hooks/deploy/haproxy.sh"
printf 'SSL_CERT=/etc/letsencrypt/live/app/fullchain.pem\n' > "$cft/www/app/.env"
check "certbot users: an application .env under the web root counts" certbot_users_contains www/app/.env
rm -f "$cft/www/app/.env"
mkdir -p "$cft/etc/apparmor.d/abstractions"
printf '  /etc/letsencrypt/archive/*/cert*.pem r,\n' > "$cft/etc/apparmor.d/abstractions/ssl_certs"
check "certbot users: AppArmor read rules are not consumers" not certbot_users_contains apparmor.d
mkdir -p "$cft/etc/node_modules/x"
printf 'key: /etc/letsencrypt/live/a/privkey.pem\n' > "$cft/etc/node_modules/x/c.yml"
check "certbot users: node_modules is skipped" not certbot_users_contains node_modules
rm -rf "$cft/etc/node_modules"
docker() { :; }
cf_tls_docker() {
  case $1 in
    ps) printf 'c1\n' ;;
    inspect) printf '/proxy %s/live /srv/data\n' "$cft/le" ;;
  esac
}
check "certbot users: a container mounting the tree counts" certbot_users_contains docker:/proxy
cf_tls_docker() { return 124; }
systemctl() { [[ $* == "is-active --quiet docker" ]]; }
check "certbot users: a running docker that does not answer keeps certbot" certbot_users_contains docker:unreachable
systemctl() { return 3; }
check "certbot users: docker installed but stopped is not a consumer" not certbot_users_contains docker:
systemctl() { :; }
# The rest never asks the host's own Docker (CI runners have one): no containers.
unset -f docker
cf_tls_docker() { :; }
printf 'services:\n  mail:\n    volumes:\n      - /etc/letsencrypt:/etc/letsencrypt:ro\n' > "$cft/etc/postfix/compose.yml"
check "certbot users: a bind mount of the bare tree counts" certbot_users_contains postfix/compose.yml
printf 'LE_DIR=/etc/letsencrypt\n' > "$cft/etc/postfix/compose.yml"
check "certbot users: a bare LE_DIR=/etc/letsencrypt counts" certbot_users_contains postfix/compose.yml
printf 'old=/etc/letsencrypt-old/x\n' > "$cft/etc/postfix/compose.yml"
check "certbot users: /etc/letsencrypt-old is a different path" not certbot_users_contains postfix/compose.yml
rm -f "$cft/etc/postfix/compose.yml"
mkdir -p "$cft/state/kept/vhosts"
printf 'ssl_certificate /etc/letsencrypt/live/a/fullchain.pem;\n' > "$cft/state/kept/vhosts/a.conf.orig"
CERTBOT_EXTRA_ROOTS="$cft/state"
check "certbot users: a vhost backup in the state tree counts" \
  certbot_users_contains kept/vhosts/a.conf.orig
CERTBOT_EXTRA_ROOTS=""
check "certbot users: the setup.sh state tree is a default root" \
  grep -qF '"${STATE_DIR:-/var/lib/setup.sh}")' "$ROOT/lib/web.sh"
# fleet-update.sh keeps the checkout (and a dated previous one) and its run
# logs in /root: lib/web.sh, the changelog and the report lines all quote
# /etc/letsencrypt, and counting them kept certbot on every fleet host.
mkdir -p "$cft/home/ubuntu-setup-script/lib" "$cft/home/ubuntu-setup-script.20261120-1200/lib"
for d in "$cft/home/ubuntu-setup-script" "$cft/home/ubuntu-setup-script.20261120-1200"; do
  printf '#!/bin/bash\n' > "$d/setup.sh"
  printf 'le=/etc/letsencrypt/live\n' > "$d/lib/web.sh"
  printf 'certbot uses /etc/letsencrypt/renewal\n' > "$d/CHANGELOG.md"
done
printf 'certbot: kept; /etc/letsencrypt is still used by x\n' > "$cft/home/setup-optimize-20261120.log"
mkdir -p "$cft/home/server-configs-nginx/conf.d/templates"
printf 'events {}\n' > "$cft/home/server-configs-nginx/nginx.conf"
printf 'ssl_certificate /etc/letsencrypt/live/example.com/fullchain.pem;\n' \
  > "$cft/home/server-configs-nginx/conf.d/templates/sample_php.conf"
CERTBOT_EXTRA_ROOTS="$cft/home"
check "certbot users: project checkouts, nginx template trees and run logs are not consumers" \
  test -z "$(certbot_letsencrypt_users)"
# Only a directory with both setup.sh and lib/web.sh is a project copy.
mkdir -p "$cft/home/app/lib"
printf 'cert=/etc/letsencrypt/live/a/fullchain.pem\n' > "$cft/home/app/lib/web.sh"
check "certbot users: a lib/web.sh outside a project copy still counts" \
  certbot_users_contains app/lib/web.sh
CERTBOT_EXTRA_ROOTS=""
rm -rf "${cft:?}/home"
rm -rf "$cft/state"
out=$(CF_TLS_DRY_FULL=(); certbot_retire_if_unused 1)
check "certbot dry run: would purge and changes nothing" \
  bash -c 'grep -q "would be purged (certbot python3-certbot)" <<<"$1" && [[ -d $2 && ! -e $3 ]]' _ "$out" "$cft/le" "$apt_calls"
OPT_REPORT=(); rm -f "$apt_calls"
certbot_retire_if_unused 0
check "certbot: purges only the installed certbot packages" \
  test "$(cat "$apt_calls")" = "purge -y certbot python3-certbot"
moved_le=$(printf '%s\n' "${OPT_REPORT[@]}" | sed -nE 's/.*is kept in `([^`]*)`.*/\1/p')
check "certbot: the tree is kept under the backup root (not /tmp, which boot empties)" \
  bash -c '[[ ! -e $1 && $2 == "$3"/setup-letsencrypt-*-*/le && -f $2/renewal/direct.test.conf ]]' _ "$cft/le" "$moved_le" "$cft/backups"
check "certbot: the backup directory is private (0700)" \
  test "$(stat -c %a "$(dirname "$moved_le")")" = 700
apt-get() { printf '%s\n' "$*" >> "$apt_calls"; return 100; }
mkdir -p "$cft/le/renewal"
OPT_REPORT=(); rm -f "$apt_calls"
certbot_retire_if_unused 0
check "certbot: a failed purge puts the tree back" \
  bash -c '[[ -d $1/renewal ]] && printf "%s\n" "${@:2}" | grep -q "FAILED.. certbot purge"' _ "$cft/le" "${OPT_REPORT[@]}"
dpkg-query() { return 1; }
OPT_REPORT=()
certbot_retire_if_unused 0
check "certbot: not installed means nothing to report" test "${#OPT_REPORT[@]}" = 0
# The dry run counts a file as freed only when the simulated rewrite leaves
# no /etc/letsencrypt reference in it (site.conf keeps the direct block).
dpkg-query() {
  [[ $* == *python3-certbot-nginx* ]] && return 1
  printf 'certbot install ok installed\n'
}
nginx_dump() { printf '# configuration file %s:\n' "$cft/nginx/conf.d/site.conf"; cat "$cft/nginx/conf.d/site.conf"; }
out=$(cloudflare_tls_migrate "$cft/nginx" 1; certbot_retire_if_unused 1)
check "dry run: a file that keeps a certbot block still keeps certbot" \
  grep -q 'certbot: kept; .*site.conf' <<<"$out"
unset -f apt-get dpkg-query systemctl nginx_dump nginx_fail cf_tls_resolve cf_tls_probe certbot_users_contains cf_tls_docker
unset NGINX_BIN CERTBOT_DIR CERTBOT_ETC CERTBOT_EXTRA_ROOTS CERTBOT_WWW CERTBOT_BACKUP_ROOT CF_TEST_CODE
check "CF_SELF_SIGNED survives the --optimize pin reset" \
  bash -c 'printf "%s\n" "$@" | grep -qx CF_SELF_SIGNED' _ "${RESET_KEEP_PINS[@]}"
check "the migration runs only when nginx is active and the run is healthy" \
  bash -c 'grep -B1 "cloudflare_tls_migrate /etc/nginx 0" "$1" | grep -qF "if (( rc == 0 && active )); then"' _ "$ROOT/lib/service-optimizers.sh"

# --- Elasticsearch: the whole index in RAM (page cache + preload) ---
esram_plan() {
  (
    ESRAM_TOTAL=$1 ESRAM_STORE=$2 ESRAM_DB=${3:-62}
    mem_total_mb() { printf '%s' "$ESRAM_TOTAL"; }
    elasticsearch_data_size_mb() { printf '%s' "$ESRAM_STORE"; }
    elasticsearch_current_heap_mb() { printf '0'; }
    elasticsearch_operator_direct_mb() { printf '0'; }
    mariadb_data_size_mb() { printf '%s' "$ESRAM_DB"; }
    mariadb_current_pool_mb() { printf '0'; }
    OPT_DETECTED=(nginx php:8.5 mariadb elastic)
    plan_memory_budget >/dev/null 2>&1
    printf 'preload=%s cache=%s free=%s php=%s maria=%s es=%s\n' \
      "$OPT_ES_PRELOAD" "$OPT_ES_CACHE_MB" "$OPT_ES_CACHE_FREE_MB" "$OPT_PHP_BUDGET_MB" \
      "$OPT_MARIADB_BUDGET_MB" "$OPT_ES_BUDGET_MB"
  )
}
ES_YML="$TMP/es-none.yml"
out=$(esram_plan 64187 7166)
check "ES in RAM: a 7 GB index on 64 GB is preloaded" grep -q '^preload=1 cache=7166 ' <<<"$out"
out=$(esram_plan 64187 60000)
check "ES in RAM: a 60 GB index on 64 GB is not preloaded" grep -q '^preload=0 cache=60000 ' <<<"$out"
base=$(esram_plan 16384 0 2000); with=$(esram_plan 16384 5000 2000)
check "ES in RAM: the index comes off PHP's share, never MariaDB's" \
  test "$(sed -E 's/.* maria=([0-9]+).*/\1/' <<<"$base")" = "$(sed -E 's/.* maria=([0-9]+).*/\1/' <<<"$with")"
check "ES in RAM: no index means no reservation" grep -q '^preload=0 cache=0 ' <<<"$base"
check "ES credit: only the unbooked direct share is counted (heap 512, credit 400)" \
  test "$(es_direct_credit_used_mb 512 0 0 400)" = 256
check "ES credit: never more than the credit" test "$(es_direct_credit_used_mb 2048 0 0 400)" = 400
check "ES credit: fully booked direct uses none of it" test "$(es_direct_credit_used_mb 2048 0 1024 400)" = 0
# Hysteresis: 5% growth room to switch on, the index alone to stay on.
check "ES preload: off, 9600 of 10000 free is not switched on (needs +5%)" not es_preload_fits 9600 10000 0
check "ES preload: off, 9500 of 10000 free is switched on (+5% fits)" es_preload_fits 9500 10000 0
check "ES preload: on, 9500 of 10000 free stays on (no restart flip)" es_preload_fits 9500 10000 1
check "ES preload: off, 9000 of 10000 free is switched on" es_preload_fits 9000 10000 0
check "ES preload: on, 10001 of 10000 free is switched off" not es_preload_fits 10001 10000 1
check "ES preload: an empty index is never preloaded" not es_preload_fits 0 10000 1
printf '# BEGIN setup.sh optimize\nindex.store.preload: ["*"]\n# END setup.sh optimize\n' > "$TMP/es-on.yml"
check "ES preload: the live managed block is read for the hysteresis" \
  env ES_YML="$TMP/es-on.yml" bash -c "$(declare -f elasticsearch_preload_active); elasticsearch_preload_active"
printf 'index.store.preload: ["*"]\n# BEGIN setup.sh optimize\n#index.store.preload: ["*"]\n# END setup.sh optimize\n' > "$TMP/es-off.yml"
check "ES preload: a commented or unmanaged preload line does not count" \
  env ES_YML="$TMP/es-off.yml" bash -c "$(declare -f elasticsearch_preload_active); elasticsearch_preload_active; [[ \$? -ne 0 ]]"
unset ES_YML
esyml="$TMP/es-preload.yml"
printf 'cluster.name: x\nindex.store.preload: ["nvd"]\n' > "$esyml"
OPT_ES_PRELOAD=0 elasticsearch_write_performance_block "$esyml"
check "ES yml: an operator preload line is left alone when ours is not written" \
  grep -qxF 'index.store.preload: ["nvd"]' "$esyml"
elasticsearch_strip_managed "$esyml"
OPT_ES_PRELOAD=1 elasticsearch_write_performance_block "$esyml"
check "ES yml: preload [\"*\"] is written in the managed block" \
  bash -c 'sed -n "/# BEGIN setup.sh optimize/,/# END setup.sh optimize/p" "$1" | grep -qxF "index.store.preload: [\"*\"]"' _ "$esyml"
check "ES yml: the operator preload line is commented out when ours replaces it" \
  grep -qxF '#index.store.preload: ["nvd"]' "$esyml"
# A hand-managed node that binds with http.host and has no network.host keeps
# its listener; commenting it silently moved the node to localhost.
esbind="$TMP/es-adopted-bind.yml"
printf 'http.host: 0.0.0.0\ntransport.host: 0.0.0.0\n' > "$esbind"
elasticsearch_write_performance_block "$esbind"
check "ES yml: an adopted http.host bind is kept without network.host" \
  grep -qx 'http.host: 0.0.0.0' "$esbind"
check "ES yml: an adopted transport.host bind is kept without network.host" \
  grep -qx 'transport.host: 0.0.0.0' "$esbind"
esbind2="$TMP/es-managed-bind.yml"
printf 'network.host: 0.0.0.0\nhttp.host: 0.0.0.0\n' > "$esbind2"
elasticsearch_write_performance_block "$esbind2"
check "ES yml: http.host is commented when network.host controls the bind" \
  grep -qx '#http.host: 0.0.0.0' "$esbind2"


# ---------------------------------------------------------------------------
# Post-nginx PHP refresh: a clean pass reports nothing (the max_children
# summary used to repeat under the Elasticsearch section of a live report)
# ---------------------------------------------------------------------------
refresh_case() {
  local stub_dirty=$1
  (
    eval "$(sed -n '/^php_refresh_after_nginx() {/,/^}/p' "$ROOT/lib/service-optimizers.sh")"
    REPORT_LINES=()
    opt_report() { REPORT_LINES+=("$*"); }
    warn() { :; }
    php_fpm_versions() { printf '8.5\n'; }
    tune_reset_changes() { TUNE_CHANGES=(); TUNE_DIRTY=0; }
    tune_php_fpm_version() {
      TUNE_CHANGES+=("PHP 8.5: max_children=8 (hardware target)")
      if (( stub_dirty )); then TUNE_CHANGES+=("PHP 8.5: ini [PATH=] section rewritten"); TUNE_DIRTY=1; fi
      return 0
    }
    systemctl() { return 0; }
    OPT_PHP_OK=1
    php_refresh_after_nginx opt_report "- " 2>&1
    printf '%s\n' "${REPORT_LINES[@]}"
  )
}
check "post-nginx refresh: a clean pass prints nothing and reloads nothing" \
  test -z "$(refresh_case 0 | sed '/^$/d')"
out=$(refresh_case 1)
check "post-nginx refresh: a changing pass reports under its own PHP heading and reloads" \
  bash -c 'grep -qx "## PHP 8.5 (post-nginx refresh)" <<<"$1" && grep -q "section rewritten (post-nginx refresh)" <<<"$1" && grep -q "PHP 8.5: reloaded after the post-nginx ini refresh" <<<"$1"' _ "$out"
# --- audit 1.21.58: planner

# A refresh rejected by php-fpm -t is rolled back to what the PHP pass wrote,
# not left on disk for the next restart (s2).  The helper hard-codes
# /etc/php/<ver>; a relative version walks out to a scratch tree, which needs
# /etc/php to exist for path resolution.
if [[ -d /etc/php ]]; then
  refresh_dir="$TMP/php-refresh"
  mkdir -p "$refresh_dir/fpm/pool.d"
  printf 'pm.max_children = 16\n' > "$refresh_dir/fpm/pool.d/www.conf"
  refresh_ver="../..${refresh_dir}"
  out=$(
    eval "$(sed -n '/^php_refresh_after_nginx() {/,/^}/p' "$ROOT/lib/service-optimizers.sh")"
    REPORT_LINES=()
    opt_report() { REPORT_LINES+=("$*"); }
    warn() { :; }
    php_fpm_versions() { printf '%s\n' "$refresh_ver"; }
    tune_reset_changes() { TUNE_CHANGES=(); TUNE_DIRTY=0; }
    tune_php_fpm_version() {
      printf 'pm.max_children = broken\n' > "$refresh_dir/fpm/pool.d/www.conf"
      printf 'x\n' > "$refresh_dir/fpm/pool.d/new.conf"
      return 1
    }
    systemctl() { return 0; }
    OPT_PHP_OK=1
    php_refresh_after_nginx opt_report "- " >/dev/null 2>&1 || true
    printf '%s\n' "${REPORT_LINES[@]}"
  )
  check "post-nginx refresh: a rejected pool is restored to the PHP pass result" \
    grep -qxF 'pm.max_children = 16' "$refresh_dir/fpm/pool.d/www.conf"
  check "post-nginx refresh: a file the failed refresh created is moved out" \
    test ! -e "$refresh_dir/fpm/pool.d/new.conf"
  check "post-nginx refresh: the failure is reported as rolled back" \
    bash -c 'grep -q "rolled back to the PHP pass result" <<<"$1"' _ "$out"
else
  t_skip "post-nginx refresh rollback (no /etc/php on this host)"
fi

# --- audit 1.21.60: forwarded headers, security headers, cache hygiene

# A direct client must not choose what PHP believes about its address or
# scheme: the raw X-Forwarded-*/X-Real-IP headers used to pass through.
check_tree "PHP forwarded headers: X-Forwarded-Host is the normalised host" \
  grep -q 'fastcgi_param HTTP_X_FORWARDED_HOST  \$php_http_host;' "$NGINX_TREE/snippets/fastcgi-php-common.conf"
check_tree "PHP forwarded headers: X-Real-IP is set from the trusted map" \
  grep -q 'fastcgi_param HTTP_X_REAL_IP         \$php_x_real_ip;' "$NGINX_TREE/snippets/fastcgi-php-common.conf"
check_tree "PHP forwarded headers: Forwarded/X-HTTP-Method-Override are blanked" \
  bash -c 'grep -q "HTTP_FORWARDED" "$1/snippets/fastcgi-php-common.conf" && grep -q "HTTP_X_HTTP_METHOD_OVERRIDE" "$1/snippets/fastcgi-php-common.conf"' _ "$NGINX_TREE"
check_tree "PHP forwarded headers: only declared/local peers are trusted" \
  grep -q 'map "\$realip_remote_addr" \$trusted_forwarder' "$NGINX_TREE/http.d/https_map.conf"
check_tree "Flarum: both PHP locations keep X-Frame-Options" \
  test "$(grep -c 'security/x-frame-options.conf' "$NGINX_TREE/h5bp/php_flarum.conf")" -ge 2
check_tree "XenForo static assets: the location keeps CORS and the security set" \
  bash -c 'grep -q "cross-origin/requests.conf" "$1/h5bp/location/xf_static_assets.conf" && grep -q "security/x-frame-options.conf" "$1/h5bp/location/xf_static_assets.conf"' _ "$NGINX_TREE"
check_tree "Chevereto media: sendfile is not disabled and expires adds no second header" \
  bash -c '! grep -q "sendfile off" "$1/conf.d/templates/sample_chev.conf" && grep -q "expires off;" "$1/conf.d/templates/sample_chev.conf"' _ "$NGINX_TREE"
check_tree "XenForo proxy endpoints: a one-shot query is not stored" \
  grep -q 'fastcgi_cache_min_uses  2;' "$NGINX_TREE/h5bp/php_xf_proxy.conf"
check_tree "cache paths reserve filesystem headroom (min_free)" \
  bash -c 'for f in "$1"/http.d/*cache*.conf; do grep -q "cache_path" "$f" || continue; grep -q "min_free=" "$f" || { echo "$f"; exit 1; }; done' _ "$NGINX_TREE"

# The unknown-cookie rule (1.21.61): extract the negative-lookahead regex from
# the map and prove both directions -- known page-neutral cookies keep the
# cache, anything else bypasses.
guest_cookie_re=$(awk '/map \$http_cookie \$guest_cookie_unlisted/ { f = 1; next }
  f && /^[[:space:]]*"~/ && !/\\x00-/ { sub(/^[[:space:]]*"~/, ""); sub(/"[[:space:]]*1;$/, ""); print; exit }' \
  "$NGINX_TREE/http.d/fastcgi_cache.conf")
check_tree "guest cache: the unknown-cookie map exists" test -n "$guest_cookie_re"
guest_cookie_allowed() { ! perl -e 'exit(($ARGV[1] =~ /$ARGV[0]/i) ? 0 : 1)' "$guest_cookie_re" "$1"; }
guest_cookie_unknown() { ! guest_cookie_allowed "$1"; }
check_tree "guest cache: analytics-only cookies stay page-neutral" \
  guest_cookie_allowed '_ga=GA1.1.1.1; _fbp=fb.1.1.1; _hjSessionUser_1=x'
check_tree "guest cache: WordPress guest cookies stay page-neutral" \
  guest_cookie_allowed 'wordpress_test_cookie=WP%20Cookie%20check; comment_author_abc=me'
check_tree "guest cache: XenForo CSRF and key cookies stay page-neutral" \
  guest_cookie_allowed 'xf_csrf=abc; xf_style_id=2; xf_language_id=1'
# 1.6.58: the control-character rule, evaluated with Perl like the allowlist.
guest_cc_re=$(awk '/map \$http_cookie \$guest_cookie_unlisted/ { f = 1; next }
  f && /^[[:space:]]*"~/ && /\\x00-/ { sub(/^[[:space:]]*"~/, ""); sub(/"[[:space:]]*1;$/, ""); print; exit }' \
  "$NGINX_TREE/http.d/fastcgi_cache.conf")
guest_cc_hit() { perl -e 'exit(($ARGV[1] =~ /$ARGV[0]/) ? 0 : 1)' "$guest_cc_re" "$1"; }
check_tree "guest cache: a vertical tab before a cookie name is caught" guest_cc_hit $'_ga=1;\vxf_language_id=2'
check_tree "guest cache: a form feed before a cookie name is caught" guest_cc_hit $'\fsso_token=abc'
check_tree "guest cache: plain and TAB-separated cookies are not caught" \
  not guest_cc_hit $'_ga=GA1.1.1.1; _fbp=fb.1;\txf_csrf=abc'
check_tree "guest cache: an unknown cookie is a bypass" \
  guest_cookie_unknown 'plugin_session=abc'
check_tree "guest cache: an unknown cookie beside analytics is a bypass" \
  guest_cookie_unknown '_ga=GA1.1.1.1; sso_token=abc'
check_tree "guest cache: PHPSESSID is not a page-neutral cookie" \
  guest_cookie_unknown 'PHPSESSID=abc'
check_tree "guest cache: a folded PHPSESSID is not page-neutral either" \
  guest_cookie_unknown 'PHP.SESSID=abc'
# The front-proxy XenForo cache (1.21.66): 1.6.54 put the default-deny rule
# on every FastCGI cache but missed proxy_cache, so a member page fetched
# with an SSO/add-on cookie was stored for guests.  Every proxy_cache gate
# in the tree must carry it, on both the store and the lookup side.
check_tree "proxy guest cache: XenForo proxy never stores an unknown-cookie request" \
  grep -qE '^proxy_no_cache .*\$guest_cookie_unlisted' "$NGINX_TREE/h5bp/xf_proxy_pass.conf"
check_tree "proxy guest cache: XenForo proxy never answers an unknown-cookie request from cache" \
  grep -qE '^proxy_cache_bypass .*\$guest_cookie_unlisted' "$NGINX_TREE/h5bp/xf_proxy_pass.conf"
# h5bp/anubis/ is not a page cache: its proxy_cache keeps Anubis's verdict on
# the pass cookie (1.7.10), keyed by the cookie and the address.
check_tree "proxy guest cache: every proxy_no_cache/proxy_cache_bypass carries the cookie allowlist" \
  bash -c 'bad=$(grep -rhE --exclude-dir=anubis "^[[:space:]]*proxy_(no_cache|cache_bypass)[[:space:]]" "$1/h5bp" "$1/conf.d" | grep -v guest_cookie_unlisted || true); [[ -z $bad ]] || { printf "%s\n" "$bad"; exit 1; }' _ "$NGINX_TREE"
check_tree "Anubis verdict cache: never looked up or stored without a pass cookie" \
  bash -c 'b=$(cat "$1/h5bp/anubis/locations.conf"); [[ $b == *"proxy_no_cache \$anubis_pass_none;"* && $b == *"proxy_cache_bypass \$anubis_pass_none;"* && $b == *"proxy_cache_valid any 0;"* ]]' _ "$NGINX_TREE"
# 1.7.8: an AJAX request (X-Requested-With) is neither stored nor answered by
# the front-proxy cache, as on the FastCGI path (the key has no header in it).
check_tree "proxy guest cache: XenForo proxy never stores an XHR request" \
  grep -qE '^proxy_no_cache .*\$xf_xhr' "$NGINX_TREE/h5bp/xf_proxy_pass.conf"
check_tree "proxy guest cache: XenForo proxy never answers an XHR request from cache" \
  grep -qE '^proxy_cache_bypass .*\$xf_xhr' "$NGINX_TREE/h5bp/xf_proxy_pass.conf"
# 1.7.8: only the systemd-resolved stub (nginx rotates through listed
# resolvers instead of failing over, so public ones bypassed the stub).
check_tree "nginx.conf: the resolver is the systemd-resolved stub only" \
  grep -qxE 'resolver 127\.0\.0\.53;' "$NGINX_TREE/nginx.conf"

# ---------------------------------------------------------------------------
# nginx tree: no per-request PCRE hidden in an `if`
# ---------------------------------------------------------------------------
# An `if` is only cheap when its condition is a 0/1 variable test: `return`
# runs in the rewrite phase and a map cannot express "return only when true".
# A regex or a string comparison in the condition is evaluated for the whole
# request, so every one of those must be justified.  After 1.21.62 the only
# remaining tests are the 0/1 flags and one exact-string compare (the
# Chevereto front-controller redirect), and the sample template.
check_tree "no regex condition in a shipped if" \
  bash -c '! grep -rnE "^[[:space:]]*if[[:space:]]*\([^)]*[[:space:]]~" "$1" --include="*.conf" | grep -v "/templates/"' _ "$NGINX_TREE"
check_tree "the Chevereto redirect is a string compare" \
  grep -qxF 'if ($request_uri = "$uri$is_args$args") { return 301 /$is_args$args; }' "$NGINX_TREE/h5bp/php_chev_cache.conf"
check_tree "the Chevereto redirect carries no regex in the non-cached include" \
  bash -c '! grep -q "request_uri ~" "$1/h5bp/php_chev.conf"' _ "$NGINX_TREE"
check_tree "no unix: peer is trusted for forwarded headers" \
  bash -c '! grep -qE "^[[:space:]]*\"unix:" "$1/http.d/https_map.conf"' _ "$NGINX_TREE"
# 1.6.58: PHP strips \v/\f before a cookie name, the allowlist regex and
# nginx's $cookie_* did not; a Cookie header with a control character is
# unlisted, and that rule is the first regex of the map.
check_tree "a Cookie header with a control character is never guest-cacheable" \
  bash -c 'awk "/^map \\\$http_cookie \\\$guest_cookie_unlisted/{f=1} f && /\"~/{print; exit}" "$1/http.d/fastcgi_cache.conf" | grep -qF "\"~[\\x00-\\x08\\x0a-\\x1f\\x7f]\" 1;"' _ "$NGINX_TREE"
check_tree "the XenForo proxy cache never stores an origin 403 or 429" \
  bash -c 'a=$(grep -n "proxy_cache_valid *403 429 0s;" "$1/h5bp/xf_proxy_pass.conf" | cut -d: -f1); b=$(grep -n "proxy_cache_valid *any" "$1/h5bp/xf_proxy_pass.conf" | cut -d: -f1); [[ -n $a && -n $b && $a -lt $b ]]' _ "$NGINX_TREE"
check_tree "the credential limiter keys IPv6 clients per /64" \
  bash -c 'grep -qF "\"~(?s)^(?<login_v6_net>.{8}).{8}\\z\" \$login_v6_net;" "$1/http.d/limit_req.conf" && grep -qE "^ *default +\\\$limit_req_login_addr;" "$1/http.d/limit_req.conf"' _ "$NGINX_TREE"

# 1.6.59: PHP URL-decodes cookie values, nginx's $cookie_* does not, so an
# encoded style/language value rendered that style/language under the default
# guest key.  Run the shipped $xf_guest_cookie patterns (Perl, as PCRE) on the
# attack cookies and on the ones that must stay cacheable.
xf_guest_cookie_hits() { # cookie -> 1 when any shipped pattern matches
  /usr/bin/env perl -e '
    my ($f, $ck) = @ARGV; open my $h, "<", $f or exit 2; my $in = 0;
    while (<$h>) {
      $in = 1 if /^map \$http_cookie \$xf_guest_cookie\b/; next unless $in;
      last if /^\}/;
      if (/^\s*"(~\*?)(.*)"\s+1;/) { my ($m, $re) = ($1, $2); $re =~ s/\\\\/\\/g;
        if ($m eq "~*" ? $ck =~ /$re/i : $ck =~ /$re/) { print 1; exit } }
    }
    print 0;' "$NGINX_TREE/http.d/fastcgi_cache.conf" "$1"
}
xf_ck_all() { # expected cookie... -> 0 when every cookie gives EXPECTED
  local expected=$1 c; shift
  for c in "$@"; do [[ $(xf_guest_cookie_hits "$c") == "$expected" ]] || { echo "unexpected for: $c"; return 1; }; done
}
check_tree "an encoded XenForo language/style cookie value is never guest-cacheable" \
  xf_ck_all 1 "xf_language_id=%32" "_ga=1; xf_language_id=+2" "xf_style_id=2%20" "xf_style_id=2 " "xf_style_variation=%61lternate" "a=1;xf_style_variation=x.y"
check_tree "well-formed XenForo language/style cookies stay guest-cacheable" \
  xf_ck_all 0 "xf_language_id=2" "_ga=1; xf_style_id=12; xf_style_variation=alternate" "xf_style_variation=dark_mode-2" "xf_csrf=abc%3D"
check_tree "WordPress refuses PHP inside plugin/theme vendor/ and node_modules/" \
  grep -qF '|/wp-content/(?:plugins|themes|mu-plugins)/(?:.*/)?(?:vendor|node_modules)/.*\.ph(?:p|tml|ar)(?:/|$)|' "$NGINX_TREE/h5bp/location/security_wp.conf"
check_tree "WooCommerce and EDD protected downloads are internal-only" \
  bash -c 'grep -qE "^location \^~ /wp-content/uploads/woocommerce_uploads/ \{ internal; \}" "$1" && grep -qE "^location \^~ /wp-content/uploads/edd/ \{ internal; \}" "$1"' _ "$NGINX_TREE/h5bp/wordpress.conf"
check_tree "no proxy path forwards the client's own X-Forwarded-For" \
  bash -c '! grep -rnE "X-Forwarded-For[[:space:]]+\\\$proxy_add_x_forwarded_for" "$1/h5bp" "$1/conf.d" && grep -qE "^map \\\$trusted_forwarder \\\$proxy_x_forwarded_for" "$1/http.d/https_map.conf"' _ "$NGINX_TREE"
unset -f xf_guest_cookie_hits xf_ck_all
# 1.22.41: only the front controller feeds the XenForo guest cache, an AJAX
# request never does, and a response that starts a session is never stored.
check_tree "XenForo: only = /index.php hands guests to the cache (no 418 in the generic .php location)" \
  bash -c '[[ $(grep -c "return 418" "$1") == 1 ]] && awk "/^location = \\/index\\.php/{f=1} f&&/return 418/{ok=1} /^}/{f=0} END{exit !ok}" "$1"' _ "$NGINX_TREE/h5bp/php_xf.conf"
check_tree "XenForo: X-Requested-With keeps a request out of the guest cache" \
  bash -c 'grep -qF "map \$http_x_requested_with \$xf_xhr" "$1" && grep -qF ":\$xf_xhr:\$req_encoded_path\" \$xf_guest_cacheable" "$1" && grep -qF "\"1:0:0:0:0:0\" 1;" "$1"' _ "$NGINX_TREE/http.d/fastcgi_cache.conf"
xf_set_cookie_session() { # Set-Cookie value -> 1 when the shipped map flags it
  /usr/bin/env perl -e '
    my ($f, $v) = @ARGV; open my $h, "<", $f or exit 2; my $in = 0;
    while (<$h>) {
      $in = 1 if /^map \$upstream_http_set_cookie \$xf_upstream_session\b/; next unless $in;
      last if /^\}/;
      if (/^\s*"~\*(.*)"\s+1;/) { my $re = $1; if ($v =~ /$re/i) { print 1; exit } }
    }
    print 0;' "$NGINX_TREE/http.d/fastcgi_cache.conf" "$1"
}
xf_sc_all() { # expected value... -> 0 when every Set-Cookie value gives EXPECTED
  local expected=$1 v; shift
  for v in "$@"; do [[ $(xf_set_cookie_session "$v") == "$expected" ]] || { echo "unexpected for: $v"; return 1; }; done
}
check_tree "XenForo: a response setting xf_session, xf_user or tfa_trust is never stored" \
  xf_sc_all 1 "xf_session=abc; path=/; httponly" "xf_csrf=x; path=/, xf_user=1%2Cabc; path=/" "forum_tfa_trust=z; path=/"
check_tree "XenForo: xf_csrf and analytics cookies alone keep the response cacheable" \
  xf_sc_all 0 "xf_csrf=abc; path=/; secure" "_ga=1; path=/"
check_tree "XenForo: the session guard is in fastcgi_no_cache" \
  grep -qE '^fastcgi_no_cache .*\$xf_upstream_session;' "$NGINX_TREE/h5bp/php_xf.conf"
unset -f xf_set_cookie_session xf_sc_all

# 1.21.67: the closing --optimize pass of --domain ran inside run_service's
# subshell (paused web tier invisible to on_exit, set -e suspended by
# `|| warn`) and reset the explicit sizes of the same install run.
check "create_domains no longer runs the optimizer itself" \
  bash -c '! sed -n "/^create_domains()/,/^}/p" "$1" | grep -q "run_optimize"' _ "$ALL_SRC"
main_body=$(sed -n '/^main()/,/^}/p' "$ALL_SRC")
check "main runs the post-domain pass as a plain call after the summary" \
  bash -c 's=$(grep -n "print_summary || summary_ok=0" <<<"$1" | cut -d: -f1); p=$(grep -nx "  run_post_domain_optimize" <<<"$1" | cut -d: -f1); [[ -n $s && -n $p && $p -gt $s ]]' _ "$main_body"
run_service_body=$(sed -n '/^run_service()/,/^}/p' "$ALL_SRC")
check "run_service's subshell traps signals and resumes a paused web tier" \
  bash -c 'grep -q "trap run_service_exit_guard EXIT" <<<"$1" && grep -qF "trap \"\$hup_action\" HUP" <<<"$1"' _ "$run_service_body"
# An ignored HUP (--upgrade-php while PHP is replaced) must stay ignored in
# the installer subshell and in what it execs; otherwise HUP ends the step.
hup_probe() { kill -HUP "$BASHPID"; : > "$TMP/hup-alive"; }
rm -f "$TMP/hup-alive"
( trap '' HUP; run_service hupprobe hup_probe ) >/dev/null 2>&1 || true
check "run_service keeps an inherited HUP ignore" test -e "$TMP/hup-alive"
if [[ $(trap -p HUP) == "trap -- '' SIGHUP" ]]; then
  # Started under nohup: HUP was ignored on entry and cannot be trapped.
  t_skip "run_service ends a step on HUP (suite runs with HUP ignored)"
else
  rm -f "$TMP/hup-alive"
  ( run_service hupprobe hup_probe ) >/dev/null 2>&1 || true
  check "run_service still ends a step on HUP when it is not ignored" test ! -e "$TMP/hup-alive"
fi
unset -f hup_probe
saved_pdo_fns=$(declare -f run_optimize info 2>/dev/null || true)
pdo_seen=""
run_optimize() { pdo_seen="optimize=$OPTIMIZE keep=$OPT_KEEP_EXPLICIT"; }
info() { :; }
# shellcheck disable=SC2154  # associative key, not a variable
SVC_STATUS=([domain]=OK)
ENABLED=([domain]=1 [php]=1)
OPTIMIZE=0; OPT_KEEP_EXPLICIT=0
run_post_domain_optimize
check "an install + domain run keeps its explicit sizes in the closing pass" \
  test "$pdo_seen" = "optimize=1 keep=1"
check "the closing pass leaves OPTIMIZE and the keep flag cleared" \
  test "$OPTIMIZE$OPT_KEEP_EXPLICIT" = 00
ENABLED=([domain]=1); pdo_seen=""
run_post_domain_optimize
check "a domain-only run resets the profile like --optimize" \
  test "$pdo_seen" = "optimize=1 keep=0"
# shellcheck disable=SC2154  # associative key, not a variable
SVC_STATUS=([domain]=FAILED); pdo_seen=""
run_post_domain_optimize
check "a failed domain step skips the closing pass" test -z "$pdo_seen"
# shellcheck disable=SC2154  # associative key, not a variable
SVC_STATUS=([domain]=OK); pdo_seen=""
SETUP_DOMAIN_OPTIMIZE=0 run_post_domain_optimize
check "SETUP_DOMAIN_OPTIMIZE=0 skips the closing pass" test -z "$pdo_seen"
unset -f run_optimize info
eval "$saved_pdo_fns"
ENABLED=(); SVC_STATUS=(); OPTIMIZE=0


# ---- 1.21.67 round-2 fixes: /etc/hosts newline + 127.0.1.1 lines, ES sysctl purge
# /etc/hosts across --basic + --purge basic: a provider file without a final
# newline must stay without one (awk terminates every record it prints), and
# every original 127.0.1.1 line must come back, not only the first (--basic
# collapses duplicates into one).
hf=$TMP/hosts-nonl
printf '127.0.0.1\tlocalhost\n127.0.1.1\torig orig\n::1\tip6-localhost' > "$hf"
cp "$hf" "$TMP/hosts-nonl.orig"
hosts_set_loopback_line "$hf" "$(printf '127.0.1.1\tnew-host')"
check "hosts: a file without a final newline does not gain one" \
  test -n "$(tail -c 1 "$hf")"
hosts_set_loopback_line "$hf" "$(printf '127.0.1.1\torig orig')"
check "hosts: no-final-newline file round-trips byte for byte" \
  cmp -s "$hf" "$TMP/hosts-nonl.orig"
printf '127.0.0.1\tlocalhost' > "$hf"
hosts_set_loopback_line "$hf" "$(printf '127.0.1.1\tnew-host')"
hosts_set_loopback_line "$hf" ""
check "hosts: append then remove on a no-final-newline file restores it" \
  test "$(od -An -c "$hf" | tr -d ' \n')" = "127.0.0.1\\tlocalhost"
printf '127.0.0.1\tlocalhost\n' > "$hf"
hosts_set_loopback_line "$hf" "$(printf '127.0.1.1\tnew-host')"
check "hosts: a file with a final newline still ends with one" \
  test "$(tail -c 1 "$hf" | od -An -c | tr -d ' ')" = '\n'
printf '127.0.0.1\tlocalhost\n127.0.1.1\tx\n' > "$hf"
hosts_set_loopback_line "$hf" "$(printf '127.0.1.1\ta\\\\b\n127.0.1.1\tc')" || true
check "hosts: a multi-line LINE goes in at one position, backslashes kept" \
  test "$(cat "$hf")" = "$(printf '127.0.0.1\tlocalhost\n127.0.1.1\ta\\\\b\n127.0.1.1\tc')"
: > "$hf"
hosts_set_loopback_line "$hf" ""
check "hosts: an empty file stays empty" test ! -s "$hf"

# The purge_basic hosts block, run against scratch copies of /etc/hosts and
# the backup.
hosts_purge_block=$(sed -n '/^purge_basic()/,/^}/p' "$ALL_SRC" \
  | sed -n '/hosts\.recorded" && -f/,/^  fi$/p')
check "purge: the hosts restore block was found" test -n "$hosts_purge_block"
hosts_purge_sim() {
  # BACKUP_DIR is readonly in setup.sh: point the block at the scratch
  # backup by substitution, like /etc/hosts.
  # shellcheck disable=SC2034  # both are read by the eval-ed block
  local hb_dir=$1 live=$2 blk=$hosts_purge_block
  blk=${blk//\$\{BACKUP_DIR\}/\$hb_dir}
  eval "${blk//\/etc\/hosts/\"\$live\"}"
}
hb=$TMP/hosts-backup
mkdir -p "$hb"
printf 'present\n' > "$hb/hosts.recorded"
printf '127.0.0.1\tlocalhost\n127.0.1.1\tone one\n# provider\n127.0.1.1\ttwo\n::1\tip6' > "$hb/hosts"
hf=$TMP/hosts-live
cp "$hb/hosts" "$hf"
hosts_set_loopback_line "$hf" "$(printf '127.0.1.1\tnew-host')"
check "purge sim: --basic left a single 127.0.1.1 line" \
  test "$(grep -c '^127\.0\.1\.1' "$hf")" = 1
hosts_purge_sim "$hb" "$hf" >/dev/null 2>&1
check "purge: an otherwise untouched hosts file comes back byte for byte (all 127.0.1.1 lines)" \
  cmp -s "$hf" "$hb/hosts"
# cloud-init (manage_etc_hosts: localhost) rewrites the file at the first boot
# after the rename and leaves a blank line; that alone must not cost the
# byte-for-byte restore (it was one byte of drift per install + purge).
cp "$hb/hosts" "$hf"
hosts_set_loopback_line "$hf" "$(printf '127.0.1.1\tnew-host')"
printf '\n\n' >> "$hf"
hosts_purge_sim "$hb" "$hf" >/dev/null 2>&1
check "purge: a blank line added after the install still restores byte for byte" \
  cmp -s "$hf" "$hb/hosts"
cp "$hb/hosts" "$hf"
hosts_set_loopback_line "$hf" "$(printf '127.0.1.1\tnew-host')"
printf '\n192.0.2.9\tadded-later' >> "$hf"
hosts_purge_sim "$hb" "$hf" >/dev/null 2>&1
check "purge: a later entry survives the restore" grep -q 'added-later' "$hf"
check "purge: every original 127.0.1.1 line is back when other entries changed" \
  test "$(grep '^127\.0\.1\.1' "$hf")" = "$(printf '127.0.1.1\tone one\n127.0.1.1\ttwo')"
check "purge: the edited file keeps its no-final-newline state" \
  test -n "$(tail -c 1 "$hf")"

# --purge elastic retires the vm.max_map_count drop-in that
# ensure_es_max_map_count records for exactly that purpose.
elastic_purge_body=$(sed -n '/^purge_elastic()/,/^}/p' "$ALL_SRC")
check "purge elastic restores /etc/sysctl.d/99-elasticsearch.conf" \
  grep -qF 'restore_original /etc/sysctl.d/99-elasticsearch.conf sysctl.d-99-elasticsearch.conf' <<<"$elastic_purge_body"
check "the elasticsearch drop-in is recorded under the same name" \
  grep -qF 'record_original "$f" sysctl.d-99-elasticsearch.conf' "$ALL_SRC"

# ---- 1.21.67: --upgrade-php post-nginx refresh, dry-run pool split, JIT comment, sid_* gate
# ---------------------------------------------------------------------------
# --upgrade-php post-nginx refresh, dry-run PHP pool split, JIT threshold
# comment, PHP 8.4 session-ID deprecations
# ---------------------------------------------------------------------------
# php_refresh_after_nginx() is gated on OPT_PHP_OK; php_upgrade_optimize must
# set it before the PHP pass (as run_optimize does) and clear it on failure.
php_upgrade_ok_probe=$(
  detect_installed_services() { :; }
  plan_memory_budget() { :; }
  verify_optimized_services() { :; }
  info() { :; }
  warn() { :; }
  stub_reset_called=0
  reset_operator_overrides() { stub_reset_called=1; }
  probe_during='unset'
  stub_workers_seen='unset'
  optimize_php_services() { probe_during=${OPT_PHP_OK:-unset}; stub_workers_seen=${SETUP_PHP_WORKERS_PER_CPU:-unset}; return 0; }
  OPT_PHP_OK=0
  export SETUP_PHP_WORKERS_PER_CPU=2
  php_upgrade_optimize >/dev/null 2>&1 || true
  printf 'during=%s\n' "$probe_during"
  printf 'workers_env=%s\n' "$stub_workers_seen"
  printf 'reset=%s\n' "$stub_reset_called"
  printf 'after_ok=%s\n' "$OPT_PHP_OK"
  optimize_php_services() { return 1; }
  php_upgrade_optimize >/dev/null 2>&1 || true
  printf 'after_fail=%s\n' "$OPT_PHP_OK"
)
check "--upgrade-php sets OPT_PHP_OK before the PHP pass" \
  grep -qx 'during=1' <<<"$php_upgrade_ok_probe"
check "--upgrade-php ignores tuning environment like --optimize (SETUP_PHP_WORKERS_PER_CPU)" \
  grep -qx 'workers_env=unset' <<<"$php_upgrade_ok_probe"
check "--upgrade-php resets recorded pins like --optimize" \
  grep -qx 'reset=1' <<<"$php_upgrade_ok_probe"
check "--upgrade-php keeps OPT_PHP_OK=1 after a clean PHP pass" \
  grep -qx 'after_ok=1' <<<"$php_upgrade_ok_probe"
check "--upgrade-php clears OPT_PHP_OK when the PHP pass fails" \
  grep -qx 'after_fail=0' <<<"$php_upgrade_ok_probe"
php_upgrade_opt_body=$(sed -n '/^php_upgrade_optimize()/,/^}/p' "$ALL_SRC")
check "php_upgrade_optimize sets OPT_PHP_OK=1 ahead of optimize_php_services" \
  test "$(awk '/OPT_PHP_OK=1/{s=NR} /if optimize_php_services/{o=NR} END{print (s && o && s < o) ? "ok" : "bad"}' <<<"$php_upgrade_opt_body")" = ok

# The dry-run preview must split the pool exactly like tune_php_fpm_version.
optimize_plan_body=$(sed -n '/^optimize_plan()/,/^}/p' "$ALL_SRC")
check "optimize_plan counts running PHP-FPM versions" \
  grep -q 'php_fpm_active_versions' <<<"$optimize_plan_body"
check "optimize_plan splits the preview pool with php_split_children" \
  grep -q 'max_children=$(php_split_children "$max_children" "$plan_active_versions")' <<<"$optimize_plan_body"
check "php_split_children halves a pool across two versions" \
  test "$(php_split_children 64 2)" = 32
check "php_split_children keeps the pool for one version" \
  test "$(php_split_children 64 1)" = 64

# jit_hot_return/side_exit are tuned (PHP's defaults are 8/8); values stay.
php_jit_comment=$(awk '/^# Tracing-JIT hotness thresholds/{f=1} f; /^php_jit_threshold_lines\(\)/{exit}' "$ALL_SRC")
check "JIT threshold comment no longer calls the tuned set PHP's defaults" not \
  grep -q "PHP's defaults are used" <<<"$php_jit_comment"
check "JIT threshold comment names PHP's 8/8 defaults" \
  grep -q "8/8" <<<"$php_jit_comment"
php_jit_lines_4cpu=$(php_jit_threshold_lines 4)
check "JIT keeps jit_hot_return=16 on a 4-CPU host" \
  grep -qx 'opcache.jit_hot_return = 16' <<<"$php_jit_lines_4cpu"
check "JIT keeps jit_hot_side_exit=64 on a 4-CPU host" \
  grep -qx 'opcache.jit_hot_side_exit = 64' <<<"$php_jit_lines_4cpu"

# ---- 1.21.67: interrupted --diagnostics leaves no unredacted temp report
# An interrupted --diagnostics (Ctrl-C, set -e, die) left its unredacted
# temp report (diagnostics.log.XXXXXX, raw root dumps) in the checkout under
# a name .gitignore did not match.  DIAG_TMP is now a global that on_exit
# removes while set, and run_diagnostics clears it after the move.
diag_exit_probe() {
  ( OPTIMIZE=0 PHP_UPGRADE_IN_FLIGHT=0 DIAG_TMP=$1
    release_run_lock() { :; }; finish_run_log() { :; }
    set +eE; trap - ERR
    (exit "$2"); on_exit ) 2>/dev/null || true
}
diag_left="$TMP/diagnostics.log.AbC123"
: > "$diag_left"
diag_exit_probe "$diag_left" 130
check "on_exit removes an interrupted --diagnostics temp report" test ! -e "$diag_left"
diag_dir="$TMP/diagnostics.log.dir"; mkdir -p "$diag_dir"
diag_exit_probe "$diag_dir" 130
check "on_exit removes only a regular diagnostics temp file" test -d "$diag_dir"
rmdir "$diag_dir"
diag_body=$(sed -n '/^run_diagnostics()/,/^}/p' "$ALL_SRC")
check "DIAG_TMP is a global, not a local hidden from on_exit" \
  not grep -qE 'local [^#]*\bDIAG_TMP\b' <<<"$diag_body"
check "run_diagnostics clears DIAG_TMP after publishing the report" \
  bash -c 'awk "/mv -f \"\\\$DIAG_FILE\" \"\\\$out\"/{m=1} m && /DIAG_TMP=\"\"/{f=1} END{exit !f}" <<<"$1"' _ "$diag_body"
diag_gitignore=$(cat "$ROOT/.gitignore")
check ".gitignore covers the in-progress diagnostics report" \
  grep -qxF 'diagnostics.log.*' <<<"$diag_gitignore"

# ---- 1.22.0: PHP compiled from source (lib/php-build.sh, tools/php-build.sh)
# The 1.21 opt-in modes (SETUP_PHP_BUILD, SETUP_NGINX_BUILD,
# SETUP_VALKEY_BUILD, --source, PHP_FPM_MODULES/phpenmod, the APT hooks and
# the package drop-ins) are gone: every host runs the compiled builds.  The
# per-module behaviour is covered in tests/unit/; what follows checks the
# wiring and the recipes.
check "the 1.21 build-mode pins are never kept as tuning pins" \
  bash -c 'for p in PHP_BUILD NGINX_BUILD VALKEY_BUILD PHP_FPM_MODULES; do [[ " $1 " == *" $p "* ]] && exit 1; done; exit 0' \
  _ "${RESET_KEEP_PINS[*]}"
check "no 1.21 build-mode function is left (php/nginx/valkey _build_mode, _validate, _apply, _persist)" \
  bash -c 'for f in php_build_mode php_build_validate php_build_apply php_build_persist nginx_build_mode nginx_build_validate nginx_build_apply valkey_build_mode valkey_build_validate valkey_build_apply php_fpm_modules_apply php_fpm_modules_persist; do grep -qE "^$f\(\)" "$1" && { echo "$f"; exit 1; }; done; exit 0' _ "$ALL_SRC"
check "no module writes an APT hook (DPkg::Post-Invoke) or calls phpenmod/phpdismod" \
  bash -c '! grep -nE "^[^#]*(DPkg::Post-Invoke|phpenmod|phpdismod)" "$1"/setup.sh "$1"/lib/*.sh "$1"/tools/php-build.sh "$1"/tools/nginx-build.sh' _ "$ROOT"
pb_rebuild_unit=$(php_build_rebuild_unit_text)
check "the rebuild unit runs the installed tool for the instance version, at idle I/O priority" \
  bash -c 'grep -qF "ExecStart=$2 rebuild %i" <<<"$1" && grep -qx "IOSchedulingClass=idle" <<<"$1" && grep -qx "Type=oneshot" <<<"$1"' _ "$pb_rebuild_unit" "$PHP_BUILD_TOOL"
check "install_php and optimize_php_services both run php_build_ensure (install/optimize parity)" \
  bash -c 'sed -n "/^install_php()/,/^}/p" "$1" | grep -qF "php_build_ensure \"\$ver\" full install" && sed -n "/^optimize_php_services()/,/^}/p" "$1" | grep -qF "php_build_ensure \"\$ver\" full optimize"' _ "$ALL_SRC"
# --php ext= reaches the build: php_ext_request_apply runs in install_php
# before php_build_ensure computes the set (integ1).
check "install_php applies --php ext= (php_ext_request_apply) before php_build_ensure" \
  test "$(sed -n '/^install_php()/,/^}/p' "$ALL_SRC" | awk '/^[^#]*php_ext_request_apply/ && !a {a=NR} /^[^#]*php_build_ensure "\$ver" full install/ && !b {b=NR} END {print (a && b && a < b) ? "ok" : "bad"}')" = ok
check "--purge php runs php_build_purge" \
  bash -c 'sed -n "/^purge_php()/,/^}/p" "$1" | grep -q php_build_purge' _ "$ALL_SRC"
check "php_build_purge of the last version releases LLVM and the shared build units" \
  bash -c 'f=$(sed -n "/^php_build_purge()/,/^}/p" "$1"); grep -q "setup_build_llvm_release php" <<<"$f" && grep -q "setup_build_remove_shared_units_if_last php" <<<"$f"' _ "$ALL_SRC"
check "every extension PHP_BUILDABLE_EXTS lists has a configure case in tools/php-build.sh" \
  bash -c 'f=$(sed -n "/^ext_flags()/,/^}/p" "$1"); shift; for e in "$@"; do grep -qE "^[[:space:]]+$e\)" <<<"$f" || { echo "no case for $e"; exit 1; }; done' \
  _ "$ROOT/tools/php-build.sh" "${PHP_BUILDABLE_EXTS[@]}"
check "the base set has neither intl (ICU doubles the binary) nor xmlreader" \
  bash -c 'printf "%s\n" "$@" | grep -qxE "intl|xmlreader" && exit 1; exit 0' _ "${PHP_BASE_EXTS[@]}" "${PHP_GENERIC_EXTS[@]}"

# The tool itself, sourced in a fresh bash: it sets its own shell options,
# and its globals (BACKUP_DIR, ...) are readonly in this shell, which sourced
# setup.sh.
pb_tool_case() { # case -> result line
  ROOT=$ROOT TMP=$TMP bash -c "$(declare -f pb_tool_body); pb_tool_body \"\$1\"" _ "$1"
}
pb_tool_body() {
  (
    T="$TMP/pbt"; rm -rf "$T"; mkdir -p "$T/root/8.5/sbin" "$T/units" "$T/etc"
    export PHP_BUILD_ROOT="$T/root" PHP_BUILD_UNIT_DIR="$T/units" PHP_BUILD_ETC="$T/etc" \
           PHP_BUILD_CACHE="$T/cache" PHP_BUILD_LOG_DIR="$T/logs" PHP_BUILD_BACKUP_DIR="$T/backup" \
           PHP_BUILD_SOURCE_ONLY=1
    stub_fpm() { printf '#!/bin/sh\n[ "$1" = -n ] && [ "$2" = -v ] && echo "PHP %s (fpm-fcgi) (built: x)"\nexit 0\n' "$1" > "$T/root/8.5/sbin/php-fpm"; chmod +x "$T/root/8.5/sbin/php-fpm"; }
    # shellcheck disable=SC1090,SC1091
    source "$ROOT/tools/php-build.sh"
    set +eE; trap - ERR
    systemctl() { printf '%s\n' "$*" >> "$T/systemctl.log"; return 0; }
    systemd-tmpfiles() { :; }
    logger() { :; }; say() { :; }
    cpu_fingerprint() { printf 'thiscpu'; }
    case $1 in
      version) stub_fpm 8.5.13; printf '%s' "$(bin_version "$T/root/8.5/sbin/php-fpm")" ;;
      nobuild) rc=0; out=$(cmd_check 8.5) || rc=$?; printf '%s rc=%s' "$out" "$rc" ;;
      cpusame|cpumoved)
        stub_fpm 8.5.13
        if [[ $1 == cpusame ]]; then printf 'version=8.5.13\ncpu=thiscpu\n' > "$T/root/8.5/build.info"
        else printf 'version=8.5.13\ncpu=othercpu\n' > "$T/root/8.5/build.info"; fi
        ( cmd_pre 8.5 ) >/dev/null 2>&1; rc=$?
        printf 'rc=%s %s' "$rc" "$(cat "$T/systemctl.log" 2>/dev/null | grep -c 'start --no-block setup-build-cpu.service')" ;;
      confget)
        export PHP_BUILD_CONF="$T/php-build.conf"; CONF=$PHP_BUILD_CONF
        printf '# c\nPHP_VERSION=8.5.13  # pinned\nLLVM_VERSION="23"\nLIBJPEG_TURBO_VERSION=latest\n' > "$CONF"
        printf '%s %s %s %s %s' "$(conf_get php)" "$(conf_get llvm)" "$(conf_get libjpeg-turbo)" "$(conf_get openssl)" \
          "$(ver_ge 8.5.14 8.5.13 && echo ge)$(ver_ge 8.5.9 8.5.13 || echo lt)" ;;
      confbad)
        export PHP_BUILD_CONF="$T/php-build.conf"; CONF=$PHP_BUILD_CONF
        printf 'OPENSSL_VERSION=$(id)\n' > "$CONF"
        ( conf_get openssl ) >/dev/null 2>&1 && echo accepted || echo refused ;;
      mirrors)
        http_get() { [[ $1 == https://b/* ]] || return 1; printf 'data' > "$2"; }
        SRC_CACHE="$T/cache"; mkdir -p "$T/cache"
        ( fetch_to "https://a/f.tar https://b/f.tar" "$T/cache/f.tar" ) >/dev/null 2>&1; r1=$?
        ( fetch_to "https://a/g.tar https://c/g.tar" "$T/cache/g.tar" ) >/dev/null 2>&1; r2=$?
        printf '%s %s %s' "$r1" "$(cat "$T/cache/f.tar" 2>/dev/null)" "$r2" ;;
    esac
  )
}
check "php-build: reads the PHP version from php-fpm -n -v" \
  test "$(pb_tool_case version)" = "8.5.13"
check "php-build check: no build is stale (rc 10)" \
  test "$(pb_tool_case nobuild)" = "no build rc=10"
check "php-build pre: a build made on this CPU passes" \
  test "$(pb_tool_case cpusame)" = "rc=0 0"
check "php-build pre: a build made on another CPU stays down and starts setup-build-cpu.service" \
  test "$(pb_tool_case cpumoved)" = "rc=1 1"
check "php-build fetch: the next mirror serves when the first fails; all failing stops" \
  test "$(pb_tool_case mirrors)" = "0 data 1"
check "php-build.conf: pins, quotes and comments parse; unset keys mean latest; versions compare" \
  test "$(pb_tool_case confget)" = "8.5.13 23 latest latest gelt"
check "php-build.conf: a value that is neither latest nor a version is refused" \
  test "$(pb_tool_case confbad)" = "refused"
check "php-build.conf ships beside setup.sh with every component the tool builds" \
  bash -c 'for k in PHP LLVM REDIS IGBINARY IMAGICK OPENSSL PCRE2 ZLIB_NG LIBXML2 LIBSODIUM GMP CURL LIBJPEG_TURBO LIBPNG LIBWEBP LIBZIP LIBICONV SQLITE ICU IMAGEMAGICK MIMALLOC; do grep -qx "${k}_VERSION=latest" "$1/php-build.conf" || { echo "no $k"; exit 1; }; done' _ "$ROOT"
lean_set_ok() {
  local f
  f=$(sed -n '/^cmd_build()/,/^}/p' "$ROOT/tools/php-build.sh")
  grep -q -- "--disable-all" <<<"$f" && grep -q -- "--disable-cgi" <<<"$f" \
    && grep -q -- "--disable-phpdbg" <<<"$f" && grep -q -- "--without-pear" <<<"$f" \
    && ! grep -i -- "imagick" <<<"$f" | grep -qvF 'set_has "$set" imagick && fetch_unpack imagick' \
    && grep -q -- 'BASE_FLAGS="[^"]*-fPIE' <<<"$f" && ! grep -q -- 'BASE_FLAGS="[^"]*-fPIC' <<<"$f"
}
check "the build starts from --disable-all (only the host's set; no CGI, phpdbg or PEAR; imagick only when the set names it; -fPIE)" lean_set_ok
check "php-build: an extension outside the recipe stops the build (never a silent omission)" \
  bash -c 'sed -n "/^ext_flags()/,/^}/p" "$1" | grep -qF "is not part of the build recipe"' _ "$ROOT/tools/php-build.sh"
# An EXIT trap fires after the function returned: every variable it names
# must be a global read as ${VAR:-...} (a local is gone, set -u ends the trap).
pb_traps_ok() {
  local t
  t=$(grep -E "trap .*EXIT" "$ROOT/tools/php-build.sh") || return 1
  ! grep -qE '\$[A-Za-z_]|\$\{[A-Za-z_][A-Za-z0-9_]*\}' <<<"$t"
}
check "php-build EXIT traps name globals only, read with \${VAR:-}" pb_traps_ok
gpg_home_ok() {
  local f="$ROOT/tools/build-common.sh"
  [[ $(grep -cF 'gpg --show-keys' "$f") == "$(grep -cF 'GNUPGHOME=$gnupg_home gpg --show-keys' "$f")" ]] \
    && grep -qF 'rm -rf "${gnupg_home:?}"' "$f"
}
check "the apt.llvm.org key check runs gpg in a throwaway home (no /root/.gnupg on the server)" gpg_home_ok
check "the test-host restore never purges kernel packages (main-modules included)" \
  grep -qF "KERNEL_RE='^linux-(image|modules|modules-extra|main-modules|headers|generic|image-generic|headers-generic)" "$ROOT/tests/deploy-audit/restore-baseline.sh"
check "GMP is built without assembly (its jump tables in data stop BOLT)" \
  grep -q -- "--disable-assembly" "$ROOT/tools/php-build.sh"
sb_refresh_unit=$(setup_build_refresh_unit_text)
sb_refresh_timer=$(setup_build_refresh_timer_text)
check "the shared refresh timer runs the build chain daily" \
  bash -c 'grep -q "^ExecStart=.*refresh" <<<"$1" && grep -qx "OnCalendar=daily" <<<"$2" && grep -qx "Persistent=true" <<<"$2"' _ "$sb_refresh_unit" "$sb_refresh_timer"
check "phpinfo is not in the shipped disable_functions (XenForo/WordPress admin pages use it)" \
  bash -c '! grep -E "^disable_functions" "$1/configs/php/custom_dan.ini" | grep -q phpinfo && grep -qx "disable_functions = show_source" "$1/configs/php/custom_dan.ini"' _ "$ROOT"
unset -f pb_tool_case pb_tool_body lean_set_ok pb_traps_ok gpg_home_ok

# ---- hardening and shared build code (1.21.70, carried into 1.22)
# (The two files, not their text as one argument: together they passed
# Linux's 128 KB limit for a single argument in 1.22.5.)
check "php-build: Ubuntu's hardening flags (stack protector, clash probes, FORTIFY=3, CET/BTI, full RELRO)" \
  bash -c 'for f in -fstack-protector-strong -fstack-clash-protection -D_FORTIFY_SOURCE=3 -fcf-protection=full -mbranch-protection=standard "-Wl,-z,relro,-z,now"; do cat "$1" "$2" | grep -qF -- "$f" || { echo "no $f"; exit 1; }; done' _ "$ROOT/tools/php-build.sh" "$ROOT/tools/build-common.sh"
check "nginx-build: the same hardening flags" \
  bash -c 'for f in -fstack-protector-strong -fstack-clash-protection -D_FORTIFY_SOURCE=3 -fcf-protection=full "-Wl,-z,relro,-z,now"; do grep -qF -- "$f" "$1" || exit 1; done' _ "$ROOT/tools/nginx-build.sh"
check "build downloads: a stalled transfer (under 1 KB/s for 30 s) fails over to the next source" \
  bash -c '[[ $(grep -c -- "--speed-limit 1024 --speed-time 30" "$1") -ge 2 ]]' _ "$ROOT/tools/build-common.sh"
check "php-build: no RUNPATH in php-fpm or php (--disable-rpath)" \
  grep -qF -- '--disable-rpath' "$ROOT/tools/php-build.sh"
check "php-build: a candidate showing a module outside the host's set is refused" \
  grep -qF "candidate has modules outside the set" "$ROOT/tools/php-build.sh"
check "php-build: the binaries are stripped; php-fpm.lto keeps the symbols for BOLT" \
  bash -c '[[ $(grep -c "install_stripped" "$1") -ge 4 ]] && grep -qF "sbin/php-fpm.lto" "$1"' _ "$ROOT/tools/php-build.sh"
check "php-build, nginx-build and valkey-build share build-common.sh (downloads, mirrors, LLVM)" \
  bash -c 'for t in php nginx valkey; do grep -qF ". \"\$BUILD_COMMON\"" "$1/tools/$t-build.sh" || exit 1; grep -q "^fetch_first()" "$1/tools/$t-build.sh" && exit 1; done; exit 0' _ "$ROOT"
check "setup installs build-common.sh beside each tool" \
  bash -c 'grep -qF "PHP_BUILD_COMMON_FILE" "$1/lib/php-build.sh" && grep -qF "NGINX_BUILD_COMMON_FILE" "$1/lib/nginx-build.sh"' _ "$ROOT"
check "build-common: a commit hash is a valid pin (ngx_brotli publishes no releases)" \
  grep -qF '$v =~ ^[0-9a-f]{7,40}$' "$ROOT/tools/build-common.sh"
check "build.info records the CPU fingerprint and check reports a CPU change as stale" \
  bash -c 'grep -qF "printf '"'"'cpu=%s\\n'"'"' \"\$(cpu_fingerprint)\"" "$1" && grep -qF "stale+=\"cpu " "$1"' _ "$ROOT/tools/php-build.sh"

# sd_notify shim: a real datagram to $NOTIFY_SOCKET, the way systemd reads it.
pb_sdnotify_ok() {
  local cl; cl=$(command -v clang || ls /usr/lib/llvm-*/bin/clang 2>/dev/null | sort -V | tail -n 1)
  [[ -n $cl ]] && command -v python3 >/dev/null 2>&1 || return 2
  (
    T="$TMP/sdn"; rm -rf "$T"; mkdir -p "$T"
    # shellcheck disable=SC1090,SC1091
    . "$ROOT/tools/build-common.sh"
    set +eE; trap - ERR
    CC=$cl AR=$(command -v llvm-ar || ls "$(dirname "$cl")"/llvm-ar 2>/dev/null || command -v ar)
    sdnotify_shim "$T/deps" "-O2" >/dev/null 2>&1 || exit 1
    grep -q '^Libs: -L${libdir} -lsystemd$' "$T/deps/lib/pkgconfig/libsystemd.pc" || exit 1
    printf '#include <systemd/sd-daemon.h>\nint main(void){ return sd_notifyf(0, "READY=1\\nSTATUS=%%s", "ok") == 1 ? 0 : 3; }\n' > "$T/t.c"
    "$cl" -O2 -flto=thin -fuse-ld=lld -I"$T/deps/include" "$T/t.c" -L"$T/deps/lib" -lsystemd -o "$T/t" 2>/dev/null \
      || "$cl" -O2 -I"$T/deps/include" "$T/t.c" "$T/deps/src/sd-notify.c" -o "$T/t" || exit 1
    python3 - "$T/sock" "$T/t" <<'PY'
import os, socket, subprocess, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM); s.bind(sys.argv[1]); s.settimeout(5)
env = dict(os.environ, NOTIFY_SOCKET=sys.argv[1])
rc = subprocess.call([sys.argv[2]], env=env)
data = s.recv(4096).decode()
sys.exit(0 if rc == 0 and data == "READY=1\nSTATUS=ok" else 1)
PY
  )
}
pb_sdnotify_case() { local rc=0; pb_sdnotify_ok || rc=$?; [[ $rc == 2 ]] && { t_skip "sd_notify shim round trip (no clang/python3)"; return 0; }; return "$rc"; }
check "build-common: the sd_notify shim sends READY/STATUS to \$NOTIFY_SOCKET like libsystemd" pb_sdnotify_case

# ---- nginx compiled from source (lib/nginx-build.sh, tools/nginx-build.sh)
check "install_nginx and optimize_nginx run nginx_build_ensure; --purge nginx runs nginx_build_purge" \
  bash -c 'sed -n "/^install_nginx()/,/^}/p" "$1" | grep -q nginx_build_ensure && sed -n "/^optimize_nginx()/,/^}/p" "$1" | grep -q "nginx_build_ensure full optimize" && sed -n "/^purge_nginx()/,/^}/p" "$1" | grep -q nginx_build_purge' _ "$ALL_SRC"
check "every caller runs NGINX_BIN (the compiled binary), never /usr/sbin/nginx" \
  bash -c 'grep -qF "NGINX_BIN=\${NGINX_BIN:-\${NGINX_ROOT}/sbin/nginx}" "$1/lib/nginx-build.sh" && ! grep -nE "^[^#]*/usr/sbin/nginx[[:space:]]+-" "$1"/lib/web.sh "$1"/lib/service-optimizers.sh "$1"/lib/optimize.sh' _ "$ROOT"
check "nginx-build.conf ships beside setup.sh with every component the tool builds" \
  bash -c 'for k in NGINX LLVM AWS_LC PCRE2 ZLIB_NG BROTLI NGX_BROTLI; do grep -qx "${k}_VERSION=latest" "$1/nginx-build.conf" || exit 1; done; grep -qx "TLS_LIB=aws-lc" "$1/nginx-build.conf"' _ "$ROOT"
nginx_modules=$(sed -n '/^CONFIGURE_MODULES=(/,/^)/p' "$ROOT/tools/nginx-build.sh")
check "nginx-build: only the modules server-configs-nginx uses (no mail/stream/ssi/grpc ...)" \
  bash -c 'for w in http_realip_module http_stub_status_module with-threads without-http_ssi_module without-http_grpc_module; do grep -q -- "$w" <<<"$1" || exit 1; done; ! grep -qE -- "--with-(mail|stream|http_dav|http_mp4|http_sub|http_acme|http_gzip_static|http_v3)" <<<"$1"' _ "$nginx_modules"
check "nginx-build: only the Brotli filter is compiled in statically (--add-module=ngx_brotli/filter, no brotli_static, never a dynamic module)" \
  bash -c 'grep -qF -- "--add-module=\"\$work/ngx_brotli/filter\"" "$1" && ! grep -qF -- "--add-module=\"\$work/ngx_brotli\"" "$1" && ! grep -qE -- "^[^#]*--add-dynamic-module" "$1"' _ "$ROOT/tools/nginx-build.sh"
check "nginx-build: auth_basic and limit_req compiled in, limit_conn left out; recipe 9" \
  bash -c '! grep -q -- "--without-http_auth_basic_module" <<<"$1" && ! grep -q -- "--without-http_limit_req_module" <<<"$1" && grep -q -- "--without-http_limit_conn_module" <<<"$1" && grep -q "^BUILD_RECIPE=9" "$2"' \
  _ "$nginx_modules" "$ROOT/tools/nginx-build.sh"
unset nginx_modules
# install_stripped under set -euo pipefail with no GitHub toolchain directory
# (an unmatched glob once ended both builds silently before the install).
bc_strip_ok() {
  ( set -euo pipefail
    T="$TMP/strip"; rm -rf "$T"; mkdir -p "$T"
    # shellcheck disable=SC1090,SC1091
    . "$ROOT/tools/build-common.sh"
    LLVM_OPT="$T/no-such-dir"
    printf 'not an ELF file\n' > "$T/a"
    install_stripped "$T/a" "$T/b"
    [[ -x $T/b ]] && cmp -s "$T/a" "$T/b" )
}
check "build-common install_stripped: no llvm-strip and no /opt/setup-llvm still installs the binary (set -e, pipefail)" bc_strip_ok

# Shared LLVM toolchain: kept while any build remains, removed with the last
# (1.21.70: each had deferred to the other).  Records count, a leftover
# directory does not (impl2: nginx's ROOT/build alone no longer keeps it).
# rm and the apt purge are fenced: this must never touch the host's toolchain.
llvm_case() { # php-first|nginx-first|valkey-last|stale-dir
  (
    T="$TMP/llvmord"; command rm -rf "$T"; mkdir -p "$T/php/8.5" "$T/nginx/build" "$T/valkey" "$T/llvm"
    PHP_BUILD_ROOT="$T/php" NGINX_BUILD_ROOT="$T/nginx" VALKEY_BUILD_ROOT="$T/valkey"
    PHP_BUILD_LLVM_FILES=("$T/llvm/setup-llvm.sources")
    _pb_llvm_packages_purge() { :; }
    rm() { local a; for a in "$@"; do [[ $a == /opt/* ]] && return 0; done; command rm "$@"; }
    : > "$T/llvm/setup-llvm.sources"; : > "$T/php/8.5/build.info"; : > "$T/nginx/build/build.info"
    left() { [[ -e $T/llvm/setup-llvm.sources ]] && echo kept || echo removed; }
    case $1 in
      php-first)
        command rm -rf "$T/php/8.5"; setup_build_llvm_release php; a=$(left)
        command rm -rf "$T/nginx/build"; setup_build_llvm_release nginx; b=$(left) ;;
      nginx-first)
        command rm -rf "$T/nginx/build"; setup_build_llvm_release nginx; a=$(left)
        command rm -rf "$T/php/8.5"; setup_build_llvm_release php; b=$(left) ;;
      valkey-last)
        : > "$T/valkey/build.info"
        command rm -rf "$T/php/8.5" "$T/nginx/build"; setup_build_llvm_release nginx; a=$(left)
        command rm -f "$T/valkey/build.info"; setup_build_llvm_release valkey; b=$(left) ;;
      stale-dir)
        command rm -rf "$T/php/8.5"; command rm -f "$T/nginx/build/build.info"
        setup_build_llvm_release valkey; a=$(left); b=- ;;
    esac
    printf '%s %s' "$a" "$b"
  )
}
check "LLVM toolchain: PHP removed first, then nginx: kept, then removed" \
  test "$(llvm_case php-first)" = "kept removed"
check "LLVM toolchain: nginx removed first, then PHP: kept, then removed" \
  test "$(llvm_case nginx-first)" = "kept removed"
check "LLVM toolchain: kept while a Valkey build (ROOT/build.info) remains, removed with it" \
  test "$(llvm_case valkey-last)" = "kept removed"
check "LLVM toolchain: a leftover nginx ROOT/build directory without build.info does not keep it" \
  test "$(llvm_case stale-dir)" = "removed -"
# Last-consumer rule for the shared units (R81): one helper, every root
# checked on its own (a missing PHP root once read as "no builds left").
shared_units_case() { # remaining -> kept|removed
  (
    T="$TMP/shunits"; rm -rf "$T"; mkdir -p "$T/units" "$T/nginx"
    NGINX_ROOT="$T/nginx" SETUP_BUILD_PHP_ROOT="$T/no-php" SETUP_BUILD_VALKEY_ROOT="$T/valkey"
    SETUP_BUILD_CPU_UNIT="$T/units/cpu.service" SETUP_BUILD_REFRESH_UNIT="$T/units/refresh.service"
    SETUP_BUILD_REFRESH_TIMER="$T/units/refresh.timer" SETUP_BUILD_LOCK_FILE="$T/units/lock"
    systemctl() { :; }
    : > "$SETUP_BUILD_CPU_UNIT"; : > "$SETUP_BUILD_REFRESH_UNIT"; : > "$SETUP_BUILD_REFRESH_TIMER"
    case $1 in
      valkey) mkdir -p "$T/valkey"; : > "$T/valkey/build.info" ;;
      staging) mkdir -p "$T/valkey/staging"; : > "$T/valkey/staging/build.info" ;;
      none) : ;;
    esac
    setup_build_remove_shared_units_if_last nginx
    [[ -e $SETUP_BUILD_REFRESH_TIMER ]] && echo kept || echo removed
  )
}
check "shared build units: kept while a Valkey build remains, even with no PHP root" \
  test "$(shared_units_case valkey)" = kept
check "shared build units: a staged candidate alone is not a build (removed)" \
  test "$(shared_units_case staging)" = removed
check "shared build units: removed with the last build" \
  test "$(shared_units_case none)" = removed
check "valkey_build_purge applies the same last-consumer rule" \
  bash -c 'sed -n "/^valkey_build_release_shared_units()/,/^}/p" "$1" | grep -q "setup_build_remove_shared_units_if_last valkey"' _ "$ALL_SRC"
unset -f pb_sdnotify_ok pb_sdnotify_case bc_strip_ok llvm_case shared_units_case

# ---- 1.21.71: login limiter only, auth_basic, auto-commented directives
check "server-configs fixture: the credential, 403/404 and GET-search zones only (generic GET/POST zones removed)" \
  bash -c '[[ $(grep -cE "^[[:space:]]*limit_req_zone" "$1") -eq 4 ]] && grep -qE "zone=limit_req_login:" "$1" && grep -qE "zone=limit_req_search:" "$1" && ! grep -qE "limit_req_post_head|limit_req_get_perip|limit_req_whitelist" "$1"' \
  _ "$FIXTURES/http.d/limit_req.conf"
lr_tuned() {
  local T="$TMP/lr71"; rm -rf "$T"; mkdir -p "$T"; cp -a "$FIXTURES/." "$T/"
  tune_reset_changes
  tune_nginx_configs "$T" >/dev/null 2>&1 || true
  [[ $(grep -cE "^[[:space:]]*limit_req_zone" "$T/http.d/limit_req.conf") -eq 4 ]] \
    && grep -qE '^[[:space:]]*limit_req_log_level[[:space:]]+info;' "$T/http.d/limit_req.conf" \
    && ! grep -q 'setup.sh exempt' "$T/http.d/limit_req.conf"
}
check "nginx tuner: the login zone keeps its size, rejections log at info, no exemption list is written" lr_tuned

# Auto-commented directives: a stub nginx that rejects the first directive of
# its "unknown" list it meets in conf.d/*.conf, reporting the line it ends on
# (like nginx), so fit_config has to find where it starts.
af_case() { # case -> result
  (
    T="$TMP/afit"; rm -rf "$T"; mkdir -p "$T/conf/conf.d" "$T/units" "$T/root/build" "$T/root/sbin"
    export NGINX_BUILD_ROOT="$T/root" NGINX_BUILD_UNIT_DIR="$T/units" NGINX_BUILD_SOURCE_ONLY=1 \
           NGINX_BUILD_NGINX_CONF="$T/conf/nginx.conf" NGINX_BUILD_CACHE="$T/cache" NGINX_BUILD_TMPFILES="$T/tmpfiles.conf"
    # shellcheck disable=SC1090,SC1091
    source "$ROOT/tools/nginx-build.sh"
    set +eE; trap - ERR
    systemctl() { printf '%s\n' "$*" >> "$T/systemctl.log"; return 0; }
    systemd-run() { printf 'run %s\n' "$*" >> "$T/systemctl.log"; return 0; }
    logger() { :; }; say() { :; }
    apply_tmpfiles() { :; }
    cpu_fingerprint() { printf 'thiscpu'; }
    mkstub() { # path unknown-directives...
      local p=$1; shift
      cat > "$p" <<EOF
#!/usr/bin/env bash
for f in "$T"/conf/conf.d/*.conf; do
  awk -v f="\$f" -v unk=" $* " '
    { code = \$0; sub(/#.*/, "", code) }
    code ~ /^[[:space:]]*\$/ { next }
    !open { split(code, w, /[[:space:];]+/); d = (w[1] == "" ? w[2] : w[1]); open = 1 }
    code ~ /;[[:space:]]*\$/ || code ~ /[{}][[:space:]]*\$/ {
      if (index(unk, " " d " ")) { printf "nginx: [emerg] unknown directive \"%s\" in %s:%d\n", d, f, NR > "/dev/stderr"; bad = 1; exit 1 }
      open = 0
    }
    END { exit bad }' "\$f" || exit 1
done
exit 0
EOF
      chmod +x "$p"
    }
    printf 'http { include conf.d/*.conf; }\n' > "$T/conf/nginx.conf"
    cat > "$T/conf/conf.d/site.conf" <<'EOF'
server {
    listen 80;
    sub_filter '<head>' '<head><meta name="x">';
    location / {
        sub_filter_types text/html
                         application/xhtml+xml;
        limit_conn perip 10;
        root /var/www/a;
    }
}
EOF
    cp "$T/conf/conf.d/site.conf" "$T/orig.conf"
    case $1 in
      fit)
        mkstub "$T/build" sub_filter sub_filter_types limit_conn
        fit_config "$T/build" >/dev/null 2>&1; rc=$?
        printf '%s %s %s %s' "$rc" "$(grep -c '^ *# setup-nginx-build-off: ' "$T/conf/conf.d/site.conf")" \
          "$(wc -l < "$T/root/build/disabled.list" | tr -d ' ')" \
          "$(grep -c '^        root /var/www/a;$' "$T/conf/conf.d/site.conf")" ;;
      fitother)
        # An explicit CONF that is not the live one (the migration's staged
        # tree): commented out, but never recorded in disabled.list.
        mkstub "$T/build" sub_filter sub_filter_types limit_conn
        fit_config "$T/build" "$T/conf/nginx.conf.staged" >/dev/null 2>&1; rc=$?
        printf '%s %s' "$rc" "$([[ -e $T/root/build/disabled.list ]] && echo list || echo nolist)" ;;
      restore)
        mkstub "$T/build" sub_filter sub_filter_types limit_conn
        fit_config "$T/build" >/dev/null 2>&1; restore_config >/dev/null 2>&1
        cmp -s "$T/orig.conf" "$T/conf/conf.d/site.conf" && printf 'identical' || printf 'differs'
        [[ -e $T/root/build/disabled.list ]] && printf ' list' ;;
      handler)
        printf 'server {\n    location /app {\n        uwsgi_pass 127.0.0.1:9000;\n    }\n}\n' > "$T/conf/conf.d/app.conf"
        mkstub "$T/build" sub_filter sub_filter_types limit_conn uwsgi_pass
        fit_config "$T/build" >/dev/null 2>&1; rc=$?
        printf '%s %s' "$rc" "$(grep -c 'setup-nginx-build-off' "$T/conf/conf.d/app.conf")" ;;
      prefit)
        mkstub "$T/root/sbin/nginx" sub_filter sub_filter_types limit_conn
        printf 'nginx=1.31.10\ncpu=thiscpu\n' > "$T/root/build/build.info"
        ( cmd_pre ) >/dev/null 2>&1; rc=$?
        printf '%s %s' "$rc" "$(grep -c 'setup-nginx-build-off' "$T/conf/conf.d/site.conf")" ;;
      prestop)
        printf 'server {\n    location /app {\n        uwsgi_pass 127.0.0.1:9000;\n    }\n}\n' > "$T/conf/conf.d/app.conf"
        mkstub "$T/root/sbin/nginx" sub_filter sub_filter_types limit_conn uwsgi_pass
        printf 'nginx=1.31.10\ncpu=thiscpu\n' > "$T/root/build/build.info"
        ( cmd_pre ) >/dev/null 2>&1; rc=$?
        printf '%s %s' "$rc" "$(grep -c 'setup-nginx-build-off' "$T/conf/conf.d/app.conf")" ;;
      cpumoved)
        mkstub "$T/root/sbin/nginx"
        printf 'nginx=1.31.10\ncpu=othercpu\n' > "$T/root/build/build.info"
        ( cmd_pre ) >/dev/null 2>&1; rc=$?
        printf 'rc=%s %s' "$rc" "$(cat "$T/systemctl.log" 2>/dev/null | grep -c 'start --no-block setup-build-cpu.service')" ;;
    esac
  )
}
check "nginx-build fit: sub_filter (also multi-line) and limit_conn are commented out, recorded, the rest untouched" \
  test "$(af_case fit)" = "0 4 3 1"
check "nginx-build fit: a tree other than the live nginx.conf is never recorded in disabled.list" \
  test "$(af_case fitother)" = "0 nolist"
check "nginx-build restore: every commented directive comes back byte for byte" \
  test "$(af_case restore)" = "identical"
check "nginx-build fit: a content handler of a left-out module (uwsgi_pass) is never commented out" \
  test "$(af_case handler)" = "1 0"
check "nginx-build pre: a droppable directive added after activation is commented out and nginx starts" \
  test "$(af_case prefit)" = "0 4"
check "nginx-build pre: any other rejection keeps nginx down (no package to fall back to)" \
  test "$(af_case prestop)" = "1 0"
check "nginx-build pre: a build made on another CPU stays down and starts setup-build-cpu.service" \
  test "$(af_case cpumoved)" = "rc=1 1"
check "nginx_build_fit runs the tool's fit and reports each commented directive" \
  bash -c 'sed -n "/^nginx_build_fit()/,/^}/p" "$1" | grep -qE "nginx_build_run_tool [^#]*fit"' _ "$ALL_SRC"
# 1.22.52: only an unknown directive or variable is called a missing module.
fit_msg() ( # nginx -t line -> the report line
  NGINX_BIN=$TMP/fit-nginx; printf '#!/bin/sh\n' > "$NGINX_BIN"; chmod +x "$NGINX_BIN"
  NGINX_BUILD_TOOL=$NGINX_BIN
  nginx_build_run_tool() { NGINX_BUILD_LAST_OUT=$FIT_OUT; return 1; }
  _nginx_build_report_notes() { :; }; _nginx_build_disabled_seen() { :; }
  FIT_OUT=$1 nginx_build_fit echo 2>/dev/null
)
check "fit: a zero-size zone is reported as a failed test, not a missing module" \
  grep -qF "nginx: the configuration fails nginx -t" <<<"$(fit_msg 'nginx: [emerg] zero size shared memory zone "anubis_api"')"
check "fit: an unknown directive is reported as a missing module" \
  grep -qF "needs a module the lean build leaves out" <<<"$(fit_msg 'nginx: [emerg] unknown directive "auth_request" in /etc/nginx/x.conf:3')"

# ---- Valkey compiled from source (lib/valkey-build.sh, tools/valkey-build.sh)
check "install_valkey and optimize_valkey run valkey_build_ensure; --purge valkey runs valkey_build_purge" \
  bash -c 'sed -n "/^install_valkey()/,/^}/p" "$1" | grep -q "valkey_build_ensure full install" && sed -n "/^optimize_valkey()/,/^}/p" "$1" | grep -q "if (( rc == 0 )) && ! valkey_build_ensure full optimize" && sed -n "/^purge_valkey()/,/^}/p" "$1" | grep -q valkey_build_purge' _ "$ALL_SRC"
check "install_valkey installs no valkey-server package" \
  bash -c '! sed -n "/^install_valkey()/,/^}/p" "$1" | grep -qE "^[^#]*apt_install[^#]*valkey"' _ "$ALL_SRC"
check "valkey-build.conf ships with VALKEY and LLVM" \
  bash -c 'grep -qx VALKEY_VERSION=latest "$1/valkey-build.conf" && grep -qx LLVM_VERSION=latest "$1/valkey-build.conf"' _ "$ROOT"
check "valkey-build: hardening flags, no TLS, bundled jemalloc, sd_notify shim instead of libsystemd" \
  bash -c 'for f in -fstack-protector-strong -fstack-clash-protection -D_FORTIFY_SOURCE=3 -fcf-protection=full "-Wl,-z,relro,-z,now" BUILD_TLS=no MALLOC=jemalloc "sdnotify_shim \"\$work/deps\""; do grep -qF -- "$f" "$1" || { echo "no $f"; exit 1; }; done' _ "$ROOT/tools/valkey-build.sh"
check "valkey-build: CFLAGS/LDFLAGS reach make through the environment (on its command line they override the bundled jemalloc and Lua -O flags)" \
  bash -c 'f=$(sed -n "/^cmd_build()/,/^}/p" "$1"); grep -q "CFLAGS=\"\$flags -I\$work/deps/include\" LDFLAGS=" <<<"$f" && ! grep -qE "make -j[^\\\\]*CFLAGS=|^[[:space:]]+(OPT=[^\\\\]*)?CFLAGS=\"\$flags.*BUILD_TLS" <<<"$f"' _ "$ROOT/tools/valkey-build.sh"
# glibc 2.39 (Ubuntu 24.04) defines sprintf as a fortify macro for clang;
# Valkey's Lua module includes fmacros.h after <stdio.h> (1.22.3).
vk_fortify_case() {
  (
    export VALKEY_BUILD_SOURCE_ONLY=1
    # shellcheck disable=SC1090,SC1091
    source "$ROOT/tools/valkey-build.sh"
    f="$TMP/vk-fmacros.h"
    printf '#ifndef __cplusplus\nint sprintf(char *str, const char *format, ...)\n    __attribute__((deprecated("x")));\nchar *strcpy(char *restrict dest, const char *src)\n    __attribute__((deprecated("y")));\n#endif\n' > "$f"
    fortify_sprintf_guard "$f"; fortify_sprintf_guard "$f"
    tr '\n' '|' < "$f"
  )
}
VK_FG=$(vk_fortify_case)
check "valkey-build: the sprintf re-declaration is skipped where glibc made sprintf a macro" \
  test "$VK_FG" = '#ifndef __cplusplus|#ifndef sprintf|int sprintf(char *str, const char *format, ...)|    __attribute__((deprecated("x")));|#endif|char *strcpy(char *restrict dest, const char *src)|    __attribute__((deprecated("y")));|#endif|'
check "valkey-build: the guard runs right after the source is unpacked" \
  bash -c 'sed -n "/^cmd_build()/,/^}/p" "$1" | grep -A1 "unpack \"\$arc\" \"\$src\"" | grep -q "fortify_sprintf_guard \"\$src/src/fmacros.h\""' _ "$ROOT/tools/valkey-build.sh"
unset -f vk_fortify_case; unset VK_FG
# nginx -t trials of the build tool log to stderr only:
# without -e they also wrote their expected [emerg] lines (a module the
# trial build lacks, a directive about to be commented) into the live
# /var/www/logs/nginx/error.log (1.22.3 migration test).
check "nginx: every build-tool config test passes -e stderr" \
  bash -c '! grep -nE "\"\\\$(cand|1)\" +-t -q" "$1/tools/nginx-build.sh" && grep -qE "\"\\\$1\" -e stderr -t -q" "$1/tools/nginx-build.sh"' _ "$ROOT"
vk_tool_case() { # case -> result
  (
    T="$TMP/vkt"; rm -rf "$T"; mkdir -p "$T/units" "$T/root/bin" "$T/etc" "$T/data" "$T/log"
    export VALKEY_BUILD_ROOT="$T/root" VALKEY_BUILD_UNIT_DIR="$T/units" VALKEY_BUILD_SOURCE_ONLY=1 \
           VALKEY_BUILD_VALKEY_CONF="$T/etc/valkey.conf" VALKEY_BUILD_CACHE="$T/cache" \
           VALKEY_BUILD_DATA_DIR="$T/data" VALKEY_BUILD_SERVER_LOG_DIR="$T/log" \
           VALKEY_BUILD_LINK_DIR="$T/links"
    # shellcheck disable=SC1090,SC1091
    source "$ROOT/tools/valkey-build.sh"
    set +eE; trap - ERR
    systemctl() { printf '%s\n' "$*" >> "$T/systemctl.log"; return 0; }
    systemd-run() { printf 'run %s\n' "$*" >> "$T/systemctl.log"; return 0; }
    logger() { :; }; say() { :; }
    cpu_fingerprint() { printf 'thiscpu'; }
    case $1 in
      cache)   printf 'valkey=9.2.0\n' > "$T/root/build.info"; printf 'save ""\nappendonly no\n' > "$T/etc/valkey.conf"; printf '[%s]' "$(series)" ;;
      rdb)     printf 'valkey=9.0.6\n' > "$T/root/build.info"; printf 'save 900 1\nappendonly no\n' > "$T/etc/valkey.conf"; printf '[%s]' "$(series)" ;;
      aof)     printf 'valkey=9.0.6\n' > "$T/root/build.info"; printf 'save ""\nappendonly yes\n' > "$T/etc/valkey.conf"; printf '[%s]' "$(series)" ;;
      resolve)
        printf 'valkey=9.0.6\n' > "$T/root/build.info"; printf 'appendonly yes\n' > "$T/etc/valkey.conf"
        latest_of() { case $1 in valkey) [[ -n ${2:-} ]] && printf '%s.8' "$2" || printf '9.2.0' ;; llvm) printf 23 ;; esac; }
        hashes_lookup() { return 0; }
        printf '%s' "$(resolve_all | tr '\n' ' ')" ;;
      cpumoved|cpusame|notours)
        [[ $1 == notours ]] || printf '%s\n[Service]\n' "$UNIT_MARKER" > "$T/units/valkey-server.service"
        : > "$T/root/bin/valkey-server"; chmod +x "$T/root/bin/valkey-server"
        if [[ $1 == cpumoved ]]; then printf 'valkey=9.2.0\ncpu=othercpu\n' > "$T/root/build.info"
        else printf 'valkey=9.2.0\ncpu=thiscpu\n' > "$T/root/build.info"; fi
        ( cmd_pre ) >/dev/null 2>&1; rc=$?
        printf 'rc=%s %s' "$rc" "$(cat "$T/systemctl.log" 2>/dev/null | grep -c 'start --no-block setup-build-cpu.service')" ;;
    esac
  )
}
check "valkey-build: a cache-only valkey.conf may run the newest release (no series pin)" \
  test "$(vk_tool_case cache)" = "[]"
check "valkey-build: AOF pins the build to the series of the server that wrote the data; RDB snapshots do not (1.22.5: a newer Valkey loads an older RDB)" \
  test "$(vk_tool_case rdb),$(vk_tool_case aof)" = "[],[9.0]"
check "valkey-build: with AOF, 'latest' resolves within that series" \
  test "$(vk_tool_case resolve)" = "valkey=9.0.8 llvm=23 "
check "valkey-build pre: a build made on this CPU passes" \
  test "$(vk_tool_case cpusame)" = "rc=0 0"
check "valkey-build pre: a build made on another CPU stays down and starts setup-build-cpu.service" \
  test "$(vk_tool_case cpumoved)" = "rc=1 1"
check "valkey-build pre: a unit that is not ours is left alone" \
  test "$(vk_tool_case notours)" = "rc=0 0"
check "switch-valkey-arm: the bench drop-in adds the binary to ExecPaths (the unit's NoExecPaths=/)" \
  grep -qF 'ExecPaths=%s' "$ROOT/tests/bench-php-matrix/switch-valkey-arm.sh"
unset -f af_case vk_tool_case lr_tuned

# The download mirror: last resort, never a trust root of its own.
mirror_case() { # case -> result
  (
    T="$TMP/mirror"; rm -rf "$T"; mkdir -p "$T/cache/src" "$T/srv/openssl"
    # shellcheck disable=SC1090,SC1091
    . "$ROOT/tools/build-common.sh"
    LOG_TAG=t SRC_CACHE="$T/cache" CONF="$T/none" ROOT="$T/none"
    set +eE; trap - ERR
    say() { :; }
    BUILD_MIRROR=https://mirror.invalid/rel
    printf 'release bytes\n' > "$T/srv/openssl/openssl-9.9.9.tar.gz"
    good=$(sha256sum "$T/srv/openssl/openssl-9.9.9.tar.gz" | awk '{print $1}')
    http_get() { # upstream always fails; the mirror serves $T/srv
      case $1 in https://mirror.invalid/rel/*) local p=${1#https://mirror.invalid/rel/}
        [[ -f $T/srv/$p ]] || return 22
        if [[ -n ${2:-} ]]; then cp "$T/srv/$p" "$2"; else cat "$T/srv/$p"; fi ;;
      *) return 22 ;; esac
    }
    FETCH_NAME=openssl
    case $1 in
      sums)     printf '%s  openssl-9.9.9.tar.gz\n' "$good" > "$T/srv/openssl/SHA256SUMS" ;;
      badsums)  printf '%064d  openssl-9.9.9.tar.gz\n' 0 > "$T/srv/openssl/SHA256SUMS" ;;
      nosums)   : ;;
      published) printf '%064d  openssl-9.9.9.tar.gz\n' 0 > "$T/srv/openssl/SHA256SUMS" ;;
      off)      printf '%s  openssl-9.9.9.tar.gz\n' "$good" > "$T/srv/openssl/SHA256SUMS"; BUILD_MIRROR=off ;;
    esac
    want=""; [[ $1 == published ]] && want=$good
    out=$( fetch_first "https://www.openssl.org/x https://github.com/x|$T/cache/src/openssl-9.9.9.tar.gz|$want" 2>/dev/null ) && printf 'ok' || printf 'refused'
  )
}
check "mirror: when every upstream source fails, a file matching the mirror's SHA256SUMS is used" \
  test "$(mirror_case sums)" = "ok"
check "mirror: a file that does not match the mirror's SHA256SUMS is refused" \
  test "$(mirror_case badsums)" = "refused"
check "mirror: with no published hash, no pin and no SHA256SUMS the file is refused" \
  test "$(mirror_case nosums)" = "refused"
check "mirror: the upstream's published SHA-256 wins over the mirror's SHA256SUMS" \
  test "$(mirror_case published)" = "ok"
check "mirror: SETUP_BUILD_MIRROR=off never asks the mirror" \
  test "$(mirror_case off)" = "refused"
check "build-common: every component download names its mirror release (FETCH_NAME)" \
  bash -c 'sed -n "/^fetch_component()/,/^}/p" "$1" | grep -q "FETCH_NAME=\$1"' _ "$ROOT/tools/build-common.sh"
check "BOLT never uses -use-gnu-stack (it turned PT_GNU_STACK into a LOAD: executable stack, and Valkey's MemoryDenyWriteExecute unit refused to start)" \
  bash -c '! grep -h -- "-use-gnu-stack" "$1"/tools/*.sh | grep -qv "^[[:space:]]*#" && for t in php nginx valkey; do grep -q "bolt_stack_check" "$1/tools/$t-build.sh" || exit 1; done' _ "$ROOT"
bsc_case() { # readelf GNU_STACK flags -> ok|refused
  ( # shellcheck disable=SC1090,SC1091
    . "$ROOT/tools/build-common.sh"; set +eE; trap - ERR; say() { :; }
    readelf() { printf '  GNU_STACK      0x000000 0x0000000000000000 0x0000000000000000 0x000000 0x000000 %s 0x10\n' "$STUB_FLAGS"; }
    ( STUB_FLAGS=$1 bolt_stack_check /x ) >/dev/null 2>&1 && printf ok || printf refused )
}
check "bolt_stack_check: an RW GNU_STACK passes, RWE or a missing header is refused" \
  test "$(bsc_case RW),$(bsc_case RWE),$( ( . "$ROOT/tools/build-common.sh"; set +eE; trap - ERR; say() { :; }; readelf() { :; }; ( bolt_stack_check /x ) >/dev/null 2>&1 && printf ok || printf refused ) )" = "ok,refused,refused"
check "removing a build deletes its cache only through an overridable path (a root test run once deleted a live cache)" \
  bash -c '! grep -nE "rm -rf[^#]*[[:space:]](\/var\/cache|\/run)\/setup-" "$1"' _ "$ALL_SRC"
unset -f lr_tuned mirror_case bsc_case

# ---------------------------------------------------------------------------
# Centrifugo (--centrifugo, 1.22.48); the module's own cases are in
# tests/unit/t-centrifugo.sh
# ---------------------------------------------------------------------------
check "centrifugo: service order puts it after Valkey, --optimize after Valkey and before Elasticsearch" \
  test "${SERVICE_ORDER[*]}|${OPTIMIZE_ORDER[*]}" = "basic nginx php mariadb valkey centrifugo elastic others domain|php nginx mariadb valkey centrifugo elastic"
check "centrifugo: not in INSTALL_ORDER (main() installs it after --domain)" \
  bash -c '[[ " $1 " != *" centrifugo "* ]] && b=$(sed -n "/^main()/,/^}/p" "$2") && [[ $b == *"run_service domain  create_domains; fi"*"run_service centrifugo install_centrifugo"* ]]' _ "${INSTALL_ORDER[*]}" "$ALL_SRC"
check "centrifugo: the run log masks secret=, key=, apikey= and *_key= (refused options, never logged)" \
  test "$(log_safe_args --centrifugo secret=s1 key=k1 apikey=a1 api_key=a2 token_secret=t1 hmac_key=h1 domain=site-a.example takeover=1)" \
    = "--centrifugo secret=*** key=*** apikey=*** api_key=*** token_secret=*** hmac_key=*** domain=site-a.example takeover=1"
check "centrifugo: no wildcard or empty listen address anywhere in its sources" \
  bash -c '! grep -nE "0\.0\.0\.0|\"address\": \"\"" "$1/lib/centrifugo.sh" "$1/lib/centrifugo-build.sh" "$1/tools/centrifugo-build.sh"' _ "$ROOT"
check "centrifugo: NOFILE floor 65536, connection_limit = unit - 4096" \
  test "$NOFILE_FLOOR_CENTRIFUGO,$( CENTRIFUGO_CONNS=10000; printf '%s,%s' "$(nofile_unit centrifugo)" "$(nofile_internal centrifugo)" )" = "65536,65536,61440"
cf_nginx_delta() { # sockets -> extra connection slots over all workers
  local base
  host_is_vps() { return 1; }
  base=$(NGINX_CENTRIFUGO_CONNS=0 nginx_worker_limits 12; printf '%s' "$NGINX_WORKER_CONNECTIONS")
  NGINX_CENTRIFUGO_CONNS=$1 nginx_worker_limits 12
  printf '%s' $(( (NGINX_WORKER_CONNECTIONS - base) * NGINX_WORKER_PROCESSES ))
}
check "centrifugo: nginx's connection table covers two connections per member socket" \
  bash -c '(( $1 >= 2 * 20000 ))' _ "$( (cf_nginx_delta 20000) )"
cf_booking() { local cf_ram=$1; ( mem_total_mb() { printf "%s" "$cf_ram"; }; CENTRIFUGO_CONNS=auto; centrifugo_mem_mb ); }
check "centrifugo: memory booking by RAM at 2, 8 and 64 GB (one socket per MB, 2000..10000)" \
  test "$(cf_booking 2048),$(cf_booking 8192),$(cf_booking 65536)" = "240,672,800"
unset -f cf_nginx_delta cf_booking
# server-configs-nginx 1.7.8: the upstream, one exact location and the lean
# WebSocket include.
check_tree "centrifugo nginx: upstream xf_centrifugo is 127.0.0.1:8000, no keepalive" \
  bash -c 'b=$(awk "/^upstream xf_centrifugo/,/^}/" "$1/http.d/xf_centrifugo.conf"); grep -qE "^ +server 127\.0\.0\.1:8000;" <<<"$b" && ! grep -q keepalive <<<"$b"' _ "$NGINX_TREE"
check_tree "centrifugo nginx: one exact GET-only location with the lean include and no header of its own" \
  bash -c 'f=$1/h5bp/location/xf_centrifugo.conf; grep -qx "location = /connection/websocket {" "$f" && grep -qx "    limit_except GET { deny all; }" "$f" && grep -qx "    include h5bp/proxy_ws_lean.conf;" "$f" && grep -qx "    proxy_pass http://xf_centrifugo;" "$f" && ! grep -qE "^[^#]*proxy_set_header" "$f"' _ "$NGINX_TREE"
check_tree "centrifugo nginx: proxy_ws_lean.conf sends exactly proxy_ws.conf's headers" \
  bash -c 'diff <(grep -E "^proxy_set_header" "$1/h5bp/proxy_ws.conf") <(grep -E "^proxy_set_header" "$1/h5bp/proxy_ws_lean.conf") >/dev/null' _ "$NGINX_TREE"
check_tree "centrifugo nginx: the lean tunnel buffer is 8k, no proxy_buffers / busy size" \
  bash -c 'grep -qx "proxy_buffer_size 8k;" "$1/h5bp/proxy_ws_lean.conf" && ! grep -qE "^proxy_(buffers|busy_buffers_size)" "$1/h5bp/proxy_ws_lean.conf"' _ "$NGINX_TREE"
check_tree "centrifugo nginx: no /connection/ prefix location and nothing proxies the API port 8001" \
  bash -c '! grep -rhE "^[^#]*location[[:space:]]+(\^~[[:space:]]+)?/connection/?[[:space:]]*\{" "$1/h5bp" "$1/conf.d" "$1/http.d" && ! grep -rhE "^[^#]*127\.0\.0\.1:8001" "$1/h5bp" "$1/conf.d" "$1/http.d"' _ "$NGINX_TREE"
check_tree "centrifugo nginx: the XenForo template carries the include commented out" \
  grep -qx '    #include h5bp/location/xf_centrifugo.conf;' "$NGINX_TREE/conf.d/templates/sample_xf.conf"

# ---------------------------------------------------------------------------
# PHP PGO training harness (1.22.48): static safety of tools/php-pgo.sh
# ---------------------------------------------------------------------------
PGO_CODE=$(grep -vE '^[[:space:]]*#' "$ROOT/tools/php-pgo.sh")
check "php-pgo.sh: never calls systemctl" bash -c '! grep -qw systemctl <<<"$1"' _ "$PGO_CODE"
check "php-pgo.sh: never sets fastcgi_keep_conn or an upstream keepalive (a single worker stalls)" \
  bash -c '! grep -qE "fastcgi_keep_conn|keepalive [0-9]|upstream " <<<"$1"' _ "$PGO_CODE"
# Every code line that names the live PHP tree, the live nginx tree or
# /run/php is one of the known reads (an allowlist: a new write fails here).
# The run directory's own etc/ ($PGO_RUN/etc/...) is not the live tree.
pgo_live_refs() { # code
  sed 's#\$PGO_RUN/etc/##g' <<<"$1" | grep -E '/etc/php|/etc/nginx|/run/php|\$PHP_ETC|\$PGO_NGINX_DIR|include *=' \
    | grep -vxE 'PGO_NGINX_DIR=\$\{PHP_BUILD_NGINX:-/etc/nginx\}' \
    | grep -vF 'install -m 644 "$PHP_ETC/$ver/fpm/php.ini" "php.ini"' \
    | grep -vF 'pgo_why "no $PHP_ETC/$ver/fpm/php.ini to train with"' \
    | grep -vF 'pgo_confd_copy "$PHP_ETC/$ver/fpm/conf.d" "conf.d"' \
    | grep -vF '"$PGO_NGINX_DIR/nginx.conf" 2>/dev/null) || true' \
    | grep -vF 'grep -rhoE ' \
    | grep -vF 'for f in "$PGO_NGINX_DIR"/conf.d/*.conf; do' || true
}
check "php-pgo.sh: the live /etc/php, /etc/nginx and /run/php are only read" test -z "$(pgo_live_refs "$PGO_CODE")"
check "php-pgo.sh: the read-only check sees the reads it allows (not vacuous)" \
  test "$(sed 's#\$PGO_RUN/etc/##g' <<<"$PGO_CODE" | grep -cE '\$PHP_ETC|\$PGO_NGINX_DIR')" -ge 4
check "php-pgo.sh: one worker (pm.max_children = 1) and process_control_timeout = 60s" \
  bash -c 'grep -qx "pm.max_children = 1" "$1" && grep -qx "process_control_timeout = 60s" "$1"' _ "$ROOT/tools/php-pgo.sh"
check "php-pgo.sh: the profile file is %m (never %p) and the master's early file is deleted" \
  bash -c 'grep -qF "fpm-%m.profraw" "$1" && ! grep -vE "^[[:space:]]*#" "$1" | grep -qF "%p" && grep -qF "rm -f \"\$PGO_RUN/prof/\$n/\"*.profraw" "$1"' _ "$ROOT/tools/php-pgo.sh"
check "php-pgo.sh: GET only (no -d/--data/-X/-F in the crawl), no cookies, no redirects followed" \
  bash -c '! grep -E "curl|pgo_curl" <<<"$1" | grep -qE -- " (-d|--data[a-z-]*|-X|-F|--form|-b|--cookie|-c|--cookie-jar|-L|--location) "' _ "$PGO_CODE"
check "ci.yml: php-pgo.sh is syntax-checked and shellchecked with the tools" \
  bash -c '[[ $(grep -c "tools/php-pgo.sh" "$1") -ge 2 ]]' _ "$ROOT/.github/workflows/ci.yml"
check "README and CHANGELOG document SETUP_PHP_PGO and SETUP_PHP_BUILD_PGO" \
  bash -c 'grep -q "SETUP_PHP_PGO" "$1" && grep -q "SETUP_PHP_BUILD_PGO" "$1" && grep -q "SETUP_PHP_PGO" "$2"' _ "$ROOT/README.md" "$ROOT/CHANGELOG.md"

# ---------------------------------------------------------------------------
# Per-module unit tests (tests/unit/*.sh, 1.22.0)
# ---------------------------------------------------------------------------
# Each file is sourced in its own subshell: a unit file may run on its own
# (it resets PASS/FAIL, redefines check and ends with its own TOTAL and
# status), so it must not reset this suite's counters or end it early.  Its
# PASS/FAIL/SKIP lines are printed and added to the totals here; a file that
# stops without reporting a failure counts as one.
for f in "$ROOT"/tests/unit/*.sh; do
  [[ -f $f ]] || continue
  printf '\n== %s\n' "${f#"$ROOT"/}"
  u_rc=0
  # shellcheck disable=SC1090
  u_out=$( ( source "$f" ) 2>&1 ) || u_rc=$?
  printf '%s\n' "$u_out" | grep -v '^TOTAL ' || true
  u_pass=$(printf '%s\n' "$u_out" | grep -c '^PASS  ' || true)
  u_fail=$(printf '%s\n' "$u_out" | grep -c '^FAIL  ' || true)
  u_skip=$(printf '%s\n' "$u_out" | grep -c '^SKIP  ' || true)
  PASS=$((PASS + u_pass)) FAIL=$((FAIL + u_fail)) SKIP=$((SKIP + u_skip))
  if (( u_rc != 0 && u_fail == 0 )); then
    t_fail "${f#"$ROOT"/} stopped with status $u_rc before reporting a failure"
  fi
done
unset f u_rc u_out u_pass u_fail u_skip

printf '\nTOTAL pass=%d fail=%d skip=%d\n' "$PASS" "$FAIL" "$SKIP"
[[ $FAIL -eq 0 ]]
