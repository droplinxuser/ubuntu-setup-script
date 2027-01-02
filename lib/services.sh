# shellcheck shell=bash
# Sourced by setup.sh (not executed directly).  Variables defined here are
# consumed by other modules, so SC2034 (unused) is not meaningful in a module.
# shellcheck disable=SC2034
# ---------------------------------------------------------------------------
# APT repositories
# ---------------------------------------------------------------------------
# Add every selected third-party repository first, then run one apt-get update
# in prepare_repositories().  The service installers only install packages.
#
# 1.22.0: nginx, PHP and Valkey are compiled from source (lib/nginx-build.sh,
# lib/php-build.sh, lib/valkey-build.sh), so no repository is configured
# for them.  Elasticsearch and NodeSource stay apt.
configure_elastic_repo() {
  refresh_blob_key_dearmor /usr/share/keyrings/elasticsearch-keyring.gpg blob_elastic_key \
    || return 1
  chmod 644 /usr/share/keyrings/elasticsearch-keyring.gpg
  printf 'deb [signed-by=/usr/share/keyrings/elasticsearch-keyring.gpg] https://artifacts.elastic.co/packages/9.x/apt stable main\n' \
    > /etc/apt/sources.list.d/elastic-9.x.list
  chmod 644 /etc/apt/sources.list.d/elastic-9.x.list
}

# Major version of the Node.js runtime currently on PATH (empty when absent).
node_installed_major() {
  local v=""
  if command -v node >/dev/null 2>&1; then
    v=$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null) || v=""
  fi
  if [[ -z $v ]]; then
    # node may be installed but not on the caller's PATH; the package version
    # ("26.13.0-1nodesource1") then supplies the same leading major.
    v=$(dpkg-query -W -f='${Version}' nodejs 2>/dev/null || true)
    v=${v%%.*}
  fi
  [[ $v =~ ^[0-9]+$ ]] && printf '%s' "$v"
  return 0
}

# Refuse to move an existing Node.js install across majors unless the operator
# asked for it.  Returns 0 (warning once) when the switch is blocked, 1 when
# installing NODE_MAJOR is safe.
node_major_switch_blocked() {
  local current
  if (( NODE_MAJOR_SWITCH_BLOCKED )); then
    return 0
  fi
  if (( NODE_ALLOW_MAJOR_UPGRADE == 1 )); then
    return 1
  fi
  current=$(node_installed_major)
  if [[ -z $current || $current == "$NODE_MAJOR" ]]; then
    return 1
  fi
  warn "Node.js ${current}.x is installed; refusing to switch it to ${NODE_MAJOR}.x."
  warn "A new major replaces NODE_MODULE_VERSION and breaks prebuilt native"
  warn "addons (soketi's uWebSockets.js only ships Node 14/16/18 builds)."
  warn "Keep the working runtime:  SETUP_NODE_MAJOR=${current}"
  warn "Allow the switch once:     SETUP_NODE_ALLOW_MAJOR_UPGRADE=1"
  NODE_MAJOR_SWITCH_BLOCKED=1
  return 0
}

# An older run may have left a NodeSource line for another major.  Leaving it
# in place after deciding to keep the installed runtime would let the next
# `apt-get install/upgrade` make the very jump we just refused, so retire it.
node_retire_conflicting_repo() {
  local keep=$1 f=/etc/apt/sources.list.d/nodesource.sources major
  [[ -n $keep && -f $f ]] || return 0
  major=$(sed -n \
    's|^URIs:[[:space:]]*https://deb.nodesource.com/node_\([0-9][0-9]*\)\.x.*|\1|p' \
    "$f" | head -n 1)
  [[ -n $major && $major != "$keep" ]] || return 0
  mv "$f" "${f}.disabled" \
    || { warn "Could not retire ${f}; check it points at ${keep}.x"; return 0; }
  warn "Retired ${f} (it points at ${major}.x) as ${f}.disabled:"
  warn "a later apt install/upgrade could otherwise move the retained ${keep}.x runtime."
}

configure_nodesource_repo() {
  refresh_blob_key_dearmor /usr/share/keyrings/nodesource.gpg blob_nodesource_key \
    || return 1
  chmod 644 /usr/share/keyrings/nodesource.gpg
  cat > /etc/apt/sources.list.d/nodesource.sources <<EOF
Types: deb
URIs: https://deb.nodesource.com/node_${NODE_MAJOR}.x
Suites: nodistro
Components: main
Architectures: $(dpkg --print-architecture)
Signed-By: /usr/share/keyrings/nodesource.gpg
EOF
  chmod 644 /etc/apt/sources.list.d/nodesource.sources
}

prepare_repositories() {
  local configured=0 item
  apt_install ca-certificates curl gnupg lsb-release apt-transport-https
  # No repository for nginx or PHP: both are built from upstream sources by
  # their install steps (the build tools add apt.llvm.org themselves).
  if [[ ${ENABLED[elastic]:-0} -eq 1 ]]; then
    configure_elastic_repo || die "Could not configure the Elastic APT repository"
    configured=1
  fi
  if [[ ${ENABLED[others]:-0} -eq 1 ]]; then
    for item in "${OTHERS[@]}"; do
      if [[ $item == nodejs ]]; then
        if node_major_switch_blocked; then
          info "Leaving the installed Node.js runtime unchanged"
          node_retire_conflicting_repo "$(node_installed_major)"
        else
          configure_nodesource_repo || die "Could not configure the NodeSource APT repository"
          configured=1
        fi
        break
      fi
    done
  fi
  if (( configured )); then
    apt_update || die "apt-get update failed after adding the repositories: $(apt_update_failure_hint)"
  fi
}

# ---------------------------------------------------------------------------
# Shared guards of the compiled-service installers (1.22.0)
# ---------------------------------------------------------------------------
# --php and --valkey install next to no package service.  An installer that
# wrote our units next to a serving package would race it for the ports and
# the shared PHP socket, so it refuses instead, before anything changes (a
# host still in a 1.21 state is refused earlier by validate_all,
# legacy_121_reason).
#
# services_legacy_block PART: prints why PART (php|valkey) must not be
# installed here and returns 0; returns 1 (prints nothing) when the install
# may go ahead.
services_legacy_block() {
  local part=$1 u v
  case $part in
    php)
      # Any running package php-fpm (Sury, Ubuntu) owns /run/php/php-fpm.sock
      # or a pool of its own; ours would start next to it.
      while IFS= read -r u; do
        [[ $u =~ ^php([0-9]+\.[0-9]+)-fpm\.service$ ]] || continue
        v=${BASH_REMATCH[1]}
        if php_build_unit_is_ours "$v"; then
          continue
        fi
        printf 'the package unit %s still serves PHP %s' "$u" "$v"
        return 0
      done < <(systemctl list-units --state=active --no-legend --plain 'php*-fpm.service' 2>/dev/null \
                 | awk '{ print $1 }' || true)
      ;;
    valkey)
      if pkg_ok valkey-server && ! valkey_unit_is_ours; then
        printf 'the valkey-server package is installed'
        return 0
      fi
      ;;
  esac
  return 1
}

# The 4 GB class rule (design section 7: hosts under it run nginx only).
# validate_all refuses the request first; this repeats it for a direct
# caller.
services_mem_allows() { # php|valkey
  mem_gate_allows "$1"
}

# Keep apt from installing the packages whose paths and unit names the source
# builds own (R71: an unattended upgrade of nginx-core or a php8.x package
# would put its binary and maintainer scripts back under our units).  Merged
# with what the file already lists (1.21 -> 1.22 migrated hosts carry the
# migration's families there).  Installed packages are not touched by a
# -1 pin; --purge drops a purged component's patterns (and the file when
# none is left: lib/purge.sh purge_apt_pin_remove).
SERVICES_APT_PIN=/etc/apt/preferences.d/setup-source-builds
services_apt_pin_add() { # "pattern ..."
  local add=$1 old="" tmp
  [[ -n $add ]] || return 0
  if [[ -f $SERVICES_APT_PIN ]]; then
    old=$(sed -nE 's/^Package: //p' "$SERVICES_APT_PIN" | head -n 1)
  fi
  tmp=$(tmp_file) || return 0
  {
    printf '# Managed by setup.sh 1.22: nginx, PHP and Valkey are built from source\n'
    printf '# (/usr/local/lib/setup-*).  These packages would take back paths and\n'
    printf '# unit names the source builds own.  --purge drops a purged component.\n'
    printf 'Package: %s\nPin: release *\nPin-Priority: -1\n' \
      "$(printf '%s %s\n' "$old" "$add" | tr ' ' '\n' | sed '/^$/d' | sort -u | paste -sd' ' -)"
  } > "$tmp"
  install -d -m 755 "${SERVICES_APT_PIN%/*}"
  if commit_if_changed "$SERVICES_APT_PIN" "$tmp"; then
    chmod 644 "$SERVICES_APT_PIN"
    info "apt pin: ${add} kept out of apt (${SERVICES_APT_PIN})"
  fi
  rm -f -- "$tmp"
  return 0
}

# ---------------------------------------------------------------------------
# nginx (compiled from nginx.org mainline source)
# ---------------------------------------------------------------------------
# Exact distro nginx package list, installed or config-files ("rc"), names
# without :arch (R30, R71; never a glob handed to apt): nginx,
# nginx-common/core/full/light/extras, libnginx-mod-* and
# python3-certbot-nginx.
services_pkg_list_distro_nginx() {
  dpkg-query -W -f='${db:Status-Abbrev}\t${binary:Package}\n' 2>/dev/null \
    | awk -F'\t' '$1 ~ /^(ii|rc|hi|iU|iF|iH|hU|hF)/ { n = $2; sub(/:.*/, "", n); print n }' | sort -u \
    | grep -xE 'nginx|nginx-(common|core|full|light|extras)|libnginx-mod-[a-z0-9.+-]+|python3-certbot-nginx' || true
}

# Simulate ACTION (purge|remove) of PKGS.  Fills SERVICES_SIM_COLLATERAL with
# the removed packages outside the list.  Returns 2 when apt refuses (held
# package, broken dependency), 0 otherwise.
SERVICES_SIM_COLLATERAL=()
services_purge_sim() {
  local action=$1 sim rc=0 p
  shift
  SERVICES_SIM_COLLATERAL=()
  (( $# > 0 )) || return 0
  local -a opts=() removed=()
  declare -p APT_OPTS >/dev/null 2>&1 && opts=("${APT_OPTS[@]}")
  sim=$(apt-get -s "$action" "${opts[@]}" "$@" 2>&1) || rc=$?
  if (( rc != 0 )); then
    printf '%s\n' "$sim" | tail -n 5 >&2 || true
    return 2
  fi
  mapfile -t removed < <(printf '%s\n' "$sim" | awk '/^(Remv|Purg) / { n = $2; sub(/:.*/, "", n); print n }' | sort -u)
  local -A want=()
  for p in "$@"; do want[$p]=1; done
  for p in "${removed[@]}"; do
    [[ -n ${want[$p]:-} ]] || SERVICES_SIM_COLLATERAL+=("$p")
  done
  return 0
}

# A distro nginx (Ubuntu's nginx-core/-full/..., an ondrej PPA build) owns
# /usr/sbin/nginx, /lib/systemd/system/nginx.service and conffiles at the
# same paths as the server-configs-nginx tree.  Purging it AFTER our tree is
# deployed would let dpkg delete our nginx.conf, mime.types and fastcgi
# files, so the order is (R30/R71): move /etc/nginx aside, purge under the
# collateral guard, daemon-reload, and only then build and deploy.  A distro
# nginx that is serving, or one next to an existing compiled nginx, is left
# alone and the install refuses: taking a running web server down is not
# something --nginx does without being asked.
services_distro_nginx_clear() {
  local -a pkgs=()
  local dest="" stamp owner
  mapfile -t pkgs < <(services_pkg_list_distro_nginx)
  (( ${#pkgs[@]} > 0 )) || return 0
  if systemctl is-active --quiet nginx 2>/dev/null || [[ -x $NGINX_BIN ]]; then
    die "nginx: the distro nginx packages (${pkgs[*]}) are installed on a host that already runs an nginx; --nginx does not replace a serving web server. Stop relying on the distro nginx and purge it (apt-get purge ${pkgs[*]}), then re-run. Nothing was changed"
  fi
  if ! services_purge_sim purge "${pkgs[@]}"; then
    die "nginx: apt refuses to purge the distro nginx packages (${pkgs[*]}; see the lines above). Nothing was changed"
  fi
  if (( ${#SERVICES_SIM_COLLATERAL[@]} > 0 )); then
    die "nginx: purging the distro nginx packages (${pkgs[*]}) would also remove ${SERVICES_SIM_COLLATERAL[*]}. Re-home or remove those first. Nothing was changed"
  fi
  # Backups live in the 1.22 backup root (R37: 0700 root, trees moved whole).
  if [[ -e /etc/nginx ]]; then
    install -d -m 700 -o root -g root /var/backups/setup-1.22 \
      || die "nginx: could not create /var/backups/setup-1.22"
    chmod 700 /var/backups/setup-1.22
    stamp=$(date -u +%Y%m%dT%H%M%SZ)
    dest="/var/backups/setup-1.22/nginx-distro-${stamp}"
    install -d -m 700 "$dest" || die "nginx: could not create ${dest}"
    mv -- /etc/nginx "$dest/nginx" || die "nginx: could not move /etc/nginx to ${dest}"
    info "nginx: the distro /etc/nginx moved to ${dest}/nginx before the package purge"
  fi
  info "nginx: purging the distro nginx packages: ${pkgs[*]}"
  if ! apt-get purge "${APT_OPTS[@]}" "${pkgs[@]}"; then
    if [[ -n $dest && -d $dest/nginx && ! -e /etc/nginx ]]; then
      mv -- "$dest/nginx" /etc/nginx || warn "nginx: could not move ${dest}/nginx back to /etc/nginx"
    fi
    die "nginx: purging the distro nginx packages failed; /etc/nginx was put back. Nothing else was changed"
  fi
  systemctl daemon-reload 2>/dev/null || true
  systemctl reset-failed nginx.service >/dev/null 2>&1 || true
  # The unit must never run a dpkg-owned binary again (R71).
  owner=$(dpkg-query -S /usr/sbin/nginx 2>/dev/null || true)
  [[ -z $owner ]] || die "nginx: /usr/sbin/nginx still belongs to a package after the purge (${owner%%:*}); remove it and re-run"
  ok "nginx: distro nginx packages purged (${pkgs[*]})"
}

# --nginx: build nginx from source, deploy the server-configs-nginx tree to
# /etc/nginx, apply the hardware profile, then activate (our own
# nginx.service, binary under /usr/local/lib/setup-nginx).  There is no
# package fallback: a failed build ends the step with the build log's path
# and nothing serves until a re-run succeeds (design section 5).
install_nginx() {
  step "nginx web server (compiled from source)"
  local nginx_backup="" cand fresh=1
  # Fetch, deploy and TLS helpers (the build tools install their own
  # compiler and library prerequisites).
  apt_install ca-certificates curl wget unzip rsync openssl

  services_distro_nginx_clear
  services_apt_pin_add "nginx nginx-* libnginx-mod-*"

  # A compiled nginx is already here (a re-run of --nginx): keep it serving
  # through the redeploy and let `full` rebuild only when check finds the
  # build stale (in-place binary upgrade, no dropped connection).
  if [[ -x $NGINX_BIN && -f ${NGINX_ROOT}/build/build.info ]]; then
    fresh=0
  fi

  if (( fresh )); then
    # Build and verify into ROOT/staging first: nothing else on the host
    # changes if the build fails.
    if ! nginx_build_ensure build-only install info; then
      warn "nginx: the source build failed (log path above); nothing serves on this host until a re-run of --nginx succeeds"
      return 1
    fi
    cand="${NGINX_BUILD_STAGING}/sbin/nginx"
    [[ -x $cand ]] || { warn "nginx: the build reported success but ${cand} is missing"; return 1; }
  else
    cand=$NGINX_BIN
  fi

  # Keep a copy of the deployed tree so a failed repo deploy/tune can be
  # rolled back instead of leaving a live host with a broken configuration.
  if [[ -d /etc/nginx ]]; then
    nginx_backup=$(tmp_dir nginx-install.XXXXXX) \
      || die "Could not create an nginx backup directory"
    cp -a /etc/nginx "$nginx_backup/" \
      || die "Could not back up /etc/nginx to ${nginx_backup}"
  fi

  # The deployer and the tuner test the tree with NGINX_TEST_BIN: the staged
  # candidate on a fresh host (nothing is installed at NGINX_BIN yet), the
  # installed build on a re-run.  tmpfiles.d/setup-nginx.conf was applied by
  # nginx_build_ensure, so /var/cache/nginx/*_temp exist for `nginx -t`.
  local -x NGINX_TEST_BIN=$cand
  # Fresh host: deploy_nginx_tree fits the rendered tree (operator vhosts
  # included) to the staged candidate before its test, so a directive the
  # lean build leaves out (gzip_static, brotli_static since 1.22.1) is
  # commented out and reported instead of failing --nginx.  activate runs the
  # same fit again against the installed binary (a no-op by then).
  local NGINX_DEPLOY_FIT_BIN=""
  (( fresh )) && NGINX_DEPLOY_FIT_BIN=$cand
  if ! deploy_nginx_configs; then
    rollback_nginx_tree "$nginx_backup"
    return 1
  fi
  chmod 755 /etc/nginx/scripts/cloudflare.sh 2>/dev/null || true

  systemctl daemon-reload
  if ! "$cand" -t; then
    rollback_nginx_tree "$nginx_backup"
    return 1
  fi

  if (( fresh )); then
    # Swap the staged build in, write nginx.service and start it on the
    # deployed tree (the tool comments out directives of modules the lean
    # build leaves out, reported in the run log).
    if ! nginx_build_ensure activate install info; then
      rollback_nginx_tree "$nginx_backup"
      return 1
    fi
  else
    if ! nginx_build_ensure full install info; then
      rollback_nginx_tree "$nginx_backup"
      return 1
    fi
    # The redeployed tree reaches a running master through a graceful reload.
    if systemctl is-active --quiet nginx; then
      systemctl reload nginx || systemctl restart nginx || {
        rollback_nginx_tree "$nginx_backup"
        return 1
      }
    fi
  fi
  if ! systemctl is-active --quiet nginx; then
    warn "nginx did not start (systemctl status nginx; journalctl -u nginx); another server may hold ports 80/443"
    rollback_nginx_tree "$nginx_backup"
    return 1
  fi
  # 1.22.45: vhosts' cosmetic error_page lines give way to the compiled-in
  # neutral page (self-testing; see lib/web.sh).
  nginx_error_page_takeover info /etc/nginx || true
  if ! /etc/nginx/scripts/cloudflare.sh; then
    warn "Cloudflare IP update failed; keeping the existing cloudflare.conf"
    "$NGINX_BIN" -t && systemctl reload nginx || true
  fi
  # The optional Anubis challenge (lib/anubis.sh): after the build, which
  # carries auth_request.  A failure leaves the gate off, nginx serving.
  anubis_apply info || warn "Anubis: the challenge is not active (see above); nginx serves without it"

  systemctl status nginx --no-pager -l || true
  "$NGINX_BIN" -v || true
  systemctl is-active nginx >/dev/null
  ok "nginx installed and running (compiled; BOLT is added under traffic by --optimize)"
}

# ---------------------------------------------------------------------------
# PHP (compiled from php.net source)
# ---------------------------------------------------------------------------
# The --php app types this run's --domain entries create, in the names
# php_build_effective_exts takes for PHP_BUILD_APPS (none for apps without
# PHP: basic, node, pingvin).  services_php_build_apps prints them space-separated.
services_php_build_app() { # DOMAIN_APP value
  case $1 in
    basic|node|pingvin|'') return 1 ;;
    xf) printf 'xenforo' ;;
    *) printf '%s' "$1" ;;
  esac
}
services_php_build_apps() {
  local d app out=""
  (( ${#DOMAINS[@]} > 0 )) || return 0
  for d in "${DOMAINS[@]}"; do
    app=$(services_php_build_app "${DOMAIN_APP[$d]:-basic}") || continue
    [[ " $out " == *" $app "* ]] || out+=" $app"
  done
  printf '%s' "${out# }"
}

# --php: build PHP X.Y (FPM + CLI, this host's extension set) from source,
# lay out /etc/php/X.Y, write and start our phpX.Y-fpm.service, then size the
# pool for the hardware exactly as --optimize does.  No apt.
install_php() {
  local ver=${OPT[php.ver]:-}
  # The php.ini timezone follows --basic time=; a --php-only run keeps the
  # host's own timezone (sync_php_ini_template falls back to /etc/timezone),
  # exactly like --optimize does.
  local tz=""
  [[ ${ENABLED[basic]:-0} -eq 1 ]] && tz=${OPT[basic.time]:-Asia/Manila}
  local php_backup="" change cur="" reapply=0 why rel
  step "PHP ${ver:-auto} (compiled from source)"

  if why=$(services_legacy_block php); then
    die "PHP: ${why}. This script installs its own PHP build; remove the package first. Nothing was changed"
  fi
  services_mem_allows php \
    || die "PHP is not installed on hosts under the 4 GB class (nginx only). Nothing was changed"

  # --php is a first installation.  On a host that already runs a compiled
  # PHP it keeps the build (rebuilt only when stale or when the extension set
  # grew), its extra pools and the operator's conf.d files, and re-applies
  # the managed configuration of that version; a different version is
  # --upgrade-php's job (build, verified switch, rollback).
  cur=$(php_active_version 2>/dev/null || true)
  if [[ -n $cur ]]; then
    [[ -n $ver ]] || ver=$cur
    [[ $ver == "$cur" ]] \
      || die "PHP ${cur} is already installed and --php only performs a first installation; change the version with --upgrade-php=${ver}"
    reapply=1
    OPT[php.ver]=$ver
    info "PHP ${ver} is already installed: keeping its build, extra pools and conf.d files, re-applying the managed configuration"
  fi

  if [[ -z $ver ]]; then
    ver=$(php_build_latest_series)
    [[ -n $ver ]] || die "Could not determine the newest PHP release from php.net (offline?); pass --php ver=X.Y"
    OPT[php.ver]=$ver
    info "Auto-selected the newest PHP release series: ${ver}"
  fi
  # The source build supports 8.1 and newer (validate_all checks the same).
  [[ $ver =~ ^[0-9]+\.[0-9]+$ && $(printf '8.1\n%s\n' "$ver" | sort -V | head -n 1) == 8.1 ]] \
    || die "PHP ${ver}: not a series setup.sh builds (X.Y, 8.1 or newer). Nothing was changed"

  # Everything that can refuse the request is checked before anything is
  # built or written.  The pool/ini templates live in this repository under
  # configs/php and do not depend on the nginx config repository.
  local pool_template="${SCRIPT_DIR}/configs/php/www.conf"
  local ini_template="${SCRIPT_DIR}/configs/php/custom_dan.ini"
  [[ -f $pool_template ]] \
    || die "PHP FPM pool template not found: configs/php/www.conf"
  [[ -f $ini_template ]] \
    || die "PHP php.ini template not found: configs/php/custom_dan.ini"
  # A first install needs a release to build; a re-run keeps the installed
  # build when the lookup fails (offline), as --optimize does.
  if (( ! reapply )); then
    rel=$(php_build_release "$ver")
    [[ -n $rel ]] \
      || die "PHP ${ver} has no release on php.net or the php-src tags (or the lookup failed); nothing was changed"
    info "PHP ${ver}: newest release ${rel}"
  fi

  # run_service executes installers in a subshell; persist the selected version
  # so the parent shell reports and reuses the same value.
  ensure_state
  printf '%s\n' "$ver" > "${STATE_DIR}/php-selected-version"

  # The extension set (lib/php-build.sh): a base every site needs, plus the
  # set of each application found under the vhost roots and /var/www, plus
  # the apps this run's --domain entries create, plus --php ext= (persisted
  # as PHP_EXT_EXTRA), add-only against the current build.  A host with no
  # application yet gets the union of the WordPress, XenForo and Chevereto
  # sets, so a site dropped in later does not answer 500.
  # --php ext=LIST is recorded here (the run lock is held and every refusal
  # above has passed): php_build_ext_option sets and exports PHP_EXT_EXTRA
  # and PHP_BUILD_EXT_RESET in this shell, the same shell (run_service's
  # subshell) in which php_build_ensure computes php_build_effective_exts,
  # and the exports reach the build tool it starts.
  php_ext_request_apply
  local apps
  apps=$(services_php_build_apps)
  if [[ ${ENABLED[domain]:-0} -eq 1 && -n $apps ]]; then
    export PHP_BUILD_APPS="${PHP_BUILD_APPS:+$PHP_BUILD_APPS }${apps}"
  fi
  # php_build_layout writes custom_dan.ini through sync_php_ini_template,
  # which reads PHP_INI_TZ.
  local -x PHP_INI_TZ="${PHP_INI_TZ:-$tz}"

  # Build (when there is none, or check finds it stale), verify, activate,
  # lay out /etc/php/X.Y (php.ini from this version's php.ini-production,
  # php-fpm.conf, the www pool from configs/php/www.conf, sessions, tmpfiles,
  # the links), mark X.Y active and start it.  A failure is reported with the
  # build log path; the step ends there (no package to fall back to).
  if ! php_build_ensure "$ver" full install info; then
    warn "PHP ${ver}: the source build or its activation failed (reason and log above); no PHP serves on this host until a re-run of --php succeeds"
    return 1
  fi

  # Preserve the laid-out configuration so a failed tuning pass or start can
  # be rolled back.
  if [[ -d "/etc/php/${ver}/fpm" ]]; then
    php_backup=$(tmp_dir php-install.XXXXXX) \
      || die "Could not create a PHP backup directory"
    cp -a "/etc/php/${ver}/fpm" "$php_backup/" \
      || die "Could not back up PHP ${ver} configuration to ${php_backup}"
  fi

  # Hardware-aware pool/ini tuning lives in tune_php_fpm_version, shared with
  # the --optimize command.  It writes the socket listener and the final
  # performance values in conf.d/zz-setup-optimize.ini.  Only a first
  # installation is "fresh" for the tuner (the pool php_build_ensure just
  # started has served nothing, so there is nothing to measure); a re-run
  # sizes the live pool exactly like --optimize.
  tune_reset_changes
  if (( reapply )); then
    PHP_FRESH_INSTALL=0
  else
    PHP_FRESH_INSTALL=1
  fi
  # The huge pages the tuner's huge_code_pages decision reads (a no-op when
  # --basic already reserved them in this or an earlier PHP run).
  sysctl_hugepages_sync
  # Empty listener: the tuner keeps what the pool listens on.
  if ! tune_php_fpm_version "$ver" ""; then
    PHP_FRESH_INSTALL=0
    rollback_php_tree "$php_backup" "$ver"
    return 1
  fi
  PHP_FRESH_INSTALL=0
  # A fresh install must leave the same audit trail as --optimize: the run log
  # is the file an operator hands over when the host later misbehaves.
  for change in "${TUNE_CHANGES[@]}"; do
    info "${change}"
  done
  for change in "${TUNE_MISSES[@]}"; do
    warn "Not applied: ${change}"
  done
  ensure_log_dirs

  # Our unit already carries the limits, KillSignal and UMask the 1.21
  # limits.conf drop-in added (php_build_unit_text), so no drop-in is written.
  systemctl daemon-reload
  systemctl reset-failed "php${ver}-fpm" 2>/dev/null || true
  if (( reapply )); then
    # A serving pool is reloaded (graceful: the master re-executes and
    # workers finish their requests), not restarted; a stopped one is started.
    if ! systemctl reload-or-restart "php${ver}-fpm"; then
      rollback_php_tree "$php_backup" "$ver"
      return 1
    fi
  elif ! systemctl restart "php${ver}-fpm"; then
    rollback_php_tree "$php_backup" "$ver"
    return 1
  fi
  if ! systemctl is-active --quiet "php${ver}-fpm"; then
    warn "PHP ${ver}: php${ver}-fpm is not running after the tuning pass (systemctl status php${ver}-fpm)"
    rollback_php_tree "$php_backup" "$ver"
    return 1
  fi
  php_fpm_test "$ver" >/dev/null \
    || warn "PHP ${ver}: php-fpm -t reports problems: $(php_fpm_test "$ver" 2>&1 | grep -iE 'error|warning|unable|not loaded' | head -n 1)"
  # The golden copy ExecStartPre restores missing files from must hold the
  # tuned pool and zz-setup-optimize.ini, not the template php_build_ensure
  # captured before the tuner ran.
  php_build_golden_refresh "$ver" || true
  # Sessions use PHP's own GC (gc_probability=1, gc_divisor=1000 in the
  # managed php.ini; design section 3): no phpsessionclean timer.
  systemctl status "php${ver}-fpm" --no-pager || true
  "$(php_fpm_bin "$ver")" -v || true
  if (( reapply )); then
    ok "PHP ${ver} configuration re-applied (compiled build kept)"
  else
    ok "PHP ${ver} installed (compiled; BOLT is added under traffic by --optimize)"
  fi
}

# ---------------------------------------------------------------------------
# MariaDB
# ---------------------------------------------------------------------------
configure_mariadb_apparmor() {
  # Ubuntu 26.04 ships an enforcing "mariadbd" AppArmor profile that omits
  # dac_override/setuid/setgid.  The package postinst runs mariadb-install-db
  # (a bootstrap mariadbd as root), which needs those capabilities.  Without
  # this override a fresh install that follows a purge fails to create the
  # mysql system tables.
  [[ -d /etc/apparmor.d ]] || return 0

  # The managed block is refreshed on every run so new log paths reach
  # upgraded hosts; operator rules outside the markers are kept.
  apparmor_local_set mariadbd 'mariadb apparmor' <<'EOF'
# Allow mariadb-install-db to bootstrap the server as root.
capability dac_override,
capability dac_read_search,
capability setuid,
capability setgid,
# Central log tree (/var/www/logs).
/var/www/logs/mariadb/ r,
/var/www/logs/mariadb/** rw,
# MariaDB 11.8 reads the dev number of each block device at startup (SSD
# detection; NVMe namespaces have no block/ path component); the stock
# profile denies it and logs one DENIED per disk.  dev holds major:minor only.
/sys/devices/**/dev r,
EOF

  # If a previous install was purged, the profile file is gone but the old
  # profile can still be loaded in the kernel.  That stale profile is what
  # breaks the next mariadb-install-db.  Remove it before installing again.
  if command -v aa-status >/dev/null 2>&1 \
     && aa-status 2>/dev/null | grep -qE '^[[:space:]]*mariadbd[[:space:]]*$' \
     && [[ ! -f /etc/apparmor.d/mariadbd ]]; then
    local tmp
    tmp=$(tmp_file)
    printf '#include <tunables/global>\nprofile mariadbd /usr/sbin/mariadbd { }\n' > "$tmp"
    apparmor_parser -R "$tmp" 2>/dev/null || true
  fi

  # The package may have (re)installed the profile after the block was
  # written; loading it again is cheap and makes the override effective.
  apparmor_reload_profile mariadbd
}

# Storage class of the MariaDB data directory (not /var/www: a separate data
# volume must be classified on its own device).
mariadb_storage_class() {
  local dir="" class=""
  if command -v mariadb >/dev/null 2>&1; then
    dir=$(mariadb -N -B -e 'SELECT @@datadir' 2>/dev/null | head -n1 || true)
  fi
  if [[ -z $dir || ! -d $dir ]]; then
    for dir in /var/lib/mariadb /var/lib/mysql; do
      [[ -d $dir ]] && break
    done
  fi
  [[ -d $dir ]] && class=$(storage_backing_class "$dir" 2>/dev/null || true)
  [[ -n $class ]] || class=$(storage_class)
  printf '%s' "$class"
}

# Free MB on the filesystem of the MariaDB data directory (the redo floor in
# mariadb_compute_profile); empty when it cannot be read.  Before the first
# install the directory does not exist yet: /var/lib holds it.
mariadb_datadir_free_mb() {
  local dir
  for dir in /var/lib/mysql /var/lib/mariadb /var/lib; do
    [[ -d $dir ]] && break
  done
  df -Pm "$dir" 2>/dev/null | awk 'NR == 2 { print $4 }'
}

# Size of the current redo log file in MB (0 when there is none).
mariadb_redo_file_mb() {
  local dir f
  for dir in /var/lib/mysql /var/lib/mariadb; do
    f="${dir}/ib_logfile0"
    if [[ -f $f ]]; then
      stat -c %s -- "$f" 2>/dev/null | awk '{ printf "%d", $1 / 1048576 }'
      return 0
    fi
  done
  printf '0'
}

# innodb_io_capacity / innodb_io_capacity_max by disk class and host type.
# A VPS keeps lower background-flush targets: provider IOPS caps make the
# dedicated-host values unreachable and InnoDB then flushes too aggressively.
# SETUP_MARIADB_IO_CAPACITY="read max" pins a host.
mariadb_io_capacity() {
  local class virt=dedi
  if [[ ${SETUP_MARIADB_IO_CAPACITY:-} =~ ^[0-9]+[[:space:]]+[0-9]+$ ]]; then
    printf '%s' "$SETUP_MARIADB_IO_CAPACITY"
    return 0
  fi
  class=$(mariadb_storage_class)
  host_is_vps && virt=vps
  case "${class}-${virt}" in
    nvme-dedi) printf '10000 20000' ;;
    nvme-vps)  printf '3000 6000' ;;
    ssd-dedi)  printf '4000 8000' ;;
    ssd-vps)   printf '1000 2000' ;;
    hdd-dedi)  printf '400 800' ;;
    *)         printf '200 400' ;;
  esac
}

# One hardware profile for both a fresh install and --optimize.  Keeping the
# arithmetic here means the two paths cannot drift apart again (for example
# one writing a larger log file or a different connection ceiling).
MARIADB_PROFILE_BUFFER=""
MARIADB_PROFILE_LOG_SIZE=""
MARIADB_PROFILE_LOG_BUFFER=""
MARIADB_PROFILE_BUFFER_MAX=""
MARIADB_PROFILE_OPEN_CACHE=""
MARIADB_PROFILE_ARIA_MB=""
MARIADB_PROFILE_THREADS=""
MARIADB_PROFILE_MAX_CONN=""
MARIADB_PROFILE_IO_READ=""
MARIADB_PROFILE_IO_WRITE=""
MARIADB_PROFILE_IO_THREADS=""
MARIADB_PROFILE_FLUSH_NEIGHBORS=""
MARIADB_PROFILE_LRU_DEPTH=""
MARIADB_PROFILE_THREAD_CACHE=""
MARIADB_PROFILE_TMP_MB=""
MARIADB_PROFILE_QC_MB=""
MARIADB_PROFILE_BACKLOG=""

# Query cache (default on since 1.22.36).  Xeon E-2236, XenForo 2.3 with
# 100k posts, MariaDB 11.8, 6 interleaved rounds: query_cache_type=1 with
# 64M/1M limit against size=0/type=0 gave guest home +10.8 %, guest thread
# +9.6 %, member home +11.2 %, member thread +10.0 %; +9.2..11.9 % with a
# writer posting 2 replies/s, +7.5..10.3 % at 48 workers/200 connections
# plus the writer; no tier slower.  About 35 distinct queries were cached
# (node list, permissions, data registry), under 1 MB.
#   SETUP_MARIADB_QUERY_CACHE=0|1 (MARIADB_QUERY_CACHE in
#     /etc/default/setup-tuning): 0 writes query_cache_size = 0 and
#     query_cache_type = 0.
# The environment wins over the host file.  off|no|false|0 mean 0,
# on|yes|true|1 or empty mean 1 (any case).  Any other environment value is
# recorded in MARIADB_QUERY_CACHE_INVALID and refused by validate_all
# before anything changes (this runs while setup.sh is sourced); an
# unknown value in the host file means the default.
MARIADB_QUERY_CACHE_PERSIST=0
MARIADB_QUERY_CACHE_INVALID=""
mariadb_query_cache_opts_load() {
  local v
  if [[ -n ${SETUP_MARIADB_QUERY_CACHE+x} ]]; then
    MARIADB_QUERY_CACHE_PERSIST=1
    case ${SETUP_MARIADB_QUERY_CACHE,,} in
      off|no|false|0) MARIADB_QUERY_CACHE=0 ;;
      on|yes|true|1|'') MARIADB_QUERY_CACHE=1 ;;
      *) MARIADB_QUERY_CACHE_INVALID=$SETUP_MARIADB_QUERY_CACHE
         MARIADB_QUERY_CACHE=1 MARIADB_QUERY_CACHE_PERSIST=0 ;;
    esac
    return 0
  fi
  v=${MARIADB_QUERY_CACHE:-1}
  case ${v,,} in
    off|no|false|0) MARIADB_QUERY_CACHE=0 ;;
    *) MARIADB_QUERY_CACHE=1 ;;
  esac
  return 0
}
mariadb_query_cache_opts_load

# Persist the query-cache choice: always when the environment set it this
# run; otherwise re-write the opt-out read from the host file when the file
# no longer carries it, so the choice survives.
mariadb_query_cache_persist() {
  local value=${MARIADB_QUERY_CACHE:-1} f=${SETUP_TUNING_FILE:-/etc/default/setup-tuning}
  if (( ${MARIADB_QUERY_CACHE_PERSIST:-0} )); then
    persist_tuning_var MARIADB_QUERY_CACHE "$value"
    tune_summary "MariaDB: MARIADB_QUERY_CACHE=${value} persisted in /etc/default/setup-tuning"
  elif [[ $value != 1 ]] && ! grep -qx "MARIADB_QUERY_CACHE=${value}" "$f" 2>/dev/null; then
    persist_tuning_var MARIADB_QUERY_CACHE "$value"
  fi
  return 0
}

# query_cache_size: RAM/1024 rounded down to 8 MB, 16..64 MB (0 when opted
# out).  The 8 MB step keeps a kernel update that moves MemTotal by a few MB
# from rewriting the drop-in (each online SET flushes the cache).
mariadb_query_cache_mb() {
  local ram=${1:-0} mb
  [[ ${MARIADB_QUERY_CACHE:-1} == 0 ]] && { printf '0'; return 0; }
  mb=$(( ram / 1024 / 8 * 8 ))
  (( mb < 16 )) && mb=16
  (( mb > 64 )) && mb=64
  printf '%s' "$mb"
}

# One line for the install log, the --optimize report and the dry run.
mariadb_query_cache_summary() {
  if (( ${MARIADB_PROFILE_QC_MB:-0} > 0 )); then
    printf 'query_cache=%sM (type 1, limit 1M)' "$MARIADB_PROFILE_QC_MB"
  else
    printf 'query_cache=off (SETUP_MARIADB_QUERY_CACHE=0)'
  fi
}

# Remove the performance/logging directives from 50-server.cnf once the
# optimize drop-in exists.  Older releases wrote these keys bare (without the
# managed markers), so strip them wherever they appear, not only inside the
# marker block; otherwise 50- and 99- carry two competing definitions and the
# old 2 GB/5 GB values return if the drop-in is ever removed.  Base settings
# (charset, bind-address, skip_name_resolve, secure_file_priv, ...) stay in 50.
# The optional third argument is for tests; production uses the live path.
mariadb_strip_install_block() {
  local size_mb=$1 max_conn=$2
  local cnf=${3:-/etc/mysql/mariadb.conf.d/50-server.cnf}
  local tmp keys
  [[ -f $cnf ]] || return 0
  keys=$( { mariadb_performance_settings "$size_mb" "$max_conn"; mariadb_logging_settings; } 2>/dev/null \
    | sed -n 's/^\([a-z0-9_]*\)[[:space:]]*=.*/\1/p' | paste -sd'|' -)
  [[ -n $keys ]] || return 0
  tmp=$(tmp_file) || return 1
  awk -v b="$MARIADB_BEGIN" -v e="$MARIADB_END" -v keys="$keys" '
    $0 == b { print; next }
    $0 == e { print; next }
    $0 ~ ("^[[:space:]]*(" keys ")[[:space:]]*=") { next }
    { print }
  ' "$cnf" > "$tmp"
  if commit_if_changed "$cnf" "$tmp"; then
    info "Removed duplicate MariaDB performance keys from ${cnf}; 99-setup-optimize.cnf owns them"
    opt_report "- Removed duplicate performance keys from \`${cnf}\`; \`99-setup-optimize.cnf\` owns them"
  fi
  return 0
}

# Number of application configs under /var/www whose database host asks for
# a persistent connection (XenForo `p:` host; WordPress core has no such
# option).  Each PHP worker then holds one open connection per such
# application for its whole life.
app_persistent_db_configs() {
  local conf host n=0
  while IFS= read -r conf; do
    [[ -n $conf ]] || continue
    host=$(xf_db_host_from_config "$conf" 2>/dev/null || true)
    [[ $host == p:* ]] && n=$(( n + 1 ))
  done < <(app_find_xenforo_configs 2>/dev/null || true)
  printf '%s' "$n"
}
MARIADB_PROFILE_PERSISTENT_APPS=0
# MariaDB memory outside the buffer pool (1.22.5).  One formula each for the
# profile writer and the memory plan, so the plan books what is written.
# innodb_log_buffer_size: RAM/256, 16..64 MB (read-only key: it follows RAM,
# not the pool, so an online pool resize never forces a restart).
mariadb_log_buffer_mb() {
  local ram=${1:-0} mb
  mb=$(( ram / 256 ))
  (( mb < 16 )) && mb=16
  (( mb > 64 )) && mb=64
  printf '%s' "$mb"
}
# aria_pagecache_buffer_size: RAM/128, 16..256 MB.
mariadb_aria_mb() {
  local ram=${1:-0} mb
  mb=$(( ram / 128 ))
  (( mb < 16 )) && mb=16
  (( mb > 256 )) && mb=256
  printf '%s' "$mb"
}
# tmp_table_size = max_heap_table_size: RAM/256, 32..256 MB, never above
# pool/8 (32 MB floor).  A plan cap (OPT_MARIADB_TMP_CAP_MB, set only when
# the non-pool memory would not fit the room PHP leaves) lowers it further,
# never below MariaDB's own 16 MB default.
mariadb_tmp_table_mb() {
  local ram=${1:-0} pool=${2:-0} cap=${3:-0} mb pool_cap
  mb=$(( ram / 256 ))
  (( mb < 32 )) && mb=32
  (( mb > 256 )) && mb=256
  pool_cap=$(( pool / 8 ))
  (( pool_cap < 32 )) && pool_cap=32
  (( mb > pool_cap )) && mb=$pool_cap
  [[ $cap =~ ^[0-9]+$ ]] || cap=0
  if (( cap > 0 && mb > cap )); then
    mb=$cap
    (( mb < 16 )) && mb=16
  fi
  printf '%s' "$mb"
}
# InnoDB full-text search (1.22.50).  XenForo searches xf_search_index with
# MySQL FULLTEXT unless XenForo Enhanced Search is active and switched on
# (xf_addon XFES active and the xfesEnabled option); --optimize moves that
# table to InnoDB (up to SETUP_MARIADB_INNODB_SEARCH_MAX_MB).  InnoDB buffers
# new index entries per FULLTEXT table in innodb_ft_cache_size (MariaDB's
# default 8,000,000 bytes) and syncs to the index tables whenever it fills;
# on a large board that is a sync every few posts plus "FTS cache" warnings
# in the error log.  The cache is sized from the largest such table XenForo
# really queries: 1/32 of its data+index, 8 MB steps (normal growth does not
# rewrite the drop-in on every run), 8..76 MB (the server's maximum is
# 80,000,000 bytes).  Since 1.22.60 any other InnoDB FULLTEXT table of 64 MB
# or more (an add-on's or another application's) counts too: the cache is
# one global setting, and such a table logged the same warnings while the
# plan only looked for xf_search_index.  All the caches together are held
# to RAM/16 (each at least 8 MB, MariaDB's own default), so many tables on
# a small host cannot take the buffer pool's room.
# innodb_ft_total_cache_size (default 640,000,000 bytes, the sum over all
# tables) is only written when the per-table caches need more, up to
# 1525 MB (1,600,000,000 bytes).  Both are read-only: a change waits for the
# next restart (MARIADB_DEFERRED_KEYS).  innodb_ft_result_cache_limit bounds one
# query's result set (default 2,000,000,000 bytes, also on a 4 GB host):
# RAM/16 in 64 MB steps, 64..1907 MB, dynamic.  A board on XFES leaves its table idle: no
# keys for it, and --optimize no longer moves it to InnoDB.
# Never taken from the environment (1.22.70): a path that writes the
# drop-in without the plan would have used exported values.
MARIADB_FTS_TABLES=0
MARIADB_FTS_MAX_INDEX_MB=0

# 0 when SCHEMA's XenForo searches on Elasticsearch (XFES active and on).
# An unreadable schema counts as MySQL search: the cache then stays booked.
mariadb_xf_uses_es() { # schema
  local s=$1 v
  [[ $s =~ ^[A-Za-z0-9_-]+$ ]] || return 1
  v=$(mariadb -N -B -e "SELECT (SELECT COALESCE(MAX(active), 0) FROM \`${s}\`.xf_addon WHERE addon_id = 'XFES')
      AND (SELECT COALESCE(MAX(option_value), '0') FROM \`${s}\`.xf_option WHERE option_id = 'xfesEnabled') = '1'" 2>/dev/null) || return 1
  [[ $v == 1 ]]
}

# Every table with a FULLTEXT index (1.22.60; xf_search_index only before):
# schema TAB engine TAB MB TAB fulltext(1) TAB es(0|1) TAB table.  es is 1
# for an xf_search_index that XFES serves.  One query: the FULLTEXT list
# and the table sizes are each read once and joined, never per table.
mariadb_fulltext_tables() {
  local rows s e mb t es
  rows=$(mariadb -N -B -e "SELECT t.table_schema, t.engine,
      CAST(CEIL((COALESCE(t.data_length,0) + COALESCE(t.index_length,0)) / 1048576) AS UNSIGNED),
      t.table_name
    FROM (SELECT DISTINCT table_schema, table_name FROM information_schema.statistics
          WHERE index_type = 'FULLTEXT'
            AND table_schema NOT IN ('mysql', 'information_schema', 'performance_schema', 'sys')) f
    JOIN information_schema.tables t
      ON t.table_schema = f.table_schema AND t.table_name = f.table_name
    WHERE t.table_type = 'BASE TABLE'
    ORDER BY t.table_schema, t.table_name" 2>/dev/null) || return 0
  while IFS=$'\t' read -r s e mb t; do
    [[ -n $s && -n $t ]] || continue
    es=0
    [[ $t == xf_search_index ]] && mariadb_xf_uses_es "$s" && es=1
    printf '%s\t%s\t%s\t1\t%s\t%s\n' "$s" "$e" "$mb" "$es" "$t"
  done <<<"$rows"
}

# A FULLTEXT table other than xf_search_index counts from this size: a
# smaller one fits MariaDB's default cache, and booking it would only take
# room from the buffer pool.
MARIADB_FTS_OTHER_MIN_MB=64

# Fill MARIADB_FTS_TABLES / MARIADB_FTS_MAX_INDEX_MB from the running server:
# the InnoDB FULLTEXT xf_search_index tables XenForo queries, and any other
# InnoDB FULLTEXT table of MARIADB_FTS_OTHER_MIN_MB or more.  Nothing to
# measure (no server, a fresh install) leaves both at 0: no keys are written
# but the result limit.
# PREDICT=1 (the memory plan of an --optimize run, 1.22.53): a MyISAM or
# Aria search table that mariadb_innodb_convert will move this run (within
# SETUP_MARIADB_INNODB_SEARCH_MAX_MB) is counted already, so the pool is
# planned beside its cache; optimize_mariadb measures again after the
# conversion, and the drop-in follows what actually moved.  The conversion
# leaves other FULLTEXT tables alone, so only InnoDB ones count.
mariadb_fts_plan() { # [predict]
  local predict=${1:-0} s e mb ft es t n=0 max=0 smax=${SETUP_MARIADB_INNODB_SEARCH_MAX_MB:-512}
  [[ $smax =~ ^[0-9]+$ ]] || smax=512
  MARIADB_FTS_TABLES=0 MARIADB_FTS_MAX_INDEX_MB=0
  command -v mariadb >/dev/null 2>&1 || return 0
  systemctl is-active --quiet mariadb 2>/dev/null || return 0
  while IFS=$'\t' read -r s e mb ft es t; do
    [[ $ft == 1 && $es == 0 ]] || continue
    [[ $mb =~ ^[0-9]+$ ]] || mb=0
    if [[ $t != xf_search_index ]]; then
      if [[ $e != InnoDB ]] || (( mb < MARIADB_FTS_OTHER_MIN_MB )); then continue; fi
    elif [[ $e != InnoDB ]]; then
      [[ $predict == 1 && ${SETUP_MARIADB_INNODB:-1} == 1 && $e =~ ^(MyISAM|Aria)$ ]] || continue
      (( mb <= smax )) || continue
    fi
    n=$(( n + 1 ))
    (( mb > max )) && max=$mb
  done < <(mariadb_fulltext_tables)
  MARIADB_FTS_TABLES=$n MARIADB_FTS_MAX_INDEX_MB=$max
  return 0
}

# innodb_ft_cache_size in MB for the largest searched index (0: no key):
# 1/32 of it in 8 MB steps, 8..76, and all TABLES caches together at most
# RAM/16 (MemTotal unless given; never below 8 MB, the server's default).
mariadb_fts_cache_mb() { # index-MB tables [ram-MB]
  local idx=${1:-0} n=${2:-0} ram=${3:-} mb cap
  [[ $idx =~ ^[0-9]+$ && $n =~ ^[0-9]+$ ]] || { printf '0'; return 0; }
  (( n > 0 )) || { printf '0'; return 0; }
  [[ $ram =~ ^[0-9]+$ ]] || ram=$(mem_total_mb)
  mb=$(( (idx / 32 + 7) / 8 * 8 ))
  (( mb < 8 )) && mb=8
  (( mb > 76 )) && mb=76
  if [[ $ram =~ ^[0-9]+$ ]] && (( ram > 0 )); then
    cap=$(( ram / 16 / n / 8 * 8 ))
    (( mb > cap )) && mb=$cap
    (( mb < 8 )) && mb=8
  fi
  printf '%s' "$mb"
}

# innodb_ft_total_cache_size in MB when the per-table caches need more than
# the 640,000,000-byte default (0: leave the default), up to 1525 MB
# (MariaDB's maximum is 1,600,000,000 bytes).
mariadb_fts_total_mb() { # cache-MB tables
  local c=${1:-0} n=${2:-0} t
  [[ $c =~ ^[0-9]+$ && $n =~ ^[0-9]+$ ]] || { printf '0'; return 0; }
  t=$(( c * n ))
  if (( t * 1048576 <= 640000000 )); then printf '0'; return 0; fi
  (( t > 1525 )) && t=1525
  printf '%s' "$t"
}

# innodb_ft_result_cache_limit in MB: RAM/16 in 64 MB steps (MemTotal moves by
# a few MB with a kernel update; no SET for that), 64..1907 (2,000,000,000
# bytes).
mariadb_fts_result_limit_mb() { # ram-MB
  local ram=${1:-0} mb
  [[ $ram =~ ^[0-9]+$ ]] || ram=0
  mb=$(( ram / 16 / 64 * 64 ))
  (( mb < 64 )) && mb=64
  (( mb > 1907 )) && mb=1907
  printf '%s' "$mb"
}

# One report line for the full-text settings (1.22.50).
mariadb_fts_summary() {
  local c t
  c=$(mariadb_fts_cache_mb "${MARIADB_FTS_MAX_INDEX_MB:-0}" "${MARIADB_FTS_TABLES:-0}")
  if (( c > 0 )); then
    t=$(mariadb_fts_total_mb "$c" "${MARIADB_FTS_TABLES:-0}")
    printf 'InnoDB full-text: %s searched FULLTEXT table(s) (XenForo search on MySQL, others from 64 MB), largest %s MB: innodb_ft_cache_size=%sM%s, result limit %sM' \
      "$MARIADB_FTS_TABLES" "$MARIADB_FTS_MAX_INDEX_MB" "$c" "$( (( t > 0 )) && printf ', innodb_ft_total_cache_size=%sM' "$t")" "$(mariadb_fts_result_limit_mb "$(mem_total_mb)")"
  else
    printf 'InnoDB full-text: no searched FULLTEXT table (none, XFES, or under 64 MB): default caches, result limit %sM' "$(mariadb_fts_result_limit_mb "$(mem_total_mb)")"
  fi
}

# Full-text cache memory the plan books: one cache per searched table
# (mariadb_fts_cache_mb already holds the sum to RAM/16).
mariadb_fts_booked_mb() {
  local c
  c=$(mariadb_fts_cache_mb "${MARIADB_FTS_MAX_INDEX_MB:-0}" "${MARIADB_FTS_TABLES:-0}")
  printf '%s' $(( c * ${MARIADB_FTS_TABLES:-0} ))
}

# Fixed non-pool memory: log buffer + Aria page cache + key_buffer (32 MB)
# + query_cache_size (allocated in full when set; 0 when opted out) + the
# InnoDB full-text caches of the searched FULLTEXT tables (1.22.50).
mariadb_fixed_nonpool_mb() {
  local ram=${1:-0}
  printf '%s' $(( $(mariadb_log_buffer_mb "$ram") + $(mariadb_aria_mb "$ram") + 32 + $(mariadb_query_cache_mb "$ram") + $(mariadb_fts_booked_mb) ))
}
# Non-pool memory of a busy server: the fixed buffers plus, per active
# query (thread_pool_size of them run at once under pool-of-threads), the
# session buffers (sort 1M + join/read/read_rnd 512K = 2.5 MB) and half of
# tmp_table_size (an in-memory temp table rarely reaches the ceiling, and
# not every active query builds one).
mariadb_nonpool_mb() {
  local ram=${1:-0} threads=${2:-1} tmp=${3:-0}
  (( threads > 0 )) || threads=1
  printf '%s' $(( $(mariadb_fixed_nonpool_mb "$ram") + (threads * 5 + 1) / 2 + threads * tmp / 2 ))
}

mariadb_compute_profile() {
  local size_mb=$1 logsize open_cache aria_mb threads max_conn current_max="" kept_max=0
  local disk_class io_read io_write io_threads lru_depth flush_neighbors tmp_mb thread_cache ram_mb
  disk_class=$(mariadb_storage_class)
  # Redo log: 25% of the total buffer pool, as mysqltuner recommends, at
  # most 4 GB (1.22.52).  The ratio bounds the checkpoint window: too small
  # and every commit forces a flush, too large and recovery after a crash
  # gets long.  Without the cap a 47 GB pool wrote an 11.7 GB redo log;
  # 4 GB holds many minutes of a busy forum's writes, and MariaDB 10.11+
  # shrinks it online.
  logsize=$(( size_mb / 4 ))
  (( logsize < 16 )) && logsize=16
  (( logsize > 4096 )) && logsize=4096
  # At least 256 MB (1.22.52): a small database's pool gave 32-64 MB, and
  # the checkpoint flushing that forced cost 2-4 % of write and update
  # throughput (mariadb-slap, 64 clients, Xeon E-2236 test host; 256 MB and
  # 1 GB measured alike).  Disk only (the log is written with O_DIRECT, no
  # RAM), so the floor is skipped when the data directory has under 4 GB
  # free.  1.22.53: the current redo file counts as free (it is replaced,
  # not added to), and a log that already has the floor keeps it down to
  # 3 GB free: at the 4 GB line the floor came and went with every few
  # hundred MB written, and each swing rewrote the drop-in.
  if (( logsize < 256 )); then
    local free_mb redo_mb need=4096
    free_mb=$(mariadb_datadir_free_mb)
    redo_mb=$(mariadb_redo_file_mb)
    [[ $redo_mb =~ ^[0-9]+$ ]] || redo_mb=0
    (( redo_mb >= 256 )) && need=3072
    [[ $free_mb =~ ^[0-9]+$ ]] && (( free_mb + redo_mb >= need )) && logsize=256
  fi
  ram_mb=$(mem_total_mb)
  # innodb_log_buffer_size is not dynamic.  Sized from RAM (RAM/256,
  # 16..64 MB) it stays put when --optimize grows the pool online; it used to
  # be pool/16, so every resize of a 256 MB-1 GB pool forced a full restart.
  # innodb_log_file_size must be at least the buffer, so a small pool's
  # redo log is lifted to the buffer instead of the buffer being capped by
  # it: capping made the buffer follow the pool again, and since 1.21.49
  # shrinks pools to data+5%, a 4 GB -> 128 MB shrink would have forced a
  # full restart instead of an online resize.
  local log_buffer
  log_buffer=$(mariadb_log_buffer_mb "$ram_mb")
  (( logsize < log_buffer )) && logsize=$log_buffer
  # Aria serves internal temporary tables, not the InnoDB data: size its
  # page cache from RAM (RAM/128, 16..256 MB) so it stops changing, and
  # forcing a restart, every time the buffer pool is re-planned.
  aria_mb=$(mariadb_aria_mb "$ram_mb")
  threads=$(effective_cpus)
  (( threads > 64 )) && threads=64
  # PHP-FPM opens one MariaDB connection per active request.  A 500-connection
  # cap was hit at 500 concurrent requests (observed as "Too many connections"
  # / HTTP 503 during the aggressive run).  Size the server from the PHP pool
  # (every worker plus 25% and admin/backup/cron headroom); without a PHP
  # tier fall back to the CPU formula.  The thread pool makes extra sessions
  # cheap, so the ceiling errs on the high side.
  local php_total persistent_apps=0
  php_total=$(php_pool_max_children 2>/dev/null || true)
  [[ $php_total =~ ^[0-9]+$ ]] || php_total=0
  (( ${OPT_PHP_CHILDREN:-0} > php_total )) && php_total=$OPT_PHP_CHILDREN
  if (( php_total > 0 )); then
    # One connection per worker is the whole story only while every
    # application opens and closes its own.  A XenForo config with a
    # persistent (`p:`) host keeps one connection per worker open for the
    # worker's lifetime, so a second site served by the same pool needs its
    # own transient connection on top (measured: 144 workers with XenForo
    # on `p:localhost` plus WordPress hit the 230 cap and WordPress answered
    # "Too many connections" for 80% of its requests).
    persistent_apps=$(app_persistent_db_configs)
    max_conn=$(( php_total * (persistent_apps + 1) * 5 / 4 + 50 ))
  else
    max_conn=$(( threads * 32 ))
  fi
  MARIADB_PROFILE_PERSISTENT_APPS=$persistent_apps
  # Disk-class dependent I/O behaviour.  Flushing neighbour pages only helps
  # rotational disks; I/O threads beyond ~16 add contention, and an HDD
  # cannot keep 16 threads busy.  The LRU scan depth follows io_capacity.
  read -r io_read io_write <<< "$(mariadb_io_capacity)"
  if [[ $disk_class == hdd ]]; then
    io_threads=4
    flush_neighbors=1
  else
    io_threads=$(( threads / 2 ))
    (( io_threads < 4 )) && io_threads=4
    (( io_threads > 16 )) && io_threads=16
    flush_neighbors=0
  fi
  lru_depth=$(( io_read / 2 ))
  (( lru_depth < 256 )) && lru_depth=256
  (( lru_depth > 2048 )) && lru_depth=2048
  thread_cache=$(( threads * 8 ))
  (( thread_cache < 32 )) && thread_cache=32
  (( thread_cache > 256 )) && thread_cache=256
  # In-memory temp tables: forum GROUP BY/ORDER BY queries spill to disk at a
  # fixed 64M on large sites; scale with RAM but never above pool/8 (32M is
  # the floor, so even a 128 MB pool gets a legal, bounded value instead of
  # the RAM/256 figure that could exceed the whole pool on a tiny host).
  # The memory plan may cap it further (OPT_MARIADB_TMP_CAP_MB).
  tmp_mb=$(mariadb_tmp_table_mb "$ram_mb" "$size_mb" "${OPT_MARIADB_TMP_CAP_MB:-0}")
  # Never below what the server has really needed: the peak since its start
  # (Max_used_connections) plus a quarter, at most the live ceiling, so a
  # tune never turns into "Too many connections" during a traffic peak.
  # Until 1.22.52 the live ceiling itself was kept, which is mostly an
  # earlier run's own value: max_connections (and the table caches that
  # follow it) only ever rose, long after the pool or the persistent
  # applications that needed it were gone.
  local max_used=""
  if command -v mariadb >/dev/null 2>&1 \
     && systemctl is-active --quiet mariadb 2>/dev/null; then
    current_max=$(mariadb -N -B -e 'SELECT @@max_connections' 2>/dev/null || true)
    max_used=$(mariadb -N -B -e "SHOW GLOBAL STATUS LIKE 'Max_used_connections'" 2>/dev/null | awk '{print $2}' || true)
  fi
  if [[ $max_used =~ ^[0-9]+$ ]]; then
    max_used=$(( (max_used * 5 + 3) / 4 ))
    [[ $current_max =~ ^[0-9]+$ ]] && (( max_used > current_max )) && max_used=$current_max
    if (( max_used > max_conn )); then
      max_conn=$max_used
      kept_max=1
    fi
  fi
  # The 2000 cap applies only to our computed value.  Capping a kept live
  # ceiling would lower a genuinely busy server (and reintroduce "Too many
  # connections"); keep a very high safety bound instead.  Nor may the cap
  # drop below what the pool holds open by itself: every worker keeps one
  # connection per persistent application plus one transient one, so three
  # persistent apps on a 600-worker pool need 2400 before any cron or admin
  # session, and a flat 2000 would refuse the last workers.  The 50 is the
  # same admin/backup/cron headroom as the formula above.
  local conn_cap=2000 conn_need=$(( php_total * (persistent_apps + 1) + 50 ))
  (( conn_need > conn_cap )) && conn_cap=$conn_need
  (( kept_max == 0 && max_conn > conn_cap )) && max_conn=$conn_cap
  (( max_conn > 100000 )) && max_conn=100000
  (( max_conn < 200 )) && max_conn=200
  # Table caches follow the connection ceiling (every session can hold a
  # handful of open tables), not the buffer pool size.
  open_cache=$(tune_clamp $(( max_conn * 16 )) 4000 32768)

  MARIADB_PROFILE_BUFFER=$(mb_to_config "$size_mb")
  MARIADB_PROFILE_LOG_SIZE=$(mb_to_config "$logsize")
  MARIADB_PROFILE_LOG_BUFFER=$(mb_to_config "$log_buffer")
  # innodb_buffer_pool_size_max (10.11.12+, 11.4.6+, 11.8): the ceiling an
  # online resize may reach.  It defaults to the pool at startup, so after
  # any restart of a pool sized to data+5% the next growth step was clamped
  # and fell back to a full restart.  80% of RAM (the plan's own ceiling)
  # reserves address space only, not memory.  Written as loose- so a release
  # without the variable ignores it instead of refusing to start.
  local pool_max=$(( ram_mb * 80 / 100 ))
  (( pool_max < size_mb )) && pool_max=$size_mb
  MARIADB_PROFILE_BUFFER_MAX=$(mb_to_config "$pool_max")
  MARIADB_PROFILE_OPEN_CACHE=$open_cache
  MARIADB_PROFILE_ARIA_MB=$aria_mb
  MARIADB_PROFILE_THREADS=$threads
  MARIADB_PROFILE_MAX_CONN=$max_conn
  MARIADB_PROFILE_IO_READ=$io_read
  MARIADB_PROFILE_IO_WRITE=$io_write
  MARIADB_PROFILE_IO_THREADS=$io_threads
  MARIADB_PROFILE_FLUSH_NEIGHBORS=$flush_neighbors
  MARIADB_PROFILE_LRU_DEPTH=$lru_depth
  MARIADB_PROFILE_THREAD_CACHE=$thread_cache
  MARIADB_PROFILE_TMP_MB=$tmp_mb
  MARIADB_PROFILE_QC_MB=$(mariadb_query_cache_mb "$ram_mb")
  MARIADB_PROFILE_BACKLOG=$(effective_backlog)
}

# Print the performance directives shared by the install-time 50-server.cnf
# block and the --optimize 99-setup-optimize.cnf drop-in.
# Logging keys are shared by the installer block and the --optimize drop-in.
# Keeping them in one helper prevents an old host from keeping slow logging
# off (or log_error empty) after --optimize.
mariadb_logging_settings() {
  cat <<'EOF'
slow_query_log = 1
slow_query_log_file = /var/www/logs/mariadb/slow.log
long_query_time = 1
min_examined_row_limit = 100
log_slow_verbosity = query_plan,explain
log_error = /var/www/logs/mariadb/error.log
EOF
}

mariadb_performance_settings() {
  local size_mb=$1 max_conn=${2:-}
  local ver major
  mariadb_compute_profile "$size_mb"
  [[ -n $max_conn ]] || max_conn=$MARIADB_PROFILE_MAX_CONN
  ver=$(mariadb_server_version 2>/dev/null || true)
  major=${ver%%.*}
  if ! [[ $major =~ ^[0-9]+$ ]]; then
    # Fresh install before the server has started: the install target is
    # Ubuntu 26.04 with MariaDB 11.8, which uses the per-file buffering knobs.
    major=11
  fi

  cat <<EOF
max_connections = ${max_conn}
max_connect_errors = 524288
back_log = ${MARIADB_PROFILE_BACKLOG}
thread_cache_size = ${MARIADB_PROFILE_THREAD_CACHE}
thread_handling = pool-of-threads
thread_pool_size = ${MARIADB_PROFILE_THREADS}
max_allowed_packet = 64M
wait_timeout = 600
interactive_timeout = 600
net_read_timeout = 120
net_write_timeout = 120

innodb_log_buffer_size = ${MARIADB_PROFILE_LOG_BUFFER}
innodb_log_file_size = ${MARIADB_PROFILE_LOG_SIZE}
innodb_buffer_pool_size = ${MARIADB_PROFILE_BUFFER}
loose-innodb_buffer_pool_size_max = ${MARIADB_PROFILE_BUFFER_MAX}
innodb_buffer_pool_dump_at_shutdown = ON
innodb_buffer_pool_load_at_startup = ON
innodb_buffer_pool_dump_pct = 25
innodb_stats_on_metadata = OFF
innodb_lock_wait_timeout = 100
innodb_flush_neighbors = ${MARIADB_PROFILE_FLUSH_NEIGHBORS}
innodb_stats_persistent = ON
innodb_stats_auto_recalc = ON
innodb_lru_scan_depth = ${MARIADB_PROFILE_LRU_DEPTH}
innodb_io_capacity = ${MARIADB_PROFILE_IO_READ}
innodb_io_capacity_max = ${MARIADB_PROFILE_IO_WRITE}
innodb_read_io_threads = ${MARIADB_PROFILE_IO_THREADS}
innodb_write_io_threads = ${MARIADB_PROFILE_IO_THREADS}
innodb_flush_log_at_trx_commit = 2
EOF
  # The per-file knobs arrived in 11.0 (innodb_flush_method is deprecated
  # there).
  # loose-innodb_log_write_ahead_size = 4096 (1.22.59): redo writes padded to
  # 4 KiB on drives that report 512-byte blocks; inserts -2.5 % s on Intel,
  # no load slower on AMD.  loose-: older 11.x patch releases lack the key.
  # No comment line in the file: cnf_only_pool_changed compares comments too.
  if (( major >= 11 )); then
    cat <<'EOF'
# MariaDB 11.0+ per-file buffering knobs (OFF = O_DIRECT).
innodb_data_file_buffering = OFF
innodb_data_file_write_through = OFF
innodb_log_file_buffering = OFF
innodb_log_file_write_through = OFF
loose-innodb_log_write_ahead_size = 4096
EOF
  else
    cat <<'EOF'
# MariaDB 10.x uses the legacy flush method.
innodb_flush_method = O_DIRECT
EOF
  fi
  cat <<EOF
join_buffer_size = 512K
read_buffer_size = 512K
read_rnd_buffer_size = 512K
sort_buffer_size = 1M
tmp_table_size = ${MARIADB_PROFILE_TMP_MB}M
max_heap_table_size = ${MARIADB_PROFILE_TMP_MB}M
table_open_cache = ${MARIADB_PROFILE_OPEN_CACHE}
table_definition_cache = ${MARIADB_PROFILE_OPEN_CACHE}
innodb_open_files = ${MARIADB_PROFILE_OPEN_CACHE}
key_buffer_size = 32M
aria_pagecache_buffer_size = ${MARIADB_PROFILE_ARIA_MB}M
innodb_ft_result_cache_limit = $(mariadb_fts_result_limit_mb "$(mem_total_mb)")M
EOF
  # InnoDB full-text caches (1.22.50; any FULLTEXT table since 1.22.60, see
  # mariadb_fts_plan): only when a searched InnoDB FULLTEXT table exists.
  local fts_c fts_t
  fts_c=$(mariadb_fts_cache_mb "${MARIADB_FTS_MAX_INDEX_MB:-0}" "${MARIADB_FTS_TABLES:-0}")
  if (( fts_c > 0 )); then
    printf 'innodb_ft_cache_size = %sM\n' "$fts_c"
    fts_t=$(mariadb_fts_total_mb "$fts_c" "${MARIADB_FTS_TABLES:-0}")
    (( fts_t > 0 )) && printf 'innodb_ft_total_cache_size = %sM\n' "$fts_t"
  fi
  # Query cache (1.22.36 default; see mariadb_query_cache_opts_load): XenForo
  # pages +7.5..11.9 % on the Intel host, no tier slower.
  if (( ${MARIADB_PROFILE_QC_MB:-0} > 0 )); then
    cat <<EOF
query_cache_type = 1
query_cache_size = ${MARIADB_PROFILE_QC_MB}M
query_cache_limit = 1M
EOF
  else
    cat <<'EOF'
query_cache_size = 0
query_cache_type = 0
EOF
  fi
}

# The performance and logging directives have exactly one owner: this drop-in.
# install_mariadb() and optimize_mariadb() both call this helper, so the same
# hardware always produces the same bytes and a later --optimize has nothing
# left to rewrite.
write_mariadb_tuning_dropin() {
  local size_mb=$1
  local max_conn=${2:-}
  local cnf=${3:-/etc/mysql/mariadb.conf.d/99-setup-optimize.cnf}
  # Written beside the file and moved over it only when complete (1.22.52):
  # a write cut short on a full disk left a truncated drop-in that still
  # parsed, so MariaDB restarted on its defaults and the run reported OK.
  # The temporary name does not end in .cnf, so !includedir never reads it.
  local new="${cnf}.setup-new"
  mkdir -p "$(dirname "$cnf")" || return 1
  if ! {
    cat <<'EOF'
# BEGIN setup.sh optimize
# Hardware-aware MariaDB tuning; generated by setup.sh --optimize.
# [mysqld] is understood by MariaDB 10.11 (Ubuntu 24.04) and 11.8 (26.04).
[mysqld]
EOF
    mariadb_performance_settings "$size_mb" "$max_conn"
    mariadb_logging_settings
    printf '%s\n' '# END setup.sh optimize'
  } > "$new" || [[ $(tail -n 1 "$new" 2>/dev/null) != "# END setup.sh optimize" ]] \
     || ! chmod 644 "$new" || ! mv -f "$new" "$cnf"; then
    rm -f "$new"
    warn "Could not write ${cnf} (disk full?); the previous MariaDB tuning is kept"
    return 1
  fi
}

# Base (non-performance) settings in 50-server.cnf: charset, name resolution,
# secure_file_priv, local_infile=0 and the bind address.  The query cache
# moved to the tuning drop-in in 1.22.36 (mariadb_performance_settings);
# mariadb_strip_install_block removes the old size=0/type=0 lines here.
# Shared by the installer and --optimize so a host adopted by --optimize gets
# the same security-relevant defaults as a fresh install.  Performance keys
# live only in the 99-setup-optimize.cnf drop-in (write_mariadb_tuning_dropin).
mariadb_write_base_block() {
  local cnf=$1 bind=$2 tmp
  [[ -f $cnf ]] || return 1

  # secure_file_priv points here on both paths, so both paths create it
  # (an adopted host tuned by --optimize had the directive without the dir).
  mkdir -p /var/lib/mysql-files 2>/dev/null || true
  chown mysql:mysql /var/lib/mysql-files 2>/dev/null || true
  chmod 750 /var/lib/mysql-files 2>/dev/null || true

  # Comment out expire_logs_days if it is active.
  sed_in_place -E 's|^([[:space:]]*)expire_logs_days([[:space:]]*=)|\1#expire_logs_days\2|' "$cnf"

  # Configure bind-address in the packaged [mysqld] section if present.
  if grep -qE '^[[:space:]]*bind-address[[:space:]]*=' "$cnf"; then
    sed_in_place -E "s|^[[:space:]]*bind-address[[:space:]]*=.*|bind-address = ${bind}|" "$cnf"
  fi

  # Drop a previous managed block and append a fresh one, in a scratch copy
  # that replaces the file whole (1.22.53: the live file was truncated and
  # appended to, so a full disk left MariaDB a cut-off server section).
  local crc=0
  tmp=$(tmp_file) || return 1
  awk -v b="$MARIADB_BEGIN" -v e="$MARIADB_END" '
    $0 == b { skip = 1; next }
    $0 == e { skip = 0; next }
    !skip { print }
  ' "$cnf" > "$tmp" || return 1

  cat >> "$tmp" <<EOF
${MARIADB_BEGIN}
[mariadbd]
collation-server = utf8mb4_general_ci
character-set-server = utf8mb4

# MySQL-compatible REPEATABLE READ: XenForo 2.3 does not retry MariaDB's
# ER_CHECKREAD (1020, "Record has changed since last read") and MariaDB
# 11.6.2+ enables snapshot isolation by default.  A later .cnf drop-in can
# override this when an application is written for the stricter behaviour.
innodb_snapshot_isolation = 0
skip_name_resolve = 1
open_files_limit = $(nofile_internal mariadb 2>/dev/null || printf 524288)
secure_file_priv = /var/lib/mysql-files
local_infile = 0
innodb_read_only_compressed = OFF

EOF
  # An empty bind keeps the operator's choice: a host whose packaged
  # bind-address line is commented out listens on every interface on
  # purpose, and --optimize must not pin it back to loopback.
  if [[ -n $bind ]]; then
    cat >> "$tmp" <<EOF

bind-address = ${bind}
EOF
  fi
  printf '%s\n' "$MARIADB_END" >> "$tmp" || return 1
  commit_if_changed "$cnf" "$tmp" || crc=$?
  (( crc != 2 ))
}

# Wait up to N seconds for the server to answer SELECT 1 (install restart,
# --optimize restart and the rollback paths all need the same probe).
mariadb_wait_ready() {
  local attempts=${1:-30} i
  for (( i = 0; i < attempts; i++ )); do
    mariadb -e 'SELECT 1' >/dev/null 2>&1 && return 0
    sleep 1
  done
  return 1
}

configure_mariadb() {
  local size_mb=$1 bind=$2
  local cnf=/etc/mysql/mariadb.conf.d/50-server.cnf
  [[ -f $cnf ]] || die "MariaDB config ${cnf} not found"
  mariadb_write_base_block "$cnf" "$bind"
  write_mariadb_tuning_dropin "$size_mb"
  mariadb_query_cache_persist
  # A re-install on an old host must land in the same state as --optimize:
  # 99-setup-optimize.cnf is the only owner of the performance keys, so any
  # copy the packaged 50-server.cnf (or an old managed block) still carries is
  # removed here too.  Previously only --optimize did this, so a re-install
  # could leave two competing definitions.
  mariadb_strip_install_block "$size_mb" "${MARIADB_PROFILE_MAX_CONN:-0}" "$cnf"
}

# MariaDB backup utility.  It is downloaded from MYSQLBACKUP_REPO_URL
# (droplinxuser/mysqlbackup, branch MYSQLBACKUP_REPO_REF) on every install,
# never embedded, so a fix pushed to that repository reaches the next
# `--mariadb` run.  A failed download is not fatal: MariaDB itself is already
# installed by then, an existing /usr/local/bin/mysqlbkup.sh is left as it is,
# and the run warns that backups were not installed or updated.
install_mysqlbackup() {
  local user=$1 pass=$2
  ensure_state
  if ! dpkg-query -W -f='${Status}' lz4 2>/dev/null | grep -q 'ok installed'; then
    touch "${STATE_DIR}/lz4-installed"
  fi
  apt_install lz4
  if ! fetch_mysqlbackup; then
    if [[ -x /usr/local/bin/mysqlbkup.sh ]]; then
      warn "MariaDB backup utility NOT updated (download failed); the installed /usr/local/bin/mysqlbkup.sh is kept. Re-run --mariadb when ${MYSQLBACKUP_REPO_URL} is reachable"
    else
      warn "MariaDB backup utility NOT installed (download failed): there will be no nightly database dumps. Re-run --mariadb when ${MYSQLBACKUP_REPO_URL} is reachable"
    fi
    return 0
  fi
  # /root/tools/mysqlbackup-master holds the copy that was installed, for
  # reference; replace it as a whole so no file of an older copy lingers.
  rm -rf /root/tools/mysqlbackup-master
  mkdir -p /root/tools/mysqlbackup-master /var/www
  tar -C "$MYSQLBACKUP_SOURCE_DIR" --exclude=.git -cf - . \
    | tar --no-same-owner -xf - -C /root/tools/mysqlbackup-master \
    || die "Could not copy the MariaDB backup utility to /root/tools/mysqlbackup-master"
  chmod +x /root/tools/mysqlbackup-master/install /root/tools/mysqlbackup-master/mysqlbkup.sh
  # The upstream installer uses "mkdir" without -p; make it idempotent.
  sed_in_place 's|^mkdir "\$BACKUP_DIR"|mkdir -p "$BACKUP_DIR"|' \
    /root/tools/mysqlbackup-master/install

  # The credentials reach the file through the environment, never through a
  # sed command line that every local user could read in `ps`.
  write_mysqlbkup_credentials /root/tools/mysqlbackup-master/mysqlbkup.cnf.sample \
    "$user" "$pass" || die "Could not write the MariaDB backup credentials"

  # The upstream installer unconditionally overwrites /etc/mysqlbkup.config
  # with its sample.  Keep an operator's existing settings (BACKUP_DIR,
  # MAX_BACKUPS, compression) across a re-run; a fresh install still gets the
  # repository defaults.  The credentials file is regenerated from the current
  # admin password either way.
  local bkup_config_backup="" bkup_config_existed=0 bkup_install_output bkup_dir=""
  if [[ -f /etc/mysqlbkup.config ]]; then
    bkup_config_existed=1
    bkup_config_backup=$(tmp_file) || bkup_config_backup=""
    if [[ -n $bkup_config_backup ]]; then
      cp -a /etc/mysqlbkup.config "$bkup_config_backup" || bkup_config_backup=""
    fi
  fi
  bkup_install_output=$( cd /root/tools/mysqlbackup-master && ./install 2>&1 ) \
    || warn "mysqlbkup installer reported an issue"
  # The upstream installer prints a suggested cron line that differs from the
  # managed one and would invite a duplicate 03:03 backup job.  Drop just that
  # suggestion; keep the rest of the installer output in the run log.
  if [[ -n $bkup_install_output ]]; then
    printf '%s\n' "$bkup_install_output" \
      | grep -vE '^(Setup cron to run once a day|3 3 \* \* \* /usr/local/bin/mysqlbkup\.sh)' \
      || true
  fi
  if (( bkup_config_existed )); then
    if [[ -n $bkup_config_backup ]] \
       && cat -- "$bkup_config_backup" > /etc/mysqlbkup.config; then
      info "Preserved the existing /etc/mysqlbkup.config"
    else
      warn "Could not preserve /etc/mysqlbkup.config; keeping the installer default"
    fi
  elif [[ -f /etc/mysqlbkup.config ]] && grep -q '^MAX_BACKUPS=' /etc/mysqlbkup.config; then
    # Fresh install: keep 7 dumps, a week of nightly backups (1.22.40; it was
    # 30).  mysqlbkup.sh prunes the older ones after each verified dump.
    sed_in_place "s/^MAX_BACKUPS=.*/MAX_BACKUPS=${MYSQLBKUP_KEEP}/" /etc/mysqlbkup.config \
      || warn "Could not set MAX_BACKUPS=${MYSQLBKUP_KEEP} in /etc/mysqlbkup.config"
  fi
  # The upstream installer created only its sample BACKUP_DIR.  If an existing
  # config was preserved, make sure the directory it names exists too.
  if [[ -f /etc/mysqlbkup.config ]]; then
    bkup_dir=$(awk -F= '/^[[:space:]]*BACKUP_DIR[[:space:]]*=/{sub(/^[^=]*=/, ""); print; exit}' /etc/mysqlbkup.config) || bkup_dir=""
    bkup_dir=${bkup_dir%$'\r'}
    bkup_dir=${bkup_dir#\"}; bkup_dir=${bkup_dir%\"}
    bkup_dir=${bkup_dir#\'}; bkup_dir=${bkup_dir%\'}
    if [[ -n $bkup_dir ]]; then
      mkdir -p "$bkup_dir" 2>/dev/null || true
    fi
  fi
  if [[ -f /etc/mysqlbkup.cnf ]]; then
    chown root:root /etc/mysqlbkup.cnf 2>/dev/null || true
    chmod 600 /etc/mysqlbkup.cnf 2>/dev/null || true
  fi
  mkdir -p /var/www/mysql_database
  chmod 700 /var/www/mysql_database
  info "MariaDB Backup Installed"
}

# --optimize: bring an installed /usr/local/bin/mysqlbkup.sh up to date with
# MYSQLBACKUP_REPO_URL (1.22.40).  Only the script is replaced: the
# credentials in /etc/mysqlbkup.cnf and the settings in /etc/mysqlbkup.config
# are never touched (harden_system moves an old-default MAX_BACKUPS to 7, as
# before), and the installer is not run.  A host without the utility is left
# alone; so is one where a dump is running, and an unchanged script is not
# rewritten.  The previous script is kept in /var/backups.
optimize_mysqlbackup() {
  # _MBK_* exist only so the tests can run this without root.
  local bin=${_MBK_BIN:-/usr/local/bin/mysqlbkup.sh} tools=${_MBK_TOOLS:-/root/tools/mysqlbackup-master}
  local prev_dir=${_MBK_PREV_DIR:-/var/backups} new
  if [[ ! -f $bin ]]; then
    return 0
  fi
  opt_report "## MariaDB backup"
  if pgrep -f '[m]ysqlbkup\.sh|[m]ysqldump|[m]ariadb-dump' >/dev/null 2>&1; then
    opt_report "- Backup script: a dump is running; not updated this run"
    return 0
  fi
  if ! fetch_mysqlbackup; then
    opt_report "- Backup script: download failed; the installed script is kept"
    warn "MariaDB backup script not updated (download from ${MYSQLBACKUP_REPO_URL} failed); the installed one is kept"
    return 0
  fi
  new="${MYSQLBACKUP_SOURCE_DIR}/mysqlbkup.sh"
  if cmp -s "$new" "$bin"; then
    opt_report "- Backup script: up to date (${MYSQLBACKUP_REPO_REF})"
    return 0
  fi
  mkdir -p "$prev_dir"
  cp -p "$bin" "$prev_dir/setup-mysqlbkup.sh.prev" 2>/dev/null \
    || warn "Could not keep the previous backup script in $prev_dir"
  # Write next to the target and rename, so a cron job starting at this very
  # moment runs either the old or the new script, never half of one.
  if ! { cp "$new" "${bin}.setup-new" && chmod 755 "${bin}.setup-new" \
         && mv -f "${bin}.setup-new" "$bin"; }; then
    rm -f "${bin}.setup-new"
    warn "Could not update ${bin}; the installed script is kept"
    return 1
  fi
  # Keep the reference copy in step (its samples hold credentials: only the
  # script is replaced there too).
  if [[ -d $tools ]]; then
    cp "$new" "$tools/mysqlbkup.sh" 2>/dev/null && chmod 755 "$tools/mysqlbkup.sh" 2>/dev/null || true
  fi
  opt_report "- Backup script: updated from ${MYSQLBACKUP_REPO_URL} (${MYSQLBACKUP_REPO_REF}); previous copy in \`${prev_dir}/setup-mysqlbkup.sh.prev\`; credentials and settings untouched"
  info "Updated ${bin} from ${MYSQLBACKUP_REPO_URL} (${MYSQLBACKUP_REPO_REF})"
}

# A --mariadb re-run on a running server (1.22.53): when the regenerated
# configuration differs from OLD_DIR (the previous mariadb.conf.d) only in
# keys --optimize applies online or defers (cnf_only_pool_changed), apply
# them with SET GLOBAL like optimize_mariadb does and do not restart.  A
# re-run used to restart for a pool resize --optimize does online, with the
# web tier still serving.  Returns 1 when a restart is still needed.
mariadb_install_online_apply() { # old-dir size-mb [new-dir]
  local old_dir=$1 size_mb=$2 new_dir=${3:-/etc/mysql/mariadb.conf.d} name f live_mb
  local cnf old_cnf line
  cnf="${new_dir}/99-setup-optimize.cnf"
  old_cnf="${old_dir}/99-setup-optimize.cnf"
  [[ -d $old_dir && -f $old_cnf && -f $cnf ]] || return 1
  # Every other file must be the same, both ways.
  for f in "$old_dir"/* "$new_dir"/*; do
    [[ -e $f ]] || continue
    name=${f##*/}
    [[ $name == 99-setup-optimize.cnf ]] && continue
    cmp -s -- "${old_dir}/${name}" "${new_dir}/${name}" || return 1
  done
  cnf_only_pool_changed "$old_cnf" "$cnf" || return 1
  local -a OPT_REPORT=()
  MARIADB_QC_ONLINE_TRIED=0 MARIADB_REDO_REPORTED=0 OPT_MARIADB_QC_LINE=""
  if [[ "$(cnf_key_bytes "$old_cnf" innodb_buffer_pool_size)" != "$(cnf_key_bytes "$cnf" innodb_buffer_pool_size)" ]]; then
    mariadb -e "SET GLOBAL innodb_buffer_pool_size = $(( size_mb * 1024 * 1024 ))" 2>/dev/null || return 1
    live_mb=$(mariadb -N -B -e 'SELECT @@innodb_buffer_pool_size' 2>/dev/null \
      | awk '{printf "%d", $1 / 1024 / 1024}' || true)
    mariadb_pool_resize_short "$live_mb" "$size_mb" && return 1
    opt_report "- Applied buffer pool online: ${live_mb:-$size_mb}MB (no restart)"
  fi
  mariadb_apply_online_keys "$old_cnf" "$cnf" || return 1
  mariadb_query_cache_live_check "$cnf"
  mariadb_deferred_live_check "$cnf"
  for line in "${OPT_REPORT[@]}"; do info "MariaDB: ${line#- }"; done
  return 0
}

install_mariadb() {
  local user=${OPT[mariadb.user]}
  local pass=${OPT[mariadb.pass]}
  local size=${OPT[mariadb.size]}
  local bind
  local size_mb
  step "MariaDB"
  purged_unmark mariadb

  if [[ ${size,,} == auto ]]; then
    size_mb=$(service_mem_mb mariadb)
    info "MariaDB size=auto resolved to $(mb_to_config "$size_mb") (shared memory plan)"
  else
    size_mb=$(size_to_mb "$size")
    [[ -n $size_mb ]] || die "Could not parse MariaDB size '${size}'"
  fi

  bind=${OPT[mariadb.bind]:-127.0.0.1}
  if ! resolve_mariadb_bind "$bind"; then
    die "--mariadb bind='${bind}': ${BIND_BAD_TOKEN}"
  fi
  bind=$REPLY
  OPT[mariadb.bind]=$bind
  info "MariaDB bind-address: ${bind}"

  local -a bind_addrs
  local addr
  IFS=',' read -r -a bind_addrs <<< "$bind"
  for addr in "${bind_addrs[@]}"; do
    if [[ $addr != 127.* && $addr != "::1" ]]; then
      warn "MariaDB will also listen on ${addr}."
      warn "UFW does not open 3306 automatically; allow only trusted clients, e.g.: ufw allow from <client-ip> to any port 3306"
      warn "Remote clients also need a matching account, e.g.: CREATE USER 'app'@'<client-ip>' IDENTIFIED BY '...';"
      [[ $addr == 0.0.0.0 ]] && warn "0.0.0.0 exposes MariaDB on every interface; prefer explicit addresses."
      if ! is_local_ipv4 "$addr" && [[ $addr != 0.0.0.0 ]]; then
        warn "${addr} is not assigned to this host; MariaDB may fail to bind unless it is added to an interface first."
      fi
      break
    fi
  done

  # A re-run on a live host restarts MariaDB only when its configuration
  # changed (1.22.52): an unchanged one used to restart it anyway.
  local mdb_state_before="" mdb_sd_before="" mdb_paused=0
  if systemctl is-active --quiet mariadb 2>/dev/null; then
    mdb_state_before=$(service_conf_state /etc/mysql /etc/systemd/system/mariadb.service.d)
    mdb_sd_before=$(service_conf_state /etc/systemd/system/mariadb.service.d)
  fi
  configure_mariadb_apparmor
  # The package starts mariadb.service from its postinst.  Without the
  # drop-in that first start logs "Referenced but unset environment variable
  # ... MYSQLD_OPTS, _WSREP_NEW_CLUSTER" and runs with the stock file limit.
  mariadb_write_systemd_limits || true
  apt_install mariadb-server mariadb-client
  systemctl enable --now mariadb
  systemctl status mariadb --no-pager || true

  mariadb_write_systemd_limits || true

  # configure_mariadb rewrites 50-server.cnf and adds the tuning drop-in.
  # Keep a copy of the directory so a directive this Mariadb build rejects
  # does not leave a host that cannot restart after the next reboot (the
  # --optimize path already rolls back).
  local mdb_bk=""
  mdb_bk=$(tmp_dir mariadb-install.XXXXXX || true)
  [[ -n $mdb_bk ]] && cp -a /etc/mysql/mariadb.conf.d "$mdb_bk/" 2>/dev/null || mdb_bk=""
  configure_mariadb "$size_mb" "$bind"
  # Same audit trail as the optimizer report, so the install log records the
  # values a later --optimize would reproduce.
  info "MariaDB profile: buffer_pool=${MARIADB_PROFILE_BUFFER} redo_log=${MARIADB_PROFILE_LOG_SIZE} max_connections=${MARIADB_PROFILE_MAX_CONN} table_open_cache=${MARIADB_PROFILE_OPEN_CACHE} io_capacity=${MARIADB_PROFILE_IO_READ}/${MARIADB_PROFILE_IO_WRITE} thread_pool=${MARIADB_PROFILE_THREADS} $(mariadb_query_cache_summary)"

  ensure_log_dirs
  systemctl daemon-reload

  mariadb_wait_ready 30 || true

  # Same guard as --optimize: let the server parse the generated files before
  # the restart, so a rejected directive is reported instead of a dead unit.
  if command -v mariadbd >/dev/null 2>&1 \
     && ! mariadbd --defaults-file=/etc/mysql/my.cnf --help --verbose >/dev/null 2>&1; then
    warn "MariaDB rejected the generated configuration:"
    mariadbd --defaults-file=/etc/mysql/my.cnf --help --verbose 2>&1 | grep -iE 'error|unknown' | head -n 5 >&2 || true
    if [[ -n $mdb_bk && -d $mdb_bk/mariadb.conf.d ]]; then
      mv /etc/mysql/mariadb.conf.d "${mdb_bk}/rejected" \
        && mv "$mdb_bk/mariadb.conf.d" /etc/mysql/mariadb.conf.d \
        && warn "restored the previous MariaDB configuration (rejected copy kept in ${mdb_bk}/rejected)"
    fi
    return 1
  fi
  if [[ -n $mdb_state_before && $(service_conf_state /etc/mysql /etc/systemd/system/mariadb.service.d) == "$mdb_state_before" ]] \
     && systemctl is-active --quiet mariadb; then
    info "MariaDB: configuration unchanged; not restarted"
  elif [[ -n $mdb_state_before && -n $mdb_bk \
          && $(service_conf_state /etc/systemd/system/mariadb.service.d) == "$mdb_sd_before" ]] \
       && systemctl is-active --quiet mariadb \
       && mariadb_install_online_apply "${mdb_bk}/mariadb.conf.d" "$size_mb"; then
    info "MariaDB: changes applied online; not restarted"
  elif {
         # A live server restarts with the request tiers stopped, like
         # --optimize: PHP reconnecting while InnoDB preloads overwhelmed a
         # freshly started database.
         if [[ -n $mdb_state_before ]]; then opt_pause_web_frontends; mdb_paused=1; fi
         ! systemctl restart mariadb
       }; then
    journalctl -u mariadb -n 80 --no-pager || true
    # A file can parse and still fail at start (a buffer pool or redo log
    # the host cannot allocate, a socket path that does not exist).  Put the
    # working directory back and bring the server up on it, so the failed
    # install does not leave MariaDB stopped with the generated files live.
    if [[ -n $mdb_bk && -d $mdb_bk/mariadb.conf.d ]]; then
      mv /etc/mysql/mariadb.conf.d "${mdb_bk}/rejected" \
        && mv "$mdb_bk/mariadb.conf.d" /etc/mysql/mariadb.conf.d \
        && warn "MariaDB did not start with the generated configuration; restored the previous one (failed copy kept in ${mdb_bk}/rejected)"
      systemctl restart mariadb \
        || warn "MariaDB does not start on the restored configuration either"
    fi
    if (( mdb_paused )); then mariadb_wait_ready 30 || true; opt_resume_web_frontends || true; fi
    return 1
  fi
  # Same wait as mariadb_restart_probe: a large buffer pool on a slow disk
  # needs minutes, and the grants below fail on a server that is not up yet.
  mariadb_wait_ready 300 || true
  if (( mdb_paused )); then
    opt_resume_web_frontends || warn "Web frontends did not all resume after the MariaDB restart; check nginx/PHP-FPM"
  fi

  local eu ep sql host
  eu=$(sql_escape "$user")
  ep=$(sql_escape "$pass")
  # skip_name_resolve=1 means 127.0.0.1 is not translated to localhost, so an
  # account created only for 'user'@'localhost' cannot be used over TCP.
  # Create the same account for every loopback spelling.
  # The statements go in over stdin: a password inside `mariadb -e "..."` is
  # visible to every local user in the process list for as long as it runs.
  mariadb_ensure_local_user "$user" "$pass" 'ALL ON *.*' 'WITH GRANT OPTION'

  # MySQLTuner 2.9.3, shipped compressed in the checkout (1.22.41; it was a
  # 190 KB base64 blob that every run parsed).
  gzip -dc "${SCRIPT_DIR}/configs/tools/mysqltuner.pl.gz" > /root/mysqltuner.pl
  chmod 700 /root/mysqltuner.pl

  install_mysqlbackup "$user" "$pass"

  command -v mysqldump >/dev/null || die "mysqldump is missing; backups would fail"
  command -v mariadb-check >/dev/null || warn "mariadb-check is missing; the check cron will fail"

  systemctl status mariadb --no-pager || true
  mariadb-admin --version || true
  ok "MariaDB installed and configured"
}

# ---------------------------------------------------------------------------
# Valkey
# ---------------------------------------------------------------------------
# The live-tuning keys are shared so a fresh install and --optimize cannot
# disagree about maxmemory, backlog, lazy-free or I/O settings.
#
# io-threads is pinned to 1 (1.22.5: the io_threads opt-in was removed).
# io-threads-do-reads is not written (1.22.41): Valkey 8+ ignores it (reads
# follow io-threads); the writer's delete list still drops an old line.
valkey_tuning_lines() {
  local max_mb=$1 policy=$2
  cat <<EOF
maxmemory ${max_mb}mb
maxmemory-policy ${policy}
maxmemory-samples 10
maxclients $(valkey_maxclients)
tcp-backlog $(effective_backlog)
timeout 0
tcp-keepalive 300
hz 10
io-threads 1
lazyfree-lazy-eviction yes
lazyfree-lazy-expire yes
lazyfree-lazy-server-del yes
lazyfree-lazy-user-del yes
lazyfree-lazy-user-flush yes
EOF
}

# RDB snapshots (1.22.5, the new default): a snapshot every 5 minutes when
# at least one key changed, plus the one a clean shutdown or restart writes,
# so sessions and the warm cache survive restarts, rebuilds and BOLT.
# After a crash or power loss the cache starts empty (the snapshot
# loads only after a clean stop, see tools/valkey-build.sh pre).  No AOF.
# A failed snapshot (disk full, a fork refused) must never stop cache
# writes, hence stop-writes-on-bgsave-error no.  Every key exists in Valkey
# 7.2+ and is CONFIG SET-able (appendonly is left to the file).
VALKEY_SAVE_SCHEDULE="300 1"
# 1.22.5 F5: the shutdown save may fail (disk full) without blocking the
# exit (`shutdown-on-sigterm default force`): a stop or reboot then never
# hangs on a cache; the clean-stop guard (tools/valkey-build.sh post) sees
# the stale snapshot and the next start begins empty.
#
# 1.22.87: a server under that guard (the source-built valkey-server unit)
# takes no periodic snapshots: `save ""` and `shutdown-on-sigterm save
# force`.  The guard loads only a snapshot a clean stop wrote in its last
# 120 s, so the 5-minute ones were never read; each was a fork and a full
# write of the dataset (12 an hour on a busy cache) for nothing.  The
# shutdown still saves, now because the flag says so rather than because a
# schedule exists, so a clean restart keeps the cache and sessions as
# before.  A packaged or adopted server has no guard and keeps the schedule:
# after a crash its last snapshot is all it has.
valkey_rdb_guarded() { [[ ${1:-} == valkey ]] && valkey_unit_is_ours; }
valkey_persist_lines() { # [guarded]
  if [[ ${1:-} == guarded ]]; then
    printf '%s\n' 'save ""' 'appendonly no' 'rdbcompression yes' \
      'rdb-save-incremental-fsync yes' 'stop-writes-on-bgsave-error no' 'shutdown-on-sigterm save force'
    return 0
  fi
  printf '%s\n' "save ${VALKEY_SAVE_SCHEDULE}" 'appendonly no' 'rdbcompression yes' \
    'rdb-save-incremental-fsync yes' 'stop-writes-on-bgsave-error no' 'shutdown-on-sigterm default force'
}
# The runtime-settable part, for CONFIG SET before a restart or instead of one.
# `save ""` goes out as `save` with an empty value (CONFIG SET save "").
valkey_persist_runtime_settings() { # [guarded]
  valkey_persist_lines "${1:-}" | grep -v '^appendonly ' | sed 's/^save ""$/save/'
}

# 0 when the operator's persistence of an adopted cache is kept (1.22.5
# F2/F17): the marker a previous run wrote, or an unmanaged file with
# `appendonly yes` (a job/queue store).  One predicate for the writer,
# --optimize and the installer.  Such a store also keeps noeviction.
valkey_conf_keeps_persist() {
  local conf=$1
  [[ -f $conf ]] || return 1
  grep -qx '# setup.sh kept operator persistence' "$conf" \
    || { ! valkey_conf_managed "$conf" && [[ $(valkey_conf_get "$conf" appendonly) == yes ]]; }
}
# The policy to write for POLICY: noeviction moves to allkeys-lru (1.22.5)
# unless the store keeps its operator persistence.
valkey_policy_migrate() { # conf policy
  if [[ $2 == noeviction ]] && ! valkey_conf_keeps_persist "$1"; then printf 'allkeys-lru'; else printf '%s' "$2"; fi
}

# Client ceiling for the cache: every PHP worker can hold a few connections
# (persistent plus a transient one), plus admin/cron headroom.  A fixed 20000
# was far above what a small VPS can serve and below what a 512-worker host
# may open.
valkey_maxclients() {
  local children total
  children=$(php_pool_max_children 2>/dev/null || true)
  [[ $children =~ ^[0-9]+$ ]] || children=0
  (( ${OPT_PHP_CHILDREN:-0} > children )) && children=$OPT_PHP_CHILDREN
  total=$(( children * 4 + 2000 ))
  (( total < 10000 )) && total=10000
  (( total > 100000 )) && total=100000
  printf '%s' "$total"
}

# --valkey: build Valkey from its upstream release (lib/valkey-build.sh:
# hash-checked source, our own valkey-server.service with the package unit's
# hardening, the valkey user and directories, a seeded valkey.conf), then
# write the managed configuration exactly as --optimize does.  No apt.
install_valkey() {
  step "Valkey (compiled from source)"
  local why
  if pkg_ok redis-server; then
    warn "redis-server is installed; leaving it untouched because setup.sh never removes packages."
    warn "Valkey was not installed (remove the redis-server package first; this script installs its own Valkey build)."
    # A pre-existing Redis is not a failed install: the requested service is
    # already covered by a compatible cache.
    return 0
  fi
  if why=$(services_legacy_block valkey); then
    die "Valkey: ${why}. This script installs its own Valkey build; remove the package first. Nothing was changed"
  fi
  services_mem_allows valkey \
    || die "Valkey is not installed on hosts under the 4 GB class (nginx only). Nothing was changed"
  services_apt_pin_add "valkey-server valkey-tools"

  # Build (when there is none or check finds it stale), verify, install our
  # unit, create the valkey user and /var/lib/valkey, seed
  # /etc/valkey/valkey.conf only when it is missing, enable; a unit that is
  # down is started once below (valkey_build_start).  It
  # runs before the config writer below: the user must exist before
  # ensure_log_dirs creates /var/www/logs/valkey for it.
  if ! valkey_build_ensure full install info; then
    warn "Valkey: the source build or its activation failed (reason and log above); Valkey does not run on this host until a re-run of --valkey succeeds"
    return 1
  fi
  ensure_log_dirs

  local conf=/etc/valkey/valkey.conf before
  [[ -f $conf ]] || die "Valkey config ${conf} not found after the build's layout step"
  before=$(file_md5 "$conf")

  local valkey_mb policy
  if [[ -n ${OPT[valkey.ram]:-} && ${OPT[valkey.ram],,} != auto ]]; then
    valkey_mb=$(size_to_mb "${OPT[valkey.ram]}")
  else
    valkey_mb=$(service_mem_mb valkey)
  fi
  # Preserve a policy value a previous setup.sh tune wrote, exactly like
  # --optimize does; only a fresh (unmanaged) config falls back to the
  # documented default.  Without this a re-install silently reset
  # `--valkey policy=volatile-lru` to allkeys-lru.
  policy=${OPT[valkey.policy]:-}
  if [[ -z $policy ]] && valkey_conf_managed "$conf"; then
    policy=$(valkey_conf_get "$conf" maxmemory-policy)
  fi
  # An adopted store whose operator persistence is kept also keeps its
  # noeviction (F2/F17: a queue store must fail writes, not lose keys).
  if [[ -z $policy ]] && valkey_conf_keeps_persist "$conf" \
     && [[ $(valkey_conf_get "$conf" maxmemory-policy) == noeviction ]]; then
    policy=noeviction
  fi
  [[ -n $policy ]] || policy=allkeys-lru
  # 1.22.5: noeviction is no longer offered (a full cache failed every
  # write); a host that still has it moves to the default.
  if [[ $policy == noeviction ]]; then
    policy=$(valkey_policy_migrate "$conf" "$policy")
    if [[ $policy == noeviction ]]; then
      info "Valkey: maxmemory-policy noeviction kept: this valkey keeps operator persistence (appendonly yes) and holds data; allkeys-lru would evict it"
    else
      info "Valkey: maxmemory-policy noeviction is no longer supported; using allkeys-lru (size --valkey ram= to hold sessions plus cache)"
    fi
  fi
  # io-threads is always 1 (valkey_tuning_lines; the opt-in was removed in
  # 1.22.5).  A managed file a previous run wrote with more moves back.
  local vk_io
  vk_io=$(valkey_conf_get "$conf" io-threads)
  if valkey_conf_managed "$conf" && [[ -n $vk_io && $vk_io != 1 ]]; then
    info "Valkey: io-threads ${vk_io} reset to 1 (the io_threads option was removed in 1.22.5)"
  fi

  # Keep a socket path an operator already uses: application configs and
  # remote clients point at it, and the writer below would otherwise rewrite
  # `unixsocket` to the default on every re-install.  The seeded file
  # (tools/valkey-build.sh conf_template) already names the default
  # socket, so a fresh install keeps /run/valkey/valkey.sock either way.
  local socket
  socket=$(valkey_conf_get "$conf" unixsocket)
  [[ -n $socket ]] || socket=/run/valkey/valkey.sock

  # Socket only (port 0; 1.22.28 removed --valkey tcp=on) unless an
  # application, a live TCP client or an operator bind still needs TCP
  # (valkey_tcp_decide).
  local tcp_mode tcp_note vk_active=0
  systemctl is-active --quiet valkey-server 2>/dev/null && vk_active=1
  valkey_tcp_decide "$conf" valkey "$VALKEY_CLI_BIN" "$socket" "" "$vk_active"
  tcp_mode=$VALKEY_TCP_MODE
  for tcp_note in "${VALKEY_TCP_NOTES[@]}"; do info "Valkey: ${tcp_note}"; done

  # One writer for the base and tuning directives, shared with --optimize.
  # "adopt" is passed on install too: a re-install of an existing host must
  # not wipe AOF persistence or rebind a cache that serves other app servers.
  # The keep logic only fires for an unmanaged file with non-default values or
  # for a marker a previous tune wrote, so a fresh install is unaffected.
  # A failed write keeps the old file, and the server is not restarted.
  valkey_apply_config "$conf" valkey "$valkey_mb" "$policy" "$socket" adopt "$tcp_mode" \
    || { warn "Valkey: ${conf} was not written; the previous configuration stays, no restart"; return 1; }
  info "Valkey maxmemory: ${valkey_mb} MB (${policy}; shared memory plan)"
  tail -24 "$conf"

  # Our unit already carries LimitNOFILE/LimitCORE and the log directory in
  # ReadWritePaths, so no limits drop-in is written for valkey-server.
  "$VALKEY_SERVER_BIN" -v
  # One restart loads the written file.  A re-run that changed nothing does
  # not restart.  Since 1.22.5 the running server gets the snapshot
  # schedule first, so its shutdown writes dump.rdb and the restart reloads
  # the cache and sessions instead of emptying them.
  # 1.22.35: a unit that is down (a fresh install: valkey_build_ensure left
  # it down with BOLT applied) starts once here, with a binary fallback.
  # A failure before this line leaves it down; its marker stays while it
  # is down, so the next --valkey or --optimize still falls back.
  systemctl enable valkey-server >/dev/null 2>&1 || true
  if ! systemctl is-active --quiet valkey-server; then
    valkey_build_start info "$socket" || { warn "Valkey did not start (journalctl -u valkey-server)"; return 1; }
  elif [[ $(file_md5 "$conf") != "$before" ]]; then
    if [[ -S $socket ]] && ! grep -qx '# setup.sh kept operator persistence' "$conf"; then
      if valkey_rdb_guarded valkey; then
        valkey_live_persist_on --guarded "$VALKEY_CLI_BIN" -s "$socket" || true
      else
        valkey_live_persist_on "$VALKEY_CLI_BIN" -s "$socket" || true
      fi
    fi
    systemctl restart valkey-server
  fi
  systemctl status valkey-server -l --no-pager || true

  # Local PHP workers should use the Unix socket instead of opening a fresh
  # TCP connection (and burning an ephemeral port) for every request.  They
  # inherit the valkey group only after a restart.
  if valkey_ensure_www_group valkey; then
    restart_php_workers_for_group valkey
  fi

  # Ask the socket this run just wrote: an adopted configuration may keep an
  # operator bind/port, and then the default 127.0.0.1:6379 is not Valkey.
  # The CLI is the build's own (absolute path; cron and root shells may lack
  # /usr/local/bin).
  wait_for_cmd 20 valkey_pong "$VALKEY_CLI_BIN" -s "$socket" || true
  "$VALKEY_CLI_BIN" -s "$socket" ping \
    || warn "Valkey did not answer PING on ${socket} (a requirepass in the adopted configuration needs AUTH)"
  ok "Valkey installed and running (compiled)"
}

# Base and tuning directives for Valkey.  Active copies of every
# managed key are removed and the canonical block appended once, so a fresh
# install and --optimize write byte-identical files and an old profile with
# "protected-mode no" is upgraded without contradictory duplicates.
# Operator directives outside the managed set survive.
#
# Persistence (1.22.5): RDB snapshots every 5 minutes (valkey_persist_lines;
# 1.22.87: only at shutdown under the clean-stop guard)
# into dbfilename (dump.rdb unless the file names another) under dir (the
# file's own, else /var/lib/KIND), no AOF.  An adopted server's RDB data is
# therefore kept, not switched off as before.
#
# ADOPT (7th argument "adopt", passed by --optimize) protects a cache that
# setup.sh did not install: when its configuration has AOF persistence on
# (queues, sessions) or binds an address other than loopback (other app
# servers), those lines are kept and marked, and stay kept on later runs.
# Turning persistence off or rebinding such a service loses data or cuts
# clients off on the restart that follows.
#
# TCP (8th argument, 1.22.5, decided by valkey_tcp_decide): "socket" writes
# `port 0` (socket only) and remembers the TCP port in a marker, "tcp"
# writes that TCP port.  Empty leaves any port line as it is.  A kept
# operator bind always keeps TCP.
valkey_apply_config() {
  local conf=$1 kind=$2 max_mb=$3 policy=$4 socket=${5:-} adopt=${6:-} tcp=${7:-}
  local keep_persist="" keep_bind="" dir dbfile port port_re=""
  [[ -n $socket ]] || socket="/run/${kind}/${kind}.sock"
  if [[ $adopt == adopt ]]; then
    if valkey_conf_keeps_persist "$conf"; then
      keep_persist=$(grep -E '^[[:space:]]*(save|appendonly|rdbcompression|rdb-save-incremental-fsync|stop-writes-on-bgsave-error|shutdown-on-sigterm)[[:space:]]' "$conf" || true)
    fi
    keep_bind=$(valkey_conf_operator_bind "$conf")
  fi
  [[ -n $keep_bind && $tcp == socket ]] && tcp=tcp
  dir=$(valkey_conf_get "$conf" dir)
  [[ -n $dir ]] || dir=/var/lib/${kind}
  dbfile=$(valkey_conf_get "$conf" dbfilename)
  [[ -n $dbfile ]] || dbfile=dump.rdb
  port=$(valkey_conf_tcp_port "$conf")
  [[ -n $tcp ]] && port_re='|port'
  # The whole new file is staged and swapped in once (1.22.60): deleting the
  # managed keys in place and appending after meant a full disk left a
  # config with no maxmemory, bind, port 0 or socket, and the caller then
  # restarted on it.  On failure the old file stays and 1 is returned.
  local tmp block crc=0
  # The block is built first and appended with one write, so a short write
  # is seen (the x keeps the trailing newline through the substitution).
  block=$( {
    printf '%s\n' '# setup.sh managed valkey' \
      'supervised systemd' \
      "logfile ${LOG_ROOT}/${kind}/${kind}.log"
    if [[ -n $keep_persist ]]; then
      printf '%s\n' '# setup.sh kept operator persistence' "$keep_persist"
    else
      if valkey_rdb_guarded "$kind"; then valkey_persist_lines guarded; else valkey_persist_lines; fi
    fi
    printf '%s\n' "dir ${dir}" "dbfilename ${dbfile}"
    case $tcp in
      socket) printf '%s\n' "# setup.sh socket-only: tcp port ${port}" 'port 0' ;;
      tcp)    printf '%s\n' "port ${port}" ;;
    esac
    if [[ -n $keep_bind ]]; then
      printf '%s\n' '# setup.sh kept operator bind' "$keep_bind"
    else
      printf '%s\n' 'bind 127.0.0.1 -::1'
    fi
    printf '%s\n' 'protected-mode yes' \
      "unixsocket ${socket}" \
      'unixsocketperm 770'
    valkey_tuning_lines "$max_mb" "$policy"
  }; printf x )
  block=${block%x}
  tmp=$(tmp_file) || { write_failed "$conf" "no scratch file"; return 1; }
  if [[ -f $conf ]]; then
    sed -E \
      -e '/^# setup\.sh (kept operator (persistence|bind)|socket-only: tcp port [0-9]+)$/d' \
      -e "/^[[:space:]]*(bind|protected-mode|save|maxmemory|maxmemory-policy|maxmemory-samples|supervised|io-threads|io-threads-do-reads|tcp-backlog|tcp-keepalive|timeout|maxclients|hz|appendonly|lazyfree-[a-z-]+|unixsocket|unixsocketperm|logfile|dir|dbfilename|rdbcompression|rdb-save-incremental-fsync|stop-writes-on-bgsave-error|shutdown-on-sigterm${port_re})[[:space:]]/d" \
      -e '/^# setup\.sh managed valkey$/d' \
      "$conf" > "$tmp" || { write_failed "$conf" "staging copy"; return 1; }
  fi
  printf '%s' "$block" >> "$tmp" || { write_failed "$conf" "staging copy"; return 1; }
  commit_if_changed "$conf" "$tmp" || crc=$?
  (( crc != 2 ))
}

# The operator's non-loopback `bind` line an adopted cache keeps (other app
# servers reach it over TCP); empty when there is none.  Kept once means
# kept on later runs (the marker).
valkey_conf_operator_bind() {
  local conf=$1 bind_line
  [[ -f $conf ]] || return 0
  bind_line=$(grep -E '^[[:space:]]*bind[[:space:]]' "$conf" | tail -n1 || true)
  if [[ -n $bind_line ]] && { grep -qx '# setup.sh kept operator bind' "$conf" \
     || { ! valkey_conf_managed "$conf" \
          && [[ -n $(printf '%s\n' "$bind_line" | tr -s '[:space:]' '\n' | grep -vxE 'bind|-?127\.0\.0\.1|-?::1|localhost' || true) ]]; }; }; then
    printf '%s' "$bind_line"
  fi
  return 0
}

# The TCP port this cache serves (or served before it went socket-only):
# the file's non-zero `port`, else the port the socket-only marker
# remembers, else 6379.
valkey_conf_tcp_port() {
  local conf=$1 p=""
  [[ -f $conf ]] && p=$(awk '$1 == "port" { v = $2 } END { print v }' "$conf" 2>/dev/null || true)
  if [[ ! $p =~ ^[1-9][0-9]*$ ]]; then
    p=$(sed -nE 's/^# setup\.sh socket-only: tcp port ([1-9][0-9]*)$/\1/p' "$conf" 2>/dev/null | tail -n1 || true)
  fi
  [[ $p =~ ^[1-9][0-9]*$ ]] || p=6379
  printf '%s' "$p"
}

# True when FILE already carries the block setup.sh wrote, i.e. the values in
# it are this tool's output (and may be preserved) rather than distro defaults.
valkey_conf_managed() {
  [[ -f ${1:-} ]] && grep -qx '# setup.sh managed valkey' "$1"
}

# Value of KEY in a space-delimited Valkey/Redis conf; empty when absent.
# One reader for the installer and --optimize (ini_get cannot parse this
# format: values are separated by whitespace, not '=').
valkey_conf_get() {
  local file=$1 key=$2
  [[ -f $file ]] || return 0
  awk -v k="$key" '$1 == k { print $2; exit }' "$file"
}

# Runtime-settable subset of valkey_tuning_lines (everything except the
# startup-only keys), derived from the same helper so the live process and
# the file cannot drift apart.
valkey_runtime_settings() {
  # io-threads-do-reads is immutable on Redis 7 and unknown to CONFIG SET on
  # Valkey 8+ (measured: "Unknown option" on 9.0.4); sending it made every
  # online tune fail and forced a cache-wiping restart.
  valkey_tuning_lines "$@" | grep -vE '^(tcp-backlog|io-threads|io-threads-do-reads) '
}

# Add www-data to the cache's group for the Unix socket.  Returns 0 only when
# the membership changed (the PHP workers then need a restart to pick it up).
valkey_ensure_www_group() {
  local group=$1
  if ! getent group "$group" >/dev/null 2>&1; then
    warn "Service group ${group} does not exist; the Unix socket will not be accessible to www-data"
    return 1
  fi
  id -nG www-data 2>/dev/null | grep -qw "$group" && return 1
  if usermod -aG "$group" www-data 2>/dev/null; then
    return 0
  fi
  warn "Could not add www-data to the ${group} group"
  return 1
}

# valkey_pong CLI [ARGS...]: e.g. valkey_pong valkey-cli -s /run/valkey/valkey.sock
# LOADING counts as up (1.22.5): a restarted server reads its RDB snapshot
# before it answers PING, and a large one takes longer than the probe waits.
valkey_pong() { local cli=$1; shift; "$cli" "$@" ping 2>/dev/null | grep -qE "^(PONG|\(error\) LOADING|LOADING)"; }

# CONFIG SET the snapshot schedule on the running server (CLI [ARGS...]),
# so the shutdown of the restart that follows writes dump.rdb and the new
# process reloads it.  Non-zero when one setting was refused.
valkey_live_persist_on() { # [--guarded] cli [endpoint args...]
  local mode='' cli k v
  [[ ${1:-} == --guarded ]] && { mode=guarded; shift; }
  cli=$1; shift
  while read -r k v; do
    [[ -n $k ]] || continue
    "$cli" "$@" CONFIG SET "$k" "$v" 2>/dev/null | grep -qx OK || return 1
  done < <(valkey_persist_runtime_settings "$mode")
  return 0
}

# --purge valkey, once the units are stopped (F15/F30): put back the TCP port
# the socket-only marker remembers and drop the clean-stop guard's state
# files.  When a snapshot
# written by the source build (VERSION, from build.info) is left, say that a
# packaged valkey-server older than it cannot load it.  Data stays.
valkey_purge_cache_conf() { # conf kind [source-build version]
  local conf=$1 kind=$2 ver=${3:-} p dir dbf dump
  [[ -f $conf ]] || return 0
  p=$(sed -nE 's/^# setup\.sh socket-only: tcp port ([1-9][0-9]*)$/\1/p' "$conf" | tail -n1 || true)
  if [[ -n $p ]]; then
    sed_in_place -E "s/^port 0\$/port ${p}/; /^# setup\\.sh socket-only: tcp port [0-9]+\$/d" "$conf"
    info "${kind^}: TCP port ${p} restored in ${conf} (was socket-only)"
  fi
  dir=$(valkey_conf_get "$conf" dir); [[ -n $dir ]] || dir=/var/lib/${kind}
  dbf=$(valkey_conf_get "$conf" dbfilename); [[ -n $dbf ]] || dbf=dump.rdb
  rm -f "$dir/.setup-started" "$dir/.setup-clean-stop"
  dump=$dir/$dbf
  if [[ $kind == valkey && -n $ver && -f $dump ]]; then
    warn "Valkey: ${dump} was written by the source-built Valkey ${ver} (kept). A packaged valkey-server older than ${ver} cannot load it and will not start: before installing the package, move it aside (mv ${dump} ${dump}.${ver})"
  fi
  return 0
}

# Run a probe once per second until it succeeds or N attempts are used up.
wait_for_cmd() {
  local attempts=$1 i
  shift
  for (( i = 1; i < attempts; i++ )); do
    "$@" >/dev/null 2>&1 && return 0
    sleep 1
  done
  "$@" >/dev/null 2>&1
}

# Write a systemd drop-in (0644) only when its content changed.  Returns 0
# when the file was created or changed, so the caller reloads/restarts, and 1
# when it was already identical.
write_service_limits_dropin() {
  local path=$1 content=$2 before=""
  mkdir -p "$(dirname "$path")"
  # Leave an identical file alone: rewriting it bumps the mtime, and systemd
  # then reports "unit file ... changed on disk, run daemon-reload" on every
  # later systemctl call although nothing changed (seen after --upgrade-php).
  if [[ -f $path ]] && [[ "$(cat -- "$path")" == "$content" ]]; then
    [[ $(stat -c '%a' "$path" 2>/dev/null) == 644 ]] || chmod 644 "$path"
    return 1
  fi
  printf '%s\n' "$content" > "$path"
  chmod 644 "$path"
  return 0
}

mariadb_write_systemd_limits() {
  local src="${SCRIPT_DIR}/configs/mariadb/limit_nofile.conf" content
  [[ -f $src ]] || die "The MariaDB limits drop-in ${src} is missing from this checkout"
  content=$(<"$src")
  # LimitNOFILE from the shared plan (nofile_plan in lib/optimize.sh); the
  # file in configs/ carries the 1.22.4 value, which is the plan's floor.
  content=$(printf '%s\n' "$content" | sed -E "s/^LimitNOFILE=[0-9]+$/LimitNOFILE=$(nofile_unit mariadb 2>/dev/null || printf 1048576)/")
  write_service_limits_dropin /etc/systemd/system/mariadb.service.d/limits.conf "$content"
}

# ---------------------------------------------------------------------------
# Elasticsearch
# ---------------------------------------------------------------------------
# Install and --optimize share one copy of the managed YAML block and one
# systemd drop-in.  Previously each path wrote its own file name and key list,
# so an optimize after install left two competing definitions.
elasticsearch_strip_managed() {
  local file=$1 include_base=${2:-0} tmp
  [[ -f $file ]] || return 0
  tmp=$(tmp_file)
  awk -v b="$ES_BEGIN" -v e="$ES_END" -v ib="$include_base" '
    $0 == "# BEGIN setup.sh optimize" { skip = 1; next }
    $0 == "# END setup.sh optimize" { skip = 0; next }
    $0 == b && ib == 1 { skip = 1; next }
    $0 == e && ib == 1 { skip = 0; next }
    !skip { print }
  ' "$file" > "$tmp"
  cat "$tmp" > "$file"
}

elasticsearch_comment_keys() {
  local file=$1 key
  shift
  for key in "$@"; do
    sed_in_place -E "s|^[[:space:]]*${key//./\\.}[[:space:]]*:.*|#&|" "$file"
  done
}

# 0 when the managed block already preloads the whole index (the memory
# plan's hysteresis keeps it on while the index itself still fits).
elasticsearch_preload_active() {
  local yml=${ES_YML:-/etc/elasticsearch/elasticsearch.yml}
  [[ -r $yml ]] || return 1
  sed -n '/^# BEGIN setup.sh optimize$/,/^# END setup.sh optimize$/p' "$yml" 2>/dev/null \
    | grep -qxF 'index.store.preload: ["*"]'
}

elasticsearch_write_performance_block() {
  local file=$1 cpus search_threads write_threads
  cpus=$(effective_cpus 2>/dev/null || echo 1)
  [[ $cpus =~ ^[0-9]+$ ]] && (( cpus > 0 )) || cpus=1
  # Elasticsearch defaults to ~1.5*n CPU search threads and n write threads.
  # On a shared web/database host a simple query was measured bursting to 10
  # cores; scale the pools with the effective CPU count and cap them so the
  # search tier cannot starve PHP and MariaDB.
  # A 1-2 vCPU host must not reserve four search threads that PHP and
  # MariaDB need; Elasticsearch also rejects write.size above processors+1.
  search_threads=$(( cpus / 2 ))
  (( search_threads < 1 )) && search_threads=1
  (( search_threads > 16 )) && search_threads=16
  # cpus/4 is always below the processors+1 ceiling Elasticsearch enforces.
  write_threads=$(( cpus / 4 ))
  (( write_threads < 1 )) && write_threads=1
  (( write_threads > 8 )) && write_threads=8
  # indices.query.bool.max_clause_count has been ignored since 8.0 and
  # search.max_buckets 65536 is the default; both are still commented out of
  # older files so no stale line remains.  node.processors tells every other
  # thread pool (get, management, refresh, flush, merge) about the cgroup
  # quota the two sized pools already follow.
  # xpack.ml.enabled: false (1.22.5): a search-only node for forum/blog search
  # never uses machine learning, and on x86_64 the ml role starts a native
  # controller process whose memory the plan does not book.  Static: it
  # takes effect with the restart --optimize already does when this block
  # changes.
  # Every index file is loaded into the page cache when the index opens, so
  # search never reads the store from disk after a restart or boot.  Only
  # written when the memory plan found room for the whole index
  # (OPT_ES_PRELOAD); a static setting, so it applies at the next start.
  # An operator's own preload line is commented out only when ours replaces
  # it (two keys would stop Elasticsearch); otherwise it is left alone.
  local preload="" has_net=0
  # http.host/transport.host are commented only when network.host will
  # control the bind (the managed base block, or an adopted node that already
  # sets network.host).  A hand-managed node that binds with http.host and
  # has no network.host keeps its listener: commenting it would silently move
  # the node to localhost.
  if grep -qE '^[[:space:]]*network\.host[[:space:]]*:' "$file" 2>/dev/null; then
    has_net=1
  fi
  local -a keys=(bootstrap.memory_lock indices.query.bool.max_clause_count
    indices.memory.index_buffer_size indices.fielddata.cache.size
    search.max_buckets action.destructive_requires_name
    http.compression http.max_content_length
    thread_pool.search.size thread_pool.write.size node.processors
    xpack.ml.enabled)
  if (( has_net )); then keys+=(http.host transport.host); fi
  if (( ${OPT_ES_PRELOAD:-0} )); then
    preload=$'index.store.preload: ["*"]\n'
    keys+=(index.store.preload)
  fi
  elasticsearch_comment_keys "$file" "${keys[@]}"
  cat >> "$file" <<EOF
# BEGIN setup.sh optimize
bootstrap.memory_lock: true
node.processors: ${cpus}
indices.memory.index_buffer_size: 20%
indices.fielddata.cache.size: 20%
action.destructive_requires_name: true
http.compression: true
http.max_content_length: 200mb
thread_pool.search.size: ${search_threads}
thread_pool.write.size: ${write_threads}
xpack.ml.enabled: false
${preload}# END setup.sh optimize
EOF
  chmod 644 "$file"
}

# Elasticsearch refuses to start when vm.max_map_count is too low.  Always
# own the managed drop-in so the value survives a reboot, and raise the live
# value only when it is lower (a runtime value raised by hand must not hide a
# missing persistent file).  Shared by install and --optimize.
ensure_es_max_map_count() {
  local f=/etc/sysctl.d/99-elasticsearch.conf rc=0
  ensure_state
  # --purge must be able to remove the file and put the boot value back.
  record_original "$f" sysctl.d-99-elasticsearch.conf || return 1
  record_sysctl_values vm.max_map_count
  if [[ $(cat "$f" 2>/dev/null) != 'vm.max_map_count = 1048576' ]]; then
    printf 'vm.max_map_count = 1048576\n' > "$f"
    chmod 644 "$f"
    ES_MAP_COUNT_NOTE="vm.max_map_count ensured in ${f}"
  fi
  if [[ $(sysctl -n vm.max_map_count 2>/dev/null || echo 0) -lt 1048576 ]]; then
    sysctl -w vm.max_map_count=1048576 >/dev/null 2>&1 || rc=1
  fi
  return "$rc"
}
ES_MAP_COUNT_NOTE=""

# The complete managed YAML: base block (cluster name, bind, paths,
# single-node discovery, security flags) followed by the performance block.
# With an empty host the existing network.host is kept (an adopted node keeps
# its bind); the base block is then only rewritten when it is already managed.
elasticsearch_write_managed_yaml() {
  local yml=$1 host=${2:-}
  if [[ -n $host ]]; then
    elasticsearch_write_base_config "$yml" "$host"
  elif grep -qxF "$ES_BEGIN" "$yml"; then
    # One address per line: a list or a trailing comment added inside the
    # managed block must come back as the same addresses.
    host=$(elasticsearch_yaml_hosts "$yml" 'network[.]host')
    [[ -n $host ]] || host=localhost
    elasticsearch_write_base_config "$yml" "$host"
  fi
  # Drop a previous managed block so repeated runs stay idempotent, then
  # append the performance block.
  elasticsearch_strip_managed "$yml"
  elasticsearch_write_performance_block "$yml"
  ES_MANAGED_HOST=${host//$'\n'/, }
}
ES_MANAGED_HOST=""

# Same writer as the PHP/MariaDB drop-ins; returns 0 when the file changed.
# UMask=0027 makes the JVM create its logs 0640 like every other service in
# /var/www/logs; without it a fresh install left them 0644 until the next
# --optimize tightened them, and every rotation reopened them 0644.
elasticsearch_write_systemd_limits() {
  # LimitNOFILE from the shared plan (nofile_plan in lib/optimize.sh).
  local nofile
  nofile=$(nofile_unit elastic 2>/dev/null || printf 1048576)
  write_service_limits_dropin /etc/systemd/system/elasticsearch.service.d/limits.conf \
    $'[Service]\nLimitMEMLOCK=infinity\nLimitNOFILE='"${nofile}"$'\nLimitNPROC=4096\nUMask=0027'
}

# Base (non-performance) YAML: cluster name, bind, paths, single-node discovery
# and security flags.  install and --optimize share this helper; previously the
# block existed only after a fresh install, so tuning a host that already had
# Elasticsearch left xpack.security disabled only by luck.
# HOST is one address, or several on separate lines (written as a flow list).
elasticsearch_write_base_config() {
  local yml=$1 host='"'${2//$'\n'/'", "'}'"'
  [[ $2 != *$'\n'* ]] || host="[${host}]"
  # Drop previous managed blocks, including the one written by
  # `setup.sh --optimize`; otherwise duplicates make Elasticsearch refuse to
  # start.
  elasticsearch_strip_managed "$yml" 1
  elasticsearch_comment_keys "$yml" \
    cluster.name network.host http.host transport.host http.port \
    path.logs path.data discovery.type \
    xpack.security.enabled xpack.security.enrollment.enabled \
    cluster.initial_master_nodes
  cat >> "$yml" <<EOF
${ES_BEGIN}
cluster.name: essearch
network.host: ${host}
http.port: 9200
path.data: /var/lib/elasticsearch
path.logs: ${LOG_ROOT}/elasticsearch
discovery.type: single-node
xpack.security.enabled: false
xpack.security.enrollment.enabled: false
#cluster.initial_master_nodes: [""]
${ES_END}
EOF
  chmod 644 "$yml"
}

install_elastic() {
  local host=${OPT[elastic.host]:-localhost}
  local ram=${OPT[elastic.ram]:-auto}
  local ram_lc=${ram,,}
  local ram_mb ram_total_mb
  step "Elasticsearch"
  purged_unmark elastic

  ram_total_mb=$(mem_total_mb)
  if [[ $ram_lc == auto ]]; then
    ram_mb=$(service_mem_mb elastic)
    info "Elasticsearch heap auto-resolved to ${ram_mb} MB (shared memory plan)"
    ram_lc="${ram_mb}m"
  else
    ram_mb=$(size_to_mb "$ram_lc")
    [[ $ram_mb =~ ^[0-9]+$ ]] || die "Could not parse Elasticsearch heap '${ram}'"
    # The plan normalised the explicit value to the 512 MB step --optimize
    # writes; use that so both paths produce the same -Xmx.
    (( ${OPT_ES_BUDGET_MB:-0} > 0 )) && ram_mb=$OPT_ES_BUDGET_MB
  fi
  if (( ram_mb > ram_total_mb / 2 )); then
    warn "Elasticsearch heap (${ram_lc}) exceeds 50% of RAM; the kernel may OOM-kill it."
  fi

  case "$host" in
    localhost|127.0.0.1|::1) ;;
    *)
      warn "Elasticsearch is configured with xpack.security disabled on host '${host}'."
      warn "Do not expose port 9200 to untrusted networks; put it behind a firewall or enable X-Pack security/TLS."
      ;;
  esac

  # Restarted on a re-run only when its configuration changed (1.22.52).
  local es_state_before=""
  if systemctl is-active --quiet elasticsearch 2>/dev/null; then
    es_state_before=$(service_conf_state /etc/elasticsearch /etc/systemd/system/elasticsearch.service.d)
  fi
  apt_install elasticsearch
  ensure_log_dirs

  ensure_es_max_map_count || warn "Could not set vm.max_map_count"

  local yml=/etc/elasticsearch/elasticsearch.yml es_url
  [[ -f $yml ]] || die "Elasticsearch config ${yml} not found"

  elasticsearch_write_managed_yaml "$yml" "$host"
  es_url=$(elasticsearch_http_url "$yml")

  elasticsearch_write_systemd_limits || true

  mkdir -p /etc/elasticsearch/jvm.options.d
  write_es_jvm_options "$ram_mb"

  # (The Groovy date-weighting script older releases wrote here was dead
  # since Elasticsearch 6 removed Groovy scripting; XenForo Enhanced Search
  # uses Painless inline scripts.)
  systemctl daemon-reload
  systemctl enable elasticsearch.service
  if [[ -n $es_state_before && $(service_conf_state /etc/elasticsearch /etc/systemd/system/elasticsearch.service.d) == "$es_state_before" ]] \
     && systemctl is-active --quiet elasticsearch; then
    info "Elasticsearch: configuration unchanged; not restarted"
  else
    systemctl restart elasticsearch.service
  fi

  if ! wait_for_cmd 180 curl -fsS "$es_url"; then
    journalctl -u elasticsearch -n 80 --no-pager || true
    die "Elasticsearch did not become ready on ${host}:9200"
  fi

  curl -fsS "$es_url" || true
  echo
  # A single-node cluster starts yellow until replicas are disabled; do it
  # during install too, not only on the next --optimize, and install the
  # template that keeps new indexes green.
  elasticsearch_fix_single_node_replicas || warn "Could not normalise single-node replicas"
  # The shared heap/replica helpers report through opt_report; --optimize
  # writes those lines to its Markdown report, the installer prints them to
  # the run log so a replica or heap problem is not silently dropped.
  local line
  for line in "${OPT_REPORT[@]}"; do
    info "Elasticsearch: ${line#- }"
  done
  OPT_REPORT=()
  ok "Elasticsearch installed and running"
}

# ---------------------------------------------------------------------------
# Others
# ---------------------------------------------------------------------------
install_others() {
  step "Other packages"
  local item
  for item in "${OTHERS[@]}"; do
    case "$item" in
      smartmon)
        info "Installing smartmontools"
        pkg_record_origin smartmontools
        unit_record_preenabled smartmontools smartd
        apt_install smartmontools
        # Ubuntu ships the unit as smartmontools.service; smartd.service is
        # only an alias on some releases.  Try both before reporting a real
        # failure (a host with no SMART-capable disk still has a valid unit).
        if systemctl enable --now smartmontools 2>/dev/null; then
          :
        elif systemctl enable --now smartd 2>/dev/null; then
          :
        else
          warn "smartmontools could not be enabled (no SMART-capable devices?)"
        fi
        smartctl --version | head -n 1 || true
        ;;
      nvme)
        if ! host_is_vps && is_nvme_storage; then
          info "Installing nvme-cli (dedicated server with NVMe storage)"
          pkg_record_origin nvme-cli
          apt_install nvme-cli
          nvme version || true
        else
          info "Skipping nvme-cli: requires a dedicated server with NVMe storage (server=$(host_server_type))"
        fi
        ;;
      gif)
        info "Installing gifsicle"
        pkg_record_origin gifsicle
        apt_install gifsicle
        gifsicle --version | head -n 1 || true
        ;;
      nodejs)
        if node_major_switch_blocked; then
          info "Node.js $(node -v 2>/dev/null) is already installed; not replacing it with ${NODE_MAJOR}.x"
        else
          info "Installing Node.js from the prepared NodeSource ${NODE_MAJOR}.x repository"
          pkg_record_origin nodejs
          apt_install nodejs
          node -v
        fi
        ;;
      sysstat)
        info "Installing sysstat (sar/iostat history)"
        pkg_record_origin sysstat
        unit_record_preenabled sysstat sysstat-collect.timer sysstat-summary.timer sysstat-rotate.timer
        apt_install sysstat
        if [[ -f /etc/default/sysstat ]]; then
          sed_in_place -E 's/^ENABLED=.*/ENABLED="true"/' /etc/default/sysstat
        fi
        systemctl enable --now sysstat-collect.timer sysstat-summary.timer 2>/dev/null \
          || systemctl enable --now sysstat 2>/dev/null \
          || warn "sysstat timers could not be enabled"
        # The package enables these in its postinst only; --purge disables
        # them and a re-install on the kept package must enable them again.
        systemctl enable sysstat.service sysstat-rotate.timer 2>/dev/null || true
        ;;
    esac
  done
  ok "Other packages installed"
}

# ---------------------------------------------------------------------------
# Domains
# ---------------------------------------------------------------------------
# Render a vhost from a server-configs-nginx template.  Every template uses
# the same placeholders (domain.com / sample.com / example.com, Let's Encrypt
# or /etc/nginx/ssl/default certificate paths, the hostname_ssl include), so
# one token-based substitution pass serves all of them.  Tokens are replaced
# before the real domain is inserted, so a domain that itself contains
# "example.com" (blog.example.com) is never substituted twice.
domain_render_vhost() {
  local app=$1 d=$2 certdir=$3 vhost=$4 src tpl tls
  case "$app" in
    basic)      tpl=example.com.conf ;;
    xf)         tpl=sample_xf.conf ;;
    wordpress)  tpl=sample_wordpress.conf ;;
    flarum)     tpl=sample_flarum.conf ;;
    pingvin)    tpl=sample_pingvin.conf ;;
    chevereto)  tpl=sample_chev.conf ;;
    polr)       tpl=sample_polr.conf ;;
    php|lychee) tpl=sample_php.conf ;;
    shlink)     tpl=sample_shlink.conf ;;
    sfs)        tpl=sample_sfs.conf ;;
    node)       tpl=sample_node.conf ;;
    *) die "Internal error: unhandled app '${app}' for ${d}" ;;
  esac
  src="/etc/nginx/conf.d/templates/${tpl}"
  [[ -f $src ]] || die "Missing nginx template ${src} (app=${app})"
  cp "$src" "$vhost"
  tls="include h5bp/tls/ssl_engine.conf;\n    include h5bp/tls/policy_balanced.conf;\n    ssl_certificate     ${certdir}/fullchain.pem;\n    ssl_certificate_key ${certdir}/privkey.pem;"
  sed_in_place \
    -e 's|www\.example\.com|@@WWW@@|g' -e 's|www\.domain\.com|@@WWW@@|g' \
    -e 's|example\.com|@@DOMAIN@@|g' -e 's|domain\.com|@@DOMAIN@@|g' -e 's|sample\.com|@@DOMAIN@@|g' \
    -e "s|@@WWW@@|www.${d}|g" -e "s|@@DOMAIN@@|${d}|g" \
    -e "s#/etc/letsencrypt/live/${d}/fullchain.pem#${certdir}/fullchain.pem#g" \
    -e "s#/etc/letsencrypt/live/${d}/privkey.pem#${certdir}/privkey.pem#g" \
    -e "s#/etc/nginx/ssl/default/#${certdir}/#g" \
    -e "s|include h5bp/hostname_ssl.conf;|${tls}|g" \
    "$vhost"
  case "$app" in
    basic)
      # The basic template carries its own port-80 redirect; a tree synced
      # before it did gets the one every application template has.  A second
      # block for the same names makes nginx warn on every test and reload.
      if ! grep -qE '^[[:space:]]*listen[[:space:]]+(\[::\]:)?80[[:space:];]' "$vhost"; then
        local tmp
        tmp=$(tmp_file)
        {
          printf 'server {\n    listen      80;\n    listen [::]:80;\n    server_name %s www.%s;\n    return 301 https://%s$request_uri;\n}\n' "$d" "$d" "$d"
          cat "$vhost"
        } > "$tmp"
        cat "$tmp" > "$vhost"
      fi
      ;;
    xf)
      sed_in_place -e "s#/var/www/html/${d}/websocket.log#${LOG_ROOT}/nginx/${d}-websocket.log#g" "$vhost"
      ;;
    pingvin)
      mkdir -p "/var/www/${d}/data" "/var/www/${d}/frontend"
      sed_in_place -e "s#/var/www/pingvin_source#/var/www/${d}#g" \
        -e "s#/var/www/pingvin_data#/var/www/${d}/data#g" \
        -e '/set_real_ip_from 1\.2\.3\.4;/d' \
        -e '/real_ip_header X-Forwarded-For;/d' \
        -e '/real_ip_recursive on;/d' \
        -e '/realip_remote_addr/d' \
        "$vhost"
      ;;
  esac
}

# Connections for a sql= import: half the CPUs, 2 to 8, at most one per GB of
# RAM.  Measured on 12 threads (33 M rows): 4, 8 and 12 connections took 323,
# 321 and 334 s, with 650, 931 and 1102 s of server CPU, so more of them only
# take time from sites this host already serves.  SETUP_DB_IMPORT_JOBS=N
# overrides it for one run.
domain_sql_import_jobs() {
  local want=${SETUP_DB_IMPORT_JOBS:-} cpus ram_gb jobs
  if [[ $want =~ ^[1-9][0-9]?$ ]]; then
    printf '%s' "$want"
    return 0
  fi
  cpus=$(nproc 2>/dev/null || echo 1)
  ram_gb=$(( ($(mem_total_mb) + 512) / 1024 ))
  jobs=$(( cpus / 2 ))
  (( jobs < 2 )) && jobs=2
  (( jobs > 8 )) && jobs=8
  (( jobs > cpus )) && jobs=$cpus
  (( jobs > ram_gb )) && jobs=$ram_gb
  (( jobs < 1 )) && jobs=1
  printf '%s' "$jobs"
}

# The command that decompresses FILE from standard input, one word per line.
domain_sql_reader() {
  case "$1" in
    *.gz)  printf '%s\n' gzip -dc ;;
    *.xz)  printf '%s\n' xz -dc ;;
    *.zst) printf '%s\n' zstd -dc ;;
    *.bz2) printf '%s\n' bzip2 -dc ;;
    *.lz4) printf '%s\n' lz4 -dc ;;
    *)     printf '%s\n' cat ;;
  esac
}

# Stop when user= names an account that already accepts loopback logins and
# pass= is not its password: another site or the nightly backup may use it,
# and --domain never changes a password.  create_domains calls this for every
# domain before it creates anything.
domain_db_account_check() { # domain
  local d=$1 user=${DOMAIN_DB_USER[$1]:-} pass=${DOMAIN_DB_PASS[$1]:-}
  local eu host sql="" found sock port cnf err verified=0 denied=""
  local -a tcp=()
  [[ -n ${DOMAIN_DB[$d]:-} && -n $user ]] || return 0
  eu=$(sql_escape "$user")
  # The spellings an existing account answers on.  A wildcard host counts: a
  # new 'user'@'localhost' would take its local logins over.
  for host in localhost 127.0.0.1 ::1; do
    sql+="${sql:+ UNION }SELECT '${host}' FROM mysql.user WHERE User='${eu}' AND '${host}' LIKE Host"
  done
  found=$(mariadb -N -B <<<"$sql") \
    || die "${d}: could not check whether MariaDB user '${user}' exists; no site was created"
  [[ -n $found ]] || return 0
  # Only this file is read, so a ~/.my.cnf cannot replace the credentials;
  # the socket and port therefore come from the server.
  read -r sock port < <(mariadb -N -B <<<'SELECT @@socket, @@port') || true
  cnf=$(tmp_file) || die "${d}: could not create a temporary file; no site was created"
  chmod 600 "$cnf"
  pass=${pass//\\/\\\\}
  printf '[client]\nuser="%s"\npassword="%s"\nconnect_timeout=5\n%s%s' "$user" "${pass//\"/\\\"}" \
    "${sock:+socket=${sock}$'\n'}" "${port:+port=${port}$'\n'}" > "$cnf"
  while IFS= read -r host; do
    tcp=()
    [[ $host == localhost ]] || tcp=(-h "$host")
    if err=$(mariadb --defaults-file="$cnf" "${tcp[@]}" -N -B -e 'SELECT 1' 2>&1 >/dev/null </dev/null); then
      verified=1
    elif [[ $err =~ ERROR\ (1045|1698|4151)\  ]]; then
      denied=$host
    fi
    # Any other error is no answer about the password: bind=127.0.0.1, for
    # example, refuses every connection to ::1.
  done <<<"$found"
  rm -f -- "$cnf"
  [[ -z $denied ]] \
    || die "${d}: MariaDB user '${user}' already exists (@${denied}) and pass= is not its password. --domain does not change the password of an existing account: choose another user=, or give the current password. No site was created"
  (( verified )) \
    || die "${d}: MariaDB user '${user}' already exists and its password could not be checked (${err:-no answer}); choose another user=. No site was created"
}

# Grant user= ALL on db= for every loopback spelling, creating the missing
# ones.  Unlike mariadb_ensure_local_user (the --mariadb admin) there is no
# ALTER USER: an existing account keeps its password.
domain_db_grant() { # db user pass
  local user=$2 eu ep host at
  if mariadb_reserved_user "$user"; then
    warn "MariaDB account '${user}' is reserved for the server; not creating or granting it"
    return 1
  fi
  eu=$(sql_escape "$user")
  ep=$(sql_escape "$3")
  # Over stdin: a password in `mariadb -e` is visible in the process list.
  # Where an account already answers (the most specific host, as the server
  # picks it), that one gets the grant: a new 'user'@'localhost' beside
  # 'user'@'%' would take its local logins over, without its other rights.
  for host in localhost 127.0.0.1 ::1; do
    at=$(mariadb -N -B <<<"SELECT Host FROM mysql.user WHERE User='${eu}' AND '${host}' LIKE Host ORDER BY Host='${host}' DESC, LENGTH(SUBSTRING_INDEX(REPLACE(Host,'_','%'),'%',1)) DESC LIMIT 1") \
      || return 1
    if [[ -n $at ]]; then
      at=$(sql_escape "$at")
    else
      at=$host
      mariadb <<<"CREATE USER IF NOT EXISTS '${eu}'@'${host}' IDENTIFIED BY '${ep}';" || return 1
    fi
    mariadb <<<"GRANT ALL PRIVILEGES ON \`${1//_/\\_}\`.* TO '${eu}'@'${at}';" || return 1
  done
}

# Create the declared database, a user limited to it and import a dump.
# Nothing is created unless db= was given; user=/pass= create the account for
# every loopback spelling, like the --mariadb admin user, or add the grant to
# an existing one (domain_db_account_check has tested pass=); sql= is
# imported only into an empty database.  Returns 0 when a dump was imported.
domain_provision_database() {
  local d=$1 db user pass sql edb tables size start end jobs pkg index_dir=""
  local -a reader=()
  db=${DOMAIN_DB[$d]:-}
  if [[ -z $db ]]; then
    info "${d}: no db= declared; no database created"
    return 1
  fi
  user=${DOMAIN_DB_USER[$d]:-}
  pass=${DOMAIN_DB_PASS[$d]:-}
  sql=${DOMAIN_SQL[$d]:-}
  # validate_all rejects the system schemas; a grant of ALL on `mysql`.* would
  # hand the grant tables to a site account, so the guard is repeated in front
  # of the statements.
  if mariadb_reserved_db "$db"; then
    die "${d}: db='${db}' is a MariaDB system schema"
  fi
  edb=$(sql_escape "$db")
  # The caller runs this function as an `if` condition, where errexit is off:
  # every step that must not be skipped carries its own `|| die`.
  mariadb <<<"CREATE DATABASE IF NOT EXISTS \`${db}\` CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci;" \
    || die "Failed to create MariaDB database '${db}' for ${d}"
  mariadb -N -B -e "SHOW DATABASES LIKE '${edb}'" | grep -qx "$db" \
    || die "Failed to create MariaDB database '${db}' for ${d}"
  info "${d}: database ${db}"
  if [[ -n $user ]]; then
    domain_db_grant "$db" "$user" "$pass" \
      || die "${d}: could not create or grant MariaDB user '${user}' on ${db}"
    info "${d}: user ${user} (localhost, 127.0.0.1, ::1) has ALL PRIVILEGES on ${db} with the password from pass="
  fi
  [[ -n $sql ]] || return 1
  tables=$(mariadb -N -B -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='${edb}'" 2>/dev/null || true)
  [[ $tables =~ ^[0-9]+$ ]] || die "${d}: could not check that database ${db} is empty; nothing was imported"
  if (( tables > 0 )); then
    warn "${d}: database ${db} already holds ${tables} table(s); skipping the import of ${sql} (empty it first to re-import)"
    return 1
  fi
  mapfile -t reader < <(domain_sql_reader "$sql")
  if ! command -v "${reader[0]}" >/dev/null 2>&1; then
    pkg=${reader[0]}
    [[ $pkg == xz ]] && pkg=xz-utils
    info "${d}: installing ${pkg} to read ${sql}"
    pkg_record_origin "$pkg"
    apt_install "$pkg" || true
    command -v "${reader[0]}" >/dev/null 2>&1 || die "${d}: ${reader[0]} (package ${pkg}) is required to read ${sql}"
  fi
  [[ -f ${SCRIPT_DIR}/tools/sql-import.pl ]] \
    || die "${d}: tools/sql-import.pl is missing from this checkout; sql= needs the full repository"
  # A dump taken with --databases/--all-databases carries its own CREATE
  # DATABASE + USE and would load into that schema, not db=: the empty-db
  # guard, the table count and the user's grant would all miss it.  Refuse
  # such a dump unless the schema it names is db= itself.
  local other_db
  other_db=$("${reader[@]}" < "$sql" 2>/dev/null | head -c 262144 \
    | sed -nE 's/^(CREATE DATABASE( \/\*!32312 IF NOT EXISTS\*\/| IF NOT EXISTS)?|USE)[[:space:]]+`?([A-Za-z0-9_$-]+)`?.*/\3/p' \
    | grep -vxF -- "$db" | head -n1 || true)
  if [[ -n $other_db ]]; then
    die "${d}: ${sql} switches to database '${other_db}' (CREATE DATABASE/USE); dump without --databases or pass db=${other_db}"
  fi
  info "${d}: importing ${sql} ($(du -h "$sql" 2>/dev/null | cut -f1)) into ${db}"
  start=$(date +%s)
  # Index builds sort on disk: /tmp is RAM-backed on Ubuntu 26.04, and
  # /var/tmp is the disk path MariaDB's AppArmor profile allows.
  if mariadb -e "SET SESSION innodb_tmpdir='/var/tmp'" 2>/dev/null; then
    index_dir=/var/tmp
  fi
  jobs=$(domain_sql_import_jobs)
  # tools/sql-import.pl owns the whole load: it starts the reader, splits the
  # dump over the connections and exits 0 only for a complete archive, a
  # complete dump and no refused statement (see its header).
  if ! perl "${SCRIPT_DIR}/tools/sql-import.pl" --db="$db" --file="$sql" --jobs="$jobs" \
       --index-dir="$index_dir" -- "${reader[@]}"; then
    die "${d}: import of ${sql} into ${db} failed (reason above). The database is partially loaded: drop it (DROP DATABASE ${db}) before running this again"
  fi
  end=$(date +%s)
  tables=$(mariadb -N -B -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='${edb}'" 2>/dev/null || echo '?')
  size=$(mariadb -N -B -e "SELECT ROUND(COALESCE(SUM(data_length + index_length), 0) / 1048576) FROM information_schema.tables WHERE table_schema='${edb}'" 2>/dev/null || echo '?')
  ok "${d}: imported ${tables} table(s), ${size} MB data+index, in $(format_duration $(( end - start )))"
  return 0
}

# After a dump import the live data size is known, so size the buffer pool
# and the rest of the MariaDB profile for it right away instead of waiting
# for the next --optimize.  Reuses the optimize path: shared memory plan,
# drop-in rewrite, then an online buffer-pool resize or a restart with the
# web tiers paused.
reoptimize_mariadb_after_import() {
  step "MariaDB re-optimization for the imported data"
  local line
  OPT_INSTALL_PLAN=0
  detect_installed_services
  # optimize_mariadb below moves an imported MyISAM/Aria search index to
  # InnoDB, so its full-text cache is booked now (1.22.58), not by the
  # first --optimize, which resized the pool a second time.
  local MARIADB_FTS_PREDICT=1 MARIADB_FTS_APPLY=1
  MARIADB_FTS_PENDING=0
  plan_memory_budget
  info "$(memory_plan_summary)"
  OPT_REPORT=()
  if optimize_mariadb; then
    ok "MariaDB profile re-sized for the imported data (buffer pool ${OPT_MARIADB_BUDGET_MB}MB, data+index ${OPT_DB_SIZE_MB}MB)"
  else
    warn "MariaDB re-optimization reported a problem (see the lines below)"
  fi
  # 1.22.70: the full-text cache is read at startup only.  The import just
  # sized it for the new search index (and moved a MyISAM index to InnoDB),
  # but nothing restarted, so the board ran on MariaDB's 8 MB default until
  # some later restart.  The site was being imported, not serving, so
  # MariaDB restarts once here, with the web tiers paused as --optimize
  # does for any restart.
  if (( ${MARIADB_FTS_PENDING:-0} )) && systemctl is-active --quiet mariadb; then
    systemctl daemon-reload || true
    opt_pause_web_frontends
    if opt_restart_service mariadb /etc/mysql mysql mariadb-systemd mariadb_restart_probe; then
      ok "MariaDB restarted so the full-text cache sized for the imported search index takes effect"
    else
      mariadb_wait_ready 30 || true
      warn "MariaDB restart for the full-text cache failed (see the lines below); the previous configuration is back"
    fi
    opt_resume_web_frontends || warn "Web frontends did not all resume after the MariaDB restart; check nginx/PHP-FPM"
  fi
  # The re-plan split the same 80% budget again; a larger buffer pool can
  # only come out of the cache/search shares, so apply those too (both are
  # idempotent and report "Restart: skipped" when nothing changed).
  local svc
  for svc in valkey elastic; do
    [[ " ${OPT_DETECTED[*]} " == *" ${svc} "* ]] || continue
    case $svc in
      valkey) optimize_valkey || warn "valkey re-sizing after the import reported a problem" ;;
      elastic) optimize_elastic || warn "Elasticsearch re-sizing after the import reported a problem" ;;
    esac
  done
  for line in "${OPT_REPORT[@]}"; do
    info "  ${line}"
  done
}

# --domain app=X adds that application's extension set to the compiled PHP
# (design section 5): the set is computed with this run's PHP app types in
# PHP_BUILD_APPS (a new site's root is still empty, so detection alone would
# not see it) and compared with the active build's exts=; only a set that
# grew rebuilds.  The rebuild runs in the foreground, but the current build
# keeps serving until the new one passes verify and is swapped in (CONTEXT
# refresh: layout and restart, no BOLT sample, which belongs to --optimize).  The set is add-only, so the next
# --optimize keeps these extensions without PHP_BUILD_APPS.
domain_php_extensions() {
  local apps ver want have rc=0
  apps=$(services_php_build_apps)
  [[ -n $apps ]] || return 0
  ver=$(php_active_version 2>/dev/null || true)
  if [[ -z $ver ]]; then
    warn "PHP sites requested (${apps}) but this host has no compiled PHP; install it with --php (the vhosts answer 502 until then)"
    return 0
  fi
  if ! want=$(PHP_BUILD_APPS="$apps" php_build_effective_exts "$ver"); then
    warn "PHP ${ver}: the extension set for ${apps} cannot be built from source (see the line above); the sites may fail until --php ext= or SETUP_PHP_ALLOW_MISSING_EXT=1 resolves it"
    return 0
  fi
  have=$(awk -F= '$1 == "exts" { print substr($0, 6); exit }' "${PHP_BUILD_ROOT}/${ver}/build.info" 2>/dev/null || true)
  want=$(tr ',' '\n' <<<"$want" | sed '/^$/d' | sort -u | paste -sd, -)
  have=$(tr ',' '\n' <<<"$have" | sed '/^$/d' | sort -u | paste -sd, -)
  if [[ $want == "$have" ]]; then
    info "PHP ${ver}: the compiled extension set already covers ${apps}"
    return 0
  fi
  info "PHP ${ver}: rebuilding with the extension set for ${apps} (${want//,/ }); the current build serves meanwhile"
  export PHP_BUILD_APPS="$apps"
  # php_upgrade_checked keeps set -e and the ERR trap live inside the build
  # path while still capturing its status (an `if !` or `||` would switch
  # errexit off for everything the build calls).
  php_upgrade_checked php_build_ensure "$ver" full refresh info || rc=$?
  if (( rc != 0 )); then
    warn "PHP ${ver}: the rebuild for ${apps} failed (log above); the previous build keeps serving and those sites may fail until a re-run of --domain or --optimize succeeds"
  fi
  return 0
}

# The vhost file that already claims DOMAIN or www.DOMAIN ("name<TAB>file"),
# or nothing.  nginx only warns about a name two vhosts share and serves the
# first, so the new site would never answer.  DOMAIN's own file is skipped;
# ".name" claims name as well.
domain_name_taken() { # domain [conf.d]
  local d=$1 dir=${2:-/etc/nginx/conf.d} f name
  for f in "$dir"/*.conf; do
    [[ -f $f && $f != "${dir}/${d}.conf" ]] || continue
    while IFS= read -r name; do
      name=${name,,}; name=${name//[\"\']/}; name=${name#.}
      if [[ $name == "$d" || $name == "www.${d}" ]]; then
        printf '%s\t%s' "$name" "$f"
        return 0
      fi
    done < <(cert_vhost_names "$f")
  done
}

create_domains() {
  step "Domains"
  (( ${#DOMAINS[@]} > 0 )) || return 0

  [[ -d /etc/nginx/conf.d ]] \
    || die "nginx is not installed (/etc/nginx/conf.d missing). Install with --nginx first."
  local d need_db=0
  for d in "${DOMAINS[@]}"; do
    [[ -n ${DOMAIN_DB[$d]:-} ]] && need_db=1
  done
  if (( need_db )); then
    command -v mariadb >/dev/null 2>&1 \
      || die "MariaDB client not found; db= needs MariaDB (install it with --mariadb first)."
    systemctl is-active --quiet mariadb \
      || die "MariaDB is not running; db= needs MariaDB (install/start it with --mariadb first)."
  fi
  # Every refusal comes before the first web root, certificate, vhost or
  # database of the run.  An existing non-empty vhost is kept, so its names
  # are not checked.
  local taken
  for d in "${DOMAINS[@]}"; do
    if [[ ! -s /etc/nginx/conf.d/${d}.conf ]]; then
      taken=$(domain_name_taken "$d")
      [[ -z $taken ]] \
        || die "${d}: ${taken#*$'\t'} already serves ${taken%%$'\t'*}, so nginx would ignore a new vhost for it (each vhost covers the name and its www. name). Remove the name there first. No site was created"
    fi
    domain_db_account_check "$d"
  done
  command -v openssl >/dev/null 2>&1 || apt_install openssl
  ensure_log_dirs

  local dir conf app certdir tmp changed=0 imported=0
  # There from before a vhost is written until nginx has loaded it: a run that
  # dies in between leaves it, and the re-run, which keeps that vhost, or the
  # next --optimize reloads (1.22.106).
  local pending_file="${STATE_DIR}/nginx-reload-pending" pending=0
  [[ ! -e $pending_file ]] || pending=1
  for d in "${DOMAINS[@]}"; do
    app=${DOMAIN_APP[$d]:-basic}
    dir="/var/www/${d}/public"
    conf="/etc/nginx/conf.d/${d}.conf"
    certdir="/etc/nginx/ssl/${d}"

    # The application's PHP extensions are added once for all domains after
    # this loop (domain_php_extensions): one rebuild, not one per site.

    # Only a tree this run creates is chowned recursively.  An existing site
    # keeps its ownership (root:www-data wp-config.php, deploy-owned files);
    # the nightly managed cron applies the log-safe ownership pass.
    if [[ -d "/var/www/${d}" ]]; then
      mkdir -p "$dir" "${LOG_ROOT}/nginx"
      chown www-data:www-data "$dir" 2>/dev/null || true
    else
      mkdir -p "$dir" "${LOG_ROOT}/nginx"
      chown -R www-data:www-data "/var/www/${d}"
    fi
    chmod 755 "/var/www/${d}" "$dir"
    info "Directory: ${dir}"

    # Every template (the basic one included) terminates TLS; a self-signed
    # certificate makes the vhost valid until ACME/Let's Encrypt replaces it.
    mkdir -p "$certdir"
    chmod 700 "$certdir"
    if [[ ! -s "${certdir}/fullchain.pem" || ! -s "${certdir}/privkey.pem" ]]; then
      info "Generating a self-signed certificate for ${d}"
      # ECDSA P-256 like every pair this script makes (1.22.60); an existing
      # pair is never replaced here.
      self_signed_pair_write "$certdir" "$d" "DNS:${d},DNS:www.${d}" \
        || die "Could not generate a certificate for ${d}"
    fi

    # Never overwrite an existing non-empty vhost; the operator may have
    # customised it.  Empty placeholder files are upgraded.
    if [[ -e $conf && -s $conf ]]; then
      info "nginx config already exists and is non-empty; keeping ${conf}"
    else
      tmp=$(tmp_file)
      domain_render_vhost "$app" "$d" "$certdir" "$tmp"
      { ensure_state && : > "$pending_file"; } 2>/dev/null \
        || warn "Could not write ${pending_file}; if this run stops early, reload nginx by hand"
      install -m 644 "$tmp" "$conf"
      local domain_test_log
      domain_test_log=$(tmp_file)
      if ! "$NGINX_BIN" -t >"$domain_test_log" 2>&1; then
        cat "$domain_test_log" >&2 || true
        # Keep the rejected file out of the live config without deleting it.
        local rejected
        rejected=$(preserve_to_tmp "$conf" || true)
        if [[ -n $rejected ]]; then
          warn "Moved rejected vhost to ${rejected}"
          (( pending || changed )) || rm -f -- "$pending_file" || true
        fi
        die "nginx rejected the generated vhost for ${d} (app=${app})"
      fi
      # "nginx -t" runs from this shell (umask 022) and creates the per-vhost
      # log files before systemd's UMask=0027 applies. Normalise them now.
      find "${LOG_ROOT}/nginx" -type f -name '*.log' -exec chmod 640 {} + 2>/dev/null || true
      changed=1
      info "Created nginx vhost: ${conf} (app=${app})"
    fi

    if domain_provision_database "$d"; then
      imported=1
    fi
  done

  if (( pending && ! changed )); then
    # No vhost was tested in this run, and the restart below would stop a
    # serving nginx on a broken tree.
    local pending_log
    pending_log=$(tmp_file)
    if "$NGINX_BIN" -t >"$pending_log" 2>&1; then
      info "An earlier run wrote a vhost that nginx has not loaded; reloading nginx"
      changed=1
    else
      cat "$pending_log" >&2 || true
      warn "An earlier run wrote a vhost that nginx has not loaded, and nginx -t fails; nginx was not reloaded.  Fix the error above and run this command again"
    fi
  fi
  if (( changed )); then
    if systemctl reload nginx 2>/dev/null || systemctl restart nginx 2>/dev/null; then
      rm -f -- "$pending_file" || true
    else
      warn "Could not reload nginx after creating vhosts"
    fi
  fi
  domain_php_extensions
  if (( imported )); then
    reoptimize_mariadb_after_import
  fi
  local xf_php
  xf_php=$(php_active_version 2>/dev/null || true)
  for d in "${DOMAINS[@]}"; do
    [[ ${DOMAIN_APP[$d]:-basic} == xf ]] || continue
    # 1.21.58 audit, XenForo 2.3.13 on PHP 8.6.0 (see php_upgrade_app_cautions).
    if [[ -n $xf_php && $(printf '%s\n8.6\n' "$xf_php" | sort -V | head -n 1) == 8.6 ]]; then
      warn "XenForo ${d}: PHP ${xf_php} runs XenForo 2.3.13's production pages, but debug mode answers 500 on every page and the bundled Braintree (payment profiles) and laminas-mail null transport do not compile; use --upgrade-php=8.5 for a forum until XenForo ships a fix"
    fi
    info "XenForo ${d}: dynamic Brotli compression is enabled; with php-redis + local Valkey keep the XF data cache on (measured +7-9% authenticated throughput), and disable the Members online / Trending / Featured widgets if you do not need them (measured +39% authenticated throughput)."
  done
  # The closing --optimize pass for the new vhost(s) runs from main()
  # (run_post_domain_optimize), not here: this function runs in
  # run_service's subshell, where a web tier paused for a MariaDB restart
  # was invisible to the parent's on_exit and set -e was suspended by the
  # `|| warn` around the call.
  ok "Domain setup complete"
}

