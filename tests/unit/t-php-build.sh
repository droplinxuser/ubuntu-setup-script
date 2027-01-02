#!/usr/bin/env bash
# Unit tests for the 1.22.0 PHP source build: lib/php-build.sh and the pure
# parts of tools/php-build.sh.
#   - per-app extension sets (wordpress, xenforo, chevereto, generic PHP),
#     add-only detection, the union guard against
#     php_upgrade_app_required_extensions, --php ext= (names, -NAME, none),
#     PHP_EXT_EXTRA persistence, SQLite and XenForo Redis detection on
#     fixture roots;
#   - the tool's per-SAPI verify lists (pcntl CLI-only, cgi-fcgi FPM-only),
#     OPcache before and from 8.5, the version policy (released only, never
#     an RC) and `check` reporting a changed set as stale;
#   - php_build_layout (php-fpm.conf, the managed php.ini, www.conf from the
#     master template, conf.d with only our files, operator extension lines
#     commented under the marker), php_fpm_test's arguments (a stub binary
#     records argv and PHP_INI_SCAN_DIR), the unit and tmpfiles text,
#     per-pool-user session directories and the link rules.
# No root, no services and no system changes are required: every path of
# lib/php-build.sh points below a scratch directory in /tmp, systemctl, dpkg,
# update-alternatives and systemd-tmpfiles are shell functions that record
# their arguments, and the PHP binaries are small fake scripts.
# Usage: bash tests/unit/t-php-build.sh
# The suites assign globals that the sourced helpers read; ShellCheck cannot
# follow that across the source boundary.  The stubs are called indirectly
# by the functions under test.
# shellcheck disable=SC2034,SC2317,SC2329
# tests/test-tuning.sh sources each unit file after it sourced setup.sh,
# whose globals are readonly there: run this file in a fresh bash instead.
if [[ ${BASH_SOURCE[0]} != "$0" ]]; then
  bash "${BASH_SOURCE[0]}"
  return
fi
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
PASS=0
FAIL=0
TMP=$(mktemp -d "${TMPDIR:-/tmp}/setup-test-php-build.XXXXXX")
# The tests do not remove TMP: a failed run stays inspectable and /tmp
# expires it.

export SETUP_TEST_SOURCE_ONLY=1
export SETUP_STATE_DIR="$TMP/state"
export SETUP_TUNING_FILE="$TMP/setup-tuning"
# Every path lib/php-build.sh reads at source time, below TMP.
export PHP_BUILD_ROOT="$TMP/root" PHP_BUILD_CACHE="$TMP/cache" PHP_BUILD_UNIT_DIR="$TMP/units" \
  PHP_BUILD_ETC="$TMP/etc/php" PHP_BUILD_TMPFILES="$TMP/tmpfiles/setup-php.conf" \
  PHP_BUILD_TMPFILES_POOLS="$TMP/tmpfiles/setup-php-pools.conf" \
  PHP_BUILD_LINK_BIN="$TMP/usr/local/bin" PHP_BUILD_LINK_SBIN="$TMP/usr/local/sbin" \
  PHP_BUILD_USR_BIN="$TMP/usr/bin" PHP_BUILD_BACKUP_DIR="$TMP/backups" \
  PHP_BUILD_ALT_LINK="$TMP/alternatives/php" PHP_BUILD_SCAN_CACHE="$TMP/scan-cache" \
  PHP_BUILD_NGINX="$TMP/nginx-empty" PHP_BUILD_WWW="$TMP/www-empty"
# A stale operator export must not change what the sourced helpers see.
unset PHP_EXT_EXTRA PHP_BUILD_EXT_RESET PHP_BUILD_APPS PHP_BUILD_DETECT_ROOTS \
  SETUP_PHP_ALLOW_MISSING_EXT SETUP_MEM_TOTAL_MB PHP_INI_SCAN_DIR FAKE_LOG \
  SETUP_PHP_PGO PHP_PGO SETUP_PHP_BUILD_PGO PHP_BUILD_PGO PHP_UPGRADE_IN_FLIGHT PHP_BUILD_PGO_GENERIC
mkdir -p "$TMP/state" "$TMP/nginx-empty/conf.d" "$TMP/www-empty"
# shellcheck disable=SC1090,SC1091
source "$ROOT/setup.sh"
# setup.sh installs an ERR trap for production diagnostics; these tests
# exercise failure paths on purpose.
trap - ERR
# lib/php-upgrade.sh hard-codes the marker; nothing here may touch /etc/php.
PHP_UPGRADE_ACTIVE_MARKER=$PHP_ACTIVE_FILE

t_pass() { PASS=$((PASS + 1)); printf 'PASS  %s\n' "$*"; }
t_fail() {
  FAIL=$((FAIL + 1))
  printf 'FAIL  %s\n' "$*"
  printf '::error file=tests/unit/t-php-build.sh,title=PHP build test failed::%s\n' "$*"
}
check() {
  local desc=$1
  shift
  if "$@"; then t_pass "$desc"; else t_fail "$desc"; fi
}
not() { ! "$@"; }
q() { ( "$@" ) >/dev/null 2>&1; }
has() { [[ $1 == *"$2"* ]]; }
lacks() { [[ $1 != *"$2"* ]]; }
csv_has() { [[ ,$1, == *,"$2",* ]]; }
csv_lacks() { [[ ,$1, != *,"$2",* ]]; }
csv_has_all() { local s=$1 n; shift; for n in "$@"; do csv_has "$s" "$n" || return 1; done; }
csv_lacks_all() { local s=$1 n; shift; for n in "$@"; do csv_lacks "$s" "$n" || return 1; done; }
csv_sorted() { [[ -n $1 && $1 == "$(tr ',' '\n' <<<"$1" | sort -u | paste -sd, -)" ]]; }
file_has() { [[ -f $1 ]] && grep -qF -- "$2" "$1"; }
file_lacks() { [[ ! -f $1 ]] || ! grep -qF -- "$2" "$1"; }
file_line() { [[ -f $1 ]] && grep -qxF -- "$2" "$1"; }
first_line_has() { [[ -f $1 ]] && [[ $(head -n 1 "$1") == *"$2"* ]]; }
link_to() { [[ -L $1 && $(readlink "$1") == "$2" ]]; }
count_of() { grep -cF -- "$2" "$1" 2>/dev/null || true; }

# ---------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------
# A fake php / php-fpm: answers -v (FILE.version), -m (FILE.mods; "opcache"
# is printed as "Zend OPcache" under [Zend Modules], FILE.warn is printed
# first), -i (Debian's compiled-in defaults), -t (fails when FILE.tfail
# exists) and a phar run.  With FAKE_LOG set every call appends
# "path|scan=PHP_INI_SCAN_DIR|argv".
mk_fake_php() { # path [module...]
  local f=$1
  shift
  mkdir -p "${f%/*}"
  cat > "$f" <<'EOF'
#!/bin/bash
if [[ -n ${FAKE_LOG:-} ]]; then
  printf '%s|scan=%s|%s\n' "$0" "${PHP_INI_SCAN_DIR-unset}" "$*" >> "$FAKE_LOG"
fi
args=" $* "
case $args in
  *" -v "*)
    printf 'PHP %s (cli) (built: Jan  1 2026 00:00:00) (NTS)\n' "$(cat "$0.version" 2>/dev/null || printf '8.4.3')"
    exit 0 ;;
  *" -t "*)
    if [[ -f $0.tfail ]]; then printf 'ERROR: configuration test failed\n' >&2; exit 78; fi
    printf 'NOTICE: configuration file test is successful\n' >&2
    exit 0 ;;
  *" -m "*)
    [[ -f $0.warn ]] && cat "$0.warn"
    printf '[PHP Modules]\n'
    grep -vx 'opcache' "$0.mods" 2>/dev/null
    printf '\n[Zend Modules]\n'
    grep -qx 'opcache' "$0.mods" 2>/dev/null && printf 'Zend OPcache\n'
    printf '\n'
    exit 0 ;;
  *" -i "*)
    printf 'include_path => .:/usr/share/php => .:/usr/share/php\n'
    printf 'mysqli.default_socket => /run/mysqld/mysqld.sock => /run/mysqld/mysqld.sock\n'
    printf 'pdo_mysql.default_socket => /run/mysqld/mysqld.sock => /run/mysqld/mysqld.sock\n'
    exit 0 ;;
esac
case $args in *.phar*) printf 'phar-ok' ;; esac
exit 0
EOF
  chmod 755 "$f"
  if (( $# )); then printf '%s\n' "$@" > "$f.mods"; else : > "$f.mods"; fi
}

# A fake 1.22 build of VER under PHP_BUILD_ROOT: both binaries, build.info
# with EXTS, php.ini-production and, before 8.5, the shared opcache.so.
mk_build() { # VER [EXTS-CSV]
  local v=$1 exts=${2:-ctype} d
  local -a ex=() core=(core date hash json pcre reflection spl standard random opcache)
  d="$PHP_BUILD_ROOT/$v"
  IFS=, read -ra ex <<<"$exts"
  mk_fake_php "$d/sbin/php-fpm" "${core[@]}" cgi-fcgi "${ex[@]}"
  mk_fake_php "$d/bin/php" "${core[@]}" "${ex[@]}"
  printf '%s.3\n' "$v" > "$d/sbin/php-fpm.version"
  printf '%s.3\n' "$v" > "$d/bin/php.version"
  mkdir -p "$d/share" "$d/lib"
  printf '[PHP]\nmemory_limit = 128M\nsession.gc_probability = 1\nsession.gc_divisor = 1000\n' > "$d/share/php.ini-production"
  printf 'version=%s.3\nrecipe=5\nexts=%s\n' "$v" "$exts" > "$d/build.info"
  if ! _pb_ver_ge "$v" 8.5; then : > "$d/lib/opcache.so"; fi
}

mk_wp() { mkdir -p "$1/wp-includes" "$1/wp-content"; : > "$1/wp-config.php"; printf '<?php $wp_version = "6.8";\n' > "$1/wp-includes/version.php"; }
mk_xf() { mkdir -p "$1/src"; : > "$1/src/XF.php"; printf '<?php\n$config = [];\n%s\n' "${2:-}" > "$1/src/config.php"; }
mk_chev() { mkdir -p "$1/app"; printf '<?php return [];\n' > "$1/app/env.php"; }
mk_generic() { mkdir -p "$1"; printf '<?php echo "hello";\n' > "$1/index.php"; }
mk_vhost() { # tree name root
  mkdir -p "$1/conf.d"
  printf 'server {\n    listen 80;\n    server_name %s.test;\n    root %s;\n}\n' "$2" "$3" > "$1/conf.d/$2.conf"
}

# Point every path of lib/php-build.sh below DIR.  Call inside a subshell.
sandbox() { # DIR
  local d=$1
  mkdir -p "$d/www" "$d/nginx/conf.d" "$d/etc"
  PHP_BUILD_ROOT=$d/root
  PHP_BUILD_ETC=$d/etc
  PHP_ACTIVE_FILE=$d/etc/setup-active
  PHP_UPGRADE_ACTIVE_MARKER=$PHP_ACTIVE_FILE
  PHP_BUILD_UNIT_DIR=$d/units
  PHP_BUILD_REBUILD_UNIT=$d/units/setup-php-build@.service
  PHP_BUILD_TOOL=$d/root/php-build.sh
  PHP_BUILD_CONF_FILE=$d/root/php-build.conf
  PHP_BUILD_COMMON_FILE=$d/root/build-common.sh
  PHP_BUILD_LIB_FILE=$d/root/php-build-lib.sh
  PHP_BUILD_PGO_FILE=$d/root/php-pgo.sh
  PHP_BUILD_TEMPLATES=$d/root/templates
  PHP_BUILD_LOG_DIR=$d/root/logs
  PHP_BUILD_TMPFILES=$d/tmpfiles/setup-php.conf
  PHP_BUILD_TMPFILES_POOLS=$d/tmpfiles/setup-php-pools.conf
  PHP_BUILD_LINK_BIN=$d/lbin
  PHP_BUILD_LINK_SBIN=$d/lsbin
  PHP_BUILD_USR_BIN=$d/usrbin
  PHP_BUILD_BACKUP_DIR=$d/backups
  PHP_BUILD_ALT_LINK=$d/alternatives/php
  PHP_BUILD_SCAN_CACHE=$d/scan-cache
  PHP_BUILD_CACHE=$d/cache
  PHP_BUILD_NGINX=$d/nginx
  PHP_BUILD_WWW=$d/www
  STUB_LOG=$d/stub.log
  ALT_LIST=$d/alt.list
}

# Host commands as recording functions.  STUB_ACTIVE / STUB_ENABLED list the
# units (without .service) systemctl reports as active / enabled;
# STUB_DPKG_OWNED lists the paths dpkg -S claims; ALT_LIST is the "php"
# alternatives group (one path per line; removing the last entry deletes the
# group link, as update-alternatives does).
stub_host() {
  systemctl() {
    printf 'systemctl %s\n' "$*" >> "$STUB_LOG"
    local unit=${*: -1}
    unit=${unit%.service}
    case $1 in
      is-active) [[ " ${STUB_ACTIVE:-} " == *" $unit "* ]] ;;
      is-enabled) [[ " ${STUB_ENABLED:-} " == *" $unit "* ]] ;;
      *) return 0 ;;
    esac
  }
  dpkg() {
    [[ ${1:-} == -S ]] || return 1
    if [[ " ${STUB_DPKG_OWNED:-} " == *" ${2:-} "* ]]; then printf 'php-cli: %s\n' "$2"; return 0; fi
    return 1
  }
  update-alternatives() {
    printf 'update-alternatives %s\n' "$*" >> "$STUB_LOG"
    case $1 in
      --list) [[ -s $ALT_LIST ]] && cat "$ALT_LIST" ;;
      --remove)
        { grep -vxF -- "$3" "$ALT_LIST" || true; } > "$ALT_LIST.new"
        mv -f "$ALT_LIST.new" "$ALT_LIST"
        [[ -s $ALT_LIST ]] || rm -f "$PHP_BUILD_ALT_LINK" ;;
    esac
    return 0
  }
  systemd-tmpfiles() { printf 'systemd-tmpfiles %s\n' "$*" >> "$STUB_LOG"; return 0; }
  ensure_log_dirs() { :; }
  sync_php_ini_template() { printf 'sync_php_ini_template %s\n' "$*" >> "$STUB_LOG"; return 0; }
  setup_build_llvm_release() { printf 'llvm_release %s\n' "$*" >> "$STUB_LOG"; }
  setup_build_remove_shared_units_if_last() { printf 'shared_units_if_last %s\n' "$*" >> "$STUB_LOG"; }
}

# The effective set with VAR=VALUE assignments first, then the arguments of
# php_build_effective_exts.  stdout only.
effp() (
  local kv
  while (( $# )) && [[ $1 == [A-Z]*=* ]]; do
    kv=$1
    shift
    printf -v "${kv%%=*}" '%s' "${kv#*=}"
  done
  php_build_effective_exts "$@" 2>/dev/null
)

APPS=$TMP/apps
mk_wp "$APPS/wp"
mk_xf "$APPS/xf"
mk_xf "$APPS/xf-redis" "\$config['cache']['provider'] = 'Redis';"
mk_chev "$APPS/chev"
mk_generic "$APPS/generic"
mk_vhost "$TMP/t-wp" wp "$APPS/wp"
mk_vhost "$TMP/t-xf" xf "$APPS/xf"
mk_vhost "$TMP/t-xf-redis" xfr "$APPS/xf-redis"
mk_vhost "$TMP/t-chev" chev "$APPS/chev"
mk_vhost "$TMP/t-generic" generic "$APPS/generic"
mkdir -p "$TMP/t-none/conf.d"
NOROOT=$TMP/root-none

# ---------------------------------------------------------------------------
# The requirement tables
# ---------------------------------------------------------------------------
table_probe() ( # APP: the fallback table (php-upgrade.sh not loaded) vs the single table
  local a b
  a=$(php_upgrade_app_requirements "$1" | tr '[:upper:]' '[:lower:]' | sort -u | paste -sd, -)
  unset -f php_upgrade_app_requirements
  b=$(php_build_app_exts "$1" | sort -u | paste -sd, -)
  [[ -n $a && $a == "$b" ]]
)
for app in wordpress xenforo chevereto; do
  check "the standalone table of ${app} matches php_upgrade_app_requirements" table_probe "$app"
done
all_buildable() {
  local n
  for n in "${PHP_BASE_EXTS[@]}" "${PHP_GENERIC_EXTS[@]}" $(php_build_app_exts wordpress) \
           $(php_build_app_exts xenforo) $(php_build_app_exts chevereto) gmp redis igbinary; do
    php_build_ext_buildable "$n" || return 1
  done
}
check "every base, generic and app extension is buildable" all_buildable
check "the base set carries the CLI tools' extensions" \
  csv_has_all "$(printf '%s,' "${PHP_BASE_EXTS[@]}")" opcache pcntl phar posix tokenizer session
check "the generic set has no intl (ICU only by --php ext=intl)" \
  csv_lacks "$(printf '%s,' "${PHP_GENERIC_EXTS[@]}")" intl
check "the core modules are not buildable names" not php_build_ext_buildable core
check "php_build_ext_buildable is case-insensitive" php_build_ext_buildable GMP
check "an unknown extension is not buildable" not php_build_ext_buildable oci8

# ---------------------------------------------------------------------------
# Effective sets per application
# ---------------------------------------------------------------------------
out=$(effp PHP_BUILD_ROOT="$NOROOT" PHP_BUILD_NGINX="$TMP/t-wp") || true
check "wordpress: its table, base and dependencies are in the set" \
  csv_has_all "$out" mysqli gd curl mbstring exif zip xml sodium mysqlnd libxml opcache pcntl phar
check "wordpress: no pdo_mysql, redis, sqlite or intl without a reason" \
  csv_lacks_all "$out" pdo_mysql redis igbinary sqlite3 pdo_sqlite intl gmp
check "wordpress: the core modules are never listed" csv_lacks_all "$out" core date standard spl random cgi-fcgi
check "the set is a sorted comma list without duplicates" csv_sorted "$out"
out=$(effp PHP_BUILD_ROOT="$NOROOT" PHP_BUILD_NGINX="$TMP/t-xf") || true
check "xenforo: mysqli, zip and exif" csv_has_all "$out" mysqli zip exif gd curl mbstring
check "xenforo: no ext/xml without an xml_parser_* caller (1.22.18)" csv_lacks_all "$out" xml
check "xenforo: gmp (push) and sodium (passkeys) are in the set (1.22.15)" csv_has_all "$out" gmp sodium
check "xenforo: no redis or pdo_mysql without a reason" csv_lacks_all "$out" redis igbinary pdo_mysql xmlwriter
out=$(effp PHP_BUILD_ROOT="$NOROOT" PHP_BUILD_NGINX="$TMP/t-xf-redis") || true
check "xenforo with the Redis cache provider: redis and igbinary" csv_has_all "$out" redis igbinary mysqli
out=$(effp PHP_BUILD_ROOT="$NOROOT" PHP_BUILD_NGINX="$TMP/t-chev") || true
check "chevereto: PDO, mysqli, redis, igbinary, xmlwriter, fileinfo, zip" \
  csv_has_all "$out" pdo_mysql pdo mysqli mysqlnd redis igbinary xmlwriter fileinfo zip exif
check "chevereto: no sodium" csv_lacks "$out" sodium
out=$(effp PHP_BUILD_ROOT="$NOROOT" PHP_BUILD_NGINX="$TMP/t-generic") || true
check "a generic PHP root gets the generic set" csv_has_all "$out" mysqli pdo_mysql pdo tokenizer bcmath sqlite3 pdo_sqlite xml xmlwriter zip
check "the generic set leaves out intl and redis" csv_lacks_all "$out" intl redis
# Composer projects (1.22.26): a Laravel tree served from public/.
L=$APPS/laravel
mkdir -p "$L/public" "$L/vendor/composer" "$L/app/Services" "$L/resources/views"
printf '<?php require __DIR__."/../vendor/autoload.php";\n' > "$L/public/index.php"
cat > "$L/composer.json" <<'EOF'
{
    "require": {
        "php": "^8.4",
        "ext-bcmath": "*",
        "ext-ldap": "*",
        "ext-JSON": "*"
    },
    "require-dev": { "ext-xdebug": "*", "ext-soap": "*" },
    "suggest": {
        "ext-gmp": "for big numbers",
        "ext-intl": "for prices"
    }
}
EOF
cat > "$L/vendor/composer/installed.json" <<'EOF'
{
    "packages": [
        {
            "name": "lcobucci/jwt",
            "require": {
                "ext-openssl": "*",
                "ext-sodium": "*",
                "php": "~8.2.0"
            },
            "suggest": {
                "ext-sockets": "*"
            }
        },
        {
            "name": "one/line",
            "require": {"ext-calendar": "*", "ext-zend-opcache": "*"},
            "require-dev": {
                "ext-shmop": "*"
            }
        }
    ],
    "dev": true
}
EOF
printf '<?php\nclass Money { function f() { return 1; } }\n' > "$L/app/Services/MoneyService.php"
mk_vhost "$TMP/t-laravel" laravel "$L/public"
out=$(effp PHP_BUILD_ROOT="$NOROOT" PHP_BUILD_NGINX="$TMP/t-laravel") || true
check "composer: the require lists of the project and its packages are in the set (1.22.26)" \
  csv_has_all "$out" bcmath sodium openssl calendar
check "composer: suggest and require-dev add nothing; unbuildable ldap does not fail the build" \
  csv_lacks_all "$out" gmp intl sockets shmop soap ldap
printf '<?php\nclass Money { function f($l) { $n = new \\NumberFormatter($l, \\NumberFormatter::CURRENCY); return $n; } }\n' > "$L/app/Services/MoneyService.php"
out=$(effp PHP_BUILD_ROOT="$NOROOT" PHP_BUILD_NGINX="$TMP/t-laravel") || true
check "composer: the project's own NumberFormatter call adds intl" csv_has "$out" intl
printf '<?php\nuse Symfony\\Component\\Serializer\\Normalizer\\AbstractObjectNormalizer;\n$x = AbstractObjectNormalizer::SKIP_NULL_VALUES;\n' > "$L/app/Services/MoneyService.php"
mkdir -p "$L/vendor/money"; printf '<?php new \\NumberFormatter("en", 1);\n' > "$L/vendor/money/f.php"
out=$(effp PHP_BUILD_ROOT="$NOROOT" PHP_BUILD_NGINX="$TMP/t-laravel") || true
check "composer: a Serializer *Normalizer class or vendor code alone does not add intl" csv_lacks "$out" intl
printf '@php echo Illuminate\\Support\\Number::currency($p); @endphp\n' > "$L/resources/views/p.blade.php"
out=$(effp PHP_BUILD_ROOT="$NOROOT" PHP_BUILD_NGINX="$TMP/t-laravel") || true
check "composer: Laravel's Number::currency in a view adds intl" csv_has "$out" intl
check "composer: the generic set is still there for the project" csv_has_all "$out" pdo_mysql xmlwriter zip
check "composer: a root with no composer.json is unchanged" \
  csv_lacks_all "$(effp PHP_BUILD_ROOT="$NOROOT" PHP_BUILD_NGINX="$TMP/t-generic")" intl sodium calendar
# Review fixes: dev-only packages, imagick, intl false positives/negatives.
L2=$APPS/laravel2
mkdir -p "$L2/public" "$L2/vendor/composer" "$L2/app/Enums" "$L2/app/Support" "$L2/resources/views"
printf '<?php\n' > "$L2/public/index.php"
printf '{\n    "require": {\n        "php": "^8.4"\n    }\n}\n' > "$L2/composer.json"
cat > "$L2/vendor/composer/installed.json" <<'EOF'
{
    "packages": [
        {
            "name": "phpunit/phpunit",
            "require": {
                "ext-soap": "*",
                "ext-sockets": "*"
            },
            "authors": [
                {
                    "name": "Sebastian"
                }
            ]
        },
        {
            "name": "img/lib",
            "require": {
                "ext-imagick": "*",
                "ext-gmp": "*"
            }
        }
    ],
    "dev": true,
    "dev-package-names": [
        "phpunit/phpunit"
    ]
}
EOF
printf '<?php\nnamespace App\\Enums;\nenum Locale: string { case EN = "en"; }\n$l = Locale::EN; $m = \\App\\Enums\\Locale::from("en");\n' > "$L2/app/Enums/Locale.php"
printf '<?php\nnamespace App\\Support;\nclass Number { static function format($n) { return $n; } }\n$x = Number::format(1);\nuse Symfony\\Component\\Serializer\\Normalizer\\ObjectNormalizer;\n$o = ObjectNormalizer::class;\n' > "$L2/app/Support/Number.php"
mk_vhost "$TMP/t-laravel2" laravel2 "$L2/public"
out=$(effp PHP_BUILD_ROOT="$NOROOT" PHP_BUILD_NGINX="$TMP/t-laravel2") || true
check "composer: packages listed in dev-package-names add nothing" csv_lacks_all "$out" soap sockets
check "composer: ext-imagick stays opt-in; the package's other requirement (gmp) is kept" \
  bash -c 'csv() { [[ ,$1, == *,"$2",* ]]; }; ! csv "$1" imagick && csv "$1" gmp' _ "$out"
check "composer: an app's own Locale enum and Number class do not add intl" csv_lacks "$out" intl
printf '<?php\nuse Illuminate\\Support\\Number as Num;\n$p = Num::currency ($x);\n' > "$L2/app/Support/Price.php"
out=$(effp PHP_BUILD_ROOT="$NOROOT" PHP_BUILD_NGINX="$TMP/t-laravel2") || true
check "composer: Laravel's Number under an import alias adds intl" csv_has "$out" intl
check "composer: SETUP_PHP_INTL_SCAN=0 turns the scan off" \
  csv_lacks "$(effp PHP_BUILD_ROOT="$NOROOT" PHP_BUILD_NGINX="$TMP/t-laravel2" SETUP_PHP_INTL_SCAN=0)" intl
rm -f "$L2/app/Support/Price.php"
printf '<?php\n$f = numfmt_create("en", 2);\n' > "$L2/app/Support/Fmt.php"
check "composer: a procedural ext/intl call (numfmt_create) adds intl" \
  csv_has "$(effp PHP_BUILD_ROOT="$NOROOT" PHP_BUILD_NGINX="$TMP/t-laravel2")" intl
rm -f "$L2/app/Support/Fmt.php"
printf '<?php\n$c = IntlGregorianCalendar::createInstance();\n' > "$L2/app/Support/Cal.php"
check "composer: an ext/intl class outside the old list (IntlGregorianCalendar) adds intl" \
  csv_has "$(effp PHP_BUILD_ROOT="$NOROOT" PHP_BUILD_NGINX="$TMP/t-laravel2")" intl
out=$(effp PHP_BUILD_ROOT="$NOROOT" PHP_BUILD_NGINX="$TMP/t-none") || true
check "a bare --php host gets the union of the three applications" csv_has_all "$out" sodium redis igbinary pdo_mysql mysqli zip xmlwriter
check "the bare union adds no SQLite or intl" csv_lacks_all "$out" sqlite3 intl
out=$(effp PHP_BUILD_ROOT="$NOROOT" PHP_BUILD_NGINX="$TMP/t-none" PHP_EXT_EXTRA=intl) || true
check "PHP_EXT_EXTRA alone: intl in the set" csv_has "$out" intl
check "PHP_EXT_EXTRA alone: no application union" csv_lacks_all "$out" sodium redis pdo_mysql
out=$(effp PHP_BUILD_ROOT="$NOROOT" PHP_BUILD_NGINX="$TMP/t-none" PHP_BUILD_APPS=xf) || true
check "--domain app=xf adds the xenforo set" csv_has_all "$out" mysqli zip exif
check "--domain app=xf adds nothing of the other applications" csv_lacks_all "$out" redis pdo_mysql xmlwriter
out=$(effp PHP_BUILD_ROOT="$NOROOT" PHP_BUILD_NGINX="$TMP/t-none" PHP_BUILD_APPS=shlink) || true
check "--domain app=shlink adds gmp to the generic set" csv_has_all "$out" gmp sqlite3 bcmath
out=$(effp PHP_BUILD_ROOT="$NOROOT" PHP_BUILD_NGINX="$TMP/t-none" PHP_BUILD_APPS=flarum) || true
check "--domain app=flarum gets the generic set" csv_has_all "$out" pdo_mysql sqlite3 tokenizer
out=$(effp PHP_BUILD_ROOT="$NOROOT" PHP_BUILD_NGINX="$TMP/t-none" PHP_BUILD_WWW="$APPS") || true
check "the /var/www walk finds the applications too" csv_has_all "$out" sodium redis pdo_mysql
eff_err() ( PHP_BUILD_ROOT=$NOROOT; PHP_BUILD_NGINX=$TMP/t-wp; PHP_EXT_EXTRA=$1; { php_build_effective_exts >/dev/null; } 2>&1 )
out=$(eff_err oci8) && st=0 || st=$?
check "an unbuildable PHP_EXT_EXTRA name fails the set" test "$st" = 1
check "the failure names the extension" has "$out" "no source build path for: oci8"
out=$(effp PHP_BUILD_ROOT="$NOROOT" PHP_BUILD_NGINX="$TMP/t-wp" PHP_EXT_EXTRA=oci8 SETUP_PHP_ALLOW_MISSING_EXT=1) || true
check "SETUP_PHP_ALLOW_MISSING_EXT=1 drops the unbuildable name" csv_lacks "$out" oci8
check "SETUP_PHP_ALLOW_MISSING_EXT=1 keeps the rest of the set" csv_has "$out" mysqli
# Series ceilings of PECL extensions (1.22.3): redis 6.3.0 builds up to 8.5.
# Since 1.22.22 the shipped ceiling is 8.6 (phpredis 6.4.0RC1); the mechanism
# below runs with the former 8.5 ceiling pinned, restored after it.
check "series ceiling: the shipped redis ceiling is PHP 8.6" test "${PHP_EXT_SERIES_MAX[redis]}" = 8.6
PHP_EXT_SERIES_MAX[redis]=8.5
check "series ceiling: redis is buildable for PHP 8.5" php_build_ext_buildable_for 8.5 redis
check "series ceiling: redis is not buildable for PHP 8.6" not php_build_ext_buildable_for 8.6 redis
check "series ceiling: an extension without a ceiling builds on 8.6" php_build_ext_buildable_for 8.6 igbinary
check "series ceiling: no version means no ceiling" php_build_ext_buildable_for "" redis
out=$( ( PHP_BUILD_ROOT=$NOROOT; PHP_BUILD_NGINX=$TMP/t-none; PHP_BUILD_APPS=chevereto; php_build_effective_exts 8.6 >/dev/null ) 2>&1 ) && st=0 || st=$?
check "series ceiling: Chevereto on PHP 8.6 fails the set (it needs redis)" test "$st" = 1
check "series ceiling: the failure names the ceiling" has "$out" "redis builds up to PHP 8.5"
out=$(effp PHP_BUILD_ROOT="$NOROOT" PHP_BUILD_NGINX="$TMP/t-none" PHP_BUILD_APPS=chevereto 8.5) || true
check "series ceiling: Chevereto on PHP 8.5 keeps redis" csv_has "$out" redis
# 1.22.22: an application wants redis on 8.6, but the PHP serving it now
# (an 8.6 build without redis) does not load it either: the sites already
# run without it, so it is left out instead of failing the build.
out=$( ( PHP_BUILD_ROOT=$NOROOT; PHP_BUILD_NGINX=$TMP/t-none
         php_build_detect_apps() { printf 'chevereto\t%s\n' "$TMP/chev-live"; }
         php_upgrade_loaded_modules() { printf '%s\n' core curl mysqli pdo_mysql gd mbstring; }
         php_build_effective_exts 8.6 ) 2>&1 ) && st=0 || st=$?
check "series ceiling: wanted but not loaded by the serving PHP 8.6: the set resolves" test "$st" = 0
check "series ceiling: ... without redis" bash -c '[[ ,$(tail -n 1 <<<"$1"), != *,redis,* ]]' _ "$out"
check "series ceiling: ... and says why" has "$out" "the PHP serving the sites now does not load it either"
out=$( ( PHP_BUILD_ROOT=$NOROOT; PHP_BUILD_NGINX=$TMP/t-none
         php_build_detect_apps() { printf 'chevereto\t%s\n' "$TMP/chev-live"; }
         php_upgrade_loaded_modules() { printf '%s\n' core curl redis igbinary; }
         php_build_effective_exts 8.6 >/dev/null ) 2>&1 ) && st=0 || st=$?
check "series ceiling: a serving PHP that loads redis still refuses (it would be lost)" test "$st" = 1
out=$( ( PHP_BUILD_ROOT=$NOROOT; PHP_BUILD_NGINX=$TMP/t-none; PHP_BUILD_APPS=chevereto
         php_upgrade_loaded_modules() { :; }
         php_build_effective_exts 8.6 >/dev/null ) 2>&1 ) && st=0 || st=$?
check "series ceiling: no serving PHP to ask (fresh install) still refuses" test "$st" = 1
out=$( ( PHP_BUILD_ROOT=$NOROOT; PHP_BUILD_NGINX=$TMP/t-none; PHP_BUILD_APPS=chevereto
         php_upgrade_loaded_modules() { printf '%s\n' core curl mysqli; }
         php_build_effective_exts 8.6 >/dev/null ) 2>&1 ) && st=0 || st=$?
check "series ceiling: a site being created (--domain app=) is never waived" test "$st" = 1
out=$(effp PHP_BUILD_ROOT="$NOROOT" PHP_BUILD_NGINX="$TMP/t-wp" PHP_EXT_EXTRA=redis 8.6) && st=0 || st=$?
check "series ceiling: redis kept only by PHP_EXT_EXTRA is left out on 8.6, the set still resolves" test "$st" = 0
check "series ceiling: ... and redis is not in it" csv_lacks "$out" redis
check "series ceiling: ... the rest of the set stays" csv_has "$out" mysqli
PHP_EXT_SERIES_MAX[redis]=8.6

# ---------------------------------------------------------------------------
# Add-only detection (R11)
# ---------------------------------------------------------------------------
ADD=$TMP/add
( sandbox "$ADD"; mk_build 8.4 ctype,gmp,soap; php_active_set 8.4; mk_build 8.3 ctype,shmop )
add_eff() { effp PHP_BUILD_ROOT="$ADD/root" PHP_ACTIVE_FILE="$ADD/etc/setup-active" PHP_BUILD_NGINX="$TMP/t-wp" "$@"; }
out=$(add_eff 8.4) || true
check "add-only: the current build's gmp and soap stay in the set" csv_has_all "$out" gmp soap
check "add-only: soap pulls libxml" csv_has "$out" libxml
check "add-only: the detected application is still added" csv_has_all "$out" sodium mysqli
out=$(add_eff PHP_BUILD_EXT_RESET=1 8.4) || true
check "PHP_BUILD_EXT_RESET=1 lets the set shrink to what is detected" csv_lacks_all "$out" gmp soap
check "PHP_BUILD_EXT_RESET=1 keeps the detected application" csv_has "$out" sodium
out=$(add_eff 8.5) || true
check "a new series carries the active build's set" csv_has_all "$out" gmp soap
out=$(add_eff 8.3) || true
check "a kept older series keeps its own set" csv_has "$out" shmop
check "a kept older series also gets the active build's set" csv_has_all "$out" gmp soap
out=$(add_eff) || true
check "without a version the active version's record counts" csv_has "$out" gmp
printf 'calendar\n' > "$ADD/root/8.4/exts.want"
out=$(add_eff 8.4) || true
check "exts.want is the current record when present" csv_has "$out" calendar
check "exts.want replaces build.info as the record" csv_lacks_all "$out" gmp soap
rm -f "$ADD/root/8.4/exts.want"

# An uncertain SQLite scan (status 2, timeout or unreadable) keeps what the
# current build has, and reports it.
mk_wp "$APPS/wp-uncertain"
mk_vhost "$TMP/t-wp-uncertain" wpu "$APPS/wp-uncertain"
printf '%s\t2\t%s\n' "$(date +%s)" "$APPS/wp-uncertain" > "$TMP/scan-uncertain"
( sandbox "$TMP/unc-a"; mk_build 8.4 ctype,sqlite3,pdo_sqlite; php_active_set 8.4 )
( sandbox "$TMP/unc-b"; mk_build 8.4 ctype; php_active_set 8.4 )
unc() ( # SANDBOX -> set, then the stderr
  PHP_BUILD_ROOT=$1/root; PHP_ACTIVE_FILE=$1/etc/setup-active
  PHP_BUILD_NGINX=$TMP/t-wp-uncertain; PHP_BUILD_SCAN_CACHE=$TMP/scan-uncertain
  php_build_effective_exts 8.4 2>"$1/err"
)
out=$(unc "$TMP/unc-a") || true
check "an uncertain SQLite scan keeps the current build's sqlite3/pdo_sqlite" csv_has_all "$out" sqlite3 pdo_sqlite
check "an uncertain SQLite scan is reported" file_has "$TMP/unc-a/err" "SQLite scan of $APPS/wp-uncertain"
out=$(unc "$TMP/unc-b") || true
check "an uncertain SQLite scan adds nothing the build did not have" csv_lacks "$out" sqlite3

# ---------------------------------------------------------------------------
# Union guard (R8): the set must hold php_upgrade_app_required_extensions
# ---------------------------------------------------------------------------
mk_wp "$APPS/wp-redis"
printf '<?php\n$r = new Redis();\n$r->connect("127.0.0.1");\n' > "$APPS/wp-redis/wp-content/object-cache.php"
mk_vhost "$TMP/t-wp-redis" wpr "$APPS/wp-redis"
reqmiss() ( PHP_BUILD_ROOT=$NOROOT; PHP_BUILD_NGINX=$1; php_build_requirements_missing "$2" )
union_ok() { # TREE APP ROOT: every install-mode requirement is in the effective set
  local s n
  s=$(effp PHP_BUILD_ROOT="$NOROOT" PHP_BUILD_NGINX="$1") || return 1
  for n in $(php_upgrade_app_required_extensions "$2" "$3" install); do
    csv_has "$s" "${n,,}" || return 1
  done
}
check "union guard: wordpress requirements are in its set" union_ok "$TMP/t-wp" wordpress "$APPS/wp"
check "union guard: wordpress with a phpredis drop-in" union_ok "$TMP/t-wp-redis" wordpress "$APPS/wp-redis"
check "union guard: xenforo requirements are in its set" union_ok "$TMP/t-xf" xenforo "$APPS/xf"
check "union guard: xenforo with Redis" union_ok "$TMP/t-xf-redis" xenforo "$APPS/xf-redis"
check "union guard: chevereto requirements are in its set" union_ok "$TMP/t-chev" chevereto "$APPS/chev"
out=$(effp PHP_BUILD_ROOT="$NOROOT" PHP_BUILD_NGINX="$TMP/t-wp-redis") || true
check "a phpredis object-cache drop-in adds redis and igbinary" csv_has_all "$out" redis igbinary
check "the build guard passes the computed set" reqmiss "$TMP/t-wp-redis" "$out"
lean=$(tr ',' '\n' <<<"$out" | grep -vxE 'redis|igbinary' | paste -sd, -) || true
out=$(reqmiss "$TMP/t-wp-redis" "$lean") && st=0 || st=$?
check "the build guard refuses a set without the drop-in's redis" test "$st" = 1
check "the refusal names app, root and extension" has "$out" "wordpress|$APPS/wp-redis|redis"
allow_waive() ( SETUP_PHP_ALLOW_MISSING_EXT=1; reqmiss "$TMP/t-wp-redis" "$lean" >/dev/null )
check "SETUP_PHP_ALLOW_MISSING_EXT=1 waives the build guard" allow_waive

# ---------------------------------------------------------------------------
# --php ext= (php_build_ext_option) and PHP_EXT_EXTRA persistence
# ---------------------------------------------------------------------------
extopt() ( # TUNING-FILE START LIST -> rc=, extra=, reset=, exported=
  SETUP_TUNING_FILE=$1
  PHP_EXT_EXTRA=$2
  unset PHP_BUILD_EXT_RESET
  local rc=0
  php_build_ext_option "$3" 2>/dev/null || rc=$?
  printf 'rc=%s extra=%s reset=%s exported=%s\n' "$rc" "$PHP_EXT_EXTRA" "${PHP_BUILD_EXT_RESET:-unset}" \
    "$(bash -c 'printf %s "${PHP_EXT_EXTRA-unset}"')"
)
tf=$TMP/tuning-ext
out=$(extopt "$tf" "" "intl,GMP") || true
check "ext=intl,GMP adds both, sorted and lower-case" has "$out" "rc=0 extra=gmp,intl "
check "adding names does not allow the set to shrink" has "$out" "reset=unset"
check "PHP_EXT_EXTRA is exported to the build tool" has "$out" "exported=gmp,intl"
# The file is written shell-quoted (%q; bash escapes the comma) and sourced
# by the host: compare the value it yields.
# shellcheck disable=SC1090
tuning_value() ( unset "$2"; [[ -f $1 ]] && source "$1"; printf "%s" "${!2-unset}" ) # FILE KEY
check "PHP_EXT_EXTRA is persisted in the tuning file" test "$(tuning_value "$tf" PHP_EXT_EXTRA)" = "gmp,intl"
out=$(extopt "$tf" "gmp,intl" "-intl") || true
check "ext=-intl drops one name" has "$out" "rc=0 extra=gmp "
check "ext=-NAME allows the next build to shrink" has "$out" "reset=1"
check "the tuning file is rewritten, not appended" test "$(grep -c '^PHP_EXT_EXTRA=' "$tf")" = 1
check "the tuning file holds the trimmed list" file_line "$tf" "PHP_EXT_EXTRA=gmp"
out=$(extopt "$tf" "gmp,intl" "soap,-gmp") || true
check "names and -NAME combine in one list" has "$out" "extra=intl,soap "
out=$(extopt "$tf" "gmp,intl" "none") || true
check "ext=none clears the list" has "$out" "rc=0 extra= reset=1"
check "ext=none persists an empty list" file_line "$tf" "PHP_EXT_EXTRA=''"
out=$(extopt "$tf" "" "intl,intl") || true
check "a repeated name is recorded once" has "$out" "extra=intl "
tf2=$TMP/tuning-ext-refused
out=$(extopt "$tf2" "gmp" "intl,oci8") || true
check "an unbuildable name refuses the whole list" has "$out" "rc=1 extra=gmp "
check "a refused list writes nothing" test ! -e "$tf2"
plus_rc=0; q php_ext_validate +intl || plus_rc=1
out=$(extopt "$TMP/tuning-plus" "" "+intl") || true
opt_plus=1; has "$out" "rc=0" && opt_plus=0
check "ext=+NAME: the validator and php_build_ext_option agree" test "$plus_rc" = "$opt_plus"

# 1.22.15: ext=minimal, XenForo's own set, add-on requirements
out=$(extopt "$TMP/tuning-min" "calendar,ftp,imagick,intl,redis" "minimal") || true
check "ext=minimal keeps only imagick of the extras" has "$out" "rc=0 extra=imagick reset=1"
out=$(extopt "$TMP/tuning-min" "calendar,intl" "minimal,gmp") || true
check "ext=minimal,NAME adds names after the reset (no imagick when it was not there)" has "$out" "rc=0 extra=gmp reset=1"
check "ext=minimal passes the validator" q php_ext_validate minimal,intl
check "the XenForo set carries gmp (push) and sodium (passkeys)" \
  bash -c 'x=" $(tr "\n" " " <<<"$1") "; [[ $x == *" gmp "* && $x == *" sodium "* ]]' _ "$(php_upgrade_app_requirements xenforo)"
check "the fallback XenForo set matches the single table" \
  test "$(php_upgrade_app_requirements xenforo | tr '[:upper:]' '[:lower:]' | sort | paste -sd,)" = "$( (unset -f php_upgrade_app_requirements; php_build_app_exts xenforo) | sort | paste -sd,)"
X=$TMP/xf-addons
mk_xf "$X"
mkdir -p "$X/src/addons/ThemeHouse/Holidays" "$X/src/addons/Single" "$X/src/addons/Vendor/NoReq"
printf '{"require": {"php-ext/calendar": ["*", "Calendar PHP extension"], "php": ["7.2"]}}\n' > "$X/src/addons/ThemeHouse/Holidays/addon.json"
printf '{"require": {"php-ext/Intl": ["*"], "php-ext/memcached": ["*"], "php-ext/json": ["*"]}}\n' > "$X/src/addons/Single/addon.json"
printf '{"title": "no requirements"}\n' > "$X/src/addons/Vendor/NoReq/addon.json"
out=$(php_upgrade_xf_addon_exts "$X" | paste -sd, -)
check "add-on php-ext requirements are read (one and two directory levels, lower-cased)" test "$out" = "calendar,intl"
check "an unbuildable or core add-on requirement is not printed (memcached, json)" bash -c '[[ $1 != *memcached* && $1 != *json* ]]' _ "$out"
check "the XenForo requirement list includes its add-ons' php-ext names" \
  bash -c '[[ " $(tr "\n" " " <<<"$1") " == *" calendar "* ]]' _ "$(php_upgrade_app_required_extensions xenforo "$X" install)"
mk_xf "$TMP/xf-noaddons"
check "a XenForo root without add-ons prints nothing extra" test -z "$(php_upgrade_xf_addon_exts "$TMP/xf-noaddons")"
# The current build is carried over; an application's set and the extras
# add to it.
eff() ( # EXTRA APPS -> effective set
  PHP_EXT_EXTRA=$1; local apps=$2
  unset PHP_BUILD_EXT_RESET
  _pb_prev_union() { echo "gmp,mysqli,shmop,sqlite3"; }
  php_build_detect_apps() { local a; for a in $apps; do printf '%s\t%s\n' "$a" "$X"; done; }
  _pb_sqlite_scan() { return 1; }
  php_build_effective_exts 8.3 2>/dev/null
)
out=$(eff "" "xenforo")
check "carry-over: the current build is carried over (shmop, sqlite3)" bash -c '[[ ,$1, == *,shmop,* && ,$1, == *,sqlite3,* ]]' _ "$out"
check "carry-over: an add-on requirement adds a name the build lacks (calendar)" bash -c '[[ ,$1, == *,calendar,* ]]' _ "$out"
out=$(eff "bcmath" "xenforo")
check "carry-over: PHP_EXT_EXTRA adds a name (bcmath)" bash -c '[[ ,$1, == *,bcmath,* ]]' _ "$out"
printf '<?php\n$config = [];\n$config["fsAdapters"]["data"] = function() { return new \\League\\Flysystem\\Adapter\\Ftp([]); };\n' > "$X/src/config.php"
check "an FTP adapter in config.php makes ftp a XenForo requirement" \
  bash -c '[[ " $(tr "\n" " " <<<"$1") " == *" ftp "* ]]' _ "$(php_upgrade_app_required_extensions xenforo "$X" install)"
out=$(eff "" "xenforo")
check "carry-over: ftp is built while an FTP adapter is configured" bash -c '[[ ,$1, == *,ftp,* ]]' _ "$out"
printf '<?php\n$config = [];\n// $config["fsAdapters"]["data"] = new \\League\\Flysystem\\Adapter\\Ftp([]);\n' > "$X/src/config.php"
check "a commented FTP adapter is not a requirement" \
  bash -c '[[ " $(tr "\n" " " <<<"$1") " != *" ftp "* ]]' _ "$(php_upgrade_app_required_extensions xenforo "$X" install)"
# ext/xml (1.22.18): not in the XenForo set; a board whose code calls the
# xml_parser_* API (an add-on, a vendor library) keeps it.
check "xml: the XenForo set no longer lists ext/xml" \
  bash -c '[[ " $(tr "\n" " " <<<"$1") " != *" xml "* ]]' _ "$(php_upgrade_app_requirements xenforo)"
check "xml: a board without xml_parser_* calls does not need it" \
  bash -c '[[ " $(tr "\n" " " <<<"$1") " != *" xml "* ]]' _ "$(php_upgrade_app_required_extensions xenforo "$X" install)"
mkdir -p "$X/src/addons/Some/Feed/vendor/lib"
printf '<?php\nfunction p($s) { $x = xml_parser_create("UTF-8"); xml_parse($x, $s); }\n' > "$X/src/addons/Some/Feed/vendor/lib/Parser.php"
check "xml: an add-on library calling xml_parser_create keeps it" \
  bash -c '[[ " $(tr "\n" " " <<<"$1") " == *" xml "* ]]' _ "$(php_upgrade_app_required_extensions xenforo "$X" install)"
printf '<?php\n// see xml_parser_create_ns in the PHP manual\n$s = "xml_parser_create";\n' > "$X/src/addons/Some/Feed/vendor/lib/Parser.php"
check "xml: a mention without a call does not count" \
  bash -c '[[ " $(tr "\n" " " <<<"$1") " != *" xml "* ]]' _ "$(php_upgrade_app_required_extensions xenforo "$X" install)"
printf '<?php\n$p = \\xml_parser_create_ns ( "UTF-8" );\n' > "$X/src/addons/Some/Feed/vendor/lib/Parser.php"
check "xml: a namespaced, spaced call counts" \
  bash -c '[[ " $(tr "\n" " " <<<"$1") " == *" xml "* ]]' _ "$(php_upgrade_app_required_extensions xenforo "$X" install)"
# Before PHP 8.2 utf8_encode/utf8_decode live in ext/xml (review, 1.22.18).
printf '<?php\nfunction n($s) { return utf8_decode($s); }\n' > "$X/src/addons/Some/Feed/vendor/lib/Parser.php"
check "xml: a utf8_decode caller keeps it for PHP 8.1" \
  bash -c '[[ " $(tr "\n" " " <<<"$1") " == *" xml "* ]]' _ "$(php_upgrade_app_required_extensions xenforo "$X" install 8.1)"
check "xml: a utf8_decode caller keeps it when the target is unknown" \
  bash -c '[[ " $(tr "\n" " " <<<"$1") " == *" xml "* ]]' _ "$(php_upgrade_app_required_extensions xenforo "$X" install)"
check "xml: on PHP 8.2+ utf8_decode is ext/standard's (no xml)" \
  bash -c '[[ " $(tr "\n" " " <<<"$1") " != *" xml "* ]]' _ "$(php_upgrade_app_required_extensions xenforo "$X" install 8.3)"
check "xml: PHP 10.0 counts as 8.2+" \
  bash -c '[[ " $(tr "\n" " " <<<"$1") " != *" xml "* ]]' _ "$(php_upgrade_app_required_extensions xenforo "$X" install 10.0)"
# A symlinked add-on directory is scanned (grep -R).
mkdir -p "$TMP/xf-linked-addon/Lib"
printf '<?php\n$p = xml_parser_create();\n' > "$TMP/xf-linked-addon/Lib/P.php"
printf '<?php\n' > "$X/src/addons/Some/Feed/vendor/lib/Parser.php"
ln -s "$TMP/xf-linked-addon" "$X/src/addons/Linked"
check "xml: an xml_parser_create caller in a symlinked add-on directory counts" \
  bash -c '[[ " $(tr "\n" " " <<<"$1") " == *" xml "* ]]' _ "$(php_upgrade_app_required_extensions xenforo "$X" install 8.3)"
rm "$X/src/addons/Linked"
rm -r "$X/src/addons/Some"
check "the profile reset keeps PHP_EXT_EXTRA and no other PHP_EXT_ pin (1.22.37: the retired prune markers are cleared)" \
  bash -c 'test "$(printf "%s\n" "$@" | grep "^PHP_EXT_")" = PHP_EXT_EXTRA' _ "${RESET_KEEP_PINS[@]}"
check "ext=-NAME passes the validator" q php_ext_validate -intl
persisted() ( # the tuning file as the host sources it, then the set
  # shellcheck disable=SC1090
  source "$1"
  PHP_BUILD_ROOT=$NOROOT
  PHP_BUILD_NGINX=$TMP/t-wp
  php_build_effective_exts 2>/dev/null
)
extopt "$TMP/tuning-src" "" "gmp,intl" >/dev/null || true
out=$(persisted "$TMP/tuning-src") || true
check "a persisted PHP_EXT_EXTRA reaches the next run's set" csv_has_all "$out" gmp intl

# ---------------------------------------------------------------------------
# SQLite detection on fixture roots
# ---------------------------------------------------------------------------
sq() ( # ROOT [CACHE] -> 0 present, 1 absent, 2 unknown
  local rc=0
  PHP_BUILD_SCAN_CACHE=${2:-$(mktemp "$TMP/sqcache.XXXXXX")}
  _pb_sqlite_scan "$1" || rc=$?
  printf '%s' "$rc"
)
S=$TMP/sqlite
mkdir -p "$S/magic/data" "$S/magic3" "$S/dsn1" "$S/dsn2" "$S/class" "$S/nomagic" "$S/withvendor/vendor/lib" \
  "$S/deep/a/b/c/d" "$S/depth4/a/b/c" "$S/none"
printf 'SQLite format 3\000\020\000\001\001' > "$S/magic/data/site.db"
printf 'SQLite format 3\000\020\000' > "$S/magic3/store.sqlite3"
printf '<?php\n$pdo = new PDO('"'"'sqlite:'"'"' . __DIR__ . "/app.db");\n' > "$S/dsn1/db.php"
printf '<?php\n$pdo = new PDO("sqlite:/var/lib/app/app.db");\n' > "$S/dsn2/db.php"
printf '<?php\n$db = new \\SQLite3(__DIR__ . "/x");\n' > "$S/class/db.php"
printf 'not a database' > "$S/nomagic/cache.db"
printf '<?php\n$pdo = new PDO("sqlite::memory:");\n' > "$S/withvendor/vendor/lib/x.php"
printf '<?php echo 1;\n' > "$S/withvendor/index.php"
printf 'SQLite format 3\000' > "$S/deep/a/b/c/d/e.db"
printf 'SQLite format 3\000' > "$S/depth4/a/b/c/d.db"
printf '<?php echo "no database";\n' > "$S/none/index.php"
check "sqlite: a *.db file with the SQLite magic" test "$(sq "$S/magic")" = 0
check "sqlite: a *.sqlite3 file with the SQLite magic" test "$(sq "$S/magic3")" = 0
check "sqlite: a single-quoted PDO sqlite: DSN" test "$(sq "$S/dsn1")" = 0
check "sqlite: a double-quoted PDO sqlite: DSN" test "$(sq "$S/dsn2")" = 0
check "sqlite: new \\SQLite3(" test "$(sq "$S/class")" = 0
check "sqlite: a *.db file without the magic is no SQLite use" test "$(sq "$S/nomagic")" = 1
check "sqlite: vendor/ is not scanned" test "$(sq "$S/withvendor")" = 1
check "sqlite: a database at depth 4 is found" test "$(sq "$S/depth4")" = 0
check "sqlite: deeper than 4 levels is not scanned" test "$(sq "$S/deep")" = 1
check "sqlite: a plain PHP root is no SQLite use" test "$(sq "$S/none")" = 1
check "sqlite: a missing root is unknown" test "$(sq "$S/missing")" = 2
# 1.22.42: a XenForo root's data/ and internal_data/ and a WordPress root's
# wp-content/uploads/ are upload trees (millions of files on a big board:
# the walk timed out on a live forum); they are skipped, by path from the
# root, and only in that application's root.
mkdir -p "$S/xf/src" "$S/xf/data/attachments/0" "$S/xf/internal_data/attachments/1" "$S/xf/library"
printf '<?php\n' > "$S/xf/src/XF.php"
printf 'SQLite format 3\000' > "$S/xf/data/attachments/0/upload.db"
printf 'SQLite format 3\000' > "$S/xf/internal_data/attachments/1/upload.sqlite"
printf '<?php $pdo = new PDO("sqlite:/x");\n' > "$S/xf/internal_data/attachments/1/upload.php"
check "sqlite: a XenForo root's data/ and internal_data/ are not scanned" test "$(sq "$S/xf")" = 1
printf 'SQLite format 3\000' > "$S/xf/library/addon.db"
check "sqlite: a XenForo root still finds a database outside its upload trees" test "$(sq "$S/xf/")" = 0
mkdir -p "$S/wpup/wp-content/uploads/2026/12"
printf '<?php\n' > "$S/wpup/wp-config.php"
printf 'SQLite format 3\000' > "$S/wpup/wp-content/uploads/2026/12/file.db"
check "sqlite: a WordPress root's wp-content/uploads/ is not scanned" test "$(sq "$S/wpup")" = 1
mkdir -p "$S/notxf/internal_data"
printf 'SQLite format 3\000' > "$S/notxf/internal_data/app.db"
check "sqlite: internal_data/ of a root that is not XenForo is still scanned" test "$(sq "$S/notxf")" = 0
sqcache=$TMP/sq-cache-reuse
mkdir -p "$S/cached"
printf 'SQLite format 3\000' > "$S/cached/a.db"
first=$(sq "$S/cached" "$sqcache") || true
rm -f "$S/cached/a.db"
second=$(sq "$S/cached" "$sqcache") || true
check "sqlite: a scan result is reused within 10 minutes" test "$first:$second" = "0:0"
mk_wp "$APPS/wp-sqlite"
mkdir -p "$APPS/wp-sqlite/wp-content/database"
printf 'SQLite format 3\000' > "$APPS/wp-sqlite/wp-content/database/.ht.sqlite"
mk_vhost "$TMP/t-wp-sqlite" wps "$APPS/wp-sqlite"
out=$(effp PHP_BUILD_ROOT="$NOROOT" PHP_BUILD_NGINX="$TMP/t-wp-sqlite") || true
check "a WordPress root with a SQLite database gets sqlite3, pdo_sqlite and pdo" csv_has_all "$out" sqlite3 pdo_sqlite pdo

# ---------------------------------------------------------------------------
# Redis detection (XenForo config, WordPress drop-ins)
# ---------------------------------------------------------------------------
rn() ( local rc=0; _pb_redis_needed "$1" "$2" || rc=$?; printf '%s' "$rc" )
R=$TMP/redis
mk_xf "$R/xf-on" "\$config['cache']['provider'] = 'Redis';"
mk_xf "$R/xf-lower" "\$config['cache']['provider'] = \"redis\";"
mk_xf "$R/xf-doctrine" "\$config['cache']['provider'] = 'Doctrine\\Common\\Cache\\RedisCache';"
mk_xf "$R/xf-sv" "\$config['cache']['provider'] = 'SV\\RedisCache\\Redis';"
mk_xf "$R/xf-slash" "// \$config['cache']['provider'] = 'Redis';"
mk_xf "$R/xf-hash" "# \$config['cache']['provider'] = 'Redis';"
mk_xf "$R/xf-memcached" "\$config['cache']['provider'] = 'Memcached';"
mk_xf "$R/xf-plain"
check "xenforo: provider 'Redis' needs redis" test "$(rn xenforo "$R/xf-on")" = 0
check "xenforo: the provider name is matched case-insensitively" test "$(rn xenforo "$R/xf-lower")" = 0
check "xenforo: Doctrine's RedisCache class needs redis" test "$(rn xenforo "$R/xf-doctrine")" = 0
check "xenforo: the SV RedisCache add-on counts as needing redis (1.22.13)" test "$(rn xenforo "$R/xf-sv")" = 0
check "xenforo: a // commented example does not count" test "$(rn xenforo "$R/xf-slash")" = 1
check "xenforo: a # commented example does not count" test "$(rn xenforo "$R/xf-hash")" = 1
check "xenforo: the Memcached provider needs no redis" test "$(rn xenforo "$R/xf-memcached")" = 1
check "xenforo: a config without a cache provider needs no redis" test "$(rn xenforo "$R/xf-plain")" = 1
agree() { # ROOT: _pb_redis_needed and the single table (install mode) agree
  local a=1 b=1
  [[ $(rn xenforo "$1") == 0 ]] && a=0
  php_upgrade_app_required_extensions xenforo "$1" install | grep -qx redis && b=0
  [[ $a == "$b" ]]
}
for x in xf-on xf-lower xf-doctrine xf-sv xf-slash xf-hash xf-memcached xf-plain; do
  check "xenforo ${x}: the build and the requirement table agree on redis" agree "$R/$x"
done
mk_wp "$R/wp-phpredis"
printf '<?php\n$this->redis = new \\Redis();\n' > "$R/wp-phpredis/wp-content/object-cache.php"
mk_wp "$R/wp-predis"
printf '<?php\n// Redis Object Cache\nuse Predis\\Client;\n$c = new Redis();\n' > "$R/wp-predis/wp-content/object-cache.php"
mk_wp "$R/wp-ocp"
printf '<?php\n// Object Cache Pro\nclass RedisCachePro {}\n' > "$R/wp-ocp/wp-content/object-cache.php"
mk_wp "$R/wp-none"
check "wordpress: a drop-in that creates \\Redis needs redis" test "$(rn wordpress "$R/wp-phpredis")" = 0
check "wordpress: a Predis drop-in needs no redis" test "$(rn wordpress "$R/wp-predis")" = 1
check "wordpress: Object Cache Pro needs redis" test "$(rn wordpress "$R/wp-ocp")" = 0
check "wordpress: no drop-in needs no redis" test "$(rn wordpress "$R/wp-none")" = 1
check "chevereto's redis comes from its table, not the drop-in rule" test "$(rn chevereto "$APPS/chev")" = 1

# ---------------------------------------------------------------------------
# tools/php-build.sh: per-SAPI verify lists, OPcache, version policy, check
# ---------------------------------------------------------------------------
cat > "$TMP/tool-stubs.sh" <<'EOF'
# Network and logging stubs for tools/php-build.sh in tests.
logger() { :; }
http_get() { [[ -n ${FAKE_JSON:-} ]] || return 1; printf '%s' "$FAKE_JSON"; }
git() { local t; for t in ${FAKE_TAGS:-}; do printf 'deadbeef\trefs/tags/%s\n' "$t"; done; }
resolve_all() { :; }
# The fake php binaries are shell scripts: they run on no allocator.  The
# real mimalloc check is covered by t-build-alloc.sh and the grep below.
malloc_linked() { :; }
EOF
tool_run() { # CODE: bash with tools/php-build.sh sourced (no main) and the stubs
  PHP_BUILD_SOURCE_ONLY=1 bash -c 'source "$1"; source "$2"; eval "$3"' _ \
    "$ROOT/tools/php-build.sh" "$TMP/tool-stubs.sh" "$1" 2>&1
}
vc() { # VER "FPM-MODULES" "CLI-MODULES" "SET" [REPORTED-VERSION] -> output, status=N
  local d oc="" rc=0 o
  local -a fm=() cm=()
  d=$(mktemp -d "$TMP/vc.XXXXXX")
  read -ra fm <<<"$2"
  read -ra cm <<<"$3"
  mk_fake_php "$d/fpm" "${fm[@]}"
  mk_fake_php "$d/cli" "${cm[@]}"
  printf '%s\n' "${5:-$1.3}" > "$d/fpm.version"
  printf '%s\n' "${5:-$1.3}" > "$d/cli.version"
  [[ -n ${VC_WARN:-} ]] && printf '%s\n' "$VC_WARN" > "$d/fpm.warn"
  if ! _pb_ver_ge "$1" 8.5; then oc=$d/opcache.so; : > "$oc"; fi
  mkdir -p "$d/work"
  o=$(tool_run "verify_candidates '$1' '$d/fpm' '$d/cli' '$oc' '$4' '$d/work' '${VC_LENIENT:-}'") || rc=$?
  printf '%s\nstatus=%s\n' "$o" "$rc"
}
C84="core date hash json pcre reflection spl standard random opcache"
C81="core date hash json pcre reflection spl standard opcache"
SET="curl opcache pcntl phar"
out=$(vc 8.4 "$C84 cgi-fcgi curl" "$C84 curl phar pcntl" "$SET") || true
check "verify: FPM without pcntl and the CLI with it pass" has "$out" "status=0"
check "verify: the JIT result is printed" has "$out" $'1\nstatus=0'
out=$(vc 8.4 "$C84 cgi-fcgi curl" "$C84 curl phar" "$SET") || true
check "verify: a CLI without pcntl is refused" has "$out" "cli candidate lacks the pcntl module"
out=$(vc 8.4 "$C84 cgi-fcgi curl pcntl" "$C84 curl phar pcntl" "$SET") || true
check "verify: pcntl in a new FPM is refused (1.22.58)" has "$out" "fpm candidate has modules outside the set: pcntl"
out=$(vc 8.4 "$C84 cgi-fcgi curl phar" "$C84 curl phar pcntl" "$SET") || true
check "verify: phar in a new FPM is refused (1.22.58)" has "$out" "fpm candidate has modules outside the set: phar"
out=$(VC_LENIENT=lenient vc 8.4 "$C84 cgi-fcgi curl phar pcntl" "$C84 curl phar pcntl" "$SET") || true
check "verify: lenient (BOLT on an installed build) accepts them in FPM" has "$out" "status=0"
check "verify: the BOLT pass re-verifies leniently" \
  grep -qE 'verify_candidates .*"\$work" lenient >/dev/null' "$ROOT/tools/php-build.sh"
out=$(vc 8.4 "$C84 cgi-fcgi curl" "$C84 curl phar pcntl cgi-fcgi" "$SET") || true
check "verify: cgi-fcgi is allowed in FPM only" has "$out" "cli candidate has modules outside the set: cgi-fcgi"
out=$(vc 8.4 "$C84 curl" "$C84 curl phar pcntl" "$SET") || true
check "verify: FPM does not need to list cgi-fcgi" has "$out" "status=0"
out=$(vc 8.4 "$C84 cgi-fcgi curl intl" "$C84 curl phar pcntl" "$SET") || true
check "verify: a module outside the set is refused" has "$out" "fpm candidate has modules outside the set: intl"
out=$(vc 8.4 "${C84/ opcache/} cgi-fcgi curl" "$C84 curl phar pcntl" "$SET") || true
check "verify: a candidate without OPcache is refused" has "$out" "fpm candidate lacks the opcache module"
out=$(vc 8.4 "${C84/ random/} cgi-fcgi curl" "${C84/ random/} curl phar pcntl" "$SET") || true
check "verify: 8.4 requires random" has "$out" "lacks the random module"
out=$(vc 8.1 "$C81 cgi-fcgi curl" "$C81 curl phar pcntl" "$SET") || true
check "verify: 8.1 has no random" has "$out" "status=0"
out=$(vc 8.5 "$C84 lexbor uri cgi-fcgi curl" "$C84 lexbor uri curl phar pcntl" "$SET") || true
check "verify: 8.5 allows lexbor and uri" has "$out" "status=0"
out=$(vc 8.5 "$C84 cgi-fcgi curl" "$C84 curl phar pcntl" "$SET") || true
check "verify: 8.5 does not require lexbor and uri" has "$out" "status=0"
out=$(vc 8.4 "$C84 lexbor cgi-fcgi curl" "$C84 curl phar pcntl" "$SET") || true
check "verify: lexbor before 8.5 is outside the set" has "$out" "outside the set: lexbor"
out=$(vc 8.4 "$C84 cgi-fcgi curl" "$C84 curl phar pcntl" "$SET" 8.3.9) || true
check "verify: a candidate of another series is refused" has "$out" "not a PHP 8.4 release"
out=$(VC_WARN='PHP Warning:  Module "curl" is already loaded in Unknown on line 0' \
  vc 8.4 "$C84 cgi-fcgi curl" "$C84 curl phar pcntl" "$SET") || true
check "verify: a start-up warning is refused" has "$out" "fpm candidate starts with warnings"
# 1.22.72: PHP prints "Failed loading" (no "warning") when opcache.so cannot
# resolve a symbol; that is refused as a start-up problem, not a missing module.
out=$(VC_WARN='Failed loading /x/8.4/lib/opcache.so:  /x/8.4/lib/opcache.so: undefined symbol: pcre2_compile_8' \
  vc 8.4 "$C84 cgi-fcgi curl" "$C84 curl phar pcntl" "$SET") || true
check "verify: an extension that fails to load is refused as a start-up problem" has "$out" "fpm candidate starts with warnings"

# opcache_symbols_ok (1.22.72): before 8.5 a php-fpm that does not export the
# pcre2_* symbols its opcache.so imports is stale (PCRE2 10.50 hid them).
osk() { # NEED HAVE -> rc of opcache_symbols_ok 8.3 under a stub nm
  local r; r=$(mktemp -d "$TMP/osk.XXXXXX")
  mkdir -p "$r/8.3/lib" "$r/8.3/sbin"; : > "$r/8.3/lib/opcache.so"; : > "$r/8.3/sbin/php-fpm"
  tool_run "ROOT='$r'
    nm() { case \"\$2\" in --undefined-only) for s in $1; do echo \"                 U \$s\"; done;;
                          --defined-only) for s in $2; do echo \"0000000000001000 T \$s\"; done;; esac; }
    if opcache_symbols_ok 8.3; then echo rc=0; else echo rc=1; fi"
}
check "opcache symbols: exported pcre2 symbols are current" has "$(osk 'pcre2_compile_8 pcre2_match_8' 'pcre2_compile_8 pcre2_match_8 pcre2_jit_compile_8')" "rc=0"
check "opcache symbols: a pcre2 symbol php-fpm does not export is stale" has "$(osk 'pcre2_compile_8 pcre2_match_8' 'pcre2_match_8')" "rc=1"
check "opcache symbols: an opcache.so without pcre2 imports is current" has "$(osk 'zend_hash_find' '')" "rc=0"


# ensure_packages (1.22.21): apt-daily's `apt-get update` holds the lists
# lock for a few seconds; a lock message is retried, any other error stops.
ep_case() { # MODE -> the apt calls and the status
  local calls
  calls=$(mktemp -u "$TMP/ep-calls.XXXXXX")
  tool_run "
    dpkg-query() { return 1; }
    sleep() { :; }
    sudo() { shift; \"\$@\"; }   # -n, then the command (CI runs tests unprivileged)
    apt-get() {
      echo \"apt-get \$*\" >> '$calls'
      if [[ \" \$* \" == *' update '* ]]; then
        n=\$(grep -c ' update ' '$calls')
        case $1 in
          lock-once)  [[ \$n -ge 2 ]] && return 0; echo 'E: Could not get lock /var/lib/apt/lists/lock. It is held by process 1 (apt-get)'; return 100 ;;
          lock-ever)  echo 'E: Unable to lock directory /var/lib/apt/lists/'; return 100 ;;
          other|other-noinst) echo 'E: Failed to fetch http://x/InRelease  File has unexpected size'; return 100 ;;
        esac
      fi
      if [[ $1 == other-noinst && \" \$* \" == *' install '* ]]; then
        echo 'E: Failed to fetch http://mirror/pool/main/c/cpp.deb  503  Service Unavailable' >&2
        echo 'E: Unable to fetch some archives' >&2
        return 100
      fi
      return 0
    }
    BUILD_APT_LOCK_TRIES=4
    if ensure_packages nasm 2>'$calls.err'; then echo rc=0; else echo rc=\$?; fi
    grep '^ERROR:' '$calls.err' || true
  "
  cat "$calls" 2>/dev/null
}
out=$(ep_case lock-once) || true
check "ensure_packages: a busy lists lock is retried, then the install runs" \
  bash -c '[[ $1 == *rc=0* && $(grep -c "^apt-get .* update " <<<"$1") -eq 2 && $1 == *" install "* ]]' _ "$out"
out=$(ep_case other) || true
check "ensure_packages: one failing repository in the update still installs (1.22.22)" \
  bash -c '[[ $1 == *rc=0* && $(grep -c "^apt-get .* update " <<<"$1") -eq 1 && $1 == *" install "* ]]' _ "$out"
out=$(ep_case other-noinst) || true
check "ensure_packages: an install that fails after a failed update fails the step" \
  bash -c '[[ $1 == *rc=100* && $1 == *" install "* ]]' _ "$out"
check "ensure_packages: a failed install names apt's first error on an ERROR: line (1.22.30)" \
  has "$out" "ERROR: installing the build packages failed (apt-get status 100): Failed to fetch http://mirror/pool/main/c/cpp.deb  503  Service Unavailable"
out=$(ep_case lock-ever) || true
check "ensure_packages: a lock that never clears gives up after the tries" \
  bash -c '[[ $1 == *rc=1* && $(grep -c "^apt-get .* update " <<<"$1") -eq 4 && $1 != *" install "* ]]' _ "$out"

# phpredis for PHP 8.6+ (operator exemption, 1.22.22): REDIS_PHP86_VERSION
# (6.4.0RC1) until PECL's newest stable is at least that new; 8.5 and older
# keep the stable channel.
rv() { # STABLE PIN SERIES [LAST-BUILT] -> the version latest_of picks
  tool_run "
    bc_latest_of() { [[ \$1 == redis ]] && printf '%s' '$1'; }
    last_known() { [[ \$1 == redis ]] && printf '%s' '${4:-}'; }
    conf_get() { if [[ \$1 == redis-php86 ]]; then printf '%s' '$2'; else printf latest; fi; }
    latest_of redis '$3'
  "
}
check "phpredis: PHP 8.6 builds 6.4.0RC1 while the stable release is 6.3.0" test "$(rv 6.3.0 6.4.0RC1 8.6)" = 6.4.0RC1
check "phpredis: PHP 8.7 too" test "$(rv 6.3.0 6.4.0RC1 8.7)" = 6.4.0RC1
check "phpredis: PHP 8.5 keeps the stable 6.3.0" test "$(rv 6.3.0 6.4.0RC1 8.5)" = 6.3.0
check "phpredis: a stable 6.4.0 replaces the RC on 8.6" test "$(rv 6.4.0 6.4.0RC1 8.6)" = 6.4.0
check "phpredis: a newer stable (6.5.1) is used on 8.6" test "$(rv 6.5.1 6.4.0RC1 8.6)" = 6.5.1
check "phpredis: REDIS_PHP86_VERSION=latest turns the exemption off" test "$(rv 6.3.0 latest 8.6)" = 6.3.0
check "phpredis: with PECL unreachable the RC still serves 8.6" test "$(rv '' 6.4.0RC1 8.6)" = 6.4.0RC1
check "phpredis: offline after a stable 6.4.0 build: nothing printed, so the last build (6.4.0) stands" test -z "$(rv '' 6.4.0RC1 8.6 6.4.0)"
check "phpredis: offline after an RC build: the RC" test "$(rv '' 6.4.0RC1 8.6 6.4.0RC1)" = 6.4.0RC1
check "phpredis: offline after a 6.3.0 build (8.6 cannot use it): the RC" test "$(rv '' 6.4.0RC1 8.6 6.3.0)" = 6.4.0RC1
check "phpredis: the shipped php-build.conf names 6.4.0RC1" file_has "$ROOT/php-build.conf" "REDIS_PHP86_VERSION=6.4.0RC1"

# restart_checked (1.22.18): a binary swap on a running master is a reload
# (FPM re-execs from its path and keeps the socket), verified by the
# master's exe; anything else is the restart it was before.
rc_case() { # ACTIVE(0|1) EXE-AFTER-RELOAD NEEDRELOAD -> the systemctl calls and the status
  # Fresh names per case (it runs in $(...): a counter would not persist).
  local mark calls
  mark=$(mktemp -u "$TMP/rc-reloaded.XXXXXX"); calls=$(mktemp -u "$TMP/rc-calls.XXXXXX")
  tool_run "
    vdir() { printf /opt/php/%s \"\$1\"; }
    sleep() { :; }
    readlink() {
      if [[ \$1 == -f ]]; then printf '%s' \"\$2\"; return 0; fi
      if [[ \$1 == /proc/* ]]; then if [[ -f '$mark' ]]; then printf '%s' '$2'; else printf '%s' '/opt/php/8.3/sbin/php-fpm (deleted)'; fi; return 0; fi
      command readlink \"\$@\"
    }
    systemctl() {
      echo \"systemctl \$*\" >> '$calls'
      case \$1 in
        is-active) [[ $1 == 1 ]] ;;
        show) if [[ \$3 == NeedDaemonReload ]]; then echo '$3'; elif [[ \$3 == MainPID ]]; then echo 4242; fi; return 0 ;;
        reload) : > '$mark' ;;
        *) return 0 ;;
      esac
    }
    if restart_checked 8.3; then echo rc=0; else echo rc=1; fi
  "
  cat "$calls" 2>/dev/null
}
out=$(rc_case 1 /opt/php/8.3/sbin/php-fpm no) || true
check "restart_checked: a running master takes the new binary by reload" \
  bash -c '[[ $1 == *"systemctl reload php8.3-fpm"* && $1 != *"systemctl restart"* && $1 == *rc=0* ]]' _ "$out"
out=$(rc_case 1 "/opt/php/8.3/sbin/php-fpm (deleted)" no) || true
check "restart_checked: a master still on the old inode after the reload is restarted" \
  bash -c '[[ $1 == *"systemctl reload php8.3-fpm"*"systemctl restart php8.3-fpm"* ]]' _ "$out"
out=$(rc_case 0 /opt/php/8.3/sbin/php-fpm no) || true
check "restart_checked: a stopped unit is not reloaded" \
  bash -c '[[ $1 != *"systemctl reload"* && $1 == *"systemctl restart php8.3-fpm"* ]]' _ "$out"
out=$(rc_case 1 /opt/php/8.3/sbin/php-fpm yes) || true
check "restart_checked: a changed unit file gets the restart" \
  bash -c '[[ $1 != *"systemctl reload"* && $1 == *"systemctl restart php8.3-fpm"* ]]' _ "$out"

out=$(tool_run 'printf "%s" "$CLI_ONLY_EXTS"') || true
check "the tool's CLI-only list is pcntl, phar and posix (1.22.58)" test "$out" = "pcntl phar posix"
mkfml() { # DIR: a configured tree in PHP 8.4's form (fixture)
  mkdir -p "$1/main"
  printf '%s\n' '#include "php.h"' '#include "ext/date/php_date.h"' '#include "ext/pcntl/php_pcntl.h"' \
    '#include "ext/phar/php_phar.h"' '#include "ext/posix/php_posix.h"' '#include "ext/standard/php_standard.h"' \
    '' 'static zend_module_entry * const php_builtin_extensions[] = {' $'\tphpext_date_ptr,' $'\tphpext_pcntl_ptr,' \
    $'\tphpext_standard_ptr,' $'\tphpext_phar_ptr,' $'\tphpext_posix_ptr,' '};' > "$1/main/internal_functions_cli.c"
  printf '%s\n' 'PHP_BINARY_OBJS = main/internal_functions_cli.lo' \
    'BUILD_CLI = $(LIBTOOL) --mode=link $(CC) $(PHP_GLOBAL_OBJS:.lo=.o) $(PHP_BINARY_OBJS:.lo=.o) $(PHP_CLI_OBJS:.lo=.o) -o $(SAPI_CLI_PATH)' \
    'BUILD_FPM = $(LIBTOOL) --mode=link $(CC) $(PHP_GLOBAL_OBJS:.lo=.o) $(PHP_BINARY_OBJS:.lo=.o) $(PHP_FASTCGI_OBJS:.lo=.o) $(PHP_FPM_OBJS:.lo=.o) $(EXTRA_LIBS) -o $(SAPI_FPM_PATH)' \
    '$(SAPI_CLI_PATH): $(PHP_GLOBAL_OBJS) $(PHP_BINARY_OBJS) $(PHP_CLI_OBJS)' \
    '$(SAPI_FPM_PATH): $(PHP_GLOBAL_OBJS) $(PHP_BINARY_OBJS) $(PHP_FASTCGI_OBJS) $(PHP_FPM_OBJS)' \
    '-include main/internal_functions_cli.dep' 'main/internal_functions_cli.lo: main/internal_functions_cli.c' \
    $'\t$(LIBTOOL) --tag=CC --mode=compile $(CC) -Imain/ -c main/internal_functions_cli.c -o main/internal_functions_cli.lo  -MMD -MF main/internal_functions_cli.dep -MT main/internal_functions_cli.lo' \
    '' 'main/main.lo: main/main.c' $'\t$(LIBTOOL) --mode=compile $(CC) -c main/main.c -o main/main.lo' > "$1/Makefile"
}
mkfml "$TMP/fml"
out=$(tool_run "cd '$TMP/fml' && php_fpm_module_list && echo DONE") || true
check "php-fpm module list: the split runs" has "$out" DONE
fpmc=$(cat "$TMP/fml/main/internal_functions_fpm.c" 2>/dev/null || true)
check "php-fpm module list: no pcntl, phar or posix entry or header" \
  bash -c '! grep -qE "pcntl|phar|posix" <<<"$1"' _ "$fpmc"
check "php-fpm module list: date and standard stay" \
  bash -c 'grep -q "phpext_date_ptr," <<<"$1" && grep -q "phpext_standard_ptr," <<<"$1"' _ "$fpmc"
check "php-fpm module list: the CLI list is unchanged" grep -q 'phpext_posix_ptr,' "$TMP/fml/main/internal_functions_cli.c"
mk=$(cat "$TMP/fml/Makefile")
check "php-fpm module list: the FPM link takes the FPM list" \
  bash -c 'grep -qE "^BUILD_FPM = .* main/internal_functions_fpm\.o \\\$\(PHP_FASTCGI_OBJS" <<<"$1" && ! grep -E "^BUILD_FPM" <<<"$1" | grep -qF "PHP_BINARY_OBJS"' _ "$mk"
check "php-fpm module list: the FPM target depends on it" \
  bash -c 'grep -qE "^\\\$\(SAPI_FPM_PATH\): .*main/internal_functions_fpm\.lo" <<<"$1"' _ "$mk"
check "php-fpm module list: the CLI link is unchanged" \
  bash -c 'grep -qF "BUILD_CLI = \$(LIBTOOL) --mode=link \$(CC) \$(PHP_GLOBAL_OBJS:.lo=.o) \$(PHP_BINARY_OBJS:.lo=.o)" <<<"$1" && grep -qF "\$(SAPI_CLI_PATH): \$(PHP_GLOBAL_OBJS) \$(PHP_BINARY_OBJS)" <<<"$1"' _ "$mk"
check "php-fpm module list: a compile rule for the FPM list" \
  bash -c 'grep -qx "main/internal_functions_fpm.lo: main/internal_functions_fpm.c" <<<"$1" && grep -qF -- "-c main/internal_functions_fpm.c -o main/internal_functions_fpm.lo" <<<"$1"' _ "$mk"
mkfml "$TMP/fml2"; sed -i.bak 's/^PHP_BINARY_OBJS = .*/PHP_BINARY_OBJS = main\/other.lo/' "$TMP/fml2/Makefile"
out=$(tool_run "cd '$TMP/fml2' && php_fpm_module_list && echo DONE") || true
check "php-fpm module list: another Makefile form stops the build" lacks "$out" DONE
mkfml "$TMP/fml3"; sed -i.bak '/^\t\$(LIBTOOL) --tag=CC/d' "$TMP/fml3/Makefile"
out=$(tool_run "cd '$TMP/fml3' && php_fpm_module_list && echo DONE") || true
check "php-fpm module list: no compile rule stops the build" lacks "$out" DONE
check "the build splits the module list after configure, before make" \
  bash -c 'c=$(grep -n "^  env \"\${cfg_env\[@\]}\" ./configure" "$1" | cut -d: -f1); p=$(grep -n "^  if fpm_split_wanted \"\$set\"; then$" "$1" | cut -d: -f1); m=$(grep -n "^  nice -n 10 make -j" "$1" | cut -d: -f1); [[ -n $c && -n $p && -n $m ]] && (( c < p && p < m ))' _ "$ROOT/tools/php-build.sh"
check "a build without the split verifies leniently, with it strictly" \
  bash -c 'b=$(sed -n "/^  local vc_mode=lenient$/,/^  fi$/p" "$1"); grep -qF "php_fpm_module_list; vc_mode=\"\"" <<<"$b" && grep -qF "\"\$work\" \"\$vc_mode\")" "$1"' _ "$ROOT/tools/php-build.sh"
out=$(tool_run 'for s in "curl gd mysqli pcntl phar posix" "bcmath curl pcntl phar posix pdo_sqlite"; do fpm_split_wanted "$s" && echo split || echo keep; done; PHP_BUILD_FPM_CLI_ONLY=1 fpm_split_wanted "bcmath" && echo forced; PHP_BUILD_FPM_CLI_ONLY=0 fpm_split_wanted "curl" || echo off') || true
check "split: the three applications' sets split, a generic set keeps them" test "$out" = $'split\nkeep\nforced\noff'
# The gate's invariant: the generic set always has bcmath, the three
# applications' rows never do (in both copies of the table).
out=$(bash -c 'source "$1/lib/php-build.sh" >/dev/null 2>&1; source "$1/lib/php-upgrade.sh" >/dev/null 2>&1
  printf "generic=%s\n" "$(php_build_app_exts php | grep -cx bcmath)" "$(php_build_app_exts laravel | grep -cx bcmath)"
  for a in wordpress xenforo chevereto; do printf "%s=%s/%s\n" "$a" "$(php_build_app_exts "$a" | grep -cx bcmath)" "$(php_upgrade_app_requirements "$a" | grep -cix bcmath)"; done' _ "$ROOT") || true
check "split gate: the generic set carries bcmath, the three applications' sets do not" \
  test "$out" = $'generic=1\ngeneric=1\nwordpress=0/0\nxenforo=0/0\nchevereto=0/0'
out=$(tool_run 'core_required 8.1 | paste -sd, -; core_required 8.2 | paste -sd, -; core_allowed 8.5 fpm | paste -sd, -') || true
check "core of 8.1 has no random" has "$out" $'core,date,hash,json,pcre,reflection,spl,standard\n'
check "core of 8.2 adds random" has "$out" "standard,random"
check "8.5 FPM allows lexbor, uri and cgi-fcgi" has "$out" "lexbor,uri,cgi-fcgi"
out=$(tool_run 'core_allowed 8.4 cli; core_allowed 8.4 fpm') || true
check "8.4 allows only cgi-fcgi, in FPM" test "$out" = cgi-fcgi

out=$(tool_run 'opcache_shared 8.4 && echo shared-8.4; opcache_shared 8.5 || echo builtin-8.5; opcache_shared 9.0 || echo builtin-9.0; echo "[$(ext_flags 8.4 opcache /x)][$(ext_flags 8.5 opcache /x)]"') || true
check "OPcache is a shared module before 8.5" has "$out" "shared-8.4"
check "OPcache is compiled in from 8.5" has "$out" "builtin-8.5"
check "OPcache stays compiled in after 8.5" has "$out" "builtin-9.0"
check "8.4 configures --enable-opcache, 8.5 has no option" has "$out" "[--enable-opcache][]"
out=$(tool_run 'ext_flags 8.4 "curl oci8" /x') && st=0 || st=$?
check "the tool refuses an extension outside its recipe" test "$st" = 1
check "the refusal names it" has "$out" "extension 'oci8' is not part of the build recipe"
out=$(tool_run 'ext_flags 8.4 "redis igbinary" /x | paste -sd" " -') || true
check "redis links igbinary when both are in the set" has "$out" "--enable-redis --enable-redis-igbinary"

out=$(tool_run 'for v in 8.0 8.1 8.5 9.0 8.5.1 8; do if ver_supported "$v"; then printf "%s:y " "$v"; else printf "%s:n " "$v"; fi; done') || true
check "the tool supports 8.1 and newer series only" test "$out" = "8.0:n 8.1:y 8.5:y 9.0:y 8.5.1:n 8:n "
sup() { local v r=""; for v in 8.0 8.1 9.0 8.5.1 8.5RC1; do if php_series_supported "$v"; then r+="$v:y "; else r+="$v:n "; fi; done; printf '%s' "$r"; }
check "setup.sh agrees on the supported series" test "$(sup)" = "8.0:n 8.1:y 9.0:y 8.5.1:n 8.5RC1:n "
rel() ( export FAKE_JSON=$1 FAKE_TAGS=$2; tool_run "main $3" )
# php.net's JSON is read with perl's core JSON::PP (build-common json_eval);
# a host without it falls back to the php-src tags, checked below.
HAVE_JSON_PP=0
perl -MJSON::PP -e 1 >/dev/null 2>&1 && HAVE_JSON_PP=1
if (( HAVE_JSON_PP )); then
  out=$(rel '{"version":"8.5.3"}' "" "release 8.5") || true
  check "release: php.net's newest 8.5.Z" test "$out" = 8.5.3
  out=$(rel '{"8":{"version":"8.5.3"},"7":{"version":"7.4.33"}}' "" series) || true
  check "series: the newest released series from php.net" test "$out" = 8.5
else
  printf 'SKIP  php.net JSON checks (perl JSON::PP missing)\n'
fi
out=$(rel '{"version":"8.6.0RC1"}' "" "release 8.6") || true
check "release: an RC from php.net is never a release" test -z "$out"
out=$(rel "" "php-8.5.2 php-8.5.10 php-8.5.11RC1 php-8.6.0alpha1" "release 8.5") || true
check "release: php-src tags without a suffix only, newest by version" test "$out" = 8.5.10
out=$(rel "" "php-8.6.0RC1 php-8.6.0beta3" "release 8.6") || true
check "release: a series with only pre-releases has none" test -z "$out"
out=$(rel '{"8":{"version":"8.6.0RC1"}}' "php-8.5.3 php-8.6.0RC1 php-8.6.0alpha2" series) || true
check "series: an RC series is skipped (php-src fallback)" test "$out" = 8.5
out=$(rel "" "" "release 8.5.1") && st=0 || st=$?
check "release refuses X.Y.Z as the series argument" test "$st" = 1

chk() ( # EXTS.WANT -> cmd_check output, then rc=N
  export CHK_ROOT=$TMP/chk-$RANDOM CHK_WANT=$1
  mkdir -p "$CHK_ROOT/8.4/sbin"
  printf '%s\n' "$CHK_WANT" > "$CHK_ROOT/8.4/exts.want"
  tool_run 'ROOT=$CHK_ROOT
    printf "recipe=%s\ncpu=%s\nexts=ctype,curl\nmalloc=mimalloc\n" "$BUILD_RECIPE" "$(cpu_fingerprint)" > "$ROOT/8.4/build.info"
    rc=0; cmd_check 8.4 || rc=$?; echo "rc=$rc"'
)
out=$(chk ctype,curl,gmp) || true
check "check: a changed extension set is stale" has "$out" "rc=10"
check "check: the stale reason names old and new set" has "$out" "extensions ctype,curl -> ctype,curl,gmp"
out=$(chk curl,ctype) || true
check "check: the same set in another order is current" has "$out" "rc=0"
check "check: the same set reports no extension change" lacks "$out" "extensions"

# ---------------------------------------------------------------------------
# php_build_layout
# ---------------------------------------------------------------------------
L=$TMP/lay
lay() ( # SANDBOX [layout args...] after the setup in LAY_PRE (a function name)
  local d=$1 rc=0
  shift
  sandbox "$d"
  stub_host
  if [[ -n ${LAY_PRE:-} ]]; then "$LAY_PRE"; fi
  php_build_layout "$@" 2>>"$d/err" || rc=$?
  printf 'rc=%s\n' "$rc"
)
pre_84() { [[ -d $PHP_BUILD_ROOT/8.4 ]] || mk_build 8.4; php_active_set 8.4; }
out=$(LAY_PRE=pre_84 lay "$L" 8.4) || true
E=$L/etc/8.4
check "layout 8.4: succeeds" has "$out" "rc=0"
check "php-fpm.conf: first line is the marker" first_line_has "$E/fpm/php-fpm.conf" "$PHP_BUILD_MARK"
check "php-fpm.conf: per-version pid" file_line "$E/fpm/php-fpm.conf" "pid = /run/php/php8.4-fpm.pid"
check "php-fpm.conf: includes this tree's pool.d" file_line "$E/fpm/php-fpm.conf" "include = $L/etc/8.4/fpm/pool.d/*.conf"
check "php-fpm.conf: process_control_timeout 10s" file_line "$E/fpm/php-fpm.conf" "process_control_timeout = 10s"
check "php-fpm.conf: rlimit_files" file_line "$E/fpm/php-fpm.conf" "rlimit_files = 524288"
check "fpm php.ini: first line is the marker" first_line_has "$E/fpm/php.ini" "$PHP_BUILD_MARK"
check "fpm php.ini: carries the version's php.ini-production" file_line "$E/fpm/php.ini" "memory_limit = 128M"
check "fpm php.ini: PHP's own session GC is kept" file_line "$E/fpm/php.ini" "session.gc_probability = 1"
check "fpm php.ini: the shared sessions directory" file_line "$E/fpm/php.ini" "session.save_path = \"/var/lib/php/sessions\""
check "fpm php.ini: no CLI memory_limit" file_lacks "$E/fpm/php.ini" "memory_limit = -1"
check "cli php.ini: memory_limit = -1 as Debian's CLI" file_line "$E/cli/php.ini" "memory_limit = -1"
check "8.4: 00-setup-opcache.ini loads the build's opcache.so (fpm)" \
  file_line "$E/fpm/conf.d/00-setup-opcache.ini" "zend_extension=$L/root/8.4/lib/opcache.so"
check "8.4: 00-setup-opcache.ini loads the build's opcache.so (cli)" \
  file_line "$E/cli/conf.d/00-setup-opcache.ini" "zend_extension=$L/root/8.4/lib/opcache.so"
check "www.conf: written from the master template" cmp -s "$ROOT/configs/php/www.conf" "$E/fpm/pool.d/www.conf"
check "conf.d holds only our files" test "$(find "$E/fpm/conf.d" "$E/cli/conf.d" -type f | wc -l | tr -d ' ')" = 2
check "the unit is written" first_line_has "$L/units/php8.4-fpm.service" "$PHP_BUILD_UNIT_MARK"
check "tmpfiles: setup-php.conf written" file_line "$L/tmpfiles/setup-php.conf" "d /var/lib/php/sessions 0700 www-data www-data -"
check "links: /usr/local/bin/php points at the active CLI" link_to "$L/lbin/php" "$L/root/8.4/bin/php"
check "golden copy of the managed files" test -f "$L/root/8.4/etc-golden/fpm/php-fpm.conf"
check "the ini template sync runs for the live tree" file_has "$L/stub.log" "sync_php_ini_template 8.4"
check "layout reloads systemd but starts nothing" bash -c 'grep -q "daemon-reload" "$1" && ! grep -qE "systemctl (start|restart|enable)" "$1"' _ "$L/stub.log"

# www.conf ours: rewritten from the template, the tuner's/operator's keys kept.
sed -i -e 's|^pm.max_children = .*|pm.max_children = 37|' -e 's|^listen = .*|listen = /run/php/custom.sock|' \
  -e 's|^listen.backlog = .*|listen.backlog = 100|' -e 's|^request_terminate_timeout = .*|request_terminate_timeout = 30s|' \
  "$E/fpm/pool.d/www.conf"
printf 'php_admin_value[open_basedir] = /var/www/site:/tmp\n' >> "$E/fpm/pool.d/www.conf"
out=$(LAY_PRE=pre_84 lay "$L" 8.4) || true
check "re-layout: succeeds" has "$out" "rc=0"
check "www.conf merge: the tuner's pm.max_children is kept" file_line "$E/fpm/pool.d/www.conf" "pm.max_children = 37"
check "www.conf merge: the operator's listen is kept" file_line "$E/fpm/pool.d/www.conf" "listen = /run/php/custom.sock"
check "www.conf merge: listen.* keys are the operator's" file_line "$E/fpm/pool.d/www.conf" "listen.backlog = 100"
check "www.conf merge: a template key comes from the template" file_line "$E/fpm/pool.d/www.conf" "request_terminate_timeout = 300s"
check "www.conf merge: a directive the template lacks is kept" file_line "$E/fpm/pool.d/www.conf" "php_admin_value[open_basedir] = /var/www/site:/tmp"
check "www.conf merge: kept directives are labelled" file_has "$E/fpm/pool.d/www.conf" "; Kept from the previous www.conf"
check "www.conf merge: still ours" first_line_has "$E/fpm/pool.d/www.conf" "$PHP_BUILD_MARK"

# A www.conf without the marker (an operator's) is adopted as it is.
L2=$TMP/lay-adopt
pre_adopt() {
  pre_84
  mkdir -p "$PHP_BUILD_ETC/8.4/fpm/pool.d"
  printf '[www]\nuser = www-data\ngroup = www-data\nlisten = 127.0.0.1:9000\npm = dynamic\n' > "$PHP_BUILD_ETC/8.4/fpm/pool.d/www.conf"
  cp "$PHP_BUILD_ETC/8.4/fpm/pool.d/www.conf" "$PHP_BUILD_ETC/www.conf.orig"
}
out=$(LAY_PRE=pre_adopt lay "$L2" 8.4) || true
check "adopt: succeeds" has "$out" "rc=0"
check "adopt: an operator www.conf is left untouched" cmp -s "$L2/etc/www.conf.orig" "$L2/etc/8.4/fpm/pool.d/www.conf"

# conf.d: operator .so lines commented under the marker, our opcache file
# kept.
L3=$TMP/lay-opini
pre_opini() {
  pre_84
  local e=$PHP_BUILD_ETC/8.4
  mkdir -p "$e/fpm/conf.d" "$e/cli/conf.d" "$L3/op-src"
  printf 'extension=redis.so\n  zend_extension = xdebug.so\nmemory_limit = 1G\n' > "$e/fpm/conf.d/30-operator.ini"
  printf 'extension=apcu.so\n' > "$L3/op-src/40-linked.ini"
  ln -s "$L3/op-src/40-linked.ini" "$e/fpm/conf.d/40-linked.ini"
}
out=$(LAY_PRE=pre_opini lay "$L3" 8.4) || true
E3=$L3/etc/8.4
check "operator ini: layout succeeds" has "$out" "rc=0"
check "operator ini: an operator extension= line is commented under the marker" \
  file_line "$E3/fpm/conf.d/30-operator.ini" "${PHP_BUILD_OFF_MARK}extension=redis.so"
check "operator ini: an operator zend_extension= line is commented under the marker" \
  file_line "$E3/fpm/conf.d/30-operator.ini" "${PHP_BUILD_OFF_MARK}  zend_extension = xdebug.so"
check "operator ini: the operator's settings stay" file_line "$E3/fpm/conf.d/30-operator.ini" "memory_limit = 1G"
check "operator ini: an operator symlink becomes a regular copy" test -f "$E3/fpm/conf.d/40-linked.ini" -a ! -L "$E3/fpm/conf.d/40-linked.ini"
check "operator ini: the copy is commented" file_line "$E3/fpm/conf.d/40-linked.ini" "${PHP_BUILD_OFF_MARK}extension=apcu.so"
check "operator ini: the operator's linked source is never written through" file_line "$L3/op-src/40-linked.ini" "extension=apcu.so"
check "operator ini: our opcache file keeps its extension line" file_line "$E3/fpm/conf.d/00-setup-opcache.ini" "zend_extension=$L3/root/8.4/lib/opcache.so"
out=$(LAY_PRE=pre_84 lay "$L3" 8.4) || true
check "operator ini: a second layout comments nothing twice" test "$(count_of "$E3/fpm/conf.d/30-operator.ini" "$PHP_BUILD_OFF_MARK")" = 2
check "operator ini: the marker never stacks" file_lacks "$E3/fpm/conf.d/30-operator.ini" "${PHP_BUILD_OFF_MARK}${PHP_BUILD_OFF_MARK}"

# 8.5: OPcache is compiled in; a leftover 00-setup-opcache.ini goes.
L4=$TMP/lay-85
pre_85() {
  mk_build 8.5
  php_active_set 8.5
  mkdir -p "$PHP_BUILD_ETC/8.5/fpm/conf.d" "$PHP_BUILD_ETC/8.5/cli/conf.d"
  printf 'zend_extension=/old/opcache.so\n' > "$PHP_BUILD_ETC/8.5/fpm/conf.d/00-setup-opcache.ini"
}
out=$(LAY_PRE=pre_85 lay "$L4" 8.5) || true
check "8.5: layout succeeds" has "$out" "rc=0"
check "8.5: no opcache.so is installed" test ! -e "$L4/root/8.5/lib/opcache.so"
check "8.5: a leftover 00-setup-opcache.ini is removed (fpm)" test ! -e "$L4/etc/8.5/fpm/conf.d/00-setup-opcache.ini"
check "8.5: none is written for the CLI" test ! -e "$L4/etc/8.5/cli/conf.d/00-setup-opcache.ini"

# Refusals: no build, a bad version.
out=$(lay "$TMP/lay-nobuild" 8.4) || true
check "no build refuses the layout" has "$out" "rc=1"
out=$(lay "$TMP/lay-badver" 8.4.1) || true
check "a bad version refuses the layout" has "$out" "rc=1"

# ---------------------------------------------------------------------------
# php_fpm_test arguments (stub binary records argv and PHP_INI_SCAN_DIR)
# ---------------------------------------------------------------------------
F=$TMP/fpmt
( sandbox "$F"; mk_build 8.4 )
fpmt() ( # -> output, rc=N; argv in $F/argv.log
  sandbox "$F"
  export FAKE_LOG=$F/argv.log PHP_INI_SCAN_DIR=/operator/cli/scan
  rm -f "$FAKE_LOG"
  local rc=0
  php_fpm_test 8.4 || rc=$?
  printf 'rc=%s\n' "$rc"
)
out=$(fpmt) || true
check "php_fpm_test: a clean tree passes" has "$out" "rc=0"
# 1.22.60: startup warnings go to the captured stderr, not php-error.log.
PROBE="-d error_log=/dev/stderr -d log_errors=1 -d display_startup_errors=1"
check "php_fpm_test: -t with -y php-fpm.conf and -c php.ini" \
  file_line "$F/argv.log" "$F/root/8.4/sbin/php-fpm|scan=$F/etc/8.4/fpm/conf.d|$PROBE -t -y $F/etc/8.4/fpm/php-fpm.conf -c $F/etc/8.4/fpm/php.ini"
check "php_fpm_test: the module list with FPM's php.ini" \
  file_line "$F/argv.log" "$F/root/8.4/sbin/php-fpm|scan=$F/etc/8.4/fpm/conf.d|$PROBE -c $F/etc/8.4/fpm/php.ini -m"
check "php_fpm_test: an exported CLI scan dir never reaches FPM" file_lacks "$F/argv.log" "/operator/cli/scan"
printf 'PHP Warning:  Module "redis" is already loaded in Unknown on line 0\n' > "$F/root/8.4/sbin/php-fpm.warn"
out=$(fpmt) || true
check "php_fpm_test: an 'already loaded' warning fails" has "$out" "rc=1"
rm -f "$F/root/8.4/sbin/php-fpm.warn"
printf 'core\ndate\nstandard\n' > "$F/root/8.4/sbin/php-fpm.mods.new"
cp "$F/root/8.4/sbin/php-fpm.mods" "$F/root/8.4/sbin/php-fpm.mods.keep"
mv -f "$F/root/8.4/sbin/php-fpm.mods.new" "$F/root/8.4/sbin/php-fpm.mods"
out=$(fpmt) || true
check "php_fpm_test: missing OPcache fails" has "$out" "rc=1"
check "php_fpm_test: and says so" has "$out" "OPcache is not loaded"
mv -f "$F/root/8.4/sbin/php-fpm.mods.keep" "$F/root/8.4/sbin/php-fpm.mods"
: > "$F/root/8.4/sbin/php-fpm.tfail"
out=$(fpmt) || true
check "php_fpm_test: a failing -t fails" has "$out" "rc=1"
rm -f "$F/root/8.4/sbin/php-fpm.tfail"
out=$( ( sandbox "$TMP/fpmt-none"; php_fpm_test 8.4 ) ) && st=0 || st=$?
check "php_fpm_test: no binary fails" test "$st" = 1
check "php_fpm_test: and names the missing binary" has "$out" "no compiled php-fpm for PHP 8.4"

# ---------------------------------------------------------------------------
# Unit text, wrapper, tmpfiles, sessions per pool user
# ---------------------------------------------------------------------------
U=$TMP/unit
unit_txt=$( sandbox "$U"; php_build_unit_text 8.4 ) || true
check "unit: Type=notify" has "$unit_txt" $'\nType=notify\n'
check "unit: ExecStart runs our php-fpm with the FPM tree" \
  has "$unit_txt" $'\n'"ExecStart=$U/root/8.4/sbin/php-fpm --nodaemonize --fpm-config $U/etc/8.4/fpm/php-fpm.conf -c $U/etc/8.4/fpm/php.ini"$'\n'
check "unit: FPM's conf.d through PHP_INI_SCAN_DIR" has "$unit_txt" $'\n'"Environment=PHP_INI_SCAN_DIR=$U/etc/8.4/fpm/conf.d"$'\n'
check "unit: the CPU gate and -t run before the start" has "$unit_txt" $'\n'"ExecStartPre=$U/root/php-build.sh pre 8.4"$'\n'
check "unit: graceful reload" has "$unit_txt" $'\nExecReload=/bin/kill -USR2 $MAINPID\n'
check "unit: the shared /run/php survives restarts" has "$unit_txt" $'\nRuntimeDirectory=php\nRuntimeDirectoryPreserve=yes\n'
check "unit: limits" has "$unit_txt" $'\nLimitNOFILE=524288\nLimitCORE=0\n'
check "unit: SIGQUIT and a 15 s stop timeout" has "$unit_txt" $'\nKillSignal=SIGQUIT\n'
check "unit: TimeoutStopSec=15" has "$unit_txt" $'\nTimeoutStopSec=15\n'
check "unit: UMask=0027" has "$unit_txt" $'\nUMask=0027\n'
check "unit: per-version PID file" has "$unit_txt" $'\nPIDFile=/run/php/php8.4-fpm.pid\n'
check "unit: enabled from multi-user.target" has "$unit_txt" $'\nWantedBy=multi-user.target'
check "unit: never runs a package binary" lacks "$unit_txt" "/usr/sbin/php-fpm"
mkdir -p "$U/units"
printf '%s\n' "$unit_txt" > "$U/units/php8.4-fpm.service"
out=$( export PHP_BUILD_ROOT=$U/root PHP_BUILD_UNIT_DIR=$U/units; tool_run 'if unit_is_ours 8.4; then echo ours; else echo foreign; fi' ) || true
check "the tool recognises the unit the lib writes as its own" test "$out" = ours
out=$( export PHP_BUILD_ROOT=$U/other PHP_BUILD_UNIT_DIR=$U/units; tool_run 'if unit_is_ours 8.4; then echo ours; else echo foreign; fi' ) || true
check "the tool does not claim a unit of another root" test "$out" = foreign
rb=$( sandbox "$U"; php_build_rebuild_unit_text ) || true
check "rebuild unit: runs the installed tool" has "$rb" $'\n'"ExecStart=$U/root/php-build.sh rebuild %i"$'\n'
check "rebuild unit: low priority and OOM-first" has "$rb" $'\nNice=10\nIOSchedulingClass=idle\nOOMScoreAdjust=900\n'
( sandbox "$U"; mk_build 8.4; mkdir -p "$PHP_BUILD_LINK_SBIN"; php_build_fpm_wrapper_text 8.4 > "$PHP_BUILD_LINK_SBIN/php-fpm8.4"; chmod 755 "$PHP_BUILD_LINK_SBIN/php-fpm8.4" )
wrap() ( export FAKE_LOG=$U/wrap.log PHP_INI_SCAN_DIR=/operator/scan; rm -f "$FAKE_LOG"; "$U/lsbin/php-fpm8.4" "$@" >/dev/null 2>&1; cat "$FAKE_LOG" )
out=$(wrap -t) || true
check "wrapper: adds the unit's -y and -c" test "$out" = "$U/root/8.4/sbin/php-fpm|scan=$U/etc/8.4/fpm/conf.d|-y $U/etc/8.4/fpm/php-fpm.conf -c $U/etc/8.4/fpm/php.ini -t"
out=$(wrap -n -m) || true
check "wrapper: an explicit -n is not overridden" test "$out" = "$U/root/8.4/sbin/php-fpm|scan=$U/etc/8.4/fpm/conf.d|-y $U/etc/8.4/fpm/php-fpm.conf -n -m"
tmpf=$( sandbox "$U"; php_build_tmpfiles_text ) || true
check "tmpfiles: /run/php root 0755 (RuntimeDirectory owner)" has "$tmpf" $'\nd /run/php 0755 root root -'
check "tmpfiles: /var/lib/php root 0755" has "$tmpf" $'\nd /var/lib/php 0755 root root -'
check "tmpfiles: sessions www-data 0700" has "$tmpf" $'\nd /var/lib/php/sessions 0700 www-data www-data -'
check "tmpfiles: first line is a comment" test "${tmpf:0:1}" = "#"

P=$TMP/pools
pre_pools() {
  local p=$PHP_BUILD_ETC/8.4/fpm/pool.d
  mk_build 8.4
  mkdir -p "$p"
  printf '[shop]\nuser = setuptestshop\ngroup = setuptestshop\nlisten = /run/php/shop.sock\nphp_admin_value[open_basedir] = "/var/www/shop:/tmp"\n' > "$p/shop.conf"
  printf '[api]\nuser = setuptestapi\nlisten = /run/php/api.sock\nphp_admin_value[session.save_path] = /srv/api-sessions\n' > "$p/api.conf"
  printf '[cache]\nuser = setuptestcache\nlisten = /run/php/cache.sock\nphp_value[session.save_handler] = redis\n' > "$p/cache.conf"
  printf '[www]\nuser = www-data\nlisten = /run/php/php-fpm.sock\n' > "$p/www.conf"
  printf '[tmpl]\nuser = $pool\nlisten = /run/php/tmpl.sock\n' > "$p/tmpl.conf"
}
pools() ( sandbox "$P"; stub_host; [[ -n ${POOLS_PRE:-} ]] && "$POOLS_PRE"; php_build_session_pools 8.4 )
POOLS_PRE=pre_pools pools 2>/dev/null || true
PD=$P/etc/8.4/fpm/pool.d
check "sessions: a pool of another user gets its own save_path" \
  file_line "$PD/shop.conf" "php_admin_value[session.save_path] = /var/lib/php/sessions-setuptestshop"
check "sessions: its open_basedir gets the directory" \
  file_line "$PD/shop.conf" "php_admin_value[open_basedir] = \"/var/www/shop:/tmp:/var/lib/php/sessions-setuptestshop\""
check "sessions: tmpfiles creates it 0700 for that user" \
  file_line "$P/tmpfiles/setup-php-pools.conf" "d /var/lib/php/sessions-setuptestshop 0700 setuptestshop setuptestshop -"
check "sessions: a pool with its own save_path is untouched" file_lacks "$PD/api.conf" "sessions-setuptestapi"
check "sessions: a pool on another save_handler is untouched" file_lacks "$PD/cache.conf" "sessions-setuptestcache"
check "sessions: the www-data pool keeps the shared directory" file_lacks "$PD/www.conf" "session.save_path"
check "sessions: a templated user (\$pool) is skipped" file_lacks "$PD/tmpl.conf" "session.save_path"
check "sessions: only that one pool is in tmpfiles" test "$(grep -c '^d ' "$P/tmpfiles/setup-php-pools.conf")" = 1
pools 2>/dev/null || true
check "sessions: a second run adds no second save_path" test "$(count_of "$PD/shop.conf" "session.save_path")" = 1
check "sessions: a second run appends the directory once" test "$(count_of "$PD/shop.conf" "sessions-setuptestshop\"")" = 1
rm -f "$PD/shop.conf"
pools 2>/dev/null || true
check "sessions: tmpfiles drops the directory of a removed pool" test ! -e "$P/tmpfiles/setup-php-pools.conf"

# ---------------------------------------------------------------------------
# Links
# ---------------------------------------------------------------------------
links() ( # SANDBOX VER, after LINK_PRE
  sandbox "$1"
  stub_host
  [[ -n ${LINK_PRE:-} ]] && "$LINK_PRE"
  local rc=0
  php_build_links "$2" 2>/dev/null || rc=$?
  printf 'rc=%s\n' "$rc"
)
lk_base() { [[ -d $PHP_BUILD_ROOT/8.4 ]] || mk_build 8.4; php_active_set 8.4; }
lk_owned() { lk_base; STUB_DPKG_OWNED="$PHP_BUILD_USR_BIN/php $PHP_BUILD_USR_BIN/php8.4"; }
K=$TMP/lk-owned
out=$(LINK_PRE=lk_owned links "$K" 8.4) || true
check "links: succeed while dpkg owns /usr/bin/php" has "$out" "rc=0"
check "links: /usr/local/bin/php8.4" link_to "$K/lbin/php8.4" "$K/root/8.4/bin/php"
check "links: /usr/local/bin/php (active)" link_to "$K/lbin/php" "$K/root/8.4/bin/php"
check "links: /usr/local/sbin/php-fpm8.4 is our wrapper" first_line_has "$K/lsbin/php-fpm8.4" "#!/bin/sh"
check "links: the wrapper carries the marker" file_has "$K/lsbin/php-fpm8.4" "$PHP_BUILD_UNIT_MARK"
check "links: /usr/bin/php is left to dpkg" test ! -e "$K/usrbin/php" -a ! -L "$K/usrbin/php"
check "links: /usr/bin/php8.4 is left to dpkg" test ! -e "$K/usrbin/php8.4" -a ! -L "$K/usrbin/php8.4"
K=$TMP/lk-free
out=$(LINK_PRE=lk_base links "$K" 8.4) || true
check "links: /usr/bin/php once dpkg no longer owns it" link_to "$K/usrbin/php" "$K/root/8.4/bin/php"
check "links: /usr/bin/php8.4 once dpkg no longer owns it" link_to "$K/usrbin/php8.4" "$K/root/8.4/bin/php"
K=$TMP/lk-file
lk_file() { lk_base; mkdir -p "$PHP_BUILD_USR_BIN"; printf '#!/bin/sh\necho operator\n' > "$PHP_BUILD_USR_BIN/php"; }
out=$(LINK_PRE=lk_file links "$K" 8.4) || true
check "links: a regular /usr/bin/php is never replaced" bash -c '[[ -f $1 && ! -L $1 ]] && grep -q operator "$1"' _ "$K/usrbin/php"
K=$TMP/lk-inactive
lk_two() { lk_base; mk_build 8.3; }
out=$(LINK_PRE=lk_two links "$K" 8.4) || true
out=$(LINK_PRE=lk_two links "$K" 8.3) || true
check "links: an inactive version gets its own php8.3" link_to "$K/lbin/php8.3" "$K/root/8.3/bin/php"
check "links: an inactive version never takes /usr/local/bin/php" link_to "$K/lbin/php" "$K/root/8.4/bin/php"
check "links: an inactive version never takes /usr/bin/php" link_to "$K/usrbin/php" "$K/root/8.4/bin/php"
K=$TMP/lk-alt-pkg
lk_alt_pkg() {
  lk_base
  mkdir -p "${PHP_BUILD_ALT_LINK%/*}"
  ln -s /usr/bin/php8.3 "$PHP_BUILD_ALT_LINK"
  printf '/usr/bin/php8.3\n' > "$ALT_LIST"
}
out=$(LINK_PRE=lk_alt_pkg links "$K" 8.4) || true
check "alternatives: a package's group is never touched" not file_has "$K/stub.log" "update-alternatives"
check "alternatives: no plain /usr/bin/php while the group exists" test ! -e "$K/usrbin/php" -a ! -L "$K/usrbin/php"

unl() ( # PATH -> gone|kept
  sandbox "$TMP/unl"
  _pb_unlink_ours "$1"
  if [[ -e $1 || -L $1 ]]; then printf kept; else printf gone; fi
)
mkdir -p "$TMP/unl/x"
ln -sfn "$TMP/unl/root/8.4/bin/php" "$TMP/unl/x/ours"
ln -sfn /opt/operator/php "$TMP/unl/x/theirs"
printf '#!/bin/sh\n%s\n' "$PHP_BUILD_UNIT_MARK" > "$TMP/unl/x/wrapper"
printf '#!/bin/sh\necho operator\n' > "$TMP/unl/x/script"
check "unlink: a link into our root goes" test "$(unl "$TMP/unl/x/ours")" = gone
check "unlink: an operator's link stays" test "$(unl "$TMP/unl/x/theirs")" = kept
check "unlink: our wrapper file goes" test "$(unl "$TMP/unl/x/wrapper")" = gone
check "unlink: an operator's file stays" test "$(unl "$TMP/unl/x/script")" = kept

PG=$TMP/purge
purge() ( sandbox "$PG"; stub_host; [[ -n ${PURGE_PRE:-} ]] && "$PURGE_PRE"; php_build_purge "$@" 2>/dev/null )
pg_pre() { mk_build 8.3; mk_build 8.4; php_active_set 8.4; php_build_links 8.3; php_build_links 8.4; }
PURGE_PRE=pg_pre purge 8.3 || true
check "purge ver=8.3: its link goes" test ! -L "$PG/lbin/php8.3"
check "purge ver=8.3: its build goes" test ! -d "$PG/root/8.3"
check "purge ver=8.3: the active version keeps /usr/local/bin/php" link_to "$PG/lbin/php" "$PG/root/8.4/bin/php"
check "purge ver=8.3: the shared units stay (a build remains)" file_lacks "$PG/stub.log" "shared_units_if_last"
purge 8.4 || true
check "purge of the last version: /usr/local/bin/php goes" test ! -L "$PG/lbin/php"
check "purge of the last version: the active marker goes" test ! -e "$PG/etc/setup-active"
check "purge of the last version: LLVM release is asked" file_has "$PG/stub.log" "llvm_release php"
check "purge of the last version: last-consumer rule for the shared units" file_has "$PG/stub.log" "shared_units_if_last php"

# ---------------------------------------------------------------------------
# Versions and the active version
# ---------------------------------------------------------------------------
V=$TMP/vers
vers() ( sandbox "$V"; [[ -n ${VERS_PRE:-} ]] && "$VERS_PRE"; printf '%s|%s' "$(php_build_installed_versions | paste -sd' ' -)" "$(php_active_version)" )
v_pre() {
  mk_build 8.10; mk_build 8.4; mk_build 8.9
  mkdir -p "$PHP_BUILD_ROOT/8.7/sbin"
}
out=$(VERS_PRE=v_pre vers) || true
check "installed versions: version-sorted, incomplete builds left out" test "${out%|*}" = "8.4 8.9 8.10"
check "active version: none chosen among several without a marker" test "${out#*|}" = ""
lone() ( sandbox "$TMP/lone"; mk_build 8.4; php_active_version )
check "active version: the only build when there is no marker" test "$(lone)" = 8.4
stale_marker() ( sandbox "$TMP/stale"; mk_build 8.4; mk_build 8.5; printf '8.3\n' > "$PHP_ACTIVE_FILE"; php_active_version )
check "active version: a marker without a build does not count" test -z "$(stale_marker)"

# Every PHP link uses lld (libtool drops -fuse-ld=lld on some links): the
# driver adds it to linking calls only, and passes compile-only calls as is.
mkdir -p "$TMP/lld-case"
printf '#!/bin/sh\necho "$*"\n' > "$TMP/lld-case/fake-cc"; chmod 755 "$TMP/lld-case/fake-cc"
# shellcheck disable=SC2016  # expanded by tool_run's bash
lld_out=$(D=$TMP/lld-case tool_run 'lld_driver "$D/drv" "$D/fake-cc" "$D/fake-cc"
  printf "%s|%s|%s|%s" "$("$D/drv/clang" -shared -o x.so a.o)" "$("$D/drv/clang++" -o php a.o)" \
    "$("$D/drv/clang" -O2 -c a.c -o a.o)" "$("$D/drv/clang" -E conftest.c)"')
check "lld driver: links get -fuse-ld=lld, compiles do not" \
  test "$lld_out" = "-fuse-ld=lld -shared -o x.so a.o|-fuse-ld=lld -o php a.o|-O2 -c a.c -o a.o|-E conftest.c"
ossl_case() { FAKE_TAGS="openssl-3.5.4 openssl-3.6.1 openssl-4.1.0 openssl-4.2.0-alpha1" tool_run "latest_of openssl $1"; }
check "OpenSSL: PHP 8.1 gets the newest 3.x, 8.2 and newer the newest release" \
  test "$(ossl_case 8.1)|$(ossl_case 8.2)|$(ossl_case 8.5)" = "3.6.1|4.1.0|4.1.0"
check "the PHP configure uses the lld drivers" \
  file_has "$ROOT/tools/php-build.sh" 'CC="$work/lld-cc/clang" CXX="$work/lld-cc/clang++"'

# PHP 8.6 PECL compatibility (1.22.3): the zval_dtor alias and igbinary's
# zend_string callback name, for 8.6 and later only.
p86_case() { # VER [hash-has-bin2hex] -> "aliases igb-macro igb-uses" counts after two runs
  local d; d=$(mktemp -d "$TMP/p86.XXXXXX")
  mkdir -p "$d/Zend" "$d/ext/igbinary/src/php7" "$d/ext/hash"
  printf '#ifndef ZEND_PORTABILITY_H\n#define ZEND_PORTABILITY_H\n#endif\n' > "$d/Zend/zend_portability.h"
  if [[ -n ${2:-} ]]; then printf 'static inline void php_hash_bin2hex(char *o, const unsigned char *i, size_t n) {}\n' > "$d/ext/hash/php_hash.h"; else : > "$d/ext/hash/php_hash.h"; fi
  printf '#include "php.h"\n#include "igbinary.h"\nuser_func_name = PG(unserialize_callback_func);\nzend_error(E_WARNING, "%%s", PG(unserialize_callback_func));\n' \
    > "$d/ext/igbinary/src/php7/igbinary.c"
  tool_run "php86_pecl_compat '$1' '$d'; php86_pecl_compat '$1' '$d'" >/dev/null
  printf '%s %s %s' "$(grep -cE 'define (zval_dtor|XtOffsetOf|php_hash_bin2hex)\(' "$d/Zend/zend_portability.h")" \
    "$(grep -c '^#define IGB_UCF()' "$d/ext/igbinary/src/php7/igbinary.c")" \
    "$(grep -c 'IGB_UCF();\|"%s", IGB_UCF())' "$d/ext/igbinary/src/php7/igbinary.c")"
}
check "PHP 8.6 compat: the zval_dtor alias and the igbinary callback macro are added once" test "$(p86_case 8.6)" = "3 1 2"
check "PHP 8.6 compat: an alias the tree still defines is not added" test "$(p86_case 8.6 hash)" = "2 1 2"
check "PHP 8.6 compat: INI_STR and WRONG_PARAM_COUNT get their 8.5 definitions"   bash -c 'd=$(mktemp -d "$1/p86i.XXXXXX"); mkdir -p "$d/Zend"; : > "$d/Zend/zend_portability.h"
    PHP_BUILD_SOURCE_ONLY=1 bash -c "source \"\$1\"; source \"\$2\"; php86_pecl_compat 8.6 \"\$3\"" _ "$2" "$1/tool-stubs.sh" "$d" >/dev/null 2>&1
    grep -qxF "# define INI_STR(name) zend_ini_string_literal(name)" "$d/Zend/zend_portability.h" && grep -qxF "# define WRONG_PARAM_COUNT ZEND_WRONG_PARAM_COUNT()" "$d/Zend/zend_portability.h"' _ "$TMP" "$ROOT/tools/php-build.sh"
check "PHP 8.6 compat: nothing changes below 8.6" test "$(p86_case 8.5)" = "0 0 0"
check "PHP 8.6 compat: the macro follows the igbinary.h include" \
  bash -c 'd=$(mktemp -d "$1/p86o.XXXXXX"); mkdir -p "$d/Zend" "$d/ext/igbinary/src/php7"; : > "$d/Zend/zend_portability.h"
    printf "#include \"igbinary.h\"\nx = PG(unserialize_callback_func);\n" > "$d/ext/igbinary/src/php7/igbinary.c"
    PHP_BUILD_SOURCE_ONLY=1 bash -c "source \"\$1\"; source \"\$2\"; php86_pecl_compat 8.6 \"\$3\"" _ "$2" "$1/tool-stubs.sh" "$d" >/dev/null 2>&1
    sed -n 2p "$d/ext/igbinary/src/php7/igbinary.c" | grep -q "PHP 8.6 keeps the callback name"' _ "$TMP" "$ROOT/tools/php-build.sh"
# ---------------------------------------------------------------------------
# 1.22.5: last_known reads the series being resolved (A3)
# ---------------------------------------------------------------------------
lk() ( # SETUP-CODE then CODE, in a fresh ROOT; prints CODE's stdout only
  export LK=$TMP/lk-$RANDOM
  mkdir -p "$LK/cache"
  tool_run "ROOT=\$LK/root; SRC_CACHE=\$LK/cache; ACTIVE_FILE=\$LK/active; CONF=\$LK/none.conf
    $1
    { $2; } > \$LK/out 2>/dev/null; cat \$LK/out" | tail -n 1
)
LK_SETUP='mk() { local v=$1; shift; mkdir -p "$ROOT/$v/sbin"; : > "$ROOT/$v/sbin/php-fpm"; chmod 755 "$ROOT/$v/sbin/php-fpm"; printf "%s\n" "$@" > "$ROOT/$v/build.info"; }'
S1="$LK_SETUP; mk 8.5 php=8.5.3 openssl=4.0.1 pcre2=10.46; echo 8.5 > \$ACTIVE_FILE"
check "last_known: --upgrade-php=8.1 offline never gets 8.5's OpenSSL 4 (scenario 1)" \
  test "$(lk "$S1" 'printf "[%s]" "$(last_known openssl 8.1)"')" = "[]"
check "last_known: resolve of openssl for 8.1 then fails (no lookup, no 3.x record)" \
  test "$(lk "$S1" 'rc=0; resolve openssl 8.1 >/dev/null 2>&1 || rc=$?; echo "rc=$rc"')" = "rc=1"
check "last_known: a new series takes non-series libraries from the active one" \
  test "$(lk "$S1" 'last_known pcre2 8.1')" = 10.46
check "last_known: never another series' php version" \
  test "$(lk "$S1" 'printf "[%s]" "$(last_known php 8.4)"')" = "[]"
check "last_known: openssl from a series on the same side of 8.2" \
  test "$(lk "$S1" 'last_known openssl 8.4')" = 4.0.1
S2="$LK_SETUP; mk 8.1 php=8.1.33 openssl=3.5.4 pcre2=10.44 zlib-ng=2.2.4; mk 8.5 php=8.5.3 openssl=4.0.1 pcre2=10.46 zlib-ng=2.2.5; echo 8.5 > \$ACTIVE_FILE"
check "last_known: 8.5 with an 8.1 rollback build reads 8.5's own pcre2 (scenario 2)" \
  test "$(lk "$S2" 'last_known pcre2 8.5')" = 10.46
check "last_known: ... and 8.5's own openssl" test "$(lk "$S2" 'last_known openssl 8.5')" = 4.0.1
check "last_known: the 8.1 rollback build keeps its own OpenSSL 3" test "$(lk "$S2" 'last_known openssl 8.1')" = 3.5.4
check "resolve offline: 8.5's check compares against 8.5's record (no false stale)" \
  test "$(lk "$S2" 'resolve zlib-ng 8.5')" = 2.2.5
S3="$LK_SETUP; mk 8.1 openssl=3.5.4; mk 8.3 openssl=3.6.0; echo 8.3 > \$ACTIVE_FILE"
check "last_known: a new 8.2 takes OpenSSL from 8.3 (same side of 8.2), never 8.1's" \
  test "$(lk "$S3" 'printf "[%s]" "$(last_known openssl 8.2)"')" = "[3.6.0]"
check "last_known: without a series argument the build-common scan is kept" \
  test "$(lk "$S2" 'last_known pcre2')" = 10.44

# ---------------------------------------------------------------------------
# 1.22.5: mimalloc is the only allocator (C28b; glibc and jemalloc removed,
# see t-build-alloc.sh).
# The build options gd-avif (C26)
# and redis-zstd (C27) were removed before release.
# ---------------------------------------------------------------------------
out=$(tool_run 'ext_flags 8.5 "gd redis igbinary zip" /deps | tr "\n" " "')
check "ext_flags: redis gets igbinary and no zstd" bash -c '[[ $1 == *"--enable-redis --enable-redis-igbinary "* && $1 != *zstd* ]]' _ "$out"
check "ext_flags: the extensions after redis still get their flags" bash -c '[[ $1 == *"--with-zip"* ]]' _ "$out"
out=$(tool_run 'ext_flags 8.5 "gd zip" /deps | tr "\n" " "')
check "ext_flags: the default gd line is unchanged" bash -c '[[ $1 == *"--enable-gd --with-jpeg --with-webp --with-zip"* ]]' _ "$out"
out=$(tool_run 'libs_for "ctype gd redis igbinary" | tr "\n" " "')
check "libs_for: no zstd library" bash -c '[[ $1 != *zstd* ]]' _ "$out"
check "verify: the allocator check is in verify_candidates" \
  bash -c 'b=$(sed -n "/^verify_candidates() {/,/^}/p" "$1"); grep -qF "malloc_linked \"\$MALLOC_IMPL\"" <<<"$b"' _ "$ROOT/tools/php-build.sh"
check "the removed build options are gone from the build tool (no AVIF, libaom, zstd or BOLT skip list)" \
  bash -c '! grep -iE "avif|libaom|aom-releases|skip-funcs|zstd" "$1" "$2" "$3" | grep -v -- "--without-zstd\|ENABLE_ZSTD=OFF"' _ "$ROOT/tools/php-build.sh" "$ROOT/tools/build-common.sh" "$ROOT/php-build.conf"
out=$(PHP_BUILD_MALLOC=glibc tool_run 'libs_for "ctype" | tr "\n" " "')
check "libs_for: mimalloc is always built, even with a leftover PHP_BUILD_MALLOC=glibc (not read)" bash -c '[[ $1 == *" mimalloc "* && $1 != *WARNING* ]]' _ "$out"
check "the allocator is always mimalloc" test "$(tool_run 'printf %s "$MALLOC_IMPL"')" = mimalloc
chkm() ( # MALLOC_IMPL recorded-malloc -> cmd_check output
  export CHK_ROOT=$TMP/chkm-$RANDOM CHK_M=$1 CHK_R=$2
  mkdir -p "$CHK_ROOT/8.4/sbin"
  printf 'ctype\n' > "$CHK_ROOT/8.4/exts.want"
  tool_run 'ROOT=$CHK_ROOT; MALLOC_IMPL=$CHK_M
    printf "recipe=%s\ncpu=%s\nexts=ctype\n%s" "$BUILD_RECIPE" "$(cpu_fingerprint)" "${CHK_R:+malloc=$CHK_R
}" > "$ROOT/8.4/build.info"
    rc=0; cmd_check 8.4 || rc=$?; echo "rc=$rc"'
)
check "check: a build that records no malloc= is stale on mimalloc" has "$(chkm mimalloc "")" "malloc none -> mimalloc"
check "check: a glibc build (option removed in 1.22.5) is stale on mimalloc" has "$(chkm mimalloc glibc)" "malloc glibc -> mimalloc"
check "check: a mimalloc build is current" has "$(chkm mimalloc mimalloc)" "rc=0"
check "check: a jemalloc build (option removed in 1.22.5) is stale on mimalloc" has "$(chkm mimalloc jemalloc)" "malloc jemalloc -> mimalloc"
# 1.22.76: the library recipe is recorded and compared.
chkl() ( # recorded lib_recipe ("" = a build from before the record)
  export CHK_ROOT=$TMP/chkl-$RANDOM CHK_L=$1
  mkdir -p "$CHK_ROOT/8.4/sbin"
  printf 'ctype\n' > "$CHK_ROOT/8.4/exts.want"
  tool_run 'ROOT=$CHK_ROOT
    [[ $CHK_L == current ]] && CHK_L=$LIB_RECIPE
    printf "recipe=%s\ncpu=%s\nexts=ctype\nmalloc=mimalloc\n%s" "$BUILD_RECIPE" "$(cpu_fingerprint)" "${CHK_L:+lib_recipe=$CHK_L
}" > "$ROOT/8.4/build.info"
    rc=0; cmd_check 8.4 || rc=$?; echo "rc=$rc"'
)
check "check: libraries of another recipe are stale" has "$(chkl 1)" "library recipe 1 -> "
check "check: libraries of this recipe are current" has "$(chkl current)" "rc=0"
check "check: a build from before the record is not rebuilt for it" has "$(chkl "")" "rc=0"
check "build: build.info records the library recipe" \
  bash -c 'sed -n "/^cmd_build()/,/^}/p" "$1" | grep -qF "lib_recipe=%s"' _ "$ROOT/tools/php-build.sh"
check "build: mimalloc goes into the program links only (EXTRA_LDFLAGS_PROGRAM, never opcache.so)" \
  bash -c 'grep -q "EXTRA_LDFLAGS_PROGRAM" "$1" && ! grep -q "LDFLAGS=.*mimalloc" "$1"' _ "$ROOT/tools/php-build.sh"

# lib/php-build.sh: the removed build options are refused on the command line
check "ext option: gd-avif is refused by --php ext= (removed)" not php_build_ext_buildable gd-avif
check "ext option: redis-zstd is refused by --php ext= (removed)" not php_build_ext_buildable redis-zstd
out=$( (PHP_EXT_EXTRA=""; rc=0; php_build_ext_option redis-zstd || rc=$?; echo "rc=$rc") 2>&1 )
check "--php ext=redis-zstd is refused before anything changes" bash -c '[[ $1 == *"--php ext=redis-zstd is not buildable from source"* && $1 == *rc=1* ]]' _ "$out"
check "ext option: names with a dash are refused" not php_build_ext_buildable gd-webp
check "rebuild: the active version is checked again under the build lock (1.22.50)" \
  bash -c 'r=$(sed -n "/^cmd_rebuild()/,/^}/p" "$1"); l=$(sed -n "/^rebuild_locked()/,/^}/p" "$1"); [[ $r == *"build_lock_run bash \"\$SELF\" rebuild-locked \"\$ver\""* && $r == *"(( brc == 75 )) && return 0"* && $l == *"active=\$(active_version)"*"return 75"*"cmd_build_activate \"\$1\""* ]]' _ "$ROOT/tools/php-build.sh"
# 1.22.106: the locked part of `rebuild` is a process of its own, so errexit
# holds: a build step that fails without its own `|| die` stops it before
# the activation.  The wrapper is the tool with fake steps; SELF is the
# wrapper, so a re-executed command gets the same fakes.
RL=$TMP/rebuild-locked; mkdir -p "$RL"
cat > "$RL/tool.sh" <<EOF
export PHP_BUILD_SOURCE_ONLY=1
source "$ROOT/tools/php-build.sh"
SELF=$RL/tool.sh
logger() { :; }; need_root() { :; }; sleep() { :; }
active_version() { if [[ \${SETUP_BUILD_LOCK_HELD:-0} == 1 ]]; then echo "\${RL_ACTIVE:-8.4}"; else echo 8.4; fi; }
cmd_build() { echo build; [[ \${RL_FAIL:-} != step ]] || false; [[ \${RL_FAIL:-} != die ]] || die "no space"; echo built; }
cmd_activate() { echo activate; }; start_if_due() { echo start; }
cmd_pgo() { echo pgo; }; cmd_bolt() { echo bolt; }
main "\$@"
EOF
rl() { # [VAR=value...]: rebuild 8.4 -> the steps on one line, rc=N
  local o rc=0
  o=$(env -u SETUP_BUILD_LOCK_HELD SETUP_BUILD_LOCK="$RL/lock" PHP_BUILD_ROOT="$RL/root" "$@" bash "$RL/tool.sh" rebuild 8.4 2>&1) || rc=$?
  printf '%s rc=%s' "$(tr '\n' ' ' <<<"$o")" "$rc"
}
check "rebuild: build, activate, start, PGO, BOLT" test "$(rl)" = "build built activate start pgo bolt  rc=0"
check "rebuild: an unchecked failing build step stops it before the activation" test "$(rl RL_FAIL=step)" = "build  rc=1"
check "rebuild: a step that dies keeps its message and status" test "$(rl RL_FAIL=die)" = "build ERROR: no space  rc=1"
check "rebuild: a version switched away during the lock wait is skipped (status 0, no PGO or BOLT)" \
  bash -c '[[ $1 == *"no longer the active version (PHP 8.5)"*"rc=0" && $1 != *built* && $1 != *pgo* ]]' _ "$(rl RL_ACTIVE=8.5)"
check "rebuild-locked refuses to run without the build lock" \
  bash -c '[[ $1 == *"internal: run rebuild"* ]]' _ "$(env -u SETUP_BUILD_LOCK_HELD bash "$RL/tool.sh" rebuild-locked 8.4 2>&1)"

# 1.22.106: the CPU chain's second attempt leaves a PHP build alone that
# already matches this CPU, and only that.
rcpu() ( # RECORDED-CPU [CODE before the call] -> the steps, rc=N
  export RC_ROOT=$TMP/rcpu-$RANDOM RC_CPU=$1
  mkdir -p "$RC_ROOT/8.4/sbin"
  printf '#!/bin/sh\n' > "$RC_ROOT/8.4/sbin/php-fpm"; chmod 755 "$RC_ROOT/8.4/sbin/php-fpm"
  tool_run 'ROOT=$RC_ROOT; cpu_fingerprint() { echo here; }; cpu_fingerprint_superset() { return 1; }
    printf "exts=ctype\ncpu=%s\n" "$RC_CPU" > "$ROOT/8.4/build.info"
    cmd_build() { echo "build $*"; }; cmd_activate() { echo "activate $*"; }
    '"${2:-}"'
    cmd_rebuild_cpu 8.4; echo "rc=$?"' | tr '\n' ' '
)
check "rebuild-cpu: a build for this CPU is not built again" test "$(rcpu here)" = "PHP 8.4: the build already matches this CPU rc=0 "
check "rebuild-cpu: a build for another CPU is rebuilt" test "$(rcpu other)" = "build 8.4 1 activate 8.4 rc=0 "
check "rebuild-cpu: a build that records no CPU is rebuilt" test "$(rcpu "")" = "build 8.4 1 activate 8.4 rc=0 "
check "rebuild-cpu: a matching record without php-fpm is rebuilt" \
  test "$(rcpu here 'rm "$ROOT/8.4/sbin/php-fpm"')" = "build 8.4 1 activate 8.4 rc=0 "
check "rebuild-cpu: a cut-off rollback (build.info.prev) is rebuilt" \
  test "$(rcpu here ': > "$ROOT/8.4/build.info.prev"')" = "build 8.4 1 activate 8.4 rc=0 "
# The retune's BOLT retry (1.22.4) skips hosts without branch records
# (1.22.5: bolt=nolbr / noperf until the next build).
check "retune: a current build that is due a BOLT pass gets one (bolt_retry_due)" \
  bash -c 'r=$(sed -n "/^cmd_retune()/,/^}/p" "$1"); t=$(sed -n "/^retune_ver()/,/^}/p" "$1"); [[ $r == *"retune_ver \"\$ver\""* && $t == *"elif bolt_retry_due \"\$(info_get \"\$ver\" bolt)\" && unit_runs_build \"\$ver\"; then"* && $t == *"bash \"\$SELF\" bolt \"\$ver\" 60"* ]]' _ "$ROOT/tools/php-build.sh"

# ---------------------------------------------------------------------------
# 1.22.6 live host (QEMU generic CPU, PHP 8.3): RTLD_DEEPBIND made
# opcache.so free mimalloc memory through glibc; no AVX2 made mbstring an
# ifunc that crashes LLVM 23's ThinLTO link.
# ---------------------------------------------------------------------------
db=$TMP/deepbind; mkdir -p "$db/Zend"
cat > "$db/Zend/zend_portability.h" <<'EOF'
# if defined(RTLD_GROUP) && defined(RTLD_WORLD) && defined(RTLD_PARENT)
#  define DL_LOAD(libname)			dlopen(libname, PHP_RTLD_MODE | RTLD_GLOBAL | RTLD_GROUP | RTLD_WORLD | RTLD_PARENT)
# elif defined(RTLD_DEEPBIND) && !defined(__SANITIZE_ADDRESS__) && !__has_feature(memory_sanitizer)
#  define DL_LOAD(libname)			dlopen(libname, PHP_RTLD_MODE | RTLD_GLOBAL | RTLD_DEEPBIND)
# else
EOF
out=$(tool_run "php_no_deepbind '$db'; php_no_deepbind '$db'; echo rc=\$?")
check "php_no_deepbind: modules dlopen without RTLD_DEEPBIND (they share the binary's mimalloc)" \
  bash -c '[[ $1 == *"rc=0"* ]] && ! grep -q "| RTLD_DEEPBIND" "$2" && grep -qF "dlopen(libname, PHP_RTLD_MODE | RTLD_GLOBAL)" "$2" && grep -qF "# elif defined(RTLD_DEEPBIND)" "$2"' _ "$out" "$db/Zend/zend_portability.h"
check "php cmd_build: php_no_deepbind runs on the source before configure" \
  bash -c 'b=$(sed -n "/^cmd_build() {/,/^}/p" "$1"); (( $(grep -n "php_no_deepbind \"\$src\"" <<<"$b" | cut -d: -f1) < $(grep -n "./configure" <<<"$b" | head -1 | cut -d: -f1) ))' _ "$ROOT/tools/php-build.sh"
check "php cmd_build: a CPU without AVX2 answers configure's ifunc probe no (x86 only)" \
  bash -c 'b=$(sed -n "/^cmd_build() {/,/^}/p" "$1"); grep -qF "! cpu_has_flag avx2; then" <<<"$b" && grep -qF "cfg_env=(ax_cv_have_func_attribute_ifunc=no)" <<<"$b" && grep -qF "env \"\${cfg_env[@]}\" ./configure" <<<"$b"' _ "$ROOT/tools/php-build.sh"
printf 'flags\t\t: fpu sse sse2 sse4_2 avx avx2\n' > "$TMP/cpu-avx2"; printf 'flags\t\t: fpu sse sse2\n' > "$TMP/cpu-noavx2"
check "cpu_has_flag: avx2 present / absent / unreadable" \
  bash -c 'SETUP_CPUINFO=$2 bash -c ". \"\$1\"; cpu_has_flag avx2" _ "$1" && ! SETUP_CPUINFO=$3 bash -c ". \"\$1\"; cpu_has_flag avx2" _ "$1" && ! SETUP_CPUINFO=/nonexistent bash -c ". \"\$1\"; cpu_has_flag avx2" _ "$1"' _ "$ROOT/tools/build-common.sh" "$TMP/cpu-avx2" "$TMP/cpu-noavx2"

# ---------------------------------------------------------------------------
# 1.22.11: imagick, opt-in only (ImageMagick 7 compiled from source).
# ---------------------------------------------------------------------------
out=$(tool_run 'libs_for "ctype gd imagick redis" | tr "\n" " "')
check "imagick: ImageMagick follows its image libraries, each library once" \
  bash -c 'l=" $1"; [[ $l == *" libjpeg-turbo libpng libwebp imagemagick "* ]] && (( $(grep -o " libpng " <<<"$l" | wc -l) == 1 ))' _ "$out"
out=$(tool_run 'libs_for "ctype imagick" | tr "\n" " "')
check "imagick: a set without gd still builds the image libraries before ImageMagick" \
  bash -c '[[ " $1" == *" libjpeg-turbo libpng libwebp imagemagick "* ]]' _ "$out"
a=$(tool_run 'libs_for "ctype curl gd zip redis igbinary" | tr "\n" " "')
check "imagick: a set without it has no ImageMagick and the same order as before (cache key unchanged)" \
  test "$a" = "zlib-ng openssl pcre2 libxml2 curl libjpeg-turbo libpng libwebp libzip mimalloc "
c1=$(tool_run 'components_for "ctype imagick" | tr "\n" " "'); c2=$(tool_run 'components_for "ctype gd" | tr "\n" " "')
check "imagick: the PECL extension and ImageMagick are components only when asked for" \
  bash -c '[[ " $1" == *" imagick "* && " $1" == *" imagemagick "* && " $2" != *" imagick "* && " $2" != *" imagemagick "* ]]' _ "$c1" "$c2"
check "imagick: configure gets --with-imagick on the library prefix" \
  test "$(tool_run 'ext_flags 8.5 "imagick" /deps')" = "--with-imagick=/deps"
out=$(FAKE_JSON='<a href="https://github.com/ImageMagick/ImageMagick/releases/download/7.1.2-36/ImageMagick-7.1.2-36-portable-Q16-x64.7z">x</a> ImageMagick-7.1.2-9 ImageMagick-6.9.13-30' tool_run 'latest_of imagemagick')
check "imagick: the ImageMagick version comes from imagemagick.org's download page (newest 7.x)" test "$out" = "7.1.2-36"
out=$(FAKE_JSON="" FAKE_TAGS="7.1.2-9 7.1.2-35 6.9.13-30 7.1.2-36-beta" tool_run 'latest_of imagemagick')
check "imagick: without the page, the newest 7.x release tag (no beta, no 6.x)" test "$out" = "7.1.2-35"
out=$(FAKE_JSON='<r><v>3.8.1</v><s>stable</s></r><r><v>3.8.0</v><s>stable</s></r><r><v>3.9.0RC1</v><s>beta</s></r>' tool_run 'latest_of imagick')
check "imagick: the extension is PECL's newest stable release" test "$out" = "3.8.1"
check "imagick: ImageMagick downloads from the GitHub release (checked SHA-256), then the tag snapshot" \
  bash -c 'b=$(sed -n "/^fetch_component() {/,/^}/p" "$1"); grep -qF "releases/download/\$v/ImageMagick-\$v.tar.xz|\$c/ImageMagick-\$v.tar.xz|\$(gh_digest ImageMagick/ImageMagick" <<<"$b" && grep -qF "codeload.github.com/ImageMagick/ImageMagick/tar.gz/refs/tags/\$v" <<<"$b" && grep -qF "https://pecl.php.net/get/imagick-\$v.tgz" <<<"$b"' _ "$ROOT/tools/php-build.sh"
check "imagick: ImageMagick is configured static, no OpenMP, no modules, only JPEG/PNG/WebP/zlib delegates" \
  bash -c 'b=$(sed -n "/^        imagemagick)/,/make -j/p" "$1"); for w in --disable-shared --enable-static --disable-openmp --without-modules --enable-zero-configuration --with-jpeg --with-png --with-webp --with-zlib --without-xml --without-freetype --without-tiff --without-heic --without-x; do grep -q -- "$w" <<<"$b" || { echo "missing $w"; exit 1; }; done' _ "$ROOT/tools/php-build.sh"
imh=$TMP/im/MagickCore/policy-private.h; mkdir -p "${imh%/*}"
cat > "$imh" <<'EOF'
#if defined(MAGICKCORE_ZERO_CONFIGURATION_SUPPORT)
static const char
  *ZeroConfigurationPolicy = \
"<policymap> \
</policymap>";
#endif
EOF
out=$(tool_run "imagemagick_policy '$TMP/im' && echo rc=0 || echo rc=1")
im_policy_ok() {
  [[ $out == *rc=0* ]] || return 1
  grep -qF '<policy domain=\"coder\" rights=\"none\" pattern=\"*\"/>' "$imh" \
    && grep -qF 'rights=\"read|write\" pattern=\"{GIF,JPEG,' "$imh" \
    && grep -qF '<policy domain=\"delegate\" rights=\"none\" pattern=\"*\"/>' "$imh" \
    && grep -qF '<policy domain=\"path\" rights=\"none\" pattern=\"@*\"/>' "$imh" \
    && ! grep -qF '"<policymap> \' "$imh"
}
check "imagick: the allowlist policy is compiled into ImageMagick (web raster coders only; delegates, @file refused)" im_policy_ok
cat > "$imh" <<'EOF'
#if defined(MAGICKCORE_ZERO_CONFIGURATION_SUPPORT)
static const char
  *ZeroConfigurationPolicy magick_attribute((__unused__)) = \
"<policymap> \
</policymap>";
#endif
EOF
out=$(tool_run "imagemagick_policy '$TMP/im' && echo rc=0 || echo rc=1")
check "imagick: also where the name carries the unused attribute (7.1.2-39), which stays" \
  bash -c '[[ $1 == 0 ]] && grep -qF "*ZeroConfigurationPolicy magick_attribute((__unused__)) = \"<policymap><policy domain=" "$2"' _ "$(im_policy_ok; echo $?)" "$imh"
printf 'static const char *ZeroConfigurationPolicy = "<policymap version=2></policymap>";\n' > "$imh"
out=$(tool_run "imagemagick_policy '$TMP/im' && echo rc=0 || echo rc=1")
check "imagick: a source whose built-in policy changed form stops the build (never ships without it)" \
  bash -c '[[ $1 == *rc=1* && $1 == *"not building without the compiled-in policy"* ]]' _ "$out"
check "imagick: the policy is written before ImageMagick's configure runs" \
  bash -c 'b=$(sed -n "/^        imagemagick)/,/make -j/p" "$1"); (( $(grep -n "imagemagick_policy" <<<"$b" | cut -d: -f1) < $(grep -n "\./configure" <<<"$b" | cut -d: -f1) ))' _ "$ROOT/tools/php-build.sh"
check "imagick: Ubuntu's libMagickCore/Wand count as libraries that must be static" \
  bash -c 'source <(grep "^STATIC_LIBS_RE=" "$1"); grep -qE "$STATIC_LIBS_RE" <<<"libMagickCore-7.Q16.so.10" && grep -qE "$STATIC_LIBS_RE" <<<"libMagickWand-6.Q16.so.7"' _ "$ROOT/tools/php-build.sh"
check "imagick: buildable (--php ext=imagick) but in no default or per-application set" \
  bash -c 'source "$1"; php_build_ext_buildable imagick && [[ " ${PHP_BASE_EXTS[*]} ${PHP_GENERIC_EXTS[*]} " != *" imagick "* ]] && ! grep -nE "imagick" <(sed -n "/^php_build_app_exts()/,/^}/p" "$1")' _ "$ROOT/lib/php-build.sh"
check "imagick: both versions default to latest in php-build.conf" \
  bash -c 'grep -qx "IMAGICK_VERSION=latest" "$1" && grep -qx "IMAGEMAGICK_VERSION=latest" "$1"' _ "$ROOT/php-build.conf"

# ---------------------------------------------------------------------------
# PHP PGO (1.22.48): the setting, the sites a pass trains on, the --optimize
# gate, the plan line, install and purge
# ---------------------------------------------------------------------------
pgo_load() { ( unset PHP_PGO_PERSIST; PHP_PGO_INVALID=""; php_build_pgo_opts_load; printf '%s %s %s' "$PHP_PGO" "${PHP_PGO_PERSIST:-0}" "$PHP_PGO_INVALID" ); }
check "pgo opts: default on, nothing to persist" test "$(unset SETUP_PHP_PGO PHP_PGO; pgo_load)" = "1 0 "
check "pgo opts: SETUP_PHP_PGO=0 opts out and persists" test "$(unset PHP_PGO; SETUP_PHP_PGO=0 pgo_load)" = "0 1 "
check "pgo opts: the persisted host value is honoured" test "$(unset SETUP_PHP_PGO; PHP_PGO=0 pgo_load)" = "0 0 "
check "pgo opts: the environment wins over the host file" test "$(PHP_PGO=0 SETUP_PHP_PGO=1 pgo_load)" = "1 1 "
for v in off OFF no false 0; do
  check "pgo opts: SETUP_PHP_PGO=$v means off" test "$(unset PHP_PGO; SETUP_PHP_PGO=$v pgo_load)" = "0 1 "
done
for v in on Yes true 1 ''; do
  check "pgo opts: SETUP_PHP_PGO='$v' means on" test "$(unset PHP_PGO; SETUP_PHP_PGO=$v pgo_load)" = "1 1 "
done
check "pgo opts: an unknown host-file value means the default (on)" test "$(unset SETUP_PHP_PGO; PHP_PGO=maybe pgo_load)" = "1 0 "
check "pgo opts: an unknown SETUP_PHP_PGO is recorded for validate_all and not persisted" \
  test "$(unset PHP_PGO; SETUP_PHP_PGO=maybe pgo_load)" = "1 0 maybe"
rc=0; out=$( PHP_PGO_INVALID=maybe; MARIADB_QUERY_CACHE_INVALID=""; validate_all 2>&1 ) || rc=$?
check "pgo opts: validate_all refuses an unknown SETUP_PHP_PGO" test "$rc" = 1
check "pgo opts: the refusal names the value and the accepted ones" \
  has "$out" "SETUP_PHP_PGO='maybe' is invalid (use 0/off/no/false or 1/on/yes/true)"
PF=$TMP/pgo-tuning
: > "$PF"
( SETUP_TUNING_FILE=$PF; _pb_note() { :; }; PHP_PGO=0; PHP_PGO_PERSIST=1; php_build_pgo_persist )
check "pgo persist: the explicit opt-out is written" grep -qx "PHP_PGO=0" "$PF"
check "pgo persist: the host file sources to PHP_PGO=0" test "$(bash -c '. "$1"; printf %s "$PHP_PGO"' _ "$PF")" = 0
( SETUP_TUNING_FILE=$PF; _pb_note() { :; }; PHP_PGO=1; PHP_PGO_PERSIST=1; php_build_pgo_persist )
check "pgo persist: =1 overwrites the opt-out" bash -c 'grep -qx "PHP_PGO=1" "$1" && ! grep -qx "PHP_PGO=0" "$1"' _ "$PF"
: > "$PF"
( SETUP_TUNING_FILE=$PF; PHP_PGO=0; PHP_PGO_PERSIST=0; php_build_pgo_persist )
check "pgo persist: a host opt-out lost to the profile reset is written back" grep -qx "PHP_PGO=0" "$PF"
: > "$PF"
( SETUP_TUNING_FILE=$PF; PHP_PGO=1; PHP_PGO_PERSIST=0; php_build_pgo_persist )
check "pgo persist: the default writes nothing" test ! -s "$PF"
check "pgo: the profile reset keeps PHP_PGO (RESET_KEEP_PINS)" bash -c '[[ " $* " == *" PHP_PGO "* ]]' _ "${RESET_KEEP_PINS[@]}"

TG=$TMP/pgo-targets
tg_pre() {
  local w=$PHP_BUILD_WWW c=$PHP_BUILD_NGINX/conf.d p=$PHP_BUILD_ETC/8.4/fpm/pool.d
  mk_xf "$w/xf"; mk_wp "$w/wp"; mk_chev "$w/chev"; mk_generic "$w/gen"; mk_generic "$w/walk-only"
  mkdir -p "$p" "$c" "$PHP_BUILD_NGINX/http.d" "$w/static"
  printf '<p>hi</p>\n' > "$w/static/index.html"
  printf '[www]\nuser = www-data\nlisten = /run/php/php-fpm.sock\n' > "$p/www.conf"
  printf '[wpool]\nuser = wpuser\nlisten = /run/php/wp.sock\n' > "$p/wp.conf"
  printf '[cpool]\nuser = chev\nlisten = "/run/php/chev.sock"\n' > "$p/chev.conf"
  printf 'upstream php_upstream {\n    server unix:/run/php/php-fpm.sock;\n}\n' > "$PHP_BUILD_NGINX/http.d/php.conf"
  printf 'server {\n    listen 443 ssl;\n    server_name site-d.example;\n    root %s;\n    location ~ \\.php$ { fastcgi_pass 127.0.0.1:9000; }\n}\n' "$w/gen" > "$c/a-gen.conf"
  printf 'server {\n    listen 80;\n    server_name site-b.example www.site-b.example;\n    return 301 https://$host$request_uri;\n}\nserver {\n    listen 443 ssl;\n    server_name site-b.example www.site-b.example;\n    root %s/;\n    location ~ \\.php$ {\n        fastcgi_pass unix:/run/php/wp.sock;\n    }\n}\n' "$w/wp" > "$c/b-wp.conf"
  printf 'server {\n    server_name site-c.example;\n    root "%s";\n    location ~ \\.php$ { fastcgi_pass unix:/run/php/chev.sock; }\n}\n' "$w/chev" > "$c/c-chev.conf"
  printf 'server {\n    server_name _ *.site-a.example ~^www\\.(.+)$ 192.0.2.10 xf.test.local site-a.example;\n    root %s;\n    location ~ \\.php$ { fastcgi_pass php_upstream; }\n}\n' "$w/xf" > "$c/d-xf.conf"
  printf 'server {\n    server_name site-e.example;\n    root %s;\n}\n' "$w/static" > "$c/e-static.conf"
}
tg() ( sandbox "$TG"; tg_pre; PHP_BUILD_PGO_GENERIC=1 php_build_pgo_targets 8.4 )
out=$(tg) || true
P84=$TG/etc/8.4/fpm/pool.d
check "pgo targets: XenForo first, then WordPress, Chevereto and the other PHP sites" \
  test "$(cut -f1 <<<"$out" | paste -sd, -)" = "xenforo,wordpress,chevereto,php"
check "pgo targets: the host is the first real server_name (not _, a wildcard, a regex or an address); the rest are aliases" \
  test "$(grep '^xenforo' <<<"$out")" = "xenforo	$TG/www/xf	xf.test.local	$P84/www.conf	www	site-a.example"
check "pgo targets: the server block that holds the root names the host (not the redirect block), its pool through fastcgi_pass unix:" \
  test "$(grep '^wordpress' <<<"$out")" = "wordpress	$TG/www/wp	site-b.example	$P84/wp.conf	wpool	www.site-b.example"
check "pgo targets: a quoted listen and a quoted root resolve" \
  test "$(grep '^chevereto' <<<"$out")" = "chevereto	$TG/www/chev	site-c.example	$P84/chev.conf	cpool	"
check "pgo targets: a TCP fastcgi_pass falls back to the [www] pool" \
  test "$(grep '^php' <<<"$out")" = "php	$TG/www/gen	site-d.example	$P84/www.conf	www	"
check "pgo targets: an upstream name resolves to its unix socket's pool" has "$(grep '^xenforo' <<<"$out")" "$P84/www.conf"
check "pgo targets: a root only the /var/www walk finds, and a root without PHP, are not trained" \
  bash -c '[[ $1 != *walk-only* && $1 != *static* ]]' _ "$out"
out=$( sandbox "$TG"; PHP_BUILD_PGO_MAX_TARGETS=2 php_build_pgo_targets 8.4 ) || true
check "pgo targets: at most PHP_BUILD_PGO_MAX_TARGETS sites" test "$(cut -f1 <<<"$out" | paste -sd, -)" = "xenforo,wordpress"
out=$( sandbox "$TG"; php_build_pgo_targets 8.4 ) || true
check "pgo targets: a PHP root that is none of the three applications is trained only with PHP_BUILD_PGO_GENERIC=1" \
  test "$(cut -f1 <<<"$out" | paste -sd, -)" = "xenforo,wordpress,chevereto"
# Access rules: the training nginx carries none, so a site the live nginx
# keeps from anonymous guests is never trained.
TR=$TMP/pgo-restricted
out=$( sandbox "$TR"; w=$PHP_BUILD_WWW c=$PHP_BUILD_NGINX/conf.d
  mk_xf "$w/xf-auth"; mk_wp "$w/wp-deny"; mk_chev "$w/chev-inc"; mk_xf "$w/xf-phploc"; mk_wp "$w/wp-open"; mk_generic "$w/gen-open"
  mkdir -p "$c" "$PHP_BUILD_NGINX/snippets"
  printf 'auth_basic "Staff";\nauth_basic_user_file /etc/nginx/.htpasswd;\n' > "$PHP_BUILD_NGINX/snippets/staff.conf"
  printf 'server {\n    server_name a.site-r.example;\n    root %s;\n    auth_basic "Staff only";\n    location ~ \\.php$ { fastcgi_pass unix:/run/php/php-fpm.sock; }\n}\n' "$w/xf-auth" > "$c/r1.conf"
  printf 'server {\n    server_name b.site-r.example;\n    root %s;\n    location / { allow 192.0.2.10; deny all; try_files $uri /index.php; }\n}\n' "$w/wp-deny" > "$c/r2.conf"
  printf 'server {\n    server_name c.site-r.example;\n    root %s;\n    include snippets/staff.conf;\n}\n' "$w/chev-inc" > "$c/r3.conf"
  printf 'server {\n    server_name d.site-r.example;\n    root %s;\n    location ~ [^/]\\.php(/|$) {\n        auth_request /sso;\n        fastcgi_pass unix:/run/php/php-fpm.sock;\n    }\n}\n' "$w/xf-phploc" > "$c/r4.conf"
  printf 'server {\n    server_name e.site-r.example;\n    root %s;\n    auth_basic off;\n    location ~ /\\.(?!well-known) { deny all; }\n    location ~ ^/xmlrpc\\.php { deny all; }\n    location /wp-admin/ { auth_basic "Admin"; }\n    location ~ \\.php$ { fastcgi_pass unix:/run/php/php-fpm.sock; }\n}\n' "$w/wp-open" > "$c/r5.conf"
  printf 'server {\n    server_name f.site-r.example;\n    root %s;\n}\n' "$w/gen-open" > "$c/r6.conf"
  php_build_pgo_targets 8.4; echo "=="; PHP_BUILD_PGO_GENERIC=1 php_build_pgo_targets 8.4 ) || true
check "pgo targets: auth_basic, a deny-all location /, an included auth_basic and an auth_request on PHP keep a site out" \
  test "$(sed -n '/^==$/q;p' <<<"$out" | cut -f3 | paste -sd, -)" = "e.site-r.example"
check "pgo targets: per-path denies (dotfiles, xmlrpc.php) and an auth_basic on /wp-admin/ only do not" \
  has "$(sed -n '/^==$/q;p' <<<"$out")" "wordpress	$TR/www/wp-open	e.site-r.example"
check "pgo targets: PHP_BUILD_PGO_GENERIC=1 adds the open generic PHP site, still none of the restricted ones" \
  test "$(sed -n '/^==$/,$p' <<<"$out" | sed 1d | cut -f3 | paste -sd, -)" = "e.site-r.example,f.site-r.example"
# Hardening locations that name .php but never match /index.php are not
# gates (1.22.65): a quoted regex holding "#" (WordPress) and a bare one
# with (?:#.*#|...) (XenForo); a regex .php location that does match the
# front controller still is.
TH=$TMP/pgo-harden
out=$( sandbox "$TH"; w=$PHP_BUILD_WWW c=$PHP_BUILD_NGINX/conf.d
  mk_wp "$w/wp-h"; mk_xf "$w/xf-h"; mk_wp "$w/wp-gate"
  mkdir -p "$c"
  printf 'server {\n    server_name h1.site-h.example;\n    root %s;\n    location ~* "(?s)^(?:.*?(?:/wp-config[^/]*$|/(?:xmlrpc|wp-trackback)\\.php$)|.*?(?<nf>(?-i:\\.php/)|#.*#$|~$))" {\n        if ($nf) { return 404; }\n        deny all;\n    }\n    location ~ \\.(?!php$)[Pp][Hh][Pp]$ { deny all; }\n    location ~ [^/]\\.php$ { fastcgi_pass unix:/run/php/php-fpm.sock; }\n}\n' "$w/wp-h" > "$c/h1.conf"
  printf 'server {\n    server_name h2.site-h.example;\n    root %s;\n    location ~* (?:#.*#|\\.(?:bak|conf|sql)|~)$ {\n      deny all;\n    }\n    location ~* \\.php[^/]+$ { deny all; }\n    location ~ [^/]\\.php(/|$) { fastcgi_pass unix:/run/php/php-fpm.sock; }\n}\n' "$w/xf-h" > "$c/h2.conf"
  printf 'server {\n    server_name h3.site-h.example;\n    root %s;\n    location ~* \\.php$ { satisfy any; deny all; fastcgi_pass unix:/run/php/php-fpm.sock; }\n}\n' "$w/wp-gate" > "$c/h3.conf"
  mk_xf "$w/xf-esc"
  printf 'server {\n    server_name h4.site-h.example;\n    root %s;\n    location ~ "[^/]\\\\.php$" { auth_basic "Staff"; fastcgi_pass unix:/run/php/php-fpm.sock; }\n}\n' "$w/xf-esc" > "$c/h4.conf"
  php_build_pgo_targets 8.4 ) || true
check "pgo targets: hardening regexes with # (quoted and bare) that never match /index.php keep the site trained" \
  test "$(cut -f3 <<<"$out" | sort | paste -sd, -)" = "h1.site-h.example,h2.site-h.example"
check "pgo targets: a deny-all regex location that matches /index.php still keeps a site out" \
  bash -c '[[ $1 != *h3.site-h.example* ]]' _ "$out"
check "pgo targets: a quoted regex is unescaped as nginx does (\"\\\\.php$\" gates /index.php)" \
  bash -c '[[ $1 != *h4.site-h.example* ]]' _ "$out"
out=$( sandbox "$TMP/pgo-none"; php_build_pgo_targets 8.4 ) || true
check "pgo targets: a host without vhosts has none" test -z "$out"
out=$( sandbox "$TMP/pgo-nopool"; mk_xf "$PHP_BUILD_WWW/xf"; mkdir -p "$PHP_BUILD_NGINX/conf.d"
  printf 'server {\n    server_name site-a.example;\n    root %s;\n}\n' "$PHP_BUILD_WWW/xf" > "$PHP_BUILD_NGINX/conf.d/x.conf"; php_build_pgo_targets 8.4 ) || true
check "pgo targets: no pool file gives - as the file (never an empty tab field)" \
  test "$out" = "xenforo	$TMP/pgo-nopool/www/xf	site-a.example	-	www	"

PS=$TMP/pgo-step
pgo_step() ( # state [tries] -> the report lines and the tool's calls
  sandbox "$PS"
  rm -rf "$PHP_BUILD_ROOT"; mkdir -p "$PHP_BUILD_ROOT/8.4" "$PHP_BUILD_LOG_DIR"
  printf 'version=8.4.3\npgo=%s\n' "$1" > "$PHP_BUILD_ROOT/8.4/build.info"
  [[ -n ${2:-} ]] && printf 'pgo_tries=%s\npgo_why=the temporary nginx did not start\n' "$2" >> "$PHP_BUILD_ROOT/8.4/build.info"
  export TOOL_LOG=$PS/tool.log BI=$PHP_BUILD_ROOT/8.4/build.info FAKE_RC
  : > "$TOOL_LOG"
  cat > "$PHP_BUILD_TOOL" <<'EOF'
#!/bin/bash
echo "tool $* PHP_BUILD_PGO=${PHP_BUILD_PGO-unset}" >> "$TOOL_LOG"
case ${FAKE_RC:-0} in
  0) sed -i 's/^pgo=.*/pgo=1/' "$BI"; printf 'pgo_funcs=4009/17027\npgo_apps=xenforo:xf.test.local\npgo_built=2026-12-02T00:00:00Z\n' >> "$BI" ;;
  3) sed -i 's/^pgo=.*/pgo=skipped:noapp/' "$BI"; printf 'pgo_why=no PHP application vhost on this host yet\n' >> "$BI" ;;
  *) sed -i 's/^pgo=.*/pgo=failed:train/' "$BI"; printf 'pgo_why=the temporary nginx did not start\n' >> "$BI" ;;
esac
exit "${FAKE_RC:-0}"
EOF
  chmod 755 "$PHP_BUILD_TOOL"
  heartbeat_start() { :; }; heartbeat_stop() { :; }
  rep() { printf 'report %s\n' "$*"; }
  _pb_pgo_step 8.4 rep; echo "rc=$?"
  cat "$TOOL_LOG"
)
out=$(pgo_step 0) || true
check "pgo step: a due pass runs the tool's pgo with PHP_BUILD_PGO=\$PHP_PGO" has "$out" "tool pgo 8.4 PHP_BUILD_PGO=1"
check "pgo step: the plan line before it (about 10-15 minutes, the CLI stays plain)" \
  bash -c '[[ $1 == *"PGO: instrumented build, ~3 min guest crawl"*"the CLI stays the plain build"* ]]' _ "$out"
check "pgo step: status 0 reports the functions and the sites" has "$out" "PGO applied to php-fpm (4009/17027 functions profiled from xenforo:xf.test.local)"
out=$(FAKE_RC=3 pgo_step 0) || true
check "pgo step: status 3 reports the skip with its reason" has "$out" "PGO skipped (no PHP application vhost on this host yet)"
out=$(FAKE_RC=1 pgo_step 0) || true
check "pgo step: a failure is reported, keeps the build and never fails the run" \
  bash -c '[[ $1 == *"PGO not applied (the temporary nginx did not start); php-fpm keeps the current build; the next --optimize retries"* && $1 == *rc=0* ]]' _ "$out"
out=$(PHP_PGO=0 pgo_step 0) || true
check "pgo step: PHP_PGO=0 reports PGO off and runs nothing" bash -c '[[ $1 == *"PGO off (PHP_PGO=0); php-fpm is the plain build"* && $1 != *"tool pgo"* ]]' _ "$out"
out=$(SETUP_PHP_BUILD_PGO=0 pgo_step 0) || true
check "pgo step: SETUP_PHP_BUILD_PGO=0 skips one run" bash -c '[[ $1 == *"PGO skipped for this run (SETUP_PHP_BUILD_PGO=0)"* && $1 != *"tool pgo"* ]]' _ "$out"
out=$(PHP_UPGRADE_IN_FLIGHT=1 pgo_step 0) || true
check "pgo step: never inside an --upgrade-php switch" bash -c '[[ $1 == *"PGO deferred to the next --optimize"* && $1 != *"tool pgo"* ]]' _ "$out"
out=$(pgo_step 1) || true
check "pgo step: a PGO build is reported, not rebuilt" bash -c '[[ $1 == *"php-fpm built with PGO (2026"* || $1 == *"php-fpm built with PGO ("* ]] && [[ $1 != *"tool pgo"* ]]' _ "$out"
out=$(pgo_step failed:train 2) || true
check "pgo step: at the retry cap nothing runs and the reason is shown" \
  bash -c '[[ $1 == *"PGO not retried (pgo=failed:train: the temporary nginx did not start)"* && $1 != *"tool pgo"* ]]' _ "$out"
out=$(pgo_step skipped:noapp 7) || true
check "pgo step: a cheap skip (no site yet) is always retried" has "$out" "tool pgo 8.4"
eb=$(sed -n '/^php_build_ensure() {/,/^}/p' "$ROOT/lib/php-build.sh")
check "ensure: the PGO step is gated on optimize, full and the active version" \
  has "$eb" 'if [[ $context == optimize && $mode == full && $(php_active_version) == "$ver" ]]; then
    _pb_pgo_step "$ver" "$out"'
check "ensure: the PGO step runs before the BOLT pass" \
  bash -c '(( $(grep -n "_pb_pgo_step" <<<"$1" | cut -d: -f1) < $(grep -n "BOLT: sampling live traffic" <<<"$1" | cut -d: -f1) ))' _ "$eb"
check "ensure: the PGO choice is persisted before check and the build read it" \
  bash -c '(( $(grep -n "php_build_pgo_persist" <<<"$1" | cut -d: -f1) < $(grep -n "php_build_current \"\$ver\"" <<<"$1" | cut -d: -f1) ))' _ "$eb"
check "ensure: check and the build get PHP_BUILD_PGO=\$PHP_PGO" \
  bash -c 'grep -qF "PHP_BUILD_PGO=\${PHP_PGO:-1} \"\$PHP_BUILD_TOOL\" check" "$1" && grep -qF "PHP_BUILD_PGO=\${PHP_PGO:-1} PHP_BUILD_LOG_FILE=\$log \"\$PHP_BUILD_TOOL\" build" "$1"' _ "$ROOT/lib/php-build.sh"
check "pgo due (lib) mirrors the tool: thin and failed passes twice per build" \
  bash -c 'diff <(sed -n "/^pgo_retry_due() {/,/^}/p" "$1" | grep -oE "skipped:[a-z|:]+|failed:\*") <(sed -n "/^php_build_pgo_due() {/,/^}/p" "$2" | grep -oE "skipped:[a-z|:]+|failed:\*") >/dev/null' _ "$ROOT/tools/php-build.sh" "$ROOT/lib/php-build.sh"

out=$( sandbox "$TMP/pgo-plan"; PHP_PGO=1 php_build_plan 8.4 ) || true
check "plan: PGO from a guest crawl, none yet before --domain, the CLI left plain" \
  has "$out" "php-fpm PGO from a guest crawl of this host's PHP sites (none yet: after --domain) with the CLI left plain; BOLT under traffic on --optimize"
out=$( sandbox "$TG"; PHP_PGO=1 php_build_plan 8.4 ) || true
check "plan: the sites a pass would train on" has "$out" "(xenforo:xf.test.local, wordpress:site-b.example, chevereto:site-c.example)"
out=$( sandbox "$TMP/pgo-plan"; PHP_PGO=0 php_build_plan 8.4 ) || true
check "plan: PGO off (PHP_PGO=0)" has "$out" "; PGO off (PHP_PGO=0); BOLT"

isb=$(sed -n '/^php_build_install_support() {/,/^}/p' "$ROOT/lib/php-build.sh")
check "install: tools/php-pgo.sh is installed as ROOT/php-pgo.sh before the tool that sources it" \
  bash -c '(( $(grep -n "tools/php-pgo.sh" <<<"$1" | cut -d: -f1) < $(grep -n "tools/php-build.sh\" \"\$PHP_BUILD_TOOL\"" <<<"$1" | cut -d: -f1) ))' _ "$isb"
check "install: PHP_BUILD_PGO_FILE is ROOT/php-pgo.sh (where the tool looks)" \
  bash -c 'grep -qx "PHP_BUILD_PGO_FILE=\"\${PHP_BUILD_ROOT}/php-pgo.sh\"" "$1" && grep -q "/php-pgo.sh}" "$2"' _ "$ROOT/lib/php-build.sh" "$ROOT/tools/php-build.sh"
PG2=$TMP/purge-pgo
( sandbox "$PG2"; stub_host; mk_build 8.4; php_active_set 8.4; printf 'x\n' > "$PHP_BUILD_PGO_FILE"; php_build_purge 2>/dev/null ) || true
check "purge of the last version: php-pgo.sh goes with the tool" test ! -e "$PG2/root/php-pgo.sh"
check "LLVM purge: libclang-rt-N-dev (the PGO runtime) goes with clang/lld/llvm/bolt" \
  bash -c 'sed -n "/^_pb_llvm_packages_purge() {/,/^}/p" "$1" | grep -qF "\"libclang-rt-\$n-dev\""' _ "$ROOT/lib/php-build.sh"

# 1.22.52: the keep pattern reaches awk through -v, which expands escapes:
# "\." warned on every --optimize and matched any character.
printf '[www]\nuser = www-data\nlisten = /run/php/php-fpm.sock\npm = static\n' > "$TMP/pm-t.conf"
printf '[www]\nuser = www-data\nlisten = 127.0.0.1:9000\nlisten.backlog = 512\n' > "$TMP/pm-c.conf"
pm_err=$( { php_build_pool_merge "$TMP/pm-t.conf" "$TMP/pm-c.conf" >"$TMP/pm-out.conf"; } 2>&1 )
check "pool merge: awk prints no warning" test -z "$pm_err"
check "pool merge: listen and listen.backlog are kept" \
  bash -c 'grep -qx "listen = 127.0.0.1:9000" "$1" && grep -qx "listen.backlog = 512" "$1"' _ "$TMP/pm-out.conf"
check "pool merge: the keep pattern has no backslash (awk -v)" \
  bash -c '[[ $1 != *\\* ]]' _ "$PHP_BUILD_POOL_KEEP_RE"

# 1.22.53: activate tests the staged php-fpm against the live configuration
# before anything is swapped; the staged opcache.so stands in for the live one.
S=$TMP/sft; mkdir -p "$S/etc/8.4/fpm/conf.d" "$S/stage/sbin" "$S/stage/lib"
printf '[global]\n' > "$S/etc/8.4/fpm/php-fpm.conf"; : > "$S/etc/8.4/fpm/php.ini"
printf 'zend_extension=/live/lib/opcache.so\n' > "$S/etc/8.4/fpm/conf.d/10-opcache.ini"
: > "$S/stage/lib/opcache.so"
cat > "$S/stage/sbin/php-fpm" <<'FPM'
#!/bin/bash
cat "$PHP_INI_SCAN_DIR"/*.ini >> "${FAKE_SFT_LOG:?}"
[[ ${FAKE_SFT_FAIL:-} == t && " $* " == *" -t "* ]] && { echo "ERROR: bad pool"; exit 78; }
[[ ${FAKE_SFT_FAIL:-} == m && " $* " == *" -m "* ]] && echo "PHP Warning:  Module redis already loaded"
exit 0
FPM
chmod 755 "$S/stage/sbin/php-fpm"
sft() { FAKE_SFT_LOG=$S/log FAKE_SFT_FAIL=${1:-} tool_run "PHP_ETC=$S/etc; staged_fpm_test 8.4 $S/stage && echo RC=0 || echo RC=1"; }
: > "$S/log"
check "activate test: a clean staged php-fpm passes" bash -c '[[ $1 == *RC=0* ]]' _ "$(sft)"
check "activate test: the staged opcache.so stands in for the live one" grep -qxF "zend_extension=$S/stage/lib/opcache.so" "$S/log"
check "activate test: -t failing refuses the activation" bash -c '[[ $1 == *RC=1* && $1 == *"bad pool"* ]]' _ "$(sft t)"
check "activate test: a load warning refuses the activation" bash -c '[[ $1 == *RC=1* && $1 == *"already loaded"* ]]' _ "$(sft m)"
check "activate test: runs before the first swap" \
  bash -c '[[ $1 == *staged_fpm_test*swap_in* ]]' _ "$(tool_run 'declare -f cmd_activate')"

# 1.22.57: a library build that fails mid-way stops the build (C9).
LA=$TMP/libart; mkdir -p "$LA/lib"
o=$(tool_run "if lib_artifacts_ok sqlite '$LA'; then echo rc=0; else echo rc=1; fi") || true
check "lib_artifacts_ok: a missing or empty sqlite archive fails" \
  bash -c '[[ $1 == *"libsqlite3.a is missing or empty"*rc=1* ]]' _ "$o"
printf x > "$LA/lib/libsqlite3.a"; printf x > "$LA/lib/libpng16.a"
o=$(tool_run "if lib_artifacts_ok sqlite '$LA' && lib_artifacts_ok libpng '$LA' && lib_artifacts_ok unknown-lib '$LA'; then echo rc=0; else echo rc=1; fi") || true
check "lib_artifacts_ok: present archives (and a libpng*.a) pass" bash -c '[[ $1 == *rc=0* ]]' _ "$o"
b=$(tool_run 'declare -f build_libs')
check "build_libs: each library runs in a waited background subshell with set -e and is checked" \
  bash -c 'grep -qF "( set -e;" <<<"$1" && grep -qF "wait \"\$!\" || ! lib_artifacts_ok \"\$name\" \"\$deps\"" <<<"$1" && ! grep -qF "|| { log_excerpt" <<<"$1"' _ "$b"

# 1.22.60 (fpm-warning-gates-blind): PHP logs a startup warning to error_log,
# which custom_dan.ini points at php-error.log, so the -t / -m gates never
# saw it.  This fake php-fpm routes its warning the same way: to the
# error_log of the scanned ini, or of a later `-d error_log=`, and to stderr
# only when that is /dev/stderr (or unset).
mk_routed_fpm() { # path
  mkdir -p "${1%/*}"
  cat > "$1" <<'FPM'
#!/bin/bash
case " $* " in *" -v "*) echo "PHP 8.4.3 (fpm-fcgi) (built: Jan  1 2026)"; exit 0 ;; esac
dest="" prev=""
for f in "${PHP_INI_SCAN_DIR:-/nonexistent}"/*.ini; do
  [[ -f $f ]] || continue
  v=$(sed -n 's/^error_log[[:space:]]*=[[:space:]]*//p' "$f" | tail -n 1)
  [[ -n $v ]] && dest=$v
done
for a in "$@"; do
  [[ $prev == -d && $a == error_log=* ]] && dest=${a#error_log=}
  prev=$a
done
line='[10-Dec-2026 00:00:00 UTC] PHP Warning:  Module "redis" is already loaded in Unknown on line 0'
if [[ -z $dest || $dest == /dev/stderr ]]; then printf '%s\n' "$line" >&2; else printf '%s\n' "$line" >> "$dest"; fi
case " $* " in
  *" -t "*) echo "NOTICE: configuration file test is successful" >&2 ;;
  *" -m "*) printf '[PHP Modules]\nCore\n\n[Zend Modules]\nZend OPcache\n\n' ;;
esac
exit 0
FPM
  chmod 755 "$1"
}
mk_routed_etc() { # FPM-DIR (ETC/8.4/fpm, as the unit reads it) LOG
  mkdir -p "$1/conf.d"
  printf '[global]\n' > "$1/php-fpm.conf"; : > "$1/php.ini"
  printf 'log_errors = On\nerror_log = %s\n' "$2" > "$1/conf.d/custom_dan.ini"
}
W=$TMP/routed
mk_routed_fpm "$W/probe/php-fpm"; mk_routed_etc "$W/probe/fpm" "$W/probe/php-error.log"
PHP_INI_SCAN_DIR=$W/probe/fpm/conf.d "$W/probe/php-fpm" -t >/dev/null 2>"$W/probe/stderr" || true
check "routed fake: without the probe options the warning reaches only php-error.log" \
  bash -c 'grep -q "already loaded" "$1" && ! grep -q "already loaded" "$2"' _ "$W/probe/php-error.log" "$W/probe/stderr"
check "probe options: tools/php-build.sh and lib/php-build.sh agree" \
  has "$(tool_run 'printf "<%s>" "${FPM_PROBE_INI[@]}"')" "$(printf '<%s>' "${PHP_FPM_PROBE_INI[@]}")"
check "probe options: error_log goes to stderr" test "${PHP_FPM_PROBE_INI[1]}" = "error_log=/dev/stderr"

# php_fpm_test (--optimize's php_build_start, --upgrade-php's verify).
out=$( ( sandbox "$W/lib"; mk_build 8.4
         mk_routed_fpm "$W/lib/root/8.4/sbin/php-fpm"
         mk_routed_etc "$W/lib/etc/8.4/fpm" "$W/lib/php-error.log"
         rc=0; php_fpm_test 8.4 || rc=$?; printf 'rc=%s\n' "$rc" ) 2>&1 ) || true
check "php_fpm_test: a warning logged to error_log fails the test" \
  bash -c '[[ $1 == *"already loaded"* && $1 == *rc=1* ]]' _ "$out"
check "php_fpm_test: the probe leaves php-error.log alone" test ! -e "$W/lib/php-error.log"

# The tool: the activate test, the PGO pair check and the unit's pre.
mk_routed_etc "$W/tool/etc/8.4/fpm" "$W/tool/php-error.log"
mk_routed_fpm "$W/tool/stage/sbin/php-fpm"
out=$(tool_run "PHP_ETC='$W/tool/etc'; staged_fpm_test 8.4 '$W/tool/stage' && echo RC=0 || echo RC=1") || true
check "staged_fpm_test: a warning logged to error_log refuses the activation" \
  bash -c '[[ $1 == *"already loaded"* && $1 == *RC=1* ]]' _ "$out"
mkdir -p "$W/tool/root/8.4/bin"
mk_routed_fpm "$W/tool/root/8.4/sbin/php-fpm"; mk_routed_fpm "$W/tool/root/8.4/bin/php"
printf 'version=8.4.3\ncpu=x\n' > "$W/tool/root/8.4/build.info"
out=$(tool_run "ROOT='$W/tool/root'; PHP_ETC='$W/tool/etc'; pgo_pair_check 8.4 '$W/tool/stage' && echo RC=0 || echo RC=1") || true
check "pgo_pair_check: a warning logged to error_log refuses the PGO pair" \
  bash -c '[[ $1 == *"prints load warnings"* && $1 == *RC=1* ]]' _ "$out"
out=$(tool_run "ROOT='$W/tool/root'; PHP_ETC='$W/tool/etc'
  cpu_fingerprint_matches() { return 0; }; cpu_fingerprint() { printf x; }; systemd-tmpfiles() { :; }
  ( cmd_pre 8.4 ) && echo RC=0 || echo RC=1") || true
check "pre: a warning logged to error_log keeps the unit down" \
  bash -c '[[ $1 == *"already loaded"* && $1 == *"refusing to start"* && $1 == *RC=1* ]]' _ "$out"
check "the tool's probes leave php-error.log alone" test ! -e "$W/tool/php-error.log"

# 1.22.60: the profile-use configure lost HAVE_ATTRIBUTE_ALIGNED (huge code pages)
mkdir -p "$W/probes"
printf '#define HAVE_ATTRIBUTE_ALIGNED 1\n#define HAVE_FUNC_ATTRIBUTE_TARGET 1\n' > "$W/probes/ok.h"
printf '/* #undef HAVE_ATTRIBUTE_ALIGNED */\n' > "$W/probes/lost.h"
out=$(tool_run "configure_probes_ok '$W/probes/ok.h' && echo OK=1 || echo OK=0; configure_probes_ok '$W/probes/lost.h' && echo LOST=1 || echo LOST=0; configure_probes_ok '$W/probes/none.h' && echo NONE=1 || echo NONE=0") || true
check "configure_probes_ok: a php_config.h with HAVE_ATTRIBUTE_ALIGNED passes" \
  bash -c '[[ $1 == *OK=1* ]]' _ "$out"
check "configure_probes_ok: an #undef HAVE_ATTRIBUTE_ALIGNED fails" \
  bash -c '[[ $1 == *LOST=0* ]]' _ "$out"
check "configure_probes_ok: a missing php_config.h fails" \
  bash -c '[[ $1 == *NONE=0* ]]' _ "$out"
check "the profile-use flags silence -Wbackend-plugin (configure probes)" \
  bash -c 'b=$(sed -n "/^    use) \[\[ -s/,/;;/p" "$1"); grep -qF -- "-Wno-backend-plugin" <<<"$b"' _ "$ROOT/tools/php-build.sh"
check "the build checks the probes right after configure" \
  bash -c 'c=$(grep -n "^  env \"\${cfg_env\[@\]}\" ./configure" "$1" | cut -d: -f1); p=$(grep -n "^  configure_probes_ok main/php_config.h" "$1" | cut -d: -f1); [[ -n $c && -n $p ]] && (( c < p ))' _ "$ROOT/tools/php-build.sh"

# 1.22.106: a staged build left behind by a failed or interrupted activate.
# The tool's check judges the build.info it is given, not the active one.
chki() ( # SED-EXPRESSION for the staged build.info -> cmd_check's output, rc=N
  export CHK_ROOT=$TMP/chki-$RANDOM CHK_SED=$1
  mkdir -p "$CHK_ROOT/8.4/staging"
  printf 'ctype\n' > "$CHK_ROOT/8.4/exts.want"
  tool_run 'ROOT=$CHK_ROOT; i=$ROOT/8.4/build.info; s=$ROOT/8.4/staging/build.info
    resolve_all() { echo php=8.4.3; }
    printf "recipe=%s\ncpu=%s\nexts=ctype\nmalloc=mimalloc\nphp=8.4.3\n" "$BUILD_RECIPE" "$(cpu_fingerprint)" > "$i"
    sed "$CHK_SED" "$i" > "$s"
    rc=0; main check 8.4 || rc=$?; echo "active rc=$rc"
    rc=0; main check 8.4 "$s" || rc=$?; echo "staged rc=$rc"' | tr '\n' ' '
)
check "check INFO: a matching staged build is current" test "$(chki '')" = "current active rc=0 current staged rc=0 "
for x in 's/^php=.*/php=8.4.9/|php 8.4.9 -> 8.4.3' 's/^exts=.*/exts=ctype,gmp/|extensions ctype,gmp -> ctype' \
         's/^recipe=.*/recipe=1/|recipe 1 -> ' 's/^cpu=.*/cpu=other/|cpu other -> '; do
  check "check INFO: a staged build with ${x#*|}... is stale, the active one is not" \
    bash -c '[[ $1 == "current active rc=0 stale: $2"*"staged rc=10 " ]]' _ "$(chki "${x%%|*}")" "${x#*|}"
done

# php_build_ensure with a fake tool: `check X.Y FILE` is current when FILE
# says wanted=1, `activate` moves the stage in.
lo() ( # MODE STAGE(wanted|other|broken|none) ACTIVE(current|stale) -> report, tool calls
  local d=$TMP/lo-$RANDOM rc=0
  sandbox "$d"; stub_host; mk_build 8.4; mkdir -p "$PHP_BUILD_LOG_DIR"
  export LO=$d LO_ACTIVE=$3
  cat > "$PHP_BUILD_TOOL" <<'EOF'
#!/bin/bash
S=$LO/root/8.4/staging
echo "$1" >> "$LO/calls"
case $1 in
  check) if [[ -z ${3:-} ]]; then [[ $LO_ACTIVE == current ]] || { echo stale: active; exit 10; }; exit 0; fi
         [[ -f $3 ]] || { echo "no build"; exit 10; }
         grep -qx wanted=1 "$3" || { echo "stale: php 8.4.9 -> 8.4.3"; exit 10; } ;;
  build) rm -rf "$S"; mkdir -p "$S"; echo wanted=1 > "$S/build.info" ;;
  activate) [[ -f $S/build.info ]] || { echo "ERROR: no staged build"; exit 1; }; rm -rf "$S" ;;
  status) echo "PHP 8.4: fake" ;;
esac
EOF
  chmod 755 "$PHP_BUILD_TOOL"
  case $2 in none) ;; *) mkdir -p "$PHP_BUILD_ROOT/8.4/staging" ;; esac
  case $2 in
    wanted) echo wanted=1 > "$PHP_BUILD_ROOT/8.4/staging/build.info" ;;
    other) echo wanted=0 > "$PHP_BUILD_ROOT/8.4/staging/build.info" ;;
  esac
  mem_gate_allows() { return 0; }; php_build_install_support() { return 0; }; php_build_pgo_persist() { :; }
  php_ext_request_apply() { :; }; php_build_effective_exts() { echo ctype; }; php_build_requirements_missing() { return 0; }
  php_build_unit_write() { :; }; heartbeat_start() { :; }; heartbeat_stop() { :; }
  php_build_ensure 8.4 "$1" upgrade printf_line >"$d/out" 2>&1 || rc=$?
  printf '%s|%s|rc=%s|%s' "$(grep -E '^(build|activate)$' "$d/calls" | tr '\n' ' ')" \
    "$([[ -d $PHP_BUILD_ROOT/8.4/staging ]] && echo kept || echo gone)" "$rc" "$(cat "$d/out")"
)
printf_line() { printf '%s\n' "$*"; }
out=$(lo full other current) || true
check "leftover stage: one that is not wanted any more is discarded, never activated" has "$out" "|gone|rc=0|"
check "leftover stage: ... and no build or activation ran" bash -c '[[ $1 == "|"* ]]' _ "$out"
check "leftover stage: ... and the report says why" has "$out" "- PHP 8.4: discarded a leftover staged build (stale: php 8.4.9 -> 8.4.3)"
out=$(lo full broken current) || true
check "leftover stage: an incomplete one (no build.info) is discarded, not a FAILED activation" \
  bash -c '[[ $1 == "|gone|rc=0|"* && $1 != *FAILED* ]]' _ "$out"
out=$(lo full wanted current) || true
check "leftover stage: one that matches is still activated" bash -c '[[ $1 == "activate |gone|rc=0|"* && $1 != *discarded* ]]' _ "$out"
out=$(lo full other stale) || true
check "leftover stage: a stale active build builds and activates as before" \
  bash -c '[[ $1 == "build activate |gone|rc=0|"* && $1 != *discarded* ]]' _ "$out"
out=$(lo build-only other current) || true
check "leftover stage: build-only (--upgrade-php) discards it before the activate step" bash -c '[[ $1 == "|gone|rc=0|"* ]]' _ "$out"
out=$(lo activate wanted current) || true
check "leftover stage: a build-only stage is activated by the activate step" bash -c '[[ $1 == "activate |gone|rc=0|"* ]]' _ "$out"
out=$(lo full none current) || true
check "no stage: nothing is built, activated or discarded" bash -c '[[ $1 == "|gone|rc=0|"* && $1 != *discarded* ]]' _ "$out"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
