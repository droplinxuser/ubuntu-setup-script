#!/usr/bin/env bash
# Unit tests for the 1.22.53 write and delete safety: atomic configuration
# writes (atomic_replace, commit_if_changed, sed_in_place, the sysctl and
# MariaDB base-block writers, the profile reset), failed writes that end a
# run FAILED (write_failed), deletes confined to setup.sh's own paths
# (owned_rm_tree and the environment the driver ignores), and the XenForo
# config.php writers that read as the file's owner and never follow a
# symlink (app_conf_read, app_conf_replace).
# No root and no services: every file is a fixture under /tmp.
# Usage: bash tests/unit/t-safety.sh
# shellcheck disable=SC2034,SC2317,SC2329
set -Eeuo pipefail

if [[ -n ${SCRIPT_VERSION:-} ]]; then
  exec bash "${BASH_SOURCE[0]}"
fi

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
PASS=0
FAIL=0
SKIP=0
TMP=$(mktemp -d /tmp/setup-test-safety.XXXXXX)
trap 'chmod -R u+w "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT

export SETUP_TEST_SOURCE_ONLY=1
export SETUP_STATE_DIR="$TMP/state"
# shellcheck disable=SC1090,SC1091
source "$ROOT/setup.sh"
trap - ERR
WRITE_FAIL_LOG="$TMP/write-failures"

t_pass() { PASS=$((PASS + 1)); printf 'PASS  %s\n' "$*"; }
t_skip() { SKIP=$((SKIP + 1)); printf 'SKIP  %s\n' "$*"; }
t_fail() {
  FAIL=$((FAIL + 1))
  printf 'FAIL  %s\n' "$*"
  printf '::error file=tests/unit/t-safety.sh,title=Safety test failed::%s\n' "$*"
}
check() {
  local desc=$1
  shift
  if "$@"; then t_pass "$desc"; else t_fail "$desc"; fi
}
has() { [[ $1 == *"$2"* ]]; }
lacks() { [[ $1 != *"$2"* ]]; }
inode() { stat -c %i -- "$1"; }
ROOT_USER=0
(( EUID == 0 )) && ROOT_USER=1

# ---------------------------------------------------------------------------
# commit_if_changed / atomic_replace
# ---------------------------------------------------------------------------
D=$TMP/etc; mkdir -p "$D"
st=$TMP/staged; printf 'a = 1\n' > "$st"
rc=0; commit_if_changed "$D/new.conf" "$st" || rc=$?
check "commit: a new file is written (0)" test "$rc" = 0
check "commit: the new file has the staged bytes" cmp -s "$D/new.conf" "$st"
rc=0; commit_if_changed "$D/new.conf" "$st" || rc=$?
check "commit: identical content returns 1" test "$rc" = 1
chmod 640 "$D/new.conf"
before=$(inode "$D/new.conf")
printf 'a = 2\n' > "$st"
rc=0; commit_if_changed "$D/new.conf" "$st" || rc=$?
check "commit: changed content returns 0" test "$rc" = 0
check "commit: the file is replaced by rename (new inode)" test "$(inode "$D/new.conf")" != "$before"
check "commit: the mode of the old file is kept" test "$(stat -c %a "$D/new.conf")" = 640
check "commit: no scratch file is left beside it" bash -c '! compgen -G "$1/.*.setup-new.*" >/dev/null' _ "$D"

# A symlinked live file: the target changes, the link stays.
printf 'x\n' > "$D/real.conf"; ln -s real.conf "$D/link.conf"
printf 'y\n' > "$st"
commit_if_changed "$D/link.conf" "$st" || true
check "commit: a symlink is kept" test -L "$D/link.conf"
check "commit: its target gets the content" grep -qx y "$D/real.conf"

# A failed write keeps the live file, returns 2 and is recorded.
if (( ROOT_USER )); then
  t_skip "commit: write failure (root ignores directory permissions)"
else
  RO=$TMP/ro; mkdir -p "$RO"; printf 'keep\n' > "$RO/live.conf"; chmod 555 "$RO"
  printf 'new\n' > "$st"
  rm -f "$WRITE_FAIL_LOG"
  rc=0; commit_if_changed "$RO/live.conf" "$st" 2>/dev/null || rc=$?
  check "commit: an unwritable directory returns 2" test "$rc" = 2
  check "commit: the live file is unchanged after a failed write" grep -qx keep "$RO/live.conf"
  check "commit: the failure is recorded (write_fail_count 1)" test "$(write_fail_count)" = 1
  rc=0; sed_in_place 's/keep/gone/' "$RO/live.conf" 2>/dev/null || rc=$?
  check "sed_in_place: a failed swap returns non-zero" test "$rc" != 0
  check "sed_in_place: the live file is unchanged after a failed swap" grep -qx keep "$RO/live.conf"
  check "sed_in_place: the failure is recorded" test "$(write_fail_count)" = 2
  chmod 755 "$RO"
fi
rm -f "$WRITE_FAIL_LOG"
check "write_fail_count: 0 without failures" test "$(write_fail_count)" = 0

printf 'k = 1\n' > "$D/sed.conf"; chmod 600 "$D/sed.conf"
sed_in_place 's/1/2/' "$D/sed.conf"
check "sed_in_place: content changed" grep -qx 'k = 2' "$D/sed.conf"
check "sed_in_place: mode kept" test "$(stat -c %a "$D/sed.conf")" = 600

# run_service turns a recorded write failure into FAILED.
SERVICE_ORDER=(probe)
writes_badly() { write_failed /etc/example.conf "test" 2>/dev/null; return 0; }
run_service probe writes_badly >/dev/null 2>&1 || true
check "run_service: a recorded write failure marks the step FAILED" test "${SVC_STATUS[probe]:-}" = FAILED
rm -f "$WRITE_FAIL_LOG"
writes_well() { return 0; }
run_service probe writes_well >/dev/null 2>&1 || true
check "run_service: a clean step stays OK" test "${SVC_STATUS[probe]:-}" = OK

# 1.22.106: the steps main() runs after the installers.  The real lines, from
# the security pass to the exit, run with every step stubbed.
eval "closing_steps() {
$(sed -n '/^  # Run the security pass last/,/^}/p' "$ROOT/lib/restart.sh")"
closing() ( # BASIC|DOMAIN [code that replaces stubs] -> output, then rc=N
  WRITE_FAIL_LOG=$TMP/closing-failures; rm -f "$WRITE_FAIL_LOG"
  printf '/etc/earlier.conf\n' > "$WRITE_FAIL_LOG"   # an installer's own failure
  ENABLED=([$1]=1); SVC_STATUS=([$1]=OK); SVC_SECONDS=([$1]=1); SERVICE_ORDER=("$1")
  harden_system() { :; }; harden_wordpress() { :; }; tune_xenforo_gzip() { :; }
  write_cron() { :; }; crontab() { :; }
  watchdog_ensure() { printf 'WATCHDOG RAN\n'; }
  run_post_domain_optimize() { :; }
  eval "${2:-}"
  ( set -e; closing_steps ) 2>&1 && rc=0 || rc=$?
  printf 'rc=%s\n' "$rc"
)
for s in basic domain; do
  out=$(closing "$s")
  check "closing steps (--$s): all good exits 0 with no FAILED row" \
    bash -c '[[ $1 == *"completed successfully"*"rc=0" && $1 != *FAILED* ]]' _ "$out"
  for f in harden_system:hardening harden_wordpress:wordpress tune_xenforo_gzip:xf-gzip write_cron:crontab watchdog_ensure:watchdog; do
    out=$(closing "$s" "${f%%:*}() { return 1; }")
    check "closing steps (--$s): a failed ${f%%:*} is in the summary and the exit status" \
      bash -c 'grep -qE "^$2 +FAILED" <<<"$1" && [[ $1 == *"rc=1" && $1 != *"completed successfully"* ]]' _ "$out" "${f#*:}"
  done
done
out=$(closing basic 'harden_system() { return 1; }')
check "closing steps: the ones after a failed step still run" has "$out" "WATCHDOG RAN"
out=$(closing basic 'harden_system() { write_failed /etc/example.conf; return 0; }')
check "closing steps: a write failure behind a 0 status fails the run and names only its file" \
  bash -c 'grep -qE "^writes +FAILED" <<<"$1" && [[ $1 == *"after the installs: /etc/example.conf"*"rc=1" && $1 != *earlier.conf* ]]' _ "$out"
out=$(closing basic 'unset -f crontab; write_cron() { return 1; }; PATH=$TMP/no-cron; hash -r')
check "closing steps: a host without crontab only gets a warning" \
  bash -c '[[ $1 == *"crontab is not installed"*"rc=0" ]]' _ "$out"
hs_rc() ( # does harden_system report a step that could not write?
  want=$1
  apt_auto_upgrades_off() { return "$want"; }
  rc=0; harden_system 0 >/dev/null 2>&1 || rc=$?; printf '%s' "$rc"
)
check "harden_system: an APT periodic file that cannot be handled is a failure" test "$(hs_rc 1)" = 1
check "harden_system: 0 otherwise" test "$(hs_rc 0)" = 0

check "run_optimize: write failures make the run FAILED" has "$(declare -f run_optimize)" 'wfail=$(write_fail_count)'

# ---------------------------------------------------------------------------
# Writers that used to truncate and append
# ---------------------------------------------------------------------------
check "configure_sysctl: built in a scratch copy, swapped with commit_if_changed" \
  has "$(declare -f configure_sysctl)" 'commit_if_changed /etc/sysctl.conf "$sc"'
check "configure_sysctl: never appends to the live file" lacks "$(declare -f configure_sysctl)" '>> /etc/sysctl.conf'
cnf=$TMP/50-server.cnf
printf '[mysqld]\nuser = mysql\n' > "$cnf"
nofile_internal() { printf '524288\n'; }
rc=0; mariadb_write_base_block "$cnf" 127.0.0.1 || rc=$?
check "mariadb base block: written (0)" test "$rc" = 0
check "mariadb base block: one managed block" test "$(grep -cxF "$MARIADB_BEGIN" "$cnf")" = 1
check "mariadb base block: bind address inside the block" grep -qx 'bind-address = 127.0.0.1' "$cnf"
before=$(inode "$cnf")
rc=0; mariadb_write_base_block "$cnf" 127.0.0.1 || rc=$?
check "mariadb base block: a second identical write returns 0" test "$rc" = 0
check "mariadb base block: an unchanged file is not rewritten" test "$(inode "$cnf")" = "$before"
check "reset: the original pins are copied, not moved" lacks "$(declare -f reset_operator_overrides)" 'preserve_to_tmp "$f"'
check "reset: the kept pins are swapped in atomically" has "$(declare -f reset_operator_overrides)" 'atomic_replace "$f" "$staged"'

# ---------------------------------------------------------------------------
# owned_rm_tree and the environment the driver ignores
# ---------------------------------------------------------------------------
V=$TMP/victim; mkdir -p "$V"; : > "$V/keep"
out=$( SETUP_TEST_SOURCE_ONLY=0; owned_rm_tree "$V" 2>&1 ) || true
check "owned_rm_tree: a path outside setup.sh's prefixes is refused" test -f "$V/keep"
check "owned_rm_tree: the refusal is reported" has "$out" "Refusing to remove"
out=$( SETUP_TEST_SOURCE_ONLY=0; owned_rm_tree /usr/local/lib/setup-nginx/../../../etc 2>&1 ) || true
check "owned_rm_tree: a dot-dot path is refused" has "$out" "not a canonical path"
out=$( SETUP_TEST_SOURCE_ONLY=0; owned_rm_tree /etc/nginx 2>&1 ) || true
check "owned_rm_tree: /etc/nginx is refused" has "$out" "Refusing to remove /etc/nginx"
owned_rm_tree "$V"
check "owned_rm_tree: the unit tests may remove a fixture" test ! -e "$V"
for fn in nginx_build_purge valkey_build_purge centrifugo_build_purge php_build_purge watchdog_remove; do
  if declare -F "$fn" >/dev/null; then
    check "$fn: deletes through owned_rm_tree" has "$(declare -f "$fn")" "owned_rm_tree"
  else
    t_fail "$fn: function not found"
  fi
done
# Every path variable a library takes from the environment is unset by the
# driver outside the unit tests.
unset_cmd=$(sed -n '/^  unset NGINX_ROOT /,/SETUP_PURGE_UNIT_DIR$/p' "$ROOT/setup.sh")
unset_list=$(tr -s ' \\\n' '\n' <<<"$unset_cmd")
missing=""
while IFS= read -r v; do
  [[ -n $v ]] || continue
  grep -qxF -- "$v" <<<"$unset_list" || missing+="$v "
done < <(grep -hoE '^[A-Z_]+=\$\{[A-Z_]+:-/' "$ROOT"/lib/*.sh | sed -E 's/^[A-Z_]+=\$\{([A-Z_]+):-\//\1/' | sort -u)
check "setup.sh unsets every environment path a library reads (missing: ${missing:-none})" test -z "$missing"
out=$(env NGINX_ROOT=/etc/nginx SETUP_WATCHDOG_SRC=/tmp/evil bash -c "$unset_cmd"'; printf "%s|%s" "${NGINX_ROOT:-}" "${SETUP_WATCHDOG_SRC:-}"' 2>/dev/null || true)
check "setup.sh: exported NGINX_ROOT and SETUP_WATCHDOG_SRC are dropped (got '${out}')" test "$out" = "|"
check "setup.sh: the unset runs only outside the unit tests and matrix dry runs" \
  bash -c '[[ $(grep -B1 "^  unset NGINX_ROOT " "$1" | head -n1) == "if (( ! SETUP_KEEP_TEST_PATHS )); then" ]]' _ "$ROOT/setup.sh"
# 1.22.58: the dry-run matrix's fixture paths survive only a --dry-run.
guard_cmd=$(sed -n '/^SETUP_KEEP_TEST_PATHS=0$/,/SETUP_PURGE_UNIT_DIR$/p' "$ROOT/setup.sh")$'\nfi'
out=$(env -u SETUP_TEST_SOURCE_ONLY SETUP_TEST_DRY_FIXTURE=1 NGINX_BIN=/fx/nginx bash -c "$guard_cmd"'; printf "%s" "${NGINX_BIN:-}"' _ --dry-run --centrifugo 2>/dev/null || true)
check "setup.sh: SETUP_TEST_DRY_FIXTURE=1 keeps fixture paths for a --dry-run (got '${out}')" test "$out" = /fx/nginx
out=$(env -u SETUP_TEST_SOURCE_ONLY SETUP_TEST_DRY_FIXTURE=1 NGINX_BIN=/fx/nginx bash -c "$guard_cmd"'; printf "%s" "${NGINX_BIN:-}"' _ --centrifugo 2>/dev/null || true)
check "setup.sh: SETUP_TEST_DRY_FIXTURE=1 is ignored by a real run (got '${out}')" test -z "$out"

# ---------------------------------------------------------------------------
# XenForo config.php: read as the owner, never follow a symlink
# ---------------------------------------------------------------------------
X=$TMP/xf; mkdir -p "$X/src"
printf '<?php\n$config = [];\n' > "$X/src/config.php"; chmod 640 "$X/src/config.php"
printf 'root-only secret\n' > "$TMP/secret"; chmod 600 "$TMP/secret"
check "app_conf_read: a regular file is read" has "$(app_conf_read "$X/src/config.php")" '$config'
ln -s "$TMP/secret" "$X/src/link.php"
check "app_conf_read: a symlink is refused" bash -c '! "$@"' _ app_conf_read "$X/src/link.php"
printf '<?php\n$config = ["x" => 1];\n' > "$st"
before=$(inode "$X/src/config.php")
check "app_conf_replace: replaces a regular file" app_conf_replace "$X/src/config.php" "$st"
check "app_conf_replace: new inode (rename)" test "$(inode "$X/src/config.php")" != "$before"
check "app_conf_replace: mode kept" test "$(stat -c %a "$X/src/config.php")" = 640
check "app_conf_replace: no scratch file left" bash -c '! compgen -G "$1/src/.config.php.setup-*" >/dev/null' _ "$X"
check "app_conf_replace: a symlinked file is refused" bash -c '! "$@"' _ app_conf_replace "$X/src/link.php" "$st"
check "app_conf_replace: the symlink target is untouched" grep -qx 'root-only secret' "$TMP/secret"
mkdir -p "$TMP/elsewhere"; printf '<?php\n' > "$TMP/elsewhere/config.php"
mkdir -p "$TMP/xf2"; ln -s "$TMP/elsewhere" "$TMP/xf2/src"
check "app_conf_replace: a symlinked src/ is refused" bash -c '! "$@"' _ app_conf_replace "$TMP/xf2/src/config.php" "$st"

# tune_xenforo_gzip end to end: a regular config gets the block, a symlink
# swapped in is left alone and its target is never read into the forum.
XF_MEMBER_GZIP=nginx
persist_xf_member_gzip() { :; }
php_cli_path() { return 1; }
HW=()
harden_warn() { HW+=("$*"); }
harden_note() { :; }
printf '<?php\n$config = [];\n' > "$X/src/config.php"
app_find_xenforo_configs() { printf '%s\n' "$X/src/config.php" "$X/src/link.php"; }
tune_xenforo_gzip >/dev/null 2>&1 || true
check "tune_xenforo_gzip: the block is written to the regular config" grep -qF "$XF_GZIP_BEGIN" "$X/src/config.php"
check "tune_xenforo_gzip: the symlinked config is reported" has "${HW[*]}" "link.php is a symlink"
check "tune_xenforo_gzip: the symlink target is unchanged" bash -c '[[ $(cat "$1") == "root-only secret" ]]' _ "$TMP/secret"
check "centrifugo_xf_apply: reads a snapshot and writes with app_conf_replace" \
  bash -c 'f=$(declare -f centrifugo_xf_apply 2>/dev/null || true); [[ -z $f ]] && f=$(cat "$1"); [[ $f == *app_conf_read* && $f == *app_conf_replace* ]]' _ "$ROOT/lib/centrifugo.sh"

# --optimize converges DNS and UFW only where --basic set them up (1.22.53).
conv() { # dns-recorded ufw-state -> which configurers ran
  ( D=$TMP/conv; mkdir -p "$D" "$BACKUP_DIR"
    rm -f "$BACKUP_DIR/dns_servers.conf.recorded" "$STATE_DIR/ufw-active-before"
    if [[ $1 == 1 ]]; then printf 'absent\n' > "$BACKUP_DIR/dns_servers.conf.recorded"; fi
    if [[ $2 == 1 ]]; then printf 'inactive\n' > "$STATE_DIR/ufw-active-before"; fi
    configure_dns() { printf 'dns '; }; configure_ufw() { printf 'ufw '; }; info() { :; }
    ufw() { :; }
    optimize_converge_dns_ufw "$D/no-dropin" )
}
check "converge: a --basic host gets DNS and UFW" bash -c '[[ $1 == "dns ufw " ]]' _ "$(conv 1 1)"
check "converge: an adopted host keeps both" bash -c '[[ -z $1 ]]' _ "$(conv 0 0)"
rm -f "$BACKUP_DIR/dns_servers.conf.recorded" "$STATE_DIR/ufw-active-before"
check "converge: run_os_tuning calls it" has "$(declare -f run_os_tuning)" "optimize_converge_dns_ufw"

# 1.22.57: a fresh install starts from the same profile as --optimize.
out=$( export TCP_CC=cubic QDISC=fq_codel STORAGE_CLASS=hdd SETUP_PHP_WORKERS_PER_CPU=2 SETUP_BROTLI_LEVEL=9
  warn() { echo "WARN $*"; }; tuning_env_reset
  printf "%s/%s/%s/%s/%s\n" "$TCP_CC" "$QDISC" "${STORAGE_CLASS-unset}" "${SETUP_PHP_WORKERS_PER_CPU-unset}" "${SETUP_BROTLI_LEVEL-unset}" 2>&1 ) || true
check "parity: tuning_env_reset drops the file pins and the tuning environment" has "$out" "bbr/fq/unset/unset/unset"
check "parity: ... and says which were ignored" has "$out" "SETUP_PHP_WORKERS_PER_CPU=2"
check "parity: the install path calls it before the explicit sizes and the plan" \
  bash -c 'b=$1; r=$(grep -n "tuning_env_reset" <<<"$b" | head -1 | cut -d: -f1); e=$(grep -n "record_explicit_options" <<<"$b" | head -1 | cut -d: -f1); p=$(grep -n "plan_install_budget" <<<"$b" | head -1 | cut -d: -f1); [[ -n $r && -n $e && -n $p ]] && (( r < e && e < p ))' _ "$(declare -f main)"

# 1.22.60: SETUP_UFW_SSH_LIMIT=0 is recorded, so a later plain --optimize
# (configure_ufw again) keeps the plain ALLOW instead of a limit.
UF=$TMP/ufw; mkdir -p "$UF"
ufw_run() { # env-assignment... -> the ufw commands configure_ufw ran
  : > "$UF/log"
  env "$@" SETUP_TEST_SOURCE_ONLY=1 SETUP_STATE_DIR="$UF/state" SETUP_TUNING_FILE="$UF/tuning" UFW_LOG="$UF/log" \
    bash -c 'source "$1/setup.sh" >/dev/null 2>&1; trap - ERR; set +eE
      step() { :; }; info() { :; }; warn() { :; }
      sshd_listen_ports() { printf "22\n"; }; ufw_align_sysctl() { :; }; ufw_ledger_update() { :; }
      ufw() {
        printf "%s\n" "$*" >> "$UFW_LOG"
        if [[ "$1 ${2:-}" == "show added" ]]; then printf "ufw allow 22/tcp\n"; fi
        return 0
      }
      configure_ufw >/dev/null 2>&1' _ "$ROOT" || true
  cat "$UF/log"
}
rm -f "$UF/tuning"
L1=$(ufw_run SETUP_UFW_SSH_LIMIT=0)
check "ufw: SETUP_UFW_SSH_LIMIT=0 writes a plain ALLOW" has "$L1" "insert 1 allow 22/tcp"
check "ufw: ... and is recorded as UFW_SSH_LIMIT=0 in the host file" grep -qx 'UFW_SSH_LIMIT=0' "$UF/tuning"
# A later run sees the host file's value (setup.sh sources the file).
L2=$(ufw_run "UFW_SSH_LIMIT=$(sed -n 's/^UFW_SSH_LIMIT=//p' "$UF/tuning")")
check "ufw: a later plain --optimize keeps the ALLOW (no limit inserted)" \
  bash -c '[[ $1 == *"insert 1 allow 22/tcp"* && $1 != *"insert 1 limit"* ]]' _ "$L2"
L3=$(ufw_run SETUP_UFW_SSH_LIMIT=1 UFW_SSH_LIMIT=0)
check "ufw: SETUP_UFW_SSH_LIMIT=1 wins over the host file and is recorded" \
  bash -c '[[ $1 == *"insert 1 limit 22/tcp"* ]] && grep -qx "UFW_SSH_LIMIT=1" "$2"' _ "$L3" "$UF/tuning"
rm -f "$UF/tuning"
L4=$(ufw_run)
check "ufw: no option and no record -> the limit, nothing recorded" \
  bash -c '[[ $1 == *"insert 1 limit 22/tcp"* && ! -e $2 ]]' _ "$L4" "$UF/tuning"

check "ufw: UFW_SSH_LIMIT survives the profile reset (RESET_KEEP_PINS, 1.22.70)" \
  bash -c 'printf "%s\n" "${@}" | grep -qx UFW_SSH_LIMIT' _ "${RESET_KEEP_PINS[@]}"

# ---------------------------------------------------------------------------
# 1.22.70: /etc/default/setup-tuning is parsed, never sourced
# ---------------------------------------------------------------------------
check "tuning file: setup.sh no longer sources the host file" \
  bash -c '! grep -qE "^[[:space:]]*(\.|source)[[:space:]]+/etc/default/setup-tuning" "$1"' _ "$ROOT/setup.sh"
keys_a=$(printf '%s\n' $SETUP_TUNING_KEYS | sort | tr '\n' ' ')
keys_b=$(printf '%s\n' "${RESET_KEEP_PINS[@]}" | sort | tr '\n' ' ')
check "tuning file: the keys read are exactly RESET_KEEP_PINS" test "$keys_a" = "$keys_b"
TF=$TMP/tuning-parse
pwned=$TMP/pwned
v_ext=$(printf '%q' 'redis,imagick')
v_ovr=$(printf '%q' 'a b"c')
cat > "$TF" <<EOF
# comment
PHP_PGO=0
export ANUBIS=1
  XF_JOB_CRON='1'
CENTRIFUGO_DOMAINS="a.example,b.example"
PHP_EXT_EXTRA=$v_ext
PHP_OPCACHE_FILE_OVERRIDE=$v_ovr
NGINX_ROOT=/etc/nginx
SETUP_WATCHDOG_SRC=$TMP/evil
CENTRIFUGO_VERSION=\$(touch $pwned)
NODE_MAJOR=\`touch $pwned\`
SERVICE_WATCHDOG="\$(touch $pwned)"
EOF
out=$(env -i PATH="$PATH" bash -c '
  unset PHP_PGO ANUBIS XF_JOB_CRON CENTRIFUGO_DOMAINS PHP_EXT_EXTRA PHP_OPCACHE_FILE_OVERRIDE NGINX_ROOT SETUP_WATCHDOG_SRC CENTRIFUGO_VERSION NODE_MAJOR SERVICE_WATCHDOG
  eval "$(sed -n "/^SETUP_TUNING_KEYS=/p; /^setup_tuning_load() {/,/^}/p" "$1")"
  SETUP_TUNING_REFUSED=""
  setup_tuning_load "$2"
  printf "%s|" "${PHP_PGO-}" "${ANUBIS-}" "${XF_JOB_CRON-}" "${CENTRIFUGO_DOMAINS-}" "${PHP_EXT_EXTRA-}" "${PHP_OPCACHE_FILE_OVERRIDE-}" "${NGINX_ROOT-unset}" "${SETUP_WATCHDOG_SRC-unset}" "${CENTRIFUGO_VERSION-unset}" "${NODE_MAJOR-unset}" "${SERVICE_WATCHDOG-unset}"
  printf "refused=%s" "$SETUP_TUNING_REFUSED"' _ "$ROOT/setup.sh" "$TF")
check "tuning file: plain, export, quoted and %q values are read as data" \
  has "$out" '0|1|1|a.example,b.example|redis,imagick|a b"c|'
check "tuning file: path keys (NGINX_ROOT, SETUP_WATCHDOG_SRC) are not read" has "$out" '|unset|unset|'
check "tuning file: \$(...) and backtick values are refused, not run" test ! -e "$pwned"
check "tuning file: the refused keys are named" has "$out" 'refused=CENTRIFUGO_VERSION NODE_MAJOR SERVICE_WATCHDOG'

# ---------------------------------------------------------------------------
# 1.22.70: pinned nginx tree and backup utility
# ---------------------------------------------------------------------------
PT=$TMP/pintree; mkdir -p "$PT/a/sub" "$PT/b"
printf 'one\n' > "$PT/a/x.conf"; printf 'two\n' > "$PT/a/sub/y.sh"
h1=$(tree_content_sha256 "$PT/a")
check "tree hash: 64 hex" bash -c '[[ $1 =~ ^[0-9a-f]{64}$ ]]' _ "$h1"
h_tool=$(bash -c 'source <(sed -n "/^if command -v sha256sum/p; /^tree_hash() {/,/^}/p" "$1"); tree_hash "$2"' _ "$ROOT/tools/pin-trees.sh" "$PT/a")
check "tree hash: setup.sh and tools/pin-trees.sh agree" test "$h1" = "$h_tool"
printf 'one!\n' > "$PT/a/x.conf"
check "tree hash: a changed file changes the hash" test "$(tree_content_sha256 "$PT/a")" != "$h1"
printf 'one\n' > "$PT/a/x.conf"
out=$(pinned_tree_ok T "$PT/a" pin1 pin1 "$h1" https://u https://u 2>&1); rc=$?
check "pin: the pinned ref with the right hash is accepted" test "$rc" = 0
out=$(pinned_tree_ok T "$PT/a" pin1 pin1 "$(printf '0%.0s' {1..64})" https://u https://u 2>&1) && rc=0 || rc=$?
check "pin: the pinned ref with another hash is refused" test "$rc" = 1
check "pin: ... and the refusal says so" has "$out" 'does not match its pinned SHA-256'
out=$(pinned_tree_ok T "$PT/a" main pin1 "$h1" https://u https://u 2>&1) && rc=0 || rc=$?
check "pin: an operator ref is used, with an unverified warning" bash -c '[[ $1 == 0 && $2 == *"not the release pin"* ]]' _ "$rc" "$out"
out=$(pinned_tree_ok T "$PT/a" pin1 pin1 "$h1" https://fork https://u 2>&1) && rc=0 || rc=$?
check "pin: another URL at the pin is used unverified, with a warning" bash -c '[[ $1 == 0 && $2 == *"not the release pin"* ]]' _ "$rc" "$out"

# 1.22.100: a second signal cannot cut the recovery in the EXIT handlers.
sig_probe() { # handler name -> what it did after a signal in the middle
  bash -c 'eval "$1"; set -Ee; trap "exit 130" INT; trap "exit 143" TERM; trap "exit 129" HUP; trap "exit 141" PIPE
    eval "$2"; trap probe EXIT; kill -TERM $$; sleep 1' _ \
    "probe() { $(sed -n "/^$1()/,/^}/p" "$2" | sed -n '2,/set +e/p'); kill -INT \$\$; kill -HUP \$\$; false; echo resumed; }" : 2>/dev/null || true
}
check "signals: on_exit finishes after a second signal" test "$(sig_probe on_exit "$ROOT/lib/restart.sh")" = resumed
check "signals: the --run-service guard as well" test "$(sig_probe run_service_exit_guard "$ROOT/lib/runner.sh")" = resumed

# A signal while a tier is being stopped: systemd finishes the stop job after
# its client is gone, and the EXIT handler still brings that tier back.  Only
# the tiers that ran before the pause are started.
PW=$TMP/pause; mkdir -p "$PW/bin"
cat > "$PW/bin/systemctl" <<'EOS'
#!/bin/bash
# Unit states in $PW_S; a stop job outlives the client that asked for it.
u=${*: -1}; u=${u%.service}; s=$PW_S/$u
case $1 in
  is-active) [[ $(cat "$s" 2>/dev/null) == active ]] ;;
  show) echo 4242 ;;
  list-units) for f in "$PW_S"/php*-fpm; do [[ $(cat "$f") == active ]] && echo "${f##*/}.service loaded active running x"; done; exit 0 ;;
  stop)
    echo "stop $u" >> "$PW_S/calls"
    [[ $u == "${PW_REFUSE:-}" ]] && exit 1
    setsid bash -c ': > "$1.job"; sleep 0.5; echo inactive > "$1"; mv "$1.job" "$1.done"' _ "$s" >/dev/null 2>&1 &
    until [[ -e $s.job || -e $s.done ]]; do sleep 0.05; done
    if [[ $u == "${PW_AT:-}" ]]; then
      if [[ $PW_TO == group ]]; then kill -TERM 0; else kill -TERM "$PW_PID"; fi
    fi
    until [[ -e $s.done ]]; do sleep 0.05; done ;;
  start)
    echo "start $u" >> "$PW_S/calls"
    while [[ -e $s.job ]]; do sleep 0.05; done
    echo active > "$s" ;;
esac
EOS
chmod 755 "$PW/bin/systemctl"
pause_sig() { # unit-stopped-at-the-signal group|pid exit-handler nginx-before -> rc and the states after
  local s rc=0
  s=$(mktemp -d "$PW/s.XXXXXX")
  printf '%s\n' "$4" > "$s/nginx"; echo active > "$s/php8.5-fpm"; echo inactive > "$s/php8.4-fpm"
  PATH="$PW/bin:$PATH" PW_S=$s PW_AT=$1 PW_TO=$2 SETUP_WATCHDOG_STATE_DIR=$s/wd setsid -w bash -c '
    export PW_PID=$$ SETUP_TEST_SOURCE_ONLY=1
    source "$1/setup.sh"; trap - ERR
    trap "$2" EXIT; trap "exit 143" TERM
    opt_pause_web_frontends; exit 0' _ "$ROOT" "$3" >/dev/null 2>&1 || rc=$?
  # The stop job may end after the run did.
  while compgen -G "$s/*.job" >/dev/null; do sleep 0.05; done
  printf '%s nginx=%s php=%s old=%s' "$rc" "$(cat "$s/nginx")" "$(cat "$s/php8.5-fpm")" "$(cat "$s/php8.4-fpm")"
}
for to in group pid; do
  for u in nginx php8.5-fpm; do
    check "signals: TERM to the $to while $u is being stopped: both tiers run again" \
      test "$(pause_sig "$u" "$to" on_exit active)" = "143 nginx=active php=active old=inactive"
  done
done
check "signals: ... in an install step as well (run_service's guard)" \
  test "$(pause_sig php8.5-fpm group run_service_exit_guard active)" = "143 nginx=active php=active old=inactive"
check "signals: ... an nginx stopped before the run stays stopped" \
  test "$(pause_sig php8.5-fpm group on_exit inactive)" = "143 nginx=inactive php=active old=inactive"
pause_refused() { # unit whose stop fails while it keeps running -> what is recorded
  local s
  s=$(mktemp -d "$PW/s.XXXXXX")
  echo active > "$s/nginx"; echo active > "$s/php8.5-fpm"
  ( export PATH="$PW/bin:$PATH" PW_S=$s PW_REFUSE=$1 WD_STATE_DIR=$s/wd
    opt_pause_web_frontends >/dev/null 2>&1
    printf 'nginx=%s php=%s' "$OPT_WEB_PAUSED_NGINX" "${OPT_WEB_PAUSED_PHP[*]}" )
}
check "pause: an nginx that did not stop is not recorded" test "$(pause_refused nginx)" = "nginx=0 php=php8.5-fpm.service"
check "pause: a PHP-FPM that did not stop is not recorded" test "$(pause_refused php8.5-fpm)" = "nginx=1 php="

# The pause on disk (1.22.106): a run killed hard leaves the units it stopped
# in the watchdog's state directory; a resume takes off what really started.
pause_disk() { # snippet run after the pause [unit whose stop is refused] -> the records left
  local s
  s=$(mktemp -d "$PW/s.XXXXXX")
  echo active > "$s/nginx"; echo active > "$s/php8.5-fpm"; echo inactive > "$s/php8.4-fpm"
  PATH="$PW/bin:$PATH" PW_S=$s PW_REFUSE=${2:-} SETUP_WATCHDOG_STATE_DIR=$s/wd SETUP_TEST_SOURCE_ONLY=1 bash -c '
    source "$1/setup.sh"; trap - ERR; trap on_exit EXIT
    opt_pause_web_frontends; eval "$2"' _ "$ROOT" "$1" >/dev/null 2>&1 || true
  ( cd "$s/wd" 2>/dev/null && for f in *.paused; do [[ -f $f ]] && printf '%s=%s:%s ' "${f%.paused}" "$(cat "$f")" "$(stat -c %a "$f")"; done; true )
}
check "pause on disk: kill -9 leaves both stopped units, root-only, with their last start" \
  test "$(pause_disk 'kill -9 $$')" = "nginx.service=4242:600 php8.5-fpm.service=4242:600 "
check "pause on disk: a resume leaves nothing" test -z "$(pause_disk 'opt_resume_web_frontends')"
check "pause on disk: a unit whose start failed stays recorded" \
  test "$(pause_disk 'systemctl() { [[ $* != "start nginx" ]] && command systemctl "$@"; }; opt_resume_web_frontends || true; trap - EXIT')" = "nginx.service=4242:600 "
check "pause on disk: a unit that refused its stop is not recorded" \
  test "$(pause_disk 'kill -9 $$' nginx)" = "php8.5-fpm.service=4242:600 "
pause_nodir() { # the state directory cannot be created: the pause itself still works
  local s
  s=$(mktemp -d "$PW/s.XXXXXX"); : > "$s/file"
  echo active > "$s/nginx"; echo active > "$s/php8.5-fpm"
  ( set -Ee; export PATH="$PW/bin:$PATH" PW_S=$s; WD_STATE_DIR=$s/file/wd
    opt_pause_web_frontends; opt_resume_web_frontends ) >/dev/null 2>&1 || { echo failed; return 0; }
  printf '%s %s' "$(cat "$s/nginx")" "$(grep -c . "$s/calls")"
}
check "pause on disk: a record that cannot be written does not stop the run" test "$(pause_nodir)" = "active 4"

# The remote-bind line of --optimize names every address of network.host.
es_bind_line() { # elasticsearch.yml lines -> the report line
  ( yml=$TMP/es-bind.yml; printf '%s\n' "$@" 'xpack.security.enabled: false' > "$yml"
    elasticsearch_write_managed_yaml() { :; }; es_ufw_exposure() { printf 'restricted:192.0.2.9'; }
    opt_report() { printf '%s\n' "$*"; }
    ES_MANAGED_HOST="" active_bind=0
    eval "es_bind() { $(sed -n '/^optimize_elastic()/,/^}/p' "$ROOT/lib/service-optimizers.sh" \
      | sed -n '/^  net_host=/,/^  elasticsearch_write_systemd_limits/p' | sed '$d'); }"
    es_bind | grep '^- Remote bind' || true )
}
check "es bind: a block list is reported with every address" \
  has "$(es_bind_line 'network.host:' '  - 127.0.0.1' '  - 192.0.2.5')" 'network.host=127.0.0.1 192.0.2.5,'
check "es bind: a flow list as well" \
  has "$(es_bind_line 'network.host: ["127.0.0.1", "192.0.2.5"]')" 'network.host=127.0.0.1 192.0.2.5,'
check "es bind: a comment is not part of the address" \
  has "$(es_bind_line 'network.host: "192.0.2.5" # forum')" 'network.host=192.0.2.5,'
check "es bind: loopback only is no remote bind" \
  test -z "$(es_bind_line 'network.host: ["127.0.0.1", "::1"] # local')$(es_bind_line 'network.host: "localhost"')$(es_bind_line 'cluster.name: x')"

# A switch cut off in its handover ends: the saved log pipes are closed first.
check "signals: on_exit closes the handover log copies before it waits for the log" \
  bash -c 'b=$(sed -n "/^on_exit()/,/^}/p" "$1"); [[ $b == *"php_upgrade_window_end || true"*"trap - INT TERM HUP"*"finish_run_log"* ]]' _ "$ROOT/lib/restart.sh"

# 1.22.100: fleet-update.sh leaves the packages to --optimize.
FU=$ROOT/tools/fleet-update.sh
check "fleet-update: apt upgrades only with SKIP_APT=0" \
  bash -c 'awk "/^if \[\[ \\\$SKIP_APT == 0 \]\]; then/{on=1} /^else/{on=0} /^[^#]*apt-get.*(upgrade|autoremove)/{if(!on){bad=1}; n++} END{exit !(n && !bad)}" "$1"' _ "$FU"
check "fleet-update: that is not the default" grep -qxF 'SKIP_APT=${SKIP_APT:-}' "$FU"

# The documents name the level the code sets.
bl=$(nginx_brotli_level)
check "docs: README and SECURITY-PERFORMANCE.md name Brotli level $bl" \
  bash -c 'grep -q "applies Brotli $2 " "$1/README.md" && grep -q "Brotli $2 and gzip" "$1/README.md" && grep -q "dynamic Brotli $2 " "$1/SECURITY-PERFORMANCE.md"' _ "$ROOT" "$bl"

# 1.22.100: every absolute path default a caller's shell could replace is
# unset by setup.sh, or listed here with a reason to stay.
unset_list=$(sed -n '/^if (( ! SETUP_KEEP_TEST_PATHS ))/,/^fi/p' "$ROOT/setup.sh")
for n in NGINX_UNIT_FILE CERTBOT_DIR CERTBOT_BACKUP_ROOT CERTBOT_ETC PHP_BUILD_NGINX SETUP_WWW_ROOT SETUP_PURGE_UNIT_DIR; do
  check "env: $n is unset at start" grep -qwF "$n" <<<"$unset_list"
done
check "no empty pipeline stage (| 2>/dev/null |)" bash -c '! grep -rnF "| 2>/dev/null |" "$1"/lib "$1"/tools' _ "$ROOT"
big="{\"v\":\"ok\",\"pad\":\"$(head -c 200000 /dev/zero | tr '\0' x)\"}"
# shellcheck disable=SC1090
check "json_eval reads a text over 128 KiB" test "$(source <(sed -n '/^json_eval()/,/^}/p' "$ROOT/tools/build-common.sh"); json_eval 'print $d->{v};' "$big")" = ok
sed_in_place_fail() { ( sed_in_place() { return 1; }; f=$TMP/r.log; echo x > "$f"; redact_diagnostics "$f" ); }
check "diagnostics: a failed redaction is a failure" bash -c '[[ $1 != 0 ]]' _ "$(sed_in_place_fail; echo $?)"

printf '\nTOTAL pass=%d fail=%d skip=%d\n' "$PASS" "$FAIL" "$SKIP"
[[ $FAIL -eq 0 ]]
