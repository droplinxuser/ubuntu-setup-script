#!/usr/bin/env bash
# Unit tests for the 1.22.0 glue in setup.sh and lib/*.sh: the removed CLI
# options, --php ext= validation, the 4 GB memory gate,
# the diagnostics web tree, the cron web tree and legacy strip, the absolute PHP CLI in cron lines, the apt pin cleanup of
# --purge, distro nginx clearing and the 1.21-state guard.
# No root, no services and no system changes are required: every function
# that would touch the host runs in a subshell with stubs, and scratch data
# stays under /tmp.
# Usage: bash tests/unit/t-glue.sh
# The suites assign globals (ENABLED/OPT/...) that the sourced helpers read;
# ShellCheck cannot follow that across the source boundary.  The stubs are
# called indirectly by the functions under test.
# shellcheck disable=SC2034,SC2317,SC2329
set -Eeuo pipefail

# tests/test-tuning.sh sources every unit file in a subshell after it has
# sourced setup.sh itself: setup.sh cannot be sourced twice (its readonly
# SCRIPT_* variables) and the suite's stubs would leak into these checks.
# Run this file in a fresh shell instead; its output and status are what
# the caller collects.
if [[ -n ${SCRIPT_VERSION:-} ]]; then
  exec bash "${BASH_SOURCE[0]}"
fi

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
PASS=0
FAIL=0
TMP=$(mktemp -d /tmp/setup-test-glue.XXXXXX)
# The tests do not remove TMP: a failed run stays inspectable and /tmp
# expires it.

export SETUP_TEST_SOURCE_ONLY=1
export SETUP_STATE_DIR="$TMP/state"
# A stale operator export must not change what the sourced helpers see.
unset SETUP_MEM_TOTAL_MB
# shellcheck disable=SC1090,SC1091
source "$ROOT/setup.sh"
# setup.sh installs an ERR trap for production diagnostics; these tests
# exercise failure paths on purpose.
trap - ERR

t_pass() { PASS=$((PASS + 1)); printf 'PASS  %s\n' "$*"; }
t_fail() {
  FAIL=$((FAIL + 1))
  printf 'FAIL  %s\n' "$*"
  printf '::error file=tests/unit/t-glue.sh,title=Glue test failed::%s\n' "$*"
}
check() {
  local desc=$1
  shift
  if "$@"; then t_pass "$desc"; else t_fail "$desc"; fi
}
not() { ! "$@"; }
# q CMD...: run CMD in a subshell with its output discarded.  A die() inside
# exits that subshell only, never the test.
q() { ( "$@" ) >/dev/null 2>&1; }
has() { [[ $1 == *"$2"* ]]; }
lacks() { [[ $1 != *"$2"* ]]; }

# ---------------------------------------------------------------------------
# --nginx
# ---------------------------------------------------------------------------
parse_probe() ( # ARGS... -> warnings, then nginx=<0|1>
  ENABLED=()
  OPT=()
  parse_args "$@"
  printf 'nginx=%s\n' "${ENABLED[nginx]:-0}"
)
out=$(parse_probe --basic --nginx 2>&1) || true
check "--nginx enables nginx" has "$out" "nginx=1"

# ---------------------------------------------------------------------------
# --php ext=LIST
# ---------------------------------------------------------------------------
check "ext=intl,gmp is accepted" q php_ext_validate intl,gmp
check "ext= names are case-insensitive" q php_ext_validate INTL
check "ext=none clears the list" q php_ext_validate none
check "ext=-intl drops an added extension" q php_ext_validate -intl
check "an empty ext= is refused" not q php_ext_validate ""
check "ext=none cannot be combined with names" not q php_ext_validate none,intl
check "ext= refuses a file name" not q php_ext_validate intl.so
check "ext= refuses shell metacharacters" not q php_ext_validate 'intl;id'
check "ext= refuses an extension the build cannot compile" not q php_ext_validate oci8
out=$( ( php_ext_validate oci8 ) 2>&1 ) || true
check "the refusal names the buildable list" has "$out" "buildable:"
check "kv_set refuses an empty --php ext=" not q kv_set php ext ""
ext_apply_probe() ( # DRY_RUN EXT -> number of php_build_ext_option calls
  local n=0
  php_build_ext_option() { n=$((n + 1)); return 0; }
  DRY_RUN=$1
  OPT=()
  # shellcheck disable=SC2154  # OPT is lib's associative array (keys are strings)
  [[ -n $2 ]] && OPT[php.ext]=$2
  PHP_EXT_REQUEST_APPLIED=0
  php_ext_request_apply
  php_ext_request_apply
  printf '%s' "$n"
)
check "php_ext_request_apply records ext= once per run" test "$(ext_apply_probe 0 intl)" = 1
check "php_ext_request_apply records nothing in a dry run" test "$(ext_apply_probe 1 intl)" = 0
check "php_ext_request_apply is a no-op without ext=" test "$(ext_apply_probe 0 '')" = 0
check "install_php applies --php ext= before the build" \
  bash -c 'sed -n "/^install_php()/,/^}/p" "$1" | grep -q php_ext_request_apply' _ "$ROOT/lib/services.sh"

# first_line FILE FUNC REGEX: line (within FUNC's body) of the first code
# line matching REGEX, or 0.  Comment lines are skipped.
first_line() {
  sed -n "/^$2()/,/^}/p" "$1" \
    | awk -v re="$3" '!f && !/^[[:space:]]*#/ && $0 ~ re { print NR; f = 1 } END { if (!f) print 0 }'
}
before() { # FILE FUNC REGEX_A REGEX_B: A is present and comes before B
  local a b
  a=$(first_line "$1" "$2" "$3")
  b=$(first_line "$1" "$2" "$4")
  (( a > 0 && b > 0 && a < b ))
}
check "install_php records ext= before it lists the apps and builds" \
  before "$ROOT/lib/services.sh" install_php '^[[:space:]]+php_ext_request_apply' 'php_build_ensure "[$]ver"'
check "php_build_ensure applies ext= before it computes the extension set" \
  before "$ROOT/lib/php-build.sh" php_build_ensure 'php_ext_request_apply' 'php_build_effective_exts'

# ---------------------------------------------------------------------------
# Memory gate (section 7, R39)
# ---------------------------------------------------------------------------
gate() ( # DRY_RUN SOURCE_ONLY MEM SERVICE -> rc of mem_gate_allows
  DRY_RUN=$1
  SETUP_TEST_SOURCE_ONLY=$2
  SETUP_MEM_TOTAL_MB=$3
  mem_total_mb() { printf '16384'; }
  mem_gate_allows "$4"
)
klass() ( # DRY_RUN SOURCE_ONLY MEM -> mem_class_mb
  DRY_RUN=$1
  SETUP_TEST_SOURCE_ONLY=$2
  SETUP_MEM_TOTAL_MB=$3
  mem_total_mb() { printf '16384'; }
  mem_class_mb
)
check "SETUP_MEM_TOTAL_MB is honoured in a dry run" test "$(klass 1 0 2048)" = 2048
check "SETUP_MEM_TOTAL_MB is honoured in source-only test mode" test "$(klass 0 1 2048)" = 2048
if grep -qE '^MemTotal:[[:space:]]+[1-9]' /proc/meminfo 2>/dev/null; then
  check "SETUP_MEM_TOTAL_MB is ignored in a real run" test "$(klass 0 0 2048)" = 16384
  check "a malformed SETUP_MEM_TOTAL_MB falls back to the host" test "$(klass 1 0 2g)" = 16384
fi
check "mem_override_allowed is false outside dry run and tests" \
  not bash -c 'DRY_RUN=0 SETUP_TEST_SOURCE_ONLY=0; '"$(declare -f mem_override_allowed)"'; mem_override_allowed'
check "nginx is allowed below the 4 GB class" gate 1 0 1024 nginx
check "basic is allowed below the 4 GB class" gate 1 0 1024 basic
check "others is allowed below the 4 GB class" gate 1 0 1024 others
check "a domain is allowed below the 4 GB class" gate 1 0 1024 domain
check "PHP is refused at 3499 MB" not gate 1 0 3499 php
check "Valkey is refused at 3499 MB" not gate 1 0 3499 valkey
check "MariaDB is refused at 3499 MB" not gate 1 0 3499 mariadb
check "Elasticsearch is refused at 3499 MB" not gate 1 0 3499 elastic
check "an unknown service fails safe below the class" not gate 1 0 2048 newthing
check "PHP is allowed at 3500 MB (the 4 GB class)" gate 1 0 3500 php
check "Valkey is allowed at 3500 MB" gate 1 0 3500 valkey
check "an unreadable memory class (0) allows" \
  bash -c "$(declare -f mem_gate_allows); MEM_GATE_MIN_MB=3500; mem_class_mb() { printf 0; }; mem_gate_allows php"
check "basic sites need no PHP" not domain_app_needs_php basic
check "node sites need no PHP" not domain_app_needs_php node
check "pingvin sites need no PHP" not domain_app_needs_php pingvin
check "WordPress sites need PHP" domain_app_needs_php wordpress
check "XenForo sites need PHP" domain_app_needs_php xf
out=$( ( DRY_RUN=1; SETUP_MEM_TOTAL_MB=2048; mem_gate_reason ) 2>&1 ) || true
check "the refusal names the measured class and the rule" has "$out" "2048 MB RAM, below the 4 GB class (3500 MB)"
check "validate_all warns that SETUP_MEM_TOTAL_MB is ignored outside --dry-run" \
  bash -c 'sed -n "/^validate_all()/,/^}/p" "$1" | grep -q "SETUP_MEM_TOTAL_MB is ignored outside --dry-run"' \
  _ "$ROOT/lib/validate.sh"
# One definition of the gate: lib/optimize.sh lost its fallback copies, whose
# allow list and override rule differed from lib/validate.sh.
for fn in mem_class_mb mem_gate_allows mem_override_allowed; do
  n=$(cat "$ROOT/setup.sh" "$ROOT"/lib/*.sh | grep -cE "^[[:space:]]*${fn}\(\)" || true)
  check "${fn} is defined once (lib/validate.sh)" test "$n" = 1
done
check "the 4 GB class is 3500 MB" test "$MEM_GATE_MIN_MB" = 3500

# ---------------------------------------------------------------------------
# The diagnostics web tree and binary
# ---------------------------------------------------------------------------
WSS_DIR="$TMP/wss"
mkdir -p "$WSS_DIR"
check "diagnostics: the web tree is /etc/nginx" test "$(diag_web_etc)" = /etc/nginx
printf '#!/bin/sh\nexit 0\n' > "$WSS_DIR/nginx"
chmod +x "$WSS_DIR/nginx"
check "diagnostics: the compiled nginx binary is reported" \
  test "$(NGINX_BIN="$WSS_DIR/nginx" diag_web_bin)" = "$WSS_DIR/nginx"

# ---------------------------------------------------------------------------
# The 1.21-state guard (legacy_121_reason, validate_all)
# ---------------------------------------------------------------------------
# Each case runs in a fresh shell with its own STATE_DIR (STATE_DIR is
# readonly once setup.sh is sourced), a fixture root for the host paths and
# dpkg-query/systemctl stand-ins that print the case's files.
L121="$TMP/l121"
mkdir -p "$L121/bin"
printf '#!/bin/sh\ncat "$L121_DPKG_OUT" 2>/dev/null\nexit 0\n' > "$L121/bin/dpkg"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" > "$L121_SCTL_ARGS"\ncat "$L121_SCTL_OUT" 2>/dev/null\nexit 0\n' > "$L121/bin/sctl"
chmod +x "$L121/bin/dpkg" "$L121/bin/sctl"
# l121 CASE [managed|unmanaged] -> "rc=N REPLY", warnings included.
# A managed case has a STATE_DIR; the fixture root never has a tuning file.
l121() {
  local c="$L121/$1"
  mkdir -p "$c/root"
  [[ ${2:-managed} == managed ]] && mkdir -p "$c/state"
  env -u SETUP_LEGACY_121_CHECK SETUP_TEST_SOURCE_ONLY=1 SETUP_STATE_DIR="$c/state" \
    SETUP_LEGACY_121_ROOT="$c/root" SETUP_LEGACY_121_DPKG="$L121/bin/dpkg" \
    SETUP_LEGACY_121_SYSTEMCTL="$L121/bin/sctl" L121_DPKG_OUT="$c/dpkg" \
    L121_SCTL_OUT="$c/sctl" L121_SCTL_ARGS="$c/sctl.args" ${L121_ENV:-} \
    bash -c 'source "$1" >/dev/null 2>&1
             trap - ERR
             rc=0
             legacy_121_reason 2>&1 || rc=$?
             printf "rc=%s %s\n" "$rc" "$REPLY"' _ "$ROOT/setup.sh"
}
l121_case() { # CASE FILE CONTENT: one fixture file under the case directory
  mkdir -p "$(dirname "$L121/$1/$2")"
  printf '%b' "$3" > "$L121/$1/$2"
}
check "1.21 guard: a clean managed host passes" test "$(l121 clean)" = "rc=1 "
l121_case finished state/migrate-1.22 'complete=1\ncomplete\nnginx=done\n'
check "1.21 guard: a finished migration passes" test "$(l121 finished)" = "rc=1 "
l121_case unfinished state/migrate-1.22 'complete=0\nnginx=done\n'
check "1.21 guard: a state file without complete=1 refuses" \
  has "$(l121 unfinished)" "rc=0 unfinished 1.22 migration ($L121/unfinished/state/migrate-1.22)"
l121_case inflight state/migrate-1.22 'complete=1\ninflight=php-8.3\n'
check "1.21 guard: an inflight= line refuses" has "$(l121 inflight)" "rc=0 unfinished 1.22 migration"
l121_case policy root/usr/sbin/policy-rc.d '#!/bin/sh\n# setup.sh-1.22 migrate policy-rc.d\nexit 101\n'
check "1.21 guard: the migration policy-rc.d refuses" \
  test "$(l121 policy)" = "rc=0 migration policy-rc.d left in place"
l121_case policy-other root/usr/sbin/policy-rc.d '#!/bin/sh\nexit 101\n'
check "1.21 guard: an operator policy-rc.d passes" test "$(l121 policy-other)" = "rc=1 "
L121_TRIGGERS=(etc/apt/apt.conf.d/99setup-{php-fpm,angie,valkey}-build
  etc/systemd/system/setup-{angie-build,angie-build-refresh,php-fpm-build-refresh,valkey-build-refresh}.{service,timer}
  etc/systemd/system/setup-php-fpm-build@8.3.service
  etc/systemd/system/{nginx,valkey-server,php8.3-fpm}.service.d/zz-setup-build.conf
  usr/bin/php8.3.sury)
i=0
for p in "${L121_TRIGGERS[@]}"; do
  i=$((i + 1))
  l121_case "trigger-$i" "root/$p" ''
  check "1.21 guard: the 1.21 trigger /$p refuses" test "$(l121 "trigger-$i")" = "rc=0 1.21 build trigger /$p"
done
l121_case clang root/usr/local/lib/setup-php/8.3/build.info 'version=8.3.20\nmode=clang\n'
check "1.21 guard: a 1.21 mode=clang PHP build refuses" \
  test "$(l121 clang)" = "rc=0 1.21 build trigger /usr/local/lib/setup-php/8.3/build.info"
l121_case build root/usr/local/lib/setup-php/8.3/build.info 'version=8.3.20\nmalloc=mimalloc\n'
check "1.21 guard: a 1.22 PHP build passes" test "$(l121 build)" = "rc=1 "
l121_case unmanaged-trigger root/etc/apt/apt.conf.d/99setup-valkey-build ''
check "1.21 guard: trigger files are not checked on an unmanaged host" \
  test "$(l121 unmanaged-trigger unmanaged)" = "rc=1 "
# The dpkg stand-in lines are "STATUS PACKAGE [VERSION]".  A package that
# serves with no migration state file refuses only with 1.21 evidence (a
# Sury version, keyring or apt source, or /etc/angie): every run creates
# STATE_DIR, so a fresh 1.22 host is "managed" too.
L121_SURY='8.3.14-1+ubuntu24.04.1+deb.sury.org+1'
l121_case serving dpkg "ii  php8.3-fpm ${L121_SURY}\nii  php8.3-common ${L121_SURY}\n"
l121_case serving sctl 'Id=php8.3-fpm.service\nActiveState=active\nFragmentPath=/lib/systemd/system/php8.3-fpm.service\n'
check "1.21 guard: a serving package php-fpm refuses" test "$(l121 serving)" = "rc=0 php8.3-fpm package is serving"
check "1.21 guard: systemctl is asked about the installed package units" \
  grep -qx 'show -p Id,ActiveState,FragmentPath php8.3-fpm.service' "$L121/serving/sctl.args"
l121_case fresh-ubuntu dpkg 'ii  php8.3-fpm 8.3.6-0ubuntu0.24.04.5\nii  php8.3-common 8.3.6-0ubuntu0.24.04.5\n'
l121_case fresh-ubuntu sctl 'Id=php8.3-fpm.service\nActiveState=active\nFragmentPath=/usr/lib/systemd/system/php8.3-fpm.service\n'
out=$(l121 fresh-ubuntu)
check "1.21 guard: a fresh managed host with an Ubuntu php-fpm serving passes" has "$out" "rc=1 "
check "1.21 guard: the Ubuntu php-fpm gets the not-tuned warning" \
  has "$out" "package(s) php8.3-fpm serve on a host with no 1.21 state"
l121_case fresh-sury dpkg "ii  php8.3-fpm ${L121_SURY}\n"
l121_case fresh-sury sctl 'Id=php8.3-fpm.service\nActiveState=active\nFragmentPath=/usr/lib/systemd/system/php8.3-fpm.service\n'
check "1.21 guard: a Sury php-fpm serving without a state file refuses" \
  test "$(l121 fresh-sury)" = "rc=0 php8.3-fpm package is serving"
l121_case fresh-redis dpkg 'ii  redis-server 5:7.0.15-1ubuntu0.24.04.1\n'
l121_case fresh-redis sctl 'Id=redis-server.service\nActiveState=active\nFragmentPath=/usr/lib/systemd/system/redis-server.service\n'
check "1.21 guard: a distro redis-server serving on a fresh managed host passes" \
  has "$(l121 fresh-redis)" "rc=1 "
l121_case sury-source dpkg 'ii  redis-server 5:7.0.15-1ubuntu0.24.04.1\n'
l121_case sury-source sctl 'Id=redis-server.service\nActiveState=active\nFragmentPath=/usr/lib/systemd/system/redis-server.service\n'
l121_case sury-source root/etc/apt/sources.list.d/php.sources 'Types: deb\nURIs: https://packages.sury.org/php/\n'
check "1.21 guard: the Sury apt source is 1.21 evidence" \
  test "$(l121 sury-source)" = "rc=0 redis-server package is serving"
l121_case angie-tree dpkg 'ii  valkey-server 8.0.2+dfsg1-1ubuntu1\n'
l121_case angie-tree sctl 'Id=valkey-server.service\nActiveState=active\nFragmentPath=/usr/lib/systemd/system/valkey-server.service\n'
mkdir -p "$L121/angie-tree/root/etc/angie"
check "1.21 guard: /etc/angie is 1.21 evidence" \
  test "$(l121 angie-tree)" = "rc=0 valkey-server package is serving"
l121_case serving-second dpkg 'ii  php8.1-fpm\nii  debsuryorg-archive-keyring 2024.02.05\nhi  redis-server\n'
l121_case serving-second sctl 'Id=php8.1-fpm.service\nActiveState=inactive\nFragmentPath=/lib/systemd/system/php8.1-fpm.service\n\nId=redis-server.service\nActiveState=activating\nFragmentPath=/usr/lib/systemd/system/redis-server.service\n'
check "1.21 guard: each unit block maps to its package" \
  test "$(l121 serving-second)" = "rc=0 redis-server package is serving"
l121_case angie dpkg 'ii  angie\n'
l121_case angie sctl 'Id=angie.service\nActiveState=active\nFragmentPath=/etc/systemd/system/angie.service\n'
l121_case angie root/etc/angie/angie.conf ''
check "1.21 guard: an active Angie with /etc/angie/angie.conf refuses" \
  test "$(l121 angie)" = "rc=0 angie package is serving"
l121_case held dpkg 'hi  valkey-server\nii  php8.3-fpm\n'
l121_case held sctl 'Id=valkey-server.service\nActiveState=active\nFragmentPath=/etc/systemd/system/valkey-server.service\n\nId=php8.3-fpm.service\nActiveState=inactive\nFragmentPath=/lib/systemd/system/php8.3-fpm.service\n'
out=$(l121 held)
check "1.21 guard: held, inert packages pass" has "$out" "rc=1 "
check "1.21 guard: held, inert packages get one warning" \
  has "$out" "package(s) valkey-server php8.3-fpm stay installed but do not serve"
check "1.21 guard: the warning never advises a purge" lacks "$out" "apt-get purge php"
# A finished migration may leave a package serving (refused-mem, refused:*):
# v1.22.35 cannot change that, so the host passes with a warning.  Angie
# still refuses.
l121_case refused-mem state/migrate-1.22 'complete=1\ncomplete\nphp-8.1=refused-mem\nredis=refused-mem\n'
l121_case refused-mem dpkg 'ii  php8.1-fpm\nii  redis-server\n'
l121_case refused-mem sctl 'Id=php8.1-fpm.service\nActiveState=active\nFragmentPath=/lib/systemd/system/php8.1-fpm.service\n\nId=redis-server.service\nActiveState=active\nFragmentPath=/lib/systemd/system/redis-server.service\n'
out=$(l121 refused-mem)
check "1.21 guard: a finished migration with a package left serving passes" has "$out" "rc=1 "
check "1.21 guard: a package the finished migration left serving is named" \
  has "$out" "package(s) php8.1-fpm redis-server still serve, as the finished 1.22 migration left them"
l121_case refused-angie state/migrate-1.22 'complete=1\ncomplete\nnginx=blocked:x\n'
l121_case refused-angie dpkg 'ii  redis-server\nii  angie\n'
l121_case refused-angie sctl 'Id=redis-server.service\nActiveState=active\nFragmentPath=/lib/systemd/system/redis-server.service\n\nId=angie.service\nActiveState=active\nFragmentPath=/lib/systemd/system/angie.service\n'
check "1.21 guard: Angie serving refuses even after a finished migration" \
  test "$(l121 refused-angie)" = "rc=0 angie package is serving"
l121_case masked dpkg 'hi  redis-server\n'
l121_case masked sctl 'Id=redis-server.service\nActiveState=inactive\nFragmentPath=/dev/null\n'
check "1.21 guard: a masked redis-server passes" has "$(l121 masked)" "rc=1 "
l121_case config-files dpkg 'rc  angie\n'
check "1.21 guard: a config-files package is ignored" test "$(l121 config-files)" = "rc=1 "
check "1.21 guard: no installed package, no systemctl call" not test -e "$L121/config-files/sctl.args"
l121_case foreign dpkg 'ii  php8.3-fpm\n'
l121_case foreign sctl 'Id=php8.3-fpm.service\nActiveState=active\nFragmentPath=/usr/lib/systemd/system/php8.3-fpm.service\n'
check "1.21 guard: an unmanaged host with a serving php-fpm is left to the installers" \
  test "$(l121 foreign unmanaged)" = "rc=1 "
l121_case foreign-angie dpkg 'ii  angie\n'
l121_case foreign-angie sctl 'Id=angie.service\nActiveState=active\nFragmentPath=/lib/systemd/system/angie.service\n'
check "1.21 guard: an unmanaged host with a serving Angie gets the variant" \
  test "$(l121 foreign-angie unmanaged)" = "rc=2 a packaged angie is serving; this script installs its own nginx build, remove the package first"
l121_case foreign-inert dpkg 'ii  php8.3-fpm\n'
l121_case foreign-inert sctl 'Id=php8.3-fpm.service\nActiveState=inactive\nFragmentPath=/usr/lib/systemd/system/php8.3-fpm.service\n'
check "1.21 guard: an unmanaged host with an inert package passes silently" \
  test "$(l121 foreign-inert unmanaged)" = "rc=1 "
l121_case off state/migrate-1.22 'complete=0\n'
check "1.21 guard: SETUP_LEGACY_121_CHECK=0 skips every check" \
  test "$(L121_ENV=SETUP_LEGACY_121_CHECK=0 l121 off)" = "rc=1 "
# validate_all: --purge and --diagnostics never call the guard; every other
# mode stops with the one message (tests/test-dry-run-matrix.sh has a row
# per mode).
l121_run() {
  ( cd "$TMP" && env -u SETUP_TEST_SOURCE_ONLY -u SETUP_LEGACY_121_CHECK \
      SETUP_STATE_DIR="$L121/unfinished/state" bash "$ROOT/setup.sh" "$@" 2>&1 )
}
rc=0; out=$(l121_run --dry-run --purge nginx) || rc=$?
check "1.21 guard: --purge is not refused" test "$rc" = 0
check "1.21 guard: --purge does not run the guard" lacks "$out" "1.21 state"
rc=0; out=$(l121_run --dry-run --diagnostics) || rc=$?
check "1.21 guard: --diagnostics is not refused" test "$rc" = 0
check "1.21 guard: --diagnostics does not run the guard" lacks "$out" "1.21 state"
rc=0; out=$(l121_run --dry-run --optimize) || rc=$?
check "1.21 guard: --optimize is refused" test "$rc" != 0
check "1.21 guard: the refusal is the one message" has "$out" \
  "This host is still in a setup.sh 1.21 state (unfinished 1.22 migration ($L121/unfinished/state/migrate-1.22)). Run setup.sh v1.22.35 --optimize first (git checkout v1.22.35); that release carries the one-time migration. Nothing was changed."

# ---------------------------------------------------------------------------
# Cron: gate, legacy strip, absolute PHP CLI
# ---------------------------------------------------------------------------
cwe() ( # CNC(0|1) -> cron_web_etc output, rc as the last line
  CNC=$1
  cron_nginx_configured() { (( CNC )); }
  local rc=0
  cron_web_etc || rc=$?
  printf '\nrc=%s' "$rc"
)
check "cron: a configured nginx serves /etc/nginx" test "$(cwe 1)" = $'/etc/nginx\nrc=0'
check "cron: no configured nginx means no web jobs" test "$(cwe 0)" = $'\nrc=1'
check "cron: cron_nginx_configured asks no package database" \
  bash -c 'sed -n "/^cron_nginx_configured()/,/^}/p" "$1" | grep -qE "pkg_ok|dpkg" && exit 1; exit 0' _ "$ROOT/lib/util.sh"
check "cron: NGINX_BIN missing is not configured" \
  not bash -c "NGINX_BIN=$WSS_DIR/missing; $(declare -f cron_nginx_configured); cron_nginx_configured"

STRIP_IN=$(cat <<'EOF'
2 1 * * * /etc/nginx/scripts/cloudflare.sh >/dev/null 2>&1
0 0 * * * /usr/bin/find /var/www -mindepth 1 -exec chown www-data:www-data {} +
4 4 4 * * /usr/bin/mariadb-check -Aas
15 2 * * * /usr/local/bin/operator-job.sh
EOF
)
STRIP_OUT=$(printf '%s\n' "$STRIP_IN" | cron_strip_legacy_jobs)
check "cron strip keeps /etc/nginx/scripts/cloudflare.sh" has "$STRIP_OUT" "/etc/nginx/scripts/cloudflare.sh"
check "cron strip drops a find chown outside the block" lacks "$STRIP_OUT" "/usr/bin/find /var/www"
check "cron strip drops a mariadb-check line outside the block" lacks "$STRIP_OUT" "mariadb-check"
check "cron strip keeps an operator job" has "$STRIP_OUT" "/usr/local/bin/operator-job.sh"
STRIP_IN=$(cat <<'EOF'
0 0 * * * /usr/bin/find /var/www -mindepth 1 -exec chown www-data:www-data {} \;
3 3 * * * /usr/local/bin/mysqlbkup.sh 1>> /var/www/logs/mariadb/backup.log 2>&1
3 3 * * * /usr/bin/nice -n 10 /usr/bin/ionice -c2 -n7 /usr/local/bin/mysqlbkup.sh 1>> /var/www/logs/mariadb/backup-niced.log 2>&1
3 4 * * * /usr/local/bin/mysqlbkup.sh && rsync -a /srv/dump backup-a.example:
4 4 4 * * /usr/bin/mariadb-check -Aas | mail root
# 4 4 4 * * /usr/bin/mariadb-check -Aas
15 2 * * * /usr/local/bin/operator-job.sh; /usr/bin/find /var/www -exec chown a {} \;
EOF
)
STRIP_OUT=$(printf '%s\n' "$STRIP_IN" | cron_strip_legacy_jobs)
check "cron strip drops a bare find -exec ... \\; chown" lacks "$STRIP_OUT" "www-data:www-data {} \\;"
check "cron strip drops a bare mysqlbkup.sh with redirects" lacks "$STRIP_OUT" "backup.log"
check "cron strip drops a copied 1.22.87 low-priority backup line" lacks "$STRIP_OUT" "backup-niced.log"
check "cron strip keeps an operator's chained mysqlbkup.sh" has "$STRIP_OUT" "mysqlbkup.sh && rsync"
check "cron strip keeps a piped mariadb-check" has "$STRIP_OUT" "-Aas | mail root"
check "cron strip keeps a commented line" has "$STRIP_OUT" "# 4 4 4 * * /usr/bin/mariadb-check"
check "cron strip keeps an operator job that chains a find" has "$STRIP_OUT" "operator-job.sh; /usr/bin/find"

cpc() ( # CLI(empty = none) CMD
  CLI=$1
  php_cli_path() { [[ -n $CLI ]] || return 1; printf '%s' "$CLI"; }
  cron_php_command "$2"
)
check "managed wp-cron line names an absolute PHP CLI" has "$CRON_WP_CRON" " -- /usr/bin/php "
check "managed XenForo job line names an absolute PHP CLI" has "$CRON_XF_JOBS" " -- /usr/bin/php "
check "managed cron lines never run a bare php" \
  not grep -qE '(^|[[:space:];|])php[[:space:]]' <<<"${CRON_WP_CRON}"$'\n'"${CRON_XF_JOBS}"
out=$(cpc /usr/local/bin/php "$CRON_WP_CRON")
check "cron PHP falls back to /usr/local/bin/php" has "$out" " -- /usr/local/bin/php "
check "the fallback leaves no /usr/bin/php call" lacks "$out" "/usr/bin/php "
check "cron PHP keeps /usr/bin/php when it exists" test "$(cpc /usr/bin/php "$CRON_XF_JOBS")" = "$CRON_XF_JOBS"
check "cron PHP is unchanged without any CLI" test "$(cpc '' "$CRON_WP_CRON")" = "$CRON_WP_CRON"

# ---------------------------------------------------------------------------
# --purge drops its patterns from the apt pin
# ---------------------------------------------------------------------------
PIN_DIR="$TMP/pin"
mkdir -p "$PIN_DIR/glob" "$PIN_DIR/phproot/8.4/sbin"
# Files that the '*' patterns would match if they were expanded as globs in
# the working directory.
for f in nginx-x php-y php8 angie-z libnginx-mod-a libapache2-mod-php8 valkey-server; do
  : > "$PIN_DIR/glob/$f"
done
PIN="$PIN_DIR/setup-source-builds"
PIN_HEAD='# setup.sh: the compiled nginx, PHP and Valkey own these paths'
write_pin() {
  printf '%s\n' "$PIN_HEAD" "Package: $1" 'Pin: release *' 'Pin-Priority: -1' > "$PIN"
}
pin_pkgs() { sed -nE 's/^Package:[[:space:]]*//p' "$PIN"; }
purge_run() ( # FUNC [PHP_VER]
  cd "$PIN_DIR/glob" || exit 1
  PURGE_APT_PIN=$PIN
  PHP_BUILD_ROOT="$PIN_DIR/phproot"
  OPT=()
  [[ -z ${2:-} ]] || OPT[php.ver]=$2
  step() { :; }
  ok() { :; }
  info() { :; }
  warn() { :; }
  purge_service_stop() { printf 'stop %s\n' "$1" >> "$PIN_DIR/calls"; }
  nginx_build_purge() { :; }
  valkey_build_purge() { :; }
  php_build_purge() { :; }
  # 1.22.63: the real one ran tools/anubis-build.sh remove and deleted
  # /etc/nginx/h5bp/anubis/enabled on the host running the suite.
  anubis_purge() { printf 'anubis_purge\n' >> "$PIN_DIR/calls"; }
  setup_build_remove_shared_units_if_last() { printf 'shared %s\n' "$1" >> "$PIN_DIR/calls"; }
  cron_remove_line() { :; }
  systemctl() { return 1; }
  "$1"
) >/dev/null 2>&1

write_pin 'angie angie-* libapache2-mod-php* libnginx-mod-* nginx nginx-* php-* php[0-9]* valkey-server valkey-tools'
: > "$PIN_DIR/calls"
purge_run purge_nginx || true
check "purge nginx drops the nginx and Angie patterns" \
  test "$(pin_pkgs)" = 'libapache2-mod-php* php-* php[0-9]* valkey-server valkey-tools'
check "purge keeps the pin header" grep -qxF "$PIN_HEAD" "$PIN"
check "purge keeps the Pin-Priority line" grep -qx 'Pin-Priority: -1' "$PIN"
check "purge nginx stops nginx" grep -qx 'stop nginx' "$PIN_DIR/calls"
check "purge nginx removes the Anubis gate (stubbed here)" grep -qx 'anubis_purge' "$PIN_DIR/calls"
purge_run purge_valkey || true
check "purge valkey drops valkey-server and valkey-tools" \
  test "$(pin_pkgs)" = 'libapache2-mod-php* php-* php[0-9]*'
: > "$PIN_DIR/phproot/8.4/sbin/php-fpm"
chmod +x "$PIN_DIR/phproot/8.4/sbin/php-fpm"
: > "$PIN_DIR/calls"
purge_run purge_php 8.3 || true
check "purge php keeps the PHP patterns while a compiled php-fpm is left" \
  test "$(pin_pkgs)" = 'libapache2-mod-php* php-* php[0-9]*'
check "purge php keeps the shared units while a PHP build is left" \
  not grep -q '^shared ' "$PIN_DIR/calls"
mv "$PIN_DIR/phproot/8.4" "$PIN_DIR/phproot-gone-8.4"
purge_run purge_php 8.4 || true
check "purge php removes the pin file once no pattern is left" test ! -e "$PIN"
check "purge php releases the shared units with the last build" grep -qx 'shared php' "$PIN_DIR/calls"
write_pin 'php* valkey-server'
purge_run purge_php 8.4 || true
check "purge php also drops an older bare php* pattern" test "$(pin_pkgs)" = 'valkey-server'
check "no pattern was expanded against the working directory" \
  not grep -qE 'nginx-x|php-y|angie-z' "$PIN"

# ---------------------------------------------------------------------------
# Distro nginx clearing (lib/services.sh, before a fresh --nginx build)
# ---------------------------------------------------------------------------
dn_list() ( # "STATUS NAME"... -> the distro nginx package list, one line
  printf '%s\n' "$@" > "$TMP/dn-dpkg"
  dpkg-query() { awk '{ printf "%s\t%s\n", $1, $2 }' "$TMP/dn-dpkg"; }
  services_pkg_list_distro_nginx | paste -sd' ' -
)
out=$(dn_list 'ii nginx-common' 'rc nginx-core' 'ii libnginx-mod-http-echo:amd64' 'ii python3-certbot-nginx' \
  'ii angie' 'ii php8.3-fpm' 'ii certbot' 'ii nginx-extras-doc' 'un nginx')
check "distro nginx: exactly its packages (rc kept, :arch cut; angie, php, certbot and look-alikes not)" \
  test "$out" = 'libnginx-mod-http-echo nginx-common nginx-core python3-certbot-nginx'
check "distro nginx: the list contains no glob" not grep -qE '[*?[]' <<<"$out"
check "distro nginx: nothing installed is an empty list" test -z "$(dn_list 'un nginx')"
# apt-get -s stub: every named package as Purg, plus DN_EXTRA, status DN_RC.
dn_stubs() {
  APT_OPTS=()
  apt-get() { printf 'Purg %s [1.0]\n' "${@:3}"; [[ -z ${DN_EXTRA:-} ]] || printf '%s\n' "$DN_EXTRA"; return "${DN_RC:-0}"; }
}
dn_sim() ( # -> "rc=<status> coll=<collateral>"
  dn_stubs
  local rc=0
  services_purge_sim purge nginx-common nginx-core 2>/dev/null || rc=$?
  printf 'rc=%s coll=%s' "$rc" "${SERVICES_SIM_COLLATERAL[*]}"
)
check "purge simulation: only the listed packages is no collateral" test "$(dn_sim)" = 'rc=0 coll='
check "purge simulation: another removed package is collateral (:arch cut)" \
  test "$(DN_EXTRA='Remv certbot-helper:amd64 [1.0]' dn_sim)" = 'rc=0 coll=certbot-helper'
check "purge simulation: an apt refusal is status 2" test "$(DN_RC=100 dn_sim)" = 'rc=2 coll='
dn_clear() ( # -> what services_distro_nginx_clear says before it would purge
  dn_stubs
  services_pkg_list_distro_nginx() { printf 'nginx-common\n'; }
  systemctl() { [[ $* == "is-active --quiet nginx" ]] && return "${DN_ACTIVE:-3}"; return 0; }
  NGINX_BIN=$TMP/dn-no-nginx
  die() { printf 'DIE %s\n' "$*"; exit 1; }
  info() { printf 'INFO %s\n' "$*"; exit 0; }
  services_distro_nginx_clear 2>/dev/null
)
check "distro nginx: a serving nginx is refused, nothing changed" \
  bash -c '[[ $1 == "DIE nginx: the distro nginx packages (nginx-common) are installed on a host that already runs an nginx"*"Nothing was changed" ]]' \
  _ "$(DN_ACTIVE=0 dn_clear)"
check "distro nginx: collateral refuses the purge, nothing changed" \
  bash -c '[[ $1 == *"would also remove certbot-helper"*"Nothing was changed" ]]' _ "$(DN_EXTRA='Remv certbot-helper [1.0]' dn_clear)"
check "distro nginx: apt refusing the simulation refuses the purge" \
  has "$(DN_RC=100 dn_clear)" "DIE nginx: apt refuses to purge the distro nginx packages (nginx-common"
check "distro nginx: with no package left nothing happens" \
  test -z "$( dn_stubs; services_pkg_list_distro_nginx() { :; }; services_distro_nginx_clear 2>&1 )"

# --optimize reports what detection found but does not tune, before the tuners.
check "run_optimize reports the detection notes after plan_memory_budget" \
  before "$ROOT/lib/restart.sh" run_optimize '^[[:space:]]+plan_memory_budget' '## Not tuned'
check "run_optimize reports the detection notes before run_os_tuning" \
  before "$ROOT/lib/restart.sh" run_optimize '## Not tuned' '^[[:space:]]+run_os_tuning'

# log_excerpt never copies a log into itself (1.22.0 --upgrade-php test: the
# tool's stderr was the log, `tail log >&2` grew it to 1.7 TB).
lx_case() { # self|other -> bytes the excerpt added to the log, lines on stderr
  (
    set +eE; trap - ERR
    # shellcheck disable=SC1090,SC1091
    . "$ROOT/tools/build-common.sh"
    f=$TMP/lx.log; seq 1 100 > "$f"
    if [[ $1 == self ]]; then
      log_excerpt "$f" 30 2>>"$f"
      printf '%s' "$(( $(stat -c %s "$f") - $(seq 1 100 | wc -c) ))"
    else
      printf '%s' "$(log_excerpt "$f" 30 2>&1 >/dev/null | wc -l)"
    fi
  )
}
check "log_excerpt writes nothing when stderr is the log itself (no self-copy loop)" test "$(lx_case self)" = 0
check "log_excerpt prints exactly N lines to another stderr" test "$(lx_case other)" = 30
check "the tools never tail their own log to stderr directly" \
  bash -c '! grep -nE "tail -n [0-9]+ \"\\\$(log|LOG_FILE)\" >&2" "$1"/tools/*.sh' _ "$ROOT"
check "builds cap the size of any file they write (ulimit -f)" \
  bash -c 'sed -n "/^build_deprioritize()/,/^}/p" "$1" | grep -q "ulimit -f"' _ "$ROOT/tools/build-common.sh"

# ---------------------------------------------------------------------------
# 1.22.50: Node.js services in the memory plan, the 4 GB class everywhere,
# purged services
# ---------------------------------------------------------------------------
eq() { [[ $1 == "$2" ]]; }
NP="$TMP/fakeproc"
mkproc() { # pid exe cgroup rss-kB
  mkdir -p "$NP/$1"
  ln -sfn "$2" "$NP/$1/exe"
  printf '0::%s\n' "$3" > "$NP/$1/cgroup"
  printf 'Name:\tx\nVmRSS:\t%s kB\n' "$4" > "$NP/$1/status"
}
mkproc 101 /usr/bin/node /system.slice/soketi.service 204800
mkproc 102 /usr/local/bin/nodejs /system.slice/pm2-root.service 102400
mkproc 103 /usr/bin/node /user.slice/user-1000.slice/session-4.scope 512000
mkproc 104 /usr/sbin/nginx /system.slice/nginx.service 409600
mkproc 105 /usr/bin/node /user.slice/user-1000.slice/user@1000.service/app.slice/x.service 307200
check "node: only node processes in system services are measured" eq "$(NODE_PROC_ROOT=$NP node_services_rss)" "2 300"
check "node: booked RSS + 1/4" eq "$(NODE_PROC_ROOT=$NP node_mem_mb)" 375
rm -rf "$NP"; mkproc 201 /usr/bin/node /system.slice/tiny.service 10240
check "node: 64 MB a process at least" eq "$(NODE_PROC_ROOT=$NP node_mem_mb)" 64
rm -rf "$NP"; mkdir -p "$NP"
check "node: no Node service books nothing" eq "$(NODE_PROC_ROOT=$NP node_mem_mb)" 0
check "node: the plan takes the booking off the services' share and reports it" \
  bash -c '[[ $1 == *"OPT_NODE_MB=\$(node_mem_mb"* && $1 == *"- OPT_CENTRIFUGO_MB - OPT_NODE_MB - OPT_ANUBIS_MB ))"* && $1 == *"+ OPT_CENTRIFUGO_MB + OPT_NODE_MB + OPT_ANUBIS_MB + OPT_GATED_PHP_MB ))"* ]]' _ "$(declare -f plan_memory_budget)"
check "node: the memory summary names Node.js" has "$(OPT_NODE_MB=375 memory_plan_summary Memory 2>/dev/null)" "Node.js=375MB"
node_plan() { # node-MB -> overcommit MB of a 4 GB PHP+MariaDB plan
  ( OPT_DETECTED=(nginx php:8.5 mariadb); OPT_INSTALL_PLAN=1; stub_node=$1
    mem_total_mb() { printf 4096; }; effective_cpus() { printf 4; }
    hugepages_reserved_mb() { printf 0; }; node_mem_mb() { printf '%s' "$stub_node"; }
    mariadb_fts_plan() { :; }; mariadb_data_size_mb() { printf 0; }; mariadb_data_dir_size_mb() { printf 0; }
    mariadb_current_pool_mb() { printf 0; }; mariadb_current_chunk_mb() { printf 128; }; php_primary_version() { :; }
    plan_memory_budget >/dev/null 2>&1
    printf '%s' "${OPT_MEM_OVERCOMMIT_MB:-0}" )
}
n0=$(node_plan 0 || true); n1=$(node_plan 3000 || true)
check "node: 3000 MB of Node services on a 4 GB host overcommits the plan ($n0 -> $n1 MB over)" bash -c '[[ $1 == 0 && $2 =~ ^[0-9]+$ ]] && (( $2 > 0 ))' _ "$n0" "$n1"

check "4 GB class: OPcache huge pages from 3500 MB (3900 MB VM gets them)" \
  bash -c '(( $1 > 0 && $2 == 0 ))' _ "$(sysctl_hugepages_target 3900 1)" "$(sysctl_hugepages_target 3400 1)"
check "4 GB class: no 4096 MB RAM threshold left in os.sh / optimize.sh" \
  bash -c '! grep -nE "(ram_mb|total)[[:space:]]*(<|>=)[[:space:]]*4096" "$1/lib/os.sh" "$1/lib/optimize.sh"' _ "$ROOT"

purge_probe() ( # marker active -> rc of service_purged
  rm -f "$STATE_DIR/purged-mariadb"
  (( $1 )) && purged_mark mariadb
  PA=$2
  systemctl() { [[ $1 == is-active ]] && { (( PA )); return; }; return 0; }
  service_purged mariadb mariadb
)
check "purge: a marked, stopped MariaDB counts as purged" purge_probe 1 0
check "purge: a marked MariaDB the operator started again counts as installed" not purge_probe 1 1
check "purge: no marker, not purged" not purge_probe 0 0
check "purge: --purge mariadb / elastic leave the marker" \
  bash -c 'grep -q "purged_mark mariadb" "$1" && grep -q "purged_mark elastic" "$1"' _ "$ROOT/lib/purge.sh"
check "purge: installing again removes the marker" \
  bash -c 'grep -q "purged_unmark mariadb" "$1" && grep -q "purged_unmark elastic" "$1"' _ "$ROOT/lib/services.sh"
check "purge: detection and the MariaDB cron honour the marker" \
  bash -c '[[ $1 == *"service_purged mariadb mariadb"* && $1 == *"service_purged elastic elasticsearch"* && $2 == *"service_purged mariadb mariadb"* ]]' _ \
  "$(declare -f detect_installed_services)" "$(declare -f cron_mariadb_configured)"

# ---------------------------------------------------------------------------
# 1.22.102: validate_all refuses or limits what fails later
# ---------------------------------------------------------------------------
if [[ -f /usr/share/zoneinfo/Europe/Paris ]]; then
  check "time=: a zone is accepted" validate_timezone Europe/Paris
  check "time=: an alias is accepted" validate_timezone UTC
  for tz in Asia America/Argentina leapseconds tzdata.zi Europe/Nowhere; do
    check "time=${tz} is refused (no compiled zone)" not validate_timezone "$tz"
  done
fi
va() ( # RAM-MB ARGS... -> warnings, then "rc=N valkey=V elastic=E mariadb=M"
  ram=$1; shift
  mem_total_mb() { printf '%s' "$ram"; }
  legacy_121_reason() { return 1; }
  validate_timezone() { return 0; }
  ENABLED=() OPT=() DOMAINS=() DOMAIN_APP=() DOMAIN_DB=() DOMAIN_DB_USER=() DOMAIN_DB_PASS=() DOMAIN_SQL=()
  parse_args --dry-run "$@"
  validate_all 2>&1
  printf 'rc=0 valkey=%s elastic=%s mariadb=%s\n' "${OPT[valkey.ram]:-}" "${OPT[elastic.ram]:-}" "${OPT[mariadb.size]:-}"
)
out=$(va 7900 --basic --valkey ram=64g --elastic ram=64g 2>&1) || true
check "ram=: Valkey is held to 80% of RAM and the Elasticsearch heap to 50%" has "$out" "rc=0 valkey=6320m elastic=3950m"
check "ram=: both limits are reported" \
  bash -c '[[ $1 == *"--valkey ram=64g is above 80%"* && $1 == *"--elastic ram=64g is above 50%"* ]]' _ "$out"
out=$(va 7900 --basic --valkey ram=6320m --elastic ram=3950m 2>&1) || true
check "ram=: values at the limit are used as given, without a warning" \
  bash -c '[[ $1 == *"rc=0 valkey=6320m elastic=3950m"* && $1 != *"above"* ]]' _ "$out"
out=$(va 7900 --basic --valkey ram=auto --elastic 2>&1) || true
check "ram=: auto stays auto" has "$out" "rc=0 valkey=auto elastic=auto"
out=$(va 64000 --domain site-a.example www.site-a.example app=xf 2>&1) || true
check "--domain: www.X beside X is refused" \
  bash -c '[[ $1 == *"already covers www.site-a.example"* && $1 != *"rc=0"* ]]' _ "$out"
out=$(va 64000 --domain www.site-a.example site-b.example 2>&1) || true
check "--domain: a www name alone is accepted" has "$out" "rc=0"
out=$(va 64000 --domain site-a.example db=x1 user=shared pass=one-pw site-b.example db=x2 user=shared pass=two-pw 2>&1) || true
check "--domain: one user= with two passwords is refused, and no password is shown" \
  bash -c '[[ $1 == *"user='"'shared'"' is given twice"* && $1 != *"rc=0"* && $1 != *-pw* ]]' _ "$out"
out=$(va 64000 --domain site-a.example db=x1 user=shared pass=one site-b.example db=x2 user=shared pass=one 2>&1) || true
check "--domain: one user= with one password is accepted" has "$out" "rc=0"
out=$(va 64000 --basic --mariadb user=demo pass=one --domain site-a.example db=x1 user=demo pass=two 2>&1) || true
check "--domain: the --mariadb admin with another password is refused" \
  bash -c '[[ $1 == *"is given twice"* && $1 != *"rc=0"* ]]' _ "$out"
out=$(va 64000 --basic --mariadb user=demo pass=one --domain site-a.example db=x1 user=demo pass=one 2>&1) || true
check "--domain: the --mariadb admin with its own password is accepted" has "$out" "rc=0"

printf '\nTOTAL pass=%d fail=%d\n' "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]]
