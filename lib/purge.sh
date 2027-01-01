# shellcheck shell=bash
# Sourced by setup.sh (not executed directly).
# ---------------------------------------------------------------------------
# PURGE
# ---------------------------------------------------------------------------
# --purge never removes apt packages (the documented contract).  For the
# components setup.sh compiles (nginx, PHP, Valkey) it removes what it built:
# the units, the build roots, the PATH links, tmpfiles entries and build
# units, through each module's own purge (R81).  Configuration, data, logs
# and /var/backups/setup-1.22 always stay.

apt_purge_pkgs() {
  # Disabled by design: package purging permanently deletes files and can
  # break a running server.  Keep the packages and say so in the log.
  info "Leaving package(s) installed: $*"
}

apt_purge_pattern() {
  info "Leaving packages matching '$1' installed"
}

purge_service_stop() {
  local unit=$1
  systemctl disable --now "$unit" 2>/dev/null || true
}

# The apt pin that keeps the packaged nginx, PHP and Valkey out while our
# source builds own their paths (lib/services.sh services_apt_pin_add and
# the 1.21 -> 1.22 migration wrote it: a header, one 'Package:'
# line, Pin and Pin-Priority -1).  A purged component's patterns leave the
# Package: line, so an operator who removed the source build can install the
# packaged one again; the file goes when no pattern is left.
PURGE_APT_PIN=/etc/apt/preferences.d/setup-source-builds
# After `--purge valkey` on a host whose Valkey replaced Ubuntu's Redis
# (1.22.17): the redis pin, the mask the cutover set, the old socket path's
# tmpfiles link and the redis-cli link into the build.  Each only when it is
# ours; /etc/redis and /var/lib/redis (kept by the package removal) stay.
PURGE_REDIS_TMPFILES=${SETUP_PURGE_REDIS_TMPFILES:-/etc/tmpfiles.d/setup-redis-socket.conf}
PURGE_REDIS_CLI_LINK=${SETUP_PURGE_REDIS_CLI_LINK:-/usr/local/bin/redis-cli}
purge_redis_replacement_leftovers() {
  local old unit=${SETUP_PURGE_UNIT_DIR:-/etc/systemd/system}/redis-server.service
  if [[ -f $PURGE_APT_PIN ]] && grep -qE '^Package:.*(^|[[:space:]])redis-server([[:space:]]|$)' "$PURGE_APT_PIN"; then
    purge_apt_pin_remove "redis redis-server redis-tools"
  fi
  if [[ -L $unit && $(readlink "$unit") == /dev/null ]]; then
    systemctl unmask redis-server >/dev/null 2>&1 || rm -f -- "$unit"
    info "redis-server unmasked (the Valkey that replaced it is purged)"
    # A redis-server package whose removal was deferred stays stopped and
    # disabled: --purge leaves no cache server enabled.
    purge_service_stop redis-server
  fi
  if [[ -f $PURGE_REDIS_TMPFILES ]]; then
    old=$(awk '$1 == "L+" { print $2; exit }' "$PURGE_REDIS_TMPFILES")
    rm -f -- "$PURGE_REDIS_TMPFILES"
    [[ -n $old && -L $old ]] && rm -f -- "$old"
    info "removed the Redis socket link ${old:-?} -> Valkey (${PURGE_REDIS_TMPFILES})"
  fi
  if [[ -L $PURGE_REDIS_CLI_LINK && $(readlink "$PURGE_REDIS_CLI_LINK") == */setup-valkey/* ]]; then
    rm -f -- "$PURGE_REDIS_CLI_LINK"
    info "removed ${PURGE_REDIS_CLI_LINK} (it ran valkey-cli)"
  fi
  return 0
}

purge_apt_pin_remove() { # "pattern ..."
  local drop=" $1 " pkgs="" p tmp
  local -a cur=()
  [[ -f $PURGE_APT_PIN ]] || return 0
  # read -a splits without pathname expansion (the patterns hold '*').
  read -r -a cur <<< "$(sed -nE 's/^Package:[[:space:]]*//p' "$PURGE_APT_PIN" | head -n 1)"
  for p in "${cur[@]}"; do
    [[ $drop == *" ${p} "* ]] && continue
    pkgs+="${pkgs:+ }${p}"
  done
  if [[ -z $pkgs ]]; then
    rm -f -- "$PURGE_APT_PIN"
    info "apt pin ${PURGE_APT_PIN} removed (no source build left to protect)"
    return 0
  fi
  tmp=$(tmp_file) || return 0
  # Keep every line but Package: (the header and the Pin lines) as written.
  awk -v pkgs="$pkgs" '/^Package:/ { print "Package: " pkgs; next } { print }' \
    "$PURGE_APT_PIN" > "$tmp" || { rm -f -- "$tmp"; return 0; }
  if ! cmp -s "$tmp" "$PURGE_APT_PIN"; then
    cat -- "$tmp" > "$PURGE_APT_PIN"
    chmod 644 "$PURGE_APT_PIN"
    info "apt pin: ${1} no longer held back (${PURGE_APT_PIN})"
  fi
  rm -f -- "$tmp"
  return 0
}

# Print the SSH port a recorded `ufw ...` rule line refers to and return 0,
# or return 1 when the rule is not an SSH rule.  Shared by the two purge
# passes over the recorded firewall rules.
# Print the sshd port a firewall line protects.  Provider images usually use
# the OpenSSH application profile ("ufw allow OpenSSH"), which expands to the
# standard port, so recognise it when 22 is one of the sshd ports.
ufw_rule_ssh_port() {
  local line=$1 p
  shift
  for p in "$@"; do
    if [[ $line =~ (^|[[:space:]])${p}(/tcp)?([[:space:]]|$) ]]; then
      printf '%s' "$p"
      return 0
    fi
  done
  if [[ " $* " == *" 22 "* && $line =~ (^|[[:space:]])OpenSSH([[:space:]]|$) ]]; then
    printf '22'
    return 0
  fi
  return 1
}

# True when `ufw status` already protects PORT, either with a numeric rule or
# with the OpenSSH application profile (port 22).
ufw_status_protects_port() {
  local p=$1
  ufw status 2>/dev/null | grep -qE "^${p}(/tcp)? \(v6\)[[:space:]]+(ALLOW|LIMIT)|^${p}(/tcp)?[[:space:]]+(ALLOW|LIMIT)" \
    && return 0
  [[ $p == 22 ]] || return 1
  ufw status 2>/dev/null | grep -qE "^OpenSSH( \(v6\))?[[:space:]]+(ALLOW|LIMIT)"
}

purge_basic() {
  step "Purge basic setup"
  if [[ -f "${STATE_DIR}/swapfile-managed" ]]; then
    # Leave swap active and keep the /etc/fstab entry.  Turning swap off or
    # unlinking the file can leave a busy host without emergency memory.
    info "Leaving managed /swapfile and its /etc/fstab entry in place"
  else
    info "Leaving pre-existing swap configuration unchanged"
  fi

  local cur new rc=0
  cur=$(crontab -l 2>/dev/null || true)
  if [[ -n $cur ]]; then
    if new=$(printf '%s\n' "$cur" | cron_strip_managed | cron_strip_legacy_jobs) \
       && cron_install "$new" "$cur"; then
      info "Removed managed and legacy cron entries"
    else
      warn "Could not remove managed/legacy cron entries"
      rc=1
    fi
  fi

  # Last-resort lockout guard: if UFW is active but an SSH rule is missing,
  # add a rate-limited rule for every effective sshd port before touching the
  # remaining rules.  A custom SSH port must be protected exactly like 22.
  local -a ssh_ports=()
  mapfile -t ssh_ports < <(sshd_listen_ports)
  if ufw status 2>/dev/null | grep -q '^Status: active'; then
    local p
    for p in "${ssh_ports[@]}"; do
      if ! ufw_status_protects_port "$p"; then
        ufw limit "${p}/tcp" || ufw allow "${p}/tcp" || true
      fi
    done
  fi

  if [[ -f "${STATE_DIR}/ufw-added" ]]; then
    local line
    local -a rule
    while IFS= read -r line; do
      [[ $line == ufw\ * ]] || continue
      # Never remove an SSH rule during purge.  If the provider image had no
      # SSH allow rule and UFW is active, removing ours is a guaranteed
      # lockout for a remote operator.
      if ufw_rule_ssh_port "$line" "${ssh_ports[@]}" >/dev/null; then
        info "Keeping SSH firewall rule: ${line}"
        continue
      fi
      info "Removing firewall rule: ${line}"
      read -r -a rule <<< "${line#ufw }"
      ufw delete "${rule[@]}" || true
    done < "${STATE_DIR}/ufw-added"
  fi

  # A plain SSH ALLOW rule that existed before setup was replaced by the rate
  # limit in configure_ufw().  Put it back on purge so the original firewall
  # state is restored (the limit rule is kept as the last-resort lockout guard).
  if [[ -f "${STATE_DIR}/ufw-added-before" ]]; then
    local line ssh_p
    local -a rule
    while IFS= read -r line; do
      [[ $line == ufw\ allow* ]] || continue
      ssh_p=$(ufw_rule_ssh_port "$line" "${ssh_ports[@]}") || continue
      ufw show added 2>/dev/null | grep -qxF -- "$line" && continue
      # allow and limit cannot coexist for the same port; remove the transient
      # limit before restoring the operator's original allow rule.
      if [[ -n $ssh_p ]] && ufw show added 2>/dev/null | grep -qxF "ufw limit ${ssh_p}/tcp"; then
        ufw delete limit "${ssh_p}/tcp" >/dev/null 2>&1 || true
      fi
      read -r -a rule <<< "${line#ufw }"
      ufw "${rule[@]}" || true
      info "Restored pre-existing SSH rule: ${line}"
    done < "${STATE_DIR}/ufw-added-before"
  fi
  if [[ -f "${STATE_DIR}/ufw-active-before" ]] && [[ $(<"${STATE_DIR}/ufw-active-before") == inactive ]]; then
    ufw --force disable || true
  elif [[ -f "${STATE_DIR}/ufw-defaults-before" ]]; then
    # Restore the default policies that existed before configure_ufw.
    local defaults orig_in orig_out
    defaults=$(<"${STATE_DIR}/ufw-defaults-before")
    orig_in=$(printf '%s\n' "$defaults" | sed -n 's/.*Default: \([a-z]*\) (incoming).*/\1/p')
    orig_out=$(printf '%s\n' "$defaults" | sed -n 's/.*, \([a-z]*\) (outgoing).*/\1/p')
    [[ -n $orig_in ]] && ufw --force default "$orig_in" incoming || true
    [[ -n $orig_out ]] && ufw --force default "$orig_out" outgoing || true
  fi

  restore_original /etc/security/limits.d/99-setup.conf limits.d-99-setup.conf
  restore_original /etc/sysctl.conf sysctl.conf
  restore_original /etc/ufw/sysctl.conf ufw-sysctl.conf
  restore_original /etc/sysctl.d/99-sysctl.conf sysctl.d-99-sysctl.conf
  restore_original /etc/sysctl.d/90-setup-network.conf sysctl.d-90-setup-network.conf
  restore_original /etc/modules-load.d/setup-network.conf modules-load-setup-network.conf
  restore_original /etc/logrotate.d/setup-logs logrotate-setup-logs
  rm -f /etc/logrotate.d/setup-php-fpm-slow  # 1.22.64, ours only (never an original)
  # Disable the oneshots before moving their unit files out of the live
  # location; one daemon-reload after both so systemd forgets them.
  systemctl disable --now setup-network-tuning.service 2>/dev/null || true
  restore_original /etc/systemd/system/setup-network-tuning.service setup-network-tuning.service
  systemctl disable --now setup-sysctl-final.timer 2>/dev/null || true
  restore_original /etc/systemd/system/setup-sysctl-final.timer setup-sysctl-final.timer
  restore_original /etc/systemd/system/setup-sysctl-final.service setup-sysctl-final.service
  restore_original /etc/systemd/resolved.conf.d/dns_servers.conf dns_servers.conf
  # 1.22.44: the Ubuntu sources go back to their configured mirrors before the
  # mirror lists they point at are moved away.
  local apt_src
  for apt_src in $APT_MIRROR_SOURCES; do
    restore_original "$apt_src" "apt-${apt_src##*/}"
  done
  restore_original "$APT_MIRROR_ARCHIVE_LIST" apt-setup-mirrors-archive.list
  restore_original "$APT_MIRROR_SECURITY_LIST" apt-setup-mirrors-security.list
  systemctl disable --now setup-io-tuning.service 2>/dev/null || true
  restore_original /etc/systemd/system/setup-io-tuning.service setup-io-tuning.service
  restore_original /etc/udev/rules.d/60-setup-io.rules udev-60-setup-io.rules
  udevadm control --reload-rules 2>/dev/null || true
  systemctl daemon-reload || true
  apparmor_local_clear who 'who nameservice'
  rm -f "$NEEDRESTART_SETUP_CONF"
  # mitigations=off drop-in: back to the kernel default at the next boot.
  if [[ -e $CPU_MITIGATIONS_DROPIN ]]; then
    rm -f "$CPU_MITIGATIONS_DROPIN"
    if command -v update-grub >/dev/null 2>&1 && update-grub >/dev/null 2>&1; then
      info "CPU mitigations drop-in removed; the kernel default applies after the next reboot (a later --basic or --optimize applies mitigations=off again)"
    else
      warn "CPU mitigations drop-in removed, but update-grub failed; run it before rebooting"
    fi
  fi
  # unattended-upgrades: the APT periodic file and the unit state as they
  # were before setup.sh (lib/security.sh).
  apt_auto_upgrades_purge_restore
  if [[ -f "${STATE_DIR}/fstrim-timer-enabled" ]]; then
    systemctl disable --now fstrim.timer 2>/dev/null || true
  fi
  if [[ -f /etc/sysctl.conf ]]; then
    sysctl -e -p /etc/sysctl.conf || true
  fi
  # Values that were not present in the original sysctl.conf (for example
  # somaxconn) are still live in the kernel; restore the recorded originals.
  restore_sysctl_values || true

  if [[ -f "${STATE_DIR}/original-hostname" ]]; then
    local orig_host
    orig_host=$(<"${STATE_DIR}/original-hostname")
    if [[ -n $orig_host ]]; then hostnamectl set-hostname "$orig_host" || true; fi
  fi
  rm -f "$SETUP_CLOUD_HOSTNAME_CFG"
  # configure_hostname only rewrote the 127.0.1.1 lines; put those back
  # instead of the whole snapshot, which would discard every /etc/hosts entry
  # added since the install (cloud-init, the operator, other tools).  When
  # nothing else changed, the recorded original is written back byte for byte:
  # --basic collapses duplicate 127.0.1.1 lines into one, and restoring only
  # the first left the others lost.  Otherwise all of the original's
  # 127.0.1.1 lines go back where the current one stands.
  if [[ -f "${BACKUP_DIR}/hosts.recorded" && -f "${BACKUP_DIR}/hosts" \
        && $(<"${BACKUP_DIR}/hosts.recorded") == present ]]; then
    local hosts_re='^[[:space:]]*127\.0\.1\.1[[:space:]]' orig_lines
    # Blank lines do not count either: cloud-init's update_etc_hosts
    # (manage_etc_hosts: localhost) rewrites the file at the first boot after
    # the rename, and the merge path below then kept the blank line its
    # rewrite left (one extra byte after every
    # install + purge on such hosts).
    local hosts_cmp_re="${hosts_re}|^[[:space:]]*\$"
    # A symlinked /etc/hosts was recorded as a link to the live file; cat-ing
    # that over itself would empty it, so only a real copy takes this path.
    if [[ ! -L "${BACKUP_DIR}/hosts" ]] \
       && cmp -s <(grep -vE "$hosts_cmp_re" /etc/hosts || true) \
              <(grep -vE "$hosts_cmp_re" "${BACKUP_DIR}/hosts" || true); then
      # Through the existing inode, like hosts_set_loopback_line.
      cat "${BACKUP_DIR}/hosts" > /etc/hosts
    else
      orig_lines=$(grep -E "$hosts_re" "${BACKUP_DIR}/hosts" || true)
      hosts_set_loopback_line /etc/hosts "$orig_lines"
    fi
    info "Restored the 127.0.1.1 lines of /etc/hosts (other entries untouched)"
  fi
  if [[ -f "${STATE_DIR}/original-timezone" ]]; then
    local orig_tz
    orig_tz=$(<"${STATE_DIR}/original-timezone")
    if [[ -n $orig_tz ]]; then timedatectl set-timezone "$orig_tz" || true; fi
  fi
  # The originals are back: a later --basic is a first run again.
  local marker
  for marker in "${STATE_DIR}/applied-hostname" "${STATE_DIR}/applied-timezone"; do
    [[ -f $marker ]] && : > "$marker"
  done

  # CPU governor: stop the unit so a reboot cannot re-apply "performance",
  # put the file back, then restore the governor that was active before.
  systemctl disable --now setup-cpu-governor.service 2>/dev/null || true
  # Retire the unit file like the other generated oneshots; the install path
  # records its previous state, so a host that already had a unit keeps it.
  restore_original /etc/systemd/system/setup-cpu-governor.service setup-cpu-governor.service
  systemctl daemon-reload 2>/dev/null || true
  # Hosts provisioned by 1.20.6 or older used the cpufrequtils package.
  systemctl disable --now cpufrequtils 2>/dev/null || true
  restore_original /etc/default/cpufrequtils cpufrequtils-default
  if [[ -f "${STATE_DIR}/cpufrequtils-installed" ]]; then
    apt_purge_pkgs cpufrequtils
  fi
  if [[ -s "${STATE_DIR}/original-governor" ]]; then
    local orig_gov gov_file
    orig_gov=$(<"${STATE_DIR}/original-governor")
    for gov_file in /sys/devices/system/cpu/cpu[0-9]*/cpufreq/scaling_governor; do
      # A recorded governor can be absent after a driver/kernel change, and
      # the write then fails with EINVAL.  A best-effort restore must not
      # abort the rest of purge_basic (the install path already ignores it).
      [[ -w $gov_file ]] && printf '%s\n' "$orig_gov" > "$gov_file" 2>/dev/null || true
    done
    info "CPU governor restored to ${orig_gov}"
  fi
  if [[ -s "${STATE_DIR}/original-epp" ]]; then
    local orig_epp epp_file
    orig_epp=$(<"${STATE_DIR}/original-epp")
    # Writable only under a non-performance governor; best effort like the
    # governor (the kernel may also have restored its cached value).
    for epp_file in /sys/devices/system/cpu/cpu[0-9]*/cpufreq/energy_performance_preference; do
      [[ -w $epp_file ]] && printf '%s\n' "$orig_epp" > "$epp_file" 2>/dev/null || true
    done
    info "CPU energy-performance preference restored to ${orig_epp}"
  fi

  systemctl restart systemd-resolved 2>/dev/null || true
  info "Leaving setup state in ${STATE_DIR} for a future reinstall or rollback"
  ok "Basic setup purged"
  return "$rc"
}

purge_nginx() {
  step "Purge nginx"
  purge_service_stop nginx
  # Our unit, the compiled build, its tool root, the /usr/sbin/nginx link,
  # tmpfiles and build units; the shared CPU-change unit and LLVM only
  # when no other build remains (lib/nginx-build.sh).
  nginx_build_purge
  # The Anubis challenge goes with nginx (unit, binary, key, crawler list,
  # enabled includes); ANUBIS in /etc/default/setup-tuning is kept, so a
  # reinstall brings the gate back as it was.
  anubis_purge
  # The packaged nginx (and Angie) may be installed again.
  purge_apt_pin_remove "nginx nginx-* libnginx-mod-* angie angie-*"
  # Configuration and logs are left on disk.  Reinstalling nginx then
  # restores the exact site instead of starting from an empty tree.
  info "Leaving nginx files under /etc/nginx and ${LOG_ROOT}/nginx, and the backups in /var/backups/setup-1.22"
  info "Leaving /root installer files in place"
  cron_remove_line '/etc/nginx/scripts/cloudflare.sh' || true
  # Match the ownership job only: the managed wp-cron entry also starts with
  # "/usr/bin/find /var/www" and must survive an nginx-only purge (PHP keeps
  # running and DISABLE_WP_CRON stays in wp-config.php).
  cron_remove_line '/usr/bin/find /var/www -mindepth 1' || true
  cron_remove_line "$CRON_WWW_CHOWN" || true
  systemctl daemon-reload || true
  ok "nginx purged (files preserved)"
}

purge_php() {
  step "Purge PHP"
  local ver=${OPT[php.ver]:-} d v

  if [[ -n $ver ]]; then
    purge_service_stop "php${ver}-fpm"
  else
    # Every version with a configuration tree or a compiled build.
    local -a vers=()
    for d in /etc/php/* "${PHP_BUILD_ROOT:-/usr/local/lib/setup-php}"/*; do
      [[ -d $d ]] || continue
      v=$(basename "$d")
      [[ $v =~ ^[0-9]+\.[0-9]+$ ]] || continue
      [[ " ${vers[*]} " == *" ${v} "* ]] || vers+=("$v")
    done
    for v in "${vers[@]}"; do
      purge_service_stop "php${v}-fpm"
    done
  fi
  # Our unit, the compiled build and its links for that version (every
  # version without ver=); the tool, template unit, tmpfiles and caches with
  # the last version, LLVM with the last build of any kind
  # (lib/php-build.sh).  /etc/php, logs and session data stay.
  php_build_purge "$ver"
  # The packaged PHP may be installed again once no compiled version is left
  # (ver= of one of several keeps the pin for the others).  Both the
  # migration's older 'php*' and the narrower families are dropped.
  if ! compgen -G "${PHP_BUILD_ROOT:-/usr/local/lib/setup-php}/[0-9]*.[0-9]*/sbin/php-fpm" >/dev/null 2>&1; then
    purge_apt_pin_remove "php* php[0-9]* php-* libapache2-mod-php*"
    # The Chevereto session cleanup timer (php_session_clean_timer_sync).
    systemctl disable --now setup-php-sessionclean.timer >/dev/null 2>&1 || true
    rm -f "${SETUP_PHP_SESSIONCLEAN_DIR:-/etc/systemd/system}/setup-php-sessionclean.timer" \
          "${SETUP_PHP_SESSIONCLEAN_DIR:-/etc/systemd/system}/setup-php-sessionclean.service" \
          "${SETUP_PHP_SESSIONCLEAN_LIST:-/etc/php/setup-sessionclean.dirs}"
    systemctl daemon-reload >/dev/null 2>&1 || true
    # The shared CPU-change unit goes with the last build of
    # any kind (R81): on a PHP-only host, or after an earlier
    # '--purge nginx,valkey', PHP is that last build.  The helper keeps them
    # while an nginx or Valkey build remains, and is idempotent when
    # php_build_purge already released them.
    setup_build_remove_shared_units_if_last php || true
  fi
  systemctl daemon-reload || true
  info "Leaving PHP configuration (/etc/php), logs, session data and any packages in place"
  ok "PHP purged (files preserved)"
}

purge_mariadb() {
  step "Purge MariaDB"
  purge_service_stop mariadb
  apt_purge_pattern 'mariadb-server*'
  apt_purge_pattern 'mariadb-client*'
  apt_purge_pattern 'mariadb-common'
  apt_purge_pattern 'mariadb-plugin-*'
  apt_purge_pkgs mysql-common
  info "Leaving MariaDB databases, configuration, backups and logs in place"

  # Drop the AppArmor override added for mariadb-install-db, while keeping any
  # operator rules outside the managed markers.
  apparmor_local_clear mariadbd 'mariadb apparmor'
  if [[ -f "${STATE_DIR}/lz4-installed" ]]; then
    apt_purge_pkgs lz4
  fi
  cron_remove_line '/usr/local/bin/mysqlbkup.sh' || true
  cron_remove_line '/usr/bin/mariadb-check' || true
  systemctl daemon-reload || true
  purged_mark mariadb
  ok "MariaDB purged (files preserved)"
}

purge_valkey() {
  step "Purge Valkey"
  # Our unit, the compiled build, its links and build units; the shared
  # CPU-change unit and LLVM only with the last build (lib/valkey-build.sh).
  # The build's version is read first: build.info goes with the build.
  local vk_built=""
  vk_built=$(valkey_build_info_get valkey)
  valkey_build_purge
  # The packaged Valkey may be installed again.
  purge_apt_pin_remove "valkey-server valkey-tools"
  # A Valkey that replaced Ubuntu's Redis (1.22.17): the Redis package may be
  # installed again too, unmasked, without the old socket path linking to a
  # Valkey that is gone, and redis-cli is no longer valkey-cli.
  purge_redis_replacement_leftovers
  # With the units stopped: the TCP port a socket-only run closed comes back,
  # the clean-stop guard goes, and a snapshot a packaged Valkey may not read
  # is named (1.22.5 F15/F30; the data and the rest of the config stay).
  valkey_purge_cache_conf /etc/valkey/valkey.conf valkey "$vk_built"
  valkey_purge_cache_conf /etc/redis/redis.conf redis
  # Keep the valkey group and www-data's membership.  Removing the account
  # would break a reinstall and is an account change, not an uninstall.
  info "Leaving Valkey data, configuration and logs in place"
  systemctl daemon-reload || true
  ok "Valkey purged (files preserved)"
}

# Centrifugo (1.22.48): the unit, the binaries, the vhost includes and the
# config.php blocks go; /etc/centrifugo (secrets.env included), the
# credentials file, the user and the download cache stay, so a reinstall
# serves with the same secrets.  Before nginx: the unwire tests and reloads
# the nginx tree, which must still be ours and running.
purge_centrifugo() {
  step "Purge Centrifugo"
  centrifugo_purge
  ok "Centrifugo purged (configuration and secrets preserved)"
}

purge_elastic() {
  step "Purge Elasticsearch"
  purge_service_stop elasticsearch
  apt_purge_pkgs elasticsearch
  # ensure_es_max_map_count recorded this drop-in so it can go here; left in
  # place it keeps raising vm.max_map_count at every boot with no
  # Elasticsearch to need it.  A host that already had the file gets it back.
  restore_original /etc/sysctl.d/99-elasticsearch.conf sysctl.d-99-elasticsearch.conf
  info "Leaving Elasticsearch data, configuration and logs in place"
  systemctl daemon-reload || true
  purged_mark elastic
  ok "Elasticsearch purged (files preserved)"
}

purge_others() {
  step "Purge other packages"
  # Stop and disable the units install_others enabled; like every other purge
  # no package, repository, keyring or Composer file is removed.
  local unit
  # install_others enables sysstat-rotate.timer as well; leaving it enabled
  # keeps the package's rotation job running after a purge that claims to
  # have stopped the sysstat units.
  for unit in smartmontools smartd sysstat-collect.timer sysstat-summary.timer sysstat-rotate.timer sysstat; do
    # Enabled before setup.sh first touched it: the operator's, not ours.
    if unit_preenabled "$unit"; then
      info "Leaving ${unit} enabled (it was enabled before setup.sh)"
      continue
    fi
    if systemctl is-enabled --quiet "$unit" 2>/dev/null || systemctl is-active --quiet "$unit" 2>/dev/null; then
      systemctl disable --now "$unit" 2>/dev/null && info "Disabled ${unit}"
    fi
  done
  info "Leaving optional packages, repositories, keyrings and Composer in place"
  ok "Other packages stopped (files preserved)"
}

build_purge_order() {
  local -A wanted=()
  local t

  # A name after --others was accepted and ignored: `--purge --others smartmon`
  # stopped the sysstat collection as well.  Dry run and purge both come here
  # before anything changes.
  [[ -z ${OTHERS[*]} || ${OTHERS[*]} == all ]] \
    || die "--purge --others takes no names (found '${OTHERS[*]}'): it stops smartmontools and sysstat together; nvme, gif and nodejs have nothing to stop"

  for t in "${PURGE_TARGETS[@]}"; do
    if [[ $t == all ]]; then
      wanted[all]=1
    else
      wanted[$t]=1
    fi
  done
  for t in nginx php mariadb valkey centrifugo elastic others basic; do
    if [[ ${ENABLED[$t]:-0} -eq 1 ]]; then
      wanted[$t]=1
    fi
  done
  if [[ ${#wanted[@]} -eq 0 ]]; then
    wanted[all]=1
  fi

  PURGE_ORDER=()
  if [[ -n ${wanted[all]:-} ]]; then
    # Stop dependents before the services they use.  No package is removed.
    # Centrifugo first: its unwire needs nginx.
    PURGE_ORDER=(centrifugo nginx others php mariadb valkey elastic basic)
  else
    for t in centrifugo nginx others php mariadb valkey elastic basic; do
      if [[ -n ${wanted[$t]:-} ]]; then
        PURGE_ORDER+=("$t")
      fi
    done
  fi
  return 0
}

run_purge() {
  build_purge_order
  local t rc=0
  # 1.22.70: a step that fails (purge_basic returns 1 when its crontab
  # restore fails) is counted, not fatal.  Called plainly, set -e ended
  # run_purge there with a raw [ERR] line, and the later steps, the
  # watchdog drop-ins and the summary were skipped.
  for t in "${PURGE_ORDER[@]}"; do
    case "$t" in
      basic)   purge_basic || rc=1 ;;
      nginx)   purge_nginx || rc=1 ;;
      php)     purge_php || rc=1 ;;
      mariadb) purge_mariadb || rc=1 ;;
      valkey)  purge_valkey || rc=1 ;;
      centrifugo) purge_centrifugo || rc=1 ;;
      elastic) purge_elastic || rc=1 ;;
      others)  purge_others || rc=1 ;;
    esac
  done
  # The service watchdog (lib/watchdog.sh): drop-ins of the purged services;
  # all of it with basic or the last enabled managed service.
  watchdog_purge_targets "${PURGE_ORDER[@]}"

  if (( rc != 0 )); then
    warn "Purge finished with errors (see the lines above); the steps after them still ran"
    handled_return 1
    return 1
  fi
  info "Purge stopped services and removed only the compiled nginx/PHP/Valkey builds and the Centrifugo binary; configuration, data, log and backup files were preserved"
  printf '\n%sPurge complete (configuration, data and logs were kept).%s\n' "$C_GREEN" "$C_RESET"
}

