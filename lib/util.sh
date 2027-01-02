# shellcheck shell=bash
# Sourced by setup.sh (not executed directly).  Variables defined here are
# consumed by other modules, so SC2034 (unused) is not meaningful in a module.
# shellcheck disable=SC2034
# ---------------------------------------------------------------------------
# Small utilities
# ---------------------------------------------------------------------------
ensure_state() { mkdir -p "$BACKUP_DIR"; }

# ---------------------------------------------------------------------------
# Centralised logs (/var/www/logs/<service>/)
# ---------------------------------------------------------------------------
ensure_log_dir() {
  local svc=$1 owner=$2 grp=$3
  local dir="${LOG_ROOT}/${svc}"
  mkdir -p "$dir"
  chmod 750 "$dir"
  if getent passwd "$owner" >/dev/null 2>&1; then
    # Recursive: logrotate leaves rotated files (app.log.1, *.gz, audit json)
    # behind.  A service restart (Valkey, Elasticsearch) fails when it cannot
    # reopen or rotate files still owned by the previous account.
    chown -R "$owner:$grp" "$dir" 2>/dev/null || true
  else
    chown root:root "$dir" 2>/dev/null || true
  fi
}

# Create (when missing) and own one log file as root.  The log directories
# belong to their service account, so that account (for example a compromised
# PHP application running as www-data) can replace a log with a symbolic link
# to /etc/passwd or /root/.ssh/authorized_keys.  chmod and chown follow
# links, and fs.protected_symlinks does not apply to a non-sticky directory,
# so the next root run would hand the link's target to the service account.
# A link (or anything that is not a regular file) is therefore left alone and
# reported, the file is created with O_EXCL (noclobber never follows a link),
# and ownership is changed with -h.
# MODE "created" changes the owner only of a file this call created.
secure_log_file() {
  local file=$1 owner=$2 grp=$3 mode=${4:-always} created=0
  if [[ -L $file ]]; then
    warn "Not touching ${file}: it is a symbolic link (expected a regular log file)"
    return 0
  fi
  if [[ ! -e $file ]]; then
    ( set -o noclobber; : > "$file" ) 2>/dev/null || return 0
    created=1
  fi
  [[ -f $file && ! -L $file ]] || return 0
  chmod 640 "$file" 2>/dev/null || true
  [[ $mode == created && $created -eq 0 ]] && return 0
  if getent passwd "$owner" >/dev/null 2>&1; then
    chown -h "$owner:$grp" "$file" 2>/dev/null || true
  else
    chown -h root:root "$file" 2>/dev/null || true
  fi
}

log_file() {
  local owner=$2 grp=$3
  local file="${LOG_ROOT}/$1"
  mkdir -p "$(dirname "$file")"
  secure_log_file "$file" "$owner" "$grp"
}

ensure_log_dirs() {
  mkdir -p "$LOG_ROOT"
  chmod 755 "$LOG_ROOT"
  ensure_log_dir nginx         www-data     www-data
  ensure_log_dir php           www-data     www-data
  ensure_log_dir nodejs        www-data     www-data
  ensure_log_dir gifsicle      www-data     www-data
  getent passwd mysql         >/dev/null 2>&1 && ensure_log_dir mariadb       mysql        mysql
  getent passwd valkey        >/dev/null 2>&1 && ensure_log_dir valkey        valkey       valkey
  getent passwd elasticsearch >/dev/null 2>&1 && ensure_log_dir elasticsearch elasticsearch elasticsearch

  log_file nginx/error.log        www-data www-data
  log_file php/php-fpm.log        www-data www-data
  log_file php/php-fpm-slow.log   www-data www-data
  log_file php/php-error.log      www-data www-data
  log_file nodejs/nodejs.log      www-data www-data
  log_file gifsicle/gifsicle.log  www-data www-data
  getent passwd mysql         >/dev/null 2>&1 && log_file mariadb/error.log mysql mysql
  getent passwd mysql         >/dev/null 2>&1 && log_file mariadb/slow.log  mysql mysql
  getent passwd mysql         >/dev/null 2>&1 && log_file mariadb/backup.log mysql mysql
  getent passwd mysql         >/dev/null 2>&1 && log_file mariadb/backup-err.log mysql mysql
  getent passwd valkey        >/dev/null 2>&1 && log_file valkey/valkey.log valkey valkey
  getent passwd elasticsearch >/dev/null 2>&1 && log_file elasticsearch/essearch.log elasticsearch elasticsearch
  # getent returns 2 when a service user is not installed yet; a chain ending
  # in that test must not fail the whole basic step.
  return 0
}

configure_logrotate() {
  local install_pkg=${1:-1}
  step "Log rotation (/var/www/logs)"
  if (( install_pkg )); then
    apt_install logrotate
  fi
  if ! command -v logrotate >/dev/null 2>&1; then
    warn "logrotate is not installed; /var/www/logs will not be rotated"
    return 0
  fi
  record_original /etc/logrotate.d/setup-logs logrotate-setup-logs || return 1
  cat > /etc/logrotate.d/setup-logs <<'EOF'
# Managed by setup.sh: central service logs and vhost error/access logs.
# copytruncate is used so services do not need a reopen signal. Rotation runs
# as root; per-service `su` lines would fail on a basic-only install where the
# valkey/elasticsearch users do not exist yet.
/var/www/logs/*/*.log /var/www/logs/elasticsearch/*.json /var/www/error.log /var/www/*/*error.log /var/www/*/access.log {
    daily
    maxsize 1G
    rotate 14
    missingok
    notifempty
    compress
    delaycompress
    copytruncate
}
EOF
  chmod 644 /etc/logrotate.d/setup-logs
  # Debug mode exits non-zero when a glob has no matches on a fresh install,
  # which is not an error. Surface only real syntax problems.
  local lr_out
  lr_out=$(logrotate -d /etc/logrotate.d/setup-logs 2>&1 || true)
  # Only real diagnostics start with "error:". Filenames such as error.log and
  # the word "considering" must not trigger the warning.
  if grep -qiE '^error:' <<<"$lr_out"; then
    warn "logrotate reported an issue: $(grep -iE '^error:' <<<"$lr_out" | head -n1)"
  fi
  LOGROTATE_FPM_SLOW=$(logrotate_fpm_slow_write /etc/logrotate.d /etc/logrotate.conf /etc/php/*/fpm/pool.d/*.conf)
  [[ -z $LOGROTATE_FPM_SLOW ]] || info "Log rotation: PHP-FPM slow log(s) outside /var/www/logs: ${LOGROTATE_FPM_SLOW}"
  ok "Log rotation configured"
}

# 1.22.64: a pool keeps its own slowlog path (a pool from an older package
# writes /var/log/php-fpm/www-slow.log), which setup-logs does not cover: a
# live forum's had grown untouched for five weeks.  Prints, one per line, the
# absolute slowlog paths of the POOL files' sections that setup-logs does not
# rotate and that exist (a file not written yet is picked up by a later run;
# only an existing file shows a glob rule elsewhere as a duplicate).  $pool
# expands to its own section's [name]; any other variable is skipped.
logrotate_fpm_slow_paths() { # POOL...
  local f p
  for f in "$@"; do
    [[ -f $f ]] || continue
    while IFS= read -r p; do
      [[ $p == /* && $p != *'$'* && $p != *[[:space:]]* ]] || continue
      # setup-logs: /var/www/logs/*/*.log (one directory level)
      [[ $p == /var/www/logs/*/*.log && $p != /var/www/logs/*/*/* ]] && continue
      [[ -f $p ]] || continue
      printf '%s\n' "$p"
    done < <(awk '
      /^[[:space:]]*\[[^]]+\][[:space:]]*$/ { s = $0; gsub(/^[[:space:]]*\[|\][[:space:]]*$/, "", s); next }
      /^[[:space:]]*slowlog[[:space:]]*=/ {
        v = $0; sub(/^[^=]*=[[:space:]]*/, "", v); sub(/[[:space:]]+$/, "", v)
        gsub(/^"|"$/, "", v); gsub(/\$pool/, s, v); print v
      }' "$f")
  done | sort -u
  return 0
}

# Write (or remove) DIR/setup-php-fpm-slow for those paths, one block each.
# `logrotate -d` on CONF (the main configuration, which includes DIR) then
# vets every path: one another rule already rotates is left to it (logrotate
# refuses a duplicate entry and then skips the whole rule); one in a
# directory writable by others gets `su` with that directory's owner and
# group; one logrotate still refuses (or reports any other error for) is
# dropped.  Prints the paths kept,
# space-separated.
logrotate_fpm_slow_write() { # DIR CONF POOL...
  local dir=$1 conf=$2 f out p q round changed
  local -a kept=() next=()
  local -A su=()
  shift 2
  f=$dir/setup-php-fpm-slow
  mapfile -t kept < <(logrotate_fpm_slow_paths "$@")
  for (( round = 0; round < 64; round++ )); do
    if (( ${#kept[@]} == 0 )); then rm -f "$f"; return 0; fi
    {
      printf '# Managed by setup.sh: PHP-FPM slow logs outside /var/www/logs\n'
      printf '# (each pool'"'"'s own slowlog path; see setup-logs for the rest).\n'
      for p in "${kept[@]}"; do
        printf '%s {\n' "$p"
        [[ -z ${su[$p]:-} ]] || printf '    su %s\n' "${su[$p]}"
        printf '    weekly\n    maxsize 100M\n    rotate 8\n    missingok\n    notifempty\n    compress\n    delaycompress\n    copytruncate\n}\n'
      done
    } > "$f"
    chmod 644 "$f"
    out=$(logrotate -d "$conf" 2>&1 || true)
    next=() changed=0
    for p in "${kept[@]}"; do
      q=${p//./\\.}
      if grep -qiE "^error:.*duplicate log entry for ${q}\$" <<<"$out"; then
        changed=1; continue
      elif grep -qiE "^error:.*skipping \"${q}\" because parent directory has insecure permissions" <<<"$out"; then
        changed=1
        [[ -z ${su[$p]:-} ]] || continue
        su[$p]=$(stat -c '%U %G' "${p%/*}" 2>/dev/null) || true
        [[ -n ${su[$p]} ]] || continue
      elif grep -qiE "^error:.*${q}([^[:alnum:]._-]|\$)" <<<"$out"; then
        changed=1; continue
      fi
      next+=("$p")
    done
    (( changed )) || break
    kept=("${next[@]}")
  done
  printf '%s' "${kept[*]}"
}

record_original() {
  local path=$1 name=$2 state=absent
  local dst="${BACKUP_DIR}/${name}"
  ensure_state || return 1
  original_recorded "$name" && return 0
  # Copy, check, rename, then the marker the same way: callers run with
  # errexit off too, and on a full disk a cut copy was marked "present", which
  # a later --purge installed over the good file.
  if [[ -e "$path" || -L "$path" ]]; then
    state=present
    rm -rf -- "${dst}.new"
    if ! cp -a -- "$path" "${dst}.new" \
       || { [[ -f $path && ! -L $path ]] && ! cmp -s -- "$path" "${dst}.new"; } \
       || ! rm -rf -- "$dst" || ! mv -T -- "${dst}.new" "$dst"; then
      rm -rf -- "${dst}.new"
      warn "Could not record the original ${path}; the next run tries again"
      return 1
    fi
  fi
  if ! printf '%s\n' "$state" > "${dst}.recorded.new" \
     || ! mv -f -- "${dst}.recorded.new" "${dst}.recorded"; then
    rm -f -- "${dst}.recorded.new"
    warn "Could not record the original state of ${path}; the next run tries again"
    return 1
  fi
}

# True when NAME has a complete marker.  An empty one was cut by a full disk
# and says nothing about the original.
original_recorded() {
  local state=""
  [[ -f "${BACKUP_DIR}/${1}.recorded" ]] && state=$(<"${BACKUP_DIR}/${1}.recorded")
  [[ $state == present || $state == absent ]]
}

restore_original() {
  local path=$1 name=$2 state
  local src="${BACKUP_DIR}/${name}"
  [[ -f "${BACKUP_DIR}/${name}.recorded" ]] || return 0
  if ! original_recorded "$name"; then
    warn "The recorded state of ${path} is unreadable; leaving the file as it is"
    return 0
  fi
  state=$(<"${BACKUP_DIR}/${name}.recorded")
  # -L as well (1.22.106): the copy of a relative link (99-sysctl.conf ->
  # ../sysctl.conf) dangles in BACKUP_DIR, and -e alone took the
  # distribution's link for a generated file and moved it to /tmp.
  if [[ $state == present && ( -e $src || -L $src ) ]]; then
    # Copy over the existing path instead of unlinking it first.  Files the
    # setup generated inside a restored directory are moved to /tmp.
    if [[ -L $src ]]; then
      # A file that took the link's place is kept in /tmp.
      [[ -L $path || ! -e $path ]] || preserve_to_tmp "$path" >/dev/null 2>&1 || true
      [[ -L $path || ! -e $path ]] && cp -aT -- "$src" "$path" || { warn "Could not restore ${path}"; return 0; }
    elif [[ -d $src ]]; then
      local line
      while IFS= read -r line; do
        [[ $line == moved\ * ]] && info "Moved generated ${line#moved } (nothing deleted)"
      done < <(restore_snapshot_dir "$src" "$path" || warn "Could not fully restore ${path}")
    else
      cp -a "$src" "$path" || { warn "Could not restore ${path}"; return 0; }
    fi
    info "Restored ${path} (existing files overwritten; nothing deleted)"
  elif [[ $state == present ]]; then
    warn "The recorded copy of ${path} is missing; leaving the file as it is"
  elif [[ -e $path || -L $path ]]; then
    # The path did not exist before setup.  Move the generated file out of the
    # live location instead of leaving a stale DNS/PAM/sysctl/unit override
    # behind after --purge.  /tmp owns its expiry, so this is not a deletion.
    local moved
    moved=$(preserve_to_tmp "$path" 2>/dev/null || true)
    if [[ -n $moved ]]; then
      info "Moved generated ${path} to ${moved} (nothing deleted)"
    else
      warn "Could not move generated ${path}; leaving it in place"
    fi
  else
    info "Leaving ${path} in place (setup.sh never deletes server files)"
  fi
}

# Create or re-key USER for every loopback spelling and grant GRANT_CLAUSE
# (for example 'ALL ON *.*' or 'ALL PRIVILEGES ON `db`.*') with the optional
# trailing SUFFIX ('WITH GRANT OPTION').  skip_name_resolve=1 means
# 127.0.0.1 is not translated to localhost, so an account created only for
# 'user'@'localhost' cannot be used over TCP.  The statements go in over
# stdin: a password inside `mariadb -e "..."` is visible to every local user
# in the process list for as long as it runs.
# Returns non-zero as soon as one statement fails, with an explicit status
# rather than through errexit: --domain calls this inside an `if`, where a
# failed statement would otherwise be skipped and reported as success.
mariadb_ensure_local_user() {
  local user=$1 pass=$2 grant_clause=$3 suffix=${4:-} eu ep host
  # validate_all already rejects these names; this is the last guard in front
  # of the statement that would replace root@localhost's unix_socket
  # authentication with a password and break every later `mariadb` call.
  if mariadb_reserved_user "$user"; then
    warn "MariaDB account '${user}' is reserved for the server; not creating or re-keying it"
    return 1
  fi
  eu=$(sql_escape "$user")
  ep=$(sql_escape "$pass")
  for host in localhost 127.0.0.1 ::1; do
    mariadb <<<"CREATE USER IF NOT EXISTS '${eu}'@'${host}' IDENTIFIED BY '${ep}'; ALTER USER '${eu}'@'${host}' IDENTIFIED BY '${ep}'; GRANT ${grant_clause} TO '${eu}'@'${host}' ${suffix};" \
      || return 1
  done
  mariadb <<<'FLUSH PRIVILEGES;' || return 1
  return 0
}

sql_escape() {
  local v=$1
  v=${v//\\/\\\\}
  v=${v//\'/\'\'}
  printf '%s' "$v"
}

# Fill the mysqlbkup sample with the admin credentials.  The values travel in
# the environment (awk ENVIRON), never on a command line, so they are not
# visible in `ps`; they are written verbatim, so no character in the password
# is interpreted as a regex or a replacement token.  Both the [mysql] and the
# [mysqldump] section carry the placeholders.
write_mysqlbkup_credentials() {
  local file=$1 tmp
  [[ -f $file ]] || return 1
  # The upstream tarball ships this file 0644; it is about to hold the
  # administrative password.
  chmod 600 "$file" 2>/dev/null || true
  tmp=$(tmp_file) || return 1
  MYSQLBKUP_USER=$2 MYSQLBKUP_PASS=$3 awk '
    BEGIN { u = ENVIRON["MYSQLBKUP_USER"]; p = ENVIRON["MYSQLBKUP_PASS"] }
    # Option-file syntax: an unquoted "#" starts a comment and a backslash
    # is an escape, so the values are written double-quoted and escaped.
    function quoted(v,    i, c, o) {
      o = ""
      for (i = 1; i <= length(v); i++) {
        c = substr(v, i, 1)
        if (c == "\\" || c == "\"") o = o "\\"
        o = o c
      }
      return "\"" o "\""
    }
    /^user=dba$/ { print "user=" quoted(u); next }
    /^password=dba_passwd$/ { print "password=" quoted(p); next }
    { print }
  ' "$file" > "$tmp" || { rm -f -- "$tmp"; return 1; }
  # 1.22.70: the staged copy holds the administrative password in clear;
  # it is removed here instead of being left for /tmp to expire (stock
  # Ubuntu clears /tmp only at boot).
  local rc=0
  cat -- "$tmp" > "$file" || rc=1
  rm -f -- "$tmp"
  return "$rc"
}

size_to_mb() {
  local s=$1 num unit
  num=${s%%[mMgGbB]*}
  unit=${s#"$num"}
  unit=${unit,,}
  case "$unit" in
    g|gb) printf '%s' "$(( num * 1024 ))" ;;
    m|mb|"") printf '%s' "$num" ;;
    *) return 1 ;;
  esac
}

# Render an integer number of MB as a MariaDB size (prefer G when exact).
mb_to_config() {
  local mb=$1
  if (( mb >= 1024 && mb % 1024 == 0 )); then
    printf '%sG' "$(( mb / 1024 ))"
  else
    printf '%sM' "$mb"
  fi
}

# Largest listen backlog the kernel will honour.  somaxconn is owned by
# configure_sysctl on install, but --optimize must respect whatever the live
# kernel already allows instead of asking for 65535 unconditionally.
effective_backlog() {
  # Derive the value from the same CPU formula configure_sysctl writes, so
  # MariaDB back_log, Valkey tcp-backlog and PHP listen.backlog do not depend
  # on whether the sysctl step already ran in this process (installing a
  # service without --basic used to bake the kernel default 4096 into the
  # service file, and the next --optimize rewrote it).
  local somaxconn live
  somaxconn=$(sysctl_target_somaxconn)
  live=$(cat /proc/sys/net/core/somaxconn 2>/dev/null || printf '')
  # A kernel that cannot be tuned (unprivileged container) caps what a
  # listener may ask for; never exceed it.  Only root can tell: for an
  # unprivileged --dry-run the file is read-only anyway, and clamping there
  # would print a backlog the real run never writes.
  if [[ $live =~ ^[0-9]+$ ]] && (( live < somaxconn )) && (( EUID == 0 )) \
     && [[ ! -w /proc/sys/net/core/somaxconn ]]; then
    somaxconn=$live
  fi
  (( somaxconn > 65535 )) && somaxconn=65535
  (( somaxconn < 1024 )) && somaxconn=1024
  printf '%s' "$somaxconn"
}

# net.core.somaxconn for this host.  One formula shared by configure_sysctl
# and effective_backlog.  A VPS keeps a lower ceiling: provider conntrack and
# hypervisor limits make larger values unreachable and they only pin kernel
# memory.
sysctl_target_somaxconn() {
  local cpu val
  cpu=$(effective_cpus)
  (( cpu > 0 )) || cpu=1
  if host_is_vps; then
    val=$(( cpu * 2048 )); (( val < 4096 )) && val=4096; (( val > 65536 )) && val=65536
  else
    val=$(( cpu * 4096 )); (( val < 4096 )) && val=4096; (( val > 262144 )) && val=262144
  fi
  printf '%s' "$val"
}

# True on a virtual machine or container: systemd-detect-virt/DMI decide on
# every run (no server= option since 1.22.41), so install and --optimize
# always agree.  The result is cached because the tuners call it many times
# per run.
HOST_SERVER_TYPE=""
host_server_type() {
  if [[ -z $HOST_SERVER_TYPE ]]; then
    HOST_SERVER_TYPE=$(detect_server_type)
    [[ $HOST_SERVER_TYPE == vps ]] || HOST_SERVER_TYPE=dedi
  fi
  printf '%s' "$HOST_SERVER_TYPE"
}
host_is_vps() { [[ $(host_server_type) == vps ]]; }

# True inside a container (LXC, Docker, systemd-nspawn).  Stable for the life
# of the guest, so the install plan and --optimize agree.  Huge pages set from
# a container are reserved in the host kernel (or refused) and are never
# charged to this guest's memory limit.
host_is_container() {
  command -v systemd-detect-virt >/dev/null 2>&1 || return 1
  systemd-detect-virt --container --quiet 2>/dev/null
}

# ---------------------------------------------------------------------------
# Application detection
# ---------------------------------------------------------------------------
# The supported application at a document root: wordpress, xenforo,
# chevereto, or "" for an unrelated tree.  One predicate for the --upgrade-php
# extension preflight (directory walk and vhost walk), the cache tuner and the
# report, so a site can never be recognized on one path and missed on another.
# A Chevereto tree is identified by app/env.php alone: requiring the legacy
# CLI as well made the preflight blind to a valid site, which defeats the
# "refuse before the purge" guarantee.
app_type_at_root() {
  local root=${1:-}
  [[ -n $root && -d $root ]] || return 0
  if [[ -f $root/wp-config.php && -f $root/wp-includes/version.php ]]; then
    printf 'wordpress'
  elif [[ -f $root/src/XF.php && -f $root/src/config.php ]]; then
    printf 'xenforo'
  elif [[ -f $root/app/env.php ]]; then
    printf 'chevereto'
  fi
}

# ---------------------------------------------------------------------------
# Pinned downloads of the nginx tree and the backup utility (1.22.70)
# ---------------------------------------------------------------------------
# Both run as root (the tree's scripts/cloudflare.sh daily, mysqlbkup.sh
# nightly) and were fetched from a branch head with no hash, so a push to
# either repository reached every host at its next --optimize.  Each release
# now names one commit and the SHA-256 of the files it holds
# (CONFIG_REPO_PIN/CONFIG_TREE_SHA256, MYSQLBACKUP_REPO_PIN/
# MYSQLBACKUP_TREE_SHA256 in setup.sh, written by tools/pin-trees.sh).  The
# hash covers the unpacked files, not the archive bytes, which GitHub does
# not keep stable: every regular file, sorted by path, one
# "sha256  ./path" line each, hashed again.  A tree that does not match is
# refused.  An operator who points CONFIG_REPO_REF or MYSQLBACKUP_REPO_REF
# elsewhere (a test branch) gets that ref unverified, with a warning.

# The content hash of DIR (the same lines tools/pin-trees.sh hashes).
tree_content_sha256() { # dir
  ( cd -- "$1" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum ) \
    | sha256sum | awk '{print $1}'
}

# A 40-hex commit: GitHub serves archive/<sha>.tar.gz, but `git clone
# --branch` cannot take one, so the git fallback fetches the commit and
# exports it with `git archive` (export-ignore applied, as in GitHub's
# archive) into DEST.
git_fetch_tree() { # url ref dest
  local url=$1 ref=$2 dest=$3 g
  g=$(tmp_dir) || return 1
  if [[ $ref =~ ^[0-9a-f]{40}$ ]]; then
    git -C "$g" init -q && git -C "$g" fetch -q --depth 1 "$url" "$ref" || return 1
    ref=FETCH_HEAD
  else
    git clone -q --depth 1 --branch "$ref" "$url" "$g/r" || return 1
    g=$g/r ref=HEAD
  fi
  mkdir -p "$dest" && git -C "$g" archive "$ref" | tar --no-same-owner --no-same-permissions -xf - -C "$dest"
}

# 0 when SRC may be used: the ref is the release pin and the tree hashes to
# its SHA-256, or the operator chose another ref or URL (warned once).
pinned_tree_ok() { # label src ref pin want url default-url
  local label=$1 src=$2 ref=$3 pin=$4 want=$5 url=$6 durl=$7 got
  if [[ $ref != "$pin" || $url != "$durl" || -z $want ]]; then
    warn "${label}: ${url} at ${ref} is not the release pin (${pin:0:12}); its content is not verified"
    return 0
  fi
  got=$(tree_content_sha256 "$src") || got=""
  if [[ $got != "$want" ]]; then
    warn "${label}: the download of ${ref:0:12} does not match its pinned SHA-256 (got ${got:-nothing}); refused"
    return 1
  fi
  info "${label}: ${ref:0:12} verified (content SHA-256 ${want:0:12})"
}

# ---------------------------------------------------------------------------
# Server configuration repository
# ---------------------------------------------------------------------------
# Download/extract server-configs-nginx once for the whole run.  Only the
# nginx installer consumes this tree; PHP-FPM templates are local configs/php.
fetch_server_configs() {
  if [[ -n ${CONFIG_SOURCE_DIR:-} && -d ${CONFIG_SOURCE_DIR} ]]; then
    info "Using server configs from ${CONFIG_SOURCE_DIR}"
    return 0
  fi
  if [[ -n ${CONFIG_TEMP_DIR:-} && -d ${CONFIG_TEMP_DIR} ]]; then
    return 0
  fi

  CONFIG_TEMP_DIR=$(tmp_dir)
  local archive="${CONFIG_TEMP_DIR}/configs.tar.gz"
  local url="${CONFIG_REPO_URL}/archive/${CONFIG_REPO_REF}.tar.gz"
  local src=""

  info "Downloading server configs: ${url}"
  local fetched=0
  if command -v curl >/dev/null 2>&1 \
     && retry 3 5 curl -fsSL --proto '=https' --tlsv1.2 "$url" -o "$archive" 2>/dev/null; then
    fetched=1
  elif command -v wget >/dev/null 2>&1 \
       && retry 3 5 wget -q --https-only --timeout=30 -O "$archive" "$url" 2>/dev/null; then
    # A stock Ubuntu image ships wget but not curl (26.04); --optimize must
    # not need a package to fetch its nginx tree.
    fetched=1
  fi
  if (( fetched )); then
    if ! tar --no-same-owner --no-same-permissions -xzf "$archive" -C "$CONFIG_TEMP_DIR"; then
      warn "Could not extract server configs from ${url}"
      CONFIG_TEMP_DIR=""
      return 1
    fi
  elif command -v git >/dev/null 2>&1 \
       && retry 3 5 git_fetch_tree "${CONFIG_REPO_URL}.git" "$CONFIG_REPO_REF" "${CONFIG_TEMP_DIR}/repo" 2>/dev/null; then
    src="${CONFIG_TEMP_DIR}/repo"
  else
    # Keep the failed download under /tmp for inspection; it expires on its own.
    warn "Could not download server configs from ${CONFIG_REPO_URL} (${CONFIG_REPO_REF}); install curl (or wget/git) and re-run"
    CONFIG_TEMP_DIR=""
    return 1
  fi

  if [[ -z $src ]]; then
    src=$(find "$CONFIG_TEMP_DIR" -mindepth 1 -maxdepth 1 -type d \
      -name 'server-configs-nginx-*' 2>/dev/null | head -n1 || true)
  fi
  if [[ -z $src || ! -f "${src}/nginx.conf" ]]; then
    warn "Downloaded server configs are missing nginx.conf"
    CONFIG_TEMP_DIR=""
    return 1
  fi
  if ! pinned_tree_ok "Server configs" "$src" "$CONFIG_REPO_REF" "$CONFIG_REPO_PIN" \
       "$CONFIG_TREE_SHA256" "$CONFIG_REPO_URL" "$CONFIG_REPO_DEFAULT_URL"; then
    CONFIG_TEMP_DIR=""
    return 1
  fi
  CONFIG_SOURCE_DIR=$src
  info "Server configs ready: ${CONFIG_SOURCE_DIR}"
}

# ---------------------------------------------------------------------------
# MariaDB backup utility repository
# ---------------------------------------------------------------------------
# Download droplinxuser/mysqlbackup (MYSQLBACKUP_REPO_URL, branch or tag
# MYSQLBACKUP_REPO_REF) once per run and point MYSQLBACKUP_SOURCE_DIR at it.
# MYSQLBACKUP_SOURCE_DIR set beforehand uses that local checkout instead.
# Returns 1 (with a warning) when nothing usable was found; the caller
# decides what that means.  The tree must carry the installer, the script and
# both samples, and the script must parse, before anything is installed.
fetch_mysqlbackup() {
  local tmp archive url src="" f fetched=0
  if [[ -n ${MYSQLBACKUP_SOURCE_DIR:-} ]]; then
    src=$MYSQLBACKUP_SOURCE_DIR
    info "Using the MariaDB backup utility from ${src}"
  else
    tmp=$(tmp_dir) || return 1
    archive="${tmp}/mysqlbackup.tar.gz"
    url="${MYSQLBACKUP_REPO_URL}/archive/${MYSQLBACKUP_REPO_REF}.tar.gz"
    info "Downloading the MariaDB backup utility: ${url}"
    if command -v curl >/dev/null 2>&1 \
       && retry 3 5 curl -fsSL --proto '=https' --tlsv1.2 "$url" -o "$archive" 2>/dev/null; then
      fetched=1
    elif command -v wget >/dev/null 2>&1 \
         && retry 3 5 wget -q --https-only --timeout=30 -O "$archive" "$url" 2>/dev/null; then
      fetched=1
    fi
    if (( fetched )); then
      if ! tar --no-same-owner --no-same-permissions -xzf "$archive" -C "$tmp"; then
        warn "Could not extract the MariaDB backup utility from ${url}"
        return 1
      fi
      src=$(find "$tmp" -mindepth 1 -maxdepth 1 -type d -name 'mysqlbackup-*' 2>/dev/null | head -n1 || true)
    elif command -v git >/dev/null 2>&1 \
         && retry 3 5 git_fetch_tree "${MYSQLBACKUP_REPO_URL}.git" "$MYSQLBACKUP_REPO_REF" "${tmp}/repo" 2>/dev/null; then
      src="${tmp}/repo"
    else
      warn "Could not download the MariaDB backup utility from ${MYSQLBACKUP_REPO_URL} (${MYSQLBACKUP_REPO_REF})"
      return 1
    fi
    if [[ -n $src && -d $src ]] && ! pinned_tree_ok "MariaDB backup utility" "$src" "$MYSQLBACKUP_REPO_REF" \
         "$MYSQLBACKUP_REPO_PIN" "$MYSQLBACKUP_TREE_SHA256" "$MYSQLBACKUP_REPO_URL" "$MYSQLBACKUP_REPO_DEFAULT_URL"; then
      return 1
    fi
  fi
  if [[ -z $src || ! -d $src ]]; then
    warn "The MariaDB backup utility download holds no source tree"
    return 1
  fi
  for f in install mysqlbkup.sh mysqlbkup.cnf.sample mysqlbkup.config.sample; do
    if [[ ! -f $src/$f ]]; then
      warn "The MariaDB backup utility at ${src} lacks ${f}"
      return 1
    fi
  done
  if ! bash -n "$src/mysqlbkup.sh" 2>/dev/null; then
    warn "The MariaDB backup utility at ${src} has a mysqlbkup.sh that does not parse"
    return 1
  fi
  MYSQLBACKUP_SOURCE_DIR=$src
}

# ---------------------------------------------------------------------------
# AppArmor local overrides
# ---------------------------------------------------------------------------
# Ubuntu profiles end with `include if exists <local/NAME>`.  setup.sh keeps
# its rules there between "# BEGIN setup.sh TAG" / "# END setup.sh TAG"
# markers, so operator rules in the same file survive every rewrite.

# Print FILE without the managed TAG block.
apparmor_local_strip() {
  awk -v b="# BEGIN setup.sh ${2}" -v e="# END setup.sh ${2}" '
    $0 == b { skip = 1; next }
    $0 == e { skip = 0; next }
    !skip { print }
  ' "$1"
}

apparmor_reload_profile() {
  local profile=/etc/apparmor.d/$1
  [[ -f $profile ]] && command -v apparmor_parser >/dev/null 2>&1 || return 0
  apparmor_parser -r "$profile" 2>/dev/null || true
}

# apparmor_local_set NAME TAG < RULES
# Write the managed TAG block of /etc/apparmor.d/local/NAME (appended after
# any other content) and reload profile NAME.  An unchanged file is left
# alone, so a repeated --optimize does not touch it.
apparmor_local_set() {
  local name=$1 tag=$2 file=/etc/apparmor.d/local/$1 tmp rules
  rules=$(cat)
  [[ -d /etc/apparmor.d ]] || return 0
  mkdir -p /etc/apparmor.d/local
  tmp=$(tmp_file) || return 1
  {
    if [[ -f $file ]]; then apparmor_local_strip "$file" "$tag"; fi
    printf '# BEGIN setup.sh %s\n%s\n# END setup.sh %s\n' "$tag" "$rules" "$tag"
  } > "$tmp"
  [[ -f $file ]] && cmp -s "$tmp" "$file" && return 0
  install -m 644 "$tmp" "$file" || return 1
  apparmor_reload_profile "$name"
}

# Remove the managed TAG block; delete the file when nothing else is left
# (setup.sh created it) and reload profile NAME.
apparmor_local_clear() {
  local name=$1 tag=$2 file=/etc/apparmor.d/local/$1 tmp
  [[ -f $file ]] && grep -qxF "# BEGIN setup.sh ${tag}" "$file" || return 0
  tmp=$(tmp_file) || return 1
  apparmor_local_strip "$file" "$tag" > "$tmp"
  if grep -q '[^[:space:]]' "$tmp"; then
    cat "$tmp" > "$file"
  else
    rm -f "$file"
  fi
  apparmor_reload_profile "$name"
}

# ---------------------------------------------------------------------------
# Cron management
# ---------------------------------------------------------------------------
pkg_ok() {
  dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q 'ok installed'
}

# Remember whether a package was already present before setup.sh installed it.
# The marker is inventory only: --purge never removes a package, so a
# pre-existing package and a setup-installed one are both left in place.
pkg_record_origin() {
  local pkg=$1
  ensure_state
  # Never rewrite an existing marker: a package installed by setup.sh on an
  # earlier run must not become "pre-existing" on a re-run.
  pkg_installed_by_setup "$pkg" && return 0
  pkg_preexisting "$pkg" && return 0
  if pkg_ok "$pkg"; then
    touch "${STATE_DIR}/preexisting-pkg-${pkg}"
  else
    touch "${STATE_DIR}/setup-installed-pkg-${pkg}"
  fi
}

# Units --others enables (smartmontools, sysstat timers).  The first run that
# touches a unit records whether it was already enabled, so --purge disables
# only what setup.sh turned on: Ubuntu 26.04 images ship sysstat enabled,
# and a purge used to switch the operator's own sar collection off.
# Later runs never rewrite the record (by then setup.sh enabled the unit).
unit_record_preenabled() {
  local unit
  ensure_state
  for unit in "$@"; do
    [[ -f "${STATE_DIR}/unit-state-recorded-${unit}" ]] && continue
    if systemctl is-enabled --quiet "$unit" 2>/dev/null; then
      touch "${STATE_DIR}/preenabled-unit-${unit}"
    fi
    touch "${STATE_DIR}/unit-state-recorded-${unit}"
  done
}

unit_preenabled() {
  [[ -f "${STATE_DIR}/preenabled-unit-${1}" ]]
}

pkg_preexisting() {
  [[ -f "${STATE_DIR}/preexisting-pkg-${1}" ]]
}

pkg_installed_by_setup() {
  [[ -f "${STATE_DIR}/setup-installed-pkg-${1}" ]]
}

# Explicit operator choices (--php children=, --mariadb size=, --valkey ram=,
# --elastic ram=) are recorded at install time so a later --optimize does not
# silently replace them with the hardware plan.
explicit_option() {
  local key=$1 file
  file="${STATE_DIR}/explicit-options.conf"
  [[ -r $file ]] || return 1
  local value
  value=$(sed -n "s/^${key}=//p" "$file" | tail -n1)
  [[ -n $value ]] || return 1
  printf '%s' "$value"
}

explicit_option_set() {
  local key=$1 value=$2 file
  file="${STATE_DIR}/explicit-options.conf"
  ensure_state
  touch "$file"
  if grep -qE "^${key}=" "$file"; then
    sed_in_place -E "s|^${key}=.*|$(sed_replacement_escape "${key}=${value}")|" "$file"
  else
    printf '%s=%s\n' "$key" "$value" >> "$file"
  fi
}

# Escape a literal value for the replacement side of an `s|...|...|` sed
# expression: `&`, `\` and the `|` delimiter would otherwise be interpreted.
sed_replacement_escape() {
  printf '%s' "$1" | sed -e 's/[&|\\]/\\&/g'
}

explicit_option_unset() {
  local key=$1 file="${STATE_DIR}/explicit-options.conf"
  [[ -f $file ]] || return 0
  sed_in_place -E "/^${key}=/d" "$file"
}

# Drop the whole managed block, preserving all unmanaged lines.
cron_strip_managed() {
  awk -v b="$CRON_BEGIN" -v e="$CRON_END" '
    $0 == b { inblock = 1; next }
    $0 == e { inblock = 0; next }
    !inblock { print }
  '
}

# Print only the lines inside the managed block.
cron_extract_managed() {
  awk -v b="$CRON_BEGIN" -v e="$CRON_END" '
    $0 == b { inblock = 1; next }
    $0 == e { inblock = 0; next }
    inblock { print }
  '
}

# Keep non-empty managed blocks, drop empty begin/end pairs.
cron_compact_managed() {
  awk -v b="$CRON_BEGIN" -v e="$CRON_END" '
    $0 == b { inblock = 1; buf = ""; next }
    $0 == e {
      inblock = 0
      if (buf != "") printf "%s\n%s%s\n", b, buf, e
      next
    }
    inblock { buf = buf $0 "\n"; next }
    { print }
    END {
      if (inblock && buf != "") printf "%s\n%s%s\n", b, buf, e
    }
  '
}

# Drop bare ownership/maintenance jobs that belong inside the managed block:
# a find-based chown, mariadb-check and mysqlbkup copied outside it.
# write_cron() and purge_basic() both use this so a host cannot keep two
# competing jobs (one of them broken).  Callers only ever pass the lines
# OUTSIDE the managed block (cron_strip_managed first), so the managed
# /etc/nginx/scripts/cloudflare.sh job is never seen here.  An unmanaged
# /etc/nginx/scripts/cloudflare.sh line is kept too: it is the live web
# tree (R43, R75).
cron_strip_legacy_jobs() {
  # Only a bare job: the command (field 6, after the schedule) is the tool
  # itself and the line chains nothing (&&, ||, ;, |).  An operator's
  # "mysqlbkup.sh && rsync ..." or "... | mail" is theirs and stays (1.22.52;
  # these were deleted on every install and --optimize).
  awk '
    # find'"'"'s own "-exec ... \;" is not a chain.
    function chained(s,  t) { t = s; gsub(/\\;/, "", t); return t ~ /&&|\|\||;|\|/ }
    /^[[:space:]]*#/ || NF < 6 { print; next }
    { cmd = $0; for (i = 1; i <= 5; i++) sub(/^[[:space:]]*[^[:space:]]+/, "", cmd) }
    chained(cmd) { print; next }
    $6 == "/usr/bin/find" && $7 ~ /^\/var\/www\/?$/ && cmd ~ /chown/ { next }
    $6 == "/usr/bin/mariadb-check" { next }
    $6 == "/usr/local/bin/mysqlbkup.sh" { next }
    $6 == "/usr/bin/nice" && cmd ~ /^[[:space:]]*\/usr\/bin\/nice -n 10 \/usr\/bin\/ionice -c2 -n7 \/usr\/local\/bin\/mysqlbkup\.sh/ { next }
    { print }
  '
}

# The compiled nginx serves /etc/nginx.  No dpkg query: nginx is never a
# package in 1.22, and `pkg_ok nginx` would drop the chown and Cloudflare
# jobs on every migrated host (R22, R43, R75).
cron_nginx_configured() {
  [[ -x ${NGINX_BIN:-/usr/local/lib/setup-nginx/sbin/nginx} && -f /etc/nginx/nginx.conf ]]
}

# The web tree the managed web jobs serve: /etc/nginx once the compiled nginx
# is configured.  Prints nothing and returns 1 when it is not.
cron_web_etc() {
  cron_nginx_configured || return 1
  printf '/etc/nginx'
}

# Absolute PHP CLI for the managed cron lines and the hardening helpers.
# /usr/bin/php is the path the cron strings name; the PHP build lays it once
# dpkg no longer owns it (php_build_links), or a package's alternatives
# link provides it.  /usr/local/bin/php is the build's own
# link and is used when /usr/bin/php is absent (dpkg still owned the path
# when the links were laid).  Prints nothing and returns 1 without a CLI.
php_cli_path() {
  local p
  for p in /usr/bin/php /usr/local/bin/php; do
    [[ -x $p ]] && { printf '%s' "$p"; return 0; }
  done
  p=$(command -v php 2>/dev/null || true)
  [[ $p == /* && -x $p ]] || return 1
  printf '%s' "$p"
}

# A managed cron command with the PHP CLI path this host actually has: the
# strings in setup.sh name /usr/bin/php, which a host whose /usr/bin/php is
# still missing would run as "command not found", silently (output goes to
# /dev/null).  Unchanged when /usr/bin/php exists or no CLI is found.
cron_php_command() {
  local cmd=$1 cli
  cli=$(php_cli_path) || { printf '%s' "$cmd"; return 0; }
  [[ $cli == /usr/bin/php ]] && { printf '%s' "$cmd"; return 0; }
  printf '%s' "${cmd//\/usr\/bin\/php /${cli} }"
}

# --purge keeps the MariaDB and Elasticsearch packages (and their data and
# configuration) and only stops and disables the units, so the binary and
# the config still looked installed: --optimize planned a buffer pool or a
# heap for a service that was gone and write_cron put back the backup and
# check jobs the purge had removed (1.22.50).  The purge leaves a marker; a
# marked service counts as installed again only while its unit runs (an
# operator who starts it by hand) or after setup.sh installs it again, which
# removes the marker.
purged_mark() { mkdir -p "$STATE_DIR" 2>/dev/null && { : > "${STATE_DIR}/purged-$1"; } 2>/dev/null; return 0; }
purged_unmark() { rm -f "${STATE_DIR}/purged-$1" 2>/dev/null; return 0; }
service_purged() { # tag unit
  [[ -f ${STATE_DIR}/purged-$1 ]] || return 1
  ! systemctl is-active --quiet "${2:-$1}" 2>/dev/null
}

cron_mariadb_configured() {
  pkg_ok mariadb-server && [[ -x /usr/local/bin/mysqlbkup.sh ]] \
    && { [[ -f /etc/mysqlbkup.cnf ]] || [[ -f /etc/mysqlbkup.config ]]; } \
    && ! service_purged mariadb mariadb
}

# Monthly MariaDB maintenance (1.22.5).  The default is ANALYZE (-a): online
# and cheap, it refreshes the optimizer statistics.  OPTIMIZE (-o) rebuilds
# every InnoDB table (hours of I/O on a large forum, free disk equal to the
# largest table, writes blocked on FULLTEXT tables such as xf_search_index),
# so the managed job is always ANALYZE (-Aas).  Output goes to
# ${LOG_ROOT}/mariadb/check.log, which the managed logrotate rule rotates.
# The opt-in OPTIMIZE rebuild was removed in 1.22.5; write_cron rewrites an
# old -Aos job to ANALYZE.
mariadb_check_cron_line() {
  printf '4 4 4 * * /usr/bin/mariadb-check -Aas >> %s/mariadb/check.log 2>&1' "$LOG_ROOT"
}

# Replace root's crontab CUR with NEW.  Both are held in memory and every
# write is checked: with /tmp full the staged file was empty and crontab
# installed it, so the nightly dumps and the operator's jobs were gone.  The
# crontab as this run found it is kept as CRON_SAVED; without that copy
# nothing is replaced.  An empty NEW is installed as an empty file, so the
# crontab itself stays in place.  Unchanged content is not installed again:
# that only rewrites the header timestamp, which made every --optimize
# report a changed file (Debian's crontab -l omits that header, so the two
# compare directly).
cron_install() { # NEW CUR
  local new=$1 cur=$2 tmp save="${STATE_DIR}/crontab.previous"
  CRON_UPDATED=0
  [[ $new != "$cur" ]] || return 0
  if [[ -n $cur && ! -s $CRON_SAVED ]]; then
    if ! ensure_state || ! rm -f -- "${save}.new" \
       || ! ( umask 077; printf '%s\n' "$cur" > "${save}.new" ) \
       || [[ $(<"${save}.new") != "$cur" ]] || ! mv -f -- "${save}.new" "$save"; then
      rm -f -- "${save}.new"
      warn "Could not save the current crontab to ${save}; the crontab was left as it is"
      return 1
    fi
    CRON_SAVED=$save
  fi
  tmp=$(tmp_file) || return 1
  if [[ -n $new ]] && { ! printf '%s\n' "$new" > "$tmp" || [[ $(<"$tmp") != "$new" ]]; }; then
    warn "Could not stage the new crontab in ${tmp}; the crontab was left as it is"
    return 1
  fi
  crontab "$tmp" || return 1
  CRON_UPDATED=1
}
# 1 when the last cron_install installed a new crontab, 0 when it was unchanged.
CRON_UPDATED=0
# The copy of the crontab as this run found it; empty until it is replaced.
CRON_SAVED=""

write_cron() {
  local cur new line group seen=" "
  local nginx_cron=0 mariadb_cron=0 wp_cron=0 xf_cron=0
  local -a lines=() existing=() preserved=()

  # Regenerate entries for installed services even when this run only selected
  # --basic.  This is what restores the managed block after --purge basic (or
  # after an operator removed it) instead of leaving the host with no backups
  # and no log-ownership repair.  Decide from the installed configuration, not
  # from the command-line selection: install_basic calls write_cron before the
  # service installers run, so a selected-but-failed service must not leave a
  # cron job pointing at a missing binary or log directory.
  local web_etc=""
  if web_etc=$(cron_web_etc); then
    nginx_cron=1
    lines+=("0 0 * * * ${CRON_WWW_CHOWN} >/dev/null 2>&1")
    if [[ -x ${web_etc}/scripts/cloudflare.sh ]]; then
      lines+=("1 1 * * * /usr/bin/chmod +x ${web_etc}/scripts/cloudflare.sh >/dev/null 2>&1")
      lines+=("2 1 * * * ${web_etc}/scripts/cloudflare.sh >/dev/null 2>&1")
    fi
  fi
  if cron_mariadb_configured; then
    mariadb_cron=1
    # 1.22.87: at low CPU and disk priority (best-effort class, lowest level, not idle: an idle-class dump could
    # stall behind a busy disk and hold its --single-transaction snapshot open for hours)
    lines+=("3 3 * * * ${CRON_BACKUP_PRIO} /usr/local/bin/mysqlbkup.sh 1>> ${LOG_ROOT}/mariadb/backup.log 2>> ${LOG_ROOT}/mariadb/backup-err.log")
    lines+=("$(mariadb_check_cron_line)")
  fi
  # WordPress cron: only when the hardening step disabled WP-Cron in at least
  # one wp-config.php.  Running wp-cron.php from the system scheduler is what
  # makes DISABLE_WP_CRON safe.
  local wp_conf
  while IFS= read -r wp_conf; do
    [[ -n $wp_conf ]] || continue
    # Only an active define counts.  A commented-out `// define('DISABLE_WP_CRON',
    # true)` used to match and added the managed job while WordPress still ran
    # its own pseudo-cron, so every scheduled task fired twice.
    if grep -qE "^[[:space:]]*define\([[:space:]]*['\"]DISABLE_WP_CRON['\"]" "$wp_conf" 2>/dev/null; then
      wp_cron=1
      break
    fi
  done < <(app_find_wordpress_configs)
  if (( wp_cron )); then
    lines+=("*/5 * * * * $(cron_php_command "$CRON_WP_CRON") >/dev/null 2>&1 || true")
  fi
  # XenForo job runner: one entry for the host while XF_JOB_CRON=1 (default),
  # PHP is installed and at least one XenForo root exists.  The entry itself
  # loops over every root, so a site added later needs no cron change.
  persist_xf_job_cron
  if (( XF_JOB_CRON )) && php_cli_path >/dev/null; then
    local xf_conf
    while IFS= read -r xf_conf; do
      [[ -n $xf_conf ]] || continue
      xf_cron=1
      break
    done < <(app_find_xenforo_configs)
  fi
  if (( xf_cron )); then
    lines+=("* * * * * $(cron_php_command "$CRON_XF_JOBS") >/dev/null 2>&1 || true")
  fi

  cur=$(crontab -l 2>/dev/null || true)
  if [[ -n $cur ]]; then
    mapfile -t existing < <(printf '%s\n' "$cur" | cron_extract_managed)
  fi

  # A run that only touches --basic must not silently remove cron entries that
  # belong to services installed earlier.  Regenerate entries for selected
  # services, keep entries for other services that are still installed, and
  # drop stale entries for services that are no longer present.
  for line in "${existing[@]}"; do
    [[ -n $line ]] || continue
    if [[ $line == *mysqlbkup* || $line == *mariadb-check* ]]; then
      group=mariadb
    elif [[ $line == *wp-cron.php* ]]; then
      group=wordpress
    elif [[ $line == *xf:run-jobs* ]]; then
      group=xenforo
    elif [[ $line == *'/etc/nginx/'* || $line == *'/usr/bin/find /var/www'* ]]; then
      group=nginx
    else
      group=unknown
    fi
    case "$group" in
      nginx)
        # Regenerated above for the tree that serves.
        (( nginx_cron )) && continue
        cron_nginx_configured || continue
        ;;
      mariadb)
        (( mariadb_cron )) && continue
        cron_mariadb_configured || continue
        ;;
      wordpress|xenforo)
        # Regenerated above when needed; drop a stale entry otherwise.
        continue
        ;;
    esac
    [[ $seen == *" ${line} "* ]] && continue
    seen+="${line} "
    preserved+=("$line")
  done

  lines=("${preserved[@]}" "${lines[@]}")
  if ! new=$(
    if [[ -n $cur ]]; then
      printf '%s\n' "$cur" | cron_strip_managed | cron_strip_legacy_jobs || exit 1
    fi
    if (( ${#lines[@]} > 0 )); then
      printf '%s\n' "$CRON_BEGIN" "${lines[@]}" "$CRON_END"
    fi
  ) || ! cron_install "$new" "$cur"; then
    warn "Could not install the managed crontab"
    return 1
  fi
  if (( CRON_UPDATED )); then
    info "Managed crontab entries updated"
  else
    info "Managed crontab entries unchanged"
  fi
}

# Remove the managed job that contains NEEDLE (--purge).  Inside the managed
# block every matching line goes; outside it only a bare job does (the
# command is not chained with &&, ||, ; or |), the same rule as
# cron_strip_legacy_jobs.  Before 1.22.57 every crontab line containing the
# needle was removed, so `--purge mariadb` deleted an operator's
# "mysqlbkup.sh && rsync ..." off-site copy that write_cron keeps on purpose.
cron_remove_line() {
  local needle=$1 cur new
  cur=$(crontab -l 2>/dev/null || true)
  [[ -n $cur ]] || return 0
  if ! new=$(printf '%s\n' "$cur" | awk -v b="$CRON_BEGIN" -v e="$CRON_END" -v n="$needle" '
    function chained(s,  t) { t = s; gsub(/\\;/, "", t); return t ~ /&&|\|\||;|\|/ }
    $0 == b { inblock = 1; print; next }
    $0 == e { inblock = 0; print; next }
    index($0, n) == 0 { print; next }
    inblock { next }
    /^[[:space:]]*#/ || NF < 6 { print; next }
    { cmd = $0; for (i = 1; i <= 5; i++) sub(/^[[:space:]]*[^[:space:]]+/, "", cmd) }
    chained(cmd) { print; next }
    { next }
  ' | cron_compact_managed) || ! cron_install "$new" "$cur"; then
    warn "Could not update crontab after removing ${needle}"
    return 1
  fi
  return 0
}


# One checksum over every regular file under the given paths (missing paths
# count as empty): unchanged before and after an install step means the
# service needs no restart (1.22.52, install_mariadb / install_elastic).
service_conf_state() {
  local p
  for p in "$@"; do
    [[ -e $p ]] || continue
    find "$p" -type f -print0 2>/dev/null
  done | LC_ALL=C sort -z | xargs -0r md5sum 2>/dev/null | md5sum | cut -d' ' -f1
}
