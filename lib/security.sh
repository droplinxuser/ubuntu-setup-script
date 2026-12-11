# shellcheck shell=bash
# Sourced by setup.sh (not executed directly).  Variables defined here are
# consumed by other modules, so SC2034 (unused) is not meaningful in a module.
# shellcheck disable=SC2034
# ---------------------------------------------------------------------------
# Security hardening (new installs and --optimize)
# ---------------------------------------------------------------------------
# These helpers are intentionally conservative:
#   * they only edit wp-config.php, the database grants and known-bad paths;
#   * a failed database-credential change is rolled back immediately;
#   * malware is quarantined (not deleted) unless SETUP_PURGE_MALWARE=1;
#   * SSH/firewall changes that can affect reachability need a flag.
# The safe subset runs from both install_basic and run_optimize, so a fresh
# host and an existing host converge on the same state.
WP_HELPER=""

# ---------------------------------------------------------------------------
# Automatic updates (1.22.38: off by default)
# ---------------------------------------------------------------------------
# Two updaters can run without an operator: unattended-upgrades (apt
# packages) and the daily setup-build-refresh run (rebuilds and activates
# nginx/PHP/Valkey when upstream publishes a newer release).  Both are off
# unless the host opts in:
#   AUTO_UPDATES=1 in /etc/default/setup-tuning, SETUP_AUTO_UPDATES=1, or
#   --basic auto_updates=on / --optimize auto_updates=on.
# Every --basic, --optimize and --domain run converges the host to the
# setting (harden_system), so a host is switched off by its next run unless
# AUTO_UPDATES=1 is recorded.  Precedence: the command-line option, then the
# environment, then the host file; an explicit option or environment value
# is persisted, and so is a plain AUTO_UPDATES from the environment when the
# host file has no line for it (auto_updates_file_sync: the daily refresh
# reads only the file).  off|no|false|0 mean 0 and on|yes|true|1 mean 1 (any case).
# Any other environment value (empty included) is recorded in
# AUTO_UPDATES_INVALID and refused by validate_all before anything changes;
# an unknown value in the host file means the default (off).
# setup-build-refresh.timer itself stays enabled: build-common.sh reads
# AUTO_UPDATES from the host file at every run and, with it off, installs no
# newer release and only retries a CPU-change rebuild the boot chain gave up
# on (R13), so a unit left down by a failed chain still comes back.
APT_AUTO_UPGRADES_FILE=${APT_AUTO_UPGRADES_FILE:-/etc/apt/apt.conf.d/20auto-upgrades}
AUTO_UPDATES_PERSIST=0
AUTO_UPDATES_INVALID=""
AUTO_UPDATES_CLI=""
AUTO_UPDATES_LOOSE=0
# 1 when AUTO_UPDATES=1 but unattended-upgrades is not installed (report).
AUTO_UPDATES_APT_MISSING=0

# 0|1 for VALUE, status 1 when it is not a recognised word.
auto_updates_word() {
  case ${1,,} in
    off|no|false|0) printf '0' ;;
    on|yes|true|1) printf '1' ;;
    *) return 1 ;;
  esac
}

auto_updates_opts_load() {
  local v
  if [[ -n ${SETUP_AUTO_UPDATES+x} ]]; then
    if v=$(auto_updates_word "$SETUP_AUTO_UPDATES"); then
      AUTO_UPDATES=$v AUTO_UPDATES_PERSIST=1
    else
      AUTO_UPDATES_INVALID=${SETUP_AUTO_UPDATES:-(empty)}
      AUTO_UPDATES=0 AUTO_UPDATES_PERSIST=0
    fi
    return 0
  fi
  AUTO_UPDATES=$(auto_updates_word "${AUTO_UPDATES:-0}") || AUTO_UPDATES=0
  return 0
}
auto_updates_opts_load

# auto_updates= from --basic or --optimize (parse_args stores the raw word in
# AUTO_UPDATES_CLI; validate_all calls this).  It wins over the environment
# and is persisted.
auto_updates_cli_apply() {
  local v
  [[ -n ${AUTO_UPDATES_CLI:-} ]] || return 0
  v=$(auto_updates_word "$AUTO_UPDATES_CLI") \
    || die "auto_updates= accepts on or off (got '${AUTO_UPDATES_CLI}')"
  AUTO_UPDATES=$v AUTO_UPDATES_PERSIST=1
  return 0
}

auto_updates_summary() {
  if [[ ${AUTO_UPDATES:-0} == 1 ]]; then
    if (( ${AUTO_UPDATES_APT_MISSING:-0} )); then
      printf 'automatic updates on for the compiled builds only (unattended-upgrades is not installed, so no apt upgrades run; AUTO_UPDATES=0 or --optimize auto_updates=off disables them)'
    else
      printf 'automatic updates on (unattended-upgrades and the daily build refresh; AUTO_UPDATES=0 or --optimize auto_updates=off disables them)'
    fi
  else
    printf 'automatic updates off (unattended-upgrades disabled; the daily build refresh installs no new release, only retries a failed CPU-change rebuild and the missing PGO/BOLT passes; AUTO_UPDATES=1 or --optimize auto_updates=on enables them)'
  fi
}

# The dry-run plan line (no package name: see print_plan in lib/runner.sh).
auto_updates_plan_text() {
  if [[ ${AUTO_UPDATES:-0} == 1 ]]; then
    printf 'automatic updates on (apt security upgrades; compiled builds refresh daily)'
  else
    printf 'automatic updates off (apt periodic upgrades disabled; the daily build refresh only retries a failed CPU-change rebuild and the missing PGO/BOLT passes; auto_updates=on or AUTO_UPDATES=1 enables them)'
  fi
}

# The APT periodic file for the setting.  AutocleanInterval stays at 7 in
# both states: it only trims /var/cache/apt and never installs anything.
auto_updates_apt_text() {
  local on=${1:-0}
  printf 'APT::Periodic::Update-Package-Lists "%s";\nAPT::Periodic::Unattended-Upgrade "%s";\nAPT::Periodic::AutocleanInterval "7";' "$on" "$on"
}

# The word an AUTO_UPDATES line assigns, status 1 for any other line: the
# same parser as build_auto_updates_line_word in tools/build-common.sh (the
# daily refresh reads the host file with it, never sources it); see there.
auto_updates_line_word() { # line
  local l=$1
  local re_l='^[[:blank:]]*(export[[:blank:]]+)?AUTO_UPDATES=(.*)$'
  local re_dq='^"([^"$`\\]*)"([[:blank:]]+(#.*)?)?$'
  local re_sq="^'([^']*)'([[:blank:]]+(#.*)?)?\$"
  local re_w=$'^([^[:space:]"\'`$\\\\;&|<>()]*)([[:blank:]]+(#.*)?)?$'
  [[ $l =~ $re_l ]] || return 1
  l=${BASH_REMATCH[2]}
  if [[ $l =~ $re_dq || $l =~ $re_sq || $l =~ $re_w ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
  fi
  return 0
}

# 0|1: what the daily build refresh reads from FILE (its last AUTO_UPDATES
# line; an unknown word or no line is 0).
auto_updates_file_value() { # file
  local line w v=""
  if [[ -r $1 ]]; then
    while IFS= read -r line || [[ -n $line ]]; do
      if w=$(auto_updates_line_word "$line"); then v=$w; fi
    done < "$1"
  fi
  auto_updates_word "${v:-0}" 2>/dev/null || printf '0'
}

# Make the host file say what this run applied, so the daily refresh (which
# reads the file, see above) agrees with unattended-upgrades and the report.
# This records a plain AUTO_UPDATES from the environment (no host-file line)
# and canonicalises a line the refresh would read differently from bash (a
# value it cannot parse, a later `unset`, ...): every AUTO_UPDATES line is
# dropped and `AUTO_UPDATES=<0|1>` appended.  A line both read the same way
# (`AUTO_UPDATES=1  # opted in`, `export AUTO_UPDATES=on`) is left as
# written, and no line is added for the default off.
auto_updates_file_sync() {
  local f=${SETUP_TUNING_FILE:-/etc/default/setup-tuning} want=${AUTO_UPDATES:-0}
  # Unit tests never touch the real host file (setup.sh does not source it
  # under SETUP_TEST_SOURCE_ONLY either); SETUP_TUNING_FILE is their hook.
  [[ ${SETUP_TEST_SOURCE_ONLY:-0} == 1 && -z ${SETUP_TUNING_FILE:-} ]] && return 0
  [[ ${EUID} -eq 0 || -n ${SETUP_TUNING_FILE:-} ]] || return 0
  [[ $(auto_updates_file_value "$f") == "$want" ]] && return 0
  # Staged and moved in one step (1.22.53): the line used to be deleted in
  # place and appended after, so a full disk left the file without it.
  local tmp crc=0
  tmp=$(tmp_file) || return 0
  if [[ -f $f ]]; then
    sed -E '/^[[:blank:]]*(export[[:blank:]]+)?AUTO_UPDATES=/d' "$f" > "$tmp" \
      || { write_failed "$f" "AUTO_UPDATES"; return 0; }
  fi
  printf 'AUTO_UPDATES=%s\n' "$want" >> "$tmp" || { write_failed "$f" "AUTO_UPDATES"; return 0; }
  commit_if_changed "$f" "$tmp" || crc=$?
  (( crc == 2 )) && return 0
  chmod 644 "$f" 2>/dev/null || true
  harden_note "  - AUTO_UPDATES=${want} recorded in /etc/default/setup-tuning (the daily build refresh reads it there)"
  return 0
}

# Persist an explicit choice (option or SETUP_AUTO_UPDATES) in the host
# file, then make sure the refresh reads the value this run applies.
auto_updates_persist() {
  if (( ${AUTO_UPDATES_PERSIST:-0} )); then
    persist_tuning_var AUTO_UPDATES "${AUTO_UPDATES:-0}"
    harden_note "  - AUTO_UPDATES=${AUTO_UPDATES:-0} recorded in /etc/default/setup-tuning"
  fi
  auto_updates_file_sync
  return 0
}

# Converge unattended-upgrades and its APT periodic file to AUTO_UPDATES.
# The file is rewritten only when its content differs and the unit is
# touched only when its state differs, so a repeated run changes nothing.
# The package is never removed (off writes the disabled state: Ubuntu images
# ship it enabled).  Ubuntu's apt-daily timers stay as they are: with both
# Periodic values at 0 they neither refresh lists nor upgrade.
auto_updates_apply_apt() {
  local install=${1:-0} on=${AUTO_UPDATES:-0} f=$APT_AUTO_UPGRADES_FILE text pkg=0
  AUTO_UPDATES_APT_MISSING=0
  if (( install && on )); then
    apt_install unattended-upgrades || true
  fi
  pkg_ok unattended-upgrades && pkg=1
  if (( on && ! pkg )); then
    harden_warn "- OS updates: AUTO_UPDATES=1 but unattended-upgrades is not installed (run --basic auto_updates=on or install it)"
    AUTO_UPDATES_APT_MISSING=1
    return 0
  fi
  # Recorded once so --purge basic can restore the file and the unit state.
  record_original "$f" apt-20auto-upgrades
  if (( pkg )) && [[ ! -f "${STATE_DIR}/unattended-upgrades-enabled" && ! -f "${STATE_DIR}/unattended-upgrades-was-enabled" ]]; then
    if systemctl is-enabled --quiet unattended-upgrades 2>/dev/null; then
      touch "${STATE_DIR}/unattended-upgrades-was-enabled"
    elif (( on )); then
      touch "${STATE_DIR}/unattended-upgrades-enabled"
    fi
  fi
  text=$(auto_updates_apt_text "$on")
  if [[ ! -f $f || $(cat "$f" 2>/dev/null) != "$text" ]]; then
    install -d -m 755 "$(dirname "$f")"
    # Checked (1.22.53): a failed write left f.new behind and reported nothing.
    local staged crc=0
    if staged=$(tmp_file) && printf '%s\n' "$text" > "$staged"; then
      commit_if_changed "$f" "$staged" || crc=$?
      (( crc == 2 )) || chmod 644 "$f" 2>/dev/null || true
    else
      write_failed "$f" "APT periodic settings"
    fi
  fi
  if (( pkg )); then
    if (( on )); then
      if ! systemctl is-enabled --quiet unattended-upgrades 2>/dev/null \
         || ! systemctl is-active --quiet unattended-upgrades 2>/dev/null; then
        systemctl enable --now unattended-upgrades >/dev/null 2>&1 || true
      fi
    elif systemctl is-enabled --quiet unattended-upgrades 2>/dev/null \
         || systemctl is-active --quiet unattended-upgrades 2>/dev/null; then
      systemctl disable --now unattended-upgrades >/dev/null 2>&1 || true
    fi
  fi
  return 0
}

# --purge basic: put the APT periodic file back and the unit state as it was
# before setup.sh: disable it when setup.sh enabled it (AUTO_UPDATES=1),
# enable it again when it was enabled before and the default AUTO_UPDATES=0
# (1.22.38) switched it off.
auto_updates_purge_restore() {
  restore_original "$APT_AUTO_UPGRADES_FILE" apt-20auto-upgrades
  if [[ -f "${STATE_DIR}/unattended-upgrades-enabled" ]]; then
    systemctl disable --now unattended-upgrades 2>/dev/null || true
  elif [[ -f "${STATE_DIR}/unattended-upgrades-was-enabled" ]] \
       && ! systemctl is-enabled --quiet unattended-upgrades 2>/dev/null; then
    systemctl enable --now unattended-upgrades >/dev/null 2>&1 || true
  fi
  return 0
}

# unattended-upgrades, the record of an explicit choice (the daily build
# refresh reads AUTO_UPDATES from the host file) and the report line.
auto_updates_apply() {
  local install=${1:-0}
  auto_updates_persist
  auto_updates_apply_apt "$install"
  harden_note "- OS updates: $(auto_updates_summary)"
  return 0
}

harden_note() {
  if (( ${OPTIMIZE:-0} )); then opt_report "$*"; else info "$*"; fi
}

harden_warn() {
  if (( ${OPTIMIZE:-0} )); then opt_report "- **WARNING** $*"; else warn "$*"; fi
}

write_wp_config_helper() {
  WP_HELPER=$(tmp_file)
  cat > "$WP_HELPER" <<'PHP'
<?php
$mode = $argv[1] ?? '';
$conf = $argv[2] ?? '';
function wp_cfg_read($path) { return is_file($path) ? file_get_contents($path) : false; }
function wp_cfg_get($c, $k) {
  if ($c === false) return '';
  if (preg_match("/define\s*\(\s*(['\"])".preg_quote($k, '/')."\\1\s*,\s*(['\"])(.*?)\\2\s*\)/s", $c, $m)) return $m[3];
  return '';
}
// This runs as root inside a directory the PHP user owns.  A predictable
// "<path>.new" could be planted there as a symlink and make root write and
// chown an arbitrary file, so the staging file gets a random name, is created
// with O_EXCL (fopen 'x' never follows or reuses an existing entry), takes its
// mode from the umask instead of a path-based chmod, and is re-owned with the
// no-follow lchown/lchgrp.
function wp_cfg_write($path, $c) {
  if (is_link($path) || !is_file($path)) return false;
  $mode = fileperms($path) & 0666;
  $tmp = dirname($path).'/.wp-config.'.bin2hex(random_bytes(12)).'.tmp';
  $old = umask(0777 & ~$mode);
  $fh = @fopen($tmp, 'x');
  umask($old);
  if ($fh === false) return false;
  $ok = fwrite($fh, $c) === strlen($c);
  $ok = fclose($fh) && $ok;
  if ($ok) {
    @lchown($tmp, fileowner($path));
    @lchgrp($tmp, filegroup($path));
    $ok = rename($tmp, $path);
  }
  if (!$ok) @unlink($tmp);
  return $ok;
}
switch ($mode) {
  case 'get':
    echo wp_cfg_get(wp_cfg_read($conf), $argv[3] ?? '');
    break;
  case 'prefix':
    $c = wp_cfg_read($conf);
    if ($c !== false && preg_match('/\$table_prefix\s*=\s*[\'"](.*?)[\'"]/', $c, $m)) echo $m[1];
    break;
  case 'set':
    $k = $argv[3] ?? ''; $v = $argv[4] ?? ''; $literal = ($argv[5] ?? '') === 'literal';
    // Secrets arrive through the environment so they never show up in `ps`.
    if (getenv('WP_CFG_VALUE') !== false) $v = getenv('WP_CFG_VALUE');
    $c = wp_cfg_read($conf); if ($c === false) exit(1);
    $val = $literal ? $v : "'".str_replace("'", "\\'", $v)."'";
    $line = "define( '".$k."', ".$val." );";
    $pat = "/define\s*\(\s*(['\"])".preg_quote($k, '/')."\\1\s*,\s*[^;]*?\s*\)\s*;/s";
    if (preg_match($pat, $c)) {
      if (preg_match($pat, $c, $m) && trim($m[0]) === $line) { echo "unchanged"; break; }
      $c = preg_replace($pat, $line, $c, 1);
    } else {
      $marker = "/\/\*\s*That's all, stop editing!/";
      if (preg_match($marker, $c)) {
        $c = preg_replace($marker, $line."\n\n$0", $c, 1);
      } else {
        $c = preg_replace("/(require_once\s+ABSPATH\s*\.\s*'wp-settings\.php'\s*;)/", $line."\n$1", $c, 1);
      }
    }
    if (!wp_cfg_write($conf, $c)) exit(1);
    echo "set";
    break;
  case 'salts':
    $keys = ['AUTH_KEY','SECURE_AUTH_KEY','LOGGED_IN_KEY','NONCE_KEY','AUTH_SALT','SECURE_AUTH_SALT','LOGGED_IN_SALT','NONCE_SALT'];
    $c = wp_cfg_read($conf); if ($c === false) exit(1);
    $need = false;
    foreach ($keys as $k) {
      $v = wp_cfg_get($c, $k);
      if ($v === '' || stripos($v, 'put your unique phrase here') !== false) { $need = true; break; }
    }
    if (!$need) { echo "ok"; break; }
    foreach ($keys as $k) {
      $pat = "/define\s*\(\s*(['\"])".preg_quote($k, '/')."\\1\s*,\s*[^;]*?\s*\)\s*;/s";
      $line = "define( '".$k."', '".bin2hex(random_bytes(32))."' );";
      if (preg_match($pat, $c)) $c = preg_replace($pat, $line, $c, 1);
    }
    if (!wp_cfg_write($conf, $c)) exit(1);
    echo "rotated";
    break;
  case 'testdb':
    $c = wp_cfg_read($conf); if ($c === false) { echo "ERR"; break; }
    $h = explode(':', wp_cfg_get($c, 'DB_HOST'))[0];
    mysqli_report(MYSQLI_REPORT_OFF);
    $m = @new mysqli($h, wp_cfg_get($c, 'DB_USER'), wp_cfg_get($c, 'DB_PASSWORD'), wp_cfg_get($c, 'DB_NAME'));
    echo ($m && !$m->connect_errno) ? "OK" : "ERR";
    if ($m) $m->close();
    break;
}
PHP
  chmod 600 "$WP_HELPER"
}

# Run the WordPress helper with the absolute PHP CLI (php_cli_path, lib/util.sh)
# instead of whatever `php` the PATH finds first: root hardens wp-config.php
# with it, so the binary must be the one setup.sh manages, never a stray copy
# earlier in PATH.  Returns 127 without a CLI.
harden_php() {
  local cli
  cli=$(php_cli_path) || return 127
  "$cli" "$@"
}

# Give each WordPress site its own database account.  A shared account with
# GRANT OPTION / global privileges turns one compromised site into access to
# every database on the host.  The original (admin/backup) account is left in
# place; only the credentials in wp-config.php move.
harden_wordpress_db() {
  local conf=$1 helper=$2 db user host grants global newuser newpass bak
  local esc_db esc_user esc_pass
  [[ ${SETUP_WP_DB_SPLIT:-1} == 1 ]] || return 0
  db=$(harden_php "$helper" get "$conf" DB_NAME 2>/dev/null) || return 0
  user=$(harden_php "$helper" get "$conf" DB_USER 2>/dev/null) || return 0
  host=$(harden_php "$helper" get "$conf" DB_HOST 2>/dev/null) || return 0
  host=${host%%:*}
  [[ -n $db && -n $user ]] || return 0
  [[ $host == localhost || $host == 127.0.0.1 ]] || return 0
  # DB_NAME is quoted with backticks below and comes from a file the web user
  # can write; only a plain identifier is interpolated.
  if [[ ! $db =~ ^[A-Za-z0-9_]+$ ]]; then
    harden_warn "  - ${conf}: unusual DB_NAME; database user split skipped"
    return 0
  fi
  command -v mariadb >/dev/null 2>&1 || return 0
  grants=$(mariadb -N -e "SHOW GRANTS FOR '$(sql_escape "$user")'@'$(sql_escape "$host")'" 2>/dev/null) || return 0
  global=$(printf '%s\n' "$grants" | grep -E '^GRANT .* ON \*\.\*' | grep -vE '^GRANT USAGE ON \*\.\*' || true)
  [[ -n $global ]] || return 0
  newuser="wp_$(printf '%s' "$db" | tr -cd 'A-Za-z0-9_' | cut -c1-24)"
  [[ $newuser == wp_* && ${#newuser} -gt 3 ]] || newuser="wp_db"
  # Never re-key an account that already exists: two databases can share the
  # first 24 characters, and an unrelated wp_<db> account may be in use.
  if [[ -n $(mariadb -N -e "SELECT 1 FROM mysql.user WHERE User='$(sql_escape "$newuser")' LIMIT 1" 2>/dev/null || true) ]]; then
    newuser="${newuser:0:20}_$(openssl rand -hex 3)"
  fi
  newpass=$(openssl rand -hex 24)
  esc_db=$(sql_escape "$db"); esc_user=$(sql_escape "$newuser"); esc_pass=$(sql_escape "$newpass")
  # A WordPress site may reach MariaDB over the socket (localhost), TCP to
  # 127.0.0.1, or IPv6 ::1.  The account used to be created at localhost only,
  # so a config with DB_HOST=127.0.0.1 failed the connection probe below and
  # the hardening was silently skipped.  Grant every loopback identity, like
  # --domain does.
  local grant_host grant_sql=""
  for grant_host in localhost 127.0.0.1 ::1; do
    grant_sql+="CREATE USER IF NOT EXISTS '${esc_user}'@'${grant_host}' IDENTIFIED BY '${esc_pass}';
ALTER USER '${esc_user}'@'${grant_host}' IDENTIFIED BY '${esc_pass}';
GRANT ALL PRIVILEGES ON \`${esc_db}\`.* TO '${esc_user}'@'${grant_host}';
"
  done
  if ! mariadb <<SQL
${grant_sql}
SQL
  then
    harden_warn "  - could not create scoped database user ${newuser}"
    return 0
  fi
  local -a probe=(-u "$newuser" "$db" -e 'SELECT 1')
  [[ $host == localhost ]] || probe=(-h "$host" "${probe[@]}")
  if ! MYSQL_PWD="$newpass" mariadb "${probe[@]}" >/dev/null 2>&1; then
    harden_warn "  - scoped user ${newuser} cannot connect; ${user} left in place"
    return 0
  fi
  bak=$(tmp_file); cp -p "$conf" "$bak" 2>/dev/null || bak=""
  harden_php "$helper" set "$conf" DB_USER "$newuser" string >/dev/null 2>&1 || true
  WP_CFG_VALUE="$newpass" harden_php "$helper" set "$conf" DB_PASSWORD '' string >/dev/null 2>&1 || true
  if [[ $(harden_php "$helper" testdb "$conf" 2>/dev/null) != OK ]]; then
    if [[ -n $bak && -f $bak && ! -L $conf ]]; then
      cp -p "$bak" "$conf"
      chown -h root:www-data "$conf" 2>/dev/null || true
      chmod 640 "$conf" 2>/dev/null || true
    fi
    [[ -n $bak ]] && rm -f "$bak"
    harden_warn "  - ${conf}: scoped-user test failed; original credentials restored"
    return 0
  fi
  [[ -n $bak ]] && rm -f "$bak"
  harden_note "  - database user \`${user}\` (global) -> \`${newuser}\` scoped to \`${db}\`"
  return 0
}

harden_wordpress_audit_db() {
  local conf=$1 helper=$2 db prefix role reg rogue
  command -v mariadb >/dev/null 2>&1 || return 0
  db=$(harden_php "$helper" get "$conf" DB_NAME 2>/dev/null) || return 0
  prefix=$(harden_php "$helper" prefix "$conf" 2>/dev/null) || return 0
  [[ -n $db && -n $prefix ]] || return 0
  # Both values come from a file the web user can write and are interpolated
  # into SQL identifiers; only plain identifiers are accepted.
  if [[ ! $db =~ ^[A-Za-z0-9_]+$ || ! $prefix =~ ^[A-Za-z0-9_]+$ ]]; then
    harden_warn "  - ${conf}: unusual DB_NAME/table_prefix; database audit skipped"
    return 0
  fi
  role=$(mariadb -N -e "SELECT option_value FROM \`${db}\`.\`${prefix}options\` WHERE option_name='default_role' LIMIT 1;" 2>/dev/null)
  reg=$(mariadb -N -e "SELECT option_value FROM \`${db}\`.\`${prefix}options\` WHERE option_name='users_can_register' LIMIT 1;" 2>/dev/null)
  [[ -n $role && $role != subscriber ]] && harden_warn "  - ${db}: default_role=${role} (expected subscriber)"
  [[ $reg == 1 ]] && harden_warn "  - ${db}: users_can_register=1 (verify open registration is intended)"
  rogue=$(mariadb -N -e "SELECT user_login FROM \`${db}\`.\`${prefix}users\` WHERE user_login LIKE 'w2s\\_%' OR user_email LIKE '%wp2shell%';" 2>/dev/null || true)
  [[ -n $rogue ]] && harden_warn "  - ${db}: suspicious administrator login(s): ${rogue//$'\n'/, }"
  return 0
}

# Directories nginx serves files from: every root and alias in the conf.d
# vhosts (a variable suffix such as `root /srv/$host` is cut at the `$`).
# Empty when nginx is not configured.
harden_served_roots() {
  local target=${HARDEN_NGINX_DIR:-/etc/nginx} f p
  [[ -d $target/conf.d ]] || return 0
  for f in "$target"/conf.d/*.conf; do
    [[ -f $f ]] || continue
    sed -E 's/#.*//' "$f" | tr ';{}' '\n\n\n' \
      | sed -nE 's/^[[:space:]]*(root|alias)[[:space:]]+"?([^"[:space:]]+)"?[[:space:]]*$/\2/p'
  done | while IFS= read -r p; do
    p=${p%%\$*}
    [[ $p == / ]] || p=${p%/}
    [[ $p == /* ]] && printf '%s\n' "$p"
  done | sort -u
  return 0
}

harden_wordpress_files() {
  local f count root=${SETUP_WWW_ROOT:-/var/www} ww big_list
  [[ -d $root ]] || return 0
  # One walk of the tree for every generic check.  It used to be five full
  # walks (world-writable files, then directories, each counted and fixed
  # separately, plus the archive search): on a 7.7M-file forum tree that was
  # most of a 95-second silent pause in --optimize.  GNU find's "," operator
  # evaluates both branches for every entry and -fprint0 writes each branch
  # to its own list, so a world-writable archive lands in both.
  # Only entries the PHP pool user owns lose o+w (1.22.58): PHP writes them
  # as their owner, so nothing it needs changes.  A world-writable entry
  # owned by someone else (XenForo's data/ or internal_data/ set to 0777
  # for a deploy user, a root-owned upload directory) is how www-data
  # writes there at all; removing o+w broke attachments and the code cache,
  # so those are only reported.  Sticky directories (1777, a shared temp
  # directory) are left alone.
  local www_user=${HARDEN_WWW_USER:-www-data} foreign foreign_count
  id -u "$www_user" >/dev/null 2>&1 || www_user=www-data
  ww=$(tmp_file) || return 0
  big_list=$(tmp_file) || return 0
  foreign=$(tmp_file) || return 0
  find "$root" -xdev \
    \( \( -type f -o -type d \) -perm -0002 ! -perm -1000 -user "$www_user" -fprint0 "$ww" \) , \
    \( \( -type f -o -type d \) -perm -0002 ! -perm -1000 ! -user "$www_user" -fprint0 "$foreign" \) , \
    \( -type f \( -name '*.zip' -o -name '*.sql' -o -name '*.sql.gz' -o -name '*.lz4' -o -name '*.tar.gz' \) \
       -size +100M ! -path '*/mysql_database/*' ! -path '*/wpvividbackups/*' -fprint0 "$big_list" \) \
    2>/dev/null || true
  # Fix world-writable entries in batches, not one chmod process per file.
  # A large forum tree had ~1.6M 0666 attachment files; the per-file loop
  # forked 1.6M chmod processes and made --optimize look stuck for ~10
  # minutes at the "Security hardening" step.
  count=$(tr -cd '\0' < "$ww" | wc -c)
  if (( count > 0 )); then
    harden_note "  - world-writable entries: ${count} under ${root}; fixing in batches"
    # As the pool user, who owns every listed entry (1.22.60): it can swap
    # an entry or a parent for a symlink during the long walk, and root's
    # chmod would then follow it (/var/www/a -> / turned /tmp into 1775).
    # The kernel refuses that user a chmod on anything it does not own.
    if [[ $www_user == "$(id -un)" ]]; then
      xargs -0 -r chmod o-w -- < "$ww" 2>/dev/null || true
    else
      runuser -u "$www_user" -- xargs -0 -r chmod o-w -- < "$ww" 2>/dev/null || true
    fi
    harden_note "  - world-writable entries fixed: ${count}"
  fi
  foreign_count=$(tr -cd '\0' < "$foreign" | wc -c)
  if (( foreign_count > 0 )); then
    harden_note "  - world-writable entries not owned by ${www_user}: ${foreign_count} under ${root}; left as they are (PHP may write there through o+w)"
    local -a foreign_list=()
    mapfile -t -d '' -n 5 foreign_list < "$foreign"
    for f in "${foreign_list[@]}"; do harden_note "      ${f}"; done
  fi
  local -a big risky served=() exposed=() roots=()
  local r unserved=0
  mapfile -t -d '' big < "$big_list"
  rm -f "$ww" "$big_list" "$foreign"
  # Only an archive below a directory nginx serves can be downloaded.  An
  # application's private store next to its public root (Pingvin Share's
  # pingvin_data/uploads/shares/*/archive.zip, a backup directory) is not,
  # and listing it as web-accessible was a false WARNING on a live host.
  # Without an nginx configuration every archive is reported, as before.
  mapfile -t roots < <(harden_served_roots)
  if (( ${#roots[@]} > 0 )); then
    for f in "${big[@]}"; do
      for r in "${roots[@]}"; do
        if [[ $f == "$r" || $f == "$r"/* || $r == / ]]; then served+=("$f"); continue 2; fi
      done
      unserved=$(( unserved + 1 ))
    done
  else
    served=("${big[@]}")
  fi
  exposed=("${served[@]:0:20}")
  if (( ${#exposed[@]} > 0 )); then
    harden_warn "  - large archives inside web-accessible paths (below an nginx root/alias):"
    for f in "${exposed[@]}"; do harden_warn "      ${f}"; done
    (( ${#served[@]} > 20 )) && harden_warn "      ... and $(( ${#served[@]} - 20 )) more"
  fi
  (( unserved > 0 )) && harden_note "  - large archives outside every served root (not web-accessible): ${unserved}"
  mapfile -t risky < <(find "$root" -maxdepth 5 -type d \( -name 'wp-file-manager' -o -name 'file-manager-advanced' -o -name 'duplicator' -o -name 'wpcoderpro' -o -name 'insert-headers-and-footers' \) 2>/dev/null | head -20 || true)
  if (( ${#risky[@]} > 0 )); then
    harden_warn "  - high-risk code/upload plugins installed (review or remove):"
    for f in "${risky[@]}"; do harden_warn "      ${f}"; done
  fi
  return 0
}

# Run rm or mv on a malware hit inside the pinned physical directory that
# holds it (1.22.60).  The web user owns the tree and can swap a parent for
# a symlink after the scan, so a full path given to root's rm or mv could
# reach outside the WordPress root.  The hit's directory must resolve to the
# same place below the root's real path (no symlinked component); the
# command then runs from inside it on ./name.  Once there, a renamed parent
# moves the shell with it, and rm and mv never follow the last component.
# 0 when the command ran and succeeded.
harden_confined_op() { # rm|mv path root [destination]
  local op=$1 f=$2 r=$3 dest=${4:-} real_root parent rel want base
  base=${f##*/}
  [[ $f == "$r"/* && -n $base && $base != . && $base != .. ]] || return 1
  real_root=$(realpath -e -- "$r" 2>/dev/null) || return 1
  parent=${f%/*}
  rel=${parent#"$r"}
  want=$real_root$rel
  [[ $(realpath -e -- "$parent" 2>/dev/null) == "$want" ]] || return 1
  (
    cd -P -- "$want" 2>/dev/null || exit 1
    [[ $(pwd -P) == "$want" ]] || exit 1
    case $op in
      rm) rm -rf -- "./${base}" ;;
      mv) [[ -n $dest ]] || exit 1; mv -- "./${base}" "$dest" ;;
      *) exit 1 ;;
    esac
  )
}

# The scanned root a hit was found below (the first that contains it).
harden_hit_root() { # path roots...
  local f=$1 r
  shift
  for r in "$@"; do
    if [[ $f == "$r"/* ]]; then printf '%s\n' "$r"; return 0; fi
  done
  return 1
}

# wp-config.php -> root:www-data 0640 through one open file (1.22.60).  The
# directory belongs to the web user, who can swap the file for a symlink
# between the -L test and a path-based chmod, which follows it.  perl opens
# it with O_NOFOLLOW (O_NONBLOCK so a FIFO cannot stall the run), checks the
# open file is regular with one link, and changes that file with fchown and
# fchmod.  A symlinked parent can still redirect the open to another file
# named wp-config.php; nothing else.  0 when changed.
harden_wp_conf_perms() { # conf [uid] [group]
  perl -e '
    use Fcntl qw(O_RDONLY O_NOFOLLOW O_NONBLOCK);
    my ($path, $uid, $group) = @ARGV;
    sysopen(my $fh, $path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) or exit 2;
    my @st = stat($fh) or exit 2;
    (-f _ && $st[3] == 1) or exit 3;
    my $gid = getgrnam($group);
    defined $gid or exit 2;
    chown($uid, $gid, $fh) or exit 2;
    chmod(0640, $fh) or exit 2;
    exit 0;
  ' -- "$1" "${2:-0}" "${3:-www-data}" 2>/dev/null
}

harden_malware_refused() { # paths...
  local f
  (( $# > 0 )) || return 0
  harden_warn "  - malware: left ${#} path(s) below a symlinked or moved directory (remove by hand after checking):"
  for f in "${@:1:20}"; do harden_warn "      ${f}"; done
  return 0
}

# Known WordPress webshell families and the plugin-name pattern used by the
# WP2SHELL/SEO-spam droppers.  Quarantine by default so a false positive can
# be restored; SETUP_PURGE_MALWARE=1 removes the files instead.
scan_wordpress_malware() {
  local ts q f r rel count=0 conf
  local -a hits roots=() refused=()
  [[ -d ${SETUP_WWW_ROOT:-/var/www} ]] || return 0
  # The signatures are WordPress dropper families, so only WordPress roots
  # are walked: the directory of each wp-config.php (it may sit one level
  # above the public root; the walk then covers both).  It used to walk all
  # of /var/www three times even with no WordPress at all - on a XenForo
  # host with 7.7M attachment files that was most of a 95-second pause.
  while IFS= read -r conf; do
    [[ -n $conf ]] && roots+=("${conf%/wp-config.php}")
  done < <(app_find_wordpress_configs)
  if (( ${#roots[@]} == 0 )); then
    harden_note "  - malware scan: skipped (no WordPress install; the signatures are WordPress droppers)"
    return 0
  fi
  mapfile -t hits < <(
    {
      # One walk for both name-based families.
      find "${roots[@]}" -xdev -regextype posix-extended \
        \( -type f \( -name 'wp-vcd.php' -o -name 'wp-tmp.php' -o -name 'wp-feed.php' -o -name 'wp-cd.php' \) -print \) -o \
        \( -type d -regex '.*/wp-content/plugins/[a-z0-9-]+-[0-9a-f]{10}$' -regex '.*-[0-9]*[a-f][0-9a-f]*$' -print \) \
        2>/dev/null || true
      grep -rIl --include='*.php' --exclude-dir=mysql_database --exclude-dir=wpvividbackups --exclude-dir=node_modules --exclude-dir=.git -E 'wputils/v1|w2s_run|WP_V_CD|plimur\.spekt\.pw' "${roots[@]}" 2>/dev/null || true
    } | sort -u || true
  )
  if (( ${#hits[@]} == 0 )); then
    harden_note "  - malware scan: no known webshell signatures found"
    return 0
  fi
  # A hit below a symlinked directory, or one that now resolves outside its
  # WordPress root, is reported and left: root never deletes or moves
  # through a link the web user can plant (1.22.60).
  if [[ ${SETUP_PURGE_MALWARE:-0} == 1 ]]; then
    for f in "${hits[@]}"; do
      if r=$(harden_hit_root "$f" "${roots[@]}") && harden_confined_op rm "$f" "$r" 2>/dev/null; then
        count=$((count+1))
      elif [[ -e $f || -L $f ]]; then
        refused+=("$f")
      fi
    done
    harden_warn "  - malware: deleted ${count} known malicious path(s)"
    harden_malware_refused "${refused[@]}"
    return 0
  fi
  ts=$(date +%Y%m%d-%H%M%S); q="/var/lib/setup-quarantine/${ts}"
  mkdir -p "$q"; chmod 700 "$q"
  for f in "${hits[@]}"; do
    rel=${f#/}
    mkdir -p "$q/$(dirname "$rel")"
    if r=$(harden_hit_root "$f" "${roots[@]}") && harden_confined_op mv "$f" "$r" "$q/$rel" 2>/dev/null; then
      printf '%s\n' "$f" >> "$q/MANIFEST.txt"
      count=$((count+1))
    elif [[ -e $f || -L $f ]]; then
      refused+=("$f")
    fi
  done
  chmod -R 000 "$q" 2>/dev/null || true
  chmod 600 "$q/MANIFEST.txt" 2>/dev/null || true
  harden_warn "  - malware: quarantined ${count} path(s) to ${q} (SETUP_PURGE_MALWARE=1 deletes)"
  harden_malware_refused "${refused[@]}"
  return 0
}

# XenForo page compression handover (XF_MEMBER_GZIP, see setup.sh).  The
# block is appended to src/config.php, so it wins over an earlier
# $config['enableGzip'] line.  That earlier line (older installs carry
# `$config['enableGzip'] = false;`) is dead code next to the block, so it is
# commented out with XF_GZIP_SUPERSEDED in front of the unchanged line, and
# un-commented again when the block is removed (XF_MEMBER_GZIP=xenforo): the
# round trip still restores the file byte for byte.  Only a line holding that
# one statement is touched (optional trailing comment).  The cookie prefix
# follows a $config['cookie']['prefix'] set earlier in the same file
# (XenForo's default is "xf_").  Every write is linted with the CLI PHP and
# rolled back if the file no longer parses.
XF_GZIP_BEGIN='// BEGIN setup.sh enableGzip'
XF_GZIP_END='// END setup.sh enableGzip'
XF_GZIP_SUPERSEDED='// setup.sh superseded (enableGzip block below): '
# awk ERE for a line that is only `$config['enableGzip'] = <value>;`.
# Bracket expressions instead of backslashes: awk -v expands escapes.
XF_GZIP_LINE_RE='^[[:space:]]*[$]config[[:space:]]*[[][[:space:]]*["'"'"']enableGzip["'"'"'][[:space:]]*[]][[:space:]]*=[^;]*;[[:space:]]*((//|#).*)?$'
xf_gzip_block() {
  cat <<'EOF'
// BEGIN setup.sh enableGzip (XF_MEMBER_GZIP=nginx in /etc/default/setup-tuning)
// Guests: XenForo compresses (level 9) and the guest cache stores that body.
// Logged-in visitors: XenForo sends plain HTML and nginx compresses it
// (Brotli level 1, gzip level 4), which costs far less PHP CPU per page.
$config['enableGzip'] = !isset($_COOKIE[($config['cookie']['prefix'] ?? 'xf_') . 'session']);
// END setup.sh enableGzip
EOF
}

# Application configs that live in a tree the web user can write (XenForo
# src/config.php), 1.22.53.  app_conf_read prints the file as its owner, so
# a config.php swapped for a symlink to a root-only file reads nothing.
# app_conf_replace renames the new content over it from a fresh O_EXCL file
# in the same directory: a symlink is replaced, never followed, the owner
# and mode of the old file are kept, and a failed write leaves it as it was.
# Both refuse a symlinked file or src/ directory.  0 on success.
app_conf_read() { # conf
  local conf=$1 owner
  [[ -f $conf && ! -L $conf && ! -L ${conf%/*} ]] || return 1
  owner=$(stat -c %U -- "$conf" 2>/dev/null) || return 1
  if [[ $owner == root || $owner == "$(id -un)" ]]; then
    cat -- "$conf"
  else
    getent passwd "$owner" >/dev/null 2>&1 || return 1
    runuser -u "$owner" -- cat -- "$conf"
  fi
}
app_conf_replace() { # conf staged
  local conf=$1 staged=$2 dir own mode new
  dir=${conf%/*}
  [[ -f $conf && ! -L $conf && -d $dir && ! -L $dir && ! -L ${dir%/*} ]] || return 1
  own=$(stat -c '%u:%g' -- "$conf" 2>/dev/null) || return 1
  mode=$(stat -c '%a' -- "$conf" 2>/dev/null) || return 1
  new=$(mktemp "${dir}/.${conf##*/}.setup-XXXXXX" 2>/dev/null) || return 1
  if cat -- "$staged" > "$new" 2>/dev/null && cmp -s -- "$staged" "$new" \
     && chown -- "$own" "$new" 2>/dev/null && chmod -- "$mode" "$new" 2>/dev/null \
     && mv -f -- "$new" "$conf" 2>/dev/null; then
    return 0
  fi
  rm -f -- "$new" 2>/dev/null || true
  return 1
}

tune_xenforo_gzip() {
  local conf orig tmp tmp2 changed=0 kept=0 php_bin delta superseded=0 restored=0
  php_bin=$(php_cli_path || true)
  persist_xf_member_gzip
  while IFS= read -r conf; do
    [[ -n $conf && -f $conf ]] || continue
    # Read as the file's owner from a snapshot (1.22.53): src/ belongs to the
    # web user, and a config.php swapped for a symlink must not make root
    # read (and copy into the forum) a file only root may see.
    orig=$(tmp_file) || return 1
    if ! app_conf_read "$conf" > "$orig"; then
      harden_warn "- XenForo gzip: ${conf} is a symlink or unreadable as its owner; left as it is"
      continue
    fi
    # An edited block without its END marker would make the filter below
    # drop every line after BEGIN: leave such a file alone.
    if [[ $(grep -cF "$XF_GZIP_BEGIN" "$orig") != "$(grep -cF "$XF_GZIP_END" "$orig")" ]]; then
      harden_warn "- XenForo gzip: ${conf} has an incomplete setup.sh enableGzip block (BEGIN/END markers); left as it is"
      continue
    fi
    tmp=$(tmp_file) || return 1
    # Everything except an earlier managed block (BEGIN line .. END line).
    awk -v b="$XF_GZIP_BEGIN" -v e="$XF_GZIP_END" '
      index($0, b) == 1 { skip = 1; next }
      skip && index($0, e) == 1 { skip = 0; next }
      !skip { print }
    ' "$orig" > "$tmp"
    # The block is appended after one blank line; removing it (or writing
    # it again) first drops the trailing blank lines, so a round trip
    # restores the original file byte for byte.
    if [[ $XF_MEMBER_GZIP == nginx ]] || grep -qF "$XF_GZIP_BEGIN" "$orig"; then
      sed -i -e ':a' -e '/^[[:space:]]*$/{$d;N;ba' -e '}' "$tmp"
    fi
    # Earlier enableGzip lines: commented out while the block manages the
    # setting, given back (prefix stripped) when it does not.
    tmp2=$(tmp_file) || return 1
    if [[ $XF_MEMBER_GZIP == nginx ]]; then
      awk -v re="$XF_GZIP_LINE_RE" -v p="$XF_GZIP_SUPERSEDED" \
        '$0 ~ re { print p $0; next } { print }' "$tmp" > "$tmp2"
    else
      awk -v p="$XF_GZIP_SUPERSEDED" \
        'index($0, p) == 1 { print substr($0, length(p) + 1); next } { print }' "$tmp" > "$tmp2"
    fi
    cat "$tmp2" > "$tmp"
    delta=$(( $(grep -cF "$XF_GZIP_SUPERSEDED" "$tmp" || true) - $(grep -cF "$XF_GZIP_SUPERSEDED" "$orig" || true) ))
    # A closing "?>" would print the block as text, so a final "?>" goes
    # and the appended PHP stays inside the file's opening tag.
    if [[ $XF_MEMBER_GZIP == nginx ]]; then
      if [[ $(tail -n1 "$tmp") =~ ^[[:space:]]*\?\>[[:space:]]*$ ]]; then
        sed -i '$d' "$tmp"
      elif [[ $(tail -n1 "$tmp") =~ \?\>[[:space:]]*$ ]]; then
        # "...; ?>" on the last code line: drop only the closing tag.
        sed -i '$ s/?>[[:space:]]*$//' "$tmp"
      fi
      { printf '\n'; xf_gzip_block; } >> "$tmp"
    fi
    if cmp -s "$tmp" "$orig"; then
      kept=$(( kept + 1 ))
      continue
    fi
    if [[ -n $php_bin ]] && ! "$php_bin" -l "$tmp" >/dev/null 2>&1; then
      harden_warn "- XenForo gzip: ${conf} would not parse after the change; left as it is"
      continue
    fi
    app_conf_replace "$conf" "$tmp" || { harden_warn "- XenForo gzip: could not replace ${conf} (symlinked path or write error); left as it is"; continue; }
    changed=$(( changed + 1 ))
    if (( delta > 0 )); then superseded=$(( superseded + delta )); fi
    if (( delta < 0 )); then restored=$(( restored - delta )); fi
  done < <(app_find_xenforo_configs)
  if (( changed > 0 )); then
    if [[ $XF_MEMBER_GZIP == nginx ]]; then
      harden_note "- XenForo gzip: ${changed} config.php updated (guests: XenForo level 9 for the cache; members: nginx)"
    else
      harden_note "- XenForo gzip: managed block removed from ${changed} config.php (XenForo compresses every page)"
    fi
  elif (( kept > 0 )); then
    harden_note "- XenForo gzip: ${kept} config.php already as configured (XF_MEMBER_GZIP=${XF_MEMBER_GZIP})"
  fi
  if (( superseded > 0 )); then
    harden_note "- XenForo gzip: commented out ${superseded} earlier \$config['enableGzip'] line(s) the managed block supersedes (restored by XF_MEMBER_GZIP=xenforo)"
  fi
  if (( restored > 0 )); then
    harden_note "- XenForo gzip: restored ${restored} earlier \$config['enableGzip'] line(s)"
  fi
  return 0
}

persist_xf_member_gzip() {
  (( XF_MEMBER_GZIP_PERSIST )) || return 0
  [[ ${EUID} -eq 0 ]] || return 0
  persist_tuning_var XF_MEMBER_GZIP "$XF_MEMBER_GZIP"
  XF_MEMBER_GZIP_PERSIST=0
}

harden_wordpress() {
  local conf helper rc=0 kv
  local -a configs
  mapfile -t configs < <(app_find_wordpress_configs)
  if (( ${#configs[@]} == 0 )); then
    harden_note "- WordPress: no wp-config.php found under /var/www"
    harden_wordpress_files || true
    scan_wordpress_malware || true
    return 0
  fi
  if ! php_cli_path >/dev/null; then
    harden_warn "- WordPress: PHP is not installed; skipped wp-config hardening"
    harden_wordpress_files || true
    scan_wordpress_malware || true
    return 0
  fi
  write_wp_config_helper
  helper=$WP_HELPER
  for conf in "${configs[@]}"; do
    case "$conf" in */backup/*|*/mysql_database/*|*/logs/*) continue ;; esac
    harden_note "- WordPress \`${conf}\`"
    # The directory belongs to the PHP user, so the entry can be swapped for a
    # symlink after find listed it as a regular file.  Root must not chown,
    # chmod or rewrite through one.
    if [[ -L $conf ]]; then
      harden_note "  - is a symbolic link; skipped (root does not write through links in a web root)"
      continue
    fi
    if [[ -z $(harden_php "$helper" get "$conf" DB_NAME 2>/dev/null) ]]; then
      harden_note "  - not a WordPress config (no DB_NAME); skipped"
      continue
    fi
    harden_wp_conf_perms "$conf" \
      || harden_note "  - owner and mode left as they are (no longer a regular file with one link)"
    for kv in "DISALLOW_FILE_EDIT:true" "DISABLE_WP_CRON:true" "WP_DEBUG_DISPLAY:false" "FORCE_SSL_ADMIN:true"; do
      harden_php "$helper" set "$conf" "${kv%%:*}" "${kv#*:}" literal >/dev/null 2>&1 \
        || { harden_warn "  - could not set ${kv%%:*}"; rc=1; }
    done
    if [[ ${SETUP_WP_ALLOW_FILE_MODS:-0} == 1 ]]; then
      harden_note "  - DISALLOW_FILE_MODS skipped (SETUP_WP_ALLOW_FILE_MODS=1)"
    else
      harden_php "$helper" set "$conf" DISALLOW_FILE_MODS true literal >/dev/null 2>&1 \
        || { harden_warn "  - could not set DISALLOW_FILE_MODS"; rc=1; }
      harden_note "  - plugin/theme installs disabled (update via WP-CLI or the server; SETUP_WP_ALLOW_FILE_MODS=1 to skip)"
    fi
    if [[ $(harden_php "$helper" salts "$conf" 2>/dev/null) == rotated ]]; then
      harden_note "  - placeholder salts replaced"
    fi
    harden_wordpress_db "$conf" "$helper" || rc=1
    harden_wordpress_audit_db "$conf" "$helper" || true
  done
  rm -f "$helper"; WP_HELPER=""
  harden_wordpress_files || rc=1
  scan_wordpress_malware || rc=1
  return "$rc"
}

harden_system() {
  local install=${1:-0} cfgf sshd_t
  # Automatic updates follow AUTO_UPDATES (off by default since 1.22.38).
  auto_updates_apply "$install"
  if [[ -f /etc/mysqlbkup.cnf ]]; then
    # This file holds the MariaDB admin/backup password.  Never make it
    # readable by the PHP user.
    chown root:root /etc/mysqlbkup.cnf 2>/dev/null || true
    chmod 600 /etc/mysqlbkup.cnf 2>/dev/null || true
  fi
  for cfgf in /etc/mysqlbkup.config /root/tools/mysqlbackup-master/mysqlbkup.cnf.sample; do
    [[ -f $cfgf ]] || continue
    local keep
    keep=$(grep -E '^MAX_BACKUPS=' "$cfgf" 2>/dev/null | head -n1 | cut -d= -f2)
    # Keep 7 dumps (a week of nightly backups).  Only the upstream sample
    # defaults 3 and 5 are moved to 7; any other count is an operator choice
    # and is kept.
    if [[ $keep == 3 || $keep == 5 ]]; then
      sed_in_place "s/^MAX_BACKUPS=.*/MAX_BACKUPS=${MYSQLBKUP_KEEP}/" "$cfgf"
    fi
  done
  sshd_t=$(sshd -T 2>/dev/null || true)
  if grep -qi '^passwordauthentication yes' <<<"$sshd_t"; then
    harden_warn "- SSH: password authentication is enabled; switch to keys-only access once key login is confirmed"
  fi
  if ufw status 2>/dev/null | grep -qE '^(80|443)(/tcp)?[[:space:]]+ALLOW[[:space:]]+Anywhere'; then
    if ! host_web_server_present; then
      # Left by an earlier install on a host that serves no web traffic
      # (database-only, backup): configure_ufw no longer adds them there.
      harden_note "- Firewall: 80/443 are allowed but this host runs no web server; remove the rules if it never will (\`ufw delete allow 80/tcp\`, \`ufw delete allow 443/tcp\`)"
    else
      # configure_ufw opens 80/443 on purpose (a public web server); this is
      # advice for CDN-fronted origins, not a fault, so it is not a warning.
      harden_note "- Firewall: 80/443 are open to the internet; restrict them to your CDN/proxy ranges if the origin is not meant to be reached directly"
    fi
  fi
  if systemctl is-active --quiet elasticsearch 2>/dev/null; then
    # The installer writes network.host: "localhost" (quoted); ::1 and the
    # _local_ special value are loopback as well.
    if grep -qE '^[[:space:]]*network\.host:' /etc/elasticsearch/elasticsearch.yml 2>/dev/null \
       && ! grep -qE '^[[:space:]]*network\.host:[[:space:]]*["'"'"']?(127\.0\.0\.1|localhost|::1|\[::1\]|_local_)["'"'"']?[[:space:]]*(#.*)?$' /etc/elasticsearch/elasticsearch.yml 2>/dev/null; then
      # A node bound to a public address for a remote client (XenForo on
      # another host) is fine when the firewall admits only that client:
      # that is exactly what the advice asks for, so it is a note, not a
      # warning that fires on every correctly secured host.
      local es_exposure
      es_exposure=$(es_ufw_exposure)
      case $es_exposure in
        restricted:*)
          harden_note "- Elasticsearch: network.host is not loopback; UFW admits 9200/9300 only from ${es_exposure#restricted:}" ;;
        *)
          harden_warn "- Elasticsearch: network.host is not loopback and 9200/9300 are not restricted by UFW; bind it to 127.0.0.1, allow only the remote client(s) in UFW, or enable X-Pack security" ;;
      esac
    fi
  fi
  return 0
}

# Sources a `ufw status` listing (stdin) admits to TCP port PORT, one per
# line ("Anywhere" for an open rule).  Columns are separated by 2+ spaces;
# a To of "Anywhere" covers every port, otherwise a comma list of ports and
# a:b ranges with an optional /tcp or /udp.
ufw_status_port_sources() {
  local port=$1
  awk -v port="$port" '
    /^--/ { rules = 1; next }
    !rules || NF == 0 { next }
    {
      n = split($0, c, /  +/)
      if (n < 3) next
      to = c[1]; act = c[2]; from = c[3]
      if (act !~ /^(ALLOW|LIMIT)/) next
      sub(/ \(v6\)$/, "", to); sub(/ \(v6\)$/, "", from)
      hit = 0
      if (to == "Anywhere") hit = 1
      else {
        sub(/\/(tcp|udp)$/, "", to)
        m = split(to, parts, ",")
        for (i = 1; i <= m; i++) {
          if (parts[i] ~ /:/) { split(parts[i], r, ":"); if (port + 0 >= r[1] + 0 && port + 0 <= r[2] + 0) hit = 1 }
          else if (parts[i] == port) hit = 1
        }
      }
      if (hit && !(from in seen)) { seen[from] = 1; print from }
    }
  '
}

# Elasticsearch exposure through UFW: "restricted:<sources>" when UFW is
# active, denies incoming by default and admits 9200/9300 only from named
# sources; "open" when a rule admits them from anywhere; "unknown" otherwise
# (no UFW, inactive, or a permissive default).
es_ufw_exposure() {
  local st sources
  command -v ufw >/dev/null 2>&1 || { printf 'unknown'; return 0; }
  st=$(ufw status verbose 2>/dev/null) || { printf 'unknown'; return 0; }
  grep -q '^Status: active' <<<"$st" || { printf 'unknown'; return 0; }
  grep -qE '^Default: (deny|reject) \(incoming\)' <<<"$st" || { printf 'unknown'; return 0; }
  sources=$( { ufw_status_port_sources 9200 <<<"$st"; ufw_status_port_sources 9300 <<<"$st"; } | sort -u)
  if grep -qx 'Anywhere' <<<"$sources"; then printf 'open'; return 0; fi
  [[ -n $sources ]] || sources="no source"
  printf 'restricted:%s' "$(paste -sd' ' - <<<"$sources")"
}

audit_app_persistent_connections() {
  local socket_hint conf dbhost redis_path redis_host redis_value
  local xf_dbhost xf_cache_host xf_cache_port found=0 issues=0
  local redis_persistent=0
  APP_CONNECTION_ISSUES=0
  socket_hint=$(app_cache_socket_hint)
  opt_report "## Application connection notices"

  while IFS= read -r conf; do
    [[ -n $conf ]] || continue
    case "$conf" in
      */backup/*|*/mysql_database/*|*/logs/*) continue ;;
    esac
    found=1
    dbhost=$(wp_db_host_from_config "$conf")
    redis_path=$(wp_redis_path_from_config "$conf")
    redis_host=$(wp_redis_host_from_config "$conf")
    redis_persistent=0
    if wp_redis_persistent_from_config "$conf"; then
      redis_persistent=1
    fi
    redis_value=${redis_path:-$redis_host}

    opt_report "- WordPress \`${conf}\`"
    if [[ -z $dbhost ]]; then
      opt_report "  - DB_HOST was not found; verify the MariaDB connection manually."
      issues=$((issues + 1))
    elif [[ $dbhost == p:* ]]; then
      # wpdb::parse_db_host() splits on the first colon, so "p:localhost"
      # becomes host "p" and every page is "Error establishing a database
      # connection" (measured: HTTP 500 on WordPress 7.1).  Core has no
      # persistent-connection switch; only a custom wp-content/db.php can
      # open one.
      opt_report "  - **DB_HOST \`${dbhost}\` breaks WordPress**: core parses it as host \`p\`; set \`define('DB_HOST', '${dbhost#p:}');\`"
      issues=$((issues + 1))
    else
      opt_report "  - MariaDB host \`${dbhost}\` (WordPress core opens one connection per request; it has no persistent-connection option)."
    fi
    if [[ -z $redis_value ]]; then
      opt_report "  - No Valkey/Redis cache is configured (optional)."
    elif app_is_socket_path "$redis_value"; then
      if (( redis_persistent )); then
        opt_report "  - Valkey uses \`${redis_value}\` with persistent connections."
      else
        opt_report "  - Valkey uses \`${redis_value}\`; add \`define('WP_REDIS_PERSISTENT', true);\`"
        issues=$((issues + 1))
      fi
    else
      opt_report "  - Valkey/Redis endpoint \`${redis_value}\` is not the local socket; set \`define('WP_REDIS_SCHEME', 'unix');\` with \`define('WP_REDIS_PATH', '${socket_hint}');\` and \`define('WP_REDIS_PERSISTENT', true);\`"
      issues=$((issues + 1))
    fi
  done < <(app_find_wordpress_configs)

  while IFS= read -r conf; do
    [[ -n $conf ]] || continue
    case "$conf" in
      */backup/*|*/mysql_database/*|*/logs/*) continue ;;
    esac
    found=1
    xf_dbhost=$(xf_db_host_from_config "$conf")
    xf_cache_host=$(xf_cache_host_from_config "$conf")
    xf_cache_port=$(xf_cache_port_from_config "$conf")
    opt_report "- XenForo \`${conf}\`"
    if [[ -z $xf_dbhost ]]; then
      opt_report "  - Database host was not found; verify the MariaDB connection manually."
      issues=$((issues + 1))
    elif [[ $xf_dbhost == p:* ]]; then
      opt_report "  - MariaDB host is persistent (\`${xf_dbhost}\`)."
    else
      opt_report "  - MariaDB host \`${xf_dbhost}\` is not persistent; set \`\$config['db']['host'] = 'p:localhost';\`"
      issues=$((issues + 1))
    fi
    if [[ -z $xf_cache_host ]]; then
      opt_report "  - No Valkey/Redis cache backend is configured (optional)."
    elif app_is_socket_path "$xf_cache_host" && [[ ${xf_cache_port:-0} == 0 ]]; then
      opt_report "  - Valkey uses the local Unix socket \`${xf_cache_host}\` (port 0)."
    else
      opt_report "  - Valkey is not using the local socket; set \`\$config['cache']['config']['host'] = '${socket_hint}';\` and \`\$config['cache']['config']['port'] = 0;\`"
      issues=$((issues + 1))
    fi
    if (( XF_JOB_CRON )); then
      opt_report "  - Jobs: the managed crontab runs \`cmd.php xf:run-jobs\` every minute as www-data; set *Options > Performance > Job run trigger* to server-based so member page requests stop running the queue (SETUP_XF_JOB_CRON=0 removes the entry)."
    else
      opt_report "  - Jobs: no managed runner (XF_JOB_CRON=0); the queue runs inside page requests."
    fi
  done < <(app_find_xenforo_configs)

  if (( found == 0 )); then
    opt_report "- No WordPress or XenForo configuration was found under /var/www."
  fi
  APP_CONNECTION_ISSUES=$issues
  return 0
}

