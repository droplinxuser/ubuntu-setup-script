# Ubuntu Setup Script

One idempotent Bash script that provisions and tunes a web/database stack on
**Ubuntu 26.04 LTS** (installs) and tunes existing 22.04/24.04/26.04 hosts
(`--optimize`): nginx, PHP-FPM, MariaDB, Valkey (or an existing Redis),
Elasticsearch, Node.js and helper tools, plus per-domain vhosts.

- **nginx, PHP and Valkey are built from source.**  There are no nginx, PHP or
  Valkey packages on a 1.22 host: each is compiled from its upstream release
  with clang, hardened, link-time optimised (ThinLTO for nginx and PHP, full
  LTO for Valkey) and BOLTed, and contains only what the host's
  applications use.  MariaDB and Elasticsearch stay apt packages.  See
  [Source builds](#source-builds).
- **Single source of truth for nginx:** the configuration tree is downloaded at
  run time from the `main` branch of
  [`droplinxuser/server-configs-nginx`](https://github.com/droplinxuser/server-configs-nginx)
  (`CONFIG_SOURCE_DIR=/path` uses a local checkout). PHP-FPM templates live
  here under `configs/php/`, so run installs from a repository checkout.
- **File safety:** transient files go under `/tmp`; the script never deletes
  data, configuration or logs. `--purge` stops/disables services, removes
  only the source builds, their cached sources and the units setup.sh made,
  and restores recorded settings; it removes no package, data or log.  Every
  run writes `setup_<timestamp>-<pid>.log` in the directory it was started
  from.
- **Install/optimize parity:** every tuned value comes from one helper shared
  by the installer and `--optimize`, so a fresh install followed by
  `--optimize` produces identical configuration (verified byte-for-byte on
  the test host; see `tests/stress-site/RESULTS.md`).

| Path | Contents |
|---|---|
| `setup.sh` | Driver: argument parsing, validation and dispatch; sources `lib/*.sh` |
| `lib/` | Implementation modules sourced in dependency order: `common` (logging, run log, temp/apt helpers), `cli`, `validate` (including the 4 GB rule), `util` (state, logs, cron), `os`, `overrides` (tuning reset and drift audit), `web` (nginx/PHP-FPM tuning), `services` (installs, MariaDB, Valkey, Elasticsearch, domains), `nginx-build`, `php-build`, `valkey-build` (the setup.sh side of the source builds: units, layout, extension sets), `centrifugo-build` and `centrifugo` (`--centrifugo`: the release binary, then secrets, config, nginx and XenForo wiring), `php-upgrade`, `purge`, `runner`, `optimize`, `security` (hardening), `service-optimizers` (per-service tune/verify, shared by `--optimize`/`--upgrade-php`), `diagnostics`, `restart`, `payloads` |
| `tools/nginx-build.sh`, `tools/php-build.sh`, `tools/valkey-build.sh`, `tools/centrifugo-build.sh`, `tools/build-common.sh` | The build tools (installed under `/usr/local/lib/setup-*`; `centrifugo-build.sh` fetches and verifies a release binary, it compiles nothing); `build-common.sh` holds downloads, verification, the CPU fingerprint, the build lock and the CPU-change chain |
| `nginx-build.conf`, `php-build.conf`, `valkey-build.conf` | Component versions for each build (`latest` or a pin) |
| `centrifugo-build.conf` | The Centrifugo release `--centrifugo` installs (an exact v6 version or `latest`) and the one major setup.sh renders a configuration for |
| `configs/system/`, `configs/mariadb/`, `configs/php/` | DNS/sysctl/limits, MariaDB and PHP-FPM templates |
| `tests/test-tuning.sh`, `tests/test-dry-run-matrix.sh`, `tests/unit/t-*.sh` | Unit tests; CLI/dry-run matrix; per-module unit tests (all run in CI) |
| `tests/stress-site/` | Synthetic full-stack test site, local and remote load harness, results |
| `tools/diff_configs.sh` | Compare the canonical configs of both repos with the live `/etc` |
| `tools/fleet-update.sh` | Safe, logged host update: non-interactive APT, snapd guard, free-space check, fresh setup.sh checkout, `--optimize` dry run then apply (as a transient unit), reboot notice |
| `tools/check-public-ips.sh` | CI check: fails when a tracked file contains a public IPv4 address that is not on `tools/public-ip-allowlist.txt` |
| `SECURITY-PERFORMANCE.md` | What the script hardens, what it leaves to the operator, and the large-site checklist |

## Requirements

- Ubuntu 26.04 LTS or newer for installs; `--optimize`, `--upgrade-php`,
  `--diagnostics`, `--restart-all` and `--purge` also accept 22.04 and 24.04.
  Bash 4.4+.  Root.
- x86-64 (Intel or AMD) or arm64.  Tested on an Intel Xeon E-2236 and an AMD
  EPYC 4245P (Zen 5), on Ubuntu 24.04 and 26.04.  BOLT needs hardware branch
  records (Intel LBR, or AMD LbrExtV2 on Zen 4 and later) on bare metal;
  without them (most VMs, Zen 3 and older) the builds keep their ThinLTO
  binaries and the report quotes perf's reason.  Since 1.22.5 such a host records
  `bolt=nolbr` in `build.info` and BOLT is not retried until the next build.
  PHP's profile-guided optimisation (PGO, 1.22.48) needs no CPU feature:
  it installs `libclang-rt-N-dev` (the clang profile runtime) from
  apt.llvm.org next to the recorded LLVM, and needs 1.5 GB of available
  memory when it runs.
- **RAM: the 4 GB class for anything but nginx.**  A host whose `MemTotal`
  is below 3500 MB runs nginx only (see [Small hosts](#small-hosts-the-4-gb-rule)).
- **Disk for the builds:** a build refuses to start with less than 6 GB free
  on the build cache filesystem (`/var/cache`) or less than 2 GB free on `/`.
- Network access to the Ubuntu archive, apt.llvm.org, nginx.org, php.net,
  GitHub (component releases, server-configs-nginx, mysqlbackup, the
  [setup-build-sources](https://github.com/droplinxuser/setup-build-sources)
  mirror), the library projects' own sites, and the Elastic and NodeSource
  repositories when those services are selected.
- RAM/disk for the selected services (Elasticsearch needs ~1.5 GB of disk plus
  its heap; MariaDB its buffer pool; PHP one static worker per
  `pm.max_children` slot).

## Quick start

`--basic` is required for every install and all of its values are optional.
Only the services named on the command line are touched. Replace `pass=temp`
with a real password (it is also written to `/etc/mysqlbkup.cnf`, mode 600).

```bash
# Full stack
sudo bash setup.sh \
  --basic host=web1.example.com time=Asia/Manila \
  --nginx --php ver=8.5 \
  --mariadb user=demo pass=temp size=auto bind=127.0.0.1 \
  --valkey --elastic host=localhost ram=4g --others all

# Minimal web host, everything auto-detected
sudo bash setup.sh --basic --nginx --php

# PHP with two optional extensions on top of the per-application set
sudo bash setup.sh --basic --php ext=intl,gmp

# Application vhost with database, scoped user and a dump import
sudo bash setup.sh --domain forum.example.com app=xf db=xenforodb user=demo pass=temp sql=/root/backup.sql

# Tune an existing host (OS profile + every installed service), or preview it.
sudo bash setup.sh --optimize
bash setup.sh --optimize --dry-run

# Switch PHP to another series, keeping extensions/config
sudo bash setup.sh --upgrade-php=8.6
bash setup.sh --upgrade-php=8.6 --dry-run

# Centrifugo for the USS Accelerator add-on on an existing XenForo host
sudo bash setup.sh --centrifugo
sudo bash setup.sh --centrifugo domain=site-a.example,www.site-a.example prefix=xf conns=20000
```

Measured on the Xeon E-2236 test host (1.22.0): a fresh install with
`--basic --nginx --php ver=8.5 --mariadb --valkey --elastic --others all`
took 10 min 15 s, including building nginx 1.31.10, PHP 8.5.13 and Valkey
9.2.0 with LLVM 23.

## Command reference

| Command | Purpose | Details |
|---|---|---|
| `--basic [host=] [time=] [auto_updates=]` | OS baseline; required for every install | [`--basic`](#--basic) |
| `--nginx [anubis=on\|off]` | nginx built from source and its configuration tree; optional Anubis challenge for uncached PHP pages | [nginx](#nginx---nginx), [Anubis](#anubis-challenge-anubison) |
| `--php [ver=] [ext=]` | PHP-FPM and the PHP CLI, built from source | [PHP](#php---php) |
| `--mariadb user= pass= [size=] [bind=]` | MariaDB | [MariaDB](#mariadb---mariadb) |
| `--valkey [ram=] [policy=]` | Valkey cache, built from source | [Valkey](#valkey---valkey) |
| `--elastic [host=] [ram=]` | Elasticsearch | [Elasticsearch](#elasticsearch---elastic) |
| `--centrifugo [opts]` | Realtime server for the USS Accelerator add-on | [Centrifugo](#centrifugo) |
| `--others ITEM... \| all` | helper packages | [Other packages](#other-packages---others) |
| `--domain DOMAIN [app=] [db=] [user=] [pass=] [sql=]` | vhost, certificate and optional database | [Domains](#domains---domain) |
| `--optimize [ext=] [auto_updates=] [anubis=]` | tune the OS and every installed service in place, rebuild stale source builds. Recorded tuning overrides are always ignored; a host still in a 1.21 state is refused | [`--optimize`](#--optimize), [Upgrading from 1.21.x](#upgrading-from-121x) |
| `--upgrade-php=X.Y` | switch PHP to another series in place | [`--upgrade-php`](#--upgrade-phpxy) |
| `--diagnostics` | write a redacted `diagnostics.log`; read-only | [Maintenance](#--diagnostics---restart-all---purge) |
| `--restart-all` | ordered restart of every active service | [Maintenance](#--diagnostics---restart-all---purge) |
| `--purge [TARGET...]` | stop and disable services, remove the source builds, restore recorded settings | [Maintenance](#--diagnostics---restart-all---purge) |
| `--dry-run` (alias `--check`) | validate any command and print the plan as a normal user; nothing is changed | works with every command above |
| `--help`, `--version` | usage text; script version | |

There are no package modes: nginx, PHP and Valkey are always built from
source.  Use `--php ext=` to add PHP extensions.

nginx compresses every response with dynamic gzip and Brotli; the build has
no `gzip_static` or `brotli_static` module.  A `gzip_static` or `brotli_static` line in an operator
vhost is commented out with the `# setup-nginx-build-off: ` marker and
reported, instead of failing `nginx -t`.

## `--basic`

| Option | Default | Effect |
|---|---|---|
| `host=FQDN` | `<threads>c-<RAM_GB>g-<storage>` (e.g. `8c-32g-1T`) | hostname via `hostnamectl`; a repeat `--basic` without `host=` keeps the current name.  Where cloud-init is installed, `/etc/cloud/cloud.cfg.d/99-setup-hostname.cfg` records the name, so a provider's `manage_etc_hosts` rewrite of `/etc/hosts` at boot keeps it (`--optimize` adds it to hosts renamed before 1.22.4; `--purge basic` removes it) |
| `time=REGION/CITY` | `Asia/Manila` | timezone; a repeat `--basic` without `time=` keeps the current zone |
| (automatic) CPU mitigations | always off | every `--basic` and `--optimize` adds `mitigations=off` to the kernel command line (managed `/etc/default/grub.d/zz-setup-mitigations.cfg`, sourced after provider drop-ins such as Hetzner's `hetzner.cfg`, the provider's options kept, `update-grub`), effective at the next reboot (the `--optimize` report says when the running kernel still lacks it); the run checks that the generated boot menu really carries it and names any drop-in that overrides it.  Skipped in containers and without GRUB (reported).  `--purge basic` removes the drop-in and restores the distribution default.  Trade-off: no kernel protection between local processes (Spectre/Meltdown/MDS class), which suits single-tenant hosts administered with SSH keys only.  Measured on a Xeon E-2236: guest-cache hits +14-25 %, PHP tiers +5-7 % (1.21.36); +8-50 % cached and +15 % XenForo member/Chevereto uncached (1.21.38).  `preempt=none` does not exist on the 7.0 kernel (it runs `lazy`) |
| `auto_updates=on\|off` | `off` (default since 1.22.38) | the automatic updaters: unattended-upgrades (apt packages) and the daily `setup-build-refresh.timer` (rebuilds and activates a newer nginx, PHP or Valkey release).  `off` writes `/etc/apt/apt.conf.d/20auto-upgrades` with `APT::Periodic::Update-Package-Lists "0"` and `APT::Periodic::Unattended-Upgrade "0"` (`AutocleanInterval "7"` stays: it only trims `/var/cache/apt`), disables and stops `unattended-upgrades.service` (the package stays) and limits the daily `setup-build-refresh.timer` to retrying a CPU-change rebuild the boot chain gave up on (it installs no newer release); Ubuntu's `apt-daily` timers are left alone (with both values at 0 they do nothing).  `on` writes both values as `"1"`, installs unattended-upgrades (`--basic` only) and enables it, and the refresh timer installs newer releases again.  Recorded as `AUTO_UPDATES` in `/etc/default/setup-tuning` (also `SETUP_AUTO_UPDATES=0\|1`); every `--basic`, `--optimize` and `--domain` run converges the host to it, so without `AUTO_UPDATES=1` a host is switched off by its next run.  Trade-off: with it off nothing patches the host on its own (no automatic security fixes for apt packages or the compiled builds' libraries); run `--optimize` regularly (since 1.22.44 it upgrades the apt packages, and it rebuilds stale builds), or turn it on for hosts without a maintenance routine.  `setup-build-cpu.service` (the rebuild after a CPU change) and the refresh timer's retry of a failed one are not updates and run either way.  `--purge basic` restores the original `20auto-upgrades` and unit state |
| (automatic) server type | detected on every run (`systemd-detect-virt`, DMI, cgroups) | a dedicated host gets the `performance` CPU governor, deeper backlogs and one PHP worker per logical CPU; install and `--optimize` detect the same class |
| (automatic) swap | half of RAM, 1-8 GiB (4 GiB on a VPS) | a `/swapfile` is added only when total swap is below the target |

What `--basic` does:

| Step | Detail |
|---|---|
| DNS | drop-in with `8.8.8.8`, `1.1.1.1` and `Domains=~.`, so they are the default route rather than only a fallback |
| Packages | the apt mirror failover (configured mirror, then `archive.ubuntu.com` and `mirrors.edge.kernel.org`, see `--optimize` step 0), then the same OS package step as `--optimize` (1.22.44): `apt-get update`, `upgrade`, `dist-upgrade`, `autoremove --purge`, `autoclean`, `clean`, `systemctl daemon-reload`, then the services still on an upgraded library are restarted (needrestart; nothing serves yet on a new host); a failed `apt-get update` stops the install; installs the basic tools, `cron` and `logrotate` (`unattended-upgrades` only with `auto_updates=on`) |
| OS profile | sysctl, PAM limits, governor, THP `madvise`, udev I/O rules (see [Hardware profile](#hardware-profile)) |
| Root crontab | ownership repair of `/var/www` that skips logs and `wp-config.php`; Cloudflare IP refresh; MariaDB backup at 03:03 and a monthly `mariadb-check -a` (ANALYZE, online; logged to `/var/www/logs/mariadb/check.log`); `wp-cron.php` every 5 minutes |
| Firewall (UFW) | deny in, allow out, `ufw limit` on every effective SSH port, 80/443 open |
| State | originals are recorded under `/var/lib/setup.sh` for `--purge basic` |

### Security pass (every `--basic` and `--optimize`)

| Area | Action |
|---|---|
| WordPress | `wp-config.php` `root:www-data 640`; `DISALLOW_FILE_EDIT`, `DISALLOW_FILE_MODS` (`SETUP_WP_ALLOW_FILE_MODS=1` keeps plugin installs), `DISABLE_WP_CRON` (+ managed cron entry), `WP_DEBUG_DISPLAY=false`, `FORCE_SSL_ADMIN`; placeholder salts replaced; a `DB_USER` with global privileges is moved to `wp_<db>` scoped to its database (`SETUP_WP_DB_SPLIT=0` disables) |
| Malware | known webshells quarantined under `/var/lib/setup-quarantine/` (`SETUP_PURGE_MALWARE=1` deletes); suspicious admins, risky plugins, world-writable files and oversized archives reported |
| APT | every third-party repository pinned to its own `signed-by` keyring |
| Updates | automatic updates follow `AUTO_UPDATES` (off by default since 1.22.38): unattended-upgrades disabled and the build refresh limited to CPU-change recovery, or both updating with `AUTO_UPDATES=1`; see `auto_updates=` under [`--basic`](#--basic).  Report line: "OS updates: automatic updates off (...)" |
| Audit | reports SSH password authentication, public 80/443 and a non-loopback Elasticsearch |

The apt pin `/etc/apt/preferences.d/setup-source-builds` (priority -1) is
not part of the security pass.  The `--nginx` install writes it for the
nginx packages, the `--valkey` install for `valkey-server` and
`valkey-tools`; a host migrated from 1.21 also has the packages the
migration replaced in it.  An apt upgrade (manual, or unattended-upgrades
with `AUTO_UPDATES=1`) then cannot put a package binary under the source
builds' units.  A fresh `--php` install adds no PHP
pin.

SSH hardening, brute-force protection and origin-only firewalling are left to
the operator. The web-server side (dotfile/`wp-config.php`/`xmlrpc.php`
denies, no PHP from upload directories, security headers) comes from
`server-configs-nginx`.  Each application has one deny location
(`h5bp/location/security_<app>.conf`, a single regex) ahead of an exact
`location = /index.php`, so a guest-cache hit runs 2-4 location regexes
instead of 25-39; `--optimize` moves vhosts rendered from older templates
onto it where their PHP include is at server level, and leaves (and reports)
any other vhost with the full set. nginx access logging is off by default;
only `error_log` is written.

## Source builds

nginx, PHP (FPM and CLI) and Valkey are always compiled from their upstream
releases.  There is no package mode and no fallback to a package binary.

Every build:

* compiles from the project's own releases, never Ubuntu's archive, with
  clang from apt.llvm.org at `-O3 -march=native` and Ubuntu's hardening flags
  (stack protector, stack-clash probes, `_FORTIFY_SOURCE=3`, CET, full
  RELRO), link-time optimisation and LLVM BOLT (PHP's php-fpm also
  profile-guided optimisation from a crawl of the host's own sites, 1.22.48);
* links only glibc (libc, libm) from Ubuntu, and nginx also libstdc++
  (AWS-LC's libssl is C++): every library it needs is compiled in
  statically, and the units' `sd_notify()` is a small static
  implementation (no libsystemd);
* contains only what the host's applications use (nginx: the modules
  server-configs-nginx uses; PHP: the [per-application extension
  set](#extension-sets-per-application); Valkey: no TLS);
* runs from its own root under `/usr/local/lib/setup-*` through its own unit
  in `/etc/systemd/system`; no unit starts a binary from a dpkg-owned path,
  and the PATH links live in `/usr/local/bin` and `/usr/local/sbin`.

| Component | Built | Root | Unit |
|---|---|---|---|
| nginx | nginx.org mainline (the highest version nginx.org publishes), AWS-LC, PCRE2 (JIT), zlib-ng, Brotli | `/usr/local/lib/setup-nginx` | `nginx.service` |
| PHP X.Y | php.net release (any series from 8.1 on), FPM and CLI from one tree, static extensions | `/usr/local/lib/setup-php/X.Y` | `phpX.Y-fpm.service` |
| Valkey | newest GitHub release, bundled jemalloc and Lua, no TLS | `/usr/local/lib/setup-valkey` | `valkey-server.service` (alias `valkey.service`) |

| Measured (Xeon E-2236 test host, 5 rotated rounds, the same recipe against the distribution packages) | Gain |
|---|---|
| PHP (1.21.71): XenForo member thread / home, WordPress member home / post, Chevereto uncached | +9.4 / +8.4 / +6.5 / +6.9 / +11.3 % |
| Web server (1.21.70, Angie then, same recipe): cached guest pages | +2.2 to +12.4 % |
| Valkey (1.21.71): pipelined GET / SET, single requests | +3.1 / +2.6 %, 0 to +1.5 % (Valkey is ~0.3 % of a page's CPU) |

Not built: **MariaDB** and **Elasticsearch** stay apt packages
(Elasticsearch 9 cannot be trimmed to the modules XenForo Enhanced Search
uses without a separate data directory and a reindex).  **Centrifugo**
(`--centrifugo`, 1.22.48) is the one non-package component setup.sh does
not compile: the upstream release binary is static Go (no library to
trim, no `-march` to gain from, no BOLT for Go), so a build would bring a
Go toolchain onto the host for no measured gain.  It is revisited only if
an A/B of a PGO build shows a gain of 2 % or more.  It lives in
`/usr/local/lib/setup-centrifugo` with its own `centrifugo.service`, and
the daily refresh timer treats it like a build (`AUTO_UPDATES=1` only).

### Supply chain

| Download | Verification |
|---|---|
| nginx | PGP signature (`.asc`) checked against the nginx.org signing keys whose fingerprints are pinned in `tools/build-common.sh`, in a throwaway GnuPG home.  Fail closed: there is no first-use trust for nginx, and a mirrored copy must carry the `.asc` and is checked the same way |
| PHP | php.net's published SHA-256; the GitHub `php-X.Y.Z` tag snapshot is the second source.  Never an RC, alpha or beta |
| Valkey | the SHA-256 in the valkey-io/valkey-hashes repository.  A mismatch stops the build; only when that repository is unreachable is the archive pinned on first use (reported).  While it does not list a new release yet, `latest` builds the newest release it lists |
| Centrifugo | the release tarball must match its line in the release's `checksums.txt` AND the SHA-256 GitHub's API records for the uploaded asset, and `checksums.txt` itself must match GitHub's digest of it.  Both come from GitHub: they catch a swapped file on the CDN or the project mirror, not a compromised release.  With cosign v3 or newer already installed (setup.sh never installs it) the Sigstore bundle of `checksums.txt` must verify against the tag's release workflow.  When GitHub's API is unreachable only a tarball this host verified before is accepted; anything else is refused.  Only the `centrifugo` member is extracted, as a regular file that must report the expected version |
| LLVM | apt.llvm.org with its signing key checked by fingerprint, pinned at priority 100 so it never replaces an Ubuntu package; LLVM's GitHub release tarball in `/opt/setup-llvm` as the second source |
| Libraries | published SHA-256s where the project has them (GitHub release digests, GNOME `.sha256sum`, OpenSSL `.sha256`, SQLite's SHA3-256); everything else is pinned on first download, so the same file must always hash the same |

Every download has a second source, tried when the first times out, stalls
(under 1 KB/s for 30 s) or fails.  The project's own mirror,
[setup-build-sources](https://github.com/droplinxuser/setup-build-sources),
is the last source: a file from it must match the upstream's published
hash, the hash this host pinned on its first download, or the mirror's
`SHA256SUMS`, or it is refused (`SETUP_BUILD_MIRROR=off` turns the mirror
off).  The sources for each component are listed at the top of its version
file.

### When builds run

| Event | What happens |
|---|---|
| Install (`--nginx`, `--php`, `--valkey`) | builds, verifies, then activates.  Order: nginx, PHP, Valkey.  A build failure stops the install with the build log's path; nothing is half-installed, and nothing serves on that host until a re-run succeeds |
| `--optimize` | rebuilds a component whose release, recipe, CPU or extension set is stale, then (PHP, 1.22.48) runs the PGO pass when it is due (about 10-15 minutes more: an instrumented build, the 3-minute guest crawl, the profile-use build of php-fpm), then BOLTs it from live traffic.  The running binary serves until the new one passed its checks.  On an idle server BOLT reports "too little traffic, BOLT skipped" (or "build lock held" when another build ran) and the next `--optimize` (or the daily `setup-build-refresh.timer`, with any `AUTO_UPDATES` since 1.22.50) retries it (PHP since 1.22.4, nginx before) |
| Daily `setup-build-refresh.timer` | one timer for all builds (daily, randomised by up to 4 h).  With `AUTO_UPDATES=1` it rebuilds in the background when a component publishes a newer release or PHP's detected extension set grew.  The running binary serves until the new one passed every check, so library security fixes arrive within a day; PHP's rebuild unit runs the PGO pass before BOLT, and a current PHP build whose PGO pass is due is retried before its BOLT retry (a PGO build the refresh has just activated gets its BOLT pass at the next refresh, once its workers served real traffic).  It never takes a service down.  With the default `AUTO_UPDATES=0` (1.22.38) it installs no newer release (the next `--optimize` builds it); it retries a CPU-change rebuild the boot chain gave up on (see CPU change) and, since 1.22.50, runs the PGO and BOLT passes a serving build still lacks (after a CPU-change rebuild or `--upgrade-php`), from its recorded versions |
| CPU change | see below |
| Version file edited | `sudo ./setup.sh --optimize` rebuilds what changed; `<tool> check` shows what a rebuild would change |

Binary swaps: nginx changes binaries with its in-place upgrade (USR2, WINCH,
QUIT; no dropped connections).  If the new master does not come up within
10 s or does not answer on 127.0.0.1, the previous binary
(`sbin/nginx.prev`) is put back and the old master keeps serving; nginx is
restarted only if no master is left.  PHP-FPM restarts (about a second).  Valkey restarts once onto the new
binary; the restart saves the RDB snapshot and reloads it, so the cache
survives.

**CPU change.**  Each build records a CPU fingerprint in its `build.info`
(vendor, family, model, stepping, model name and the ISA flags
`-march=native` can use; security and microcode flags never count, and
neither do RDRAND/RDSEED, which the kernel hides by policy: Linux clears
RDSEED on AMD Zen 5 parts with the RDSEED erratum, and a microcode update
gives it back).  A build recorded by 1.22.0-1.22.4 (an older fingerprint) is
no longer accepted since 1.22.43; no live host had one left.  When a
unit starts on a CPU that does not match, its `ExecStartPre` starts
`setup-build-cpu.service` and fails: **the service stays down until the
native rebuild finishes**, by design (there is no generic fallback binary).
The chain rebuilds nginx, then the active PHP version, then Valkey, each
from the exact versions recorded in `build.info` and the cached sources in
`/var/cache/setup-*-build` (no network lookups, no BOLT, no PHP PGO: the
next daily refresh, or `--optimize`, adds them again), and starts each
service as soon as its own rebuild passes.  A failing stage is reported and
the chain goes on, so a PHP failure never keeps nginx down.  The PHP CLI is
rebuilt with the FPM; until the chain finishes, a cron job that runs `php`
can fail with SIGILL (accepted: the operator rule is that hosts do not
change CPUs).  Follow it with `journalctl -u setup-build-cpu -f`.  After two
failed attempts in one boot the chain gives up; the daily
`setup-build-refresh.timer` then retries the rebuild of the recorded
versions and starts the unit (whatever `AUTO_UPDATES` says), and
`--optimize` rebuilds it at once.

**Resources.**  One lock (`/run/setup-build.lock`) serialises every build,
activation and CPU chain.  Parallel jobs = min(CPUs, (MemAvailable - 1 GB) /
1.2 GB), at least 1 (`SETUP_BUILD_JOBS` overrides); build units run at nice
10 with idle I/O and `OOMScoreAdjust=900`, so the OOM killer takes the build,
not MariaDB.  Build logs: `/usr/local/lib/setup-*/logs/` (the newest 5 per
component, kept on failure).

**Manual control** (root):

| Tool | Commands |
|---|---|
| `/usr/local/lib/setup-nginx/nginx-build.sh` | `status`, `versions`, `check`, `build`, `activate`, `rebuild`, `bolt [seconds]`, `fit` / `restore` (directives of left-out modules), `remove` |
| `/usr/local/lib/setup-php/php-build.sh` | `status [X.Y]`, `versions X.Y`, `check X.Y`, `build X.Y`, `activate X.Y`, `rebuild X.Y`, `pgo X.Y` (`PHP_BUILD_PGO_FORCE=1` past the retry cap), `pgo-targets X.Y` (the sites it would train on), `bolt X.Y [seconds]`, `series` (newest released X.Y), `release X.Y` |
| `/usr/local/lib/setup-valkey/valkey-build.sh` | `status`, `versions`, `check`, `build`, `activate`, `rebuild`, `bolt`, `restart` (one restart; a build that does not answer falls back to its LTO build, then to the previous build) |

`check` exits 0 when the build is current and 10 when a rebuild is due.
`sudo systemctl start setup-nginx-build` (or `setup-php-build@X.Y`,
`setup-valkey-build`) rebuilds in the background.

## Small hosts (the 4 GB rule)

A source build of PHP or Valkey (clang and ThinLTO links, the LLVM
toolchain) and the services themselves do not fit beside MariaDB on a 1-2 GB
host, and a CPU change keeps a service down until its native rebuild
finishes, so an out-of-memory build would leave the site down.  The "4 GB
class" starts at a `MemTotal` of 3500 MB (a 4 GB VM reports about 3.7-3.9 GiB
once kernel and firmware reservations are taken out).

| Below 3500 MB | Behaviour |
|---|---|
| Install | nginx, `--basic`, `--others` and `--domain` with `app=basic`, `node` or `pingvin` only.  `--php`, `--valkey`, `--mariadb`, `--elastic`, `--upgrade-php` and PHP `--domain` apps are refused before anything changes |
| `--optimize` | tunes nginx; an existing PHP or Valkey is left as it is, not tuned, and reported |

`SETUP_MEM_TOTAL_MB` stands in for the host's RAM only in `--dry-run` and
the unit tests; anywhere else it is ignored with a warning.

## Services

### nginx (`--nginx`)

`--nginx` builds the nginx.org mainline release from source, deploys the
`server-configs-nginx` tree (branch `main`) to `/etc/nginx`, applies the
hardware profile and starts its own `nginx.service`.

| Step | Detail |
|---|---|
| Distro nginx | a distro nginx (Ubuntu's `nginx-core`/`-full`/..., an ondrej PPA build) that is not serving is removed first: `/etc/nginx` moves to `/var/backups/setup-1.22/nginx-distro-<stamp>`, then a guarded purge (`apt-get -s` must remove only that package list).  A serving distro nginx, or one beside an existing compiled nginx, is left alone and the install refuses |
| Build | `tools/nginx-build.sh` builds and verifies into a staging directory; nothing else changes if the build fails |
| Configuration | deploys the `server-configs-nginx` tree with the built-in deployer |
| Tuning | hardware profile and guest caches (the same `nginx_apply_profile` as `--optimize`) |
| Service files | `/etc/systemd/system/nginx.service` (binary under `/usr/local/lib/setup-nginx`, `LimitNOFILE=524288`, `UMask=0027`, a CPU gate and `nginx -t` before every start), `tmpfiles.d/setup-nginx.conf` (`/var/cache/nginx/*_temp`, `/var/www/logs/nginx`) |
| Cloudflare | generates `http.d/cloudflare.conf` |
| Finish | activates and starts the service; `/usr/local/sbin/nginx` links to the binary for the shell |

**What it is.**  nginx from nginx.org (the highest published version, which
is the mainline branch), AWS-LC (the TLS library), PCRE2 (JIT), zlib-ng
(zlib's API; 21 % less gzip CPU than Ubuntu's zlib) and Brotli
(google/brotli with the filter module of google/ngx_brotli, compiled in
statically, so there is no `load_module`),
each at the version in [`nginx-build.conf`](nginx-build.conf), compiled with
clang at `-O3 -march=native` with the hardening flags (ThinLTO for AWS-LC,
zlib-ng, Brotli and nginx; PCRE2 is built by nginx's configure at the
same flags without LTO), then rewritten by LLVM BOLT from a 60 s perf sample of live traffic (at least
150 profiled functions; an idle server is skipped).  Only the modules
`server-configs-nginx` uses are built: the http core with SSL, HTTP/2,
realip, stub_status (the metrics script polls it on
127.0.0.1), threads, dynamic Brotli, `limit_req` (the login limiter, which
since 1.22.5 also covers XenForo search and contact-form POSTs, and since
1.22.50 the 403/404 limiter) and
`auth_basic` (password-protected areas).  HTTP/3 (QUIC, since 1.22.47: Cloudflare
reaches origins over TCP only), mail, stream, ACME, DAV, mp4/flv,
sub, SSI, uwsgi, scgi, grpc, memcached, userid, autoindex, split_clients,
empty_gif, browser, mirror, `limit_conn`, referer, `gzip_static` and
`brotli_static` (both removed in 1.22.1) are left out.

**Branding strip.**  Before configure, the source is patched so no response
names the server: no default `Server` header on HTTP/1.1 or HTTP/2,
and error pages that end with `</body></html>` (no `<hr><center>nginx` line).
The configuration also keeps `server_tokens off`, and `fastcgi.conf` passes
`SERVER_SOFTWARE nginx` without a version, except `nginx/<version>` on
`admin.php` for XenForo's Server environment report (internal to PHP, never
sent to clients; WordPress uses it to detect nginx).  Every patch is counted.  When
a new mainline moved one of the patched lines, an install or rebuild
builds the newest known-good version instead (`NGINX_FALLBACK` in
`nginx-build.conf`, currently 1.31.10, or this host's last patched build)
and reports the skipped version; the daily refresh (with `AUTO_UPDATES=1`)
or the next `--optimize` keeps the running binary and retries.  The verify step starts the candidate on
127.0.0.1 with `server_tokens on` and checks that neither headers nor body
of a 404/502 contain "nginx".  Measured on a fresh 1.22.0 install: no
`Server` or `X-Powered-By` header, and the 404 page has no "nginx".

**Neutral error page** (1.22.45).  The same patch replaces nginx's built-in
pages for 401, 403, 404, 500, 502, 503 and 504 with one neutral page: the
status code, one line for that status, a generic hint and two actions, Home
(`/`) and Try again (the same URL); 403 and 404 (1.22.46) show Home only and
no hint, since retrying cannot help there.  It carries no site name, domain or
branding, has `noindex`, needs no JavaScript, fonts, images or other requests,
follows the system light/dark setting and fits a phone screen; each page is
about 1.3 KB.  Each page is also gzipped once at build time (about 730
bytes): a client that accepts gzip (nginx's own rules: `Accept-Encoding`,
`gzip_http_version`, `gzip_proxied`, `gzip_disable`) gets those bytes with
`Content-Encoding: gzip`, so neither gzip nor Brotli compresses an error page
per request (like `gzip_static`, `gzip off` does not stop it); every other
client gets the plain page.  The 502 and 504 pages go out with status 503
(the text still says Bad gateway / Gateway timeout): Cloudflare replaces an
origin's 502 and 504 with its own branded page but passes 500 and 503
through (below Enterprise "Origin Error Pages"), so visitors behind it see
this page.  Access logs record 503 for them; `$upstream_status` and the error
log keep the cause.  Errors Cloudflare generates itself (520-527: origin
down or unreachable, timeouts) never reach the origin; those need
Cloudflare's own Custom Errors.  Because it is compiled in, every
vhost, catch-all and location serves it with no configuration, with the real
status code, no file read and no internal redirect, and it still renders
when PHP-FPM, an upstream or the config tree's own files are broken.  Other
codes keep nginx's unbranded page.  `/usr/local/lib/setup-nginx/nginx-build.sh
error-page 404` prints the page byte for byte (as served); the build's own
check compares a live 404 and 502 with it.  Pages an application renders
through PHP (XenForo and WordPress 404s, maintenance pages) are unchanged:
`fastcgi_intercept_errors` stays off.  Since 1.22.46 a 404 page an
application renders through PHP is answered with the same neutral page
(XenForo's "page could not be found", WordPress's theme 404, Chevereto's)
when every condition holds: FastCGI, GET or HEAD, status 404, response
`Content-Type: text/html`, no `error_page 404` in that location, and no
opt-out.  JSON, XML and other bodies pass through, so XenForo AJAX and API,
the WordPress REST API, sitemaps and Chevereto's API keep their own errors;
POST requests keep the application's page.  `Set-Cookie` headers of that
response are kept unless the location hides them (the guest caches do).  A
guest cache stores the 404 as nginx's error marker for its usual 404 time,
so a repeated missing URL is answered without PHP.  To keep an application's
own 404 page for a vhost, add `set $setup_app_404 off;` to its server block.
An `error_page` that routes (a named
location such as `= @backend`, `/index.php`, a redirect URL, `=` or `=200`, a
variable, other codes such as the guest caches' 418 hop or 429) keeps
working.  Install and `--optimize` comment out a vhost's cosmetic lines once
the running binary has the page: one whole `error_page` directive on one
line whose codes (and any `=CODE`) are all among the seven and whose target
is a static `.html`, `.htm`, `.shtml`, `.png`, `.jpg`, `.jpeg`, `.gif`,
`.svg` or `.webp` path.  They become `# setup-error-page-off: error_page ...`
and are reported; the edited tree must pass `nginx -t`, or every file is
put back.  To keep your own page, uncomment the line and append `# keep`.
Only `conf.d/*.conf` vhosts are edited (not the catch-alls or `templates/`).
A host built before 1.22.45 (build recipe 5) rebuilds on its next
`--optimize`, which comments out the vhost lines in the same run (after a
rebuild by the daily refresh with `AUTO_UPDATES=1`, the next `--optimize`
does it).

**Why nginx.**  Compiled nginx 1.31.10 against compiled Angie 1.12.5 with
the same flags, libraries, modules and files, 5 rotated rounds on the Xeon
E-2236 test host: cached pages +0.5 to +1.5 % for nginx (XenForo home
123,007 vs 121,482 req/s), PHP pages tied.  server-configs-nginx targets
nginx.

| Measured (1.21.70 recipe, Xeon E-2236 test host, 5 rotated rounds) | Package | Compiled |
|---|---:|---:|
| Web server (Angie) CPU per gzip-compressed XenForo member page | 1.19 ms | **0.94 ms** (zlib-ng) |
| Web server (Angie) CPU per Brotli-compressed member page | 1.91 ms | 1.82 ms |
| Member and uncached pages | — | unchanged (PHP sets the pace) |

**Directives the build cannot serve.**  A directive of a left-out module
that only transforms or limits responses (`sub_filter*`, `ssi*`,
`add_before_body`, `add_after_body`, `addition_types`, `limit_conn*`,
`userid*`, `autoindex*`, `random_index`, `gunzip*`, `mp4*`, `flv`) is
commented out in its file with the marker `# setup-nginx-build-off: `, and
the report lists each one (file:line).  A commented `limit_conn` is reported
as "security control removed" (operator rule since 1.21.71: `limit_conn` is
not built).  `nginx-build.sh restore` puts the marked lines back byte for
byte.  Access control (`auth_request`, `secure_link`, ...) and content
handlers (`uwsgi_pass`, `grpc_pass`, `memcached_pass`, `empty_gif`, another
`load_module`) are never commented out: without its handler a location
would serve its root as static files.  Such a configuration fails
`nginx -t`, the activation stops and the running nginx keeps serving.

Environment options:

| Variable | Default | Effect |
|---|---|---|
| `SETUP_BROTLI_LEVEL` | 1, fixed | ignored since 1.22.57 (reported as an ignored tuning variable); dynamic Brotli is always level 1, gzip is the fallback.  Why level 1:  1.22.5 (XenForo, pinned clock, two interleaved arms of 5 rounds each): level 1 served 4.2-4.7 % more uncached req/s than level 4 on every tier, p99 equal or lower, for about 16 % more bytes to Cloudflare (11.1 vs 9.5 KB per home page).  Measured on a XenForo member thread page (1.21.63, pinned clock): level 1 = 0.8 ms nginx CPU / 23.9 KB, 2 = 1.3 ms / 18.4 KB, 3 = 1.4 ms / 17.9 KB, 4 = 2.1 ms / 17.1 KB; level 1 gave +4-6 % member req/s for 40 % more bytes.  There is no zstd: Cloudflare asks origins for `br, gzip` only (1.22.36 no longer clears 1.21 zstd stanzas) |
| `SETUP_NGINX_COMPRESSION=0` | on | turns the managed compression profile off |
| `SETUP_XF_JOB_CRON=0` | on | removes the managed crontab entry that runs `cmd.php xf:run-jobs` once a minute as www-data for every XenForo root; persisted as `XF_JOB_CRON` |
| `SETUP_NGINX_BUILD_BOLT=0` | 1 | skip the BOLT pass of `--optimize` |
| `CONFIG_REPO_URL`, `CONFIG_REPO_REF` | `droplinxuser/server-configs-nginx`, `main` | select a fork, branch or tag of the configuration tree |
| `CONFIG_SOURCE_DIR=/path` | unset | use a local checkout instead of downloading |
| `MYSQLBACKUP_REPO_URL`, `MYSQLBACKUP_REPO_REF` | `droplinxuser/mysqlbackup`, `master` | select a fork, branch, tag or commit of the MariaDB backup utility (pin a tag for change control) |
| `MYSQLBACKUP_SOURCE_DIR=/path` | unset | install the backup utility from a local checkout instead of downloading |

**server-configs-nginx branch.**  The nginx tree is the repository's only
branch, `main`, and setup.sh downloads it (`CONFIG_REPO_REF=main`).

Notes:

- Guest-cache locations disable per-hit AIO and Brotli (`aio off; brotli off;`).
  The cached body is already compressed (XenForo/WordPress gzip), so re-running
  either filter only costs CPU; static assets keep the global AIO/Brotli path.
  On the CentMinMod/Nginx audit, `aio threads` cost 16 % of cached-page
  throughput.
- With the XenForo job entry in place, switch *Options > Performance > Job
  run trigger* to server-based in the admin CP so member page requests stop
  running the queue. Never run the queue as root: the data directories it
  creates return 403 through nginx.
- An upstream name that a deployed vhost still references but the canonical
  tree no longer defines (a repository rename, or an operator-edited `http.d`
  file) is preserved in `http.d/zz-setup-preserved-upstreams.conf` instead of
  making `nginx -t` fail with *host not found in upstream*. The include is
  regenerated on each install/`--optimize` and retired once the repository
  defines the name again.
- There is no bot filter by default (Cloudflare or another CDN/WAF belongs
  in front of the origin); the opt-in Anubis challenge below covers
  uncached PHP pages.

### Anubis challenge (`anubis=on`)

`--nginx anubis=on` (install) or `--optimize anubis=on` (later) puts a
proof-of-work challenge in front of the PHP pages nginx cannot serve from
its cache (1.22.51; off by default, recorded as `ANUBIS` in
`/etc/default/setup-tuning`, `SETUP_ANUBIS` for one run).  It covers
XenForo, WordPress (1.22.56), Chevereto (1.22.56) and generic PHP sites
(`h5bp/php.conf`: `app=php`, `lychee`, `polr`, `shlink`, `sfs`; 1.22.56);
Flarum is not gated.  `wp-cron.php` stays loopback-only and is never sent
to the gate.

The WordPress, Chevereto and generic PHP gates are server-level locations
in `h5bp/basic.conf` and `h5bp/basic_headers.conf`, which every template
includes once.  When a vhost includes one of their PHP files without one
of those two (an XenForo vhost with a nested `h5bp/php.conf`, a
hand-written vhost), or nginx rejects the gate, setup.sh enables the
XenForo gate alone and says why in its report line (`Anubis: on (XenForo
only: ...)`); the next `--optimize` tries all four again.

| Request | Counted | Challenged |
|---|---|---|
| static files, guest-cache hits (XenForo, WordPress, Chevereto), WebSockets, `/job.php`, `/.within.website/` | never | never |
| loopback, the search engines' crawler ranges (Google, Bing, Apple, DuckDuckGo: their published lists, refreshed daily; a User-Agent alone is never trusted) | never | never |
| any other uncached PHP request (guest cache miss, member page, POST, XHR) | 4 a minute per address (IPv6 per /64) | the 5th within the minute |
| a request with a valid pass cookie | no | no (its login/search POSTs still meet the credential limit) |

The challenge replaces the page with a small page (about 6 KB, status
`429`, `no-store`) whose script finds a SHA-256 proof of work (difficulty
4, under a second on a phone) and reloads the page.  Solving it sets
`uss_pass-auth`: signed with the host's ed25519 key, bound to the address
(an IPv6 client's /64, so privacy-address rotation keeps it), valid 7
days.  Members count like everyone else until they pass once.  A browser
without JavaScript cannot pass.

Anubis is compiled on each host from the project's fork
([`droplinxuser/anubis-compiled`](https://github.com/droplinxuser/anubis-compiled),
branch `uss`: upstream 1.29.0-pre1 (1.22.53; a pre-release) without the branding, the WebAssembly
challenges, the unused store backends, gRPC and the Kubernetes YAML code;
the gate's settings compiled in) with a temporary Go toolchain; both
archives are pinned by SHA-256 in `anubis-build.conf`, and only the binary
(about 21 MB, static, `GOAMD64` v3/v2/v1 from the CPU flags) stays.  The
unit is sized from the hardware (`GOMAXPROCS` half the CPUs, 1-4;
`GOMEMLIMIT` RAM/32, 64-512 MiB, booked in the memory plan; `MemoryMax`
twice that), listens only on `/run/anubis/anubis.sock` (group `anubis`,
which nginx's user joins) and has no network access at all
(`RestrictAddressFamilies=AF_UNIX`; `systemd-analyze security` 1.1).  The
daily `setup-build-refresh.timer` refreshes the crawler list and rebuilds
when the pinned commit or the CPU level changed.  If Anubis is down, nginx
serves pages without the check (fail open, 2 s timeouts), limited to 2 a
second after a burst of 30 per address since 1.22.52; Anubis's own pages
(`/.within.website/`) are limited to 5 a second after 20, and its check
URL answers only nginx's subrequest.  nginx
keeps Anubis's "valid" verdict 5 minutes per cookie and address
(`/home/anubis_cache`, a 4 MB zone), so a pass holder's pages skip the
signature check; a refusal is never stored.  `anubis=off` removes the
gate, the unit, the binary, the key, the crawler list and the verdict
cache; `--purge nginx` does too.  The gate needs nginx with `auth_request` (build recipe 9,
1.22.51) and the nginx tree 1.7.10 (1.7.11 for the limits above).

### PHP (`--php`)

| Option | Default | Effect |
|---|---|---|
| `ver=X.Y` | the newest series php.net has released | PHP series to build; any series from 8.1 on.  The newest X.Y.Z release of that series is built, never an RC |
| `ext=LIST` | none | optional extensions added to the per-application set, comma-separated (`ext=intl,gmp`); `-NAME` drops one you added earlier, `none` clears the list.  Persisted as `PHP_EXT_EXTRA`.  A name the source build cannot compile is refused before anything changes. |
| (automatic) workers | logical CPUs x the blocking factor (see Hardware profile) | `pm = static`, `pm.max_children`; `pm.max_requests` = threads x 1024 |

Environment options:

| Variable | Default | Effect |
|---|---|---|
| `SETUP_PHP_WORKERS_PER_CPU` | by host class (see the pool table) | ignored and reported on install and `--optimize` (1.22.57) |
| `SETUP_PHP_OPCACHE_FILE_OVERRIDE=0` | on | `opcache.enable_file_override = 1` is written by default since 1.22.5 (`file_exists`/`is_file`/`is_readable` on cached scripts answered from OPcache; XenForo member pages measured 2-4 % faster, no tier slower).  A deleted PHP file can still read as present until OPcache revalidates it (60 s).  `=0` leaves the line out; persisted as `PHP_OPCACHE_FILE_OVERRIDE` |
| `SETUP_PHP_ALLOW_MISSING_EXT=1` | off | accept that a detected application loses an extension the source build cannot provide (install, `--upgrade-php`); the affected sites may fail |
| `SETUP_PHP_BUILD_BOLT=0` | 1 | skip the BOLT pass of `--optimize` |
| `SETUP_PHP_PGO=0` | on (1.22.48) | php-fpm is built without profile-guided optimisation.  Persisted as `PHP_PGO` and kept by the profile reset; switching it off rebuilds the plain php-fpm at the next `--optimize`.  Accepts `0/off/no/false` and `1/on/yes/true`; anything else is refused before anything changes |
| `SETUP_PHP_BUILD_PGO` | 1 | `0` skips the PGO pass of one `--optimize` run (not persisted) |

**What it is.**  PHP from php.net, redis and igbinary from PECL, and every
library PHP links (OpenSSL, PCRE2, zlib-ng, libxml2, libsodium, GMP, GNU
libiconv, curl, libjpeg-turbo, libpng, libwebp, libzip, SQLite, ICU only
for `intl`, and mimalloc as the allocator), each from its own project at the version in
[`php-build.conf`](php-build.conf), compiled with clang at `-O3
-march=native -fPIE` with the hardening flags and linked statically with
ThinLTO.  php-fpm and the `php` CLI are built from one configured tree, so
both have the same extensions.  php-fpm is then compiled with LLVM IR
profile-guided optimisation (PGO, 1.22.48) from a profile recorded on this
host: a temporary instrumented php-fpm (one worker, the live `php.ini` and
`conf.d`, the pool's own user) behind a temporary nginx on 127.0.0.1 serves
a bounded guest crawl of the host's own sites (XenForo first, then
WordPress and Chevereto; other PHP vhosts only with
`PHP_BUILD_PGO_GENERIC=1`, since a small PHP tool's GET links may act; never
a site the live nginx keeps from anonymous guests with `auth_basic`,
`auth_request`, `deny all` or `satisfy` on its home page or its PHP; GET
only, no cookies, no forms, no login, admin, account, cart, checkout,
install, search, token or action URLs; about 3 minutes; each site on its own
127.0.0.1 port, so a home page that redirects to the public name of a
proxied origin is still crawled).
Since 1.22.50 the crawl replays live traffic where the host has it, read
without touching the live stack: the URLs in the guest page caches' keys
(written by real visitors within the cache's inactive window) and, when the
operator turned one on for a vhost, the 2xx GETs of its access log, through
the same guest filters; the hottest URLs repeat most, the crawl fills the
rest, and on a host with several sites the 3 minutes are split by each
site's share of the live hits (application weights when a site has none;
`PHP_BUILD_PGO_LIVE=0` turns it off; the `live=` field of the training
summary counts the sites that used it).  The instrumented php-fpm never
serves visitors (instrumented code is slower): live traffic is replayed on
the temporary stack, not routed to it.
Then php-fpm (and, before 8.5, `opcache.so`) is rebuilt with the profile.
Where the CPU has branch records (LBR), BOLT then rewrites php-fpm from a
60 s perf sample of live traffic (at least 300 profiled php-fpm functions);
without LBR (AMD Zen 1-3, most VMs) PGO is the only layout optimisation
(sampled BOLT on top of PGO measured slower).  The `php` CLI is never built
with the profile and never BOLTed: it runs cron jobs, and a profile made it
4.8 % slower without the JIT.  Measured (`tests/stress-site/RESULTS.md`): on
an AMD EPYC 7401P PGO gave +6.1 to +8.4 % req/s on all four XenForo tiers;
on the Xeon E-2236 PGO+BOLT gave +7 to +10 % over the plain build and about
+1.5 % over BOLT alone; p99 was lower everywhere.  A host with no PHP site
yet (before `--domain`) skips PGO and records `pgo=skipped:noapp`; the next
`--optimize` trains.  A training in which no site answered one page with
2xx (every home page redirected away or failed, e.g. a WordPress before its
installer ran) records `pgo=skipped:noanswer`, counts no try and is retried
by the next `--optimize` (not by the daily refresh: each try costs an
instrumented build); an interrupted pass (Ctrl-C) records
`skipped:interrupted` and stops its builds and training stack with it.  A
failed pass keeps the running build and records `pgo=failed:<stage>` with
the reason; it is retried twice per build.  The
crawl touches the live database like any guest (view counters, the online
list).
OPcache is compiled in from PHP 8.5; before 8.5 PHP can only build it as a
shared module, which lives in the build root and is loaded with its full
path from `conf.d/00-setup-opcache.ini`.  No other shared module exists, so
no `extension=` line is ever needed.  A library is built only when the
host's extension set needs it.  BOLT needs `perf` for the running kernel
(`linux-tools-$(uname -r)`) and CPU branch records (LBR); a VM without them
keeps the ThinLTO build.  The allocator is always mimalloc: a static mimalloc
replaces malloc in php-fpm and php (`build.info` `malloc=`; the verify
refuses a binary that does not run on it).  nginx's TLS library is
AWS-LC (`TLS_LIB` in `nginx-build.conf`, default and only value `aws-lc`).
Measured on XenForo (pinned clock, interleaved runs): mimalloc made
uncached guest and member pages 3.3-3.8 % faster than glibc's malloc and
halved PHP-FPM RSS under load (about 640 MB to 320 MB); AWS-LC made cached
pages 2-5 % faster than OpenSSL 4.1 and cut nginx RSS by a fifth to a quarter
(300-320 MB to 234-237 MB), with uncached pages within noise.  p99 was equal or
lower everywhere.  With session tickets off, AWS-LC resumes TLS 1.2
sessions from the shared cache but not TLS 1.3 ones: a TLS 1.3 client that
reconnects straight to the origin (not through Cloudflare) does a full
handshake.  nginx does not build OpenSSL, so `OPENSSL_VERSION` only applies
to PHP.  A `TLS_LIB` other than `aws-lc` is refused by `build` and `check`;
a PHP build on another allocator is reported stale and rebuilt on mimalloc.

**Checks before it serves.**  The candidate must start without warnings,
list exactly the expected modules per SAPI (FPM: the set, PHP's fixed core
and `cgi-fcgi`; CLI: the set, the core and `pcntl`), and pass `php-fpm -t`
against the live pool configuration.  The running build keeps serving until
the new one has passed every check.  The binary php-fpm runs is stripped
(`php-fpm.lto` keeps the symbols for BOLT).

| Measured vs the Sury package (1.21.70, 5 rotated rounds, pinned clock) | XF thread | XF home | WP home | Chevereto uncached |
|---|---:|---:|---:|---:|
| hardened + BOLT (the shipped recipe) | **+10.6 %** | **+6.8 %** | **+6.5 %** | **+3.8 %** |
| hardened + zlib-ng, before BOLT | +3.7 % | +2.4 % | +2.9 % | **+9.8 %** |

The hardening costs 0.5-2 % and stays.  zlib-ng speeds up the gzip PHP
does itself for WordPress and Chevereto pages (always on: the managed ini
turns `zlib.output_compression` level 6 on for every WordPress and Chevereto
root behind an encoding-aware guest cache key, so the cache stores the gzip
page; the tracing JIT covers WordPress roots too.  The
`SETUP_PHP_PAGE_GZIP` and `SETUP_PHP_JIT_WORDPRESS` opt-outs were removed in
1.22.50; a pin an older release wrote is dropped from
`/etc/default/setup-tuning`).
There is no ImageMagick: WordPress, XenForo and Chevereto all use
GD.  `intl` is not built by default: XenForo ships Symfony's intl
polyfills, WordPress checks `function_exists`, and Chevereto does not use it.

#### Extension sets (per application)

The build carries exactly the host's effective extension set: the base set,
plus the set of every application found on the host, plus `PHP_EXT_EXTRA`.

| Set | Extensions |
|---|---|
| Base (always) | ctype curl dom fileinfo filter gd iconv libxml mbstring mysqlnd openssl opcache phar posix session simplexml tokenizer zlib, and pcntl in the CLI only (phar, posix, tokenizer and pcntl are for wp-cli and composer), plus PHP's always-on core |
| WordPress | mysqli gd curl mbstring exif zip xml sodium; + redis igbinary when a Redis object-cache drop-in needs `\Redis` (no Predis fallback) or Object Cache Pro is installed |
| XenForo | mysqli gd curl mbstring zip exif gmp sodium; + xml only when the board's code (core, add-ons, vendor libraries) calls `xml_parser_create`, or `utf8_encode`/`utf8_decode` on PHP below 8.2 (1.22.18: XenForo itself uses DOM and SimpleXML) (gmp: push notifications, which XenForo enables by default, call `gmp_strval` unguarded; sodium: passkeys and the JWT keys); + every `php-ext/NAME` an installed add-on's `addon.json` requires (XenForo refuses to install or upgrade the add-on without it); + redis igbinary when `src/config.php` selects the `Redis` cache provider or the SV RedisCache add-on (`SV\RedisCache\Redis`, since 1.22.13) |
| Chevereto | pdo_mysql pdo mysqli redis igbinary gd curl mbstring exif fileinfo xmlwriter zip |
| Other PHP apps (`--domain app=` flarum, polr, lychee, sfs, php, or a PHP root that is none of the three) | mysqli pdo_mysql pdo tokenizer bcmath sqlite3 pdo_sqlite xml xmlwriter zip exif; shlink adds gmp |
| Composer projects (Laravel, Lychee, Symfony, Flarum...: a `composer.json` in the root or its parent) | + every buildable `ext-NAME` under `require` in the project's `composer.json` and in `vendor/composer/installed.json` (never `suggest` or `require-dev`); + intl when the project's own code (`app`, `src`, `lib`, `config`, `routes`, `resources/views`; not `vendor`) calls `NumberFormatter`, `IntlDateFormatter`, `Collator`, `Normalizer::`, `grapheme_*`, `idn_to_*` or Laravel's `Number::format`/`currency`/... (1.22.26; an application's own `Locale` or `Number` class is not a use, `SETUP_PHP_INTL_SCAN=0` turns the scan off; dev-only packages and imagick are never added) |
| Any application root that uses SQLite | sqlite3 pdo_sqlite (a scan of the root, 4 levels deep and at most 20 s, skipping `vendor`, `node_modules`, `cache`, `.git` and the upload trees `data/` and `internal_data/` of a XenForo root and `wp-content/uploads/` of a WordPress root, for `new SQLite3`, a `sqlite:` PDO DSN or a database file with the "SQLite format 3" magic) |
| `--php ext=` only | anything else the build can compile: bcmath calendar ftp gettext gmp imagick (builds ImageMagick 7 from source: JPEG, PNG, WebP, GIF) intl (builds ICU) shmop soap sockets sysvmsg sysvsem sysvshm xmlreader, and the names above |

* Applications are detected from the vhost roots in `/etc/nginx/conf.d`,
  the `/var/www` tree and the `--domain app=` entries of the run.
* Detection only **adds**: the set of the current build is always part of
  the new one, so an unmounted volume, an unreadable config or a scan
  timeout never shrinks a live build.  A set shrinks only through
  `--php ext=-NAME`, `--php ext=none` (or the same `ext=` on `--optimize`,
  which works on every supported release while `--php` needs 26.04) or a
  removed `--domain`.
* A bare `--php` on a host with no application and no previous build gets
  the union of the WordPress, XenForo and Chevereto sets, so a site dropped
  in later does not answer 500.

**`PHP_EXT_EXTRA` is operator state and stays.**  It holds the names
added with `--php ext=` or `--optimize ext=` (and, on a host migrated from
1.21, the modules Sury loaded then); the profile reset of `--optimize`
keeps it, and removing it from `/etc/default/setup-tuning` by hand would
let the next build drop an extension a site uses.  Trim it with
`--optimize ext=-NAME` or `ext=minimal` instead.  A host that serves only
XenForo and still lists 1.21 leftovers there can drop the ones XenForo
never uses (calendar, ftp, gettext, pdo, pdo_mysql, shmop, sockets,
sysvmsg, sysvsem, sysvshm, xmlreader) with `ext=-NAME`; a name XenForo or
an add-on requires (ftp with an FTP adapter in `config.php`, calendar for
an add-on that declares it) is still built.  The one-time automatic
removal of those leftovers (1.22.15-1.22.36) is gone; its stale markers in
`/etc/default/setup-tuning` are not read and the next `--optimize` profile
reset clears them with the other retired pins.


* `--optimize` and the daily refresh (with `AUTO_UPDATES=1`) rerun the
  detection.  When the set grew (for example a XenForo `config.php` switched
  its cache to Redis), the active version is rebuilt; until then the
  `--optimize` report says so.
* A build refuses to serve unless its set covers every hard requirement of
  every detected application.  The effective set is recorded in
  `build.info` as `exts=`, and `php-build.sh status` prints it.

Install behaviour:

| Area | Detail |
|---|---|
| Source | php.net; no Sury repository, no Ubuntu PHP packages |
| One version only | both nginx and the pool use `/run/php/php-fpm.sock`, so only one PHP-FPM version is active (`/etc/php/setup-active`); it owns the socket, `/usr/local/bin/php` and the CPU-change chain |
| First installation | `--php` builds the requested series (or the newest php.net release) on a host without PHP |
| Existing host | `--php` keeps the installed build (rebuilt only when stale or when `ext=` grew the set), its extra pools and the operator's `conf.d` files, and re-applies the managed configuration.  A different `ver=` is refused: changing the series is `--upgrade-php`'s job |
| Legacy host | a packaged PHP-FPM that serves blocks `--php`; with 1.21 evidence (Sury PHP) and no finished migration every mode is refused, while a finished migration that left it serving passes with a warning (see [Upgrading from 1.21.x](#upgrading-from-121x)) |
| Layout | binaries `/usr/local/lib/setup-php/X.Y/sbin/php-fpm` and `bin/php`; links `/usr/local/bin/phpX.Y`, `/usr/local/sbin/php-fpmX.Y`, `/usr/local/bin/php` (active version) and `/usr/bin/php`, `/usr/bin/phpX.Y` once no package owns those paths.  Configuration `/etc/php/X.Y/{fpm,cli}`: `php.ini` from that version's `php.ini-production` plus the managed settings, `php-fpm.conf`, `pool.d/www.conf` (written only when absent or recognisably ours), `conf.d` settings files |
| Unit | `/etc/systemd/system/phpX.Y-fpm.service`, `Type=notify`, `-c /etc/php/X.Y/fpm/php.ini` and `PHP_INI_SCAN_DIR=/etc/php/X.Y/fpm/conf.d`, `LimitNOFILE=524288`, `UMask=0027`, `KillSignal=SIGQUIT`, a CPU gate and `php-fpm -t` before every start |
| Sessions | `/var/lib/php/sessions` (www-data, 0700, from `tmpfiles.d/setup-php.conf`), collected by PHP itself (`session.gc_probability = 1`, divisor 1000); there is no `phpsessionclean` timer.  A pool that runs as another user gets `/var/lib/php/sessions-<user>`.  **Chevereto** keeps file sessions in its own directory (`/tmp` unless `CHEVERETO_SESSION_SAVE_PATH` says otherwise), one per guest visit: PHP's GC is off for its roots (a `[PATH=]` section) because it scanned that whole directory while the request held the session lock, and `setup-php-sessionclean.timer` deletes the expired files every 10 minutes instead.  The `--optimize` report shows the two `env.php` lines that move Chevereto sessions to Valkey (member explore 9,466 vs ~2,200 req/s on the EPYC test host) |

Pool (`pool.d/www.conf`):

| Setting | Value |
|---|---|
| `pm` | always `static` |
| `pm.max_children` | logical CPUs x factor, capped by the shared memory plan (at most RAM/2 at 96 MB per worker, 512 maximum).  When several PHP-FPM versions run at once (an inherited host), the planned pool is split between them, and MariaDB/Valkey connection limits count every running pool |
| Workers-per-CPU factor | 1.0 with a local MariaDB on flash storage; 1.5 on a shared/virtual CPU or a remote database; 2.0 on spinning disks |
| `pm.max_requests` | threads x 1024 |
| `request_terminate_timeout` | 300s |
| Slow log | 10 s |
| `rlimit_files`, systemd | 524288; `LimitNOFILE=524288`, `UMask=0027`, `KillSignal=SIGQUIT` (graceful stop: workers close their persistent MariaDB connections, so a restart logs no "Aborted connection" warnings) |

`php.ini` (`conf.d/zz-setup-optimize.ini`):

| Setting | Value |
|---|---|
| `memory_limit` | 256-512M (128M under 2 GB of RAM) |
| OPcache | 128-512 MB with interned strings |
| Realpath cache | 4-16 MB |
| MariaDB | socket defaults (`/run/mysqld/mysqld.sock` is compiled in) |
| `opcache.jit` | always `tracing`; there is no mode switch |
| `opcache.jit_buffer_size` | OPcache/8, 32-128 MB; carved out of the OPcache shared-memory segment once per pool, not per worker |
| `opcache.validate_timestamps` | 1 with `revalidate_freq = 60` (always: a changed PHP file is picked up within a minute, no reload after a deploy) |
| `opcache.file_cache` | written explicitly empty, because scripts restored from the file cache are never JIT-compiled |
| Uploads | `upload_max_filesize = 100M`, `post_max_size = 102M`: above the Chevereto vhost's `client_max_body_size 101m`, so nginx's 413 is the one effective limit instead of PHP silently emptying `$_POST`/`$_FILES`.  Behind Cloudflare Free or Pro the edge caps a request body at 100 MB (413 from Cloudflare), so the largest Chevereto upload through a proxied hostname is a little under 100 MB |
| `custom_dan.ini` | refreshed from `configs/php/` while the host timezone is kept |

Measured on the test host (XenForo 2.3.13 + WordPress 7.1.4, PHP 8.5.12, 32
workers, 20 s runs, 100 members): tracing beat JIT off by 5% on XenForo
members (910 vs 864 req/s, p50 69 vs 73 ms).

nginx-side repairs made by the PHP step: `fastcgi_param PATH_TRANSLATED` is
repaired in every `h5bp/php*.conf`, and any per-request `PHP_ADMIN_VALUE
open_basedir` is commented out (PHP-FPM caches admin values per worker, so
one vhost's setting leaked onto every other vhost of the shared pool).

### XenForo (`--domain ... app=xf`)

Cacheable guest requests are served from a named location
(`@xf_guest_cache`) that never forwards `Set-Cookie`, so one visitor's
`xf_csrf` cookie is not replayed to the next; XenForo's own JavaScript
fetches a fresh token from `/login/keep-alive` when the cookie is missing.
Members, POSTs, AJAX requests (`X-Requested-With`) and no-cache URIs stay
in the uncached PHP location.  Only the front controller (`/index.php`)
feeds the guest cache; any other script (`job.php`, add-on or payment
endpoints) is never cached, and a response that sets a XenForo session,
user or 2FA-trust cookie is never stored (1.22.41).

Uncached XenForo pages (members, guest bypass, `admin.php`, `job.php`) are
compressed by nginx, not by XenForo: the uncached handler
(`h5bp/php_xf_handler.conf`) gives PHP an empty `Accept-Encoding`, so
XenForo's level-9 gzip never runs in a PHP worker and nginx applies
Brotli level 1 (gzip level 4 for clients without Brotli) instead.  That rule is in the nginx tree, so it works
from the first request of a new install and reaches existing hosts with the
next `--optimize`.  Measured on the Xeon E-2236 test host at a pinned clock:
XenForo's gzip was 12 % of php-fpm CPU on a member thread page; moving it
gave member home +5 % (473 -> 497 req/s) and member thread +9 % (261 -> 285),
p99 566 -> 503 ms on the thread page.  The `src/config.php` block below is
kept as a second guard for older trees; `XF_MEMBER_GZIP=xenforo` no longer
makes XenForo compress uncached pages.

Compression is split (`XF_MEMBER_GZIP=nginx`, the default): every XenForo `src/config.php` gets a managed block
at its end, `$config['enableGzip'] = !isset($_COOKIE[<prefix>session]);`.
Guests keep XenForo's own level-9 gzip, which the guest cache stores once,
and a hit costs no compression; visitors with a session get plain HTML that
nginx compresses at level 4 (XenForo's gzip was 15 % of member-page PHP
CPU).  Measured: member thread +4 %, guest cache unchanged.  The block is
linted before it is written.  An earlier one-statement `$config['enableGzip'] = ...;` line
(older installs carry `= false;`) is a duplicate next to it and is commented
out with a `// setup.sh superseded (enableGzip block below): ` prefix;
`SETUP_XF_MEMBER_GZIP=xenforo` removes the block and restores that line
exactly.

The vhost serves guest pages from the FastCGI cache for 5 minutes with a
map-based bypass for `xf_session`/`xf_user`/admin/login cookies, a key that
varies on style, style variation, language and `Accept-Encoding`, background
refresh and stampede lock, 301 for 1 h and 404 for 1 min, never 5xx, an
immutable 30-day location for `/js`, `/styles` and `/data`, and the
server-level security headers re-included inside the PHP locations (a
location-level `add_header` would otherwise drop HSTS). `--optimize` repairs
or completes the same block on older hosts. Application-side findings from
the test host: disable the
"Members online", "Trending" and "Featured" forum-list widgets if unused
(+39% authenticated throughput) and use
`$config['db']['host'] = 'p:localhost'` for persistent connections.

The XF data cache is a host-specific decision. With **php-redis** loaded and
Valkey on the local Unix socket it measured **+7–9 %** authenticated
throughput on the 1.21.23 audit (PHP 8.5, Ubuntu 26.04).  The PHP build adds `redis` and `igbinary`
by itself when `src/config.php` selects XenForo's own `Redis` provider or,
since 1.22.13, the SV RedisCache add-on (`SV\RedisCache\Redis`): its Credis
client uses php-redis and igbinary whenever they are loaded and stores
igbinary-encoded sessions, so removing them would log every member out.
Keep the cache when `redis` is in `php -m`, and re-measure on the actual
stack.

### MariaDB (`--mariadb`)

| Option | Default | Effect |
|---|---|---|
| `user=U` | required | admin user, created for `localhost`, `127.0.0.1` and `::1` (needed with `skip_name_resolve`) |
| `pass=P` | required | its password; also written to `/etc/mysqlbkup.cnf` (mode 600) |
| `size=auto\|4gb` | `auto` | InnoDB buffer pool: `auto` = live data+index plus 5% (128 MB minimum; the whole database fits whenever RAM allows: the ceiling is the shared 80%-of-RAM budget after the PHP, Valkey, Elasticsearch and HugePages reservations, trimmed only when they do not all fit; 1.22.22, before it a host with other services capped the pool at half of RAM). A live pool more than one 5% step plus one InnoDB chunk (128 MB, or the live `innodb_buffer_pool_chunk_size` when larger) above the target is shrunk to it online (no restart on MariaDB 10.9+, where the redo log resizes online too; the first 1.21.49 run restarts once where a small pool had capped the redo log buffer), so the pool never holds RAM the data does not use; an empty database gets 128 MB on a fresh install and on `--optimize` alike (1.22.50; a fresh install used to book `clamp(RAM/16, 256 MB, 4 GB)`, which the next `--optimize` shrank), and an import re-plans from its data. The redo log is 25% of the pool, at least 256 MB when the data directory has 4 GB free (1.22.52: 2-4 % more write and update throughput than the 64 MB a small pool gave) and at most 4 GB (at least the log buffer, so a shrink stays online; on MariaDB 10.6 a change waits for the next restart instead of restarting the server). `loose-innodb_buffer_pool_size_max` = 80% of RAM lets a pool grow online after a restart (address space only; ignored by releases without it, and never itself a reason to restart). An explicit size is reserved verbatim |
| `bind=ADDR[,ADDR...]` | `127.0.0.1` | comma-separated IPv4 addresses and/or `::1`; `IPV4` resolves the public address and falls back to the local outbound IPv4 behind NAT. TCP 3306 is never opened in the firewall |

MariaDB stays the apt package (`mariadb-server`, `mariadb-client`) and needs
the 4 GB class.

Environment option:

| Variable | Default | Effect |
|---|---|---|
| `SETUP_MARIADB_IO_CAPACITY="r m"` | by disk and host class | pins `innodb_io_capacity` and `innodb_io_capacity_max` for an install/one run; `--optimize` ignores it |
| `SETUP_MARIADB_QUERY_CACHE=0` | on | the query cache is on by default since 1.22.36 (`query_cache_type = 1`, `query_cache_size` = RAM/1024 rounded down to 8 MB, clamped to 16-64 MB, `query_cache_limit = 1M`): on XenForo 2.3 with 100k posts it measured 9.6-11.2 % faster on guest and member pages, 9.2-11.9 % with a writer posting 2 replies/s, 7.5-10.3 % with 48 PHP workers, 200 connections and the writer, no tier slower (about 35 distinct queries cached, under 1 MB).  `=0` (also `off`, `no`, `false`) writes `query_cache_size = 0` / `query_cache_type = 0`; `1`, `on`, `yes`, `true` or empty mean on (any case); any other value is refused before anything changes; persisted as `MARIADB_QUERY_CACHE`.  `--optimize` applies either change with `SET GLOBAL` when the drop-in already exists, the server is running and no restart-only key changed; a `SET` the server refuses waits for the next restart instead of forcing one.  Every later `--optimize` without a MariaDB restart compares the running server with the drop-in, retries the `SET` once, and reports a server still off as "configured (NM) but OFF on the running server; it applies at the next MariaDB restart" (no restart forced).  Throughput measured on one Intel host (Xeon E-2236, MariaDB 11.8) only; the live enable was verified on MariaDB 11.8 and on a live 10.11.14 server (OFF to 56 MB with no restart) |
| `SETUP_MARIADB_INNODB=0` | 1 | keeps application tables on MyISAM, Aria and MEMORY (see below) |
| `SETUP_MARIADB_INNODB_MAX_MB` | 256 | the largest table (data + index) `--optimize` moves to InnoDB by itself |
| `SETUP_MARIADB_INNODB_SEARCH_MAX_MB` | 512 | the same for XenForo's `xf_search_index` (1.22.16) |

**Table-locking engines move to InnoDB (1.22.14).**  Every `--optimize`
(and the re-optimization after a `--domain ... sql=` import) moves the
MyISAM, Aria and MEMORY tables of every application database to InnoDB,
online, one table at a time; MariaDB's own schemas are left alone.  Those
engines lock the whole table for each write and every reader waits: on a
live XenForo origin the MEMORY `xf_session_activity` table (written on each
page, read by the online-members join, purged by a cron `DELETE`) held
guest pages for 3-8 s at a time.  Interleaved A/B on that origin, three
4-minute rounds per engine under live traffic: table-lock waits 1.4-4.1/s
-> 0, requests over 1 s 10 -> 0, slowest request 3.5-7.8 s -> under
0.55 s, p99 -6 %, p50 unchanged, +5 % requests served by the sequential
probe.  Left alone and listed in the report, with the statement to run by
hand: a table with a FULLTEXT index (InnoDB's full-text search has another
minimum word length and stopword list, so search results can change),
except XenForo's `xf_search_index` (1.22.16: XenForo runs on InnoDB
FULLTEXT; on a live board 781 MB moved in 217 s and the same searches
returned the same counts), which moves up to
`SETUP_MARIADB_INNODB_SEARCH_MAX_MB` (512: a post saved during the copy
waits for it, and PHP-FPM kills a request at 300 s; 512 MB is about 140 s
at that rate, twice as fast as the limit for a slower host),
a table over `SETUP_MARIADB_INNODB_MAX_MB` (the engine change copies it
and blocks its writes meanwhile), and the MyISAM tables of a schema that
holds a MERGE (`MRG_MyISAM`) table, which only opens MyISAM tables.  The
`ALTER` adds `ROW_FORMAT=DEFAULT` and `LOCK=SHARED` (reads go on during the
copy), so an inherited FIXED or PAGE row format
does not block it.  Each `ALTER` waits at most 2 s for its table lock,
because new queries on that table queue behind a waiting `ALTER`: a busy
table is retried by the next run instead of stalling the site.  A table
MariaDB refuses for another reason (an AUTO_INCREMENT column that is not
first in its key, a row too large for InnoDB) is reported with MariaDB's
message; the refusal comes before any row is copied.  The dry run lists what would move.

After a large `--domain ... sql=` import or an application-level bulk seed, run
`--optimize` again (or pass `--mariadb size=...`) so the buffer pool is
re-planned against the new data size.  `--diagnostics` warns when the live
data is larger than the current pool; a host that was sized while the
database was empty keeps the small value until the next optimize run, which
sizes the pool to data+5% in either direction.

Installed:

| Item | Detail |
|---|---|
| Packages | `mariadb-server`, `mariadb-client` |
| Service files | systemd `LimitNOFILE` drop-in; the AppArmor capability override Ubuntu 26.04 needs for `mariadb-install-db` |
| Tools | `mysqltuner.pl` (from `configs/tools/mysqltuner.pl.gz`); the `mysqlbackup` utility, downloaded from [droplinxuser/mysqlbackup](https://github.com/droplinxuser/mysqlbackup) (`MYSQLBACKUP_REPO_REF`, default `master`) on every install (`/etc/mysqlbkup.cnf`; 7 dumps kept per database, a week of nightly backups, older ones deleted after each verified dump; a re-run keeps an existing `/etc/mysqlbkup.config`, and `--basic`/`--optimize` move a count left at an old default (3, 5 or 30) to 7; a dump that fails or is cut short never replaces the good ones; a failed download warns and keeps an installed script; every `--optimize` replaces `/usr/local/bin/mysqlbkup.sh` with the repository version when it differs, never touching `/etc/mysqlbkup.cnf` or `/etc/mysqlbkup.config`) |
| Validation | the generated files are checked with `mariadbd --help --verbose` before any restart |

Base block (`50-server.cnf`):

| Setting | Value |
|---|---|
| Character set | utf8mb4 |
| `skip_name_resolve` | on |
| `innodb_snapshot_isolation` | 0, so REPEATABLE READ keeps MySQL's behaviour and XenForo does not hit MariaDB error 1020 |
| `local_infile` | 0 |
| `secure_file_priv` | set |
| `bind-address` | from `bind=`; a commented-out `bind-address` is left alone by `--optimize` |

Hardware profile (`99-setup-optimize.cnf`):

| Setting | Rule |
|---|---|
| Buffer pool | from the plan (see `size=`) |
| Redo log | pool/4, at most 4 GB; at least 256 MB when the data directory has 4 GB free (3 GB once the log already has the 256 MB floor), otherwise no floor |
| `innodb_io_capacity` / `_max` | NVMe 10000/20000 (VPS 3000/6000); SSD 4000/8000 (VPS 1000/2000); HDD 400/800 with `flush_neighbors=1` |
| I/O threads | `clamp(threads/2, 4, 16)` |
| `thread_handling` | `pool-of-threads`, sized to the CPUs |
| `max_connections` | PHP workers x 1.25 + 50 (threads x 32 without PHP), 200..2000, never below the peak since the server started (`Max_used_connections`) plus a quarter, at most the live value (1.22.52; earlier releases kept any larger live value, so it only ever rose) |
| Table caches | `clamp(max_connections x 16, 4000, 32768)` |
| Temp tables | `clamp(RAM/256, 32, 256) MB`, capped at pool/8 |
| Query cache | `query_cache_type = 1`, `query_cache_size` = RAM/1024 rounded down to 8 MB, clamped to 16-64 MB, `query_cache_limit = 1M` (1.22.36; off with `SETUP_MARIADB_QUERY_CACHE=0`) |
| Full-text (1.22.50) | for each InnoDB XenForo `xf_search_index` that MySQL search queries (not when the XFES add-on is active and `xfesEnabled` is on): `innodb_ft_cache_size` = largest index/32 in 8 MB steps, 8..76 MB, and `innodb_ft_total_cache_size` only when tables x cache exceeds the 640,000,000-byte default (up to 1525 MB, the server's maximum); both are booked in the memory plan and are restart-only, so a change waits for the next MariaDB restart.  `innodb_ft_result_cache_limit` = RAM/16 in 64 MB steps, 64..1907 MB, set online.  An index Elasticsearch serves keeps its engine (the InnoDB conversion skips it) |
| Flush method | MariaDB 11.0+: `innodb_data_file_buffering`, `innodb_data_file_write_through`, `innodb_log_file_buffering`, `innodb_log_file_write_through` = OFF (O_DIRECT; 11.0-11.7 got the deprecated `innodb_flush_method` before 1.22.50); 10.x: `innodb_flush_method = O_DIRECT` |
| `flush_log_at_trx_commit` | 2: the redo log is written at each commit but flushed to disk about once a second, so an OS crash or power loss can lose up to about 1 s of committed transactions (a MariaDB crash alone loses none).  For full durability put `[mysqld]` `innodb_flush_log_at_trx_commit = 1` in a file that sorts after the managed one, e.g. `/etc/mysql/mariadb.conf.d/99-zz-local.cnf` (setup.sh never edits it), and restart MariaDB; it costs one fsync per commit |
| Logs | slow log (1 s, 100 rows, plan+explain) and `log_error` under `/var/www/logs/mariadb/` |

### Valkey (`--valkey`)

| Option | Default | Effect |
|---|---|---|
| `ram=SIZE` | data +20% (128 MB minimum), data = the larger of `used_memory` and its peak since start. A maxmemory more than 10% above that shrinks to it online. An `allkeys-*` cache that fills 83-102% of its maxmemory keeps it (an LRU cache fills any size; `ram=` grows it); a `volatile-*` cache follows its data both ways, except one that has already evicted keys (`evicted_keys` > 0), which is kept like an `allkeys-*` one. A stopped cache, or one started less than a day ago, never shrinks; the floor RAM/64 clamped to 128 MB..1 GB only when no maxmemory is in force and the cache is not measured or started less than a day ago | `maxmemory`; an explicit value is used verbatim |
| `policy=NAME` | `allkeys-lru` | `maxmemory-policy`.  `noeviction` was removed in 1.22.5 (a full cache failed every write; a host that had it moves to `allkeys-lru` on the next `--optimize`).  An adopted Redis/Valkey that keeps its operator AOF persistence (`appendonly yes`) keeps `noeviction` (a data store).  Sessions in Valkey survive clean restarts and reboots through the RDB snapshot (after a crash or power loss the cache starts empty); under memory pressure `allkeys-lru` may evict them, so size `ram=` to hold sessions plus cache.  Never `volatile-*` for sessions: session keys carry a TTL, so `volatile-*` evicts them first |
| `tcp=` | (removed) | Removed in 1.22.28: Valkey is socket-only (`port 0`).  `--optimize` moves the applications it knows to the socket itself (see *Socket only* below); `--purge valkey` restores the TCP port |

**What it is.**  Valkey from its newest GitHub release (pin another in
[`valkey-build.conf`](valkey-build.conf)), compiled with clang at `-O3
-march=native` with the hardening flags and full LTO, with Valkey's bundled
jemalloc and Lua (the XenForo Redis add-ons run Lua scripts) and without TLS
(the applications use the Unix socket), then rewritten by LLVM BOLT from a
perf profile of a `valkey-benchmark` run (GET/SET/HSET/LPUSH/MSET/INCR)
against a private, throwaway server started from the LTO binary on a socket
in the work directory (no port, no persistence, 512 MB), so it needs no live
traffic and never writes to the live cache.  It links only glibc.  A new build serves only after
it answered PING, a Lua `EVAL` and `SAVE` on a private socket.

| Install | Detail |
|---|---|
| Binaries | `/usr/local/lib/setup-valkey/bin/valkey-server`, `valkey-cli`, `valkey-benchmark`, `valkey-check-aof`, `valkey-check-rdb`; links in `/usr/local/bin` |
| User and data | `valkey` system user and group (created when missing), `/var/lib/valkey` 0750, `www-data` in the `valkey` group |
| Unit | `/etc/systemd/system/valkey-server.service` (alias `valkey.service`), `Type=notify`, `User=valkey`, `ProtectSystem=strict`, `NoNewPrivileges`, `MemoryDenyWriteExecute`, `NoExecPaths=/` with `ExecPaths` limited to the build and the system libraries, `LimitNOFILE=524288` |
| Configuration | `/etc/valkey/valkey.conf`, seeded on a host without one; the managed keys below are written by setup.sh |

**Versions.**  The managed `valkey.conf` keeps RDB snapshots (`save 300 1`,
`appendonly no`).  A newer Valkey loads an older RDB, so the newest release
is safe to run; the build never goes below the version of the server that
wrote the data (an older server cannot read a newer RDB/AOF).  With AOF
(`appendonly yes`, kept on an adopted server) `latest` also stays inside the
X.Y series of that server.

Managed `valkey.conf`:

| Setting | Value |
|---|---|
| Network | Unix socket only (`port 0`; 1.22.28 enforces it).  `--optimize` first moves the loopback-TCP users it knows to `/run/valkey/valkey.sock`: WordPress with the Redis Object Cache drop-in (`WP_REDIS_SCHEME` `unix` + `WP_REDIS_PATH`), XenForo `$config['cache']` (host/server = the socket, port 0), Chevereto `CHEVERETO_CACHE_HOST/PORT` and `CHEVERETO_SESSION_SAVE_PATH`, PHP `session.save_path` (php.ini, conf.d, FPM pools; query kept) and Pingvin Share `CACHE_REDIS_URL` (`unix://`, for builds with socket support; its backend restarts and must reconnect on the socket).  Each file is backed up to `/var/backups/setup-valkey-socket/<UTC time>/` and rewritten in place (owner and mode kept), checked (`php -l`, `php-fpm -t`, a re-scan) and put back when a check fails; PHP-FPM reloads once.  TCP stays open only as a safety net, with a **WARNING** naming the cause, while something it cannot move still uses it (W3 Total Cache, LiteSpeed Cache, `WP_REDIS_SERVERS`/`CONFIG` arrays, unknown drop-ins, a Pingvin without socket support, a live TCP client, an operator bind).  Loopback bind (`127.0.0.1 ::1` on Redis below 6.2), `protected-mode` |
| Socket | `unixsocket /run/valkey/valkey.sock`, mode 770, with `www-data` in the `valkey` group |
| Persistence | RDB snapshot every 5 minutes when a key changed (`save 300 1`) and on every clean shutdown, `dump.rdb` in `/var/lib/valkey` (or the adopted server's `dir`/`dbfilename`), `rdbcompression yes`, `rdb-save-incremental-fsync yes`, `stop-writes-on-bgsave-error no`, `appendonly no`: the cache and sessions survive clean restarts, reboots, rebuilds and BOLT.  The snapshot loads only after a clean stop: after a crash, an OOM kill, kill -9 or a power loss the cache starts empty (the snapshot is moved aside to `dump.rdb.unclean-<UTC>`, 2 kept), so stale entries never contradict the database.  `TimeoutStopSec=300` and `shutdown-on-sigterm default force` (Valkey, Redis 7+): a final save that cannot finish never hangs a stop or a reboot.  `--purge valkey` warns when the kept `dump.rdb` was written by a newer build than a packaged Valkey can read.  The `--optimize` report shows the snapshot fork's worst-case copy-on-write against the RAM outside the memory plan.  `--optimize` keeps `appendonly yes` and a non-loopback `bind` of a Redis/Valkey it did not install; `--purge` keeps the data |
| `maxclients` | PHP workers x 4 + 2000, minimum 10000 |
| Other | `tcp-backlog`, `hz 10`, lazy-free |

| Measured (1.21.71 recipe, Unix socket, 5 rotated rounds) | Package 9.0.6 | Compiled 9.2.0 + BOLT |
|---|---:|---:|
| GET / SET, 50 connections, pipelined 16 | 1,067,806 / 978,234 req/s | **+3.1 / +2.6 %** |
| GET / SET / HSET / LPUSH / MSET, no pipelining | 126,518-136,221 req/s | 0 to +1.5 % |
| Share of a member page's server CPU | ~0.3 % | unchanged in practice |

Notes:

- Skipped with a warning when the `redis-server` package is installed:
  remove the package first.  On a host with 1.21 evidence a serving
  `redis-server` refuses every mode (see
  [Upgrading from 1.21.x](#upgrading-from-121x)); elsewhere `--optimize`
  reserves its memory in the plan and does not tune it.
- Runtime values (the snapshot schedule and the port included) are applied
  with `CONFIG SET`; a restart happens only for startup-only keys or a new
  binary, and it saves and reloads the snapshot.
- With php-redis and this Unix socket, XenForo's data cache measured +7–9 %
  authenticated throughput. See the XenForo section.
- `SETUP_VALKEY_BUILD_BOLT=0` skips the BOLT pass.
- One restart per run (1.22.34).  A fresh install builds, BOLTs and
  configures Valkey before its first start (one start, no restart).  When
  `--optimize` has a BOLT pass to make, a configuration that needs a
  restart and a new build wait for the BOLT swap, so one restart applies all
  three; when BOLT does not swap (no branch samples, too few samples) the
  tool's `restart` does it once.  A new configuration that does not start
  is put back first (the BOLT binary and the new build stay); only when
  the previous configuration does not start either does the build fall
  back.  A deferred restart is recorded in
  `/usr/local/lib/setup-valkey/restart-pending`, so an interrupted run
  still restarts on the next one; `valkey-build.sh status` shows it.

### Elasticsearch (`--elastic`)

| Option | Default | Effect |
|---|---|---|
| `host=NAME` | `localhost` | `network.host`; keep `localhost` unless X-Pack security, TLS and a firewall are in place |
| `ram=4g\|auto` | `auto` | JVM heap: `auto` = index store/4 rounded to 512 MB, between 512 MB and 25% of RAM (31 GB ceiling) |

Installed and configured (apt package; needs the 4 GB class):

| Item | Detail |
|---|---|
| Repository | Elastic 9.x |
| `elasticsearch.yml` managed block | `network.host`, single-node discovery, X-Pack security off, `bootstrap.memory_lock`, bool clause/bucket limits, index buffer and fielddata 20%, compression, 200 MB content limit |
| Index in RAM | the memory plan reserves the whole index store (+5% growth) as page cache, taking only from PHP's share; when it fits, `index.store.preload: ["*"]` loads every index file at open (after each restart and boot). Hysteresis: switching on needs the growth room, staying on only the index itself, so a store at the edge does not restart Elasticsearch on every run |
| Thread pools | search `clamp(cpus/2, 1, 16)`, write `clamp(cpus/4, 1, 8)` |
| Heap file | `jvm.options.d/zz-setup-optimize.options`; an operator-owned `jvm.options` is kept |
| System | systemd `LimitMEMLOCK=infinity`, `UMask=0027`, `vm.max_map_count` |
| Single node | yellow health caused by unassigned replicas is fixed (replicas 0 plus a low-priority template) |
| Probe endpoint | follows `http.host`/`network.host`/`http.port` |

### Other packages (`--others`)

Name one or more items, or `all`.

| Item | Installs | Notes |
|---|---|---|
| `smartmon` | `smartmontools` | |
| `nvme` | `nvme-cli` | dedicated host with NVMe storage only |
| `gif` | `gifsicle` | |
| `nodejs` | Node.js from NodeSource | major from `SETUP_NODE_MAJOR` (default 26). An installed major is never switched silently because the native-addon ABI changes: pin it, or set `SETUP_NODE_ALLOW_MAJOR_UPGRADE=1` |
| `sysstat` | `sysstat` with its timers | `sar`/`iostat` performance history |
| `all` | everything above | |

### Domains (`--domain`)

`--domain DOMAIN [app=TYPE] [db=NAME [user=U pass=P] [sql=FILE]] [DOMAIN ...]`

Standalone; needs nginx, and MariaDB when `db=` is given. It can be repeated
and combined with an install. Options follow the domain they belong to.

| Option | Default | Effect |
|---|---|---|
| `DOMAIN` | required | the site's host name |
| `app=TYPE` | `basic` | vhost template: `basic`, `xf`, `wordpress`, `flarum`, `pingvin`, `chevereto`, `polr`, `lychee`, `shlink`, `sfs`, `php`, `node`.  A PHP app adds its extension set to the PHP build; PHP is rebuilt first when the set grows.  PHP apps need the 4 GB class (`basic`, `node` and `pingvin` do not) |
| `db=NAME` | none | create the database (utf8mb4); only when declared |
| `user=U pass=P` | none | create that user with `ALL` on `db=` only, for the three loopback hosts; both are required together |
| `sql=FILE` | none | import a dump (`.sql`, `.gz`, `.xz`, `.zst`, `.bz2`) into `db=` while it is still empty, then re-size MariaDB (and the Valkey/Elasticsearch shares it was taken from) |

Environment option:

| Variable | Default | Effect |
|---|---|---|
| `SETUP_DOMAIN_OPTIMIZE=0` | on | skips the closing tuning pass, for a deployment script that copies the application files afterwards and tunes separately |

Created per domain:

| Path | Content |
|---|---|
| `/var/www/<domain>/public/` | document root owned by www-data |
| `/etc/nginx/ssl/<domain>/` | self-signed certificate (for Cloudflare "Full" mode; replace with your own for direct TLS) |
| `/etc/nginx/conf.d/<domain>.conf` | vhost rendered from the repository template and tested with `nginx -t` |

Notes:

- A dump that carries its own `CREATE DATABASE`/`USE` for another schema
  (taken with `--databases`) is refused before anything is loaded.
- Existing vhost files and databases are preserved (an existing tree is not
  re-chowned). Application code is not installed.

The run ends with the same tuning pass `--optimize` performs, because a new
vhost changes the plan (PHP-FPM worker cap, OPcache file budget, guest cache
for the new root, managed wp-cron / XenForo job entries): a domain install
therefore leaves the host in the state "install, then `--optimize`" produced.
`SETUP_DOMAIN_OPTIMIZE=0` skips that pass for a deployment script that copies
the application files afterwards and tunes separately.  The pass runs after
the installation summary, in the main process: an interrupted run resumes a
web tier it paused for a MariaDB restart, and a failed tuner ends the run with
a non-zero exit and the optimize report, exactly like `--optimize`.

## Centrifugo

| Command | Purpose |
|---|---|
| `--centrifugo [OPTIONS]` | Centrifugo v6, the realtime server of the USS Accelerator XenForo add-on (Feature C: live posts, typing, presence, DM push).  Standalone on a host that runs setup.sh's nginx (Ubuntu 22.04, 24.04 or 26.04), or with `--basic --nginx ...` on a fresh 26.04 install, where it runs after `--domain` |

| Option | Default | Effect |
|---|---|---|
| `domain=auto\|NAME[,NAME]` | `auto` | browser origins (`client.allowed_origins`): `auto` takes every `server_name` of the 443 server blocks of each XenForo vhost whose board has the add-on installed (`src/addons/USS/Accelerator/addon.json`), the `www` redirect block included; port-80 blocks, `_`, regex and wildcard names never.  A list is used as given; a wildcard is refused |
| `prefix=xf[,xf2]` | `xf` | the channel namespaces of each board: the add-on's `ussAccRealtimeChannelPrefix` (2-32 of `a-z A-Z 0-9 _ -`) and its typing twin `<prefix>_typing`.  A prefix equal to another's `<prefix>_typing` is refused |
| `conns=auto\|N` | one per MB of RAM, 2000..10000 (1.22.50; it jumped from 2000 to 10000 at the 4 GB class, booking ~800 MB on a 4 GB host; the largest boards peak near 10k members online) | expected peak member sockets (one per open member tab; guests never connect).  It sizes `LimitNOFILE`, the memory booking and nginx's connection table; it never caps members |
| `version=pin\|6.X.Y\|latest` | `pin` ([`centrifugo-build.conf`](centrifugo-build.conf), 6.10.5, probed with the add-on's client protocol) | `latest` follows the newest stable 6.x; a v5 or v7 is refused |
| `xf=auto\|off` | `auto` | write the add-on's settings into each add-on board's `src/config.php` (managed block); `off` leaves config.php alone |
| `nginx=auto\|off` | `auto` | add the WebSocket include to each add-on vhost; `off` prints the line to add |
| `rotate=secret\|apikey` | | one-shot rotation (see *Rotation*) |
| `takeover=1` | | adopt a Centrifugo setup.sh did not install (its secrets are imported); without it such a host is refused |

The choices (never a secret) are recorded in `/etc/default/setup-tuning`
(`CENTRIFUGO`, `CENTRIFUGO_VERSION`, `_DOMAINS`, `_PREFIXES`, `_CONNS`, `_XF`,
`_NGINX`; `SETUP_CENTRIFUGO_*` wins for one run) and kept by the
profile reset, so `--optimize` re-applies them.  `secret=`, `key=` and
`port=` are unknown options: secrets are never taken on the command line,
and a mistyped one is masked in the run log.

**What it sets up.**

- **The binary.**  The upstream release (static Go), verified fail-closed
  (see [Supply chain](#supply-chain)), in
  `/usr/local/lib/setup-centrifugo/bin/centrifugo-<V>`; `centrifugo` and
  `prev` in that directory point at the active and the previous one, and
  `/usr/local/bin/centrifugo` links to
  `/usr/local/lib/setup-centrifugo/centrifugo`.  A new version is activated
  only after it accepts the live `config.json` (`checkconfig`)
  and answers `/health` after its restart; otherwise the previous binary
  comes back.
- **Loopback only.**  The client WebSocket listens on `127.0.0.1:8000`, the
  HTTP API and `/health` on the internal port `127.0.0.1:8001`.  No
  firewall rule is added.  After every start setup.sh checks the process's
  listeners and stops the unit if it is bound anywhere else (an
  `/etc/default/centrifugo` override included).
- **A hardened unit**, `centrifugo.service` (marker
  `# setup-centrifugo-unit 1.22`).  It runs as the `centrifugo` system user
  with no capabilities and `ProtectSystem=strict`, with no writable path
  (logs go to the journal).  `IPAddressDeny=any` with only localhost
  allowed gives it no egress (usage stats are off too).  `NoExecPaths=/`
  with only the binaries' directory executable, a `@system-service`
  syscall filter, `MemoryDenyWriteExecute`, `PrivateUsers` and
  `ProtectProc=invisible` complete it.  It has no `ExecReload`:
  setup.sh reloads with `systemctl kill --signal=HUP`, which systemd
  delivers itself.  `Restart=on-failure` also covers a Go panic, and a
  configuration error stops in `ExecStartPre` (`checkconfig`).
  `/etc/default/centrifugo` takes operator overrides in upstream's
  `CENTRIFUGO_*` environment names (setup.sh writes it once and never
  again).  `systemd-analyze security` score: 1.1 ("OK") on the test host.
- **`/etc/centrifugo/config.json`** (root:centrifugo 0640) is fully owned by
  setup.sh and rendered from `secrets.env` and the options.  Each prefix
  gets two namespaces with exactly the add-on's keys (USS Accelerator
  1.1.1+): `<prefix>` with presence for subscribers and no subscriber
  publish (only the board publishes, through the API), and
  `<prefix>_typing`, the only one browsers publish to (typing signals),
  without presence; both take `json_object` data only, with no
  join/leave.  Nothing lets a client publish or subscribe without a
  token.  `websocket.message_size_limit` (the largest message a browser
  may send) is 16384 when every board with the add-on runs 1.1.2 or
  later, which splits its command batches into frames of at most 8000
  characters; with an older add-on on any board it stays at Centrifugo's
  65536 until the next run after the upgrade.  It is checked with `checkconfig --strict` before
  it replaces the live file.
- **nginx.**  `include h5bp/location/xf_centrifugo.conf;` goes between
  `# BEGIN/END setup.sh centrifugo` markers into the serving 443 block of
  each add-on vhost (server-configs-nginx 1.7.8).  It is one exact
  location, `/connection/websocket`, GET only, with no access log, through
  `h5bp/proxy_ws_lean.conf` (8k tunnel buffers instead of 128k: an upgraded
  connection keeps one buffer per direction for its whole life).  A block
  that already has its own `/connection/websocket` location is left alone
  and named.  Every changed file is tested with `nginx -t` and put back on
  failure; there is one reload for all of them.
- **XenForo.**  In each add-on board's `src/config.php`, between
  `// BEGIN/END setup.sh centrifugo`, it writes
  `$config['ussAccelerator']['realtime'] = ['apiUrl' => 'http://127.0.0.1:8001/api', 'apiKey' => ..., 'secret' => ..., 'wsUrl' => '', 'audience' => ''];`.
  Every write passes `php -l` first and keeps the file's owner, mode and
  inode.  A realtime setting the operator wrote outside the markers is
  left alone, and the keys that differ are named (never their values).  A
  world-readable config.php is warned about, not changed.  OPcache picks
  the change up within 60 s; PHP is not reloaded.
- **`/root/centrifugo-credentials.txt`** (0600) holds the version, the
  origins and namespaces, the config.php line and the ACP field map.  Only
  its path is ever printed.
- **The check.**  A handshake through nginx on loopback, with the SNI of a
  name of the block that serves the forum (with `domain=LIST`, the first
  listed name; redirect aliases such as `www` are skipped): the real
  `Origin` must upgrade (101) and a foreign one must be refused (403).  A
  foreign Origin that upgrades fails the step.

A re-run with the same options changes nothing: the same secrets, the
same bytes in every file, no restart, no nginx reload.  A change costs the
cheapest action.  New token secrets or namespaces are a SIGHUP (open
sockets survive).  Anything else is one restart, and the sockets it drops
are counted first; a new binary, unit and configuration together still
cost only one restart.

**Secrets and the add-on's settings.**  `/etc/centrifugo/secrets.env`
(root:root 0600) is the source of truth: `HMAC_SECRET` (the token secret)
and `API_KEY`, each generated once with `openssl rand -hex 48`.  The file
is never sourced: any other line refuses the run.  The add-on reads the
config.php block; to use the ACP instead (`xf=off`), copy the values from
the credentials file:

| Add-on option | Value |
|---|---|
| `ussAccRealtimeApiUrl` | `http://127.0.0.1:8001/api` (the internal port; the add-on's default since 1.1.2) |
| `ussAccRealtimeApiKey` | `API_KEY` |
| `ussAccRealtimeSecret` | `HMAC_SECRET` |
| `ussAccRealtimeWsUrl` | empty (same origin: `wss://<forum host>/connection/websocket`) |
| `ussAccRealtimeChannelPrefix` | one of the `prefix=` namespaces |

Then enable it: ACP > Options > USS Accelerator > Realtime
(`ussAccRealtime`).  setup.sh does not flip that switch.

**Not enabled, and why.**

- SSE, the uni-directional transports, `/emulation`, `/api` and `/health`
  are never proxied: they fall through to XenForo's 404.
- The admin UI, Prometheus, Swagger, debug and history/recovery are off:
  the add-on uses none of them.
- `allow_*_for_client` is off: every channel needs the add-on's token.
- The token-route limiter `h5bp/location/xf_uss_token.conf` ships but is
  not included: its key is the `xf_session` cookie, which depends on each
  board's cookie prefix.
- `GOMEMLIMIT` is unset (a commented example is in
  `/etc/default/centrifugo`) until the load test measures it.

**Cloudflare and proxy hosts.**  The Cloudflare zone needs WebSockets on.
A proxy host in front of the origin needs the same `/connection/websocket`
pass-through (setup.sh does not edit proxy hosts; `--diagnostics` reminds
of it).  Test through every hop.

**Several boards on one host** share one Centrifugo, a namespace per board
and one token secret, so an admin of any board can sign tokens for the
others' channels.  setup.sh warns when it writes more than one config.php;
run one Centrifugo per board (not provided by setup.sh) when the boards do
not trust each other.

**Rotation.**  `rotate=secret` makes a new token secret; the old one stays
valid for 24 h 5 min (the add-on's longest token lifetime plus a margin) as
`hmac_previous_secret_key`.  It is a SIGHUP, so open sockets survive and
config.php is rewritten.  The expired previous key is dropped by a later
run.  `rotate=apikey` makes a new API key: one restart, and publishes fail
until PHP reads the new config.php (up to 60 s of OPcache revalidation).
Neither is repeated by the `--optimize` of the same run.

**Engine.**  Channels and presence live in the process (Centrifugo's
memory engine); there is no engine option.  An `engine=valkey` (the Redis
engine on setup.sh's Valkey) was built and measured in 1.22.48 and removed:
Centrifugo 6.10.4 dials every Redis address over TCP, so the Valkey socket
never worked, and over loopback TCP it was no faster
([RESULTS](tests/stress-site/RESULTS.md#centrifugo-memory-engine-vs-valkey-engine--xeon-e-2236-2026-12-02)).

**Sizing.**

- `LimitNOFILE` is the planner's value: one descriptor per expected
  socket plus a quarter, plus 4096, rounded up to a power of two, never
  below 65536.  `client.connection_limit` is that value minus 4096, an
  EMFILE guard only.
- The shared memory plan books 96 MB plus 72 KB per expected socket
  (128-2048 MB; 800 MB for 10,000 sockets) off the services' share; `conns=auto` is one socket per MB of RAM, 2000..10000 (about 380 MB on a 4 GB host).
  Measured on the Xeon E-2236 test host: Centrifugo idles at 84 MB and
  grows about 43 KB per member socket, and nginx about 29 KB per tunnelled
  socket with the 8k buffers.
- nginx holds two connections per member WebSocket (the browser's and the
  upstream one).  On a host with Centrifugo, `worker_connections` grows by
  2 x 1.25 x conns spread over the workers, and `worker_rlimit_nofile`
  follows (at most 524288).  That costs about 0.5 KB per slot per worker,
  only on such hosts.  A standalone `--centrifugo` does not retune nginx:
  it warns when `worker_connections` is too small, and the next
  `--optimize` resizes it.
- One node tops out at about 64k sockets: every socket is one nginx
  connection to `127.0.0.1:8000` from the ephemeral port range.
  `--diagnostics` counts `(99: Cannot assign requested address)` in the
  nginx error logs.

**Maintenance.**

- `--optimize` re-plans conns and nofile, re-derives the origins, applies
  the pinned binary, configuration and unit the cheapest way, re-wires
  nginx and config.php, and verifies `/health`.  It only acts on a host
  where setup.sh installed Centrifugo.
- The watchdog probes `http://127.0.0.1:8001/health` (no crash drop-in:
  the unit restarts itself).
- `--restart-all` restarts it after Valkey, while nginx is stopped.
- `--diagnostics` reports the build, the binds, nofile, RSS,
  `checkconfig`, the origins and namespaces (never the keys), the socket
  count, the sandbox score, the handshake and nginx's limits.
- With `version=latest`, the daily refresh timer installs a newer 6.x only
  with `AUTO_UPDATES=1`; otherwise the next `--optimize` does.

**`--purge centrifugo`** stops it and removes the unit, the binaries, the
`/usr/local/bin/centrifugo` link, the vhost includes and the config.php
blocks (without a secret the add-on turns realtime off by itself).  It
runs before nginx in `--purge all`, because the unwire needs nginx.
`/etc/centrifugo` (secrets included), `/etc/default/centrifugo`, the
credentials file, the `centrifugo` user and the download cache
`/var/cache/setup-centrifugo` stay, so a reinstall serves with the same
secrets.

## `--optimize`

| Option | Effect |
|---|---|
| `--optimize` | tune the OS and every installed service in place (Ubuntu 22.04, 24.04, 26.04) |
| `--optimize auto_updates=on\|off` | the same, after recording `AUTO_UPDATES` (see `auto_updates=` under `--basic`).  Without it every `--optimize` switches unattended-upgrades off (and the build refresh to CPU-change recovery only) unless `/etc/default/setup-tuning` holds `AUTO_UPDATES=1` (kept by the profile reset) |
| `--optimize ext=LIST` | the same, after changing the PHP extension set exactly like `--php ext=` (`NAME` adds, `-NAME` drops one added earlier, `none` clears the list, `minimal` (1.22.15) keeps only imagick of the extras so the build carries just what the detected applications need; persisted as `PHP_EXT_EXTRA`); the source build is rebuilt when the set changed.  Works on 22.04 and 24.04, where `--php` is refused.  An extension a detected application needs stays (1.22.13) |
| `--optimize anubis=on\|off` | the same, after recording `ANUBIS` (see [Anubis](#anubis-challenge-anubison)): `on` compiles and starts Anubis if needed and enables the gate, `off` removes the gate, the unit, the binary and the key |
| `--optimize --dry-run` | print the planned OS and service values and the build plan; runs as a normal user |

Tunes the OS and every installed service in place. It never installs a new
service, never starts or purges a managed service, and never touches swap.
The resolver (DNS) and the firewall (UFW) converge (1.22.53) only on a host
where `--basic` set them up: a drifted resolver drop-in is put back and a
missing `--basic` rule (the SSH limit, TCP 80/443) is added again; a host
adopted by `--optimize` alone keeps both as the operator left them.  Its first step (1.22.44) upgrades the OS packages
(see step 0 below); beyond that, the only packages it adds are the build
prerequisites (compilers and autotools, cmake, ninja, nasm, git, gpgv, perf
from `linux-tools` for the running kernel, the apt.llvm.org toolchain), and
the only ones it removes are what `apt-get autoremove --purge` removes and
certbot, once nothing uses it (see Cloudflare-proxied sites below).  A host still in a 1.21 state is refused (see
[Upgrading from 1.21.x](#upgrading-from-121x)).  The driver runs with
`set -e` live.  Each service tuner (nginx, PHP, MariaDB, Valkey,
Elasticsearch, hardening, cron) is called as one unit: a tuner that fails is
marked FAILED in the report, the run continues with the next service, and
the run exits non-zero; a tuner must therefore check its own writes, because
`set -e` does not stop it halfway.  Steps:

0. apt mirror failover (1.22.44): the Ubuntu entries of
   `/etc/apt/sources.list.d/ubuntu.sources` and `/etc/apt/sources.list`
   point at `/etc/apt/setup-mirrors-archive.list` and
   `setup-mirrors-security.list` (apt's `mirror+file:` method): the host's
   configured mirror first, then `archive.ubuntu.com` and
   `mirrors.edge.kernel.org`, tried per file in that order, so a mirror that
   is down or answers 503 is skipped.  Ubuntu's archive signatures verify
   every file whichever mirror served it; third-party sources are not
   touched; x86_64 only (ports.ubuntu.com has other mirrors).  A rewrite apt
   cannot parse is put back at once, and `--purge basic` restores the
   original sources.
0. OS packages (1.22.44, the same step every install runs in `--basic`),
   before any source build: `apt-get update`,
   `upgrade`, `dist-upgrade`, `autoremove --purge`, `autoclean`, `clean`,
   then `systemctl daemon-reload`.  Non-interactive; a local change to a
   package's config file is kept (`--force-confold`).  needrestart is
   suspended and nothing is restarted by the run: services still mapping an
   upgraded library are listed in the report, with a "Reboot needed" line
   when the kernel or core libraries changed (restart them with
   `--restart-all`, or reboot).  PHP-FPM's OPcache JIT buffer on huge pages
   is not counted as a replaced library (1.22.47:
   `/etc/needrestart/conf.d/setup-anon-hugepage.conf` ignores the
   `/anon_hugepage` mapping only).  A package's own maintainer script may still
   restart its service during the upgrade (`mariadb-server`,
   `elasticsearch`), as with any apt upgrade.  A failure is repaired once
   (`dpkg --configure -a`) and retried; if it still fails, the report says
   so, the tuning goes on and the run exits non-zero.
   `SETUP_OPTIMIZE_APT=0` skips the step for one run.
1. Source builds: a build whose release, recipe, CPU or extension set is
   stale is rebuilt while the running binary serves; after the tuning, each
   build that has not been BOLTed yet gets its BOLT pass from live traffic.
   Each step is printed as it starts, with what serves now and why it is
   rebuilt ("PHP 8.5: rebuilding (now: build 8.5.13 ...) because redis none
   -> 6.3.0"), and a long build or BOLT pass prints a line every 30 s with
   the elapsed time and its log (`SETUP_HEARTBEAT_SECS`; 1.22.41).
2. OS profile (governor, PAM limits, sysctls) and the security pass.
3. nginx: `/etc/nginx` is synced from `server-configs-nginx`, the WordPress
   and XenForo guest caches are enabled or repaired (shared `fastcgicache`
   zone, `$nocacheuri` and cookie-bypass maps), the hardware profile is
   applied, `nginx -t` runs, and the service is reloaded **once, and only
   when the tree digest changed**; a failed sync or test restores the
   previous tree. Legacy underscore-named `http.d` files are tuned in place.
   A WordPress vhost without `include h5bp/wordpress_cache.conf;` gets the
   include added before its `php_wp.conf` include (the guest cache is on by
   default); set `SETUP_WP_GUEST_CACHE=0` to keep such vhosts uncached, in
   which case they are reported instead and an include an earlier run added
   (the line marked `# added by setup.sh`) is removed again. Every application's guest cache
   reports its result in the same `X-Cache-Status` header (`HIT`, `MISS`,
   `BYPASS`, `EXPIRED`).
   **Cloudflare-proxied sites** (SSL mode "Full") move off certbot to the
   host's self-signed `/etc/nginx/ssl/default` pair:
   - A server block qualifies only when it sets its own certbot
     `ssl_certificate` and `ssl_certificate_key`, and every name it serves is
     an exact host name resolving solely to Cloudflare (ranges from
     `http.d/cloudflare.conf`). A wildcard, regex or `.suffix` name keeps the
     block where it is.
   - Only the two certificate paths change. certbot's options include,
     dhparam and trusted chain are removed, and a probe location
     (`/.setup-cf-tls-probe-<digits>`, 204 with the digits echoed) is added.
   - After the reload, each name must echo a fresh probe through Cloudflare.
     Only a new worker with the new certificate can answer it, so a cached
     answer, a challenge, a redirect or a 526 ("Full (strict)") is not
     proof. Without the proof the vhost is put back byte for byte, with a
     `# setup-cf-tls: keep` first line that later runs respect.
   - certbot is then purged when the loaded nginx configuration (`nginx -T`)
     and every hook, container mount, symlink and non-comment reference under
     `/etc`, `/opt`, `/srv`, `/usr/local`, `/root`, `/home`, the crontabs
     and the web-root app configs leave it unused (copies of this project, nginx
     config trees outside `/etc/nginx` and `*.log` files are not consumers). `/etc/letsencrypt` moves
     to `/var/backups/setup-letsencrypt-*` (0700).
   - A kept certbot whose renewals use the missing nginx plugin is reported
     as a warning.
   - `SETUP_CF_SELF_SIGNED=0` (persisted as `CF_SELF_SIGNED=0`) skips all
     of it.
   **Compiled-in error page** (1.22.45): after the build step, once the
   running binary carries the neutral page, a vhost's cosmetic `error_page`
   lines are commented out with `# setup-error-page-off: ` in front, so the
   page serves those codes (see "Neutral error page" above).  The same step
   runs at the end of `--nginx`.
4. PHP-FPM: every `/etc/php/<ver>/fpm` tree; a live TCP pool used through the
   `local_php` upstream is migrated to the Unix socket (graceful reload, or
   a short explicit restart when SIGUSR2 cannot open the listener).  The pool
   is always `pm = static`, one worker per logical CPU when a local database
   and flash storage share the host, 1.5 on a shared CPU or remote database,
   2.0 on spinning disks (see the hardware table); a pool sized by hand is
   normalised to that rule, and the report names the before/after and the
   resident memory it returns (a 64-thread board left on 512 static workers
   is set to 64).
5. MariaDB, Valkey and Elasticsearch from the shared 80%-of-RAM plan:
   live data is funded first (MariaDB data+index plus 5%, Valkey working set
   +20%, Elasticsearch heap store/4 plus the store +5% as page cache), explicit sizes are
   reserved verbatim, PHP is sized from the remainder, and targets that do not
   fit are trimmed Elasticsearch first, then Valkey, then MariaDB. A MariaDB
   pool or Valkey maxmemory well above data+5% / data+20% is shrunk online,
   so no service holds RAM its data does not use, and the redo log is 25% of
   the pool (256 MB..4 GB). The plan also books memory no setting names:
   the Elasticsearch direct (off-heap) ceiling -- heap/2 by JVM ergonomics,
   or an operator `-XX:MaxDirectMemorySize` from `jvm.options` or
   `jvm.options.d` (below the 4 GB class part of it may sit in the OS
   headroom above a 10% floor) -- the OPcache huge-page reservation, and
   (1.22.50) the Node.js services the operator runs (soketi, file shares, a
   pm2 daemon: every `node` process in a systemd service, measured RSS plus
   a quarter, 64 MB each at least).  None is written to any configuration;
   the summary line shows them as `ES-direct=`, `HugePages=` and
   `Node.js=`.  A MariaDB or Elasticsearch removed with `--purge` (which
   keeps the packages and data) is not planned or tuned, and its cron jobs
   are not put back, until it runs again or setup.sh installs it (1.22.50).  A kept MariaDB pool that no longer fits gives up its
   surplus over the data target first (never below 256 MB), so one run
   settles it.  A MariaDB restart pauses nginx and PHP
   first and resumes them after `SELECT 1`; when only dynamic variables
   changed (buffer pool, redo log, `tmp_table_size`/`max_heap_table_size`,
   `innodb_io_capacity`(_max), `table_open_cache`, `max_connections`,
   `thread_pool_size`, `innodb_flush_neighbors`) they are applied online with
   `SET GLOBAL`, each read back, and nothing restarts. A startup-only key or
   the managed base block still needs a restart.
   A `--domain ... sql=`
   import re-plans MariaDB **and** the Valkey/Elasticsearch shares it was
   taken from. Every failed service is rolled back from
   `/tmp/setup-optimize.*` through one shared restart/rollback helper (files
   created during the tune are moved out of the tree so a rejected drop-in
   cannot win again).
6. Audit of WordPress/XenForo configs (persistent `p:` database host, Valkey
   socket) with the exact snippets to apply; application files are never
   edited and **application schemas are never altered** (see "Manual
   follow-ups" below for changes worth making by hand). The managed cron
   block is rewritten and the per-service log ownership repaired.
7. Verification of every listener (`ss`, SQL, PING, HTTP) and recent
   error-level journal entries. The Markdown report goes to
   `/var/log/setup-optimize-<timestamp>.md` (`-latest.md` copy); it lists
   every build's version and the effective PHP extension set.

Below the 4 GB class, `--optimize` tunes nginx and leaves PHP and Valkey as
they are (reported).

Explicit values (`--mariadb size=`, `--valkey ram=`, `--elastic ram=`) are
recorded in `/var/lib/setup.sh/explicit-options.conf` for the installation run. They are
not a permanent override: `--optimize` always moves that file to `/tmp` and
recomputes pool sizes from the current hardware, so a fleet with the same
hardware converges on one profile.  The
one exception is the closing tuning pass of a run that installs services and
adds a `--domain` in the same command: that pass keeps the run's own explicit
values (a domain-only run resets like `--optimize`).  `SETUP_*` tuning
variables are not kept: since 1.22.57 an install ignores them too, as
`--optimize` does. An
under-floor `--mariadb size=`/`--valkey ram=` is still raised to 128m with a
warning so install and the first `--optimize` agree.

Install and `--optimize` write the same files from the same functions. The
one documented difference is timing: `--domain app=xf|wordpress` creates an
empty document root, so the application-aware PHP worker cap and the
per-root OPcache JIT sections can only apply once the application files
exist, on the first `--optimize` after the upload (or after a `sql=` import).

## Upgrading from 1.21.x

This release supports only hosts that already run 1.22.  The one-time
migration of a 1.21.x host (Angie, Sury PHP-FPM and the valkey-server or
redis-server package to the compiled nginx, PHP and Valkey) ships in
v1.22.35 and is documented in that tag's README.  Migrate such a host with
that release first, then update:

```bash
git checkout v1.22.35
sudo bash setup.sh --optimize          # the one-time migration, then tuning
git checkout main
```

Every mode except `--purge`, `--diagnostics`, `--help` and `--version`
(with or without `--dry-run`; the root-only migration state file is read
only by a root run, so a normal-user dry run cannot see an unfinished
migration) first checks for a 1.21 state and refuses,
changing nothing, when it finds one: an unfinished migration in
`/var/lib/setup.sh/migrate-1.22`, the migration's `/usr/sbin/policy-rc.d`,
a 1.21 build trigger (the `99setup-*-build` APT hooks, the 1.21 build
units, a `zz-setup-build.conf` drop-in, a `/usr/bin/php*.sury` diversion,
a `mode=clang` PHP build), a packaged Angie that still serves, or a
packaged PHP-FPM, valkey-server or redis-server unit that serves on a host
with no finished migration and real 1.21 evidence (a Sury package version,
the `packages.sury.org` apt source or the Sury keyring, or `/etc/angie`).
Without that evidence (a fresh 1.22 install, a host first adopted by
`--optimize` whose PHP does not come from Sury) such a package is left to `--php`/`--valkey`'s own checks,
with one "not tuned" warning on a setup-managed host.  A package the
finished migration left serving on purpose (below the 4 GB class, refused,
deferred) passes with a warning and is not tuned; a serving redis-server
keeps its memory reserved in the `--optimize` plan (its live `maxmemory`,
else the Valkey floor).  On a host setup.sh never managed, a serving
Angie refuses `--nginx` and `--domain` with "remove the package first";
`--php` and `--valkey` keep their own checks.  Packages a deferred 1.22
removal left installed but inert pass with one warning; do not purge
them, the purge deletes configuration and data the builds still use.  The migration
history (`/var/lib/setup.sh/migrate-1.22*`,
`/var/log/setup-migrate-1.22.log`) and the backups in
`/var/backups/setup-1.22` stay on the host.

## Profile pins and tuning overrides

`--optimize` always recomputes the whole profile from the current hardware.
It no longer has an opt-in reset flag: every recorded tuning override is
ignored and moved to `/tmp` (never deleted) before the tuners run, and tuning
environment variables are ignored with a warning. Two servers with the same
hardware therefore get the same profile.

What the reset does on every `--optimize`:

| Moved/ignored | Detail |
|---|---|
| `/etc/default/setup-tuning` | rewritten with only host facts/feature choices: `XF_JOB_CRON`, `NODE_MAJOR`, `NODE_ALLOW_MAJOR_UPGRADE`, `PHP_EXT_EXTRA`, `AUTO_UPDATES`, ... Old `TCP_CC`, `QDISC`, `STORAGE_CLASS`, compression/JIT/page-cache and rate-limit pins no longer survive |
| `/var/lib/setup.sh/explicit-options.conf` | moved to `/tmp`; recorded MariaDB/Valkey/ES sizes are dropped and the shared memory plan recomputes them |
| tuning environment | `SETUP_TCP_CC`, `SETUP_QDISC`, `SETUP_STORAGE_CLASS`, `SETUP_PHP_WORKERS_PER_CPU`, `SETUP_BROTLI_LEVEL`, `SETUP_NGINX_COMPRESSION`, `SETUP_MARIADB_IO_CAPACITY` are unset for the run and listed in the report/warning |

Feature choices are not performance overrides and still apply: `NODE_MAJOR`,
`PHP_EXT_EXTRA`, the WordPress/Chevereto cache and security toggles, and the
`CONFIG_*` source knobs.

What is still **preserved** (never moved or edited by the reset):

| Preserved | Where |
|---|---|
| extra PHP `.ini` files, extra FPM pools, nginx `custom.d/*.conf` | `/etc/php`, `/etc/nginx/custom.d` |
| third-party sysctl drop-ins/units | `/etc/sysctl.d`, `/etc/systemd/system` |
| application config (`wp-config.php`, XF `config.php`, `.env`) | `/var/www` |

Third-party sysctl files are left in place. To guarantee they cannot win
after the next reboot, `configure_sysctl` installs
`setup-sysctl-final.timer`: 90 s after boot, `setup-sysctl-final.service`
re-applies `/etc/sysctl.conf` and the selected qdisc/congestion control after
`multi-user.target`, i.e. after a hand-written `tcp-bbr.service`, `rc.local`
or a provider agent. `--purge basic` disables and removes both units.

Verify a host after the run:

```bash
# optimize report: "## Tuning drift" lists live-vs-profile mismatches and
# every non-managed file that still defines a managed key
sudo bash setup.sh --diagnostics
# then search the diagnostics log
grep -A40 'tuning override sources and live drift' /path/to/diagnostics.log
```

The audit is read-only. A file listed under “non-managed files that still
define a managed sysctl” is informational: the managed profile wins at boot;
move or edit the file only if you want its other keys to stop applying.

Fleet example:

```bash
for h in web1 web2 web3; do
  ssh root@"$h" 'bash /root/ubuntu-setup-script/setup.sh --optimize'
done
```

`tools/fleet-update.sh` packages the whole rollout for one host: non-interactive
APT (confold, lock timeout, `NEEDRESTART_MODE=l`), a snapd guard, a free-space
check, a timestamped backup of the previous checkout, a verified tarball
extraction, the dry run and the real run with separate logs (the real run as
the transient unit `setup-fleet-optimize`, so a dropped SSH session cannot
stop a build or a cutover), and a reboot notice. `REF=`, `SKIP_APT=1`,
`DRY_RUN_ONLY=1`, `FORCE_SNAPD_PURGE=1`, `REBOOT=1`, `MIN_FREE_MB=` (default
6144, never below 2048) and `DETACH=0` are the supported switches.

```bash
scp tools/fleet-update.sh root@web1:/root/
ssh root@web1 'bash /root/fleet-update.sh'
```

## `--upgrade-php=X.Y`

Switches the host to another PHP series in place.  Any series php.net has
released from 8.1 on is accepted, newer or older than the current one; the
newest X.Y.Z of that series is built, never an RC.

- PHP 8.0 and older are refused before anything changes.  8.0 has had no
  security fixes since November 2023 and does not build against OpenSSL 3.
- The 8.1 series has been end of life since 31 December 2025.  It does not
  compile against OpenSSL 4, so it builds with the newest OpenSSL 3.x.
- When a series' extension set does not compile yet, the build fails and
  nothing changes.  For example, the igbinary release did not compile on
  PHP 8.6 when 1.22.0 was released.

| Option | Effect |
|---|---|
| `--upgrade-php=X.Y` | target series (e.g. `8.6`) |
| `--dry-run` | prints the plan, the extension set and the application check without changing anything |

It is standalone and cannot be combined with install flags, `--optimize`,
`--purge`, `--diagnostics`, `--restart-all` or `--domain`.  It is refused
below the 4 GB class and on a host still in a 1.21 state.

| Step | What happens |
|---|---|
| 1. Application check | detects WordPress, XenForo and Chevereto roots below `/var/www` and in the nginx vhosts (including a WordPress object-cache drop-in and a XenForo `config.php` that select Redis) and checks that every hard requirement is in the extension set the target will be built with.  If a site would lose one, the run stops before anything changes; `SETUP_PHP_ALLOW_MISSING_EXT=1` accepts the loss explicitly |
| 2. Build | builds X.Y (FPM and CLI) with the current effective extension set while the current version keeps serving (several minutes, no downtime) |
| 3. Layout | `/etc/php/X.Y` from the current version's pools (listen lines kept), operator `conf.d` fragments and the managed settings, then the managed `php.ini`, `php-fpm.conf`, unit and tmpfiles; `php-fpm -t` must pass clean before anything stops |
| 4. Handover | the current unit stops and X.Y starts on the same socket(s) (about a second without PHP); the active marker, `/usr/local/bin/php` and `/usr/bin/php` are switched, the shared tuner runs and nginx reloads |
| 5. Verify | the unit, every pool listener, `php-fpm -t` without load warnings, OPcache in FPM and CLI, and an HTTP probe of every PHP vhost that answered before.  A hard failure rolls back to the previous version: `/etc/php` and, since 1.22.57, `/etc/nginx` (copied before nginx is touched, put back only if `nginx -t` accepts it; the switched tree is kept in the upgrade's state directory) |
| 6. Keep one rollback | X.Y is enabled; the previous version is disabled (not masked) and its build and `/etc/php` tree are kept: `--upgrade-php=OLD` switches back, rebuilding only when that build is stale.  Versions older than that are retired |

The report goes to `/var/log/setup-php-upgrade-<timestamp>.md`.  BOLT for
the new version is deferred to the next `--optimize`.  Only PHP (and the
services that depend on its socket) is touched: the OS profile, MariaDB,
Valkey and Elasticsearch are left to `--optimize`.

## Manual follow-ups (never automated)

setup.sh does not rewrite application files and **does not alter application
schemas**: no `ALTER TABLE`, no index creation, no data change on a forum or
CMS database. Schema work is an operator decision taken with the vendor's
upgrade path in mind. Two measured items are worth applying by hand:

- **XFMG gallery count (XenForo + XenForo Media Gallery).** The gallery
  index computes its pagination total with `SELECT COUNT(*) FROM
  xf_mg_media_item WHERE (album_state = 'visible' OR album_state IS NULL)
  AND category_id IN (...) AND media_state IN ('visible')`. Without a
  covering index that is a full table scan on every member view. Measured on
  a live board with about 74 000 media rows: 47.7 ms -> 23.4 ms, MariaDB CPU for
  the page 54.0 -> 30.7 ms, uncached gallery index 62 -> 90 req/s (+45 %),
  p50 130 -> 88 ms. Add it yourself during a maintenance window:

  ```sql
  ALTER TABLE xf_mg_media_item
    ADD INDEX mg_count_cover (media_state, album_state, category_id),
    ALGORITHM=INPLACE, LOCK=NONE;
  ```
- **XenForo media widgets and job runner.** Disabling the Members online /
  Trending / Featured widgets on the forum list and switching *Options >
  Performance > Job run trigger* to server-based (paired with the managed
  `xf:run-jobs` crontab entry) were worth +39 % authenticated throughput in
  the same audit. Both are ACP settings, so setup.sh only reports them.
- **A shop add-on that filters the thread list.** On a board with a
  DragonByte-style shop add-on, the index page ran
  `SELECT thread_id FROM xf_thread LEFT JOIN <shop>_thread_ban ...` (one full
  scan of the thread table, 338 ms) plus
  `SELECT xf_user.* WHERE is_banned = 0 AND user_state = 'valid'`
  (119 ms) - about **1.1 s of MariaDB CPU per member view**, the single
  largest member-facing cost measured.  Fix it in the add-on or its ACP
  widget, or add an index on the add-on's ban table by hand; the optimizer
  will never touch that schema.

## Hardware profile

Inputs: effective CPUs and RAM (cgroup-aware), the storage class behind the
data directory (NVMe / SSD / HDD) and the host class (`dedi`/`vps`).

| Area | Rule |
|---|---|
| PHP-FPM | `pm = static`, `pm.max_children` = logical CPUs x the host's blocking factor (1.0 for a local database on flash, 1.5 for a shared/virtual CPU or a remote database, 2.0 for spinning disks), bounded by the RAM plan; a pool sized by hand is normalised to the same count, so a fresh install and `--optimize` write the same value (a 64-thread board left on 512 static workers is set to 64). `SETUP_PHP_WORKERS_PER_CPU` is ignored on install and `--optimize` alike (1.22.57); the hardware count is used. `pm.max_requests = threads x 1024`, `request_terminate_timeout 300s`, slow log at 10 s, `rlimit_files 524288`, systemd `LimitNOFILE=524288`/`UMask=0027`/`KillSignal=SIGQUIT`. `opcache.max_accelerated_files` = PHP files under the vhost roots x 1.5 (16384..128256), written as the OPcache hash-table prime PHP rounds it up to (32531, 65407 or 130987), so the ini only changes when the file count crosses a step; 130987 when no root is found; `memory_limit`, OPcache, JIT buffer and realpath sizes from one RAM profile shared with the dry run |
| MariaDB | see the service section: pool = live data +5% (128 MB minimum, also for an empty database on a fresh install; shrunk online when larger), io_capacity by disk x host, thread pool, connections from the PHP pool, table caches from connections, Aria page cache `clamp(RAM/128, 16, 256) MB`; the memory plan books the non-pool memory (log buffer + Aria page cache + 32 MB key buffer, plus `thread_pool_size` active queries x (2.5 MB session buffers + `tmp_table_size`/2)) from the room PHP leaves, never by cutting PHP workers; when it does not fit, `tmp_table_size`/`max_heap_table_size` are capped (16 MB steps, 16 MB minimum) and the rest is named in the report and stays in the 20% OS margin |
| Elasticsearch | heap = store/4 (512 MB..25% RAM..31 GB); `node.processors` = effective CPUs; search threads cpus/2 (max 16), write threads cpus/4 (max 8); `xpack.ml.enabled: false` (no machine-learning controller on a search-only node; static, applied by the restart the changed block already causes) |
| Valkey | maxmemory = live +20% (128 MB minimum, shrunk online when more than 10% larger), floor `clamp(RAM/64, 128 MB, 1 GB)` only on a fresh install with nothing to measure; maxclients from the PHP pool; io-threads 1 (fixed; `io_threads=` was removed in 1.22.5) |
| nginx | `worker_processes` = **2/3 of CPUs** (`worker_cpu_affinity auto` commented out under a cgroup CPU quota, a cpuset smaller than the online CPUs or more than one NUMA node, with the reason in the comment), `worker_connections = clamp(cpus x 2048, 8192, 65535)` and `worker_rlimit_nofile = clamp(cpus x 8192, 65536, 524288)` (VPS: 1024 and 4096 per core), **no PHP upstream keepalive cache** (an idle FastCGI connection pins one PHP-FPM worker; see the live-origin.example audit in `git show b066be9:tests/stress-site/RESULTS.md`), `open_file_cache max = clamp(RAM_MB x 8, 10000, 200000)` bounded by `rlimit - connections`, FastCGI buffers and cache zones by RAM, cache disk budget by RAM/cache filesystem size (capped at half its free space)/installed services (50% RAM nginx-only, 30% nginx+PHP, 25% full stack; a populated FastCGI, proxy or CDN cache is never shrunk below its live size), `directio 16m` on NVMe/SSD (4m on HDD), Brotli 1 (fixed; `SETUP_BROTLI_LEVEL` is ignored since 1.22.57) and gzip 4 (3 on 1-2 CPUs) |
| Kernel / PHP | `vm.nr_hugepages = (OPcache MB + JIT MB + 1)/2 + 8` (8..512; 296 pages = 592 MB on 8 GB+) on hosts with 4 GB+ and PHP, and `opcache.huge_code_pages=1` when the pages exist (measured +3.5 % on the XenForo member/thread tiers); the reservation is booked in the memory plan |
| Kernel | `somaxconn`/SYN backlog `cpus x 4096` (VPS x 2048, max 65536), conntrack `RAM_MB x 16` (VPS x 8), `tcp_rmem`/`tcp_wmem` default 85 KB under 4 GB, 128 KB under 16 GB, 256 KB above, `netdev_budget 600/8000 us` on dedicated hosts with 8+ CPUs, `vm.dirty_background_bytes = clamp(RAM/100, 64 MB, 512 MB)` and `vm.dirty_bytes = 4x` (tighter on HDD), `vm.min_free_kbytes` 1% of RAM (16 MB floor under 4 GB, 256 MB cap), `vm.swappiness` 1 on NVMe/SSD (10 on HDD), `kernel.shmmax = min(1 GiB, RAM/4)`, `ip_local_reserved_ports` = 3306, 6379, 9000, 9200, 9300 and the sshd ports (the ephemeral range is 1024-65535), BBR + fq (`SETUP_TCP_CC`, `SETUP_QDISC`; `--optimize` reports a NIC whose live root qdisc is not fq yet, which changes at the next reboot, nothing live is replaced), `tcp_notsent_lowat` 16384, 1M-nofile PAM limits. The base profile's `ip_forward`/`forwarding = 0` lines are dropped on a host that already forwards (bridge, Docker/LXD, WireGuard/Tailscale interfaces) and its IPv6 `autoconf`/`accept_ra = 0` lines on a host whose address or default route comes from router advertisements |
| File descriptors | one plan (1.22.5) sizes every unit's `LimitNOFILE` together with the service's own limit: nginx `worker_connections x 2 + open_file_cache + 64` (at least `worker_rlimit_nofile`), PHP `rlimit_files 524288`, Valkey `maxclients + 32`, MariaDB `open_files_limit` as `mariadbd` computes it from `max_connections` and `table_open_cache` (524288 minimum), Elasticsearch 65535 (its bootstrap check).  Each unit gets its need rounded up to a power of two, never below the 1.22.4 value (nginx, PHP, Valkey 524288; MariaDB, Elasticsearch 1048576) and capped at the live `fs.nr_open` where that is above the floor, so today's sizes write exactly those values.  `fs.file-max` = RAM_MB x 1024 within 1M..10M, raised to the sum of the units present when that is larger (a small all-in-one host or two PHP series); `fs.nr_open` = the same, and at least twice the largest unit limit.  Neither is ever written below the system's own value: when that is already at least the target (stock Ubuntu, where systemd raises `nr_open` to about 1073741816 and `file-max` to LONG_MAX at boot) the key is not written at all; the `--optimize` Verify block lists each unit against its internal limit |
| Host | swap RAM/2 clamped 1..8 GiB (VPS 4); governor on dedicated hardware only (the previous governor is recorded for `--purge`); THP `madvise`; `fstrim.timer` on SSD/NVMe; I/O scheduler and readahead per device class for every whole disk by its rotational flag (NVMe `none`, flash `mq-deadline`/128k, rotational `mq-deadline`/1024k; md/dm arrays on flash get readahead 128k only, since the kernel sizes an array's readahead from its stripe and the filesystem reads through the array, not its members; HDD arrays and loop/zram are left alone; the rules are re-triggered only for non-empty whole disks, so BMC virtual floppies and CD-ROMs are not replayed through other packages' udev rules) |

### Environment variables

Feature choices are persisted in `/etc/default/setup-tuning` and still apply
to a later `--optimize`. Tuning variables are **not** overrides for
`--optimize`: it unsets them for the run and recomputes the profile from the
hardware (with a warning), see
[Profile pins and tuning overrides](#profile-pins-and-tuning-overrides).

The `SETUP_*` names below are environment inputs for the run that applies
them.  `SETUP_XF_JOB_CRON`, `SETUP_CF_SELF_SIGNED`,
`SETUP_PHP_OPCACHE_FILE_OVERRIDE`,
`SETUP_MARIADB_QUERY_CACHE`, `SETUP_AUTO_UPDATES`,
`--php ext=` (`PHP_EXT_EXTRA`) and the
XenForo gzip choice are written to
`/etc/default/setup-tuning` and therefore survive a later `--optimize`.  The
remaining ones are one-run inputs: they are not persisted, and a later
install/optimize re-applies the host's recorded state unless the same
variable is passed again.

Feature choices (honoured by `--optimize`):

| Variable | Values | Effect |
|---|---|---|
| `SETUP_XF_JOB_CRON` | `0\|1` | managed XenForo job-runner crontab entry |
| `SETUP_XF_MEMBER_GZIP` | `nginx\|xenforo` | who compresses XenForo pages for visitors with a session (default `nginx`) |
| `SETUP_CF_SELF_SIGNED` | `0\|1` | Cloudflare-proxied vhosts on the self-signed origin certificate and certbot retirement (`--optimize`); persisted as `CF_SELF_SIGNED` |
| `SETUP_SSL_REJECT_UNKNOWN_SNI` | `auto\|0\|1` | catch-all HTTPS server refuses handshakes with an unknown or missing SNI (`ssl_reject_handshake on`, hides the origin host name from IP scanners). `auto` (default) leaves it off while a loaded vhost trusts a reverse proxy outside the Cloudflare ranges (`set_real_ip_from`), since such a proxy may connect without the site name as SNI and every request would answer 502; `1` once every proxy in front sends it (`proxy_ssl_server_name on; proxy_ssl_name $host;`); read from `SSL_REJECT_UNKNOWN_SNI` in `/etc/default/setup-tuning` |
| `SETUP_NODE_MAJOR` | major number | Node.js major installed by `--others nodejs` |
| `SETUP_NODE_ALLOW_MAJOR_UPGRADE` | `1` | allows a one-off Node.js major switch |
| `SETUP_UFW_SSH_LIMIT` | `0\|1` | 1 (default) rate-limits the SSH port with `ufw limit` (6 new connections per 30 s per address); 0 writes a plain `ufw allow` rule for automation hosts (see troubleshooting) |
| `SETUP_PHP_OPCACHE_FILE_OVERRIDE` | `0\|1` | default `1` writes `opcache.enable_file_override = 1`, `0` leaves it out; persisted as `PHP_OPCACHE_FILE_OVERRIDE` |
| `SETUP_MARIADB_QUERY_CACHE` | `0\|off\|no\|false`, `1\|on\|yes\|true` (any case; empty = `1`; anything else is refused) | default `1` turns the MariaDB query cache on (1.22.36), `0` writes `query_cache_size = 0` / `query_cache_type = 0`; persisted as `MARIADB_QUERY_CACHE` |
| `SETUP_AUTO_UPDATES` | `0\|off\|no\|false`, `1\|on\|yes\|true` (any case; empty or anything else is refused) | default `0` (1.22.38) disables unattended-upgrades and limits `setup-build-refresh.timer` to CPU-change recovery; `1` enables both updaters; persisted as `AUTO_UPDATES`; `--basic`/`--optimize auto_updates=` wins over it |
| `SETUP_ANUBIS` | `0\|off\|no\|false`, `1\|on\|yes\|true` (any case; empty or anything else is refused) | default `0`; `1` enables the Anubis challenge (1.22.51); persisted as `ANUBIS`; `--nginx anubis=` and `--optimize anubis=` win over it |
| `SETUP_OPTIMIZE_APT` | `0` | skips the OS package step of this `--optimize` run (update, upgrade, dist-upgrade, autoremove --purge, autoclean, clean); not persisted (1.22.44) |
| `SETUP_WP_DB_SPLIT` | `0` | keeps a WordPress `DB_USER` with global privileges as it is |
| `SETUP_WP_ALLOW_FILE_MODS` | `1` | keeps WordPress plugin installs enabled |
| `SETUP_WP_GUEST_CACHE` | `0` | keeps the WordPress guest-cache include off |
| `SETUP_CHEV_GUEST_CACHE` | `1\|0` | forces the Chevereto guest cache on/off |
| `SETUP_PURGE_MALWARE` | `1` | deletes known webshells instead of quarantining them |
| `SETUP_DOMAIN_OPTIMIZE` | `0` | skips the tuning pass at the end of `--domain` |
| `SETUP_SERVICE_WATCHDOG` | `0\|1` | service watchdog (default on, installed by `--basic`/`--optimize` for the units present): a `zz-setup-watchdog.conf` drop-in gives `nginx.service`, every `phpX.Y-fpm.service`, `mariadb.service` and `elasticsearch.service` `Restart=on-abnormal` when the unit has no `Restart=` of its own (MariaDB's packaged `Restart=on-abort` is kept; crash, OOM kill; not the CPU gate's or `nginx -t`'s clean exit 1), and `setup-service-watchdog.timer` (every 30 s) restarts an enabled nginx/PHP-FPM/Valkey/MariaDB/Elasticsearch unit that has been `failed` (or never started this boot) for 60 s (`activating`, such as a slow Elasticsearch start, is never down).  The same pass restarts a unit that is `active` but hung: one cheap liveness probe per unit, in parallel, 10 s each (Valkey `PING` on its socket, `mariadb-admin --protocol=socket ping`, curl to Elasticsearch's `/` and nginx's `https://127.0.0.1/`, a FastCGI request for the pool's `ping.path = /setup-fpm-ping`, which `--optimize` adds and nginx cannot reach); any answer counts as alive (LOADING, BUSY, Too many connections, HTTP 401/503, the catch-all's empty reply), only a refused connection or no answer fails, and a failure is not counted while the unit's cgroup is busy (2% of a core or 1 MB/s disk I/O).  3 failed probes in a row (~90 s) restart nginx/PHP-FPM/Valkey, 5 (~150 s) MariaDB/Elasticsearch, never within 600 s of their start.  At most 3 restarts per unit per hour for both, logged as `journalctl -t setup-watchdog` (a probe failure and its recovery once each).  A unit stopped with `systemctl stop` stays down; nothing runs while setup.sh, a build or a CPU-change rebuild is in progress.  `0` (persisted as `SERVICE_WATCHDOG`) removes it for hosts with their own monitoring; `SETUP_SERVICE_WATCHDOG_HANG=0` (persisted as `SERVICE_WATCHDOG_HANG`) keeps the down restarts but turns the hang restarts off; `--purge` removes it with the last service |
| `CONFIG_REPO_URL`, `CONFIG_REPO_REF`, `CONFIG_SOURCE_DIR` | URL, git ref (default `main`), local directory | source of the nginx configuration tree |
| `MYSQLBACKUP_REPO_URL`, `MYSQLBACKUP_REPO_REF`, `MYSQLBACKUP_SOURCE_DIR` | URL, git ref (default `master`), local directory | source of the MariaDB backup utility |
| `SETUP_STATE_DIR` | directory | private state directory for tests and image builds |

Builds (one-run inputs):

| Variable | Values | Effect |
|---|---|---|
| `SETUP_PHP_ALLOW_MISSING_EXT` | `1` | accept that a detected application loses an extension the source build cannot provide (install, `--upgrade-php`) |
| `SETUP_BUILD_MIRROR` | `off` or a URL | turn the setup-build-sources mirror off, or point it at a fork |
| `SETUP_BUILD_JOBS` | number | parallel compile/link jobs (default min(CPUs, (MemAvailable - 1 GB) / 1.2 GB)) |
| `SETUP_BUILD_MAX_FILE_GB` | GB | largest single file a build may write (default 20; enforced with `ulimit -f`), so a runaway log or object file cannot fill the disk |
| `SETUP_NGINX_BUILD_BOLT`, `SETUP_PHP_BUILD_BOLT`, `SETUP_VALKEY_BUILD_BOLT` | `0` | skip that component's BOLT pass |
| `SETUP_PHP_BUILD_PGO` | `0` (default `1`) | skip PHP's PGO pass for this run (`SETUP_PHP_PGO=0` turns PGO off for good) |
| `SETUP_MEM_TOTAL_MB` | MB | stands in for the host's RAM in `--dry-run` and the unit tests only |

Tuning variables a fresh install and `--optimize` both ignore and report (1.22.57: an install used to apply them, so the next `--optimize` changed the host; the profile is hardware-derived on both paths):

| Variable | Effect when set |
|---|---|
| `SETUP_TCP_CC`, `SETUP_QDISC` | congestion control and qdisc (profile default BBR + fq) |
| `SETUP_STORAGE_CLASS` | `nvme\|ssd\|hdd` pin when the kernel cannot see the medium |
| `SETUP_PHP_WORKERS_PER_CPU` | PHP-FPM workers-per-CPU factor |
| `SETUP_BROTLI_LEVEL` | dynamic Brotli compression level |
| `SETUP_NGINX_COMPRESSION` | 0 turns the managed compression profile off |
| `SETUP_MARIADB_IO_CAPACITY` | `innodb_io_capacity`/`_max` |

## `--diagnostics`, `--restart-all`, `--purge`

| Command | What it does | Notes |
|---|---|---|
| `--diagnostics` | writes one mode-600 `diagnostics.log` beside `setup.sh`: hardware, network, sysctls, units, nginx/PHP/MariaDB/Valkey/Elasticsearch configuration and runtime statistics, a `builds` section (each `build.info`, versions, CPU match, build timers, the last build logs), slow and error logs, ownership, UFW, SSH, cron, package state.  Verification sections: the effective FPM OPcache/JIT per PHP series (that series' CLI run with the FPM `php.ini` and `conf.d`), Valkey `INFO` over each local unix socket, the CPU frequency driver/EPP/boost, NIC queues with their IRQ lines and irqbalance, each service's `LimitNOFILE` next to its own limit (nginx `worker_rlimit_nofile`, PHP `rlimit_files`, Valkey `maxclients`, MariaDB `open_files_limit`, Elasticsearch `max_file_descriptors` from loopback only), and every vhost certificate's `notAfter` | read-only; credentials are redacted.  The `--optimize` report ends with a short **Verify** block (nginx and its TLS library, PHP version and JIT, Valkey version/io-threads/maxmemory policy/RDB save/TCP port, the file-descriptor plan: each service's unit `LimitNOFILE` next to its internal limit and `fs.file-max` against their sum, an irqbalance note on dedicated hosts with 4+ CPUs) and a **Certificates** block that warns about a certificate ending within 21 days, or a self-signed one, on a vhost not proven behind Cloudflare |
| `--restart-all [--dry-run]` | repairs `/var/www` log ownership, stops nginx and every active PHP-FPM, restarts Valkey, setup.sh's Centrifugo (waits for `/health`), Elasticsearch (waits for HTTP) and MariaDB (waits for `SELECT 1`), then starts PHP-FPM and nginx | only units that were active are touched; uses the same pause/resume and readiness helpers as the `--optimize` tuners; `--dry-run` prints the plan |
| `--purge [TARGET...]` | stops and disables the selected services and removes their managed cron entries; for nginx, PHP and Valkey it also removes the source build, for Centrifugo the release binary, its vhost includes and config.php blocks | no package, database, certificate, configuration or log is deleted; it keeps going past a file it cannot restore and reports it; there is no domain purge |

Run logs (`setup_<timestamp>-<pid>.log`) and `diagnostics.log` created under
`sudo` are handed to the invoking user (`SUDO_UID`), mode 600.

`--purge` targets (service flags and bare names combine; no target means
everything):

| Target | Effect |
|---|---|
| `all` or no target | every target below |
| `basic` | restores the recorded hostname (only the `127.0.1.1` line of `/etc/hosts`), timezone, DNS, every sysctl key the profile wrote (the base template's keys included), limits, the CPU governor that was active before the install, the `unattended-upgrades` APT file and unit state (re-enabled when it was enabled before setup.sh), and the UFW state. SSH rules are never removed; `/swapfile` stays enabled |
| `nginx` | stops and disables nginx and removes its unit, the build root, the cached sources in `/var/cache/setup-nginx-build`, the `/usr/local/sbin/nginx` link, tmpfiles, build units and the build's `*_temp` directories under `/var/cache/nginx` (cache directories a vhost keeps there stay).  Directives the build had commented out are put back in `/etc/nginx` (`nginx-build.sh restore`), so they are active again in the kept tree.  `/etc/nginx`, the logs and `/var/backups/setup-1.22` stay |
| `php [ver=X]` | stops and disables PHP-FPM and removes its unit, build and links (with `--php ver=X`, one version only); the cached sources in `/var/cache/setup-php-build` go with the last PHP version; `/etc/php`, the logs and session data stay |
| `mariadb` | stops and disables MariaDB |
| `valkey` | stops and disables Valkey and removes its unit, build, links, build units and the cached sources in `/var/cache/setup-valkey-build`; `/etc/valkey` and `/var/lib/valkey` stay |
| `centrifugo` | stops and disables Centrifugo and removes its unit, binaries, `/usr/local/bin/centrifugo` link, the vhost includes and the config.php blocks (first in `--purge all`: the unwire needs nginx); `/etc/centrifugo` (secrets included), `/etc/default/centrifugo`, the credentials file, the user and `/var/cache/setup-centrifugo` stay |
| `elastic` | stops and disables Elasticsearch |
| `others` | disables the `smartmontools` and `sysstat` units |

The shared refresh timer, the CPU-change unit, the build lock, the LLVM
toolchain (and its apt.llvm.org source) go with the last remaining build.  A purged component's packages are dropped from the
apt pin, so the packaged version can be installed again by hand.

## Idempotency

APT steps are no-ops when current; managed blocks (crontab, `50-server.cnf`,
`elasticsearch.yml`, `valkey.conf`, the ini/pool files) are replaced, never
duplicated; a `--basic`-only re-run regenerates the cron entries of installed
services; repositories and embedded keys are verified and refreshed; a build
whose `check` reports it current is not rebuilt; domain creation preserves
existing vhosts and databases; a repeat `--optimize` with unchanged files and
current builds reloads and restarts nothing.

## Embedded payloads

`sysctl.conf` and the Elastic/NodeSource signing keys are embedded and
verified by the tests; MySQLTuner ships beside them as
`configs/tools/mysqltuner.pl.gz` (1.22.41; until then a base64 blob every run
parsed); the nginx.org signing-key fingerprints are pinned
in `tools/build-common.sh`.  There is no Angie key or Sury keyring any more.
The nginx configuration, the MariaDB backup utility (`mysqlbackup`, since
1.22.40), Cloudflare IP ranges and the build sources are downloaded.

## Testing

- `bash tests/test-tuning.sh` (no root): unit tests of the tuning helpers,
  memory plan, config repairs and rollback, the build tools (branding patch
  counts, extension-set detection, unit texts) and the 4 GB rule.
  `bash tests/test-dry-run-matrix.sh`: every flag, app type, purge mode and
  representative invalid input through `--dry-run`.  `tests/unit/t-*.sh`
  are the per-module tests (`t-centrifugo.sh`: verification, activation,
  secrets, config, wiring and purge of `--centrifugo` against fakes); the
  tuning suite runs them too. CI runs both plus
  `shellcheck` and `tools/check-public-ips.sh`.  1.22.0 on Ubuntu, final
  tree: 2,797 unit checks pass (0 fail, 1 skipped), 290 dry runs,
  ShellCheck clean.
- `tests/stress-site/`: `setup-stress-site.sh` deploys a synthetic site
  (`stress.invalid`) that exercises every tier; `run-stress.sh` drives it
  locally with `wrk`; `run-stress-remote.sh TARGET_IP DOMAIN` drives it (and
  real XenForo/WordPress vhosts, guest and member tiers) from a workstation
  with the static `oha` binary while `collect-metrics.sh` samples the server.
  `bench-one.sh` measures one tier with per-service CPU attribution,
  `jit-sweep.sh` A/Bs OPcache JIT profiles and `fpm-sweep.sh` (with
  `set-fpm.sh`) sweeps PHP-FPM worker counts; both restore the pool when they
  finish.  `deploy-three-apps.sh` installs WordPress, XenForo and Chevereto
  from local archives on `--domain` vhosts, `exercise-apps.sh` walks their
  guest, member, admin and CLI paths, `compat-php.sh` lints every PHP file
  and re-runs the walk with each application in its strict debug mode (the
  applications hide `E_DEPRECATED` themselves), `security-probe.sh` and
  `guest-cache-cookie-test.sh` are the security and cookie suites,
  `loopback-tiers.sh` measures the load tiers on the host with `wrk`, and
  `sweep-php.sh jit|fpm|stock` A/Bs JIT profiles, worker counts and the
  distribution defaults.  Login, registration and password-reset POSTs and the
  403/404 answers nginx itself produces are limited per address (loopback is
  exempt), so a remote load generator needs no exemption unless it requests
  missing or denied URLs. Results and
  findings: `tests/stress-site/RESULTS.md` (one section per audit cycle) and
  the current cycle report `tests/stress-site/AUDIT-20261208-1.22.52.md`.
- `tests/deploy-audit/`: `host-manifest.sh` and `state-snapshot.sh` capture a
  host or the managed configuration for diffing (install/`--optimize`
  parity), `restore-baseline.sh` returns a disposable test host to a
  pre-install manifest (`compare-manifest.sh` reports the delta).
- `tests/bench-php-matrix/`: the XenForo 2.3.13 PHP 8.1-8.6 series
  benchmark harness (`install-php-series.sh`, `deploy-xf.sh` with `PLAIN=1`,
  `install-addons.sh`, `seed-xf.sh`, `bench-xf-php-series.sh`) and the published tier
  reproduction `bench-thread-tiers.sh`; earlier reports and result tables
  are in git history.

## Production checklist

- Certificates: the self-signed pairs suit Cloudflare "Full" mode.  For
  direct TLS, use an external ACME client (the nginx build has no ACME
  module).  Behind Cloudflare the real-IP list (`http.d/cloudflare.conf`,
  refreshed daily by `scripts/cloudflare.sh`) is generated automatically, so
  the login limiter keys on the visitor.  No HTTP/3 (since 1.22.47): nginx
  is built without the HTTP/3 module, because Cloudflare reaches origins
  over TCP only and serves HTTP/3 to visitors itself.  Nothing listens on
  UDP 443, and `--basic` opens only 80/tcp and 443/tcp (it replaces the
  any-protocol `80`/`443` rules older releases added).  `--nginx` and
  `--optimize` remove HTTP/3 from deployed vhosts before the new build is
  activated: the `include h5bp/tls/http3.conf;` lines are deleted, and an
  operator's `listen ... quic`, `http3*`/`quic_*` and `add_header Alt-Svc`
  lines are commented out (`# setup.sh: HTTP/3 removed (1.22.47): `), only
  when the edited tree passes `nginx -t`; otherwise nothing changes and the
  report names the files.
- PHP: one pool and user per tenant with `open_basedir` in a dedicated pool
  (never via `fastcgi_param`); extend `disable_functions` where no app needs
  process execution.
- MariaDB: per-application users without `GRANT OPTION`; `flush_log_at_trx_commit=1`
  for critical data (a later-sorting drop-in, see the MariaDB section; the
  default 2 can lose about 1 s of commits on an OS crash); TLS, UFW source
  rules and per-client accounts for remote access; off-site encrypted
  backups and tested restores; binary logs for point-in-time recovery; read
  replicas at scale.
- Valkey: socket only (`port 0`) by default; RDB snapshots every 5 minutes
  keep sessions across clean restarts (a crash or power loss starts empty).  Size
  `--valkey ram=` to hold sessions plus cache (`allkeys-lru` may evict them
  under pressure; never `volatile-*`, which evicts the TTL-carrying session
  keys first).  Use a separate instance with AOF for queues and locks; ACLs
  per app.
- Elasticsearch: never expose 9200/9300 without X-Pack security and TLS;
  snapshots to an external repository; a dedicated node once traffic grows.
- Host: keys-only SSH, fail2ban or provider protection, central monitoring and
  log shipping, alerting on 5xx/p99/disk/memory; remove `stress.invalid` and
  test data from production.
- Builds: keep 6 GB free on `/var/cache` and 2 GB on `/`, and do not delete
  `/var/cache/setup-*-build`: the CPU-change rebuild uses those sources
  offline.
- Scale in this order: CDN and edge cache, FastCGI microcache, object cache,
  database tuning and replicas, search cluster, multiple web nodes behind a
  load balancer with shared sessions and storage.

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| An install stops because a source build failed (the message names the log) | the build log is under `/usr/local/lib/setup-*/logs/`.  Nothing was activated; fix the cause (disk, network, a pinned version in the `*-build.conf` file) and re-run the same command |
| A build refuses to start for lack of space | it needs 6 GB free on the build cache filesystem and 2 GB on `/`.  Free space and re-run |
| nginx, PHP-FPM or Valkey is down after a hardware change or a VM migration | the CPU changed and the service waits for its native rebuild, by design.  `journalctl -u setup-build-cpu -f` shows progress; each service starts when its own rebuild passes.  The `status` command of each build tool and the `builds` section of `--diagnostics` show whether the build matches the CPU |
| "too little traffic, BOLT skipped" | not an error: the server was idle during the 60 s sample.  The next `--optimize` under real traffic applies BOLT |
| A directive is commented out with `# setup-nginx-build-off: ` | its module is not built (for example `sub_filter`, `limit_conn`).  The report lists it; `nginx-build.sh restore` puts the lines back |
| `--php ext=NAME`: "cannot compile this extension" | the name is not in the buildable list (shown in the message).  Extensions that need a library outside the build recipe, such as xsl, are not offered (imagick is offered: it builds ImageMagick from source) |
| `--php`, `--valkey`, `--mariadb`, `--elastic` or a PHP `--domain` refused for RAM | the host is below the 4 GB class (`MemTotal` under 3500 MB): only nginx runs there |
| Any mode refused: "This host is still in a setup.sh 1.21 state" | the host was provisioned by 1.21.x and is not fully migrated (the reason in brackets names what was found: an unfinished migration, its `policy-rc.d`, a 1.21 build trigger, Angie serving, or a packaged PHP-FPM/valkey-server/redis-server serving next to 1.21 evidence such as Sury PHP or `/etc/angie`); run setup.sh v1.22.35 `--optimize` first (see [Upgrading from 1.21.x](#upgrading-from-121x)).  A distro package serving on a host never on 1.21 is not refused |
| A mode refused: "a packaged angie is serving" | a distribution Angie serves on a host setup.sh never managed; remove the package first |
| "PHP X.Y is already installed and --php only performs a first installation" | only one version can own the socket: use `--upgrade-php=X.Y`, which carries extensions and custom pools over; `--php ver=X` is a first installation and refuses to replace an existing version |
| A cron job that runs `php` fails right after a CPU change | the CLI is rebuilt with the FPM by the CPU-change chain; it works again when the chain finishes |
| "Installation of system tables failed" (MariaDB) | Ubuntu 26.04 AppArmor profile; the script adds the override, re-run after `--purge --mariadb` if a previous install was interrupted |
| `smartd could not be enabled` | no SMART-capable disk (VMs); a warning only |
| `429` on logins behind Cloudflare/a proxy | the login limiter keys on the direct client address: enable real-IP (`/etc/nginx/scripts/cloudflare.sh`, `cloudflare.conf`); tune `http.d/limit_req.conf` and `h5bp/limit_req/*.conf` |
| `429` on XenForo search or the contact form | since 1.22.5 `POST /search/search` and `POST /misc/contact` share the login limiter (20 a minute per address after a burst of 10); since 1.22.57 (nginx tree 1.7.15) searches sent as a GET (`/search/search?keywords=...`, `/search/member`, `/search/N/older`) have their own bucket at the same rate; result pages (`/search/N/`) and every other GET stay unlimited.  Behind Cloudflare the key is the visitor only when real-IP is on (see above) |
| `429` instead of `403`/`404` | the 403/404 limiter (nginx tree 1.7.9, `h5bp/errors/limit_req_errors.conf`): more than 10 denials or 10 missing files (separate buckets), then 20 a minute each, from one address (rates since nginx tree 1.7.13; a page referencing more than about 10 missing images or avatars hits it) (IPv6 per /64; loopback exempt).  Behind Cloudflare or a proxy every visitor shares the proxy's address unless real-IP is on (see above).  PHP's own 404 pages are never counted |
| `524` behind Cloudflare on a long admin job (XenForo rebuild, Chevereto import, WordPress update) | Cloudflare's proxy waits 100 s for the origin's response (every plan below Enterprise), while PHP may run up to `request_terminate_timeout` 300 s, so the job usually finished.  Run long jobs from the CLI or cron (XenForo's `php cmd.php` rebuild and import commands, WP-CLI) or through a DNS-only (grey-cloud) admin host name; the origin timeouts are not changed |
| PHP-FPM slow log full of queued requests | `request_slowlog_timeout` counts from accept; check `listen queue` in `/fpm-status.php`, add workers or cache the endpoint |
| "upstream prematurely closed connection" during a load test | worker recycling at `pm.max_requests` or an FPM reload; set `pm.max_requests = 0` for a benchmark |
| `--domain` says nginx or MariaDB is missing | it only creates the vhost/database; install the stack first or combine the flags |
| SSH suddenly answers "Connection refused" or drops for a minute after several rapid connections | `ufw limit` on the SSH port (6 new connections per 30 s from one address); retrying refreshes the window. Wait ~1-2 minutes, reuse one connection (`ssh -M -S … -o ControlPersist=1h`), or install with `SETUP_UFW_SSH_LIMIT=0` for an automation host. `ufw status numbered` shows the rule |

## Files and state

| Path | Purpose |
|---|---|
| `/run/setup.sh.lock`, `/tmp/setup-optimize.*` | run lock; `--optimize` rollback backups |
| `/var/lib/setup.sh/` | originals for `--purge basic`, UFW/swap state, package-origin markers, and `explicit-options.conf` (moved to `/tmp` by every `--optimize`) |
| `/var/lib/setup.sh/migrate-1.22`, `/var/log/setup-migrate-1.22.log` | history of a host migrated from 1.21 by v1.22.35 (kept; only the 1.21-state check reads the state file) |
| `/var/backups/setup-1.22/` | build, distro-nginx and (on a migrated host) migration backups (0700 root, never deleted by setup.sh) |
| `/etc/default/setup-tuning` | host facts/feature choices kept by `--optimize` (`NODE_MAJOR`, `PHP_EXT_EXTRA`, ...); tuning pins are cleared on each run |
| `/usr/local/lib/setup-nginx/` | nginx build: `sbin/nginx` (+ `nginx.lto`, `nginx.prev`), `build/build.info`, `staging/`, `html/` (unbranded default pages), `logs/`, `nginx-build.sh`, `nginx-build.conf` |
| `/usr/local/lib/setup-php/` | PHP builds: `X.Y/sbin/php-fpm`, `X.Y/bin/php`, `X.Y/build.info` (`pgo=` 0 due, 1 applied, off, `skipped:<noapp\|nonginx\|memory\|disk\|noanswer\|interrupted\|thin>`, `failed:<stage>`; `pgo_why`, `pgo_tries`, `pgo_funcs`, `pgo_apps`, `pgo_requests`, `pgo_profile`, `pgo_built`, `pgo_cli=plain`), `X.Y/pgo.profdata` (the merged PGO profile of the active PGO build, 0600, evidence only; removed when a plain build is activated), `X.Y/exts.want`, `logs/` (`pgo-X.Y-*.log`: the newest 5 PGO passes), `php-build.sh`, `php-pgo.sh` (the PGO training harness), `php-build.conf` |
| `/usr/local/lib/setup-centrifugo/` | Centrifugo: `bin/centrifugo-<V>`, `centrifugo` (the active-binary link), `prev`, `build.info`, `prev.info`, `restart-pending`, `logs/`, `centrifugo-build.sh`, `centrifugo-build.conf`; `/var/cache/setup-centrifugo` holds the downloads and their recorded hashes |
| `/etc/centrifugo/secrets.env`, `config.json`, `/etc/default/centrifugo`, `/root/centrifugo-credentials.txt`, `/etc/systemd/system/centrifugo.service` | Centrifugo's secrets (0600), configuration (0640 root:centrifugo), operator overrides, the ACP values (0600) and its unit |
| `/usr/local/lib/setup-valkey/` | Valkey build: `bin/`, `lto/`, `build.info`, `prev/`, `logs/`, `valkey-build.sh`, `valkey-build.conf` |
| `/var/cache/setup-nginx-build`, `setup-php-build`, `setup-valkey-build` | downloaded sources (the CPU-change rebuild uses them offline; keep them) |
| `/etc/systemd/system/nginx.service`, `phpX.Y-fpm.service`, `valkey-server.service` | the services' own units |
| `setup-build-refresh.timer`, `setup-build-cpu.service`, `setup-nginx-build.service`, `setup-php-build@X.Y.service`, `setup-valkey-build.service` | build units in `/etc/systemd/system` (the refresh timer installs newer releases only with `AUTO_UPDATES=1`); `/run/setup-build.lock` serialises them |
| `/etc/tmpfiles.d/setup-nginx.conf`, `setup-php.conf` | nginx temp/log directories; `/run/php` and the session directories |
| `/etc/apt/preferences.d/setup-source-builds` | keeps the packaged nginx and Valkey out of apt (written by `--nginx` and `--valkey`), and on a migrated 1.21 host the replaced packages, PHP included |
| `/etc/nginx/` | nginx tree (`conf.d/<domain>.conf`, `ssl/<domain>/`, `http.d/zz-setup-*.conf` managed maps/zones) |
| `/home/nginx_cache*`, `/home/xf_proxy_cache`, `/home/proxy_cache*` | nginx cache directories |
| `/etc/php/<ver>/fpm/conf.d/zz-setup-optimize.ini`, `custom_dan.ini`, `pool.d/www.conf`, `/etc/php/setup-active` | PHP tuning; the active version |
| `/etc/mysql/mariadb.conf.d/50-server.cnf`, `99-setup-optimize.cnf` | MariaDB base block and hardware profile |
| `/etc/valkey/valkey.conf`, `/run/valkey/valkey.sock` | Valkey |
| `/etc/elasticsearch/elasticsearch.yml`, `jvm.options.d/zz-setup-optimize.options` | Elasticsearch |
| `/etc/systemd/system/<unit>.service.d/limits.conf` | fd/memlock drop-ins for MariaDB and Elasticsearch (nginx, PHP-FPM and Valkey carry their limits in their own units) |
| `/etc/sysctl.d/90-setup-network.conf`, `/etc/security/limits.d/99-setup.conf`, `/etc/udev/rules.d/60-setup-io.rules`, `setup-io-tuning.service` | OS profile |
| `/var/www/logs/<service>/` | one log tree for every service (rotated by `/etc/logrotate.d/setup-logs`) |
| `/usr/local/bin/mysqlbkup.sh`, `/etc/mysqlbkup.cnf`, `/root/mysqltuner.pl` | cron helpers and bundled tools |
| `/var/log/setup-optimize-*.md`, `/var/log/setup-php-upgrade-*.md`, `diagnostics.log`, `setup_*.log` | reports and run logs |

Credentials are never stored in the repository; the MariaDB password is written
only to `/etc/mysqlbkup.cnf` on the target host. `--basic` changes hostname,
resolver, sysctls, limits, firewall and timezone: test on a disposable server
first. Release notes: `CHANGELOG.md`.
