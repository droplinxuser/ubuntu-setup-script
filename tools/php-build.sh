#!/usr/bin/env bash
# PHP X.Y compiled from source: php-fpm and the php CLI (setup.sh 1.22.0).
#
# Since 1.22 every PHP on a setup.sh host comes from here; there is no Sury
# or Ubuntu PHP package any more.  Both SAPIs are built from ONE configured
# tree (two make targets): sapi/fpm/php-fpm and sapi/cli/php.  Sources are
# upstream only: PHP from php.net (its SHA-256; GitHub php-src tag snapshot
# as the second source, never an RC/alpha/beta), clang/lld/BOLT from
# apt.llvm.org, redis and igbinary from PECL, SQLite from sqlite.org (the
# amalgamation), ICU from unicode-org (only when intl is asked for), and
# every library the binaries link (OpenSSL, PCRE2, zlib-ng, libxml2,
# libsodium, GMP, GNU libiconv, curl, libjpeg-turbo, libpng, libwebp,
# libzip; mimalloc, which replaces glibc's malloc in php-fpm and php) from
# the project's own releases, at the versions in php-build.conf
# ("latest" by default).  Everything is compiled -O3 -march=native -fPIE with
# Ubuntu's hardening flags and linked statically with ThinLTO.  php-fpm is
# then compiled again with LLVM IR profile-guided optimisation (1.22.48,
# `pgo`): an instrumented php-fpm serves a bounded guest crawl of this
# host's own PHP sites on a temporary php-fpm + nginx (tools/php-pgo.sh), and
# the profile-use build replaces php-fpm (and, before 8.5, opcache.so).
# Where the CPU has branch records (LBR), LLVM BOLT then rewrites php-fpm
# from a perf sample of live traffic.  The CLI is LTO only, never PGO or
# BOLT (it runs cron jobs, not page views; a profile measured it slower
# without the JIT).  Only glibc (libc, libm) comes from Ubuntu; sd_notify()
# for the unit is a small static implementation.
#
# Extensions are static and exactly the host's effective set (setup.sh's
# php_build_effective_exts: base + the applications found on the host +
# PHP_EXT_EXTRA), handed over in ROOT/X.Y/exts.want.  OPcache is compiled in
# from PHP 8.5; before 8.5 PHP can only build it as a shared module, which
# is installed as ROOT/X.Y/lib/opcache.so and loaded with its full path from
# /etc/php/X.Y/{fpm,cli}/conf.d/00-setup-opcache.ini.  No other shared
# module exists, so no extension= line is ever needed.
# No intl/ICU unless asked for (--php ext=intl).
# No imagick/ImageMagick unless asked for (--php ext=imagick, 1.22.11): it
# compiles ImageMagick 7 from source on the recipe's image libraries.
#
# Layout (ROOT = /usr/local/lib/setup-php):
#   ROOT/X.Y/sbin/php-fpm(.lto)  ROOT/X.Y/bin/php  ROOT/X.Y/lib/opcache.so
#   ROOT/X.Y/share/php.ini-{production,development}  ROOT/X.Y/build.info
#   ROOT/X.Y/staging/            a verified build waiting for `activate`
#   ROOT/X.Y/staging-pgo/        a verified PGO php-fpm waiting for
#                                `activate-pgo` (php-fpm, .lto, opcache.so)
#   ROOT/X.Y/pgo.profdata        the merged profile of the active PGO build
#                                (evidence only, 0600)
#   ROOT/logs/php-X.Y-*.log      the last 5 build logs (kept on failure)
#   ROOT/logs/pgo-X.Y-*.log      the last 5 PGO passes (both builds, the
#                                training summary, the merge)
# Compiled-in paths: php.ini /etc/php/X.Y/cli (the CLI default), scan dir
# /etc/php/X.Y/cli/conf.d, FPM config /etc/php/X.Y/fpm/php-fpm.conf
# (--sysconfdir); the unit passes -c and PHP_INI_SCAN_DIR for the FPM tree.
#
# Usage (root):
#   php-build.sh build    X.Y      build + verify into ROOT/X.Y/staging
#   php-build.sh activate X.Y      swap the staged build in (opcache.so,
#                                  CLI, php-fpm); restart the unit when it
#                                  runs (our unit only), roll back on failure
#   php-build.sh bolt     X.Y [S]  sample S seconds (default 60), BOLT,
#                                  verify, swap, restart
#   php-build.sh pgo      X.Y      PGO pass of the active version when due:
#                                  instrumented build, training on a
#                                  temporary stack, profile-use build,
#                                  verify, activate-pgo.  0 applied, 3
#                                  skipped or not due, 1 failed (recorded
#                                  as build.info pgo=failed:<stage>; the
#                                  running build keeps serving).
#                                  PHP_BUILD_PGO_FORCE=1 runs it anyway
#   php-build.sh pgo-targets X.Y   the sites a PGO pass would train on
#   php-build.sh rebuild  X.Y      build, activate, pgo, wait, bolt
#                                  (refresh unit)
#   php-build.sh rebuild-cpu X.Y   CPU changed: rebuild the exact recorded
#                                  versions offline, activate (no BOLT; the
#                                  chain starts the unit)
#   php-build.sh check    X.Y      0 current, 10 stale (printed), 2 unknown
#   php-build.sh pre      X.Y      ExecStartPre: restore missing managed
#                                  files, CPU gate, php-fpm -t without load
#                                  warnings
#   php-build.sh refresh           daily: recompute the extension set (add
#                                  only), rebuild the active version in the
#                                  background when stale
#   php-build.sh retune            daily with AUTO_UPDATES off: the PGO and
#                                  BOLT passes the active build lacks, from
#                                  its recorded versions (no update)
#   php-build.sh versions X.Y      the versions php-build.conf resolves to
#   php-build.sh series            the newest released PHP X.Y
#   php-build.sh release  X.Y      the newest released X.Y.Z (empty: none)
#   php-build.sh status  [X.Y]     one line per installed version
#   php-build.sh remove   X.Y      delete ROOT/X.Y (setup.sh removes units)
# Internal (under the build lock, started by `pgo`): pgo-run X.Y (gates,
# both builds, training, merge; stages ROOT/X.Y/staging-pgo), pgo-build X.Y
# (one build with PHP_BUILD_PGO_MODE=gen|use), activate-pgo X.Y.
#
# Installed by setup.sh as /usr/local/lib/setup-php/php-build.sh.
set -Eeuo pipefail
export LC_ALL=C DEBIAN_FRONTEND=noninteractive

ROOT=${PHP_BUILD_ROOT:-/usr/local/lib/setup-php}
SRC_CACHE=${PHP_BUILD_CACHE:-/var/cache/setup-php-build}
UNIT_DIR=${PHP_BUILD_UNIT_DIR:-/etc/systemd/system}
PHP_ETC=${PHP_BUILD_ETC:-/etc/php}
CONF=${PHP_BUILD_CONF:-$ROOT/php-build.conf}
# The installed copy of lib/php-build.sh: the extension-set detection the
# daily refresh reruns without setup.sh.
LIB=${PHP_BUILD_LIB:-$ROOT/php-build-lib.sh}
LOG_DIR=${PHP_BUILD_LOG_DIR:-$ROOT/logs}
ACTIVE_FILE=${PHP_BUILD_ACTIVE_FILE:-$PHP_ETC/setup-active}
SESSION_DIR=/var/lib/php/sessions
MYSQL_SOCK=/run/mysqld/mysqld.sock
# Debian's compiled-in include_path, which PEAR-less hosts and operator code
# expect (1.21 copied it from the package binary).
INCLUDE_PATH=".:/usr/share/php"
LOG_TAG=setup-php-build
# Every php-fpm -t / -m probe that looks for load warnings (pre, the
# activate test, the PGO pair check).  custom_dan.ini sends error_log to
# php-error.log, so an "Unable to load" or "already loaded" startup line
# never reached the captured output and the gates passed it (1.22.60).
# Kept equal to lib/php-build.sh's PHP_FPM_PROBE_INI (a unit test compares).
FPM_PROBE_INI=(-d error_log=/dev/stderr -d log_errors=1 -d display_startup_errors=1)
# Shared download, version, toolchain, lock and CPU code (nginx and Valkey
# use it too).
BUILD_COMMON=${PHP_BUILD_COMMON:-$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/build-common.sh}
# shellcheck source=tools/build-common.sh
. "$BUILD_COMMON"
# Functions of php-fpm that must carry samples before BOLT is worth it: an
# idle site gives a profile of the master loop only.  Full XenForo/WordPress
# load on the test host profiled ~2,300.
BOLT_MIN_FUNCS=${PHP_BUILD_BOLT_MIN_FUNCS:-300}
# PGO (1.22.48).  Functions with counts in the merged profile below which
# the profile is too thin to build with (XenForo training gave 4,009 of
# 17,027); failed or thin passes retried per build; MemAvailable needed
# before the instrumented build; hard cap of the whole pass (both builds
# and the training).
PGO_MIN_FUNCS=${PHP_BUILD_PGO_MIN_FUNCS:-1000}
PGO_MAX_TRIES=${PHP_BUILD_PGO_MAX_TRIES:-2}
PGO_MIN_MEM_MB=${PHP_BUILD_PGO_MIN_MEM_MB:-1536}
PGO_TIMEOUT=${PHP_BUILD_PGO_TIMEOUT:-7200}
# setup.sh's own nginx serves the training (never the live instance).
NGINX_BIN=${PHP_BUILD_NGINX_BIN:-/usr/local/lib/setup-nginx/sbin/nginx}
# The training harness (installed next to the tool).  Missing (an update
# interrupted between the two files) only disables `pgo`: pre, status and
# the builds must keep working.
PGO_LIB=${PHP_BUILD_PGO_LIB:-$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/php-pgo.sh}
if [[ -f $PGO_LIB ]]; then
  # shellcheck source=tools/php-pgo.sh
  . "$PGO_LIB"
fi
# zlib-ng with zlib's API: +7 % on uncached Chevereto pages, where PHP gzips
# the page itself (1.21.70).  PHP_BUILD_ZLIB=zlib builds zlib instead.
ZLIB_IMPL=${PHP_BUILD_ZLIB:-zlib-ng}
# The allocator: always mimalloc (1.22.5; microsoft/mimalloc linked into
# php-fpm and php as a static object that replaces malloc; Zend MM still
# serves request memory, so libxml2, GD, curl, OpenSSL and the like move to
# it).  Recorded as build.info malloc=; a build without it, or on another
# allocator, is reported stale by `check` and rebuilt on mimalloc.
MALLOC_IMPL=mimalloc
# Bump LIB_RECIPE when a library's configure options change: it is part of
# the library cache key.  6: 1.22 (SQLite, ICU; the CPU fingerprint joined
# the key: 1.21 reused libraries compiled -march=native for the previous CPU
# after a hardware change).
# 7: 1.22.72 (PCRE2 keeps its public symbols visible: 10.50 hid them in
# static builds, and opcache.so before 8.5 could no longer load).
LIB_RECIPE=7
# Bump BUILD_RECIPE when the build itself changes (flags, layout): `check`
# reports an older recipe as stale.  1-4: 1.21.68-1.21.71 (FPM only, beside
# the Sury package).  5: 1.22.0 (FPM + CLI, own layout, per-host set).
# 6: 1.22.60 (-Wno-backend-plugin: every profile-use php-fpm before it was
# built without HAVE_ATTRIBUTE_ALIGNED, so opcache.huge_code_pages did nothing).
BUILD_RECIPE=6
# Libraries php-fpm/php must NOT take from Ubuntu (they are linked statically).
STATIC_LIBS_RE='^(libssl|libcrypto|libxml2|libpcre2-8|libz|libicu[a-z0-9]*|libcurl|libsodium|libgmp|libjpeg|libpng16|libwebp|libsharpyuv|libzip|libonig|libsystemd|libiconv|libsqlite3|libmimalloc|libMagick(Core|Wand)-[0-9][0-9A-Za-z.]*)\.so'
# Extensions registered in the CLI only (1.22.58).  They serve the CLI
# tools (wp-cli and composer are phars, XenForo's cmd.php checks the CLI
# user), not a web request.  Every program SAPI (cli, fpm) links PHP's one
# static list, main/internal_functions_cli.c, so pcntl's [cli] class in its
# config.m4 never kept it out of php-fpm; php_fpm_module_list gives php-fpm
# its own list without these, so php-fpm no longer offers pcntl_*, posix_*
# or phar:// to web code.  Builds pick this up at their next rebuild (no
# recipe bump: no fleet-wide rebuild for it).
CLI_ONLY_EXTS="pcntl phar posix"

valid_ver() { [[ ${1:-} =~ ^[0-9]+\.[0-9]+$ ]]; }
# 8.1 is the oldest series the build recipe supports (section 8).
ver_supported() { valid_ver "$1" && ver_ge "$1" 8.1; }
vdir() { printf '%s/%s' "$ROOT" "$1"; }

# Every PHP link goes through lld.  PHP's bundled libtool drops -fuse-ld=lld
# from LDFLAGS on some links (shared modules such as opcache.so below 8.5,
# and the php / php-fpm programs before 8.3), and clang then fell back to
# GNU ld, which rejects --thinlto-jobs and cannot link the ThinLTO archives
# (1.22.0 downgrade tests to 8.4 and 8.2).  These drivers add -fuse-ld=lld to
# every clang call that links; compile-only calls pass through unchanged.
# The PGO link flag (-fprofile-generate / -fprofile-use) needs no driver:
# PHP's bundled libtool (1.5.26) passes -fprofile-* to every link, shared
# modules included (its "profiling flag" case puts them in compiler_flags,
# which archive_cmds uses; -fuse-ld is not in that list).  The gen build
# checks the result anyway (cmd_build: elf_prf_undefined on opcache.so).
lld_driver() { # DIR CC CXX
  local d=$1 n real
  mkdir -p "$d"
  for n in clang clang++; do
    if [[ $n == clang ]]; then real=$2; else real=$3; fi
    # shellcheck disable=SC2016  # $a and $@ belong to the generated script
    printf '%s\n' '#!/bin/sh' \
      'for a in "$@"; do case $a in -c|-E|-S|-M|-MM) exec '"'$real'"' "$@" ;; esac; done' \
      'exec '"'$real'"' -fuse-ld=lld "$@"' > "$d/$n"
    chmod 755 "$d/$n"
  done
}
stage_dir() { printf '%s/%s/staging' "$ROOT" "$1"; }
opcache_shared() { ! ver_ge "$1" 8.5; } # X.Y: OPcache is a shared module
unit_file() { printf '%s/php%s-fpm.service' "$UNIT_DIR" "$1"; }

# "8.5.13" from a binary.  Reads to EOF: an early exit kills php with
# EPIPE under pipefail.
bin_version() {
  local v
  v=$("$1" -n -v 2>/dev/null | awk 'NR == 1 { print $2 }')
  v=${v%%-*}
  [[ $v =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] && printf '%s' "$v"
}

# A compiled-in INI default of a binary (no php.ini), e.g. include_path.
bin_ini_default() { # bin key [args...]
  local b=$1 k=$2; shift 2
  "$b" -n "$@" -i 2>/dev/null | awk -F' => ' -v k="$k" '$1 == k && !f { print $2; f = 1 }'
}

info_get() { # X.Y key [file]
  local f=${3:-$(vdir "$1")/build.info}
  [[ -f $f ]] && awk -F= -v k="$2" '$1 == k { print substr($0, length(k) + 2); exit }' "$f"
  return 0
}

# Space list -> sorted unique space list (lower case).
set_norm() { tr ',[:upper:]' ' [:lower:]' <<<"$*" | tr -s ' ' '\n' | sed '/^$/d' | sort -u | tr '\n' ' ' | sed 's/ $//'; }
set_csv() { set_norm "$@" | tr ' ' ','; }
set_has() { [[ " $1 " == *" $2 "* ]]; } # set name

# The extension set to build: PHP_BUILD_EXTS, else the set setup.sh wrote,
# else the current build's.  Never guessed: without one the build refuses.
want_exts() { # X.Y
  local w=${PHP_BUILD_EXTS:-}
  [[ -n $w ]] || { [[ -s $(vdir "$1")/exts.want ]] && w=$(<"$(vdir "$1")/exts.want"); }
  [[ -n $w ]] || w=$(info_get "$1" exts)
  [[ -n $w ]] || die "no extension set for PHP $1 (ROOT/$1/exts.want): run setup.sh --optimize or --php"
  set_norm "$w"
}

# The process of the unit's main PID runs this version's php-fpm.
unit_runs_build() { # X.Y
  local pid exe
  pid=$(systemctl show -p MainPID --value "php$1-fpm.service" 2>/dev/null || true)
  [[ $pid =~ ^[1-9][0-9]*$ ]] || return 1
  exe=$(readlink -f "/proc/$pid/exe" 2>/dev/null || true)
  [[ ${exe%" (deleted)"} == "$(vdir "$1")/sbin/php-fpm"* ]]
}

# Our own unit (written by setup.sh's php_build_layout).
unit_is_ours() { # X.Y
  local f
  f=$(unit_file "$1")
  [[ -f $f ]] && grep -q '^# Managed by setup.sh' "$f" && grep -q "^ExecStart=$(vdir "$1")/sbin/php-fpm " "$f"
}

# ---------------------------------------------------------------- PGO state
# The PGO work area of X.Y: build/ (the FIXED work directory of both PGO
# builds: static functions are named after their source path, so the
# instrumented and the profile-use build must compile the same paths),
# instr/ (the instrumented candidates), train/ (raw profiles, summary) and
# php.profdata.  Under SRC_CACHE (root 0700), used only under the lock.
pgo_dir() { printf '%s/pgo-%s' "$SRC_CACHE" "$1"; } # X.Y
pgo_work_dir() { printf '%s/build' "$(pgo_dir "$1")"; } # X.Y

# PGO on (0) or off (1).  PHP_BUILD_PGO (setup.sh passes PHP_BUILD_PGO=
# $PHP_PGO) wins; else the last PHP_PGO= line of setup.sh's host file, read
# the way bash reads it, never sourced (the refresh and rebuild units run
# without setup.sh).  Off only for 0/off/no/false (any case): PGO is a
# measured default, so anything else, or nothing, is on.
pgo_enabled() {
  local v
  if [[ -n ${PHP_BUILD_PGO+x} ]]; then v=$PHP_BUILD_PGO; else v=$(build_tuning_value PHP_PGO); fi
  case ${v,,} in
    0|off|no|false) return 1 ;;
    *) return 0 ;;
  esac
}

# 0 when a PGO pass is due for a build whose build.info says pgo=STATE after
# TRIES failed or thin passes.  pgo=0 is due; 1 is done; off is due once
# PGO is on again; the cheap
# pre-build skips (no PHP site yet, no nginx, too little memory or disk)
# are always due, and so is a training no site answered with a single 2xx
# (noanswer: the sites are not ready, e.g. a WordPress before its installer;
# not a fault of the build, so no try; the daily refresh leaves it to the
# next --optimize) and an interrupted pass; thin and failed passes are due
# PGO_MAX_TRIES times per build (a new build starts again at 0).
pgo_retry_due() { # state tries
  local t=${2:-0}
  [[ $t =~ ^[0-9]+$ ]] || t=0
  case $1 in
    0) return 0 ;;
    1) return 1 ;;
    off) pgo_enabled ;;
    skipped:noapp|skipped:nonginx|skipped:memory|skipped:disk|skipped:noanswer) return 0 ;;
    skipped:thin|failed:*) (( t < PGO_MAX_TRIES )) ;;
    *) return 0 ;;
  esac
}

# One line for build.info pgo_why (read only by awk): no control characters,
# quotes, $, backticks, redirections or pipes; at most 160 characters.
pgo_sanitize() { # text
  local w
  w=$(printf '%s' "$1" | tr -c 'A-Za-z0-9 ._:/=,();-' ' ' | tr -s ' ')
  w=${w# }; w=${w% }
  printf '%s' "${w:0:160}"
}

# Record a PGO outcome in the LIVE build.info of PGO_VER (never anything
# else under ROOT/X.Y): pgo=STATE, pgo_why=WHY and, with COUNT=1, one more
# pgo_tries.
pgo_note() { # state why count
  local f t
  f=$(vdir "$PGO_VER")/build.info
  [[ -f $f ]] || return 0
  info_put "$f" pgo "$1" || true
  info_put "$f" pgo_why "$(pgo_sanitize "$2")" || true
  if [[ ${3:-0} == 1 ]]; then
    t=$(info_get "$PGO_VER" pgo_tries); [[ $t =~ ^[0-9]+$ ]] || t=0
    info_put "$f" pgo_tries "$(( t + 1 ))" || true
  fi
  return 0
}

# A failed PGO stage: recorded, the staged PGO build removed, status 1.
# php-fpm keeps the build it runs; nothing under ROOT/X.Y but build.info's
# pgo fields has changed.
pgo_fail() { # stage why
  local t
  pgo_note "failed:$1" "$2" 1
  rm -rf "$(vdir "$PGO_VER")/staging-pgo"
  t=$(info_get "$PGO_VER" pgo_tries)
  if (( ${t:-0} < PGO_MAX_TRIES )); then
    say "PHP $PGO_VER: PGO failed at $1 ($2); php-fpm keeps the current build; the next --optimize retries (try ${t:-1} of $PGO_MAX_TRIES)"
  else
    say "PHP $PGO_VER: PGO failed at $1 ($2); php-fpm keeps the current build; not retried until the next build (try ${t:-1} of $PGO_MAX_TRIES; PHP_BUILD_PGO_FORCE=1 $SELF pgo $PGO_VER forces a run)"
  fi
  exit 1
}

# A skipped PGO pass: recorded as pgo=skipped:REASON, status 3.  Only a thin
# profile (the training ran) counts as a try.
pgo_skip() { # reason why
  pgo_note "skipped:$1" "$2" "$([[ $1 == thin ]] && echo 1 || echo 0)"
  rm -rf "$(vdir "$PGO_VER")/staging-pgo"
  say "PHP $PGO_VER: PGO skipped: $2"
  exit 3
}

# The last ERROR: line of a build log (the reason a child build died).
pgo_log_reason() { # log
  local l
  l=$(grep -E '^ERROR: ' "$1" 2>/dev/null | tail -n 1 | sed 's/^ERROR: //') || l=""
  printf '%s' "${l:-see $1}"
}

# 0 when FILE carries LLVM profile counters (an instrumented binary; the
# section is SHF_ALLOC, so it survives llvm-strip).  Read in full: grep -q
# on a pipe would SIGPIPE readelf and fail under pipefail.
elf_has_prf() { # file
  local s
  s=$(readelf -S "$1" 2>/dev/null) || return 1
  [[ $s == *__llvm_prf_cnts* ]]
}
# 0 when FILE (a shared module) leaves a __llvm_profile_* symbol undefined:
# instrumented objects linked WITHOUT the profile runtime, which nothing
# exports (the runtime's symbols are hidden in php-fpm), so the module
# cannot load or never writes its counters.
elf_prf_undefined() { # file
  local s
  s=$(readelf --dyn-syms -W "$1" 2>/dev/null) || return 1
  grep -qE '[[:space:]]UND[[:space:]]+__llvm_profile_' <<<"$s"
}

# clang can link and run -fprofile-generate (the profile runtime,
# libclang-rt-N-dev on apt.llvm.org), and llvm-profdata exists.
pgo_runtime_probe() {
  local d rc=1
  [[ -x $LLVM_BIN/llvm-profdata ]] || return 1
  d=$(mktemp -d "$SRC_CACHE/pgo-probe.XXXXXX") || return 1
  printf 'int main(void) { return 0; }\n' > "$d/p.c"
  if "$LLVM_BIN/clang" -fprofile-generate -fuse-ld=lld -o "$d/p" "$d/p.c" > "$d/log" 2>&1 \
     && LLVM_PROFILE_FILE=$d/p.profraw "$d/p" && [[ -s $d/p.profraw ]]; then
    rc=0
  fi
  rm -rf "$d"
  return "$rc"
}

# "covered total": functions with a non-zero entry count, and all functions,
# in a merged profile (llvm-profdata show --all-functions; the summary has
# no covered count).
# Functions with any non-zero block count.  LLVM 23 prints no "Function
# count:" line for an IR profile (1.22.48 live test: every real profile read
# as 0 functions); "Block counts: [...]" (--counts) is there in every
# release, and a function counts once whatever its number of blocks.
pgo_covered() { # profdata
  "$LLVM_BIN/llvm-profdata" show --all-functions --counts "$1" 2>/dev/null | awk '
    /^[[:space:]]*Block counts:/ {
      s = $0; sub(/^[^[]*\[/, "", s); sub(/\].*$/, "", s)
      n = split(s, a, /,[[:space:]]*/)
      for (i = 1; i <= n; i++) if (a[i] + 0 > 0) { c++; break }
    }
    /^Total functions:/ { t = $3 }
    END { printf "%d %d\n", c, t }'
}

# The sites a PGO pass trains on (lib/php-build.sh php_build_pgo_targets,
# through the installed copy as `refresh` does for the extension set).
pgo_targets() { # X.Y
  [[ -f $LIB ]] || return 0
  PHP_BUILD_ROOT=$ROOT PHP_BUILD_ETC=$PHP_ETC bash -c '. "$1"; php_build_pgo_targets "$2"' _ "$LIB" "$1" 2>/dev/null || true
}

# The application vhosts a PGO pass leaves out as closed to guests (lib
# php_build_pgo_closed), for the noapp reason.
pgo_closed() {
  [[ -f $LIB ]] || return 0
  bash -c '. "$1"; php_build_pgo_closed' _ "$LIB" 2>/dev/null || true
}

# Drop KEYs from a build.info.
info_drop() { # file key...
  local f=$1 t k; shift
  [[ -f $f ]] || return 1
  for k in "$@"; do
    t=$(mktemp "$f.XXXXXX") || return 1
    awk -F= -v k="$k" '$1 != k' "$f" > "$t" || { rm -f "$t"; return 1; }
    chmod --reference="$f" "$t" 2>/dev/null || chmod 644 "$t"
    mv -f "$t" "$f"
  done
}

# The PGO php-fpm in STAGE and the LIVE CLI form one build: the same X.Y.Z
# as build.info (verify_candidates checks the series only), no profile
# counters in php-fpm, php-fpm.lto or opcache.so, and the staged php-fpm
# accepts the live /etc/php/X.Y/fpm tree (which loads the LIVE opcache.so
# before 8.5: the mixed pair of the swap window).  Status 1 with the reason
# on stderr.
pgo_pair_check() { # X.Y STAGE
  local ver=$1 st=$2 dir e fv cv iv f out
  dir=$(vdir "$ver"); e=$PHP_ETC/$ver/fpm
  fv=$(bin_version "$st/sbin/php-fpm") || fv=""
  cv=$(bin_version "$dir/bin/php") || cv=""
  iv=$(info_get "$ver" version)
  if [[ -z $fv || $fv != "$cv" || $fv != "$iv" ]]; then
    say "PHP $ver: the PGO php-fpm is ${fv:-?}, the live CLI ${cv:-?}, build.info ${iv:-?}: not one release"
    return 1
  fi
  for f in "$st/sbin/php-fpm" "$st/sbin/php-fpm.lto" "$st/lib/opcache.so"; do
    [[ -f $f ]] || continue
    if elf_has_prf "$f"; then say "PHP $ver: ${f##*/} of the PGO build carries profile counters (an instrumented binary)"; return 1; fi
  done
  if [[ -f $e/php-fpm.conf && -f $e/php.ini ]]; then
    out=$(PHP_INI_SCAN_DIR=$e/conf.d "$st/sbin/php-fpm" "${FPM_PROBE_INI[@]}" -t -y "$e/php-fpm.conf" -c "$e/php.ini" 2>&1) || {
      say "PHP $ver: the PGO php-fpm rejects the live $e: $(printf '%s' "$out" | grep -iE 'error|warning|unable' | sed -n 1p)"
      return 1
    }
    # `pre` refuses these at the next start: refuse the pair now.
    if grep -qiE 'unable to load|already loaded|cannot load|PHP (Warning|Fatal)' <<<"$out"; then
      say "PHP $ver: the PGO php-fpm prints load warnings with the live $e: $(grep -iE 'unable to load|already loaded|cannot load|PHP (Warning|Fatal)' <<<"$out" | sed -n 1p)"
      return 1
    fi
  fi
  return 0
}

# ---------------------------------------------------------------- versions
# Local additions to build-common's lookups: the newest PHP series, SQLite
# (sqlite.org) and ICU (unicode-org).  The originals keep serving every
# other component.
eval "bc_$(declare -f latest_of)"
eval "bc_$(declare -f fetch_component)"
eval "bc_$(declare -f last_known)"

# The version the build of SERIES recorded for NAME, when no source answers
# (resolve's offline fallback).  Only ROOT/SERIES/build.info, never another
# series' record first (1.22.5): build-common's scan took the first
# ROOT/*/build.info, so a host on 8.5 with an 8.1 rollback build checked 8.5
# against 8.1's libraries (a false "stale" and a downgrade rebuild), and an
# --upgrade-php=8.1 from 8.5 got 8.5's OpenSSL 4 (8.1 does not compile
# against it).  A component SERIES has no record of yet (a new series, a
# library the set just gained) falls back to the active series, then the
# others; never for php itself, and openssl only from a series on the same
# side of 8.2 (8.1 stays on OpenSSL 3).
last_known() { # name [series]
  local name=$1 x=${2:-} f s v="" act
  local -a order=()
  valid_ver "$x" || { bc_last_known "$name"; return 0; }
  v=$(info_get "$x" "$name")
  if [[ -z $v && $name != php ]]; then
    act=$(active_version)
    [[ -n $act ]] && order+=("$act")
    for f in "$ROOT"/*/build.info; do
      [[ -f $f ]] || continue
      s=${f%/build.info}; s=${s##*/}
      valid_ver "$s" && [[ $s != "$act" ]] && order+=("$s")
    done
    for s in ${order[@]+"${order[@]}"}; do
      [[ $s != "$x" ]] || continue
      if [[ $name == openssl ]]; then
        if ver_ge "$x" 8.2; then ver_ge "$s" 8.2 || continue; else ver_ge "$s" 8.2 && continue; fi
      fi
      v=$(info_get "$s" "$name")
      [[ -n $v ]] && break
    done
  fi
  printf '%s' "$v"
}

# The newest released PHP version on php.net (the per-major JSON), then the
# highest php-X.Y.Z tag of php-src (never a pre-release: the tag regex has
# no suffix).
php_newest_release() {
  local json v=""
  if json=$(http_get "https://www.php.net/releases/?json" 2>/dev/null); then
    v=$(json_eval 'my @v; if (ref $d eq "HASH") { for my $k (keys %$d) { my $x = ref $d->{$k} eq "HASH" ? $d->{$k}{version} // "" : ""; push @v, $x if $x =~ /^\d+\.\d+\.\d+$/ } }
      @v = sort { my @a = split /\./, $a; my @b = split /\./, $b; $a[0] <=> $b[0] || $a[1] <=> $b[1] || $a[2] <=> $b[2] } @v; print $v[-1] if @v;' "$json")
  fi
  [[ $v =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || v=$(git_latest php/php-src '^php-([0-9]+\.[0-9]+\.[0-9]+)$')
  [[ -n $v ]] && printf '%s' "$v"
}

# sqlite.org's download page carries one machine-readable line per product:
#   PRODUCT,3.47.2,2024/sqlite-autoconf-3470200.tar.gz,<bytes>,<SHA3-256>
sqlite_download_line() {
  http_get https://www.sqlite.org/download.html 2>/dev/null \
    | grep -oE 'PRODUCT,[0-9]+\.[0-9]+\.[0-9]+,[0-9]{4}/sqlite-autoconf-[0-9]+\.tar\.gz,[0-9]+,[0-9a-f]{64}' | sed -n 1p || true
}
sqlite_number() { # 3.47.2 -> 3470200
  local a b c
  IFS=. read -r a b c <<<"$1"
  printf '%d%02d%02d00' "$a" "$b" "${c:-0}"
}
# The year directory of a release: the download page for the newest one,
# the chronology page (release date next to its release-log link) otherwise.
sqlite_year() { # version
  local v=$1 line
  line=$(sqlite_download_line)
  if [[ $line == PRODUCT,"$v",* ]]; then cut -d, -f3 <<<"$line" | cut -d/ -f1; return 0; fi
  http_get https://www.sqlite.org/chronology.html 2>/dev/null \
    | V=$v perl -0777 -ne 'my $v = $ENV{V}; (my $u = $v) =~ tr/./_/; print $1 if /(\d{4})-\d\d-\d\d(?:(?!\d{4}-\d\d-\d\d).){0,400}?releaselog\/\Q$u\E\.html/s' 2>/dev/null || true
}

latest_of() {
  local v=""
  case $1 in
    sqlite)
      v=$(sqlite_download_line | cut -d, -f2)
      [[ -n $v ]] || v=$(git_latest sqlite/sqlite '^version-([0-9]+\.[0-9]+\.[0-9]+)$') ;;
    icu)
      # Tags release-76-1 up to ICU 77; ICU 78 moved to release-78.1 (with
      # the asset rename below).  Both forms, normalised to 76.1 BEFORE the
      # sort, so a mixed list orders by version, not by separator.
      v=$(git ls-remote --tags --refs https://github.com/unicode-org/icu.git 2>/dev/null \
        | awk '{ sub("refs/tags/", "", $2); print $2 }' \
        | sed -nE 's/^release-([0-9]+)[-.]([0-9]+)$/\1.\2/p' | sort -V | tail -n 1 || true) ;;
    imagemagick)
      # imagemagick.org's download page names the current release (it links
      # the GitHub release); the newest 7.x tag is the fallback.
      v=$(http_get https://imagemagick.org/download/ 2>/dev/null \
        | grep -oE 'ImageMagick-7\.[0-9]+\.[0-9]+-[0-9]+' | sed 's/^ImageMagick-//' | sort -uV | tail -n 1 || true)
      [[ -n $v ]] || v=$(git ls-remote --tags --refs https://github.com/ImageMagick/ImageMagick.git 2>/dev/null \
        | awk '{ sub("refs/tags/", "", $2); print $2 }' | grep -E '^7\.[0-9]+\.[0-9]+-[0-9]+$' | sort -V | tail -n 1 || true) ;;
    imagick)
      # PECL's newest stable release, then the newest GitHub tag.
      v=$(http_get https://pecl.php.net/rest/r/imagick/allreleases.xml 2>/dev/null \
        | grep -oE '<r><v>[0-9]+\.[0-9]+\.[0-9]+</v><s>stable</s>' \
        | sed -E 's#<r><v>([^<]+)</v>.*#\1#' | sort -V | tail -n 1 || true)
      [[ -n $v ]] || v=$(git_latest Imagick/imagick '^([0-9]+\.[0-9]+\.[0-9]+)$') ;;
    redis)
      # PHP 8.6 and later (operator exemption, 1.22.22): phpredis 6.3.0, the
      # newest stable release, does not compile against 8.6 (its session
      # handler uses the PS() fields 8.6 turned into zend_strings).  Until a
      # stable release of at least REDIS_PHP86_VERSION exists, 8.6+ builds
      # that pre-release (6.4.0RC1); 8.5 and older keep the stable channel.
      # A stable 6.4.0 or newer wins as soon as PECL publishes it.
      v=$(bc_latest_of redis 2>/dev/null || true)
      if [[ -n ${2:-} ]] && ver_ge "$2" 8.6; then
        local pre base
        pre=$(conf_get redis-php86)
        base=${pre%%[A-Za-z]*}          # 6.4.0RC1 -> 6.4.0
        if [[ $pre != latest && -n $base ]]; then
          if [[ -n $v ]]; then
            ver_ge "$v" "$base" || v=$pre
          else
            # No source answered.  The version this series was last built
            # with stands when it is already at least the pre-release's
            # (a stable 6.4.x must not fall back to the RC during an
            # outage: resolve() keeps last_known when nothing is printed);
            # otherwise the pinned pre-release is the only one that builds.
            local known
            known=$(last_known redis "$2" 2>/dev/null || true)
            if [[ -n $known ]] && ver_ge "${known%%[A-Za-z]*}" "$base" && [[ $known != "$pre" ]]; then
              v=""
            else
              v=$pre
            fi
          fi
        fi
      fi ;;
    openssl)
      # PHP 8.1 does not compile against OpenSSL 4 (ERR_NUM_ERRORS and other
      # removed API; 1.22.0 downgrade test): it gets the newest 3.x release.
      if [[ -n ${2:-} ]] && ! ver_ge "$2" 8.2; then
        v=$(git_latest openssl/openssl '^openssl-(3\.[0-9]+\.[0-9]+)$')
      else
        bc_latest_of "$@"; return
      fi ;;
    *) bc_latest_of "$@"; return ;;
  esac
  [[ -n $v ]] && printf '%s' "$v"
}

fetch_component() { # name version -> path of the source archive
  local v=$2 c=$SRC_CACHE/src n y line sha3="" urls="" m arc tag
  FETCH_NAME=$1
  case $1 in
    sqlite)
      # The amalgamation tarball from sqlite.org and its two backup sites
      # (www2/www3 serve the same files).  sqlite.org publishes SHA3-256,
      # checked with openssl when the page lists this version; the file is
      # also pinned on first use like every file without a SHA-256.
      n=$(sqlite_number "$v")
      if [[ $BUILD_OFFLINE == 1 ]] && cached_ok "$c/sqlite-autoconf-$n.tar.gz"; then
        printf '%s' "$c/sqlite-autoconf-$n.tar.gz"; return 0
      fi
      y=$(sqlite_year "$v")
      [[ $y =~ ^[0-9]{4}$ ]] || die "cannot find the release year of SQLite $v on sqlite.org"
      line=$(sqlite_download_line)
      [[ $line == PRODUCT,"$v",* ]] && sha3=$(cut -d, -f5 <<<"$line")
      for m in www.sqlite.org www2.sqlite.org www3.sqlite.org; do urls+="https://$m/$y/sqlite-autoconf-$n.tar.gz "; done
      arc=$(fetch_first "$urls|$c/sqlite-autoconf-$n.tar.gz|")
      if [[ -n $sha3 ]] && openssl dgst -sha3-256 /dev/null >/dev/null 2>&1; then
        [[ $(openssl dgst -sha3-256 -r "$arc" | awk '{print $1}') == "$sha3" ]] \
          || { rm -f "$arc" "$SRC_CACHE/sums/${arc##*/}"; die_integrity "sqlite-autoconf-$n.tar.gz: SHA3-256 differs from sqlite.org's download page (first-use pin dropped)"; }
      fi
      printf '%s' "$arc" ;;
    icu)
      # GitHub is ICU's release home.  ICU 78 changed both the tag
      # (release-78.1) and the asset (icu4c-78.1-sources.tgz); older
      # releases use release-76-1 and icu4c-76_1-src.tgz.  The likely form
      # for the major is tried first, the other as the fallback, so a release
      # that keeps one old spelling still downloads.  A pin may be written
      # 76.1, 76-1 or 76_1.
      v=${v//[-_]/.}
      local maj=${v%%.*} t1 t2 a1 a2 base=https://github.com/unicode-org/icu/releases/download
      local -a srcs=()
      if [[ $maj =~ ^[0-9]+$ ]] && (( maj >= 78 )); then
        t1="release-$v"; t2="release-${v//./-}"; a1="icu4c-$v-sources.tgz"; a2="icu4c-${v//./_}-src.tgz"
      else
        t1="release-${v//./-}"; t2="release-$v"; a1="icu4c-${v//./_}-src.tgz"; a2="icu4c-$v-sources.tgz"
      fi
      for tag in "$t1" "$t2"; do
        for arc in "$a1" "$a2"; do
          srcs+=("$base/$tag/$arc|$c/$arc|$(gh_digest unicode-org/icu "$tag" "$arc")")
        done
      done
      fetch_first "${srcs[@]}" ;;
    imagemagick)
      # The GitHub release imagemagick.org links, with its SHA-256 from the
      # release API; then the tag snapshot (pinned on first use).
      fetch_first "https://github.com/ImageMagick/ImageMagick/releases/download/$v/ImageMagick-$v.tar.xz|$c/ImageMagick-$v.tar.xz|$(gh_digest ImageMagick/ImageMagick "$v" "ImageMagick-$v.tar.xz")" \
        "https://codeload.github.com/ImageMagick/ImageMagick/tar.gz/refs/tags/$v|$c/ImageMagick-src-$v.tar.gz|" ;;
    imagick)
      fetch_first "https://pecl.php.net/get/imagick-$v.tgz|$c/imagick-$v.tgz|" \
        "https://github.com/Imagick/imagick/archive/refs/tags/$v.tar.gz|$c/imagick-gh-$v.tar.gz|" ;;
    *) bc_fetch_component "$@" ;;
  esac
}

# Libraries a set links, in build order (curl needs OpenSSL and zlib; libpng
# and libzip need zlib).
libs_for() { # set
  local s=$1
  local -a l=("$ZLIB_IMPL" openssl pcre2 libxml2)
  set_has "$s" sodium && l+=(libsodium)
  set_has "$s" gmp && l+=(gmp)
  set_has "$s" iconv && l+=(libiconv)
  set_has "$s" curl && l+=(curl)
  set_has "$s" gd && l+=(libjpeg-turbo libpng libwebp)
  # Opt-in (--php ext=imagick): ImageMagick from source on the same image
  # libraries (listed again for a set without gd; the list is de-duplicated).
  set_has "$s" imagick && l+=(libjpeg-turbo libpng libwebp imagemagick)
  set_has "$s" zip && l+=(libzip)
  { set_has "$s" sqlite3 || set_has "$s" pdo_sqlite; } && l+=(sqlite)
  set_has "$s" intl && l+=(icu)
  # The allocator (mimalloc, the only one since 1.22.5).
  l+=("$MALLOC_IMPL")
  # First occurrence wins, so a set without imagick keeps its old list (and
  # its library cache key).
  printf '%s\n' "${l[@]}" | awk '!seen[$0]++'
}

components_for() { # set
  local s=$1
  printf '%s\n' php llvm
  set_has "$s" redis && printf 'redis\n'
  set_has "$s" igbinary && printf 'igbinary\n'
  set_has "$s" imagick && printf 'imagick\n'
  libs_for "$s"
}

# "name=version" for every component of SET: php-build.conf (pins, cached
# "latest"), or with EXACT the versions the current build recorded (a CPU
# rebuild never looks anything up).
resolve_set() { # X.Y set exact
  local ver=$1 s=$2 exact=${3:-0} c v rc=0
  local -a COMPONENTS
  mapfile -t COMPONENTS < <(components_for "$s")
  if (( exact )); then
    for c in "${COMPONENTS[@]}"; do
      v=$(info_get "$ver" "$c")
      if [[ -n $v ]]; then printf '%s=%s\n' "$c" "$v"; else printf '%s=?\n' "$c"; rc=1; fi
    done
    return "$rc"
  fi
  resolve_all "$ver"
}

# ---------------------------------------------------------------- build
# configure options of each buildable extension.  An unknown name stops the
# build: setup.sh validates names before they reach this list.
ext_flags() { # X.Y set deps
  local ver=$1 s=$2 deps=$3 e
  for e in $s; do
    case $e in
      bcmath)    printf '%s\n' --enable-bcmath ;;
      calendar)  printf '%s\n' --enable-calendar ;;
      ctype)     printf '%s\n' --enable-ctype ;;
      curl)      printf '%s\n' --with-curl ;;
      dom)       printf '%s\n' --enable-dom ;;
      exif)      printf '%s\n' --enable-exif ;;
      fileinfo)  printf '%s\n' --enable-fileinfo ;;
      filter)    printf '%s\n' --enable-filter ;;
      ftp)       printf '%s\n' --enable-ftp ;;
      gd)        printf '%s\n' --enable-gd --with-jpeg --with-webp ;;
      gettext)   printf '%s\n' --with-gettext ;;
      gmp)       printf '%s\n' "--with-gmp=$deps" ;;
      iconv)     printf '%s\n' "--with-iconv=$deps" ;;
      igbinary)  printf '%s\n' --enable-igbinary ;;
      imagick)   printf '%s\n' "--with-imagick=$deps" ;;
      intl)      printf '%s\n' --enable-intl ;;
      libxml)    printf '%s\n' --with-libxml ;;
      mbstring)  printf '%s\n' --enable-mbstring --disable-mbregex ;;
      mysqli)    printf '%s\n' --with-mysqli ;;
      mysqlnd)   printf '%s\n' --enable-mysqlnd ;;
      # Shared before 8.5 (PHP cannot build it static there), always
      # compiled in from 8.5 (the option is gone).
      opcache)   opcache_shared "$ver" && printf '%s\n' --enable-opcache ;;
      openssl)   printf '%s\n' --with-openssl ;;
      pcntl)     printf '%s\n' --enable-pcntl ;;
      pdo)       printf '%s\n' --enable-pdo ;;
      pdo_mysql) printf '%s\n' --with-pdo-mysql=mysqlnd ;;
      pdo_sqlite) printf '%s\n' --with-pdo-sqlite ;;
      phar)      printf '%s\n' --enable-phar ;;
      posix)     printf '%s\n' --enable-posix ;;
      redis)     printf '%s\n' --enable-redis; set_has "$s" igbinary && printf '%s\n' --enable-redis-igbinary ;;
      session)   printf '%s\n' --enable-session ;;
      shmop)     printf '%s\n' --enable-shmop ;;
      simplexml) printf '%s\n' --enable-simplexml ;;
      soap)      printf '%s\n' --enable-soap ;;
      sockets)   printf '%s\n' --enable-sockets ;;
      sodium)    printf '%s\n' --with-sodium ;;
      sqlite3)   printf '%s\n' --with-sqlite3 ;;
      sysvmsg)   printf '%s\n' --enable-sysvmsg ;;
      sysvsem)   printf '%s\n' --enable-sysvsem ;;
      sysvshm)   printf '%s\n' --enable-sysvshm ;;
      tokenizer) printf '%s\n' --enable-tokenizer ;;
      xml)       printf '%s\n' --enable-xml ;;
      xmlreader) printf '%s\n' --enable-xmlreader ;;
      xmlwriter) printf '%s\n' --enable-xmlwriter ;;
      zip)       printf '%s\n' --with-zip ;;
      zlib)      printf '%s\n' --with-zlib ;;
      *) die "extension '$e' is not part of the build recipe (setup.sh --php ext= lists the buildable ones)" ;;
    esac
  done
  return 0
}

# The ImageMagick security policy compiled into an ext=imagick build
# (1.22.11).  Zero-configuration ImageMagick reads no policy.xml; it loads
# only ZeroConfigurationPolicy from MagickCore/policy-private.h, an empty
# <policymap> upstream (--with-security-policy only installs a file it
# never reads; a 1.22.11 test read PostScript through Ghostscript and
# text:/etc/hostname with it).  An allowlist: the web raster formats read
# and written; every other coder, every delegate and filter, @file
# indirection and the virtual filesystems refused.
IMAGEMAGICK_POLICY='<policymap>
<policy domain="delegate" rights="none" pattern="*"/>
<policy domain="filter" rights="none" pattern="*"/>
<policy domain="coder" rights="none" pattern="*"/>
<policy domain="coder" rights="read|write" pattern="{GIF,JPEG,JPG,JPE,PJPEG,PNG,PNG8,PNG24,PNG32,PNG48,PNG64,PNG00,WEBP,BMP,BMP2,BMP3,ICO,CUR}"/>
<policy domain="path" rights="none" pattern="@*"/>
<policy domain="path" rights="none" pattern="/proc/*"/>
<policy domain="path" rights="none" pattern="/sys/*"/>
<policy domain="path" rights="none" pattern="/dev/*"/>
</policymap>'
imagemagick_policy() { # SRC
  local h=$1/MagickCore/policy-private.h c
  c=$(printf '%s' "$IMAGEMAGICK_POLICY" | tr -d '\n' | sed 's/"/\\"/g')
  POLICY=$c perl -0pi -e 's/\*ZeroConfigurationPolicy\s*=\s*\\\s*\n\s*"<policymap>\s*\\\s*\n\s*<\/policymap>";/*ZeroConfigurationPolicy = "$ENV{POLICY}";/' "$h" 2>/dev/null || true
  if ! grep -qF '<policy domain=\"coder\" rights=\"none\" pattern=\"*\"/>' "$h" 2>/dev/null; then
    echo "ImageMagick: the built-in policy in ${h##*/} has another form; not building without the compiled-in policy" >&2
    return 1
  fi
}

# Static libraries in DEPS, compiled from upstream with the toolchain in the
# environment.  HOT (ThinLTO) for the libraries XenForo page views run.
build_libs() { # deps work jobs log libs...
  local deps=$1 work=$2 j=$3 log=$4 name v src arch hot cold ld_hot ld_cold; shift 4
  hot="$BASE_FLAGS -flto=thin"; cold=$BASE_FLAGS
  ld_hot="-fuse-ld=lld -flto=thin $THINLTO"; ld_cold="-fuse-ld=lld"
  arch=linux-x86_64; [[ $(uname -m) == aarch64 ]] && arch=linux-aarch64
  for name in "$@"; do
    v=${VERS[$name]}
    src=$work/src-$name
    rm -rf "$src"; fetch_unpack "$name" "$v" "$src"
    say "building $name $v"
    # Run in the background and wait (1.22.57): a subshell on the left of
    # "|| die" runs with errexit suspended, so a failed step (an OOM-killed
    # sqlite3.c compile, a failed cmake build) was followed by the next one
    # and the library counted as built; the poisoned deps-<key> cache was
    # then reused by every later build.  An asynchronous subshell keeps
    # set -e, and lib_artifacts_ok checks the expected output.
    (
      set -e
      cd "$src"
      cmake_lib() {
        cmake -S . -B _b -G "Unix Makefiles" -DCMAKE_BUILD_TYPE=Release \
          -DCMAKE_INSTALL_PREFIX="$deps" -DCMAKE_INSTALL_LIBDIR=lib -DCMAKE_PREFIX_PATH="$deps" \
          -DCMAKE_POSITION_INDEPENDENT_CODE=OFF -DBUILD_SHARED_LIBS=OFF \
          -DCMAKE_C_COMPILER="$CC" -DCMAKE_AR="$AR" -DCMAKE_RANLIB="$RANLIB" \
          -DCMAKE_C_FLAGS="$cold" -DCMAKE_EXE_LINKER_FLAGS="$ld_cold" "$@"
        cmake --build _b -j "$j"
        cmake --install _b
      }
      case $name in
        zlib)
          CFLAGS=$hot LDFLAGS=$ld_hot ./configure --prefix="$deps" --static
          make -j"$j" && make install ;;
        zlib-ng)
          # zlib's API and names (libz.a, zlib.h), so PHP, curl, libpng and
          # libzip link it unchanged.
          CFLAGS=$(zlibng_cflags "$hot") LDFLAGS=$ld_hot ./configure --prefix="$deps" --static --zlib-compat
          make -j"$j" && make install ;;
        libiconv)
          # PHP's iconv: GNU libiconv from source, not glibc's iconv and its
          # gconv modules.
          CFLAGS=$hot LDFLAGS=$ld_hot ./configure --prefix="$deps" --disable-shared --enable-static \
            --disable-nls
          make -j"$j" && make install ;;
        openssl)
          # openssldir is Ubuntu's: its openssl.cnf and the system CA store.
          # $cold is split on purpose: Configure takes compiler flags as words.
          # shellcheck disable=SC2086
          ./Configure "$arch" --prefix="$deps" --libdir=lib --openssldir=/usr/lib/ssl \
            no-shared no-tests no-docs no-apps no-legacy no-module enable-ec_nistp_64_gcc_128 \
            $OPENSSL_TRIM $cold
          make -j"$j" build_libs && make install_dev ;;
        pcre2)
          autotools_prepare
          CFLAGS=$hot LDFLAGS=$ld_hot ./configure --prefix="$deps" --disable-shared --enable-static \
            --enable-jit --disable-pcre2grep-libz --disable-pcre2grep-libbz2
          # VISIBILITY_CFLAGS= : PCRE2 10.50 hides a static build's public
          # symbols (-fvisibility=hidden), so php-fpm stopped exporting them and
          # a shared opcache.so (before 8.5) failed to load (pcre2_compile_8).
          make -j"$j" VISIBILITY_CFLAGS= && make install VISIBILITY_CFLAGS= ;;
        libxml2)
          autotools_prepare
          CFLAGS=$hot LDFLAGS=$ld_hot ./configure --prefix="$deps" --disable-shared --enable-static \
            --without-python --without-zlib --without-lzma --without-icu \
            --without-readline --without-history --without-http --without-ftp --without-debug
          make -j"$j" && make install ;;
        libsodium)
          autotools_prepare
          CFLAGS=$cold LDFLAGS=$ld_cold ./configure --prefix="$deps" --disable-shared --enable-static
          make -j"$j" && make install ;;
        gmp)
          # Portable C: GMP's x86-64 assembly keeps jump tables of code
          # offsets in data, which BOLT cannot move (88 relocations with
          # LLVM 23).  GMP only serves push-notification crypto.
          CFLAGS=$cold LDFLAGS=$ld_cold ./configure --prefix="$deps" --disable-shared --enable-static --disable-assembly
          make -j"$j" && make install ;;
        curl)
          autotools_prepare
          # HTTP(S) only: XenForo's outbound requests (Guzzle).
          CFLAGS=$cold LDFLAGS=$ld_cold PKG_CONFIG="pkg-config --static" ./configure --prefix="$deps" \
            --disable-shared --enable-static --with-openssl="$deps" --with-zlib="$deps" \
            --without-libpsl --without-brotli --without-zstd --without-nghttp2 --without-libidn2 \
            --without-librtmp --without-libssh2 --disable-ldap --disable-ldaps --disable-rtsp \
            --disable-dict --disable-telnet --disable-tftp --disable-pop3 --disable-imap \
            --disable-smtp --disable-gopher --disable-mqtt --disable-smb --disable-ftp --disable-file \
            --disable-manual --disable-docs \
            --with-ca-bundle=/etc/ssl/certs/ca-certificates.crt --with-ca-path=/etc/ssl/certs
          make -j"$j" && make install ;;
        imagemagick)
          # Opt-in for ext=imagick (1.22.11).  Static ImageMagick 7: Q16 without
          # HDRI (like Debian's Q16 build), no OpenMP (threads inside PHP-FPM
          # workers), no modules, and only the coders XenForo, WordPress and
          # Chevereto use: JPEG, PNG and WebP on this recipe's static libraries
          # (GIF, BMP and ICO are built in).  Every other delegate is off, so
          # nothing from Ubuntu is linked.  Cold flags: thumbnailing is not a
          # page-view path.
          # The security policy is compiled in (zero configuration reads no
          # policy.xml, so there is none to lose with the build cache): an
          # allowlist of the web raster formats; every other coder (PDF and
          # PostScript via Ghostscript, SVG, MVG, MSL, TEXT: the ImageTragick
          # class), every delegate and filter, @file indirection and /proc,
          # /sys, /dev paths are refused.  A source whose built-in policy moved
          # stops the build rather than ship without one.
          imagemagick_policy "$src" || exit 1
          PKG_CONFIG="pkg-config --static" PKG_CONFIG_LIBDIR="$deps/lib/pkgconfig" PKG_CONFIG_PATH="" \
          CFLAGS=$cold CXXFLAGS=$cold CPPFLAGS="-I$deps/include" LDFLAGS="$ld_cold -L$deps/lib" \
          ./configure --prefix="$deps" --disable-shared --enable-static --disable-openmp --disable-opencl \
            --enable-zero-configuration \
            --without-modules --with-quantum-depth=16 --disable-hdri --disable-docs --without-utilities \
            --with-jpeg --with-png --with-webp --with-zlib \
            --without-bzlib --without-lzma --without-zstd --without-xml --without-freetype --without-fontconfig \
            --without-lcms --without-tiff --without-heic --without-jxl --without-openjp2 --without-raw \
            --without-djvu --without-fftw --without-gvc --without-rsvg --without-wmf --without-openexr \
            --without-jbig --without-lqr --without-pango --without-raqm --without-gslib --without-dps \
            --without-flif --without-fpx --without-x --without-perl --without-magick-plus-plus \
            --without-zip --without-uhdr --without-jemalloc --without-tcmalloc --without-umem
          make -j"$j" && make install ;;
        libjpeg-turbo)
          cmake_lib -DENABLE_SHARED=OFF -DENABLE_STATIC=ON -DWITH_TURBOJPEG=OFF ;;
        libpng)
          cmake_lib -DPNG_SHARED=OFF -DPNG_STATIC=ON -DPNG_TESTS=OFF -DPNG_TOOLS=OFF -DZLIB_ROOT="$deps" ;;
        libwebp)
          cmake_lib -DWEBP_BUILD_ANIM_UTILS=OFF -DWEBP_BUILD_CWEBP=OFF -DWEBP_BUILD_DWEBP=OFF \
            -DWEBP_BUILD_GIF2WEBP=OFF -DWEBP_BUILD_IMG2WEBP=OFF -DWEBP_BUILD_VWEBP=OFF \
            -DWEBP_BUILD_WEBPINFO=OFF -DWEBP_BUILD_WEBPMUX=OFF -DWEBP_BUILD_EXTRAS=OFF ;;
        libzip)
          cmake_lib -DENABLE_BZIP2=OFF -DENABLE_LZMA=OFF -DENABLE_ZSTD=OFF -DENABLE_OPENSSL=OFF \
            -DENABLE_GNUTLS=OFF -DENABLE_MBEDTLS=OFF -DENABLE_COMMONCRYPTO=OFF \
            -DENABLE_WINDOWS_CRYPTO=OFF -DBUILD_TOOLS=OFF -DBUILD_REGRESS=OFF \
            -DBUILD_OSSFUZZ=OFF -DBUILD_EXAMPLES=OFF -DBUILD_DOC=OFF -DZLIB_ROOT="$deps" ;;
        sqlite)
          # The amalgamation compiled directly (one translation unit, no
          # configure system to track): thread-safe, no run-time extension
          # loading (no dlopen from PHP code), the column metadata pdo_sqlite
          # uses for getColumnMeta(), FTS5, R*Tree and math functions as in
          # Debian's libsqlite3.  Cold: none of the three applications use it.
          # shellcheck disable=SC2086
          "$CC" $cold -DSQLITE_THREADSAFE=1 -DSQLITE_OMIT_LOAD_EXTENSION=1 \
            -DSQLITE_ENABLE_COLUMN_METADATA=1 -DSQLITE_ENABLE_FTS5=1 -DSQLITE_ENABLE_RTREE=1 \
            -DSQLITE_ENABLE_MATH_FUNCTIONS=1 -c sqlite3.c -o sqlite3.o
          mkdir -p "$deps/lib/pkgconfig" "$deps/include"
          rm -f "$deps/lib/libsqlite3.a"; "$AR" rcs "$deps/lib/libsqlite3.a" sqlite3.o
          install -m 644 sqlite3.h sqlite3ext.h "$deps/include/"
          # shellcheck disable=SC2016 # ${prefix} is pkg-config syntax
          printf 'prefix=%s\nlibdir=${prefix}/lib\nincludedir=${prefix}/include\n\nName: SQLite\nDescription: SQL database engine (setup.sh php-build)\nVersion: %s\nLibs: -L${libdir} -lsqlite3\nLibs.private: -lm\nCflags: -I${includedir}\n' \
            "$deps" "$v" > "$deps/lib/pkgconfig/sqlite3.pc" ;;
        icu)
          # Static ICU with its data compiled in (only for an explicit
          # ext=intl).
          cd source
          CFLAGS=$cold CXXFLAGS=$cold LDFLAGS=$ld_cold ./configure --prefix="$deps" \
            --disable-shared --enable-static --with-data-packaging=static \
            --disable-tests --disable-samples --disable-extras --disable-layoutex
          make -j"$j" && make install ;;
        mimalloc)
          # The allocator: one object linked into php-fpm and
          # php (cmd_build), cold flags (no LTO: the definitions must stay
          # global and whole).
          mimalloc_build "$src" "$deps/lib/mimalloc.o" "$cold" "$j" "$log" ;;
      esac
    ) >> "$log" 2>&1 &
    if ! wait "$!" || ! lib_artifacts_ok "$name" "$deps" 2>> "$log"; then
      log_excerpt "$log" 40; die "$name $v failed to build (log: $log)"
    fi
    rm -rf "$src"
  done
}

# The files a library build must leave in DEPS (1.22.57; .done is written
# only after every library passed).  An unknown name passes.
lib_artifacts_ok() { # name deps
  local d=$2/lib f
  local -a want=()
  case $1 in
    zlib|zlib-ng) want=(libz.a) ;;
    libiconv) want=(libiconv.a) ;;
    openssl) want=(libssl.a libcrypto.a) ;;
    pcre2) want=(libpcre2-8.a) ;;
    libxml2) want=(libxml2.a) ;;
    libsodium) want=(libsodium.a) ;;
    gmp) want=(libgmp.a) ;;
    curl) want=(libcurl.a) ;;
    libjpeg-turbo) want=(libjpeg.a) ;;
    libwebp) want=(libwebp.a) ;;
    libzip) want=(libzip.a) ;;
    sqlite) want=(libsqlite3.a) ;;
    icu) want=(libicuuc.a libicudata.a) ;;
    mimalloc) want=(mimalloc.o) ;;
    libpng) compgen -G "$d/libpng*.a" >/dev/null || { echo "libpng: no libpng*.a in $d" >&2; return 1; } ;;
    imagemagick) compgen -G "$d/libMagickCore*.a" >/dev/null || { echo "imagemagick: no libMagickCore*.a in $d" >&2; return 1; } ;;
  esac
  for f in "${want[@]}"; do
    [[ -s $d/$f ]] || { echo "$1: $d/$f is missing or empty" >&2; return 1; }
  done
  return 0
}

# PHP 8.6 removed compatibility aliases PECL sources still use (UPGRADING.
# INTERNALS "Removed"): igbinary 3.2.16 and redis 6.3.0 call zval_dtor,
# zval_is_true, XtOffsetOf, INI_STR/INI_INT, EMPTY_SWITCH_DEFAULT_CASE,
# (ZEND_)WRONG_PARAM_COUNT and php_hash_bin2hex (now zend_bin2hex), and
# igbinary reads PG(unserialize_callback_func), now a zend_string.  A Sury
# 8.6 host that loads them could not move to the source build (seen in a
# 1.22.3 test; Sury patches the same way).  For 8.6 and later only:
# each pure alias the tree no longer defines goes back into
# Zend/zend_portability.h with its 8.5 definition (every source includes
# that header early), and igbinary reads the callback name through
# ZSTR_VAL.  Idempotent.
PHP86_ALIASES=(
  'zval_dtor|(zv)|zval_ptr_dtor_nogc(zv)'
  'zval_is_true|(op)|zend_is_true(op)'
  'ZVAL_IS_NULL|(z)|Z_ISNULL_P(z)'
  'XtOffsetOf|(s_type, field)|offsetof(s_type, field)'
  'INI_STR|(name)|zend_ini_string_literal(name)'
  'INI_INT|(name)|zend_ini_long_literal(name)'
  'INI_FLT|(name)|zend_ini_double_literal(name)'
  'INI_BOOL|(name)|zend_ini_bool_literal(name)'
  'EMPTY_SWITCH_DEFAULT_CASE|()|default: ZEND_UNREACHABLE(); break;'
  'ZEND_WRONG_PARAM_COUNT|()|{ zend_wrong_param_count(); return; }'
  'WRONG_PARAM_COUNT||ZEND_WRONG_PARAM_COUNT()'
  'php_hash_bin2hex|(out, in, len)|zend_bin2hex((out), (in), (len))'
)
# 1.22.6: PHP loads a shared module with RTLD_DEEPBIND, so the module's
# malloc/free bind to libc before the binary.  The binary carries mimalloc,
# so before PHP 8.5 (OPcache is a shared opcache.so there) OPcache freed
# mimalloc memory through glibc: "free(): invalid pointer" on every start.
# Without DEEPBIND a module binds to the binary's allocator; every other
# library here is linked statically, so there is nothing left to isolate.
# A DL_LOAD line in another form is left alone; the candidate check, which
# starts each SAPI with opcache.so loaded, still refuses a binary that
# frees across allocators.
# 0 when configure kept the probes PHP needs (1.22.60): HAVE_ATTRIBUTE_ALIGNED
# (ZEND_SET_ALIGNED, OPcache huge code pages).  PHP's probe refuses on any
# compiler output, so a warning from an extra flag (the profile-use hash
# mismatch) turned it off silently.  Usage: configure_probes_ok php_config.h
configure_probes_ok() {
  [[ -f $1 ]] && grep -qE '^#define HAVE_ATTRIBUTE_ALIGNED 1$' "$1"
}

# php-fpm's own static module list (1.22.58).  Run in the configured tree,
# before make.  configure writes main/internal_functions_cli.c, the list
# both php and php-fpm link through PHP_BINARY_OBJS.  The FPM copy drops the
# CLI_ONLY_EXTS entries, Makefile gets a compile rule for it, and the FPM
# link (BUILD_FPM and its prerequisites) takes it in place of the CLI list.
# The extensions' objects stay in the link (PHP_GLOBAL_OBJS); with nothing
# registering them, php-fpm -m does not list them and their functions,
# classes and stream wrappers do not exist there.  A tree in another form
# stops the build: verify_candidates would refuse the FPM anyway.
# Whether php-fpm gets its own module list for SET (1.22.58).  Only for the
# applications whose web code was checked (WordPress, XenForo, Chevereto:
# posix_* behind function_exists, no phar at request time).  The generic set
# lib/php-build.sh gives every other PHP root (Laravel, Symfony, Flarum,
# Lychee, a plain "php" site) always carries bcmath and none of the three
# applications' sets does, so bcmath in the set keeps the CLI-only
# extensions in php-fpm as before (t-php-build.sh checks that invariant).
# PHP_BUILD_FPM_CLI_ONLY=0 or 1 overrides it.
fpm_split_wanted() { # SET
  case ${PHP_BUILD_FPM_CLI_ONLY:-} in
    1) return 0 ;;
    0) return 1 ;;
  esac
  ! set_has "$1" bcmath
}
php_fpm_module_list() {
  local cli=main/internal_functions_cli.c fpm=main/internal_functions_fpm.c e rule
  [[ -f $cli && -f Makefile ]] || die "PHP: no $cli or Makefile (configure did not finish)"
  grep -qE '^PHP_BINARY_OBJS = main/internal_functions_cli\.lo *$' Makefile \
    || die "PHP: PHP_BINARY_OBJS is not main/internal_functions_cli.lo; php-fpm's module list cannot be split"
  grep -qF '$(PHP_BINARY_OBJS:.lo=.o)' <<<"$(grep -E '^BUILD_FPM *=' Makefile)" \
    || die "PHP: BUILD_FPM does not link \$(PHP_BINARY_OBJS); php-fpm's module list cannot be split"
  grep -qE '^\$\(SAPI_FPM_PATH\):.*\$\(PHP_BINARY_OBJS\)' Makefile \
    || die "PHP: no \$(SAPI_FPM_PATH) rule on \$(PHP_BINARY_OBJS); php-fpm's module list cannot be split"
  rule=$(awk '/^main\/internal_functions_cli\.lo:/ { p = 1; print; next } p && /^\t/ { print; next } p { exit }' Makefile)
  [[ $(grep -c . <<<"$rule") -eq 2 ]] || die "PHP: no compile rule for main/internal_functions_cli.lo in Makefile"
  cp "$cli" "$fpm"
  for e in $CLI_ONLY_EXTS; do
    sed -i -E "\\|^#include \"ext/${e}/[^\"]+\"\$|d; /^[[:space:]]*phpext_${e}_ptr,\$/d" "$fpm"
  done
  for e in $CLI_ONLY_EXTS; do
    ! grep -qE "phpext_${e}_ptr|\"ext/${e}/" "$fpm" || die "PHP: $e is still in $fpm"
  done
  grep -q 'phpext_standard_ptr,' "$fpm" || die "PHP: $fpm lost the standard module"
  printf '\n%s\n' "${rule//internal_functions_cli/internal_functions_fpm}" >> Makefile
  sed -i -E '/^BUILD_FPM *=/ s/\$\(PHP_BINARY_OBJS:\.lo=\.o\)/main\/internal_functions_fpm.o/' Makefile
  sed -i -E '/^\$\(SAPI_FPM_PATH\):/ s/\$\(PHP_BINARY_OBJS\)/main\/internal_functions_fpm.lo/' Makefile
  grep -qE '^BUILD_FPM *=.* main/internal_functions_fpm\.o ' Makefile \
    && grep -qE '^\$\(SAPI_FPM_PATH\):.* main/internal_functions_fpm\.lo' Makefile \
    || die "PHP: could not point the php-fpm link at $fpm"
}

php_no_deepbind() { # SRC
  local h=$1/Zend/zend_portability.h
  grep -q 'RTLD_GLOBAL | RTLD_DEEPBIND)' "$h" || return 0
  sed -i 's/ | RTLD_GLOBAL | RTLD_DEEPBIND)/ | RTLD_GLOBAL)/' "$h"
  ! grep -q '| RTLD_DEEPBIND' "$h" || die "PHP: could not remove RTLD_DEEPBIND from $h"
}

php86_pecl_compat() { # X.Y SRC
  local ver=$1 src=$2 f a name args body block=""
  ver_ge "$ver" 8.6 || return 0
  f=$src/Zend/zend_portability.h
  if [[ -f $f ]] && ! grep -q 'setup.sh php-build: names removed in PHP 8.6' "$f"; then
    for a in "${PHP86_ALIASES[@]}"; do
      IFS='|' read -r name args body <<<"$a"
      # Still defined somewhere in the tree (a macro or, for
      # php_hash_bin2hex, an inline function): leave it to the tree.
      grep -rqsE "(define[[:space:]]+${name}\\b|[[:space:]]${name}[[:space:]]*\\()" \
        --include='*.h' "$src/Zend" "$src/main" "$src/ext/hash" "$src/ext/standard" && continue
      block+="#ifndef ${name}"$'\n'"# define ${name}${args} ${body}"$'\n'"#endif"$'\n'
    done
    [[ -n $block ]] && printf '\n/* setup.sh php-build: names removed in PHP 8.6, still used by PECL sources */\n%s' "$block" >> "$f"
  fi
  f=$src/ext/igbinary/src/php7/igbinary.c
  if [[ -f $f ]] && grep -q 'PG(unserialize_callback_func)' "$f" && ! grep -q 'IGB_UCF()' "$f"; then
    sed -i 's/PG(unserialize_callback_func)/IGB_UCF()/g' "$f"
    sed -i '0,/^#include "igbinary.h"$/s//#include "igbinary.h"\n\/* setup.sh php-build: PHP 8.6 keeps the callback name as a zend_string *\/\n#define IGB_UCF() (PG(unserialize_callback_func) ? ZSTR_VAL(PG(unserialize_callback_func)) : NULL)/' "$f"
  fi
  return 0
}

# The library cache key for CPU fingerprint FP (reads cmd_build's n, LIBS
# and VERS); LIB... hashes those names instead of LIBS.
lib_cache_key() { # FP [LIB...]
  local fp=$1 line; shift
  local -a libs=("$@")
  (( ${#libs[@]} )) || libs=("${LIBS[@]}")
  { printf 'recipe=%s\nllvm=%s\nflags=%s\ncpu=%s\n' "$LIB_RECIPE" "$n" "$BASE_FLAGS" "$fp"
    for line in "${libs[@]}"; do printf '%s=%s\n' "$line" "${VERS[$line]}"; done; } | sha256sum | cut -c1-16
}

# PHP_BUILD_PGO_MODE (set by `pgo-build` only): gen builds the instrumented
# candidates into $(pgo_dir)/instr (never ROOT/X.Y/staging: a stray
# `activate` cannot see them), use builds php-fpm (+ .lto, opcache.so)
# with PHP_BUILD_PGO_PROFILE into ROOT/X.Y/staging-pgo; both in the fixed
# pgo_work_dir.  Unset: the plain build, unchanged.
cmd_build() { # X.Y [exact]
  local ver=$1 exact=${2:-0} set work src stage dir key deps n j line log libs_csv
  local pgo_mode=${PHP_BUILD_PGO_MODE:-} pgo_cf="" pgo_ld=""
  local -A VERS=()
  local -a LIBS=() cfg=()
  need_root
  case $pgo_mode in
    "") ;;
    gen) pgo_cf=-fprofile-generate; pgo_ld=-fprofile-generate ;;
    use) [[ -s ${PHP_BUILD_PGO_PROFILE:-} ]] || die "PHP $ver: PGO profile-use build without a profile (PHP_BUILD_PGO_PROFILE)"
         # -Wno-backend-plugin (1.22.60): the profile holds PHP's main(),
         # so every configure test program's main() drew a "hash mismatch"
         # warning, and PHP's probes that demand silence (variable
         # attribute aligned, AX_GCC_FUNC_ATTRIBUTE ifunc/target) answered
         # no: every profile-use php-fpm was built without
         # HAVE_ATTRIBUTE_ALIGNED, which compiles opcache.huge_code_pages
         # out ("has no affect as huge page is not supported").
         pgo_cf="-fprofile-use=$PHP_BUILD_PGO_PROFILE -Wno-profile-instr-unprofiled -Wno-profile-instr-out-of-date -Wno-backend-plugin"
         pgo_ld="-fprofile-use=$PHP_BUILD_PGO_PROFILE" ;;
    *) die "internal: PHP_BUILD_PGO_MODE=$pgo_mode (gen or use)" ;;
  esac
  ver_supported "$ver" || die "PHP $ver is not supported (8.1 or newer)"
  [[ $(uname -m) == x86_64 || $(uname -m) == aarch64 ]] || die "unsupported architecture $(uname -m)"
  set=$(want_exts "$ver")
  # Unknown names stop the build before anything is downloaded.
  ext_flags "$ver" "$set" /nonexistent >/dev/null
  mapfile -t LIBS < <(libs_for "$set")
  build_deprioritize
  mkdir -p "$SRC_CACHE/src" "$LOG_DIR"; chmod 700 "$SRC_CACHE"; chmod 750 "$LOG_DIR"
  build_space_check "$SRC_CACHE"
  # setup.sh passes the log it also appends the tool's messages to.
  log=${PHP_BUILD_LOG_FILE:-$LOG_DIR/php-$ver-$(date -u +%Y%m%d-%H%M%S).log}
  [[ -n ${PHP_BUILD_LOG_FILE:-} ]] || : > "$log"
  chmod 640 "$log"
  say "PHP $ver: building (log: $log)"
  # automake/libtool/bison/re2c: a Git tag snapshot (the fallback source)
  # needs its configure script and parsers generated.
  ensure_packages ca-certificates curl git xz-utils bzip2 make cmake nasm m4 perl \
    pkg-config autoconf automake libtool bison re2c build-essential
  while IFS='=' read -r key line; do
    [[ $line == "?" ]] && { if (( exact )); then die "build.info records no $key version: run rebuild"; else die "cannot resolve the $key version (offline? pin $(conf_key "$key") in $CONF)"; fi; }
    VERS[$key]=$line
  done < <(resolve_set "$ver" "$set" "$exact" || true)
  [[ ${VERS[php]:-} =~ ^${ver//./\\.}\.[0-9]+$ ]] || die "PHP_VERSION=${VERS[php]:-?} is not a released PHP $ver version (X.Y.Z, no RC)"
  n=${VERS[llvm]}
  [[ $n =~ ^[0-9]+$ ]] || die "LLVM_VERSION must be a major version (e.g. 23), not $n"
  if (( exact )); then llvm_use_recorded "$n" "clang-$n" "lld-$n" "llvm-$n"; else llvm_install "$n" "clang-$n" "lld-$n" "llvm-$n"; fi
  export CC=$LLVM_BIN/clang CXX=$LLVM_BIN/clang++ AR=$LLVM_BIN/llvm-ar RANLIB=$LLVM_BIN/llvm-ranlib NM=$LLVM_BIN/llvm-nm
  # -fPIE: everything ends up in one executable.
  # (libtool still compiles opcache.so's objects -fPIC.)
  BASE_FLAGS="-O3 -march=native -mtune=native -pipe -fPIE -fno-semantic-interposition"
  # Ubuntu's own hardening, always (its gcc enables these by default;
  # upstream clang does not): stack protector, stack-clash probes,
  # FORTIFY_SOURCE=3, CET/BTI landing pads, full RELRO.  Measured cost
  # 0.5-2 % before BOLT (1.21.70).
  BASE_FLAGS+=" -fstack-protector-strong -fstack-clash-protection -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=3"
  if [[ $(uname -m) == x86_64 ]]; then BASE_FLAGS+=" -fcf-protection=full"; else BASE_FLAGS+=" -mbranch-protection=standard"; fi
  HARD_LD="-Wl,-z,relro,-z,now"
  # Unused code and data dropped, identical functions folded (safe ICF).
  BASE_FLAGS+=" -ffunction-sections -fdata-sections"
  GC_LD="-Wl,--gc-sections -Wl,--icf=safe"
  # Memory-aware job count; lld's ThinLTO backend capped to the same.
  j=$(build_jobs)
  THINLTO=$(build_thinlto_flag "$j")
  if [[ -n $pgo_mode ]]; then
    # The same path for both PGO builds (see pgo_dir).
    work=$(pgo_work_dir "$ver")
    rm -rf "$work"; mkdir -p "$work"
  else
    work=$(mktemp -d "$SRC_CACHE/build-$ver.XXXXXX")
  fi
  WORK_DIR=$work
  # Instrumented programs of the gen build (configure tests, the CLI that
  # builds phar.phar, verify) write their profiles inside the work tree,
  # never default.profraw in the current directory.
  [[ $pgo_mode == gen ]] && export LLVM_PROFILE_FILE=$work/junk/%p.profraw
  # The trap reads globals only: with SETUP_BUILD_LOCK_HELD=1 (the CPU chain,
  # --upgrade-php) cmd_build runs in the script's own shell, so the EXIT
  # trap fires after main returned, when cmd_build's locals are gone; under
  # set -u a local there failed a successful build with status 1.
  BUILD_LOG_PREFIX="php-$ver-"
  # PHP_BUILD_KEEP_WORK=1 keeps the work directory (sources, candidate) for
  # debugging.  The log lives in LOG_DIR either way (kept on failure).
  if [[ ${PHP_BUILD_KEEP_WORK:-0} == 1 ]]; then
    trap 'build_log_keep "${LOG_DIR:-}" "${BUILD_LOG_PREFIX:-php-}" || true' EXIT
  else
    trap 'rm -rf "${WORK_DIR:-}"; build_log_keep "${LOG_DIR:-}" "${BUILD_LOG_PREFIX:-php-}" || true' EXIT
  fi

  # Libraries: cached per (toolchain, flags, CPU, versions); a PHP-only
  # update reuses them.  The CPU is part of the key: -march=native objects
  # of another CPU must never be linked after a hardware change.
  key=$(lib_cache_key "$(cpu_fingerprint)")
  deps=$SRC_CACHE/deps-$key
  if [[ ! -f $deps/.done ]]; then
    rm -rf "$deps"; mkdir -p "$deps"
    say "building ${LIBS[*]} with clang $n"
    build_libs "$deps" "$work" "$j" "$log" "${LIBS[@]}"
    touch "$deps/.done"
  fi
  # pkg-config searches $deps only.  glibc comes from Ubuntu; libsystemd is
  # replaced by the sd_notify shim.
  sdnotify_shim "$deps" "$BASE_FLAGS -flto=thin"

  src=$work/php
  fetch_unpack php "${VERS[php]}" "$src"
  set_has "$set" igbinary && fetch_unpack igbinary "${VERS[igbinary]}" "$src/ext/igbinary"
  set_has "$set" redis && fetch_unpack redis "${VERS[redis]}" "$src/ext/redis"
  set_has "$set" imagick && fetch_unpack imagick "${VERS[imagick]}" "$src/ext/imagick"
  # PHP 8.5 dropped ext/standard/php_smart_string.h, which only ever
  # included Zend's header; igbinary 3.2.16 still includes it (Sury patches
  # the same way).  Recreate the wrapper when the release lacks it.
  local h
  for h in php_smart_string php_smart_string_public; do
    [[ -f $src/ext/standard/$h.h ]] && continue
    printf '/* setup.sh php-build: compatibility wrapper (removed in PHP 8.5) */\n#include "zend_smart_string.h"\n' \
      > "$src/ext/standard/$h.h"
  done
  php86_pecl_compat "$ver" "$src"
  php_no_deepbind "$src"
  cd "$src"
  say "building PHP ${VERS[php]} (FPM + CLI${pgo_mode:+, PGO $pgo_mode}) with clang $n: ${set// /,}"
  ./buildconf --force >> "$log" 2>&1 || { log_excerpt "$log" 20; die "buildconf failed (log: $log)"; }
  # Through a file, not a process substitution: an unknown name must stop
  # the build here, not just its subshell.
  ext_flags "$ver" "$set" "$deps" > "$work/configure-exts"
  mapfile -t cfg < "$work/configure-exts"
  # Libraries come from $deps only.  --sysconfdir makes a bare `php-fpm`
  # read /etc/php/X.Y/fpm/php-fpm.conf; the compiled php.ini path and scan
  # dir are the CLI's (the FPM unit passes -c and PHP_INI_SCAN_DIR).
  lld_driver "$work/lld-cc" "$CC" "$CXX"
  # 1.22.6: on an x86 CPU without AVX2 (QEMU's generic virtual CPU, for
  # one) PHP 8.3+ selects mbstring's UTF-8 check through a GNU ifunc
  # (mb_fast_check_utf8, ZEND_INTRIN_AVX2_RESOLVER), and LLVM 23's ThinLTO
  # link crashes on it (ld.lld segfault in computeDeadSymbols /
  # propagateAttributes).  There PHP's function-pointer dispatch is used
  # instead (configure's ifunc probe answered "no"); an AVX2 CPU compiles
  # the AVX2 code in directly and never emits that ifunc.
  local -a cfg_env=()
  if [[ $(uname -m) == x86_64 ]] && ! cpu_has_flag avx2; then
    cfg_env=(ax_cv_have_func_attribute_ifunc=no)
    say "PHP: this CPU has no AVX2; SIMD paths dispatch through function pointers, not ifunc"
  fi
  CC="$work/lld-cc/clang" CXX="$work/lld-cc/clang++" \
  CFLAGS="$BASE_FLAGS -flto=thin $pgo_cf ${PHP_BUILD_EXTRA_CFLAGS:-}" CXXFLAGS="$BASE_FLAGS -flto=thin $pgo_cf ${PHP_BUILD_EXTRA_CFLAGS:-}" \
  LDFLAGS="-flto=thin -fuse-ld=lld $THINLTO -Wl,--emit-relocs $HARD_LD $GC_LD $pgo_ld ${PHP_BUILD_EXTRA_LDFLAGS:-} -L$deps/lib" \
  CPPFLAGS="-I$deps/include" \
  PKG_CONFIG="pkg-config --static" PKG_CONFIG_LIBDIR="$deps/lib/pkgconfig" \
  PKG_CONFIG_PATH="" PROG_SENDMAIL=/usr/sbin/sendmail \
  env "${cfg_env[@]}" ./configure \
    --prefix="$ROOT/$ver" --sysconfdir="$PHP_ETC/$ver/fpm" --localstatedir=/var \
    --with-config-file-path="$PHP_ETC/$ver/cli" \
    --with-config-file-scan-dir="$PHP_ETC/$ver/cli/conf.d" \
    --disable-all --enable-cli --disable-cgi --disable-phpdbg --without-pear --disable-rpath \
    --without-valgrind \
    --enable-fpm --with-fpm-user=www-data --with-fpm-group=www-data --with-fpm-systemd \
    --with-external-pcre --with-mysql-sock="$MYSQL_SOCK" \
    "${cfg[@]}" \
    >> "$log" 2>&1 || { log_excerpt "$log" 30; install -m 640 config.log "$LOG_DIR/php-$ver-config-$(date -u +%Y%m%d-%H%M%S).log" 2>/dev/null || true; die "configure failed (log: $log; config.log copied to $LOG_DIR)"; }
  # A probe silenced by stray compiler output turns features off without a
  # word (1.22.60: the PGO build lost HAVE_ATTRIBUTE_ALIGNED and with it
  # OPcache's huge code pages).  clang always supports the attribute.
  configure_probes_ok main/php_config.h \
    || die "PHP $ver: configure lost HAVE_ATTRIBUTE_ALIGNED (compiler warnings in its probes; see config.log)"
  # Debian's include_path, compiled in (no php.ini line needed).
  sed -i -E "s|^#define[[:space:]]+PHP_INCLUDE_PATH[[:space:]].*|#define PHP_INCLUDE_PATH \"${INCLUDE_PATH}\"|" main/build-defs.h
  grep -qF "#define PHP_INCLUDE_PATH \"$INCLUDE_PATH\"" main/build-defs.h \
    || die "could not set PHP_INCLUDE_PATH in main/build-defs.h"
  local vc_mode=lenient
  if fpm_split_wanted "$set"; then
    php_fpm_module_list; vc_mode=""
  else
    say "PHP $ver: php-fpm keeps ${CLI_ONLY_EXTS// /, } (the set has bcmath: a PHP application other than WordPress, XenForo or Chevereto)"
  fi
  # mimalloc: the object goes into the two program links only
  # (EXTRA_LDFLAGS_PROGRAM: php and php-fpm; never opcache.so), where its
  # malloc family replaces glibc's for the whole process.  verify requires
  # both binaries to run on it.
  [[ -s $deps/lib/$MALLOC_IMPL.o ]] || die "$MALLOC_IMPL: $deps/lib/$MALLOC_IMPL.o was not built"
  grep -q '^EXTRA_LDFLAGS_PROGRAM *=' Makefile || die "$MALLOC_IMPL: no EXTRA_LDFLAGS_PROGRAM in PHP's Makefile"
  sed -i -E "s|^(EXTRA_LDFLAGS_PROGRAM *=.*)\$|\\1 -Wl,$deps/lib/$MALLOC_IMPL.o|" Makefile
  # session.save_path defaults to the managed sessions directory even
  # without php.ini (the managed php.ini sets it too).
  # A release that renamed the entry only loses this default; the managed
  # php.ini still sets the path, so it is reported, not fatal.
  if set_has "$set" session; then
    sed -i -E "s|(PHP_INI_ENTRY\\(\"session\\.save_path\",[[:space:]]*)\"\"|\\1\"${SESSION_DIR}\"|" ext/session/session.c
    grep -qE "\"session\\.save_path\",[[:space:]]*\"$SESSION_DIR\"" ext/session/session.c \
      || say "PHP $ver: could not set the compiled session.save_path default (the managed php.ini sets it)"
  fi
  nice -n 10 make -j"$j" >> "$log" 2>&1 \
    || { log_excerpt "$log" 40; die "make failed (log: $log)"; }
  [[ -x sapi/fpm/php-fpm && -x sapi/cli/php ]] || die "make did not produce sapi/fpm/php-fpm and sapi/cli/php (log: $log)"
  if opcache_shared "$ver"; then [[ -f modules/opcache.so ]] || die "make did not produce modules/opcache.so (log: $log)"; fi

  # Stage the final (stripped) files, then verify exactly those: what is
  # verified is what activate swaps in.
  dir=$(vdir "$ver")
  case $pgo_mode in
    gen) stage=$(pgo_dir "$ver")/instr ;;
    use) stage=$dir/staging-pgo ;;
    *)   stage=$(stage_dir "$ver") ;;
  esac
  install -d -m 755 "$dir"
  rm -rf "$stage.new"; install -d -m 755 "$stage.new/sbin" "$stage.new/lib"
  [[ $pgo_mode == use ]] || install -d -m 755 "$stage.new/bin"
  [[ -n $pgo_mode ]] || install -d -m 755 "$stage.new/share"
  # php-fpm.lto (relocations kept) is BOLT's input: not needed for training.
  [[ $pgo_mode == gen ]] || install -m 755 sapi/fpm/php-fpm "$stage.new/sbin/php-fpm.lto"
  install_stripped sapi/fpm/php-fpm "$stage.new/sbin/php-fpm"
  # The PGO php-fpm runs with the LIVE (plain) CLI: no bin/php in its stage.
  [[ $pgo_mode == use ]] || install_stripped sapi/cli/php "$stage.new/bin/php"
  opcache_shared "$ver" && install_stripped modules/opcache.so "$stage.new/lib/opcache.so" && chmod 644 "$stage.new/lib/opcache.so"
  [[ -n $pgo_mode ]] || install -m 644 php.ini-production php.ini-development "$stage.new/share/"
  local oc="" jit cli=$stage.new/bin/php
  opcache_shared "$ver" && oc=$stage.new/lib/opcache.so
  # use: the pair that will serve, the PGO php-fpm and opcache.so with the
  # live CLI (the PGO opcache.so is loaded into both SAPIs).
  [[ $pgo_mode == use ]] && cli=$dir/bin/php
  # gen before 8.5: the instrumented opcache.so must carry its counters AND
  # its own profile runtime (a module linked without -fprofile-generate
  # needs __llvm_profile_* symbols php-fpm never exports: it would not load,
  # or never write a profile, and OPcache would go untrained).
  if [[ $pgo_mode == gen && -n $oc ]]; then
    elf_has_prf "$oc" \
      || { rm -rf "$stage.new"; die "PHP $ver: the instrumented opcache.so carries no profile counters (__llvm_prf_cnts)"; }
    ! elf_prf_undefined "$oc" \
      || { rm -rf "$stage.new"; die "PHP $ver: the instrumented opcache.so was linked without the profile runtime (undefined __llvm_profile_* symbols)"; }
  fi
  jit=$(verify_candidates "$ver" "$stage.new/sbin/php-fpm" "$cli" "$oc" "$set" "$work" "$vc_mode") \
    || { rm -rf "$stage.new"; die "PHP $ver: the candidate failed verification (log: $log); nothing was staged"; }
  case $pgo_mode in
    gen)
      elf_has_prf "$stage.new/sbin/php-fpm" \
        || { rm -rf "$stage.new"; die "PHP $ver: the instrumented php-fpm carries no profile counters (__llvm_prf_cnts)"; } ;;
    use)
      pgo_pair_check "$ver" "$stage.new" \
        || { rm -rf "$stage.new"; die "PHP $ver: the PGO php-fpm failed the pair check with the live CLI; nothing was staged"; }
      # The live record with the PGO fields; cpu, versions and the rest are
      # the plain build's (the same tree and versions).
      cp -p "$dir/build.info" "$stage.new/build.info"
      info_drop "$stage.new/build.info" pgo_why pgo_tries
      info_put "$stage.new/build.info" pgo 1
      info_put "$stage.new/build.info" pgo_built "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
      info_put "$stage.new/build.info" pgo_compiler "$("$CC" --version | sed -n 1p)"
      info_put "$stage.new/build.info" pgo_cflags -fprofile-use
      info_put "$stage.new/build.info" pgo_cli plain
      ;;
  esac
  if [[ -n $pgo_mode ]]; then
    rm -rf "$stage"; mv "$stage.new" "$stage"
    say "PHP $ver: ${VERS[php]} PGO $pgo_mode build verified; staged in $stage"
    return 0
  fi
  libs_csv=$(IFS=,; printf '%s' "${LIBS[*]}")
  {
    printf 'recipe=%s\n' "$BUILD_RECIPE"
    printf 'version=%s\n' "${VERS[php]}"
    printf 'series=%s\n' "$ver"
    while IFS= read -r line; do printf '%s=%s\n' "$line" "${VERS[$line]}"; done < <(components_for "$set")
    printf 'exts=%s\n' "$(set_csv "$set")"
    printf 'libs=%s\n' "$libs_csv"
    printf 'opcache=%s\n' "$(opcache_shared "$ver" && echo shared || echo builtin)"
    printf 'jit=%s\n' "$jit"
    printf 'malloc=%s\n' "$MALLOC_IMPL"
    printf 'compiler=%s\n' "$("$CC" --version | sed -n 1p)"
    printf 'cpu=%s\n' "$(cpu_fingerprint)"
    printf 'cpu_info=%s\n' "$(cpu_fingerprint_text | tr '\n' ' ' | sed 's/ $//')"
    printf 'cflags=%s -flto=thin\n' "$BASE_FLAGS"
    printf 'built=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf 'bolt=0\n'
    # A new build starts its PGO state again (no pgo_tries): due, or off.
    printf 'pgo=%s\n' "$(pgo_enabled && echo 0 || echo off)"
  } > "$stage.new/build.info"
  rm -rf "$stage"; mv "$stage.new" "$stage"
  # Keep only the library cache this build used.
  find "$SRC_CACHE" -maxdepth 1 -name 'deps-*' ! -name "deps-$key" -exec rm -rf {} + 2>/dev/null || true
  say "PHP $ver: ${VERS[php]} built from source with clang $n and verified; staged in $stage (activate swaps it in)"
  build_cache_prune "$ROOT"
}

# Module names in `-m` output, lower case, "zend opcache" as "opcache".
module_names() {
  grep -vE '^(\[.*\])?[[:space:]]*$' | tr '[:upper:]' '[:lower:]' | sed 's/^zend opcache$/opcache/' | sort -u
}

# Modules every build of X.Y carries whatever the set says (always on):
# random from 8.2, lexbor and uri from 8.5 (allowed there, never required:
# a future release may fold them).  cgi-fcgi is FPM's own SAPI module.
core_required() { # X.Y
  printf '%s\n' core date hash json pcre reflection spl standard
  ver_ge "$1" 8.2 && printf 'random\n'
  return 0
}
core_allowed() { # X.Y sapi
  ver_ge "$1" 8.5 && printf '%s\n' lexbor uri
  [[ $2 == fpm ]] && printf 'cgi-fcgi\n'
  return 0
}

# A candidate must be a release of X.Y, start without a warning, carry
# exactly the set plus the version's core in each SAPI (CLI_ONLY_EXTS in
# the CLI only; with 'lenient' (a set with bcmath, where php-fpm keeps
# them, and the BOLT pass's re-verify of an installed build), php-fpm may
# carry them), have OPcache (before 8.5 through the candidate's own opcache.so),
# Debian's compiled-in defaults, link none of the libraries it builds from
# Ubuntu, run a phar through the CLI, and accept an FPM configuration.
# Prints jit=1/0 (the JIT is reported, not required: a site runs without
# it).
verify_candidates() { # X.Y fpm cli opcache.so set work [lenient]
  local ver=$1 fpm=$2 cli=$3 oc=$4 set=$5 work=$6 lenient=${7:-} sapi bin cv out got want allowed m extra needed f
  local -a ocd=()
  [[ -n $oc ]] && ocd=(-d "zend_extension=$oc")
  for sapi in fpm cli; do
    bin=$fpm; [[ $sapi == cli ]] && bin=$cli
    cv=$(bin_version "$bin") || die "$sapi candidate does not report a PHP version"
    [[ ${cv%.*} == "$ver" ]] || die "$sapi candidate is PHP $cv, not a PHP $ver release"
    out=$("$bin" -n "${ocd[@]}" -m 2>&1) || die "$sapi candidate fails to start: $(printf '%s' "$out" | sed -n 1p)"
    if grep -qiE 'warning|error|unable to|already loaded|failed loading' <<<"$out"; then
      grep -iE 'warning|error|unable to|already loaded|failed loading' <<<"$out" | head -n 5 >&2 || true
      die "$sapi candidate starts with warnings"
    fi
    got=$(module_names <<<"$out")
    want=$( { core_required "$ver"; for m in $set; do
              [[ $sapi == fpm ]] && set_has "$CLI_ONLY_EXTS" "$m" && continue
              printf '%s\n' "$m"; done; } | sort -u)
    for m in $want; do
      grep -qxF "$m" <<<"$got" || die "$sapi candidate lacks the $m module"
    done
    # Allowed: what is wanted and the version's optional core; the whole
    # set only for the CLI, or a lenient FPM check (php-fpm without its own
    # module list).
    allowed=$( { printf '%s\n' "$want"; [[ $sapi == cli || $lenient == lenient ]] && printf '%s\n' $set; core_allowed "$ver" "$sapi"; } | sort -u)
    extra=$(grep -vxF -f <(printf '%s\n' "$allowed") <<<"$got" || true)
    [[ -z $extra ]] || die "$sapi candidate has modules outside the set: $(tr '\n' ' ' <<<"$extra")"
  done
  # Debian's compiled-in defaults (1.21 took them from the package binary).
  [[ $(bin_ini_default "$cli" include_path) == "$INCLUDE_PATH" ]] || die "candidate include_path is not $INCLUDE_PATH"
  if set_has "$set" mysqli; then
    [[ $(bin_ini_default "$cli" mysqli.default_socket) == "$MYSQL_SOCK" ]] || die "candidate mysqli.default_socket is not $MYSQL_SOCK"
  fi
  if set_has "$set" pdo_mysql; then
    [[ $(bin_ini_default "$cli" pdo_mysql.default_socket) == "$MYSQL_SOCK" ]] || die "candidate pdo_mysql.default_socket is not $MYSQL_SOCK"
  fi
  for f in "$fpm" "$cli" ${oc:+"$oc"}; do
    # A file readelf cannot read (no ELF header) has no NEEDED entries; under
    # pipefail its status must not end the verify without a message.
    needed=$(readelf -d "$f" 2>/dev/null | awk -F'[][]' '/\(NEEDED\)/ { print $2 }') || needed=""
    if grep -qE "$STATIC_LIBS_RE" <<<"$needed"; then
      die "${f##*/} links Ubuntu's $(grep -E "$STATIC_LIBS_RE" <<<"$needed" | tr '\n' ' ')instead of the upstream builds"
    fi
    ! ldd "$f" 2>/dev/null | grep -q 'not found' || die "${f##*/} has unresolved libraries"
  done
  # wp-cli and composer are phar archives: the CLI must run one.
  if set_has "$set" phar; then
    out=$(cd "$work" && "$cli" -n -d phar.readonly=0 -r '$p = new Phar("setup-check.phar"); $p["i.php"] = "<?php echo \"phar-ok\";"; $p->setStub("<?php Phar::mapPhar(\"setup-check.phar\"); include \"phar://setup-check.phar/i.php\"; __HALT_COMPILER();");' 2>&1 \
      && "$cli" -n "$work/setup-check.phar" 2>&1) || true
    [[ $out == *phar-ok* ]] || die "the CLI candidate cannot run a phar archive: $(printf '%s' "$out" | sed -n 1p)"
  fi
  # Every build, and every BOLT pass over one, must run on mimalloc.
  for f in "$fpm" "$cli"; do
    malloc_linked "$MALLOC_IMPL" "$f" -n -v || die "${f##*/} does not run on $MALLOC_IMPL"
  done
  # FPM accepts a minimal configuration of its own (the live /etc/php tree
  # is tested by setup.sh's php_fpm_test once the layout is written).
  cat > "$work/fpm-test.conf" <<EOF
[global]
pid = $work/fpm-test.pid
error_log = $work/fpm-test.log
[setup-check]
user = www-data
group = www-data
listen = $work/fpm-test.sock
pm = static
pm.max_children = 1
EOF
  "$fpm" -n "${ocd[@]}" -t -y "$work/fpm-test.conf" >/dev/null 2>&1 || die "php-fpm candidate rejects a minimal configuration"
  if "$cli" -n "${ocd[@]}" -d opcache.enable_cli=1 -d opcache.jit=tracing -d opcache.jit_buffer_size=32M \
       -r '$s = opcache_get_status(false); exit(is_array($s) && !empty($s["jit"]["on"]) ? 0 : 1);' >/dev/null 2>&1; then
    printf '1'
  else
    say "PHP $ver: the OPcache JIT does not switch on in the candidate (sites run without it)"
    printf '0'
  fi
}

# Bring a running master onto the binary at its path and require it to stay
# up.  A graceful reload first (1.22.18): on SIGUSR2 the FPM master re-execs
# itself from the path the unit started (keeping its PID, which systemd
# tracks) and inherits its listening sockets, so a binary renamed over that
# path takes over while /run/php/php-fpm.sock stays bound; a restart removed
# the socket for up to a second and nginx answered 502 meanwhile.  Checked
# with a real php-fpm: same PID, the new inode, "using inherited socket".
# The reload counts once the master runs the file on disk (its exe no longer
# a deleted inode) and is still up a second later; anything else (a stopped
# unit, a changed unit file, a master that died) falls back to the restart.
restart_checked() {
  local u="php$1-fpm" want pid i
  want=$(readlink -f "$(vdir "$1")/sbin/php-fpm" 2>/dev/null || true)
  if [[ -n $want ]] && systemctl is-active --quiet "$u" 2>/dev/null \
     && [[ $(systemctl show -p NeedDaemonReload --value "$u" 2>/dev/null) != yes ]] \
     && systemctl reload "$u" 2>/dev/null; then
    for i in $(seq 1 20); do
      sleep 0.5
      systemctl is-active --quiet "$u" 2>/dev/null || break
      pid=$(systemctl show -p MainPID --value "$u" 2>/dev/null || true)
      if [[ $(readlink "/proc/${pid}/exe" 2>/dev/null) == "$want" ]]; then
        sleep 1
        systemctl is-active --quiet "$u" 2>/dev/null && return 0
        break
      fi
    done
  fi
  systemctl restart "$u" || return 1
  sleep 2
  systemctl is-active --quiet "$u"
}

# Swap SRC over DST atomically (rename in one directory tree), keeping the
# previous file as DST.prev (a hard link to the old inode) for a rollback.
# The staged php-fpm against the live /etc/php/X.Y/fpm, before anything is
# swapped (1.22.53): `-t`, and `-m` for load warnings, the same checks the
# unit's `pre` runs.  activate used to swap first and find out from the
# restart, and a unit that was stopped then would only fail at its next
# start.  The staged opcache.so stands in for the live one (a scratch copy
# of conf.d).  No live configuration yet (a first build): nothing to test.
staged_fpm_test() { # X.Y STAGE
  local ver=$1 st=$2 e scan f out
  e=$PHP_ETC/$ver/fpm
  [[ -f $e/php-fpm.conf && -f $e/php.ini ]] || return 0
  scan=$(mktemp -d "${TMPDIR:-/tmp}/php-activate-test.XXXXXX") || return 1
  for f in "$e"/conf.d/*.ini; do
    [[ -f $f ]] || continue
    if [[ -f $st/lib/opcache.so ]]; then
      sed -E "s#^([[:space:]]*zend_extension[[:space:]]*=[[:space:]]*).*opcache\\.so[[:space:]]*\$#\\1${st}/lib/opcache.so#" "$f" > "$scan/${f##*/}"
    else
      cp -- "$f" "$scan/${f##*/}"
    fi
  done
  out=$(PHP_INI_SCAN_DIR=$scan "$st/sbin/php-fpm" "${FPM_PROBE_INI[@]}" -t -y "$e/php-fpm.conf" -c "$e/php.ini" 2>&1) \
    || { rm -rf -- "$scan"; say "PHP $ver: $(printf '%s' "$out" | grep -iE 'error|warning|unable' | sed -n 1p)"; return 1; }
  out+=$'\n'$(PHP_INI_SCAN_DIR=$scan "$st/sbin/php-fpm" "${FPM_PROBE_INI[@]}" -c "$e/php.ini" -m 2>&1 || true)
  rm -rf -- "$scan"
  if grep -qiE 'unable to load|already loaded|cannot load|PHP (Warning|Fatal)' <<<"$out"; then
    say "PHP $ver: $(grep -iE 'unable to load|already loaded|cannot load|PHP (Warning|Fatal)' <<<"$out" | sed -n 1p)"
    return 1
  fi
  return 0
}

swap_in() { # src dst
  [[ -e $2 ]] && ln -f "$2" "$2.prev"
  mv -f "$1" "$2"
}
swap_back() { # dst
  [[ -e $1.prev ]] && mv -f "$1.prev" "$1"
  return 0
}

# Put the staged build in place.  Order: opcache.so first, the binaries
# second (a crash restart between the two then loads a matching pair with
# the old binary at worst for one start; `pre` refuses load warnings), the
# BOLT input, the ini templates, build.info last.  A running unit of OURS is
# restarted (~100 ms for FPM; the socket is re-bound); one that is stopped
# stays stopped (the CPU chain or setup.sh starts it); a unit that is not
# ours is never touched.
cmd_activate() {
  local ver=$1 dir stage f
  need_root
  dir=$(vdir "$ver"); stage=$(stage_dir "$ver")
  [[ -f $stage/build.info && -x $stage/sbin/php-fpm && -x $stage/bin/php ]] || die "no staged build for PHP $ver: run build"
  # An instrumented php-fpm never serves (1.22.48: its stage is elsewhere;
  # this guards a hand-copied one).
  ! elf_has_prf "$stage/sbin/php-fpm" || die "the staged php-fpm of PHP $ver is an instrumented (PGO training) binary; not activated"
  staged_fpm_test "$ver" "$stage" || die "PHP $ver: the staged php-fpm rejects the live configuration; not activated (the running build keeps serving)"
  install -d -m 755 "$dir/sbin" "$dir/bin" "$dir/lib" "$dir/share"
  if [[ -f $stage/lib/opcache.so ]]; then swap_in "$stage/lib/opcache.so" "$dir/lib/opcache.so"; fi
  swap_in "$stage/bin/php" "$dir/bin/php"
  swap_in "$stage/sbin/php-fpm.lto" "$dir/sbin/php-fpm.lto"
  swap_in "$stage/sbin/php-fpm" "$dir/sbin/php-fpm"
  for f in "$stage"/share/*; do [[ -f $f ]] && mv -f "$f" "$dir/share/"; done
  swap_in "$stage/build.info" "$dir/build.info"
  # A plain build: the old BOLT profile and the PGO profile of the build it
  # replaces describe nothing that runs now.
  rm -f "$dir/sbin/php-fpm.fdata" "$dir/pgo.profdata"
  rm -rf "$stage"
  if unit_is_ours "$ver" && systemctl is-active --quiet "php$ver-fpm" 2>/dev/null; then
    if ! restart_checked "$ver"; then
      if [[ -e $dir/sbin/php-fpm.prev ]]; then
        for f in lib/opcache.so bin/php sbin/php-fpm.lto sbin/php-fpm build.info; do swap_back "$dir/$f"; done
        restart_checked "$ver" || say "PHP $ver: the previous build did not start again either (systemctl status php$ver-fpm)"
        die "PHP $ver did not start on the new build; the previous build is back"
      fi
      die "PHP $ver did not start on the new build (systemctl status php$ver-fpm)"
    fi
  fi
  rm -f "$dir"/lib/opcache.so.prev "$dir"/bin/php.prev "$dir"/sbin/php-fpm.prev "$dir"/sbin/php-fpm.lto.prev "$dir"/build.info.prev
  say "PHP $ver: $(info_get "$ver" version) active in $dir"
}

# Swap the staged PGO php-fpm in: opcache.so (before 8.5), php-fpm.lto,
# php-fpm, build.info, in cmd_activate's order; never bin/php or share/.
# BOLT starts again on the new binary (bolt=0), except where this host
# cannot BOLT at all (nolbr / noperf are host facts, kept).  A running unit
# of ours is reloaded/restarted and rolled back when it does not come up.
cmd_activate_pgo() { # X.Y
  local ver=$1 dir st b f
  need_root
  dir=$(vdir "$ver"); st=$dir/staging-pgo
  [[ -f $st/build.info && -x $st/sbin/php-fpm && -x $st/sbin/php-fpm.lto ]] || die "no staged PGO build for PHP $ver"
  if opcache_shared "$ver"; then [[ -f $st/lib/opcache.so ]] || die "the staged PGO build of PHP $ver has no opcache.so"; fi
  [[ $(info_get "$ver" pgo "$st/build.info") == 1 ]] || die "the staged build of PHP $ver is not a PGO build"
  pgo_pair_check "$ver" "$st" || die "PHP $ver: the staged PGO build failed the pair check; not activated"
  b=$(info_get "$ver" bolt)
  case $b in
    nolbr|noperf) info_put "$st/build.info" bolt "$b" ;;
    *) info_put "$st/build.info" bolt 0 ;;
  esac
  # A stop (the rebuild unit's TimeoutStartSec, Ctrl-C) waits until the four
  # files are swapped: never a PGO opcache.so beside the plain php-fpm and a
  # build.info that describes neither.  It is honoured once php-fpm runs.
  PGO_STOP=""
  trap 'PGO_STOP=143' TERM
  trap 'PGO_STOP=130' INT
  if [[ -f $st/lib/opcache.so ]]; then swap_in "$st/lib/opcache.so" "$dir/lib/opcache.so"; fi
  swap_in "$st/sbin/php-fpm.lto" "$dir/sbin/php-fpm.lto"
  swap_in "$st/sbin/php-fpm" "$dir/sbin/php-fpm"
  swap_in "$st/build.info" "$dir/build.info"
  trap - TERM INT
  if unit_is_ours "$ver" && systemctl is-active --quiet "php$ver-fpm" 2>/dev/null; then
    if ! restart_checked "$ver"; then
      for f in lib/opcache.so sbin/php-fpm.lto sbin/php-fpm build.info; do swap_back "$dir/$f"; done
      rm -rf "$st"
      restart_checked "$ver" || say "PHP $ver: the previous build did not start again either (systemctl status php$ver-fpm)"
      die "PHP $ver did not start on the PGO build; the previous build is back"
    fi
  fi
  # The old binary's BOLT profile no longer matches anything.  The merged
  # PGO profile stays as evidence of what the build was trained on.
  rm -f "$dir/sbin/php-fpm.fdata"
  if [[ -f $st/pgo.profdata ]]; then mv -f "$st/pgo.profdata" "$dir/pgo.profdata"; chmod 600 "$dir/pgo.profdata"; fi
  rm -rf "$st"
  rm -f "$dir"/lib/opcache.so.prev "$dir"/sbin/php-fpm.prev "$dir"/sbin/php-fpm.lto.prev "$dir"/build.info.prev
  say "PHP $ver: PGO build of php-fpm $(info_get "$ver" version) active in $dir (the CLI is unchanged)"
  [[ -z $PGO_STOP ]] || { say "PHP $ver: stopped (signal) after the PGO swap completed"; exit "$PGO_STOP"; }
  return 0
}

# `pgo X.Y`: the whole pass under the build lock (it waits, like a build).
# The gates, both builds and the training run as `pgo-run` under a hard
# timeout; the activation runs outside it, so a timeout can never land in
# the middle of the swap.
cmd_pgo() { # X.Y
  local ver=$1
  need_root
  declare -F pgo_train >/dev/null || die "PHP $ver: the PGO harness $PGO_LIB is missing (setup.sh --optimize installs it)"
  build_lock_run pgo_locked "$ver"
}
# GNU timeout puts itself and pgo-run (the builds, the training stack) in a
# process group of their own, which a terminal's Ctrl-C never reaches: they
# would run on for up to PGO_TIMEOUT holding the build lock (fd 9).  So the
# pass runs in the background and INT/TERM are forwarded to timeout, which
# signals its whole group (pgo-run's trap stops the training stack).
pgo_locked() { # X.Y
  local ver=$1 rc=0 dir out tries0 tpid
  PGO_VER=$ver; dir=$(vdir "$ver")
  tries0=$(info_get "$ver" pgo_tries)
  timeout --kill-after=60 "$PGO_TIMEOUT" bash "$SELF" pgo-run "$ver" &
  tpid=$!
  # shellcheck disable=SC2064 # the PID is fixed now
  trap "pgo_interrupted $tpid 130" INT
  # shellcheck disable=SC2064
  trap "pgo_interrupted $tpid 143" TERM
  wait "$tpid" || rc=$?
  trap - INT TERM
  case $rc in
    0) ;;
    3) return 3 ;;
    124|137)
      # Killed: its trap may not have run.
      pgo_cleanup_stale
      [[ ${PHP_BUILD_KEEP_WORK:-0} == 1 ]] || rm -rf "$(pgo_dir "$ver")"
      pgo_fail timeout "the pass took longer than ${PGO_TIMEOUT} s (PHP_BUILD_PGO_TIMEOUT)" ;;
    *)
      # pgo_fail / pgo_skip record every outcome they know (and count the
      # try); a pgo-run that died before (no build, the toolchain, an
      # unexpected error) is recorded here, or the retry cap never applies.
      if [[ $(info_get "$ver" pgo_tries) == "$tries0" ]]; then
        pgo_fail internal "pgo-run exited with status $rc (log: $LOG_DIR/pgo-$ver-*.log)"
      fi
      return "$rc" ;;
  esac
  rc=0; out=$(bash "$SELF" activate-pgo "$ver" 2>&1) || rc=$?
  [[ -n $out ]] && printf '%s\n' "$out" >&2
  # A stop held across the swap ends activate-pgo with 130/143 once the PGO
  # build serves (pgo=1 in the live build.info): passed on, never a failure.
  if (( rc == 130 || rc == 143 )) && [[ $(info_get "$ver" pgo) == 1 ]]; then
    say "PHP $ver: PGO applied to php-fpm; stopped (signal) after the swap"
    exit "$rc"
  fi
  (( rc == 0 )) || pgo_fail activate "$(printf '%s' "$out" | grep -E '^ERROR: ' | tail -n 1 | sed 's/^ERROR: //')"
  say "PHP $ver: PGO applied to php-fpm ($(info_get "$ver" pgo_funcs) functions profiled; $(info_get "$ver" pgo_apps); $(info_get "$ver" pgo_requests) requests answered 2xx); the CLI stays the plain build"
  return 0
}

# INT/TERM during pgo-run: stop it (and wait), clean what a killed run may
# leave, record pgo=skipped:interrupted (no try: always due again) and exit.
pgo_interrupted() { # timeout-pid status
  trap '' INT TERM
  kill -TERM "$1" 2>/dev/null || true
  wait "$1" 2>/dev/null || true
  pgo_cleanup_stale
  [[ ${PHP_BUILD_KEEP_WORK:-0} == 1 ]] || rm -rf "$(pgo_dir "$PGO_VER")"
  rm -rf "$(vdir "$PGO_VER")/staging-pgo"
  pgo_note skipped:interrupted "the pass was interrupted (signal $(( $2 - 128 ))); php-fpm keeps the current build" 0
  say "PHP $PGO_VER: PGO interrupted; php-fpm keeps the current build; the next --optimize runs it again"
  exit "$2"
}

# pgo-run: everything up to ROOT/X.Y/staging-pgo.  Nothing under ROOT/X.Y
# changes here but build.info's pgo fields (pgo_note) and the stage.
cmd_pgo_run() { # X.Y
  local ver=$1 dir P log n targets closed mem out rc funcs total st
  need_root
  PGO_VER=$ver; dir=$(vdir "$ver")
  [[ -f $dir/build.info && -x $dir/sbin/php-fpm && -x $dir/bin/php ]] || die "no build for PHP $ver"
  if [[ $(active_version) != "$ver" ]]; then say "PHP $ver: not the active version; PGO skipped"; return 3; fi
  if ! pgo_enabled; then
    # pgo=1 stays until `check` (stale: pgo 1 -> off) rebuilds the plain php-fpm.
    [[ $(info_get "$ver" pgo) == 1 ]] || info_put "$dir/build.info" pgo off
    say "PHP $ver: PGO off (PHP_PGO=0)"
    return 3
  fi
  if [[ ${PHP_BUILD_PGO_FORCE:-0} != 1 ]] && ! pgo_retry_due "$(info_get "$ver" pgo)" "$(info_get "$ver" pgo_tries)"; then
    say "PHP $ver: PGO not due (pgo=$(info_get "$ver" pgo), tries $(info_get "$ver" pgo_tries))"
    return 3
  fi
  pgo_cleanup_stale
  # The cheap gates first: nothing is built for a host that cannot train.
  targets=$(pgo_targets "$ver")
  if [[ -z $targets ]]; then
    closed=$(pgo_closed)
    [[ -z $closed ]] || pgo_skip noapp "no XenForo/WordPress/Chevereto vhost open to guests (auth or deny all on home page or PHP): $closed"
    pgo_skip noapp "no XenForo, WordPress or Chevereto vhost open to guests yet (the next --optimize after --domain trains; other PHP sites: PHP_BUILD_PGO_GENERIC=1)"
  fi
  [[ -x $NGINX_BIN ]] || pgo_skip nonginx "setup.sh's nginx ($NGINX_BIN) is not installed"
  mem=$(awk '/^MemAvailable:/ { print int($2 / 1024); exit }' "${SETUP_MEMINFO:-/proc/meminfo}" 2>/dev/null) || mem=""
  [[ $mem =~ ^[0-9]+$ ]] || mem=0
  (( mem >= PGO_MIN_MEM_MB )) || pgo_skip memory "${mem} MB available, PGO needs ${PGO_MIN_MEM_MB} MB"
  mkdir -p "$SRC_CACHE" "$LOG_DIR"; chmod 700 "$SRC_CACHE"; chmod 750 "$LOG_DIR"
  out=$( (build_space_check "$SRC_CACHE") 2>&1 ) || pgo_skip disk "$(printf '%s' "$out" | sed 's/^ERROR: //' | tail -n 1)"
  log=$LOG_DIR/pgo-$ver-$(date -u +%Y%m%d-%H%M%S).log
  : > "$log"; chmod 640 "$log"
  build_log_keep "$LOG_DIR" "pgo-$ver-"
  build_deprioritize
  n=$(info_get "$ver" llvm)
  [[ $n =~ ^[0-9]+$ ]] || pgo_fail runtime "build.info names no LLVM version"
  # The profile runtime (libclang-rt-N-dev) joins the recorded toolchain.
  ( llvm_install "$n" "clang-$n" "lld-$n" "llvm-$n" "libclang-rt-$n-dev" ) >>"$log" 2>&1 \
    || pgo_fail runtime "LLVM $n with libclang-rt-$n-dev could not be installed (log: $log)"
  llvm_use_recorded "$n" "clang-$n" "lld-$n" "llvm-$n" >>"$log" 2>&1
  pgo_runtime_probe || pgo_fail runtime "clang $n cannot link and run -fprofile-generate (libclang-rt-$n-dev)"
  P=$(pgo_dir "$ver")
  rm -rf "$P"; install -d -m 700 "$P"
  PGO_P=$P
  trap 'pgo_run_cleanup' EXIT
  trap 'pgo_run_cleanup; exit 143' TERM
  trap 'pgo_run_cleanup; exit 130' INT
  say "PHP $ver: PGO 1/4: instrumented build (log: $log)"
  PHP_BUILD_PGO_MODE=gen PHP_BUILD_LOG_FILE=$log bash "$SELF" pgo-build "$ver" >>"$log" 2>&1 \
    || pgo_fail instr-build "$(pgo_log_reason "$log")"
  say "PHP $ver: PGO 2/4: training (guest crawl of this host's sites, about ${PGO_TRAIN_SECONDS} s)"
  rc=0; pgo_train "$ver" "$P/instr" "$targets" "$P/train" >>"$log" 2>&1 || rc=$?
  (( rc != 4 )) || pgo_skip noanswer "$(pgo_train_why "$P/train")"
  (( rc != 2 )) || pgo_skip thin "$(pgo_train_why "$P/train")"
  (( rc == 0 )) || pgo_fail train "$(pgo_train_why "$P/train")"
  say "PHP $ver: PGO 3/4: merging the profile"
  local -a raws=()
  mapfile -t raws < <(find "$P/train/prof" -name '*.profraw' -size +0 2>/dev/null | sort)
  (( ${#raws[@]} )) || pgo_fail train "no profile written"
  # Before 8.5 the instrumented opcache.so writes its own %m file next to
  # php-fpm's (another module signature): without it OPcache went untrained.
  if [[ -f $P/instr/lib/opcache.so ]] && (( $(printf '%s\n' "${raws[@]##*/}" | sort -u | wc -l) < 2 )); then
    pgo_fail train "the instrumented opcache.so wrote no profile (one module profiled; log: $log)"
  fi
  "$LLVM_BIN/llvm-profdata" merge -o "$P/php.profdata" "${raws[@]}" >>"$log" 2>&1 \
    || pgo_fail merge "llvm-profdata merge failed (log: $log)"
  read -r funcs total < <(pgo_covered "$P/php.profdata") || true
  [[ $funcs =~ ^[0-9]+$ ]] || funcs=0
  printf 'PGO profile: %s of %s functions with counts\n' "$funcs" "${total:-?}" >> "$log"
  (( funcs >= PGO_MIN_FUNCS )) || pgo_skip thin "$funcs of ${total:-?} php-fpm functions profiled (need $PGO_MIN_FUNCS)"
  say "PHP $ver: PGO 4/4: profile-use build ($funcs of ${total:-?} functions profiled)"
  PHP_BUILD_PGO_MODE=use PHP_BUILD_PGO_PROFILE=$P/php.profdata PHP_BUILD_LOG_FILE=$log bash "$SELF" pgo-build "$ver" >>"$log" 2>&1 \
    || pgo_fail use-build "$(pgo_log_reason "$log")"
  st=$dir/staging-pgo
  [[ -f $st/build.info && -x $st/sbin/php-fpm ]] || pgo_fail use-build "the profile-use build staged nothing"
  info_put "$st/build.info" pgo_profile "$(sha256sum "$P/php.profdata" | cut -c1-16)"
  info_put "$st/build.info" pgo_funcs "$funcs/${total:-0}"
  info_put "$st/build.info" pgo_apps "$(pgo_summary_get "$P/train" apps)"
  info_put "$st/build.info" pgo_requests "$(pgo_summary_get "$P/train" requests)"
  info_put "$st/build.info" pgo_seconds "$(pgo_summary_get "$P/train" seconds)"
  install -m 600 "$P/php.profdata" "$st/pgo.profdata"
  say "PHP $ver: PGO build staged in $st"
  return 0
}
# The pass's own leftovers: the temporary stack (pgo_cleanup) and the PGO
# work area; the log stays.
pgo_run_cleanup() {
  pgo_cleanup
  [[ ${PHP_BUILD_KEEP_WORK:-0} == 1 || -z ${PGO_P:-} ]] || rm -rf "${PGO_P:?}"
  return 0
}

cmd_bolt() {
  local ver=$1 secs=${2:-60} dir base work perf p2b bolt samples n oc="" rc
  need_root
  dir=$(vdir "$ver"); base=$dir/sbin/php-fpm.lto
  [[ -x $base ]] || die "no build for PHP $ver: run build"
  unit_runs_build "$ver" || die "php$ver-fpm is not running the build"
  n=$(info_get "$ver" llvm)
  [[ $n =~ ^[0-9]+$ ]] || die "build.info names no LLVM version: rebuild"
  # A working perf (e.g. a provider kernel's own) is used as it is, like the
  # nginx and Valkey passes; only a missing one is installed.
  perf=$(command -v perf || true)
  if [[ -z $perf ]] || ! "$perf" --version >/dev/null 2>&1; then
    ensure_packages linux-tools-common "linux-tools-$(uname -r)" \
      || die "perf is not installable for kernel $(uname -r)"
  fi
  llvm_install "$n" "bolt-$n"
  perf=$(command -v perf) || die "perf not found"
  p2b=$LLVM_BIN/perf2bolt; bolt=$LLVM_BIN/llvm-bolt
  [[ -x $p2b && -x $bolt ]] || die "llvm-bolt/perf2bolt $n not found in $LLVM_BIN"
  # BOLT rewrites the relocated LTO base; the running binary must be that
  # base (not an earlier BOLT output) or the samples would not map.
  if [[ $(info_get "$ver" bolt) == 1 ]]; then
    install_stripped "$base" "$dir/sbin/php-fpm.new"; mv -f "$dir/sbin/php-fpm.new" "$dir/sbin/php-fpm"
    sed -i 's/^bolt=.*/bolt=0/' "$dir/build.info"
    restart_checked "$ver" || die "PHP $ver did not restart on the LTO build"
  fi
  pgrep -f "^php-fpm: (master|pool)" >/dev/null || die "no php-fpm processes to sample"
  mkdir -p "$SRC_CACHE"
  work=$(mktemp -d "$SRC_CACHE/bolt-$ver.XXXXXX")
  WORK_DIR=$work
  [[ ${PHP_BUILD_KEEP_WORK:-0} == 1 ]] || trap 'rm -rf "${WORK_DIR:-}"' EXIT
  # opcache.huge_code_pages stays on while sampling: the samples keep the
  # binary's addresses.
  say "PHP $ver: sampling php-fpm for ${secs}s for BOLT"
  # Branch records (LBR) unless this host has none (bolt_record, 1.22.5):
  # bolt=nolbr / noperf then stop the refresh and the --optimize retry until
  # the next build.
  rc=0; bolt_record "$perf" "$work/perf.data" "$work/perf.log" "$secs" || rc=$?
  case $rc in
    0) ;;
    4) sed -i 's/^bolt=.*/bolt=nolbr/' "$dir/build.info"
       say "PHP $ver: no branch samples on this host (a VM or a CPU without LBR); BOLT skipped until the next build (bolt=nolbr)"
       return 3 ;;
    5) sed -i 's/^bolt=.*/bolt=noperf/' "$dir/build.info"
       say "PHP $ver: perf cannot sample on this host; BOLT skipped until the next build (bolt=noperf)"
       return 3 ;;
    6) return 3 ;;
    *) perf_record_die "$work/perf.log" ;;
  esac
  # perf2bolt fails ("Please rename the input binary", after listing the
  # binaries it did see) when php-fpm took no samples at all: an idle pool,
  # e.g. the post-domain optimize of a fresh install before any application
  # exists (1.22.0 fresh-install test).  That is too little traffic, not an
  # error.
  if ! bolt_run "$p2b" -p "$work/perf.data" -o "$work/php-fpm.fdata" "$base" > "$work/p2b.log" 2>&1; then
    if grep -qE 'Please rename the input binary|no samples|0 out of [0-9]+ functions' "$work/p2b.log"; then
      say "PHP $ver: php-fpm took no samples in ${secs}s: too little traffic, BOLT skipped"
      return 3
    fi
    tail -n 5 "$work/p2b.log" >&2; die "perf2bolt failed"
  fi
  samples=$(awk '/BOLT-INFO: [0-9]+ out of [0-9]+ functions in the binary/ { print $2 }' "$work/p2b.log" | sed -n 1p)
  if [[ ${samples:-0} -lt $BOLT_MIN_FUNCS ]]; then
    say "PHP $ver: ${samples:-0} php-fpm functions profiled in ${secs}s (need $BOLT_MIN_FUNCS): too little traffic, BOLT skipped"
    return 3
  fi
  bolt_run "$bolt" "$base" -o "$work/php-fpm.bolt" -data="$work/php-fpm.fdata" \
    -reorder-blocks=ext-tsp -reorder-functions=cdsort -split-functions \
    -split-all-cold -split-eh -icf > "$work/bolt.log" 2>&1 \
    || { tail -n 5 "$work/bolt.log" >&2; die "llvm-bolt failed"; }
  bolt_stack_check "$work/php-fpm.bolt"
  install_stripped "$work/php-fpm.bolt" "$work/php-fpm.final"
  # Verified as it will run: stripped, with the version's opcache.so.
  [[ -f $dir/lib/opcache.so ]] && oc=$dir/lib/opcache.so
  verify_candidates "$ver" "$work/php-fpm.final" "$dir/bin/php" "$oc" "$(set_norm "$(info_get "$ver" exts)")" "$work" lenient >/dev/null
  install -m 600 "$work/php-fpm.fdata" "$dir/sbin/php-fpm.fdata"
  install -m 755 "$work/php-fpm.final" "$dir/sbin/php-fpm.new"
  mv -f "$dir/sbin/php-fpm.new" "$dir/sbin/php-fpm"
  if ! restart_checked "$ver"; then
    install_stripped "$base" "$dir/sbin/php-fpm.new"; mv -f "$dir/sbin/php-fpm.new" "$dir/sbin/php-fpm"
    restart_checked "$ver" || say "PHP $ver: the LTO build did not start either (systemctl status php$ver-fpm)"
    die "PHP $ver did not start on the BOLT binary; back on the LTO build"
  fi
  sed -i 's/^bolt=.*/bolt=1/' "$dir/build.info"
  say "PHP $ver: BOLT applied ($samples php-fpm functions profiled)"
}

cmd_build_activate() {
  cmd_build "$1"
  cmd_activate "$1"
  refresh_succeeded
  start_if_due "$1"
}

# The refresh path only (setup-php-build@X.Y): after a CPU change where the
# chain gave up (two failed attempts, unit down), the daily refresh sees the
# build as stale (cpu) and rebuilds it; nothing else would start the unit
# until an operator or a reboot did (R13: the refresh retry must recover).
# Same rule as the CPU chain's start: our unit, enabled, the active version.
# `activate` on its own never starts a stopped unit (--upgrade-php relies on
# that: its candidate must stay down until the switch).
start_if_due() { # X.Y
  local ver=$1
  unit_is_ours "$ver" || return 0
  [[ $(active_version) == "$ver" ]] || return 0
  [[ $(systemctl is-enabled "php$ver-fpm" 2>/dev/null || true) == enabled ]] || return 0
  systemctl is-active --quiet "php$ver-fpm" 2>/dev/null && return 0
  say "PHP $ver: php$ver-fpm was down; starting it on the rebuilt build"
  systemctl reset-failed "php$ver-fpm" >/dev/null 2>&1 || true
  systemctl start "php$ver-fpm" || die "PHP $ver: php$ver-fpm did not start on the rebuilt build (systemctl status php$ver-fpm)"
}

# setup-php-build@X.Y.service: build and activate under the lock, the PGO
# pass (1.22.48; it waits for the lock; a failure or skip never fails the
# unit and leaves the plain build serving), release the lock while the new
# workers serve real traffic, then BOLT (which only tries the lock: another
# build in progress skips it until the next refresh).
# cmd_rebuild's build under the lock: status 75 when the version stopped
# being the active one while the rebuild waited for the lock.
rebuild_locked() { # X.Y
  local active
  active=$(active_version)
  if [[ -n $active && $active != "$1" ]]; then
    say "PHP $1: no longer the active version (PHP $active) after the wait for the build lock; rebuild skipped"
    return 75
  fi
  cmd_build_activate "$1"
}

cmd_rebuild() {
  local ver=$1 active
  # The refresh queues only the active version.  A rebuild queued before an
  # --upgrade-php switch runs once the switch released the lock, when its
  # version is the kept, disabled rollback build: nothing to rebuild there
  # (the refresh never rebuilds inactive versions either), and its unit is
  # never started (start_if_due).
  # The check runs again under the lock (rebuild_locked, 1.22.50): a unit
  # that started while the switch held the lock passed it before the switch
  # and then rebuilt, activated and BOLTed the rollback version.
  active=$(active_version)
  if [[ -n $active && $active != "$ver" ]]; then
    say "PHP $ver: not the active version (PHP $active); rebuild skipped"
    return 0
  fi
  local brc=0
  build_lock_run rebuild_locked "$ver" || brc=$?
  (( brc == 75 )) && return 0
  (( brc == 0 )) || exit "$brc"
  local rc=0 left
  # The unit's TimeoutStartSec (lib/php-build.sh, 6h) is a hard stop: the
  # PGO pass runs only when its cap, its lock wait and what follows it (the
  # activation, the BOLT delay, BOLT) still fit; else it stays due for the
  # next --optimize (or the refresh).
  left=$(( ${PHP_BUILD_UNIT_SECONDS:-21600} - SECONDS - PGO_TIMEOUT - 60 - 1800 ))
  if (( left > 0 )); then
    SETUP_BUILD_LOCK_TIMEOUT=$left bash "$SELF" pgo "$ver" || rc=$?
    (( rc == 0 || rc == 3 )) || say "PHP $ver: PGO not applied (status $rc); php-fpm keeps the plain build"
  else
    say "PHP $ver: PGO deferred (the build took $(( SECONDS / 60 )) min of the unit's time); the next --optimize runs it"
  fi
  sleep "${PHP_BUILD_BOLT_DELAY:-600}"
  bash "$SELF" bolt "$ver" "${PHP_BUILD_BOLT_SECONDS:-60}" || true
}

# setup-build-cpu.service's PHP stage: the exact versions build.info names,
# cached sources, the recorded LLVM, no network lookup, no BOLT and no PGO
# (the unit is down until this succeeds; the plain build records pgo=0, so
# the next --optimize, or the daily refresh (any AUTO_UPDATES, 1.22.50), trains again
# while it serves).  The chain starts the unit.
cmd_rebuild_cpu() {
  local ver=$1
  [[ -f $(vdir "$ver")/build.info ]] || die "no PHP $ver build to rebuild"
  # The recorded set too: a set change still pending (exts.want) may need
  # components build.info has no version of; the refresh applies it later.
  PHP_BUILD_EXTS=$(info_get "$ver" exts)
  [[ -n $PHP_BUILD_EXTS ]] || die "build.info of PHP $ver records no extension set: run rebuild"
  BUILD_OFFLINE=1
  cmd_build "$ver" 1
  cmd_activate "$ver"
}

# ExecStartPre of phpX.Y-fpm.service (runs as root before every start).
#  1. A purge or a crash between a purge and setup.sh's re-lay can leave the
#     unit without php-fpm.conf or php.ini (dpkg deletes conffiles whatever
#     they hold): restore every missing managed file from the copy setup.sh
#     keeps in ROOT/X.Y/etc-golden.
#  2. CPU gate: a -march=native build on another CPU may SIGILL.  The unit
#     stays down (operator rule: no generic fallback) and only the serial
#     rebuild chain is started.
#  3. php-fpm -t of the live tree, and no load warnings (FPM_PROBE_INI:
#     startup warnings on the captured stderr, not in php-error.log).
cmd_pre() {
  local ver=$1 dir built now gold e f out
  local -a tf=()
  dir=$(vdir "$ver"); e=$PHP_ETC/$ver; gold=$dir/etc-golden
  [[ -x $dir/sbin/php-fpm && -f $dir/build.info ]] || { say "PHP $ver: no compiled build in $dir"; exit 1; }
  if [[ -d $gold ]] && { [[ ! -f $e/fpm/php-fpm.conf ]] || [[ ! -f $e/fpm/php.ini ]]; }; then
    say "PHP $ver: managed files missing under $e; restoring them from $gold"
    while IFS= read -r f; do
      [[ -e $e/$f ]] && continue
      install -d -m 755 "$(dirname "$e/$f")"
      cp -p "$gold/$f" "$e/$f"
    done < <(cd "$gold" && find . -type f | sed 's|^\./||')
  fi
  built=$(info_get "$ver" cpu); now=$(cpu_fingerprint)
  if ! cpu_fingerprint_matches "$built" "$(info_get "$ver" cpu_info)"; then
    logger -t "$LOG_TAG" "PHP $ver: built for CPU ${built:-unknown}, this CPU is ${now:-unknown}: php$ver-fpm stays down until setup-build-cpu.service rebuilt it" 2>/dev/null || true
    say "PHP $ver: the CPU changed since the build; php$ver-fpm stays down until setup-build-cpu.service has rebuilt it"
    systemctl start --no-block setup-build-cpu.service >/dev/null 2>&1 \
      || say "PHP $ver: setup-build-cpu.service could not be started; run: $0 rebuild-cpu $ver"
    exit 1
  fi
  # /run/php comes from the unit (RuntimeDirectory); the session
  # directories from tmpfiles, re-applied here in case a purge removed them.
  for f in /etc/tmpfiles.d/setup-php.conf /etc/tmpfiles.d/setup-php-pools.conf; do
    [[ -f $f ]] && tf+=("$f")
  done
  if (( ${#tf[@]} )); then systemd-tmpfiles --create "${tf[@]}" >/dev/null 2>&1 || true; fi
  out=$(PHP_INI_SCAN_DIR=$e/fpm/conf.d "$dir/sbin/php-fpm" "${FPM_PROBE_INI[@]}" -t -y "$e/fpm/php-fpm.conf" -c "$e/fpm/php.ini" 2>&1) \
    || { printf '%s\n' "$out" >&2; exit 1; }
  out+=$'\n'$(PHP_INI_SCAN_DIR=$e/fpm/conf.d "$dir/sbin/php-fpm" "${FPM_PROBE_INI[@]}" -c "$e/fpm/php.ini" -m 2>&1 || true)
  if grep -qiE 'unable to load|already loaded|cannot load|PHP (Warning|Fatal)' <<<"$out"; then
    grep -iE 'unable to load|already loaded|cannot load|PHP (Warning|Fatal)' <<<"$out" | head -n 5 >&2 || true
    say "PHP $ver: php-fpm prints load warnings with $e/fpm; refusing to start (fix conf.d, or run setup.sh --optimize)"
    exit 1
  fi
  return 0
}

# 0 when the installed php-fpm exports every pcre2_* symbol its opcache.so
# imports (or there is nothing to check: no opcache.so, no nm); 1 otherwise.
opcache_symbols_ok() { # X.Y
  local d need have
  d=$(vdir "$1")
  [[ -f $d/lib/opcache.so && -f $d/sbin/php-fpm ]] && command -v nm >/dev/null 2>&1 || return 0
  need=$(nm -D --undefined-only "$d/lib/opcache.so" 2>/dev/null | awk '$NF ~ /^pcre2_/ {print $NF}' | sort -u)
  [[ -n $need ]] || return 0
  have=$(nm -D --defined-only "$d/sbin/php-fpm" 2>/dev/null | awk '$NF ~ /^pcre2_/ {print $NF}' | sort -u)
  [[ -z $(comm -23 <(printf '%s\n' "$need") <(printf '%s\n' "$have")) ]]
}

# 0: current (recipe, CPU, extension set and every resolved version); 10:
# stale (the differences are printed); 2: a version could not be looked up.
cmd_check() {
  local ver=$1 name want have stale="" rc=0 recipe bcpu set hset
  [[ -f $(vdir "$ver")/build.info ]] || { echo "no build"; return 10; }
  recipe=$(info_get "$ver" recipe)
  [[ ${recipe:-1} == "$BUILD_RECIPE" ]] || stale+="recipe ${recipe:-1} -> $BUILD_RECIPE, "
  bcpu=$(info_get "$ver" cpu)
  cpu_fingerprint_matches "$bcpu" "$(info_get "$ver" cpu_info)" || stale+="cpu ${bcpu:-none} -> $(cpu_fingerprint), "
  set=$(want_exts "$ver" 2>/dev/null) || { echo "stale: no extension set recorded"; return 10; }
  hset=$(set_norm "$(info_get "$ver" exts)")
  [[ $set == "$hset" ]] || stale+="extensions ${hset// /,} -> ${set// /,}, "
  # The allocator (1.22.5: mimalloc only).  A build that records another one,
  # or none, never matches: it is rebuilt on mimalloc.
  have=$(info_get "$ver" malloc)
  [[ $have == "$MALLOC_IMPL" ]] || stale+="malloc ${have:-none} -> $MALLOC_IMPL, "
  # PGO switched off (PHP_PGO=0) under a PGO build: the plain php-fpm is
  # rebuilt.  Switching it on is no rebuild: the PGO pass is simply due.
  pgo_enabled || [[ $(info_get "$ver" pgo) != 1 ]] || stale+="pgo 1 -> off, "
  # 1.22.72: before 8.5 opcache.so takes PCRE2 from php-fpm.  A php-fpm that
  # does not export what opcache.so needs (PCRE2 10.50 hid a static build's
  # symbols) loads OPcache lazily at best, so it is rebuilt.
  opcache_shared "$ver" && ! opcache_symbols_ok "$ver" && stale+="opcache.so needs PCRE2 symbols php-fpm does not export, "
  while IFS='=' read -r name want; do
    have=$(info_get "$ver" "$name")
    if [[ $want == "?" ]]; then rc=2; continue; fi
    [[ $have == "$want" ]] || stale+="$name ${have:-none} -> $want, "
  done < <(resolve_set "$ver" "$set" 0 || true)
  if [[ -n $stale ]]; then printf 'stale: %s\n' "${stale%, }"; return 10; fi
  if (( rc )); then echo "current as far as known (a version could not be looked up)"; return 2; fi
  echo current
}

active_version() {
  local v=""
  [[ -s $ACTIVE_FILE ]] && v=$(tr -d '[:space:]' < "$ACTIVE_FILE")
  valid_ver "$v" && [[ -x $(vdir "$v")/sbin/php-fpm ]] && printf '%s' "$v"
  return 0
}

# Daily (setup-build-refresh.service, under the build lock): recompute the
# extension set (detection only adds; lib/php-build.sh), then rebuild the
# ACTIVE version in the background when anything is stale.  Inactive
# versions (kept for one --upgrade-php rollback) are never rebuilt here.
cmd_refresh() {
  local ver out rc new old
  # A setup.sh run holds its run lock: --upgrade-php may be switching the
  # active version (it also holds the build lock from the build to the
  # commit), or --optimize is laying /etc/php out.  The chain refresh checks
  # the same; this covers a direct `php-build.sh refresh` (R65).
  if setup_run_active; then
    say "refresh skipped: a setup.sh run is in progress"; return 0
  fi
  ver=$(active_version)
  [[ -n $ver ]] || return 0
  if [[ -f $LIB ]]; then
    new=$(PHP_BUILD_ROOT=$ROOT bash -c '. "$1"; php_build_effective_exts "$2"' _ "$LIB" "$ver" 2>/dev/null || true)
    old=""
    [[ -s $(vdir "$ver")/exts.want ]] && old=$(<"$(vdir "$ver")/exts.want")
    if [[ -n $new && $(set_norm "$new") != "$(set_norm "$old")" ]]; then
      printf '%s\n' "$(set_csv "$new")" > "$(vdir "$ver")/exts.want.new" && mv -f "$(vdir "$ver")/exts.want.new" "$(vdir "$ver")/exts.want"
      say "PHP $ver: extension set is now $(set_csv "$new") (was ${old:-unset}); rebuilding"
    fi
  fi
  rc=0; out=$(cmd_check "$ver") || rc=$?
  if (( rc == 10 )); then
    refresh_backoff_ok "PHP $ver" "$out" || return 0
    refresh_attempt "$out"
    say "PHP $ver: $out; rebuilding in the background (setup-php-build@$ver.service); the running build keeps serving"
    systemctl start --no-block "setup-php-build@$ver.service" 2>/dev/null || true
  elif (( rc == 0 )); then
    retune_ver "$ver"
  fi
  return 0
}

# The daily refresh with AUTO_UPDATES off (build-common.sh
# build_chain_recover, 1.22.50): the active build gets the PGO and BOLT
# passes it still lacks, from its recorded versions (the PGO builds use
# build.info's exact set), with no new release and no extension change.  A
# CPU-change rebuild and --upgrade-php leave pgo=0 bolt=0, and with automatic
# updates off nothing gave them back before the next --optimize.
cmd_retune() {
  local ver
  if setup_run_active; then say "PHP retune skipped: a setup.sh run is in progress"; return 0; fi
  ver=$(active_version)
  [[ -n $ver ]] || return 0
  cpu_fingerprint_matches "$(info_get "$ver" cpu)" "$(info_get "$ver" cpu_info)" || return 0
  retune_ver "$ver"
}

# PGO then BOLT for the serving build of X.Y, each only when due.
retune_ver() { # X.Y
  local ver=$1 prc=1
  # A build whose PGO pass is due (never run, a cheap skip such as
  # no site yet, or a failure under the retry cap) is retried first: the
  # BOLT pass then works on the PGO binary (1.22.48).
  # A training no site answered (skipped:noanswer) waits for --optimize:
  # each try costs an instrumented build.
  if pgo_enabled && [[ $(info_get "$ver" pgo) != skipped:noanswer ]] \
     && pgo_retry_due "$(info_get "$ver" pgo)" "$(info_get "$ver" pgo_tries)" && unit_runs_build "$ver"; then
    prc=0; bash "$SELF" pgo "$ver" || prc=$?
  fi
  # (bolt=nolbr / noperf: this host cannot record the profile; not
  # retried until the next build.)
  # A build that never got its BOLT pass (the pass found the build lock
  # held, or too little traffic) is retried here, as nginx's refresh does.
  # A build pass and an --optimize can each find the other holding the
  # lock.  A PGO build this refresh has just activated restarted
  # php-fpm: its workers have served no real traffic yet (cmd_rebuild waits
  # PHP_BUILD_BOLT_DELAY for that), so its BOLT pass waits for the next
  # refresh or --optimize.
  if (( prc == 0 )); then
    say "PHP $ver: BOLT waits for the next refresh (the PGO build has just started serving)"
  elif bolt_retry_due "$(info_get "$ver" bolt)" && unit_runs_build "$ver"; then
    bash "$SELF" bolt "$ver" 60 || true
  fi
  return 0
}

cmd_status() {
  local ver d cpu
  for d in "$ROOT"/*/build.info; do
    [[ -f $d ]] || continue
    ver=${d#"$ROOT"/}; ver=${ver%/build.info}
    valid_ver "$ver" || continue
    [[ -n ${1:-} && $1 != "$ver" ]] && continue
    cpu=match; cpu_fingerprint_matches "$(info_get "$ver" cpu)" "$(info_get "$ver" cpu_info)" || cpu=CHANGED
    printf 'PHP %s: build %s (clang %s, recipe %s), pgo=%s, bolt=%s, jit=%s, cpu=%s, running=%s, active=%s, exts=%s\n' "$ver" \
      "$(info_get "$ver" version)" "$(info_get "$ver" llvm)" "$(info_get "$ver" recipe)" \
      "$(info_get "$ver" pgo)" "$(info_get "$ver" bolt)" \
      "$(info_get "$ver" jit)" "$cpu" "$(unit_runs_build "$ver" && echo yes || echo no)" \
      "$([[ $(active_version) == "$ver" ]] && echo yes || echo no)" "$(info_get "$ver" exts)"
  done
}

SELF=$(readlink -f "${BASH_SOURCE[0]}")

main() {
  local cmd=${1:-} ver=${2:-} rc v
  case $cmd in
    build|bolt|rebuild|rebuild-cpu|check|versions|activate|remove|pre|release|pgo|pgo-run|pgo-build|activate-pgo|pgo-targets)
      valid_ver "$ver" || die "usage: $0 $cmd X.Y" ;;
  esac
  case $cmd in
    build)       build_lock_run cmd_build "$ver" ;;
    activate)    build_lock_run cmd_activate "$ver" ;;
    bolt)        # Never waits for the lock.  Re-executed as its own process
                 # so errexit stays in force inside (a function called on the
                 # left of || runs without it).
                 if [[ ${SETUP_BUILD_LOCK_HELD:-0} == 1 ]]; then cmd_bolt "$ver" "${3:-60}"; return; fi
                 rc=0; build_lock_try bash "$SELF" bolt "$ver" "${3:-60}" || rc=$?
                 if (( rc == 75 )); then say "PHP $ver: BOLT skipped: build lock held"; return 3; fi
                 return "$rc" ;;
    rebuild)     cmd_rebuild "$ver" ;;
    pgo)         cmd_pgo "$ver" ;;
    pgo-targets) pgo_targets "$ver" ;;
    # Internal steps of `pgo` (each its own process, so errexit holds).
    pgo-run)     [[ ${SETUP_BUILD_LOCK_HELD:-0} == 1 ]] || die "internal: run pgo"
                 cmd_pgo_run "$ver" ;;
    pgo-build)   [[ ${SETUP_BUILD_LOCK_HELD:-0} == 1 ]] || die "internal: run pgo"
                 [[ ${PHP_BUILD_PGO_MODE:-} == gen || ${PHP_BUILD_PGO_MODE:-} == use ]] || die "internal: pgo-build needs PHP_BUILD_PGO_MODE=gen|use"
                 # The exact recorded versions and set of the serving build.
                 PHP_BUILD_EXTS=$(info_get "$ver" exts)
                 [[ -n $PHP_BUILD_EXTS ]] || die "build.info of PHP $ver records no extension set"
                 cmd_build "$ver" 1 ;;
    activate-pgo) [[ ${SETUP_BUILD_LOCK_HELD:-0} == 1 ]] || die "internal: run pgo"
                 cmd_activate_pgo "$ver" ;;
    rebuild-cpu) build_lock_run cmd_rebuild_cpu "$ver" ;;
    check)       cmd_check "$ver" ;;
    versions)    resolve_set "$ver" "$(want_exts "$ver")" 0 ;;
    series)      v=$(php_newest_release) || true; [[ -n ${v:-} ]] && printf '%s\n' "${v%.*}" ;;
    release)     v=$(latest_of php "$ver") || true; [[ ${v:-} =~ ^${ver//./\\.}\.[0-9]+$ ]] && printf '%s\n' "$v"; return 0 ;;
    pre)         cmd_pre "$ver" ;;
    refresh)     need_root; cmd_refresh ;;
    retune)      need_root; cmd_retune ;;
    status)      cmd_status "${2:-}" ;;
    remove)      need_root; rm -rf "${ROOT:?}/${ver:?}" ;;
    *) awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; exit 2 ;;
  esac
}

if [[ ${PHP_BUILD_SOURCE_ONLY:-0} != 1 ]]; then
  main "$@"
fi
