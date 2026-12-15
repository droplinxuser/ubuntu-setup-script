# shellcheck shell=bash
# Sourced by setup.sh (not executed directly).  Variables defined here are
# consumed by other modules, so SC2034 (unused) is not meaningful in a module.
# shellcheck disable=SC2034
# ---------------------------------------------------------------------------
# Command line
# ---------------------------------------------------------------------------
declare -A ENABLED=()
declare -A OPT=()
declare -A DOMAIN_APP=()
# Per-domain database provisioning (--domain ... db= user= pass= sql=).
declare -A DOMAIN_DB=()
declare -A DOMAIN_DB_USER=()
declare -A DOMAIN_DB_PASS=()
declare -A DOMAIN_SQL=()
OTHERS=()
DOMAINS=()
PURGE=0
OPTIMIZE=0
DIAGNOSTICS=0
RESTART_ALL=0
DRY_RUN=0
# --upgrade-php=X.Y: replace the installed PHP with another version while
# keeping the extension set and custom configuration.  Empty means off.
UPGRADE_PHP=""
UPGRADE_PHP_SEEN=0
PURGE_TARGETS=()
PURGE_ORDER=()
SERVICE_ORDER=(basic nginx php mariadb valkey centrifugo elastic others domain)
# Apply order per mode.  main() and run_optimize() used to repeat these lists
# inline; one definition keeps them from drifting.  PHP goes first in
# --optimize because it owns the FastCGI socket nginx points at; --purge has
# its own dependency order in build_purge_order().  Centrifugo is not in
# INSTALL_ORDER: main() installs it after --domain, because its origins and
# nginx wiring come from the XenForo vhosts that step may create.
INSTALL_ORDER=(nginx php mariadb valkey elastic)
OPTIMIZE_ORDER=(php nginx mariadb valkey centrifugo elastic)
declare -A SVC_STATUS=()
declare -A SVC_SECONDS=()

usage() {
  cat <<'EOF'
Usage:
  setup.sh --basic [host=FQDN] [time=REGION/CITY] [auto_updates=on|off] [SERVICES]
  setup.sh --domain DOMAIN [DOMAIN...]
  setup.sh --centrifugo [OPTIONS]

Basic (always required for an install; all values are optional):
  --basic [host=custom.host] [time=Asia/Manila] [auto_updates=on|off]
    Automatic (no option since 1.22.41):
      server type  dedicated or VPS, detected (systemd-detect-virt/DMI/cgroup)
      swap         added only when swap is below the target: half of RAM,
                   1-8 GB (4 GB on a VPS)
      mitigations  always off: every --basic and --optimize boots the host
                   with mitigations=off (no PTI/IBRS/MDS clearing; for
                   single-tenant, key-only hosts).  GRUB only, applied at
                   the next reboot; --purge basic removes it.
    host     auto-generated when omitted: <threads>c-<RAM>g-<storage>
             e.g. 8c-32g-1T (8 threads, 32 GB RAM, 1 TB storage)
    time     defaults to Asia/Manila
    auto_updates  off by default (1.22.38).  on enables unattended-upgrades
             (apt security upgrades) and the daily setup-build-refresh.timer
             rebuild and activation of a newer nginx/PHP/Valkey release;
             off writes APT::Periodic Update-Package-Lists/Unattended-Upgrade
             "0", disables unattended-upgrades (the package stays) and
             limits the refresh timer to retrying a CPU-change rebuild that
             failed (no newer release).  Recorded as AUTO_UPDATES in
             /etc/default/setup-tuning;
             SETUP_AUTO_UPDATES=0|1 does the same.  With it off nothing
             patches the host on its own: run --optimize (it upgrades the apt
             packages since 1.22.44)
             regularly.

Services (optional; only the ones listed are installed):
  --nginx [anubis=on|off]
      nginx (latest mainline from nginx.org, built from source) and its
      configuration tree (server-configs-nginx layout under /etc/nginx).
      anubis=on (off by default; recorded as ANUBIS in
      /etc/default/setup-tuning, SETUP_ANUBIS=0|1 for one run) adds a
      proof-of-work challenge to uncached PHP pages only: the first one a
      visitor without a pass cookie opens gets the challenge (429) in place
      of the page, and a solved challenge sets a signed 7-day pass cookie
      bound to the address.  Guest-cache hits, static files, WebSockets,
      loopback, the search engines' published crawler ranges (refreshed
      daily), login/register/search POSTs, attachments, feeds and oEmbed
      never see it; AJAX, API routes and form POSTs are limited per address.
      Anubis is compiled on the host from the project's fork with a
      temporary Go toolchain; if it stops, pages are served without the
      check.  off removes the gate, its unit, binary, key and verdict cache.
  --php       [ver=8.5] [ext=LIST]
      ver          PHP series to build (default: the newest php.net release;
                   any series from 8.1 on)
      ext          extensions to add to the per-application set, comma-
                   separated (e.g. ext=intl,gmp); -NAME drops one you added,
                   none clears the list.  Persisted as PHP_EXT_EXTRA; names
                   the source build cannot compile are refused up front.
      Automatic (no option since 1.22.41): the PHP-FPM worker count (static,
      from CPUs, storage and where the database runs) and the worker recycle
      count (threads x 1024).
  --mariadb   user=demo pass=temp [size=4gb|auto] [bind=127.0.0.1[,ADDR...]|IPV4]
      size     auto (default) = live data+index plus 5% from the shared
               memory plan (128 MB minimum; capped at 80% of RAM when
               MariaDB is the only data service, otherwise at RAM/2); a
               larger live pool is shrunk to it online.  A fresh install
               with nothing to measure uses a RAM floor.  The redo log is
               25% of the pool.  Room is left for Elasticsearch, Valkey
               and PHP workers.
      bind     comma-separated IPv4 addresses and/or ::1 (default 127.0.0.1)
               IPV4 auto-detects the server's public IPv4; on NAT it falls
               back to the local outbound IPv4
               e.g. bind=127.0.0.1,2.3.4.5  or  bind=127.0.0.1,IPV4
  --valkey    [ram=2g] [policy=allkeys-lru]
      ram        maxmemory (default: live working set +20%, 128 MB minimum,
                 from the shared memory plan); with sessions in Valkey, size
                 it to hold sessions plus cache
      policy     maxmemory-policy (default allkeys-lru; noeviction was
                 removed; an adopted AOF store keeps it).  Sessions survive
                 clean restarts through the RDB snapshot (a crash or power
                 loss starts the cache empty) and may be evicted under
                 memory pressure; never volatile-*, which
                 evicts the TTL-carrying session keys first
      network    socket only (port 0): --optimize
                 moves WordPress (Redis Object Cache), XenForo, Chevereto,
                 PHP sessions and Pingvin to /run/valkey/valkey.sock; TCP
                 stays, with a warning, only while a client it cannot move
                 still uses it
  --elastic   [ram=4g|auto] [host=localhost]
      ram        JVM heap (default: auto = index store / 4, clamped to
                 512 MB..25% of RAM (31 GB ceiling); the page cache serves
                 the index)
  --others    smartmon nvme gif nodejs sysstat
              (or: --others all)
      nvme-cli is installed only on a dedicated server with NVMe storage.
      sysstat    sar/iostat performance history

Centrifugo (realtime server for the USS Accelerator XenForo add-on;
standalone on a host with setup.sh's nginx, Ubuntu 22.04, 24.04 or 26.04,
or with --basic on a fresh 26.04 install):
  --centrifugo [domain=auto|NAME[,NAME]] [prefix=xf[,xf2]] [conns=auto|N]
               [version=pin|6.X.Y|latest] [xf=auto|off] [nginx=auto|off]
               [rotate=secret|apikey] [takeover=1]
      Centrifugo v6, the verified upstream release binary (checksums.txt
      and GitHub's asset digest must both match; cosign when installed),
      on loopback only: WebSocket 127.0.0.1:8000, API and health
      127.0.0.1:8001, no firewall change.  The token secret and API key are
      generated once into /etc/centrifugo/secrets.env (0600), never taken
      on the command line and never printed; /root/centrifugo-credentials.txt
      (0600) holds the ACP values.  A re-run with the same options changes
      nothing.
      domain    browser origins: auto = every server_name of the 443 blocks
                of each XenForo vhost that runs the add-on; or a list
                (no wildcards)
      prefix    channel namespaces, one per board plus its <prefix>_typing
                twin (the add-on's ussAccRealtimeChannelPrefix; default xf)
      conns     expected peak member sockets (auto: one per MB of RAM,
                2000..10000; N plans more); sizes LimitNOFILE, the memory
                booking and nginx's connection table
      version   pin (centrifugo-build.conf: latest) | 6.X.Y | latest (newest
                6.x; never v7)
      xf        auto writes $config['ussAccelerator']['realtime'] into each
                add-on board's src/config.php (managed block); off prints
                nothing there (the line is in the credentials file)
      nginx     auto adds include h5bp/location/xf_centrifugo.conf to each
                add-on vhost's 443 server block (nginx -t, rollback); off
                leaves the vhosts alone
      rotate    secret: new token secret, the old one stays valid 24 h
                (SIGHUP, sockets survive); apikey: new API key (one restart)
      takeover  1 adopts a Centrifugo setup.sh did not install (its secrets
                are imported); without it such a host is refused
      --optimize, --restart-all, --diagnostics and the watchdog pick it up;
      --purge centrifugo removes the unit, binaries, vhost includes and
      config.php blocks and keeps /etc/centrifugo (secrets included).

Source builds (always; there are no package modes):
      nginx, PHP (FPM and CLI) and Valkey are compiled from their upstream
      releases with clang -O3 -march=native, hardening, LTO (ThinLTO for
      nginx and PHP, full LTO for Valkey) and BOLT,
      with only the modules the host's applications need.  Downloads are
      verified (nginx PGP signatures, php.net and valkey-hashes SHA-256).
      A build failure stops the install and names the build log; nothing
      is half-installed.  With AUTO_UPDATES=1 (off by default since
      1.22.38) a daily timer rebuilds in the background when a new release
      or a changed extension set needs it; otherwise the next --optimize
      does.  The running binary serves until the new one passes its checks.
      After a CPU change the services stay down until
      setup-build-cpu.service has rebuilt them for the new CPU (no generic
      fallback binary; the daily timer retries a failed rebuild whatever
      AUTO_UPDATES says).  Use --php ext= to add PHP
      extensions.

Small hosts (below the 4 GB class, MemTotal under 3500 MB):
      nginx only.  --php, --valkey, --mariadb, --elastic, --upgrade-php and
      --domain apps that need PHP (everything but basic, node and pingvin)
      are refused before anything changes; --optimize tunes nginx and
      leaves an existing PHP or Valkey as it is (reported).

Domain setup (standalone; nginx + MariaDB must already be installed/running):
  --domain DOMAIN [app=TYPE] [db=NAME [user=U pass=P] [sql=FILE]] [DOMAIN ...]
      Creates, per domain:
        /var/www/<domain>/public/
        /etc/nginx/ssl/<domain>/          (self-signed, for Cloudflare Full
                                           mode; replace with your own)
        /etc/nginx/conf.d/<domain>.conf   (full vhost from the nginx repo's
                                           conf.d/templates; the basic
                                           template when app= is omitted)
      app=TYPE inside a --domain group: one app= after the whole list
      applies to every domain in the group; otherwise each app= belongs to
      the domain just before it (one before any domain is the group
      default). TYPE is one of:
        basic (default) xf wordpress flarum pingvin chevereto polr lychee
        shlink sfs php node
      A PHP app adds its extension set to the PHP build; PHP is rebuilt
      first when the set grows.
      db=NAME            create the MariaDB database (only when declared)
      user=U pass=P      create that user with ALL privileges on db= only
                         (localhost, 127.0.0.1 and ::1); both are required
      sql=FILE           import a dump (.sql, .sql.gz, .xz, .zst, .bz2)
                         into db= when the database is still empty, then
                         re-size the MariaDB profile for the imported data
      db=/user=/pass=/sql= follow the domain they belong to.
      Existing non-empty vhost files and existing databases are preserved.
      Example: --domain forum.example.com app=xf db=xenforodb user=demo \
                 pass=temp sql=/root/backup.sql
      --domain can be repeated and combined with a normal install. There is
      no --purge for domains; remove the files/database manually.

Optimize-only mode (Ubuntu 22.04, 24.04 or 26.04):
  --optimize [ext=LIST] [auto_updates=on|off] [anubis=on|off] [--dry-run]
      Every run first upgrades the OS packages (apt-get update, upgrade,
      dist-upgrade, autoremove --purge, autoclean, clean; daemon-reload);
      services on upgraded libraries are reported, not restarted.
      SETUP_OPTIMIZE_APT=0 skips that step for one run.
      auto_updates=on|off records AUTO_UPDATES like --basic auto_updates=.
      anubis=on|off records ANUBIS like --nginx anubis= (the challenge for
      uncached PHP pages; nginx is rebuilt first when it lacks auth_request).
      Without it every --optimize switches the automatic updates off unless
      /etc/default/setup-tuning holds AUTO_UPDATES=1.
      ext=LIST changes the PHP extension set like --php ext= (NAME adds,
      -NAME drops one, none clears the list, minimal keeps only imagick of
      the extras) on 22.04, 24.04 and 26.04;
      the stale build is rebuilt and swapped in by the same run.
      One command for the whole host.  It synchronizes nginx's /etc/nginx
      tree from server-configs-nginx (or CONFIG_SOURCE_DIR), applies the
      hardware-aware OS profile (CPU governor, PAM security limits, and
      kernel/network/memory sysctls) and then tunes every installed service
      (nginx, PHP-FPM, MariaDB, Valkey, Elasticsearch) for the
      current CPU/RAM/disk.  It also enables FastCGI guest caching for
      detected WordPress and XenForo vhosts, including the shared cache
      zone, style/language cache keys and session-cookie bypass.
      It rebuilds a source build whose release, CPU or extension set is
      stale (then BOLTs it from live traffic), but never installs a new
      service.  Brotli is built into nginx; the only packages it may add are
      the build prerequisites.
      A host still in a setup.sh 1.21 state is refused; run v1.22.35
      --optimize there first (it carries the one-time migration).
      It never touches swap, and re-applies the resolver (DNS) and the
      firewall rules (UFW) only on a host where --basic set them up;
      elsewhere both stay as the operator left them.  Allocations
      are planned together from one
      80%-of-RAM budget, and a service is reloaded (nginx, PHP-FPM) or tuned
      online (Valkey) only when its generated configuration actually
      changed.  Startup-only settings are reported and apply on the next full
      restart.  A live TCP PHP-FPM pool used through the shared local_php
      upstream is migrated to the Unix socket, and nginx is repointed to it.
      The graceful reload is tried first; if the build does not open the new
      listener on SIGUSR2, PHP-FPM is restarted to complete the migration
      (a short, explicit cutover).
      A failed nginx sync restores the previous tree and is reported.
      WordPress/XenForo configs under /var/www are audited, and the report
      lists persistent MariaDB and local Valkey socket settings the admin
      still needs to apply.
      /var/www/logs ownership is repaired before any service is restarted.
      Configuration files are backed up under /tmp/setup-optimize-*
      and a Markdown report is written to /var/log/setup-optimize-*.md.
      The report ends with a read-only Verify block (nginx/TLS library,
      PHP JIT, Valkey policy/RDB schedule/TCP port, each unit's
      LimitNOFILE against its internal limit and fs.file-max) and a
      Certificates block (expiring or self-signed certificates on vhosts
      not proven behind Cloudflare).
      Existing application vhosts and credentials are preserved.
      --dry-run only prints the planned OS and service values.

  Profile pins and tuning overrides
      --optimize always recomputes the whole profile from the current
      hardware.  Every recorded tuning override is ignored and moved to /tmp
      (never deleted) before the tuners run:
        - /etc/default/setup-tuning keeps only host facts/feature choices
          (XF_JOB_CRON, NODE_MAJOR, NODE_ALLOW_MAJOR_UPGRADE,
          PHP_EXT_EXTRA, AUTO_UPDATES ...).  TCP_CC,
          QDISC, STORAGE_CLASS and the
          PHP and compression pins are cleared and go back to the
          current defaults (bbr/fq, etc.);
        - /var/lib/setup.sh/explicit-options.conf is moved to /tmp, dropping
          recorded mariadb/valkey/elastic sizes so the shared memory plan
          recomputes them;
        - tuning environment variables (SETUP_TCP_CC, SETUP_QDISC,
          SETUP_STORAGE_CLASS, SETUP_PHP_WORKERS_PER_CPU,
          SETUP_BROTLI_LEVEL, SETUP_NGINX_COMPRESSION,
          SETUP_MARIADB_IO_CAPACITY) are ignored with a
          warning, so two servers with the same hardware get the same
          profile.  Feature choices (Node major, application cache
          and security toggles) and the CONFIG_* source knobs still apply.
      PHP PGO: php-fpm is built with profile-guided optimisation from a
      ~3 minute guest crawl of this host's own PHP sites on a temporary
      php-fpm + nginx (127.0.0.1); the CLI stays the plain build.
      SETUP_PHP_PGO=0 opts out (persisted as PHP_PGO, kept by the reset;
      a PGO build is rebuilt plain at the next --optimize);
      SETUP_PHP_BUILD_PGO=0 skips the pass for one run.
      Third-party sysctl files and units are never deleted; the managed
      profile is re-applied after systemd-sysctl at boot by
      setup-sysctl-final.timer (90 s after boot), and the run report plus
      --diagnostics list every file that still defines a managed key.
      Original files are moved to /tmp (the script never unlinks them).

PHP upgrade (standalone):
  --upgrade-php=VERSION        e.g. --upgrade-php=8.6
      Switches the host to PHP series VERSION (any series php.net publishes,
      8.1 or newer; the newest X.Y.Z release is built, never an RC) and
      keeps its extension set and custom configuration:
        - builds VERSION (FPM and CLI) from source with the current
          effective extension set while the current version keeps serving;
          WordPress/XenForo/Chevereto below /var/www are checked first, and
          an extension they need that the build cannot provide refuses the
          switch before anything changes (SETUP_PHP_ALLOW_MISSING_EXT=1
          accepts the loss explicitly);
        - generates /etc/php/VERSION from the current version's managed
          files and carries operator .ini fragments and extra FPM pools over,
          validated with php-fpm -t;
        - installs the phpVERSION-fpm unit, stops the old version and starts
          the new one on the shared socket, verifies a PHP page through
          nginx and rolls back automatically on any failure;
        - runs the same hardware-aware tuner as install/--optimize and
          re-points /usr/local/bin/php, then writes
          /var/log/setup-php-upgrade-<timestamp>.md.
      The previous version's build and /etc/php tree are kept for one
      rollback: --upgrade-php=OLD switches back without rebuilding when that
      build is still current.  --upgrade-php=<the active series> only
      rebuilds a stale build (no switch and no re-tune; --optimize tunes).
      Refused below the 4 GB class.  Use --dry-run to print the plan without changes.  It cannot
      be combined with install flags, --optimize, --purge, --diagnostics,
      --restart-all or --domain.

Security hardening (runs automatically):
  --optimize and --basic always:
      - fix wp-config.php ownership/mode (root:www-data 640)
      - add DISALLOW_FILE_EDIT, DISALLOW_FILE_MODS, DISABLE_WP_CRON,
        WP_DEBUG_DISPLAY=false and FORCE_SSL_ADMIN when missing
      - add the managed wp-cron.php crontab entry before disabling WP-Cron
      - add the managed xf:run-jobs crontab entry (every minute, as www-data)
        for every XenForo root; SETUP_XF_JOB_CRON=0 removes it
      - move a WordPress database user with global privileges to a per-site
        account limited to its own database (SETUP_WP_DB_SPLIT=0 disables)
      - quarantine known webshells/malware and report risky plugins,
        world-writable files and oversized backup archives
      - set the automatic updates to AUTO_UPDATES (off by default):
        unattended-upgrades is disabled and the build refresh installs no
        newer release, or both update with AUTO_UPDATES=1 (--basic then
        installs unattended-upgrades; --optimize never installs packages)
      - report SSH, firewall and Elasticsearch exposure

Purge (stop/restore) mode:
  --purge [all|basic|nginx|php|mariadb|valkey|centrifugo|elastic|others]
  --purge --nginx --php                 stop only the selected services
  --purge                               stop everything this script manages
  --purge --php ver=8.5                 stop one PHP version (note --php)
  --purge php mariadb                   bare names are also accepted
  No package, database, certificate, configuration or log is deleted.
  Configuration is restored only by overwriting it with the recorded
  original.  Purging nginx, php or valkey also removes that service's
  source build (binaries under /usr/local/lib/setup-*, its unit, links and
  tmpfiles); the shared build timers and the LLVM toolchain go with the
  last build.  /etc/nginx, /etc/php, /etc/valkey and the data stay.
  Leftovers under /tmp are allowed to expire on their own.

Configuration source:
  nginx configuration is downloaded from
  https://github.com/droplinxuser/server-configs-nginx at install time.
  PHP-FPM pool and php.ini templates are local to this repository
  (configs/php) because they are not nginx configuration.
  Environment overrides:
    CONFIG_SOURCE_DIR=/path/to/checkout   use a local checkout (testing/offline)
    CONFIG_REPO_URL=https://github.com/... alternate repository
    CONFIG_REPO_REF=<ref>                  branch, tag or commit (default: the
                                           pinned commit, content-verified)
  The MariaDB backup utility is downloaded from
  https://github.com/droplinxuser/mysqlbackup when MariaDB is installed:
    MYSQLBACKUP_SOURCE_DIR=/path         use a local checkout
    MYSQLBACKUP_REPO_URL=https://github.com/... alternate repository
    MYSQLBACKUP_REPO_REF=<ref>            branch, tag or commit (default: the
                                          pinned commit, content-verified)

Testing:
  --dry-run                             parse and validate only; show the plan
                                        without changing the system (works as
                                        a normal user and with --purge)

Diagnostics:
  --diagnostics
      Collects host/hardware details, running services and their status,
      nginx/PHP/MariaDB/Valkey/Elasticsearch runtime statistics,
      slow-query and slow-request logs, service error logs and kernel/OOM
      reports, plus read-only verification (effective FPM OPcache/JIT per
      PHP series, Valkey INFO per socket, CPU frequency
      driver, NIC queues/IRQs, irqbalance, each service's LimitNOFILE
      next to its own limit, vhost certificate expiry)
      into diagnostics.log beside setup.sh.  Run as root; this mode
      only reads state and writes that one file.

Restart all:
  --restart-all
      Detects installed/running services, reloads systemd, stops nginx and
      every active PHP-FPM version, restarts active Valkey,
      Elasticsearch and MariaDB, waits for MariaDB SELECT 1, then starts
      PHP-FPM followed by nginx.  Only services that were active are stopped
      and started again.  Use --dry-run to print the detected plan.

Notes:
  * Every run mirrors its full output to setup_<timestamp>-<pid>.log in the
    directory where setup.sh was started.  Copy that file when reporting an
    issue; it includes the host facts and the exit status.
  * Only one PHP-FPM version can own the shared Unix socket at a time.
    --php is a first installation: on a host that already runs PHP-FPM it
    keeps the installed build (rebuilding it only when stale or when ext=
    grew the set) and re-applies the managed configuration, and it refuses
    another ver=.  Change the version with --upgrade-php=8.6 (keeps
    extensions and custom configuration).
  * Every run except --purge and --diagnostics refuses a host still in a
    setup.sh 1.21 state (Angie, Sury PHP, a package Valkey/Redis serving
    next to 1.21 traces, or an unfinished 1.22 migration): run setup.sh
    v1.22.35 --optimize first.

Examples:
  bash setup.sh --basic host=custom.host time=Asia/Manila \
      --nginx --php ver=8.5 --mariadb user=demo pass=temp size=4gb bind=127.0.0.1 \
      --valkey --elastic host=localhost ram=4g --others smartmon nvme gif nodejs

  bash setup.sh --basic --nginx --php
  bash setup.sh --basic --php ext=intl,gmp

  bash setup.sh --basic --mariadb user=demo pass=temp size=4gb \
      bind=127.0.0.1,IPV4

  bash setup.sh --domain google.com
  bash setup.sh --domain google.com example.org

  bash setup.sh --upgrade-php=8.6
  bash setup.sh --upgrade-php=8.6 --dry-run

  bash setup.sh --centrifugo
  bash setup.sh --centrifugo domain=site-a.example,www.site-a.example prefix=xf conns=20000
  bash setup.sh --centrifugo rotate=secret

  bash setup.sh --purge all
EOF
}

kv_set() {
  local ctx=$1 key=$2 val=$3
  case "${ctx}:${key}" in
    basic:host|basic:time|basic:auto_updates) ;;
    php:ver|php:ext) ;;
    # Removed in 1.22.41: set from the hardware on every run.
    basic:server|basic:swap|basic:mitigations|php:children|php:max_requests)
      removed_option "--${ctx} ${key}=" ;;
    mariadb:user|mariadb:pass|mariadb:size|mariadb:bind) ;;
    valkey:ram|valkey:policy) ;;
    elastic:host|elastic:ram) ;;
    centrifugo:domain|centrifugo:prefix|centrifugo:conns|centrifugo:version) ;;
    centrifugo:xf|centrifugo:nginx|centrifugo:rotate|centrifugo:takeover) ;;
    nginx:anubis) ;;
    *) die "--${ctx}: unknown option '${key}'" ;;
  esac
  # An empty ver= (a shell variable that was not set) used to mean "auto" on
  # install and "every installed version" on --purge; both are dangerous
  # surprises.  It is always a mistake.
  if [[ $ctx:$key == php:ver && -z $val ]]; then
    die "--php ver= requires a version, e.g. 8.5 (the value is empty)"
  fi
  # The same for ext=: clearing the list is the explicit word "none", so an
  # unset shell variable cannot silently drop every extension added earlier.
  if [[ $ctx:$key == php:ext && -z $val ]]; then
    die "--php ext= requires a list (e.g. ext=intl,gmp) or none (the value is empty)"
  fi
  # An empty --centrifugo value would fall back to the recorded choice.
  if [[ $ctx == centrifugo && -z $val ]]; then
    die "--centrifugo ${key}= requires a value (see --help)"
  fi
  OPT["${ctx}.${key}"]=$val
}

# Consume a run of key=value arguments for one service context, stopping at
# the next --flag.  The count is returned in KV_CONSUMED because a function
# cannot shift its caller's positional parameters; parse_args then advances
# with `shift "$KV_CONSUMED"`.  One implementation replaced five near-identical
# loops (--basic, --php, --mariadb, --valkey, --elastic).
KV_CONSUMED=0
kv_consume() {
  local ctx=$1 allow_cont=$2 last_key=""
  shift 2
  KV_CONSUMED=0
  while (( $# )) && [[ $1 != --* ]]; do
    if [[ $1 == *=* ]]; then
      last_key=${1%%=*}
      kv_set "$ctx" "$last_key" "${1#*=}"
    elif [[ $allow_cont == 1 && $last_key == bind ]]; then
      # Allow: bind=127.0.0.1, 2.3.4.5  (the shell splits on the space)
      OPT["${ctx}.bind"]="${OPT[${ctx}.bind]:-},$1"
    else
      die "--${ctx}: expected key=value, got '$1'"
    fi
    KV_CONSUMED=$(( KV_CONSUMED + 1 ))
    shift
  done
}

NORMALIZED_ARGS=()
# People paste commands from documentation into shells that keep typographic
# dashes (em dash U+2014, en dash U+2013). Accept them instead of failing with
# "Unknown argument" and rewrite them to ASCII "--".
# Options removed in 1.22.41 (server type, swap, mitigations, PHP worker
# count and recycle count): each is derived from the hardware on every run,
# so install and --optimize always agree.
removed_option() { # option
  die "${1:-this option} was removed in 1.22.41: it is set automatically from the hardware (see --help)"
}

normalize_cli_args() {
  local arg
  NORMALIZED_ARGS=()
  for arg in "$@"; do
    case "$arg" in
      —*|–*) arg="--${arg#?}" ;;
    esac
    NORMALIZED_ARGS+=("$arg")
  done
}

parse_args() {
  while (( $# )); do
    case "$1" in
      --basic)
        ENABLED[basic]=1; shift
        kv_consume basic 0 "$@"
        shift "$KV_CONSUMED"
        if [[ -n ${OPT[basic.auto_updates]+x} ]]; then
          AUTO_UPDATES_CLI=${OPT[basic.auto_updates]:-(empty)}
        fi
        ;;
      --php)
        ENABLED[php]=1; shift
        kv_consume php 0 "$@"
        shift "$KV_CONSUMED"
        ;;
      --mariadb)
        ENABLED[mariadb]=1; shift
        kv_consume mariadb 1 "$@"
        shift "$KV_CONSUMED"
        ;;
      --elastic)
        ENABLED[elastic]=1; shift
        kv_consume elastic 0 "$@"
        shift "$KV_CONSUMED"
        ;;
      --nginx)
        ENABLED[nginx]=1; shift
        kv_consume nginx 0 "$@"
        shift "$KV_CONSUMED"
        if [[ -n ${OPT[nginx.anubis]+x} ]]; then ANUBIS_CLI=${OPT[nginx.anubis]:-(empty)}; fi
        ;;
      --valkey)
        ENABLED[valkey]=1; shift
        kv_consume valkey 0 "$@"
        shift "$KV_CONSUMED"
        ;;
      --centrifugo)
        ENABLED[centrifugo]=1; shift
        kv_consume centrifugo 0 "$@"
        shift "$KV_CONSUMED"
        ;;
      --others)
        ENABLED[others]=1; shift
        while (( $# )) && [[ $1 != --* ]]; do
          OTHERS+=("$1"); shift
        done
        ;;
      --domain)
        ENABLED[domain]=1; shift
        local got_domain=0 d app="" key default_app="" last_app=""
        local app_count=0 app_at_end=0
        local -a group=()
        while (( $# )) && [[ $1 != --* ]]; do
          case "$1" in
            app=*)
              app=${1#*=}
              app_count=$(( app_count + 1 ))
              last_app=$app
              app_at_end=1
              if (( ${#group[@]} > 0 )); then
                # app=TYPE belongs to the domain immediately before it.
                key=${group[-1],,}; key=${key%.}
                DOMAIN_APP[$key]=$app
              else
                # app=TYPE before any domain sets the group default.
                default_app=$app
              fi
              shift
              continue
              ;;
            db=*|user=*|pass=*|sql=*)
              # Database options belong to the domain immediately before them.
              (( ${#group[@]} > 0 )) || die "--domain: '${1%%=*}=' must follow a domain name"
              key=${group[-1],,}; key=${key%.}
              case "$1" in
                db=*)   DOMAIN_DB[$key]=${1#*=} ;;
                user=*) DOMAIN_DB_USER[$key]=${1#*=} ;;
                pass=*) DOMAIN_DB_PASS[$key]=${1#*=} ;;
                sql=*)  DOMAIN_SQL[$key]=${1#*=} ;;
              esac
              # A database option follows the app= it belongs to, so that
              # app= is per-domain, not a trailing group default.
              app_at_end=0
              shift
              continue
              ;;
          esac
          d=${1,,}; d=${d%.}
          group+=("$d"); got_domain=1
          # A domain after app= means that app= was per-domain, not a
          # trailing group default.
          app_at_end=0
          [[ -n $default_app ]] && DOMAIN_APP[$d]=$default_app
          shift
        done
        (( got_domain )) || die "--domain requires at least one domain name"
        for d in "${group[@]}"; do
          DOMAINS+=("$d")
          key=${d,,}; key=${key%.}
          # Preserve the documented single app=TYPE behaviour: one app= after
          # the whole list applies to every domain in this group.
          if (( app_count == 1 && app_at_end == 1 )) && [[ -n $last_app ]]; then
            DOMAIN_APP[$key]=$last_app
          fi
        done
        ;;
      --optimize)
        OPTIMIZE=1; shift
        while (( $# )) && [[ $1 == mitigations=* || $1 == ext=* || $1 == auto_updates=* || $1 == anubis=* ]]; do
          case $1 in
            # 1.22.13: the PHP extension set on any supported release
            # (--php needs 26.04): same NAME, -NAME and none as --php ext=.
            ext=*)    OPT[php.ext]=${1#*=} ;;
            # 1.22.38: unattended-upgrades and the build refresh timer.
            auto_updates=*) AUTO_UPDATES_CLI=${1#*=}; AUTO_UPDATES_CLI=${AUTO_UPDATES_CLI:-(empty)} ;;
            # 1.22.51: the Anubis challenge (lib/anubis.sh).
            anubis=*) ANUBIS_CLI=${1#*=}; ANUBIS_CLI=${ANUBIS_CLI:-(empty)} ;;
            *)        removed_option "--optimize mitigations=" ;;
          esac
          shift
        done
        ;;
      --upgrade-php=*)
        (( UPGRADE_PHP_SEEN == 0 )) || die "--upgrade-php may only be given once"
        UPGRADE_PHP_SEEN=1
        UPGRADE_PHP=${1#*=}
        # An empty value is a mistake (--upgrade-php="$VER" with VER unset),
        # never a request for another mode.  validate_all also branches on
        # UPGRADE_PHP_SEEN, so the remaining flags cannot take over.
        [[ -n $UPGRADE_PHP ]] \
          || die "--upgrade-php requires a version, e.g. --upgrade-php=8.6 (the value is empty)"
        shift ;;
      --upgrade-php)
        (( UPGRADE_PHP_SEEN == 0 )) || die "--upgrade-php may only be given once"
        UPGRADE_PHP_SEEN=1
        (( $# >= 2 )) && [[ $2 != -* && -n $2 ]] \
          || die "--upgrade-php requires a version, e.g. --upgrade-php=8.6"
        UPGRADE_PHP=$2
        shift 2 ;;
      --diagnostics)
        DIAGNOSTICS=1; shift ;;
      --restart-all)
        RESTART_ALL=1; shift ;;
      --purge)
        PURGE=1; shift
        while (( $# )) && [[ $1 != --* ]]; do
          PURGE_TARGETS+=("$1"); shift
        done
        ;;
      --dry-run|--check) DRY_RUN=1; shift ;;
      mitigations=*) removed_option "mitigations=" ;;
      auto_updates=*)
        # Accepted after another flag too (`--optimize --dry-run
        # auto_updates=off`): validate_all checks that --basic or --optimize
        # is present.
        AUTO_UPDATES_CLI=${1#*=}; AUTO_UPDATES_CLI=${AUTO_UPDATES_CLI:-(empty)}
        AUTO_UPDATES_LOOSE=1
        shift ;;
      # 1.22.52: the same for anubis= and ext= (`--optimize --dry-run
      # anubis=on` died with "Unknown argument"); validate_all checks the flag.
      anubis=*)
        ANUBIS_CLI=${1#*=}; ANUBIS_CLI=${ANUBIS_CLI:-(empty)}
        ANUBIS_LOOSE=1
        shift ;;
      ext=*)
        OPT[php.ext]=${1#*=}
        EXT_LOOSE=1
        shift ;;
      --version) printf '%s %s\n' "$SCRIPT_NAME" "$SCRIPT_VERSION"; exit 0 ;;
      --help|-h) usage; exit 0 ;;
      *) die "Unknown argument: '$1' (use --help)" ;;
    esac
  done
}


