#!/usr/bin/env bash
# Dry-run flag matrix for setup.sh. No root and no system changes required.
# Usage: bash tests/test-dry-run-matrix.sh
set -u

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
# Run each invocation from /tmp so the mandatory setup_<timestamp>.log does
# not accumulate in the repository.  The test itself never deletes the files;
# /tmp expires them.
TMP=$(mktemp -d /tmp/setup-test-matrix.XXXXXX)
cd "$TMP" || exit 1
printf 'CREATE TABLE t (id INT);\n' > "$TMP/dump.sql"
# The 1.21-state guard (legacy_121_reason) reads the host: a CI runner image
# may serve its own php*-fpm package, which the guard refuses.  Every row
# runs without it except the guard rows at the end, which turn it back on.
export SETUP_LEGACY_121_CHECK=0

PASS=0
FAIL=0

run() {
  local expect=$1
  shift
  local out rc
  out=$(bash "$SCRIPT_DIR/setup.sh" "$@" 2>&1)
  rc=$?
  if [[ $expect == ok && $rc -eq 0 ]] || [[ $expect == fail && $rc -ne 0 ]]; then
    PASS=$((PASS + 1))
    printf 'PASS  rc=%d  %s\n' "$rc" "$*"
  else
    FAIL=$((FAIL + 1))
    printf 'FAIL  rc=%d expected=%s  %s\n' "$rc" "$expect" "$*"
    printf '%s\n' "$out" | sed 's/^/      /' | head -6
  fi
}

# Same as run, with one VAR=value placed in the environment of the call.
run_env() {
  local expect=$1 var=$2
  shift 2
  local out rc
  out=$(env "$var" bash "$SCRIPT_DIR/setup.sh" "$@" 2>&1)
  rc=$?
  if [[ $expect == ok && $rc -eq 0 ]] || [[ $expect == fail && $rc -ne 0 ]]; then
    PASS=$((PASS + 1))
    printf 'PASS  rc=%d  %s %s\n' "$rc" "$var" "$*"
  else
    FAIL=$((FAIL + 1))
    printf 'FAIL  rc=%d expected=%s  %s %s\n' "$rc" "$expect" "$var" "$*"
    printf '%s\n' "$out" | sed 's/^/      /' | head -6
  fi
}

# run_msg TEXT ARGS...: the call must fail AND print TEXT, so a row cannot
# pass because an unrelated, earlier check refused it.  It runs with a
# dpkg-query that reports no packages: on a host that already has PHP, --php
# ver=X stops at "already installed" before the version-specific checks.
NOPKG="$TMP/nopkg"
mkdir -p "$NOPKG"
printf '#!/bin/sh\nexit 1\n' > "$NOPKG/dpkg-query"
chmod +x "$NOPKG/dpkg-query"
run_msg() {
  local text=$1
  shift
  local out rc
  out=$(PATH="$NOPKG:$PATH" bash "$SCRIPT_DIR/setup.sh" "$@" 2>&1)
  rc=$?
  if (( rc != 0 )) && grep -qF -- "$text" <<<"$out"; then
    PASS=$((PASS + 1))
    printf 'PASS  rc=%d  %s  [%s]\n' "$rc" "$*" "$text"
  else
    FAIL=$((FAIL + 1))
    printf 'FAIL  rc=%d expected failure with "%s"  %s\n' "$rc" "$text" "$*"
    printf '%s\n' "$out" | sed 's/^/      /' | head -6
  fi
}

# run_warn TEXT ARGS...: the call must succeed AND print TEXT (a removed
# option or alias that is accepted with a warning, never silently).
run_warn() {
  local text=$1
  shift
  local out rc
  out=$(bash "$SCRIPT_DIR/setup.sh" "$@" 2>&1)
  rc=$?
  if (( rc == 0 )) && grep -qF -- "$text" <<<"$out"; then
    PASS=$((PASS + 1))
    printf 'PASS  rc=%d  %s  [%s]\n' "$rc" "$*" "$text"
  else
    FAIL=$((FAIL + 1))
    printf 'FAIL  rc=%d expected success with "%s"  %s\n' "$rc" "$text" "$*"
    printf '%s\n' "$out" | sed 's/^/      /' | head -6
  fi
}

# run_env_msg ok|fail VAR=value TEXT ARGS...: run_env that also asserts TEXT
# in the output, so a row cannot pass on an unrelated message.
run_env_msg() {
  local expect=$1 var=$2 text=$3
  shift 3
  local out rc
  out=$(env "$var" bash "$SCRIPT_DIR/setup.sh" "$@" 2>&1)
  rc=$?
  if { [[ $expect == ok && $rc -eq 0 ]] || [[ $expect == fail && $rc -ne 0 ]]; } \
     && grep -qF -- "$text" <<<"$out"; then
    PASS=$((PASS + 1))
    printf 'PASS  rc=%d  %s %s  [%s]\n' "$rc" "$var" "$*" "$text"
  else
    FAIL=$((FAIL + 1))
    printf 'FAIL  rc=%d expected=%s with "%s"  %s %s\n' "$rc" "$expect" "$text" "$var" "$*"
    printf '%s\n' "$out" | sed 's/^/      /' | head -6
  fi
}

# Basic CLI.
run ok   --help
run ok   --version
run fail

# Basic and every install service, individually and together.
run ok   --dry-run --basic
run ok   --dry-run --basic host=test.example.com time=UTC
run ok   --dry-run --basic --nginx
run ok   --dry-run --basic --php
# --php is a first installation: on a host that already runs PHP-FPM only the
# installed version is accepted (--upgrade-php changes it), so the explicit
# ver= below follows the host.  The plan of a bare --php names that version.
PHP_HOST_VER=$(bash "$SCRIPT_DIR/setup.sh" --dry-run --basic --php 2>&1 \
  | sed -nE 's/.*[[:space:]]version=([0-9]+\.[0-9]+)[[:space:]].*/\1/p' | head -n1)
run ok   --dry-run --basic --php ver="${PHP_HOST_VER:-8.4}"
run fail --dry-run --basic --php ver=
run fail --dry-run --upgrade-php --dry-run
if [[ -n $PHP_HOST_VER ]]; then
  PHP_OTHER_VER=8.4
  [[ $PHP_HOST_VER == 8.4 ]] && PHP_OTHER_VER=8.5
  run fail --dry-run --basic --php ver="$PHP_OTHER_VER"
fi
run ok   --dry-run --basic --mariadb user=demo pass=temp size=4gb
run ok   --dry-run --basic --mariadb user=demo pass=temp
run ok   --dry-run --basic --mariadb user=demo pass=temp size=auto bind=127.0.0.1,IPV4
run ok   --dry-run --basic --valkey
run ok   --dry-run --basic --valkey ram=2g policy=allkeys-lfu
# Removed options: io_threads= (1.22.5), noeviction (1.22.5) and tcp=
# (1.22.28) fail like any unknown option or policy.
run_msg "unknown option 'io_threads'" --dry-run --basic --valkey ram=2g policy=allkeys-lfu io_threads=2
run fail --dry-run --basic --valkey policy=noeviction
run_msg "unknown option 'tcp'" --dry-run --basic --valkey tcp=auto
run fail --dry-run --basic --valkey tcp=on
run ok   --dry-run --basic --valkey ram=auto
run ok   --dry-run --basic --elastic ram=4g host=localhost
run fail --dry-run --basic --elastic host=localhost:9200
run fail --dry-run --basic --elastic host=not_a_host
run ok   --dry-run --basic --elastic
run ok   --dry-run --basic --elastic ram=auto
run ok   --dry-run --basic --others all
run ok   --dry-run --basic --others smartmon gif nodejs sysstat
run fail --dry-run --basic --others fail2ban
run fail --dry-run --basic --others unattended
run fail --dry-run --basic --others composer
run fail --dry-run --basic --others security
run ok   --dry-run --basic --nginx --php --mariadb user=u pass=p size=auto \
  --valkey --elastic ram=2g --others all

# Domain app parsing, including trailing group defaults and mixed apps.
run ok   --dry-run --domain example.com
run ok   --dry-run --domain example.com app=wordpress
run ok   --dry-run --domain a.example.com b.example.com app=xf
run ok   --dry-run --domain a.example.com app=xf b.example.com
run ok   --dry-run --domain app=xf a.example.com b.example.com
run ok   --dry-run --domain a.example.com app=wordpress b.example.com app=lychee
run ok   --dry-run --domain a.example.com app=node
run ok   --dry-run --domain a.example.com app=php
run ok   --dry-run --domain a.example.com app=blank
run ok   --dry-run --domain a.example.com app=pingvin
run ok   --dry-run --domain a.example.com app=chevereto
run ok   --dry-run --domain a.example.com app=polr
run ok   --dry-run --domain a.example.com app=lychee
run ok   --dry-run --domain a.example.com app=flarum
run ok   --dry-run --domain a.example.com app=shlink b.example.com app=sfs
run ok   --dry-run --domain a.example.com app=basic
run ok   --dry-run --domain blog.example.com db=blogdb
run ok   --dry-run --domain blog.example.com app=xf db=xenforodb user=demo pass=temp sql=$TMP/dump.sql
run ok   --dry-run --domain a.example.com db=adb user=u pass=p b.example.com app=wordpress db=bdb
# app= belongs to the domain before it and a following db= must not turn it
# into a trailing group default (a.example.com kept WordPress before).
DOMAIN_PLAN=$(bash "$SCRIPT_DIR/setup.sh" --dry-run --domain a.example.com db=adb user=u pass=p \
  b.example.com app=wordpress db=bdb 2>&1)
if grep -qE 'a\.example\.com app=basic' <<<"$DOMAIN_PLAN" \
   && grep -qE 'b\.example\.com app=wordpress' <<<"$DOMAIN_PLAN"; then
  PASS=$((PASS + 1)); printf 'PASS  per-domain app= survives a following db=\n'
else
  FAIL=$((FAIL + 1)); printf 'FAIL  per-domain app= leaked to the whole --domain group\n'
  printf '%s\n' "$DOMAIN_PLAN" | grep -E 'domain +[ab]\.example' | sed 's/^/      /'
fi

# Optimize-only mode.
run ok   --dry-run --optimize
run ok   $'—optimize' --dry-run
run ok   $'–optimize' --dry-run
run fail --reset-overrides
run fail --dry-run --optimize --reset-overrides
run fail --dry-run --basic --reset-overrides
run ok   --dry-run --diagnostics
run fail --dry-run --diagnostics --basic
run fail --dry-run --diagnostics --optimize
run fail --dry-run --diagnostics --purge
run ok   --dry-run --restart-all
run fail --dry-run --restart-all --basic
run fail --dry-run --restart-all --purge
run fail --dry-run --restart-all --optimize
run fail --dry-run --restart-all --diagnostics
run fail --dry-run --restart-all --domain example.com
run fail --dry-run --restart-all --nginx
run fail --dry-run --optimize --basic
run fail --dry-run --optimize --nginx
run fail --dry-run --optimize --purge
run fail --dry-run --optimize --domain example.com

# Purge modes and bare names.
run ok   --dry-run --purge
run ok   --dry-run --purge all
run ok   --dry-run --purge basic nginx php mariadb valkey elastic others
run ok   --dry-run --purge --nginx --php
run ok   --dry-run --purge --php ver=8.4
run fail --dry-run --purge --mariadb user=demo pass=x
run fail --dry-run --purge --valkey ram=1g
run ok   --dry-run --purge php mariadb

# Invalid input must fail early.
run fail --dry-run --basic host=-bad
run ok   --dry-run --purge others
run fail --dry-run --basic time=Nowhere/Nothing
run fail --dry-run --basic --mariadb user=u size=4gb
run fail --dry-run --basic --mariadb user=u pass=p size=0
run fail --dry-run --basic --mariadb user=u pass=p size=4gb bind=bogus
run fail --dry-run --basic --php ver=8
# The source build supports PHP 8.1 and newer; an older series is rejected
# before anything is installed.  The message is asserted: on a host with
# PHP installed the plain `run fail` row passed on "already installed".
run_msg 'the source build supports PHP 8.1 and newer' --dry-run --basic --php ver=8.0
# Reserved MariaDB accounts and system schemas, in any letter case.
run fail --dry-run --basic --mariadb user=root pass=x
run fail --dry-run --basic --mariadb user=ROOT pass=x
run fail --dry-run --basic --mariadb user=mysql pass=x
run fail --dry-run --basic --mariadb user=mariadb pass=x
run ok   --dry-run --basic --mariadb user=rooter pass=x
run fail --dry-run --domain example.com db=mysql
run fail --dry-run --domain example.com db=MySQL
run fail --dry-run --domain example.com db=sys
run fail --dry-run --domain example.com db=information_schema
run fail --dry-run --domain example.com db=performance_schema
run fail --dry-run --domain example.com db=appdb user=root pass=x
run fail --dry-run --domain example.com db=appdb user=Mysql pass=x
run ok   --dry-run --domain example.com db=mysql_app user=sysop pass=x
run fail --dry-run --basic --valkey policy=bogus
run fail --dry-run --basic --valkey ram=0
run fail --dry-run --basic --elastic ram=x
run fail --dry-run --basic --elastic ram=0
run fail --dry-run --basic --others bogus
run fail --dry-run --domain -bad.com
run fail --dry-run --domain example.com app=bogus
run fail --dry-run --domain example.com user=u pass=p
run fail --dry-run --domain example.com db=d user=u
run fail --dry-run --domain example.com db=d sql=$TMP/dump.sql user=u pass=p sql=/nonexistent/dump.sql
run fail --dry-run --domain example.com sql=$TMP/dump.sql
run fail --dry-run --domain example.com db=bad-name
run fail --dry-run --domain db=early example.com
run fail --dry-run --basic --harden-ssh
run fail --dry-run --optimize --cloudflare-only
run fail --dry-run --domain example.com --purge
run fail --dry-run --nginx
run fail --dry-run --bogus
run fail --dry-run --sync-nginx

# --check is an alias for --dry-run; -h is an alias for --help.
run ok   --check --basic
run ok   -h

# kv flags reject unknown keys and bare tokens.
run fail --dry-run --basic foo=1
run fail --dry-run --basic foo
run fail --dry-run --basic --php foo=1
run fail --dry-run --basic --valkey foo=1
run fail --dry-run --basic --elastic foo=1
run fail --dry-run --basic --mariadb user=a pass=b foo=1

# --mariadb bind= accepts ::1 and IPv4 lists; size= accepts m/mb/g/gb.
run ok   --dry-run --basic --mariadb user=a pass=b bind=::1
run ok   --dry-run --basic --mariadb user=a pass=b bind=127.0.0.1,2.3.4.5
run ok   --dry-run --basic --mariadb user=a pass=b size=512m
run fail --dry-run --basic --mariadb user=a pass=b bind=1.2.3

# --valkey ram units and every eviction policy, --elastic host= as IPv4.
run ok   --dry-run --basic --valkey ram=2G
run ok   --dry-run --basic --valkey ram=512m
run ok   --dry-run --basic --valkey policy=allkeys-lru
run ok   --dry-run --basic --valkey policy=allkeys-lfu
run ok   --dry-run --basic --valkey policy=volatile-lru
run ok   --dry-run --basic --valkey policy=volatile-lfu
run ok   --dry-run --basic --valkey policy=volatile-ttl
run ok   --dry-run --basic --valkey policy=allkeys-random
run ok   --dry-run --basic --valkey policy=volatile-random
run ok   --dry-run --basic --elastic host=10.0.0.5
run fail --dry-run --basic --elastic host=10.0.0.999

# --others needs a package; duplicates are de-duplicated.
run fail --dry-run --basic --others
run ok   --dry-run --basic --others nvme
run ok   --dry-run --basic --others smartmon smartmon

# --domain app= aliases (normalize_app).
run ok   --dry-run --domain a.example.com app=xenforo
run ok   --dry-run --domain a.example.com app=wp
run ok   --dry-run --domain a.example.com app=chev
run ok   --dry-run --domain a.example.com app=nodejs
run ok   --dry-run --domain a.example.com app=generic
run ok   --dry-run --domain a.example.com app=none
run ok   --dry-run --domain a.example.com app=plain
run ok   --dry-run --domain a.example.com app=static

# --domain names are lower-cased, a trailing dot is stripped, and a repeated
# domain is de-duplicated.
run ok   --dry-run --domain EXAMPLE.COM
run ok   --dry-run --domain example.com.
run ok   --dry-run --domain example.com example.com

# --domain may be combined with a full install, but any service other than
# --domain needs --basic, and --diagnostics is read-only.
run ok   --dry-run --basic --nginx --domain x.example.com
run fail --dry-run --domain x.example.com --nginx
run fail --dry-run --diagnostics --domain x.example.com

# --purge targets: unknown names and malformed --php ver= fail; flag and
# bare-name forms are both accepted.
run fail --dry-run --purge bogus
run fail --dry-run --purge --php ver=8
run ok   --dry-run --purge --basic
run ok   --dry-run --purge --others
run ok   --dry-run --purge basic

# --upgrade-php: standalone PHP version replacement.  The dry run works on a
# host with or without PHP installed and must reject malformed or conflicting
# invocations before anything is purged.
run ok   --dry-run --upgrade-php=8.6
run ok   --dry-run --upgrade-php 8.6
run fail --dry-run --upgrade-php
run fail --dry-run --upgrade-php=abc
# An empty value must fail, not fall through into the mode the other flags
# select (--upgrade-php= --purge used to run a full purge).
run fail --dry-run --upgrade-php=
run fail --dry-run --upgrade-php= --purge
run fail --dry-run --upgrade-php= --basic
run fail --dry-run --upgrade-php ''
run fail --dry-run --upgrade-php --purge
run fail --dry-run --upgrade-php=7.4
run fail --dry-run --upgrade-php=8.6 --basic
run fail --dry-run --upgrade-php=8.6 --optimize
run fail --dry-run --upgrade-php=8.6 --purge
run fail --dry-run --upgrade-php=8.6 --diagnostics
run fail --dry-run --upgrade-php=8.6 --restart-all
run fail --dry-run --upgrade-php=8.6 --domain example.com
run fail --dry-run --upgrade-php=8.6 --upgrade-php=8.5

# The single optimize command must include the OS layer.
out=$(bash "$SCRIPT_DIR/setup.sh" --dry-run --optimize 2>&1)
if [[ $out == *"OS: governor="* && $out == *"limits=1M-nofile"* ]]; then
  PASS=$((PASS + 1))
  printf 'PASS  --optimize includes the OS tuning plan\n'
else
  FAIL=$((FAIL + 1))
  printf 'FAIL  --optimize does not include the OS tuning plan\n'
fi

# --others all must expand to the supported packages only.  fail2ban,
# unattended-upgrades and Composer were deliberately removed.
out=$(bash "$SCRIPT_DIR/setup.sh" --dry-run --basic --others all 2>&1)
if [[ $out == *"smartmon nvme gif nodejs sysstat"* ]] \
   && [[ $out != *fail2ban* && $out != *unattended* && $out != *composer* ]]; then
  PASS=$((PASS + 1))
  printf 'PASS  --others all expands to the supported packages\n'
else
  FAIL=$((FAIL + 1))
  printf 'FAIL  --others all includes a removed or missing package\n'
fi

# Every run must leave a complete log in the invocation directory.
LOGDIR="$TMP/log-check"
mkdir -p "$LOGDIR"
( cd "$LOGDIR" && bash "$SCRIPT_DIR/setup.sh" --dry-run --basic >/dev/null 2>&1 )
log=$(find "$LOGDIR" -maxdepth 1 -name 'setup_*.log' -type f | head -n1)
if [[ -n $log && -s $log ]] \
   && grep -q 'setup.sh run log' "$log" \
   && grep -q 'Command' "$log" \
   && grep -q 'run finished' "$log"; then
  PASS=$((PASS + 1))
  printf 'PASS  every run writes a complete setup_<timestamp>.log\n'
else
  FAIL=$((FAIL + 1))
  printf 'FAIL  run log is missing or incomplete\n'
fi

# The run log must never record a password argument.
REDACTDIR="$TMP/log-redact"
mkdir -p "$REDACTDIR"
( cd "$REDACTDIR" && bash "$SCRIPT_DIR/setup.sh" --dry-run --basic \
    --mariadb user=demo pass=topsecret size=4gb >/dev/null 2>&1 )
log=$(find "$REDACTDIR" -maxdepth 1 -name 'setup_*.log' -type f | head -n1)
if [[ -n $log ]] && grep -q 'pass=\*\*\*' "$log" && ! grep -q 'topsecret' "$log"; then
  PASS=$((PASS + 1))
  printf 'PASS  run log redacts pass= arguments\n'
else
  FAIL=$((FAIL + 1))
  printf 'FAIL  run log leaks or omits a password argument\n'
fi
# Environment overrides are validated and fall back safely.
run_env ok SETUP_PHP_JIT_WORDPRESS=0 --dry-run --optimize
# Network tuning overrides.
run_env ok SETUP_TCP_CC=cubic --dry-run --optimize
run_env ok SETUP_QDISC=fq_codel --dry-run --optimize
# --source was removed in 1.22.0 (nginx, PHP and Valkey are always built
# from source): it fails like any unknown argument.
run_msg "Unknown argument: '--source=all'" --dry-run --optimize --source=all
run_msg "Unknown argument: '--source'" --dry-run --optimize --source nginx php
# An invalid SETUP_NODE_MAJOR falls back to the default major, never fails.
run_env ok SETUP_NODE_MAJOR=bogus --dry-run --basic --others nodejs
# SETUP_NGINX_COMPRESSION only tests for 0; any other value keeps Brotli on.
run_env ok SETUP_NGINX_COMPRESSION=gzip --dry-run --basic --nginx
run_env ok SETUP_WP_DB_SPLIT=0 --dry-run --domain a.example.com app=wordpress
run_env ok SETUP_PURGE_MALWARE=0 --dry-run --optimize
# A dry run exits before fetch_server_configs, so CONFIG_SOURCE_DIR is not
# checked and a missing directory does not fail.
run_env ok CONFIG_SOURCE_DIR=/nonexistent --dry-run --basic --nginx

# 1.22.41: server=, swap=, mitigations=, children= and max_requests= were
# removed (set from the hardware); each is refused with a pointer to --help.
# CPU mitigations are always off and the plan says so.
run_warn "CPU mitigations:" --dry-run --basic
for removed in "--basic server=dedi" "--basic swap=8G" "--basic mitigations=off" \
               "--optimize mitigations=off" "--basic --php children=8" \
               "--basic --php max_requests=4096"; do
  # shellcheck disable=SC2086  # word-split on purpose: flag and key=value
  run_msg "was removed in 1.22.41" --dry-run $removed
done
run_msg "was removed in 1.22.41" --optimize --dry-run mitigations=off
run_msg "was removed in 1.22.41" --dry-run mitigations=off
# 1.22.47: the message names the option (it printed " was removed ...").
run_msg "--basic swap= was removed in 1.22.41" --dry-run --basic swap=8G
run_msg "--php children= was removed in 1.22.41" --dry-run --basic --php children=8
run_msg "--optimize mitigations= was removed in 1.22.41" --optimize mitigations=off --dry-run
# 1.22.73: updates are manual.  The plans say so; auto_updates= and
# SETUP_AUTO_UPDATES (1.22.38-1.22.72) are refused with the release that
# removed them and a pointer to --optimize.
run_warn "automatic updates off (apt periodic upgrades disabled; updates are manual: setup.sh --optimize)" --dry-run --basic
run_warn "OS updates: automatic updates off (apt periodic upgrades disabled; updates are manual: setup.sh --optimize)" --dry-run --optimize
for removed in "--basic auto_updates=on" "--basic auto_updates=off" "--optimize auto_updates=on" \
               "--optimize auto_updates=" "--optimize auto_updates=maybe"; do
  # shellcheck disable=SC2086  # word-split on purpose: flag and key=value
  run_msg "auto_updates= was removed in 1.22.73: there are no automatic updates; every server is updated by a manual setup.sh --optimize" --dry-run $removed
done
run_msg "auto_updates= was removed in 1.22.73" --optimize --dry-run auto_updates=off
run_msg "auto_updates= was removed in 1.22.73" --dry-run auto_updates=on
run fail --dry-run --php auto_updates=on
run ok   --optimize --dry-run anubis=on
run ok   --optimize --dry-run ext=imagick
run_msg "only valid with --nginx or --optimize" --dry-run anubis=on
run_env_msg fail SETUP_AUTO_UPDATES=0 "SETUP_AUTO_UPDATES was removed in 1.22.73" --dry-run --optimize
run_env_msg fail SETUP_AUTO_UPDATES=1 "every server is updated by a manual setup.sh --optimize (unset it)" --dry-run --basic
# 1.22.48: php-fpm PGO on by default; SETUP_PHP_PGO=0 opts out (persisted),
# SETUP_PHP_BUILD_PGO=0 skips one run.
run_warn "php-fpm PGO from a guest crawl" --dry-run --basic --php
run_env_msg ok   SETUP_PHP_PGO=0 "PGO off (PHP_PGO=0)" --dry-run --basic --php
run_env_msg fail SETUP_PHP_PGO=maybe "SETUP_PHP_PGO='maybe' is invalid" --dry-run --optimize
run_env ok   SETUP_PHP_PGO=on --dry-run --optimize
run_env ok   SETUP_PHP_BUILD_PGO=0 --dry-run --optimize
# 1.22.41: SETUP_CPU_MITIGATIONS is no longer read (mitigations are always off).
run_env ok   SETUP_CPU_MITIGATIONS=on --dry-run --optimize
run_env ok   SETUP_CPU_MITIGATIONS=1 --dry-run --basic
# 1.22.13: --optimize ext=LIST changes the PHP extension set on any release.
run ok   --dry-run --optimize ext=-calendar,-gettext,-shmop,-ftp,-pdo,-pdo_mysql,-xmlreader
run ok   --dry-run --optimize ext=imagick
run ok   --dry-run --optimize ext=none
run ok   --dry-run --optimize ext=minimal
run ok   --dry-run --optimize ext=minimal,intl
run_msg "cannot compile this extension" --dry-run --optimize ext=xsl
run_msg "is not an extension name" --dry-run --optimize 'ext=bad;name'
run_msg "requires a list" --dry-run --optimize ext=
run_msg "cannot be combined with other names" --dry-run --optimize ext=none,intl

# ---------------------------------------------------------------------------
# 1.22.0: nginx built from source, --php ext=, memory gate, the migration plan
# of --optimize.
# ---------------------------------------------------------------------------
# --nginx installs the compiled nginx.
run ok   --dry-run --basic --nginx

# --php ext=LIST: names, -NAME, none; refused before --basic changes anything.
run ok   --dry-run --basic --php ext=intl,gmp
run ok   --dry-run --basic --php ext=INTL
run ok   --dry-run --basic --php ext=-intl
run ok   --dry-run --basic --php ext=none
run ok   --dry-run --basic --php ext=redis,igbinary
run_msg 'requires a list'          --dry-run --basic --php ext=
run_msg 'cannot be combined'       --dry-run --basic --php ext=none,intl
run_msg 'is not an extension name' --dry-run --basic --php ext=intl.so
run_msg 'is not an extension name' --dry-run --basic --php 'ext=intl;id'
run_msg 'cannot compile this extension' --dry-run --basic --php ext=oci8
run_msg 'not a purge option'       --dry-run --purge --php ext=intl
run fail --dry-run --php ext=intl
run fail --dry-run --basic --valkey ext=intl
run fail --dry-run --basic --nginx ext=intl
out=$(bash "$SCRIPT_DIR/setup.sh" --dry-run --basic --php ext=intl,gmp 2>&1)
if grep -qE '^PHP +:.* ext=intl,gmp( |$)' <<<"$out"; then
  PASS=$((PASS + 1)); printf 'PASS  the plan shows the requested ext= list\n'
else
  FAIL=$((FAIL + 1)); printf 'FAIL  the plan does not show the requested ext= list\n'
  grep -E '^PHP' <<<"$out" | sed 's/^/      /'
fi

# Memory gate (section 7): SETUP_MEM_TOTAL_MB stands in for the host's RAM in
# a dry run.  Below the 4 GB class (3500 MB) only nginx (and --basic,
# --others, static/Node sites) is allowed; refusals come before any change.
GATE='below the 4 GB class'
run_env_msg ok   SETUP_MEM_TOTAL_MB=2048 'Memory class : 2048 MB (below the 4 GB class' --dry-run --basic --nginx
run_env_msg ok   SETUP_MEM_TOTAL_MB=3499 'Memory class : 3499 MB' --dry-run --basic --nginx --others sysstat
run_env_msg fail SETUP_MEM_TOTAL_MB=2048 "$GATE" --dry-run --basic --php
run_env_msg fail SETUP_MEM_TOTAL_MB=3499 "$GATE" --dry-run --basic --php
run_env_msg fail SETUP_MEM_TOTAL_MB=2048 "$GATE" --dry-run --basic --valkey
run_env_msg fail SETUP_MEM_TOTAL_MB=2048 "$GATE" --dry-run --basic --mariadb user=u pass=p
run_env_msg fail SETUP_MEM_TOTAL_MB=2048 "$GATE" --dry-run --basic --elastic
run_env_msg fail SETUP_MEM_TOTAL_MB=2048 "$GATE" --dry-run --basic --nginx --php
run_env_msg ok   SETUP_MEM_TOTAL_MB=3500 'Memory class : 3500 MB (4 GB class' --dry-run --basic --php
run_env_msg ok   SETUP_MEM_TOTAL_MB=8192 'Memory class : 8192 MB (4 GB class' --dry-run --basic --nginx --php --valkey
run_env_msg fail SETUP_MEM_TOTAL_MB=2048 'needs PHP' --dry-run --domain a.example.com app=wordpress
run_env_msg fail SETUP_MEM_TOTAL_MB=2048 'needs PHP' --dry-run --domain a.example.com app=basic b.example.com app=xf
run_env ok   SETUP_MEM_TOTAL_MB=2048 --dry-run --domain a.example.com app=basic
run_env ok   SETUP_MEM_TOTAL_MB=2048 --dry-run --domain a.example.com app=node
run_env ok   SETUP_MEM_TOTAL_MB=2048 --dry-run --domain a.example.com app=pingvin
run_env_msg fail SETUP_MEM_TOTAL_MB=2048 "$GATE" --dry-run --upgrade-php=8.6
run_env ok   SETUP_MEM_TOTAL_MB=8192 --dry-run --upgrade-php=8.6
run_env ok   SETUP_MEM_TOTAL_MB=2048 --dry-run --optimize
# A malformed value is ignored (the host's RAM decides), never a failure.
run_env ok   SETUP_MEM_TOTAL_MB=2g --dry-run --basic --nginx
# The gate is checked before ext= is recorded: a small host is refused even
# with a valid list.
run_env_msg fail SETUP_MEM_TOTAL_MB=2048 "$GATE" --dry-run --basic --php ext=intl
run_env_msg ok   SETUP_MEM_TOTAL_MB=2048 'optimize scan only' --dry-run --optimize
# Outside --dry-run SETUP_MEM_TOTAL_MB is ignored with a warning (R39): an
# exported value must not let a 1-2 GB host build PHP, nor refuse a large
# one.  validate_all runs before the root check, so an unprivileged call
# prints the warning and then stops at "must be run as root" without
# changing anything.  Never run as root: the call would be a real install.
MEM_HOST_MB=$(awk '/^MemTotal:/ { print int($2 / 1024) }' /proc/meminfo 2>/dev/null)
if (( ${EUID:-$(id -u)} != 0 )); then
  run_env_msg fail SETUP_MEM_TOTAL_MB=2048 'SETUP_MEM_TOTAL_MB is ignored outside --dry-run' --basic --valkey
  if [[ ${MEM_HOST_MB:-0} =~ ^[0-9]+$ ]] && (( MEM_HOST_MB >= 4096 )); then
    out=$(env SETUP_MEM_TOTAL_MB=2048 bash "$SCRIPT_DIR/setup.sh" --basic --valkey 2>&1)
    if [[ $out != *"$GATE"* && $out == *"must be run as root"* ]]; then
      PASS=$((PASS + 1)); printf 'PASS  a real run ignores SETUP_MEM_TOTAL_MB (no gate refusal on a %s MB host)\n' "$MEM_HOST_MB"
    else
      FAIL=$((FAIL + 1)); printf 'FAIL  a real run honoured SETUP_MEM_TOTAL_MB\n'
      printf '%s\n' "$out" | grep -E 'GB class|root' | sed 's/^/      /'
    fi
  fi
fi

# ---------------------------------------------------------------------------
# 1.22.48: --centrifugo.  Validation reads the host (setup.sh's nginx binary,
# centrifugo.service, ss for ports 8000/8001), so
# every row runs against a private fixture: a fake nginx binary, empty unit
# and /etc/centrifugo directories, an ss that prints $CF_DIR/ss.out.
# run_cf ok|fail TEXT [VAR=value...] -- ARGS: TEXT (may be empty) must be
# printed; a VAR=value overrides the fixture.
# ---------------------------------------------------------------------------
CF_DIR=$TMP/centrifugo
mkdir -p "$CF_DIR/stub" "$CF_DIR/units" "$CF_DIR/etc" "$CF_DIR/root" "$CF_DIR/www"
printf '#!/bin/sh\ncat "%s/ss.out" 2>/dev/null\nexit 0\n' "$CF_DIR" > "$CF_DIR/stub/ss"
printf '#!/bin/sh\nexit 0\n' > "$CF_DIR/nginx"
chmod 755 "$CF_DIR/stub/ss" "$CF_DIR/nginx"
run_cf() {
  local expect=$1 text=$2 out rc
  shift 2
  local -a envs=(SETUP_TEST_DRY_FIXTURE=1 PATH="$CF_DIR/stub:$PATH" NGINX_BIN="$CF_DIR/nginx" CENTRIFUGO_BUILD_SYSTEMD_DIR="$CF_DIR/units"
    VALKEY_BUILD_SYSTEMD_DIR="$CF_DIR/units" CENTRIFUGO_ETC="$CF_DIR/etc" CENTRIFUGO_BUILD_ROOT="$CF_DIR/root"
    SETUP_WWW_ROOT="$CF_DIR/www")
  while (( $# )) && [[ $1 != -- ]]; do envs+=("$1"); shift; done
  shift
  out=$(env "${envs[@]}" bash "$SCRIPT_DIR/setup.sh" "$@" 2>&1)
  rc=$?
  if { [[ $expect == ok && $rc -eq 0 ]] || [[ $expect == fail && $rc -ne 0 ]]; } \
     && { [[ -z $text ]] || grep -qF -- "$text" <<<"$out"; }; then
    PASS=$((PASS + 1))
    printf 'PASS  rc=%d  %s%s\n' "$rc" "$*" "${text:+  [$text]}"
  else
    FAIL=$((FAIL + 1))
    printf 'FAIL  rc=%d expected=%s%s  %s\n' "$rc" "$expect" "${text:+ with \"$text\"}" "$*"
    printf '%s\n' "$out" | sed 's/^/      /' | head -6
  fi
  CF_OUT=$out
}
run_cf ok   'verified fail-closed (checksums.txt + GitHub asset digest' -- --dry-run --centrifugo
run_cf ok   'origins site-a.example; namespaces xf xf2 (each with its _typing twin)' -- --dry-run --centrifugo domain=site-a.example prefix=xf,xf2 conns=5000
run_cf fail 'collides with the typing namespace of prefix=xf' -- --dry-run --centrifugo prefix=xf,xf_typing
run_cf ok   'conns 5000 -> LimitNOFILE 65536, connection_limit 61440' -- --dry-run --centrifugo conns=5000
run_cf ok   '' -- --dry-run --centrifugo domain=site-a.example,www.site-a.example version=latest
run_cf ok   '' -- --dry-run --centrifugo version=6.11.0 xf=off nginx=off
run_cf ok   '' -- --dry-run --basic --nginx --php --centrifugo
run_cf ok   '' NGINX_BIN=/nonexistent -- --dry-run --centrifugo nginx=off
run_cf fail "needs setup.sh's nginx" NGINX_BIN=/nonexistent -- --dry-run --centrifugo
run_cf ok   'api/health 127.0.0.1:8001; memory engine' -- --dry-run --centrifugo
# engine= (Centrifugo's Redis engine on Valkey) was removed in 1.22.48.
run_cf fail "--centrifugo: unknown option 'engine'" -- --dry-run --centrifugo engine=valkey
run_cf fail 'wildcard origins are refused' -- --dry-run --centrifugo 'domain=*.site-a.example'
run_cf fail 'is not a valid domain name' -- --dry-run --centrifugo domain=-bad.example
run_cf fail 'prefix=x is invalid' -- --dry-run --centrifugo prefix=x
run_cf fail 'listed twice' -- --dry-run --centrifugo prefix=xf,xf
run_cf fail 'conns=abc is invalid' -- --dry-run --centrifugo conns=abc
run_cf fail 'conns=99 is invalid' -- --dry-run --centrifugo conns=99
run_cf fail 'only Centrifugo v6' -- --dry-run --centrifugo version=7.0.0
run_cf fail 'only Centrifugo v6' -- --dry-run --centrifugo version=5.4.0
run_cf fail 'is invalid (pin, latest' -- --dry-run --centrifugo version=6.x
run_cf fail 'xf=on is invalid' -- --dry-run --centrifugo xf=on
run_cf fail 'secret or apikey' -- --dry-run --centrifugo rotate=all
run_cf fail 'takeover=2 is invalid' -- --dry-run --centrifugo takeover=2
run_cf fail "unknown option 'port'" -- --dry-run --centrifugo port=8000
run_cf fail "unknown option 'secret'" -- --dry-run --centrifugo secret=abc
run_cf fail "unknown option 'key'" -- --dry-run --centrifugo key=abc
run_cf fail 'requires a value' -- --dry-run --centrifugo domain=
run_cf fail '' -- --dry-run --optimize --centrifugo
run_cf fail '' -- --dry-run --upgrade-php=8.6 --centrifugo
run_cf fail '' -- --dry-run --diagnostics --centrifugo
run_cf fail '' -- --dry-run --restart-all --centrifugo
run_cf ok   '' -- --dry-run --purge centrifugo
run_cf ok   'Purge order: centrifugo' -- --dry-run --purge --centrifugo
run_cf ok   'Purge order: centrifugo nginx' -- --dry-run --purge all
# A Centrifugo setup.sh did not install is refused unless takeover=1.
printf '[Service]\nExecStart=/usr/local/bin/centrifugo\n' > "$CF_DIR/units/centrifugo.service"
run_cf fail 'takeover=1 adopts it' -- --dry-run --centrifugo
printf '{}\n' > "$CF_DIR/etc/config.json"
run_cf ok   'imported from the existing config.json' -- --dry-run --centrifugo takeover=1
rm -f "$CF_DIR/units/centrifugo.service" "$CF_DIR/etc/config.json"
printf '{}\n' > "$CF_DIR/etc/config.json"
run_cf fail 'was not written by setup.sh' -- --dry-run --centrifugo
rm -f "$CF_DIR/etc/config.json"
# Ports 8000/8001 held by another process.
printf '%s\n' 'LISTEN 0 4096 127.0.0.1:8000 0.0.0.0:* users:(("python3",pid=999,fd=3))' > "$CF_DIR/ss.out"
run_cf fail 'port 8000 is already in use (pid 999, python3)' -- --dry-run --centrifugo
: > "$CF_DIR/ss.out"
# The plan never prints a secret: <generated> on a fresh host, <kept> with
# secrets.env, and no 96-hex value either way.
run_cf ok 'secrets <generated>' -- --dry-run --centrifugo
if ! grep -qE '[0-9a-f]{96}' <<<"$CF_OUT"; then PASS=$((PASS + 1)); printf 'PASS  the --centrifugo plan prints no secret (fresh host)\n'
else FAIL=$((FAIL + 1)); printf 'FAIL  the --centrifugo plan printed a 96-hex value\n'; fi
printf 'HMAC_SECRET=%s\nAPI_KEY=%s\n' "$(printf 'a%.0s' {1..96})" "$(printf 'b%.0s' {1..96})" > "$CF_DIR/etc/secrets.env"
run_cf ok 'secrets <kept>' -- --dry-run --centrifugo rotate=secret
if ! grep -qE '[0-9a-f]{96}' <<<"$CF_OUT" && grep -qF 'token secret rotated' <<<"$CF_OUT"; then
  PASS=$((PASS + 1)); printf 'PASS  the --centrifugo plan prints no secret (kept, rotate=secret)\n'
else FAIL=$((FAIL + 1)); printf 'FAIL  the --centrifugo plan printed a secret or missed the rotation\n'; fi
rm -f "$CF_DIR/etc/secrets.env"
# A mistyped secret= never reaches the run log.
CFLOG=$TMP/cf-log
mkdir -p "$CFLOG"
( cd "$CFLOG" && env PATH="$CF_DIR/stub:$PATH" NGINX_BIN="$CF_DIR/nginx" CENTRIFUGO_BUILD_SYSTEMD_DIR="$CF_DIR/units" \
    bash "$SCRIPT_DIR/setup.sh" --dry-run --centrifugo secret=topsecretvalue >/dev/null 2>&1 )
if ! grep -rqF topsecretvalue "$CFLOG"; then PASS=$((PASS + 1)); printf 'PASS  the run log never records a --centrifugo secret= value\n'
else FAIL=$((FAIL + 1)); printf 'FAIL  the run log recorded a --centrifugo secret= value\n'; fi

# The removed migration unit's hidden mode is an unknown argument.
run fail --dry-run --optimize --migrate-1.22-unit /tmp/report

# ---------------------------------------------------------------------------
# The 1.21-state guard: a host whose 1.22 migration never finished is refused
# by every mode with one message, before anything changes; --diagnostics and
# --purge still run.  The fixture STATE_DIR holds an unfinished state file
# and dpkg-query reports no packages, so no row depends on the runner.
# ---------------------------------------------------------------------------
GUARD_STATE="$TMP/guard-state"
mkdir -p "$GUARD_STATE"
printf 'complete=0\nnginx=done\n' > "$GUARD_STATE/migrate-1.22"
GUARD='This host is still in a setup.sh 1.21 state (unfinished 1.22 migration'
# run_guard ok|fail STATE_DIR TEXT ARGS...: the guard on, with STATE_DIR.
# fail: the call fails and prints TEXT; ok: it succeeds without TEXT.
run_guard() {
  local expect=$1 state=$2 text=$3
  shift 3
  local out rc
  out=$(env SETUP_LEGACY_121_CHECK=1 SETUP_STATE_DIR="$state" \
    SETUP_LEGACY_121_DPKG="$NOPKG/dpkg-query" bash "$SCRIPT_DIR/setup.sh" "$@" 2>&1)
  rc=$?
  if { [[ $expect == fail ]] && (( rc != 0 )) && grep -qF -- "$text" <<<"$out"; } \
     || { [[ $expect == ok ]] && (( rc == 0 )) && ! grep -qF -- "$text" <<<"$out"; }; then
    PASS=$((PASS + 1))
    printf 'PASS  rc=%d  1.21 guard (%s) %s\n' "$rc" "$expect" "$*"
  else
    FAIL=$((FAIL + 1))
    printf 'FAIL  rc=%d expected=%s 1.21 guard "%s"  %s\n' "$rc" "$expect" "$text" "$*"
    printf '%s\n' "$out" | sed 's/^/      /' | head -6
  fi
}
run_guard fail "$GUARD_STATE" "$GUARD" --dry-run --optimize
run_guard fail "$GUARD_STATE" "$GUARD" --dry-run --upgrade-php=8.6
run_guard fail "$GUARD_STATE" "$GUARD" --dry-run --basic --nginx
run_guard fail "$GUARD_STATE" "$GUARD" --dry-run --basic --php
run_guard fail "$GUARD_STATE" "$GUARD" --dry-run --basic --valkey
run_guard fail "$GUARD_STATE" "$GUARD" --dry-run --domain a.example.com
run_guard fail "$GUARD_STATE" "$GUARD" --dry-run --restart-all
run_guard ok   "$GUARD_STATE" "1.21 state" --dry-run --diagnostics
run_guard ok   "$GUARD_STATE" "1.21 state" --dry-run --purge nginx
# A clean host (no state file, no package) passes with the guard on.
run_guard ok   "$TMP/guard-clean" "1.21 state" --dry-run --optimize

printf '\nTOTAL pass=%d fail=%d\n' "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]]
