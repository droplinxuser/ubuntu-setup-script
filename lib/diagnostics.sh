# shellcheck shell=bash
# Sourced by setup.sh (not executed directly).
# ---------------------------------------------------------------------------
# Diagnostics: one read-only report for an OpenCode/analysis session
# ---------------------------------------------------------------------------
DIAG_FILE=""
# The unredacted in-progress report (diagnostics.log.XXXXXX in the checkout).
# A global, not a local of run_diagnostics, so on_exit can remove it when a
# Ctrl-C, set -e or die interrupts the run before the redaction and move:
# it holds raw root dumps and its random suffix is not what .gitignore
# would otherwise match.  Empty whenever no such file exists.
DIAG_TMP=""

diag_section() {
  printf '\n\n===== %s =====\n' "$*" >> "$DIAG_FILE"
}

# Run a command (or builtin) and append one titled section.  Every failure is
# recorded in the report instead of aborting the diagnostics run.
diag() {
  local title=$1
  shift
  diag_section "$title"
  "$@" >> "$DIAG_FILE" 2>&1 || true
}

# Same as diag(), for compound commands and pipelines.
diag_sh() {
  local title=$1 cmd=$2
  diag_section "$title"
  bash -c "$cmd" >> "$DIAG_FILE" 2>&1 || true
}

diag_tail_file() {
  local logfile=$1 nlines=${2:-300}
  [[ -f $logfile ]] || return 0
  diag_section "tail ${nlines}: ${logfile}"
  tail -n "$nlines" -- "$logfile" >> "$DIAG_FILE" 2>&1 || true
}

# PHP-FPM state without a FastCGI client (R92, R2.14): setup.sh installs no
# cgi-fcgi, and the probe used to print "not installed" on every host.  The
# socket, its owner and mode, the listening process and the pool's status
# path are reported; a live status page is read through nginx when a vhost
# exposes it, never by speaking FastCGI from here.
diag_php_fpm_status() {
  local pool="/etc/php/${1}/fpm/pool.d/www.conf" status="" sock=/run/php/php-fpm.sock
  if [[ ! -S $sock ]]; then
    printf 'FPM socket %s is missing\n' "$sock"
  else
    printf 'FPM socket: %s\n' "$(stat -c '%n %U:%G %a' -- "$sock" 2>/dev/null || printf '%s' "$sock")"
    ss -lxp 2>/dev/null | grep -F -- "$sock" || true
  fi
  if [[ -r $pool ]]; then
    status=$(awk -F= '/^[[:space:]]*pm\.status_path[[:space:]]*=/{gsub(/[[:space:]]/, "", $2); print $2; exit}' "$pool")
  fi
  if [[ -z $status ]]; then
    printf 'pm.status_path is not configured in %s\n' "$pool"
  else
    printf 'pm.status_path: %s (read it through an nginx location; no FastCGI client is installed)\n' "$status"
  fi
  return 0
}

# The binary of the web server this host runs: the compiled nginx
# (NGINX_BIN, lib/nginx-build.sh), else a distro /usr/sbin/nginx.  Prints
# nothing when neither is there.
diag_web_bin() {
  local b
  for b in "${NGINX_BIN:-/usr/local/lib/setup-nginx/sbin/nginx}" /usr/sbin/nginx; do
    [[ -x $b ]] && { printf '%s' "$b"; return 0; }
  done
  return 1
}

# The configuration root that binary reads.
diag_web_etc() {
  printf '/etc/nginx'
}

# The Valkey client: our build's absolute valkey-cli (VALKEY_CLI_BIN,
# lib/valkey-build.sh), when it is installed.
diag_redis_clis() {
  local c=${VALKEY_CLI_BIN:-/usr/local/lib/setup-valkey/bin/valkey-cli}
  [[ -x $c ]] && printf '%s\n' "$c"
  return 0
}

# Read-only "builds" section (R80): build.info, versions, CPU match, timers
# and the newest build log of every compiled component.  Builds nothing and
# starts nothing.
diag_builds() {
  local tool
  nginx_build_status 2>&1 || true
  tool=${PHP_BUILD_TOOL:-/usr/local/lib/setup-php/php-build.sh}
  if [[ -x $tool ]]; then
    "$tool" status 2>&1 || printf 'PHP build: status unavailable\n'
  else
    printf 'PHP build: none (no %s)\n' "$tool"
  fi
  diag_php_pgo 2>&1 || true
  valkey_build_status 2>&1 || true
  printf -- '--- shared build units\n'
  systemctl list-timers --all --no-pager 'setup-*' 2>/dev/null || true
  systemctl list-units --all --no-legend --no-pager 'setup-build-*' 'setup-*-build*' 2>/dev/null || true
  printf -- '--- PATH links\n'
  ls -l /usr/sbin/nginx /usr/bin/php /usr/local/bin/php /usr/bin/valkey-server /usr/bin/valkey-cli 2>/dev/null || true
  ls -l /usr/local/bin/php[0-9]* /usr/local/sbin/php-fpm[0-9]* 2>/dev/null || true
  return 0
}

# PHP PGO (1.22.48): the kept profile of each version and the end of the
# newest PGO pass log (the status line above has pgo=).
diag_php_pgo() {
  local root=${PHP_BUILD_ROOT:-/usr/local/lib/setup-php} f log
  for f in "$root"/[0-9]*.[0-9]*/pgo.profdata; do
    [[ -f $f ]] || continue
    printf 'PHP PGO profile: %s (%s bytes, %s)\n' "$f" "$(stat -c %s "$f" 2>/dev/null || echo '?')" \
      "$(date -u -r "$f" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo '?')"
  done
  log=$(ls -t "$root"/logs/pgo-*.log 2>/dev/null | head -n 1 || true)
  [[ -n $log && -f $log ]] || return 0
  printf -- '--- newest PHP PGO log: %s (last 20 lines)\n' "$log"
  tail -n 20 "$log" 2>/dev/null || true
}

diag_tail_files() {
  local nlines=$1 f
  shift
  for f in "$@"; do
    diag_tail_file "$f" "$nlines"
  done
}

diag_nginx_log_files() {
  local bin etc
  bin=$(diag_web_bin || true)
  etc=$(diag_web_etc)
  {
    if [[ -n $bin ]]; then
      "$bin" -T 2>/dev/null | awk '
        $1 == "error_log" || $1 == "access_log" {
          path = $2
          sub(/;$/, "", path)
          if (path != "off" && path != "stderr") print path
        }
      ' || true
    fi
    printf '%s\n' /var/www/logs/nginx/error.log /var/www/logs/nginx/access.log
  } | awk -v etc="${etc}/" '{ if ($0 !~ /^\//) $0 = etc $0; print }' | sort -u
}

diag_nginx_certificates() {
  local f bin etc
  bin=$(diag_web_bin || true)
  etc=$(diag_web_etc)
  {
    if [[ -n $bin ]]; then
      "$bin" -T 2>/dev/null | awk '
        $1 == "ssl_certificate" {
          path = $2
          sub(/;$/, "", path)
          print path
        }
      ' || true
    fi
    find "${etc}/ssl" -type f -name 'fullchain.pem' 2>/dev/null || true
  } | awk -v etc="${etc}/" '{ if ($0 !~ /^\//) $0 = etc $0; print }' | sort -u | while IFS= read -r f; do
    [[ -f $f ]] || continue
    printf -- '--- %s\n' "$f"
    if command -v openssl >/dev/null 2>&1; then
      openssl x509 -in "$f" -noout -subject -issuer -dates 2>&1
    else
      printf 'openssl is not installed\n'
    fi
  done
}

diag_php_log_files() {
  local ver=$1 pool="/etc/php/${1}/fpm/pool.d/www.conf" global="/etc/php/${1}/fpm/php-fpm.conf" f
  {
    for f in "$pool" "$global"; do
      [[ -r $f ]] || continue
      awk -F= '
        /^[[:space:]]*(slowlog|error_log|access\.log)[[:space:]]*=/ {
          value = $2
          gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
          sub(/[[:space:]]*;.*/, "", value)
          if (value != "" && value != "off" && value != "stderr") print value
        }
      ' "$f"
    done
    printf '%s\n' \
      /var/www/logs/php/php-fpm.log \
      /var/www/logs/php/php-fpm-slow.log \
      /var/www/logs/php/php-error.log \
      /var/log/php-fpm/www-slow.log \
      "/var/log/php${ver}-fpm.log"
  } | awk -v prefix="/etc/php/${ver}/fpm/" '
    { if ($0 !~ /^\//) $0 = prefix $0; print }
  ' | sort -u
}

# MariaDB is optional.  Detect the server before live probes so a host
# without it reports "not installed" instead of "command not found".
diag_mariadb_installed() {
  command -v mariadbd >/dev/null 2>&1 && return 0
  systemctl cat mariadb.service >/dev/null 2>&1 && return 0
  [[ -x /usr/sbin/mariadbd ]] && return 0
  return 1
}

diag_mariadb_log_files() {
  local logerr="" slow="" datadir=""
  if command -v mariadb >/dev/null 2>&1; then
    logerr=$(mariadb -N -B -e 'SELECT @@log_error' 2>/dev/null || true)
    slow=$(mariadb -N -B -e 'SELECT @@slow_query_log_file' 2>/dev/null || true)
    datadir=$(mariadb -N -B -e 'SELECT @@datadir' 2>/dev/null || true)
  fi
  {
    if [[ -n $logerr ]]; then
      if [[ $logerr == /* ]]; then
        printf '%s\n' "$logerr"
      else
        printf '%s\n' "${datadir%/}/$logerr"
      fi
    fi
    if [[ -n $slow ]]; then
      if [[ $slow == /* ]]; then
        printf '%s\n' "$slow"
      else
        printf '%s\n' "${datadir%/}/$slow"
      fi
    fi
    printf '%s\n' \
      /var/www/logs/mariadb/error.log \
      /var/www/logs/mariadb/slow.log \
      /var/log/mysql/error.log
  } | sort -u
}

# MariaDB collations (report only, read-only SELECTs).  From 11.2 (Ubuntu
# 26.04 ships 11.8) @@character_set_collations maps utf8mb4 to a uca1400
# collation, so a statement that names only CHARSET utf8mb4 (an ALTER ...
# CONVERT TO CHARACTER SET utf8mb4, an add-on installer, SET NAMES utf8mb4)
# gets uca1400 while the app tables keep the general_ci/unicode_ci they were
# created with; comparing the two raises error 1267 "Illegal mix of
# collations".  WARN when an app schema mixes utf8mb4 collations, or when
# that default is uca1400 and app columns use another utf8mb4 collation.
# Binary (_bin) columns are a deliberate per-column choice and not counted.
# Nothing is changed.  diag_mariadb_query is the test seam.
diag_mariadb_query() {
  timeout 10 mariadb -N -B -e "$1" 2>/dev/null
}
# $1=full (diagnostics section) or short (one --optimize Verify line).
diag_mariadb_collations() {
  local mode=${1:-full} ver map srv conn defc="" cols warns="" schema n tot
  if ! diag_mariadb_installed || ! command -v mariadb >/dev/null 2>&1; then
    [[ $mode == short ]] || printf 'MariaDB is not installed; collation check skipped\n'
    return 0
  fi
  if ! ver=$(diag_mariadb_query 'SELECT @@version') || [[ -z $ver ]]; then
    printf 'MariaDB: server not reachable; collation check skipped\n'
    return 0
  fi
  # character_set_collations exists from 11.2 only; empty before.
  map=$(diag_mariadb_query 'SELECT @@character_set_collations' || true)
  srv=$(diag_mariadb_query 'SELECT @@collation_server' || true)
  conn=$(diag_mariadb_query 'SELECT @@collation_connection' || true)
  defc=$(printf '%s\n' "$map" | tr ',' '\n' | sed -n 's/^[[:space:]]*utf8mb4[[:space:]]*=[[:space:]]*//p' | head -n 1)
  # schema <TAB> collation <TAB> columns, app schemas only.
  cols=$(diag_mariadb_query "SELECT table_schema, collation_name, COUNT(*) FROM information_schema.columns WHERE collation_name IS NOT NULL AND table_schema NOT IN ('mysql','information_schema','performance_schema','sys') GROUP BY table_schema, collation_name ORDER BY table_schema, COUNT(*) DESC" || true)
  while IFS=$'\t' read -r schema n; do
    [[ -n $schema ]] || continue
    warns+="${warns:+; }schema ${schema} mixes utf8mb4 collations (${n})"
  done < <(printf '%s\n' "$cols" | awk -F'\t' '
    $2 ~ /^utf8mb4_/ && $2 !~ /_bin$/ { c[$1]++; l[$1] = l[$1] (l[$1] == "" ? "" : ", ") $2 " " $3 }
    END { for (s in c) if (c[s] > 1) printf "%s\t%s\n", s, l[s] }' | sort)
  if [[ $defc == utf8mb4_uca1400* ]]; then
    n=$(printf '%s\n' "$cols" | awk -F'\t' -v d="$defc" '
      $2 ~ /^utf8mb4_/ && $2 !~ /_bin$/ && $2 != d { if (!seen[$2]++) o = o (o == "" ? "" : ", ") $2 }
      END { print o }')
    if [[ -n $n ]]; then
      warns+="${warns:+; }character_set_collations maps utf8mb4 to ${defc} but app columns use ${n}: statements naming only CHARSET utf8mb4 or SET NAMES utf8mb4 risk 'Illegal mix of collations' (error 1267)"
    fi
  fi
  if [[ $mode == short ]]; then
    tot=$(printf '%s\n' "$cols" | awk -F'\t' 'NF == 3 { t[$2] += $3 } END { for (k in t) print k " " t[k] }' | sort | paste -sd, - | sed 's/,/, /g')
    printf '%sMariaDB %s: utf8mb4 default %s, collation_server %s, app column collations %s%s\n' \
      "${warns:+WARN }" "$ver" "${defc:-n/a (before 11.2)}" "${srv:-?}" "${tot:-none}" "${warns:+; ${warns}}"
    return 0
  fi
  printf '@@version: %s\n' "$ver"
  printf '@@character_set_collations: %s\n' "${map:-(empty or not supported before 11.2)}"
  printf '@@collation_server: %s\n' "${srv:-?}"
  printf '@@collation_connection: %s\n' "${conn:-?}"
  printf -- '--- columns per collation (schema, collation, columns)\n'
  if [[ -n $cols ]]; then printf '%s\n' "$cols"; else printf '(no app schema columns with a collation)\n'; fi
  if [[ -n $warns ]]; then
    printf 'WARN %s\n' "${warns//; /$'\n'WARN }"
  else
    printf 'collations: ok\n'
  fi
  return 0
}

diag_redis_log_files() {
  local cli value sock
  local -a socks=()
  mapfile -t socks < <(diag_valkey_sockets)
  {
    while IFS= read -r cli; do
      [[ -n $cli ]] || continue
      # TCP and every local socket (Valkey is socket-only by default).
      for sock in "" "${socks[@]}"; do
        value=$(timeout 5 "$cli" ${sock:+-s "$sock"} CONFIG GET logfile 2>/dev/null | tail -n1 || true)
        if [[ -n $value ]]; then
          printf '%s\n' "$value"
        fi
      done
    done < <(diag_redis_clis)
    printf '%s\n' /var/www/logs/valkey/valkey.log
  } | sort -u
}

diag_es_log_files() {
  find /var/log/elasticsearch /var/www/logs/elasticsearch \
    -maxdepth 1 -type f \( -name '*.log' -o -name '*.json' \) 2>/dev/null | sort -u || true
}

# Arguments: the client command (CLI [-s SOCKET]) from diag_redis_cli.
diag_redis_config() {
  local key
  command -v "$1" >/dev/null 2>&1 || return 0
  if ! "$@" ping >/dev/null 2>&1; then
    printf '%s is not responding\n' "$*"
    return 0
  fi
  for key in save appendonly unixsocket unixsocketperm bind protected-mode maxmemory maxmemory-policy logfile dir; do
    printf -- '--- %s\n' "$key"
    "$@" CONFIG GET "$key" 2>/dev/null || true
  done
}

# The installed Valkey service unit, if any: the unit file is the
# authoritative "installed" signal for the diagnostics.
diag_redis_unit() {
  systemctl cat valkey-server.service >/dev/null 2>&1 || return 1
  printf 'valkey-server.service'
}

# The server binary, for a build installed without its unit file.
diag_redis_server_bin() {
  local bin=${VALKEY_SERVER_BIN:-/usr/local/lib/setup-valkey/bin/valkey-server}
  [[ -x $bin ]] || return 1
  printf '%s' "$bin"
}

# Return a client that can actually reach the running cache.  This avoids
# printing a connection-refused error for every Valkey section when the
# service is installed but stopped or protected by authentication.  Prints the
# command one word per line: the client, then "-s" and the socket when the
# server answers on a local unix socket (diag_valkey_sockets; Valkey is
# socket-only by default, port 0), else the bare client (TCP default).
diag_redis_cli() {
  local cli sock
  while IFS= read -r cli; do
    [[ -n $cli ]] || continue
    while IFS= read -r sock; do
      [[ -n $sock ]] || continue
      if timeout 5 "$cli" -s "$sock" ping >/dev/null 2>&1; then
        printf '%s\n-s\n%s\n' "$cli" "$sock"
        return 0
      fi
    done < <(diag_valkey_sockets)
    timeout 5 "$cli" ping >/dev/null 2>&1 && { printf '%s\n' "$cli"; return 0; }
  done < <(diag_redis_clis)
  return 1
}

# Elasticsearch is optional.  Detect the package/unit before probing HTTP so a
# host without it reports "not installed" instead of five curl failures.
diag_elasticsearch_installed() {
  systemctl cat elasticsearch.service >/dev/null 2>&1 && return 0
  command -v elasticsearch >/dev/null 2>&1 && return 0
  [[ -x /usr/share/elasticsearch/bin/elasticsearch ]] && return 0
  return 1
}

# `_cluster/allocation/explain` returns HTTP 400 when every shard is already
# assigned.  Treat that as healthy instead of reporting a diagnostic error.
diag_elasticsearch_allocation() {  local es_url=$1 health status unassigned
  health=$(curl -fsS --max-time 5 "${es_url}/_cluster/health" 2>/dev/null) || {
    printf 'Could not query %s/_cluster/health\n' "$es_url"
    return 0
  }
  status=$(printf '%s' "$health" | sed -n 's/.*"status"[[:space:]]*:[[:space:]]*"\([a-z]*\)".*/\1/p' | head -n1)
  unassigned=$(printf '%s' "$health" | sed -n 's/.*"unassigned_shards"[[:space:]]*:[[:space:]]*\([0-9]*\).*/\1/p' | head -n1)
  if [[ ${unassigned:-0} =~ ^[0-9]+$ ]] && (( unassigned == 0 )); then
    printf 'Cluster status: %s\n' "${status:-unknown}"
    printf 'No unassigned shards; allocation explain is not needed.\n'
    return 0
  fi
  curl -sS --max-time 5 -w '\nHTTP %{http_code}\n' \
    "${es_url}/_cluster/allocation/explain?pretty" | head -n 200
}

diag_nginx_include_status() {
  local included f bin etc
  bin=$(diag_web_bin || true)
  etc=$(diag_web_etc)
  if [[ -z $bin ]]; then
    printf 'nginx is not installed\n'
    return 0
  fi
  included=$("$bin" -T 2>/dev/null \
    | sed -n "s|^# configuration file ${etc}/http\\.d/\\(.*\\):\$|\\1|p" | sort -u)
  find "${etc}/http.d" -maxdepth 1 -type f -printf '%f\n' 2>/dev/null | sort | while IFS= read -r f; do
    if printf '%s\n' "$included" | grep -qxF -- "$f"; then
      printf 'ACTIVE   %s\n' "$f"
    else
      printf 'INACTIVE %s\n' "$f"
    fi
  done || true
}

# ---------------------------------------------------------------------------
# Read-only verification (1.22.5): what the tuned host actually runs.  Used by
# --diagnostics (full detail) and by the --optimize "Verify" and
# "Certificates" report blocks (one line each).  Nothing here changes state:
# files are read, binaries print versions, Valkey answers INFO/CONFIG GET.
# DIAG_PROC / DIAG_SYS are test hooks for /proc and /sys.
# ---------------------------------------------------------------------------

# The CLI that matches the php-fpm of series X.Y (our build first).
diag_php_cli_for() {
  local ver=$1 cli
  cli=$(php_cli_bin "$ver")
  [[ -x $cli ]] || cli=/usr/bin/php${ver}
  [[ -x $cli ]] || return 1
  printf '%s' "$cli"
}

# The OPcache/JIT configuration php-fpm X.Y runs with: that series' CLI
# reads the FPM php.ini and conf.d scan directory (the [PATH=] sections are
# FPM-only and do not apply).  Two read-only runs:
#   1. the JIT probe: opcache.enable_cli=1 with the FPM's JIT mode, so the
#      CLI starts OPcache and the JIT the way FPM does.  It uses a small
#      odd-sized segment (9 MB + 8 MB JIT, no huge code pages) so it never
#      takes huge pages from the pool vm.nr_hugepages reserved for php-fpm.
#      The interned-strings buffer (16-64 MB in the managed ini) and the
#      script table are shrunk too, or OPcache cannot fit them in 9 MB, the
#      CLI dies with "Insufficient shared memory" and the JIT reads unknown;
#      whether the JIT switches on does not depend on these sizes;
#   2. the settings: opcache.enable_cli=0 (no segment at all), ini_get of
#      the values the FPM ini files set.
# $2=short prints one line.  The CLI only runs while phpX.Y-fpm is active:
# the unit's CPU gate keeps it stopped when the build does not match this
# CPU, and a stale binary must not be started here.
DIAG_PHP_OPCACHE_CODE='
$mode = $argc > 1 ? $argv[1] : "full";
$loaded = extension_loaded("Zend OPcache");
if ($mode === "jit") {
  $s = function_exists("opcache_get_status") ? opcache_get_status(false) : false;
  echo (is_array($s) && !empty($s["jit"]["on"])) ? "on" : "off";
  exit(0);
}
$jit = $argc > 2 ? $argv[2] : "unknown";
if ($mode === "short") {
  printf("PHP %s, OPcache %s, JIT %s (%s, buffer %s), validate_timestamps=%s\n", PHP_VERSION,
    $loaded ? "loaded" : "not loaded", $jit, ini_get("opcache.jit"),
    ini_get("opcache.jit_buffer_size"), ini_get("opcache.validate_timestamps"));
  exit(0);
}
printf("PHP %s\n", PHP_VERSION);
if (!$loaded) { echo "OPcache is not loaded\n"; exit(0); }
foreach (["opcache.enable", "opcache.memory_consumption", "opcache.interned_strings_buffer",
  "opcache.max_accelerated_files", "opcache.validate_timestamps", "opcache.revalidate_freq",
  "opcache.enable_file_override", "opcache.huge_code_pages",
  "opcache.jit", "opcache.jit_buffer_size", "opcache.jit_hot_loop", "opcache.jit_hot_func",
  "opcache.jit_hot_return", "opcache.jit_hot_side_exit"] as $k) {
  $v = ini_get($k);
  printf("%s = %s\n", $k, $v === false ? "(unknown)" : $v);
}
printf("JIT: %s\n", $jit);
'
diag_php_effective_opcache() {
  local ver=$1 mode=${2:-full} cli jit etc="${DIAG_PHP_ETC:-/etc/php}/${1}/fpm"
  if ! systemctl is-active --quiet "php${ver}-fpm" 2>/dev/null; then
    printf 'PHP %s: php%s-fpm is not running; effective OPcache/JIT not read\n' "$ver" "$ver"
    return 0
  fi
  if ! cli=$(diag_php_cli_for "$ver"); then
    printf 'PHP %s: no CLI binary for this series; effective OPcache/JIT not read\n' "$ver"
    return 0
  fi
  [[ $mode == short ]] || printf 'CLI %s with %s/php.ini and %s/conf.d\n' "$cli" "$etc" "$etc"
  jit=$(PHP_INI_SCAN_DIR="${etc}/conf.d" timeout 20 "$cli" -c "${etc}/php.ini" \
        -d opcache.enable_cli=1 -d opcache.memory_consumption=9 -d opcache.interned_strings_buffer=1 \
        -d opcache.max_accelerated_files=1000 -d opcache.jit_buffer_size=8M \
        -d opcache.huge_code_pages=0 -d display_errors=0 \
        -r "$DIAG_PHP_OPCACHE_CODE" -- jit 2>/dev/null) || jit=""
  [[ $jit == on || $jit == off ]] || jit=unknown
  PHP_INI_SCAN_DIR="${etc}/conf.d" timeout 20 "$cli" -c "${etc}/php.ini" -d opcache.enable_cli=0 \
    -d display_errors=stderr -r "$DIAG_PHP_OPCACHE_CODE" -- "$mode" "$jit" 2>&1 \
    || printf 'PHP %s: the CLI could not report its OPcache configuration\n' "$ver"
  return 0
}

# Local Valkey/Redis unix sockets, configured one first: the unixsocket of
# /etc/valkey/valkey.conf (an operator's custom path is kept by
# valkey_apply_config) and /etc/redis/redis.conf, then any socket under
# /run/valkey or /run/redis.  Valkey listens on the socket only by default
# (port 0), so nothing here assumes TCP 6379.
diag_valkey_sockets() {
  local s conf etc=${DIAG_ETC:-/etc} run=${DIAG_RUN:-/run}
  {
    for conf in "$etc"/valkey/valkey.conf "$etc"/redis/redis.conf; do
      [[ -r $conf ]] || continue
      s=$(awk '$1 == "unixsocket" { print $2; exit }' "$conf" 2>/dev/null || true)
      if [[ -n $s && -S $s ]]; then printf '%s\n' "$s"; fi
    done
    for s in "$run"/valkey/*.sock "$run"/redis/*.sock; do
      if [[ -S $s ]]; then printf '%s\n' "$s"; fi
    done
  } | awk '!seen[$0]++'
  return 0
}

# INFO sections of every local instance (read-only commands only).
diag_valkey_instances() {
  local cli sock section any=0
  cli=$(diag_redis_clis | head -n 1 || true)
  if [[ -z $cli ]]; then
    printf 'no valkey-cli/redis-cli on this host\n'
    return 0
  fi
  while IFS= read -r sock; do
    [[ -n $sock ]] || continue
    any=1
    printf -- '--- %s\n' "$sock"
    for section in server memory persistence clients threads keyspace; do
      printf -- '-- INFO %s\n' "$section"
      timeout 5 "$cli" -s "$sock" INFO "$section" 2>&1 | tr -d '\r' || true
    done
  done < <(diag_valkey_sockets)
  (( any )) || printf 'no local Valkey/Redis unix socket (configured unixsocket, /run/valkey, /run/redis)\n'
  return 0
}

# One line per instance: version, io-threads, maxmemory and its policy, the
# RDB save schedule ("off" when save is empty) and the TCP port (0 =
# socket-only).
verify_valkey_lines() {
  local cli sock ver thr mem pol port label save
  cli=$(diag_redis_clis | head -n 1 || true)
  [[ -n $cli ]] || return 0
  while IFS= read -r sock; do
    [[ -n $sock ]] || continue
    label=Valkey
    [[ $sock == */redis/* ]] && label=Redis
    ver=$(timeout 5 "$cli" -s "$sock" INFO server 2>/dev/null | tr -d '\r' \
          | awk -F: '$1 == "valkey_version" { v = $2 } $1 == "redis_version" && v == "" { v = $2 } END { print v }' || true)
    if [[ -z $ver ]]; then
      printf '%s (%s): not answering\n' "$label" "$sock"
      continue
    fi
    thr=$(timeout 5 "$cli" -s "$sock" CONFIG GET io-threads 2>/dev/null | tr -d '\r' | sed -n 2p || true)
    mem=$(timeout 5 "$cli" -s "$sock" CONFIG GET maxmemory 2>/dev/null | tr -d '\r' | sed -n 2p || true)
    pol=$(timeout 5 "$cli" -s "$sock" CONFIG GET maxmemory-policy 2>/dev/null | tr -d '\r' | sed -n 2p || true)
    port=$(timeout 5 "$cli" -s "$sock" CONFIG GET port 2>/dev/null | tr -d '\r' | sed -n 2p || true)
    save=$(timeout 5 "$cli" -s "$sock" CONFIG GET save 2>/dev/null | tr -d '\r' | sed -n 2p || true)
    if [[ $mem =~ ^[0-9]+$ ]] && (( mem > 0 )); then mem="$(( mem / 1048576 ))MB"; fi
    if [[ $port == 0 ]]; then port="0 (socket-only)"; fi
    # CONFIG GET save answers an empty value when RDB snapshots are off.
    if [[ -z ${save// /} ]]; then save=off; fi
    printf '%s %s (%s): io-threads %s, maxmemory %s, policy %s, RDB save %s, TCP port %s\n' \
      "$label" "$ver" "$sock" "${thr:-?}" "${mem:-?}" "${pol:-?}" "$save" "${port:-?}"
  done < <(diag_valkey_sockets)
  return 0
}

# CPU frequency driver, governor, EPP and boost switches.
diag_cpufreq() {
  local sys=${DIAG_SYS:-/sys}/devices/system/cpu f
  for f in cpu0/cpufreq/scaling_driver cpu0/cpufreq/scaling_governor \
           cpu0/cpufreq/energy_performance_preference cpu0/cpufreq/scaling_min_freq \
           cpu0/cpufreq/scaling_max_freq cpu0/cpufreq/cpuinfo_max_freq \
           amd_pstate/status cpufreq/boost intel_pstate/status intel_pstate/no_turbo; do
    if [[ -r $sys/$f ]]; then
      printf '%s: %s\n' "$f" "$(head -n 1 -- "$sys/$f" 2>/dev/null)"
    else
      printf '%s: (absent)\n' "$f"
    fi
  done
  return 0
}

# Queue counts of every NIC and its per-queue IRQ lines (total interrupts
# and the CPUs each IRQ may run on), plus irqbalance.
diag_nic_queues() {
  local net=${DIAG_SYS:-/sys}/class/net proc=${DIAG_PROC:-/proc} dev path rx tx msi f
  for path in "$net"/*; do
    dev=${path##*/}
    [[ $dev == lo || ! -d $path/queues ]] && continue
    rx=$(find "$path/queues" -maxdepth 1 -name 'rx-*' 2>/dev/null | wc -l | tr -d ' ')
    tx=$(find "$path/queues" -maxdepth 1 -name 'tx-*' 2>/dev/null | wc -l | tr -d ' ')
    printf -- '--- %s: %s rx / %s tx queues\n' "$dev" "$rx" "$tx"
    [[ -r $proc/interrupts ]] || continue
    # IRQ lines named after the device (eth0-TxRx-0), or the MSI vectors of
    # its PCI function (virtio names its vectors virtioN-input.M instead).
    msi=""
    for f in "$path"/device/msi_irqs/* "$path"/device/../msi_irqs/*; do
      [[ -e $f ]] && msi+="${f##*/} "
    done
    awk -v dev="$dev" -v proc="$proc" -v msi=" $msi" '
      NR > 1 { irq = $1; sub(/:$/, "", irq) }
      NR > 1 && ($NF == dev || index($NF, dev "-") == 1 || index(msi, " " irq " ")) {
        irq = $1; sub(/:$/, "", irq); total = 0
        for (i = 2; i <= NF && $i ~ /^[0-9]+$/; i++) total += $i
        name = $NF
        aff = ""
        f = proc "/irq/" irq "/smp_affinity_list"
        if ((getline aff < f) <= 0) aff = "?"
        close(f)
        printf "IRQ %s %s: %s interrupts, CPUs %s\n", irq, name, total, aff
      }' "$proc/interrupts" 2>/dev/null || true
  done
  printf 'irqbalance: %s\n' "$(systemctl is-active irqbalance 2>/dev/null || true)"
  return 0
}

# Each managed service's effective file-descriptor limit (systemd
# LimitNOFILE, what the unit actually starts with) next to the limit the
# service itself is configured to use inside it: nginx worker_rlimit_nofile,
# PHP-FPM rlimit_files, Valkey maxclients (each client is one descriptor),
# MariaDB open_files_limit and Elasticsearch max_file_descriptors.  An
# internal limit above the unit's LimitNOFILE is clamped by the kernel, so
# the line says so.  Read-only: systemctl show, config files, CONFIG GET,
# SELECT @@ and a loopback _nodes/stats (skipped when not reachable).
# DIAG_ETC is the test hook for /etc.
diag_nofile_line() { # UNIT INTERNAL_LABEL INTERNAL_VALUE
  local unit=$1 label=$2 internal=$3 lim note=""
  lim=$(systemctl show -p LimitNOFILE --value "$unit" 2>/dev/null || true)
  [[ -n $lim ]] || lim="?"
  if [[ $lim =~ ^[0-9]+$ && $internal =~ ^[0-9]+$ ]] && (( internal > lim )); then
    note="; WARN ${label} is above LimitNOFILE, the kernel caps it at ${lim}"
  fi
  printf '%s: LimitNOFILE=%s, %s=%s%s\n' "$unit" "$lim" "$label" "${internal:-?}" "$note"
  return 0
}
diag_nofile_limits() {
  local etc=${DIAG_ETC:-/etc} web_etc ver pool v cli es_url conf
  local -a rc=()
  web_etc=$(diag_web_etc)
  [[ -n ${DIAG_ETC:-} ]] && web_etc="${DIAG_ETC}/nginx"
  if [[ -r $web_etc/nginx.conf ]]; then
    v=$(awk '{ sub(/#.*/, "") } $1 == "worker_rlimit_nofile" { sub(/;.*/, "", $2); print $2; exit }' "$web_etc/nginx.conf" 2>/dev/null || true)
    diag_nofile_line nginx.service worker_rlimit_nofile "${v:-unset}"
  fi
  for pool in "$etc"/php/*/fpm/pool.d; do
    [[ -d $pool ]] || continue
    ver=${pool%/fpm/pool.d}; ver=${ver##*/}
    [[ $ver =~ ^[0-9]+\.[0-9]+$ ]] || continue
    v=$(cat "$pool"/*.conf 2>/dev/null | awk -F= '{ k = $1; gsub(/[[:space:]]/, "", k) }
          k == "rlimit_files" { x = $2; gsub(/[[:space:];]/, "", x); m = (x + 0 > m + 0) ? x : m }
          END { print m }' || true)
    diag_nofile_line "php${ver}-fpm.service" rlimit_files "${v:-unset}"
  done
  if systemctl cat valkey-server.service >/dev/null 2>&1; then
    mapfile -t rc < <(diag_redis_cli || true)
    v=""
    if (( ${#rc[@]} > 0 )); then
      v=$(timeout 5 "${rc[@]}" CONFIG GET maxclients 2>/dev/null | tr -d '\r' | sed -n 2p || true)
    fi
    if [[ -z $v && -r $etc/valkey/valkey.conf ]]; then
      v=$(awk '$1 == "maxclients" { print $2; exit }' "$etc/valkey/valkey.conf" 2>/dev/null || true)
    fi
    diag_nofile_line valkey-server.service maxclients "${v:-unset}"
  fi
  if diag_mariadb_installed; then
    v=$(timeout 5 mariadb -N -B -e 'SELECT @@open_files_limit' 2>/dev/null || true)
    diag_nofile_line mariadb.service open_files_limit "${v:-unknown (server not reachable)}"
  fi
  if diag_elasticsearch_installed; then
    v=""
    es_url=$(elasticsearch_http_url 2>/dev/null || true)
    # Loopback only: never query a remote node from here.
    if [[ $es_url =~ ^https?://(127\.0\.0\.1|localhost|\[::1\])(:[0-9]+)?$ ]]; then
      v=$(curl -fsS --max-time 5 "${es_url}/_nodes/_local/stats/process?filter_path=**.max_file_descriptors" 2>/dev/null \
          | sed -n 's/.*"max_file_descriptors"[[:space:]]*:[[:space:]]*\([0-9]*\).*/\1/p' | head -n 1 || true)
    fi
    if [[ -n $v ]]; then
      diag_nofile_line elasticsearch.service max_file_descriptors "$v"
    else
      printf 'elasticsearch.service: LimitNOFILE=%s, max_file_descriptors not read (no loopback HTTP answer); skipped\n' \
        "$(systemctl show -p LimitNOFILE --value elasticsearch.service 2>/dev/null || printf '?')"
    fi
  fi
  return 0
}

# Centrifugo (1.22.48), read-only: the build, the unit, its binds (loopback
# only), checkconfig, origins and namespaces (never the keys), the sockets
# it serves (the API's info method, key on curl's stdin), the systemd
# sandbox score, the process's nofile, a handshake through nginx (real
# Origin 101, foreign 403) and the limits nginx sets for its sockets.
diag_centrifugo() {
  local pid host good evil f n state
  if ! centrifugo_unit_is_ours; then
    if [[ -f $CENTRIFUGO_UNIT_FILE ]]; then
      printf '%s exists but is not setup.sh'"'"'s (no marker line); not inspected\n' "$CENTRIFUGO_UNIT_FILE"
    else
      printf 'Centrifugo is not installed by setup.sh (no %s).\n' "$CENTRIFUGO_UNIT_FILE"
    fi
    return 0
  fi
  centrifugo_build_status
  state=$(systemctl is-active "$CENTRIFUGO_UNIT" 2>/dev/null || true)
  printf 'unit: %s.service, %s, %s; recorded choices: domain=%s prefix=%s conns=%s xf=%s nginx=%s version=%s\n' \
    "$CENTRIFUGO_UNIT" "$(systemctl is-enabled "$CENTRIFUGO_UNIT" 2>/dev/null || true)" "${state:-unknown}" \
    "${CENTRIFUGO_DOMAINS:-auto}" "${CENTRIFUGO_PREFIXES:-xf}" "${CENTRIFUGO_CONNS:-auto}" \
    "${CENTRIFUGO_XF:-auto}" "${CENTRIFUGO_NGINX:-auto}" "${CENTRIFUGO_VERSION:-pin}"
  pid=$(systemctl show -p MainPID --value "$CENTRIFUGO_UNIT" 2>/dev/null || true)
  if [[ $pid =~ ^[1-9][0-9]*$ ]]; then
    printf 'binds (expected 127.0.0.1:%s and 127.0.0.1:%s only): %s\n' "$CENTRIFUGO_ACTIVE_WS" "$CENTRIFUGO_ACTIVE_API" \
      "$(ss -Hltnp 2>/dev/null | awk -v p="pid=${pid}," 'index($0, p) { print $4 }' | sort -u | paste -sd' ' - || true)"
    printf 'process nofile: %s\n' "$(awk '/^Max open files/ { print $4 " soft / " $5 " hard" }' "/proc/${pid}/limits" 2>/dev/null || printf '?')"
    printf 'process RSS: %s kB\n' "$(awk '/^VmRSS:/ { print $2 }' "/proc/${pid}/status" 2>/dev/null || printf '?')"
  fi
  if [[ -x $CENTRIFUGO_BIN && -f $CENTRIFUGO_CONFIG ]]; then
    printf 'checkconfig --strict: %s\n' "$(timeout 10 "$CENTRIFUGO_BIN" checkconfig --strict -c "$CENTRIFUGO_CONFIG" 2>&1 | tail -n 3 | tr '\n' ' ' || true)"
    # Names only: the keys never reach the report.
    perl -MJSON::PP -e 'local $/; open my $f, "<", $ARGV[0] or exit 1; my $d = eval { JSON::PP->new->decode(<$f>) } or exit 1;
      my $c = $d->{client} // {};
      print "origins: ", join(" ", @{ $c->{allowed_origins} // [] }) || "(none)", "\n";
      print "namespaces: ", join(" ", map { $_->{name} } @{ ($d->{channel} // {})->{namespaces} // [] }) || "(none)", "\n";
      print "connection_limit: ", ($c->{connection_limit} // "unset"), "\n";
      print "previous token secret: ", (exists $c->{token}{hmac_previous_secret_key} ? "set, valid until " . scalar(gmtime($c->{token}{hmac_previous_secret_key_valid_until} // 0)) . " UTC" : "none"), "\n";' \
      "$CENTRIFUGO_CONFIG" 2>/dev/null || printf '%s: not parseable\n' "$CENTRIFUGO_CONFIG"
    printf 'config.json: %s; secrets.env: %s\n' "$(stat -c '%U:%G %a' "$CENTRIFUGO_CONFIG" 2>/dev/null || printf '?')" \
      "$(stat -c '%U:%G %a' "$CENTRIFUGO_SECRETS" 2>/dev/null || printf 'missing')"
  fi
  if [[ $state == active ]]; then
    printf 'health: %s\n' "$(centrifugo_healthy && printf 'answering %s' "$CENTRIFUGO_HEALTH_URL" || printf 'NO ANSWER from %s' "$CENTRIFUGO_HEALTH_URL")"
    n=""
    centrifugo_secrets_read >/dev/null 2>&1 && n=$(centrifugo_connections)
    # shellcheck disable=SC2034 # the keys leave this shell's memory
    CF_HMAC_SECRET="" CF_API_KEY="" CF_HMAC_PREVIOUS="" CF_HMAC_PREVIOUS_UNTIL=""
    printf 'connected sockets (api info): %s\n' "${n:-unknown}"
  fi
  printf 'systemd sandbox: %s\n' "$(systemd-analyze security --no-pager "${CENTRIFUGO_UNIT}.service" 2>/dev/null | tail -n 1 || printf 'unavailable')"
  CENTRIFUGO_WIRED=0
  for f in "${CENTRIFUGO_NGINX_ETC}"/conf.d/*.conf; do
    [[ -f $f ]] || continue
    n=$(grep -cE '^[[:space:]]*# BEGIN setup\.sh centrifugo[[:space:]]*$' "$f" || true)
    (( n > 0 )) && printf 'wired: %s (%s server block(s))\n' "$f" "$n"
    CENTRIFUGO_WIRED=$(( CENTRIFUGO_WIRED + n ))
  done
  host=$(perl -MJSON::PP -e 'local $/; open my $f, "<", $ARGV[0] or exit 1; my $d = eval { JSON::PP->new->decode(<$f>) } or exit 1;
    my $o = (($d->{client} // {})->{allowed_origins} // [])->[0] // ""; $o =~ s{^https://}{}; print $o' "$CENTRIFUGO_CONFIG" 2>/dev/null || true)
  if [[ $state == active && $CENTRIFUGO_WIRED -gt 0 && $host =~ ^[a-z0-9.-]+$ ]]; then
    good=$(centrifugo_ws_status "$host" "https://${host}")
    evil=$(centrifugo_ws_status "$host" "https://evil.example")
    printf 'handshake through nginx on %s: real Origin %s (expect 101), foreign Origin %s (expect 403)%s\n' \
      "$host" "${good:-no answer}" "${evil:-no answer}" "$( [[ $evil == 101 ]] && printf '; WARN the origin check is not in effect')"
  fi
  printf 'nginx: %s\n' "$(awk '{ sub(/#.*/, "") } $1 ~ /^worker_(processes|connections|rlimit_nofile)$/ { sub(/;.*/, "", $2); printf "%s=%s ", $1, $2 }' "${CENTRIFUGO_NGINX_ETC}/nginx.conf" 2>/dev/null || true)"
  n=0
  while IFS= read -r f; do
    [[ -f $f && $f == *error* ]] || continue
    n=$(( n + $(tail -n 20000 -- "$f" 2>/dev/null | grep -c 'Cannot assign requested address' || true) ))
  done < <(diag_nginx_log_files)
  printf 'nginx "(99: Cannot assign requested address)" in the recent error log: %s%s\n' "$n" \
    "$( (( n > 0 )) && printf ' (ephemeral ports to 127.0.0.1:8000 exhausted: about 64k sockets per node is the ceiling of net.ipv4.ip_local_port_range)')"
  printf 'hint: a proxy host in front of this origin needs the same /connection/websocket pass-through, and a Cloudflare zone needs WebSockets on\n'
  return 0
}

# nginx version and the TLS library line from `nginx -V`.
verify_nginx_line() {
  local bin out ver tls
  bin=$(diag_web_bin || true)
  [[ -n $bin ]] || return 0
  out=$("$bin" -V 2>&1 || true)
  ver=$(printf '%s\n' "$out" | sed -n 's/^nginx version: //p' | head -n 1)
  tls=$(printf '%s\n' "$out" | grep -m1 -E '^(built with|running with) ' || true)
  printf 'nginx: %s; %s\n' "${ver:-unknown}" "${tls:-no TLS library line}"
  return 0
}

# The short "Verify" block of the --optimize report, one line per item.
verify_summary_lines() {
  local ver="" cpus irq
  verify_nginx_line
  ver=$(php_active_version 2>/dev/null || true)
  if [[ -z $ver ]]; then
    ver=$(php_fpm_versions 2>/dev/null | tail -n 1 || true)
  fi
  if [[ -n $ver ]]; then
    diag_php_effective_opcache "$ver" short
  fi
  verify_valkey_lines
  diag_mariadb_installed 2>/dev/null && diag_mariadb_collations short
  # Only a multi-queue NIC whose queue interrupts all sit on one CPU is
  # reported.  irqbalance itself is not recommended: on a host whose queues
  # already spread one per CPU it only reshuffled them, and p99 got worse
  # (1.22.66, Xeon E-2236: cached guest home 0.90 -> 1.56 ms, member tiers
  # 9-10 %).
  if ! host_is_vps 2>/dev/null; then
    cpus=$(effective_cpus 2>/dev/null || nproc 2>/dev/null || echo 1)
    irq=$(systemctl is-active irqbalance 2>/dev/null || true)
    if [[ $cpus =~ ^[0-9]+$ ]] && (( cpus >= 4 )) && [[ $irq != active ]]; then
      diag_nic_queues 2>/dev/null | nic_irq_one_cpu_lines
    fi
  fi
  return 0
}

# Reads diag_nic_queues output; prints a note for each NIC with at least two
# queue IRQs that are all pinned to the same single CPU.
nic_irq_one_cpu_lines() {
  awk '
    function flush() {
      if (dev != "" && n >= 2 && same && one ~ /^[0-9]+$/)
        printf "%s: all %d queue interrupts are pinned to CPU %s (see --diagnostics \"NIC queues and IRQs\"); spreading them, one per CPU, is worth testing; report only, nothing was changed\n", dev, n, one
    }
    /^--- / { flush(); dev = $2; sub(/:$/, "", dev); n = 0; same = 1; one = ""; next }
    /^IRQ / {
      cpu = $NF; n++
      if (n == 1) one = cpu
      else if (cpu != one) same = 0
    }
    END { flush() }'
}

# Certificate expiry of every enabled vhost (report only).  For each
# ssl_certificate in ETC/conf.d/*.conf: notAfter and days left.  WARN when
# it ends within 21 days, or is self-signed, on a vhost not proven behind
# Cloudflare (Cloudflare "Full" accepts both at the origin).  Proven means
# cloudflare_tls_migrate left its probe location in the file (Cloudflare
# reached the origin through it), or every server_name resolves into the
# Cloudflare ranges of ETC/http.d/cloudflare.conf (cf_tls_name_behind_cloudflare,
# DNS only).  The Cloudflare check runs only for a certificate that would
# otherwise warn.
CERT_EXPIRY_WARN_DAYS=21
cert_vhost_names() { # FILE -> server_name tokens, one per line
  awk '{ sub(/#.*/, "") } { for (i = 1; i <= NF; i++) {
          if ($i == "server_name") { on = 1; continue }
          if (on) { t = $i; e = sub(/;.*$/, "", t); if (t != "") print t; if (e) on = 0 } } }' "$1" | sort -u
}
cert_vhost_cf_proof() { # FILE ETC -> "probe" | "dns" | nothing
  local file=$1 etc=$2 name any=0
  if grep -qF '# setup-cf-tls probe' "$file" 2>/dev/null; then printf 'probe'; return 0; fi
  while IFS= read -r name; do
    case $name in _|localhost|'""'|'') continue ;; esac
    [[ ${name,,} =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ && ! $name =~ ^[0-9.]+$ ]] || return 0
    cf_tls_name_behind_cloudflare "$name" "$etc/http.d/cloudflare.conf" || return 0
    any=1
  done < <(cert_vhost_names "$file")
  (( any )) && printf 'dns'
  return 0
}
cert_expiry_lines() {
  local etc=${1:-$(diag_web_etc)} f crt end days subj iss selfsigned now endts proof names warn
  if ! command -v openssl >/dev/null 2>&1; then
    printf 'openssl is not installed; certificate expiry not checked\n'
    return 0
  fi
  now=$(date +%s)
  local any=0
  for f in "$etc"/conf.d/*.conf; do
    [[ -f $f ]] || continue
    names=$(cert_vhost_names "$f" | grep -vxE '_|localhost|""' | tr '\n' ' ' | sed 's/ $//' || true)
    while IFS= read -r crt; do
      [[ -n $crt ]] || continue
      any=1
      if [[ $crt == *'$'* ]]; then
        printf '%s: %s is a variable path; not checked\n' "${f##*/}" "$crt"
        continue
      fi
      [[ $crt == /* ]] || crt="$etc/$crt"
      if [[ ! -r $crt ]]; then
        printf 'WARN %s: certificate %s is missing or unreadable\n' "${f##*/}" "$crt"
        continue
      fi
      end=$(openssl x509 -in "$crt" -noout -enddate 2>/dev/null | sed -n 's/^notAfter=//p')
      subj=$(openssl x509 -in "$crt" -noout -subject -nameopt RFC2253 2>/dev/null | sed 's/^subject=//')
      iss=$(openssl x509 -in "$crt" -noout -issuer -nameopt RFC2253 2>/dev/null | sed 's/^issuer=//')
      if [[ -z $end ]]; then
        printf 'WARN %s: %s is not a readable X.509 certificate\n' "${f##*/}" "$crt"
        continue
      fi
      selfsigned=0
      [[ -n $subj && $subj == "$iss" ]] && selfsigned=1
      # openssl decides expiry (-checkend); date only computes the day count
      # shown.  OpenSSL 3 prints an ISO 8601 date every date(1) parses (the
      # default "Nov 26 12:00:00 2026 GMT" form is the fallback).
      days="?"
      endts=$(openssl x509 -in "$crt" -noout -enddate -dateopt iso_8601 2>/dev/null | sed -n 's/^notAfter=//p')
      endts=$(date -d "${endts:-$end}" +%s 2>/dev/null || true)
      [[ $endts =~ ^[0-9]+$ ]] || endts=$(date -d "$end" +%s 2>/dev/null || true)
      [[ $endts =~ ^[0-9]+$ ]] && days=$(( (endts - now) / 86400 ))
      warn=""
      if ! openssl x509 -in "$crt" -noout -checkend 0 >/dev/null 2>&1; then
        warn="expired"
      elif ! openssl x509 -in "$crt" -noout -checkend $(( CERT_EXPIRY_WARN_DAYS * 86400 )) >/dev/null 2>&1; then
        warn="ends in ${days} days"
      fi
      (( selfsigned )) && warn+="${warn:+, }self-signed"
      if [[ $days == "?" ]] && (( ! selfsigned )); then
        warn+="${warn:+, }expiry date not parsed"
      fi
      proof=""
      [[ -n $warn ]] && proof=$(cert_vhost_cf_proof "$f" "$etc")
      if [[ -n $warn && -z $proof && -n $names ]]; then
        printf 'WARN %s (%s): %s, notAfter %s; not proven behind Cloudflare, so visitors see this certificate\n' \
          "${f##*/}" "$names" "$warn" "$end"
      else
        printf '%s (%s): notAfter %s (%s days)%s%s\n' "${f##*/}" "${names:-no server_name}" "$end" "$days" \
          "$( (( selfsigned )) && printf ', self-signed')" \
          "${proof:+, behind Cloudflare (${proof})}"
      fi
    done < <(awk '{ sub(/#.*/, "") } { for (i = 1; i < NF; i++) if ($i == "ssl_certificate") { p = $(i + 1); sub(/;.*$/, "", p); print p } }' "$f" | sort -u)
  done
  (( any )) || printf 'no ssl_certificate in %s/conf.d\n' "$etc"
  return 0
}

# The --optimize report blocks "Verify" and "Certificates" (report only).
opt_report_verify() {
  local line
  opt_report "## Verify"
  while IFS= read -r line; do
    [[ -n $line ]] || continue
    if [[ $line == WARN\ * ]]; then
      opt_report "- **WARNING** ${line#WARN }"
    else
      opt_report "- ${line}"
    fi
  done < <(verify_summary_lines 2>/dev/null || true)
  # File-descriptor plan (nofile_plan, lib/optimize.sh): unit / internal.
  while IFS= read -r line; do
    [[ -n $line ]] || continue
    if [[ $line == WARN\ * ]]; then
      opt_report "- **WARNING** ${line#WARN }"
    else
      opt_report "- ${line}"
    fi
  done < <(nofile_plan_report_lines 2>/dev/null || true)
  if [[ ! -d $(diag_web_etc)/conf.d ]]; then
    return 0
  fi
  opt_report "## Certificates"
  while IFS= read -r line; do
    [[ -n $line ]] || continue
    if [[ $line == WARN\ * ]]; then
      opt_report "- **WARNING** ${line#WARN }"
    else
      opt_report "- ${line}"
    fi
  done < <(cert_expiry_lines "$(diag_web_etc)" 2>/dev/null || true)
  return 0
}

# Diagnostics read journald, sudo records and service logs.  Redact common
# credential forms before the file is handed to an analysis agent.
redact_diagnostics() {
  local file=$1
  [[ -f $file ]] || return 0
  sed_in_place -E \
    -e 's/([A-Za-z_]*(pass|PASS|Pass|password|PASSWORD|Password)=)[^[:space:];]+/\1***/g' \
    -e 's/([Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd]|passwd|pwd)([[:space:]]*=[[:space:]]*)[^[:space:];]+/\1\2***/g' \
    -e 's/(MYSQL_PWD=)[^[:space:];]+/\1***/g' \
    -e 's/(REDISCLI_AUTH=)[^[:space:];]+/\1***/g' \
    -e 's/((HMAC_SECRET|HMAC_PREVIOUS|API_KEY)=)[^[:space:];]+/\1***/g' \
    -e 's/("(hmac_secret_key|hmac_previous_secret_key|key|api_key|token_hmac_secret_key)"[[:space:]]*:[[:space:]]*")[^"]*(")/\1***\3/g' \
    -e "s/('(apiKey|secret|key)'[[:space:]]*=>[[:space:]]*')[^']*(')/\1***\3/g" \
    -e 's/([Xx]-[Aa][Pp][Ii]-[Kk]ey:[[:space:]]*)[^[:space:]]+/\1***/g' \
    -e "s/(IDENTIFIED BY ')[^']*(')/\1***\2/g" \
    -e 's/(IDENTIFIED BY ")[^"]*(")/\1***\2/g' \
    "$file"
}

# The optional Anubis challenge (lib/anubis.sh): the tool's status, the
# enabled includes and a check request on the socket (401 = answering).
diag_anubis() {
  printf 'ANUBIS=%s\n' "${ANUBIS:-0}"
  if [[ -x $ANUBIS_BUILD_TOOL ]]; then bash "$ANUBIS_BUILD_TOOL" status 2>&1 || true; else printf 'no %s\n' "$ANUBIS_BUILD_TOOL"; fi
  printf 'enabled: %s\n' "$(ls "${ANUBIS_NGINX_DIR}/h5bp/anubis/enabled" 2>/dev/null | tr '\n' ' ')"
  [[ -S /run/anubis/anubis.sock ]] && printf 'check without a pass: %s\n' \
    "$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 --unix-socket /run/anubis/anubis.sock -H 'X-Real-IP: 192.0.2.1' http://anubis/.within.website/x/cmd/anubis/api/check || true)"
  return 0
}

run_diagnostics() {
  local out="${SCRIPT_DIR}/diagnostics.log"
  local u ver fpm_bin f es_url redis_unit redis_bin redis_cli web_bin web_etc php_cli
  local -a units=(nginx mariadb valkey-server elasticsearch setup-build-cpu.service)
  # setup.sh's Centrifugo only (status, show, cat, the 24 h journal).
  centrifugo_unit_is_ours && units+=("${CENTRIFUGO_UNIT}.service")
  anubis_unit_is_ours && units+=(anubis.service)
  web_bin=$(diag_web_bin || true)
  web_etc=$(diag_web_etc)
  php_cli=$(php_cli_path 2>/dev/null || true)

  umask 077
  # Build the report in a private temp file and move it into place at the end.
  # Writing directly to diagnostics.log meant root appended to (and later
  # truncated) a file that had already been chowned to the invoking sudo user:
  # that user could replace it with a symlink between two writes and receive
  # every root dump, or corrupt the report.  mktemp also creates with O_EXCL.
  DIAG_TMP=$(mktemp "${out}.XXXXXX" 2>/dev/null) \
    || die "Could not write ${out}; run diagnostics from a writable checkout"
  chmod 600 "$DIAG_TMP"
  DIAG_FILE=$DIAG_TMP

  {
    printf '================================================================\n'
    printf ' setup.sh diagnostics\n'
    printf ' Script: %s %s\n' "$SCRIPT_NAME" "$SCRIPT_VERSION"
    printf ' Host  : %s\n' "$(hostname 2>/dev/null || printf unknown)"
    printf ' Date  : %s\n' "$(date -Is 2>/dev/null || date)"
    printf '================================================================\n'
  } >> "$DIAG_FILE"

  # ---------------------------------------------------------------------------
  # Host, hardware and OS
  # ---------------------------------------------------------------------------
  diag "date" date -Is
  diag "hostname" hostname -f
  diag "uname" uname -a
  diag "uptime" uptime
  diag "os-release" cat /etc/os-release
  diag "virtualization" systemd-detect-virt
  diag "cpu" lscpu
  diag_sh "cpu model and flags" 'grep -m1 -E "^(model name|flags)" /proc/cpuinfo; grep -m1 "cpu cores" /proc/cpuinfo'
  diag "memory" free -m
  diag "meminfo" cat /proc/meminfo
  diag "block devices" lsblk -o NAME,SIZE,TYPE,ROTA,MODEL,MOUNTPOINT
  diag "filesystems" df -hT
  diag "inodes" df -i
  diag "swap" swapon --show
  diag "mounts" mount
  diag "ulimits" bash -c 'ulimit -a'
  diag "boot parameters" cat /proc/cmdline
  diag "kernel modules" lsmod
  diag "thermal" bash -c 'command -v sensors >/dev/null && sensors || true'
  diag "load" cat /proc/loadavg
  diag "vmstat" vmstat 1 5
  diag_sh "I/O statistics" 'if command -v iostat >/dev/null; then iostat -xz 1 3; else echo "iostat not installed"; fi'
  diag_sh "per-CPU statistics" 'if command -v mpstat >/dev/null; then mpstat -P ALL 1 3; else echo "mpstat not installed"; fi'
  diag_sh "process I/O" 'if command -v pidstat >/dev/null; then pidstat -u -r -d 1 3; else echo "pidstat not installed"; fi'
  diag "top by CPU" bash -c 'ps -eo pid,ppid,user,%cpu,%mem,rss,etime,cmd --sort=-%cpu | head -40'
  diag "top by memory" bash -c 'ps -eo pid,ppid,user,%cpu,%mem,rss,etime,cmd --sort=-%mem | head -40'
  diag "top snapshot" bash -c 'top -b -n1 | head -60'

  # ---------------------------------------------------------------------------
  # Network and kernel tuning
  # ---------------------------------------------------------------------------
  diag "addresses" ip -br address
  diag "routes" ip route show table all
  diag "link statistics" ip -s link
  diag "socket summary" ss -s
  diag "listeners" ss -lntup
  diag "unix sockets" ss -lxnp
  diag "DNS" resolvectl status
  diag "qdisc" tc qdisc show
  diag_sh "CPU vulnerability mitigations" 'cat /proc/cmdline; grep -H . /sys/devices/system/cpu/vulnerabilities/* 2>/dev/null | sed "s|.*/vulnerabilities/||"'
  diag_sh "ethtool statistics" 'for i in $(ls /sys/class/net); do [ "$i" = lo ] && continue; echo "--- $i"; ethtool -S "$i" 2>/dev/null | head -40; done'
  diag "NIC queues and IRQs" diag_nic_queues
  diag "CPU frequency driver" diag_cpufreq
  diag "sysctl all" sysctl -a
  diag "sysctl.conf" cat /etc/sysctl.conf
  diag_sh "sysctl drop-ins" 'find /etc/sysctl.d -maxdepth 1 -type f -print -exec sh -c "echo --- \$1; sed -n \"1,300p\" \"\$1\"" _ {} \;'
  diag_section "tuning override sources and live drift"
  tuning_overrides_report >> "$DIAG_FILE" 2>&1 || true
  diag "setup-tuning pins" cat /etc/default/setup-tuning
  diag "explicit sizes" cat /var/lib/setup.sh/explicit-options.conf
  diag "PAM limits" cat /etc/security/limits.conf
  diag_sh "PAM limit drop-ins" 'find /etc/security/limits.d -maxdepth 1 -type f -print -exec sh -c "echo --- \$1; cat \"\$1\"" _ {} \;'
  diag "modules-load" bash -c 'find /etc/modules-load.d -maxdepth 1 -type f -print -exec cat {} \;'

  # ---------------------------------------------------------------------------
  # Services, units and versions
  # ---------------------------------------------------------------------------
  diag "failed units" systemctl --failed --no-pager -l
  diag "all units" systemctl list-units --all --no-pager
  diag "unit files" systemctl list-unit-files --no-pager
  diag "timers" systemctl list-timers --all --no-pager
  diag "service watchdog" watchdog_status
  diag "systemd blame" bash -c 'systemd-analyze blame | head -40'
  diag "systemd critical chain" systemd-analyze critical-chain

  while IFS= read -r u; do
    [[ -n $u ]] || continue
    units+=("$u")
  done < <(systemctl list-units --all --no-legend --no-pager 'php*-fpm.service' 2>/dev/null \
             | awk '{print $1}' | grep -E '^php.*-fpm\.service$' || true)

  for u in "${units[@]}"; do
    diag "systemctl status ${u}" systemctl status "$u" --no-pager -l
    diag "systemctl show ${u}" systemctl show "$u" \
      -p Id,Description,LoadState,ActiveState,SubState,MainPID,ExecMainPID,MemoryCurrent,CPUUsageNSec,TasksCurrent,TasksMax,LimitNOFILE,LimitMEMLOCK,LimitNPROC,Restart,RestartUSec
    diag "systemctl cat ${u}" systemctl cat "$u"
  done

  # ---------------------------------------------------------------------------
  # Compiled builds (read-only)
  # ---------------------------------------------------------------------------
  diag "builds" diag_builds
  diag "service file-descriptor limits (LimitNOFILE vs internal)" diag_nofile_limits

  if [[ -n $web_bin ]]; then
    diag_section "web server: ${web_bin} (${web_etc})"
    diag "nginx version" "$web_bin" -V
    diag "nginx config test" "$web_bin" -t
    diag_sh "nginx loaded configuration" "'${web_bin}' -T 2>&1 | head -n 3000"
  else
    diag_sh "nginx" 'echo "nginx is not installed"'
  fi
  diag_sh "nginx vhosts" "find '${web_etc}/conf.d' -maxdepth 1 -type f -name '*.conf' -printf '%f\n' 2>/dev/null | sort"
  diag "nginx certificates" diag_nginx_certificates
  diag "vhost certificate expiry" cert_expiry_lines "$web_etc"
  diag "nginx http.d include status" diag_nginx_include_status
  diag_sh "nginx error/access log sizes" 'du -sh /var/www/logs/nginx 2>/dev/null || true'

  if [[ -n $php_cli ]]; then
    diag "PHP CLI (${php_cli}) version" "$php_cli" -v
    diag "PHP CLI modules" "$php_cli" -m
    diag "PHP CLI ini" "$php_cli" --ini
  else
    diag_sh "PHP CLI" 'echo "php CLI is not installed"'
  fi
  while IFS= read -r ver; do
    [[ -n $ver ]] || continue
    fpm_bin=$(php_fpm_binary "$ver" || printf '%s/%s/sbin/php-fpm' "${PHP_BUILD_ROOT:-/usr/local/lib/setup-php}" "$ver")
    diag "PHP ${ver} FPM version" "$fpm_bin" -v
    # The configuration is named explicitly: the compiled php-fpm's built-in
    # default is its own prefix, not /etc/php (R2.8).
    diag "PHP ${ver} FPM test" env "PHP_INI_SCAN_DIR=/etc/php/${ver}/fpm/conf.d" "$fpm_bin" -t \
      -y "/etc/php/${ver}/fpm/php-fpm.conf" -c "/etc/php/${ver}/fpm/php.ini"
    diag "PHP ${ver} pool" cat "/etc/php/${ver}/fpm/pool.d/www.conf"
    diag "PHP ${ver} global config" cat "/etc/php/${ver}/fpm/php-fpm.conf"
    diag_sh "PHP ${ver} conf.d" "find /etc/php/${ver}/fpm/conf.d -maxdepth 1 -type f -print -exec sh -c 'echo --- \$1; cat \"\$1\"' _ {} \\;"
    diag_sh "PHP ${ver} processes" "ps -eo pid,ppid,user,%cpu,%mem,rss,etime,cmd | grep -E '[p]hp-fpm' | head -60"
    diag_sh "PHP ${ver} listeners" "ss -lxp | grep -E 'php${ver}|php-fpm' || true"
    diag "PHP ${ver} status" diag_php_fpm_status "$ver"
    diag "PHP ${ver} effective FPM OPcache/JIT" diag_php_effective_opcache "$ver"
  done < <(php_fpm_versions)

  if diag_mariadb_installed; then
    diag "MariaDB version" mariadb --version
    diag "MariaDB server version" mariadbd --version
    diag "MariaDB ping" mariadb-admin ping
    diag "MariaDB variables" mariadb -N -B -e 'SHOW GLOBAL VARIABLES'
    diag "MariaDB status" mariadb -N -B -e 'SHOW GLOBAL STATUS'
    diag "MariaDB processlist" mariadb -e 'SHOW FULL PROCESSLIST'
    diag "MariaDB InnoDB status" mariadb -e 'SHOW ENGINE INNODB STATUS\G'
    diag_sh "MariaDB database sizes" "mariadb -N -B -e \"SELECT table_schema, ROUND(SUM(data_length+index_length)/1024/1024,1) AS mb, COUNT(*) AS tables FROM information_schema.tables WHERE table_schema NOT IN ('mysql','information_schema','performance_schema','sys') GROUP BY table_schema ORDER BY mb DESC;\""
    diag "MariaDB collations" diag_mariadb_collations full
    local db_mb pool_mb
    db_mb=$(mariadb -N -B -e "SELECT COALESCE(ROUND(SUM(data_length+index_length)/1024/1024),0) FROM information_schema.tables WHERE table_schema NOT IN ('mysql','information_schema','performance_schema','sys')" 2>/dev/null || true)
    pool_mb=$(mariadb -N -B -e 'SELECT ROUND(@@innodb_buffer_pool_size/1024/1024)' 2>/dev/null || true)
    if [[ $db_mb =~ ^[0-9]+$ && $pool_mb =~ ^[0-9]+$ ]]; then
      # --optimize sizes the pool to data+5%, so data at ~95% of the pool is
      # the plan, not a problem; only data beyond the pool is.
      # A pool below the data is deliberate when it is an explicit size or at
      # the plan's RAM ceiling (80% of RAM, 1.22.22); below both, --optimize
      # raises it as far as the other services' reservations allow.
      local pool_explicit="" pool_cap_mb
      pool_explicit=$(explicit_option mariadb_size_mb 2>/dev/null || true)
      pool_cap_mb=$(( $(mem_total_mb) * 80 / 100 ))
      if (( db_mb > pool_mb )) && [[ $pool_explicit =~ ^[0-9]+$ ]]; then
        diag "MariaDB buffer pool" printf '%s\n' "${pool_mb}MB (explicit --mariadb size=) for ${db_mb}MB of live data"
      elif (( db_mb > pool_mb && pool_mb * 100 >= pool_cap_mb * 98 )); then
        diag "MariaDB buffer pool" printf '%s\n' "${pool_mb}MB for ${db_mb}MB of live data: at the plan's RAM cap; add RAM to hold it all"
      elif (( db_mb > pool_mb )); then
        # Beside PHP, Valkey and Elasticsearch the plan's share for the pool
        # is below the 80% ceiling, so a pool under the data may simply be all
        # RAM allows: `--optimize --dry-run` shows the share (1.22.22 review).
        diag "MariaDB buffer pool" printf '%s\n' "${pool_mb}MB for ${db_mb}MB of live data: below the data (either all the RAM budget leaves beside the other services, or a stale plan; \`--optimize --dry-run\` shows the share)"
      else
        diag "MariaDB buffer pool" printf '%s\n' "${pool_mb}MB for ${db_mb}MB of live data (ok)"
      fi
    fi
    diag_sh "MariaDB replication" "mariadb -e 'SHOW REPLICA STATUS\\G' 2>&1 || mariadb -e 'SHOW SLAVE STATUS\\G' 2>&1 || true"
    diag_sh "MariaDB extended status" 'mariadb-admin ext 2>&1 | head -300'
    diag_sh "MariaDB error log size" 'du -sh /var/www/logs/mariadb /var/log/mysql 2>/dev/null || true'
    diag "MariaDB resolved log files" diag_mariadb_log_files
  elif command -v mariadb >/dev/null 2>&1; then
    diag "MariaDB client version" mariadb --version
    diag_sh "MariaDB" 'printf "%s\n" "MariaDB server is not installed (client only)."'
    diag "MariaDB resolved log files" diag_mariadb_log_files
  else
    diag_sh "MariaDB" 'printf "%s\n" "MariaDB is not installed."'
  fi
  diag_sh "MariaDB config files" 'find /etc/mysql -maxdepth 3 -type f ! -name "debian.cnf" ! -name "*.pem" ! -name "*.key" ! -name "*.crt" -print -exec sh -c "echo --- \$1; sed -n \"1,200p\" \"\$1\"" _ {} \; 2>/dev/null | head -n 800'

  redis_unit=$(diag_redis_unit || true)
  redis_bin=$(diag_redis_server_bin || true)
  # The client command, with -s SOCKET when the server answers on its unix
  # socket (diag_redis_cli; Valkey is socket-only by default).
  local -a redis_cmd=()
  mapfile -t redis_cmd < <(diag_redis_cli || true)
  redis_cli=${redis_cmd[0]:-}
  if [[ -z $redis_unit && -z $redis_bin ]]; then
    diag_sh "Valkey" 'printf "%s\n" "Valkey is not installed (no valkey-server service unit)."'
  elif [[ -z $redis_unit ]]; then
    diag_sh "Valkey" "printf 'Valkey is installed (%s) but has no systemd service unit.\\n' '${redis_bin}'"
  elif ! systemctl is-active --quiet "$redis_unit"; then
    diag "Valkey status" systemctl status "$redis_unit" --no-pager -l
    diag_sh "Valkey" "printf 'Valkey is installed (%s) but not running.\\n' '${redis_unit}'"
  elif [[ -z $redis_cli ]]; then
    diag "Valkey status" systemctl status "$redis_unit" --no-pager -l
    diag_sh "Valkey" "printf 'Valkey is running (%s) but no client can reach it.\\n' '${redis_unit}'"
  else
    diag "Valkey info" "${redis_cmd[@]}" INFO all
    diag "Valkey config" "${redis_cmd[@]}" CONFIG GET maxmemory
    diag "Valkey selected config" diag_redis_config "${redis_cmd[@]}"
    diag "Valkey clients" "${redis_cmd[@]}" CLIENT LIST
    diag "Valkey slowlog" "${redis_cmd[@]}" SLOWLOG GET 100
    diag "Valkey memory stats" "${redis_cmd[@]}" MEMORY STATS
    diag "Valkey latency" "${redis_cmd[@]}" LATENCY LATEST
  fi
  diag "Valkey resolved log files" diag_redis_log_files
  diag "Valkey instances (INFO per local socket)" diag_valkey_instances
  diag "Centrifugo" diag_centrifugo
  diag "Anubis" diag_anubis

  if ! diag_elasticsearch_installed; then
    diag_sh "Elasticsearch" 'printf "%s\n" "Elasticsearch is not installed."'
  else
    es_url=$(elasticsearch_http_url)
    if systemctl is-active --quiet elasticsearch 2>/dev/null; then
      diag "Elasticsearch root" curl -fsS --max-time 5 "$es_url"
      diag "Elasticsearch health" curl -fsS --max-time 5 "${es_url}/_cluster/health?pretty"
      diag "Elasticsearch nodes" curl -fsS --max-time 5 "${es_url}/_cat/nodes?v"
      diag "Elasticsearch indices" curl -fsS --max-time 5 "${es_url}/_cat/indices?v&s=store.size:desc"
      diag_sh "Elasticsearch node stats" "curl -fsS --max-time 10 '${es_url}/_nodes/stats/jvm,os,indices,thread_pool?pretty' | head -n 500"
      diag "Elasticsearch allocation" diag_elasticsearch_allocation "$es_url"
    else
      diag "Elasticsearch status" systemctl status elasticsearch --no-pager -l
      diag_sh "Elasticsearch" 'printf "%s\n" "Elasticsearch is installed but not running; live probes skipped."'
    fi
    diag_sh "Elasticsearch YAML" 'if [ -f /etc/elasticsearch/elasticsearch.yml ]; then cat /etc/elasticsearch/elasticsearch.yml; else echo "Elasticsearch is not installed"; fi'
    diag_sh "Elasticsearch JVM options" 'find /etc/elasticsearch/jvm.options.d -maxdepth 1 -type f -print -exec sh -c "echo --- \$1; cat \"\$1\"" _ {} \; 2>/dev/null || true'
    diag_sh "Elasticsearch systemd limits" 'if [ -f /etc/systemd/system/elasticsearch.service.d/limits.conf ]; then cat /etc/systemd/system/elasticsearch.service.d/limits.conf; else echo "systemd drop-in is not installed"; fi'
    diag_sh "Elasticsearch log size" 'du -sh /var/www/logs/elasticsearch /var/log/elasticsearch 2>/dev/null || true'
    diag "Elasticsearch resolved log files" diag_es_log_files
  fi

  diag_sh "Node version" 'if command -v node >/dev/null 2>&1; then node -v; else echo "Node.js is not installed"; fi'
  diag_sh "npm version" 'if command -v npm >/dev/null 2>&1; then npm -v; else echo "npm is not installed"; fi'
  diag_sh "Node processes" 'ps -eo pid,ppid,user,%cpu,%mem,rss,etime,cmd | grep -E "[n]ode" | head -60'
  diag_sh "Node listeners" 'ss -lntp | grep -i node || true'
  diag_sh "Node service units" 'systemctl list-units --all --no-legend --no-pager "*node*.service" 2>/dev/null || true'

  # ---------------------------------------------------------------------------
  # Logs, slow logs and failed requests
  # ---------------------------------------------------------------------------
  diag "journal disk usage" journalctl --disk-usage
  diag_sh "recent journal warnings" 'journalctl --since "24 hours ago" -p warning --no-pager | tail -n 1200'
  for u in "${units[@]}"; do
    diag_sh "journal ${u} (24h)" "journalctl -u '${u}' --since '24 hours ago' -n 600 --no-pager 2>&1"
  done
  diag_sh "kernel OOM/hung tasks" 'journalctl -k --since "7 days ago" --no-pager 2>&1 | grep -iE "out of memory|oom|killed process|hung task|blocked for more|call trace" | tail -n 300'
  diag "dmesg" dmesg -T
  diag "syslog" tail -n 800 /var/log/syslog
  diag "kern.log" tail -n 500 /var/log/kern.log
  diag "auth.log" tail -n 300 /var/log/auth.log

  # Slow logs first: these matter most for application tuning.  Resolve the
  # live paths instead of assuming the /var/www/logs layout: old hosts still
  # write PHP-FPM to /var/log/php-fpm, nginx vhosts to their document root,
  # MariaDB to its datadir, and Elasticsearch to /var/log/elasticsearch.
  local -a log_files=()
  while IFS= read -r ver; do
    [[ -n $ver ]] || continue
    mapfile -t log_files < <(diag_php_log_files "$ver")
    diag_tail_files 800 "${log_files[@]}"
  done < <(php_fpm_versions)
  mapfile -t log_files < <(diag_mariadb_log_files)
  diag_tail_files 800 "${log_files[@]}"
  mapfile -t log_files < <(diag_nginx_log_files)
  diag_tail_files 500 "${log_files[@]}"
  mapfile -t log_files < <(diag_redis_log_files)
  diag_tail_files 500 "${log_files[@]}"
  mapfile -t log_files < <(diag_es_log_files)
  diag_tail_files 500 "${log_files[@]}"
  diag_tail_file /var/www/logs/nodejs/nodejs.log 500
  diag_tail_file /var/www/logs/gifsicle/gifsicle.log 200

  mapfile -t log_files < <(find /var/www/logs -type f \( -name '*.log' -o -name '*.json' \) 2>/dev/null | sort)
  diag_tail_files 200 "${log_files[@]:0:120}"

  diag_sh "log sizes" 'du -sh /var/www/logs/* /var/log/php* /var/log/mysql /var/www/error.log /var/www/*/*error.log /var/www/*/access.log 2>/dev/null | sort -h || true'
  diag_sh "web root ownership" 'ls -ld /var/www /var/www/logs /var/www/logs/* /var/www/mysql_database 2>/dev/null || true'
  diag_sh "log tree ownership" 'find /var/www/logs -maxdepth 2 -printf "%M %u:%g %p\n" 2>/dev/null | sort || true'
  diag_sh "logrotate debug" 'if command -v logrotate >/dev/null 2>&1 && [ -f /etc/logrotate.d/setup-logs ]; then logrotate -d /etc/logrotate.d/setup-logs; else echo "logrotate or /etc/logrotate.d/setup-logs is not installed"; fi'
  diag "cron" crontab -l
  diag "UFW status" ufw status verbose
  diag "UFW added rules" ufw show added
  diag "SSH effective config" sshd -T
  diag_sh "last logins" 'if command -v last >/dev/null 2>&1; then last -n 30; else echo "last is not installed"; fi'
  diag "who" who
  diag "apt upgradable" bash -c 'apt list --upgradable 2>/dev/null | head -100'
  # Package names only: the compiled nginx, PHP and Valkey are not packages.
  # Anything angie/php/valkey listed here is a leftover package (a deferred
  # 1.22 removal; validate_all warns about it).
  diag_sh "installed service packages" 'dpkg -l | awk "\$1==\"ii\" && (\$2 ~ /^(angie|nginx|php|libapache2-mod-php|mariadb|valkey|redis|elasticsearch|nodejs)/){print \$2, \$3}"'
  diag_sh "setup state" 'find /var/lib/setup.sh -maxdepth 2 -type f -printf "%p %s bytes\n" 2>/dev/null | sort'
  diag_sh "cache and data sizes" 'du -sh /var/lib/mysql /var/lib/mariadb /var/lib/elasticsearch /var/cache/nginx /home/nginx_cache* /var/cache/php/opcache 2>/dev/null | sort -h || true'

  # An unredacted report is never published; on_exit removes it (1.22.100).
  redact_diagnostics "$DIAG_FILE" || die "Could not redact the report (disk full?); nothing was written to ${out}"

  {
    printf '\n\n===== diagnostics complete =====\n'
    printf 'Finished: %s\n' "$(date -Is 2>/dev/null || date)"
    printf 'Size: %s\n' "$(du -h "$DIAG_FILE" 2>/dev/null | awk '{print $1}')"
  } >> "$DIAG_FILE"

  chmod 600 "$DIAG_FILE"
  # Replace diagnostics.log atomically; a symlink planted at that path is
  # replaced (mv does not follow it), never written through.
  mv -f "$DIAG_FILE" "$out" || die "Could not publish ${out}"
  DIAG_FILE=""
  # Moved into place and redacted: nothing left for on_exit to remove.
  DIAG_TMP=""
  give_to_invoking_user "$out"
  printf '%s\n' "$out"
}

