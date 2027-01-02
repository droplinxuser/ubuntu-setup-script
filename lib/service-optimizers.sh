# shellcheck shell=bash
# Sourced by setup.sh (not executed directly).
# ---------------------------------------------------------------------------
# Service optimizers shared by --optimize, --upgrade-php and --restart-all.
#
# This module owns the per-service tune/verify/profile code.  It used to live
# at the end of security.sh, which mixed two unrelated responsibilities: the
# WordPress/system hardening pass and the stack optimizers.  Every function
# here is called through lib/optimize.sh (run_optimize) or lib/php-upgrade.sh
# (php_upgrade_optimize), never by the installer directly; the installer and
# --optimize share the lower-level writers in lib/web.sh and lib/services.sh.
#
# shellcheck disable=SC2034
# ---------------------------------------------------------------------------

# The nginx fd limit and UMask live in our nginx.service (lib/nginx-build.sh
# writes LimitNOFILE=524288 and UMask=0027); --optimize writes no nginx
# limits drop-in and no /etc/default/nginx.

# ---------------------------------------------------------------------------
# Shared post-nginx PHP refresh
# ---------------------------------------------------------------------------
# The managed PHP ini carries [PATH=] sections derived from the nginx tree the
# PHP pass saw (the guest-cache encoding token and the WordPress/Chevereto
# document roots).  optimize_nginx / nginx_apply_profile have just synced that
# tree from the repository, so the ini must be rewritten afterwards or the next
# run rewrites sections computed from a tree one version behind (and a newly
# deployed root never gets its section).  Shared by --optimize and
# --upgrade-php: the two copies had already drifted (the upgrade path did not
# mark the cache cutover).
#   $1 reporter function for normal lines (opt_report or info)
#   $2 line prefix ("- " for the Markdown report, "" for the console)
# Returns non-zero when a write or a reload failed; sets OPT_CUTOVER=1 when a
# pool was reloaded.
#
# php_fpm_reload_verified X.Y: reload, then confirm the master survived the
# SIGUSR2 re-exec for ~3 s.  A configuration php-fpm rejects only while it
# starts (1.22.3: PHP 8.6's tracing JIT on a 61 MB buffer) let `systemctl
# reload` return success, was reported "Reload: OK", and left the unit
# failed a moment later: PHP stayed down until someone noticed.
php_fpm_reload_verified() { # X.Y
  local v=$1 i
  systemctl reload "php${v}-fpm" 2>/dev/null || return 1
  for i in 1 2 3 4 5 6; do
    sleep 0.5
    systemctl is-active --quiet "php${v}-fpm" 2>/dev/null || return 1
  done
  return 0
}
# php_queue_live PATH: the accept queue's current limit (ss Send-Q), empty
# when nothing listens there.
# awk reads to the end: leaving early killed ss with SIGPIPE about one time in
# four, and pipefail made that a failure of the whole run (1.22.89).
php_queue_live() {
  ss -xlH 2>/dev/null | awk -v p="$1" '$5 == p && !n++ { print $4 }'
}
# php_queue_resize PID PATH N: listen() again with N on the Unix socket PATH
# that process PID has open (pidfd_getfd, Linux 5.6+; the syscall numbers are
# the same on x86-64 and arm64).  Linux then only changes the queue's limit:
# no connection is dropped and nothing restarts.
php_queue_resize() {
  perl -e '
    use strict; my ($pid, $path, $n) = @ARGV; my (%ino, $done);
    open my $u, "<", "/proc/net/unix" or die "/proc/net/unix: $!\n";
    while (<$u>) { my @f = split; $ino{$f[6]} = 1 if @f > 7 && $f[7] eq $path && hex($f[3]) & 0x10000 }
    for my $l (glob "/proc/$pid/fd/*") {
      my $t = readlink $l // next;
      next unless $t =~ /^socket:\[(\d+)\]$/ && $ino{$1};
      my ($fd) = $l =~ /(\d+)$/;
      my $p = syscall(434, $pid + 0, 0); die "pidfd_open: $!\n" if $p < 0;
      my $d = syscall(438, $p, $fd + 0, 0); die "pidfd_getfd: $!\n" if $d < 0;
      open my $s, "+<&=", $d or die "fd: $!\n";
      listen($s, $n) or die "listen: $!\n"; $done = 1;
    }
    exit($done ? 0 : 1)' -- "$1" "$2" "$3" 2>/dev/null
}
# php_fpm_queue_apply X.Y (1.22.78): a reload hands the open socket to the new
# master, which never calls listen() again, so a changed listen.backlog
# stayed at the old value until PHP-FPM was restarted.  Runs on every
# --optimize: the pool file can be right while the socket is not.
php_fpm_queue_apply() {
  local v=$1 pool="/etc/php/${1}/fpm/pool.d/www.conf" path want live pid
  path=$(ini_get "$pool" listen); want=$(ini_get "$pool" listen.backlog)
  [[ $path == /* && $want =~ ^[1-9][0-9]*$ ]] || return 0
  live=$(php_queue_live "$path")
  [[ -n $live && $live != "$want" ]] || return 0
  pid=$(systemctl show -p MainPID --value "php${v}-fpm" 2>/dev/null || true)
  if [[ $pid =~ ^[1-9][0-9]*$ ]] && php_queue_resize "$pid" "$path" "$want" \
     && [[ $(php_queue_live "$path") == "$want" ]]; then
    opt_report "- Queue: ${path} holds ${want} waiting requests now (was ${live}; changed on the open socket, no restart)"
  else
    opt_report "- Note: the PHP queue stays at ${live} until the next restart of php${v}-fpm (listen.backlog=${want})"
  fi
  return 0
}
# After a restored configuration: a pool a failed reload took down is started
# again from what is on disk now (tested first).
php_fpm_ensure_running() { # X.Y
  local v=$1
  systemctl is-active --quiet "php${v}-fpm" 2>/dev/null && return 0
  if php_fpm_test "$v" >/dev/null 2>&1 && systemctl restart "php${v}-fpm" 2>/dev/null \
     && systemctl is-active --quiet "php${v}-fpm" 2>/dev/null; then
    opt_report "- PHP ${v}: started again on the restored configuration"
    return 0
  fi
  warn "PHP ${v}: not running after the rollback; check /usr/local/sbin/php-fpm${v} -t and 'systemctl status php${v}-fpm'"
  opt_report "- **FAILED** PHP ${v}: not running after the rollback"
  return 1
}

php_refresh_after_nginx() {
  local reporter=${1:-opt_report} prefix=${2:-- }
  [[ ${OPT_PHP_OK:-0} -eq 1 ]] || return 0
  local v dirty=0 rc=0 snap
  while IFS= read -r v; do
    # tune_php_fpm_version writes the pool and ini before php-fpm -t; a
    # rejected pair left on disk fails the next restart.  Snapshot the tree
    # as the first PHP pass left it (not the pre-run opt_backup copy, which
    # would also undo that pass, its socket listener included) and restore
    # it on failure.  Quiet: a clean refresh must add no report line.
    snap=""
    if [[ -d /etc/php/${v} ]]; then
      snap=$(tmp_dir 2>/dev/null || true)
      if [[ -n $snap ]] && ! cp -a "/etc/php/${v}/." "${snap}/" 2>/dev/null; then
        snap=""
      fi
    fi
    tune_reset_changes
    if tune_php_fpm_version "$v"; then
      # A clean pass only repeats the informational tune_summary lines
      # (max_children ...) already in the PHP section; printing them here put
      # a PHP line under whichever section ran last (Elasticsearch).
      (( TUNE_DIRTY )) || continue
      dirty=1
      [[ $reporter == opt_report ]] && opt_report "## PHP ${v} (post-nginx refresh)"
      for change in "${TUNE_CHANGES[@]}"; do
        "$reporter" "${prefix}${change} (post-nginx refresh)"
      done
    else
      if [[ -n $snap ]] && restore_tree "$snap" "/etc/php/${v}"; then
        warn "PHP ${v}: post-nginx ini refresh failed; restored the configuration the PHP pass wrote"
        opt_report "- **FAILED** PHP ${v}: post-nginx ini refresh; rolled back to the PHP pass result"
        php_fpm_ensure_running "$v"
      else
        # /usr/local/sbin/php-fpmX.Y is the build's wrapper: it passes the
        # same -y, -c and PHP_INI_SCAN_DIR as the unit (php_fpm_test).
        warn "PHP ${v}: post-nginx ini refresh failed and could not be rolled back; check /usr/local/sbin/php-fpm${v} -t before the next restart"
        opt_report "- **FAILED** PHP ${v}: post-nginx ini refresh (no rollback; check \`/usr/local/sbin/php-fpm${v} -t\`)"
      fi
      rc=1
    fi
  done < <(php_fpm_versions)
  (( dirty )) || return "$rc"
  while IFS= read -r v; do
    systemctl is-active --quiet "php${v}-fpm" 2>/dev/null || continue
    if php_fpm_reload_verified "$v"; then
      "$reporter" "${prefix}PHP ${v}: reloaded after the post-nginx ini refresh"
      OPT_CUTOVER=1
    else
      warn "PHP ${v}: reload after the post-nginx ini refresh failed"
      opt_report "- **FAILED** PHP ${v}: reload after the post-nginx ini refresh"
      php_fpm_ensure_running "$v"
      rc=1
    fi
  done < <(php_fpm_versions)
  return "$rc"
}

optimize_nginx() {
  local active=0 change version rc=0
  local nginx_bin
  nginx_bin=$(opt_nginx_bin)
  systemctl is-active --quiet nginx 2>/dev/null && active=1
  version=$("$nginx_bin" -v 2>&1 | head -n1 || true)
  opt_report "## nginx"
  opt_report "- Version: \`${version:-unknown}\`; active: ${active}"
  # The tree is all the sync and the tuner write; the unit's limits are in
  # our nginx.service.
  opt_backup /etc/nginx nginx
  tune_reset_changes

  # Keep /etc/nginx byte-for-byte aligned with the canonical repository before
  # applying the hardware-aware profile.  The repository deployer owns the
  # tree layout and validates it; the reload happens once below, after the
  # tuning, and only when the tree actually changed.
  local digest_before digest_after
  digest_before=$(config_tree_digest /etc/nginx)
  NGINX_SYNC_RELOAD=0
  if sync_nginx_repo_configs; then
    NGINX_SYNC_RELOAD=1
    opt_report "- Repository: synchronized from ${CONFIG_REPO_URL} (${CONFIG_REPO_REF})"
  else
    NGINX_SYNC_RELOAD=1
    rc=1
    opt_report "- **FAILED** nginx repository synchronization; restored the existing /etc/nginx tree"
    nginx_restore_live
  fi
  # Same profile as the installer (nginx_apply_profile): guest caches,
  # the tuner and Brotli (a static module of our build, so
  # only directives are written, never load_module; gzip stays the fallback).
  if ! nginx_apply_profile /etc/nginx; then
    nginx_restore_live
    opt_report "- **FAILED** tuning returned an error; configuration rolled back"
    return 1
  fi
  opt_report "- ${NGINX_COMPRESSION_SUMMARY}"
  # Cloudflare-proxied vhosts move off certbot certificates before the tree
  # digest and the nginx -t below, so a broken rewrite is rolled back with
  # the rest of the tune (cloudflare_tls_finish checks them after the reload).
  # Same condition as the finish step: a rewrite never goes live unchecked.
  if (( rc == 0 && active )); then
    cloudflare_tls_migrate /etc/nginx 0 || true
  fi
  # The sync restores every repository file before the tuner re-applies the
  # same values, so TUNE_DIRTY is set on every run; compare the tree instead
  # so an already-optimized host is not reloaded.
  digest_after=$(config_tree_digest /etc/nginx)
  if [[ $digest_before == "$digest_after" ]]; then
    TUNE_DIRTY=0
  else
    TUNE_DIRTY=1
  fi
  # A --domain run that died left a vhost nginx never loaded (create_domains).
  local pending_file="${STATE_DIR}/nginx-reload-pending"
  if (( active )) && [[ -e $pending_file ]]; then
    TUNE_DIRTY=1
    opt_report "- An earlier --domain run stopped before nginx loaded its vhost; reloading nginx"
  fi
  local nginx_test_log
  nginx_test_log=$(tmp_file)
  if ! "$nginx_bin" -t >"$nginx_test_log" 2>&1; then
    opt_report "- **FAILED** \`nginx -t\`:"
    while IFS= read -r change; do opt_report "  \`${change}\`"; done < "$nginx_test_log"
    nginx_restore_live
    return 1
  fi
  for change in "${TUNE_CHANGES[@]}"; do opt_report "- ${change}"; done
  for change in "${TUNE_MISSES[@]}"; do opt_report "- Not applied: ${change}"; done
  local -a inert=()
  mapfile -t inert < <(nginx_inert_cache_files /etc/nginx)
  if (( ${#inert[@]} > 0 )); then
    local inert_file
    opt_report "- Warning: ${#inert[@]} cache/limit file(s) under http.d are not included by nginx.conf:"
    for inert_file in "${inert[@]}"; do opt_report "  \`${inert_file}\`"; done
    opt_report "  They are not loaded (nginx.conf includes only *.conf).  Rename one to .conf only if no loaded file defines its zones or maps already (otherwise nginx -t fails on a duplicate); remove it if it is obsolete."
  fi
  if (( active )); then
    if (( TUNE_DIRTY == 0 )); then
      opt_report "- Restart: skipped (configuration already optimized)"
    elif systemctl reload nginx 2>/dev/null && systemctl is-active --quiet nginx; then
      OPT_CUTOVER=1
      rm -f -- "$pending_file" || true
      opt_report "- Reload: **OK** (graceful; in-flight requests keep running)"
    elif systemctl restart nginx 2>/dev/null && systemctl is-active --quiet nginx; then
      OPT_CUTOVER=1
      rm -f -- "$pending_file" || true
      opt_report "- Reload failed; Restart: **OK**"
    else
      opt_report "- Reload/Restart: **FAILED**; rolling back"
      nginx_restore_live
      return 1
    fi
  else
    opt_report "- Restart: skipped (service was not active)"
  fi
  # Through-Cloudflare check of the migrated vhosts, then certbot retirement.
  # Both need the reloaded, running nginx; a stopped one keeps certbot.
  if (( rc == 0 && active )); then
    cloudflare_tls_finish 0 || true
  fi
  # The compiled nginx (lib/nginx-build.sh): rebuild when `check` finds the
  # build stale (new mainline or library, CPU, recipe), swap it in with an
  # in-place upgrade, start nginx if it is down, then BOLT from live traffic.
  # It runs after the tune so the build's live-config test sees the tuned
  # tree.  A failed build keeps the running binary serving and marks the run.
  if (( rc == 0 )) && ! nginx_build_ensure full optimize opt_report_live; then
    rc=1
  fi
  # 1.22.45: the build carries the neutral error page; comment out the
  # vhosts' cosmetic error_page lines that would hide it (self-testing).
  if (( rc == 0 )); then
    nginx_error_page_takeover opt_report_live /etc/nginx || true
  fi
  # The optional Anubis challenge (lib/anubis.sh): after the build, so a host
  # on recipe 8 has auth_request before the gate's includes are tested.  A
  # failure leaves the gate off and nginx serving, and is reported.
  if (( rc == 0 )) && ! anubis_apply opt_report_live; then
    rc=1
  fi
  return "$rc"
}

# Roll /etc/nginx back to the --optimize snapshot and put the restored
# configuration live again.
nginx_restore_live() {
  opt_restore /etc/nginx nginx || true
  if "$(opt_nginx_bin)" -t >/dev/null 2>&1; then
    systemctl reload nginx 2>/dev/null || systemctl restart nginx 2>/dev/null || true
  fi
  return 0
}

# True when active PHP vhosts use the shared local_php upstream, so the
# temporary socket-primary/TCP-backup cutover is safe.  A direct fastcgi_pass
# or fastcgi_next_upstream off cannot fall back to the TCP listener.
nginx_uses_local_php_upstream() {
  local target=${1:-/etc/nginx}
  grep -rqE '^[[:space:]]*fastcgi_pass[[:space:]]+local_php;' \
    "$target/nginx.conf" "$target"/conf.d "$target"/h5bp 2>/dev/null || return 1
  if grep -rqE '^[[:space:]]*fastcgi_pass[[:space:]]+(127\.0\.0\.1|localhost):[0-9]+;' \
       "$target/nginx.conf" "$target"/conf.d "$target"/h5bp 2>/dev/null; then
    return 1
  fi
  if grep -rqE '^[[:space:]]*fastcgi_next_upstream[[:space:]]+off;' \
       "$target" 2>/dev/null; then
    return 1
  fi
  return 0
}

# Move the primary PHP-FPM pool from a loopback TCP listener to the shared
# Unix socket without dropping requests.  A temporary bridge pool cannot be
# used: PHP-FPM's SIGUSR2 reload applies changes to existing pools but does
# not start a newly added pool (verified on PHP 8.3), so the bridge never
# listened.  Instead nginx gets the socket as primary and the TCP listener as
# backup, the existing pool is switched and reloaded, and the backup is
# retired once the socket is live.  A request that lands exactly while the
# old TCP listener closes and the socket opens can fail over to the backup;
# if both are unavailable for a moment nginx returns 502.  Cache objects
# written in that window are reported, never deleted.  On failure both files
# are restored and the services reload the original configuration.
MIGRATE_REASON=""

migrate_php_pool_to_socket() {
  local ver=$1 tcp=$2
  local pool="/etc/php/${ver}/fpm/pool.d/www.conf"
  local nginx_conf=/etc/nginx/nginx.conf
  local socket=/run/php/php-fpm.sock
  local bakdir bak="${OPT_BACKUP_DIR:-}/php-socket"
  local tcp_re port i ok=0 nginx_bin
  nginx_bin=$(opt_nginx_bin)
  MIGRATE_REASON=""
  if [[ -z ${OPT_BACKUP_DIR:-} ]]; then
    bakdir=$(tmp_dir setup-php-socket.XXXXXX) || { MIGRATE_REASON="could not create a backup directory"; return 1; }
    bak="${bakdir}/php-socket"
  fi

  [[ -f $pool && -f $nginx_conf ]] || { MIGRATE_REASON="pool or nginx.conf is missing"; return 1; }
  systemctl is-active --quiet nginx || { MIGRATE_REASON="nginx is not active"; return 1; }
  # Every config test below is php_fpm_test (the unit's -y, -c and
  # PHP_INI_SCAN_DIR, R2.8); a bare `php-fpm -t` read the CLI scan dir.
  if ! php_fpm_is_ours "$ver"; then
    MIGRATE_REASON="PHP ${ver} is not the compiled build"
    return 1
  fi
  nginx_uses_local_php_upstream /etc/nginx \
    || { MIGRATE_REASON="vhosts use a direct fastcgi_pass or fastcgi_next_upstream off"; return 1; }
  tcp_re=${tcp//./\\.}
  port=${tcp##*:}
  grep -qE "^[[:space:]]*server[[:space:]]+${tcp_re};" "$nginx_conf" \
    || { MIGRATE_REASON="upstream does not contain ${tcp}"; return 1; }

  if ss -lx 2>/dev/null | grep -qF "$socket"; then
    MIGRATE_REASON="${socket} is already owned by another pool"
    return 1
  fi

  mkdir -p "$bak"
  cp -a "$pool" "$bak/www.conf"
  cp -a "$nginx_conf" "$bak/nginx.conf"

  # 1. nginx: socket primary, current TCP listener as backup.  nginx -t
  #    accepts a unix: server whose socket does not exist yet; the connect
  #    fails fast and the backup serves traffic until PHP creates the socket.
  #    max_fails=0 would disable failure accounting and keep the backup
  #    unused, so use a short fail_timeout that retries the socket quickly.
  sed_in_place -E \
    "s|^([[:space:]]*)server[[:space:]]+${tcp_re};|\1server unix:${socket} max_fails=1 fail_timeout=2s;\n\1server ${tcp} backup;|" \
    "$nginx_conf"
  if ! grep -qF "server unix:${socket} max_fails=1 fail_timeout=2s;" "$nginx_conf" \
     || ! "$nginx_bin" -t >/dev/null 2>&1 \
     || ! systemctl reload nginx 2>/dev/null; then
    cp -a "$bak/nginx.conf" "$nginx_conf"
    "$nginx_bin" -t >/dev/null 2>&1 && systemctl reload nginx 2>/dev/null || true
    MIGRATE_REASON="nginx rejected the socket+backup upstream"
    return 1
  fi
  cp -a "$nginx_conf" "$bak/nginx-backup.conf"

  # 2. Move the existing pool to the socket.  The reload is graceful: old
  #    workers finish in-flight TCP requests while the master opens the socket.
  php_pool_set_listener "$pool" "$ver" "$socket"
  if ! php_fpm_test "$ver" >/dev/null 2>&1; then
    cp -a "$bak/www.conf" "$pool"
    cp -a "$bak/nginx.conf" "$nginx_conf"
    "$nginx_bin" -t >/dev/null 2>&1 && systemctl reload nginx 2>/dev/null || true
    MIGRATE_REASON="PHP rejected the socket pool"
    return 1
  fi
  # Try the graceful reload first.  If it fails, a restart is still required:
  # the migration is mandatory, not an optional optimization.
  if ! systemctl reload "php${ver}-fpm" 2>/dev/null; then
    opt_report "- PHP-FPM reload failed; restarting to apply the socket listener"
    if ! systemctl restart "php${ver}-fpm" 2>/dev/null; then
      cp -a "$bak/www.conf" "$pool"
      cp -a "$bak/nginx.conf" "$nginx_conf"
      php_fpm_test "$ver" >/dev/null 2>&1 && systemctl restart "php${ver}-fpm" 2>/dev/null || true
      "$nginx_bin" -t >/dev/null 2>&1 && systemctl reload nginx 2>/dev/null || true
      MIGRATE_REASON="PHP-FPM reload and restart failed"
      return 1
    fi
  fi
  # Give the master a short window to open the socket.  Some builds do not
  # apply a listener change on SIGUSR2 at all (PHP 8.5 closed the old TCP
  # listener without opening the socket); for those, restart PHP-FPM now.
  for i in {1..15}; do
    if systemctl is-active --quiet "php${ver}-fpm" \
       && ss -lx 2>/dev/null | grep -qF "$socket"; then
      ok=1
      break
    fi
    sleep 0.2
  done
  if (( ok == 0 )); then
    opt_report "- PHP-FPM did not apply the socket on reload; restarting to complete the migration"
    if systemctl restart "php${ver}-fpm" 2>/dev/null; then
      for i in {1..50}; do
        if systemctl is-active --quiet "php${ver}-fpm" \
           && ss -lx 2>/dev/null | grep -qF "$socket"; then
          ok=1
          break
        fi
        sleep 0.2
      done
    fi
    if (( ok == 0 )); then
      cp -a "$bak/www.conf" "$pool"
      cp -a "$bak/nginx.conf" "$nginx_conf"
      php_fpm_test "$ver" >/dev/null 2>&1 && systemctl restart "php${ver}-fpm" 2>/dev/null || true
      "$nginx_bin" -t >/dev/null 2>&1 && systemctl reload nginx 2>/dev/null || true
      MIGRATE_REASON="PHP-FPM did not open ${socket} after reload or restart; restored the TCP listener"
      return 1
    fi
    opt_report "- PHP-FPM restart applied the socket listener"
  fi

  # 3. Drop the TCP backup; the socket is proven live.
  sed_in_place -E "/^[[:space:]]*server[[:space:]]+${tcp_re}[[:space:]]+backup;/d" "$nginx_conf"
  sed_in_place -E "s|server unix:${socket} max_fails=1 fail_timeout=2s;|server unix:${socket};|" "$nginx_conf"
  if ! "$nginx_bin" -t >/dev/null 2>&1 \
     || ! systemctl reload nginx 2>/dev/null; then
    # Keep the working socket+backup config rather than risking the site.
    cp -a "$bak/nginx-backup.conf" "$nginx_conf"
    "$nginx_bin" -t >/dev/null 2>&1 && systemctl reload nginx 2>/dev/null || true
    MIGRATE_REASON="nginx could not drop the TCP backup (socket is live; backup kept)"
    return 1
  fi
  return 0
}
optimize_php_services() {
  local primary ver active listen_path rc=0 build_ver="" build_rc=0
  primary=$(php_primary_version)
  if [[ -z $primary ]]; then
    # No pool we can safely identify: leave nginx's FastCGI upstream alone
    # rather than pointing it at a socket that was never created.
    OPT_PHP_OK=0
    opt_report "- No PHP-FPM pool with a usable www.conf; nginx upstream left unchanged"
    return 0
  fi
  # Only the active version is built, laid out and started (one version
  # owns the shared socket, R61): /etc/php/setup-active, else the primary
  # pool, which php_build_ensure then records as the active version.  The
  # others stay on disk, disabled, for --upgrade-php=X.Y.
  build_ver=$(php_active_version 2>/dev/null || true)
  [[ -n $build_ver ]] || build_ver=$primary
  while IFS= read -r ver; do
    opt_report "## PHP ${ver}"
    # Build first: a stale build (new release, changed extension set, other
    # CPU, recipe) is rebuilt and swapped in, the managed /etc/php/X.Y files
    # are re-laid (www.conf keeps the tuner's pm/listen keys), the unit is
    # started if it is down, and BOLT samples live traffic.  The tune below
    # then applies on top of exactly what serves, and its backup is taken
    # after the layout, so a rollback never pairs the new binary with files
    # an older layout wrote.  A failed build keeps the running one serving:
    # it fails the run (build_rc) but does not stop the tune or the socket
    # handover to nginx below.
    if [[ $ver == "$build_ver" ]] && ! php_build_ensure "$ver" full optimize opt_report_live; then
      build_rc=1
    fi
    active=0
    systemctl is-active --quiet "php${ver}-fpm" 2>/dev/null && active=1
    # Preserve the pool's existing listener.  Migrating a live TCP pool to a
    # Unix socket creates a window where nginx still points at port 9000 and
    # every request returns 502.  Installations still use the socket template.
    listen_path=$(php_pool_listen "$ver")
    opt_report "- Active: ${active}; listen kept: \`${listen_path:-unknown}\`"
    opt_backup "/etc/php/${ver}" "php-${ver}"
    opt_backup "/etc/systemd/system/php${ver}-fpm.service.d" "php-${ver}-systemd"
    tune_reset_changes
    # Replace a stale managed php.ini copy before tuning.  Keep the live
    # timezone; everything else follows configs/php/custom_dan.ini.
    # (The fd/core limits and the graceful stop are part of our unit text,
    # php_build_unit_text; no limits drop-in is written here.)
    sync_php_ini_template "$ver"
    if ! tune_php_fpm_version "$ver"; then
      opt_restore "/etc/php/${ver}" "php-${ver}" || true
      opt_restore "/etc/systemd/system/php${ver}-fpm.service.d" "php-${ver}-systemd" || true
      systemctl daemon-reload || true
      opt_report "- **FAILED** PHP-FPM configuration test; rolled back"
      rc=1
      OPT_PHP_OK=0
      continue
    fi
    local change
    for change in "${TUNE_CHANGES[@]}"; do opt_report "- ${change}"; done
    for change in "${TUNE_MISSES[@]}"; do opt_report "- Not applied: ${change}"; done
    local migrated=0 migration_failed=0
    if (( active )) && [[ $ver == "$primary" ]] \
       && [[ $listen_path =~ ^(127\.0\.0\.1|localhost):[0-9]+$ ]]; then
      if systemctl is-active --quiet nginx \
         && nginx_uses_local_php_upstream /etc/nginx; then
        if migrate_php_pool_to_socket "$ver" "$listen_path"; then
          OPT_PHP_SOCKET=/run/php/php-fpm.sock
          OPT_CUTOVER=1
          migrated=1
          opt_report "- Migrated listener: ${listen_path} -> unix:${OPT_PHP_SOCKET}"
        else
          opt_report "- **FAILED** socket migration; kept ${listen_path} (${MIGRATE_REASON:-no reason recorded})"
          rc=1
          OPT_PHP_OK=0
          migration_failed=1
        fi
      else
        opt_report "- Socket migration skipped: nginx inactive or vhosts use a direct fastcgi_pass/next_upstream off"
      fi
    fi
    if (( active )); then
      if (( migrated || migration_failed )); then
        : # migration already reloaded PHP (success or rollback)
      elif (( TUNE_DIRTY == 0 )); then
        opt_report "- Restart: skipped (configuration already optimized)"
      elif php_fpm_reload_verified "$ver" \
         && { [[ $listen_path != /* ]] || [[ -S $listen_path ]]; }; then
        # SIGUSR2 reloads the pool without closing the listening socket: old
        # workers finish in-flight requests and new workers pick up the tuned
        # values.  This is the difference between a zero-downtime tune and a
        # 1-3 second 502 window on a busy site.
        OPT_CUTOVER=1
        opt_report "- Reload: **OK** (graceful; no request was dropped)"
        if [[ -f "/etc/php/${ver}/fpm/php-fpm.conf" ]] \
           && grep -q 'process_control_timeout' "/etc/php/${ver}/fpm/php-fpm.conf"; then
          opt_report "- Note: master-level process_control_timeout applies on the next full restart"
        fi
      elif systemctl restart "php${ver}-fpm" 2>/dev/null \
         && systemctl is-active --quiet "php${ver}-fpm"; then
        OPT_CUTOVER=1
        # Type=notify only returns once the master is ready.  A pool that
        # already used a Unix socket must have re-created it.
        if [[ $listen_path == /* && ! -S $listen_path ]]; then
          opt_report "- **FAILED** ${listen_path} was not created; rolling back"
          opt_rollback_restart "php${ver}-fpm" "/etc/php/${ver}" "php-${ver}" "php-${ver}-systemd"
          rc=1
          OPT_PHP_OK=0
        else
          opt_report "- Reload failed; Restart: **OK**"
        fi
      else
        opt_report "- Reload/Restart: **FAILED**; rolling back"
        opt_rollback_restart "php${ver}-fpm" "/etc/php/${ver}" "php-${ver}" "php-${ver}-systemd"
        rc=1
        OPT_PHP_OK=0
      fi
    elif systemctl is-failed --quiet "php${ver}-fpm" 2>/dev/null; then
      # A unit that crashed (not one the operator stopped: that is
      # "inactive") is started again once the tuned configuration passes
      # php-fpm -t (1.22.3: a JIT size PHP 8.6 rejects left php8.6-fpm
      # failed, and the --optimize that wrote a good size skipped it).
      if php_fpm_test "$ver" >/dev/null 2>&1 && systemctl restart "php${ver}-fpm" 2>/dev/null \
         && systemctl is-active --quiet "php${ver}-fpm" 2>/dev/null; then
        opt_report "- Start: **OK** (the unit had failed; the tuned configuration passes php-fpm -t)"
        # The build step's "did not start" was this configuration, not the
        # build: with a current build the run is not a failure any more.
        if [[ $ver == "$build_ver" ]] && php_build_current "$ver"; then
          build_rc=0
        fi
      else
        opt_report "- **FAILED** php${ver}-fpm had failed and does not start on the tuned configuration (systemctl status php${ver}-fpm)"
        rc=1
        OPT_PHP_OK=0
      fi
    else
      opt_report "- Restart: skipped (service was not active)"
    fi
    if (( active )); then php_fpm_queue_apply "$ver"; fi
  done < <(php_fpm_versions)

  # Only hand a socket path to nginx when that pool is active and the socket
  # actually exists.  TCP pools deliberately leave OPT_PHP_SOCKET empty.
  if (( rc == 0 )); then
    listen_path=$(php_pool_listen "$primary")
    if [[ $listen_path == /* ]] \
       && systemctl is-active --quiet "php${primary}-fpm" \
       && [[ -S $listen_path ]]; then
      OPT_PHP_SOCKET=$listen_path
    fi
  fi
  (( build_rc )) && rc=1
  return "$rc"
}

mariadb_server_version() {
  local v
  v=$(mariadbd --version 2>/dev/null | awk '{print $3}' || true)
  [[ -n $v ]] || v=$(mariadb --version 2>/dev/null | awk '{print $5}' || true)
  printf '%s' "${v%%-*}"
}

# True when the running MariaDB resizes innodb_log_file_size online (10.9+).
# An unreadable version keeps the old behaviour: try the SET, which is read
# back and falls back to the restart path when refused.
mariadb_redo_resize_online() {
  local v major minor
  v=$(mariadb_server_version)
  [[ $v =~ ^([0-9]+)\.([0-9]+) ]] || return 0
  major=${BASH_REMATCH[1]} minor=${BASH_REMATCH[2]}
  (( major > 10 || (major == 10 && minor >= 9) ))
}

# True when two generated MariaDB configs differ only in the buffer-pool size,
# so the value can be applied online without a restart.
# Keys of the tuning drop-in that a running server accepts through SET
# GLOBAL.  The redo log is resizable online since MariaDB 10.9, and the
# capacity keys (io_capacity, table_open_cache, thread_pool_size,
# max_connections, flush_neighbors) are dynamic in the supported releases;
# each non-pool SET is verified by reading the variable back, so a server that
# refuses one falls back to the restart path.  When only these differ between
# the old and the new file, --optimize applies them online instead of
# restarting a busy database with the web tiers paused.  The query cache
# (1.22.36) is dynamic too: on MariaDB 11.8 started with size=0/type=0,
# SET GLOBAL query_cache_size then query_cache_type = 1 enabled it live
# (the size must come first), so the size precedes the type here.  A query
# cache SET the server refuses is deferred to the next restart, never a
# restart now (mariadb_apply_online_keys).
MARIADB_ONLINE_ORDER=(innodb_buffer_pool_size innodb_log_file_size tmp_table_size
                      max_heap_table_size innodb_io_capacity innodb_io_capacity_max
                      table_open_cache table_definition_cache max_connections
                      thread_pool_size innodb_flush_neighbors
                      query_cache_limit query_cache_size query_cache_type
                      innodb_ft_result_cache_limit)
# One list, two views: the array drives the SET order and the ERE used to
# ignore those keys when deciding whether a restart is needed.  Keeping a
# separate regex string here let the two drift apart.
MARIADB_ONLINE_KEYS=$(IFS='|'; printf '%s' "${MARIADB_ONLINE_ORDER[*]}")
# Keys that only matter at the next start and must not force one now:
# loose-innodb_buffer_pool_size_max is read-only, and the running server
# already has the ceiling it started with.  innodb_open_files follows
# table_open_cache (the profile writes all three from one value) but is
# read-only on the supported releases; without it here every max_connections
# change above 250 forced a full restart with the web tier paused, although
# the two keys it moves with are dynamic.  innodb_log_buffer_size (RAM/256)
# and aria_pagecache_buffer_size (RAM/128) are read-only and follow MemTotal
# without rounding between their clamps, so a kernel update that moved
# MemTotal by a few MB restarted the database (web tier paused) for a 1 MB
# change; the next natural restart applies them.
# innodb_ft_cache_size and innodb_ft_total_cache_size (1.22.50) are
# read-only too and follow the search index size in 8 MB steps: a larger
# full-text cache is worth having, not worth a restart with the web tier
# paused.  innodb_ft_result_cache_limit is dynamic (online list above).
# loose-innodb_log_write_ahead_size (1.22.59) is read-only: a 2.5 % insert
# gain waits for the next natural restart.
MARIADB_DEFERRED_KEYS='loose-innodb_buffer_pool_size_max|innodb_open_files|innodb_log_buffer_size|aria_pagecache_buffer_size|innodb_ft_cache_size|innodb_ft_total_cache_size|loose-innodb_log_write_ahead_size'
# innodb_flush_method = O_DIRECT (MariaDB 10.x) and the four 11.0+ per-file
# knobs at OFF are one setting written two ways: a server moving from 10.x to
# 11.x flips the drop-in between them, and that alone must not restart the
# database.  Any other flush method still differs.
MARIADB_FLUSH_SAME='innodb_flush_method[[:space:]]*=[[:space:]]*O_DIRECT[[:space:]]*$|innodb_(data|log)_file_(buffering|write_through)[[:space:]]*=[[:space:]]*OFF[[:space:]]*$'
cnf_only_pool_changed() {
  local old=$1 new=$2
  [[ -f $old && -f $new ]] || return 1
  diff -q \
    <(grep -vE "^[[:space:]]*(${MARIADB_ONLINE_KEYS}|${MARIADB_DEFERRED_KEYS})[[:space:]]*=" "$old" | grep -vE "^[[:space:]]*(${MARIADB_FLUSH_SAME})" | grep -vE '^# MariaDB (11\.0\+ per-file buffering knobs|10\.x uses the legacy flush method)') \
    <(grep -vE "^[[:space:]]*(${MARIADB_ONLINE_KEYS}|${MARIADB_DEFERRED_KEYS})[[:space:]]*=" "$new" | grep -vE "^[[:space:]]*(${MARIADB_FLUSH_SAME})" | grep -vE '^# MariaDB (11\.0\+ per-file buffering knobs|10\.x uses the legacy flush method)') \
    >/dev/null 2>&1
}

# Value of KEY in a my.cnf-style FILE as bytes (K/M/G suffixes), empty when
# the key is absent.  A 'loose-' prefix on the line matches the bare key.
cnf_key_bytes() {
  local file=$1 key=$2 val num unit
  val=$(sed -nE "s/^[[:space:]]*(loose-)?${key}[[:space:]]*=[[:space:]]*([0-9]+[kKmMgG]?).*/\2/p" "$file" 2>/dev/null | tail -n1)
  [[ -n $val ]] || return 0
  num=${val%%[kKmMgG]*}
  unit=${val#"$num"}
  case ${unit,,} in
    k) printf '%s' $(( num * 1024 )) ;;
    m) printf '%s' $(( num * 1048576 )) ;;
    g) printf '%s' $(( num * 1073741824 )) ;;
    *) printf '%s' "$num" ;;
  esac
}

# A read-back value as a number: an enum variable (query_cache_type) reads
# back as OFF/ON/DEMAND although the drop-in writes 0/1/2, and a SET that
# took must not count as a mismatch (that would restart the server).
mariadb_live_numeric() {
  case ${1^^} in
    OFF) printf '0' ;;
    ON) printf '1' ;;
    DEMAND) printf '2' ;;
    *) printf '%s' "$1" ;;
  esac
}

# Apply the online-capable keys that changed between OLD and NEW with SET
# GLOBAL; the buffer pool first (it bounds tmp_table_size), then the rest.
# Every non-pool key is read back after the SET, and the first rejection or
# mismatch returns 1 so the caller falls back to a restart.  The query cache
# keys are the exception: performance-only (the live enable was verified on
# 10.11.14 and 11.8, but a refusal must still never restart a busy server
# with the web tier paused).  The first one that does not take is reported, the
# rest of the query cache keys are skipped, and the drop-in applies at the
# next restart.
mariadb_apply_online_keys() {
  local old=$1 new=$2 key before after qc_skip=0
  for key in "${MARIADB_ONLINE_ORDER[@]}"; do
    before=$(cnf_key_bytes "$old" "$key")
    after=$(cnf_key_bytes "$new" "$key")
    [[ -n $after && $before != "$after" ]] || continue
    # The caller has already set the pool (and checked what took); a second
    # SET while 10.11/11.4 still resize in the background is rejected and
    # would turn an online resize into a restart.
    [[ $key == innodb_buffer_pool_size ]] && continue
    # The redo log is resizable online from MariaDB 10.9 only.  Ubuntu
    # 22.04's 10.6 refuses the SET, which used to turn every pool re-plan
    # into a restart with the web tier paused; there it waits for the next
    # restart like the deferred keys (1.22.52).
    if [[ $key == innodb_log_file_size ]] && ! mariadb_redo_resize_online; then
      opt_report "- ${key}=${after} applies at the next MariaDB restart (MariaDB $(mariadb_server_version) resizes the redo log only at startup; no restart now)"
      MARIADB_REDO_REPORTED=1
      continue
    fi
    if [[ $key == query_cache_* ]]; then
      (( qc_skip )) && continue
      if ! mariadb_set_global_verified "$key" "$after"; then
        qc_skip=1
        # The server refused the query cache this run: the live check
        # (mariadb_query_cache_live_check) does not SET it a second time.
        MARIADB_QC_ONLINE_TRIED=1
        opt_report "- ${key}=${after} did not take online; the query cache settings apply at the next MariaDB restart (no restart now)"
      fi
      continue
    fi
    mariadb_set_global_verified "$key" "$after" || return 1
  done
  return 0
}

# SET GLOBAL KEY = VALUE and read it back; 1 when the server refuses it or
# reports another value.  (The pool rounds to its chunk granularity, so the
# caller reports it instead of comparing here.)
mariadb_set_global_verified() {
  local key=$1 value=$2 live
  mariadb -e "SET GLOBAL ${key} = ${value}" 2>/dev/null || return 1
  live=$(mariadb -N -B -e "SELECT @@${key}" 2>/dev/null || true)
  live=$(mariadb_live_numeric "$live")
  [[ $live =~ ^[0-9]+$ ]] && (( live == value )) || return 1
  opt_report "- Applied ${key}=${value} online"
}

# True when the live pool (LIVE_MB, read back after an online SET) is more
# than 2% below TARGET_MB, i.e. the server clamped the resize.  The pool
# rounds to its chunk granularity, so a small difference is not a failure,
# and an unreadable value is not treated as one either (the SET succeeded).
mariadb_pool_resize_short() {
  local live_mb=${1:-} target_mb=${2:-}
  [[ $live_mb =~ ^[0-9]+$ && $target_mb =~ ^[0-9]+$ ]] || return 1
  (( live_mb * 100 < target_mb * 98 ))
}

# The drop-in is unchanged, but the running pool may not be what it says (a
# SET GLOBAL by hand, or a run cut off before its own): set it online, both
# ways, never by a restart (1.22.100).  The server rounds the pool to its
# chunks, so 128 MB or 3 % apart counts as equal.
mariadb_pool_live_mb() {
  mariadb -N -B -e 'SELECT @@innodb_buffer_pool_size' 2>/dev/null | awk '{printf "%d", $1 / 1024 / 1024}' || true
}
# An option file read after the drop-in may set another pool size on purpose:
# that one is what every restart gives, so it is reported, never undone.
# Success when there is one.
mariadb_pool_overridden() { # cnf
  local eff
  eff=$(my_print_defaults --mysqld 2>/dev/null | sed -nE 's/^--(loose-)?innodb[_-]buffer[_-]pool[_-]size=//p' | tail -n1 || true)
  if [[ -n $eff && $eff != "$(sed -nE 's/^[[:space:]]*innodb_buffer_pool_size[[:space:]]*=[[:space:]]*([^[:space:]#]+).*/\1/p' "$1" | tail -n1)" ]]; then
    opt_report "- **WARNING**: another MariaDB option file sets innodb_buffer_pool_size=${eff}, over the drop-in $1; the running pool is left alone"
    return 0
  fi
  return 1
}
mariadb_pool_live_check() { # cnf
  local want live slack now
  want=$(cnf_key_bytes "$1" innodb_buffer_pool_size)
  if mariadb_pool_overridden "$1"; then return 0; fi
  live=$(mariadb_pool_live_mb)
  [[ $want =~ ^[0-9]+$ && $live =~ ^[0-9]+$ ]] || return 0
  want=$(( want / 1048576 ))
  slack=$(( want * 3 / 100 )); (( slack >= 128 )) || slack=128
  (( live > want + slack || live + slack < want )) || return 0
  mariadb -e "SET GLOBAL innodb_buffer_pool_size = $(( want * 1048576 ))" 2>/dev/null || true
  now=$(mariadb_pool_live_mb)
  if [[ $now =~ ^[0-9]+$ ]] && (( now <= want + slack && now + slack >= want )); then
    opt_report "- MariaDB: the running buffer pool was ${live}MB, not the ${want}MB of the drop-in; set online (no restart)"
  else
    opt_report "- MariaDB: the running buffer pool is ${now:-$live}MB, the drop-in says ${want}MB; it applies online later or at the next restart (none forced)"
  fi
  return 0
}

# The other online keys against the running server (1.22.106): after a SET
# GLOBAL by hand, or a run cut off before its own SETs, the drop-in said one
# thing, the server did another, and every run read "already optimized".  One
# query; each key that differs is SET like a changed one, never by a restart.
# Left alone: a key whose last value in the option files is not the drop-in's
# (an operator's later file), and one given on the command line or adjusted by
# the server itself to its file limit (origin AUTO).  What a SET does not
# change is recorded ("key want live") and not tried or reported again while
# all three stay the same.  The pool and the query cache have their own checks.
mariadb_online_live_check() { # cnf
  local cnf=$1 state="${STATE_DIR}/mariadb-online-refused"
  local key want live origin raw eff defs rows names="" old="" new="" joined i
  local -a diff=() wants=() shown=()
  [[ -f $cnf ]] || return 0
  for key in "${MARIADB_ONLINE_ORDER[@]}"; do
    [[ $key == innodb_buffer_pool_size || $key == query_cache_* ]] || names+="${names:+,}'${key}'"
  done
  rows=$(mariadb -N -B -e "SELECT LOWER(variable_name), global_value, global_value_origin FROM information_schema.system_variables WHERE variable_name IN (${names})" 2>/dev/null || true)
  [[ -n $rows ]] || return 0
  defs=$(my_print_defaults --mysqld 2>/dev/null || true)
  [[ -n $defs ]] || return 0
  if [[ -f $state ]]; then old=$(cat "$state" 2>/dev/null || true); fi
  for key in "${MARIADB_ONLINE_ORDER[@]}"; do
    [[ $key == innodb_buffer_pool_size || $key == query_cache_* ]] && continue
    live="" origin=""
    read -r live origin < <(awk -v k="$key" '$1 == k { print $2, $3; exit }' <<<"$rows") || true
    live=$(mariadb_live_numeric "$live")
    want=$(cnf_key_bytes "$cnf" "$key")
    [[ $live =~ ^[0-9]+$ && $want =~ ^[0-9]+$ ]] || continue
    (( live == want )) && continue
    [[ $origin == CONFIG || $origin == SQL || $origin == COMPILE-TIME ]] || continue
    # Before 10.9 the redo log waits for a restart (mariadb_deferred_live_check).
    if [[ $key == innodb_log_file_size ]] && ! mariadb_redo_resize_online; then continue; fi
    raw=$(sed -nE "s/^[[:space:]]*${key}[[:space:]]*=[[:space:]]*([^[:space:]#]+).*/\\1/p" "$cnf" | tail -n1)
    eff=$(awk -v k="$key" '{ n = $0; sub(/=.*/, "", n); sub(/^--/, "", n); gsub(/-/, "_", n); sub(/^loose_/, "", n) }
      n == k { v = $0; sub(/^[^=]*=/, "", v) } END { print v }' <<<"$defs")
    [[ $eff == "$raw" ]] || continue
    if grep -qxF -- "$key $want $live" <<<"$old"; then new+="$key $want $live"$'\n'; continue; fi
    diff+=("$key"); wants+=("$want"); shown+=("${key} ${live} -> ${want}")
  done
  if (( ${#diff[@]} )); then
    joined=$(printf '%s; ' "${shown[@]}")
    opt_report "- MariaDB: the running server differed from the drop-in (a SET GLOBAL by hand, or an interrupted run); setting online, no restart: ${joined%; }"
  fi
  for i in "${!diff[@]}"; do
    key=${diff[i]} want=${wants[i]}
    mariadb_set_global_verified "$key" "$want" && continue
    live=$(mariadb_live_numeric "$(mariadb -N -B -e "SELECT @@global.${key}" 2>/dev/null || true)")
    opt_report "- ${key}=${want} did not take online (the server runs ${live:-an unreadable value}); it applies at the next MariaDB restart (none forced)"
    if [[ $live =~ ^[0-9]+$ ]]; then new+="$key $want $live"$'\n'; fi
  done
  new=${new%$'\n'}
  if [[ -z $new ]]; then
    rm -f "$state" 2>/dev/null || true
  elif [[ $new != "$old" ]]; then
    { mkdir -p "$STATE_DIR" && printf '%s\n' "$new" > "$state"; } 2>/dev/null || true
  fi
  return 0
}

# Stop the request-serving tiers before a MariaDB restart, then bring them
# back in dependency order (PHP first, nginx last).  Only services that were
# active are touched; an OS-only or DB-only host is unaffected.
# Stop nginx, then every active PHP-FPM unit; WHY names the reason in the log
# (default: the MariaDB restart; --restart-all passes its own).
# Each tier is recorded before its stop: a signal during the stop ends this
# run while systemd still finishes the stop job, and the EXIT handlers start
# only what is recorded.  A unit that kept running is taken off again.
# The same names go to /run for the service watchdog (1.22.106): after a
# kill -9 no EXIT handler runs.
# shellcheck disable=SC2120
opt_pause_web_frontends() {
  local why=${1:-the MariaDB restart} unit
  OPT_WEB_PAUSED_NGINX=0
  OPT_WEB_PAUSED_PHP=()
  wd_pause_guard
  if systemctl is-active --quiet nginx 2>/dev/null; then
    OPT_WEB_PAUSED_NGINX=1
    wd_pause_record nginx.service
    if systemctl stop nginx 2>/dev/null; then
      info "Paused nginx before ${why}"
    else
      if systemctl is-active --quiet nginx 2>/dev/null; then OPT_WEB_PAUSED_NGINX=0; wd_pause_forget nginx.service; fi
      warn "Could not stop nginx before ${why}"
    fi
  fi
  while IFS= read -r unit; do
    [[ -n $unit ]] || continue
    systemctl is-active --quiet "$unit" 2>/dev/null || continue
    OPT_WEB_PAUSED_PHP+=("$unit")
    wd_pause_record "$unit"
    if systemctl stop "$unit" 2>/dev/null; then
      info "Paused ${unit} before ${why}"
    else
      if systemctl is-active --quiet "$unit" 2>/dev/null; then unset 'OPT_WEB_PAUSED_PHP[-1]'; wd_pause_forget "$unit"; fi
      warn "Could not stop ${unit} before ${why}"
    fi
  done < <(list_active_php_units)
}

# Start the paused PHP-FPM units first, then nginx.
# shellcheck disable=SC2120
opt_resume_web_frontends() {
  local why=${1:-the MariaDB restart} unit rc=0
  for unit in "${OPT_WEB_PAUSED_PHP[@]}"; do
    if systemctl start "$unit" 2>/dev/null; then
      wd_pause_forget "$unit"
    else
      warn "Could not start ${unit} after ${why}"
      rc=1
    fi
  done
  if (( OPT_WEB_PAUSED_NGINX )); then
    if systemctl start nginx 2>/dev/null; then
      wd_pause_forget nginx.service
    else
      warn "Could not start nginx after ${why}"
      rc=1
    fi
  fi
  if (( ${#OPT_WEB_PAUSED_PHP[@]} > 0 || OPT_WEB_PAUSED_NGINX )); then
    info "Resumed web frontends after ${why}"
  fi
  OPT_WEB_PAUSED_NGINX=0
  OPT_WEB_PAUSED_PHP=()
  return "$rc"
}

# Application tables on MyISAM, Aria or MEMORY move to InnoDB (1.22.14).
# Those engines lock the whole table for every write, and a reader waits
# behind it: XenForo's MEMORY xf_session_activity (written on every page,
# read by the online-members join, purged by a cron DELETE) queued guest
# pages for 3-8 s on a live origin ("Waiting for table level lock"); InnoDB
# locks rows.  Every database except MariaDB's own is covered (XenForo,
# WordPress, Chevereto, Polr, Lychee, imports).  Skipped and reported, with
# the statement to run by hand:
#   - a table with a FULLTEXT index (InnoDB's full-text search uses another
#     minimum word length and stopword list, so search results can change),
#     except XenForo's xf_search_index (1.22.16: XenForo runs on InnoDB
#     FULLTEXT; on a live board the same queries returned the same counts
#     after the move) up to SETUP_MARIADB_INNODB_SEARCH_MAX_MB (512).  The
#     FULLTEXT rebuild ran at about 3.6 MB/s (781 MB in 217 s), and a post
#     saved meanwhile waits for it at the end of its request, which PHP-FPM
#     kills at 300 s (request_terminate_timeout): 512 MB is about 140 s at
#     that rate, twice as fast as the limit for a slower host;
#   - a table larger than SETUP_MARIADB_INNODB_MAX_MB (256): changing the
#     engine copies the table and blocks its writes for the whole copy;
#   - every MyISAM table of a schema that holds a MERGE (MRG_MyISAM) table:
#     a MERGE table only opens MyISAM children.
# ROW_FORMAT=DEFAULT drops an inherited FIXED/PAGE row format, which InnoDB's
# strict mode refuses; LOCK=SHARED keeps reads going during the copy.
# lock_wait_timeout bounds both the wait for the table at the start and the
# exclusive lock for the final swap after the copy; new queries on the table
# queue behind either wait.  2 s for a small table; a table over 64 MB gets
# 10 s, so a slow reader at the swap does not throw a long copy away, and is
# skipped up front while a query on it has run for 2 s or more.  A lock
# timeout before the copy is "busy" (the next run retries); one after a copy
# of more than 5 s is reported apart (a long query held the swap: run it
# off-peak).  Any other refusal (an AUTO_INCREMENT column that is not first
# in its key, a row too large for InnoDB) is reported with MariaDB's message;
# it fails before any row is copied.  SETUP_MARIADB_INNODB=0 turns it off.
mariadb_innodb_candidates() { # -> schema TAB table TAB engine TAB MB TAB fulltext(0|1) TAB merge-schema(0|1)
  mariadb -N -B -e "SELECT t.table_schema, t.table_name, t.engine,
      CAST(CEIL((COALESCE(t.data_length,0) + COALESCE(t.index_length,0)) / 1048576) AS UNSIGNED),
      EXISTS(SELECT 1 FROM information_schema.statistics s
             WHERE s.table_schema = t.table_schema AND s.table_name = t.table_name
               AND s.index_type = 'FULLTEXT'),
      EXISTS(SELECT 1 FROM information_schema.tables m
             WHERE m.table_schema = t.table_schema AND m.engine = 'MRG_MyISAM')
    FROM information_schema.tables t
    WHERE t.table_type = 'BASE TABLE' AND t.engine IN ('MyISAM', 'Aria', 'MEMORY')
      AND t.table_schema NOT IN ('mysql', 'information_schema', 'performance_schema', 'sys')
    ORDER BY t.table_schema, t.table_name" 2>/dev/null
}

# Queries that have run for 2 s or more and name TABLE (a large copy is not
# started under them).  Prints a count; 0 when the server does not answer.
mariadb_innodb_long_queries() { # schema table
  local n
  n=$(mariadb -N -B -e "SELECT COUNT(*) FROM information_schema.processlist
      WHERE command NOT IN ('Sleep', 'Daemon', 'Binlog Dump') AND time >= 2
        AND id <> CONNECTION_ID() AND INSTR(COALESCE(info, ''), '$2') > 0" 2>/dev/null || true)
  [[ $n =~ ^[0-9]+$ ]] || n=0
  printf '%s\n' "$n"
}

mariadb_innodb_convert() { # [dry]  dry=1 prints the plan
  local dry=${1:-0} rows s t e mb ft mrg err max=${SETUP_MARIADB_INNODB_MAX_MB:-256}
  local smax=${SETUP_MARIADB_INNODB_SEARCH_MAX_MB:-512} cap lwt t0 late=${MARIADB_INNODB_LATE_S:-5}
  local -a conv=() ftx=() big=() mrgd=() busy=() swap=() bad=() odd=() idle=()
  if [[ ${SETUP_MARIADB_INNODB:-1} != 1 ]]; then
    if (( dry )); then printf '  MariaDB: non-InnoDB application tables left as they are (SETUP_MARIADB_INNODB=0)\n'
    else opt_report "- Non-InnoDB application tables: conversion off (SETUP_MARIADB_INNODB=0)"; fi
    return 0
  fi
  [[ $max =~ ^[0-9]+$ ]] || max=256
  [[ $smax =~ ^[0-9]+$ ]] || smax=512
  [[ $late =~ ^[0-9]+$ ]] || late=5
  if ! rows=$(mariadb_innodb_candidates); then
    if (( dry )); then printf '  MariaDB: non-InnoDB application tables move to InnoDB (the list needs root and a running server)\n'
    else opt_report "- Non-InnoDB application tables: not checked (the server did not answer)"; fi
    return 0
  fi
  while IFS=$'\t' read -r s t e mb ft mrg; do
    [[ -n $s && -n $t ]] || continue
    # Names are quoted with backticks below; anything unusual is reported,
    # never interpolated.
    if [[ ! $s =~ ^[A-Za-z0-9_-]+$ || ! $t =~ ^[A-Za-z0-9_-]+$ ]]; then odd+=("${s}.${t}"); continue; fi
    [[ $mb =~ ^[0-9]+$ ]] || mb=0
    if [[ $mrg == 1 && $e == MyISAM ]]; then mrgd+=("${s}.${t}"); continue; fi
    cap=$max
    if [[ $ft == 1 ]]; then
      [[ $t == xf_search_index ]] || { ftx+=("${s}.${t}"); continue; }
      # A board searching on XFES (Elasticsearch) never queries this table:
      # a copy of up to 512 MB would block its writes for nothing (1.22.50).
      if mariadb_xf_uses_es "$s"; then idle+=("${s}.${t}"); continue; fi
      cap=$smax
    fi
    if (( mb > cap )); then big+=("${s}.${t} (${mb}MB > ${cap}MB)"); continue; fi
    if (( dry )); then conv+=("${s}.${t} (${e})"); continue; fi
    lwt=2
    if (( mb > 64 )); then
      lwt=10
      if (( $(mariadb_innodb_long_queries "$s" "$t") > 0 )); then busy+=("${s}.${t}"); continue; fi
    fi
    t0=$SECONDS
    if err=$(mariadb -e "SET SESSION lock_wait_timeout = ${lwt}; ALTER TABLE \`${s}\`.\`${t}\` ENGINE=InnoDB ROW_FORMAT=DEFAULT, LOCK=SHARED" 2>&1 >/dev/null); then
      conv+=("${s}.${t} (${e})")
    elif [[ $err == *"ERROR 1205"* || $err == *"Lock wait timeout"* ]]; then
      if (( SECONDS - t0 > late )); then swap+=("${s}.${t} ($((SECONDS - t0)) s)"); else busy+=("${s}.${t}"); fi
    else
      # The client frames the failing statement in dashes first; keep the
      # ERROR line (or the first other non-empty line).
      err=$(grep -m1 '^ERROR' <<<"$err" || grep -m1 -vE '^(-+|[[:space:]]*)$' <<<"$err" || true)
      bad+=("${s}.${t} (${err:0:160})")
    fi
  done <<<"$rows"
  local hint="ALTER TABLE <db>.<table> ENGINE=InnoDB"
  if (( dry )); then
    (( ${#conv[@]} )) && printf '  MariaDB: would move to InnoDB (row locks instead of table locks): %s\n' "${conv[*]}"
    (( ${#ftx[@]} )) && printf '  MariaDB: left as they are (FULLTEXT index; InnoDB search may return other results; by hand: %s): %s\n' "$hint" "${ftx[*]}"
    (( ${#big[@]} )) && printf '  MariaDB: left as they are (over the size cap, the copy would block writes; by hand off-peak: %s): %s\n' "$hint" "${big[*]}"
    (( ${#mrgd[@]} )) && printf '  MariaDB: left as they are (MyISAM in a schema with a MERGE table): %s\n' "${mrgd[*]}"
    (( ${#odd[@]} )) && printf '  MariaDB: left as they are (unusual names): %s\n' "${odd[*]}"
    (( ${#idle[@]} )) && printf '  MariaDB: left as they are (XenForo searches on Elasticsearch, XFES: the table is idle): %s\n' "${idle[*]}"
    return 0
  fi
  (( ${#conv[@]} )) && opt_report "- Moved to InnoDB (row locks instead of table locks): ${conv[*]}"
  (( ${#ftx[@]} )) && opt_report "- Left on their engine (FULLTEXT index; InnoDB full-text search may return other results; by hand: \`${hint}\`): ${ftx[*]}"
  (( ${#big[@]} )) && opt_report "- Left on their engine (over the size cap, the copy would block writes; by hand off-peak: \`${hint}\`): ${big[*]}"
  (( ${#mrgd[@]} )) && opt_report "- Left on their engine (MyISAM in a schema with a MERGE table, which only opens MyISAM tables): ${mrgd[*]}"
  (( ${#busy[@]} )) && opt_report "- Not moved this run (table busy; the next --optimize retries): ${busy[*]}"
  (( ${#swap[@]} )) && opt_report "- **WARNING** Copied but not moved: a long query held the table at the final swap, so the copy was discarded (run it off-peak: \`${hint}\`): ${swap[*]}"
  (( ${#bad[@]} )) && opt_report "- **WARNING** MariaDB refused the move to InnoDB (fix the table by hand; nothing was copied): ${bad[*]}"
  (( ${#odd[@]} )) && opt_report "- Left on their engine (unusual names): ${odd[*]}"
  (( ${#idle[@]} )) && opt_report "- Left on their engine (XenForo searches on Elasticsearch, XFES: the search table is idle): ${idle[*]}"
  return 0
}

# Query cache drop-in against the running server (1.22.36).  The drop-in
# only rewrites when a value changes, so a server that refused the online
# enable once (or was never asked: the drop-in already carried the keys)
# would stay off until a restart while every later run reports the cache
# as on.  On each run that ends without a restart, when the live
# @@query_cache_type/@@query_cache_size differ from CNF, the query_cache_*
# keys whose live value differs are SET once more (only those, so the report
# never claims an unchanged key as applied and a live cache is not resized;
# skipped when mariadb_apply_online_keys saw the server refuse one this run,
# MARIADB_QC_ONLINE_TRIED=1; never a restart), and when they still differ the summary line (index
# OPT_MARIADB_QC_LINE in OPT_REPORT) stops claiming the cache is on and one
# report line says it applies at the next restart.  A server that cannot
# be read is left alone.
MARIADB_QC_ONLINE_TRIED=0
OPT_MARIADB_QC_LINE=""
MARIADB_REDO_REPORTED=0
# 1 after mariadb_deferred_live_check when a full-text cache key waits for a
# restart (1.22.70).
MARIADB_FTS_PENDING=0

# Read-only keys against the running server (1.22.53).  The deferred keys
# (MARIADB_DEFERRED_KEYS) and, before 10.9, the redo log wait for the next
# restart; a run that changed them without one said nothing, and every
# later run read "already optimized" while the server still ran the old
# values.  One line lists each that differs, live -> drop-in; nothing is
# SET and nothing restarts.  A full-text key absent from the drop-in means
# MariaDB's default.  A key the server cannot report (a loose- key the
# release does not know) is skipped.  The list follows
# MARIADB_DEFERRED_KEYS, so a new deferred key cannot go silent (1.22.60:
# write-ahead, innodb_open_files and the pool ceiling were never read back).
mariadb_deferred_live_check() { # cnf
  local cnf=$1 key want live joined
  local -a out=() keys=()
  MARIADB_FTS_PENDING=0
  [[ -f $cnf ]] || return 0
  IFS='|' read -r -a keys <<<"$MARIADB_DEFERRED_KEYS"
  for key in "${keys[@]}" innodb_log_file_size; do
    key=${key#loose-}
    want=$(cnf_key_bytes "$cnf" "$key")
    if [[ -z $want ]]; then
      case $key in
        innodb_ft_cache_size) want=8000000 ;;
        innodb_ft_total_cache_size) want=640000000 ;;
        *) continue ;;
      esac
    fi
    if [[ $key == innodb_log_file_size ]]; then
      (( ${MARIADB_REDO_REPORTED:-0} )) && continue
      mariadb_redo_resize_online && continue
    fi
    live=$(mariadb -N -B -e "SELECT @@${key}" 2>/dev/null || true)
    [[ $live =~ ^[0-9]+$ ]] || continue
    (( live == want )) && continue
    # The server rounds the pool ceiling up to its allocation extent.
    [[ $key == innodb_buffer_pool_size_max ]] && (( live > want && live - want < 67108864 )) && continue
    # The drop-in's smallest full-text cache is 8M (8388608) and MariaDB's
    # default is 8000000: the same cache, not a restart to ask for (1.22.76).
    [[ $key == innodb_ft_cache_size ]] && (( live - want < 1048576 && want - live < 1048576 )) && continue
    [[ $key == innodb_ft_cache_size || $key == innodb_ft_total_cache_size ]] && MARIADB_FTS_PENDING=1
    # Counts and sub-MB sizes (innodb_open_files, write-ahead) as written.
    if (( live >= 1048576 || want >= 1048576 )); then
      out+=("${key} $(( live / 1048576 ))M -> $(( want / 1048576 ))M")
    else
      out+=("${key} ${live} -> ${want}")
    fi
  done
  (( ${#out[@]} )) || return 0
  joined=$(printf '%s; ' "${out[@]}")
  opt_report "- MariaDB: pending restart (read at startup only; no restart forced): ${joined%; }"
  # 1.22.70: a full-text cache that never takes effect is not a footnote.
  # On a large board the 8 MB default syncs the index every few posts and
  # floods the error log with "FTS cache" warnings until somebody restarts
  # MariaDB, which a busy forum rarely does.  An import applies it at once
  # (reoptimize_mariadb_after_import); --optimize, which never restarts a
  # live database for it, says so loudly.
  if (( MARIADB_FTS_PENDING )) && [[ ${MARIADB_FTS_APPLY:-0} != 1 ]]; then
    warn "MariaDB: the full-text cache sized for the search index (innodb_ft_cache_size) waits for a MariaDB restart; run \`systemctl restart mariadb\` in a quiet minute"
  fi
}

mariadb_query_cache_live_differs() {
  local cnf=$1 key want live
  for key in query_cache_size query_cache_type; do
    want=$(cnf_key_bytes "$cnf" "$key")
    [[ -n $want ]] || continue
    live=$(mariadb -N -B -e "SELECT @@${key}" 2>/dev/null || true)
    live=$(mariadb_live_numeric "$live")
    [[ $live =~ ^[0-9]+$ ]] || return 1
    (( live == want )) || return 0
  done
  return 1
}
mariadb_query_cache_live_check() {
  local cnf=$1 key want live live_type live_size mb size
  [[ -f $cnf ]] || return 0
  mariadb_query_cache_live_differs "$cnf" || return 0
  if (( ! ${MARIADB_QC_ONLINE_TRIED:-0} )); then
    MARIADB_QC_ONLINE_TRIED=1
    for key in query_cache_limit query_cache_size query_cache_type; do
      want=$(cnf_key_bytes "$cnf" "$key")
      [[ -n $want ]] || continue
      live=$(mariadb_live_numeric "$(mariadb -N -B -e "SELECT @@${key}" 2>/dev/null || true)")
      [[ $live =~ ^[0-9]+$ ]] && (( live == want )) && continue
      mariadb_set_global_verified "$key" "$want" || break
    done
    mariadb_query_cache_live_differs "$cnf" || return 0
  fi
  want=$(cnf_key_bytes "$cnf" query_cache_type)
  size=$(cnf_key_bytes "$cnf" query_cache_size)
  mb=$(( ${size:-0} / 1048576 ))
  live_type=$(mariadb_live_numeric "$(mariadb -N -B -e 'SELECT @@query_cache_type' 2>/dev/null || true)")
  live_size=$(mariadb -N -B -e 'SELECT @@query_cache_size' 2>/dev/null || true)
  if [[ ${want:-0} != 0 ]] && [[ $live_type == 0 || $live_size == 0 ]]; then
    if [[ $OPT_MARIADB_QC_LINE =~ ^[0-9]+$ ]]; then
      OPT_REPORT[OPT_MARIADB_QC_LINE]="- query_cache=${mb}M (type 1, limit 1M) in the drop-in; OFF on the running server until the next restart"
    fi
    opt_report "- MariaDB: query cache configured (${mb}M) but OFF on the running server; it applies at the next MariaDB restart (no restart forced)"
  else
    opt_report "- MariaDB: the running server's query cache (type ${live_type:-?}, size ${live_size:-?}) differs from the drop-in; it applies at the next MariaDB restart (no restart forced)"
  fi
  return 0
}

optimize_mariadb() {
  local active=0 ver size_mb buffer open_cache aria_mb
  local threads max_conn io_read io_write cnf_dir cnf backlog cnf_before cnf_after
  local unit_changed=0 limit_before="" i live_slow="" live_err=""
  MARIADB_QC_ONLINE_TRIED=0
  MARIADB_REDO_REPORTED=0
  OPT_MARIADB_QC_LINE=""
  systemctl is-active --quiet mariadb 2>/dev/null && active=1
  ver=$(mariadb_server_version)
  opt_report "## MariaDB"
  opt_report "- Version: \`${ver:-unknown}\`; active: ${active}"
  opt_backup /etc/mysql mysql
  opt_backup /etc/systemd/system/mariadb.service.d mariadb-systemd

  local base_changed=0
  size_mb=$(service_mem_mb mariadb)
  if (( ${OPT_DB_SIZE_MB:-0} == 0 )); then
    OPT_DB_SIZE_MB=$(mariadb_data_size_mb)
    [[ ${OPT_DB_SIZE_MB:-} =~ ^[0-9]+$ ]] || OPT_DB_SIZE_MB=0
  fi
  if (( OPT_DB_SIZE_MB > 0 )); then
    local pct_mb=$(( OPT_DB_SIZE_MB + OPT_DB_SIZE_MB / 20 ))
    # The ceiling is the shared budget (80% of RAM, 1.22.22): the memory
    # plan fits the other services first, so the whole database gets its
    # pool whenever RAM allows.
    local raw_mb=$pct_mb pool_cap=$(( $(mem_total_mb) * 80 / 100 ))
    (( pool_cap < 256 )) && pool_cap=256
    (( pct_mb > pool_cap )) && pct_mb=$pool_cap
    (( pct_mb < 128 )) && pct_mb=128
    # pct_mb is the capped target; raw_mb is data+5% before the cap.  The
    # report used to call the capped figure "data+5%", which on a 74 GB
    # database next to PHP read as 64388MB = 73892MB + 5%.
    local target="target ${pct_mb}MB (data+5% = ${raw_mb}MB, 128MB minimum, cap ${pool_cap}MB)"
    # Below the target without a kept pool: the plan trimmed it to fit the
    # PHP, Valkey, Elasticsearch and HugePages reservations (1.22.22 review).
    if (( size_mb < pct_mb && ${OPT_MARIADB_KEPT_MB:-0} == 0 )); then
      target+="; trimmed to ${size_mb}MB: all the 80% budget leaves beside PHP, the cache, search and MariaDB's own non-pool memory"
    fi
    if (( ${OPT_MARIADB_KEPT_MB:-0} > 0 )); then
      opt_report "- Database data+index=${OPT_DB_SIZE_MB}MB; buffer pool=${size_mb}MB (kept existing pool; ${target})"
    else
      if (( ${OPT_MARIADB_LIVE_MB:-0} > size_mb )); then
        opt_report "- Buffer pool lowered from ${OPT_MARIADB_LIVE_MB}MB to ${size_mb}MB"
      fi
      opt_report "- Database data+index=${OPT_DB_SIZE_MB}MB; buffer pool=${size_mb}MB; ${target}"
    fi
  fi
  # Table-locking engines move to InnoDB first (1.22.14; online, per table).
  # Measured again after the move (1.22.53): the plan counted the search
  # tables the conversion was expected to move; the drop-in sizes the
  # full-text cache for the ones that did.
  if (( active )); then mariadb_innodb_convert; mariadb_fts_plan 0; fi
  mariadb_compute_profile "$size_mb"
  buffer=$MARIADB_PROFILE_BUFFER
  open_cache=$MARIADB_PROFILE_OPEN_CACHE
  aria_mb=$MARIADB_PROFILE_ARIA_MB
  threads=$MARIADB_PROFILE_THREADS
  max_conn=$MARIADB_PROFILE_MAX_CONN
  io_read=$MARIADB_PROFILE_IO_READ
  io_write=$MARIADB_PROFILE_IO_WRITE
  backlog=$MARIADB_PROFILE_BACKLOG

  cnf_dir=/etc/mysql/mariadb.conf.d
  mkdir -p "$cnf_dir"
  # Enabling slow/error logging under /var/www/logs needs the AppArmor override
  # on Ubuntu 24.04/26.04 as well; the installer already writes it, but an old
  # host tuned in place may not have it.
  configure_mariadb_apparmor

  # An existing server may still carry the package's default 1024-fd limit.
  # Keep the same systemd drop-in the installer uses.
  limit_before=$(systemctl show -p LimitNOFILE --value mariadb 2>/dev/null || true)
  if mariadb_write_systemd_limits; then
    systemctl daemon-reload || true
    unit_changed=1
    opt_report "- systemd LimitNOFILE=$(nofile_unit mariadb 2>/dev/null || printf 1048576)"
  fi
  cnf="${cnf_dir}/99-setup-optimize.cnf"

  cnf_before=""
  [[ -f $cnf ]] && cnf_before=$(file_md5 "$cnf")
  local cnf_old=""
  if [[ -f $cnf ]]; then
    cnf_old=$(tmp_file)
    cp -a "$cnf" "$cnf_old"
  fi

  if ! write_mariadb_tuning_dropin "$size_mb" "$max_conn" "$cnf"; then
    # The previous drop-in is untouched (the new one is moved over it only
    # when complete): nothing to apply, nothing to restart.
    opt_report "- FAILED: could not write \`${cnf}\` (disk full?); the previous tuning stays in effect"
    [[ -n $cnf_old ]] && rm -f "$cnf_old"
    return 1
  fi
  mariadb_query_cache_persist
  cnf_after=$(file_md5 "$cnf")
  opt_report "- Wrote \`${cnf}\` (buffer=${buffer}, max_connections=${max_conn}, back_log=${backlog})"
  OPT_MARIADB_QC_LINE=${#OPT_REPORT[@]}
  opt_report "- $(mariadb_query_cache_summary)"
  if (( ${MARIADB_PROFILE_PERSISTENT_APPS:-0} > 0 )); then
    opt_report "- max_connections allows one persistent connection per PHP worker for ${MARIADB_PROFILE_PERSISTENT_APPS} application(s) plus a transient one"
  fi
  opt_report "- Slow/error logging: /var/www/logs/mariadb/slow.log and error.log"
  opt_report "- innodb_io_capacity=${io_read}/${io_write}, thread_pool_size=${threads}"
  opt_report "- $(mariadb_fts_summary)"
  local nonpool_line
  nonpool_line=$(mariadb_nonpool_summary)
  if [[ -n $nonpool_line ]]; then opt_report "- Memory plan: ${nonpool_line}"; fi
  # One owner for the performance values: remove the installer-managed block
  # from 50-server.cnf now that the 99- drop-in is authoritative.
  mariadb_strip_install_block "$size_mb" "$max_conn" \
    || warn "Could not remove old performance keys from 50-server.cnf"
  # Converge the base block too (charset, skip_name_resolve, local_infile=0,
  # secure_file_priv): a host adopted by --optimize never had it.  The
  # existing bind-address is kept.
  local base_cnf=/etc/mysql/mariadb.conf.d/50-server.cnf base_before="" base_bind=""
  if [[ -f $base_cnf ]]; then
    base_before=$(file_md5 "$base_cnf")
    # Only an active bind-address line is carried into the managed block; a
    # commented-out line means the operator listens on every interface and
    # --optimize leaves that alone (the installer validates its own bind=).
    base_bind=$(sed -nE 's/^[[:space:]]*bind-address[[:space:]]*=[[:space:]]*//p' "$base_cnf" | tail -n1 | tr -d '[:space:]')
    mariadb_write_base_block "$base_cnf" "$base_bind" || true
    if [[ $base_before != "$(file_md5 "$base_cnf")" ]]; then
      base_changed=1
      opt_report "- Base settings converged in 50-server.cnf (charset, skip_name_resolve, local_infile=0, bind-address=${base_bind:-unchanged}); restart required"
    fi
  fi

  # A running server can resize the buffer pool online, both ways (growth
  # with the data, and the shrink to data+5%).  Restarting a busy
  # database just to resize it by a few percent empties every application cache
  # at once; on XenForo that produced a thousand-request lock convoy on the
  # same registry row.  Only fall back to a restart when the pool is not the
  # only change (or the resize fails).
  local online_mb="" pool_set=1 live_mb=""
  if [[ -n $cnf_old ]] && (( active )) && [[ $cnf_before != "$cnf_after" ]] \
     && (( base_changed == 0 )) && cnf_only_pool_changed "$cnf_old" "$cnf"; then
    # 1.22.39: when only other online keys changed (the query cache, say),
    # the pool in the drop-in is the same and the live pool already has it:
    # no pool SET and no "Applied buffer pool" line (it read as a resize).
    if [[ "$(cnf_key_bytes "$cnf_old" innodb_buffer_pool_size)" == "$(cnf_key_bytes "$cnf" innodb_buffer_pool_size)" ]]; then
      live_mb=$(mariadb -N -B -e 'SELECT @@innodb_buffer_pool_size' 2>/dev/null \
        | awk '{printf "%d", $1 / 1024 / 1024}' || true)
      if [[ $live_mb =~ ^[0-9]+$ ]] && (( live_mb + 128 >= size_mb && live_mb <= size_mb + 128 )); then
        pool_set=0
      fi
    fi
    if (( pool_set )) && mariadb_pool_overridden "$cnf"; then pool_set=0; fi
    if { (( pool_set == 0 )) || mariadb -e "SET GLOBAL innodb_buffer_pool_size = $(( size_mb * 1024 * 1024 ))" 2>/dev/null; } \
       && mariadb_apply_online_keys "$cnf_old" "$cnf"; then
      online_mb=$(mariadb -N -B -e 'SELECT @@innodb_buffer_pool_size' 2>/dev/null \
        | awk '{printf "%d", $1 / 1024 / 1024}' || true)
      # MariaDB 11.8 accepts a SET above @@innodb_buffer_pool_size_max with
      # exit status 0 and silently clamps it (warning 1292), so the statement
      # succeeding proves nothing: compare the pool that is actually live.
      if (( pool_set )) && mariadb_pool_resize_short "$online_mb" "$size_mb"; then
        opt_report "- Online buffer-pool resize was clamped at ${online_mb}MB (target ${size_mb}MB; the running server cannot grow past its startup maximum); falling back to a restart"
      else
        if (( pool_set )); then
          opt_report "- Applied buffer pool online: ${online_mb:-$size_mb}MB (no restart)"
        fi
        if (( unit_changed == 0 )); then
          mariadb_online_live_check "$cnf"; mariadb_query_cache_live_check "$cnf"; mariadb_deferred_live_check "$cnf"
          return 0
        fi
        if [[ $limit_before =~ ^[0-9]+$ ]] && (( limit_before >= 65536 )); then
          opt_report "- Restart: deferred (LimitNOFILE=${limit_before} is already sufficient; the drop-in applies on the next restart)"
          mariadb_online_live_check "$cnf"; mariadb_query_cache_live_check "$cnf"; mariadb_deferred_live_check "$cnf"
          return 0
        fi
        # The fd drop-in still needs a restart; fall through to apply it.
      fi
    else
      opt_report "- Online resize of the changed keys failed; falling back to a restart"
    fi
  fi
  if [[ -n $cnf_before && $cnf_before == "$cnf_after" ]] && (( base_changed == 0 )); then
    if (( unit_changed == 0 )); then
      opt_report "- Restart: skipped (configuration already optimized)"
      if (( active )); then mariadb_pool_live_check "$cnf"; mariadb_online_live_check "$cnf"; mariadb_query_cache_live_check "$cnf"; mariadb_deferred_live_check "$cnf"; fi
      return 0
    fi
    # Only the systemd fd drop-in changed.  Restarting a live database cuts
    # in-flight queries (a site can cache blank error pages during the gap),
    # and the current limit already exceeds what max_connections needs, so
    # let the drop-in apply on the next planned restart.
    if [[ $limit_before =~ ^[0-9]+$ ]] && (( limit_before >= 65536 )); then
      opt_report "- Restart: deferred (LimitNOFILE=${limit_before} is already sufficient; the drop-in applies on the next restart)"
      if (( active )); then mariadb_pool_live_check "$cnf"; mariadb_online_live_check "$cnf"; mariadb_query_cache_live_check "$cnf"; mariadb_deferred_live_check "$cnf"; fi
      return 0
    fi
  fi

  if command -v mariadbd >/dev/null 2>&1; then
    if ! mariadbd --defaults-file=/etc/mysql/my.cnf --help --verbose >/dev/null 2>&1; then
      opt_report "- **FAILED** MariaDB rejected the generated configuration; rolled back"
      opt_restore /etc/mysql mysql || true
      opt_restore /etc/systemd/system/mariadb.service.d mariadb-systemd || true
      systemctl daemon-reload || true
      return 1
    fi
  fi

  if (( active )); then
    # Apply any service-unit drop-in before restarting, then stop the request
    # tiers.  A busy PHP pool reconnecting while InnoDB preloads can otherwise
    # overwhelm a freshly started database.
    systemctl daemon-reload || true
    opt_pause_web_frontends
    if (( OPT_WEB_PAUSED_NGINX || ${#OPT_WEB_PAUSED_PHP[@]} > 0 )); then
      opt_report "- Paused web frontends before the MariaDB restart (PHP, then nginx)"
    fi

    # A large buffer pool may need to preload at startup; the probe allows up
    # to five minutes before the restart counts as failed.
    if opt_restart_service mariadb /etc/mysql mysql mariadb-systemd mariadb_restart_probe; then
      live_slow=$(mariadb -N -B -e 'SELECT @@slow_query_log' 2>/dev/null || true)
      live_err=$(mariadb -N -B -e 'SELECT @@log_error' 2>/dev/null || true)
      opt_report "- Live slow_query_log=${live_slow:-unknown}, log_error=${live_err:-unknown}"
      if [[ $live_slow != 1 ]]; then
        opt_report "- **WARNING**: slow_query_log is ${live_slow:-unknown} after restart; check AppArmor/log permissions"
      fi
      if ! opt_resume_web_frontends; then
        opt_report "- Web frontends: **FAILED** to resume; check nginx/PHP-FPM"
        return 1
      fi
      opt_report "- Web frontends resumed after the MariaDB restart"
    else
      mariadb_wait_ready 30 || true
      opt_resume_web_frontends || true
      return 1
    fi
  else
    opt_report "- Restart: skipped (service was not active)"
  fi
  return 0
}

# Live cache working set in MB, read from the running Valkey.  Used by
# the planner so maxmemory can never be sized below data that is already
# stored (or its headroom).  Returns non-zero when no server is reachable.
# Run a command against the local Valkey, preferring the Unix socket.
# Returns non-zero when no client is installed or the server is unreachable.
valkey_live_cli() {
  local cli sock="" conf_sock
  # Our build's valkey-cli by absolute path.
  cli=$(opt_valkey_cli)
  [[ -x $cli ]] || return 1
  # An operator's custom unixsocket (kept by valkey_apply_config) first, then
  # the default path, then TCP.
  conf_sock=$(valkey_conf_get /etc/valkey/valkey.conf unixsocket 2>/dev/null || true)
  if [[ -n $conf_sock && -S $conf_sock ]]; then
    sock=$conf_sock
  elif [[ -S /run/valkey/valkey.sock ]]; then
    sock=/run/valkey/valkey.sock
  fi
  if [[ -n $sock ]]; then
    "$cli" -s "$sock" "$@" 2>/dev/null
  else
    "$cli" "$@" 2>/dev/null
  fi
}

valkey_live_used_mb() {
  local used
  used=$(valkey_live_cli info memory || true)
  used=$(printf '%s\n' "$used" \
    | awk -F: '/^used_memory:/{gsub(/\r/, "", $2); print int($2 / 1048576); exit}')
  [[ $used =~ ^[0-9]+$ ]] || return 1
  printf '%s' "$used"
}

# used_memory_peak in MB since the cache started; fails when it does not
# answer.
valkey_live_peak_mb() {
  local peak
  peak=$(valkey_live_cli info memory || true)
  peak=$(printf '%s\n' "$peak" \
    | awk -F: '/^used_memory_peak:/{gsub(/\r/, "", $2); print int($2 / 1048576); exit}')
  [[ $peak =~ ^[0-9]+$ ]] || return 1
  printf '%s' "$peak"
}

# Seconds since the running cache started; fails when it does not answer.
valkey_live_uptime_s() {
  local up
  up=$(valkey_live_cli info server || true)
  up=$(printf '%s\n' "$up" \
    | awk -F: '/^uptime_in_seconds:/{gsub(/\r/, "", $2); print int($2); exit}')
  [[ $up =~ ^[0-9]+$ ]] || return 1
  printf '%s' "$up"
}

# INFO stats evicted_keys since the running cache started; fails when it
# does not answer.
valkey_live_evicted_keys() {
  local ev
  ev=$(valkey_live_cli info stats || true)
  ev=$(printf '%s\n' "$ev" \
    | awk -F: '/^evicted_keys:/{gsub(/\r/, "", $2); print int($2); exit}')
  [[ $ev =~ ^[0-9]+$ ]] || return 1
  printf '%s' "$ev"
}

# The managed cache configuration, when there is one.
valkey_active_conf() {
  [[ -f /etc/valkey/valkey.conf ]] && printf '/etc/valkey/valkey.conf'
  return 0
}

# A maxmemory value as written in valkey.conf ("512mb", "1gb", plain bytes)
# in MB; 0 for anything else, including "0" (no limit).
valkey_size_to_mb() {
  local val=${1,,} num
  num=${val%%[a-z]*}
  [[ $num =~ ^[0-9]+$ ]] || { printf '0'; return 0; }
  case ${val#"$num"} in
    # Valkey/Redis units: gb/mb/kb are binary, g/m/k decimal (1g = 10^9).
    gb) printf "%s" $(( num * 1024 )) ;;
    g)  printf "%s" $(( num * 1000000000 / 1048576 )) ;;
    mb) printf "%s" "$num" ;;
    m)  printf "%s" $(( num * 1000000 / 1048576 )) ;;
    kb) printf "%s" $(( num / 1024 )) ;;
    k)  printf "%s" $(( num * 1000 / 1048576 )) ;;
    "")   printf '%s' $(( num / 1048576 )) ;;
    *)    printf '0' ;;
  esac
}

# maxmemory currently in force, in MB: the running server's value, else the
# configuration file's.  0 means "no limit" or "unknown"; both tell the
# planner there is no current size worth keeping.
valkey_current_maxmemory_mb() {
  local out bytes conf
  # CONFIG GET prints the name and the value on separate lines.
  out=$(valkey_live_cli config get maxmemory || true)
  bytes=${out##*$'\n'}
  if [[ $bytes =~ ^[0-9]+$ ]]; then
    printf '%s' $(( bytes / 1048576 ))
    return 0
  fi
  conf=$(valkey_active_conf)
  if [[ -n $conf ]]; then
    valkey_size_to_mb "$(valkey_conf_get "$conf" maxmemory)"
  else
    printf '0'
  fi
}

# 1 when the configured maxmemory-policy can evict any key at the limit
# (allkeys-*), 0 otherwise.  volatile-* evicts only keys with a TTL, so
# sessions or queues stored without one behave as under noeviction: their
# used_memory is real data and a maxmemory below it fails writes.  A config
# without the directive gets allkeys-lru from the shared writer, so it counts
# as evicting.  A volatile-* cache that has already evicted keys since it
# started (INFO stats evicted_keys > 0) is full of TTL keys, not of data it
# cannot drop: it fills any size like an LRU cache, so it counts as evicting
# too.  Otherwise each run would read used == maxmemory and double it.
valkey_policy_evicts() {
  local conf policy="" evicted
  conf=$(valkey_active_conf)
  if [[ -n $conf ]]; then
    policy=$(valkey_conf_get "$conf" maxmemory-policy)
  fi
  if [[ -z $policy || $policy == allkeys-* ]]; then
    printf '1'
  elif [[ $policy == volatile-* ]]; then
    evicted=$(valkey_live_cli info stats 2>/dev/null \
      | awk -F: '/^evicted_keys:/{gsub(/\r/, "", $2); print int($2); exit}' || true)
    if [[ $evicted =~ ^[0-9]+$ ]] && (( evicted > 0 )); then
      printf '1'
    else
      printf '0'
    fi
  else
    printf '0'
  fi
}

# The one decision about an automatically sized maxmemory, shared by the
# memory plan (which feeds the install path, --optimize and the dry run), so
# all of them print and write the same number.  Arguments, all in MB:
#   PLANNED   the least the plan writes: the 128 MB minimum for a measured
#             cache, the size in force for a stopped or recently restarted
#             one, the RAM floor with nothing to measure, or a scaled share
#   USED      the cache's data: max(used_memory, used_memory_peak)
#   CURRENT   maxmemory in force now (0 = none/unknown)
#   HARD_CAP  the most the host can give the cache
#   EVICTS    1 when the policy evicts any key (allkeys-*)
#   BAND      0 on the second pass, after the split scaled the share down:
#             the keep band is off and the target is data+20%, the share
#             the plan never cuts live data below; default 1
#   EVICTED   INFO evicted_keys of the running cache; -1 (default) = unknown
# The target is twice the data (needed; 1.22.95, data+20% before), never
# below PLANNED.  Prints "MB REASON":
#   full    an evicting cache whose data reaches 83..102% of CURRENT.  Such a
#           cache fills any size it is given, so its used_memory says how big
#           it is, not how big it needs to be: CURRENT is kept, never raised
#           (512 -> 1024 -> 2048 ... every run) and never cut;
#           `--valkey ram=` grows it.  Below PLANNED it takes PLANNED.
#           A cache that has evicted nothing since it started (EVICTED 0)
#           is not full: its data fits under the limit, so it is sized like
#           any other cache (twice its data).  A real LRU cache that then fills the
#           larger size starts evicting and is kept from the next run on, so
#           this cannot ratchet; it only stops a near-full cache of data
#           without a TTL (sessions) from being held at the limit.
#           The plan passes -1 for a cache up less than a day: the counter
#           restarts with it, and a full cache reloads its RDB at the limit.
#   plan    PLANNED already covers the target
#   raised  the target is above PLANNED (a non-evicting cache follows its data
#           both ways, a full one included: its keys cannot be evicted, so
#           at the limit writes fail)
#   capped  the target is beyond HARD_CAP
# A CURRENT from the target to 10% above it is kept with the plan/raised
# reason, so a slightly lower peak after a restart does not rewrite it.  It
# is never kept below the target: a run leaves at least twice the peak (the
# plan takes the room above data+20% back when the services do not fit).
# A cache below 83% follows a higher peak on the next run, one that evicted
# earlier too; it stops growing once it fills its size.
valkey_guard_maxmemory_mb() {
  local planned=$1 used=${2:-0} current=${3:-0} hard_cap=${4:-0} evicts=${5:-1} band=${6:-1} evicted=${7:--1}
  [[ $evicted =~ ^-?[0-9]+$ ]] || evicted=-1
  local needed=$(( used * 2 )) want reason
  (( band )) || needed=$(( used * 120 / 100 ))
  if (( evicts && evicted != 0 && current > 0 && used * 100 >= current * 83 \
        && used * 100 <= current * 102 )); then
    if (( current > hard_cap )); then
      printf '%s capped' "$hard_cap"
    elif (( current < planned )); then
      printf '%s plan' "$planned"
    else
      printf '%s full' "$current"
    fi
    return 0
  fi
  want=$planned reason=plan
  (( needed > want )) && want=$needed reason=raised
  if (( want > hard_cap )); then
    printf '%s capped' "$hard_cap"
    return 0
  fi
  if (( band && current > 0 && current <= hard_cap \
        && current >= want && current <= want + want / 10 )); then
    printf '%s %s' "$current" "$reason"
    return 0
  fi
  printf '%s %s' "$want" "$reason"
}

# Fallback working set when the cache is stopped: the RDB snapshot size.
# RAM-proportional minimum for the cache's maxmemory: 1/64 of RAM, 128 MB to
# 1 GB.  Shared by the memory plan (install and --optimize) and the dry run.
valkey_floor_mb() {
  local ram_mb=${1:-0} floor
  [[ $ram_mb =~ ^[0-9]+$ ]] || ram_mb=0
  floor=$(( ram_mb / 64 ))
  (( floor < 128 )) && floor=128
  (( floor > 1024 )) && floor=1024
  printf '%s' "$floor"
}


valkey_data_size_mb() {
  local file size
  for file in /var/lib/valkey/dump.rdb /var/lib/redis/dump.rdb; do
    [[ -f $file ]] || continue
    size=$(stat -c %s "$file" 2>/dev/null || echo 0)
    [[ $size =~ ^[0-9]+$ ]] || size=0
    printf '%s' $(( size / 1024 / 1024 ))
    return 0
  done
  printf '0'
  return 0
}

# A graceful reload is enough (1.22.17): FPM re-spawns every worker on
# SIGUSR2 and each new worker calls initgroups() for its pool user, so it
# reads the new membership, while the master keeps the listening socket.  A
# restart removed /run/php/php-fpm.sock for up to a second (nginx 502s on a
# busy site).  The restart stays the fallback.
restart_php_workers_for_group() {
  local group=$1 unit
  while IFS= read -r unit; do
    [[ -n $unit ]] || continue
    systemctl reload "$unit" 2>/dev/null && continue
    if ! systemctl restart "$unit" 2>/dev/null; then
      warn "Could not restart ${unit} to inherit the ${group} group"
    fi
  done < <(list_active_php_units)
}

# The compiled Valkey (lib/valkey-build.sh) is brought to its build after
# the tuning, only when the tune succeeded: rebuild when `check` finds it
# stale, swap it in (a restart only when a new build was staged), BOLT.
# A failed build keeps the running build serving and fails the run, like
# nginx and PHP.
#
# 1.22.34: one restart per run.  When the build step will restart a running
# Valkey anyway (a BOLT pass is due, or a stale build is rebuilt and then
# BOLTed), the tuner leaves its restart to it (VALKEY_RESTART_DEFER): the
# BOLT swap, or the tool's "restart" when the swap does not happen, applies
# configuration, build and BOLT in one go.  Whatever the build step did not
# settle is restarted here; when that one restart fails, the configuration
# goes back before any binary (valkey_restart_recover).
VALKEY_RESTART_DEFER=0
VALKEY_RESTART_ARGS=()   # unit conf_dir conf_name dropin_name (opt_restart_service)
VALKEY_RESTART_PROBE=()  # probe command and its arguments
optimize_valkey() {
  local rc=0 VALKEY_BUILD_CONFIG_FLAG=0
  VALKEY_RESTART_DEFER=0 VALKEY_RESTART_PENDING=0 VALKEY_RESTART_BY_BUILD=0
  VALKEY_RESTART_ARGS=() VALKEY_RESTART_PROBE=() VALKEY_BUILD_CHECK_CACHE=""
  VALKEY_RESTART_DEFER=1
  optimize_valkey_tune || rc=$?
  VALKEY_RESTART_DEFER=0
  if (( rc == 0 )) && ! valkey_build_ensure full optimize opt_report_live; then
    if (( VALKEY_RESTART_BY_BUILD == 2 )); then
      warn "Valkey: the restart of the build step failed (see the report)"
    else
      warn "Valkey: the build failed; the running Valkey build keeps serving (see the report for the log)"
    fi
    rc=1
  fi
  VALKEY_BUILD_CHECK_CACHE=""
  (( ${#VALKEY_RESTART_ARGS[@]} )) || return "$rc"
  if (( VALKEY_RESTART_PENDING )); then
    # The build step failed or ended before its restart.  A build or unit
    # its activate installed that never ran goes through the tool's
    # restart (it owns those rollbacks); else the tuner's own restart.
    VALKEY_RESTART_PENDING=0
    opt_report "- Restart: the build step did not apply the deferred restart; restarting now"
    if [[ -f $VALKEY_BUILD_RESTART_MARKER ]] && grep -qwE 'prev|build|bolt|unit' "$VALKEY_BUILD_RESTART_MARKER"; then
      VALKEY_BUILD_CONFIG_FLAG=1
      if valkey_build_run opt_report restart; then VALKEY_RESTART_BY_BUILD=1; else VALKEY_RESTART_BY_BUILD=2; fi
      VALKEY_BUILD_CONFIG_FLAG=0
    else
      rm -f "$VALKEY_BUILD_RESTART_MARKER"
      opt_restart_service "${VALKEY_RESTART_ARGS[@]}" "${VALKEY_RESTART_PROBE[@]}" || rc=1
      return "$rc"
    fi
  fi
  OPT_CUTOVER=1 OPT_RESTART_FAIL_NOTE=""
  if (( VALKEY_RESTART_BY_BUILD == 1 )) && "${VALKEY_RESTART_PROBE[@]}"; then
    opt_report "- Restart: **OK** (applied by the build step's single restart)"
  elif (( VALKEY_RESTART_BY_BUILD )); then
    valkey_restart_recover
    rc=1
  fi
  return "$rc"
}

# The tuner's restart (opt_restart_service arguments).  1.22.34: while the
# BOLT swap of this run restarts Valkey anyway (it profiles a private
# server, so the live one never needs this configuration first), the
# restart is left to it: optimize_valkey gives that restart, or its
# fallback, this probe and this rollback.  The marker keeps the deferral
# on disk for a run that is interrupted before it.
valkey_tune_restart() { # unit conf_dir conf_name dropin_name probe [args]
  if [[ ${VALKEY_RESTART_DEFER:-0} == 1 ]] && valkey_build_restart_deferrable; then
    VALKEY_RESTART_PENDING=1
    VALKEY_RESTART_ARGS=("$1" "$2" "$3" "$4")
    VALKEY_RESTART_PROBE=("${@:5}")
    valkey_build_mark_conf
    opt_report "- Restart: deferred to the BOLT swap (one restart applies this configuration and the new binary)"
    return 0
  fi
  opt_restart_service "$@"
}

# The restart that carried this run's configuration failed (or its probe
# did).  The previous configuration goes back first: the binaries are
# rarely the cause, and the BOLT and new builds stay when Valkey answers on
# them.  Only then does the tool's "restart" fall back to the LTO or the
# previous build.
valkey_restart_recover() {
  opt_report "- Restart: **FAILED**${OPT_RESTART_FAIL_NOTE:+ (${OPT_RESTART_FAIL_NOTE})}; rolling back the configuration first"
  opt_rollback_restart "${VALKEY_RESTART_ARGS[@]}"
  OPT_RESTART_FAIL_NOTE=""
  if "${VALKEY_RESTART_PROBE[@]}"; then
    rm -f "$VALKEY_BUILD_RESTART_MARKER"
    opt_report "- Restart: the previous configuration serves; the new build stays"
    return 0
  fi
  if [[ -f $VALKEY_BUILD_RESTART_MARKER ]]; then
    valkey_build_run opt_report restart || true
    OPT_RESTART_FAIL_NOTE=""
    if "${VALKEY_RESTART_PROBE[@]}"; then
      opt_report "- Restart: Valkey answers again after the build fallback, on the previous configuration"
      return 0
    fi
  fi
  opt_report "- Restart: **FAILED**${OPT_RESTART_FAIL_NOTE:+ (${OPT_RESTART_FAIL_NOTE})}: Valkey does not answer after the rollback (journalctl -u valkey-server)"
}

# --optimize report: Chevereto sites still on file sessions are shown the
# two env.php lines that move them to this Valkey socket.  Advice only;
# application files are never edited.  Sessions in Valkey survive restarts
# through the RDB snapshot (a crash or power loss starts the cache empty,
# F4) and allkeys-lru may evict them under memory pressure, so
# maxmemory must hold sessions plus cache (1.22.5; never volatile-*: session
# keys carry a TTL, so volatile-* evicts them first).
VALKEY_SESSIONS_NOTE="sessions in Valkey survive clean restarts and reboots through the RDB snapshot (written at a clean stop; after a crash or power loss the cache starts empty, sessions included); under memory pressure allkeys-lru may evict them, so size maxmemory (\`--valkey ram=\`) to hold sessions plus cache"
chevereto_session_hint() {
  local socket=$1
  opt_report "  Chevereto: \`'CHEVERETO_SESSION_SAVE_HANDLER' => 'redis', 'CHEVERETO_SESSION_SAVE_PATH' => 'unix://${socket}',\` in app/env.php keeps sessions here (each site's state is in the Chevereto sessions check)"
  opt_report "  Chevereto sessions: ${VALKEY_SESSIONS_NOTE}"
}

# Where one Chevereto site keeps its PHP sessions: "HANDLER PATH SOURCE".
# Chevereto reads CHEVERETO_SESSION_SAVE_HANDLER/_PATH from app/env.php and
# from the process environment (nginx fastcgi_param in the site's vhost, an
# FPM pool env[]).  Every place that sets the handler is read; any `files`
# (or nothing set: Chevereto's default is files in /tmp) counts as files,
# so a site is only reported as on Valkey/Redis when every setting agrees.
chevereto_session_backend() { # root nginx-target php-etc
  local root=$1 target=${2:-/etc/nginx} etc=${3:-/etc/php} live f vroot h p
  local -a handlers=() paths=() srcs=()
  live=$(sed -E '/^[[:space:]]*(\/\/|#|\/\*|\*)/d' "$root/app/env.php" 2>/dev/null || true)
  h=$(valkey_chev_env "$live" CHEVERETO_SESSION_SAVE_HANDLER)
  p=$(valkey_chev_env "$live" CHEVERETO_SESSION_SAVE_PATH)
  [[ -n $h ]] && { handlers+=("$h"); srcs+=("app/env.php"); }
  [[ -n $p ]] && paths+=("$p")
  for f in "$target"/conf.d/*.conf; do
    [[ -f $f ]] || continue
    vroot=$(nginx_vhost_root "$f" 2>/dev/null || true)
    [[ ${vroot%/} == "${root%/}" ]] || continue
    h=$(sed -nE "s/^[[:space:]]*fastcgi_param[[:space:]]+CHEVERETO_SESSION_SAVE_HANDLER[[:space:]]+[\"']?([^\"';[:space:]]+).*/\1/p" "$f" | tail -n1)
    p=$(sed -nE "s/^[[:space:]]*fastcgi_param[[:space:]]+CHEVERETO_SESSION_SAVE_PATH[[:space:]]+[\"']?([^\"';[:space:]]+).*/\1/p" "$f" | tail -n1)
    [[ -n $h ]] && { handlers+=("$h"); srcs+=("${f#"$target"/} fastcgi_param"); }
    [[ -n $p ]] && paths+=("$p")
  done
  # A pool's env[] belongs to the sites that pool serves: count it only when
  # it is the host's only pool, or when the pool names this root (chdir,
  # open_basedir, a path in the file).  Otherwise one site's pool would
  # speak for every Chevereto site on the host.
  local -a pools=()
  for f in "$etc"/*/fpm/pool.d/*.conf; do [[ -f $f ]] && pools+=("$f"); done
  for f in "${pools[@]}"; do
    (( ${#pools[@]} == 1 )) || grep -qF -- "${root%/}" "$f" 2>/dev/null || continue
    h=$(sed -nE "s/^[[:space:]]*env\[CHEVERETO_SESSION_SAVE_HANDLER\][[:space:]]*=[[:space:]]*[\"']?([^\"'[:space:]]+).*/\1/p" "$f" | tail -n1)
    p=$(sed -nE "s/^[[:space:]]*env\[CHEVERETO_SESSION_SAVE_PATH\][[:space:]]*=[[:space:]]*[\"']?([^\"'[:space:]]+).*/\1/p" "$f" | tail -n1)
    [[ -n $h ]] && { handlers+=("$h"); srcs+=("${f#"$etc"/} env[]"); }
    [[ -n $p ]] && paths+=("$p")
  done
  h=files
  if (( ${#handlers[@]} )); then
    h=${handlers[0],,}
    for f in "${handlers[@]}"; do [[ ${f,,} == "$h" ]] || h=mixed; done
  fi
  # No path anywhere: Chevereto's default is /tmp, which only makes sense
  # for files; for redis it is a misconfiguration ("-").
  p=/tmp
  [[ $h == files ]] || p=-
  (( ${#paths[@]} )) && p=${paths[${#paths[@]}-1]}
  printf '%s %s %s\n' "$h" "$p" "$(IFS=,; printf '%s' "${srcs[*]:-default}")"
}

# --optimize (1.22.5, operator request): warn for every Chevereto site whose
# sessions are not in this host's Valkey/Redis.  File sessions are one file
# per guest visit (on a tmpfs /tmp a sustained flood exhausts its inodes
# before setup-php-sessionclean.timer's 24-minute expiry) and serialise a
# member's parallel requests; in Valkey the member explore tier measured
# 9,466 vs ~2,200 req/s (1.22.4, EPYC 4245P).  Read-only: app files are
# never edited.  Runs whether or not a cache service is installed.
chevereto_session_check() { # nginx-target php-etc
  local target=${1:-/etc/nginx} etc=${2:-/etc/php} root line h p src socket="" conf n=0
  for conf in ${CHEV_SESSION_CACHE_CONFS:-/etc/valkey/valkey.conf /etc/redis/redis.conf}; do
    [[ -f $conf ]] || continue
    socket=$(valkey_conf_get "$conf" unixsocket 2>/dev/null || true)
    [[ -n $socket ]] && break
  done
  while IFS= read -r root; do
    [[ -n $root ]] || continue
    (( n++ == 0 )) && opt_report "## Chevereto sessions"
    line=$(chevereto_session_backend "$root" "$target" "$etc")
    read -r h p src <<<"$line"
    if [[ $h == redis && $p == - ]]; then
      warn "Chevereto ${root}: CHEVERETO_SESSION_SAVE_HANDLER is redis but CHEVERETO_SESSION_SAVE_PATH is not set (${src}); sessions may not reach Valkey"
      opt_report "- **WARNING** \`${root}\`: CHEVERETO_SESSION_SAVE_HANDLER is redis but no CHEVERETO_SESSION_SAVE_PATH is set (${src}): add \`'CHEVERETO_SESSION_SAVE_PATH' => 'unix://${socket:-/run/valkey/valkey.sock}',\` to app/env.php"
      continue
    fi
    if [[ $h == redis ]]; then
      if [[ -n $socket && ( $p == *"$socket"* ) ]]; then
        opt_report "- \`${root}\`: sessions in Valkey over the local socket (${src})"
      elif valkey_socket_endpoint "${p//\\/}" || [[ $p == *.sock* ]]; then
        opt_report "- \`${root}\`: sessions in Valkey/Redis over the socket \`${p}\` (${src})"
      else
        opt_report "- \`${root}\`: sessions in Valkey/Redis at \`${p}\` (${src}); the local socket${socket:+ \`unix://${socket}\`} avoids TCP"
      fi
      continue
    fi
    local fix
    if [[ -n $socket ]]; then
      fix="add \`'CHEVERETO_SESSION_SAVE_HANDLER' => 'redis', 'CHEVERETO_SESSION_SAVE_PATH' => 'unix://${socket}',\` to app/env.php"
    else
      fix="install Valkey (\`setup.sh --valkey\`), then set CHEVERETO_SESSION_SAVE_HANDLER 'redis' and CHEVERETO_SESSION_SAVE_PATH 'unix:///run/valkey/valkey.sock' in app/env.php"
    fi
    if [[ $h == mixed ]]; then
      warn "Chevereto ${root}: CHEVERETO_SESSION_SAVE_HANDLER is set differently in ${src}; sessions may be files, not Valkey"
      opt_report "- **WARNING** \`${root}\`: CHEVERETO_SESSION_SAVE_HANDLER disagrees between ${src}: make every place say redis (${fix#add })"
    else
      warn "Chevereto ${root}: PHP sessions are files in ${p}, not Valkey (${src}); ${fix//\`/}"
      opt_report "- **WARNING** \`${root}\`: sessions are files in \`${p}\`, not Valkey (${src}): ${fix}.  One file per guest visit; a flood can exhaust a tmpfs /tmp, and file locks serialise a member's parallel requests."
    fi
  done < <(nginx_chevereto_roots "$target" 2>/dev/null)
  return 0
}

# ---------------------------------------------------------------------------
# Application cache wiring (1.22.5): which WordPress, XenForo and Chevereto
# configs use this cache, over the socket or TCP, and whether they share it
# safely.  The scan itself only reads; since 1.22.28
# valkey_socket_migrate_apps moves the TCP users it finds to the socket.
# ---------------------------------------------------------------------------
# 0 when VALUE (host, host:port, [::1]:port, tcp://..., redis://...) names
# this host's cache over TCP loopback: 127.0.0.1, localhost or ::1 on port
# 6379 or OUR_PORT (PORT is a separately configured port; empty = default).
valkey_loopback_endpoint() { # value port our_port
  local v=${1,,} p=${2:-} our=${3:-6379} host
  v=${v#tcp://}; v=${v#redis://}; v=${v#rediss://}
  v=${v##*@}; v=${v%%/*}; v=${v%%\?*}
  if [[ $v == \[*\]* ]]; then
    host=${v%%]*}; host=${host#[}
    [[ $v == *\]:* && -z $p ]] && p=${v##*]:}
  elif [[ $v == *:*:* ]]; then
    host=$v
  elif [[ $v == *:* ]]; then
    host=${v%%:*}
    [[ -z $p ]] && p=${v#*:}
  else
    host=$v
  fi
  case $host in 127.0.0.1|localhost|::1) ;; *) return 1 ;; esac
  p=${p//[[:space:]\'\"]/}
  [[ -z $p || $p == 6379 || $p == "$our" ]]
}

# 0 when VALUE is a Unix socket endpoint (an absolute path or unix://).
valkey_socket_endpoint() {
  [[ $1 == /* || $1 == unix://* || $1 == unix:/* ]]
}

# First define('NAME', value) of a wp-config.php, quotes stripped.
valkey_wp_define() { # file name
  sed -nE "s/^[[:space:]]*define[[:space:]]*\([[:space:]]*['\"]$2['\"][[:space:]]*,[[:space:]]*['\"]?([^'\")]*)['\"]?[[:space:]]*\).*/\1/p" "$1" 2>/dev/null \
    | head -n1 | sed -E 's/[[:space:]]+$//' || true
}

# Last 'KEY' => 'value' of a Chevereto app/env.php (comments ignored).
valkey_chev_env() { # live-text key
  sed -nE "s/.*['\"]$2['\"][[:space:]]*=>[[:space:]]*['\"]?([^'\",]*)['\"]?.*/\1/p" <<<"$1" | tail -n1 || true
}

# Transport of one endpoint value for the conservative scans below: socket
# for a path or unix://, remote for a non-loopback host, else tcp.
valkey_endpoint_transport() { # value our_port
  local v=${1//\\/}
  if [[ $v == *.sock* ]] || valkey_socket_endpoint "$v"; then printf 'socket'
  elif [[ -z $v ]] || valkey_loopback_endpoint "$v" "" "${2:-6379}"; then printf 'tcp'
  elif [[ $v =~ ^(tcp://|redis://)?(127\.0\.0\.1|localhost|\[?::1\]?)(:|$) ]]; then printf 'other'
  else printf 'remote'
  fi
}

# W3 Total Cache (1.22.5 F3/F11): wp-content/w3tc-config/*.php with an
# object/page/database/fragment cache engine set to redis.  tcp unless every
# *.redis.servers entry is a socket; "none" when W3TC is configured without
# Redis; empty when there is no W3TC config.  Both storage forms count: the
# PHP array ('key' => value) and the `<?php exit; ?>` + JSON that W3TC
# 0.9.5+ writes ("key": value; split at commas so a one-line JSON works).
valkey_w3tc_transport() { # wp-root our_port
  local f seen=0 hasr=0 t="" v vt
  for f in "$1"/wp-content/w3tc-config/*.php; do
    [[ -f $f ]] || continue
    seen=1
    grep -qiE "\.engine['\"][[:space:]]*(=>|:)[[:space:]]*['\"]redis['\"]" "$f" 2>/dev/null || continue
    hasr=1
    while IFS= read -r v; do
      [[ -n $v ]] || continue
      vt=$(valkey_endpoint_transport "$v" "${2:-6379}")
      if [[ $vt == tcp ]]; then t=tcp
      elif [[ $vt == socket && -z $t ]]; then t=socket
      fi
    done < <(tr ',' '\n' < "$f" 2>/dev/null | awk '/redis\.servers/ { on = 1 } on { print } on && /[]);]/ { on = 0 }' \
               | sed -E "s/^.*redis\.servers['\"][[:space:]]*(=>|:)//" | sed -nE "s/.*['\"]([^'\"]+)['\"].*/\1/p" || true)
  done
  (( seen )) || return 0
  if (( ! hasr )); then printf 'none'; return 0; fi
  printf '%s' "${t:-tcp}"
}

# LiteSpeed Cache: wp-content/.litespeed_conf.dat (JSON) with its object
# cache on Redis ("object-kind": true, or a redis mention).  socket when
# "object-host" is a path, else tcp; "none" for Memcached or object cache
# off; empty when there is no such file.
valkey_litespeed_transport() { # wp-root
  local f=$1/wp-content/.litespeed_conf.dat txt host
  [[ -f $f ]] || return 0
  txt=$(tr -d '\\\n' < "$f" 2>/dev/null || true)
  if [[ $txt =~ \"object\"[[:space:]]*:[[:space:]]*(false|0|\"0\") ]] \
     || ! [[ ${txt,,} =~ \"object-kind\"[[:space:]]*:[[:space:]]*(true|1|\"1\")|redis ]]; then
    printf 'none'; return 0
  fi
  host=$(sed -nE 's/.*"object-host"[[:space:]]*:[[:space:]]*"([^"]*)".*/\1/p' <<<"$txt" | head -n1 || true)
  if [[ -n $host ]] && [[ $host == /* || $host == *.sock* || $host == unix:* ]]; then printf 'socket'; else printf 'tcp'; fi
}

# The live $config['cache'] statements of a XenForo src/config.php (comment
# lines dropped; multi-line array literals followed to their ';').
valkey_xf_cache_text() { # config.php
  sed -E '/^[[:space:]]*(\/\/|#|\/\*|\*)/d' "$1" 2>/dev/null | awk '
    /\$config\[[\047"]cache[\047"]\]/ { on = 1 }
    on { print; if ($0 ~ /;[[:space:]]*((\/\/|#).*)?$/) on = 0 }' || true
}

# PHP session handlers on this cache (F13/F19): session.save_handler =
# redis in php.ini, conf.d/*.ini or an FPM pool (php_value[...] and
# php_admin_value[...] forms), for every PHP under /etc/php.  One
# "FILE<TAB>TRANSPORT" per file: socket for unix:// or a path, tcp for
# tcp:// or a schemeless loopback save_path (or none in that file),
# remote otherwise.
valkey_php_session_scan() { # our_port
  local our=${1:-6379} etc=${VALKEY_SCAN_PHP_ETC:-${PHP_BUILD_ETC:-/etc/php}} f path e t tt
  for f in "$etc"/*/fpm/php.ini "$etc"/*/cli/php.ini "$etc"/*/fpm/conf.d/*.ini "$etc"/*/cli/conf.d/*.ini "$etc"/*/fpm/pool.d/*.conf; do
    [[ -f $f ]] || continue
    grep -qiE '^[[:space:]]*(php_(admin_)?value\[)?session\.save_handler\]?[[:space:]]*=[[:space:]]*"?redis' "$f" 2>/dev/null || continue
    path=$(sed -nE 's/^[[:space:]]*(php_(admin_)?value\[)?session\.save_path\]?[[:space:]]*=[[:space:]]*"?([^";]*)"?.*/\3/p' "$f" 2>/dev/null | tail -n1 || true)
    t=""
    if [[ -z $path ]]; then
      t=tcp
    else
      while IFS= read -r e; do
        e=${e%%\?*}; e=${e//[[:space:]]/}
        [[ -n $e ]] || continue
        tt=$(valkey_endpoint_transport "$e" "$our")
        case $tt in
          tcp) t=tcp ;;
          socket) [[ $t == tcp ]] || t=socket ;;
          *) [[ -n $t ]] || t=remote ;;
        esac
      done < <(tr ',' '\n' <<<"$path")
    fi
    printf '%s\t%s\n' "$f" "${t:-tcp}"
  done
  return 0
}

# One record per application cache user, tab-separated:
#   APP  FILE  TRANSPORT  FLAGS
# APP wordpress|xenforo|chevereto-cache|chevereto-sessions; TRANSPORT
# socket|tcp|remote; FLAGS a space list: noprefix (WordPress without
# WP_REDIS_PREFIX/WP_CACHE_KEY_SALT), noscheme (WP_REDIS_PATH without
# WP_REDIS_SCHEME 'unix': the Redis Object Cache drop-in then still
# connects over TCP), nonamespace (XenForo without
# $config['cache']['namespace']), sessions (XenForo sessions in the cache).
# A WordPress with a Redis drop-in and no endpoint uses the plugin default
# 127.0.0.1:6379 (tcp).  OUR_PORT is this cache's TCP port.
valkey_app_cache_scan() { # our_port
  local our=${1:-6379} conf root dropin path host port scheme t flags live v w3 lsc xtext
  while IFS= read -r conf; do
    [[ -n $conf && -f $conf ]] || continue
    case $conf in */backup/*|*/mysql_database/*|*/logs/*) continue ;; esac
    root=${conf%/wp-config.php}; dropin=$root/wp-content/object-cache.php
    path=$(valkey_wp_define "$conf" WP_REDIS_PATH)
    host=$(valkey_wp_define "$conf" WP_REDIS_HOST)
    port=$(valkey_wp_define "$conf" WP_REDIS_PORT)
    scheme=$(valkey_wp_define "$conf" WP_REDIS_SCHEME)
    # W3 Total Cache and LiteSpeed Cache keep their Redis endpoint outside
    # wp-config.php; any other object-cache.php drop-in that is not
    # recognisably on the socket counts as a TCP user (1.22.5 F3/F11).
    w3=$(valkey_w3tc_transport "$root" "$our")
    lsc=$(valkey_litespeed_transport "$root")
    if ! { [[ -f $dropin ]] && grep -qi redis "$dropin" 2>/dev/null; } \
       && ! grep -qE "^[[:space:]]*define[[:space:]]*\([[:space:]]*['\"]WP_REDIS_" "$conf" 2>/dev/null; then
      if [[ $w3 == tcp || $lsc == tcp ]]; then t=tcp
      elif [[ $w3 == socket || $lsc == socket ]]; then t=socket
      elif [[ -f $dropin && $w3 != none && $lsc != none ]]; then t=tcp
      else continue
      fi
      printf 'wordpress\t%s\t%s\t\n' "$conf" "$t"
      continue
    fi
    flags=""
    grep -qE "WP_REDIS_PREFIX|WP_CACHE_KEY_SALT|['\"]prefix['\"][[:space:]]*=>" "$conf" 2>/dev/null || flags+=" noprefix"
    if grep -qE "^[[:space:]]*define[[:space:]]*\([[:space:]]*['\"]WP_REDIS_(CONFIG|SERVERS|SHARDS|CLUSTER)['\"]" "$conf" 2>/dev/null; then
      # A bare 'host:port' server entry is TCP too; anything not
      # recognisably a socket or another host counts as TCP (F19).
      if grep -qiE "(['\"]host['\"][[:space:]]*=>[[:space:]]*['\"](127\.0\.0\.1|localhost|::1)['\"])|(tcp://(127\.0\.0\.1|localhost|\[::1\]))|(['\"](tcp://)?(127\.0\.0\.1|localhost|\[::1\]):[0-9]+['\"])" "$conf" 2>/dev/null; then t=tcp
      elif grep -qE "\.sock['\"]|unix://" "$conf" 2>/dev/null; then t=socket
      elif grep -qiE "(['\"]host['\"][[:space:]]*=>[[:space:]]*['\"][^'\"/]+['\"])|(tcp://[a-z0-9])|(['\"][a-z0-9.-]+:[0-9]+['\"])" "$conf" 2>/dev/null; then t=remote
      else t=tcp
      fi
    elif [[ -n $path && ${scheme,,} == unix ]]; then
      t=socket
    elif [[ -n $path ]]; then
      if [[ -f $dropin ]] && grep -q 'Redis Object Cache' "$dropin" 2>/dev/null; then
        t=tcp; flags+=" noscheme"
      else
        t=socket
      fi
    elif [[ ${scheme,,} == unix ]] || valkey_socket_endpoint "$host"; then
      t=socket
    elif [[ -z $host ]] || valkey_loopback_endpoint "$host" "$port" "$our"; then
      t=tcp
    else
      t=remote
    fi
    [[ $w3 == tcp || $lsc == tcp ]] && t=tcp
    printf 'wordpress\t%s\t%s\t%s\n' "$conf" "$t" "${flags# }"
  done < <(app_find_wordpress_configs 2>/dev/null || true)
  while IFS= read -r conf; do
    [[ -n $conf && -f $conf ]] || continue
    case $conf in */backup/*|*/mysql_database/*|*/logs/*) continue ;; esac
    # Any live $config['cache'] form that mentions Redis counts: the
    # scalar provider line, the array form and per-context providers
    # ($config['cache']['context'][...]['provider']); only an explicit
    # enabled = false skips the board (1.22.5 F19).
    xtext=$(valkey_xf_cache_text "$conf")
    grep -qi redis <<<"$xtext" || continue
    v=$(grep -oiE "\[['\"]enabled['\"]\][[:space:]]*=[[:space:]]*[a-z0-9]+|['\"]enabled['\"][[:space:]]*=>[[:space:]]*[a-z0-9]+" <<<"$xtext" \
          | tail -n1 | sed -E 's/.*[=>][[:space:]]*//' || true)
    [[ ${v,,} == false || $v == 0 ]] && continue
    host=$(xf_cache_host_from_config "$conf")
    port=$(xf_cache_port_from_config "$conf")
    flags=""
    grep -qE "^[[:space:]]*\\\$config\[['\"]cache['\"]\]\[['\"]namespace['\"]\][[:space:]]*=" "$conf" 2>/dev/null || flags+=" nonamespace"
    v=$(sed -nE "s/^[[:space:]]*\\\$config\[['\"]cache['\"]\]\[['\"]sessions['\"]\][[:space:]]*=[[:space:]]*([a-zA-Z0-9]+).*/\1/p" "$conf" 2>/dev/null | tail -n1 || true)
    [[ ${v,,} == true || $v == 1 ]] && flags+=" sessions"
    # Socket only when the cache config names a .sock/unix endpoint and no
    # loopback host; a non-loopback host alone is another server; else tcp.
    if grep -qiE "['\"](tcp://)?(127\.0\.0\.1|localhost|::1|\[::1\])(:[0-9]+)?['\"]" <<<"$xtext"; then t=tcp
    elif grep -qiE "\.sock|unix:" <<<"$xtext"; then t=socket
    elif [[ -n $host ]] && ! valkey_loopback_endpoint "$host" "$port" "$our"; then t=remote
    else t=tcp
    fi
    printf 'xenforo\t%s\t%s\t%s\n' "$conf" "$t" "${flags# }"
  done < <(app_find_xenforo_configs 2>/dev/null || true)
  while IFS= read -r root; do
    [[ -n $root && -f $root/app/env.php ]] || continue
    conf=$root/app/env.php
    live=$(sed -E '/^[[:space:]]*(\/\/|#|\/\*|\*)/d' "$conf" 2>/dev/null || true)
    if [[ $(valkey_chev_env "$live" CHEVERETO_CACHE_DRIVER) == redis ]]; then
      host=$(valkey_chev_env "$live" CHEVERETO_CACHE_HOST)
      port=$(valkey_chev_env "$live" CHEVERETO_CACHE_PORT)
      if valkey_socket_endpoint "$host"; then t=socket
      elif [[ -z $host ]] || valkey_loopback_endpoint "$host" "$port" "$our"; then t=tcp
      else t=remote
      fi
      printf 'chevereto-cache\t%s\t%s\t\n' "$conf" "$t"
    fi
    if [[ $(valkey_chev_env "$live" CHEVERETO_SESSION_SAVE_HANDLER) == redis ]]; then
      path=$(valkey_chev_env "$live" CHEVERETO_SESSION_SAVE_PATH)
      if valkey_socket_endpoint "$path"; then t=socket
      elif [[ -z $path ]] || valkey_loopback_endpoint "$path" "" "$our"; then t=tcp
      else t=remote
      fi
      printf 'chevereto-sessions\t%s\t%s\t\n' "$conf" "$t"
    fi
  done < <(nginx_chevereto_roots /etc/nginx 2>/dev/null || true)
  while IFS=$'\t' read -r conf t; do
    [[ -n $conf ]] && printf 'php-sessions\t%s\t%s\t\n' "$conf" "$t"
  done < <(valkey_php_session_scan "$our")
  # Pingvin Share (1.22.28): backend/.env CACHE_REDIS_URL with
  # CACHE_REDIS_ENABLED=true.  FLAGS nosocket: this Pingvin build cannot
  # reach a Unix socket (node-redis parses redis:// only; the socket support
  # ships as dist/src/cache/redisOptions.util.js).
  while IFS= read -r conf; do
    [[ -n $conf ]] || continue
    [[ $(valkey_env_value "$conf" CACHE_REDIS_ENABLED) == [Tt][Rr][Uu][Ee] ]] || continue
    v=$(valkey_env_value "$conf" CACHE_REDIS_URL)
    [[ -n $v ]] || continue
    t=$(valkey_endpoint_transport "$v" "$our")
    [[ $t == other ]] && t=remote
    flags=""
    [[ -f ${conf%/.env}/dist/src/cache/redisOptions.util.js ]] || flags=nosocket
    printf 'pingvin\t%s\t%s\t%s\n' "$conf" "$t" "$flags"
  done < <(valkey_pingvin_envs)
  return 0
}

# Pingvin Share backend/.env files that set CACHE_REDIS_URL (the package.json
# beside them names Pingvin).  VALKEY_SCAN_PINGVIN_GLOB overrides the places
# looked at (tests).
valkey_pingvin_envs() {
  local f
  # shellcheck disable=SC2086  # the glob list expands on purpose
  for f in ${VALKEY_SCAN_PINGVIN_GLOB:-/var/www/*/backend/.env /var/www/*/*/backend/.env /opt/*/backend/.env /srv/*/backend/.env}; do
    [[ -f $f ]] || continue
    grep -qE '^[[:space:]]*CACHE_REDIS_URL=' "$f" 2>/dev/null || continue
    grep -qi pingvin "${f%/.env}/package.json" 2>/dev/null || continue
    printf '%s\n' "$f"
  done
}

# Last KEY=value of a dotenv file, surrounding quotes and spaces stripped.
valkey_env_value() { # file key
  sed -nE "s/^[[:space:]]*(export[[:space:]]+)?$2[[:space:]]*=[[:space:]]*//p" "$1" 2>/dev/null | tail -n1 \
    | sed -E "s/[[:space:]]+\$//; s/^\"(.*)\"\$/\\1/; s/^'(.*)'\$/\\1/" || true
}

# ---------------------------------------------------------------------------
# Socket-only Valkey (1.22.28).  The applications this script knows that
# reach the cache over loopback TCP are moved to its Unix socket before the
# TCP decision, so the port can close:
#   WordPress   Redis Object Cache: WP_REDIS_SCHEME 'unix' + WP_REDIS_PATH
#   XenForo     $config['cache'] host/server -> the socket, port -> 0
#   Chevereto   CHEVERETO_CACHE_HOST/PORT, CHEVERETO_SESSION_SAVE_PATH
#   PHP         session.save_path (php.ini, conf.d, FPM pools) -> unix://
#   Pingvin     CACHE_REDIS_URL -> unix://SOCKET (builds with socket support)
# Each file is copied first to VALKEY_SOCKET_BACKUP_ROOT/<UTC time>/<path>
# and rewritten in place (`cat >`, so inode, owner and mode stay).  PHP
# files must pass `php -l` (FPM pools `php-fpm -t`), and a re-scan must read
# the file as socket, else the copy goes back.  PHP-FPM reloads once after
# PHP edits; a Pingvin backend restarts and must come back on the socket
# (else its .env goes back and it restarts on TCP).  What is not moved (W3
# Total Cache, LiteSpeed Cache, WP_REDIS_SERVERS/CONFIG arrays, unknown
# drop-ins, a Pingvin without socket support, a missing save_path) keeps
# TCP open for that run, with a warning naming the file (valkey_tcp_decide).
# ---------------------------------------------------------------------------
VALKEY_SOCKET_BACKUP_ROOT=${VALKEY_SOCKET_BACKUP_ROOT:-/var/backups/setup-valkey-socket}
VALKEY_SOCKET_BACKUP_DIR=""
VALKEY_SOCKET_MOVED=0
VALKEY_SOCKET_NOTES=()

valkey_socket_backup() { # file
  local f=$1 d
  [[ -n $VALKEY_SOCKET_BACKUP_DIR ]] || VALKEY_SOCKET_BACKUP_DIR="${VALKEY_SOCKET_BACKUP_ROOT}/$(date -u +%Y%m%d-%H%M%S)"
  d=${VALKEY_SOCKET_BACKUP_DIR}${f%/*}
  install -d -m 700 "$d" 2>/dev/null && cp -a -- "$f" "$d/"
}

valkey_socket_restore() { # file
  local b=${VALKEY_SOCKET_BACKUP_DIR}$1
  [[ -n $VALKEY_SOCKET_BACKUP_DIR && -f $b ]] && cat -- "$b" > "$1"
}

# Dry-run preview of valkey_socket_migrate_apps: socket only, and the TCP
# users the run would move or leave (read-only; the real run's checks still
# decide).
valkey_socket_plan() {
  local port app file t flags any=0
  port=$(valkey_conf_tcp_port /etc/valkey/valkey.conf 2>/dev/null)
  printf '  Valkey: socket only (port 0); loopback-TCP users this run moves to the socket first:\n'
  while IFS=$'\t' read -r app file t flags; do
    [[ $t == tcp ]] || continue
    any=1
    case $app in
      pingvin)
        if [[ " $flags " == *" nosocket "* ]]; then
          printf '    %s %s: stays on TCP (this Pingvin build has no Unix socket support; update Pingvin)\n' "$app" "$file"
        else
          printf '    %s %s: CACHE_REDIS_URL -> unix:// and its backend restarts\n' "$app" "$file"
        fi ;;
      wordpress) printf '    %s %s: WP_REDIS_SCHEME unix + WP_REDIS_PATH when it uses the Redis Object Cache drop-in (else stays on TCP, named)\n' "$app" "$file" ;;
      *) printf '    %s %s\n' "$app" "$file" ;;
    esac
  done < <(valkey_app_cache_scan "${port:-6379}")
  (( any )) || printf '    none found in the application configs\n'
}

# www-data and every PHP-FPM pool user (`user =` in pool.d/*.conf of every
# PHP under /etc/php) join GROUP, the socket's group.  0 when one was added
# (running workers then need a reload to get it).
valkey_ensure_pool_groups() { # group
  local g=$1 etc=${VALKEY_SCAN_PHP_ETC:-${PHP_BUILD_ETC:-/etc/php}} u added=1
  getent group "$g" >/dev/null 2>&1 || return 1
  while IFS= read -r u; do
    [[ -n $u && $u != root ]] || continue
    id -u "$u" >/dev/null 2>&1 || continue
    id -nG "$u" 2>/dev/null | tr ' ' '\n' | grep -qx "$g" && continue
    if usermod -aG "$g" "$u" 2>/dev/null; then
      added=0
      opt_report "  - \`${u}\` joined the \`${g}\` group (socket access)"
    else
      VALKEY_SOCKET_NOTES+=("could not add ${u} to the ${g} group: its PHP workers cannot open the socket")
    fi
  done < <({ printf 'www-data\n'
             sed -nE 's/^[[:space:]]*user[[:space:]]*=[[:space:]]*"?([A-Za-z0-9._-]+)"?.*/\1/p' "$etc"/*/fpm/pool.d/*.conf 2>/dev/null; } | sort -u)
  return "$added"
}

# Write NEW over FILE in place when they differ; 1 when nothing changed.
valkey_socket_put() { # file new
  cmp -s -- "$1" "$2" && return 1
  cat -- "$2" > "$1"
}

# 0 when a PHP file parses (no PHP CLI: nothing to check with, 0).
valkey_php_lint() { # file
  local php
  php=$(php_cli_path 2>/dev/null) || return 0
  "$php" -l "$1" >/dev/null 2>&1
}

# WordPress with the Redis Object Cache drop-in and single-line
# WP_REDIS_HOST/PORT/SCHEME/PATH defines (or none: the plugin default
# 127.0.0.1:6379).  The defines are replaced by the socket pair, written
# before "That's all, stop editing" (or the wp-settings.php require).
valkey_socket_fix_wp() { # conf socket our_port
  local conf=$1 sock=$2 our=${3:-6379} root dropin tmp
  root=${conf%/wp-config.php}; dropin=$root/wp-content/object-cache.php
  if ! { [[ -f $dropin ]] && grep -q 'Redis Object Cache' "$dropin" 2>/dev/null; }; then
    VALKEY_SOCKET_WHY="its object cache is not the Redis Object Cache drop-in (W3 Total Cache, LiteSpeed Cache or another plugin keeps its own endpoint)"
    return 1
  fi
  if grep -qE "^[[:space:]]*define[[:space:]]*\([[:space:]]*['\"]WP_REDIS_(CONFIG|SERVERS|SHARDS|CLUSTER|SENTINEL)['\"]" "$conf" 2>/dev/null; then
    VALKEY_SOCKET_WHY="it defines WP_REDIS_SERVERS/CONFIG/SHARDS/CLUSTER (an array this script does not rewrite)"
    return 1
  fi
  if [[ $(valkey_w3tc_transport "$root" "$our") == tcp || $(valkey_litespeed_transport "$root") == tcp ]]; then
    VALKEY_SOCKET_WHY="W3 Total Cache or LiteSpeed Cache also uses Redis over TCP (set its Redis host to the socket in the plugin)"
    return 1
  fi
  if grep -E "define[[:space:]]*\([[:space:]]*['\"]WP_REDIS_(HOST|PORT|SCHEME|PATH)['\"]" "$conf" 2>/dev/null | grep -qvE '\)[[:space:]]*;'; then
    VALKEY_SOCKET_WHY="a WP_REDIS_ define spans several lines"
    return 1
  fi
  if ! grep -qE "That.s all, stop editing|require(_once)?[[:space:](]*ABSPATH[^;]*wp-settings\.php" "$conf" 2>/dev/null; then
    VALKEY_SOCKET_WHY="it has no \"That's all, stop editing\" line or wp-settings.php require to write before"
    return 1
  fi
  tmp=$(tmp_file) || return 1
  SOCK=$sock awk '
    /^[[:space:]]*define[[:space:]]*\([[:space:]]*[\047"]WP_REDIS_(HOST|PORT|SCHEME|PATH)[\047"]/ { next }
    !done && (/That.s all, stop editing/ || /require(_once)?[[:space:](]*ABSPATH[^;]*wp-settings\.php/) {
      print "define( \047WP_REDIS_SCHEME\047, \047unix\047 ); // setup.sh: Valkey runs socket-only"
      print "define( \047WP_REDIS_PATH\047, \047" ENVIRON["SOCK"] "\047 );"
      done = 1
    }
    { print }' "$conf" > "$tmp"
  valkey_socket_put "$conf" "$tmp"
  rm -f "$tmp"
  if ! valkey_php_lint "$conf"; then
    VALKEY_SOCKET_WHY="the rewritten file did not pass php -l"
    return 2
  fi
  return 0
}

# XenForo src/config.php: inside the live $config['cache'] statements a
# loopback 'host'/'server' becomes the socket and the cache port becomes 0.
valkey_socket_fix_xf() { # conf socket our_port
  local conf=$1 tmp
  tmp=$(tmp_file) || return 1
  SOCK=$2 OUR=${3:-6379} perl -ne '
    my $s = $ENV{SOCK}; my $o = $ENV{OUR};
    if (/^\s*(\/\/|#|\/\*|\*)/) { print; next }
    $on = 1 if /\$config\[[\x27"]cache[\x27"]\]/;
    if ($on) {
      s/(([\x27"])(?:host|server)\2\s*(?:\]\s*=|=>)\s*)([\x27"])(?:tcp:\/\/)?(?:127\.0\.0\.1|localhost|\[?::1\]?)(?::(?:6379|$o))?\3/${1}\x27${s}\x27/g;
      s/(([\x27"])port\2\s*(?:\]\s*=|=>)\s*)([\x27"]?)(?:6379|$o)\3(?![0-9])/${1}0/g;
      $on = 0 if /;\s*((\/\/|#).*)?$/;
    }
    print;' "$conf" > "$tmp" || { rm -f "$tmp"; return 1; }
  valkey_socket_put "$conf" "$tmp"
  rm -f "$tmp"
  if ! valkey_php_lint "$conf"; then
    VALKEY_SOCKET_WHY="the rewritten file did not pass php -l"
    return 2
  fi
  return 0
}

# Chevereto app/env.php: the cache host/port and the Redis session path.
valkey_socket_fix_chev() { # env.php socket our_port
  local conf=$1 tmp
  tmp=$(tmp_file) || return 1
  SOCK=$2 OUR=${3:-6379} perl -ne '
    my $s = $ENV{SOCK}; my $o = $ENV{OUR};
    if (/^\s*(\/\/|#|\/\*|\*)/) { print; next }
    s/(([\x27"])CHEVERETO_CACHE_HOST\2\s*=>\s*)([\x27"])(?:tcp:\/\/)?(?:127\.0\.0\.1|localhost|\[?::1\]?)(?::(?:6379|$o))?\3/${1}\x27${s}\x27/g;
    s/(([\x27"])CHEVERETO_CACHE_PORT\2\s*=>\s*)([\x27"]?)(?:6379|$o)\3(?![0-9])/${1}\x270\x27/g;
    s/(([\x27"])CHEVERETO_SESSION_SAVE_PATH\2\s*=>\s*([\x27"]))(?:tcp:\/\/)?(?:127\.0\.0\.1|localhost|\[::1\])(?::(?:6379|$o))?(?=[?\x27"])/${1}unix:\/\/${s}/g;
    print;' "$conf" > "$tmp" || { rm -f "$tmp"; return 1; }
  valkey_socket_put "$conf" "$tmp"
  rm -f "$tmp"
  if ! valkey_php_lint "$conf"; then
    VALKEY_SOCKET_WHY="the rewritten file did not pass php -l"
    return 2
  fi
  return 0
}

# PHP session.save_path (php.ini, conf.d/*.ini, FPM pool php_value forms):
# each loopback endpoint of this cache becomes unix://SOCKET (the query,
# e.g. ?database=1&prefix=..., stays).  An FPM pool must pass php-fpm -t.
valkey_socket_fix_phpsess() { # file socket our_port
  local conf=$1 tmp v
  tmp=$(tmp_file) || return 1
  SOCK=$2 OUR=${3:-6379} perl -ne '
    my $s = $ENV{SOCK}; my $o = $ENV{OUR};
    if (/^(\s*(?:php_(?:admin_)?value\[)?session\.save_path\]?\s*=\s*"?)(.*)$/s) {
      my ($h, $v) = ($1, $2);
      $v =~ s/(^|,)\s*(?:tcp:\/\/)?(?:127\.0\.0\.1|localhost|\[::1\])(?::(?:6379|$o))?(?=[?,"\s;]|$)/${1}unix:\/\/${s}/g;
      $_ = $h . $v;
    }
    print;' "$conf" > "$tmp" || { rm -f "$tmp"; return 1; }
  valkey_socket_put "$conf" "$tmp"
  rm -f "$tmp"
  v=$(sed -nE 's#^.*/php/([0-9]+\.[0-9]+)/fpm/.*#\1#p' <<<"$conf")
  if [[ -n $v ]] && ! php_fpm_test "$v" >/dev/null 2>&1; then
    VALKEY_SOCKET_WHY="php-fpm ${v} -t failed on the rewritten file"
    return 2
  fi
  return 0
}

# The CACHE_REDIS_URL a Pingvin with socket support gets for a loopback
# redis://[user:pass@]host[:port][/db] value: unix://[user:pass@]SOCKET[?db=N].
valkey_pingvin_socket_url() { # url socket
  local v=${1#*://} auth="" db=""
  if [[ $v == *@* ]]; then auth=${v%@*}@; v=${v##*@}; fi
  if [[ $v == */* ]]; then db=${v#*/}; db=${db%%\?*}; fi
  v="unix://${auth}$2"
  [[ $db =~ ^[0-9]+$ && $db != 0 ]] && v+="?db=${db}"
  printf '%s' "$v"
}

valkey_socket_fix_pingvin() { # .env socket
  local conf=$1 url new tmp
  if [[ ! -f ${conf%/.env}/dist/src/cache/redisOptions.util.js ]]; then
    VALKEY_SOCKET_WHY="this Pingvin build cannot reach a Unix socket (node-redis parses redis:// only); update Pingvin to a build with Unix socket support (CACHE_REDIS_URL=unix://...)"
    return 1
  fi
  url=$(valkey_env_value "$conf" CACHE_REDIS_URL)
  new=$(valkey_pingvin_socket_url "$url" "$2")
  tmp=$(tmp_file) || return 1
  NEW=$new awk '/^[[:space:]]*(export[[:space:]]+)?CACHE_REDIS_URL[[:space:]]*=/ { print "CACHE_REDIS_URL=" ENVIRON["NEW"]; next } { print }' "$conf" > "$tmp"
  valkey_socket_put "$conf" "$tmp"
  rm -f "$tmp"
  return 0
}

# systemd services that load ENV (EnvironmentFile=) or run in its directory
# (Pingvin's backend also reads .env from its working directory).
valkey_units_for_env() { # env-file
  local f=$1 u ef wd
  while read -r u _; do
    [[ $u == *.service ]] || continue
    ef=$(systemctl show -p EnvironmentFiles --value "$u" 2>/dev/null || true)
    wd=$(systemctl show -p WorkingDirectory --value "$u" 2>/dev/null || true)
    if [[ $ef == *"$f "* || $ef == *"$f" || $wd == "${f%/.env}" ]]; then printf '%s\n' "$u"; fi
  done < <(systemctl list-units --type=service --state=active --no-legend --plain 2>/dev/null || true)
}

# 0 when a process of UNIT holds a connection to the server's Unix socket
# SOCKET: `ss -Hx` lists the server side of each accepted connection as
# "u_str ESTAB RECVQ SENDQ SOCKET INODE * PEER-INODE" (PEER-INODE = the
# client's socket); the client inodes are matched
# against the unit's processes' file descriptors.
valkey_unit_on_socket() { # unit socket
  local cg pid peers fd l cgr=${VALKEY_CGROUP_ROOT:-/sys/fs/cgroup} proc=${VALKEY_PROC_ROOT:-/proc}
  cg=$(systemctl show -p ControlGroup --value "$1" 2>/dev/null || true)
  [[ -n $cg && -r ${cgr}${cg}/cgroup.procs ]] || return 1
  peers=" $(ss -Hx 2>/dev/null | awk -v s="$2" '$5 == s && $8 ~ /^[0-9]+$/ && $8 != "0" { printf "%s ", $8 }') "
  [[ $peers == "  " ]] && return 1
  while read -r pid; do
    for fd in "$proc/$pid"/fd/*; do
      l=$(readlink "$fd" 2>/dev/null) || continue
      [[ $l == socket:\[*\] ]] || continue
      l=${l#socket:[}; l=${l%]}
      [[ $peers == *" $l "* ]] && return 0
    done
  done < "${cgr}${cg}/cgroup.procs"
  return 1
}

# Restart the Pingvin backends that read ENV and wait (VALKEY_PINGVIN_WAIT,
# 180 s: Pingvin runs its Prisma migrations at start) until each is active
# with a connection on SOCKET.  1 when one does not come back on it.
VALKEY_PINGVIN_UNITS=()
valkey_pingvin_restart_on_socket() { # env socket
  local u ok=0 i units
  VALKEY_PINGVIN_UNITS=()
  units=$(valkey_units_for_env "$1")
  if [[ -z $units ]]; then
    VALKEY_SOCKET_WHY="no running service loads ${1} (restart the Pingvin backend by hand)"
    return 0
  fi
  while IFS= read -r u; do
    [[ -n $u ]] || continue
    VALKEY_PINGVIN_UNITS+=("$u")
    systemctl restart "$u" 2>/dev/null || { VALKEY_SOCKET_WHY="${u} failed to restart"; return 1; }
    ok=0
    for (( i = 0; i < ${VALKEY_PINGVIN_WAIT:-180}; i += 3 )); do
      if systemctl is-active --quiet "$u" 2>/dev/null && valkey_unit_on_socket "$u" "$2"; then ok=1; break; fi
      sleep 3
    done
    (( ok )) || { VALKEY_SOCKET_WHY="${u} did not connect to ${2} within ${VALKEY_PINGVIN_WAIT:-180} s after its restart"; return 1; }
    opt_report "  - ${u} restarted: connected to \`${2}\`"
  done <<<"$units"
  return 0
}

# Move every known loopback-TCP user of this cache to SOCKET (see the block
# comment above).  Needs the server answering on SOCKET first: rewriting the
# apps to a socket that is not live would cut them off.  Sets
# VALKEY_SOCKET_MOVED (files moved) and VALKEY_SOCKET_NOTES (warnings).
valkey_socket_migrate_apps() { # kind socket cli our_port
  local kind=$1 sock=$2 cli=$3 our=${4:-6379} app file t flags rc php_edits=0 scan after
  local -a moved=() moved_apps=()
  VALKEY_SOCKET_MOVED=0
  VALKEY_SOCKET_NOTES=()
  if [[ ! -S $sock ]] || ! valkey_pong "$cli" -s "$sock"; then
    VALKEY_SOCKET_NOTES+=("applications were not moved to the socket: \`${sock}\` does not answer yet (the next --optimize moves them)")
    return 0
  fi
  scan=$(valkey_app_cache_scan "$our")
  awk -F'\t' '$3 == "tcp" { f = 1 } END { exit !f }' <<<"$scan" || return 0
  # PHP workers need the socket's group (unixsocketperm 770) BEFORE a
  # config that takes effect on the next request (XenForo, WordPress)
  # points them at it: www-data and every FPM pool user join the group, and
  # PHP-FPM reloads first, since running workers keep their old groups.
  if awk -F'\t' '$3 == "tcp" && $1 != "pingvin" { f = 1 } END { exit !f }' <<<"$scan" \
     && valkey_ensure_pool_groups "$kind"; then
    restart_php_workers_for_group "$kind"
    opt_report "  - PHP-FPM reloaded first: its workers joined the \`${kind}\` group of the socket"
  fi
  opt_report "- Moving applications to the socket \`${sock}\` (backups in \`${VALKEY_SOCKET_BACKUP_ROOT}\`):"
  local -A done_files=()
  while IFS=$'\t' read -r app file t flags; do
    [[ $t == tcp && -n $file && -f $file ]] || continue
    [[ -n ${done_files[$file]:-} ]] && continue
    done_files[$file]=1
    VALKEY_SOCKET_WHY=""
    if ! valkey_socket_backup "$file"; then
      VALKEY_SOCKET_NOTES+=("${app} \`${file}\` kept on TCP: it could not be backed up first")
      continue
    fi
    rc=0
    case $app in
      wordpress) valkey_socket_fix_wp "$file" "$sock" "$our" || rc=$? ;;
      xenforo) valkey_socket_fix_xf "$file" "$sock" "$our" || rc=$? ;;
      chevereto-cache|chevereto-sessions) valkey_socket_fix_chev "$file" "$sock" "$our" || rc=$? ;;
      php-sessions) valkey_socket_fix_phpsess "$file" "$sock" "$our" || rc=$? ;;
      pingvin) valkey_socket_fix_pingvin "$file" "$sock" || rc=$? ;;
      *) rc=1; VALKEY_SOCKET_WHY="no rewrite is known for ${app}" ;;
    esac
    if (( rc == 2 )); then valkey_socket_restore "$file"; fi
    if (( rc )); then
      VALKEY_SOCKET_NOTES+=("${app} \`${file}\` kept on TCP: ${VALKEY_SOCKET_WHY:-it could not be rewritten}")
      continue
    fi
    moved+=("$file"); moved_apps+=("$app")
  done <<<"$scan"
  (( ${#moved[@]} )) || return 0
  # One re-scan proves every rewritten file now reads as socket.
  after=$(valkey_app_cache_scan "$our")
  local i
  for i in "${!moved[@]}"; do
    file=${moved[$i]}; app=${moved_apps[$i]}
    if awk -F'\t' -v f="$file" '$2 == f && $3 == "tcp" { bad = 1 } END { exit !bad }' <<<"$after"; then
      valkey_socket_restore "$file"
      VALKEY_SOCKET_NOTES+=("${app} \`${file}\` kept on TCP: the rewrite did not take (its form is not one this script edits); the original is back")
      unset 'moved[i]'
      continue
    fi
    [[ $app == pingvin ]] || php_edits=1
  done
  if (( php_edits )); then
    restart_php_workers_for_group "$kind"
    opt_report "  - PHP-FPM reloaded: new workers read the socket settings (and OPcache drops the old config)"
  fi
  for i in "${!moved[@]}"; do
    file=${moved[$i]}; app=${moved_apps[$i]}
    if [[ $app == pingvin ]]; then
      VALKEY_SOCKET_WHY=""
      if ! valkey_pingvin_restart_on_socket "$file" "$sock"; then
        valkey_socket_restore "$file"
        # Exactly the units restarted above, also one that did not come back.
        for t in "${VALKEY_PINGVIN_UNITS[@]}"; do systemctl restart "$t" 2>/dev/null || true; done
        VALKEY_SOCKET_NOTES+=("pingvin \`${file}\` kept on TCP: ${VALKEY_SOCKET_WHY:-its backend did not come back on the socket}; the original .env is back and the backend restarted on it")
        continue
      fi
      [[ -n $VALKEY_SOCKET_WHY ]] && VALKEY_SOCKET_NOTES+=("pingvin \`${file}\`: ${VALKEY_SOCKET_WHY}")
    fi
    VALKEY_SOCKET_MOVED=$(( VALKEY_SOCKET_MOVED + 1 ))
    opt_report "  - ${app} \`${file}\` -> \`${sock}\`"
  done
  return 0
}

# Connected clients of the live server that use TCP (not the Unix socket),
# one "addr=... name=... cmd=..." summary per line, plus recent TCP flows on
# PORT in any state but LISTEN (ESTAB, TIME-WAIT: a short-lived PHP or cron
# client leaves one for ~60 s after it closed), as "tcp STATE LOCAL -> PEER"
# (1.22.5 F3/F13).  The client list and ss are sampled up to
# VALKEY_TCP_SAMPLES (3) times VALKEY_TCP_SAMPLE_SLEEP (2) s apart; the
# first hit ends the sampling, and so does a port nothing listens on (no
# TCP client can appear).  The server is asked on its socket; a server whose
# socket is not live yet (an adopted cache that had none: every client it
# has is a TCP client) is asked on loopback PORT, and that CLIENT LIST
# connection itself is left out of the list (its flow may still show in ss:
# such a server keeps TCP, and the next --optimize asks over the socket).
# Prints "NOAUTH" when the server requires AUTH, "UNKNOWN" when ACTIVE (1)
# and the list cannot be read (LOADING, a renamed CLIENT, no client
# binary, no endpoint), nothing for a server that is not active.
# VALKEY_TCP_ESTAB_ONLY=1 (set right after valkey_socket_migrate_apps moved
# applications): only live connections count, since the TIME-WAIT flows the
# moved clients left behind say nothing about who still uses TCP.
valkey_ss_flows() { # port
  command -v ss >/dev/null 2>&1 || return 0
  if [[ ${VALKEY_TCP_ESTAB_ONLY:-0} == 1 ]]; then
    # A single-state filter drops ss's State column: Recv-Q Send-Q Local Peer.
    ss -Htn state established "( sport = :$1 or dport = :$1 )" 2>/dev/null \
      | awk 'NF >= 4 { print "tcp ESTAB " $3 " -> " $4 }' || true
    return 0
  fi
  ss -Htan state all "( sport = :$1 or dport = :$1 )" 2>/dev/null \
    | awk '$1 != "LISTEN" && NF >= 5 { print "tcp " $1 " " $4 " -> " $5 }' || true
}
valkey_ss_listening() { # port
  command -v ss >/dev/null 2>&1 || return 0
  [[ -n $(ss -Htln "( sport = :$1 )" 2>/dev/null || true) ]]
}
valkey_live_tcp_clients() { # cli socket [port] [active]
  local cli=$1 sock=$2 port=${3:-} active=${4:-0} out hits round=0 rounds=${VALKEY_TCP_SAMPLES:-3}
  local -a ep=()
  [[ $port =~ ^[1-9][0-9]*$ ]] || port=""
  if [[ -n $sock && -S $sock ]]; then
    ep=(-s "$sock")
  elif [[ -n $port ]]; then
    ep=(-h 127.0.0.1 -p "$port")
  fi
  [[ -x $cli ]] || cli=$(command -v "$cli" 2>/dev/null || true)
  if [[ -z $cli || ${#ep[@]} -eq 0 ]]; then
    [[ $active == 1 ]] && printf 'UNKNOWN\n'
    return 0
  fi
  while (( round < rounds )); do
    (( round )) && sleep "${VALKEY_TCP_SAMPLE_SLEEP:-2}"
    round=$(( round + 1 ))
    hits=""
    [[ -n $port ]] && hits=$(valkey_ss_flows "$port")
    if [[ $cli == /* ]]; then
      out=$(timeout 5 "$cli" "${ep[@]}" CLIENT LIST 2>/dev/null || true)
    else
      out=$("$cli" "${ep[@]}" CLIENT LIST 2>/dev/null || true)
    fi
    if [[ $out == *NOAUTH* ]]; then printf 'NOAUTH\n'; return 0; fi
    if [[ $active == 1 && $out != *addr=* ]]; then printf 'UNKNOWN\n'; return 0; fi
    out=$(awk '
      {
        a = ""; n = ""; c = ""; f = ""
        for (i = 1; i <= NF; i++) {
          if ($i ~ /^addr=/) a = substr($i, 6)
          else if ($i ~ /^name=/) n = substr($i, 6)
          else if ($i ~ /^cmd=/) c = substr($i, 5)
          else if ($i ~ /^flags=/) f = substr($i, 7)
        }
        # A unix-socket client never has a "/" in a TCP address: Valkey
        # 7.2-9 print it as "/run/valkey/valkey.sock:0" or as
        # "[/run/valkey/valkey.sock:0]:0", and its flags carry U.
        if (a == "" || a ~ /\// || a ~ /^unix/ || f ~ /U/) next
        if (c == "client|list" || c == "client") next
        printf "addr=%s name=%s cmd=%s\n", a, n, c
      }' <<<"$out")
    if [[ -n $out$hits ]]; then
      [[ -n $out ]] && printf '%s\n' "$out"
      [[ -n $hits ]] && printf '%s\n' "$hits"
      return 0
    fi
    [[ -n $port ]] && valkey_ss_listening "$port" || break
  done
  return 0
}

# The socket-only decision (C23, 1.22.5; enforced in 1.22.28).  Sets
# VALKEY_TCP_MODE (socket or tcp, the 8th argument of valkey_apply_config)
# and VALKEY_TCP_NOTES (report lines).  Socket only is the rule: 1.22.28
# removed `--valkey tcp=on` and moves the known applications to the socket
# first (valkey_socket_migrate_apps).  TCP stays open only as a safety net, with
# a WARNING naming the cause, when an operator bind serves other hosts,
# when an application config connects over loopback TCP (WordPress incl.
# W3 Total Cache, LiteSpeed Cache and unknown object-cache drop-ins,
# XenForo, Chevereto, PHP session handlers), when a connected client or a
# recent TCP flow uses the port, or when ACTIVE (6th argument, 1 = the
# unit runs) and its clients cannot be listed.  Otherwise port 0; a server
# that is not active (a fresh install) defaults to it.
VALKEY_TCP_MODE=socket
VALKEY_TCP_NOTES=()
VALKEY_APP_SCAN=""
valkey_tcp_decide() { # conf kind cli socket [tcp-option] [active]
  local conf=$1 kind=$2 cli=$3 socket=$4 active=${6:-0} port bind app file t line users=0 samples
  VALKEY_TCP_MODE=socket
  VALKEY_TCP_NOTES=()
  port=$(valkey_conf_tcp_port "$conf")
  VALKEY_APP_SCAN=$(valkey_app_cache_scan "$port")
  # The 5th argument (the removed tcp option) is ignored.
  bind=$(valkey_conf_operator_bind "$conf")
  if [[ -n $bind ]]; then
    VALKEY_TCP_MODE=tcp
    VALKEY_TCP_NOTES+=("**WARNING**: TCP port ${port} kept: the operator bind \`${bind}\` serves other hosts")
  fi
  while IFS=$'\t' read -r app file t _; do
    [[ $t == tcp ]] || continue
    VALKEY_TCP_MODE=tcp; users=$(( users + 1 ))
    VALKEY_TCP_NOTES+=("**WARNING**: TCP port ${port} kept: ${app} \`${file}\` connects over TCP")
  done <<<"$VALKEY_APP_SCAN"
  # TCP already stays: one live sample is enough for the report.
  samples=${VALKEY_TCP_SAMPLES:-3}
  [[ $VALKEY_TCP_MODE == socket ]] || samples=1
  while IFS= read -r line; do
    [[ -n $line ]] || continue
    VALKEY_TCP_MODE=tcp; users=$(( users + 1 ))
    if [[ $line == NOAUTH ]]; then
      VALKEY_TCP_NOTES+=("**WARNING**: TCP port ${port} kept: the ${kind} server requires AUTH, so its connected clients cannot be checked for TCP use")
    elif [[ $line == UNKNOWN ]]; then
      VALKEY_TCP_NOTES+=("**WARNING**: TCP port ${port} kept: the ${kind} server's connected clients could not be listed (CLIENT LIST failed: loading, renamed or not answering); the next --optimize re-checks")
    elif [[ $line == tcp\ * ]]; then
      VALKEY_TCP_NOTES+=("**WARNING**: TCP port ${port} kept: a recent TCP connection on the port (${line#tcp }); the next --optimize re-checks")
    else
      VALKEY_TCP_NOTES+=("**WARNING**: TCP port ${port} kept: a connected TCP client (${line})")
    fi
  done < <(VALKEY_TCP_SAMPLES=$samples valkey_live_tcp_clients "$cli" "$socket" "$port" "$active" | head -n 10)
  if [[ $VALKEY_TCP_MODE == socket ]]; then
    VALKEY_TCP_NOTES+=("Socket only (port 0): no application config, connected client or recent TCP connection uses TCP")
  elif (( users )); then
    VALKEY_TCP_NOTES+=("Move the configs/clients above to the socket \`${socket}\` by hand (WordPress: WP_REDIS_SCHEME 'unix' + WP_REDIS_PATH, or the socket in W3 Total Cache/LiteSpeed Cache; XenForo: host '${socket}', port 0; Chevereto: CHEVERETO_CACHE_HOST '${socket}', CHEVERETO_CACHE_PORT 0, unix:// session path; PHP sessions: session.save_path = \"unix://${socket}\"; Node clients: a unix:// URL where the client supports it); the next --optimize then closes TCP (port 0)")
  fi
  return 0
}

# What the running server uses instead of the planned maxmemory and policy,
# e.g. "maxmemory 4096mb, not 512mb"; nothing when both match or it does not
# answer.  Valkey and Redis report maxmemory in bytes.
valkey_live_drift() { # max_mb policy cli [endpoint args...]
  local max_mb=$1 policy=$2 cli=$3 live out=""
  shift 3
  live=$("$cli" "$@" CONFIG GET maxmemory 2>/dev/null | tail -n1 || true)
  if [[ $live =~ ^[0-9]+$ ]] && (( live != max_mb * 1048576 )); then
    out="maxmemory $(( live / 1048576 ))mb, not ${max_mb}mb"
  fi
  live=$("$cli" "$@" CONFIG GET maxmemory-policy 2>/dev/null | tail -n1 || true)
  if [[ $live =~ ^(allkeys|volatile)-[a-z]+$|^noeviction$ ]] && [[ $live != "$policy" ]]; then
    out+="${out:+, }policy ${live}, not ${policy}"
  fi
  printf '%s' "$out"
}

# Bring the live TCP listener in line with the file (`port 0` = socket
# only) without a restart (1.22.5).  Valkey 7.2+ accepts CONFIG SET port
# (port 0 closes the listener; connected clients stay); when it is refused
# the restart applies it (non-zero).
valkey_online_port() { # cli conf [endpoint args...]
  local cli=$1 conf=$2 want live
  shift 2
  want=$(awk '$1 == "port" { v = $2 } END { print v }' "$conf" 2>/dev/null || true)
  [[ $want =~ ^[0-9]+$ ]] || return 0
  live=$("$cli" "$@" CONFIG GET port 2>/dev/null | tail -n1 || true)
  [[ $live =~ ^[0-9]+$ ]] || return 0
  [[ $live == "$want" ]] && return 0
  if [[ $("$cli" "$@" CONFIG SET port "$want" 2>/dev/null) == OK ]]; then
    if [[ $want == 0 ]]; then
      opt_report "- TCP port ${live} closed online (socket only; connected TCP clients keep their connection)"
    else
      opt_report "- TCP port ${want} opened online"
    fi
    return 0
  fi
  opt_report "- port ${want} (live ${live}) applies on restart"
  return 1
}

# Copy-on-write headroom of the RDB snapshot fork (1.22.5), report only:
# the worst case copies every page of the dataset (maxmemory) while the
# child writes, on top of what the plan books.  OPT_VALKEY_COW_ROOM_MB is
# the RAM outside every booked service and the 10% OS floor.  Nothing is
# resized: vm.overcommit_memory=1 lets the fork start, and a cache that is
# mostly read during the few seconds of a save copies little.
valkey_cow_report() { # maxmemory_mb
  local max_mb=${1:-0} room=${OPT_VALKEY_COW_ROOM_MB:-}
  [[ $room =~ ^[0-9]+$ && $max_mb =~ ^[0-9]+$ ]] || return 0
  (( ${OPT_MEM_TOTAL_MB:-0} > 0 )) || return 0
  if (( max_mb <= room )); then
    opt_report "- Snapshot fork: worst-case copy-on-write ${max_mb} MB fits the ${room} MB outside the memory plan (OS floor kept)"
  else
    opt_report "- Snapshot fork: worst-case copy-on-write ${max_mb} MB exceeds the ${room} MB outside the memory plan; maxmemory is not cut for it (a save rarely rewrites every page), but watch swap during saves, or lower \`--valkey ram=\` / add RAM"
  fi
}

# B19 (1.22.5) report-only notes on how the applications share the cache.
valkey_app_cache_report() { # socket
  local socket=$1 app file t flags local_users=0
  while IFS=$'\t' read -r app file t flags; do
    [[ $app == wordpress || $app == xenforo ]] || continue
    [[ $t == socket || $t == tcp ]] && local_users=$(( local_users + 1 ))
  done <<<"$VALKEY_APP_SCAN"
  while IFS=$'\t' read -r app file t flags; do
    [[ -n $app ]] || continue
    if (( local_users > 1 )) && [[ " $flags " == *" noprefix "* ]]; then
      opt_report "  WordPress \`${file}\`: ${local_users} sites share this cache and this one sets neither WP_REDIS_PREFIX nor WP_CACHE_KEY_SALT; give each site a unique prefix (\`define('WP_REDIS_PREFIX', 'site1:');\`) so keys cannot collide"
    fi
    if (( local_users > 1 )) && [[ " $flags " == *" nonamespace "* ]]; then
      opt_report "  XenForo \`${file}\`: ${local_users} sites share this cache and this one has no \`\$config['cache']['namespace']\`; set a unique one per site so keys cannot collide"
    fi
    if [[ " $flags " == *" noscheme "* ]]; then
      opt_report "  WordPress \`${file}\`: WP_REDIS_PATH is set without \`define('WP_REDIS_SCHEME', 'unix');\`, so the Redis Object Cache drop-in still connects over TCP; add it"
    fi
    if [[ " $flags " == *" sessions "* ]]; then
      opt_report "  XenForo \`${file}\`: \`\$config['cache']['sessions'] = true\` puts member sessions in this cache: ${VALKEY_SESSIONS_NOTE}"
    fi
  done <<<"$VALKEY_APP_SCAN"
  return 0
}

optimize_valkey_tune() {
  local kind=valkey conf=/etc/valkey/valkey.conf conf_dir=/etc/valkey
  # Our build's client by absolute path (R2.1); valkey-cli on PATH may be
  # missing (/usr/local/bin is not in every PATH).
  local unit=valkey-server cli
  cli=$(opt_valkey_cli)
  local active=0 max_mb policy backlog file_io i
  local conf_before conf_after
  local online_ok=0 live_io="" live_backlog="" k v
  local socket_path group socket_before perm_before perm_after socket_changed=0 group_changed=0
  [[ -f $conf ]] || return 0
  systemctl is-active --quiet "$unit" 2>/dev/null && active=1
  opt_report "## Valkey"
  opt_report "- Active: ${active}; config: \`${conf}\`"
  opt_backup "$conf_dir" "$kind"
  # Reset the shared change tracker so a previous service's restart does not
  # force an unnecessary cache restart on an otherwise unchanged run.
  tune_reset_changes
  max_mb=$(service_mem_mb "$kind")
  backlog=$(effective_backlog)
  # max_mb is final: the memory plan already applied the live-data guard
  # (valkey_guard_maxmemory_mb), so the dry run, the plan summary and this
  # writer cannot disagree.  Only explain the decision here.
  local used_mb=${OPT_VALKEY_LIVE_MB:-0}
  case ${OPT_VALKEY_GUARD:-} in
    full)
      opt_report "- Cache is full (in use=${used_mb}mb of maxmemory=${max_mb}mb, evicting policy): keeping maxmemory=${max_mb}mb; \`--valkey ram=<size>\` grows it"
      ;;
    capped)
      opt_report "- maxmemory capped at ${max_mb}mb (twice the peak use is $(( used_mb * 2 ))mb; add RAM or reduce the working set)"
      ;;
    raised)
      opt_report "- maxmemory raised to ${max_mb}mb (in use=${used_mb}mb; refusing to evict live data)"
      ;;
    shrunk)
      opt_report "- maxmemory lowered from ${OPT_VALKEY_PREV_MB:-0}mb to ${max_mb}mb (data=${used_mb}mb, the larger of used_memory and its peak; target twice that, 128 MB minimum, within the memory plan)"
      ;;
    young)
      opt_report "- maxmemory kept at ${max_mb}mb (in use=${used_mb}mb): the cache started less than a day ago, so its peak has not seen a full day; a run after a day sizes it to twice its peak use (128 MB minimum)"
      ;;
    unmeasured)
      opt_report "- maxmemory kept at ${max_mb}mb: the cache could not be measured (stopped or not answering); a run with it up sizes it to twice its peak use (128 MB minimum)"
      ;;
    explicit)
      # An operator size is written verbatim; say so when it is below the
      # data already stored, because the eviction policy will trim the cache.
      if (( active )); then
        used_mb=$(valkey_live_used_mb 2>/dev/null || echo 0)
        [[ $used_mb =~ ^[0-9]+$ ]] || used_mb=0
        if (( used_mb > max_mb )); then
          opt_report "- maxmemory=${max_mb}mb is the explicit \`--valkey ram=\` size (in use=${used_mb}mb; the eviction policy trims the cache to fit)"
        fi
      fi
      ;;
    *)
      if (( used_mb > 0 )); then
        opt_report "- Peak use=${used_mb}mb; maxmemory=${max_mb}mb (twice the peak, 128 MB minimum, less when the memory plan is tight; a size up to 10% above that is kept)"
      fi
      ;;
  esac
  policy=$(valkey_conf_get "$conf" maxmemory-policy)
  [[ -n $policy ]] || policy=allkeys-lru
  # 1.22.5: noeviction is no longer offered (a full cache failed every
  # write instead of evicting).  A host that still has it moves to the
  # default; sessions are protected by sizing maxmemory, not by the policy.
  # An adopted store whose operator persistence (appendonly yes) is kept
  # holds data, not a cache: it keeps noeviction, so writes fail at
  # maxmemory instead of silently evicting queue or job keys (F2/F17).
  if [[ $policy == noeviction ]]; then
    policy=$(valkey_policy_migrate "$conf" "$policy")
    if [[ $policy == noeviction ]]; then
      opt_report "- maxmemory-policy noeviction kept: this ${kind} keeps operator persistence (appendonly yes) and holds data; allkeys-lru would evict it"
    else
      opt_report "- maxmemory-policy noeviction is no longer supported: migrated to allkeys-lru (${VALKEY_SESSIONS_NOTE})"
    fi
  fi
  # io-threads is always 1 (valkey_tuning_lines).  1.22.5 removed the
  # `--valkey io_threads=N` opt-in; a file an earlier run wrote with more
  # threads moves back here, reported once (the next run reads 1).
  file_io=$(valkey_conf_get "$conf" io-threads)
  if [[ -n $file_io && $file_io != 1 ]]; then
    opt_report "- io-threads ${file_io} reset to 1: the \`--valkey io_threads=\` option was removed in 1.22.5"
  fi
  conf_before=$(file_md5 "$conf")

  # Local PHP should use the Unix socket: it avoids ephemeral-port/TIME_WAIT
  # pressure and was measurably faster for small cache commands.  This is
  # startup-only, so it is applied here and the cache is restarted below.
  socket_path="/run/${kind}/${kind}.sock"
  group=$kind
  socket_before=$(valkey_conf_get "$conf" unixsocket)
  perm_before=$(valkey_conf_get "$conf" unixsocketperm)
  # Keep an operator's existing custom socket path; only add the default when
  # the service has no socket configured.
  if [[ -n $socket_before && $socket_before == /* ]]; then
    socket_path=$socket_before
  fi
  # Socket only (1.22.28): the known applications on loopback TCP move to
  # the socket first (only while the server answers on it), then the port
  # closes unless something still needs it (valkey_tcp_decide).  Right after
  # a move only live connections count, sampled longer so clients that
  # reconnect after the reload or restart are seen.
  local tcp_note
  (( active )) && valkey_socket_migrate_apps "$kind" "$socket_path" "$cli" "$(valkey_conf_tcp_port "$conf")"
  for tcp_note in "${VALKEY_SOCKET_NOTES[@]}"; do opt_report "- **WARNING**: ${tcp_note}"; done
  if (( VALKEY_SOCKET_MOVED > 0 )); then
    VALKEY_TCP_ESTAB_ONLY=1 VALKEY_TCP_SAMPLES=${VALKEY_TCP_SAMPLES_AFTER_MOVE:-5} \
      valkey_tcp_decide "$conf" "$kind" "$cli" "$socket_path" "" "$active"
  else
    valkey_tcp_decide "$conf" "$kind" "$cli" "$socket_path" "" "$active"
  fi
  for tcp_note in "${VALKEY_TCP_NOTES[@]}"; do opt_report "- ${tcp_note}"; done
  # Same writer as the installer: base directives (RDB snapshots, local
  # bind, port, log path, socket) plus the tuning block.
  if ! valkey_apply_config "$conf" "$kind" "$max_mb" "$policy" "$socket_path" adopt "$VALKEY_TCP_MODE"; then
    # The old file is untouched: nothing to apply, nothing to restart.
    opt_report "- FAILED: could not write \`${conf}\` (disk full?); the previous ${kind} configuration stays in effect, no restart"
    return 1
  fi
  if grep -qx '# setup.sh kept operator persistence' "$conf"; then
    opt_report "- Kept the existing persistence settings (\`appendonly yes\`): this ${kind} holds data that must survive a restart"
  fi
  local keep_persist=0
  grep -qx "# setup.sh kept operator persistence" "$conf" && keep_persist=1
  # 1.22.87: under the clean-stop guard only the shutdown snapshot is ever loaded (valkey_rdb_guarded)
  local pguard=() pmode=''
  if valkey_rdb_guarded "$kind"; then pguard=(--guarded); pmode=guarded; fi
  if (( ! keep_persist )) && [[ -n $pmode ]]; then
    opt_report "- Persistence: an RDB snapshot on every clean stop or restart (\`shutdown-on-sigterm save force\`, \`$(valkey_conf_get "$conf" dir)/$(valkey_conf_get "$conf" dbfilename)\`), so the cache and sessions survive restarts, reboots and rebuilds; no periodic snapshots (\`save \"\"\`): only a clean stop's snapshot is ever loaded, so they cost a fork and a full write each for nothing"
  elif (( ! keep_persist )); then
    opt_report "- Persistence: RDB snapshot every 5 minutes when a key changed (\`save ${VALKEY_SAVE_SCHEDULE}\`, \`$(valkey_conf_get "$conf" dir)/$(valkey_conf_get "$conf" dbfilename)\`) and on every clean restart, so the cache and sessions survive restarts, reboots and rebuilds; a failed snapshot never stops writes"
  fi
  if (( ! keep_persist )); then
    opt_report "- Snapshot loaded only after a clean stop: after a crash, an OOM kill, kill -9 or a power loss the ${kind} starts empty (the older snapshot is moved aside to \`$(valkey_conf_get "$conf" dbfilename).unclean-<UTC time>\`, the 2 newest kept), so stale entries never contradict the database; a stop waits at most 300 s for the final save"
  fi
  # A server under the clean-stop guard takes no background snapshot, so it
  # never forks one; only a kept operator schedule does (1.22.100).
  if grep -qx '# setup.sh kept operator persistence' "$conf" || ! valkey_rdb_guarded "$kind"; then
    valkey_cow_report "$max_mb"
  fi
  if grep -qx '# setup.sh kept operator bind' "$conf"; then
    opt_report "- Kept the existing \`bind\` line: this ${kind} serves clients on a non-loopback address"
  fi
  perm_after=$(valkey_conf_get "$conf" unixsocketperm)
  if [[ $socket_before != "$socket_path" || $perm_before != "$perm_after" || $perm_after != 770 ]]; then
    socket_changed=1
  fi
  # A configured socket that is not live (or still has the old permissions)
  # needs a restart.
  if [[ -S $socket_path ]]; then
    [[ $(stat -c '%a' "$socket_path" 2>/dev/null || true) == 770 ]] || socket_changed=1
  else
    socket_changed=1
  fi
  valkey_ensure_www_group "$group" && group_changed=1
  opt_report "- Local socket: \`${socket_path}\` (unixsocketperm 770)"
  opt_report "- Application config (the known forms move to the socket automatically, see above; by hand for the rest):"
  opt_report "  XenForo: \`\$config['cache']['config']['host'] = '${socket_path}'; \$config['cache']['config']['port'] = 0;\`"
  opt_report "  XenForo note: with php-redis and this local socket the XF registry/session cache measured +7-9% authenticated throughput (1.21.23 audit). Keep it when \`redis\` is in \`php -m\`, and use it on multi-node or remote-DB setups."
  opt_report "  XenForo widgets: disabling Members online, Trending content and Featured content on the forum list measured +39% authenticated throughput and 13% smaller HTML; disable them in ACP > Widgets if they are not required."
  opt_report "  WordPress: \`define('WP_REDIS_SCHEME', 'unix'); define('WP_REDIS_PATH', '${socket_path}');\`"
  # Chevereto's default is file sessions in /tmp: PHP's session GC never
  # removes them (measured: a 2-hour-old file survived gc_divisor=1), so
  # /tmp grows by one file per guest visit, and the per-session flock
  # serialises a member's parallel requests.  On the EPYC 24.04 replica
  # (1.22.4) sessions in Valkey took the member explore tier from ~1,500 to
  # 9,466 req/s (p99 300-700 -> 11.7 ms) and uncached guests from ~3,600
  # to 4,418 req/s, and /tmp stopped growing.
  chevereto_session_hint "$socket_path"
  valkey_app_cache_report "$socket_path"
  opt_report "  Laravel/phpredis: \`'host' => '${socket_path}', 'port' => 0\`"
  opt_report "  Test: \`${cli} -s ${socket_path} ping\`"

  conf_after=$(file_md5 "$conf")
  opt_report "- maxmemory=${max_mb}mb, policy=${policy}, maxclients=$(valkey_maxclients), tcp-backlog=${backlog}"

  # Our valkey-server.service (lib/valkey-build.sh) carries
  # LimitNOFILE=524288, LimitCORE=0 and the log tree in ReadWritePaths, so no
  # limits drop-in is written; its drop-in directory is backed up for the
  # restart's rollback.
  opt_backup "/etc/systemd/system/${unit}.service.d" "${kind}-systemd"

  # The running server listens where its current config says.  An adopted
  # config may keep an operator bind/port, so the CLI default (127.0.0.1:6379)
  # is not always this server; the installer pings the socket for the same
  # reason.
  local -a live_ep=()
  [[ -n $socket_before && -S $socket_before ]] && live_ep=(-s "$socket_before")
  # An unchanged file says nothing about the running server: a CONFIG SET by
  # hand, or a run cut off between the file and the SET, left another
  # maxmemory live while every later run said "already optimized" (1.22.100).
  local drift=""
  (( active )) && drift=$(valkey_live_drift "$max_mb" "$policy" "$cli" "${live_ep[@]}")
  [[ -z $drift ]] || opt_report "- The running ${kind} differs from ${conf}: ${drift}; applying online"

  if (( active )) && (( TUNE_DIRTY == 0 )) && [[ -z $drift ]] \
     && [[ $conf_before == "$conf_after" ]] && (( socket_changed == 0 )); then
    if (( group_changed )); then
      restart_php_workers_for_group "$group"
      opt_report "- PHP-FPM restarted to inherit the ${group} group"
    fi
    opt_report "- Restart: skipped (configuration already optimized)"
    return 0
  fi

  # Apply the runtime-settable values to the live process.  A restart
  # empties a cache without persistence and reloads a large snapshot slowly
  # with it, so a tuning run must not restart a busy cache just to add
  # timeout/hz/lazyfree defaults; the snapshot schedule and the port are
  # applied online too (1.22.5).
  local reply refused=""
  if (( active )); then
    online_ok=1
    while read -r k v; do
      [[ -n $k ]] || continue
      if ! reply=$("$cli" "${live_ep[@]}" CONFIG SET "$k" "$v" 2>/dev/null); then
        online_ok=0
        opt_report "- Online \`CONFIG SET ${k} ${v}\` failed; a restart is required"
        break
      fi
      # The CLI exits 0 on an error reply (NOAUTH under requirepass, an option
      # this release does not know): report it, never restart a cache for it.
      [[ $reply == OK ]] || refused+="${refused:+, }${k}"
    done < <(valkey_runtime_settings "$max_mb" "$policy"; (( keep_persist )) || valkey_persist_runtime_settings "$pmode")
    # The running server gets the snapshot schedule before any port change,
    # so a restart that follows still saves on shutdown (F22).
    if (( ! keep_persist )) && ! valkey_live_persist_on "${pguard[@]}" "$cli" "${live_ep[@]}"; then
      opt_report "- **WARNING**: the running ${kind} refused the snapshot settings (CONFIG SET save); a restart may not save the cache first"
    fi
    # The port changes online only when no restart is forced (a socket
    # change applies port 0 together with the new socket) and this
    # session talks to a live Unix socket: closing TCP from a TCP session
    # leaves the server with no listener until the restart (F22/F32).
    if (( ${#live_ep[@]} )) && (( ! socket_changed )); then
      valkey_online_port "$cli" "$conf" "${live_ep[@]}" || online_ok=0
    fi
    # io-threads is fixed at startup.
    live_io=$("$cli" "${live_ep[@]}" CONFIG GET io-threads 2>/dev/null | tail -n1 || true)
    if [[ $live_io =~ ^[0-9]+$ ]] && [[ $live_io != 1 ]]; then
      online_ok=0
      opt_report "- io-threads=1 differs from live ${live_io}; a restart is required"
    fi
    if (( socket_changed )); then
      online_ok=0
      opt_report "- Unix socket change applies on restart (cache may be cold)"
    fi
  fi
  if (( active )) && (( online_ok )); then
    live_backlog=$("$cli" "${live_ep[@]}" CONFIG GET tcp-backlog 2>/dev/null | tail -n1 || true)
    if [[ $live_backlog =~ ^[0-9]+$ ]] && [[ $live_backlog != "$backlog" ]]; then
      opt_report "- tcp-backlog=${backlog} applies at startup (live ${live_backlog}); restart deferred"
    fi
    if (( group_changed )); then
      restart_php_workers_for_group "$group"
      opt_report "- PHP-FPM restarted to inherit the ${group} group"
    fi
    if [[ -n $refused ]]; then
      opt_report "- **WARNING**: the running ${kind} refused CONFIG SET for ${refused}; the values in ${conf} apply at its next restart (none forced)"
    else
      opt_report "- Applied online via CONFIG SET (no restart; cache retained)"
    fi
    return 0
  fi

  if (( active )); then
    # The running server gets the snapshot schedule first, so its shutdown
    # writes dump.rdb and the restarted one reloads the cache and sessions.
    if (( ! keep_persist )) && ! valkey_live_persist_on "${pguard[@]}" "$cli" "${live_ep[@]}"; then
      opt_report "- **WARNING**: the running ${kind} did not take the snapshot settings before the restart; its shutdown may not save the cache (it then restarts empty)"
    fi
    valkey_tune_restart "$unit" "$conf_dir" "$kind" "${kind}-systemd" valkey_restart_probe "$cli" "$socket_path" \
      || return 1
    # A socket path change does not alter the supplementary groups the PHP
    # workers already have.  Restarting PHP just because the cache moved to
    # a Unix socket briefly removes /run/php/php-fpm.sock and makes nginx
    # return 502s; only a real group change needs it.
    if (( group_changed )); then
      restart_php_workers_for_group "$group"
      opt_report "- PHP-FPM restarted to inherit the ${group} group"
    fi
  else
    opt_report "- Restart: skipped (service was not active)"
    if (( group_changed )); then
      restart_php_workers_for_group "$group"
      opt_report "- PHP-FPM restarted to inherit the ${group} group (socket applies at next start)"
    fi
  fi
  return 0
}

# Elasticsearch reads every *.options file in jvm.options.d in lexical order,
# and the JVM keeps the last -Xms/-Xmx: zz-setup-optimize.options sorts last.
readonly ES_JVM_OPTIONS="/etc/elasticsearch/jvm.options.d/zz-setup-optimize.options"


# Logs the package wrote to /var/log/elasticsearch before path.logs moved to
# ${LOG_ROOT}/elasticsearch (and its GC log until the GC line above takes
# effect): reported with their size, never deleted (1.22.65).
elasticsearch_old_logs_note() {
  local d=/var/log/elasticsearch mb
  [[ -d $d && $d != "${LOG_ROOT}/elasticsearch" ]] || return 0
  mb=$(du -sm "$d" 2>/dev/null | awk '{print $1}')
  [[ $mb =~ ^[0-9]+$ ]] && (( mb >= 50 )) || return 0
  opt_report "- Old logs: \`${d}\` holds ${mb} MB written before the logs moved to \`${LOG_ROOT}/elasticsearch\`; not rotated by setup.sh, delete what you do not need by hand"
}
write_es_jvm_options() {
  local heap_mb=$1 dir=${2:-/etc/elasticsearch/jvm.options.d} gc=${3:-auto}
  local jvm="${dir}/zz-setup-optimize.options"
  local legacy="${dir}/jvm.options"
  local gcdir=${SETUP_ES_GC_DIR:-${LOG_ROOT}/elasticsearch/gc}
  # The GC log (1.22.65): the package's jvm.options writes 32 x 64 MB to
  # /var/log/elasticsearch even after path.logs moved to ${LOG_ROOT}; ours
  # turns that off and keeps 8 x 16 MB beside the other ES logs, in its own
  # gc/ directory so the setup-logs copytruncate glob (*/*.log) never
  # touches a file the JVM rotates itself.  A JVM option takes effect only
  # at a restart, so GC=auto adds it to a new file or one that already has
  # it, and the --optimize caller passes 1 only when it restarts anyway:
  # the change alone never restarts a live search node.
  if [[ $gc == auto ]]; then
    gc=0
    { [[ ! -f $jvm ]] || grep -q '^-Xlog:disable$' "$jvm"; } && gc=1
  fi
  if (( gc )); then
    mkdir -p "$gcdir"
    chown elasticsearch:elasticsearch "$gcdir" 2>/dev/null || true
    chmod 750 "$gcdir" 2>/dev/null || true
  fi
  {
    cat <<EOF
-Xms${heap_mb}m
-Xmx${heap_mb}m
-XX:+UseG1GC
-XX:MaxGCPauseMillis=200
-XX:+HeapDumpOnOutOfMemoryError
-Dlog4j2.formatMsgNoLookups=true
EOF
    if (( gc )); then
      cat <<EOF
-Xlog:disable
-Xlog:all=warning:stderr:utctime,level,tags
-Xlog:gc*,gc+age=trace,safepoint:file=${gcdir}/gc.log:utctime,level,pid,tags:filecount=8,filesize=16m
EOF
    fi
  } > "$jvm"
  chmod 644 "$jvm"
  chown root:elasticsearch "$jvm" 2>/dev/null || true
  # An operator jvm.options is never touched; ours sorts last and wins.
  if [[ -f $legacy ]] && grep -qE '^[[:space:]]*-Xm[sx]' "$legacy"; then
    warn "Operator ${legacy} also sets -Xms/-Xmx; ${jvm} takes precedence"
    if (( ${OPTIMIZE:-0} )); then
      opt_report "- Warning: operator \`${legacy}\` also sets -Xms/-Xmx; \`${jvm}\` takes precedence"
    fi
  fi
  return 0
}

elasticsearch_single_node_replica_issue() {
  local json=$1 nodes status unassigned primary
  nodes=$(es_json_num "$json" number_of_nodes)
  status=$(es_json_str "$json" status)
  unassigned=$(es_json_num "$json" unassigned_shards)
  primary=$(es_json_num "$json" unassigned_primary_shards)
  [[ $nodes =~ ^[0-9]+$ && $nodes -eq 1 ]] || return 1
  [[ $status == yellow ]] || return 1
  [[ $unassigned =~ ^[0-9]+$ && $unassigned -gt 0 ]] || return 1
  [[ $primary =~ ^[0-9]+$ && $primary -eq 0 ]] || return 1
  return 0
}

elasticsearch_ensure_single_node_template() {
  local resp es_url
  es_url=$(elasticsearch_http_url)
  resp=$(curl -fsS --max-time 15 -X PUT -H 'Content-Type: application/json' \
    "${es_url}/_index_template/setup-single-node-zero-replicas" \
    -d '{"index_patterns":["*"],"priority":1,"template":{"settings":{"number_of_replicas":0}}}' \
    2>/dev/null) || resp=""
  if [[ $resp == *'"acknowledged":true'* ]]; then
    opt_report "- Single-node template ensured (priority 1, replicas=0)"
    return 0
  fi
  opt_report "- Single-node template install failed"
  return 1
}

# Wait until a freshly restarted node has assigned its primaries.  The
# cluster can be red for a few seconds while shards recover; deciding before
# then skips the single-node replica fix.
elasticsearch_wait_primaries() {
  local i health status primary es_url code
  es_url=$(elasticsearch_http_url)
  # Return quickly when the endpoint is unreachable from this host (a remote
  # bind + restrictive firewall).  A 503 is still a reachable node and should
  # be waited on.
  code=$(curl -sS --max-time 3 -o /dev/null -w '%{http_code}' "$es_url" 2>/dev/null || true)
  [[ $code == 000 || -z $code ]] && return 1
  for i in {1..120}; do
    health=$(curl -sS --max-time 5 "${es_url}/_cluster/health" 2>/dev/null) || true
    status=$(es_json_str "$health" status)
    primary=$(es_json_num "$health" unassigned_primary_shards)
    [[ $status == green ]] && return 0
    if [[ $status == yellow && $primary =~ ^[0-9]+$ && $primary -eq 0 ]]; then
      return 0
    fi
    sleep 1
  done
  return 1
}

# A single-node cluster cannot assign replicas.  Yellow health with only
# unassigned replicas is expected there; set replicas=0 on existing indices
# and keep a low-priority template for future indices.
# Index names with an unassigned primary, from `_cat/shards?h=index,prirep,state`
# on stdin, one per line, sorted and unique.
elasticsearch_unassigned_primary_indices() {
  awk '$2 == "p" && $3 == "UNASSIGNED" { print $1 }' | sort -u
}

elasticsearch_fix_single_node_replicas() {
  local health status nodes unassigned primary resp i es_url
  command -v curl >/dev/null 2>&1 || return 0
  es_url=$(elasticsearch_http_url)
  elasticsearch_wait_primaries || true
  health=$(curl -fsS --max-time 5 "${es_url}/_cluster/health" 2>/dev/null) || return 0
  nodes=$(es_json_num "$health" number_of_nodes)
  status=$(es_json_str "$health" status)
  unassigned=$(printf '%s' "$health" | sed -n 's/.*"unassigned_shards"[[:space:]]*:[[:space:]]*\([0-9]*\).*/\1/p' | head -n1)
  primary=$(printf '%s' "$health" | sed -n 's/.*"unassigned_primary_shards"[[:space:]]*:[[:space:]]*\([0-9]*\).*/\1/p' | head -n1)

  if [[ ! $nodes =~ ^[0-9]+$ || $nodes -ne 1 ]]; then
    [[ -n $status ]] && opt_report "- Cluster health: ${status} (multi-node; replicas left unchanged)"
    return 0
  fi
  if [[ $status == green ]]; then
    opt_report "- Cluster health: green"
    elasticsearch_ensure_single_node_template || true
    return 0
  fi
  if ! elasticsearch_single_node_replica_issue "$health"; then
    # Name the indices whose primary is unassigned: "red ... left unchanged"
    # alone hid that a live host's red came from two 2024 system data
    # streams with no copy left, while every application index was usable.
    local -a lost
    mapfile -t lost < <(curl -fsS --max-time 5 "${es_url}/_cat/shards?h=index,prirep,state" 2>/dev/null \
      | elasticsearch_unassigned_primary_indices)
    if (( ${#lost[@]} > 0 )); then
      local shown
      shown=$(printf '%s, ' "${lost[@]:0:5}"); shown=${shown%, }
      (( ${#lost[@]} > 5 )) && shown+=" (+$(( ${#lost[@]} - 5 )) more)"
      opt_report "- Cluster health: ${status:-unknown}; unassigned primary shard(s) in: ${shown}.\`GET _cluster/allocation/explain\` gives the cause; an index with no copy left must be restored from a snapshot or deleted (left unchanged)"
    else
      opt_report "- Cluster health: ${status:-unknown} (not a single-node replica issue; left unchanged)"
    fi
    return 0
  fi

  resp=$(curl -fsS --max-time 30 -X PUT -H 'Content-Type: application/json' \
    "${es_url}/_all/_settings" \
    -d '{"index":{"number_of_replicas":0}}' 2>/dev/null) || resp=""
  if [[ $resp != *'"acknowledged":true'* ]]; then
    opt_report "- Single-node cluster: **FAILED** to set number_of_replicas=0"
    return 1
  fi
  opt_report "- Single-node cluster: set number_of_replicas=0 on existing indices"
  elasticsearch_ensure_single_node_template || true

  for i in {1..30}; do
    health=$(curl -fsS --max-time 5 "${es_url}/_cluster/health" 2>/dev/null) || true
    status=$(printf '%s' "$health" | sed -n 's/.*"status"[[:space:]]*:[[:space:]]*"\([a-z]*\)".*/\1/p' | head -n1)
    [[ $status == green ]] && break
    sleep 1
  done
  if [[ $status == green ]]; then
    opt_report "- Cluster health: green"
    return 0
  fi
  opt_report "- Cluster health: ${status:-unknown} after replica fix"
  return 1
}

optimize_elastic() {
  local active=0 yml=/etc/elasticsearch/elasticsearch.yml ram_mb heap_mb
  local jvm=$ES_JVM_OPTIONS
  local unit=/etc/systemd/system/elasticsearch.service.d/limits.conf
  local es_before jvm_before unit_before es_after jvm_after unit_after changed=0 i
  local es_url=""
  systemctl is-active --quiet elasticsearch 2>/dev/null && active=1
  opt_report "## Elasticsearch"
  opt_report "- Active: ${active}; config: \`${yml}\`"
  opt_backup /etc/elasticsearch elasticsearch
  opt_backup /etc/systemd/system/elasticsearch.service.d elasticsearch-systemd

  ES_MAP_COUNT_NOTE=""
  ensure_es_max_map_count || opt_report "- **WARNING**: could not raise vm.max_map_count"
  [[ -n $ES_MAP_COUNT_NOTE ]] && opt_report "- ${ES_MAP_COUNT_NOTE}"

  # The plan already rounds the heap (and may keep a live operator heap
  # unrounded); rounding again here used to shrink a kept 1000m heap to 512m.
  heap_mb=$(service_mem_mb elastic)

  if (( ${OPT_ES_SIZE_MB:-0} == 0 )); then
    OPT_ES_SIZE_MB=$(elasticsearch_data_size_mb)
    [[ ${OPT_ES_SIZE_MB:-} =~ ^[0-9]+$ ]] || OPT_ES_SIZE_MB=0
  fi
  if (( OPT_ES_SIZE_MB > 0 )); then
    if (( ${OPT_ES_KEPT_MB:-0} > 0 )); then
      opt_report "- Index store=${OPT_ES_SIZE_MB}MB; heap=${heap_mb}MB (kept existing heap)"
    else
      opt_report "- Index store=${OPT_ES_SIZE_MB}MB; heap=${heap_mb}MB (store/4, 512 MB minimum; the page cache serves the index)"
    fi
    if (( ${OPT_ES_PRELOAD:-0} )) \
       && (( OPT_ES_SIZE_MB + OPT_ES_SIZE_MB / 20 > ${OPT_ES_CACHE_FREE_MB:-0} )); then
      opt_report "- **WARNING** Index in RAM: ${OPT_ES_SIZE_MB}MB still fits the ${OPT_ES_CACHE_FREE_MB}MB left after the services, but the 5% growth room is gone; preload kept on for now (it turns off, with an Elasticsearch restart, once the index outgrows the free RAM)"
    elif (( ${OPT_ES_PRELOAD:-0} )); then
      opt_report "- Index in RAM: ${OPT_ES_SIZE_MB}MB (+5% growth) fits the ${OPT_ES_CACHE_FREE_MB}MB left after the services; index.store.preload: [\"*\"] loads every index file at open (applies at the next Elasticsearch start)"
    elif (( ${OPT_ES_CACHE_MB:-0} > 0 )); then
      opt_report "- **WARNING** Index in RAM: ${OPT_ES_SIZE_MB}MB (+5% growth) does not fit the ${OPT_ES_CACHE_FREE_MB}MB left after the services; preload off, search reads part of the index from disk (add RAM or reduce the other services)"
    fi
  fi

  es_before=$(file_md5 "$yml")
  jvm_before=$(file_md5 "$jvm")
  unit_before=$(file_md5 "$unit")

  write_es_jvm_options "$heap_mb"

  # The installer comments http.host/transport.host so network.host controls
  # the bind; --optimize must do the same or an old 0.0.0.0 value survives.
  local active_bind=0 net_host=""
  if grep -qE '^[[:space:]]*(http\.host|transport\.host)[[:space:]]*:' "$yml"; then
    active_bind=1
  fi
  # Every address of the bind: one value or a list, with or without a comment.
  net_host=$(elasticsearch_yaml_hosts "$yml" 'network[.]host' | paste -sd' ' -)

  # Keep a setup-managed node's base block in sync; a hand-managed node is
  # left alone so --optimize never hijacks an operator's cluster name or bind.
  # Same writer as the installer for the base and performance blocks.
  elasticsearch_write_managed_yaml "$yml"
  if [[ -n $ES_MANAGED_HOST ]]; then
    opt_report "- Base config: network.host=${ES_MANAGED_HOST}, single-node discovery, x-pack security off"
  fi
  # The managed block comments http.host/transport.host, so the effective
  # endpoint is derived after it is written.  A node intentionally bound to a
  # public IPv4 for a remote XenForo client must be probed there, not on
  # 127.0.0.1.
  es_url=$(elasticsearch_http_url "$yml")
  opt_report "- HTTP endpoint: \`${es_url}\`"
  if (( active_bind )); then
    opt_report "- Commented active http.host/transport.host; network.host controls the bind"
  fi
  if [[ -n $net_host ]] \
     && grep -qvxE 'localhost|127\.0\.0\.1|::1|\[::1\]' <<<"${net_host// /$'\n'}" \
     && grep -qE '^[[:space:]]*xpack\.security\.enabled[[:space:]]*:[[:space:]]*false' "$yml" 2>/dev/null; then
    # Status only: the security audit raises the single warning when the
    # ports are not restricted (it used to be printed here as well).
    local es_exposure
    es_exposure=$(es_ufw_exposure)
    case $es_exposure in
      restricted:*) opt_report "- Remote bind: network.host=${net_host}, X-Pack security off; UFW admits 9200/9300 only from ${es_exposure#restricted:}" ;;
      *)            opt_report "- Remote bind: network.host=${net_host}, X-Pack security off; 9200/9300 not restricted by UFW (see the security audit)" ;;
    esac
  fi

  elasticsearch_write_systemd_limits || true
  systemctl daemon-reload || true

  es_after=$(file_md5 "$yml")
  jvm_after=$(file_md5 "$jvm")
  unit_after=$(file_md5 "$unit")
  [[ $es_before != "$es_after" || $jvm_before != "$jvm_after" \
     || $unit_before != "$unit_after" ]] && changed=1
  # The GC log moves with a restart that happens anyway (or a stopped node
  # that picks it up at its next start): write_es_jvm_options.
  if (( changed || ! active )) && ! grep -q '^-Xlog:disable$' "$jvm" 2>/dev/null; then
    write_es_jvm_options "$heap_mb" "${jvm%/*}" 1
    jvm_after=$(file_md5 "$jvm")
    [[ $jvm_before != "$jvm_after" ]] && changed=1
  fi
  if grep -q '^-Xlog:disable$' "$jvm" 2>/dev/null; then
    opt_report "- GC log: \`${LOG_ROOT}/elasticsearch/gc/gc.log\` (8 x 16 MB)$( (( active )) || printf ', from the next start')"
  else
    opt_report "- GC log: still the package default (up to 32 x 64 MB in /var/log/elasticsearch); it moves to \`${LOG_ROOT}/elasticsearch/gc/\` with the next --optimize that restarts Elasticsearch"
  fi
  elasticsearch_old_logs_note
  if (( changed )); then
    opt_report "- Heap=${heap_mb}m; bootstrap.memory_lock=true; performance block written"
  else
    opt_report "- Heap=${heap_mb}m; configuration already optimized"
  fi
  if (( ${OPT_ES_DIRECT_MB:-0} > 0 )); then
    if (( ${OPT_ES_DIRECT_OPERATOR:-0} )); then
      opt_report "- Off-heap: operator MaxDirectMemorySize=${OPT_ES_DIRECT_MB}MB (jvm.options.d), ${OPT_ES_DIRECT_BOOKED_MB}MB booked in the memory plan"
    else
      opt_report "- Off-heap: MaxDirectMemorySize left to JVM ergonomics (heap/2 = ${OPT_ES_DIRECT_MB}MB), ${OPT_ES_DIRECT_BOOKED_MB}MB booked in the memory plan"
    fi
  fi

  if (( active )); then
    if (( changed == 0 )); then
      opt_report "- Restart: skipped (configuration already optimized)"
      elasticsearch_fix_single_node_replicas || return 1
      return 0
    fi
    # Large heaps and many shards take time to become ready.  The probe uses
    # the endpoint the node was configured with; a remote-bound node will
    # not answer on loopback (the probe then accepts the owned listener).
    opt_restart_service elasticsearch /etc/elasticsearch elasticsearch elasticsearch-systemd \
      elasticsearch_restart_probe "$es_url" || return 1
    if elasticsearch_wait_http "$es_url" 1; then
      elasticsearch_fix_single_node_replicas || return 1
    else
      opt_report "- Single-node replica check skipped: the HTTP endpoint was not reachable from this host"
    fi
  else
    opt_report "- Restart: skipped (service was not active)"
  fi
  return 0
}

# Ports actually held by a process name, e.g. "80,443".  A systemd unit can
# be active while its worker processes never bound a socket (a stale master
# or a config-test-only reload), so check the kernel's listener table too.
opt_listen_ports() {
  command -v ss >/dev/null 2>&1 || return 0
  ss -H -ltnp 2>/dev/null \
    | grep -F "(\"${1}\"" \
    | awk '{print $4}' | awk -F: '{print $NF}' \
    | grep -E '^[0-9]+$' | sort -nu | paste -sd, - || true
}

opt_listener_ok() {
  local listen=$1 port
  [[ -z $listen ]] && return 0
  if [[ $listen == /* ]]; then
    [[ -S $listen ]]
    return
  fi
  command -v ss >/dev/null 2>&1 || return 0
  port=${listen##*:}
  [[ $port =~ ^[0-9]+$ ]] || return 0
  ss -H -ltn 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${port}$"
}

# Report (but do not fail on) error-level journal entries written after the
# optimize run started.  Probes below decide success; logs add context for
# warnings that do not take a service down.
opt_log_errors() {
  local unit=$1 label=$2 out line
  command -v journalctl >/dev/null 2>&1 || return 0
  [[ -n ${OPT_START_TS:-} ]] || return 0
  out=$(journalctl -u "$unit" --since "$OPT_START_TS" -p err -q --no-pager 2>/dev/null \
    | tail -n 3 || true)
  if [[ -n $out ]]; then
    opt_report "- ${label}: error-level journal entries since start (review):"
    while IFS= read -r line; do
      line=$(printf '%s' "$line" | tr '`' "'")
      opt_report "  \`${line}\`"
    done <<< "$out"
  else
    opt_report "- ${label}: no error-level journal entries since start"
  fi
}

# The service logs that do not go to the journal (1.22.52): MariaDB writes
# log_error, nginx and PHP-FPM their own error_log.  opt_log_mark records
# where each ends when --optimize starts; opt_log_warnings reports the
# warning- and error-level lines written after that, so a deprecated key or
# an nginx "[warn]" that leaves the service running is no longer silent.
OPT_LOG_FILES=("${LOG_ROOT}/nginx/error.log" "${LOG_ROOT}/php/php-fpm.log" "${LOG_ROOT}/mariadb/error.log")
declare -gA OPT_LOG_OFFSET=()
opt_log_mark() {
  local f
  OPT_LOG_OFFSET=()
  for f in "${OPT_LOG_FILES[@]}"; do
    OPT_LOG_OFFSET[$f]=$(stat -c %s "$f" 2>/dev/null || printf 0)
  done
}
# Lines FILE gained since opt_log_mark (all of it when it was rotated or
# truncated meanwhile).
opt_log_new_lines() {
  local f=$1 size start
  [[ -r $f ]] || return 0
  size=$(stat -c %s "$f" 2>/dev/null || printf 0)
  start=${OPT_LOG_OFFSET[$f]:-0}
  (( size < start )) && start=0
  (( size > start )) || return 0
  tail -c +"$(( start + 1 ))" "$f" 2>/dev/null || true
}
# Report LABEL's new warning/error lines in FILE matching ERE (at most 3,
# with the count).  Lines matching the optional SKIP ERE are routine (nginx
# buffering an upload or a large response to a temporary file): they are
# counted on one informational line and do not mark the run for review
# (1.22.65).
opt_log_warnings() {
  local f=$1 label=$2 ere=$3 skip=${4:-} hits n line skipped=0
  hits=$(opt_log_new_lines "$f" | grep -E -- "$ere" || true)
  if [[ -n $skip && -n $hits ]]; then
    skipped=$(grep -cE -- "$skip" <<<"$hits" || true)
    hits=$(grep -vE -- "$skip" <<<"$hits" || true)
    (( skipped > 0 )) && opt_report "- ${label}: ${skipped} routine buffering notice(s) in \`${f}\` since start (a request or response body larger than its buffer went to a temporary file)"
  fi
  [[ -n $hits ]] || return 0
  n=$(grep -c . <<<"$hits")
  opt_report "- ${label}: ${n} warning/error line(s) in \`${f}\` since start (review):"
  while IFS= read -r line; do
    line=$(printf '%s' "$line" | tr '`' "'" | cut -c1-300)
    opt_report "  \`${line}\`"
  done < <(tail -n 3 <<<"$hits")
}
# Warning lines of a config test that passed (nginx -t, php-fpm -t): a
# passing test exits 0 with its warnings on stderr, which were discarded.
opt_test_warnings() {
  local label=$1 out=$2 line hits
  hits=$(grep -iE '\[warn\]|warning|deprecated|notice' <<<"$out" || true)
  [[ -n $hits ]] || return 0
  opt_report "- ${label}: the configuration test passed with warnings (review):"
  while IFS= read -r line; do
    line=$(printf '%s' "$line" | tr '`' "'" | cut -c1-300)
    opt_report "  \`${line}\`"
  done < <(head -n 3 <<<"$hits")
}

verify_optimized_services() {
  local rc=0 ver sock es_url code nginx_bin out
  nginx_bin=$(opt_nginx_bin)
  opt_report "## Verification"

  if [[ -x $nginx_bin ]] && systemctl is-active --quiet nginx; then
    if out=$("$nginx_bin" -t 2>&1); then
      opt_test_warnings nginx "$out"
      local ports
      ports=$(opt_listen_ports nginx)
      if [[ -n $ports ]]; then
        opt_report "- nginx: configuration valid; listening on \`${ports}\`"
      else
        opt_report "- nginx: **FAILED** active but no listening socket found"
        rc=1
      fi
    else
      opt_report "- nginx: **FAILED** configuration test while active"
      rc=1
    fi
    opt_log_errors nginx nginx
    # Runtime warnings only: an upstream timeout or a client error is a
    # request's problem, not the configuration's.
    opt_log_warnings "${LOG_ROOT}/nginx/error.log" nginx '\[(emerg|alert|crit|warn)\]' \
      'an? (client request body|upstream response) is buffered to a temporary file'
  fi
  if [[ " ${OPT_DETECTED[*]} " == *" php:"* ]]; then
    (( ${OPT_PHP_OK:-0} )) || opt_report "- PHP: no primary pool was optimized; nginx upstream left unchanged"
    while IFS= read -r ver; do
      systemctl is-active --quiet "php${ver}-fpm" || continue
      sock=$(php_pool_listen "$ver")
      # php_fpm_test: the unit's -y, -c and PHP_INI_SCAN_DIR, and it fails
      # on extension load warnings or a missing OPcache (R2.8).
      if ! out=$(php_fpm_test "$ver" 2>&1); then
        opt_report "- PHP ${ver}: **FAILED** configuration test ($(grep -iE 'error|warning|unable|not loaded|no compiled' <<<"$out" | head -n 1 | tr '`' "'"))"
        rc=1
      elif ! opt_listener_ok "$sock"; then
        opt_report "- PHP ${ver}: **FAILED** active but listener \`${sock:-unknown}\` is missing"
        rc=1
      else
        opt_report "- PHP ${ver}: active, listener \`${sock:-unknown}\`"
        opt_test_warnings "PHP ${ver}" "$out"
      fi
      opt_log_errors "php${ver}-fpm" "PHP ${ver}"
    done < <(php_fpm_versions)
    opt_log_warnings "${LOG_ROOT}/php/php-fpm.log" "PHP-FPM" '(WARNING|ERROR|ALERT|EMERGENCY): '
  fi
  if [[ " ${OPT_DETECTED[*]} " == *" mariadb "* ]] && systemctl is-active --quiet mariadb; then
    if mariadb -e 'SELECT 1' >/dev/null 2>&1; then
      opt_report "- MariaDB: active and accepting SQL"
    else
      opt_report "- MariaDB: **FAILED** active but SQL probe failed"
      rc=1
    fi
    opt_log_errors mariadb MariaDB
    opt_log_warnings "${LOG_ROOT}/mariadb/error.log" MariaDB '\[(Warning|ERROR)\]'
  fi
  if [[ " ${OPT_DETECTED[*]} " == *" valkey "* ]] && systemctl is-active --quiet valkey-server; then
    if valkey_endpoint_pong "$(opt_valkey_cli)" "$(valkey_conf_get /etc/valkey/valkey.conf unixsocket)"; then
      opt_report "- Valkey: active and responding to PING"
    else
      opt_report "- Valkey: **FAILED** active but PING failed"
      rc=1
    fi
    opt_log_errors valkey-server Valkey
  fi
  if [[ " ${OPT_DETECTED[*]} " == *" elastic "* ]] && systemctl is-active --quiet elasticsearch; then
    es_url=$(elasticsearch_http_url)
    code=$(curl -sS --max-time 5 -o /dev/null -w '%{http_code}' "$es_url" 2>/dev/null || true)
    if [[ $code == 200 ]]; then
      opt_report "- Elasticsearch: active and answering HTTP on \`${es_url}\`"
    elif [[ $code == 000 || -z $code ]] && elasticsearch_listener_on "$es_url"; then
      opt_report "- Elasticsearch: active and listening on \`${es_url#*://}\` (HTTP probe from this host unavailable; verify from the client)"
    else
      opt_report "- Elasticsearch: **FAILED** active but HTTP probe to \`${es_url}\` returned ${code:-no response}"
      rc=1
    fi
    opt_log_errors elasticsearch Elasticsearch
  fi
  centrifugo_slot_use   # the step ran in a subshell and may have switched
  if [[ " ${OPT_DETECTED[*]} " == *" centrifugo "* ]] && systemctl is-active --quiet "$CENTRIFUGO_UNIT"; then
    if centrifugo_healthy; then
      opt_report "- Centrifugo: active and answering \`${CENTRIFUGO_HEALTH_URL}\`"
    else
      opt_report "- Centrifugo: **FAILED** active but \`${CENTRIFUGO_HEALTH_URL}\` did not answer"
      rc=1
    fi
    opt_log_errors "$CENTRIFUGO_UNIT" Centrifugo
  fi
  (( rc == 0 )) || opt_report "- Result: **one or more health checks failed**"
  return "$rc"
}


# The units whose restarts the report names (1.22.65): the web and data
# tier.  A restart shows as a new ActiveEnterTimestampMonotonic; a reload
# (nginx, PHP-FPM) keeps it.
opt_watched_units() {
  local u
  for u in nginx mariadb valkey-server elasticsearch anubis centrifugo centrifugo-b; do
    printf '%s.service\n' "$u"
  done
  systemctl list-units --type=service --all --no-legend --plain 'php*-fpm.service' 2>/dev/null \
    | awk '{print $1}'
}
# "MONOTONIC<TAB>WALLCLOCK" of UNIT's last activation; 0 when it is not active.
opt_unit_active_since() {
  systemctl show -p ActiveEnterTimestampMonotonic -p ActiveEnterTimestamp "$1" 2>/dev/null \
    | awk -F= '$1 == "ActiveEnterTimestampMonotonic" { m = $2 } $1 == "ActiveEnterTimestamp" { w = $2 }
      END { printf "%s\t%s", (m ~ /^[0-9]+$/ ? m : 0), w }' || true
}
opt_unit_mark() {
  local u
  OPT_UNIT_START=()
  command -v systemctl >/dev/null 2>&1 || return 0
  while IFS= read -r u; do
    [[ -n $u ]] || continue
    OPT_UNIT_START[$u]=$(opt_unit_active_since "$u")
    OPT_UNIT_START[$u]=${OPT_UNIT_START[$u]%%$'\t'*}
  done < <(opt_watched_units)
}

# Rewrite the "still running an upgraded library" line the apt step wrote
# with what needrestart says now: units the run restarted later (a MariaDB
# config restart, a Valkey build swap) are no longer named (1.22.65).
opt_report_outdated_refresh() {
  local idx=${OPT_OUTDATED_IDX:-} line u answered=0
  local -a now=() gone=()
  [[ $idx =~ ^[0-9]+$ && -n ${OPT_REPORT[$idx]:-} ]] || return 0
  command -v needrestart >/dev/null 2>&1 || return 0
  while IFS= read -r line; do
    case $line in
      NEEDRESTART-VER:*) answered=1 ;;
      NEEDRESTART-SVC:*) now+=("${line#NEEDRESTART-SVC: }") ;;
    esac
  done < <(unset NEEDRESTART_SUSPEND; needrestart -b -r l 2>/dev/null || true)
  # No answer (needrestart broken by the upgrade, a timeout): the line as
  # apt left it is the best there is.
  (( answered )) || return 0
  line=${OPT_REPORT[$idx]#*: }
  line=${line%%; restart them*}
  # Gone from the list only counts as restarted for a unit that is running
  # now; one that stopped or failed stays listed.
  for u in $line; do
    if [[ " ${now[*]} " != *" $u "* ]] && systemctl is-active --quiet "$u" 2>/dev/null; then
      gone+=("$u")
    else
      [[ " ${now[*]} " == *" $u "* ]] || now+=("$u")
    fi
  done
  (( ${#gone[@]} )) || return 0
  if (( ${#now[@]} )); then
    OPT_REPORT[idx]="- Services still running an upgraded library (not restarted by this run): ${now[*]}; restart them in a quiet moment (setup.sh --restart-all) or reboot (restarted later in this run: ${gone[*]})"
  else
    OPT_REPORT[idx]="- Services on an upgraded library: all restarted later in this run (${gone[*]})"
  fi
}

# The service-watchdog line is written before the services are optimized
# (restart.sh), but the Anubis gate adds or removes anubis.service later in
# the same run, so the line could name a unit that is gone or miss a new one
# (seen on a live host after anubis=off, 2026-12-11).  The watchdog itself
# finds its units again on every tick; only the line needs refreshing.  When
# the set of units changed, run watchdog_ensure again (idempotent) and put
# its line where the first one was.
opt_report_watchdog_refresh() {
  local idx=${OPT_WATCHDOG_IDX:-} now
  local -a lines=()
  [[ $idx =~ ^[0-9]+$ && -n ${OPT_REPORT[$idx]:-} ]] || return 0
  [[ ${OPT_REPORT[$idx]} == "- Service watchdog:"* ]] || return 0
  now=$(wd_units 2>/dev/null | tr '\n' ' ' || true)
  [[ $now != "${OPT_WATCHDOG_UNITS:-}" ]] || return 0
  _wd_refresh_out() { lines+=("$*"); }
  OPT_WATCHDOG_FAILED=0
  watchdog_ensure _wd_refresh_out "- " || OPT_WATCHDOG_FAILED=1
  unset -f _wd_refresh_out
  (( ${#lines[@]} )) || return 0
  OPT_REPORT[idx]=${lines[0]}
}

# Read-only checks of the host as a whole, after the service checks
# (1.22.65): which web/data units restarted during the run, failed systemd
# units, and logrotate rules that error (a failing rule stops logrotate.service
# every day and its logs grow unrotated).  Report only; never fails the run.
# A logrotate dry run (-d): no log is rotated and the state file is not
# written; its output, errors included, on stdout.
opt_logrotate_dry() { timeout 60 logrotate -d /etc/logrotate.conf 2>&1 || true; }
opt_report_system_health() {
  local u was now failed out n line
  opt_report_outdated_refresh
  opt_report_watchdog_refresh
  command -v systemctl >/dev/null 2>&1 || return 0
  local -a restarted=()
  for u in "${!OPT_UNIT_START[@]}"; do
    was=${OPT_UNIT_START[$u]}
    now=$(opt_unit_active_since "$u")
    [[ $was =~ ^[1-9][0-9]*$ && ${now%%$'\t'*} =~ ^[1-9][0-9]*$ ]] || continue
    (( ${now%%$'\t'*} != was )) || continue
    restarted+=("${u%.service} (${now#*$'\t'})")
  done
  if (( ${#restarted[@]} )); then
    opt_report "- Restarted during this run: $(printf '%s\n' "${restarted[@]}" | sort | paste -sd';' - | sed 's/;/; /g')"
  fi
  failed=$(systemctl --failed --no-legend --no-pager 2>/dev/null | failed_unit_names || true)
  if [[ -n $failed ]]; then
    opt_report "- systemd: failed unit(s): \`${failed//,/ }\` (review: \`systemctl status <unit>\`, \`journalctl -u <unit>\`)"
  fi
  if command -v logrotate >/dev/null 2>&1 && [[ -r /etc/logrotate.conf ]]; then
    out=$(opt_logrotate_dry | grep -E '^error:' | sort -u || true)
    if [[ -n $out ]]; then
      n=$(grep -c . <<<"$out")
      opt_report "- logrotate: ${n} error(s) in a dry run of /etc/logrotate.conf; each stops its rule from rotating (review):"
      while IFS= read -r line; do
        line=$(printf '%s' "$line" | tr '`' "'" | cut -c1-300)
        opt_report "  \`${line}\`"
      done < <(head -n 3 <<<"$out")
    fi
  fi
  return 0
}
write_optimize_report() {
  local file line
  # Nanoseconds keep two runs in the same second from overwriting each other.
  file="/var/log/setup-optimize-$(date +%Y%m%d-%H%M%S-%N).md"
  {
    echo "# setup.sh --optimize report"
    echo
    echo "- Generated: $(date -Is)"
    echo "- setup.sh: ${SCRIPT_VERSION:-unknown}"
    echo "- Host: $(hostname 2>/dev/null || echo unknown)"
    echo "- OS: $(. /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-unknown}")"
    echo "- CPU: $(nproc) threads"
    echo "- RAM: $(awk '/^MemTotal:/{printf "%.1f GiB", $2/1024/1024}' /proc/meminfo)"
    echo "- Disk: $(df -h / | awk 'NR==2{print $4 " free of " $2}')"
    echo "- Backup directory: \`${OPT_BACKUP_DIR:-none}\`"
    echo
    if (( ${#OPT_DETECTED[@]} == 0 )); then
      echo "No supported installed services were detected."
    else
      echo "Detected: ${OPT_DETECTED[*]}"
    fi
    echo
    # The OS profile, security hardening and cron results are collected even
    # when no service was detected; an OS-only run must not lose them.
    for line in "${OPT_REPORT[@]}"; do
      printf '%s\n' "$line"
    done
  } > "$file"
  # The report quotes service journals, backup and socket paths: root and
  # its group only, like the PHP upgrade report.
  chmod 640 "$file" 2>/dev/null || true
  cp -f "$file" /var/log/setup-optimize-latest.md
  chmod 640 /var/log/setup-optimize-latest.md 2>/dev/null || true
  OPT_REPORT_WRITTEN=1
  printf '%s\n' "$file"
}

optimize_plan() {
  local nproc ram_mb size_mb max_children max_mb heap_mb backlog max_conn db_fit db_size_mb es_fit es_size_mb
  local governor_desc=performance disk_free_mb cache_mb
  # 1.22.44: the OS package step runs first (lib/os.sh system_packages_update).
  printf '\n%sOS packages%s: %s\n' "$C_BOLD" "$C_RESET" "$(system_packages_update_plan_text)"
  # Always show what the run will drop: the profile is hardware-derived.
  optimize_ignore_tuning_env
  printf '\n%sProfile reset preview%s (no file is moved):\n' "$C_BOLD" "$C_RESET"
  reset_operator_overrides 2
  # The run moves explicit-options.conf away before planning; plan without
  # it here too (the dry run exits after the preview, so it is never reset).
  OPT_PLAN_RESET_PENDING=1
  if (( ${#OPTIMIZE_IGNORED_ENV[@]} > 0 )); then
    printf '  Ignored tuning environment: %s\n' "${OPTIMIZE_IGNORED_ENV[*]}"
  fi
  local foreign profile="${SCRIPT_DIR}/configs/system/sysctl.conf"
  [[ -r $profile ]] || die "The sysctl profile ${profile} is missing from this checkout"
  foreign=$(TUNING_OURS_PROFILE=$profile tuning_override_sources conflicts)
  if [[ -n $foreign ]]; then
    printf '  Foreign sources that the boot profile will override:\n'
    printf '%s\n' "$foreign" | sed 's/^/    /'
  else
    printf '  No foreign sysctl source found.\n'
  fi
  nproc=$(effective_cpus)
  ram_mb=$(mem_total_mb)
  backlog=$(effective_backlog)
  local note
  detect_installed_services
  plan_memory_budget
  # Same decision as configure_cpu_governor: a guest never touches the
  # governor, even when nested virtualisation exposes a cpufreq interface.
  if host_is_vps; then
    governor_desc="skipped (virtual host)"
  elif ! cpu_performance_governor_available; then
    governor_desc="skipped (no performance governor)"
  fi
  disk_free_mb=$(nginx_disk_free_mb)
  cache_mb=$(nginx_cache_budget_mb "$ram_mb" "$disk_free_mb")
  nginx_worker_limits "$nproc"
  printf '\n%sDRY RUN%s - optimize scan only, no changes will be made.\n' "$C_BOLD" "$C_RESET"
  printf 'Host: %s  %s CPU  %s MB RAM  %s\n' "$(hostname 2>/dev/null || echo unknown)" \
    "$nproc" "$ram_mb" "$(df -h / | awk 'NR==2{print $4 " free"}')"
  printf '  OS: governor=%s limits=1M-nofile sysctl=hardware-scaled (%s CPUs / %sMB RAM)\n' \
    "$governor_desc" "$nproc" "$ram_mb"
  printf '  Legacy repair: nightly cron chown and /var/www/logs ownership\n'
  printf '  Security: wp-config 640, scoped DB users, malware quarantine, OS/SSH/firewall audit\n'
  printf '  OS updates: %s\n' "$(apt_updates_plan_text)"
  # What the run would record and build for ext=, computed in a subshell
  # without persisting (1.22.15: the plan used to show only the old list).
  if [[ -n ${OPT[php.ext]:-} ]]; then
    local ext_plan ext_new ext_set
    ext_plan=$( persist_tuning_var() { :; }; _pb_note() { :; }
      php_build_ext_option "${OPT[php.ext]}" >/dev/null 2>&1 || exit 1
      printf '%s\n%s\n' "${PHP_EXT_EXTRA:-none}" \
        "$( [[ -n $(php_active_version 2>/dev/null) ]] && php_build_effective_exts 2>/dev/null)" ) || ext_plan=""
    { read -r ext_new; read -r ext_set; } <<<"$ext_plan" || true
    printf '  PHP extensions: ext=%s would be recorded (PHP_EXT_EXTRA now: %s -> %s)\n' \
      "${OPT[php.ext]}" "${PHP_EXT_EXTRA:-none}" "${ext_new:-?}"
    [[ -n $ext_set ]] \
      && printf '  PHP extensions: the next build of the active version would carry: %s\n' "$ext_set"
  fi
  if (( ${#OPT_DETECT_NOTES[@]} > 0 )); then
    printf '  Not tuned:\n'
    for note in "${OPT_DETECT_NOTES[@]}"; do printf '    %s\n' "$note"; done
  fi
  if (( ${#OPT_DETECTED[@]} == 0 )); then
    printf 'No supported installed services detected.\n'
    return 0
  fi
  printf 'Detected: %s\n' "${OPT_DETECTED[*]}"
  printf '  %s\n' "$(memory_plan_summary Memory)"
  printf '  CPU mitigations: %s\n' "$(cpu_mitigations_plan_text)"
  if (( ${OPT_MEM_OVERCOMMIT_MB:-0} > 0 )); then
    printf '  WARNING: service floors and reserved memory exceed the budget by %sMB (cause: see the memory plan warning)\n' \
      "$OPT_MEM_OVERCOMMIT_MB"
  fi
  if [[ " ${OPT_DETECTED[*]} " == *" nginx "* ]]; then
    printf '  nginx: workers=%s connections=%s rlimit=%s keepalive=off cache_budget=%sMB\n' \
      "$NGINX_WORKER_PROCESSES" "$NGINX_WORKER_CONNECTIONS" "$NGINX_WORKER_RLIMIT" \
      "$cache_mb"
    printf '  nginx compression: Brotli level %s (static module of the compiled nginx), gzip fallback\n' \
      "$(nginx_brotli_level)"
    local nginx_plan
    nginx_plan=$(nginx_build_plan)
    [[ -n $nginx_plan ]] && printf '  nginx: %s\n' "$nginx_plan"
    printf '  %s\n' "$(anubis_plan_text)"
    printf '  XenForo jobs: managed xf:run-jobs crontab %s for every XenForo root (SETUP_XF_JOB_CRON)\n' \
      "$( (( XF_JOB_CRON )) && printf on || printf off )"
    printf '  nginx repository: sync %s (%s), then apply the hardware profile\n' \
      "${CONFIG_REPO_URL}" "${CONFIG_REPO_REF}"
    # Same gate as the real run: both steps need a running nginx.
    if systemctl is-active --quiet nginx 2>/dev/null; then
      cloudflare_tls_migrate /etc/nginx 1 || true
      certbot_retire_if_unused 1 || true
    elif [[ ${CF_SELF_SIGNED:-1} != 0 ]]; then
      printf '  Cloudflare TLS / certbot: skipped (nginx is not active)\n'
    fi
  fi
  printf '  Applications: audit WordPress/XenForo persistent MariaDB and Valkey socket settings\n'
  if [[ ${OPT_DETECTED[*]} == *php:* ]]; then
    # Same rule as tune_php_fpm_version: the hardware target.
    local max_requests=$(( nproc * 1024 ))
    max_children=$(php_children_floor "$ram_mb" "$nproc")
    # tune_php_fpm_version splits the planned pool across running FPM versions
    # (each runs its own static pool); preview the per-version share it will
    # write, not the whole pool.
    local plan_active_versions=0 plan_split_note=""
    plan_active_versions=$(php_fpm_active_versions | grep -c . || true)
    if (( plan_active_versions > 1 )) \
       && systemctl is-active --quiet "php$(php_primary_version 2>/dev/null || true)-fpm" 2>/dev/null; then
      max_children=$(php_split_children "$max_children" "$plan_active_versions")
      plan_split_note=" (each of ${plan_active_versions} running PHP-FPM versions)"
    fi
    local plan_listen
    plan_listen=$(php_pool_listen "$(php_primary_version 2>/dev/null || true)" 2>/dev/null || true)
    [[ -n $plan_listen ]] || plan_listen=/run/php/php-fpm.sock
    printf '  PHP-FPM:  max_children=%s%s max_requests=%s backlog=%s\n' \
      "$max_children" "$plan_split_note" "$max_requests" "$(php_listen_backlog "$max_children" "$plan_listen")"
    # Same helper as the ini writer, so the preview shows the JIT the run
    # would write (opcache.memory_consumption follows RAM/16, 128..512 MB).
    local plan_opcache_mb jit_mode jit_buffer_mb wp_roots
    php_ini_profile "$ram_mb"
    plan_opcache_mb=$PHP_PROFILE_OPCACHE_MB
    printf '  PHP-FPM:  memory_limit=%sM realpath_cache=%sk\n' "$PHP_PROFILE_MEMORY_MB" "$PHP_PROFILE_REALPATH_KB"
    read -r jit_mode jit_buffer_mb < <(php_jit_settings "$plan_opcache_mb")
    wp_roots=$(php_jit_path_sections /etc/nginx | grep -c '^opcache\.jit = off$' || true)
    printf '  PHP-FPM:  pm=static opcache=%sM jit=%s buffer=%sM (WordPress roots kept off: %s)\n' \
      "$plan_opcache_mb" "$jit_mode" "$jit_buffer_mb" "${wp_roots:-0}"
    local build_plan
    build_plan=$(php_build_plan)
    [[ -n $build_plan ]] && printf '  PHP-FPM:  %s\n' "$build_plan"
  fi
  if [[ " ${OPT_DETECTED[*]} " == *" mariadb "* ]]; then
    size_mb=$OPT_MARIADB_BUDGET_MB
    mariadb_compute_profile "$size_mb"
    max_conn=$MARIADB_PROFILE_MAX_CONN
    db_size_mb=${OPT_DB_SIZE_MB:-0}
    db_fit=""
    if (( db_size_mb > 0 )); then
      db_fit=", database=${db_size_mb}MB (data+5% = $(( db_size_mb + db_size_mb / 20 ))MB, 128MB minimum, cap 80% RAM after PHP/cache/search reservations"
      (( ${OPT_MARIADB_KEPT_MB:-0} > 0 )) && db_fit+="; existing pool kept"
      db_fit+=")"
    fi
    printf '  MariaDB: buffer_pool=%sMB max_connections=%s back_log=%s%s\n' \
      "$size_mb" "$max_conn" "$backlog" "$db_fit"
    printf '  MariaDB: %s\n' "$(mariadb_query_cache_summary)"
    local nonpool_line
    nonpool_line=$(mariadb_nonpool_summary)
    if [[ -n $nonpool_line ]]; then printf "  MariaDB: %s\n" "$nonpool_line"; fi
    mariadb_innodb_convert 1
  fi
  if [[ " ${OPT_DETECTED[*]} " == *" valkey "* ]]; then
    # The plan's value is final (live-data guard included), so this is the
    # number the run writes.
    max_mb=$OPT_VALKEY_BUDGET_MB
    local cache_note=""
    case ${OPT_VALKEY_GUARD:-} in
      full)   cache_note=" (cache is full; kept, --valkey ram=<size> grows it)" ;;
      raised) cache_note=" (raised to keep live data)" ;;
      shrunk) cache_note=" (lowered from ${OPT_VALKEY_PREV_MB:-0}MB)" ;;
      capped) cache_note=" (capped; twice the peak use does not fit)" ;;
      young)  cache_note=" (kept: started less than a day ago)" ;;
      unmeasured) cache_note=" (kept: not measurable)" ;;
    esac
    printf '  Valkey: maxmemory=%sMB backlog=%s%s\n' "$max_mb" "$backlog" "$cache_note"
    local valkey_plan
    valkey_plan=$(valkey_build_plan)
    [[ -n $valkey_plan ]] && printf '  Valkey: %s\n' "$valkey_plan"
    valkey_socket_plan
  fi
  if [[ " ${OPT_DETECTED[*]} " == *" centrifugo "* ]]; then
    # The same lines as --centrifugo --dry-run, from the recorded choices.
    printf '  Centrifugo: re-plan, re-render and apply the cheapest way (nothing, SIGHUP, or a second process that takes the new connections)\n'
    centrifugo_plan
  fi
  if [[ " ${OPT_DETECTED[*]} " == *" elastic "* ]]; then
    heap_mb=$(service_mem_mb elastic)
    es_size_mb=${OPT_ES_SIZE_MB:-0}
    es_fit=""
    if (( es_size_mb > 0 )); then
      es_fit=", index=${es_size_mb}MB (heap=store/4, page cache serves the index"
      if (( ${OPT_ES_PRELOAD:-0} )); then
        es_fit+="; fits in RAM, ${OPT_ES_CACHE_FREE_MB:-0}MB free: preload on)"
      else
        es_fit+="; does not fit the ${OPT_ES_CACHE_FREE_MB:-0}MB free: preload off)"
      fi
    fi
    printf '  Elasticsearch: heap=%sMB%s\n' "$heap_mb" "$es_fit"
  fi
}

