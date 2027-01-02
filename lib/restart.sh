# shellcheck shell=bash
# Sourced by setup.sh (not executed directly).  Variables defined here are
# consumed by other modules, so SC2034 (unused) is not meaningful in a module.
# shellcheck disable=SC2034
# ---------------------------------------------------------------------------
# --restart-all: restart the whole installed stack in dependency order
# ---------------------------------------------------------------------------
list_active_php_units() {
  systemctl list-units --type=service --state=active --no-legend --no-pager \
    'php*-fpm.service' 2>/dev/null \
    | awk '{print $1}' | grep -E '^php.*-fpm\.service$' || true
}

# The active cache unit name, or nothing.  valkey and valkey-server are
# aliases for the same unit, so only the first active name is printed and the
# cache is never listed (or restarted) twice.  Shared by the restart-all plan
# and the restart itself.
active_cache_unit() {
  local unit
  for unit in valkey-server valkey; do
    if systemctl is-active --quiet "$unit" 2>/dev/null; then
      printf '%s' "$unit"
      return 0
    fi
  done
  return 0
}

restart_all_plan() {
  local unit cache_unit=""
  local -a active=() php_units=()
  detect_installed_services
  mapfile -t php_units < <(list_active_php_units)
  systemctl is-active --quiet nginx 2>/dev/null && active+=(nginx)
  systemctl is-active --quiet mariadb 2>/dev/null && active+=(mariadb)
  cache_unit=$(active_cache_unit)
  [[ -n $cache_unit ]] && active+=("$cache_unit")
  systemctl is-active --quiet elasticsearch 2>/dev/null && active+=(elasticsearch)
  centrifugo_unit_is_ours && systemctl is-active --quiet "$CENTRIFUGO_UNIT" 2>/dev/null && active+=("$CENTRIFUGO_UNIT")
  active+=("${php_units[@]}")
  printf '\n%sDRY RUN%s - restart-all scan only, no changes will be made.\n' "$C_BOLD" "$C_RESET"
  printf 'Detected installed: %s\n' "${OPT_DETECTED[*]:-none}"
  printf 'Active services:     %s\n' "${active[*]:-none}"
  printf 'Order:\n'
  printf '  daemon-reload\n'
  printf '  stop nginx (if active)\n'
  printf '  stop active php*-fpm.service\n'
  printf '  restart active Valkey service\n'
  printf '  restart setup.sh'"'"'s centrifugo.service if active (wait for its /health, up to 10s)\n'
  printf '  restart active Elasticsearch\n'
  printf '  wait for the Elasticsearch HTTP endpoint (up to 300s)\n'
  printf '  restart active MariaDB\n'
  printf '  wait for SELECT 1 (up to 300s)\n'
  printf '  start the PHP-FPM versions that were stopped\n'
  printf '  start nginx if it was stopped\n'
  if (( ${#active[@]} == 0 )); then
    printf 'No active supported services detected.\n'
  fi
}

run_restart_all() {
  local unit rc=0
  local nginx_active=0 mariadb_active=0
  local elastic_active=0 es_url="" es_ok=0 cf_active=0
  local -a php_units=() cache_units=() failures=()

  step "Restarting all detected services"
  detect_installed_services
  if (( ${#OPT_DETECTED[@]} > 0 )); then
    info "Detected installed services: ${OPT_DETECTED[*]}"
  else
    info "No supported installed services were detected from configuration paths"
  fi

  # Repair old /var/www/logs ownership before touching any service.  A
  # MariaDB/Valkey/Elasticsearch restart can otherwise fail when the previous
  # release left its log directory owned by www-data.
  if (( ${#OPT_DETECTED[@]} > 0 )); then
    repair_log_ownership 1 || warn "Log ownership repair reported failures"
  fi

  systemctl daemon-reload || warn "systemctl daemon-reload failed"
  systemctl is-active --quiet nginx 2>/dev/null && nginx_active=1
  mapfile -t php_units < <(list_active_php_units)
  unit=$(active_cache_unit)
  [[ -n $unit ]] && cache_units+=("$unit")
  systemctl is-active --quiet elasticsearch 2>/dev/null && elastic_active=1
  systemctl is-active --quiet mariadb 2>/dev/null && mariadb_active=1
  centrifugo_unit_is_ours && systemctl is-active --quiet "$CENTRIFUGO_UNIT" 2>/dev/null && cf_active=1

  # Report installed-but-inactive units without starting them.
  for unit in nginx mariadb valkey-server "$CENTRIFUGO_UNIT" elasticsearch; do
    if ! systemctl is-active --quiet "$unit" 2>/dev/null \
       && systemctl cat "$unit" >/dev/null 2>&1; then
      info "Skipping ${unit}: installed but inactive"
    fi
  done

  # 1. Stop the request tiers, nginx first, then all active PHP versions
  #    (the same pause the MariaDB tuner uses before its restart).
  opt_pause_web_frontends "the restart"
  if (( nginx_active && OPT_WEB_PAUSED_NGINX == 0 )); then
    failures+=("stop nginx")
    rc=1
  fi
  if (( ${#OPT_WEB_PAUSED_PHP[@]} < ${#php_units[@]} )); then
    failures+=("stop php-fpm")
    rc=1
  fi

  # 2. Restart cache/search before MariaDB.
  for unit in "${cache_units[@]}"; do
    if systemctl restart "$unit" 2>/dev/null; then
      info "Restarted ${unit}"
    else
      warn "Could not restart ${unit}"
      failures+=("restart ${unit}")
      rc=1
    fi
  done
  # Centrifugo after the other services, while nginx is stopped
  # (no member reconnects into the restart); its /health within 10 s.
  # Every socket is closed by now: a previous process still being emptied
  # (lib/centrifugo-slots.sh) ends here too.
  if (( cf_active )); then
    centrifugo_drain_abort
    if systemctl restart "$CENTRIFUGO_UNIT" 2>/dev/null && wait_for_cmd 10 centrifugo_healthy; then
      info "Restarted ${CENTRIFUGO_UNIT}"
    else
      warn "centrifugo did not answer ${CENTRIFUGO_HEALTH_URL} after the restart (journalctl -u centrifugo)"
      failures+=("restart centrifugo")
      rc=1
    fi
  fi
  if (( elastic_active )); then
    if systemctl restart elasticsearch 2>/dev/null; then
      info "Restarted elasticsearch"
      # Type=simple returns before the node is ready.  Wait for the HTTP
      # endpoint before the PHP/nginx tiers are started so the first search
      # requests do not hit a recovering cluster.  A remote-bound node can be
      # healthy while the host cannot reach its own public address through
      # firewall/NAT; the listener is enough (rc 2).
      es_url=$(elasticsearch_http_url 2>/dev/null || true)
      if [[ -n $es_url ]]; then
        elasticsearch_wait_http "$es_url" 300 || es_ok=$?
        case $es_ok in
          0) info "Elasticsearch is answering HTTP" ;;
          2) info "Elasticsearch is listening on the configured endpoint" ;;
          *)
            warn "Elasticsearch did not answer HTTP within 300s (${ES_WAIT_LAST_CODE:-no response})"
            failures+=("elasticsearch HTTP probe")
            rc=1 ;;
        esac
      else
        info "Elasticsearch HTTP endpoint is unavailable; skipping readiness probe"
      fi
    else
      warn "Could not restart elasticsearch"
      failures+=("restart elasticsearch")
      rc=1
    fi
  fi

  # 3. Restart MariaDB and wait for SQL before letting web traffic back in.
  if (( mariadb_active )); then
    if systemctl restart mariadb 2>/dev/null; then
      info "Restarted mariadb; waiting for SELECT 1"
      if ! command -v mariadb >/dev/null 2>&1; then
        warn "MariaDB was restarted but could not be probed (client missing)"
        failures+=("mariadb SQL probe")
        rc=1
      elif mariadb_wait_ready 300; then
        info "MariaDB is accepting SQL"
      else
        warn "MariaDB did not answer SELECT 1 within 300s"
        failures+=("mariadb SQL probe")
        rc=1
      fi
    else
      warn "Could not restart mariadb"
      failures+=("restart mariadb")
      rc=1
    fi
  fi

  # 4. Start PHP-FPM first, then nginx, regardless of a MariaDB probe failure:
  #    restore the services that were active before the restart and report it.
  if ! opt_resume_web_frontends "the restart"; then
    failures+=("start php-fpm/nginx")
    rc=1
  fi

  if (( rc == 0 )); then
    ok "All detected services restarted successfully"
  else
    warn "Restart completed with failures: ${failures[*]}"
  fi
  handled_return "$rc"
}

run_os_tuning() {
  step "OS auto-tuning (CPU, memory, networking)"
  ensure_state
  # Reuse the install-time tuners so an existing server receives exactly the
  # same hardware-aware profile as a fresh build.  Each tuner is idempotent
  # and records the original files for a later --purge.
  configure_cpu_governor
  configure_cpu_mitigations
  # Swap is deliberately not touched by --optimize.  Resizing a live swap
  # file can swapoff/rewrite under memory pressure, and creating a 50%-of-RAM
  # file on a large host is a destructive disk change rather than tuning.
  # --basic adds swap by the automatic rule (no size option since 1.22.41);
  # manage swap by hand when a host needs another size.
  # Raise fs.nr_open/file-max before writing the 1M-nofile PAM limits: a
  # limits value above the kernel's fs.nr_open makes PAM fail to raise the
  # hard limit for the next login.
  configure_sysctl
  configure_limits
  configure_io_tuning
  configure_who_apparmor
  optimize_converge_dns_ufw
}

# DNS and UFW converge on --optimize (1.22.53), on a host where --basic set
# them up only: its resolver drop-in drifted (a provider image or an
# operator edit), or a rule --basic wrote went missing (the SSH limit, TCP
# 80/443) and nothing put it back until the next --basic.  A host adopted by
# --optimize alone (no recorded basic state) keeps its resolver and its
# firewall as they are: imposing a deny-incoming firewall there could cut
# a remote database or search client off.
optimize_converge_dns_ufw() { # [resolver-drop-in]
  local dropin=${1:-/etc/systemd/resolved.conf.d/dns_servers.conf}
  if [[ -f $dropin ]] \
     || [[ -f ${BACKUP_DIR}/dns_servers.conf.recorded ]]; then
    configure_dns
  else
    info "DNS: not set up by --basic on this host; left as it is"
  fi
  if [[ -f ${STATE_DIR}/ufw-active-before ]] && command -v ufw >/dev/null 2>&1; then
    configure_ufw
  else
    info "UFW: not set up by --basic on this host; left as it is"
  fi
}

# The managed cron block for --optimize.  write_cron owns it and regenerates
# the entries for the installed services, so a host whose block was removed
# by --purge basic also gets its backups and log-owner job back.
optimize_cron() {
  if ! command -v crontab >/dev/null 2>&1; then
    opt_report "- Cron: skipped (crontab is not installed)"
    return 0
  fi
  if write_cron; then
    if (( CRON_UPDATED )); then
      opt_report "- Cron: managed block updated for installed services"
    else
      opt_report "- Cron: managed block already current (not rewritten)"
    fi
    # The backup (cron_install) only matters when the crontab was replaced.
    if [[ -n $CRON_SAVED ]] && (( CRON_UPDATED )); then
      opt_report "- Cron: previous crontab saved to \`${CRON_SAVED}\`"
    fi
    return 0
  fi
  opt_report "- Cron: **FAILED** to update the crontab"
  return 1
}

# Directories 750, files 640 below a service log directory.  The service
# account owns the tree, so it can swap a subdirectory for a symlink while
# root works: find -exec chmod resolved every listed path again and could be
# sent to /etc (1.22.60).  chmod -R walks by directory fd and skips symlinks
# it meets.  a-x comes first, so X then marks directories only, never a file.
# The walk runs as the owner (the tree was just chowned to it): a file
# swapped for a symlink after chmod's lstat is still followed by chmod
# before coreutils 9.5, and the kernel refuses that user a foreign target.
log_dir_modes() { # dir [owner]
  local owner=${2:-}
  chmod 750 -- "$1" 2>/dev/null || return 1
  if [[ -n $owner && $owner != "$(id -un)" ]]; then
    runuser -u "$owner" -- chmod -R a-x,u=rwX,g=rX,o= -- "$1" 2>/dev/null || true
  else
    chmod -R a-x,u=rwX,g=rX,o= -- "$1" 2>/dev/null || true
  fi
  return 0
}

# Older releases created every /var/www/logs/<service> directory as www-data.
# A service that writes its own log (MariaDB, Valkey, Elasticsearch) then
# fails to reopen or rotate it, sometimes only after the next restart.  Fix
# the ownership that this run can prove is wrong.  The quiet mode uses
# info() (for --restart-all); the default writes the optimize report.
repair_log_ownership() {
  local quiet=${1:-0} svc owner grp dir rc=0
  ensure_log_dirs
  repair_note() {
    if (( quiet )); then info "$*"; else opt_report "$*"; fi
  }
  if ! chown root:root /var/www/logs 2>/dev/null; then
    warn "Could not set /var/www/logs owner to root:root"
    repair_note "- Logs: **FAILED** to reset /var/www/logs to root:root"
    rc=1
  else
    chmod 755 /var/www/logs 2>/dev/null || true
    repair_note "- Logs: /var/www/logs -> root:root (755)"
  fi
  while read -r svc owner grp; do
    [[ -n $svc ]] || continue
    dir="/var/www/logs/$svc"
    [[ -d $dir ]] || continue
    if ! getent passwd "$owner" >/dev/null 2>&1; then
      repair_note "- Logs: skipped ${dir} (user ${owner} not found)"
      continue
    fi
    if chown -R "$owner:$grp" "$dir" 2>/dev/null \
       && log_dir_modes "$dir" "$owner"; then
      repair_note "- Logs: ${dir} -> ${owner}:${grp} (750/640)"
    else
      warn "Could not repair ${dir} ownership"
      repair_note "- Logs: **FAILED** to repair ${dir} -> ${owner}:${grp}"
      rc=1
    fi
  done <<'EOF'
nginx www-data www-data
php www-data www-data
nodejs www-data www-data
gifsicle www-data www-data
mariadb mysql mysql
elasticsearch elasticsearch elasticsearch
valkey valkey valkey
EOF
  return "$rc"
}

run_optimize() {
  local rc=0 service
  OPT_REPORT_STARTED=1
  OPT_START_TS=$(date -Is)
  OPT_START_EPOCH=$(date +%s)
  OPT_OUTDATED_IDX="" OPT_WATCHDOG_IDX="" OPT_WATCHDOG_UNITS=""
  opt_unit_mark
  # Apport reports left by configure probes of earlier builds
  # (build_crash_cleanup in tools/build-common.sh removes new ones).
  rm -f /var/crash/_var_cache_setup-*-build_*conftest*.crash 2>/dev/null || true
  # Where each service log ends now: the verification reports only what
  # this run added (opt_log_mark, 1.22.52).
  opt_log_mark
  OPT_BACKUP_DIR=""
  # The directory is created lazily by opt_backup() so a host with no
  # supported services (OS tuning only) does not leave an empty backup tree.
  # Rollback copies live under /tmp and are allowed to expire there; older
  # releases pruned them, which permanently deleted operator-recoverable data.
  OPT_REPORT=()
  # OS packages first (1.22.44): the source builds below then compile against
  # the upgraded toolchain and libraries, and a reboot notice lands at the top
  # of the report.
  system_packages_update optimize || rc=1
  # The profile is always recomputed from the current hardware: recorded pins
  # and explicit sizes are moved to /tmp before the tuners run, and tuning
  # environment variables are ignored.  This keeps --optimize identical
  # across servers with the same hardware instead of inheriting old host
  # settings.
  step "Recomputing the hardware profile"
  RESET_ACTIONS=()
  OPTIMIZE_IGNORED_ENV=()
  if (( ${OPT_KEEP_EXPLICIT:-0} )); then
    # The closing pass of an install that also added a domain: the operator's
    # --php children=, --mariadb size=, --valkey ram=, --elastic ram= and
    # SETUP_* tuning of this same run stay in force (run_post_domain_optimize).
    RESET_ACTIONS+=("kept this run's explicit sizes and tuning environment (same-run install)")
  else
    optimize_ignore_tuning_env
    reset_operator_overrides
  fi
  opt_report "## Profile reset"
  local reset_action
  for reset_action in "${RESET_ACTIONS[@]}"; do
    opt_report "- ${reset_action}"
  done
  if (( ${#OPTIMIZE_IGNORED_ENV[@]} > 0 )); then
    opt_report "- Ignored tuning environment: \`${OPTIMIZE_IGNORED_ENV[*]}\`"
  fi
  # --optimize ext=LIST (1.22.13): recorded before the PHP build computes the
  # set (PHP_EXT_EXTRA persisted; a removal exports PHP_BUILD_EXT_RESET so
  # this run's build may shrink).
  if [[ -n ${OPT[php.ext]:-} ]]; then
    php_ext_request_apply
    opt_report "- PHP extensions: \`ext=${OPT[php.ext]}\` recorded (PHP_EXT_EXTRA=${PHP_EXT_EXTRA:-none})"
  fi
  detect_installed_services
  # One /var/www walk for every WordPress/XenForo finder in this run.
  app_config_scan_prime
  plan_memory_budget
  # What was found but is not tuned (the 4 GB class gate).
  if (( ${#OPT_DETECT_NOTES[@]} > 0 )); then
    local note
    opt_report "## Not tuned"
    for note in "${OPT_DETECT_NOTES[@]}"; do
      opt_report "- ${note}"
    done
  fi
  run_os_tuning
  report_foreign_sysctl_sources
  # Security first: fix wp-config.php, scoped database users, malware and the
  # OS-level controls before the cron/managed blocks are regenerated.  The
  # WordPress step runs before write_cron so the managed wp-cron entry is
  # present in the same run that disables DISABLE_WP_CRON.
  opt_report "## Security hardening"
  harden_wordpress || rc=1
  tune_xenforo_gzip || rc=1
  harden_system 0 || rc=1
  # The MariaDB backup script follows its repository on every --optimize
  # (credentials and settings stay as they are).
  optimize_mysqlbackup || rc=1
  opt_report "## Cron"
  optimize_cron || rc=1
  # Log ownership is repaired before any service is restarted; otherwise
  # MariaDB/Valkey/Elasticsearch may fail to reopen or rotate their logs.
  opt_report "## Logs"
  repair_log_ownership 0 || rc=1
  if command -v logrotate >/dev/null 2>&1; then
    configure_logrotate 0
    opt_report "- Log rotation: \`/etc/logrotate.d/setup-logs\` ensured"
    [[ -z ${LOGROTATE_FPM_SLOW:-} ]] || opt_report "- Log rotation: PHP-FPM slow log(s) outside /var/www/logs rotated weekly by \`/etc/logrotate.d/setup-php-fpm-slow\`: ${LOGROTATE_FPM_SLOW}"
  else
    opt_report "- Log rotation: logrotate is not installed; central logs may grow"
  fi
  # Created once detection knows what is installed.
  if (( ${#OPT_DETECTED[@]} > 0 )); then
    OPT_BACKUP_DIR=$(tmp_dir setup-optimize.XXXXXX) \
      || die "Could not create an optimize backup directory"
  fi
  opt_report "## Operating system"
  opt_report "- CPU governor, PAM limits and kernel/network/memory sysctls tuned for ${OPT_MEM_TOTAL_MB}MB RAM / $(effective_cpus) CPUs"
  # Crash-restart drop-ins + the 30 s down-check timer (lib/watchdog.sh);
  # it skips while this run holds the run lock.  One report line.
  # Units added or removed later in this run (the Anubis gate) are picked up
  # by opt_report_watchdog_refresh at the end.
  OPT_WATCHDOG_IDX=${#OPT_REPORT[@]}
  OPT_WATCHDOG_UNITS=$(wd_units 2>/dev/null | tr '\n' ' ' || true)
  OPT_WATCHDOG_FAILED=0
  watchdog_ensure opt_report "- " || OPT_WATCHDOG_FAILED=1
  step "Optimizing installed services"
  if (( ${#OPT_DETECTED[@]} == 0 )); then
    info "No supported installed services detected (nginx, PHP-FPM, MariaDB, Valkey, Elasticsearch)"
    opt_report "No supported installed services detected."
    # No service configuration was touched, so there is nothing to roll back.
    OPT_BACKUP_DIR=""
    local report
    opt_report_tuning_drift
    report=$(write_optimize_report)
    # write_optimize_report runs in a command substitution (subshell), so its
    # OPT_REPORT_WRITTEN flag does not reach this shell.  Set it here so the
    # EXIT trap does not write a duplicate partial report.
    OPT_REPORT_WRITTEN=1
    if (( OPT_WATCHDOG_FAILED )); then rc=1; fi
    info "Report: ${report}"
    if (( rc == 0 )); then
      ok "OS tuning and legacy repair completed"
    else
      warn "OS tuning or legacy repair reported failures; check the report"
    fi
    handled_return "$rc"
    return
  fi
  info "Detected: ${OPT_DETECTED[*]}"
  info "Backups: ${OPT_BACKUP_DIR}"
  info "$(memory_plan_summary 'Memory budget')"
  opt_report "- $(memory_plan_summary 'Memory budget')"

  # PHP first: it owns the FastCGI socket nginx may point at.
  OPT_PHP_OK=0
  OPT_PHP_SOCKET=""
  if [[ ${OPT_DETECTED[*]} == *php:* ]]; then
    OPT_PHP_OK=1
    optimize_php_services || { rc=1; OPT_PHP_OK=0; }
  fi
  for service in "${OPTIMIZE_ORDER[@]}"; do
    # optimize_php_services() ran above (it is versioned, not a single unit).
    [[ $service == php ]] && continue
    [[ " ${OPT_DETECTED[*]} " == *" ${service} "* ]] || continue
    case "$service" in
      nginx)   optimize_nginx   || rc=1 ;;
      mariadb) optimize_mariadb || rc=1 ;;
      valkey)  optimize_valkey  || rc=1 ;;
      centrifugo) optimize_centrifugo || rc=1 ;;
      elastic) optimize_elastic || rc=1 ;;
    esac
  done

  # The managed PHP ini carries [PATH=] sections derived from the nginx tree
  # the PHP pass saw (guest-cache encoding token, WordPress/Chevereto roots).
  # optimize_nginx has just synced that tree from the repository, so sections
  # computed from a tree one version behind would be rewritten by the next run
  # (and a freshly deployed app root would never get its section).  Re-run the
  # writer after nginx and reload only when it changed something.
  if [[ " ${OPT_DETECTED[*]} " == *" nginx "* ]]; then
    php_refresh_after_nginx opt_report "- " || rc=1
  fi
  # Chevereto sites whose sessions are not in Valkey (read-only warning).
  if [[ " ${OPT_DETECTED[*]} " == *" nginx "* ]]; then
    chevereto_session_check /etc/nginx /etc/php || true
  fi

  verify_optimized_services || rc=1
  opt_report_system_health
  # As an install does (1.22.107); the report has the FAILED line.
  if (( OPT_WATCHDOG_FAILED )); then rc=1; fi
  # A configuration write that failed (disk full, read-only /etc) kept the
  # previous file; the run must not end OK (write_failed, 1.22.53).
  local wfail
  wfail=$(write_fail_count)
  if (( wfail > 0 )); then
    opt_report "- Writes: **FAILED** for ${wfail} file(s), each kept as it was: \`$(paste -sd' ' - < "$WRITE_FAIL_LOG")\`"
    rc=1
  fi
  # Detect WordPress/XenForo configs under /var/www and report the exact
  # persistent MariaDB/Valkey settings the admin still needs to apply.
  audit_app_persistent_connections
  if (( ${APP_CONNECTION_ISSUES:-0} > 0 )); then
    warn "Application connection notices: ${APP_CONNECTION_ISSUES} item(s) need attention (see the report)"
  fi

  if (( OPT_CUTOVER )); then
    local cached
    cached=$(count_optimize_cache_entries "${OPT_START_EPOCH:-0}")
    if [[ $cached =~ ^[0-9]+$ ]] && (( cached > 0 )); then
      opt_report "- Found ${cached} cache object(s) written during this run; left in place (setup.sh does not delete cache files)"
    else
      opt_report "- Cache: no objects were written during the cutover window"
    fi
  else
    opt_report "- Cache: left intact (no service was reloaded or restarted)"
  fi

  # Read-only "Verify" and "Certificates" blocks (lib/diagnostics.sh): what
  # the host runs now (nginx/TLS library, PHP JIT, Valkey) and the
  # vhost certificate expiry.  Nothing is changed.
  opt_report_verify || true

  if (( rc == 0 )); then watchdog_cpu_attempts_clear opt_report "- "; fi

  local report
  opt_report_tuning_drift
  report=$(write_optimize_report)
  OPT_REPORT_WRITTEN=1
  printf '\n%sOptimization report: %s%s\n' "$C_BOLD" "$report" "$C_RESET"
  printf '%s\n' "--- report ---"
  [[ -n $report && -r $report ]] && cat "$report"
  if (( rc == 0 )); then
    ok "All detected services are optimized and running"
  else
    warn "One or more services failed to optimize; check the report and backups"
  fi
  handled_return "$rc"
}

on_exit() {
  local rc=$?
  # From here on nothing may stop the recovery below: a second Ctrl-C ran the
  # `exit 130` trap inside this handler and left nginx or PHP stopped, and a
  # warn to a dead run log did the same through PIPE or errexit (1.22.100).
  trap '' INT TERM HUP PIPE
  set +e
  heartbeat_stop
  # A hard failure mid-run (set -e, a die, or a provider console reset) would
  # otherwise leave no diagnostic report.  Write what was collected so far.
  if (( ${OPTIMIZE:-0} )) && (( ${OPT_REPORT_STARTED:-0} )) \
     && (( ! ${OPT_REPORT_WRITTEN:-0} )); then
    write_optimize_report >/dev/null 2>&1 || true
  fi
  # A run that died (set -e, signal, dropped SSH session) between pausing
  # the web tier for a MariaDB restart and resuming it must not leave the
  # site down.
  if (( ${OPT_WEB_PAUSED_NGINX:-0} )) || (( ${#OPT_WEB_PAUSED_PHP[@]} > 0 )); then
    opt_resume_web_frontends "an interrupted run" || true
  fi
  # An --upgrade-php run that died between purging the old version and the
  # target serving (signal, set -e, die) would leave the host with no PHP.
  if (( ${PHP_UPGRADE_IN_FLIGHT:-0} )) && (( rc != 0 )); then
    PHP_UPGRADE_IN_FLIGHT=0
    warn "PHP upgrade interrupted (exit ${rc}); restoring PHP ${PHP_UPGRADE_OLD_VERSION:-?}"
    php_upgrade_rollback || warn "Rollback did not complete; inspect /var/lib/setup.sh"
  fi
  # An interrupted --diagnostics leaves its unredacted temp report (raw root
  # dumps) in the checkout.  This run created it with mktemp, so removing it
  # is in scope; run_diagnostics clears DIAG_TMP once the report is moved.
  if [[ -n ${DIAG_TMP:-} && -f $DIAG_TMP ]]; then
    rm -f -- "$DIAG_TMP" || true
    DIAG_TMP=""
  fi
  # The run's write-failure list (1.22.70, mktemp in lib/common.sh), once
  # the report above has read it; only the driver removes it.
  if [[ ${BASHPID:-$$} == "$$" && ${WRITE_FAIL_LOG:-} == "${TMP_ROOT}"/setup-write-failures.* ]]; then
    rm -f -- "$WRITE_FAIL_LOG" || true
  fi
  release_run_lock
  # A PHP switch cut off in its handover still holds copies of the run-log
  # pipe; the wait for the log's tee below would never end (1.22.100).
  if (( ${PHP_UPGRADE_WINDOW_TEE:-0} )); then
    php_upgrade_window_end || true
    trap '' PIPE
  fi
  # Nothing is left to recover.  A build that outlived the Ctrl-C holds the
  # log open until it ends: another signal may end that wait.
  trap - INT TERM HUP
  finish_run_log "$rc"
  return "$rc"
}

# The closing --optimize pass after --domain.  A new vhost changes what the
# tuner plans (PHP-FPM worker cap, OPcache file budget, the FastCGI guest cache
# for the new root, the managed wp-cron / XenForo job entries); running the
# same pass --optimize runs keeps a domain install identical to "install,
# then --optimize".  SETUP_DOMAIN_OPTIMIZE=0 skips it for a caller that
# deploys the application files later and tunes afterwards.
#
# It runs here in the main shell with a plain call, like --optimize itself:
# inside create_domains (run_service's subshell) a web tier paused for a
# MariaDB restart was invisible to on_exit, and `run_optimize || warn`
# suspended set -e for every tuner.  When this same run also installed
# services, their explicit sizes are kept (OPT_KEEP_EXPLICIT); a domain-only
# run on an existing host resets the profile as --optimize does.
run_post_domain_optimize() {
  [[ ${SETUP_DOMAIN_OPTIMIZE:-1} != 0 ]] || return 0
  local svc keep=0
  # No OS package upgrade in this pass (1.22.52): an install with --basic
  # upgraded the packages minutes ago, and a --domain- or --centrifugo-only
  # run did not ask for one (dist-upgrade and autoremove --purge on a live
  # host).  Dynamic scope: run_optimize below sees it.
  local OPT_CLOSING_PASS=1
  for svc in basic nginx php mariadb valkey elastic; do
    [[ ${ENABLED[$svc]:-0} -eq 1 ]] && keep=1
  done
  # --centrifugo (1.22.48) ends with the same pass: nginx's connection table
  # and nofile are sized for the member WebSockets there, so one command
  # leaves the host ready (the live test found worker_connections short).
  if [[ ${ENABLED[domain]:-0} -ne 1 && ${SVC_STATUS[centrifugo]:-} == OK ]]; then
    info "Re-tuning installed services for Centrifugo's WebSockets (the --optimize pass)"
    OPTIMIZE=1; OPT_KEEP_EXPLICIT=$keep
    run_optimize
    OPT_KEEP_EXPLICIT=0; OPTIMIZE=0
    return 0
  fi
  if [[ ${SVC_STATUS[domain]:-} != OK ]]; then
    # 1.22.41: say so, or a partial install silently differs from
    # "install, then --optimize".
    [[ ${ENABLED[domain]:-0} -eq 1 ]] \
      && warn "Closing --optimize pass skipped because --domain failed; run setup.sh --optimize after fixing it"
    return 0
  fi
  info "Re-tuning installed services for the new vhost(s) (the --optimize pass)"
  OPTIMIZE=1
  OPT_KEEP_EXPLICIT=$keep
  run_optimize
  OPT_KEEP_EXPLICIT=0
  OPTIMIZE=0
}

main() {
  normalize_cli_args "$@"
  set -- "${NORMALIZED_ARGS[@]}"

  # Mirror every run (including --help, --dry-run and failures) to a full log
  # in the invocation directory before anything can fail or print output.
  start_run_log "$@"
  trap on_exit EXIT
  # A Ctrl-C or service-manager stop must unwind through on_exit so the run
  # log is closed and the optimize report is written.  Without these traps a
  # signal can leave the terminal/log in an inconsistent state.
  trap 'exit 130' INT
  trap 'exit 143' TERM
  # A dropped SSH session sends HUP; a closed stdout sends PIPE.
  trap 'exit 129' HUP
  trap 'exit 141' PIPE
  [[ -z ${SETUP_TUNING_REFUSED:-} ]] \
    || warn "/etc/default/setup-tuning: not read (a value with an unquoted \$, a backtick or \$'...'): ${SETUP_TUNING_REFUSED}; fix the line, or delete it and re-run with the SETUP_ option"

  # --help/--version are safe without root.
  local a
  for a in "$@"; do
    case "$a" in
      --help|-h) usage; exit 0 ;;
      --version) printf '%s %s\n' "$SCRIPT_NAME" "$SCRIPT_VERSION"; exit 0 ;;
    esac
  done

  # Parse and validate before the root/OS checks so --dry-run works for a
  # normal user and invalid arguments get an accurate error message.
  parse_args "$@"
  validate_all
  log_selection

  if (( DRY_RUN )); then
    if (( DIAGNOSTICS )); then
      printf 'DRY RUN - would write diagnostics to %s\n' "${SCRIPT_DIR}/diagnostics.log"
      exit 0
    fi
    if (( RESTART_ALL )); then
      restart_all_plan
      exit 0
    fi
    if (( OPTIMIZE )); then
      # The planner sizes from root-only probes (MariaDB over its unix_socket
      # account, du on /var/lib/mysql, valkey-cli on the 0770 socket, the
      # live max_connections).  Unprivileged they fail silently and the
      # preview falls back to empty-data floors, so say so up front.
      if (( ${EUID:-$(id -u)} != 0 )); then
        printf '%sNote:%s not running as root: live MariaDB/Valkey/Elasticsearch measurements are unavailable, so the sizes below use defaults and can differ from the real run (use sudo for an exact preview).\n' "$C_BOLD" "$C_RESET"
      fi
      optimize_plan
      exit 0
    fi
    if [[ -n ${UPGRADE_PHP:-} ]]; then
      php_upgrade_plan
      exit 0
    fi
    print_plan
    exit 0
  fi

  [[ ${EUID} -eq 0 ]] || die "This script must be run as root (use: sudo bash ${SCRIPT_NAME} ...)"

  if (( DIAGNOSTICS )); then
    run_diagnostics
    exit 0
  fi

  (( ${LOCK_HELD:-0} )) || acquire_run_lock

  [[ -r /etc/os-release ]] || die "Cannot read /etc/os-release"
  # shellcheck disable=SC1091
  . /etc/os-release
  [[ ${ID:-} == ubuntu ]] || die "This script only supports Ubuntu (found: ${ID:-unknown})"
  # --purge undoes what an earlier run did, so it runs wherever --optimize
  # does: before 1.22.4 a 24.04 host that --optimize had migrated could not
  # be purged at all (found on the EPYC 24.04 replica).
  if (( OPTIMIZE || RESTART_ALL || PURGE )) || [[ -n ${UPGRADE_PHP:-} ]]; then
    if ! optimize_os_supported "${VERSION_ID:-}"; then
      die "--optimize/--restart-all/--upgrade-php/--purge supports Ubuntu 22.04, 24.04 or 26.04 (found ${VERSION_ID:-unknown})"
    fi
  elif (( ${ENABLED[centrifugo]:-0} && ${#ENABLED[@]} == 1 && ${#DOMAINS[@]} == 0 )); then
    # --centrifugo alone attaches to an installed host, wherever --optimize
    # runs; a fresh install with it still needs 26.04 (below).
    optimize_os_supported "${VERSION_ID:-}" \
      || die "--centrifugo supports Ubuntu 22.04, 24.04 or 26.04 (found ${VERSION_ID:-unknown})"
  elif (( ${VERSION_ID%%.*} < 26 )); then
    die "This script requires Ubuntu 26.04 or newer (found ${VERSION_ID})"
  fi

  # Size every service against one shared RAM budget on a fresh install, just
  # as --optimize does on an existing host.  --upgrade-php plans from the live
  # PHP worker measurement instead (the upgrade driver calls the planner).
  if (( ! OPTIMIZE && ! PURGE && ! RESTART_ALL )) && [[ -z ${UPGRADE_PHP:-} ]]; then
    # The same starting profile as --optimize (tuning pins ignored).
    tuning_env_reset
    record_explicit_options
    plan_install_budget
  fi

  if [[ -n ${UPGRADE_PHP:-} ]]; then
    printf '%s%sUbuntu %s PHP upgrade%s\n' "$C_BOLD" "$C_BLUE" "${VERSION_ID}" "$C_RESET"
    php_upgrade_run "$UPGRADE_PHP"
    exit 0
  fi

  if (( RESTART_ALL )); then
    printf '%s%sUbuntu %s service restart%s\n' "$C_BOLD" "$C_BLUE" "${VERSION_ID}" "$C_RESET"
    # Plain calls: `if ! run_x` would suspend set -e and the ERR trap for the
    # whole run, so a failed write inside a tuner was skipped silently while
    # the same functions abort a --basic install.  A handled failure returns
    # through handled_return and exits with that status here.
    run_restart_all
    exit 0
  fi

  if (( OPTIMIZE )); then
    printf '%s%sUbuntu %s optimization (nginx sync + hardware profile)%s\n' "$C_BOLD" "$C_BLUE" "${VERSION_ID}" "$C_RESET"
    run_optimize
    exit 0
  fi

  if [[ ${PURGE} -eq 1 ]]; then
    run_purge
    exit 0
  fi

  if [[ ${ENABLED[basic]:-0} -eq 1 ]]; then
    info "Auto-detected server type: $(host_server_type)"
    printf '%s%sUbuntu %s server setup%s\n' "$C_BOLD" "$C_BLUE" "${VERSION_ID}" "$C_RESET"
    printf 'Host: %s  Server type: %s  Timezone: %s  Swap: auto (half of RAM, 1-8 GB)\n' \
      "${OPT[basic.host]:-auto}" "$(host_server_type)" \
      "${OPT[basic.time]:-Asia/Manila}"
  elif [[ ${#DOMAINS[@]} -eq 0 && ${ENABLED[centrifugo]:-0} -eq 1 ]]; then
    printf '%s%sUbuntu %s Centrifugo setup%s\n' "$C_BOLD" "$C_BLUE" "${VERSION_ID}" "$C_RESET"
  else
    printf '%s%sUbuntu %s domain setup%s\n' "$C_BOLD" "$C_BLUE" "${VERSION_ID}" "$C_RESET"
  fi
  if [[ ${#DOMAINS[@]} -gt 0 ]]; then
    printf 'Domains: %s\n' "${DOMAINS[*]}"
  fi

  if [[ ${ENABLED[basic]:-0} -eq 1 ]];   then run_service basic   install_basic; fi

  # Add all selected third-party repositories first, then update APT once.
  # Service installers only install packages; this avoids one apt-get update
  # (and its lock/retry overhead) per service.  nginx and PHP are compiled
  # from source since 1.22 and need no third-party repository (the LLVM
  # source is the build tools' own business).
  local need_repos=0 item
  (( ${ENABLED[elastic]:-0} )) && need_repos=1
  for item in "${OTHERS[@]}"; do
    [[ $item == nodejs ]] && need_repos=1
  done
  if (( need_repos )); then
    prepare_repositories
  fi

  # The external repository now owns nginx config only. PHP-FPM templates are
  # local to this repository (configs/php), so a PHP-only install needs no
  # network fetch.
  if [[ ${ENABLED[nginx]:-0} -eq 1 ]]; then
    fetch_server_configs || die "Could not prepare the nginx configuration repository"
  fi

  local s
  for s in "${INSTALL_ORDER[@]}"; do
    [[ ${ENABLED[$s]:-0} -eq 1 ]] || continue
    case $s in
      nginx)   run_service nginx   install_nginx ;;
      php)     run_service php     install_php ;;
      mariadb) run_service mariadb install_mariadb ;;
      valkey)  run_service valkey  install_valkey ;;
      elastic) run_service elastic install_elastic ;;
    esac
  done
  if [[ ${ENABLED[others]:-0} -eq 1 ]];  then run_service others  install_others; fi
  if [[ ${ENABLED[domain]:-0} -eq 1 ]];  then run_service domain  create_domains; fi
  # After --domain: the origins and the nginx wiring come from the XenForo
  # vhosts, which that step may have just created.
  if [[ ${ENABLED[centrifugo]:-0} -eq 1 ]]; then run_service centrifugo install_centrifugo; fi

  # Run the security pass last: PHP/MariaDB must exist before wp-config.php
  # and the database grants can be inspected.  --basic installs the OS
  # security packages and hardens any WordPress tree already present;
  # --domain applies the safe subset without installing anything.
  local wfail_before
  wfail_before=$(write_fail_count)
  if [[ ${ENABLED[basic]:-0} -eq 1 ]]; then
    harden_system 1 || post_failed hardening "Security hardening reported an issue (see the run log)"
    harden_wordpress || post_failed wordpress "WordPress hardening reported an issue (see the run log)"
    tune_xenforo_gzip || post_failed xf-gzip "XenForo gzip handover reported an issue (see the run log)"
  elif [[ ${ENABLED[domain]:-0} -eq 1 ]]; then
    harden_system 0 || post_failed hardening "Security hardening reported an issue (see the run log)"
    harden_wordpress || post_failed wordpress "WordPress hardening reported an issue (see the run log)"
    tune_xenforo_gzip || post_failed xf-gzip "XenForo gzip handover reported an issue (see the run log)"
  fi
  # The managed crontab depends on what the security pass found (the wp-cron
  # entry is added only once DISABLE_WP_CRON exists), so regenerate it after
  # hardening, in the same order --optimize uses.  write_cron is idempotent
  # and runs after every install, so a later --nginx or --mariadb-only run
  # gets its entries (cloudflare sync, backups, checks) at once instead of at
  # the next --optimize.
  local svc_any=0 svc
  for svc in basic nginx php mariadb valkey centrifugo elastic others domain; do
    [[ ${ENABLED[$svc]:-0} -eq 1 ]] && svc_any=1
  done
  if (( svc_any )); then
    # Without cron there is no crontab to write (as in optimize_cron).
    if ! write_cron; then
      if command -v crontab >/dev/null 2>&1; then
        post_failed crontab "Could not refresh the managed crontab"
      else
        warn "The managed crontab was not written: crontab is not installed"
      fi
    fi
    # The units this run installed get the service watchdog (lib/watchdog.sh).
    watchdog_ensure info || post_failed watchdog "Could not install the service watchdog"
  fi
  # A step can return 0 although a write failed (write_failed).
  if (( $(write_fail_count) > wfail_before )); then
    post_failed writes "Files not written after the installs: $(tail -n "+$(( wfail_before + 1 ))" "$WRITE_FAIL_LOG" 2>/dev/null | paste -sd' ' -)"
  fi

  local summary_ok=1
  print_summary || summary_ok=0
  # After the summary: a failed tuner exits through on_exit (report written,
  # paused web tier resumed) exactly as a standalone --optimize would.
  run_post_domain_optimize
  if (( summary_ok )); then
    printf '\n%sAll installations completed successfully.%s\n' "$C_GREEN" "$C_RESET"
    exit 0
  else
    printf '\n%sOne or more installations failed. See the log above.%s\n' "$C_RED" "$C_RESET" >&2
    exit 1
  fi
}

