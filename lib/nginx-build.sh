# shellcheck shell=bash
# ---------------------------------------------------------------------------
# nginx compiled from source (1.22.0): the setup.sh side of tools/nginx-build.sh
# ---------------------------------------------------------------------------
# Every host's web server is the nginx.org mainline compiled by
# tools/nginx-build.sh (lean module set, static Brotli, branding stripped,
# clang -O3 -march=native, ThinLTO, BOLT under traffic).  There is no package
# and no package fallback: a failed build on a fresh host stops the install
# with the build log's path; on a running host the running binary keeps
# serving.  This file writes what the tool does not own: our own
# /etc/systemd/system/nginx.service (the binary under ROOT, never a /usr
# path), tmpfiles.d/setup-nginx.conf (/var/cache/nginx/*_temp and the log
# directory, created before any `nginx -t`) and the build units, among them
# the CPU-change unit shared with the PHP and Valkey builds.  There is no
# update timer (1.22.73): builds change only on setup.sh runs.
#
# Interfaces (design 1.22.0, REVISION 3):
#   nginx_build_ensure MODE CONTEXT OUT  MODE build-only|activate|full,
#                                        CONTEXT install|optimize; 1 on failure
#   nginx_build_fit OUT [BIN [CONF]]     comment out directives of left-out modules (reported;
#                                        OUT a FILE: "path:line directive" lines)
#   nginx_build_plan                     one dry-run line
#   nginx_build_purge                    --purge nginx
#   nginx_build_status                   read-only lines for diagnostics
#   nginx_unit_text, nginx_tmpfiles_text, nginx_build_unit_text,
#   setup_build_cpu_unit_text
#   setup_build_install_shared_units, setup_build_remove_shared_units_if_last [COMPONENT]
#   NGINX_BUILD_STAGING (the candidate install_nginx tests on a fresh host)
#   NGINX_ROOT, NGINX_BIN (the binary every caller runs), NGINX_LINK (operators' shell link)

NGINX_ROOT=${NGINX_ROOT:-${NGINX_BUILD_ROOT:-/usr/local/lib/setup-nginx}}
NGINX_BUILD_ROOT=$NGINX_ROOT   # 1.21 name, still read by setup_build_llvm_release
NGINX_BIN=${NGINX_BIN:-${NGINX_ROOT}/sbin/nginx}
NGINX_LINK=${NGINX_LINK:-/usr/local/sbin/nginx}
NGINX_BUILD_TOOL="${NGINX_ROOT}/nginx-build.sh"
NGINX_BUILD_COMMON_FILE="${NGINX_ROOT}/build-common.sh"
NGINX_BUILD_CONF_FILE="${NGINX_ROOT}/nginx-build.conf"
NGINX_BUILD_CACHE=${NGINX_BUILD_CACHE:-/var/cache/setup-nginx-build}
# Where `build` / build-only leaves the verified candidate (install_nginx
# tests and fits the fresh tree with it).
NGINX_BUILD_STAGING=${NGINX_BUILD_STAGING:-${NGINX_ROOT}/staging}
# The fit's record of what it commented out in /etc/nginx, and the part of
# it already shown in a setup.sh report (nginx's ExecStartPre and the CPU
# chain comment out too, but only the journal sees those runs; R88).
NGINX_DISABLED_LIST="${NGINX_ROOT}/build/disabled.list"
NGINX_DISABLED_SEEN="${NGINX_ROOT}/build/disabled.reported"
NGINX_PIDFILE=/run/nginx.pid
NGINX_SYSTEMD_DIR=${NGINX_SYSTEMD_DIR:-/etc/systemd/system}
NGINX_UNIT_FILE=${NGINX_UNIT_FILE:-${NGINX_SYSTEMD_DIR}/nginx.service}
NGINX_TMPFILES=${NGINX_TMPFILES:-/etc/tmpfiles.d/setup-nginx.conf}
NGINX_BUILD_UNIT=${NGINX_BUILD_UNIT:-${NGINX_SYSTEMD_DIR}/setup-nginx-build.service}
SETUP_BUILD_CPU_UNIT=${SETUP_BUILD_CPU_UNIT:-${NGINX_SYSTEMD_DIR}/setup-build-cpu.service}
SETUP_BUILD_LOCK_FILE=${SETUP_BUILD_LOCK:-/run/setup-build.lock}
# Where each compiled component's copy of build-common.sh lives; the CPU
# unit runs whichever exists (a host can lose nginx's build and keep PHP's).
SETUP_BUILD_COMMON_COPIES="${NGINX_ROOT}/build-common.sh /usr/local/lib/setup-php/build-common.sh /usr/local/lib/setup-valkey/build-common.sh"
SETUP_BUILD_PHP_ROOT=${PHP_BUILD_ROOT:-/usr/local/lib/setup-php}
SETUP_BUILD_VALKEY_ROOT=${VALKEY_BUILD_ROOT:-/usr/local/lib/setup-valkey}

# ------------------------------------------------------------------ texts
# PIDFile, --pid-path and server-configs-nginx's `pid` are all /run/nginx.pid.
# ExecStartPre is the CPU gate + `nginx -t` (tools/nginx-build.sh pre); a
# CPU change keeps nginx down until setup-build-cpu.service rebuilt it.
# LimitNOFILE and UMask are the former limits drop-in, now in the unit.
# No Restart=: a failed gate must not loop.
nginx_unit_text() {
  cat <<EOF
# Managed by setup.sh (lib/nginx-build.sh): nginx compiled from nginx.org mainline.
[Unit]
Description=nginx web server (compiled by setup.sh)
Documentation=https://nginx.org/en/docs/
After=network-online.target remote-fs.target nss-lookup.target
Wants=network-online.target

[Service]
Type=forking
PIDFile=${NGINX_PIDFILE}
ExecStartPre=${NGINX_BUILD_TOOL} pre
ExecStart=${NGINX_ROOT}/sbin/nginx
ExecReload=${NGINX_ROOT}/sbin/nginx -t -q
ExecReload=/bin/kill -s HUP \$MAINPID
ExecStop=/bin/kill -s QUIT \$MAINPID
TimeoutStopSec=30
LimitNOFILE=$(nofile_unit nginx 2>/dev/null || printf 524288)
UMask=0027

[Install]
WantedBy=multi-user.target
EOF
}

nginx_tmpfiles_text() {
  cat <<'EOF'
# Managed by setup.sh (lib/nginx-build.sh): the compiled nginx's temp paths
# (nginx creates only the last path component) and its log directory, which
# must exist before any `nginx -t`.
d /var/cache/nginx 0700 www-data www-data -
d /var/cache/nginx/client_temp 0700 www-data www-data -
d /var/cache/nginx/fastcgi_temp 0700 www-data www-data -
d /var/cache/nginx/proxy_temp 0700 www-data www-data -
d /var/cache/nginx/scgi_temp 0700 www-data www-data -
d /var/cache/nginx/uwsgi_temp 0700 www-data www-data -
d /var/www/logs/nginx 0750 www-data www-data -
EOF
}

# Build units: low priority, and the kernel's OOM victim before mysqld or a
# web server (R66).  The interactive builds lower themselves the same way
# (build_deprioritize in build-common.sh).
_setup_build_service_props() {
  printf 'Type=oneshot\nNice=10\nIOSchedulingClass=idle\nOOMScoreAdjust=900\n'
}

# Rebuild nginx now, in the background: build, in-place upgrade, BOLT.
nginx_build_unit_text() {
  cat <<EOF
# Managed by setup.sh (lib/nginx-build.sh).
[Unit]
Description=Rebuild the compiled nginx (setup.sh: build, in-place upgrade, BOLT)
After=network-online.target
Wants=network-online.target

[Service]
$(_setup_build_service_props)
TimeoutStartSec=2h
ExecStart=${NGINX_BUILD_TOOL} rebuild
EOF
}

# The chain command of the CPU unit: the first build-common.sh copy that
# exists ($$ is a literal $ for systemd).
_setup_build_chain_exec() { # cpu
  local c list=""
  for c in $SETUP_BUILD_COMMON_COPIES; do list+="$c "; done
  printf "/bin/sh -c 'for c in %s; do [ -f \"\$\$c\" ] && exec /bin/bash \"\$\$c\" chain %s; done; echo \"setup-build: no build tool installed\"'" "${list% }" "$1"
}

# After a CPU change every gate (nginx, PHP, Valkey ExecStartPre) only starts
# this unit; it rebuilds nginx, the active PHP and Valkey in that order from
# their recorded versions, offline, and starts each enabled service.
# TimeoutStartSec is only a backstop above the chain's own bounds, so systemd
# never kills the last stage (Valkey) and leaves it down (R33): the lock
# wait (SETUP_BUILD_LOCK_TIMEOUT, 6 h) + nginx 1 h + PHP 2 h per enabled
# version + Valkey 1 h (build-common.sh BUILD_CHAIN_T_*), each with 60 s
# kill-after and up to 300 s for its start: about 13.5 h with two PHP
# versions.
setup_build_cpu_unit_text() {
  cat <<EOF
# Managed by setup.sh (lib/nginx-build.sh).
[Unit]
Description=Rebuild the compiled nginx, PHP and Valkey for this CPU (setup.sh; they stay down until rebuilt)
After=local-fs.target network-online.target
Wants=network-online.target

[Service]
$(_setup_build_service_props)
TimeoutStartSec=16h
ExecStart=$(_setup_build_chain_exec cpu)
EOF
}

# ------------------------------------------------------------------ files
# Write FILE with CONTENT when it differs; status 0 when it changed.
setup_build_write() {
  [[ -f $1 && $(cat "$1") == "$2" ]] && return 1
  install -d -m 755 "$(dirname "$1")"
  printf '%s\n' "$2" > "$1.new" && mv -f "$1.new" "$1"
}

# The CPU chain unit, shared by every compiled component.  Status 0.  No
# update timer is written (1.22.73: builds change only on setup.sh
# runs).
setup_build_install_shared_units() {
  local changed=0
  setup_build_write "$SETUP_BUILD_CPU_UNIT" "$(setup_build_cpu_unit_text)" && changed=1
  (( changed )) && systemctl daemon-reload 2>/dev/null
  return 0
}

# Is any compiled build left, other than component EXCEPT
# (nginx|php|valkey, the one being purged)?  Centrifugo's release binary is
# not -march specific and does not count (1.22.73: no update timer keeps the
# shared units for it).  Each root is tested on its own: one find over
# several roots exits 1 when any root is missing, even after it printed a
# match, and under setup.sh's pipefail that read as "nothing left" (R81).
_setup_build_left() { # [except]
  local except=${1:-} d hit
  if [[ $except != nginx && -f ${NGINX_ROOT}/build/build.info ]]; then return 0; fi
  for d in php:"$SETUP_BUILD_PHP_ROOT" valkey:"$SETUP_BUILD_VALKEY_ROOT"; do
    [[ ${d%%:*} == "$except" ]] && continue
    d=${d#*:}
    [[ -d $d ]] || continue
    hit=$(find "$d" -maxdepth 3 -name build.info -not -path '*/staging/*' -print -quit 2>/dev/null || true)
    [[ -n $hit ]] && return 0
  done
  return 1
}

# Last-consumer rule (R81): the CPU chain unit and the lock go
# with the last remaining build.  Every component's purge calls it after
# removing its own root, naming itself (nginx_build_purge: nginx; PHP's and
# Valkey's purges: php / valkey).  Without an argument it removes the shared
# units only when no build at all is left.
setup_build_remove_shared_units_if_last() { # [component being purged]
  _setup_build_left "${1:-}" && return 0
  systemctl stop "${SETUP_BUILD_CPU_UNIT##*/}" >/dev/null 2>&1 || true
  rm -f "$SETUP_BUILD_CPU_UNIT" "$SETUP_BUILD_LOCK_FILE"
  return 0
}

# The tool, build-common and the version file into ROOT.  A changed tool
# clears the record of a version the branding patch was refused for (a new
# tool may patch it).
nginx_build_install_tools() {
  local src="${SCRIPT_DIR}/tools/nginx-build.sh"
  if [[ ! -f $src || ! -f ${SCRIPT_DIR}/tools/build-common.sh || ! -f ${SCRIPT_DIR}/nginx-build.conf ]]; then
    warn "nginx: tools/nginx-build.sh, tools/build-common.sh or nginx-build.conf is missing: 1.22 builds nginx from source and needs the full checkout"
    return 1
  fi
  install -d -m 755 "$NGINX_ROOT"
  # build-common.sh before the tool: a new tool needs the new helpers
  # (cpu_fingerprint_matches, 1.22.4) and the new build-common.sh still
  # serves the old tool, so this order has no window where the unit's
  # ExecStartPre misreads a missing helper as a CPU change.
  cmp -s "${SCRIPT_DIR}/tools/build-common.sh" "$NGINX_BUILD_COMMON_FILE" \
    || install -m 644 "${SCRIPT_DIR}/tools/build-common.sh" "$NGINX_BUILD_COMMON_FILE"
  if ! cmp -s "$src" "$NGINX_BUILD_TOOL"; then
    install -m 755 "$src" "$NGINX_BUILD_TOOL.new" && mv -f "$NGINX_BUILD_TOOL.new" "$NGINX_BUILD_TOOL"
    rm -f "${NGINX_ROOT}/patch-skip"
  fi
  cmp -s "${SCRIPT_DIR}/nginx-build.conf" "$NGINX_BUILD_CONF_FILE" \
    || install -m 644 "${SCRIPT_DIR}/nginx-build.conf" "$NGINX_BUILD_CONF_FILE"
  nginx_build_tmpfiles_apply
  return 0
}

# tmpfiles.d/setup-nginx.conf written and applied (before any nginx -t).
nginx_build_tmpfiles_apply() {
  setup_build_write "$NGINX_TMPFILES" "$(nginx_tmpfiles_text)" || true
  systemd-tmpfiles --create "$NGINX_TMPFILES" >/dev/null 2>&1 || {
    install -d -m 0700 -o www-data -g www-data /var/cache/nginx 2>/dev/null || true
    install -d -m 0750 -o www-data -g www-data /var/www/logs/nginx 2>/dev/null || true
  }
  return 0
}

# nginx.service, the rebuild unit and the shared units.  Writing the unit
# never enables it: nginx_build_ensure enables nginx.service only once it is
# actually running (_nginx_build_enable_if_running), so a host where a distro
# nginx still holds :80/:443 does not get two servers racing for the
# ports at the next boot.  Sets NGINX_UNIT_RESTART=1 when a running nginx
# needs a restart to pick up a changed limit or type, and
# NGINX_UNIT_NOFILE_ONLY=1 when LimitNOFILE is all that changed (1.22.106).
# A change no restart has applied yet is kept in NGINX_ROOT/unit-restart-pending
# with the start time of the nginx it waits for (1.22.107): a run whose build
# failed left the unit file current, and no later run saw the change.
# CONTEXT is kept for the callers' signature.
NGINX_UNIT_RESTART=0
NGINX_UNIT_NOFILE_ONLY=0
nginx_build_install_units() { # context
  local old="" new changed=0 pend=${NGINX_ROOT}/unit-restart-pending since=""
  NGINX_UNIT_RESTART=0
  NGINX_UNIT_NOFILE_ONLY=0
  new=$(nginx_unit_text)
  [[ -f $NGINX_UNIT_FILE ]] && old=$(cat "$NGINX_UNIT_FILE")
  if setup_build_write "$NGINX_UNIT_FILE" "$new"; then
    changed=1
    # Exec*/Description apply at the next start or reload; process limits,
    # umask, type and pid file only to a newly started master.
    if [[ -n $old ]] && diff <(grep -E '^(Type|PIDFile|Limit[A-Z]+|UMask|ExecStart)=' <<<"$old") \
                              <(grep -E '^(Type|PIDFile|Limit[A-Z]+|UMask|ExecStart)=' <<<"$new") >/dev/null 2>&1; then :
    elif [[ -n $old ]]; then
      NGINX_UNIT_RESTART=1
      if diff <(grep -E '^(Type|PIDFile|Limit[A-Z]+|UMask|ExecStart)=' <<<"$old" | grep -v '^LimitNOFILE=') \
              <(grep -E '^(Type|PIDFile|Limit[A-Z]+|UMask|ExecStart)=' <<<"$new" | grep -v '^LimitNOFILE=') >/dev/null 2>&1; then
        NGINX_UNIT_NOFILE_ONLY=1
      fi
    fi
  fi
  if (( NGINX_UNIT_RESTART )) || [[ -f $pend ]]; then
    since=$(systemctl show -p ActiveEnterTimestampMonotonic --value nginx.service 2>/dev/null || true)
    if (( NGINX_UNIT_RESTART )); then
      # An earlier change that still waits is not the limit alone.
      [[ ! -f $pend || $(<"$pend") != "$since" ]] || NGINX_UNIT_NOFILE_ONLY=0
      { printf '%s\n' "$since" > "$pend"; } 2>/dev/null || true
    elif [[ -n $since && $(<"$pend") == "$since" ]]; then
      NGINX_UNIT_RESTART=1
    else
      rm -f -- "$pend"
    fi
  fi
  setup_build_write "$NGINX_BUILD_UNIT" "$(nginx_build_unit_text)" && changed=1
  (( changed )) && systemctl daemon-reload 2>/dev/null
  setup_build_install_shared_units
  return 0
}

_nginx_unit_restart_done() { NGINX_UNIT_RESTART=0; rm -f -- "${NGINX_ROOT}/unit-restart-pending" || true; }

# Before an in-place upgrade (1.22.106): the new master is a child of the old
# one and inherits its limits, and the next run finds the unit unchanged, so a
# new LimitNOFILE was lost until a restart.  Set on the running master it is
# inherited, and no connection closes.  The values come from systemd, so an
# operator's drop-in counts.  What prlimit cannot do (UMask, Type, a refusal)
# leaves NGINX_UNIT_RESTART=1 for the restart after the activation.
_nginx_build_unit_limits() { # out
  local out=$1 pid hard soft
  (( NGINX_UNIT_RESTART )) || return 0
  # Not running: the unit applies when it starts.
  if ! systemctl is-active -q nginx.service; then _nginx_unit_restart_done; return 0; fi
  (( NGINX_UNIT_NOFILE_ONLY )) || return 0
  pid=$(systemctl show -p MainPID --value nginx.service 2>/dev/null || true)
  hard=$(systemctl show -p LimitNOFILE --value nginx.service 2>/dev/null || true)
  soft=$(systemctl show -p LimitNOFILESoft --value nginx.service 2>/dev/null || true)
  [[ $pid =~ ^[1-9][0-9]*$ && $hard =~ ^[1-9][0-9]*$ && $soft =~ ^[1-9][0-9]*$ ]] || return 0
  prlimit --pid "$pid" --nofile="${soft}:${hard}" 2>/dev/null || return 0
  _nginx_unit_restart_done
  "$out" "- nginx: LimitNOFILE=${hard} set on the running master; the new build inherits it (no restart)"
}

# Enable nginx.service once our nginx serves.  A unit that is not running
# stays as it is.
_nginx_build_enable_if_running() {
  systemctl is-active -q nginx.service 2>/dev/null || return 0
  [[ $(systemctl is-enabled nginx.service 2>/dev/null || true) == enabled ]] && return 0
  systemctl enable nginx.service >/dev/null 2>&1 || true
  return 0
}

# Report what the fit commented out in /etc/nginx outside a setup.sh run
# (nginx's ExecStartPre `pre`, the CPU chain, a manual tool run):
# those runs only reach the journal, and a removed limit_conn must reach the
# operator's report (R88).  Lines already shown are remembered.
_nginx_build_report_disabled() { # out
  local out=$1 l d where
  [[ -s $NGINX_DISABLED_LIST ]] || { rm -f "$NGINX_DISABLED_SEEN"; return 0; }
  while IFS= read -r l; do
    [[ -n $l ]] || continue
    grep -qxF -- "$l" "$NGINX_DISABLED_SEEN" 2>/dev/null && continue
    d=${l##* }; where=${l% *}
    if [[ $d == limit_conn* ]]; then
      "$out" "- **nginx: commented out $d in $where: security control removed (operator rule 1.21.71: limit_conn is not compiled in); done by nginx's start check or the CPU-change rebuild**"
    else
      "$out" "- nginx: commented out $d in $where (module not compiled in; done by nginx's start check or the CPU-change rebuild; \`${NGINX_BUILD_TOOL} restore\` puts it back)"
    fi
  done < "$NGINX_DISABLED_LIST"
  _nginx_build_disabled_seen
}
# Everything in the list has been reported (by this run's notes or above).
_nginx_build_disabled_seen() {
  if [[ -s $NGINX_DISABLED_LIST ]]; then cp -f "$NGINX_DISABLED_LIST" "$NGINX_DISABLED_SEEN" 2>/dev/null || true
  else rm -f "$NGINX_DISABLED_SEEN"
  fi
  return 0
}

# ------------------------------------------------------------------ running
NGINX_BUILD_LAST_OUT=""
# Run the tool with CONTEXT; its messages (stderr) are kept in
# ROOT/logs/setup-<action>.out and in NGINX_BUILD_LAST_OUT.  Status of the tool.
nginx_build_run_tool() { # context action [args...]
  local context=$1 action=$2 rc=0 f; shift 2
  install -d -m 755 "${NGINX_ROOT}/logs"
  f="${NGINX_ROOT}/logs/setup-${action}.out"
  case $action in build|bolt|rebuild) heartbeat_start "nginx: ${action}" "$f" ;; esac
  NGINX_BUILD_CONTEXT=$context "$NGINX_BUILD_TOOL" "$action" "$@" > "$f" 2>&1 || rc=$?
  heartbeat_stop
  NGINX_BUILD_LAST_OUT=$(cat "$f" 2>/dev/null || true)
  return "$rc"
}

# The persistent build log the tool named ("(log: PATH)").
_nginx_build_log_path() {
  grep -oE '\(log: [^)]+\)' <<<"$NGINX_BUILD_LAST_OUT" | tail -n 1 | sed -E 's/^\(log: //; s/\)$//'
}

# Report the fallback / fit lines the tool printed.
_nginx_build_report_notes() { # out
  local out=$1 line
  while IFS= read -r line; do
    case $line in
      *"building the known-good"*|*"branding patch does not apply"*)
        "$out" "- **nginx: ${line#*nginx }** (NGINX_FALLBACK in ${NGINX_BUILD_CONF_FILE})" ;;
      *"commented out limit_conn"*|*"security control removed"*)
        "$out" "- **nginx: ${line#*nginx build: }**" ;;
      *"commented out"*)
        "$out" "- nginx: ${line#*nginx build: }" ;;
      *"does not pass with this build yet"*)
        "$out" "- nginx: ${line#*nginx build: }" ;;
    esac
  done <<<"$NGINX_BUILD_LAST_OUT"
}

nginx_build_bolted() { grep -qx 'bolt=1' "${NGINX_ROOT}/build/build.info" 2>/dev/null; }

# Hold /run/setup-build.lock in THIS shell for the whole ensure (report
# functions must keep writing the caller's state, so no subshell).  A caller
# that already holds it (SETUP_BUILD_LOCK_HELD=1)
# passes straight through; the tool calls inherit the fd and the flag.
NGINX_BUILD_LOCK_FD=""
_nginx_build_lock() {
  [[ ${SETUP_BUILD_LOCK_HELD:-0} == 1 ]] && return 0
  exec {NGINX_BUILD_LOCK_FD}>>"$SETUP_BUILD_LOCK_FILE" || return 1
  if ! flock -n "$NGINX_BUILD_LOCK_FD"; then
    info "nginx: waiting for another build to finish ($SETUP_BUILD_LOCK_FILE)"
    flock -w "${SETUP_BUILD_LOCK_TIMEOUT:-21600}" "$NGINX_BUILD_LOCK_FD" || { exec {NGINX_BUILD_LOCK_FD}>&-; NGINX_BUILD_LOCK_FD=""; return 1; }
  fi
  export SETUP_BUILD_LOCK_HELD=1
}
_nginx_build_unlock() {
  [[ -n $NGINX_BUILD_LOCK_FD ]] || return 0
  exec {NGINX_BUILD_LOCK_FD}>&-
  NGINX_BUILD_LOCK_FD=""
  unset SETUP_BUILD_LOCK_HELD
}

# build-only: build + verify into ROOT/staging (nothing that serves changes).
_nginx_build_stage() { # context out
  local context=$1 out=$2 log
  "$out" "- nginx: building nginx.org mainline from source (a few minutes; versions in ${NGINX_BUILD_CONF_FILE})"
  if nginx_build_run_tool "$context" build; then
    _nginx_build_report_notes "$out"
    "$out" "- nginx: built and verified $(awk -F= '$1 == "nginx" { print $2 }' "${NGINX_ROOT}/staging/build.info" 2>/dev/null) (staged; branding check passed)"
    return 0
  fi
  log=$(_nginx_build_log_path)
  _nginx_build_report_notes "$out"
  "$out" "- **FAILED: nginx build** ($(grep -m1 'ERROR:' <<<"$NGINX_BUILD_LAST_OUT" | sed 's/^ERROR: //' || true)); log: ${log:-${NGINX_ROOT}/logs}"
  tail -n 5 <<<"$NGINX_BUILD_LAST_OUT" >&2 || true
  return 1
}

# activate: swap the staged build in (in-place upgrade when nginx runs, a
# start on a fresh host, nothing started while another server holds the
# ports).
_nginx_build_activate() { # context out
  local context=$1 out=$2
  _nginx_build_unit_limits "$out"
  if nginx_build_run_tool "$context" activate; then
    _nginx_build_report_notes "$out"
    if grep -q 'not started' <<<"$NGINX_BUILD_LAST_OUT"; then
      "$out" "- nginx: $(grep -m1 'not started' <<<"$NGINX_BUILD_LAST_OUT" | sed 's/^nginx: //')"
    else
      "$out" "- nginx: $("$NGINX_BUILD_TOOL" status 2>/dev/null | sed -n 1p | sed 's/^nginx: //')"
    fi
    # The same restart as without a new build (1.22.106).
    if (( NGINX_UNIT_RESTART )); then _nginx_build_ensure_running "$out" || return 1; fi
    return 0
  fi
  _nginx_build_report_notes "$out"
  "$out" "- **FAILED: nginx activation** ($(grep -m1 'ERROR:' <<<"$NGINX_BUILD_LAST_OUT" | sed 's/^ERROR: //' || true)); the previous nginx keeps serving"
  return 1
}

# The interface F and E call (REVISION 3):
#   MODE    build-only  build + verify into staging; no unit enabled, nothing
#                       started, no BOLT (install_nginx on a fresh host)
#           activate    write the units, swap the staged build in
#           full        build when there is none or `check` says stale, then
#                       activate; on a current build make sure nginx runs;
#                       CONTEXT optimize adds BOLT under traffic
#   CONTEXT install | optimize
#   OUT     report function (info, opt_report, ...)
#   nginx.service is enabled only once it runs.
nginx_build_ensure() {
  local mode=${1:-full} context=${2:-optimize} out=${3:-info} rc=0 chk="" need=0 st
  case $mode in build-only|activate|full) ;; *) "$out" "- **nginx: unknown build mode '$mode'**"; return 1 ;; esac
  case $context in install|optimize) ;; *) context=optimize ;; esac
  nginx_build_install_tools || { "$out" "- **FAILED: nginx: the build tool is missing from this checkout**"; return 1; }
  _nginx_build_lock || { "$out" "- **FAILED: nginx: timed out waiting for the build lock ($SETUP_BUILD_LOCK_FILE)**"; return 1; }
  _nginx_build_report_disabled "$out"
  case $mode in
    build-only)
      _nginx_build_stage "$context" "$out" || rc=1 ;;
    activate)
      if [[ ! -f ${NGINX_ROOT}/staging/build.info ]]; then
        if [[ -x $NGINX_BIN ]]; then
          nginx_build_install_units "$context"
          "$out" "- nginx: nothing staged; the installed build stays ($("$NGINX_BUILD_TOOL" status 2>/dev/null | sed -n 1p | sed 's/^nginx: //'))"
        else
          "$out" "- **FAILED: nginx: no build to activate (run the build first)**"; rc=1
        fi
      else
        nginx_build_install_units "$context"
        _nginx_build_activate "$context" "$out" || rc=1
      fi ;;
    full)
      if [[ ! -x $NGINX_BIN || ! -f ${NGINX_ROOT}/build/build.info ]]; then
        need=1
      else
        chk=$("$NGINX_BUILD_TOOL" check 2>/dev/null) || rc=$?
        if (( rc == 10 )); then
          need=1
          "$out" "- $(build_reason_line nginx "$("$NGINX_BUILD_TOOL" status 2>/dev/null | sed -n 1p | sed 's/^nginx: //')" "$chk")"
        elif (( rc == 2 )); then
          # 1.22.47: "current, but a version lookup failed" (the tool's
          # documented exit 2): the build is current, not a failure.
          "$out" "- nginx: build is current (a release lookup failed; the next run checks again)"
        elif (( rc != 0 )); then
          # 1.22.5: e.g. an invalid TLS_LIB in nginx-build.conf;
          # the installed build keeps serving.
          "$out" "- **FAILED: nginx: the build check failed (exit $rc: $("$NGINX_BUILD_TOOL" check 2>&1 >/dev/null | grep -m1 'ERROR:' | sed 's/^ERROR: //')); the installed build keeps serving**"
        fi
        rc=0
      fi
      nginx_build_install_units "$context"
      # A staging left behind (an aborted build-only, a failed earlier
      # activate) is swapped in only when `check` finds it current:
      # same recipe, this CPU, the versions wanted now.  Anything else could
      # be a downgrade or a binary for another CPU, so it is discarded.
      if (( ! need )) && [[ -f ${NGINX_ROOT}/staging/build.info ]]; then
        if ! st=$("$NGINX_BUILD_TOOL" check "${NGINX_ROOT}/staging/build.info" 2>/dev/null); then
          "$out" "- nginx: discarded a leftover staged build ($(awk -F= '$1 == "nginx" { print $2 }' "${NGINX_ROOT}/staging/build.info" 2>/dev/null): ${st:-not verifiable})"
          rm -rf "${NGINX_ROOT:?}/staging"
        fi
      fi
      if (( need )); then
        # Before the build: a failed one must not lose the limit (1.22.106).
        _nginx_build_unit_limits "$out"
        if _nginx_build_stage "$context" "$out" && _nginx_build_activate "$context" "$out"; then :; else rc=1; fi
        if (( rc && NGINX_UNIT_RESTART )); then "$out" "- nginx: the changed unit settings wait for the next successful run or nginx restart (none forced after a failed build)"; fi
      elif [[ -f ${NGINX_ROOT}/staging/build.info ]]; then
        _nginx_build_activate "$context" "$out" || rc=1
      else
        "$out" "- nginx: build is current ($("$NGINX_BUILD_TOOL" status 2>/dev/null | sed -n 1p | sed 's/^nginx: //'))"
        _nginx_build_ensure_running "$out" || rc=1
      fi
      if (( rc == 0 )) && [[ $context == optimize ]]; then
        _nginx_build_bolt "$out"
      fi ;;
  esac
  if (( rc == 0 )) && [[ $mode != build-only ]]; then _nginx_build_enable_if_running; fi
  _nginx_build_disabled_seen
  _nginx_build_unlock
  return "$rc"
}

# A current build whose nginx is down (or whose unit changed a process limit).
_nginx_build_ensure_running() { # out
  local out=$1
  if systemctl is-active -q nginx.service; then
    if (( NGINX_UNIT_RESTART )); then
      if systemctl restart nginx.service; then _nginx_unit_restart_done; "$out" "- nginx: restarted for the changed unit limits"
      else "$out" "- **FAILED: nginx did not restart after the unit change** (systemctl status nginx)"; return 1
      fi
    fi
    return 0
  fi
  if systemctl start nginx.service; then "$out" "- nginx: started"; return 0; fi
  "$out" "- **FAILED: nginx did not start** (systemctl status nginx; journalctl -u nginx)"
  return 1
}

# build.info bolt= of the active build (0, 1, nolbr, noperf).
_nginx_build_bolt_state() { awk -F= '$1 == "bolt" { print $2; exit }' "${NGINX_ROOT}/build/build.info" 2>/dev/null || true; }

# BOLT under live traffic (--optimize only): failures never fail the run.
_nginx_build_bolt() { # out
  local out=$1 rc=0
  nginx_build_bolted && return 0
  [[ ${SETUP_NGINX_BUILD_BOLT:-1} == 1 ]] || return 0
  # 1.22.5: a host the tool found without branch samples (bolt=nolbr) or
  # without perf sampling (noperf) is not retried until the next build.
  case $(_nginx_build_bolt_state) in
    noperf) "$out" "- nginx: BOLT not possible on this host (perf cannot sample: bolt=noperf); the ThinLTO build serves"; return 0 ;;
    nolbr)  "$out" "- nginx: BOLT not possible on this host (no branch samples: bolt=nolbr); the ThinLTO build serves"; return 0 ;;
  esac
  systemctl is-active -q nginx.service || return 0
  "$out" "- nginx: BOLT: sampling live traffic for ${SETUP_NGINX_BUILD_BOLT_SECONDS:-60} s, then relinking"
  nginx_build_run_tool optimize bolt "${SETUP_NGINX_BUILD_BOLT_SECONDS:-60}" || rc=$?
  case $rc in
    0) "$out" "- nginx: BOLT applied from live traffic (in-place upgrade)" ;;
    3) if grep -q 'BOLT skipped until the next build' <<<"$NGINX_BUILD_LAST_OUT"; then
         "$out" "- nginx: BOLT not possible on this host ($(grep -m1 -E 'no branch samples|cannot sample' <<<"$NGINX_BUILD_LAST_OUT" | sed 's/^nginx: //')); not retried until the next build"
       else
         "$out" "- nginx: BOLT skipped ($(grep -m1 -E 'skipped|too little' <<<"$NGINX_BUILD_LAST_OUT" | sed 's/^nginx: //')); the next --optimize retries under load"
       fi ;;
    *) "$out" "- nginx: BOLT not applied ($(grep -m1 'ERROR:' <<<"$NGINX_BUILD_LAST_OUT" | sed 's/^ERROR: //')); the ThinLTO build keeps serving" ;;
  esac
  return 0
}

# Directives of modules the lean build leaves out: the droppable ones are
# commented out (marker '# setup-nginx-build-off: ') and reported (limit_conn
# prominently, as a removed security control: operator rule 1.21.71);
# anything else is a blocker reported with nginx's error.  Status 1 on a
# blocker.
#   OUT   report function
#   BIN   the binary to test with (default: the active $NGINX_BIN; with none
#         installed and no BIN there is nothing to fit, status 0).  The
#         fresh install (deploy_nginx_tree) passes the staged candidate.
#   CONF  the main file of the tree to fit (default /etc/nginx/nginx.conf);
#         only files under its directory are ever edited.
nginx_build_fit() { # out [bin [conf]]
  local out=${1:-info} bin=${2:-} conf=${3:-} why rc=0 ctx=optimize
  NGINX_BUILD_LAST_OUT=""
  if [[ -z $bin ]]; then
    [[ -x $NGINX_BIN ]] || return 0
    bin=$NGINX_BIN
  fi
  conf=${conf:-${NGINX_BUILD_NGINX_CONF:-/etc/nginx/nginx.conf}}
  if [[ ! -x $bin ]]; then
    why="no nginx binary at $bin"
  elif [[ ! -x $NGINX_BUILD_TOOL ]] && ! nginx_build_install_tools; then
    why="the build tool is missing from this checkout"
  else
    # A candidate other than the active binary (the staged build of a fresh
    # install): its fit lines are reported by the caller, not recorded for
    # --optimize.  The tool keys that on its CONTEXT=migrate.
    if [[ $bin != "$NGINX_BIN" ]]; then ctx=migrate; fi
    nginx_build_run_tool "$ctx" fit "$conf" "$bin" || rc=$?
    (( rc == 0 )) || why=$(grep -m1 -E 'emerg|error' <<<"$NGINX_BUILD_LAST_OUT" || true)
  fi
  [[ -n ${why:-} ]] && rc=1
  _nginx_build_report_notes "$out"
  # Only an unknown directive or variable means a module the build left out
  # (1.22.52: a "zero size shared memory zone" was reported as one).
  local what="the configuration fails nginx -t"
  [[ ${why:-} =~ unknown\ directive|unknown\ \"[^\"]*\"\ variable ]] \
    && what="the configuration needs a module the lean build leaves out"
  (( rc == 0 )) || "$out" "- **nginx: ${what}** (${why:-nginx -t failed}); nginx keeps its current configuration"
  # The caller reported these; the next ensure must not repeat them.
  _nginx_build_disabled_seen
  return "$rc"
}

nginx_build_plan() {
  local v=""
  [[ -f ${NGINX_ROOT}/build/build.info ]] && v=$(awk -F= '$1 == "nginx" { print $2 }' "${NGINX_ROOT}/build/build.info")
  if [[ -n $v ]]; then
    printf 'nginx %s compiled from source (nginx.org mainline; rebuilt when nginx-build.conf resolves newer versions; in-place upgrade; BOLT under traffic)' "$v"
  else
    printf 'nginx compiled from nginx.org mainline source (clang -O3 -march=native, ThinLTO, static Brotli, branding stripped; own nginx.service; BOLT under traffic on --optimize)'
  fi
}

# Read-only lines for diagnostics (R80): build.info, CPU gate state,
# the newest build log.  Starts nothing and builds nothing.
nginx_build_status() {
  local info=${NGINX_ROOT}/build/build.info log
  if [[ ! -f $info ]]; then printf 'nginx build: none in %s\n' "$NGINX_ROOT"; return 0; fi
  [[ -x $NGINX_BUILD_TOOL ]] && "$NGINX_BUILD_TOOL" status 2>/dev/null
  printf 'nginx build.info: %s\n' "$(grep -E '^(nginx|aws-lc|tls_lib|pcre2|zlib-ng|brotli|ngx-brotli|llvm|recipe|bolt|built|patched_ok|fallback_from)=' "$info" | tr '\n' ' ')"
  printf 'setup-build-cpu.service: %s\n' "$(systemctl is-active setup-build-cpu.service 2>/dev/null || true)"
  log=$(find "${NGINX_ROOT}/logs" -maxdepth 1 -name 'nginx-*.log' -printf '%T@ %p\n' 2>/dev/null | sort -rn | sed -n '1s/^[^ ]* //p')
  [[ -n $log ]] && printf 'nginx newest build log: %s\n' "$log"
  return 0
}

# --purge nginx: our unit, the build, its tool root, links, tmpfiles and
# build units go; /etc/nginx, /var/www/logs/nginx, /var/backups/setup-1.22
# and any cache a vhost keeps under /var/cache/nginx stay.  The shared
# CPU-change unit and LLVM go only with the last build.
nginx_build_purge() {
  local t
  systemctl disable --now nginx.service >/dev/null 2>&1 || true
  systemctl stop "${NGINX_BUILD_UNIT##*/}" >/dev/null 2>&1 || true
  rm -f "$NGINX_UNIT_FILE" "$NGINX_BUILD_UNIT"
  if [[ -L $NGINX_LINK && $(readlink "$NGINX_LINK") == "${NGINX_ROOT}"/* ]]; then rm -f "$NGINX_LINK"; fi
  if [[ -x $NGINX_BUILD_TOOL ]]; then "$NGINX_BUILD_TOOL" restore >/dev/null 2>&1 || true; fi
  owned_rm_tree "${NGINX_ROOT:?}" "${NGINX_BUILD_CACHE:?}" || true
  rm -f "$NGINX_TMPFILES"
  # Only the build's own *_temp directories: a proxy_cache_path or
  # fastcgi_cache_path a vhost keeps under /var/cache/nginx is cache data,
  # which setup.sh never deletes.  The directory goes only when it is empty.
  for t in client fastcgi proxy scgi uwsgi; do rm -rf "/var/cache/nginx/${t}_temp"; done
  rmdir /var/cache/nginx 2>/dev/null || true
  setup_build_remove_shared_units_if_last nginx
  setup_build_llvm_release nginx
  systemctl daemon-reload 2>/dev/null || true
  systemctl reset-failed >/dev/null 2>&1 || true
  info "nginx: compiled nginx, its unit and build files removed (/etc/nginx and the logs are kept)"
  return 0
}
