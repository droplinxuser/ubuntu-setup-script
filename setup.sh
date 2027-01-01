#!/usr/bin/env bash
# =============================================================================
#  setup.sh - Ubuntu 26.04 server provisioning
# =============================================================================
#  Usage is documented in usage() below and in the project notes.
#
#  Design notes:
#   * Runs as root only.
#   * Idempotent: every step can be re-run on an already configured machine.
#   * Only the services named on the command line are touched.
#   * nginx configuration is owned by
#     https://github.com/droplinxuser/server-configs-nginx (branch main)
#     and downloaded at install time.  PHP-FPM pool/php.ini templates
#     are non-nginx config and live locally in configs/php.  Do not add nginx
#     config content to this script; update the nginx repo.
#     Other vendor payloads that must be reproducible offline are embedded in
#     the "EMBEDDED PAYLOADS" section at the bottom.
#   * nginx, PHP (FPM + CLI) and Valkey are always built from upstream source
#     (tools/*-build.sh, lib/*-build.sh); there are no package modes.  Hosts
#     below the 4 GB class run nginx only (mem_gate_allows).
#   * Each service is timed; a summary is printed at the end.
#   * Every run mirrors its complete output to setup_<timestamp>.log in the
#     invocation directory so the log can be handed to a debugging agent.
#   * `--purge` stops/disables selected services and restores recorded basic
#     settings; it never removes packages, data, configuration or log files
#     (a purged source build loses its binaries, unit and links only).
#   * A host still in a setup.sh 1.21 state is refused (validate_all,
#     legacy_121_reason): v1.22.35 --optimize carries the one-time migration.
# =============================================================================

set -Eeuo pipefail
# 4.4 is the real floor: empty-array expansion under `set -u` and `wait` on
# a process-substitution PID (the log mirror) both need it.
if (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4) )); then
  printf '%s: bash 4.4 or newer is required (found %s)\n' "${0##*/}" "$BASH_VERSION" >&2
  exit 1
fi
shopt -s inherit_errexit 2>/dev/null || true
umask 022
# Providers often ship an ungenerated locale (e.g. en_PH.UTF-8), which makes
# apt/perl print noisy warnings. C.UTF-8 always exists on Ubuntu.
export LC_ALL=C.UTF-8

readonly SCRIPT_NAME="${0##*/}"
readonly SCRIPT_VERSION="1.22.104"
# Congestion control and qdisc for the OS profile.  The profile is
# hardware-derived on a fresh install and on --optimize alike (1.22.57,
# tuning_env_reset): a TCP_CC/QDISC line in /etc/default/setup-tuning or
# SETUP_TCP_CC/SETUP_QDISC in the environment is reported and ignored.
TCP_CC=bbr
QDISC=fq
# A bare ANUBIS exported in the operator's shell is not an option: only the
# host file and SETUP_ANUBIS (one run, recorded) decide the gate (1.22.52).
[[ ${SETUP_TEST_SOURCE_ONLY:-0} == 1 ]] || unset ANUBIS
# Where setup.sh installs, deletes and runs things is never taken from the
# operator's shell (1.22.53): an exported NGINX_ROOT=/etc/nginx made
# `--purge nginx` remove /etc/nginx, and SETUP_WATCHDOG_SRC chose the script
# a root timer runs every 30 s.  Only the unit tests (SETUP_TEST_SOURCE_ONLY=1)
# point these elsewhere; the build tools set their own when they source a
# library, without going through this driver.
# The dry-run matrix (tests/test-dry-run-matrix.sh) points a --dry-run at
# fixture paths with SETUP_TEST_DRY_FIXTURE=1 (1.22.58): a dry run reads
# the host and changes nothing, so the paths are kept only then.
SETUP_KEEP_TEST_PATHS=0
if [[ ${SETUP_TEST_SOURCE_ONLY:-0} == 1 ]]; then
  SETUP_KEEP_TEST_PATHS=1
elif [[ ${SETUP_TEST_DRY_FIXTURE:-0} == 1 && " $* " == *" --dry-run "* ]]; then
  SETUP_KEEP_TEST_PATHS=1
fi
if (( ! SETUP_KEEP_TEST_PATHS )); then
  unset NGINX_ROOT NGINX_BUILD_ROOT NGINX_BIN NGINX_LINK NGINX_UNIT_FILE NGINX_BUILD_CACHE NGINX_SYSTEMD_DIR NGINX_TMPFILES \
        PHP_BUILD_ROOT PHP_BUILD_CACHE PHP_BUILD_UNIT_DIR PHP_BUILD_ETC PHP_ACTIVE_FILE PHP_BUILD_TMPFILES \
        PHP_BUILD_TMPFILES_POOLS PHP_BUILD_LINK_BIN PHP_BUILD_LINK_SBIN PHP_BUILD_USR_BIN PHP_BUILD_BACKUP_DIR \
        PHP_BUILD_ALT_LINK PHP_BUILD_SCAN_CACHE PHP_BUILD_LIB \
        VALKEY_BUILD_ROOT VALKEY_BUILD_CACHE VALKEY_BUILD_LINK_DIR VALKEY_BUILD_SYSTEMD_DIR VALKEY_SOCKET_BACKUP_ROOT \
        CENTRIFUGO_BUILD_ROOT CENTRIFUGO_BUILD_CACHE CENTRIFUGO_BUILD_LINK_DIR CENTRIFUGO_BUILD_SYSTEMD_DIR \
        CENTRIFUGO_RUN_DIR CENTRIFUGO_ETC CENTRIFUGO_DEFAULTS CENTRIFUGO_CREDENTIALS CENTRIFUGO_NGINX_ETC \
        SETUP_WATCHDOG_STATE_DIR SETUP_WATCHDOG_BIN SETUP_WATCHDOG_SRC SETUP_WATCHDOG_SYSTEMD_DIR \
        SETUP_WATCHDOG_UNIT_DIRS SETUP_WATCHDOG_PHP_ETC SETUP_WATCHDOG_PHP_ROOT SETUP_WATCHDOG_VALKEY_CONF \
        SETUP_WATCHDOG_VALKEY_ROOT SETUP_WATCHDOG_ES_YML SETUP_WATCHDOG_CGROUP_ROOT SETUP_WATCHDOG_CENTRIFUGO_HEALTH \
        SETUP_WATCHDOG_CENTRIFUGO_HEALTH_B SETUP_WATCHDOG_CENTRIFUGO_SLOT \
        SETUP_WATCHDOG_ANUBIS_SOCK SETUP_WATCHDOG_PROC_ROOT \
        SETUP_PURGE_REDIS_TMPFILES SETUP_PURGE_REDIS_CLI_LINK SETUP_PHP_SESSIONCLEAN_DIR SETUP_PHP_SESSIONCLEAN_LIST \
        SETUP_CLOUD_HOSTNAME_CFG SETUP_BUILD_LOCK SETUP_RUN_LOCK SETUP_TUNING_FILE SETUP_BUILD_CPU_ATTEMPTS \
        APP_CACHE_CONFS APT_AUTO_UPGRADES_FILE APT_MIRROR_ARCHIVE_LIST APT_MIRROR_SECURITY_LIST APT_MIRROR_SOURCES \
        APT_SOURCES_ROOT NEEDRESTART_SETUP_CONF \
        CERTBOT_DIR CERTBOT_BACKUP_ROOT CERTBOT_ETC PHP_BUILD_NGINX SETUP_WWW_ROOT SETUP_PURGE_UNIT_DIR
fi
# Unit tests (SETUP_TEST_SOURCE_ONLY=1) never read the host's pins: a
# provisioned test host with STORAGE_CLASS=, TCP_CC= ... recorded made the
# stubbed classification checks report the pin instead of the stub.
# 1.22.70: the file is parsed, never sourced.  It was run as shell code by
# root on every run, after the unset above, so a `$(...)` in it ran as root
# and a NGINX_ROOT= or SETUP_WATCHDOG_SRC= line in it brought back the
# 1.22.53 hazard.  Only the keys setup.sh records (lib/overrides.sh
# RESET_KEEP_PINS; tests/unit/t-safety.sh keeps the lists equal) are read,
# as data: persist_tuning_var writes them with printf %q, so a value is
# plain, '...' or "..." quoted, or backslash-escaped.  A line holding an
# unquoted $, a backtick or $'...' is refused and reported; other keys
# (TCP_CC=, STORAGE_CLASS=, which the profile reset recomputes anyway, or
# a key an older release recorded and a newer one retired) are skipped
# before that check, so they are neither read nor reported.
SETUP_TUNING_KEYS=" XF_JOB_CRON NODE_MAJOR NODE_ALLOW_MAJOR_UPGRADE XF_MEMBER_GZIP CF_SELF_SIGNED SSL_REJECT_UNKNOWN_SNI PHP_EXT_EXTRA PHP_OPCACHE_FILE_OVERRIDE MARIADB_QUERY_CACHE PHP_PGO SERVICE_WATCHDOG SERVICE_WATCHDOG_HANG CENTRIFUGO CENTRIFUGO_VERSION CENTRIFUGO_DOMAINS CENTRIFUGO_PREFIXES CENTRIFUGO_CONNS CENTRIFUGO_XF CENTRIFUGO_NGINX ANUBIS UFW_SSH_LIMIT "
SETUP_TUNING_REFUSED=""
setup_tuning_load() { # file
  local line key val
  while IFS= read -r line || [[ -n $line ]]; do
    line=${line#"${line%%[![:space:]]*}"}
    [[ $line =~ ^(export[[:space:]]+)?([A-Z][A-Z0-9_]*)=(.*)$ ]] || continue
    key=${BASH_REMATCH[2]} val=${BASH_REMATCH[3]}
    [[ $SETUP_TUNING_KEYS == *" $key "* ]] || continue
    if [[ $val =~ ^\'([^\']*)\'$ ]]; then
      val=${BASH_REMATCH[1]}
    elif [[ $val =~ ^\"([^\"\\\$\`]*)\"$ ]]; then
      val=${BASH_REMATCH[1]}
    elif [[ $val =~ ^([^\'\"\$\`\\[:space:]]|\\.)*$ ]]; then
      val=$(printf '%s' "$val" | sed 's/\\\(.\)/\1/g')
    else
      SETUP_TUNING_REFUSED+="${SETUP_TUNING_REFUSED:+ }$key"
      continue
    fi
    printf -v "$key" '%s' "$val"
  done < "$1"
}
if [[ ${SETUP_TEST_SOURCE_ONLY:-0} != 1 && -r /etc/default/setup-tuning ]]; then
  setup_tuning_load /etc/default/setup-tuning
fi
# The environment wins over the host file so a one-off run can be tested.
TCP_CC="${SETUP_TCP_CC:-$TCP_CC}"
QDISC="${SETUP_QDISC:-$QDISC}"
[[ $TCP_CC =~ ^[a-z0-9_]+$ ]] || TCP_CC=bbr
[[ $QDISC =~ ^[a-z0-9_]+$ ]] || QDISC=fq
# OPcache JIT: the tracing JIT is always on for the pool (buffer OPcache/8,
# 32..128 MB, with tuned hotness thresholds (64/127/16/64) on 3+ CPU hosts and a
# conservative set on 1-2 CPU hosts; measured +5% on the CPU-bound XenForo
# member tiers and neutral-to-positive on WordPress, see
# tests/stress-site/RESULTS.md); there is no mode switch, and WordPress roots
# use it too.  Guest-cache page compression: PHP gzips the output of
# WordPress and Chevereto document roots that sit behind the FastCGI guest
# cache, so the cache stores the compressed page instead of nginx compressing
# every hit (see php_page_gzip_roots).  The SETUP_PHP_JIT_WORDPRESS and
# SETUP_PHP_PAGE_GZIP opt-outs were removed in 1.22.50 and are not read.
# XenForo job runner.  XenForo runs its job queue (cron tasks, search
# indexing, XFMG video transcoding) inside member page requests by default
# ("Job run trigger: activity-based").  With the admin option switched to
# server-based, a scheduler has to run `cmd.php xf:run-jobs` instead, so
# setup.sh installs one managed crontab entry that runs the queue of every
# XenForo root under /var/www once a minute as the PHP user.  Running it as
# www-data also stops the root-owned data directories a root CLI run leaves
# behind (nginx then returns 403 for every file below them; 16% of the
# requests on one audited host).  SETUP_XF_JOB_CRON=0 drops the entry and is
# persisted in the same host file (XF_JOB_CRON).
XF_JOB_CRON="${XF_JOB_CRON:-1}"
XF_JOB_CRON_PERSIST=0
if [[ -n ${SETUP_XF_JOB_CRON+x} ]]; then
  XF_JOB_CRON=$SETUP_XF_JOB_CRON
  XF_JOB_CRON_PERSIST=1
fi
[[ $XF_JOB_CRON == 0 ]] || XF_JOB_CRON=1
# Cloudflare-proxied sites (DNS only at Cloudflare, SSL mode "Full") use the
# host's self-signed certificate; --optimize moves their vhosts off certbot,
# checks them through Cloudflare and purges certbot when nothing else uses
# it (lib/web.sh, cloudflare_tls_migrate).  SETUP_CF_SELF_SIGNED=0 or
# CF_SELF_SIGNED=0 in /etc/default/setup-tuning leaves certbot certificates
# alone.
CF_SELF_SIGNED_PERSIST=0
if [[ -n ${SETUP_CF_SELF_SIGNED+x} ]]; then
  CF_SELF_SIGNED_PERSIST=1
fi
CF_SELF_SIGNED="${SETUP_CF_SELF_SIGNED:-${CF_SELF_SIGNED:-1}}"
[[ $CF_SELF_SIGNED == 0 ]] || CF_SELF_SIGNED=1
# The UFW SSH rule (lib/os.sh configure_ufw): 1 (default) `ufw limit`, 0 a
# plain ALLOW.  SETUP_UFW_SSH_LIMIT is recorded as UFW_SSH_LIMIT in
# /etc/default/setup-tuning (1.22.60): a later plain --optimize used to put
# the limit back and lock the automation host out again.
UFW_SSH_LIMIT_PERSIST=0
if [[ -n ${SETUP_UFW_SSH_LIMIT+x} ]]; then
  UFW_SSH_LIMIT_PERSIST=1
fi
UFW_SSH_LIMIT="${SETUP_UFW_SSH_LIMIT:-${UFW_SSH_LIMIT:-1}}"
[[ $UFW_SSH_LIMIT == 0 ]] || UFW_SSH_LIMIT=1
# Unknown-SNI rejection on the catch-all HTTPS server (lib/web.sh,
# tune_default_tls_reject): auto (default) skips it when a vhost trusts a
# reverse proxy outside Cloudflare, 1 forces it on, 0 off.
SSL_REJECT_UNKNOWN_SNI="${SETUP_SSL_REJECT_UNKNOWN_SNI:-${SSL_REJECT_UNKNOWN_SNI:-auto}}"
[[ $SSL_REJECT_UNKNOWN_SNI =~ ^(auto|0|1)$ ]] || SSL_REJECT_UNKNOWN_SNI=auto
# XenForo page compression.  XenForo gzips every page itself at level 9
# (15% of member-page PHP CPU on the audit host).  With XF_MEMBER_GZIP=nginx
# (default) a managed block at the end of each XenForo src/config.php keeps
# XenForo's gzip for guests -- the FastCGI guest cache stores that compressed
# body, so a hit costs no compression -- and turns it off for visitors with a
# session cookie, whose pages nginx compresses (Brotli level 2, gzip level 4).
# SETUP_XF_MEMBER_GZIP=xenforo removes the block; the choice is persisted in
# /etc/default/setup-tuning.  Since server-configs-nginx 1.6.56 the uncached
# nginx handler withholds Accept-Encoding from PHP, so uncached pages are
# compressed by nginx whatever the block says (new installs included); the
# block remains a second guard for hosts on an older tree.  Anything
# but xenforo means the web server compresses, so it reads as nginx.
XF_MEMBER_GZIP="${XF_MEMBER_GZIP:-nginx}"
XF_MEMBER_GZIP_PERSIST=0
if [[ -n ${SETUP_XF_MEMBER_GZIP+x} ]]; then
  XF_MEMBER_GZIP=$SETUP_XF_MEMBER_GZIP
  XF_MEMBER_GZIP_PERSIST=1
fi
[[ $XF_MEMBER_GZIP == xenforo ]] || XF_MEMBER_GZIP=nginx
# CPU vulnerability mitigations (Spectre/Meltdown/MDS/Retbleed...).  Since
# 1.22.5 every --basic and --optimize adds `mitigations=off` to the kernel
# command line through a managed GRUB drop-in (effective after the next
# reboot; lib/os.sh configure_cpu_mitigations).  There is no option (1.22.41);
# --purge basic removes it.
# Measured on the Xeon E-2236 (PTI + IBRS): see tests/stress-site/RESULTS.md.
CPU_MITIGATIONS="${CPU_MITIGATIONS:-}"
# Node.js major installed by --others nodejs.  NodeSource publishes one APT
# line per major, so this value decides what `apt-get install nodejs` resolves
# to.  A major change swaps NODE_MODULE_VERSION (the native-addon ABI), so a
# host that already runs another major is left alone unless the switch is
# explicitly allowed: prebuilt addons die otherwise (soketi 1.6.1 bundles a
# uWebSockets.js with Node 14/16/18 binaries only, so upgrading 18 -> 26 broke
# a live websocket service).  Pin a host with SETUP_NODE_MAJOR or
# /etc/default/setup-tuning (NODE_MAJOR=18), and allow a one-off switch with
# SETUP_NODE_ALLOW_MAJOR_UPGRADE=1.
NODE_MAJOR="${SETUP_NODE_MAJOR:-${NODE_MAJOR:-26}}"
[[ $NODE_MAJOR =~ ^[0-9]+$ ]] || NODE_MAJOR=26
NODE_ALLOW_MAJOR_UPGRADE="${SETUP_NODE_ALLOW_MAJOR_UPGRADE:-${NODE_ALLOW_MAJOR_UPGRADE:-0}}"
[[ $NODE_ALLOW_MAJOR_UPGRADE == 1 ]] || NODE_ALLOW_MAJOR_UPGRADE=0
NODE_MAJOR_SWITCH_BLOCKED=0
# Centrifugo for the USS Accelerator add-on (--centrifugo, 1.22.48): the
# choices of the last run, recorded in /etc/default/setup-tuning so
# --optimize keeps them (never a secret: those live in
# /etc/centrifugo/secrets.env).  SETUP_CENTRIFUGO_* wins for one run; an
# option on the command line wins over both (lib/centrifugo.sh).
CENTRIFUGO="${SETUP_CENTRIFUGO:-${CENTRIFUGO:-0}}"
CENTRIFUGO_VERSION="${SETUP_CENTRIFUGO_VERSION:-${CENTRIFUGO_VERSION:-pin}}"
CENTRIFUGO_DOMAINS="${SETUP_CENTRIFUGO_DOMAINS:-${CENTRIFUGO_DOMAINS:-auto}}"
CENTRIFUGO_PREFIXES="${SETUP_CENTRIFUGO_PREFIXES:-${CENTRIFUGO_PREFIXES:-xf}}"
CENTRIFUGO_CONNS="${SETUP_CENTRIFUGO_CONNS:-${CENTRIFUGO_CONNS:-auto}}"
CENTRIFUGO_XF="${SETUP_CENTRIFUGO_XF:-${CENTRIFUGO_XF:-auto}}"
CENTRIFUGO_NGINX="${SETUP_CENTRIFUGO_NGINX:-${CENTRIFUGO_NGINX:-auto}}"
[[ $CENTRIFUGO == 1 ]] || CENTRIFUGO=0
# The optional Anubis challenge for uncached PHP pages (--nginx anubis=on,
# --optimize anubis=on, 1.22.51; lib/anubis.sh).  Off by default; the host
# file's ANUBIS is read above, SETUP_ANUBIS wins for one run.
ANUBIS="${ANUBIS:-0}"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
# The path shown in the run log.  Captured here because BASH_SOURCE[0] inside
# a sourced lib/*.sh names the library, not the driver the operator ran.
readonly SCRIPT_INVOKED_AS="${BASH_SOURCE[0]}"
# SETUP_STATE_DIR lets the unit tests (and a chroot/image build) use a private
# state directory instead of the live host state.
readonly STATE_DIR="${SETUP_STATE_DIR:-/var/lib/setup.sh}"
readonly BACKUP_DIR="${STATE_DIR}/backup"
# Every service writes its logs below this single directory so an operator can
# collect one tree (tar -czf /tmp/logs.tgz -C /var/www logs) for inspection.
readonly LOG_ROOT="/var/www/logs"
# nginx configuration is owned by this repository, not by setup.sh.
# Point CONFIG_SOURCE_DIR at a local checkout for testing.
# 1.22.70: each release pins one commit of each repository and the SHA-256
# of its files (tools/pin-trees.sh writes these four lines; lib/util.sh
# pinned_tree_ok refuses a download that does not match).  Another ref or
# URL from the environment is used unverified, with a warning.
readonly CONFIG_REPO_PIN="9a8c87ed5b84febe944c86ea65883dac2145e54e"
readonly CONFIG_TREE_SHA256="05c1a6d32af2c362abf5ab456cba615a4798b1f750a0366da102d48c2a1e37c5"
readonly MYSQLBACKUP_REPO_PIN="8fa8d0166ea453a6a027ca9083a02446294d7a21"
readonly MYSQLBACKUP_TREE_SHA256="5b3c6efd960c124aa380eb78f9f775b4dcb84bc64ac83a4afdf345531d105e7c"
readonly CONFIG_REPO_DEFAULT_URL="https://github.com/droplinxuser/server-configs-nginx"
readonly MYSQLBACKUP_REPO_DEFAULT_URL="https://github.com/droplinxuser/mysqlbackup"
readonly CONFIG_REPO_URL="${CONFIG_REPO_URL:-$CONFIG_REPO_DEFAULT_URL}"
readonly CONFIG_REPO_REF="${CONFIG_REPO_REF:-$CONFIG_REPO_PIN}"
CONFIG_SOURCE_DIR="${CONFIG_SOURCE_DIR:-}"
CONFIG_TEMP_DIR=""
# The MariaDB backup utility (mysqlbkup.sh) is downloaded the same way, from
# its own repository, when MariaDB is installed; it is not embedded.  It is
# pinned like the nginx tree (above); MYSQLBACKUP_SOURCE_DIR points at a
# local checkout (testing/offline).
readonly MYSQLBACKUP_REPO_URL="${MYSQLBACKUP_REPO_URL:-$MYSQLBACKUP_REPO_DEFAULT_URL}"
readonly MYSQLBACKUP_REPO_REF="${MYSQLBACKUP_REPO_REF:-$MYSQLBACKUP_REPO_PIN}"
MYSQLBACKUP_SOURCE_DIR="${MYSQLBACKUP_SOURCE_DIR:-}"
# Dumps kept per database (one a night): a week.  Older dumps are deleted by
# mysqlbkup.sh after each verified new dump.
readonly MYSQLBKUP_KEEP=7
readonly CRON_BEGIN="# BEGIN setup.sh managed cron"
readonly CRON_END="# END setup.sh managed cron"
# Keep web content owned by www-data without touching the shared log tree.
# MariaDB, Valkey and Elasticsearch own subdirectories below /var/www/logs; a
# blanket recursive chown changes their owner to www-data and their next start
# or restart fails to open/rotate logs ("Permission denied", errno 13).
# 1.22.41: -execdir, not -exec.  The job runs as root over a tree www-data
# can write; with -exec, chown resolved each full path again, so a www-data
# process that swapped a parent directory for a symlink between find's read
# and the chown could have root chown any file (/etc/shadow) to www-data.
# -execdir runs chown from the file's own directory (./name, -h: never the
# link target), and only entries not already www-data:www-data are touched.
readonly CRON_WWW_CHOWN='/usr/bin/find /var/www -mindepth 1 \( -path /var/www/logs -o -path /var/www/mysql_database -o -name "*.log" -o -name "wp-config.php" \) -prune -o \( ! -user www-data -o ! -group www-data \) -execdir /usr/bin/chown -h www-data:www-data {} +'
# WordPress ships its own pseudo-cron.  When the hardening step disables it
# (DISABLE_WP_CRON), this managed entry runs every site's wp-cron.php as the
# PHP user so scheduled posts, updates and plugin jobs still fire.
# /usr/bin/php stays the path: cron's PATH has no /usr/local/bin, and the
# source build links /usr/bin/php to the active CLI wherever dpkg no longer
# owns it (php_build_links).
# Keeping the string also keeps every managed crontab byte-identical.
readonly CRON_WP_CRON='/usr/bin/find /var/www -maxdepth 6 -type f -name wp-config.php ! -path "*/mysql_database/*" ! -path "*/backup*/*" ! -path "*/.old/*" -exec /usr/bin/dirname {} \; | while IFS= read -r d; do [ -f "$d/wp-cron.php" ] && /usr/sbin/runuser -u www-data -- /usr/bin/php "$d/wp-cron.php"; done'
# XenForo job runner (XF_JOB_CRON): every XenForo root under /var/www runs its
# queue once a minute as the PHP user.  --max-execution-time keeps one run
# inside the minute; XenForo's own job lock prevents overlapping runners.
# No "%" may appear here: crontab treats it as a newline.
readonly CRON_XF_JOBS='/usr/bin/find /var/www -maxdepth 6 -type f -path "*/src/config.php" ! -path "*/mysql_database/*" ! -path "*/backup*/*" ! -path "*/.old/*" -exec /usr/bin/dirname {} \; | while IFS= read -r d; do r=$(/usr/bin/dirname "$d"); [ -f "$r/cmd.php" ] && [ -f "$d/XF.php" ] && /usr/sbin/runuser -u www-data -- /usr/bin/php "$r/cmd.php" xf:run-jobs --max-execution-time=50 >/dev/null 2>&1; done'
# The nightly backup's priority prefix (1.22.87, write_cron).
readonly CRON_BACKUP_PRIO='/usr/bin/nice -n 10 /usr/bin/ionice -c2 -n7'
readonly MARIADB_BEGIN="# BEGIN setup.sh managed mariadb"
readonly MARIADB_END="# END setup.sh managed mariadb"
readonly ES_BEGIN="# BEGIN setup.sh managed elasticsearch"
readonly ES_END="# END setup.sh managed elasticsearch"

export DEBIAN_FRONTEND=noninteractive
# needrestart runs after every apt call and, in its automatic mode, restarts
# each service that maps an upgraded library.  It is suspended for the whole
# run, so no package step restarts a live service by accident (1.22.86: the
# certbot purge in --optimize could).  restart_outdated_services lifts this on a
# host that serves nothing yet.
export NEEDRESTART_SUSPEND=1
export NEEDRESTART_MODE=l
export APT_LISTCHANGES_FRONTEND=none
# The build tools save upstream version lookups for an hour.  A run looks every
# version up itself once and then keeps that answer, so a release published
# since an earlier check or dry run is never missed (1.22.85).
SETUP_BUILD_RESOLVE_SINCE=$(date +%s)
export SETUP_BUILD_RESOLVE_SINCE
# Wait for a concurrent apt/dpkg run instead of failing outright (package
# management tools often hold the lock briefly).
APT_OPTS=(-y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold
          -o DPkg::Lock::Timeout=300 -o Dpkg::Use-Pty=0
          -o Acquire::Retries=3 -o Acquire::http::Timeout=30)

if [[ -t 1 ]]; then
  C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_RED=$'\033[31m'
  C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_BLUE=$'\033[34m'
else
  C_RESET=""; C_BOLD=""; C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""
fi


# ---------------------------------------------------------------------------
# Module layout: the implementation lives in lib/*.sh and is sourced in
# dependency order.  Keep each block in the same order: later modules
# define functions that earlier top-level statements may call at run time.
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

# shellcheck source=lib/cli.sh
source "${SCRIPT_DIR}/lib/cli.sh"

# shellcheck source=lib/validate.sh
source "${SCRIPT_DIR}/lib/validate.sh"

# shellcheck source=lib/util.sh
source "${SCRIPT_DIR}/lib/util.sh"

# shellcheck source=lib/os.sh
source "${SCRIPT_DIR}/lib/os.sh"

# shellcheck source=lib/overrides.sh
source "${SCRIPT_DIR}/lib/overrides.sh"

# shellcheck source=lib/web.sh
source "${SCRIPT_DIR}/lib/web.sh"

# shellcheck source=lib/services.sh
source "${SCRIPT_DIR}/lib/services.sh"

# shellcheck source=lib/purge.sh
source "${SCRIPT_DIR}/lib/purge.sh"

# shellcheck source=lib/runner.sh
source "${SCRIPT_DIR}/lib/runner.sh"

# shellcheck source=lib/optimize.sh
source "${SCRIPT_DIR}/lib/optimize.sh"

# shellcheck source=lib/security.sh
source "${SCRIPT_DIR}/lib/security.sh"

# shellcheck source=lib/service-optimizers.sh
source "${SCRIPT_DIR}/lib/service-optimizers.sh"

# shellcheck source=lib/diagnostics.sh
source "${SCRIPT_DIR}/lib/diagnostics.sh"

# shellcheck source=lib/restart.sh
source "${SCRIPT_DIR}/lib/restart.sh"

# shellcheck source=lib/payloads.sh
source "${SCRIPT_DIR}/lib/payloads.sh"

# shellcheck source=lib/php-upgrade.sh
source "${SCRIPT_DIR}/lib/php-upgrade.sh"

# shellcheck source=lib/php-build.sh
source "${SCRIPT_DIR}/lib/php-build.sh"

# shellcheck source=lib/nginx-build.sh
source "${SCRIPT_DIR}/lib/nginx-build.sh"
# shellcheck source=lib/valkey-build.sh
source "${SCRIPT_DIR}/lib/valkey-build.sh"
# shellcheck source=lib/centrifugo-build.sh
source "${SCRIPT_DIR}/lib/centrifugo-build.sh"
# shellcheck source=lib/centrifugo-slots.sh
source "${SCRIPT_DIR}/lib/centrifugo-slots.sh"
# shellcheck source=lib/centrifugo.sh
source "${SCRIPT_DIR}/lib/centrifugo.sh"
# shellcheck source=lib/anubis.sh
source "${SCRIPT_DIR}/lib/anubis.sh"
anubis_opts_load
# shellcheck source=lib/watchdog.sh
source "${SCRIPT_DIR}/lib/watchdog.sh"

# Tests source this file with SETUP_TEST_SOURCE_ONLY=1 to exercise the pure
# helper functions without running an installation.
if [[ ${SETUP_TEST_SOURCE_ONLY:-0} != 1 ]]; then
  main "$@"
fi
