# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Centrifugo release binary (1.22.48): the setup.sh side of
# tools/centrifugo-build.sh
# ---------------------------------------------------------------------------
# The tool fetches the pinned v6 release (centrifugo-build.conf; a host pin
# CENTRIFUGO_VERSION wins), verifies it fail-closed (checksums.txt plus
# GitHub's asset digest, cosign when installed), keeps the active and the
# previous binary under /usr/local/lib/setup-centrifugo, writes our own
# centrifugo.service and creates the centrifugo user.  Everything in
# /etc/centrifugo (config.json, secrets.env) belongs to lib/centrifugo.sh.
# There is no compile, so no CPU chain: the binary is not -march specific.
#
# Interfaces (callers: install_centrifugo, optimize_centrifugo, purge,
# diagnostics, the dry-run plan):
#   centrifugo_build_ensure MODE CONTEXT OUT   MODE full | hold; never restarts
#                                              (CENTRIFUGO_BUILD_PENDING=1
#                                              when the caller must)
#   centrifugo_build_plan                      one dry-run line
#   centrifugo_build_status                    read-only state (diagnostics)
#   centrifugo_build_purge                     --purge centrifugo
#   CENTRIFUGO_BIN                             the binary every caller runs

CENTRIFUGO_BUILD_ROOT=${CENTRIFUGO_BUILD_ROOT:-/usr/local/lib/setup-centrifugo}
CENTRIFUGO_BUILD_TOOL="${CENTRIFUGO_BUILD_ROOT}/centrifugo-build.sh"
CENTRIFUGO_BUILD_COMMON_FILE="${CENTRIFUGO_BUILD_ROOT}/build-common.sh"
CENTRIFUGO_BUILD_CONF_FILE="${CENTRIFUGO_BUILD_ROOT}/centrifugo-build.conf"
CENTRIFUGO_BUILD_INFO="${CENTRIFUGO_BUILD_ROOT}/build.info"
CENTRIFUGO_BUILD_LOG_DIR="${CENTRIFUGO_BUILD_ROOT}/logs"
CENTRIFUGO_BUILD_CACHE=${CENTRIFUGO_BUILD_CACHE:-/var/cache/setup-centrifugo}
CENTRIFUGO_BUILD_MARKER="${CENTRIFUGO_BUILD_ROOT}/restart-pending"
# shellcheck disable=SC2034 # used by lib/centrifugo.sh, diagnostics
CENTRIFUGO_BIN="${CENTRIFUGO_BUILD_ROOT}/centrifugo"
CENTRIFUGO_BUILD_LINK_DIR=${CENTRIFUGO_BUILD_LINK_DIR:-/usr/local/bin}
CENTRIFUGO_BUILD_SYSTEMD_DIR=${CENTRIFUGO_BUILD_SYSTEMD_DIR:-/etc/systemd/system}
CENTRIFUGO_UNIT_FILE="${CENTRIFUGO_BUILD_SYSTEMD_DIR}/centrifugo.service"
CENTRIFUGO_BUILD_UNIT_MARKER='# setup-centrifugo-unit 1.22'
# 1 after centrifugo_build_ensure when a new binary or unit waits for the
# caller's one restart (the tool's restart-pending marker).
CENTRIFUGO_BUILD_PENDING=0

centrifugo_unit_is_ours() { [[ -f $CENTRIFUGO_UNIT_FILE ]] && grep -qxF "$CENTRIFUGO_BUILD_UNIT_MARKER" "$CENTRIFUGO_UNIT_FILE"; }
centrifugo_build_info_get() { # key [file]
  local f=${2:-$CENTRIFUGO_BUILD_INFO}
  [[ -f $f ]] && awk -F= -v k="$1" '$1 == k { print substr($0, length(k) + 2); exit }' "$f"
  return 0
}

centrifugo_build_report() { # out message
  local out=${1:-info}
  shift
  if [[ $out == */* ]] && ! declare -F "$out" >/dev/null; then
    printf '%s\n' "$*" >> "$out"
  else
    "$out" "$*"
  fi
}

# Tool, build-common and the version file into ROOT, only when changed.
# No unit or timer of its own: Centrifugo updates only on setup.sh runs
# (--optimize, --centrifugo; 1.22.73: no automatic updates).
centrifugo_build_install_support() {
  local src="${SCRIPT_DIR}/tools/centrifugo-build.sh"
  [[ -f $src && -f ${SCRIPT_DIR}/tools/build-common.sh && -f ${SCRIPT_DIR}/centrifugo-build.conf ]] \
    || { warn "Centrifugo: tools/centrifugo-build.sh, tools/build-common.sh or centrifugo-build.conf is missing from this checkout"; return 1; }
  install -d -m 755 "$CENTRIFUGO_BUILD_ROOT"
  # build-common.sh before the tool (a new tool needs the new helpers).
  cmp -s "${SCRIPT_DIR}/tools/build-common.sh" "$CENTRIFUGO_BUILD_COMMON_FILE" \
    || install -m 644 "${SCRIPT_DIR}/tools/build-common.sh" "$CENTRIFUGO_BUILD_COMMON_FILE"
  cmp -s "$src" "$CENTRIFUGO_BUILD_TOOL" || install -m 755 "$src" "$CENTRIFUGO_BUILD_TOOL"
  cmp -s "${SCRIPT_DIR}/centrifugo-build.conf" "$CENTRIFUGO_BUILD_CONF_FILE" \
    || install -m 644 "${SCRIPT_DIR}/centrifugo-build.conf" "$CENTRIFUGO_BUILD_CONF_FILE"
  return 0
}

# Run one tool command; output to ROOT/logs/ensure-<cmd>.log.  The unit's
# LimitNOFILE comes from this run's plan (lib/centrifugo.sh).
centrifugo_build_run() { # out command [args]
  local out=$1 cmd=$2 rc=0 f
  shift 2
  install -d -m 750 "$CENTRIFUGO_BUILD_LOG_DIR"
  f="${CENTRIFUGO_BUILD_LOG_DIR}/ensure-${cmd}.log"
  case $cmd in stage|update) heartbeat_start "Centrifugo: ${cmd}" "$f" ;; esac
  env CENTRIFUGO_LIMIT_NOFILE="$(centrifugo_nofile 2>/dev/null || printf 65536)" \
    CENTRIFUGO_BUILD_WANT="${CENTRIFUGO_WANT_VERSION:-}" \
    CENTRIFUGO_BUILD_NO_START="${CENTRIFUGO_BUILD_NO_START_FLAG:-1}" \
    CENTRIFUGO_BUILD_HOLD="${CENTRIFUGO_BUILD_HOLD_FLAG:-0}" \
    "$CENTRIFUGO_BUILD_TOOL" "$cmd" "$@" > "$f" 2>&1 || rc=$?
  heartbeat_stop
  if (( rc != 0 )); then
    tail -n 8 "$f" >&2 2>/dev/null || true
    centrifugo_build_report "$out" "- **FAILED** Centrifugo ${cmd} (tool output: ${f})"
  fi
  return "$rc"
}

# MODE    full: stage when stale (the pinned or requested version), activate
#         (checkconfig of the live config, current/prev links, unit and
#         layout).  Never restarts: setup.sh applies config.json first and
#         restarts once (centrifugo_apply_config), so a new binary, a new
#         unit and a new configuration cost one restart, not three.
#         hold (1.22.104): the running binary stays and a newer release is only
#         named (CENTRIFUGO_HOLD_WHY, lib/centrifugo-slots.sh); units and
#         layout are still brought up to date.
# CONTEXT install|optimize (reported only).
# Returns 1 when staging or activation failed (the running binary stays).
centrifugo_build_ensure() {
  local mode=${1:-full} context=${2:-install} out=${3:-info} chk="" rc=0
  CENTRIFUGO_BUILD_PENDING=0
  case $mode in full|hold) ;; *) centrifugo_build_report "$out" "- Centrifugo: unknown build mode ${mode}"; return 1 ;; esac
  centrifugo_build_install_support || return 1
  chk=$(env CENTRIFUGO_BUILD_WANT="${CENTRIFUGO_WANT_VERSION:-}" "$CENTRIFUGO_BUILD_TOOL" check 2>/dev/null) || rc=$?
  if [[ $mode == hold && -x $CENTRIFUGO_BIN ]]; then
    (( rc != 10 )) || cf_warn "update held back (${chk}), so that no websocket is closed: ${CENTRIFUGO_HOLD_WHY:-not possible now}.  The running version stays"
    [[ ! -f $CENTRIFUGO_BUILD_MARKER ]] \
      || cf_warn "an installed version waits for a restart, held back so that no websocket is closed: ${CENTRIFUGO_HOLD_WHY:-not possible now}.  The running process is still the previous version"
    (( rc != 0 )) || centrifugo_build_report "$out" "- Centrifugo: binary is current ($("$CENTRIFUGO_BUILD_TOOL" status | head -n 1))"
    CENTRIFUGO_BUILD_HOLD_FLAG=1 centrifugo_build_run "$out" activate
    return
  fi
  case $rc in
    0)  centrifugo_build_report "$out" "- Centrifugo: binary is current ($("$CENTRIFUGO_BUILD_TOOL" status))" ;;
    2)  if [[ -x $CENTRIFUGO_BIN ]]; then
          centrifugo_build_report "$out" "- Centrifugo: release lookup failed (offline?); the current binary stays"
        else
          centrifugo_build_report "$out" "- **FAILED** Centrifugo: the release lookup failed and no binary is installed (pin CENTRIFUGO_VERSION or retry online)"
          return 1
        fi ;;
    *)  centrifugo_build_report "$out" "- Centrifugo: ${chk:-no build}; fetching and verifying the release (${context})"
        centrifugo_build_run "$out" stage || return 1
        centrifugo_build_report "$out" "- Centrifugo: $(grep -m1 'verified (' "${CENTRIFUGO_BUILD_LOG_DIR}/ensure-stage.log" 2>/dev/null || echo 'release verified and staged')" ;;
  esac
  centrifugo_build_run "$out" activate || return 1
  [[ -f $CENTRIFUGO_BUILD_MARKER ]] && CENTRIFUGO_BUILD_PENDING=1
  return 0
}

# A restart that applied the pending binary/unit clears the marker; one
# that failed on a new binary puts the previous one back (and restarts it).
centrifugo_build_settled() { rm -f "$CENTRIFUGO_BUILD_MARKER"; CENTRIFUGO_BUILD_PENDING=0; }
centrifugo_build_rollback() { # out [keep]
  local out=${1:-info}
  grep -qw binary "$CENTRIFUGO_BUILD_MARKER" 2>/dev/null || return 1
  if centrifugo_build_run "$out" rollback ${2:+"$2"}; then
    centrifugo_build_report "$out" "- Centrifugo: the new binary did not answer; $(tail -n 1 "${CENTRIFUGO_BUILD_LOG_DIR}/ensure-rollback.log" 2>/dev/null || echo 'the previous binary is back')"
    # shellcheck disable=SC2034 # read by centrifugo_apply_config (lib/centrifugo.sh)
    CENTRIFUGO_BUILD_PENDING=0
    return 0
  fi
  return 1
}

# Read-only (diagnostics).
centrifugo_build_status() {
  if [[ -x $CENTRIFUGO_BUILD_TOOL ]]; then
    "$CENTRIFUGO_BUILD_TOOL" status 2>/dev/null || printf 'Centrifugo: status unavailable\n'
  else
    printf 'Centrifugo: not installed\n'
  fi
  return 0
}

centrifugo_build_plan() {
  local v want=${CENTRIFUGO_WANT_VERSION:-}
  v=$(centrifugo_build_info_get centrifugo)
  [[ -z $want || $want == pin ]] && want=$(awk -F= '$1 == "CENTRIFUGO_VERSION" { v = $2 } END { print v }' "${SCRIPT_DIR}/centrifugo-build.conf" 2>/dev/null || true)
  if [[ -n $v ]]; then
    if [[ $want == "$v" ]]; then
      printf 'Centrifugo %s installed (verified release binary, /usr/local/lib/setup-centrifugo); stays on it' "$v"
    elif [[ $want == latest ]]; then
      printf 'Centrifugo %s installed; the newest 6.x release is looked up and, when newer, fetched and verified (checksums.txt + GitHub digest, cosign if present); the running binary serves until the new one passes checkconfig and /health' "$v"
    else
      printf 'Centrifugo %s installed; %s is fetched and verified (checksums.txt + GitHub digest, cosign if present), the running binary serves until it passes checkconfig and /health' "$v" "${want:-the pinned release}"
    fi
  else
    printf 'Centrifugo %s release binary (%s) from GitHub (project mirror as fallback), verified fail-closed (checksums.txt + GitHub asset digest, cosign if installed), into /usr/local/lib/setup-centrifugo, own centrifugo.service' \
      "${want:-pinned}" "$(dpkg --print-architecture 2>/dev/null || echo amd64)"
  fi
}

# --purge centrifugo: the unit, the PATH link and the binaries go;
# /etc/centrifugo (secrets included), /etc/default/centrifugo, the
# credentials file, the user and the download cache stay, so a reinstall
# serves with the same secrets.
centrifugo_build_purge() {
  local l=${CENTRIFUGO_BUILD_LINK_DIR}/centrifugo
  centrifugo_drain_abort
  if centrifugo_slot_ours b; then
    systemctl disable --now centrifugo-b.service >/dev/null 2>&1 || true
    rm -f "$CENTRIFUGO_UNIT_FILE_B"
  fi
  if grep -qxF "$CENTRIFUGO_BUILD_UNIT_MARKER" "${CENTRIFUGO_BUILD_SYSTEMD_DIR}/${CENTRIFUGO_PORTS_UNIT}" 2>/dev/null; then
    systemctl disable --now "$CENTRIFUGO_PORTS_UNIT" >/dev/null 2>&1 || true
    rm -f "${CENTRIFUGO_BUILD_SYSTEMD_DIR:?}/${CENTRIFUGO_PORTS_UNIT:?}"
  fi
  rm -rf "${CENTRIFUGO_RUN_DIR:?}"
  if centrifugo_unit_is_ours; then
    systemctl disable --now centrifugo.service >/dev/null 2>&1 || true
    rm -f "$CENTRIFUGO_UNIT_FILE"
    info "Centrifugo: centrifugo.service removed (configuration and secrets kept)"
  fi
  [[ -L $l && $(readlink "$l") == "${CENTRIFUGO_BUILD_ROOT}/"* ]] && rm -f "$l"
  if [[ -d $CENTRIFUGO_BUILD_ROOT ]]; then
    owned_rm_tree "${CENTRIFUGO_BUILD_ROOT:?}" || true
    info "Centrifugo: binaries removed (${CENTRIFUGO_BUILD_ROOT}; the download cache ${CENTRIFUGO_BUILD_CACHE} stays)"
  fi
  setup_build_remove_shared_units_if_last centrifugo || true
  systemctl daemon-reload 2>/dev/null || true
  systemctl reset-failed centrifugo.service centrifugo-b.service >/dev/null 2>&1 || true
  centrifugo_slot_use
  return 0
}
