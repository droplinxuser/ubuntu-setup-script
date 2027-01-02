# shellcheck shell=bash
# Sourced by setup.sh (not executed directly).
# ---------------------------------------------------------------------------
# Logging / small helpers
# ---------------------------------------------------------------------------
# Use UTC for every log line.  configure_timezone changes the host zone in the
# middle of a run, so a local-time log jumps by the offset (the 1.13.1 audit
# log showed 10:14 UTC followed by 18:15 PST and looked like an 8-hour run).
_timestamp() { date -u '+%Y-%m-%d %H:%M:%S UTC'; }
info() { printf '%s %s[INFO]%s %s\n' "$(_timestamp)" "$C_BLUE" "$C_RESET" "$*"; }
ok()   { printf '%s %s[ OK ]%s %s\n' "$(_timestamp)" "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf '%s %s[WARN]%s %s\n' "$(_timestamp)" "$C_YELLOW" "$C_RESET" "$*" >&2; }
die()  { trap - ERR; printf '%s %s[FAIL]%s %s\n' "$(_timestamp)" "$C_RED" "$C_RESET" "$*" >&2; exit 1; }
step() { printf '\n%s%s==> %s%s\n' "$C_BOLD" "$C_BLUE" "$*" "$C_RESET"; }

# The line a source build prints before it starts (1.22.41): what serves now
# and why it is rebuilt, or that there is nothing yet.
build_reason_line() { # component now reason
  local what=$1 now=$2 why=${3#stale: }
  now=${now#"$what: "}; now=${now%%, exts=*}
  if [[ -z $now || $why == "no build"* ]]; then printf '%s: building (none installed)' "$what"
  else printf '%s: rebuilding (now: %s) because %s' "$what" "$now" "$why"
  fi
}

# Long build and BOLT steps print a line every SETUP_HEARTBEAT_SECS (30 s) so
# a run that compiles for minutes never looks hung (1.22.41).  The ticker
# writes to stderr only, so a caller inside $(...) does not wait for it.
HEARTBEAT_PID=""
heartbeat_start() { # label [log]
  heartbeat_stop
  local label=$1 log=${2:-} secs=${SETUP_HEARTBEAT_SECS:-30} t0
  [[ $secs =~ ^[1-9][0-9]*$ ]] || return 0
  t0=$(date +%s)
  local parent=$BASHPID fd
  # sleep runs detached from the run log's pipe (an orphaned sleep would
  # hold tee open), and the TERM trap ends it at once.
  # After a kill -9 of this shell the ticker ends at its next tick, and it never
  # holds the run or build lock: a leftover one kept later runs and the
  # watchdog waiting (1.22.107).
  ( trap - ERR
    exec 9>&-
    for fd in "${NGINX_BUILD_LOCK_FD:-}" "${PHP_UPGRADE_LOCK_FD:-}"; do
      if [[ $fd =~ ^[0-9]+$ ]]; then exec {fd}>&-; fi
    done
    s=""
    trap '[[ -n $s ]] && kill "$s" 2>/dev/null; exit 0' TERM
    while :; do
      sleep "$secs" >/dev/null 2>&1 & s=$!
      wait "$s"
      kill -0 "$parent" 2>/dev/null || exit 0
      info "${label}: still running ($(( $(date +%s) - t0 )) s${log:+; log: ${log}})"
    done ) >&2 &
  HEARTBEAT_PID=$!
}
heartbeat_stop() {
  [[ -n $HEARTBEAT_PID ]] || return 0
  kill "$HEARTBEAT_PID" 2>/dev/null || true
  wait "$HEARTBEAT_PID" 2>/dev/null || true
  HEARTBEAT_PID=""
}

# ---------------------------------------------------------------------------
# Full run log
# ---------------------------------------------------------------------------
# Every run mirrors its complete stdout/stderr into setup_<timestamp>-<pid>.log
# in the directory the script was started from.  That log is the one deliberate
# output written outside /tmp: it is meant to be copied to a debugging agent,
# so it is neither temporary nor auto-expired.  Everything else stays in /tmp.
RUN_LOG_FILE=""
RUN_LOG_TEE_PID=""
RUN_LOG_STARTED=0
RUN_LOG_START_EPOCH=0

# Never write a password into the log header.  --mariadb pass=... is the only
# secret accepted on the command line today; keep the pattern broad enough to
# cover future password= options too.  secret=/key=/apikey= are refused
# (--centrifugo generates its secrets and takes none), but a mistyped one is
# masked before the refusal reaches the log.
log_safe_args() {
  local arg out=()
  for arg in "$@"; do
    case "$arg" in
      pass=*|password=*|*[Pp]assword=*) arg="${arg%%=*}=***" ;;
      secret=*|*[_-]secret=*|key=*|apikey=*|api_key=*|*[_-]key=*) arg="${arg%%=*}=***" ;;
    esac
    out+=("$arg")
  done
  printf '%s' "${out[*]}"
}

# systemd marks a failed unit with a leading bullet in --no-legend output
# ("● logrotate.service loaded failed failed ..."), so $1 is the bullet on
# current releases and the unit name on older ones.  Keep the log header
# useful instead of printing "●,●,●".
failed_unit_names() {
  awk '{ gsub(/\033\[[0-9;]*m/, ""); if ($1 == "●" || $1 == "*") print $2; else print $1 }' | paste -sd, -
}

log_environment() {
  local os_name="" os_ver="" virt="" ips="" failed="" mem="" disk=""
  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    os_name=$( . /etc/os-release; printf '%s' "${PRETTY_NAME:-${ID:-unknown}}" )
    os_ver=$( . /etc/os-release; printf '%s' "${VERSION_ID:-unknown}" )
  fi
  command -v systemd-detect-virt >/dev/null 2>&1 \
    && virt=$(systemd-detect-virt 2>/dev/null || true)
  command -v hostname >/dev/null 2>&1 \
    && ips=$(hostname -I 2>/dev/null || true)
  command -v systemctl >/dev/null 2>&1 \
    && failed=$(systemctl --failed --no-legend --no-pager 2>/dev/null | failed_unit_names || true)
  command -v free >/dev/null 2>&1 && mem=$(free -m 2>/dev/null | awk '/^Mem:/{printf "%sMB total, %sMB available", $2, $7}')
  command -v df >/dev/null 2>&1 && disk=$(df -Ph / 2>/dev/null | awk 'NR==2{printf "%s total, %s free on %s", $2, $4, $6}')

  printf '\n--- environment ---\n'
  printf 'Command      : %s %s\n' "$SCRIPT_NAME" "$(log_safe_args "$@")"
  printf 'Invocation   : %s\n' "${SCRIPT_INVOKED_AS:-$0}"
  printf 'Directory    : %s\n' "$PWD"
  printf 'Script dir   : %s\n' "$SCRIPT_DIR"
  printf 'PID / PPID   : %s / %s\n' "$$" "${PPID:-unknown}"
  printf 'User / EUID  : %s / %s\n' "$(id -un 2>/dev/null || printf unknown)" "${EUID:-unknown}"
  printf 'Umask        : %s\n' "$(umask)"
  printf 'Shell        : %s (bash %s)\n' "${SHELL:-unknown}" "$BASH_VERSION"
  printf 'OS           : %s (%s)\n' "$os_name" "$os_ver"
  printf 'Kernel       : %s\n' "$(uname -srmo 2>/dev/null || uname -a 2>/dev/null || printf unknown)"
  printf 'Architecture : %s\n' "$(dpkg --print-architecture 2>/dev/null || uname -m 2>/dev/null || printf unknown)"
  printf 'Virtualization: %s\n' "${virt:-none/unknown}"
  printf 'CPU          : %s logical CPUs\n' "$(nproc 2>/dev/null || printf unknown)"
  printf 'Memory       : %s\n' "${mem:-unknown}"
  printf 'Disk         : %s\n' "${disk:-unknown}"
  printf 'Addresses    : %s\n' "${ips:-unknown}"
  printf 'Failed units : %s\n' "${failed:-none}"
  printf 'TMPDIR       : %s\n' "${TMPDIR:-unset}"
  printf 'Log file     : %s\n' "$RUN_LOG_FILE"
  printf '%s\n' '--------------------'
  printf '\n'
}

# Printed after argument parsing so the log reports what the script will
# actually do, not the empty arrays that exist while the header is written.
log_selection() {
  local services="none" domains="none"
  (( ${#ENABLED[@]} > 0 )) && services="${!ENABLED[*]}"
  (( ${#DOMAINS[@]} > 0 )) && domains="${DOMAINS[*]}"
  printf '\n--- selection ---\n'
  printf 'Modes        : dry_run=%s optimize=%s purge=%s diagnostics=%s restart_all=%s upgrade_php=%s\n' \
    "${DRY_RUN:-0}" "${OPTIMIZE:-0}" "${PURGE:-0}" "${DIAGNOSTICS:-0}" "${RESTART_ALL:-0}" "${UPGRADE_PHP:-off}"
  printf 'Services     : %s\n' "$services"
  printf 'Domains      : %s\n' "$domains"
  # The memory class decides what may be built (nginx only below 4 GB).
  local class_mb
  class_mb=$(mem_class_mb 2>/dev/null || true)
  if [[ $class_mb =~ ^[1-9][0-9]*$ ]]; then
    if (( class_mb >= ${MEM_GATE_MIN_MB:-3500} )); then
      printf 'Memory class : %s MB (4 GB class: nginx, PHP and Valkey builds allowed)\n' "$class_mb"
    else
      printf 'Memory class : %s MB (below the 4 GB class: nginx only)\n' "$class_mb"
    fi
  fi
  if [[ -n ${UPGRADE_PHP:-} ]]; then
    printf 'PHP upgrade  : target=%s\n' "$UPGRADE_PHP"
  fi
  if [[ ${ENABLED[mariadb]:-0} -eq 1 ]]; then
    printf 'MariaDB      : user=%s size=%s bind=%s\n' \
      "${OPT[mariadb.user]:-}" "${OPT[mariadb.size]:-}" "${OPT[mariadb.bind]:-}"
  fi
  if [[ ${ENABLED[php]:-0} -eq 1 ]]; then
    printf 'PHP          : version=%s ext=%s\n' \
      "${OPT[php.ver]:-auto}" "${OPT[php.ext]:-unchanged}"
  fi
  if [[ ${ENABLED[valkey]:-0} -eq 1 ]]; then
    printf 'Valkey       : ram=%s policy=%s\n' \
      "${OPT[valkey.ram]:-auto}" "${OPT[valkey.policy]:-allkeys-lru}"
  fi
  if [[ ${ENABLED[elastic]:-0} -eq 1 ]]; then
    printf 'Elasticsearch: host=%s ram=%s\n' \
      "${OPT[elastic.host]:-localhost}" "${OPT[elastic.ram]:-auto}"
  fi
  printf '%s\n' '--------------------'
  printf '\n'
}

# A file created by `sudo bash setup.sh` in the operator's checkout or home
# would otherwise stay root-owned and unreadable to them (mode 600 is kept).
give_to_invoking_user() {
  local f=$1
  [[ -n ${SUDO_UID:-} && -n ${SUDO_GID:-} && ${SUDO_UID} != 0 ]] || return 0
  [[ -e $f ]] || return 0
  chown "${SUDO_UID}:${SUDO_GID}" "$f" 2>/dev/null || true
}

start_run_log() {
  local stamp
  stamp=$(date -u +%Y%m%d-%H%M%S)
  # Include the PID so two invocations started in the same second (a common
  # occurrence for --help/--version probes and CI dry-runs) never append to
  # the same file and interleave their environment headers.
  RUN_LOG_FILE="${PWD}/setup_${stamp}-$$.log"

  # Refuse to abort a real run just because the invocation directory is not
  # writable; the console output and normal diagnostics still work.
  if ! ( umask 077; : >> "$RUN_LOG_FILE" ) 2>/dev/null; then
    RUN_LOG_FILE=""
    warn "Could not create a run log in ${PWD}; continuing without a file log"
    return 0
  fi
  chmod 600 "$RUN_LOG_FILE" 2>/dev/null || true
  # Deliberately keep the log root-owned for the whole run.  Handing it to the
  # invoking user before tee starts is a real failure on a protected host: with
  # fs.protected_regular=2 (a value this script itself applies) and a run from a
  # sticky world-writable directory such as /tmp, the kernel refuses root's
  # O_CREAT open of a file owned by somebody else, so tee could not open the
  # log and every run in /tmp produced an empty file.  finish_run_log() gives
  # the completed file to SUDO_UID after the last write instead.

  # tee mirrors every line to the terminal and the file.  The PID is saved so
  # finish_run_log() can wait for the final line to reach disk before exit.
  # Drop the inherited ERR trap in the tee subshell: when the reader of a pipe
  # goes away (`setup.sh ... | head`), tee exits non-zero and the trap would
  # print a second, false "[ERR] command failed ... tee" line for a run that
  # already succeeded.
  exec > >(trap - ERR; exec tee -a "$RUN_LOG_FILE") 2>&1
  RUN_LOG_TEE_PID=$!
  RUN_LOG_STARTED=1
  RUN_LOG_START_EPOCH=$(date +%s)

  printf '================================================================\n'
  printf ' setup.sh run log\n'
  printf ' Started: %s\n' "$(_timestamp)"
  printf ' Script : %s %s\n' "$SCRIPT_NAME" "$SCRIPT_VERSION"
  printf ' Log    : %s\n' "$RUN_LOG_FILE"
  printf '================================================================\n'
  log_environment "$@"
}

finish_run_log() {
  local rc=${1:-0} end duration
  (( RUN_LOG_STARTED )) || return 0
  end=$(date +%s)
  duration=$(( end - RUN_LOG_START_EPOCH ))
  printf '\n--- run finished ---\n'
  printf 'Result    : %s (exit %s)\n' "$([[ $rc -eq 0 ]] && printf SUCCESS || printf FAILURE)" "$rc"
  printf 'Finished  : %s\n' "$(_timestamp)"
  printf 'Duration  : %s\n' "$(format_duration "$duration")"
  printf 'Full log  : %s\n' "$RUN_LOG_FILE"
  printf '%s\n' '--------------------'
  sync 2>/dev/null || true
  # Closing stdout lets tee see EOF.  Wait for it so a wrapper that reads the
  # log immediately after the process exits never sees a truncated file.
  exec 1>&- 2>&-
  [[ -n $RUN_LOG_TEE_PID ]] && wait "$RUN_LOG_TEE_PID" 2>/dev/null || true
  # The terminal wants the colours above; the copied log does not.  tee has
  # finished, so strip the ANSI sequences from the finished file in place.
  if [[ -n $RUN_LOG_FILE && -f $RUN_LOG_FILE ]]; then
    sed_in_place -E $'s/\x1b\\[[0-9;]*m//g' "$RUN_LOG_FILE" 2>/dev/null || true
    # Hand the finished log to the operator who ran sudo.  Done here, not in
    # start_run_log(), so root owns the file while tee still has it open (see
    # the protected_regular note above).
    give_to_invoking_user "$RUN_LOG_FILE"
  fi
  RUN_LOG_STARTED=0
}

# Every transient file and directory must live below /tmp.  These wrappers also
# ignore a caller's TMPDIR so an environment variable cannot move scratch data
# onto a live configuration or data path.  Nothing here removes its leftovers:
# the operating system expires them from /tmp.
readonly TMP_ROOT="/tmp"
# Make child tools that honour TMPDIR use /tmp as well.
export TMPDIR="$TMP_ROOT"

# One implementation for both file and directory creation.  --tmpdir forces the
# result below /tmp even when an inherited TMPDIR points somewhere else, and
# the post-check refuses an absolute caller template instead of writing beside
# a live config.
_tmp_mktemp() {
  local path
  path=$(TMPDIR="$TMP_ROOT" mktemp --tmpdir="$TMP_ROOT" "$@") || return 1
  [[ $path == "${TMP_ROOT}"/* ]] || {
    warn "Refusing scratch path outside ${TMP_ROOT}: ${path}"
    return 1
  }
  printf '%s\n' "$path"
}
# shellcheck disable=SC2120  # optional caller arguments are intentional
tmp_file() { _tmp_mktemp "$@"; }
# shellcheck disable=SC2120
tmp_dir()  { _tmp_mktemp -d "$@"; }

# GNU sed -i creates its scratch file next to the target, which is outside
# /tmp.  Stage the rewrite under /tmp, then swap it in with atomic_replace
# (1.22.53; owner and mode kept, a failed write keeps the old file and is
# reported).  The staging file is deliberately left for /tmp to expire.
sed_in_place() {
  local file tmp
  (( $# >= 2 )) || return 2
  file=${!#}
  tmp=$(tmp_file) || return 1
  sed "$@" > "$tmp" || return 1
  cmp -s -- "$file" "$tmp" && return 0
  atomic_replace "$file" "$tmp" || return 1
}

# Writes that failed in this run (1.22.53).  write_failed() lists the target
# here; run_service and run_optimize turn any entry into FAILED, so a full
# disk can no longer end in "OK" with a cut-off configuration.  $$ is the
# driver's PID in every subshell, so installers in run_service share it.
# 1.22.70: made with mktemp (O_EXCL, 0600) when the file is sourced, and
# removed by on_exit.  The fixed name setup-write-failures.<pid> in /tmp
# could be made first by any local user: with fs.protected_regular=2 root's
# append then failed silently (real write failures went unreported), or a
# planted line marked every run FAILED.
WRITE_FAIL_LOG=$(mktemp "${TMP_ROOT}/setup-write-failures.XXXXXXXX" 2>/dev/null) \
  || WRITE_FAIL_LOG="${TMP_ROOT}/setup-write-failures.$$"
write_failed() { # path [reason]
  warn "FAILED to write ${1} (${2:-write error}); the previous file was kept"
  printf '%s\n' "$1" >> "$WRITE_FAIL_LOG" 2>/dev/null || true
}
write_fail_count() {
  local n=0
  [[ -s $WRITE_FAIL_LOG ]] && n=$(wc -l < "$WRITE_FAIL_LOG")
  printf '%s\n' "${n// /}"
}

# Replace LIVE with the bytes of STAGED atomically: a copy beside LIVE (same
# filesystem), checked against STAGED, given LIVE's owner and mode, then
# renamed over it.  A symlinked LIVE is resolved, so the link stays.  The
# scratch name (.NAME.setup-new.PID) matches no include glob (*.conf,
# *.service) if a crash leaves it.  0 on success; on failure LIVE is
# untouched, the failure is recorded (write_failed) and 2 is returned.
atomic_replace() { # live staged
  local live=$1 staged=$2 target new
  target=$live
  [[ -L $live ]] && target=$(readlink -f -- "$live")
  # A file that is itself a mount point (a container's bind-mounted
  # /etc/hosts or resolv.conf) cannot be renamed over: it is written in
  # place, and the copy is still checked.
  if awk -v t="$target" '$5 == t { f = 1 } END { exit !f }' /proc/self/mountinfo 2>/dev/null; then
    if cat -- "$staged" > "$target" 2>/dev/null && cmp -s -- "$staged" "$target"; then return 0; fi
    write_failed "$target" "in-place write of a mounted file"
    return 2
  fi
  new="${target%/*}/.${target##*/}.setup-new.$$"
  if cat -- "$staged" > "$new" 2>/dev/null && cmp -s -- "$staged" "$new"; then
    if [[ -e $target ]]; then
      chown --reference="$target" -- "$new" 2>/dev/null || true
      chmod --reference="$target" -- "$new" 2>/dev/null || true
    fi
    mv -f -- "$new" "$target" 2>/dev/null && return 0
  fi
  rm -f -- "$new" 2>/dev/null || true
  write_failed "$target"
  return 2
}

# Put a staged file in place only when the bytes differ.  Every config
# writer used to repeat this compare/cat/note block; one helper keeps them
# from drifting.  Since 1.22.53 the swap is atomic (atomic_replace): it used
# to truncate the live file and copy into it, so a full disk left a cut-off
# unit, profile or vhost and the run still said OK.
# Returns 0 when the live file changed, 1 when it was already identical,
# 2 when it could not be written (the live file is unchanged).
commit_if_changed() {
  local live=$1 staged=$2
  if [[ -e $live ]] && cmp -s -- "$live" "$staged"; then return 1; fi
  atomic_replace "$live" "$staged"
}

# rm -rf of a tree setup.sh owns (1.22.53).  Outside the unit tests every
# path must sit below one of setup.sh's own prefixes, so no variable (an
# exported NGINX_ROOT=/etc/nginx, a typo) can turn a purge into a delete of
# configuration or data.  A refused path is reported and kept.
owned_rm_tree() {
  local p rc=0
  for p in "$@"; do
    [[ -n $p ]] || continue
    if [[ ${SETUP_TEST_SOURCE_ONLY:-0} != 1 ]]; then
      case $p in
        */../*|*/..|*/./*) warn "Refusing to remove ${p}: not a canonical path"; rc=1; continue ;;
        /usr/local/lib/setup-?*|/var/cache/setup-?*|/run/setup-?*) ;;
        *) warn "Refusing to remove ${p}: not a setup.sh build, cache or state path"; rc=1; continue ;;
      esac
    fi
    rm -rf -- "$p"
  done
  return "$rc"
}

# Move a path that must leave its live location into a fresh /tmp directory.
# The data is preserved (never unlinked) and /tmp expires it automatically.
preserve_to_tmp() {
  local path=$1 dest base
  [[ -e $path || -L $path ]] || return 0
  base=$(basename -- "$path")
  dest=$(tmp_dir) || return 1
  mv -- "$path" "${dest}/${base}"
  printf '%s' "${dest}/${base}"
}

# Retire files or directories that no longer belong in a managed tree.  Each
# existing path is moved to its own /tmp directory (never unlinked), which is
# the file-safety policy documented in README.md; missing paths are ignored,
# so callers can pass fixed lists and unexpanded globs.
retire_paths() {
  local path moved
  for path in "$@"; do
    [[ -e $path || -L $path ]] || continue
    moved=$(preserve_to_tmp "$path" 2>/dev/null || true)
    if [[ -n $moved ]]; then
      info "Retired ${path} -> ${moved} (not deleted)"
    else
      warn "Could not move ${path} out of the live tree; leaving it in place"
    fi
  done
  return 0
}

# Restore a backed-up directory tree over a live path without deleting files
# that are not in the backup.  Used for install-time rollback of /etc/nginx
# and /etc/php/X.Y (the source builds' configuration trees).
# Restore the directory snapshot SRC over the live DST: overwrite in place
# (never unlink the live path first) and move files created after the
# snapshot to /tmp, so a generated file (a drop-in or ini the failed tune
# added) cannot win again after the rollback.  Prints one
# "moved <live-path> <tmp-path>" line per retired file for the caller to
# report; nothing is deleted.  Shared by the install-time rollbacks, the
# --purge restore and the --optimize rollback.
restore_snapshot_dir() {
  local src=$1 dst=$2 extra rel moved
  [[ -n $src && -d $src ]] || return 1
  mkdir -p "$dst" || return 1
  cp -a "${src}/." "$dst/" 2>/dev/null || return 1
  while IFS= read -r -d '' extra; do
    rel=${extra#"$dst"/}
    [[ -e "${src}/${rel}" ]] && continue
    moved=$(preserve_to_tmp "$extra" 2>/dev/null) || continue
    [[ -n $moved ]] && printf 'moved %s %s\n' "$extra" "$moved"
  done < <(find "$dst" -type f -print0 2>/dev/null)
  return 0
}

restore_tree() {
  local source=$1 target=$2 line
  [[ -n $source && -d $source ]] || return 0
  local out rc=0
  out=$(tmp_file) || return 1
  restore_snapshot_dir "$source" "$target" > "$out" || rc=1
  while IFS= read -r line; do
    [[ $line == moved\ * ]] || continue
    warn "Rollback moved generated ${line#moved } (not deleted)"
  done < "$out"
  return "$rc"
}

# Install-time rollback of /etc/nginx.  The test uses the source build's
# own binary (NGINX_BIN, lib/nginx-build.sh: ROOT/sbin/nginx, never a
# dpkg-owned /usr/sbin/nginx).
rollback_nginx_tree() {
  local backup=$1 bin=${NGINX_BIN:-/usr/local/lib/setup-nginx/sbin/nginx}
  [[ -n $backup && -d "${backup}/nginx" ]] || return 0
  restore_tree "${backup}/nginx" /etc/nginx \
    || warn "Could not restore the previous /etc/nginx tree"
  if [[ ! -x $bin ]]; then
    warn "Rolled back nginx configuration from ${backup}; no compiled nginx at ${bin} to test it with"
  elif "$bin" -t -q -c /etc/nginx/nginx.conf >/dev/null 2>&1; then
    systemctl reload nginx 2>/dev/null || systemctl restart nginx 2>/dev/null || true
    warn "Rolled back nginx configuration from ${backup}"
  else
    warn "nginx rollback restored files but nginx -t still fails"
  fi
}

# Install-time rollback of /etc/php/X.Y/fpm.  php_fpm_test (lib/php-build.sh)
# runs the compiled php-fpm exactly as the unit starts it (-y, -c and
# PHP_INI_SCAN_DIR): a bare `php-fpmX.Y -t` would read the build's compiled
# defaults instead of /etc/php/X.Y/fpm and prove nothing.
rollback_php_tree() {
  local backup=$1 ver=$2
  [[ -n $backup && -d "${backup}/fpm" ]] || return 0
  restore_tree "${backup}/fpm" "/etc/php/${ver}/fpm" \
    || warn "Could not restore the previous PHP ${ver} tree"
  if php_fpm_test "$ver" >/dev/null 2>&1; then
    systemctl restart "php${ver}-fpm" 2>/dev/null || true
    warn "Rolled back PHP ${ver} configuration from ${backup}"
  else
    warn "PHP ${ver} rollback restored files but php-fpm -t still fails; not restarted"
  fi
}

on_error() {
  local rc=$? line=${1:-?} cmd=${BASH_COMMAND:-unknown}
  # A downstream consumer closing the pipe (for example `setup.sh --help |
  # head`) makes tee exit with SIGPIPE (128+13).  That is not a script
  # failure; suppress it so the run log stays free of false [ERR] lines.
  if (( rc == 141 )); then
    return 0
  fi
  # A mode driver that already reported its failure (optimize report,
  # restart-all summary) returns non-zero through handled_return; main()
  # then exits with that status under set -e without a duplicate [ERR] line.
  if (( ${RUN_HANDLED_FAILURE:-0} )); then
    return 0
  fi
  # Keep the failing command on one line and bounded, so a large heredoc or a
  # generated SQL statement does not flood the operator's terminal/log.
  cmd=$(printf '%s' "$cmd" | tr '\n' ' ' | cut -c1-200)
  printf '%s %s[ERR ]%s command failed (exit %s) at line %s: %s\n' \
    "$(_timestamp)" "$C_RED" "$C_RESET" "$rc" "$line" "$cmd" >&2
}
trap 'on_error $LINENO' ERR

# Set by handled_return when a mode driver exits non-zero on purpose.
RUN_HANDLED_FAILURE=0
# Return RC from a driver whose failure is already explained to the operator.
# The drivers are called plainly from main() so set -e and the ERR trap stay
# live inside them (bash suspends both for the whole function body when the
# call is the condition of `if !` or part of a && / || list).
handled_return() {
  local rc=${1:-0}
  if (( rc != 0 )); then
    RUN_HANDLED_FAILURE=1
  fi
  return "$rc"
}

# Serialise real runs.  Two concurrent invocations (an operator plus a cron or
# CI job) can interleave config rewrites and leave a half-written service
# file behind.  The lock lives in /run (root-owned) rather than the
# world-writable /tmp so another local user cannot pre-create a symlink and
# make root truncate an arbitrary file.  Dry-runs do not take the lock.
readonly LOCK_FILE="/run/setup.sh.lock"
LOCK_HELD=0

acquire_run_lock() {
  (( DRY_RUN )) && return 0
  if ! command -v flock >/dev/null 2>&1; then
    warn "flock not available; continuing without a run lock"
    return 0
  fi
  # /run is root-owned; refuse a symlink defensively in case an older install
  # or a compromised account created the path.
  [[ -L $LOCK_FILE ]] && die "Refusing symlinked run lock ${LOCK_FILE}"
  ( umask 077; : >> "$LOCK_FILE" ) 2>/dev/null \
    || die "Could not create the run lock ${LOCK_FILE}"
  exec 9>"$LOCK_FILE" || die "Could not open the run lock ${LOCK_FILE}"
  # A few seconds' wait (1.22.53): the service watchdog probes this lock with
  # a shared lock it drops at once, and a run starting in that instant
  # refused to start ("already in progress") with nothing else running.
  if ! flock -w 5 9; then
    exec 9>&-
    die "Another setup.sh run is already in progress (lock: ${LOCK_FILE})"
  fi
  LOCK_HELD=1
}

release_run_lock() {
  (( LOCK_HELD )) || return 0
  flock -u 9 2>/dev/null || true
  exec 9>&-
  LOCK_HELD=0
  return 0
}

format_duration() {
  local s=${1:-0}
  printf '%02d:%02d:%02d' $((s / 3600)) $(((s % 3600) / 60)) $((s % 60))
}

# Retry a command: retry <attempts> <delay-seconds> <cmd...>
retry() {
  local attempts=$1 delay=$2 n=1
  shift 2
  until "$@"; do
    if (( n >= attempts )); then
      return 1
    fi
    warn "Attempt ${n}/${attempts} failed: $* -- retrying in ${delay}s"
    sleep "$delay"
    (( n++ ))
  done
}

# apt-get update, retried.  A repository that is publishing a new index
# (Sury's CDN: "File has unexpected size ... Mirror sync in progress?", or a
# "Hash Sum mismatch") serves a Release and a Packages file that disagree for
# a few minutes; three tries 5 s apart all failed inside that window.  Such a
# failure is retried with a growing wait (30, 60, 120, 240 s; at most ~7.5
# minutes); any other failure keeps the three quick tries.  The last failure
# names the reason so the caller can say what to do.
APT_UPDATE_SYNC_DELAYS=${APT_UPDATE_SYNC_DELAYS:-"30 60 120 240"}
APT_UPDATE_REASON=""
APT_SOURCES_ROOT=${APT_SOURCES_ROOT:-/etc/apt}
# A size/hash mismatch is not always a short sync window.  Sury's CDN was
# seen serving an InRelease generated at 09:01 (45 minutes in its cache)
# next to a Packages.xz from 09:31, while the uncompressed Packages was from
# the same build as the InRelease, so it matched.  Refetch only the repositories named in the
# failure, uncompressed, before waiting: the other lists stay as fetched
# (List-Cleanup off), and the bigger download is paid only in this case.
# Returns 0 when that refresh succeeded.
apt_update_uncompressed_retry() {
  local log=$1 hosts h f parts empty ulog rc=0
  hosts=$(grep -oE 'Failed to fetch https?://[^/ ]+' "$log" 2>/dev/null \
    | sed -E 's#.*://##' | sort -u) || true
  [[ -n $hosts ]] || return 1
  parts=$(tmp_dir) || return 1
  empty=$(tmp_file) || return 1
  ulog=$(tmp_file) || return 1
  for h in $hosts; do
    for f in "$APT_SOURCES_ROOT"/sources.list "$APT_SOURCES_ROOT"/sources.list.d/*.list \
             "$APT_SOURCES_ROOT"/sources.list.d/*.sources; do
      [[ -f $f ]] && grep -qF "$h" "$f" && cp "$f" "$parts/"
    done
  done
  [[ -n $(ls -A "$parts") ]] || return 1
  apt-get -o DPkg::Lock::Timeout=300 -o Acquire::Retries=3 -o Acquire::http::Timeout=30 \
    -o Dir::Etc::SourceList="$empty" -o Dir::Etc::SourceParts="$parts" \
    -o APT::Get::List-Cleanup=false \
    -o Acquire::CompressionTypes::xz=false -o Acquire::CompressionTypes::gz=false \
    -o Acquire::CompressionTypes::bz2=false -o Acquire::CompressionTypes::lzma=false \
    -o Acquire::CompressionTypes::lz4=false -o Acquire::CompressionTypes::zst=false \
    update -y >"$ulog" 2>&1 || rc=$?
  (( rc == 0 )) || return 1
  info "Repository index for ${hosts//$'\n'/, } was inconsistent on its CDN (compressed file newer than the signed index); fetched it uncompressed"
  return 0
}
apt_update() {
  local out n=1 quick=3 rc delays=() i=0
  read -ra delays <<<"$APT_UPDATE_SYNC_DELAYS"
  out=$(tmp_file) || out=/dev/null
  APT_UPDATE_REASON=""
  while :; do
    rc=0
    apt-get -o DPkg::Lock::Timeout=300 -o Acquire::Retries=3 \
      -o Acquire::http::Timeout=30 update -y 2>&1 | tee "$out" || rc=$?
    if (( rc == 0 )); then
      return 0
    fi
    if grep -qiE 'Mirror sync in progress|Hash Sum mismatch|File has unexpected size' "$out" 2>/dev/null; then
      APT_UPDATE_REASON="mirror-sync"
      if (( i == 0 )) && apt_update_uncompressed_retry "$out"; then
        APT_UPDATE_REASON=""
        return 0
      fi
      if (( i >= ${#delays[@]} )); then
        return 1
      fi
      warn "A package repository is publishing a new index (mirror sync); retrying apt-get update in ${delays[i]}s ($((i + 1))/${#delays[@]})"
      sleep "${delays[i]}"
      i=$(( i + 1 ))
      continue
    fi
    APT_UPDATE_REASON="failed"
    if (( n >= quick )); then
      return 1
    fi
    warn "Attempt ${n}/${quick} failed: apt-get update -- retrying in 5s"
    sleep 5
    n=$(( n + 1 ))
  done
}
# The operator-facing explanation of the last apt_update failure.
apt_update_failure_hint() {
  case $APT_UPDATE_REASON in
    mirror-sync) printf 'a package repository was still publishing a new index after ~7.5 minutes of retries (mirror sync); try again later' ;;
    *) printf 'see the apt-get output above (network, DNS or a repository error)' ;;
  esac
}
apt_install() {
  # --no-remove aborts instead of letting APT uninstall a conflicting package.
  apt-get install --no-remove "${APT_OPTS[@]}" --no-install-recommends "$@"
}
