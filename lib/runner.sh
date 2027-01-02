# shellcheck shell=bash
# Sourced by setup.sh (not executed directly).
# ---------------------------------------------------------------------------
# Runner / summary
# ---------------------------------------------------------------------------
run_service() {
  local name=$1
  shift
  local start end rc wfail_before
  step "Installing ${name}"
  start=$(date +%s)
  wfail_before=$(write_fail_count)
  # An ignored HUP is inherited, never replaced: --upgrade-php ignores it
  # between purging the old PHP and the new FPM serving, and apt/dpkg run
  # from install_php here must keep ignoring it (a handler would be reset to
  # the default "terminate" in every child it execs).
  local hup_action='exit 129'
  [[ $(trap -p HUP) == "trap -- '' SIGHUP" ]] && hup_action=''
  set +e
  # The installer runs in a subshell, which starts with the parent's traps
  # reset, and whatever it pauses (the web tier around a MariaDB restart after
  # a dump import) is invisible to the parent's on_exit.  Give it its own
  # signal-to-exit traps and an EXIT guard that undoes that pause, so a
  # Ctrl-C or a dropped SSH session cannot leave nginx and PHP-FPM stopped.
  ( set -Eeuo pipefail
    trap 'exit 130' INT
    trap 'exit 143' TERM
    # shellcheck disable=SC2064  # expanded now on purpose: the action is fixed
    trap "$hup_action" HUP
    trap run_service_exit_guard EXIT
    "$@" )
  rc=$?
  set -e
  # A configuration write that failed inside the installer kept the old file
  # (write_failed, 1.22.53): the step is FAILED even when it returned 0.
  if (( rc == 0 )) && (( $(write_fail_count) > wfail_before )); then rc=1; fi
  end=$(date +%s)
  SVC_SECONDS[$name]=$(( end - start ))
  if [[ $name == php && -s "${STATE_DIR}/php-selected-version" ]]; then
    # shellcheck disable=SC2154  # associative key, not an unset variable
    OPT[php.ver]=$(<"${STATE_DIR}/php-selected-version")
  fi
  if (( rc == 0 )); then
    SVC_STATUS[$name]="OK"
    ok "${name} completed in $(format_duration "${SVC_SECONDS[$name]}")"
  else
    SVC_STATUS[$name]="FAILED"
    warn "${name} FAILED after $(format_duration "${SVC_SECONDS[$name]}")"
  fi
}

# Steps main() runs after the installers (hardening, crontab, watchdog) that
# failed: the run goes on, the summary lists them and the exit status is 1, as
# under --optimize (1.22.106).
POST_FAILED=()
post_failed() { # name warning
  POST_FAILED+=("$1")
  warn "$2"
}

print_summary() {
  local total=0 s
  printf '\n%s%sInstallation summary%s\n' "$C_BOLD" "$C_BLUE" "$C_RESET"
  printf '%-10s %-8s %s\n' 'SERVICE' 'STATUS' 'TIME (HH:MM:SS)'
  printf '%-10s %-8s %s\n' '-------' '------' '--------------'
  for s in "${SERVICE_ORDER[@]}"; do
    [[ -n ${SVC_STATUS[$s]:-} ]] || continue
    printf '%-10s %-8s %s\n' "$s" "${SVC_STATUS[$s]}" "$(format_duration "${SVC_SECONDS[$s]}")"
    total=$(( total + SVC_SECONDS[$s] ))
  done
  for s in "${POST_FAILED[@]}"; do
    printf '%-10s %-8s %s\n' "$s" 'FAILED' 'see the warnings above'
  done
  printf '%-10s %-8s %s\n' 'TOTAL' '' "$(format_duration "$total")"

  ! services_failed && (( ${#POST_FAILED[@]} == 0 ))
}
# 0 when a step of this run FAILED.
services_failed() {
  local s
  for s in "${SERVICE_ORDER[@]}"; do
    [[ ${SVC_STATUS[$s]:-} == FAILED ]] && return 0
  done
  return 1
}

print_plan() {
  local s bind_display dd
  printf '\n%sDRY RUN%s - validation only, no changes will be made.\n' "$C_BOLD" "$C_RESET"

  if [[ ${PURGE} -eq 1 ]]; then
    build_purge_order
    printf 'Purge order: %s\n' "${PURGE_ORDER[*]}"
    printf 'Notes: services are stopped/disabled; packages, data, configuration and logs are preserved.\n'
    printf '       nginx/php/valkey: the compiled build, its unit, PATH links, tmpfiles and build units are removed;\n'
    printf '       centrifugo: its unit, binaries, vhost includes and config.php blocks are removed; /etc/centrifugo\n'
    printf '       (secrets included), /etc/default/centrifugo and the credentials file stay;\n'
    printf '       /etc/nginx, /etc/php, /etc/valkey, data, logs and /var/backups/setup-1.22 stay.  The shared\n'
    printf '       refresh/CPU-rebuild units and LLVM go only with the last remaining build.\n'
    printf '       Packages that existed before setup.sh are preserved for --others.\n'
    return 0
  fi

  printf 'Install plan:\n'
  for s in "${SERVICE_ORDER[@]}"; do
    [[ ${ENABLED[$s]:-0} -eq 1 ]] || continue
    case "$s" in
      basic)
        printf '  %-10s server=%s host=%s time=%s swap=auto (half of RAM, 1-8 GB)\n' "$s" \
          "$(host_server_type) (detected)" "${OPT[basic.host]:-auto-generated}" \
          "${OPT[basic.time]:-Asia/Manila}"
        # The host-wide side effects the real run performs, so the preview is
        # not only the tunables.
        # Updates are manual (1.22.73): apt periodic upgrades are switched
        # off on every run.  The word "unattended" stays out of this line:
        # the dry-run matrix asserts that --others all never lists the
        # removed unattended-upgrades package.
        printf '  %-10s apt mirror failover; apt update, upgrade, dist-upgrade, autoremove --purge, autoclean, clean; cron/logrotate installed, %s\n' "" "$(apt_updates_plan_text)"
        printf '  %-10s CPU mitigations: %s\n' "" "$(cpu_mitigations_plan_text)"
        printf '  %-10s DNS resolvers 8.8.8.8/1.1.1.1, UFW default deny with SSH/80/443 allowed\n' ""
        printf '  %-10s OS profile (sysctl, PAM limits, governor, udev I/O rules) and the managed root crontab\n' ""
        ;;
      nginx)
        printf '  %-10s install\n' "$s"
        printf '  %-10s %s\n' "" "$(nginx_build_plan 2>/dev/null || true)"
        printf '  %-10s the first build takes minutes (LLVM toolchain + compile); nothing serves until it passes\n' ""
        printf '  %-10s %s\n' "" "$(anubis_plan_text)"
        ;;
      php)
        printf '  %-10s version=%s workers=auto (hardware target)\n' "$s" \
          "${OPT[php.ver]:-auto (newest php.net release, compiled from source)}"
        printf '  %-10s %s\n' "" "$(php_build_plan "${OPT[php.ver]:-}" 2>/dev/null || true)"
        ;;
      mariadb)
        bind_display=${OPT[mariadb.bind]:-127.0.0.1}
        [[ $bind_display == *IPV4* ]] && bind_display+=" (IPV4 resolved at install)"
        printf '  %-10s user=%s size=%s bind=%s\n' "$s" \
          "${OPT[mariadb.user]:-}" "${OPT[mariadb.size]:-}" "$bind_display"
        ;;
      valkey)
        printf '  %-10s ram=%s policy=%s\n' "$s" \
          "${OPT[valkey.ram]:-auto (memory plan)}" \
          "${OPT[valkey.policy]:-allkeys-lru}"
        printf '  %-10s %s\n' "" "$(valkey_build_plan 2>/dev/null || true)"
        ;;
      centrifugo)
        printf '  %-10s install after the other services (origins and wiring come from the XenForo vhosts)\n' "$s"
        centrifugo_plan
        ;;
      elastic)
        printf '  %-10s host=%s ram=%s\n' "$s" \
          "${OPT[elastic.host]:-localhost}" "${OPT[elastic.ram]:-auto (memory plan)}"
        ;;
      others)
        printf '  %-10s %s\n' "$s" "${OTHERS[*]:-}"
        ;;
      domain)
        for dd in "${DOMAINS[@]}"; do
          printf '  %-10s %s app=%s' "$s" "$dd" "${DOMAIN_APP[$dd]:-basic}"
          if [[ -n ${DOMAIN_DB[$dd]:-} ]]; then
            printf ' db=%s' "${DOMAIN_DB[$dd]}"
            [[ -n ${DOMAIN_DB_USER[$dd]:-} ]] && printf ' user=%s pass=***' "${DOMAIN_DB_USER[$dd]}"
            [[ -n ${DOMAIN_SQL[$dd]:-} ]] && printf ' sql=%s' "${DOMAIN_SQL[$dd]}"
          else
            printf ' (no database)'
          fi
          printf '\n'
        done
        ;;
      *)
        printf '  %-10s install\n' "$s"
        ;;
    esac
  done
}


# EXIT trap of run_service's subshell: resume a web tier the installer paused
# (opt_pause_web_frontends) and did not get to resume.
run_service_exit_guard() {
  local rc=$?
  # As in on_exit: a second signal must not cut the resume short (1.22.100).
  trap '' INT TERM HUP PIPE
  set +e
  if (( ${OPT_WEB_PAUSED_NGINX:-0} )) || (( ${#OPT_WEB_PAUSED_PHP[@]} > 0 )); then
    opt_resume_web_frontends "an interrupted install step" || true
  fi
  return "$rc"
}
