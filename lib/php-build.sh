# shellcheck shell=bash
# ---------------------------------------------------------------------------
# PHP compiled from source (1.22.0)
# ---------------------------------------------------------------------------
# Every PHP on a setup.sh host is built by tools/php-build.sh (installed as
# /usr/local/lib/setup-php/php-build.sh): php-fpm and the php CLI of one
# X.Y from one tree, static, with exactly this host's extension set.  No
# Sury or Ubuntu PHP package, no APT hook, no package fallback: a build that
# fails stops the install with its log path, and the running build keeps
# serving on --optimize.  Measured: tests/stress-site/
# RESULTS.md (1.21.69-1.21.71 runs of the same recipe).
#
# This file owns:
#   - the extension set (php_build_effective_exts): base + every application
#     found on the host + PHP_EXT_EXTRA (--php ext=), add-only;
#   - php_build_ensure X.Y MODE CONTEXT OUT (build / activate / both);
#   - the /etc/php/X.Y layout (php_build_layout): php-fpm.conf, the managed
#     php.ini from the version's php.ini-production, conf.d (settings only;
#     00-setup-opcache.ini before 8.5), pool.d/www.conf from ONE master
#     template (configs/php/www.conf), the unit, tmpfiles and the links;
#   - sessions: /var/lib/php/sessions (www-data 0700, PHP's own GC:
#     gc_probability=1/gc_divisor=1000 from php.ini-production) and one
#     /var/lib/php/sessions-<user> per pool that runs as another user;
#   - one active version (/etc/php/setup-active) that owns the shared socket
#     /run/php/php-fpm.sock, /usr/local/bin/php and the CPU-change chain;
#   - the PGO gate of --optimize (1.22.48: SETUP_PHP_PGO / PHP_PGO, on by
#     default; the tool's `pgo` does the work) and the sites it trains on
#     (php_build_pgo_targets: the vhosts of /etc/nginx/conf.d, their Host
#     names and the live pool that serves each).
#
# It can also be sourced on its own (the tool sources the installed copy,
# ROOT/php-build-lib.sh, for the PGO targets): helpers that live elsewhere in
# setup.sh (app_type_at_root, nginx_vhost_root, persist_tuning_var, warn,
# php_upgrade_app_required_extensions) are used when present and replaced by
# local equivalents when not.

PHP_BUILD_ROOT=${PHP_BUILD_ROOT:-/usr/local/lib/setup-php}
PHP_BUILD_TOOL="${PHP_BUILD_ROOT}/php-build.sh"
PHP_BUILD_CONF_FILE="${PHP_BUILD_ROOT}/php-build.conf"
PHP_BUILD_COMMON_FILE="${PHP_BUILD_ROOT}/build-common.sh"
PHP_BUILD_LIB_FILE="${PHP_BUILD_ROOT}/php-build-lib.sh"
PHP_BUILD_PGO_FILE="${PHP_BUILD_ROOT}/php-pgo.sh"
PHP_BUILD_TEMPLATES="${PHP_BUILD_ROOT}/templates"
PHP_BUILD_LOG_DIR="${PHP_BUILD_ROOT}/logs"
PHP_BUILD_CACHE=${PHP_BUILD_CACHE:-/var/cache/setup-php-build}
PHP_BUILD_UNIT_DIR=${PHP_BUILD_UNIT_DIR:-/etc/systemd/system}
PHP_BUILD_REBUILD_UNIT="${PHP_BUILD_UNIT_DIR}/setup-php-build@.service"
PHP_BUILD_ETC=${PHP_BUILD_ETC:-/etc/php}
PHP_ACTIVE_FILE=${PHP_ACTIVE_FILE:-${PHP_BUILD_ETC}/setup-active}
PHP_BUILD_TMPFILES=${PHP_BUILD_TMPFILES:-/etc/tmpfiles.d/setup-php.conf}
PHP_BUILD_TMPFILES_POOLS=${PHP_BUILD_TMPFILES_POOLS:-/etc/tmpfiles.d/setup-php-pools.conf}
PHP_BUILD_LINK_BIN=${PHP_BUILD_LINK_BIN:-/usr/local/bin}
PHP_BUILD_LINK_SBIN=${PHP_BUILD_LINK_SBIN:-/usr/local/sbin}
PHP_BUILD_USR_BIN=${PHP_BUILD_USR_BIN:-/usr/bin}
PHP_BUILD_BACKUP_DIR=${PHP_BUILD_BACKUP_DIR:-/var/backups/setup-1.22}
PHP_SESSION_DIR=/var/lib/php/sessions
PHP_FPM_SOCKET=/run/php/php-fpm.sock
# Markers of the files this module writes (first line).  A file without one
# is the operator's or a package's.
PHP_BUILD_MARK="; Managed by setup.sh (php_build_layout)"
PHP_BUILD_UNIT_MARK="# Managed by setup.sh (php_build_layout)"
PHP_BUILD_OFF_MARK="; setup-1.22-off: "
# apt.llvm.org source the tools add (removed with the last build).
PHP_BUILD_LLVM_FILES=(/etc/apt/sources.list.d/setup-llvm.sources /etc/apt/preferences.d/setup-llvm.pref /etc/apt/keyrings/setup-llvm.asc)
PHP_BUILD_CHANGED=0
# Options of every php-fpm probe that reads load warnings from its output
# (php_fpm_test, php_upgrade_loaded_modules).  custom_dan.ini sends error_log
# to php-error.log, where startup warnings went unseen (1.22.60).  The same
# list as tools/php-build.sh FPM_PROBE_INI.
PHP_FPM_PROBE_INI=(-d error_log=/dev/stderr -d log_errors=1 -d display_startup_errors=1)
# Set with PHP_BUILD_CHANGED when the unit file or its drop-ins changed:
# only those need a restart (systemd applies them only to a new process);
# everything else (a binary, ini, pools) is applied by a reload (1.22.18).
PHP_BUILD_UNIT_CHANGED=0

# PHP PGO (1.22.48, operator decision 2026-12-02): php-fpm is compiled with
# LLVM IR profile-guided optimisation from a guest crawl of this host's own
# sites (tools/php-build.sh `pgo`, tools/php-pgo.sh).  Measured
# (tests/stress-site/RESULTS.md): EPYC 7401P PGO +6.1 to +8.4 % req/s on
# every XenForo tier; Xeon E-2236 PGO+BOLT +7 to +10 % over the plain build.
#   SETUP_PHP_PGO=0|1 (PHP_PGO in /etc/default/setup-tuning): 0 keeps the
#     plain php-fpm (a PGO build is rebuilt plain at the next --optimize).
# The environment wins over the host file.  off|no|false|0 mean 0,
# on|yes|true|1 or empty mean 1 (any case).  Any other environment value is
# recorded in PHP_PGO_INVALID and refused by validate_all before anything
# changes (this runs while setup.sh is sourced); an unknown value in the
# host file means the default.  The tool reads the same file itself (the
# rebuild unit and `retune` run without setup.sh).
PHP_PGO_PERSIST=0
# shellcheck disable=SC2034 # read by lib/validate.sh (validate_all)
PHP_PGO_INVALID=""
# shellcheck disable=SC2034 # PHP_PGO_INVALID: read by lib/validate.sh
php_build_pgo_opts_load() {
  local v
  if [[ -n ${SETUP_PHP_PGO+x} ]]; then
    PHP_PGO_PERSIST=1
    case ${SETUP_PHP_PGO,,} in
      off|no|false|0) PHP_PGO=0 ;;
      on|yes|true|1|'') PHP_PGO=1 ;;
      *) PHP_PGO_INVALID=$SETUP_PHP_PGO
         PHP_PGO=1 PHP_PGO_PERSIST=0 ;;
    esac
    return 0
  fi
  v=${PHP_PGO:-1}
  case ${v,,} in
    off|no|false|0) PHP_PGO=0 ;;
    *) PHP_PGO=1 ;;
  esac
  return 0
}
php_build_pgo_opts_load

# Persist the PGO choice: always when the environment set it this run;
# otherwise re-write the opt-out read from the host file when the file no
# longer carries it (the profile reset keeps PHP_PGO, RESET_KEEP_PINS).
php_build_pgo_persist() {
  local value=${PHP_PGO:-1} f=${SETUP_TUNING_FILE:-/etc/default/setup-tuning}
  declare -F persist_tuning_var >/dev/null || return 0
  if (( ${PHP_PGO_PERSIST:-0} )); then
    persist_tuning_var PHP_PGO "$value"
    _pb_note "PHP: PHP_PGO=${value} persisted in /etc/default/setup-tuning"
    PHP_PGO_PERSIST=0
  elif [[ $value != 1 ]] && ! grep -qx "PHP_PGO=${value}" "$f" 2>/dev/null; then
    persist_tuning_var PHP_PGO "$value"
  fi
  return 0
}

# ---------------------------------------------------------------------------
# Extension sets (REVISION 3)
# ---------------------------------------------------------------------------
# Always built, both SAPIs.  The always-on core of PHP itself (Core date
# hash json pcre Reflection SPL standard, random from 8.2, lexbor/uri from
# 8.5) is not configurable and not listed.  phar/posix/tokenizer/pcntl are
# for the CLI tools (wp-cli and composer are phars).  Since 1.22.58 pcntl,
# phar and posix are registered in the CLI only (tools/php-build.sh
# CLI_ONLY_EXTS, php_fpm_module_list): php-fpm -m does not list them.  Before
# that all three were in php-fpm too (both binaries linked one module list,
# whatever pcntl's config.m4 says).  No readline
# (it would link libedit/readline from Ubuntu: php -a is line-mode only).
PHP_BASE_EXTS=(ctype curl dom fileinfo filter gd iconv libxml mbstring mysqlnd openssl opcache
  pcntl phar posix session simplexml tokenizer zlib)
# Unknown --domain app types (flarum, polr, lychee, shlink, sfs, php) and PHP
# roots that are none of the three applications: Laravel/Symfony/Flarum
# need xml/xmlwriter/zip, the SQLite-backed ones sqlite3/pdo_sqlite.  No
# intl: ICU doubles the binary every site shares (only --php ext=intl).
PHP_GENERIC_EXTS=(mysqli pdo_mysql pdo tokenizer bcmath sqlite3 pdo_sqlite xml xmlwriter zip exif)
# Everything tools/php-build.sh can build statically (no library outside
# the build recipe).  --php ext= accepts these.
# imagick (1.22.11) is opt-in only like intl: it builds ImageMagick from
# source (JPEG, PNG, WebP, GIF) and is never part of a default or
# per-application set; --php ext=imagick, or kept because the current build
# or the serving PHP already loads it.
PHP_BUILDABLE_EXTS=(bcmath calendar ctype curl dom exif fileinfo filter ftp gd gettext gmp iconv
  igbinary imagick intl libxml mbstring mysqli mysqlnd opcache openssl pcntl pdo pdo_mysql pdo_sqlite phar
  posix redis session shmop simplexml soap sockets sodium sqlite3 sysvmsg sysvsem sysvshm tokenizer
  xml xmlreader xmlwriter zip zlib)
# Modules every build carries (and SAPI modules): never part of a set.
PHP_CORE_EXTS=(core date hash json pcre random reflection spl standard lexbor uri cgi-fcgi)

_pb_warn() { if declare -F warn >/dev/null; then warn "$*"; else printf 'WARN: %s\n' "$*" >&2; fi; }
_pb_note() { if declare -F tune_note >/dev/null; then tune_note "$*"; fi; }
# OUT of php_build_ensure/php_build_start: a report function (opt_report,
# info); without one the line goes to stderr.
_pb_report() { # out line
  local out=${1:-info}; shift
  if declare -F "$out" >/dev/null || command -v "$out" >/dev/null 2>&1; then
    "$out" "$*"
  else
    printf '%s\n' "$*" >&2
  fi
}
_pb_valid_ver() { [[ ${1:-} =~ ^[0-9]+\.[0-9]+$ ]]; }
_pb_ver_ge() { [[ $(printf '%s\n%s\n' "$1" "$2" | sort -V | sed -n 1p) == "$2" ]]; } # $1 >= $2
_pb_norm() { tr ',[:upper:]' ' [:lower:]' <<<"$*" | tr -s ' \t' '\n' | sed '/^$/d' | sort -u; }

# The extensions APP needs from a minimal source build.  The single table is
# php_upgrade_app_requirements (lib/php-upgrade.sh); this copy only serves
# when that file is not loaded (the tool's standalone use), and the two
# must agree (tests compare them).
php_build_app_exts() { # app
  if declare -F php_upgrade_app_requirements >/dev/null; then
    case $1 in
      chevereto|wordpress|xenforo) php_upgrade_app_requirements "$1" | tr '[:upper:]' '[:lower:]'; return 0 ;;
    esac
  fi
  case $1 in
    chevereto) printf '%s\n' pdo_mysql pdo mysqli redis igbinary gd curl mbstring exif fileinfo xmlwriter zip ;;
    wordpress|wp) printf '%s\n' mysqli gd curl mbstring exif zip xml sodium ;;
    xenforo|xf) printf '%s\n' mysqli gd curl mbstring zip exif gmp sodium ;;
    # shlink's ID generator needs gmp (R62).
    shlink) printf '%s\n' "${PHP_GENERIC_EXTS[@]}" gmp ;;
    *) printf '%s\n' "${PHP_GENERIC_EXTS[@]}" ;;
  esac
}

php_build_ext_buildable() { [[ " ${PHP_BUILDABLE_EXTS[*]} " == *" ${1,,} "* ]]; }

# PECL extensions whose newest release does not compile against a newer PHP
# series yet: EXT=newest series it builds for.  redis 6.3.0 (the newest
# stable phpredis) fails on PHP 8.6.0: its session handler uses the PS()
# fields 8.6 turned into zend_strings (1.22.3).  Since 1.22.22 8.6 builds
# phpredis 6.4.0RC1 (REDIS_PHP86_VERSION in php-build.conf, operator
# exemption), so the ceiling is 8.6.  Raise or remove an entry when a
# release supports the next series.
declare -gA PHP_EXT_SERIES_MAX=([redis]=8.6)
php_build_ext_buildable_for() { # X.Y EXT
  local v=$1 e=${2,,} max
  php_build_ext_buildable "$e" || return 1
  max=${PHP_EXT_SERIES_MAX[$e]:-}
  [[ -z $max || -z $v ]] || _pb_ver_ge "$max" "$v"
}

# ---------------------------------------------------------------------------
# Detection
# ---------------------------------------------------------------------------
_pb_app_type() { # root
  if declare -F app_type_at_root >/dev/null; then app_type_at_root "$1"; return 0; fi
  local r=$1
  [[ -n $r && -d $r ]] || return 0
  if [[ -f $r/wp-config.php && -f $r/wp-includes/version.php ]]; then printf 'wordpress'
  elif [[ -f $r/src/XF.php && -f $r/src/config.php ]]; then printf 'xenforo'
  elif [[ -f $r/app/env.php ]]; then printf 'chevereto'
  fi
}

_pb_vhost_root() { # file
  if declare -F nginx_vhost_root >/dev/null; then nginx_vhost_root "$1"; return 0; fi
  local root=""
  [[ -r ${1:-} ]] && root=$(awk '/^[[:space:]]*root[[:space:]]+/ { l = $0; sub(/^[[:space:]]*root[[:space:]]+/, "", l); sub(/;.*/, "", l); gsub(/^[[:space:]]+|[[:space:]]+$/, "", l); print l; exit }' "$1" 2>/dev/null)
  root=${root%\"}; root=${root#\"}
  printf '%s' "${root%/}"
}

# "app<TAB>root" for every PHP document root on the host: the vhosts of the
# live web tree (/etc/nginx), the /var/www walk (php_upgrade_app_roots) and
# PHP_BUILD_DETECT_ROOTS (document roots).  A PHP root that is none of the
# three applications is reported as "php".
php_build_detect_apps() {
  local t=${PHP_BUILD_NGINX:-/etc/nginx} file root app line
  local -A seen=()
  {
    for file in "$t"/conf.d/*.conf; do
      [[ -f $file ]] || continue
      root=$(_pb_vhost_root "$file")
      [[ -n $root && -d $root ]] || continue
      app=$(_pb_app_type "$root")
      if [[ -n $app ]]; then printf '%s\t%s\n' "$app" "$root"
      elif compgen -G "$root/*.php" >/dev/null; then printf 'php\t%s\n' "$root"
      fi
    done
    if declare -F php_upgrade_app_roots >/dev/null; then php_upgrade_app_roots "${PHP_BUILD_WWW:-/var/www}" 2>/dev/null || true; fi
    for line in ${PHP_BUILD_DETECT_ROOTS:-}; do
      [[ -d $line ]] || continue
      app=$(_pb_app_type "$line")
      printf '%s\t%s\n' "${app:-php}" "$line"
    done
  } | while IFS=$'\t' read -r app root; do
    [[ -n $root && -z ${seen[$root]:-} ]] || continue
    seen[$root]=1
    printf '%s\t%s\n' "$app" "$root"
  done
}

# "root<TAB>server names<TAB>fastcgi_pass" of every top-level server block
# of an nginx vhost file (roots without quotes or a trailing slash).
_pb_vhost_blocks() { # file
  [[ -r $1 ]] || return 0
  awk -v q="'" '
    { l = $0; sub(/#.*/, "", l) }
    depth == 0 && l ~ /^[[:space:]]*server[[:space:]]*\{/ { inb = 1; names = ""; root = ""; pass = "" }
    inb && l ~ /^[[:space:]]*server_name[[:space:]]/ { v = l; sub(/^[[:space:]]*server_name[[:space:]]+/, "", v); sub(/;.*/, "", v); names = names " " v }
    inb && root == "" && l ~ /^[[:space:]]*root[[:space:]]/ {
      v = l; sub(/^[[:space:]]*root[[:space:]]+/, "", v); sub(/;.*/, "", v); gsub(/"/, "", v); gsub(q, "", v)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", v); sub(/\/$/, "", v); root = v }
    inb && pass == "" && l ~ /fastcgi_pass[[:space:]]/ { v = l; sub(/.*fastcgi_pass[[:space:]]+/, "", v); sub(/;.*/, "", v); gsub(/[[:space:]]/, "", v); pass = v }
    { t = l; o = gsub(/\{/, "", t); t = l; c = gsub(/\}/, "", t); depth += o - c
      if (inb && depth <= 0) { gsub(/^[[:space:]]+|[[:space:]]+$/, "", names); print root "\t" names "\t" pass; inb = 0; depth = 0 } }' "$1"
}

# The unix socket of an nginx upstream NAME (its first `server unix:PATH`)
# in the nginx tree, empty when there is none.
_pb_nginx_upstream_unix() { # name
  local t=${PHP_BUILD_NGINX:-/etc/nginx} f
  [[ ${1:-} =~ ^[A-Za-z0-9_.-]+$ ]] || return 0
  for f in "$t"/nginx.conf "$t"/http.d/*.conf "$t"/conf.d/*.conf; do
    [[ -r $f ]] || continue
    awk -v n="$1" '
      { l = $0; sub(/#.*/, "", l) }
      l ~ /^[[:space:]]*upstream[[:space:]]/ { v = l; sub(/^[[:space:]]*upstream[[:space:]]+/, "", v); sub(/[[:space:]{].*/, "", v); inb = (v == n); next }
      inb && l ~ /^[[:space:]]*server[[:space:]]+unix:/ { v = l; sub(/^[[:space:]]*server[[:space:]]+unix:/, "", v); sub(/[[:space:];].*/, "", v); print v; exit }
      inb && l ~ /\}/ { inb = 0 }' "$f"
  done | sed -n 1p
}

# "pool-file<TAB>section" of the X.Y pool that listens on PATH; the [www]
# pool when none does ("-" as the file when there is no pool file: a field
# is never empty, tab-separated reads would merge it).
_pb_pool_for_listen() { # X.Y path
  local f hit=""
  if [[ -n ${2:-} ]]; then
    for f in "$PHP_BUILD_ETC/$1"/fpm/pool.d/*.conf; do
      [[ -r $f ]] || continue
      hit=$(awk -v p="$2" -v f="$f" '
        /^[[:space:]]*[;#]/ { next }
        /^[[:space:]]*\[[^]]+\]/ { s = $0; gsub(/^[[:space:]]*\[|\].*$/, "", s); next }
        /^[[:space:]]*listen[[:space:]]*=/ { v = $0; sub(/^[^=]*=/, "", v); gsub(/^[[:space:]"]+|[[:space:]"]+$/, "", v)
          if (v == p && s != "") { print f "\t" s; exit } }' "$f")
      [[ -n $hit ]] && { printf '%s' "$hit"; return 0; }
    done
  fi
  for f in "$PHP_BUILD_ETC/$1"/fpm/pool.d/*.conf; do
    [[ -r $f ]] && grep -qE '^[[:space:]]*\[www\]' "$f" && { printf '%s\twww' "$f"; return 0; }
  done
  printf -- '-\twww'
}

# A vhost file with its include lines replaced by what they include (paths
# relative to the nginx tree, globs expanded, three levels deep); a line that
# holds more than the include is kept as it is.
_pb_nginx_expand() { # file [level]
  local f=$1 lvl=${2:-0} t=${PHP_BUILD_NGINX:-/etc/nginx} line inc p
  local re='^[[:space:]]*include[[:space:]]+([^;[:space:]]+)[[:space:]]*;[[:space:]]*(#.*)?$'
  [[ -r $f ]] || return 0
  while IFS= read -r line || [[ -n $line ]]; do
    if (( lvl < 3 )) && [[ $line =~ $re ]]; then
      inc=${BASH_REMATCH[1]}; inc=${inc//\"/}; inc=${inc//\'/}
      [[ $inc == /* ]] || inc=$t/$inc
      # shellcheck disable=SC2086 # nginx include globs
      for p in $inc; do [[ -f $p ]] && _pb_nginx_expand "$p" $(( lvl + 1 )); done
      continue
    fi
    printf '%s\n' "$line"
  done < "$f"
}

# 0 when the top-level server block of FILE that holds ROOT keeps anonymous
# guests out of its home page or its PHP: auth_basic or auth_request (not
# off), `deny all` or satisfy at server level, in `location /` (=, ^~), or
# in a regex location for .php that is not tied to one path (`~ \.php$`,
# not `~ ^/xmlrpc\.php`); includes are read too.  Such a site is never
# trained: the temporary nginx would serve it to the crawl without them.
# A regex location counts only when its pattern matches the front
# controller /index.php (grep -P, the PCRE nginx uses): the hardening
# locations of h5bp/wordpress.conf deny dotfiles, wp-config, xmlrpc.php and
# uploads PHP with long regexes that name .php but never match /index.php,
# and counting them skipped every WordPress site (1.22.65).  A pattern grep
# cannot test still counts.
_pb_vhost_restricted() { # file root
  local kind ci rx
  while IFS=$'\t' read -r kind ci rx; do
    case $kind in
      G) return 0 ;;
      R)
        local rc=0
        printf '/index.php\n' | grep -qP"${ci/-/}" -- "$rx" 2>/dev/null || rc=$?
        (( rc == 1 )) || return 0 ;;
    esac
  done < <(_pb_nginx_expand "$1" | awk -v r="$2" -v q="'" '
    function gate(s,   a, n) {
      n = split(s, a, /[[:space:]]+/)
      if (a[1] == "auth_basic" || a[1] == "auth_request") { v = tolower(a[2]); gsub(/"/, "", v); gsub(q, "", v); return v != "off" }
      if (a[1] == "deny" && a[2] == "all") return 1
      return a[1] == "satisfy"
    }
    # 1 for the home page location, 2 for a regex location naming .php that
    # is not tied to one path (its pattern is tested by the caller), else 0.
    function home_or_php(s,   a, n) {
      n = split(s, a, /[[:space:]]+/)
      if (a[1] != "location") return 0
      if (n == 2 && a[2] == "/") return 1
      if (n == 3 && (a[2] == "=" || a[2] == "^~") && a[3] == "/") return 1
      return (n >= 3 && (a[2] == "~" || a[2] == "~*") && index(s, "\\.php") > 0 && substr(a[3], 1, 2) != "^/") ? 2 : 0
    }
    # Tokens as nginx reads them: # starts a comment, and a quote a string,
    # only at the start of a token; inside a string { } ; do not end a
    # statement.  The hardening regexes hold "#.*#$" (quoted, WordPress) and
    # (?:#.*#|...) (bare, XenForo): cutting at any # read their `deny all` as
    # server-wide.  Quoted braces and semicolons travel as \001 \002 \003
    # and are put back by unq.
    function unq(s) { gsub(/\001/, "{", s); gsub(/\002/, "}", s); gsub(/\003/, ";", s); return s }
    # nginx unescapes every token (ngx_conf_read_token): a backslash before
    # a backslash or a quote is dropped, so a doubled backslash before .php
    # compiles to one.  grep -P must test the pattern nginx compiles, or a
    # gated site reads as open.
    function unesc(s,   o, i, c, d) {
      o = ""
      for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1); d = substr(s, i + 1, 1)
        if (c == "\\" && (d == "\\" || d == "\"" || d == q)) { o = o d; i++ } else o = o c
      }
      return o
    }
    { l = ""; n = length($0); ts = 1
      for (i = 1; i <= n; i++) {
        c = substr($0, i, 1)
        if (qc != "") {
          if (c == "\\" && i < n) { l = l c substr($0, i + 1, 1); i++; continue }
          if (c == qc) qc = ""
          else if (c == "{") c = "\001"; else if (c == "}") c = "\002"; else if (c == ";") c = "\003"
        } else {
          if (c == "#" && ts) break
          if ((c == "\"" || c == q) && ts) qc = c
          ts = (c ~ /[[:space:];{}]/)
        }
        l = l c
      }
      buf = buf " " l
      while (match(buf, /[{};]/)) {
        st = substr(buf, 1, RSTART - 1); ch = substr(buf, RSTART, 1); buf = substr(buf, RSTART + 1)
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", st)
        if (ch == "{") {
          d++
          if (d == 1 && st == "server") { srv = 1; root = ""; hit = 0; out = "" }
          chk[d] = (srv && d == 2) ? home_or_php(st) : 0
          if (chk[d] == 2) {
            v = st; ci[d] = (v ~ /^location[[:space:]]+~\*/) ? "i" : "-"
            sub(/^location[[:space:]]+~\*?[[:space:]]+/, "", v)
            if (v ~ /^".*"$/ || v ~ ("^" q ".*" q "$")) v = substr(v, 2, length(v) - 2)
            rx[d] = unesc(unq(v)); done[d] = 0
          }
          continue
        }
        if (ch == "}") {
          if (d == 1 && srv) {
            if (root == r) { if (hit) found = 1; else if (out != "") { printf "%s", out } }
            srv = 0
          }
          if (d > 0) d--
          continue
        }
        if (!srv) continue
        if (d == 1 && root == "" && st ~ /^root[[:space:]]/) {
          v = st; sub(/^root[[:space:]]+/, "", v); gsub(/"/, "", v); gsub(q, "", v); sub(/\/$/, "", v); root = v
        }
        if (!gate(st)) continue
        if (d == 1 || (d == 2 && chk[2] == 1)) hit = 1
        else if (d == 2 && chk[2] == 2 && !done[2]) { out = out "R\t" ci[2] "\t" rx[2] "\n"; done[2] = 1 }
      }
    }
    END { if (found) print "G" }')
  return 1
}

# The sites a PGO pass trains on, one per line:
#   app<TAB>docroot<TAB>host<TAB>pool-file<TAB>pool-section<TAB>aliases
# From each vhost of /etc/nginx/conf.d whose root is a PHP application (or
# holds *.php): host is the first real server_name of the server block that
# holds the root (not _, a wildcard, a regex or an address; aliases are the
# others, comma-separated), the pool is the one whose listen= is the vhost's
# fastcgi_pass socket (directly or through an upstream), else [www].  Roots
# only the /var/www walk finds (no vhost, so no Host name) are not trained.
# Only sites the live nginx serves to anonymous guests: a server block that
# restricts its home page or its PHP (_pb_vhost_restricted: auth_basic,
# auth_request, deny all, satisfy) is skipped, since the training nginx
# carries none of the live access rules.  A PHP root that is none of the
# three applications (app type php: an admin or job tool, whose GET links
# may have side effects the crawl's URL filter does not know) is trained
# only with PHP_BUILD_PGO_GENERIC=1.  XenForo first, then WordPress,
# Chevereto and the rest; one line per root; at most
# PHP_BUILD_PGO_MAX_TARGETS (6).  Read-only.
php_build_pgo_targets() { # [X.Y]
  local ver=${1:-} t=${PHP_BUILD_NGINX:-/etc/nginx} max=${PHP_BUILD_PGO_MAX_TARGETS:-6}
  local file root app blk names pass host aliases n path pool line count=0
  local -A seen=()
  local -a ox=() ow=() oc=() op=() nm=()
  [[ -n $ver ]] || ver=$(php_active_version)
  [[ $max =~ ^[0-9]+$ ]] || max=6
  for file in "$t"/conf.d/*.conf; do
    [[ -f $file ]] || continue
    root=$(_pb_vhost_root "$file"); root=${root%/}
    [[ -n $root && -d $root && -z ${seen[$root]:-} ]] || continue
    app=$(_pb_app_type "$root")
    if [[ -z $app ]]; then
      [[ ${PHP_BUILD_PGO_GENERIC:-0} == 1 ]] || continue
      compgen -G "$root/*.php" >/dev/null || continue; app=php
    fi
    blk=$(_pb_vhost_blocks "$file" | awk -F'\t' -v r="$root" '$1 == r { print; exit }')
    [[ -n $blk ]] || continue
    _pb_vhost_restricted "$file" "$root" && continue
    IFS=$'\t' read -r _ names pass <<<"$blk"
    host=""; aliases=""
    # read -a, not $names: a wildcard name must not glob.
    read -ra nm <<<"$names"
    for n in ${nm[@]+"${nm[@]}"}; do
      [[ $n != _ && $n =~ ^[A-Za-z0-9.-]+$ && ! $n =~ ^[0-9.]+$ ]] || continue
      if [[ -z $host ]]; then host=$n; else aliases+="${aliases:+,}$n"; fi
    done
    [[ -n $host ]] || continue
    path=""
    case $pass in
      unix:*) path=${pass#unix:} ;;
      ''|*'$'*|*:*) ;;
      *) path=$(_pb_nginx_upstream_unix "$pass") ;;
    esac
    pool=$(_pb_pool_for_listen "$ver" "$path")
    seen[$root]=1
    line=$app$'\t'$root$'\t'$host$'\t'$pool$'\t'$aliases
    case $app in
      xenforo) ox+=("$line") ;;
      wordpress) ow+=("$line") ;;
      chevereto) oc+=("$line") ;;
      *) op+=("$line") ;;
    esac
  done
  for line in ${ox[@]+"${ox[@]}"} ${ow[@]+"${ow[@]}"} ${oc[@]+"${oc[@]}"} ${op[@]+"${op[@]}"}; do
    (( count < max )) || break
    printf '%s\n' "$line"
    count=$((count + 1))
  done
  return 0
}

# The vhost files (names without .conf) of XenForo, WordPress and Chevereto
# roots that php_build_pgo_targets leaves out because the live nginx keeps
# guests from their home page or PHP (_pb_vhost_restricted), at most three
# and "and N more" for the rest; empty when there is none.  For the PGO noapp
# reason, so a skip names the vhosts and the rule to check.  Read-only.
php_build_pgo_closed() {
  local t=${PHP_BUILD_NGINX:-/etc/nginx} file root n=0 out=""
  for file in "$t"/conf.d/*.conf; do
    [[ -f $file ]] || continue
    root=$(_pb_vhost_root "$file"); root=${root%/}
    [[ -n $root && -d $root && -n $(_pb_app_type "$root") ]] || continue
    _pb_vhost_restricted "$file" "$root" || continue
    n=$((n + 1))
    (( n <= 3 )) && out+="${out:+, }$(basename "$file" .conf)"
  done
  (( n > 3 )) && out+=" and $((n - 3)) more"
  printf '%s' "$out"
}

# redis (+ igbinary) a configured site cannot run without: XenForo's own
# Redis cache provider, a WordPress object-cache drop-in that creates \Redis
# with no Predis fallback, or Object Cache Pro.  Same rules as
# php_upgrade_app_required_extensions' install mode (used when loaded).
_pb_redis_needed() { # app root
  local app=$1 root=$2 oc
  case $app in
    wordpress)
      oc=$root/wp-content/object-cache.php
      [[ -f $oc ]] || return 1
      { grep -qE 'new[[:space:]]+\\?Redis([^A-Za-z0-9_]|$)' "$oc" 2>/dev/null && ! grep -qi 'predis' "$oc" 2>/dev/null; } \
        || grep -qE 'RedisCachePro|Object Cache Pro' "$oc" 2>/dev/null ;;
    # XenForo's own Redis cache needs phpredis.  The SV RedisCache add-on
    # (provider SV\RedisCache\Redis, 1.22.13) runs without it on its bundled
    # Credis client, but uses phpredis and igbinary whenever they are loaded
    # (measured 1.8 us less per command, sessions half the size), and its
    # stored sessions are igbinary-encoded: dropping them logs every member
    # out once.  So it counts as needing both.
    xenforo)
      [[ -f $root/src/config.php ]] && awk '!/^[[:space:]]*(#|\/\/|\*)/' "$root/src/config.php" 2>/dev/null \
        | grep -qiE "provider[^;]*(['\"]Redis['\"]|Doctrine[\\\\]+Common[\\\\]+Cache[\\\\]+RedisCache|SV[\\\\]+RedisCache[\\\\]+Redis)" ;;
    *) return 1 ;;
  esac
}

# SQLite use under a PHP root: `new SQLite3`, a sqlite: PDO DSN, or a
# database file with the "SQLite format 3" magic, within 4 levels (vendor,
# node_modules, cache and .git skipped) and 20 seconds.  0 present, 1
# absent, 2 unknown (timeout or unreadable: the caller keeps what the
# current build has, R41).
# 1.22.42: the upload trees of a XenForo root (data/, internal_data/: its
# attachments, avatars and thumbnails) and of a WordPress root
# (wp-content/uploads/) are skipped too.  They hold no code and no
# application database, and on a large forum they are millions of files:
# walking them took the scan past its 20 s on a live board, so every
# --optimize reported "timed out" and spent the 20 s.  Matched by path from
# the root and only when the root is that application, so another app's
# data/ (e.g. data/app.db) is still scanned.
_PB_SQLITE_SCAN=$(cat <<'EOF'
re=$'new[[:space:]]+\\\\?SQLite3[[:space:]]*\\(|["\']sqlite:'
r=${1%/}; [[ -n $r ]] || r=/
skip=()
[[ -f $r/src/XF.php ]] && skip+=( -o -path "$r/data" -o -path "$r/internal_data" )
[[ -f $r/wp-config.php ]] && skip+=( -o -path "$r/wp-content/uploads" )
prune=( \( -name vendor -o -name node_modules -o -name cache -o -name .git "${skip[@]}" \) -prune -o )
set -- "$r"
if find "$1" -maxdepth 4 "${prune[@]}" -type f -name '*.php' -size -8M -print0 2>/dev/null \
     | xargs -0 -r grep -lE -- "$re" 2>/dev/null | head -n 1 | grep -q .; then
  echo hit; exit 0
fi
find "$1" -maxdepth 4 "${prune[@]}" -type f \( -name '*.sqlite' -o -name '*.sqlite3' -o -name '*.db' \) -print 2>/dev/null \
  | while IFS= read -r f; do
      if [[ $(head -c 15 "$f" 2>/dev/null) == "SQLite format 3" ]]; then echo hit; exit 0; fi
    done
exit 0
EOF
)
# One scan per root every 10 minutes: the set is computed several times per
# run (plan, ensure, --upgrade-php's gate), often in subshells, and a scan
# may take seconds.  The cache lives in /run (gone at boot).
PHP_BUILD_SCAN_CACHE=${PHP_BUILD_SCAN_CACHE:-/run/setup-php-sqlite-scan}
_pb_sqlite_scan() { # root
  local root=$1 rc=0 out now hit
  now=$(date +%s)
  hit=$(awk -F'\t' -v r="$root" -v now="$now" '$3 == r && now - $1 < 600 { c = $2 } END { if (c != "") print c }' "$PHP_BUILD_SCAN_CACHE" 2>/dev/null || true)
  if [[ $hit =~ ^[012]$ ]]; then return "$hit"; fi
  if [[ -r $root && -x $root ]]; then
    out=$(timeout "${PHP_BUILD_SCAN_TIMEOUT:-20}" bash -c "$_PB_SQLITE_SCAN" _ "$root" 2>/dev/null) || rc=$?
    if [[ $out == hit* ]]; then rc=0
    elif (( rc == 124 || rc == 137 )); then rc=2
    else rc=1
    fi
  else
    rc=2
  fi
  printf '%s\t%s\t%s\n' "$now" "$rc" "$root" >> "$PHP_BUILD_SCAN_CACHE" 2>/dev/null || true
  return "$rc"
}

# Composer projects (Laravel, Symfony, Lychee, Flarum...) at ROOT or its
# parent (a public/ document root).  Prints the project directory.
_pb_composer_base() { # root
  local r=${1%/} d
  for d in "$r" "${r%/*}"; do
    [[ -n $d && -f $d/composer.json ]] && { printf '%s' "$d"; return 0; }
  done
  return 1
}

# The buildable extensions a Composer project declares it cannot run
# without (1.22.26): "ext-NAME" under "require" in its composer.json and in
# every installed package (vendor/composer/installed.json), never "suggest"
# or "require-dev", and not the packages installed only for development
# (Composer 2's "dev-package-names": a tree installed without --no-dev
# lists phpunit and the like).  A live Lychee (Laravel) lost sodium in its
# minimal build although lcobucci/jwt requires it.  Composer writes
# installed.json pretty-printed (one key per line, a package's "name"
# before its "require"); a one-line object is read as well.  No PHP or jq
# needed (a fresh host has neither).  Left out: names with no source build
# (ldap, xsl...: no source build; php_build_effective_exts refuses them) and
# imagick, which stays opt-in (--php ext=imagick, or kept because the
# serving PHP loads it).
_pb_composer_exts() { # root
  local base f name
  base=$(_pb_composer_base "$1") || return 0
  for f in "$base/composer.json" "$base/vendor/composer/installed.json"; do
    [[ -r $f ]] || continue
    awk '
      FNR == NR {
        if ($0 ~ /"dev-package-names"[[:space:]]*:/) { indev = 1; sub(/.*"dev-package-names"[[:space:]]*:/, "") }
        if (indev) {
          l = $0; e = index(l, "]"); if (e) l = substr(l, 1, e - 1)
          while (match(l, /"[^"]+"/)) { devp[substr(l, RSTART + 1, RLENGTH - 2)] = 1; l = substr(l, RSTART + RLENGTH) }
          if (e) indev = 0
        }
        next
      }
      /"name"[[:space:]]*:[[:space:]]*"/ && !inreq {
        l = $0; sub(/.*"name"[[:space:]]*:[[:space:]]*"/, "", l); sub(/".*/, "", l); cur = l
      }
      /"require"[[:space:]]*:[[:space:]]*\{/ { inreq = 1; sub(/.*"require"[[:space:]]*:[[:space:]]*\{/, "") }
      inreq {
        line = $0; end = index(line, "}")
        if (end) line = substr(line, 1, end - 1)
        while (match(line, /"ext-[A-Za-z0-9_]+"/)) {
          if (!(cur in devp)) print substr(line, RSTART + 5, RLENGTH - 6)
          line = substr(line, RSTART + RLENGTH)
        }
        if (end) inreq = 0
      }' "$f" "$f" 2>/dev/null
  done | tr '[:upper:]' '[:lower:]' | sort -u | while read -r name; do
    [[ $name == imagick ]] && continue
    php_build_ext_buildable "$name" && printf '%s\n' "$name"
  done
  return 0
}

# intl for a Composer project whose own code calls it (1.22.26).  Composer
# rarely lists ext-intl (Laravel's Number helper and Lychee's shop prices
# call NumberFormatter without requiring it), and intl stays out of the
# generic set (ICU doubles the binary), so the project's code is asked:
# its own directories only (not vendor/ or node_modules/), bounded by
# PHP_BUILD_SCAN_TIMEOUT; a scan that times out counts as a use.  A use is
#   - an ext/intl class (global names: an application class of the same
#     name is not told apart) as `Class::` or `new Class`, `\Normalizer::`
#     (fully qualified: Symfony's *Normalizer classes are not it), or an
#     ext/intl function (numfmt_*, datefmt_*, collator_*, grapheme_*,
#     idn_to_*, the locale_* API, ...);
#   - Laravel's Number formatting (format, currency, ... which call
#     NumberFormatter): in a file that names Illuminate\Support\Number
#     (any import alias), or `Number::` in a Blade view (the global alias);
#     an application's own Number class elsewhere is not it.
# SETUP_PHP_INTL_SCAN=0 turns the scan off (intl then only by --php
# ext=intl or a Composer requirement).
_PB_INTL_RE='\b(NumberFormatter|IntlDateFormatter|IntlDatePatternGenerator|IntlCalendar|IntlGregorianCalendar|IntlTimeZone|IntlBreakIterator|IntlRuleBasedBreakIterator|IntlCodePointBreakIterator|IntlChar|Collator|Transliterator|ResourceBundle|Spoofchecker|MessageFormatter|UConverter)::|\bnew[[:space:]]+\\?(NumberFormatter|IntlDateFormatter|IntlDatePatternGenerator|IntlGregorianCalendar|Collator|MessageFormatter|Spoofchecker|ResourceBundle|UConverter)\b|\\Normalizer::|\b(numfmt|datefmt|msgfmt|collator|transliterator|resourcebundle|intlcal|intltz|intlgregcal|normalizer|grapheme)_[a-z_]+[[:space:]]*\(|\bidn_to_(ascii|utf8)[[:space:]]*\(|\blocale_(get_default|set_default|accept_from_http|canonicalize|compose|parse|lookup|filter_matches|get_display_[a-z]+|get_primary_language|get_region|get_script|get_keywords|get_all_variants)[[:space:]]*\('
_PB_NUMBER_FMT='::[[:space:]]*(format|currency|percentage|spell|spellOrdinal|ordinal|fileSize|forHumans|abbreviate|parse|parseInt|parseFloat)[[:space:]]*\('
_PB_INTL_SCAN='
  re=$1 fmt=$2; shift 2
  grep -rqE --include="*.php" -- "$re" "$@" 2>/dev/null && exit 0
  while IFS= read -r -d "" f; do
    grep -qE -- "$fmt" "$f" 2>/dev/null && exit 0
  done < <(grep -rlZE --include="*.php" -- "Illuminate\\\\+Support\\\\+Number\\b" "$@" 2>/dev/null)
  for d; do
    case $d in */resources/views) grep -rqE --include="*.php" -- "\\bNumber$fmt" "$d" 2>/dev/null && exit 0 ;; esac
  done
  exit 1'
_pb_intl_used() { # root
  local base d rc=0
  local -a dirs=()
  [[ ${SETUP_PHP_INTL_SCAN:-1} != 0 ]] || return 1
  base=$(_pb_composer_base "$1") || return 1
  for d in app src lib config routes resources/views; do
    [[ -d $base/$d ]] && dirs+=("$base/$d")
  done
  (( ${#dirs[@]} )) || return 1
  timeout "${PHP_BUILD_SCAN_TIMEOUT:-20}" bash -c "$_PB_INTL_SCAN" _ "$_PB_INTL_RE" "$_PB_NUMBER_FMT" "${dirs[@]}" 2>/dev/null || rc=$?
  (( rc == 0 || rc == 124 || rc == 137 ))
}

_pb_want_file() { printf '%s/%s/exts.want' "$PHP_BUILD_ROOT" "$1"; }

# The set the current build of X.Y was made for (exts.want, else build.info).
_pb_prev_exts() { # X.Y
  local v=$1 f
  [[ -n $v ]] || return 0
  f=$(_pb_want_file "$v")
  if [[ -s $f ]]; then cat "$f"; return 0; fi
  f=$PHP_BUILD_ROOT/$v/build.info
  [[ -f $f ]] && awk -F= '$1 == "exts" { print substr($0, 6); exit }' "$f"
  return 0
}

# The "current build" input of X.Y's set: its own record, plus, when X.Y is
# not the active version, the active version's record.  --upgrade-php builds
# a new series that has no record yet (or a kept older one whose record
# predates what the active build gained since): the target must get the set
# the serving build has (design section 8), or every add-only membership of
# the current build (an earlier --domain app, the bare --php union, a past
# SQLite or Redis detection) would be dropped and the binding gate on the
# candidate's -m would abort the switch after the build.
_pb_prev_union() { # X.Y
  local v=$1 active
  _pb_prev_exts "$v"
  active=$(php_active_version 2>/dev/null || true)
  if [[ -n $active && $active != "$v" ]]; then printf ','; _pb_prev_exts "$active"; fi
  return 0
}

# The effective extension set of X.Y (the active version when omitted), as
# a sorted comma list on stdout.  Inputs, all unioned:
#   base; every (app, root) the host serves: the app's table row,
#   php_upgrade_app_required_extensions (install mode) and the redis rule,
#   sqlite3/pdo_sqlite when the root uses SQLite; "php" roots: the generic
#   set; PHP_BUILD_APPS (--domain app= types being created); PHP_EXT_EXTRA
#   (--php ext=);
#   and the set the current build has (X.Y's record, and the active
#   version's when X.Y is another one: _pb_prev_union): detection only
#   ADDS (R11), so a transient miss (unmounted volume, unreadable config,
#   scan timeout) never shrinks a live build.  PHP_BUILD_EXT_RESET=1 (an explicit --php ext=none
#   / ext=-NAME, or a removed --domain) drops that last input.
# A host with no application and no previous build (a bare --php) gets the
# union of the three applications' sets, today's lean APP_MODULES list, so a
# site dropped in later does not 500.
# Fails (status 1, reason on stderr) when a name has no build path, unless
# SETUP_PHP_ALLOW_MISSING_EXT=1 (dropped with a warning).
php_build_effective_exts() { # [X.Y]
  local ver=${1:-} app root name prev any=0 rc serving_mods="" serving_asked=0
  local -A set=() prevset=() req=() newreq=()
  local -a bad=()
  [[ -n $ver ]] || ver=$(php_active_version 2>/dev/null || true)
  for name in "${PHP_BASE_EXTS[@]}"; do set[$name]=1; done
  prev=$(_pb_prev_union "$ver")
  prev=${prev#,}; prev=${prev%,}
  for name in $(_pb_norm "$prev"); do prevset[$name]=1; done
  while IFS=$'\t' read -r app root; do
    [[ -n $app ]] || continue
    any=1
    for name in $(php_build_app_exts "$app"); do set[${name,,}]=1; req[${name,,}]=1; done
    if [[ $app != php ]] && declare -F php_upgrade_app_required_extensions >/dev/null; then
      for name in $(php_upgrade_app_required_extensions "$app" "$root" install "$ver" 2>/dev/null); do set[${name,,}]=1; req[${name,,}]=1; done
    fi
    if _pb_redis_needed "$app" "$root"; then set[redis]=1; set[igbinary]=1; req[redis]=1; fi
    for name in $(_pb_composer_exts "$root"); do set[$name]=1; req[$name]=1; done
    _pb_intl_used "$root" && { set[intl]=1; req[intl]=1; }
    if [[ $app != php ]]; then
      rc=0; _pb_sqlite_scan "$root" || rc=$?
      case $rc in
        0) set[sqlite3]=1; set[pdo_sqlite]=1 ;;
        2) [[ -n ${prevset[sqlite3]:-} ]] && { set[sqlite3]=1; set[pdo_sqlite]=1; }
           _pb_warn "PHP: SQLite scan of ${root} timed out or was unreadable; keeping the current build's SQLite modules" ;;
      esac
    fi
  done < <(php_build_detect_apps)
  for app in ${PHP_BUILD_APPS:-}; do
    any=1
    for name in $(php_build_app_exts "$app"); do set[${name,,}]=1; req[${name,,}]=1; newreq[${name,,}]=1; done
  done
  for name in $(_pb_norm "${PHP_EXT_EXTRA:-}"); do set[$name]=1; done
  if [[ ${PHP_BUILD_EXT_RESET:-0} != 1 ]]; then
    for name in "${!prevset[@]}"; do set[$name]=1; done
  fi
  if (( ! any )) && [[ -z $prev && -z ${PHP_EXT_EXTRA:-} ]]; then
    for app in wordpress xenforo chevereto; do
      for name in $(php_build_app_exts "$app"); do set[${name,,}]=1; done
    done
  fi
  # Dependencies the build needs spelled out.
  [[ -n ${set[redis]:-} ]] && set[igbinary]=1
  [[ -n ${set[pdo_mysql]:-} || -n ${set[pdo_sqlite]:-} ]] && set[pdo]=1
  [[ -n ${set[mysqli]:-} || -n ${set[pdo_mysql]:-} ]] && set[mysqlnd]=1
  for name in xml xmlreader xmlwriter simplexml dom soap; do [[ -n ${set[$name]:-} ]] && set[libxml]=1; done
  [[ -n ${set[xmlreader]:-} ]] && set[dom]=1
  for name in "${PHP_CORE_EXTS[@]}"; do unset "set[$name]"; done
  for name in "${!set[@]}"; do
    if php_build_ext_buildable_for "$ver" "$name"; then continue; fi
    # Past its series ceiling but wanted only by PHP_EXT_EXTRA or the
    # previous build (e.g. kept from an 8.5 host), not by an application:
    # dropped with a warning instead of failing every build (1.22.3).
    if php_build_ext_buildable "$name" && [[ -z ${req[$name]:-} ]]; then
      _pb_warn "PHP ${ver}: ${name} has no release that builds for this series yet (up to ${PHP_EXT_SERIES_MAX[$name]:-?}); left out (no detected application requires it)"
      unset "set[$name]"
      continue
    fi
    # Wanted by an application, but the PHP that serves the sites now does
    # not load it either (1.22.22): those sites already run without it, so
    # leaving it out changes nothing (e.g. redis on a series above its
    # PHP_EXT_SERIES_MAX while the serving X.Y build runs without it).
    # "Serving" is asked of PHP X.Y itself (our build:
    # php_upgrade_loaded_modules); without an answer (a fresh install,
    # nothing serving X.Y), or when it does load the module, the build
    # still refuses.
    if (( ! serving_asked )); then
      serving_asked=1
      declare -F php_upgrade_loaded_modules >/dev/null 2>&1 \
        && serving_mods=$(php_upgrade_loaded_modules "$ver" 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)
    fi
    # A site being created (--domain app=, PHP_BUILD_APPS) is never waived: it
    # has no current PHP that runs it without the module.
    if php_build_ext_buildable "$name" && [[ -z ${newreq[$name]:-} && -n $serving_mods ]] && ! grep -qxF -- "$name" <<<"$serving_mods"; then
      _pb_warn "PHP ${ver}: ${name} has no release that builds for this series yet (up to ${PHP_EXT_SERIES_MAX[$name]:-?}); left out: the PHP serving the sites now does not load it either"
      unset "set[$name]"
      continue
    fi
    bad+=("$name")
  done
  if (( ${#bad[@]} )); then
    if [[ ${SETUP_PHP_ALLOW_MISSING_EXT:-0} == 1 ]]; then
      _pb_warn "PHP: no source build path for ${bad[*]}${ver:+ on PHP ${ver}}; dropped (SETUP_PHP_ALLOW_MISSING_EXT=1)"
      for name in "${bad[@]}"; do unset "set[$name]"; done
    else
      printf 'PHP: no source build path for: %s%s (buildable: %s)\n' "${bad[*]}" \
        "$(for name in "${bad[@]}"; do [[ -n ${PHP_EXT_SERIES_MAX[$name]:-} ]] && printf ' (%s builds up to PHP %s)' "$name" "${PHP_EXT_SERIES_MAX[$name]}"; done)" \
        "${PHP_BUILDABLE_EXTS[*]}" >&2
      return 1
    fi
  fi
  printf '%s\n' "${!set[@]}" | sort | paste -sd, -
}

# Build guard (R8): every requirement of every detected (app, root) must be
# in SET.  Prints the missing "app|root|ext" lines; status 1 when any.
php_build_requirements_missing() { # set-csv [X.Y]
  local s=",$1," ver=${2:-} app root name rc=0
  [[ ${SETUP_PHP_ALLOW_MISSING_EXT:-0} == 1 ]] && return 0
  while IFS=$'\t' read -r app root; do
    [[ -n $app && $app != php ]] || continue
    for name in $(php_upgrade_app_required_extensions "$app" "$root" install "$ver" 2>/dev/null); do
      name=${name,,}
      [[ $s == *",$name,"* ]] && continue
      printf '%s|%s|%s\n' "$app" "$root" "$name"; rc=1
    done
  done < <(php_build_detect_apps)
  return "$rc"
}

# --php ext=LIST: names add to PHP_EXT_EXTRA (persisted), -NAME removes one,
# none clears it, minimal keeps only imagick.  Removals set
# PHP_BUILD_EXT_RESET=1 so the next build may shrink.  Unknown names are
# refused before anything changes.
php_build_ext_option() { # list
  local list=${1,,} name cur
  local -A extra=()
  for name in $(_pb_norm "${PHP_EXT_EXTRA:-}"); do extra[$name]=1; done
  if [[ $list == none ]]; then
    extra=(); PHP_BUILD_EXT_RESET=1
  else
    for name in ${list//,/ }; do
      [[ -n $name ]] || continue
      # minimal (1.22.15): back to what the detected applications need.
      # Every extra goes except imagick (only ever there by operator
      # choice); names after it in the list are added on top.
      if [[ $name == minimal ]]; then
        local keep_imagick=${extra[imagick]:-}
        extra=()
        [[ -n $keep_imagick ]] && extra[imagick]=1
        PHP_BUILD_EXT_RESET=1
        continue
      fi
      if [[ $name == -* ]]; then
        unset "extra[${name#-}]"; PHP_BUILD_EXT_RESET=1
        continue
      fi
      php_build_ext_buildable "$name" || { printf 'PHP: --php ext=%s is not buildable from source (buildable: %s)\n' "$name" "${PHP_BUILDABLE_EXTS[*]}" >&2; return 1; }
      extra[$name]=1
    done
  fi
  cur=$( (( ${#extra[@]} )) && printf '%s\n' "${!extra[@]}" | sort | paste -sd, - || true)
  PHP_EXT_EXTRA=$cur
  export PHP_EXT_EXTRA PHP_BUILD_EXT_RESET
  persist_tuning_var PHP_EXT_EXTRA "$cur"
  _pb_note "PHP: PHP_EXT_EXTRA=${cur:-(none)} persisted in /etc/default/setup-tuning"
  return 0
}

# ---------------------------------------------------------------------------
# Versions, paths, the active version
# ---------------------------------------------------------------------------
php_cli_bin() { printf '%s/%s/bin/php' "$PHP_BUILD_ROOT" "$1"; }
php_fpm_bin() { printf '%s/%s/sbin/php-fpm' "$PHP_BUILD_ROOT" "$1"; }

# Versions with a build (php-fpm, the CLI and build.info).  Never runs a PHP
# binary (a CLI built for the previous CPU would SIGILL during a CPU change,
# R60).
php_build_installed_versions() {
  local d v
  for d in "$PHP_BUILD_ROOT"/[0-9]*.[0-9]*; do
    v=${d##*/}
    _pb_valid_ver "$v" || continue
    [[ -x $d/sbin/php-fpm && -x $d/bin/php && -f $d/build.info ]] || continue
    printf '%s\n' "$v"
  done | sort -V
}

# The one version that serves (/etc/php/setup-active), else the only
# installed one.  Empty when there is none.
php_active_version() {
  local v="" n
  [[ -s $PHP_ACTIVE_FILE ]] && v=$(tr -d '[:space:]' < "$PHP_ACTIVE_FILE")
  if _pb_valid_ver "$v" && [[ -x $(php_fpm_bin "$v") ]]; then printf '%s' "$v"; return 0; fi
  n=$(php_build_installed_versions)
  [[ -n $n && $(wc -l <<<"$n") -eq 1 ]] && printf '%s' "$n"
  return 0
}

php_active_set() { # X.Y
  local tmp
  install -d -m 755 "${PHP_ACTIVE_FILE%/*}"
  tmp="${PHP_ACTIVE_FILE}.tmp.$$"
  printf '%s\n' "$1" > "$tmp" && chmod 644 "$tmp" && mv -f "$tmp" "$PHP_ACTIVE_FILE"
}

# Newest released PHP series on php.net ("8.5"), and the newest release of a
# series ("8.5.3"; empty when php.net/GitHub list none).  The checkout's
# tool answers before anything is installed.
_pb_tool() {
  if [[ -n ${SCRIPT_DIR:-} && -f ${SCRIPT_DIR}/tools/php-build.sh ]]; then printf '%s' "${SCRIPT_DIR}/tools/php-build.sh"
  else printf '%s' "$PHP_BUILD_TOOL"; fi
}
php_build_latest_series() { bash "$(_pb_tool)" series 2>/dev/null || true; }
php_build_release() { bash "$(_pb_tool)" release "$1" 2>/dev/null || true; }

# php-fpm -t of the live /etc/php tree, exactly as the unit starts it: -y,
# -c and PHP_INI_SCAN_DIR (replacing any inherited value: the compiled scan
# dir is the CLI's).  Fails on "Unable to load"/"already loaded" warnings
# and when OPcache is missing.  Output on stdout.
php_fpm_test() { # X.Y
  local ver=$1 e=$PHP_BUILD_ETC/$1/fpm bin out rc=0
  bin=$(php_fpm_bin "$ver")
  [[ -x $bin ]] || { printf 'no compiled php-fpm for PHP %s (%s)\n' "$ver" "$bin"; return 1; }
  out=$(PHP_INI_SCAN_DIR=$e/conf.d "$bin" "${PHP_FPM_PROBE_INI[@]}" -t -y "$e/php-fpm.conf" -c "$e/php.ini" 2>&1) || rc=$?
  out+=$'\n'$(PHP_INI_SCAN_DIR=$e/conf.d "$bin" "${PHP_FPM_PROBE_INI[@]}" -c "$e/php.ini" -m 2>&1 || true)
  printf '%s\n' "$out"
  (( rc == 0 )) || return 1
  if grep -qiE 'unable to load|already loaded|cannot load|PHP (Warning|Fatal)' <<<"$out"; then return 1; fi
  grep -qx 'Zend OPcache' <<<"$out" || { printf 'OPcache is not loaded with %s\n' "$e"; return 1; }
  return 0
}

# ---------------------------------------------------------------------------
# Support files, units, tmpfiles
# ---------------------------------------------------------------------------
_pb_install_if_changed() { # mode src dst
  [[ -f $2 ]] || return 1
  cmp -s "$2" "$3" 2>/dev/null && return 0
  install -m "$1" "$2" "$3.tmp.$$" && mv -f "$3.tmp.$$" "$3"
}

# Write TEXT to FILE (atomic, through a temp file in the same directory, so
# an existing symlink is replaced, never written through).  Status 0 when
# the file changed.
_pb_write() { # file mode text
  local f=$1 mode=$2 text=$3
  if [[ -f $f && ! -L $f ]] && [[ $(cat "$f") == "$text" ]]; then return 1; fi
  install -d -m 755 "${f%/*}"
  printf '%s\n' "$text" > "$f.tmp.$$" && chmod "$mode" "$f.tmp.$$" && mv -f "$f.tmp.$$" "$f"
  PHP_BUILD_CHANGED=1
  return 0
}

php_build_install_support() {
  local unit tmpf
  [[ -f ${SCRIPT_DIR:-}/tools/php-build.sh && -f ${SCRIPT_DIR:-}/tools/build-common.sh ]] \
    || { _pb_warn "PHP build: tools/php-build.sh or tools/build-common.sh is missing from this checkout"; return 1; }
  install -d -m 755 "$PHP_BUILD_ROOT" "$PHP_BUILD_TEMPLATES"
  install -d -m 750 "$PHP_BUILD_LOG_DIR"
  # build-common.sh before the tool: a new tool needs the new helpers
  # (cpu_fingerprint_matches, 1.22.4) and the new build-common.sh still
  # serves the old tool, so this order has no window where the unit's
  # ExecStartPre misreads a missing helper as a CPU change.
  _pb_install_if_changed 644 "${SCRIPT_DIR}/tools/build-common.sh" "$PHP_BUILD_COMMON_FILE" || return 1
  # The PGO training harness (1.22.48), sourced by the tool: before it too.
  _pb_install_if_changed 644 "${SCRIPT_DIR}/tools/php-pgo.sh" "$PHP_BUILD_PGO_FILE" || return 1
  _pb_install_if_changed 755 "${SCRIPT_DIR}/tools/php-build.sh" "$PHP_BUILD_TOOL" || return 1
  _pb_install_if_changed 644 "${SCRIPT_DIR}/lib/php-build.sh" "$PHP_BUILD_LIB_FILE" || return 1
  # The versions file beside setup.sh is the source of truth; the installed
  # copy is what the rebuild unit and the CPU chain build from.
  _pb_install_if_changed 644 "${SCRIPT_DIR}/php-build.conf" "$PHP_BUILD_CONF_FILE" || true
  _pb_install_if_changed 644 "${SCRIPT_DIR}/configs/php/www.conf" "$PHP_BUILD_TEMPLATES/www.conf" || true
  _pb_install_if_changed 644 "${SCRIPT_DIR}/configs/php/custom_dan.ini" "$PHP_BUILD_TEMPLATES/custom_dan.ini" || true
  unit=$(php_build_rebuild_unit_text)
  if _pb_write "$PHP_BUILD_REBUILD_UNIT" 644 "$unit"; then systemctl daemon-reload 2>/dev/null || true; fi
  tmpf=$(php_build_tmpfiles_text)
  _pb_write "$PHP_BUILD_TMPFILES" 644 "$tmpf" || true
  # The CPU-change chain is shared by every compiled component
  # (lib/nginx-build.sh): a host with PHP and no compiled nginx needs it
  # too, or a CPU change leaves PHP down for good.
  setup_build_install_shared_units || true
  return 0
}

php_build_rebuild_unit_text() {
  cat <<EOF
${PHP_BUILD_UNIT_MARK}: rebuild PHP %i from source (started by hand:
# systemctl start setup-php-build@X.Y; 1.22.73: nothing starts it on a
# schedule).  The running build serves until the new one passed verify.
[Unit]
Description=Rebuild PHP %i from source (setup.sh)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=${PHP_BUILD_TOOL} rebuild %i
Nice=10
IOSchedulingClass=idle
OOMScoreAdjust=900
TimeoutStartSec=6h
EOF
}

# /run/php is the unit's RuntimeDirectory (root 0755, kept across restarts
# for the shared socket); tmpfiles re-creates it at boot for nginx's first
# connection attempts.  root, not www-data as design section 3 first said:
# RuntimeDirectory= chowns /run/php to the unit user (root) on every start,
# so a www-data line here would flip the owner at each boot.  The socket
# itself is www-data 0660 (listen.owner/listen.mode), as with Sury.  The sessions directory belongs to the www pool's
# user: PHP's own GC (gc_probability=1) must be able to list it, which
# Debian's root 1733 directory never allowed (Debian used a cron/timer).
php_build_tmpfiles_text() {
  cat <<EOF
${PHP_BUILD_MARK/;/#}: PHP runtime and session directories.
d /run/php 0755 root root -
d /var/lib/php 0755 root root -
d ${PHP_SESSION_DIR} 0700 www-data www-data -
EOF
}

php_build_unit_text() { # X.Y
  local ver=$1 e="${PHP_BUILD_ETC}/$1/fpm"
  cat <<EOF
${PHP_BUILD_UNIT_MARK}: PHP ${ver} FastCGI Process Manager compiled
# from source (${PHP_BUILD_ROOT}/${ver}).  Only the active version
# (${PHP_ACTIVE_FILE}) is enabled: it owns ${PHP_FPM_SOCKET}.
[Unit]
Description=The PHP ${ver} FastCGI Process Manager (compiled by setup.sh)
Documentation=man:php-fpm(8)
After=network.target

[Service]
Type=notify
PIDFile=/run/php/php${ver}-fpm.pid
Environment=PHP_INI_SCAN_DIR=${e}/conf.d
# CPU gate (a CPU change keeps the unit down until setup-build-cpu.service
# rebuilt it), missing managed files restored, php-fpm -t without warnings.
ExecStartPre=${PHP_BUILD_TOOL} pre ${ver}
ExecStart=${PHP_BUILD_ROOT}/${ver}/sbin/php-fpm --nodaemonize --fpm-config ${e}/php-fpm.conf -c ${e}/php.ini
ExecReload=/bin/kill -USR2 \$MAINPID
RuntimeDirectory=php
RuntimeDirectoryPreserve=yes
LimitNOFILE=$(nofile_unit php 2>/dev/null || printf 524288)
LimitCORE=0
# Stop gracefully: on SIGQUIT the workers finish their request and close
# their persistent MariaDB connections.  SIGTERM killed them mid-connection
# and MariaDB logged one "Aborted connection" per worker holding one (12 per
# restart for XenForo's p:localhost); same restart time (244 ms measured).
KillSignal=SIGQUIT
# A busy worker must not hold systemd in "deactivating" for 90 s.
TimeoutStopSec=15
# PHP-FPM writes its central logs below /var/www/logs.
UMask=0027

[Install]
WantedBy=multi-user.target
EOF
}

# A bare php-fpmX.Y at a shell behaves like the unit: FPM's php.ini and
# scan dir (an operator's exported PHP_INI_SCAN_DIR for the CLI must not
# change what FPM loads) and its php-fpm.conf.
php_build_fpm_wrapper_text() { # X.Y
  local ver=$1 e="${PHP_BUILD_ETC}/$1/fpm"
  cat <<EOF
#!/bin/sh
${PHP_BUILD_UNIT_MARK}: php-fpm ${ver} with the unit's configuration.
case " \$* " in *" -c "*|*" -n "*|*" --php-ini "*|*" --no-php-ini "*) ;; *) set -- -c ${e}/php.ini "\$@" ;; esac
case " \$* " in *" -y "*|*" --fpm-config "*) ;; *) set -- -y ${e}/php-fpm.conf "\$@" ;; esac
PHP_INI_SCAN_DIR=${e}/conf.d
export PHP_INI_SCAN_DIR
exec ${PHP_BUILD_ROOT}/${ver}/sbin/php-fpm "\$@"
EOF
}

_pb_backup_dir() { # name -> created path
  local d="${PHP_BUILD_BACKUP_DIR}/$1"
  install -d -m 700 "$PHP_BUILD_BACKUP_DIR" "$d"
  printf '%s' "$d"
}

# Our unit file.  An operator's own drop-in stays.
php_build_unit_write() { # X.Y
  local ver=$1 f
  f="${PHP_BUILD_UNIT_DIR}/php${ver}-fpm.service"
  if _pb_write "$f" 644 "$(php_build_unit_text "$ver")"; then PHP_BUILD_UNIT_CHANGED=1; fi
  systemctl daemon-reload 2>/dev/null || true
}

php_build_unit_is_ours() { # X.Y
  grep -qF "$PHP_BUILD_UNIT_MARK" "${PHP_BUILD_UNIT_DIR}/php$1-fpm.service" 2>/dev/null
}

# ---------------------------------------------------------------------------
# Links (R2.1, R6)
# ---------------------------------------------------------------------------
# Atomic symlink DST -> SRC; never replaces a regular file.
_pb_symlink() { # src dst
  local src=$1 dst=$2
  [[ -e $dst && ! -L $dst ]] && return 1
  [[ -L $dst && $(readlink "$dst") == "$src" ]] && return 0
  install -d -m 755 "${dst%/*}"
  ln -sfn "$src" "$dst.tmp.$$" && mv -Tf "$dst.tmp.$$" "$dst"
}

# A path in /usr/bin may be ours only when no package owns it (dpkg -S) and,
# for php, no alternatives link manages it (a package's php-cli would
# otherwise fight over it).  Until then, the /usr/local links serve.
PHP_BUILD_ALT_LINK=${PHP_BUILD_ALT_LINK:-/etc/alternatives/php}
_pb_usr_free() { # path
  local p=$1
  if command -v dpkg >/dev/null 2>&1 && dpkg -S "$p" >/dev/null 2>&1; then return 1; fi
  [[ ${p##*/} == php ]] && { [[ -e $PHP_BUILD_ALT_LINK || -L $PHP_BUILD_ALT_LINK ]]; } && return 1
  [[ -e $p && ! -L $p ]] && return 1
  return 0
}

# Links for X.Y: /usr/local/bin/phpX.Y, the /usr/local/sbin/php-fpmX.Y
# wrapper, and for the active version /usr/local/bin/php (always, also while
# dpkg still owns /usr/bin/php: php_cli_path falls back to it).
# /usr/bin/phpX.Y and /usr/bin/php (cron's PATH has no /usr/local/bin) only
# where dpkg no longer owns the path and, for /usr/bin/php, while no "php"
# alternatives group exists (_pb_usr_free).  Plain symlinks: the
# CLI has no CPU gate (accepted risk R60: until the CPU chain finishes after
# a hardware change, a cron run can hit SIGILL; operators never change
# CPUs).  Idempotent; --upgrade-php (php_upgrade_set_active) reruns it
# after every switch.
php_build_links() { # X.Y
  local ver=$1 cli wrap rc=0
  cli=$(php_cli_bin "$ver")
  [[ -x $cli ]] || return 1
  _pb_symlink "$cli" "${PHP_BUILD_LINK_BIN}/php${ver}" || rc=1
  wrap="${PHP_BUILD_LINK_SBIN}/php-fpm${ver}"
  if [[ ! -e $wrap || -L $wrap ]] || grep -qF "$PHP_BUILD_UNIT_MARK" "$wrap" 2>/dev/null; then
    _pb_write "$wrap" 755 "$(php_build_fpm_wrapper_text "$ver")" || true
  fi
  _pb_usr_free "${PHP_BUILD_USR_BIN}/php${ver}" && { _pb_symlink "$cli" "${PHP_BUILD_USR_BIN}/php${ver}" || rc=1; }
  if [[ $(php_active_version) == "$ver" ]]; then
    _pb_symlink "$cli" "${PHP_BUILD_LINK_BIN}/php" || rc=1
    _pb_usr_free "${PHP_BUILD_USR_BIN}/php" && { _pb_symlink "$cli" "${PHP_BUILD_USR_BIN}/php" || rc=1; }
  fi
  return "$rc"
}

# Remove a link only when it points into our root (never an operator's).
_pb_unlink_ours() { # path
  local p=$1 t
  [[ -L $p ]] || { [[ -f $p ]] && grep -qF "$PHP_BUILD_UNIT_MARK" "$p" 2>/dev/null && rm -f "$p"; return 0; }
  t=$(readlink "$p")
  [[ $t == "$PHP_BUILD_ROOT"/* ]] && rm -f "$p"
  return 0
}

# ---------------------------------------------------------------------------
# /etc/php/X.Y layout
# ---------------------------------------------------------------------------
# php.ini-production of X.Y: installed by the build, or still staged.
_pb_ini_production() { # X.Y
  local f
  for f in "$PHP_BUILD_ROOT/$1/share/php.ini-production" "$PHP_BUILD_ROOT/$1/staging/share/php.ini-production"; do
    [[ -f $f ]] && { printf '%s' "$f"; return 0; }
  done
  return 1
}

php_build_php_ini_text() { # X.Y fpm|cli
  local ver=$1 sapi=$2 prod
  prod=$(_pb_ini_production "$ver") || return 1
  printf '%s: PHP %s %s php.ini = php.ini-production\n' "$PHP_BUILD_MARK" "$ver" "$sapi"
  printf '; of this release plus the settings at the end.  Local settings belong in\n'
  printf '; conf.d/*.ini (custom_dan.ini, zz-setup-optimize.ini, your own files).\n\n'
  cat "$prod"
  printf '\n; ---- setup.sh ----\n[Session]\n'
  printf '; PHP collects expired sessions itself (gc_probability=1/gc_divisor=1000\n'
  printf '; above); the directory belongs to the www pool user (0700).\n'
  printf 'session.save_path = "%s"\n' "$PHP_SESSION_DIR"
  if [[ $sapi == cli ]]; then
    printf '[PHP]\n; As Debian'"'"'s CLI php.ini: wp-cli, composer and XenForo cmd.php jobs.\nmemory_limit = -1\n'
  fi
}

# log_level (1.22.93): warning, the level at which FPM reports a worker that was
# ended by a signal (a crash) and a slow request.  A full static pool logs no
# line; watch the listen queue in the FPM status instead.  At "error" a
# crash left no trace here, only a kernel line.
php_build_fpm_conf_text() { # X.Y
  local ver=$1
  cat <<EOF
${PHP_BUILD_MARK}: PHP ${ver} FPM global settings.
; Pools live in pool.d/*.conf ([www] comes from configs/php/www.conf).
[global]
pid = /run/php/php${ver}-fpm.pid
error_log = /var/www/logs/php/php-fpm.log
log_level = warning

emergency_restart_threshold = 100
emergency_restart_interval = 1m
process_control_timeout = 10s

rlimit_files = ${NOFILE_PHP_RLIMIT_FILES:-524288}
rlimit_core = 0

include = ${PHP_BUILD_ETC}/${ver}/fpm/pool.d/*.conf
EOF
}

php_build_opcache_ini_text() { # X.Y
  printf '%s: OPcache before PHP 8.5 is a shared module of\n; this build (compiled in from 8.5).  Settings: conf.d/zz-setup-optimize.ini.\nzend_extension=%s\n' \
    "$PHP_BUILD_MARK" "$PHP_BUILD_ROOT/$1/lib/opcache.so"
}

# Keys of a managed www.conf that the tuner or the operator owns: kept when
# the file is rewritten from a newer template (listen also carries the
# operator's TCP listener, R24).
# Bracket expressions, not backslashes: awk -v expands escapes ("\." warned
# on every --optimize and matched any character; 1.22.52).
PHP_BUILD_POOL_KEEP_RE='^(user|group|listen([.].*)?|pm([.].*)?|slowlog|access[.].*)$'

# The [www] pool from TEMPLATE, keeping the KEEP keys of CURRENT and every
# directive CURRENT has that the template does not (the session and
# open_basedir lines, an access log, a status path).
php_build_pool_merge() { # template current
  awk -v keep="$PHP_BUILD_POOL_KEEP_RE" '
    function key(l,   k) { k = l; sub(/=.*/, "", k); gsub(/[[:space:]]/, "", k); return k }
    function val(l,   v) { v = l; sub(/^[^=]*=/, "", v); return v }
    FNR == NR {
      if ($0 ~ /^[[:space:]]*\[/) { s = $0; gsub(/^[[:space:]]*\[|\].*$/, "", s); next }
      if (s != "www" || $0 ~ /^[[:space:]]*[;#]/ || $0 !~ /=/) next
      k = key($0); if (!(k in cur)) order[++n] = k
      cur[k] = $0; next
    }
    $0 !~ /^[[:space:]]*[;#]/ && $0 ~ /=/ && $0 !~ /^[[:space:]]*\[/ {
      k = key($0); intpl[k] = 1
      if ((k in cur) && k ~ keep) { print cur[k]; next }
    }
    { print }
    END {
      for (i = 1; i <= n; i++) if (!(order[i] in intpl)) { if (!hdr) { print ""; print "; Kept from the previous www.conf"; hdr = 1 } print cur[order[i]] }
    }' "$2" "$1"
}

# A managed file: written when absent, ours, or (once backed up) a package's
# or an earlier hand-made one.  Status 0 when it changed.
_pb_write_managed() { # X.Y file text
  local ver=$1 f=$2 text=$3 b
  if [[ -f $f ]] && ! head -n 1 "$f" | grep -qF "$PHP_BUILD_MARK"; then
    b=$(_pb_backup_dir "php-${ver}-replaced")
    [[ -e $b/${f//\//_} ]] || cp -a "$f" "$b/${f//\//_}"
  fi
  _pb_write "$f" 644 "$text"
}

# conf.d holds settings only.  An operator's .ini stays, with its
# extension=/zend_extension= lines commented out under the marker
# "; setup-1.22-off: " (the static build has every extension compiled in; a
# .so line prints "Unable to load" on every start and cron run).  Our
# 00-setup-opcache.ini is the only extension line kept.  Rewrites go through
# a temp file and mv, so a symlink to an operator file becomes a regular
# copy instead of being written through.  Runs on every layout.

php_confd_convert() { # X.Y
  local ver=$1 e=$PHP_BUILD_ETC/$1 sapi d f base tmp
  for sapi in fpm cli; do
    d=$e/$sapi/conf.d
    [[ -d $d ]] || continue
    for f in "$d"/*; do
      base=${f##*/}
      [[ -f $f && $base == *.ini && $base != 00-setup-opcache.ini ]] || continue
      grep -qE '^[[:space:]]*(zend_)?extension[[:space:]]*=' "$f" || continue
      tmp="$d/.${base}.tmp.$$"
      if sed -E "s/^([[:space:]]*(zend_)?extension[[:space:]]*=)/${PHP_BUILD_OFF_MARK}\\1/" "$f" > "$tmp"; then
        chmod --reference="$f" "$tmp" 2>/dev/null || chmod 644 "$tmp"
        mv -f "$tmp" "$f"
        PHP_BUILD_CHANGED=1
      else
        rm -f "$tmp"
      fi
    done
  done
  return 0
}

# Pools that run as another user than www-data and keep sessions in files
# without a save_path of their own get /var/lib/php/sessions-<user> (0700,
# that user) as php_admin_value in the pool; an open_basedir of that pool
# gets the directory appended.  A value the operator set is never touched
# (R85/R93).  setup-php-pools.conf (tmpfiles) is then rebuilt from every
# such directive of every version's pools, so a removed pool loses its line.
php_build_session_pools() { # X.Y
  local ver=$1 pool sect user group sp handler dir tmp v lines="" seen_users=" "
  for pool in "$PHP_BUILD_ETC/$ver"/fpm/pool.d/*.conf; do
    [[ -f $pool ]] || continue
    while IFS='|' read -r sect user group sp handler _; do
      [[ -n $sect && -n $user && $user != www-data && $user != *'$'* ]] || continue
      [[ -z $sp ]] || continue
      [[ -z $handler || $handler == files ]] || continue
      dir="${PHP_SESSION_DIR}-${user}"
      tmp="${pool%/*}/.${pool##*/}.tmp.$$"
      if awk -v sect="$sect" -v dir="$dir" '
          function flush() { if (insec && !added) { print "php_admin_value[session.save_path] = " dir; added = 1 } }
          /^[[:space:]]*\[/ { flush(); t = $0; gsub(/^[[:space:]]*\[|\][[:space:]]*([;#].*)?$/, "", t); insec = (t == sect); if (insec) added = 0 }
          insec && /^[[:space:]]*php(_admin)?_value\[open_basedir\][[:space:]]*=/ && index($0, dir) == 0 {
            if ($0 ~ /"[[:space:]]*$/) sub(/"[[:space:]]*$/, ":" dir "\""); else { sub(/[[:space:]]*$/, ""); $0 = $0 ":" dir } }
          { print }
          END { flush() }' "$pool" > "$tmp"; then
        chmod --reference="$pool" "$tmp" 2>/dev/null || chmod 644 "$tmp"
        mv -f "$tmp" "$pool"
        _pb_note "PHP ${ver}: pool [${sect}] runs as ${user}: its sessions live in ${dir}"
        PHP_BUILD_CHANGED=1
      else
        rm -f "$tmp"
      fi
    done < <(awk '
      function out() { if (sect != "" && sect != "global") print sect "|" user "|" group "|" sp "|" h "|" obd }
      /^[[:space:]]*[;#]/ { next }
      /^[[:space:]]*\[[^]]+\]/ { out(); sect = $0; gsub(/^[[:space:]]*\[|\].*$/, "", sect); user = group = sp = h = obd = ""; next }
      /=/ { k = $0; sub(/=.*/, "", k); gsub(/[[:space:]]/, "", k); v = $0; sub(/^[^=]*=/, "", v); gsub(/^[[:space:]"]+|[[:space:]"]+$/, "", v)
            if (k == "user") user = v; else if (k == "group") group = v
            else if (k ~ /^php(_admin)?_value\[session\.save_path\]$/) sp = v
            else if (k ~ /^php(_admin)?_value\[session\.save_handler\]$/) h = v
            else if (k ~ /^php(_admin)?_value\[open_basedir\]$/) obd = v }
      END { out() }' "$pool")
  done
  for v in $( { php_build_installed_versions; printf '%s\n' "$ver"; } | sort -Vu); do
    for pool in "$PHP_BUILD_ETC/$v"/fpm/pool.d/*.conf; do
      [[ -f $pool ]] || continue
      while IFS= read -r dir; do
        user=${dir#"${PHP_SESSION_DIR}"-}
        [[ -n $user && $seen_users != *" $user "* ]] || continue
        seen_users+="$user "
        group=$(id -gn "$user" 2>/dev/null || printf '%s' "$user")
        lines+="d ${dir} 0700 ${user} ${group} -"$'\n'
      done < <(sed -nE "s|^[[:space:]]*php_admin_value\[session\.save_path\][[:space:]]*=[[:space:]]*(${PHP_SESSION_DIR}-[A-Za-z0-9._-]+)[[:space:]]*$|\1|p" "$pool")
    done
  done
  if [[ -n $lines ]]; then
    _pb_write "$PHP_BUILD_TMPFILES_POOLS" 644 "${PHP_BUILD_MARK/;/#}: session directories of pools that run as other users.
${lines%$'\n'}" || true
  else
    rm -f "$PHP_BUILD_TMPFILES_POOLS"
  fi
  return 0
}

# Apply tmpfiles now (not only at boot) and check the sessions directory.
php_build_tmpfiles_apply() {
  local -a f=("$PHP_BUILD_TMPFILES")
  [[ -f $PHP_BUILD_TMPFILES_POOLS ]] && f+=("$PHP_BUILD_TMPFILES_POOLS")
  systemd-tmpfiles --create "${f[@]}" >/dev/null 2>&1 || true
  if [[ $(stat -c '%U:%G %a' "$PHP_SESSION_DIR" 2>/dev/null) != "www-data:www-data 700" ]]; then
    _pb_warn "PHP: ${PHP_SESSION_DIR} is not www-data:www-data 0700 after systemd-tmpfiles ($(stat -c '%U:%G %a' "$PHP_SESSION_DIR" 2>/dev/null || echo missing))"
    return 1
  fi
  return 0
}

# Managed copy of /etc/php/X.Y for `php-build.sh pre` (R16): a purge or a
# crash between a purge and the re-lay must not leave the unit without
# php-fpm.conf or php.ini.  Regular files only.
php_build_golden_refresh() { # X.Y
  local ver=$1 src="${PHP_BUILD_ETC}/$1" gold="${PHP_BUILD_ROOT}/$1/etc-golden"
  [[ -d $src/fpm && -d ${PHP_BUILD_ROOT}/$ver ]] || return 0
  rm -rf "$gold.new"; install -d -m 700 "$gold.new"
  ( cd "$src" && find fpm cli -type f \( -name '*.ini' -o -name '*.conf' \) -print0 2>/dev/null \
      | while IFS= read -r -d '' f; do install -d -m 755 "$gold.new/${f%/*}"; cp -p "$f" "$gold.new/$f"; done ) || true
  rm -rf "$gold"; mv "$gold.new" "$gold"
}

# Write /etc/php/X.Y for the compiled build:
#   php-fpm.conf (ours), {fpm,cli}/php.ini (php.ini-production of the
#   version + session path; the CLI also memory_limit=-1), conf.d converted
#   (php_confd_convert) plus 00-setup-opcache.ini before 8.5 (removed from
#   8.5: never carried from another version, R56), custom_dan.ini (fpm),
#   pool.d/www.conf when absent or ours (marker line: rewritten from the
#   template keeping the tuner's keys); a pool without the marker (an
#   operator's) is adopted as it is (the tuner normalises the managed keys),
#   per-user session dirs, tmpfiles, the unit and the links.
php_build_layout() { # X.Y
  local ver=$1 how=fresh e text tpl sapi frag pool
  _pb_valid_ver "$ver" || { _pb_warn "php_build_layout: bad version '${ver}'"; return 1; }
  e=$PHP_BUILD_ETC/$ver
  _pb_ini_production "$ver" >/dev/null || { _pb_warn "PHP ${ver}: no build (php.ini-production missing); build first"; return 1; }
  compgen -G "$e/fpm/pool.d/*.conf" >/dev/null && how=adopt
  install -d -m 755 "$e/fpm/conf.d" "$e/fpm/pool.d" "$e/cli/conf.d"
  php_confd_convert "$ver"
  for sapi in fpm cli; do
    text=$(php_build_php_ini_text "$ver" "$sapi") || return 1
    _pb_write_managed "$ver" "$e/$sapi/php.ini" "$text" || true
    frag="$e/$sapi/conf.d/00-setup-opcache.ini"
    if _pb_ver_ge "$ver" 8.5; then
      [[ -e $frag || -L $frag ]] && { rm -f "$frag"; PHP_BUILD_CHANGED=1; }
    else
      _pb_write "$frag" 644 "$(php_build_opcache_ini_text "$ver")" || true
    fi
  done
  _pb_write_managed "$ver" "$e/fpm/php-fpm.conf" "$(php_build_fpm_conf_text "$ver")" || true
  # www.conf: written when absent; rewritten from the template when it is
  # ours (first line PHP_BUILD_MARK), keeping the tuner's and operator's
  # keys (php_build_pool_merge), so a template change reaches every host.
  # A pool without the marker (an operator's) is adopted as it is: the tuner
  # normalises the managed keys.
  pool="$e/fpm/pool.d/www.conf"
  if [[ ! -f $pool ]] || { [[ ! -L $pool ]] && head -n 1 "$pool" | grep -qF "$PHP_BUILD_MARK"; }; then
    tpl=${SCRIPT_DIR:-}/configs/php/www.conf
    [[ -f $tpl ]] || tpl=$PHP_BUILD_TEMPLATES/www.conf
    [[ -f $tpl ]] || { _pb_warn "PHP ${ver}: pool template configs/php/www.conf not found"; return 1; }
    if [[ -f $pool ]]; then
      text=$(php_build_pool_merge "$tpl" "$pool") || { _pb_warn "PHP ${ver}: could not merge ${pool} with the template; left as it is"; text=""; }
      [[ -z $text ]] || _pb_write "$pool" 644 "$text" || true
    else
      _pb_write "$pool" 644 "$(cat "$tpl")" || true
    fi
  fi
  if declare -F sync_php_ini_template >/dev/null; then
    sync_php_ini_template "$ver" || true
  elif [[ ! -f $e/fpm/conf.d/custom_dan.ini ]]; then
    if [[ -f ${SCRIPT_DIR:-}/configs/php/custom_dan.ini ]]; then install -m 644 "${SCRIPT_DIR}/configs/php/custom_dan.ini" "$e/fpm/conf.d/custom_dan.ini"
    elif [[ -f $PHP_BUILD_TEMPLATES/custom_dan.ini ]]; then install -m 644 "$PHP_BUILD_TEMPLATES/custom_dan.ini" "$e/fpm/conf.d/custom_dan.ini"
    fi
  fi
  # php-fpm.conf and www.conf log below /var/www/logs/php: FPM refuses to
  # start when the directory is missing.
  if declare -F ensure_log_dirs >/dev/null; then ensure_log_dirs; else install -d -m 755 /var/www/logs/php; fi
  php_build_session_pools "$ver"
  _pb_write "$PHP_BUILD_TMPFILES" 644 "$(php_build_tmpfiles_text)" || true
  php_build_tmpfiles_apply || true
  php_build_unit_write "$ver"
  php_build_links "$ver" || _pb_warn "PHP ${ver}: some links could not be written (an existing file is in the way)"
  php_build_golden_refresh "$ver"
  _pb_note "PHP ${ver}: /etc/php/${ver} laid out for the compiled build (${how})"
  return 0
}

# ---------------------------------------------------------------------------
# Build / activate
# ---------------------------------------------------------------------------
# The build is current (the tool's `check`).  PHP_BUILD_CHECK_OUT says why
# not.  A version that cannot be looked up (offline) counts as current.
PHP_BUILD_CHECK_OUT=""
php_build_current() { # X.Y
  local ver=$1 rc=0
  PHP_BUILD_CHECK_OUT=""
  [[ -f $PHP_BUILD_ROOT/$ver/build.info && -x $(php_fpm_bin "$ver") ]] || { PHP_BUILD_CHECK_OUT="no build"; return 1; }
  PHP_BUILD_CHECK_OUT=$(PHP_BUILD_PGO=${PHP_PGO:-1} "$PHP_BUILD_TOOL" check "$ver" 2>&1) || rc=$?
  (( rc != 10 ))
}

php_build_bolted() { grep -qx 'bolt=1' "$PHP_BUILD_ROOT/$1/build.info" 2>/dev/null; }
# A build.info field of X.Y (empty when absent).
_pb_info() { awk -F= -v k="$2" '$1 == k { print substr($0, length(k) + 2); exit }' "$PHP_BUILD_ROOT/$1/build.info" 2>/dev/null || true; } # X.Y key
# build.info pgo= (0, 1, off, skipped:*, failed:*) and whether a PGO pass
# is due: the tool's pgo_retry_due (the same rules: the cheap skips and a
# training no site answered (noanswer) or an interrupted pass always, thin and
# failed passes PHP_BUILD_PGO_MAX_TRIES times per build, off once PGO is
# on again).
php_build_pgo_state() { _pb_info "$1" pgo; } # X.Y
php_build_pgo_due() { # X.Y
  local t
  t=$(_pb_info "$1" pgo_tries); [[ $t =~ ^[0-9]+$ ]] || t=0
  case $(php_build_pgo_state "$1") in
    0) return 0 ;;
    1) return 1 ;;
    off) [[ ${PHP_PGO:-1} != 0 ]] ;;
    skipped:noapp|skipped:nonginx|skipped:memory|skipped:disk|skipped:noanswer) return 0 ;;
    skipped:thin|failed:*) (( t < ${PHP_BUILD_PGO_MAX_TRIES:-2} )) ;;
    *) return 0 ;;
  esac
}
# build.info bolt= (0, 1, nolbr, noperf) and whether a BOLT pass may run:
# not when the tool found no branch samples (nolbr) or no perf sampling at
# all (noperf) on this host; the next build resets it (1.22.5).
php_build_bolt_state() { awk -F= '$1 == "bolt" { print $2; exit }' "$PHP_BUILD_ROOT/$1/build.info" 2>/dev/null || true; }
php_build_bolt_due() { # X.Y
  case $(php_build_bolt_state "$1") in
    nolbr|noperf) return 1 ;;
    *) return 0 ;;
  esac
}

# Run the tool's build with its log in ROOT/logs (kept on failure, the last
# 5 per version).  The tool lowers its own priority (nice 10, idle IO, OOM
# score 900) and takes the build lock.  Prints the log path.
_pb_run_build() { # X.Y
  local ver=$1 log
  log="${PHP_BUILD_LOG_DIR}/php-${ver}-$(date -u +%Y%m%d-%H%M%S).log"
  printf '%s' "$log"
  # The tool's own messages (and its reason on failure) land in the same log.
  local rc=0
  heartbeat_start "PHP ${ver}: build" "$log"
  PHP_BUILD_PGO=${PHP_PGO:-1} PHP_BUILD_LOG_FILE=$log "$PHP_BUILD_TOOL" build "$ver" >>"$log" 2>&1 || rc=$?
  heartbeat_stop
  return "$rc"
}

# Enable and start (or restart, when something changed) the active version;
# disable --now every other version of ours (one version owns the shared
# socket, R61).  Verifies: active, php_fpm_test, socket.
php_build_start() { # X.Y OUT
  local ver=$1 out=${2:-info} v active sock
  active=$(php_active_version)
  for v in $(php_build_installed_versions); do
    [[ $v == "$active" ]] && continue
    php_build_unit_is_ours "$v" || continue
    if systemctl is-enabled --quiet "php${v}-fpm" 2>/dev/null || systemctl is-active --quiet "php${v}-fpm" 2>/dev/null; then
      systemctl disable --now "php${v}-fpm" >/dev/null 2>&1 || true
      _pb_report "$out" "- PHP ${v}: disabled (PHP ${active} is the active version and owns ${PHP_FPM_SOCKET}; ${v} is kept for --upgrade-php=${v})"
    fi
  done
  [[ $ver == "$active" ]] || return 0
  systemctl daemon-reload 2>/dev/null || true
  systemctl enable "php${ver}-fpm" >/dev/null 2>&1 || true
  if systemctl is-active --quiet "php${ver}-fpm" 2>/dev/null; then
    (( PHP_BUILD_CHANGED )) || return 0
    # A new binary was already swapped in by the tool's activate (a reload
    # since 1.22.18); ini and pool changes are applied by a reload too, which
    # keeps the socket bound.  Only a changed unit file or drop-in needs the
    # restart (it removed the socket for a moment: nginx 502s, 7 requests on
    # a live board right after the activate's clean reload).
    if (( ! PHP_BUILD_UNIT_CHANGED )) && php_fpm_reload_verified "$ver"; then
      :
    else
      systemctl restart "php${ver}-fpm" || { _pb_report "$out" "- **FAILED** PHP ${ver}: php${ver}-fpm did not restart (systemctl status php${ver}-fpm)"; return 1; }
    fi
  else
    systemctl reset-failed "php${ver}-fpm" >/dev/null 2>&1 || true
    systemctl start "php${ver}-fpm" || { _pb_report "$out" "- **FAILED** PHP ${ver}: php${ver}-fpm did not start (systemctl status php${ver}-fpm)"; return 1; }
  fi
  sleep 1
  systemctl is-active --quiet "php${ver}-fpm" || { _pb_report "$out" "- **FAILED** PHP ${ver}: php${ver}-fpm is not running"; return 1; }
  php_fpm_test "$ver" >/dev/null || { _pb_report "$out" "- **FAILED** PHP ${ver}: php-fpm -t reports problems ($(php_fpm_test "$ver" | grep -iE 'error|warning|unable|not loaded' | head -n 1))"; return 1; }
  sock=$(awk -F= '/^[[:space:]]*listen[[:space:]]*=/ { v = $2; gsub(/[[:space:]]/, "", v); print v; exit }' "${PHP_BUILD_ETC}/${ver}/fpm/pool.d/www.conf" 2>/dev/null)
  if [[ $sock == /* ]] && [[ ! -S $sock ]]; then
    _pb_report "$out" "- **FAILED** PHP ${ver}: ${sock} does not exist after the start"; return 1
  fi
  return 0
}

# The PGO pass of --optimize (context optimize, mode full, the active
# version), before the BOLT pass: the tool's `pgo` when it is due.  Never
# fails the run: a failure leaves the running build serving and is retried
# by the next --optimize (twice per build).
_pb_pgo_step() { # X.Y OUT
  local ver=$1 out=$2 rc=0 log state why
  state=$(php_build_pgo_state "$ver")
  if [[ ${PHP_UPGRADE_IN_FLIGHT:-0} == 1 ]]; then
    # The switch's closing tuner pass holds the build lock and must not swap
    # binaries before it is verified (R2.5/R14).
    [[ $state == 1 ]] || _pb_report "$out" "- PHP ${ver}: PGO deferred to the next --optimize (not during the --upgrade-php switch)"
    return 0
  fi
  if [[ ${PHP_PGO:-1} == 0 ]]; then
    _pb_report "$out" "- PHP ${ver}: PGO off (PHP_PGO=0); php-fpm is the plain build"
    return 0
  fi
  if [[ ${SETUP_PHP_BUILD_PGO:-1} == 0 ]]; then
    _pb_report "$out" "- PHP ${ver}: PGO skipped for this run (SETUP_PHP_BUILD_PGO=0)"
    return 0
  fi
  if [[ $state == 1 ]]; then
    _pb_report "$out" "- PHP ${ver}: php-fpm built with PGO ($(_pb_info "$ver" pgo_built), $(_pb_info "$ver" pgo_apps))"
    return 0
  fi
  if ! php_build_pgo_due "$ver"; then
    _pb_report "$out" "- PHP ${ver}: PGO not retried (pgo=${state}: $(_pb_info "$ver" pgo_why)); the next build tries again (PHP_BUILD_PGO_FORCE=1 ${PHP_BUILD_TOOL} pgo ${ver} forces a run)"
    return 0
  fi
  _pb_report "$out" "- PHP ${ver}: PGO: instrumented build, ~3 min guest crawl of this host's sites on a temporary php-fpm + nginx (127.0.0.1), profile-use build of php-fpm (about 10-15 minutes; the running build keeps serving; the CLI stays the plain build)"
  log="${PHP_BUILD_LOG_DIR}/pgo-${ver}.log"
  heartbeat_start "PHP ${ver}: PGO" "$log"
  PHP_BUILD_PGO=${PHP_PGO:-1} "$PHP_BUILD_TOOL" pgo "$ver" > "$log" 2>&1 || rc=$?
  heartbeat_stop
  why=$(_pb_info "$ver" pgo_why)
  case $rc in
    0) _pb_report "$out" "- PHP ${ver}: PGO applied to php-fpm ($(_pb_info "$ver" pgo_funcs) functions profiled from $(_pb_info "$ver" pgo_apps))" ;;
    3) _pb_report "$out" "- PHP ${ver}: PGO skipped (${why:-$(tail -n 1 "$log" 2>/dev/null)})" ;;
    *) _pb_report "$out" "- PHP ${ver}: PGO not applied (${why:-$(tail -n 1 "$log" 2>/dev/null)}); php-fpm keeps the current build; the next --optimize retries (log: ${PHP_BUILD_LOG_DIR}/pgo-${ver}-*.log)" ;;
  esac
  return 0
}

# Bring PHP X.Y to its build.
#   MODE     build-only  build into staging when stale (the running build
#                        keeps serving)
#            activate    swap a staged build in (restarts our running unit),
#                        write the unit; install/optimize also lay out
#                        /etc/php/X.Y and start the active version
#            full        both (default)
#   CONTEXT  install | optimize (also BOLT under traffic) | upgrade |
#            refresh
#   OUT      report function (opt_report, info)
# Returns 1 on any failure, with the reason and log path reported.
php_build_ensure() { # X.Y MODE CONTEXT OUT
  local ver=$1 mode=${2:-full} context=${3:-optimize} out=${4:-info} exts log rc=0 missing st
  _pb_valid_ver "$ver" || { _pb_report "$out" "- **FAILED** PHP: bad version '${ver}'"; return 1; }
  case $mode in build-only|activate|full) ;; *) _pb_report "$out" "- **FAILED** PHP ${ver}: unknown mode ${mode}"; return 1 ;; esac
  if ! mem_gate_allows php; then
    _pb_report "$out" "- PHP ${ver}: refused on this host (under the 4 GB class: nginx only)"
    return 1
  fi
  php_build_install_support || { _pb_report "$out" "- **FAILED** PHP ${ver}: build support files missing from this checkout"; return 1; }
  # The PGO choice is in the host file before `check` and the build read it.
  php_build_pgo_persist
  PHP_BUILD_CHANGED=0; PHP_BUILD_UNIT_CHANGED=0
  if [[ $mode != activate ]]; then
    # --php ext=LIST of this run (lib/validate.sh php_ext_request_apply:
    # records PHP_EXT_EXTRA and PHP_BUILD_EXT_RESET; idempotent, a no-op in
    # a dry run or without ext=).  Applied here, in the shell that computes
    # the set, so the request takes effect whichever step builds first
    # (install_php runs this in run_service's subshell, --upgrade-php in an
    # async subshell): a caller that already applied it changes nothing.
    php_ext_request_apply
    exts=$(php_build_effective_exts "$ver" 2>"${PHP_BUILD_LOG_DIR}/exts-${ver}.err") \
      || { _pb_report "$out" "- **FAILED** PHP ${ver}: $(cat "${PHP_BUILD_LOG_DIR}/exts-${ver}.err" 2>/dev/null)"; return 1; }
    # Warnings of a set that was computed (an uncertain SQLite scan, a
    # dropped unbuildable name) reach the report: R11/R41 say keep AND
    # report, and the file is deleted next.
    # (setup.sh's warn adds a timestamp and colours: stripped.)
    local wline
    while IFS= read -r wline; do
      [[ -n $wline ]] && _pb_report "$out" "- PHP ${ver}: ${wline}"
    done < <(sed -E 's/\x1b\[[0-9;]*m//g; s/^.*\[WARN\][[:space:]]*//; s/^WARN: //' "${PHP_BUILD_LOG_DIR}/exts-${ver}.err" 2>/dev/null || true)
    rm -f "${PHP_BUILD_LOG_DIR}/exts-${ver}.err"
    if missing=$(php_build_requirements_missing "$exts" "$ver"); then :; else
      _pb_report "$out" "- **FAILED** PHP ${ver}: the extension set lacks application requirements: $(tr '\n' ' ' <<<"$missing")"
      return 1
    fi
    install -d -m 755 "$PHP_BUILD_ROOT/$ver"
    printf '%s\n' "$exts" > "$(_pb_want_file "$ver").tmp" && mv -f "$(_pb_want_file "$ver").tmp" "$(_pb_want_file "$ver")"
    _pb_report "$out" "- PHP ${ver}: extension set ${exts//,/ }"
    [[ ,$exts, == *,intl,* ]] && _pb_report "$out" "- PHP ${ver}: intl is in the set: every site on PHP ${ver} shares the ICU-enlarged binary (measured: ~2x size, 4.5x data-TLB misses, slower XenForo pages)"
    if ! php_build_current "$ver"; then
      [[ -n $PHP_BUILD_CHECK_OUT ]] \
        && _pb_report "$out" "- $(build_reason_line "PHP ${ver}" "$("$PHP_BUILD_TOOL" status "$ver" 2>/dev/null | sed -n 1p)" "$PHP_BUILD_CHECK_OUT")"
      _pb_report "$out" "- PHP ${ver}: building FPM + CLI from upstream sources (about 5-8 minutes with the libraries, 3-4 when only PHP changed)"
      if log=$(_pb_run_build "$ver"); then
        _pb_report "$out" "- PHP ${ver}: built and verified (log: ${log})"
      else
        _pb_report "$out" "- **FAILED** PHP ${ver} build; nothing was changed (log: ${log})"
        tail -n 8 "$log" >&2 2>/dev/null || true
        return 1
      fi
    else
      _pb_report "$out" "- PHP ${ver}: build is current ($("$PHP_BUILD_TOOL" status "$ver" 2>/dev/null | sed -n 1p))"
      # 1.22.106: a staging left behind (a failed or interrupted activate) is
      # swapped in below only when `check` finds it current, as nginx does:
      # it can hold the versions or extensions the operator just backed out
      # of, or a binary for another CPU.
      if [[ -d $PHP_BUILD_ROOT/$ver/staging ]] \
         && ! st=$(PHP_BUILD_PGO=${PHP_PGO:-1} "$PHP_BUILD_TOOL" check "$ver" "$PHP_BUILD_ROOT/$ver/staging/build.info" 2>/dev/null); then
        _pb_report "$out" "- PHP ${ver}: discarded a leftover staged build (${st:-not verifiable})"
        rm -rf "${PHP_BUILD_ROOT:?}/${ver:?}/staging"
      fi
    fi
  fi
  [[ $mode == build-only ]] && return 0
  if [[ -d $PHP_BUILD_ROOT/$ver/staging ]]; then
    if ! "$PHP_BUILD_TOOL" activate "$ver" >>"${PHP_BUILD_LOG_DIR}/activate-${ver}.log" 2>&1; then
      _pb_report "$out" "- **FAILED** PHP ${ver}: activation ($(tail -n 1 "${PHP_BUILD_LOG_DIR}/activate-${ver}.log" 2>/dev/null))"
      return 1
    fi
    PHP_BUILD_CHANGED=1
    _pb_report "$out" "- PHP ${ver}: $("$PHP_BUILD_TOOL" status "$ver" 2>/dev/null | sed -n 1p)"
  fi
  [[ -x $(php_fpm_bin "$ver") ]] || { _pb_report "$out" "- **FAILED** PHP ${ver}: no compiled build to activate"; return 1; }
  php_build_unit_write "$ver"
  case $context in
    install|optimize|refresh)
      # --php makes its version the active one; --optimize only fills a
      # missing marker (switching is --upgrade-php's job).
      if [[ $context == install || -z $(php_active_version) ]]; then php_active_set "$ver"; fi
      php_build_layout "$ver" || { _pb_report "$out" "- **FAILED** PHP ${ver}: /etc/php/${ver} layout"; return 1; }
      php_build_start "$ver" "$out" || return 1
      ;;
    *) return 0 ;;
  esac
  # PGO before BOLT (1.22.48): an activated PGO build records bolt=0 (nolbr
  # and noperf are kept), so the BOLT gates below work on it unchanged.
  if [[ $context == optimize && $mode == full && $(php_active_version) == "$ver" ]]; then
    _pb_pgo_step "$ver" "$out"
  fi
  # Never inside an --upgrade-php switch (PHP_UPGRADE_IN_FLIGHT=1: its
  # closing tuner pass runs this with the build lock held): the 60 s sample,
  # the binary swap and the restart would land before the switch is
  # verified, and a BOLT problem would trigger the rollback (R2.5/R14).  The
  # next --optimize BOLTs the new version.
  if [[ $context == optimize && $mode == full && ${PHP_UPGRADE_IN_FLIGHT:-0} == 1 ]] && ! php_build_bolted "$ver"; then
    _pb_report "$out" "- PHP ${ver}: BOLT deferred to the next --optimize (not during the --upgrade-php switch)"
  elif [[ $context == optimize && $mode == full && $(php_active_version) == "$ver" ]] && ! php_build_bolt_due "$ver" \
     && [[ ${SETUP_PHP_BUILD_BOLT:-1} == 1 ]]; then
    # 1.22.5: bolt=nolbr / noperf (no branch samples / no perf sampling on
    # this host) waits for the next build.
    _pb_report "$out" "- PHP ${ver}: BOLT not possible on this host (bolt=$(php_build_bolt_state "$ver")); the ThinLTO build serves"
  elif [[ $context == optimize && $mode == full && $(php_active_version) == "$ver" ]] && ! php_build_bolted "$ver" \
     && [[ ${SETUP_PHP_BUILD_BOLT:-1} == 1 ]]; then
    _pb_report "$out" "- PHP ${ver}: BOLT: sampling live traffic for ${SETUP_PHP_BUILD_BOLT_SECONDS:-60} s, then relinking php-fpm"
    heartbeat_start "PHP ${ver}: BOLT" "${PHP_BUILD_LOG_DIR}/bolt-${ver}.log"
    "$PHP_BUILD_TOOL" bolt "$ver" "${SETUP_PHP_BUILD_BOLT_SECONDS:-60}" > "${PHP_BUILD_LOG_DIR}/bolt-${ver}.log" 2>&1 || rc=$?
    heartbeat_stop
    case $rc in
      0) _pb_report "$out" "- PHP ${ver}: BOLT applied to php-fpm from live traffic" ;;
      3) if grep -q 'BOLT skipped until the next build' "${PHP_BUILD_LOG_DIR}/bolt-${ver}.log" 2>/dev/null; then
           _pb_report "$out" "- PHP ${ver}: BOLT not possible on this host ($(grep -m1 -oE 'no branch samples[^;]*|perf cannot sample[^;]*' "${PHP_BUILD_LOG_DIR}/bolt-${ver}.log" 2>/dev/null)); not retried until the next build"
         else
           _pb_report "$out" "- PHP ${ver}: BOLT skipped (too little traffic in the sample, or another build held the lock); the next --optimize under load retries"
         fi ;;
      *) _pb_report "$out" "- PHP ${ver}: BOLT not applied ($(tail -n 1 "${PHP_BUILD_LOG_DIR}/bolt-${ver}.log" 2>/dev/null)); the ThinLTO build keeps serving" ;;
    esac
    rc=0
  fi
  php_build_golden_refresh "$ver"
  return "$rc"
}

# Dry-run line(s).
php_build_plan() { # [X.Y]
  local ver=${1:-} exts pgo sites
  [[ -n $ver ]] || ver=$(php_active_version)
  exts=$(php_build_effective_exts "$ver" 2>/dev/null || true)
  if [[ ${PHP_PGO:-1} == 0 ]]; then
    pgo="PGO off (PHP_PGO=0)"
  else
    sites=$(php_build_pgo_targets "$ver" 2>/dev/null | awk -F'\t' '{ printf "%s%s:%s", (NR > 1 ? ", " : ""), $1, $3 }' || true)
    pgo="php-fpm PGO from a guest crawl of this host's PHP sites (${sites:-none yet: after --domain}) with the CLI left plain"
  fi
  printf 'PHP %s FPM + CLI compiled from upstream sources (versions in php-build.conf); extensions: %s; %s; BOLT under traffic on --optimize' \
    "${ver:-<newest php.net release>}" "${exts:-<computed at run time>}" "$pgo"
}

# --purge php [ver=X.Y]: stop, disable and remove our unit, the build and
# its links for that version (every version without ver=).  /etc/php, logs
# and session data stay (R81).  /usr/local/bin/php and the active marker
# move to the newest remaining version.  The tool, template unit, tmpfiles
# and caches go with the last version; LLVM with the last build of any kind.
php_build_purge() { # [X.Y]
  local only=${1:-} v f left marked=""
  for f in "$PHP_BUILD_ROOT"/[0-9]*.[0-9]* "$PHP_BUILD_UNIT_DIR"/php*-fpm.service; do
    [[ -e $f ]] || continue
    v=${f##*/}; v=${v#php}; v=${v%-fpm.service}
    _pb_valid_ver "$v" || continue
    [[ -n $only && $only != "$v" ]] && continue
    if php_build_unit_is_ours "$v"; then
      systemctl disable --now "php${v}-fpm" >/dev/null 2>&1 || true
      rm -f "$PHP_BUILD_UNIT_DIR/php${v}-fpm.service"
    fi
    systemctl stop "setup-php-build@${v}.service" >/dev/null 2>&1 || true
    _pb_unlink_ours "${PHP_BUILD_LINK_BIN}/php${v}"
    _pb_unlink_ours "${PHP_BUILD_LINK_SBIN}/php-fpm${v}"
    _pb_unlink_ours "${PHP_BUILD_USR_BIN}/php${v}"
    owned_rm_tree "${PHP_BUILD_ROOT:?}/${v}" || true
  done
  left=$(php_build_installed_versions | tail -n 1)
  if [[ -n $left ]]; then
    [[ -s $PHP_ACTIVE_FILE ]] && marked=$(tr -d '[:space:]' < "$PHP_ACTIVE_FILE")
    if [[ -z $marked || ! -x $(php_fpm_bin "$marked") ]]; then
      php_active_set "$left"
    fi
    php_build_links "$(php_active_version)" || true
  else
    _pb_unlink_ours "${PHP_BUILD_LINK_BIN}/php"
    _pb_unlink_ours "${PHP_BUILD_USR_BIN}/php"
    rm -f "$PHP_ACTIVE_FILE"
    rm -f "$PHP_BUILD_REBUILD_UNIT" "$PHP_BUILD_TOOL" "$PHP_BUILD_CONF_FILE" "$PHP_BUILD_COMMON_FILE" "$PHP_BUILD_LIB_FILE" \
      "$PHP_BUILD_PGO_FILE" "$PHP_BUILD_TMPFILES" "$PHP_BUILD_TMPFILES_POOLS"
    owned_rm_tree "$PHP_BUILD_TEMPLATES" "${PHP_BUILD_CACHE:?}" || true
    setup_build_llvm_release php
    # Last-consumer rule (R81): the CPU chain unit and the build lock go
    # with the last remaining build of any kind.  Its ExecStart names a
    # build-common.sh copy; on a PHP-only host (or after
    # '--purge nginx,valkey') this purge removes the last one.
    setup_build_remove_shared_units_if_last php
    # Logs stay (operator evidence); the root goes when only they are left.
    rmdir "$PHP_BUILD_ROOT" 2>/dev/null || true
  fi
  systemctl daemon-reload 2>/dev/null || true
  systemctl reset-failed 'php*-fpm.service' >/dev/null 2>&1 || true
  return 0
}

# The LLVM toolchain (apt.llvm.org source, /opt/setup-llvm) is shared by every
# compiled build (nginx, PHP, Valkey): only the last one removed takes it.
setup_build_llvm_release() { # php|nginx|valkey: the build being removed
  local me=$1 n=${NGINX_BUILD_ROOT:-/usr/local/lib/setup-nginx} k=${VALKEY_BUILD_ROOT:-/usr/local/lib/setup-valkey}
  if [[ $me != php ]] && compgen -G "${PHP_BUILD_ROOT}/[0-9]*/build.info" >/dev/null; then return 0; fi
  # Each component's own record: nginx keeps build.info in ROOT/build/,
  # Valkey in ROOT/build.info (lib/valkey-build.sh VALKEY_BUILD_INFO); the
  # binary counts too (a build whose record was lost still needs LLVM to
  # rebuild).  A leftover cache or work directory does not.
  if [[ $me != nginx ]] && [[ -f $n/build/build.info || -f $n/build.info || -x $n/sbin/nginx ]]; then return 0; fi
  if [[ $me != valkey ]] && [[ -f $k/build.info || -x $k/bin/valkey-server ]]; then return 0; fi
  _pb_llvm_packages_purge
  rm -f "${PHP_BUILD_LLVM_FILES[@]}"; rm -rf /opt/setup-llvm
}

# The clang-N/lld-N/llvm-N/bolt-N packages the tools installed from
# apt.llvm.org (and libclang-rt-N-dev, PHP's PGO profile runtime, 1.22.48)
# go with the source: left behind, they would stay installed
# with no update source (R81).  Only packages whose installed version is an
# apt.llvm.org build ("~++" in the version: Ubuntu's own clang-N never has
# it, and an operator's Ubuntu toolchain stays), and only when apt's dry run
# removes nothing else (the collateral guard: another package depending on
# LLVM keeps it).  Best effort: a refusal is reported, never fatal.
_pb_llvm_packages_purge() {
  local d n p v sim
  local -a pkgs=() collateral=()
  command -v dpkg-query >/dev/null 2>&1 && command -v apt-get >/dev/null 2>&1 || return 0
  for d in /usr/lib/llvm-[0-9]*; do
    [[ -d $d ]] || continue
    n=${d##*/llvm-}
    [[ $n =~ ^[0-9]+$ ]] || continue
    for p in "clang-$n" "lld-$n" "llvm-$n" "bolt-$n" "libclang-rt-$n-dev"; do
      v=$(dpkg-query -W -f='${Status} ${Version}' "$p" 2>/dev/null || true)
      [[ $v == "install ok installed "* && $v == *'~++'* ]] && pkgs+=("$p")
    done
  done
  (( ${#pkgs[@]} )) || return 0
  sim=$(apt-get -s purge "${pkgs[@]}" 2>&1) || { _pb_warn "LLVM: apt cannot purge ${pkgs[*]}; left installed"; return 0; }
  mapfile -t collateral < <(printf '%s\n' "$sim" | awk '/^(Remv|Purg) / { sub(/:.*/, "", $2); print $2 }' \
    | grep -vxF -f <(printf '%s\n' "${pkgs[@]}") | sort -u || true)
  if (( ${#collateral[@]} )); then
    _pb_warn "LLVM: purging ${pkgs[*]} would also remove ${collateral[*]}; the LLVM packages stay installed (remove them by hand once nothing needs them)"
    return 0
  fi
  # No needrestart restarts (1.22.27): the serving php-fpm and nginx must
  # not be restarted by a toolchain purge.
  NEEDRESTART_SUSPEND=1 apt-get -o DPkg::Lock::Timeout=900 purge -y "${pkgs[@]}" >/dev/null 2>&1 \
    || _pb_warn "LLVM: apt-get purge ${pkgs[*]} failed; left installed"
  return 0
}
