# shellcheck shell=bash
# Sourced by setup.sh (not executed directly).  Variables defined here are
# consumed by other modules, so SC2034 (unused) is not meaningful in a module.
# shellcheck disable=SC2034
# ---------------------------------------------------------------------------
# Operator override reset and tuning drift audit
# ---------------------------------------------------------------------------
# A server tuned by an older release, or fixed by hand, can keep values that
# stop the current profile from taking effect:
#
#   * pins in /etc/default/setup-tuning (TCP_CC=cubic, QDISC=fq_codel,
#     PHP_WORKERS_PER_CPU=..., ...) that a plain --optimize honours by design;
#   * explicit sizes in /var/lib/setup.sh/explicit-options.conf
#     (mariadb_size_mb, valkey_mb, elastic_mb);
#   * third-party sysctl drop-ins or units that write the same keys after
#     systemd-sysctl (tcp_congestion_control, default_qdisc, ...).
#
# `--optimize` clears the first two before every run (originals move to /tmp,
# never deleted) and re-applies every tuner; the profile is hardware-derived.
# Third-party files are left in place: configure_sysctl installs
# setup-sysctl-final.timer, which re-applies the managed profile 90 s after
# boot, so they lose at boot without breaking a Docker/cloud-init setting.
# The audit below prints every source that still defines a managed key so an
# operator can see what remains.
RESET_ACTIONS=()
# Pins that describe a host fact or a feature choice, not a performance
# override: a reset must not silently flip them.
# PHP_EXT_EXTRA is the operator's --php ext= list (plus the modules the 1.22
# migration found loaded under Sury): clearing it would let the next build
# drop an extension a site needs.  The markers of the one-time 1.21
# leftover-module removal (1.22.15-1.22.36) are no longer kept: a stale line
# is never read and the next reset clears it like any other pin.
# PHP_PGO (1.22.48) is the operator's opt-out of a measured default (PGO
# php-fpm): a reset must not switch PGO back on behind the operator's back.
# CENTRIFUGO* (1.22.48) are the --centrifugo choices (origins, namespaces,
# version pin...): --optimize re-applies them, and the build tool reads the
# version from this file.  A stale CENTRIFUGO_ENGINE line
# (the removed engine= option) is never read and the reset clears it.
# ANUBIS (1.22.51) is the operator's --nginx/--optimize anubis= choice: the
# gate only re-records it when the value came from the command line, so a
# reset that dropped it switched the gate off on the run after next (1.22.52).
# UFW_SSH_LIMIT (1.22.60) is recorded only when SETUP_UFW_SSH_LIMIT is given;
# missing here, the next --optimize cleared it and the one after turned the
# documented ALLOW workaround back into a limit (1.22.70).
RESET_KEEP_PINS=(
  XF_JOB_CRON NODE_MAJOR NODE_ALLOW_MAJOR_UPGRADE
  XF_MEMBER_GZIP CF_SELF_SIGNED SSL_REJECT_UNKNOWN_SNI
  PHP_EXT_EXTRA
  PHP_OPCACHE_FILE_OVERRIDE MARIADB_QUERY_CACHE PHP_PGO
  SERVICE_WATCHDOG SERVICE_WATCHDOG_HANG
  CENTRIFUGO CENTRIFUGO_VERSION CENTRIFUGO_DOMAINS CENTRIFUGO_PREFIXES
  CENTRIFUGO_CONNS CENTRIFUGO_XF CENTRIFUGO_NGINX
  ANUBIS
  UFW_SSH_LIMIT
)

# Every sysctl key this host's managed profile actually defines.  A key this
# script *may* set only for a service that is not installed (vm.max_map_count
# without Elasticsearch) is not managed here: a provider file that sets it is
# not a conflict, and reporting it with "ours=unset" was noise.
tuning_managed_keys() {
  local file
  {
    for file in /etc/sysctl.conf /etc/sysctl.d/90-setup-network.conf \
                /etc/sysctl.d/99-elasticsearch.conf; do
      [[ -r $file ]] || continue
      sysctl_file_keys "$file" || true
    done
  } | sed '/^$/d' | sort -u
}

# Value the managed profile assigns to KEY, across every file it owns.
tuning_ours_value() {
  local key=$1 file value
  # The dry run previews the profile it would write: TUNING_OURS_PROFILE is
  # the base template configure_sysctl installs, consulted first, so a
  # default changed since the last run (rp_filter 1 -> 2) is not previewed
  # as a conflict the real run resolves.
  if [[ -n ${TUNING_OURS_PROFILE:-} && -r $TUNING_OURS_PROFILE ]]; then
    value=$(sysctl_file_value "$TUNING_OURS_PROFILE" "$key")
    if [[ -n $value ]]; then printf '%s' "$value"; return 0; fi
  fi
  for file in /etc/sysctl.conf /etc/sysctl.d/90-setup-network.conf \
              /etc/sysctl.d/99-elasticsearch.conf; do
    value=$(sysctl_file_value "$file" "$key")
    if [[ -n $value ]]; then printf '%s' "$value"; return 0; fi
  done
  return 1
}

# Files that are written by this script and therefore never reported as a
# foreign source, even though they define managed keys.
tuning_is_own_sysctl_file() {
  case $1 in
    /etc/sysctl.conf|/etc/sysctl.d/99-sysctl.conf|\
    /etc/sysctl.d/90-setup-network.conf|/etc/sysctl.d/99-elasticsearch.conf)
      return 0 ;;
  esac
  return 1
}

# Last value of KEY in a sysctl file, normalized to single spaces.
sysctl_file_value() {
  local file=$1 key=$2 re
  [[ -r $file ]] || return 0
  re=${key//./\\.}
  sed -n -E "s/^[[:space:]]*${re}[[:space:]]*=[[:space:]]*//p" "$file" 2>/dev/null \
    | tail -n1 | tr -s '[:space:]' ' ' | sed -E 's/^ //; s/ $//'
}

# First non-managed sysctl file that defines KEY (operator space and vendor
# dirs), or nothing when only the managed profile defines it.
sysctl_foreign_source() {
  local key=$1 file
  for file in /etc/sysctl.d/*.conf /run/sysctl.d/*.conf \
              /usr/local/lib/sysctl.d/*.conf /usr/lib/sysctl.d/*.conf /lib/sysctl.d/*.conf; do
    [[ -f $file ]] || continue
    if tuning_is_own_sysctl_file "$file"; then continue; fi
    if [[ -n $(sysctl_file_value "$file" "$key") ]]; then
      printf '%s' "$file"
      return 0
    fi
  done
  return 1
}

# Print "<file>: <keys>" for every non-managed sysctl file that defines at
# least one key this script owns.  Only the operator-writable directories are
# scanned: a file shipped by a package in /usr/lib/sysctl.d (vm.max_map_count,
# ...) is not an old hand fix, and the managed profile overrides it anyway.
# Each key carries the file's value next to ours so the report answers
# "does this conflict?" without another command.  With "conflicts", keys whose
# value equals ours are left out (and so are files left with none).
tuning_override_sources() {
  local mode=${1:-all} dir file key ours theirs
  local -a dirs=(/etc/sysctl.d /run/sysctl.d)
  # Unit tests point the scan at fixture directories.
  [[ -n ${SETUP_SYSCTL_SCAN_DIRS:-} ]] && read -r -a dirs <<<"$SETUP_SYSCTL_SCAN_DIRS"
  local -a hits=()
  local managed
  managed=$(tuning_managed_keys)
  for dir in "${dirs[@]}"; do
    [[ -d $dir ]] || continue
    for file in "$dir"/*.conf; do
      [[ -f $file ]] || continue
      if tuning_is_own_sysctl_file "$file"; then continue; fi
      hits=()
      while IFS= read -r key; do
        [[ -n $key ]] || continue
        if grep -qxF -- "$key" <<<"$managed"; then
          ours=$(tuning_ours_value "$key" || true)
          theirs=$(sysctl_file_value "$file" "$key")
          if [[ -n $ours && $theirs == "$ours" ]]; then
            [[ $mode == conflicts ]] && continue
            hits+=("$key(file=$theirs ours=$ours same)")
          else
            hits+=("$key(file=${theirs:-unset} ours=${ours:-unset})")
          fi
        fi
      done < <(sysctl_file_keys "$file")
      if (( ${#hits[@]} > 0 )); then
        printf '%s: %s\n' "$file" "${hits[*]}"
      fi
    done
  done
  # Units and boot scripts that write a sysctl directly after the oneshot.
  local candidate
  for candidate in /etc/rc.local /etc/systemd/system/*.service; do
    [[ -f $candidate ]] || continue
    case ${candidate##*/} in setup-*) continue ;; esac
    if grep -qE '(sysctl[[:space:]]+-w|tcp_congestion_control|default_qdisc)' "$candidate" 2>/dev/null; then
      printf '%s: writes a sysctl at boot\n' "$candidate"
    fi
  done
}

# Live managed keys whose value differs from the last definition in
# /etc/sysctl.conf.  Read-only; used by --diagnostics and the optimize report.
tuning_drift_lines() {
  local line key want live bytes_key bytes_want src
  local -a managed=()
  mapfile -t managed < <(tuning_managed_keys)
  while IFS= read -r line; do
    [[ $line =~ ^[[:space:]]*([A-Za-z0-9_./-]+)[[:space:]]*=[[:space:]]*(.*)$ ]] || continue
    key=${BASH_REMATCH[1]}
    printf '%s\n' "${managed[@]}" | grep -qxF -- "$key" || continue
    want=$(printf '%s' "${BASH_REMATCH[2]}" | tr -s '[:space:]' ' ' | sed -E 's/^ //; s/ $//')
    # A ratio knob reads 0 once the matching byte threshold is set (the
    # kernel swaps one for the other); that is the intended profile, not drift.
    case $key in
      vm.dirty_ratio)            bytes_key=vm.dirty_bytes ;;
      vm.dirty_background_ratio) bytes_key=vm.dirty_background_bytes ;;
      *) bytes_key="" ;;
    esac
    if [[ -n $bytes_key ]]; then
      bytes_want=$(sed -n "s/^${bytes_key}[[:space:]]*=[[:space:]]*//p" /etc/sysctl.conf | tail -n1)
      if [[ $bytes_want =~ ^[1-9][0-9]*$ ]]; then continue; fi
    fi
    live=$(sysctl -n "$key" 2>/dev/null) || continue
    live=$(printf '%s' "$live" | tr -s '[:space:]' ' ' | sed -E 's/^ //; s/ $//')
    [[ $live == "$want" ]] && continue
    # Huge pages are a best-effort reservation: the kernel allocates what it
    # can find and leaves the sysctl at the allocated count.  A partial count
    # is not a misconfiguration; OPcache falls back when it is too small.
    if [[ $key == vm.nr_hugepages ]]; then
      printf '%s allocated=%s requested=%s (best-effort: the kernel could not reserve every page; OPcache falls back to normal pages when the reservation is too small)\n' \
        "$key" "$live" "$want"
      continue
    fi
    if src=$(sysctl_foreign_source "$key"); then
      printf '%s live=%s want=%s source=%s\n' "$key" "$live" "$want" "$src"
    else
      printf '%s live=%s want=%s source=(no sysctl file; a unit or the kernel set it)\n' \
        "$key" "$live" "$want"
    fi
  done < /etc/sysctl.conf
}

# Full read-only report: pins, explicit sizes, foreign sysctl sources and
# live drift.  Printed by --diagnostics and by a reset dry run.
tuning_overrides_report() {
  local f=/etc/default/setup-tuning ex="${STATE_DIR}/explicit-options.conf"
  printf '== operator pins: %s ==\n' "$f"
  if [[ -r $f ]]; then
    grep -vE '^[[:space:]]*(#|$)' "$f" || printf '(none)\n'
  else
    printf '(file absent)\n'
  fi
  printf '\n== explicit sizes: %s ==\n' "$ex"
  if [[ -r $ex ]]; then
    sed -n 's/^\([^#][^=]*\)=.*/\1/p' "$ex" | sort -u || true
    printf '\n'
    cat "$ex"
  else
    printf '(file absent)\n'
  fi
  printf '\n== non-managed files that define a managed sysctl ==\n'
  local sources
  sources=$(tuning_override_sources)
  if [[ -n $sources ]]; then printf '%s\n' "$sources"; else printf '(none)\n'; fi
  printf '\n== live sysctl values that differ from /etc/sysctl.conf ==\n'
  local drift
  drift=$(tuning_drift_lines | head -n 60)
  if [[ -n $drift ]]; then printf '%s\n' "$drift"; else printf '(none)\n'; fi

  # Operator PHP/nginx fragments are preserved by --optimize, so list
  # the ones that can win over the managed profile instead of silently
  # leaving them out of the report.
  printf '\n== PHP/nginx fragments that can override the managed profile ==\n'
  local pv dir f
  for pv in $(php_fpm_versions 2>/dev/null); do
    dir=/etc/php/$pv/fpm/conf.d
    for f in "$dir"/*.ini; do
      [[ -f $f ]] || continue
      if [[ ${f##*/} > zz-setup-optimize.ini ]]; then
        printf '  %s (sorts after zz-setup-optimize.ini)\n' "$f"
      fi
    done
    for f in /etc/php/"$pv"/fpm/pool.d/*.conf; do
      [[ -f $f ]] || continue
      if [[ ${f##*/} != www.conf ]]; then printf '  %s (extra PHP-FPM pool)\n' "$f"; fi
    done
  done
  for f in /etc/nginx/custom.d/*.conf; do
    [[ -f $f ]] || continue
    printf '  %s (nginx custom.d)\n' "$f"
  done
}

# Add the live-vs-profile summary and the remaining foreign sources to the
# optimize report.  Shared by the with-services and OS-only paths.
opt_report_tuning_drift() {
  opt_report "## Tuning drift"
  local drift_lines override_lines line
  drift_lines=$(tuning_drift_lines | head -n 30)
  override_lines=$(tuning_override_sources | head -n 20)
  if [[ -n $drift_lines ]]; then
    opt_report "Live values that differ from \`/etc/sysctl.conf\` (a late unit may write them again):"
    while IFS= read -r line; do opt_report "- \`${line}\`"; done <<<"$drift_lines"
  else
    opt_report "- Every managed sysctl matches \`/etc/sysctl.conf\`"
  fi
  if [[ -n $override_lines ]]; then
    opt_report "Non-managed files that still define a managed sysctl (left in place; the profile wins 90 s after boot):"
    while IFS= read -r line; do opt_report "- \`${line}\`"; done <<<"$override_lines"
  fi
}

# Clear recorded operator overrides for this run.  With dry=1 only prints
# what would happen.  The original files are moved to /tmp, never deleted.
# Clear recorded operator overrides before every --optimize run.  With dry=1
# only prints what would happen; dry=2 previews without moving a file.  The
# original files are moved to /tmp, never deleted.  The profile is always
# hardware-derived: persisted pins/sizes and tuning environment variables do
# not change it.
OPTIMIZE_IGNORED_ENV=()

# Remove tuning overrides from the environment for this run and remember them
# so the report can say what was ignored.  Feature choices (Node major,
# application cache/security toggles) and CONFIG_* are not listed.
optimize_ignore_tuning_env() {
  local v
  OPTIMIZE_IGNORED_ENV=()
  for v in \
    SETUP_TCP_CC SETUP_QDISC SETUP_STORAGE_CLASS \
    SETUP_PHP_WORKERS_PER_CPU \
    SETUP_BROTLI_LEVEL SETUP_NGINX_COMPRESSION \
    SETUP_MARIADB_IO_CAPACITY; do
    if [[ -n ${!v+x} ]]; then
      OPTIMIZE_IGNORED_ENV+=("$v=${!v}")
      unset "$v"
    fi
  done
  if (( ${#OPTIMIZE_IGNORED_ENV[@]} > 0 )); then
    warn "Ignoring tuning overrides (the profile is hardware-derived, on install and --optimize alike): ${OPTIMIZE_IGNORED_ENV[*]}"
  fi
  return 0
}

# The in-memory half of the profile reset, shared by a fresh install and
# --optimize (1.22.57).  setup.sh sourced /etc/default/setup-tuning and the
# SETUP_* environment before parsing the command line; --optimize dropped
# those tuning pins but an install applied them, so a host whose file said
# TCP_CC="cubic" (or whose shell exported SETUP_PHP_WORKERS_PER_CPU=2) was
# installed with cubic and a doubled pool, and the next --optimize wrote bbr
# and restarted PHP-FPM.  Both paths now start from the same profile.
tuning_env_reset() {
  optimize_ignore_tuning_env
  TCP_CC=bbr
  QDISC=fq
  unset STORAGE_CLASS 2>/dev/null || true
  return 0
}

reset_operator_overrides() {
  local dry=${1:-0}
  local f=/etc/default/setup-tuning ex="${STATE_DIR}/explicit-options.conf"
  local line key moved
  local -a kept=() removed=()
  RESET_ACTIONS=()

  if [[ -f $f ]]; then
    while IFS= read -r line || [[ -n $line ]]; do
      case $line in
        ''|'#'*) continue ;;
        *=*)
          key=${line%%=*}
          # An operator's `export KEY=` or indented line names KEY too.
          key=${key#"${key%%[![:space:]]*}"}
          [[ $key =~ ^export[[:space:]]+(.*)$ ]] && key=${BASH_REMATCH[1]}
          # MIGRATION 1.22.73 -> remove in 1.22.74 once every host ran --optimize on 1.22.73
          # Kept for auto_updates_retire_1_22_73 (lib/security.sh), which
          # drops it later in the same run with its own report line.
          if [[ $key == AUTO_UPDATES ]]; then kept+=("$line"); continue; fi
          if printf '%s\n' "${RESET_KEEP_PINS[@]}" | grep -qxF -- "$key"; then
            kept+=("$line")
          else
            removed+=("$key")
          fi
          ;;
      esac
    done < "$f"
    if (( ${#removed[@]} > 0 )); then
      if (( dry )); then
        RESET_ACTIONS+=("would clear /etc/default/setup-tuning: ${removed[*]}")
      else
        # 1.22.53: the original is copied (not moved) to /tmp and the kept
        # pins replace the file atomically.  The file used to be moved away
        # first and rewritten unchecked, so a full disk or a signal in
        # between lost ANUBIS, PHP_EXT_EXTRA, PHP_PGO and the other kept
        # host facts: the next run removed the gate and the extensions.
        local copy_dir="" staged=""
        copy_dir=$(tmp_dir 2>/dev/null) && cp -p -- "$f" "${copy_dir}/setup-tuning" 2>/dev/null \
          && moved="${copy_dir}/setup-tuning"
        if [[ -z ${moved:-} ]]; then
          warn "Could not copy ${f} to /tmp; pins left in place for this run"
        elif (( ${#kept[@]} > 0 )); then
          if staged=$(tmp_file 2>/dev/null) \
             && { printf '# Managed by setup.sh: host facts kept by the managed profile reset\n'
                  printf '%s\n' "${kept[@]}"; } > "$staged" 2>/dev/null \
             && atomic_replace "$f" "$staged"; then
            chmod 644 "$f" 2>/dev/null || true
            RESET_ACTIONS+=("cleared pins ${removed[*]} (original: ${moved})")
          else
            write_failed "$f" "profile reset"
            RESET_ACTIONS+=("could not rewrite ${f}: pins left in place (FAILED)")
          fi
        elif rm -f -- "$f"; then
          RESET_ACTIONS+=("cleared pins ${removed[*]} (original: ${moved})")
        else
          RESET_ACTIONS+=("could not remove ${f}: pins left in place (FAILED)")
        fi
      fi
    fi
  fi

  if [[ -f $ex ]]; then
    local -a exkeys=()
    mapfile -t exkeys < <(sed -n 's/^\([^#][^=]*\)=.*/\1/p' "$ex" | sort -u)
    local exlist="${exkeys[*]}"
    if (( dry )); then
      RESET_ACTIONS+=("would clear explicit sizes: ${exlist}")
    else
      moved=$(preserve_to_tmp "$ex" 2>/dev/null || true)
      if [[ -n $moved ]]; then
        RESET_ACTIONS+=("cleared explicit sizes ${exlist} (original: ${moved})")
      else
        warn "Could not move ${ex} out of the way; explicit sizes may still apply"
      fi
    fi
  fi

  if (( dry != 1 )); then
    # The setup.sh process sourced /etc/default/setup-tuning before parsing
    # the command line, so the removed pins are still in memory.  Reset them
    # to the profile defaults unconditionally: --optimize must not inherit a
    # per-host tuning pin from the file or the environment.  dry=2 (the
    # --dry-run preview) does the same without moving any file, so the printed
    # memory plan matches the real run.
    TCP_CC=bbr
    QDISC=fq
    unset STORAGE_CLASS 2>/dev/null || true
    RESET_ACTIONS+=("recomputed network profile: TCP_CC=${TCP_CC} QDISC=${QDISC}")
  fi

  local a
  for a in "${RESET_ACTIONS[@]}"; do
    if (( dry )); then printf '  - %s\n' "$a"; else info "profile reset: $a"; fi
  done
  if (( dry )); then
    if (( dry == 1 )); then
      printf '\nRemaining override sources (read-only audit):\n'
      tuning_overrides_report | sed 's/^/  /'
    fi
    return 0
  fi

  # Foreign sysctl sources are reported by report_foreign_sysctl_sources,
  # after run_os_tuning has written this run's profile: here "ours" would
  # still be the previous /etc/sysctl.conf.
  return 0
}

# Run-log note for sysctl files outside the managed set that define a managed
# key with a different value.  Called after run_os_tuning, so "ours" is the
# profile this run wrote: a default that changed between releases (rp_filter
# 1 -> 2 in 1.21.40) is not reported as a conflict by the run that fixes it.
# Informational, not a warning: the files stay, and setup-sysctl-final.timer
# re-applies the managed profile after boot, so the managed value is the one
# that runs.  Ubuntu 24.04 keeps its 10-*.conf files in /etc/sysctl.d, so the
# old warning fired on every --optimize there.  Equal values are left out.
report_foreign_sysctl_sources() {
  local sources
  sources=$(tuning_override_sources conflicts)
  [[ -n $sources ]] || return 0
  info "Foreign sysctl sources with a different value (kept; the managed profile is re-applied at boot):"
  printf '  %s\n' "$sources"
  opt_report "- Foreign sysctl sources kept (managed profile re-applied at boot): ${sources//$'\n'/; }"
  return 0
}
