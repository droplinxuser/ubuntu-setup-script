# Ubuntu Setup Script

One idempotent Bash script that installs a web/database stack on
**Ubuntu 26.04 LTS** and tunes existing 22.04/24.04/26.04 hosts
(`--optimize`): nginx, PHP-FPM, MariaDB, Valkey (or an existing Redis),
Elasticsearch, Node.js, helper tools and per-domain vhosts.

- **nginx, PHP and Valkey are built from source**, hardened and trimmed to
  what the host's applications use; MariaDB and Elasticsearch are apt
  packages. See [Source builds](#source-builds).
- **nginx config** comes at run time from the commit of
  [`droplinxuser/server-configs-nginx`](https://github.com/droplinxuser/server-configs-nginx)
  that each release pins, checked against the SHA-256 of its files
  (`CONFIG_SOURCE_DIR=/path` uses a local checkout). PHP-FPM templates are in
  `configs/php/`, so run installs from a repository checkout.
- **File safety:** temp files go under `/tmp`; data, configuration and logs
  are never deleted. `--purge` stops/disables services, removes only the
  source builds, their cached sources and setup.sh's units, and restores
  recorded settings (no package, data or log removed). Each run writes
  `setup_<timestamp>-<pid>.log` in the starting directory.
- **Parity:** install and `--optimize` share one tuning helper, so install
  followed by `--optimize` gives identical configuration.

Measured results are in `tests/stress-site/RESULTS.md`, history in `CHANGELOG.md`.

| Path | Contents |
|---|---|
| `setup.sh` | Driver: arguments, validation, dispatch; sources `lib/*.sh` |
| `lib/` | Modules: `common`, `cli`, `validate` (incl. 4 GB rule), `util`, `os`, `overrides` (tuning reset, drift audit), `web`, `services`, `nginx-build`, `php-build`, `valkey-build`, `centrifugo-build`, `centrifugo`, `php-upgrade`, `purge`, `runner`, `optimize`, `security`, `service-optimizers`, `diagnostics`, `restart`, `payloads` |
| `tools/{nginx,php,valkey,centrifugo}-build.sh`, `tools/build-common.sh` | Build tools, installed under `/usr/local/lib/setup-*` (`centrifugo-build.sh` only fetches and verifies a binary); `build-common.sh`: downloads, verification, CPU fingerprint, build lock, CPU-change chain |
| `nginx-build.conf`, `php-build.conf`, `valkey-build.conf` | Component versions (`latest` or a pin); `RELEASE_WAIT_DAYS` in `php-build.conf`: how long a new mimalloc, phpredis or igbinary must have been out (14 days) |
| `centrifugo-build.conf` | Centrifugo release (exact v6 version or `latest`) and the major setup.sh renders config for |
| `configs/system/`, `configs/mariadb/`, `configs/php/` | DNS/sysctl/limits, MariaDB, PHP-FPM templates |
| `tests/test-tuning.sh`, `tests/test-dry-run-matrix.sh`, `tests/unit/t-*.sh` | Unit tests, CLI/dry-run matrix, per-module tests (all in CI) |
| `tests/stress-site/` | Synthetic test site, load harness, results |
| `tools/sql-import.pl` | Loads a `--domain sql=` dump over several MariaDB connections |
| `tools/diff_configs.sh` | Compare both repos' canonical configs with live `/etc` |
| `tools/fleet-update.sh` | Safe logged update: snapd guard, free-space check, fresh checkout, `--optimize` dry run then apply (transient unit), reboot notice |
| `tools/pin-trees.sh` | Writes the commit and SHA-256 of the nginx tree and of mysqlbackup into `setup.sh` (after their push) |
| `tools/ffmpeg-update.sh` | Installs one pinned FFmpeg release, checked by SHA-256 |
| `tools/check-public-ips.sh` | CI: fails on a public IPv4 in a tracked file unless in `tools/public-ip-allowlist.txt` |
| `SECURITY-PERFORMANCE.md` | What is hardened, what is left to the operator, large-site checklist |

## Requirements

- **OS:** Ubuntu 26.04+ for installs; `--optimize`, `--upgrade-php`,
  `--diagnostics`, `--restart-all`, `--purge` also accept 22.04 and 24.04.
  Bash 4.4+, root.
- **CPU:** x86-64 (Intel/AMD) or arm64. BOLT needs hardware branch records on
  bare metal (Intel LBR, AMD LbrExtV2 on Zen 4+). Without them (most VMs,
  Zen 3 and older) builds keep their ThinLTO binaries, the report quotes
  perf's reason, `build.info` records `bolt=nolbr`, and BOLT waits for the
  next build. PHP PGO needs no CPU feature: it installs `libclang-rt-N-dev`
  from apt.llvm.org (matching the recorded LLVM) and needs 1.5 GB available
  memory while running.
- **RAM:** 4 GB class for anything but nginx; below 3500 MB `MemTotal` only
  nginx (see [Small hosts](#small-hosts-the-4-gb-rule)).
- **Disk:** a build refuses to start with under 6 GB free on `/var/cache` or
  under 2 GB free on `/`. Elasticsearch needs ~1.5 GB plus heap; MariaDB its
  buffer pool; PHP one static worker per `pm.max_children` slot.
- **Network:** Ubuntu archive, apt.llvm.org, nginx.org, php.net, GitHub
  (releases, server-configs-nginx, mysqlbackup, the
  [setup-build-sources](https://github.com/droplinxuser/setup-build-sources)
  mirror), library project sites, and the Elastic/NodeSource repos when
  selected.

## Quick start

`--basic` is required for every install (all values optional). Only services
named on the command line are touched. Replace `pass=temp` with a real
password (also written to `/etc/mysqlbkup.cnf`, mode 600).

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

## Command reference

| Command | Purpose | Details |
|---|---|---|
| `--basic [host=] [time=]` | OS baseline; required for every install | [`--basic`](#--basic) |
| `--nginx [anubis=on\|off]` | nginx from source + config tree; optional Anubis challenge for uncached PHP pages | [nginx](#nginx---nginx), [Anubis](#anubis-challenge-anubison) |
| `--php [ver=] [ext=]` | PHP-FPM and CLI from source | [PHP](#php---php) |
| `--mariadb user= pass= [size=] [bind=]` | MariaDB | [MariaDB](#mariadb---mariadb) |
| `--valkey [ram=] [policy=]` | Valkey from source | [Valkey](#valkey---valkey) |
| `--elastic [host=] [ram=]` | Elasticsearch | [Elasticsearch](#elasticsearch---elastic) |
| `--centrifugo [opts]` | Realtime server for USS Accelerator | [Centrifugo](#centrifugo) |
| `--others ITEM... \| all` | helper packages | [Other packages](#other-packages---others) |
| `--domain DOMAIN [app=] [db=] [user=] [pass=] [sql=]` | vhost, certificate, optional database | [Domains](#domains---domain) |
| `--optimize [ext=] [anubis=]` | tune OS and installed services in place, upgrade apt packages, rebuild stale builds (the only way a server is updated). Recorded tuning overrides are always ignored; a host still in a 1.21 state is refused | [`--optimize`](#--optimize), [Upgrading from 1.21.x](#upgrading-from-121x) |
| `--upgrade-php=X.Y` | switch PHP series in place | [`--upgrade-php`](#--upgrade-phpxy) |
| `--diagnostics` | write redacted `diagnostics.log`; read-only | [Maintenance](#--diagnostics---restart-all---purge) |
| `--restart-all` | ordered restart of active services | [Maintenance](#--diagnostics---restart-all---purge) |
| `--purge [TARGET...]` | stop/disable services, remove source builds, restore settings | [Maintenance](#--diagnostics---restart-all---purge) |
| `--dry-run` (alias `--check`) | validate and print the plan as a normal user; changes nothing | any command |
| `--help`, `--version` | usage; version | |

There are no package modes; add PHP extensions with `--php ext=`. nginx uses
dynamic gzip and Brotli only (no `gzip_static`/`brotli_static` module); such a
line in an operator vhost is commented out with the
`# setup-nginx-build-off: ` marker and reported instead of failing `nginx -t`.

## `--basic`

| Option | Default | Effect |
|---|---|---|
| `host=FQDN` | `<threads>c-<RAM_GB>g-<storage>` (e.g. `8c-32g-1T`) | hostname via `hostnamectl`; repeat runs without `host=` keep it. With cloud-init, `/etc/cloud/cloud.cfg.d/99-setup-hostname.cfg` keeps it across a provider's `manage_etc_hosts` rewrite (`--purge basic` removes it) |
| `time=REGION/CITY` | `Asia/Manila` | timezone, a full zone name (a region alone is refused); repeat runs without `time=` keep it |
| (automatic) CPU mitigations | always off | see below |
| (automatic) server type | detected each run (`systemd-detect-virt`, DMI, cgroups) | dedicated host: `performance` governor, deeper backlogs, one PHP worker per logical CPU; install and `--optimize` agree |
| (automatic) swap | half of RAM, 1-8 GiB (4 GiB on a VPS) | `/swapfile` added only when swap is below target |

**CPU mitigations.** Every `--basic` and `--optimize` puts `mitigations=off`
in `/etc/default/grub.d/zz-setup-mitigations.cfg` (sourced after provider
drop-ins such as Hetzner's `hetzner.cfg`, keeping their options), runs
`update-grub`, checks the boot menu carries it and names any overriding
drop-in. Effective at next reboot (`--optimize` reports a kernel still
without it). Skipped in containers and without GRUB (reported).
`--purge basic` restores the default. **Trade-off:** no kernel protection
between local processes (Spectre/Meltdown/MDS class); for single-tenant hosts
with SSH-key-only admin. `preempt=none` does not exist on the 7.0 kernel (it
runs `lazy`).

**Updates are manual (1.22.73).** Every server is updated only by
`setup.sh --optimize`: it upgrades the apt packages and rebuilds each
compiled component with a newer release (nginx, PHP, Valkey, Centrifugo,
Anubis), and adds PGO/BOLT passes that are due. Nothing patches a host by
itself and there is no option for it.

- Every `--basic`, `--optimize` and `--domain` run switches unattended-upgrades
  off: `/etc/apt/apt.conf.d/20auto-upgrades` gets
  `APT::Periodic::Update-Package-Lists "0"` and
  `APT::Periodic::Unattended-Upgrade "0"` (`AutocleanInterval "7"` stays);
  `unattended-upgrades.service` is disabled and stopped (package kept, never
  installed by setup.sh). Ubuntu's `apt-daily` timers are left alone (idle
  with both values 0).
- **Trade-off:** nothing patches the host by itself (apt packages or build
  libraries). Run `--optimize` regularly on every server.
- `setup-build-cpu.service` (rebuild after a CPU change, at boot) is not an
  update and stays. `--purge basic` restores the original file and unit state.

What `--basic` does:

| Step | Detail |
|---|---|
| DNS | drop-in with `8.8.8.8`, `1.1.1.1`, `Domains=~.` (default route, not just fallback) |
| Packages | mirror failover (configured mirror, then `archive.ubuntu.com`, `mirrors.edge.kernel.org`; see `--optimize` step 0), then the `--optimize` package step: `apt-get update`, `upgrade`, `dist-upgrade`, `autoremove --purge`, `autoclean`, `clean`, `systemctl daemon-reload`, needrestart restarts. A failed `apt-get update` stops the install. Installs basic tools, `cron`, `logrotate` (never `unattended-upgrades`) |
| OS profile | sysctl, PAM limits, governor, THP `madvise`, udev I/O rules (see [Hardware profile](#hardware-profile)) |
| Root crontab | `/var/www` ownership repair (skips logs and `wp-config.php`); Cloudflare IP refresh; MariaDB backup at 03:03 (low CPU and disk priority: `nice -n 10`, `ionice -c2 -n7`); monthly online `mariadb-check -a` (log: `/var/www/logs/mariadb/check.log`); `wp-cron.php` every 5 min. The crontab as it was before the last change is kept in `/var/lib/setup.sh/crontab.previous` |
| Firewall (UFW) | deny in, allow out, `ufw limit` on every effective SSH port, 80/443 open |
| State | originals saved under `/var/lib/setup.sh` for `--purge basic` |

### Security pass (every `--basic` and `--optimize`)

| Area | Action |
|---|---|
| WordPress | `wp-config.php` `root:www-data 640`; `DISALLOW_FILE_EDIT`, `DISALLOW_FILE_MODS` (`SETUP_WP_ALLOW_FILE_MODS=1` keeps plugin installs), `DISABLE_WP_CRON` (+ managed cron), `WP_DEBUG_DISPLAY=false`, `FORCE_SSL_ADMIN`; placeholder salts replaced; a `DB_USER` with global privileges moved to `wp_<db>` scoped to its database, only when the login in the file already opens `<prefix>options` there and never for a system schema (`SETUP_WP_DB_SPLIT=0` disables) |
| Malware | known webshells quarantined in `/var/lib/setup-quarantine/` (`SETUP_PURGE_MALWARE=1` deletes); suspicious admins, risky plugins, world-writable files, oversized archives reported |
| APT | each third-party repo pinned to its own `signed-by` keyring |
| Updates | unattended-upgrades switched off (see [`--basic`](#--basic)); report line "OS updates: manual (...)" |
| Audit | reports SSH password auth, public 80/443, non-loopback Elasticsearch |

- `--nginx` and `--valkey` (not the security pass) write the apt pin
  `/etc/apt/preferences.d/setup-source-builds` (priority -1) for the nginx
  packages and `valkey-server`/`valkey-tools`, so apt cannot put a package
  binary under the source builds' units. `--php` adds no pin.
- Left to the operator: SSH hardening, brute-force protection, origin-only
  firewalling.
- `server-configs-nginx` provides dotfile/`wp-config.php`/`xmlrpc.php`
  denies, no PHP in upload directories and security headers. Each app has one
  deny location (`h5bp/location/security_<app>.conf`, one regex) before an
  exact `location = /index.php`; `--optimize` moves older vhosts onto it when
  their PHP include is at server level, and reports the others.
- nginx access logging is off by default; only `error_log` is written.

## Source builds

nginx, PHP (FPM and CLI) and Valkey are always compiled from upstream
releases; no package mode, no package fallback. Every build:

* uses upstream releases (never Ubuntu's archive), clang from apt.llvm.org,
  `-O3 -march=native`, Ubuntu hardening (stack protector, stack-clash probes,
  `_FORTIFY_SOURCE=3`, CET, full RELRO), LTO and LLVM BOLT; php-fpm also gets
  PGO from a crawl of the host's sites;
* links only glibc (nginx also libstdc++ for AWS-LC); other libraries are
  static, with a small static `sd_notify()` (no libsystemd);
* contains only what the apps use (nginx: modules server-configs-nginx uses;
  PHP: the [per-application extension set](#extension-sets-per-application);
  Valkey: no TLS);
* runs from its own root under `/usr/local/lib/setup-*` via its own unit in
  `/etc/systemd/system` (never a dpkg-owned binary); PATH links in
  `/usr/local/bin` and `/usr/local/sbin`.

| Component | Built | Root | Unit |
|---|---|---|---|
| nginx | nginx.org mainline (highest version), AWS-LC, PCRE2 (JIT), zlib-ng, Brotli | `/usr/local/lib/setup-nginx` | `nginx.service` |
| PHP X.Y | php.net release (8.1 and later), FPM + CLI from one tree, static extensions | `/usr/local/lib/setup-php/X.Y` | `phpX.Y-fpm.service` |
| Valkey | newest GitHub release, bundled jemalloc and Lua, no TLS | `/usr/local/lib/setup-valkey` | `valkey-server.service` (alias `valkey.service`) |

Not built: **MariaDB** and **Elasticsearch** (apt packages; Elasticsearch 9
cannot be trimmed without a separate data directory and reindex), and
**Centrifugo**, which uses the upstream static Go binary in
`/usr/local/lib/setup-centrifugo` with `centrifugo.service`; only
`--optimize` (or `--centrifugo`) updates it.

### Supply chain

| Download | Verification |
|---|---|
| nginx | `.asc` PGP signature against nginx.org key fingerprints pinned in `tools/build-common.sh`, in a throwaway GnuPG home. Fails closed: no first-use trust; mirrored copies need the `.asc` too |
| PHP | php.net SHA-256; GitHub `php-X.Y.Z` tag snapshot as second source. Never RC/alpha/beta |
| Valkey | SHA-256 from valkey-io/valkey-hashes; mismatch stops the build; pinned on first use (reported) only if that repo is unreachable. `latest` builds the newest release the repo lists |
| Centrifugo | tarball must match `checksums.txt` AND GitHub's API SHA-256 for the asset; `checksums.txt` must match GitHub's digest (catches a swapped CDN/mirror file, not a compromised release). With cosign v3+ already installed (never installed by setup.sh) the `checksums.txt` Sigstore bundle must verify against the tag's release workflow. API unreachable: only a tarball this host verified before. Only the `centrifugo` member is extracted, as a regular file reporting the expected version |
| LLVM | apt.llvm.org, key checked by fingerprint, pinned at priority 100 (never replaces an Ubuntu package); GitHub release tarball in `/opt/setup-llvm` as second source |
| Libraries | published hashes where available (GitHub release digests, GNOME `.sha256sum`, OpenSSL `.sha256`, SQLite SHA3-256); otherwise the hash the download mirror recorded for the same file (`setup-build-sources`, 1.22.76); only a file neither knows is pinned on first download (reported). A published hash that cannot be read (GitHub API down or rate-limited) is never replaced by first-use trust: the build stops and the running build stays |

Every download has a second source, used when the first times out, stalls
(under 1 KB/s for 30 s) or fails. The last source is the project mirror
[setup-build-sources](https://github.com/droplinxuser/setup-build-sources);
its files must match the upstream hash, this host's first-download pin or
the mirror's `SHA256SUMS`, or are refused (`SETUP_BUILD_MIRROR=off` disables
it). Sources are listed at the top of each version file.

### When builds run

| Event | What happens |
|---|---|
| Install (`--nginx`, `--php`, `--valkey`) | build, verify, activate (nginx, PHP, Valkey). A failure stops the install with the build log path; nothing is half-installed or serving until a re-run succeeds |
| `--optimize` | rebuilds a component with a stale release, recipe, CPU or extension set; PHP then gets its PGO pass when due (~10-15 min: instrumented build, 3-minute guest crawl, profile-use build); then BOLT from live traffic. The old binary serves until the new one passes checks. On an idle server BOLT reports "too little traffic, BOLT skipped" (or "build lock held"); the next `--optimize` retries. PGO/BOLT passes missing after a CPU-change rebuild or `--upgrade-php` are added by the next `--optimize` too |
| Between runs | nothing: no timer installs a newer release (1.22.73). Library fixes reach a server with its next `--optimize` |
| CPU change | see below |
| Version file edited | `sudo ./setup.sh --optimize` rebuilds what changed; `<tool> check` previews it |

**Binary swaps.** nginx: in-place upgrade (USR2, WINCH, QUIT; no dropped
connections); if the new master is not up in 10 s or does not answer on
127.0.0.1, `sbin/nginx.prev` is restored and the old master keeps serving
(restart only if no master is left). PHP-FPM: restart (~1 s). Valkey: one
restart; the RDB snapshot is saved and reloaded, so the cache survives.

**CPU change.**

- `build.info` records a CPU fingerprint: vendor, family, model, stepping,
  model name and the ISA flags `-march=native` can use (not security,
  microcode, RDRAND or RDSEED flags, which the kernel may hide).
- On a non-matching CPU the unit's `ExecStartPre` starts
  `setup-build-cpu.service` and fails: **the service stays down until the
  native rebuild finishes** (no generic fallback binary).
- The chain rebuilds nginx, the active PHP, then Valkey from `build.info`
  versions and cached sources in `/var/cache/setup-*-build` (no network, no
  BOLT, no PGO; the next `--optimize` adds them). Each service
  starts once its own rebuild passes; a failed stage does not stop the rest.
- Until the PHP CLI is rebuilt, cron jobs running `php` can fail with SIGILL
  (hosts are not expected to change CPUs).
- Watch: `journalctl -u setup-build-cpu -f`. After two failures in one boot
  the chain gives up and the service stays down; the next `--optimize`
  rebuilds and starts it.

**Resources.** One lock, `/run/setup-build.lock`, serialises builds,
activations and CPU chains. Jobs = min(CPUs, (MemAvailable - 1 GB) / 1.2 GB),
at least 1 (`SETUP_BUILD_JOBS` overrides). Build units run at nice 10, idle
I/O, `OOMScoreAdjust=900` (the OOM killer takes the build, not MariaDB).
Logs: `/usr/local/lib/setup-*/logs/` (newest 5 per component, kept on
failure).

**Manual control** (root):

| Tool | Commands |
|---|---|
| `/usr/local/lib/setup-nginx/nginx-build.sh` | `status`, `versions`, `check`, `build`, `activate`, `rebuild`, `bolt [seconds]`, `fit` / `restore` (directives of left-out modules), `remove` |
| `/usr/local/lib/setup-php/php-build.sh` | `status [X.Y]`, `versions X.Y`, `check X.Y`, `build X.Y`, `activate X.Y`, `rebuild X.Y`, `pgo X.Y` (`PHP_BUILD_PGO_FORCE=1` past the retry cap), `pgo-targets X.Y` (training sites), `bolt X.Y [seconds]`, `series` (newest X.Y), `release X.Y` |
| `/usr/local/lib/setup-valkey/valkey-build.sh` | `status`, `versions`, `check`, `build`, `activate`, `rebuild`, `bolt`, `restart` (one restart; falls back to the LTO build, then the previous build) |

`check` exits 0 when current, 10 when a rebuild is due.
`sudo systemctl start setup-nginx-build` (or `setup-php-build@X.Y`,
`setup-valkey-build`) rebuilds in the background.

## Small hosts (the 4 GB rule)

Source builds plus services do not fit beside MariaDB on 1-2 GB, and a CPU
change keeps a service down until its rebuild finishes, so an out-of-memory
build would leave the site down. The 4 GB class starts at `MemTotal`
3500 MB (a 4 GB VM reports about 3.7-3.9 GiB).

| Below 3500 MB | Behaviour |
|---|---|
| Install | only nginx, `--basic`, `--others` and `--domain` with `app=basic`, `node` or `pingvin`. `--php`, `--valkey`, `--mariadb`, `--elastic`, `--upgrade-php` and PHP `--domain` apps are refused before any change |
| `--optimize` | tunes nginx; existing PHP or Valkey left untuned and reported |

`SETUP_MEM_TOTAL_MB` overrides detected RAM only in `--dry-run` and unit
tests; elsewhere it is ignored with a warning.
## Services

### nginx (`--nginx`)

`--nginx` builds the nginx.org mainline release from source, deploys the
`server-configs-nginx` tree (the commit setup.sh pins) to `/etc/nginx`, applies the
hardware profile and starts its own `nginx.service`.

| Step | Detail |
|---|---|
| Distro nginx | a non-serving distro nginx (Ubuntu's `nginx-core`/`-full`/..., an ondrej PPA build) is removed first: `/etc/nginx` moves to `/var/backups/setup-1.22/nginx-distro-<stamp>`, then a guarded purge (`apt-get -s` must remove only that package list).  A serving distro nginx, or one beside an existing compiled nginx, is left alone and the install refuses |
| Build | `tools/nginx-build.sh` builds and verifies in a staging directory; nothing else changes if it fails |
| Configuration | deploys `server-configs-nginx` with the built-in deployer |
| Tuning | hardware profile and guest caches (`nginx_apply_profile`, as `--optimize`) |
| Service files | `/etc/systemd/system/nginx.service` (binary under `/usr/local/lib/setup-nginx`, `LimitNOFILE=524288`, `UMask=0027`, a CPU gate and `nginx -t` before every start), `tmpfiles.d/setup-nginx.conf` (`/var/cache/nginx/*_temp`, `/var/www/logs/nginx`) |
| Cloudflare | generates `http.d/cloudflare.conf` |
| Finish | starts the service; `/usr/local/sbin/nginx` links to the binary |

**What it is.**  nginx mainline with AWS-LC (TLS), PCRE2 (JIT), zlib-ng and
Brotli (google/ngx_brotli filter, static: no `load_module`), versions in
[`nginx-build.conf`](nginx-build.conf); clang `-O3 -march=native`, hardening
flags, ThinLTO (PCRE2 without LTO), then LLVM BOLT from a 60 s perf sample of
live traffic (at least 150 profiled functions; an idle server is skipped).

- Built modules: http core with SSL, HTTP/2, realip, stub_status (polled on
  127.0.0.1 by the metrics script), threads, dynamic Brotli, `limit_req`
  (login, XenForo search and contact POSTs, the 403/404 limiter) and
  `auth_basic`.
- No HTTP/3 (QUIC): Cloudflare reaches origins over TCP only.  Also left out:
  mail, stream, ACME, DAV, mp4/flv, sub, SSI, uwsgi, scgi, grpc, memcached,
  userid, autoindex, split_clients, empty_gif, browser, mirror, `limit_conn`,
  referer, `gzip_static`, `brotli_static`.

**Branding strip.**  The source is patched so no response names the server:
no default `Server` header (HTTP/1.1, HTTP/2), no `<hr><center>nginx` line in
error pages, `server_tokens off`.  `fastcgi.conf` passes `SERVER_SOFTWARE
nginx` without a version, except `nginx/<version>` on `admin.php` for
XenForo's Server environment report (never sent to clients).

- If a new mainline moved a patched line, an install or rebuild builds the
  newest known-good version (`NGINX_FALLBACK` in `nginx-build.conf`, currently
  1.31.10, or this host's last patched build) and reports the skipped one; the
  next `--optimize` keeps the running binary and retries.
- The verify step runs the candidate on 127.0.0.1 with `server_tokens on` and
  checks that no 404/502 header or body contains "nginx".

**Neutral error page.**  The patch replaces nginx's pages for 401, 403, 404,
500, 502, 503 and 504 with one neutral page (status, one line, a hint, Home
and Try again; 403 and 404 show Home only, no hint).  No branding, `noindex`,
no external requests, light/dark aware, phone-sized.

- Pre-gzipped at build time; clients that accept gzip (nginx's own rules) get
  it with `Content-Encoding: gzip`, even under `gzip off`.
- 502 and 504 are sent as 503 (text unchanged), because Cloudflare replaces an
  origin's 502/504 with its own branded page but passes 500 and 503 through
  (below Enterprise "Origin Error Pages").  Access logs show 503;
  `$upstream_status` and the error log keep the cause.  Cloudflare's own
  520-527 errors need Cloudflare's Custom Errors.
- Compiled in: served by every vhost with the real status, no file read, even
  when PHP-FPM, an upstream or the config tree is broken.  Other codes keep
  nginx's unbranded page.
- `/usr/local/lib/setup-nginx/nginx-build.sh error-page 404` prints the page
  as served.

PHP-rendered 404s (XenForo, WordPress theme, Chevereto) also get the neutral
page when: FastCGI, GET or HEAD, status 404, `Content-Type: text/html`, no
`error_page 404` in that location.  JSON, XML, other bodies and POSTs keep the
application's response; `fastcgi_intercept_errors` stays off.  `Set-Cookie`
is kept unless the location hides it (guest caches do); guest caches store
the 404 for their usual 404 time.  To keep an application's own 404 page, add
`set $setup_app_404 off;` to the server block.  The 403/404 limiter's
inherited `error_page 404 = @limit_req_404` does not count as a routing
404 (1.22.66): the page is sent directly and an application 404 is not
counted by the limiter.

**Health endpoint.**  Every XenForo, WordPress, Chevereto (guest-cache
include) and Flarum site answers `/setup-health.php` (server-configs-nginx
`h5bp/setup-health`): 200 `setup-health: OK` when PHP-FPM, the site's own
database (credentials read from its configuration, remote databases
included) and Valkey (where setup.sh installed it) answer; 503 `setup-health: FAIL` naming the failed check.
Never cached, never challenged by Anubis, GET/HEAD only, 60 a minute per
address after a burst of 30, not access-logged.  For an uptime monitor use
keyword `setup-health: OK`; behind Cloudflare, add a WAF skip rule for the
monitor's addresses or Cloudflare's own challenge answers first.

Vhost `error_page` lines that route (named location such as `= @backend`,
`/index.php`, a redirect URL, `=` or `=200`, a variable, other codes such as
418 or 429) keep working.  Install and `--optimize` comment out cosmetic
ones once the running binary has the page: a whole one-line `error_page`
whose codes (and any `=CODE`) are all among the seven and whose target is a
static `.html`, `.htm`, `.shtml`, `.png`, `.jpg`, `.jpeg`, `.gif`, `.svg` or
`.webp` path.

- They become `# setup-error-page-off: error_page ...` and are reported; if
  the tree then fails `nginx -t`, every file is put back.
- To keep your own page, uncomment the line and append `# keep`.
- Only `conf.d/*.conf` vhosts are edited (not catch-alls or `templates/`).
- A build without the page is rebuilt by the next `--optimize`, which edits
  the vhosts in the same run.

**Directives the build cannot serve.**  Response filters/limits of left-out
modules (`sub_filter*`, `ssi*`, `add_before_body`, `add_after_body`,
`addition_types`, `limit_conn*`, `userid*`, `autoindex*`, `random_index`,
`gunzip*`, `mp4*`, `flv`) are commented out with `# setup-nginx-build-off: `
and listed (file:line); a commented `limit_conn` is reported as "security
control removed".  `nginx-build.sh restore` puts them back byte for byte.
Access control (`auth_request`, `secure_link`, ...) and content handlers
(`uwsgi_pass`, `grpc_pass`, `memcached_pass`, `empty_gif`, another
`load_module`) are never commented out (the location would serve its root as
static files): `nginx -t` fails, activation stops and the running nginx
keeps serving.

Environment options:

| Variable | Default | Effect |
|---|---|---|
| `SETUP_BROTLI_LEVEL` | 2, fixed | ignored and reported; Brotli is always level 2, gzip the fallback.  No zstd: Cloudflare asks origins for `br, gzip` only |
| `SETUP_NGINX_COMPRESSION=0` | on | turns the managed compression profile off |
| `SETUP_XF_JOB_CRON=0` | on | removes the managed crontab entry running `cmd.php xf:run-jobs` each minute as www-data for every XenForo root; persisted as `XF_JOB_CRON` |
| `SETUP_NGINX_BUILD_BOLT=0` | 1 | skip the BOLT pass of `--optimize` |
| `CONFIG_REPO_URL`, `CONFIG_REPO_REF` | `droplinxuser/server-configs-nginx`, the pinned commit | fork, branch, tag or commit of the configuration tree (anything but the pin is used unverified, with a warning) |
| `CONFIG_SOURCE_DIR=/path` | unset | use a local checkout instead of downloading |
| `MYSQLBACKUP_REPO_URL`, `MYSQLBACKUP_REPO_REF` | `droplinxuser/mysqlbackup`, the pinned commit | fork, branch, tag or commit of the MariaDB backup utility (anything but the pin is used unverified, with a warning) |
| `MYSQLBACKUP_SOURCE_DIR=/path` | unset | install the backup utility from a local checkout |

**Pinned trees (1.22.70).**  The tree has one branch, `main`, but setup.sh
downloads only the commit its release names (`CONFIG_REPO_PIN`), and only
when the unpacked files hash to `CONFIG_TREE_SHA256`; the backup utility
likewise (`MYSQLBACKUP_REPO_PIN`, `MYSQLBACKUP_TREE_SHA256`).  Both run code
as root (`scripts/cloudflare.sh` daily, `mysqlbkup.sh` nightly), so a push
to either repository no longer reaches a host until a setup.sh release
pins it.  `tools/pin-trees.sh` writes the four lines from the two
checkouts (`CHECK=1` only compares).

Notes:

- Guest-cache locations set `aio off; brotli off;` (the cached body is already
  compressed); static assets keep global AIO/Brotli.
- With the XenForo job entry, set *Options > Performance > Job run trigger*
  to server-based in the admin CP.  Never run the queue as root: the data
  directories it creates return 403 through nginx.
- An upstream a vhost references but the tree does not define is kept in
  `http.d/zz-setup-preserved-upstreams.conf` (so `nginx -t` does not fail with
  *host not found in upstream*), regenerated on each install/`--optimize` and
  retired once the repository defines it again.
- No bot filter by default (put a CDN/WAF such as Cloudflare in front); the
  opt-in Anubis challenge covers uncached PHP pages.

### Anubis challenge (`anubis=on`)

`--nginx anubis=on` or `--optimize anubis=on` puts a proof-of-work challenge
in front of uncached PHP pages.  Off by default; recorded as `ANUBIS` in
`/etc/default/setup-tuning`, `SETUP_ANUBIS` for one run.

- Covers XenForo, WordPress, Chevereto and generic PHP (`h5bp/php.conf`:
  `app=php`, `lychee`, `polr`, `shlink`, `sfs`); not Flarum.  `wp-cron.php`
  stays loopback-only and never goes to the gate.
- The non-XenForo gates live in `h5bp/basic.conf` and
  `h5bp/basic_headers.conf`.  If a vhost includes their PHP files without
  those (a nested `h5bp/php.conf`, a hand-written vhost) or nginx rejects the
  gate, only the XenForo gate is enabled and the report says why (`Anubis: on
  (XenForo only: ...)`); the next `--optimize` retries all four.

| Request (no pass cookie) | Challenged |
|---|---|
| static files, guest-cache hits, WebSockets, `/job.php`, `/.within.website/` | never |
| loopback, search-engine crawler ranges (Google, Bing, Apple, DuckDuckGo published lists, refreshed by each `--optimize`; User-Agent alone never trusted) | never |
| login, register, password reset, search and contact POSTs, WooCommerce `/my-account/` and `/checkout/` POSTs | never (credential limit: 20 a minute after a burst of 10, then 429, pass holders included) |
| the app's own resources: XenForo attachments, XFMG full media, RSS (forums, featured, search forums, XFMG), `oembed.php`, `embed.php`, service worker, payment callbacks; WordPress feeds, sitemaps (core and SEO plugins), post embeds, WooCommerce `wc-api` with a value; Chevereto oEmbed (never with a route override such as `_xfRoute`) | not below 10 a second per address after a burst of 600 (XenForo, WordPress); over it, the challenge |
| AJAX (`X-Requested-With: XMLHttpRequest`), API routes (`/api/`, `/rest/vN/`, `/wp-json/`, `?rest_route=`, `admin-ajax.php`, `wc-ajax`, CORS preflights) and form POSTs (any POST, PUT, PATCH, DELETE) | after the limit: reads 30 a minute after a burst of 60, POSTs 60 a minute after 200, per address (IPv6 per /64) |
| any other uncached PHP page (cache miss, member page, admin page) | the first one (1.22.63; before, 4 a minute passed) |

With a valid pass cookie nothing is challenged; login/search POSTs still
meet the credential limit.  Link-preview bots (Facebook, X, Discord, Slack)
get the challenge on pages not in the guest cache, so their cards show the
"Bot Check" title for those pages.  Short links of Polr or Shlink (generic PHP)
are pages too: a visitor without a pass cookie solves the challenge before
the redirect, and a client without JavaScript cannot follow them.  With
Anubis down, pages are served unchecked (2 a second after a burst of 30 per
address) and a request over a limit gets 429.

Behind Cloudflare or another CDN, the cache must not store the challenge's
answers: a Cache Rule "URI Path starts with
`/.within.website/x/cmd/anubis/api/`" set to Bypass cache.  A rule that
stores the pass redirect strips its cookie and every visitor loops on the
challenge.  Each run with `anubis=on` fetches a probe through each gated
site's public name (16 names at most): if the cookie is lost there, the
gate stays off and the report names the rule; if Cloudflare challenges the
server's own request, the gate stays on and the report asks you to check the
rule (it cannot be tested from the server).

- The challenge page (about 6 KB, `429`, `no-store`) solves a SHA-256 proof of
  work (difficulty 4) and reloads.  It is neutral: it says "Bot Check", links
  nowhere, and has a card layout with dark mode.  The pass cookie
  `uss_pass-auth` (an IPv6 client's is `uss_pass-auth6`, 1.22.77, so a browser
  with both addresses solves one challenge for each) is signed with the host's ed25519 key, bound to the
  address (IPv6: /64), valid 7 days.
  Members are challenged once too; browsers without JavaScript cannot pass.
- Built per host from
  [`droplinxuser/anubis-compiled`](https://github.com/droplinxuser/anubis-compiled)
  branch `main` (upstream 1.29.1, stripped of branding,
  WebAssembly challenges, unused store backends, gRPC and Kubernetes YAML;
  settings compiled in) with a temporary Go toolchain; archives pinned by
  SHA-256 in `anubis-build.conf`.  Only the static binary (about 21 MB,
  `GOAMD64` v3/v2/v1 from the CPU flags) stays.
- Unit: `GOMAXPROCS` half the CPUs (1-4), `GOMEMLIMIT` RAM/32 (64-512 MiB, in
  the memory plan), `MemoryMax` twice that; listens only on
  `/run/anubis/anubis.sock` and the metrics socket `/run/anubis/metrics.sock`
  (group `anubis`, which nginx's user joins); no network
  (`RestrictAddressFamilies=AF_UNIX`).
- Monitor (1.22.67; a dashboard since 1.22.68): every gated site answers
  `GET /setup-anubis-metrics` with a dashboard of Anubis's counters
  (challenges issued and solved, solve rate and time, gate decisions, CPU
  and memory, charted while the page is open) and the uptime of Anubis,
  nginx, PHP, MariaDB, Valkey and the operating system, behind basic auth.  The login is made on the first
  run with `anubis=on` and kept: user `metrics`, password in
  `/root/anubis-metrics.txt` (0600), SHA-512 hash in
  `/etc/nginx/htpasswd/anubis-metrics` (0640, nginx's group).  Delete both
  files and run `--optimize` for a new password.  Never cached, never
  challenged, not logged, GET/HEAD only, 60 a minute per address after 30.
  Behind Cloudflare the URL works as is (the response is `no-store`); a
  Cloudflare browser check may come first.
- The totals survive a restart (1.22.96): Anubis writes them to
  `/var/lib/anubis/metrics.prom` (Prometheus text, readable by the service
  only) every minute and at each stop, so only a crash can lose up to the last
  minute.  A damaged file is set aside as `metrics.prom.bad`.  Delete the file
  while Anubis is stopped to start again at zero.
- Each `--optimize` (Anubis on) refreshes the crawler list and rebuilds
  when the pinned commit or CPU level changed; nothing does it between runs.
- Anubis down: nginx fails open (2 s timeouts), 2 requests a second after a
  burst of 30 per address.  `/.within.website/` is limited to 5 a second
  after 20; the check URL answers only nginx's subrequest.
- nginx caches a "valid" verdict 5 minutes per cookie and address
  (`/home/anubis_cache`, 4 MB zone); refusals are never stored.
- `anubis=off` (or `--purge nginx`) removes the gate, unit, binary, key,
  metrics totals, crawler list, verdict cache and metrics login.
- Requires nginx with `auth_request` (build recipe 9) and nginx tree 1.7.10
  (1.7.11 for the limits above, 1.7.23 for the metrics page, 1.7.31 for the
  IPv6 pass cookie, 1.7.39 for the uptimes).

### PHP (`--php`)

| Option | Default | Effect |
|---|---|---|
| `ver=X.Y` | newest series released on php.net | series to build, 8.1 or later; its newest X.Y.Z release is built, never an RC |
| `ext=LIST` | none | extra extensions on top of the per-application set (`ext=intl,gmp`); `-NAME` drops one, `none` clears.  Persisted as `PHP_EXT_EXTRA`; a name the build cannot compile is refused before anything changes |
| (automatic) workers | logical CPUs x blocking factor (see Hardware profile) | `pm = static`, `pm.max_children`; `pm.max_requests` = threads x 1024 |

Environment options:

| Variable | Default | Effect |
|---|---|---|
| `SETUP_PHP_WORKERS_PER_CPU` | by host class (see the pool table) | ignored and reported on install and `--optimize` |
| `SETUP_PHP_OPCACHE_FILE_OVERRIDE=0` | on | leaves out `opcache.enable_file_override = 1` (which answers `file_exists`/`is_file`/`is_readable` on cached scripts from OPcache, so a deleted file can look present for up to 60 s); persisted as `PHP_OPCACHE_FILE_OVERRIDE` |
| `SETUP_PHP_ALLOW_MISSING_EXT=1` | off | accept that a detected application loses an extension the build cannot provide (install, `--upgrade-php`); those sites may fail |
| `SETUP_PHP_BUILD_BOLT=0` | 1 | skip the BOLT pass of `--optimize` |
| `SETUP_PHP_PGO=0` | on | build php-fpm without PGO.  Persisted as `PHP_PGO`, kept by the profile reset; turning it off rebuilds at the next `--optimize`.  Accepts `0/off/no/false`, `1/on/yes/true`; anything else is refused |
| `SETUP_PHP_BUILD_PGO` | 1 | `0` skips the PGO pass of one `--optimize` run (not persisted) |

**What it is.**  PHP from php.net, redis and igbinary from PECL, and every
linked library (OpenSSL, PCRE2, zlib-ng, libxml2, libsodium, GMP, GNU
libiconv, curl, libjpeg-turbo, libpng, libwebp, libzip, SQLite, ICU only for
`intl`, mimalloc), versions in [`php-build.conf`](php-build.conf); a library
is built only if the extension set needs it.  clang `-O3 -march=native
-fPIE`, hardening flags, static, ThinLTO.  php-fpm and the `php` CLI share one
tree and the same extensions.

- Allocator: always a static mimalloc (`build.info` `malloc=`); the verify
  refuses a binary not on it, and a build on another allocator is rebuilt.
- OPcache is built in from 8.5; before 8.5 it is a shared module loaded by
  full path from `conf.d/00-setup-opcache.ini`.  No other shared module
  exists, so `extension=` lines are never needed.
- nginx uses AWS-LC (`TLS_LIB` in `nginx-build.conf`, only value `aws-lc`;
  others are refused by `build` and `check`), so `OPENSSL_VERSION` applies
  only to PHP.  With session tickets off, a TLS 1.3 client reconnecting
  straight to the origin (not via Cloudflare) does a full handshake; TLS 1.2
  resumes from the shared cache.
- No ImageMagick by default (WordPress, XenForo and Chevereto use GD); no
  `intl` by default (XenForo ships Symfony polyfills, WordPress checks
  `function_exists`, Chevereto does not use it).
- The managed ini turns `zlib.output_compression` level 6 on for every
  WordPress and Chevereto root (behind an encoding-aware guest cache key);
  the tracing JIT covers WordPress roots too.

**PGO and BOLT (php-fpm only).**  php-fpm is rebuilt with LLVM IR PGO from a
profile recorded on this host:

- A temporary instrumented php-fpm (one worker, live `php.ini`/`conf.d`, the
  pool's user) behind a temporary nginx on 127.0.0.1 serves about 3 minutes
  of guest crawl, each site on its own port.  It never serves visitors.
- Sites: XenForo, then WordPress and Chevereto; other PHP vhosts only with
  `PHP_BUILD_PGO_GENERIC=1`.  Never a site the live nginx guards with
  `auth_basic`, `auth_request`, `deny all` or `satisfy` on its home page or
  PHP (a regex location counts only when it matches `/index.php`, so
  hardening denies for `xmlrpc.php` or `wp-config` do not).  GET only; no cookies, forms, login, admin, account, cart, checkout,
  install, search, token or action URLs.  It touches the live database like
  any guest (view counters, online list).
- Live URLs (guest cache keys, and opted-in vhost access logs' 2xx GETs) are
  replayed first, hottest most often; with several sites the time is split by
  live hits.  `PHP_BUILD_PGO_LIVE=0` turns this off; `live=` in the training
  summary counts the sites that used it.
- php-fpm (and, before 8.5, `opcache.so`) is rebuilt with the profile.  With
  CPU branch records (LBR) and `perf` (`linux-tools-$(uname -r)`), BOLT then
  rewrites php-fpm from a 60 s live sample (at least 300 functions); without
  LBR (AMD Zen 1-3, most VMs) PGO alone is used.
- The `php` CLI (cron jobs) never gets PGO or BOLT.

| PGO record | Meaning |
|---|---|
| `pgo=skipped:noapp` | no PHP site yet (before `--domain`); the next `--optimize` trains |
| `pgo=skipped:noanswer` | no site returned one 2xx page (e.g. WordPress before its installer); counts no try; retried by the next `--optimize` |
| `skipped:interrupted` | Ctrl-C; its builds and training stack stop too |
| `pgo=failed:<stage>` | running build kept, reason recorded; retried twice per build |

**Checks before it serves.**  The candidate must start without warnings, list
exactly the expected modules (FPM: the set, PHP's core and `cgi-fcgi`; CLI:
the set, core and `pcntl`) and pass `php-fpm -t` against the live pool.  The
running build serves until then.  Every php-fpm probe (the unit's
`ExecStartPre`, activation, the PGO pair check, `--optimize` and the
`--upgrade-php` verify) sends startup warnings to its own output, not to
`php-error.log`, so a warning refuses the start (1.22.60).  php-fpm is stripped (`php-fpm.lto` keeps
the symbols for BOLT).

#### Extension sets (per application)

The build carries the base set, plus the set of every application found on
the host, plus `PHP_EXT_EXTRA`.

| Set | Extensions |
|---|---|
| Base (always) | ctype curl dom fileinfo filter gd iconv libxml mbstring mysqlnd openssl opcache session simplexml tokenizer zlib, plus PHP's core; pcntl, phar and posix in the CLI only (since 1.22.58; php-fpm keeps them when a PHP application other than WordPress, XenForo or Chevereto is served) |
| WordPress | mysqli gd curl mbstring exif zip xml sodium; + redis igbinary for a Redis object-cache drop-in needing `\Redis` or Object Cache Pro |
| XenForo | mysqli gd curl mbstring zip exif gmp sodium; + xml if the board's code calls `xml_parser_create`, or `utf8_encode`/`utf8_decode` below PHP 8.2; + every `php-ext/NAME` an add-on's `addon.json` requires; + redis igbinary if `src/config.php` selects the `Redis` cache provider or SV RedisCache (`SV\RedisCache\Redis`) |
| Chevereto | pdo_mysql pdo mysqli redis igbinary gd curl mbstring exif fileinfo xmlwriter zip |
| Other PHP apps (`--domain app=` flarum, polr, lychee, sfs, php, or any other PHP root) | mysqli pdo_mysql pdo tokenizer bcmath sqlite3 pdo_sqlite xml xmlwriter zip exif; shlink adds gmp |
| Composer projects (`composer.json` in the root or its parent) | + every buildable `ext-NAME` under `require` in `composer.json` and `vendor/composer/installed.json` (never `suggest`/`require-dev`); + intl if the project's own code (not `vendor`) calls `NumberFormatter`, `IntlDateFormatter`, `Collator`, `Normalizer::`, `grapheme_*`, `idn_to_*` or Laravel's `Number::format`/`currency`/... (`SETUP_PHP_INTL_SCAN=0` turns the scan off; dev-only packages and imagick are never added) |
| Any root using SQLite | sqlite3 pdo_sqlite (20 s scan, 4 levels, skipping `vendor`, `node_modules`, `cache`, `.git` and upload trees, for `new SQLite3`, a `sqlite:` DSN or a "SQLite format 3" file) |
| `--php ext=` only | bcmath calendar ftp gettext gmp imagick (builds ImageMagick 7: JPEG, PNG, WebP, GIF) intl (builds ICU) shmop soap sockets sysvmsg sysvsem sysvshm xmlreader, and the names above |

* Applications are detected from `/etc/nginx/conf.d` vhost roots, `/var/www`
  and the run's `--domain app=` entries.
* Detection only **adds** (an unmounted volume or scan timeout never shrinks a
  live build).  A set shrinks only via `ext=-NAME` or `ext=none` (on `--php`,
  which needs 26.04, or `--optimize`, any supported release) or a removed
  `--domain`.
* A bare `--php` with no application and no previous build gets the WordPress,
  XenForo and Chevereto sets combined.
* Every `--optimize` reruns detection; a
  grown set rebuilds the active version (the `--optimize` report says so
  until then).
* A build that misses a hard requirement of a detected application refuses to
  serve.  `build.info` records the set as `exts=`; `php-build.sh status`
  prints it.

**`PHP_EXT_EXTRA` is operator state and stays.**  It holds the `ext=` names
(on a host migrated from 1.21, also the modules Sury loaded).  The profile
reset keeps it; never delete it from `/etc/default/setup-tuning` by hand.
Trim with `--optimize ext=-NAME` or `ext=minimal`.  A XenForo-only host may
drop 1.21 leftovers XenForo never uses (calendar, ftp, gettext, pdo,
pdo_mysql, shmop, sockets, sysvmsg, sysvsem, sysvshm, xmlreader); a name
XenForo or an add-on requires (ftp with an FTP adapter in `config.php`,
calendar for an add-on that declares it) is still built.

Install behaviour:

| Area | Detail |
|---|---|
| Source | php.net; no Sury repository, no Ubuntu PHP packages |
| One version only | nginx and the pool use `/run/php/php-fpm.sock`, so one PHP-FPM version is active (`/etc/php/setup-active`); it owns the socket, `/usr/local/bin/php` and the CPU-change chain |
| First installation | builds the requested series (or newest php.net release) |
| Existing host | keeps the build (rebuilt only when stale or `ext=` grew the set), extra pools and operator `conf.d` files; re-applies managed config.  A different `ver=` is refused: use `--upgrade-php` |
| Legacy host | a serving packaged PHP-FPM blocks `--php`; with 1.21 evidence (Sury PHP) and no finished migration every mode is refused; a finished migration that left it serving passes with a warning (see [Upgrading from 1.21.x](#upgrading-from-121x)) |
| Layout | `/usr/local/lib/setup-php/X.Y/sbin/php-fpm`, `bin/php`; links `/usr/local/bin/phpX.Y`, `/usr/local/sbin/php-fpmX.Y`, `/usr/local/bin/php` (active), and `/usr/bin/php`, `/usr/bin/phpX.Y` once no package owns them.  Config `/etc/php/X.Y/{fpm,cli}`: `php.ini` (from `php.ini-production` plus managed settings), `php-fpm.conf`, `pool.d/www.conf` (written only when absent or ours), `conf.d` |
| Unit | `/etc/systemd/system/phpX.Y-fpm.service`, `Type=notify`, `-c /etc/php/X.Y/fpm/php.ini`, `PHP_INI_SCAN_DIR=/etc/php/X.Y/fpm/conf.d`, `LimitNOFILE=524288`, `UMask=0027`, `KillSignal=SIGQUIT`, CPU gate and `php-fpm -t` before every start |
| Sessions | `/var/lib/php/sessions` (www-data, 0700, `tmpfiles.d/setup-php.conf`), GC by PHP (`session.gc_probability = 1`, divisor 1000); other pool users get `/var/lib/php/sessions-<user>`.  **Chevereto** (`/tmp` unless `CHEVERETO_SESSION_SAVE_PATH`): PHP GC off for its roots (`[PATH=]`), `setup-php-sessionclean.timer` deletes expired files every 10 minutes; the `--optimize` report shows the two `env.php` lines that move them to Valkey |

Pool (`pool.d/www.conf`):

| Setting | Value |
|---|---|
| `pm` | always `static` |
| `pm.max_children` | logical CPUs x factor, at most one worker per 384 MB of RAM (half the RAM at 192 MB per worker, 1.22.76; never below 2, max 512).  Several running PHP-FPM versions split the pool; MariaDB/Valkey connection limits count every pool |
| Workers-per-CPU factor | 1.0 with local MariaDB on flash; 1.5 on a shared/virtual CPU or remote database; 2.0 on spinning disks |
| `pm.max_requests` | threads x 1024 |
| `request_terminate_timeout` | 300s |
| Slow log | 10 s |
| `rlimit_files`, systemd | 524288; `LimitNOFILE=524288`, `UMask=0027`, `KillSignal=SIGQUIT` (graceful: no "Aborted connection" warnings on restart) |

`php.ini` (`conf.d/zz-setup-optimize.ini`):

| Setting | Value |
|---|---|
| `memory_limit` | 256-512M (128M under 2 GB of RAM) |
| OPcache | 128-512 MB with interned strings |
| Realpath cache | 4-16 MB |
| MariaDB | socket defaults (`/run/mysqld/mysqld.sock` compiled in) |
| `opcache.jit` | always `tracing`; no mode switch |
| `opcache.jit_buffer_size` | OPcache/8, 32-128 MB, inside the OPcache segment (once per pool) |
| JIT trace limits | 3+ CPUs: `jit_max_root_traces = 8192`, `jit_max_side_traces = 512`, `jit_max_exit_counters = 32768` (PHP: 1024/128/8192; a large application ran out of root traces); 1-2 CPUs keep PHP's |
| `opcache.validate_timestamps` | 1, `revalidate_freq = 60` (changed files picked up within a minute, no reload) |
| `opcache.file_cache` | explicitly empty (file-cache scripts are never JIT-compiled) |
| Uploads | `upload_max_filesize = 100M`, `post_max_size = 102M`, above the Chevereto vhost's `client_max_body_size 101m`, so nginx's 413 is the one limit (PHP would silently empty `$_POST`/`$_FILES`).  Behind Cloudflare Free or Pro the edge caps a request body at 100 MB (413 from Cloudflare), so proxied Chevereto uploads stay a little under 100 MB |
| `custom_dan.ini` | refreshed from `configs/php/`, host timezone kept |

The PHP step also repairs `fastcgi_param PATH_TRANSLATED` in every
`h5bp/php*.conf` and comments out any per-request `PHP_ADMIN_VALUE
open_basedir` (PHP-FPM caches it per worker, leaking it to other vhosts).

### XenForo (`--domain ... app=xf`)

**Guest cache.**  Guests are served from `@xf_guest_cache`, which never
forwards `Set-Cookie` (XenForo's JavaScript fetches a fresh `xf_csrf` from
`/login/keep-alive`).

- Members, POSTs, AJAX (`X-Requested-With`) and no-cache URIs bypass it.
- Only `/index.php` feeds it; other scripts (`job.php`, add-on or payment
  endpoints) and responses setting a session, user or 2FA-trust cookie are
  never stored.
- 5 minutes; bypass map for `xf_session`/`xf_user`/admin/login cookies; key
  varies on style, style variation, language and `Accept-Encoding`;
  background refresh and stampede lock; 301 for 1 h, 404 for 1 min, never 5xx.
- `/js`, `/styles`, `/data`: immutable, 30 days.  Security headers are
  re-included inside PHP locations (a location `add_header` would drop HSTS).
  `--optimize` repairs this block on older hosts.

**Compression.**  Uncached pages (members, guest bypass, `admin.php`,
`job.php`) are compressed by nginx: `h5bp/php_xf_handler.conf` gives PHP an
empty `Accept-Encoding`, and nginx applies Brotli 2 (gzip 4 otherwise).  This
lives in the nginx tree, so new installs have it and existing hosts get it on
`--optimize`.  As a second guard (`XF_MEMBER_GZIP=nginx`, default) each
`src/config.php` ends with a linted managed block,
`$config['enableGzip'] = !isset($_COOKIE[<prefix>session]);` (guests keep
XenForo's gzip, stored once by the cache).  An older one-line
`$config['enableGzip'] = ...;` is commented out with
`// setup.sh superseded (enableGzip block below): `.
`SETUP_XF_MEMBER_GZIP=xenforo` removes the block and restores that line
exactly; it does not make XenForo compress uncached pages.

**Tips.**  Disable unused "Members online", "Trending" and "Featured"
forum-list widgets; use `$config['db']['host'] = 'p:localhost'` for
persistent connections.

**Data cache.**  php-redis with Valkey on the local socket is a host-specific
choice; re-measure on your stack.  The build adds `redis` and `igbinary` when
`src/config.php` selects the `Redis` provider or SV RedisCache, whose Credis
client stores igbinary-encoded sessions (removing them logs every member
out).  Keep the cache when `redis` is in `php -m`.
### MariaDB (`--mariadb`)

The apt package (`mariadb-server`, `mariadb-client`); needs the 4 GB class.

| Option | Default | Effect |
|---|---|---|
| `user=U` | required | admin user for `localhost`, `127.0.0.1` and `::1` (needed with `skip_name_resolve`) |
| `pass=P` | required | its password; also written to `/etc/mysqlbkup.cnf` (mode 600) |
| `size=auto\|4gb` | `auto` | buffer pool: data+index plus 5%, minimum 128 MB, within the 80%-of-RAM budget left after PHP, Valkey, Elasticsearch and HugePages. An oversized pool shrinks online (no restart on 10.9+). An explicit size is used as given, within 128 MB and 80% of RAM |
| `bind=ADDR[,ADDR...]` | `127.0.0.1` | IPv4 addresses and/or `::1`; `IPV4` = the public address (local outbound IPv4 behind NAT). TCP 3306 is never opened in the firewall |

After a large `--domain ... sql=` import or bulk seed, run `--optimize` again
(or pass `size=`) to re-plan the pool; `--diagnostics` warns when the data
outgrows it.  `loose-innodb_buffer_pool_size_max` = 80% of RAM lets the pool
grow online.

| Variable | Default | Effect |
|---|---|---|
| `SETUP_MARIADB_IO_CAPACITY="r m"` | by disk and host class | pins `innodb_io_capacity`/`_max` for an install/one run; `--optimize` ignores it |
| `SETUP_MARIADB_QUERY_CACHE=0` | on | `0`/`off`/`no`/`false` turns the query cache off; `1`/`on`/`yes`/`true`/empty = on; anything else is refused. Persisted as `MARIADB_QUERY_CACHE`. Applied online with `SET GLOBAL` when possible, else at the next MariaDB restart (never forced; the report says so) |
| `SETUP_MARIADB_INNODB=0` | 1 | keeps application tables on MyISAM, Aria and MEMORY |
| `SETUP_MARIADB_INNODB_MAX_MB` | 256 | largest table (data + index) moved to InnoDB automatically |
| `SETUP_MARIADB_INNODB_SEARCH_MAX_MB` | 512 | the same for XenForo's `xf_search_index` |

**Table-locking engines move to InnoDB.**  Every `--optimize` (and the pass
after a `sql=` import) converts MyISAM, Aria and MEMORY tables of application
databases to InnoDB, online, one at a time (those engines lock the whole table
per write).  MariaDB's own schemas are untouched.

- Skipped and listed in the report with the statement to run by hand: tables
  with a FULLTEXT index (search results can change) except XenForo's
  `xf_search_index`; tables over the size limits above (the copy blocks
  writes; PHP-FPM kills a request at 300 s); MyISAM tables in a schema with a
  MERGE (`MRG_MyISAM`) table.
- `ALTER ... ROW_FORMAT=DEFAULT, LOCK=SHARED` (reads continue), waiting at
  most 2 s for the lock; a busy table is retried next run.
- A table MariaDB refuses is reported with its message before any row is
  copied.  The dry run lists what would move.

Installed:

| Item | Detail |
|---|---|
| Service files | systemd `LimitNOFILE` drop-in; AppArmor override Ubuntu 26.04 needs for `mariadb-install-db` |
| Tools | `mysqltuner.pl` (from `configs/tools/mysqltuner.pl.gz`); `mysqlbackup` from [droplinxuser/mysqlbackup](https://github.com/droplinxuser/mysqlbackup) (`MYSQLBACKUP_REPO_REF`, default `master`) |
| Validation | generated files checked with `mariadbd --help --verbose` before any restart |

`mysqlbackup` keeps 7 dumps per database (a week of nightlies), deleting old
ones only after a verified dump; a failed dump never replaces good ones.  A
re-run keeps `/etc/mysqlbkup.config` (`--basic`/`--optimize` raise a count of
3 or 5 to 7).  A failed download keeps the installed script.  `--optimize`
updates `/usr/local/bin/mysqlbkup.sh` when the repository differs, never
touching `/etc/mysqlbkup.cnf` or `/etc/mysqlbkup.config`.

Base block (`50-server.cnf`): utf8mb4; `skip_name_resolve` on;
`innodb_snapshot_isolation` 0 (avoids MariaDB error 1020 in XenForo);
`local_infile` 0; `secure_file_priv` set; `bind-address` from `bind=` (a
commented-out one is left alone by `--optimize`).

Hardware profile (`99-setup-optimize.cnf`):

| Setting | Rule |
|---|---|
| Redo log | pool/4, at most 4 GB; at least 256 MB when the data directory has 4 GB free (3 GB once at the floor). On 10.6 a change waits for the next restart |
| `innodb_io_capacity` / `_max` | NVMe 10000/20000 (VPS 3000/6000); SSD 4000/8000 (VPS 1000/2000); HDD 400/800 with `flush_neighbors=1` |
| I/O threads | `clamp(threads/2, 4, 16)` |
| Redo write-ahead | `loose-innodb_log_write_ahead_size = 4096` on 11.0+ (1.22.59); restart-only, applied at the next restart, never forces one |
| `thread_handling` | `pool-of-threads`, sized to the CPUs |
| `max_connections` | PHP workers x 1.25 + 50 (threads x 32 without PHP), 200..2000, at least `Max_used_connections` + 25%, at most the live value |
| Table caches | `clamp(max_connections x 16, 4000, 32768)` |
| Temp tables | `clamp(RAM/256, 32, 256) MB`, at most pool/8 |
| Query cache | type 1, size RAM/1024 in 8 MB steps clamped to 16-64 MB, `query_cache_limit = 1M` |
| Full-text | per InnoDB XenForo `xf_search_index` searched by MySQL (not with XFES active), and any other InnoDB FULLTEXT table of 64 MB or more (1.22.60): `innodb_ft_cache_size` = largest index/32, 8..76 MB, all tables together at most RAM/16 (each at least 8 MB); `innodb_ft_total_cache_size` only above the 640,000,000-byte default (max 1525 MB); both restart-only and booked in the plan. `innodb_ft_result_cache_limit` = RAM/16, 64..1907 MB, online. An index Elasticsearch serves keeps its engine |
| Flush method | O_DIRECT: on 11.0+ the four `innodb_{data,log}_file_{buffering,write_through}` = OFF; on 10.x `innodb_flush_method = O_DIRECT` |
| `flush_log_at_trx_commit` | 2: an OS crash or power loss can lose about 1 s of commits (a MariaDB crash loses none). For full durability set `innodb_flush_log_at_trx_commit = 1` under `[mysqld]` in a later-sorting file such as `/etc/mysql/mariadb.conf.d/99-zz-local.cnf` (never edited by setup.sh) and restart MariaDB; it costs one fsync per commit |
| Logs | slow log (1 s, 100 rows, plan+explain) and `log_error` under `/var/www/logs/mariadb/` |

### Valkey (`--valkey`)

| Option | Default | Effect |
|---|---|---|
| `ram=SIZE` | twice the peak use, minimum 128 MB | `maxmemory`; an explicit value is used as given, within 128 MB and 80% of RAM |
| `policy=NAME` | `allkeys-lru` | `maxmemory-policy`. `noeviction` is not accepted (an adopted server keeping AOF, `appendonly yes`, keeps its own). Never `volatile-*` for sessions (their TTL makes them evicted first); size `ram=` to hold sessions plus cache |

Auto `ram=`: twice the peak use (the larger of `used_memory` and its peak
since the cache started), set online on every `--optimize`.  When the services do
not all fit, the room above the peak +20% is given up first.  A size up
to 10% above the target is kept.  Exceptions: an `allkeys-*` cache 83-102% full
that has evicted keys since it started keeps its size, or grows to the RAM/64
floor below when smaller (one up a day or
more that evicted nothing gets twice its peak); a `volatile-*` cache that has evicted keys is treated the same;
a stopped cache or one up less than a day never shrinks.  With no maxmemory
in force on such a cache, the floor is RAM/64 clamped to 128 MB..1 GB.

**Build.**  Newest GitHub release (pin in [`valkey-build.conf`](valkey-build.conf)),
clang `-O3 -march=native`, hardening, full LTO, bundled jemalloc and Lua, no
TLS, then LLVM BOLT from a benchmark of a private throwaway server (never the
live cache; `SETUP_VALKEY_BUILD_BOLT=0` skips it).  Links only glibc.  A new
build serves only after answering PING, a Lua `EVAL` and `SAVE`.  It never goes
below the version that wrote the data; with AOF, `latest` stays in that X.Y
series.

| Item | Detail |
|---|---|
| Binaries | `/usr/local/lib/setup-valkey/bin/` (`valkey-server`, `-cli`, `-benchmark`, `-check-aof`, `-check-rdb`), linked in `/usr/local/bin` |
| User and data | `valkey` user and group, `/var/lib/valkey` 0750, `www-data` in the group |
| Unit | `valkey-server.service` (alias `valkey.service`), `Type=notify`, `User=valkey`, `ProtectSystem=strict`, `NoNewPrivileges`, `MemoryDenyWriteExecute`, `NoExecPaths=/` with limited `ExecPaths`, `LimitNOFILE=524288` |
| Config | `/etc/valkey/valkey.conf` (seeded if missing) |
| Network | socket only: `unixsocket /run/valkey/valkey.sock` mode 770, `port 0`, loopback bind, `protected-mode` |
| Persistence | RDB at every clean stop or restart (`shutdown-on-sigterm save force`), no periodic snapshots (`save ""`: only a clean stop's snapshot is ever loaded), `appendonly no`; survives restarts, reboots and rebuilds. A packaged or adopted server keeps `save 300 1`. After a crash, OOM kill or power loss the cache starts empty (snapshot moved to `dump.rdb.unclean-<UTC>`, 2 kept). `TimeoutStopSec=300` and `shutdown-on-sigterm default force` keep a final save from hanging a stop |
| `maxclients` | PHP workers x 4 + 2000, minimum 10000 |
| Other | `tcp-backlog`, `hz 10`, lazy-free |

**Socket only.**  `--optimize` moves known loopback-TCP users to the socket:
WordPress Redis Object Cache (`WP_REDIS_SCHEME`/`WP_REDIS_PATH`), XenForo
`$config['cache']`, Chevereto `CHEVERETO_CACHE_HOST/PORT` and
`CHEVERETO_SESSION_SAVE_PATH`, PHP `session.save_path`, and Pingvin Share
`CACHE_REDIS_URL` (`unix://`; its backend restarts).  Files are backed up to
`/var/backups/setup-valkey-socket/<UTC time>/`, checked (`php -l`,
`php-fpm -t`) and restored on failure; PHP-FPM reloads once.  TCP stays open
with a **WARNING** while something it cannot move uses it (W3 Total Cache,
LiteSpeed Cache, `WP_REDIS_SERVERS`/`CONFIG`, unknown drop-ins, Pingvin
without socket support, a live TCP client, an operator bind).
`--purge valkey` restores the TCP port.

Notes:

- Skipped with a warning when the `redis-server` package is installed; remove
  it first.  With 1.21 evidence a serving `redis-server` refuses every mode
  (see [Upgrading from 1.21.x](#upgrading-from-121x)); elsewhere its memory is
  reserved in the plan, untuned.
- An adopted Redis/Valkey keeps `appendonly yes` and a non-loopback `bind`;
  `--purge` keeps the data (and warns if `dump.rdb` is too new for a packaged
  Valkey).
- Runtime values use `CONFIG SET`; at most one restart per run, only for
  startup-only keys or a new binary (snapshot saved and reloaded).  A config
  that does not start is rolled back first, then the build.  A deferred
  restart is recorded in `/usr/local/lib/setup-valkey/restart-pending`
  (`valkey-build.sh status`) and done next run.

### Elasticsearch (`--elastic`)

Apt package from the Elastic 9.x repository; needs the 4 GB class.

| Option | Default | Effect |
|---|---|---|
| `host=NAME` | `localhost` | `network.host`; keep `localhost` unless X-Pack security, TLS and a firewall are in place |
| `ram=4g\|auto` | `auto` | JVM heap: index store/4 in 512 MB steps, 512 MB to 25% of RAM (max 31 GB); an explicit value is limited to 50% of RAM |

- `elasticsearch.yml` managed block: `network.host`, single-node discovery,
  X-Pack security off, `bootstrap.memory_lock`, bool clause/bucket limits,
  index buffer and fielddata 20%, compression, 200 MB content limit.
- Index in RAM: the plan reserves the index store (+5%) as page cache from
  PHP's share; when it fits, `index.store.preload: ["*"]` is set (with
  hysteresis, so a store at the edge does not restart Elasticsearch each run).
- Thread pools: search `clamp(cpus/2, 1, 16)`, write `clamp(cpus/4, 1, 8)`.
- Heap in `jvm.options.d/zz-setup-optimize.options` (an operator `jvm.options`
  is kept); `LimitMEMLOCK=infinity`, `UMask=0027`, `vm.max_map_count`.
- Single node: yellow health from unassigned replicas is fixed (replicas 0 plus
  a low-priority template).  The probe follows `http.host`/`network.host`/`http.port`.

### Other packages (`--others`)

Name one or more items, or `all`.

| Item | Installs | Notes |
|---|---|---|
| `smartmon` | `smartmontools` | |
| `nvme` | `nvme-cli` | dedicated hosts with NVMe only |
| `gif` | `gifsicle` | |
| `nodejs` | Node.js from NodeSource | major `SETUP_NODE_MAJOR` (default 26); an installed major changes only with `SETUP_NODE_ALLOW_MAJOR_UPGRADE=1` (native-addon ABI) |
| `sysstat` | `sysstat` with timers | `sar`/`iostat` history |
| `all` | everything above | |

### Domains (`--domain`)

`--domain DOMAIN [app=TYPE] [db=NAME [user=U pass=P] [sql=FILE]] [DOMAIN ...]`

Needs nginx (and MariaDB for `db=`).  Repeatable, combinable with an install;
options follow their domain.

| Option | Default | Effect |
|---|---|---|
| `DOMAIN` | required | the site's host name |
| `app=TYPE` | `basic` | template: `basic`, `xf`, `wordpress`, `flarum`, `pingvin`, `chevereto`, `polr`, `lychee`, `shlink`, `sfs`, `php`, `node`. PHP apps add their extensions (PHP is rebuilt first if needed) and need the 4 GB class (`basic`, `node`, `pingvin` do not) |
| `db=NAME` | none | create the database (utf8mb4) |
| `user=U pass=P` | none | user with `ALL` on `db=` only, for the three loopback hosts; both required. An existing account keeps its password: `pass=` must be its current one, otherwise the run stops before it creates anything |
| `sql=FILE` | none | import (`.sql`, `.gz`, `.xz`, `.zst`, `.bz2`, `.lz4`; a missing decompressor is installed) into an empty `db=`, then re-size MariaDB |
| `SETUP_DB_IMPORT_JOBS=N` | half the CPUs, 2 to 8, at most one per GB of RAM | (environment) connections for a `sql=` import |
| `SETUP_DOMAIN_OPTIMIZE=0` | on | (environment) skip the closing tuning pass, for deploy scripts that copy the app later and tune separately |

Creates `/var/www/<domain>/public/` (owned by www-data),
`/etc/nginx/ssl/<domain>/` (self-signed ECDSA P-256 certificate for
Cloudflare "Full" mode; replace for direct TLS) and `/etc/nginx/conf.d/<domain>.conf` (tested
with `nginx -t`).

- Existing vhosts, databases and trees are preserved; application code is not
  installed.
- Each vhost covers DOMAIN and www.DOMAIN: do not list the www name as well.
  A name that another file in `conf.d` already serves is refused before
  anything is created.
- A dump that names another database (`CREATE DATABASE`/`USE`, from
  `--databases`) is refused: before loading when that stands in the first
  256 KB, otherwise the run stops there.
- **How `sql=` loads** (`tools/sql-import.pl`, Perl from Ubuntu's base
  system).  A `mariadb-dump`/`mysqldump` file, so also every nightly backup of
  `mysqlbackup`, is split over several connections while it is read:
  - Large InnoDB tables get their rows from all connections, committed every
    8 MB, and their secondary indexes afterwards in one step.  Foreign keys
    follow when all tables are complete; triggers, views, routines and events
    come last.
  - Any other SQL file (phpMyAdmin, hand-written) goes through one connection
    in one transaction.
  - The run fails when the archive is truncated or corrupt, the dump has no
    closing `-- Dump completed` line, or MariaDB refuses a statement.  The
    database is then partially loaded: drop it before running again.
  - Index builds sort in `/var/tmp`, which needs free space for about the
    indexes of the largest tables being built.
  - `max_allowed_packet` is 1 GB only while the connections open.
- The run ends with the `--optimize` tuning pass, so the host ends as
  "install, then `--optimize`".  An interrupted run resumes a web tier paused
  for a MariaDB restart; a failed tuner exits non-zero with the report.

## Centrifugo

`--centrifugo [OPTIONS]` installs Centrifugo v6, the realtime server of the
USS Accelerator XenForo add-on (live posts, typing, presence, DM push).
Standalone on a host with setup.sh's nginx (Ubuntu 22.04, 24.04, 26.04), or
with `--basic --nginx ...` on a fresh 26.04 install (runs after `--domain`).

| Option | Default | Effect |
|---|---|---|
| `domain=auto\|NAME[,NAME]` | `auto` | `client.allowed_origins`: `auto` = every `server_name` of the 443 blocks of XenForo vhosts with the add-on (`www` redirect included; never port-80, `_`, regex or wildcard names). Wildcards are refused; a final dot is dropped |
| `prefix=xf[,xf2]` | `xf` | per-board namespace = `ussAccRealtimeChannelPrefix` (2-32 of `a-z A-Z 0-9 _ -`) plus `<prefix>_typing`; colliding prefixes are refused |
| `conns=auto\|N` | 1 per MB of RAM, 2000..10000 | expected peak member sockets; sizes `LimitNOFILE`, memory and nginx; never caps members |
| `version=pin\|6.X.Y\|latest` | `pin` ([`centrifugo-build.conf`](centrifugo-build.conf): `latest`) | `latest` = newest stable 6.x; v5/v7 refused |
| `xf=auto\|off` | `auto` | write settings into each add-on board's `src/config.php`; `off` leaves it alone |
| `nginx=auto\|off` | `auto` | add the WebSocket include; `off` prints the line |
| `rotate=secret\|apikey` | | one-shot rotation (see *Rotation*) |
| `takeover=1` | | adopt a Centrifugo setup.sh did not install (secrets imported); otherwise refused |

Choices (never secrets) are stored in `/etc/default/setup-tuning`
(`CENTRIFUGO`, `CENTRIFUGO_VERSION`, `_DOMAINS`, `_PREFIXES`, `_CONNS`, `_XF`,
`_NGINX`; `SETUP_CENTRIFUGO_*` overrides one run) and re-applied by
`--optimize`.  Secrets are never taken on the command line (`secret=`, `key=`,
`port=` are unknown options).

**What it sets up.**

- **Binary**: upstream release, verified fail-closed ([Supply chain](#supply-chain)),
  in `/usr/local/lib/setup-centrifugo/bin/centrifugo-<V>`, with `centrifugo`
  and `prev` links and `/usr/local/bin/centrifugo`.  Activated only after
  `checkconfig` and `/health` pass; otherwise the previous binary returns.
- **Loopback only**: WebSocket `127.0.0.1:8000`, API and `/health`
  `127.0.0.1:8001` (8002 and 8003 for the second process, see "Updates" below);
  no firewall rule.  The unit is stopped if it binds anywhere else.
- **Hardened unit** `centrifugo.service`: own system user, no capabilities,
  no writable path, no egress (`IPAddressDeny=any`), `NoExecPaths=/`,
  syscall filter, `MemoryDenyWriteExecute`, `PrivateUsers`.  Reload is
  `systemctl kill --signal=HUP`.  Overrides go in `/etc/default/centrifugo`
  (upstream `CENTRIFUGO_*` names; written once).
- **`/etc/centrifugo/config.json`** (root:centrifugo 0640, owned by setup.sh,
  checked with `checkconfig --strict`): per prefix, `<prefix>` (presence, only
  the board publishes) and `<prefix>_typing` (browsers publish, no presence);
  `json_object` only, no join/leave, tokens required.
  `websocket.message_size_limit` is 16384 when every board runs add-on 1.1.2+,
  else 65536.  `http_stream` is on (request body 16384): add-on 1.23.11+ asks
  there once per page for the online numbers.
- **nginx**: `include h5bp/location/xf_centrifugo.conf;` between
  `# BEGIN/END setup.sh centrifugo` markers in each add-on vhost's 443 block:
  `/connection/websocket` (GET only) and `/connection/http_stream` (POST only),
  via `h5bp/proxy_ws_lean.conf`.  A block
  with its own such location is left alone.  Changes are tested with
  `nginx -t`, rolled back on failure, then one reload.
- **XenForo**: between `// BEGIN/END setup.sh centrifugo` in `src/config.php`,
  `$config['ussAccelerator']['realtime'] = ['apiUrl' => 'http://127.0.0.1:8001/api', 'apiKey' => ..., 'secret' => ..., 'wsUrl' => '', 'audience' => '', 'apis' => [...]];`
  (`apis`: URL and key of both processes, the add-on publishes to each;
  `apiUrl`: the active one, for an older add-on)
  (checked with `php -l`, owner/mode kept; operator settings outside the
  markers are left alone and named; a closing `?>` at the end of the file is
  removed, and a block found below one is repaired with a warning to rotate
  both values; a world-readable config.php is warned
  about, not changed).  OPcache picks it up within 60 s.
- **`/root/centrifugo-credentials.txt`** (0600): version, origins,
  namespaces, config.php line, ACP field map.  Only its path is printed.
- **Check**: a loopback handshake through nginx; the real `Origin` must get
  101 and a foreign one 403, or the step fails.

A re-run with the same options changes nothing.  New secrets or namespaces
are a SIGHUP (sockets survive); anything else is one restart.

**Secrets.**  `/etc/centrifugo/secrets.env` (root:root 0600) holds
`HMAC_SECRET` and `API_KEY` (`openssl rand -hex 48`, generated once); it is
never sourced and any other line refuses the run.  To configure through the
ACP instead (`xf=off`), copy from the credentials file:

| Add-on option | Value |
|---|---|
| `ussAccRealtimeApiUrl` | `http://127.0.0.1:8001/api` |
| `ussAccRealtimeApiKey` | `API_KEY` |
| `ussAccRealtimeSecret` | `HMAC_SECRET` |
| `ussAccRealtimeWsUrl` | empty (same origin: `wss://<forum host>/connection/websocket`) |
| `ussAccRealtimeChannelPrefix` | one of the `prefix=` namespaces |

They are on the tab "Live updates" of ACP > Options > USS Accelerator.  The
add-on uses them as soon as they are saved; since its version 1.41.0 there is
no extra switch.

**Not enabled.**  SSE, uni-directional transports, `/emulation`, `/api` and
`/health` are not proxied; admin UI, Prometheus, Swagger, debug and
`allow_*_for_client` are off.  Since 1.22.73 the main namespace keeps a
32-message, 120 s history with `force_recovery` (the add-on's recommended
settings), so a reconnecting browser catches up from Centrifugo, not PHP.
The token limiter `h5bp/location/xf_uss_token.conf` ships but is not
included (its key depends on each board's cookie prefix).  `GOMEMLIMIT` is unset.

**Cloudflare and proxy hosts.**  Turn WebSockets on in the zone.  A proxy
host needs the same `/connection/websocket` pass-through (setup.sh does not
edit proxy hosts).  Test through every hop.

**Several boards on one host** share one Centrifugo and one token secret, so
an admin of any board can sign tokens for the others.  If the boards do not
trust each other, run one Centrifugo per board (not provided by setup.sh).

**Updates keep websockets open** (1.22.104).  A websocket belongs to one
process, so an update does not replace the process: the new version starts next
to it, as `centrifugo-b.service` (or back as `centrifugo.service`), and is
checked; then nginx sends new connections there, without a reload.  The old
process keeps its websockets.  The add-on asks each browser, within 10 minutes,
to open a connection to the new process and only then close the old one.  The
old process stops when it is empty, at the latest after 4 hours; whoever is
still connected then reconnects once.

- It needs server-configs-nginx 1.7.44+ and an add-on that publishes to both
  processes on **every** board of the host (USS Accelerator 1.83.0+; setup.sh
  reads `REALTIME_SLOTS` in its `Realtime/Config.php`).  Until then `--optimize` **holds a new version
  back** while websockets are open and says why; with none open it restarts.  An
  explicit `--centrifugo` restarts in that case.
- If the new process fails a check, it is stopped and the old one stays as it is.
- During the 4 hours a further update, or a setting that needs a new process,
  waits for the next run; `rotate=` is refused.
- `centrifugo-ports.service` keeps the two ports of the idle process bound
  without listening, so that no other local account can take them and receive
  what PHP publishes (with the API key).  Its files in
  `/run/setup-centrifugo-idle` tell config.php which process is idle, so a page
  does not try it (1.22.105).  It stays off where another program
  already uses one of them (8002, 8003); remove
  `/usr/local/lib/setup-centrifugo/ports-foreign` once that has changed.
- `/usr/local/lib/setup-centrifugo/active-b` exists while the second process is
  the active one: do not create or remove it by hand.
- **nginx** reloads and upgrades: the old workers keep their websockets for 4
  hours (`worker_shutdown_timeout`; 1 hour below 7 GB of RAM) instead of 30
  seconds.  Each reload leaves the old workers' memory in use for that time.
- **Still closes every websocket**: a reboot, `--restart-all`, a restart (not a
  reload) of nginx, `rotate=apikey`.  The first reload after the update to
  1.22.104 does too, because the old workers still have the 30 seconds.

**Rotation.**  `rotate=secret`: new token secret, the old one stays valid
24 h 5 min (SIGHUP, config.php rewritten).  `rotate=apikey`: new API key, one
restart; publishes fail until PHP reads the new config.php (up to 60 s).
Neither is repeated by the `--optimize` of the same run.

**Engine.**  Channels and presence live in memory; there is no engine option.

**Sizing.**

- `LimitNOFILE` = sockets x 1.25 + 4096, rounded up to a power of two, at
  least 65536; `client.connection_limit` = that minus 4096.
- Memory plan: 96 MB + 72 KB per expected socket (128-2048 MB).
- nginx uses two connections per member socket: with Centrifugo,
  `worker_connections` grows by 2 x 1.25 x conns over the workers
  (`worker_rlimit_nofile` up to 524288).  A standalone `--centrifugo` only
  warns; the next `--optimize` resizes nginx.
- One node tops out near 64k sockets (ephemeral ports to `127.0.0.1:8000`);
  `--diagnostics` counts `(99: Cannot assign requested address)`.

**Maintenance.**  `--optimize` (only where setup.sh installed it) re-plans,
re-wires nginx and config.php and checks `/health`.  The watchdog probes
`/health` of the active process (port 8001 or 8003).  `--restart-all` restarts it after Valkey
while nginx is stopped.  `--diagnostics` reports build, binds, limits,
origins, namespaces (never keys), sockets and the handshake.  With
`version=latest`, each `--optimize` installs a newer release, as described
under "Updates" (nothing updates it between runs).

**`--purge centrifugo`** removes the unit, binaries, `/usr/local/bin/centrifugo`,
the vhost includes and config.php blocks (the add-on then turns realtime off).
It runs before nginx in `--purge all`.  `/etc/centrifugo` (secrets),
`/etc/default/centrifugo`, the credentials file, the `centrifugo` user and
`/var/cache/setup-centrifugo` stay, so a reinstall keeps the same secrets.
## `--optimize`

| Option | Effect |
|---|---|
| `--optimize` | tune the OS and every installed service in place (Ubuntu 22.04, 24.04, 26.04); upgrade the apt packages and rebuild every build with a newer release. The only update path (1.22.73: no automatic updates); unattended-upgrades is switched off |
| `--optimize ext=LIST` | also change the PHP extension set as `--php ext=` does: `NAME` adds, `-NAME` drops one added earlier, `none` clears, `minimal` keeps only imagick of the extras. Persisted as `PHP_EXT_EXTRA`; PHP is rebuilt if the set changed. Works on 22.04/24.04, where `--php` is refused. Extensions a detected app needs always stay |
| `--optimize anubis=on\|off` | also record `ANUBIS` (see [Anubis](#anubis-challenge-anubison)): `on` builds/starts Anubis if needed and enables the gate; `off` removes gate, unit, binary and key |
| `--optimize --dry-run` | print planned OS/service values and the build plan; runs as a normal user |

It never installs a new service, starts or purges a managed service, or
touches swap. A host in a 1.21 state is refused (see
[Upgrading from 1.21.x](#upgrading-from-121x)).

- Resolver and UFW converge only where `--basic` set them up (drifted
  resolver drop-in restored; missing SSH-limit or TCP 80/443 rule re-added; 80/443 only on a host with a
  web server).
- Packages added: the OS upgrade (step 0) and build prerequisites
  (compilers, autotools, cmake, ninja, nasm, git, gpgv, `linux-tools` perf,
  the apt.llvm.org toolchain). Removed: what `apt-get autoremove --purge`
  removes, and certbot once unused (step 3).
- Each tuner (nginx, PHP, MariaDB, Valkey, Elasticsearch, hardening, cron)
  runs as one unit under `set -e`: a failure is marked FAILED, the run
  continues and exits non-zero.

Steps:

0. **apt mirror failover** (x86_64): Ubuntu entries in
   `/etc/apt/sources.list.d/ubuntu.sources` and `/etc/apt/sources.list` use
   `mirror+file:` lists `/etc/apt/setup-mirrors-archive.list` and
   `setup-mirrors-security.list`: configured mirror, then
   `archive.ubuntu.com`, then `mirrors.edge.kernel.org`. Signatures still
   verify every file; third-party sources are untouched. An unparsable
   rewrite is reverted at once; `--purge basic` restores the originals.
0. **OS packages** (as in `--basic`): `apt-get update`, `upgrade`,
   `dist-upgrade`, `autoremove --purge`, `autoclean`, `clean`,
   `systemctl daemon-reload`; non-interactive, `--force-confold`.
   needrestart is suspended and nothing is restarted: services mapping an
   upgraded library are listed, plus "Reboot needed" when the kernel or core
   libraries changed (use `--restart-all` or reboot). The OPcache JIT
   huge-page mapping is ignored
   (`/etc/needrestart/conf.d/setup-anon-hugepage.conf`). MariaDB packages, which
   restart the server, are downloaded first and upgraded on their own with
   PHP-FPM and nginx paused, until MariaDB answers again; the report gives the
   seconds. If that fails, the other upgrades are skipped. The maintainer
   script may still restart `elasticsearch`. A failure is
   repaired once (`dpkg --configure -a`) and retried; if it persists, tuning
   continues and the run exits non-zero. `SETUP_OPTIMIZE_APT=0` skips it.
1. **Source builds**: a stale build (release, recipe, CPU, extension set) is
   rebuilt while the old binary serves; after tuning, unBOLTed builds get a
   BOLT pass from live traffic. Each step says why it rebuilds; long steps
   print progress every 30 s (`SETUP_HEARTBEAT_SECS`).
2. **OS profile** (governor, PAM limits, sysctls) and the security pass.
3. **nginx**: `/etc/nginx` is synced from `server-configs-nginx`, the
   WordPress/XenForo guest caches enabled or repaired (`fastcgicache` zone,
   `$nocacheuri` and cookie-bypass maps), the hardware profile applied, then
   `nginx -t` and **one reload, only if the tree digest changed**; a failed
   sync or test restores the previous tree. Legacy underscore-named `http.d`
   files are tuned in place. A WordPress vhost lacking
   `include h5bp/wordpress_cache.conf;` gets it before its `php_wp.conf`
   include; `SETUP_WP_GUEST_CACHE=0` reports such vhosts instead and removes
   includes marked `# added by setup.sh`. All guest caches report in
   `X-Cache-Status` (`HIT`, `MISS`, `BYPASS`, `EXPIRED`).

   **Cloudflare-proxied sites** (SSL "Full") move from certbot to the
   self-signed `/etc/nginx/ssl/default` pair.  Every pair setup.sh
   generates (this one, CN=origin, and each `ssl/<domain>/` pair) is ECDSA
   P-256, with no RSA option (1.22.60): it is the smallest and fastest key
   Cloudflare and browsers accept (+25 % full handshakes/s against RSA-2048
   on the Xeon test host).  An existing pair is never replaced, so a
   CA-issued, Cloudflare Origin CA or renamed certificate is never touched.
   The pair:
   - Qualifies only if the block sets its own certbot `ssl_certificate` and
     `ssl_certificate_key` and every name is an exact host resolving solely
     to Cloudflare (`http.d/cloudflare.conf`); wildcard, regex or `.suffix`
     names keep the block as is.
   - Only the two paths change; certbot's options include, dhparam and
     trusted chain go, and a probe location
     (`/.setup-cf-tls-probe-<digits>`, 204 echoing the digits) is added.
   - After the reload each name must echo a fresh probe through Cloudflare
     (a cached answer, challenge, redirect or 526 is not proof); otherwise
     the vhost is restored byte for byte with a `# setup-cf-tls: keep` first
     line that later runs respect.
   - certbot is purged once `nginx -T`, hooks, container mounts, symlinks and
     non-comment references under `/etc`, `/opt`, `/srv`, `/usr/local`,
     `/root`, `/home`, the crontabs and web-root app configs no longer use it
     (project copies, nginx trees outside `/etc/nginx` and `*.log` do not
     count). `/etc/letsencrypt` moves to
     `/var/backups/setup-letsencrypt-*` (0700).
   - A kept certbot renewing via the missing nginx plugin is warned about.
   - `SETUP_CF_SELF_SIGNED=0` (persisted `CF_SELF_SIGNED=0`) skips it all.

   **Compiled-in error page**: once the running binary has the neutral page,
   cosmetic `error_page` lines are prefixed `# setup-error-page-off: ` (see
   "Neutral error page" above). `--nginx` ends with the same step.
4. **PHP-FPM** (every `/etc/php/<ver>/fpm`): a live TCP pool behind
   `local_php` moves to the Unix socket (reload, or a short restart if
   SIGUSR2 cannot). Pools are `pm = static`: 1 worker per logical CPU with a
   local database on flash, 1.5 on a shared CPU or remote database, 2.0 on
   spinning disks (see the hardware table). Hand-sized pools are normalised;
   the report shows before/after and memory returned.
5. **MariaDB, Valkey, Elasticsearch** from the shared 80%-of-RAM plan:
   - Data first: MariaDB data+index +5%, Valkey twice its peak use,
     Elasticsearch heap store/4 plus store +5% page cache. Explicit sizes are
     reserved verbatim, PHP gets the rest, and overflow is trimmed from
     Elasticsearch, then Valkey, then MariaDB. Oversized pools/maxmemory are
     shrunk online; a kept MariaDB pool that no longer fits drops its
     surplus first (floor 256 MB). Redo log: 25% of the pool (256 MB..4 GB).
   - Also booked (not written anywhere), shown as `ES-direct=` (heap/2 or an
     operator `-XX:MaxDirectMemorySize` in `jvm.options`/`jvm.options.d`;
     below the 4 GB class it may use OS headroom above a 10% floor),
     `HugePages=` (OPcache) and `Node.js=` (each `node` process in a systemd
     service: RSS +25%, min 64 MB).
   - A MariaDB or Elasticsearch stopped by `--purge` (packages and data kept)
     is skipped, cron jobs included, until it runs again or is reinstalled.
   - Dynamic variables (buffer pool, redo log,
     `tmp_table_size`/`max_heap_table_size`, `innodb_io_capacity`(_max),
     `table_open_cache`, `max_connections`, `thread_pool_size`,
     `innodb_flush_neighbors`) go online via `SET GLOBAL`, read back, no
     restart. Startup-only keys or the base block need a restart, which
     pauses nginx and PHP until `SELECT 1`.
   - A `--domain ... sql=` import re-plans MariaDB **and** the
     Valkey/Elasticsearch shares it took.
   - Failed services roll back from `/tmp/setup-optimize.*` (new files are
     moved out so a rejected drop-in cannot win again).
6. **Audit** of WordPress/XenForo configs (persistent `p:` database host,
   Valkey socket) with snippets to apply. Application files are never edited
   and **application schemas are never altered** (see "Manual follow-ups").
   The managed cron block and per-service log ownership are repaired.
7. **Verification** of every listener (`ss`, SQL, PING, HTTP) and recent
   journal errors. Report: `/var/log/setup-optimize-<timestamp>.md`
   (`-latest.md` copy), with every build's version and the PHP extension set.

Below the 4 GB class, only nginx is tuned; PHP and Valkey are reported.

Explicit sizes (`--mariadb size=`, `--valkey ram=`, `--elastic ram=`) are
recorded in `/var/lib/setup.sh/explicit-options.conf` for the install run
only: `--optimize` moves that file to `/tmp` and recomputes from the hardware.
Exception: the closing pass of a run that installs services and adds a
`--domain` keeps that run's values (a domain-only run resets). `SETUP_*`
tuning variables are ignored by install and `--optimize`. An under-floor
`--mariadb size=`/`--valkey ram=` is raised to 128m, and a value above the
host's limit (80% of RAM, 50% for the Elasticsearch heap) is lowered to it,
each with a warning.

Install and `--optimize` write the same files. `--domain app=xf|wordpress`
creates an empty root, so the app-aware PHP worker cap and per-root OPcache
JIT sections apply at the first `--optimize` after upload (or `sql=` import).

## Upgrading from 1.21.x

Only 1.22 hosts are supported. Migrate a 1.21.x host with the v1.22.35 tag
first (see that tag's README), then update:

```bash
git checkout v1.22.35
sudo bash setup.sh --optimize          # the one-time migration, then tuning
git checkout main
```

Every mode except `--purge`, `--diagnostics`, `--help` and `--version` (with
or without `--dry-run`) refuses, changing nothing, on a 1.21 state (a
normal-user dry run cannot see an unfinished migration):

- unfinished migration (`/var/lib/setup.sh/migrate-1.22`) or its
  `/usr/sbin/policy-rc.d`;
- 1.21 build triggers: `99setup-*-build` APT hooks, 1.21 build units,
  `zz-setup-build.conf`, a `/usr/bin/php*.sury` diversion, a `mode=clang`
  PHP build;
- a serving packaged Angie;
- a serving packaged PHP-FPM, valkey-server or redis-server with no finished
  migration and 1.21 evidence (Sury package version, `packages.sury.org`
  source or keyring, `/etc/angie`). Without evidence it is left to
  `--php`/`--valkey`, with a "not tuned" warning on a setup-managed host.

A package the migration left serving on purpose passes with a warning and is
not tuned (a redis-server keeps its `maxmemory`, else the Valkey floor,
reserved). On a never-managed host a serving Angie makes `--nginx` and
`--domain` refuse ("remove the package first"). Inert packages from a
deferred removal pass with a warning: **do not purge them** (the purge
deletes config and data the builds use). Migration history
(`/var/lib/setup.sh/migrate-1.22*`, `/var/log/setup-migrate-1.22.log`) and
`/var/backups/setup-1.22` stay on the host.

## Profile pins and tuning overrides

`--optimize` recomputes the whole profile from the hardware, so identical
hardware gets an identical profile. Overrides are moved to `/tmp` (never
deleted); tuning environment variables are ignored with a warning.

| Moved/ignored | Detail |
|---|---|
| `/etc/default/setup-tuning` | rewritten with host facts and feature choices only (`XF_JOB_CRON`, `NODE_MAJOR`, `NODE_ALLOW_MAJOR_UPGRADE`, `PHP_EXT_EXTRA`, `ANUBIS`, ...); `TCP_CC`, `QDISC`, `STORAGE_CLASS`, compression/JIT/page-cache and rate-limit pins are dropped |
| `/var/lib/setup.sh/explicit-options.conf` | moved to `/tmp`; MariaDB/Valkey/ES sizes come from the memory plan |
| tuning environment | `SETUP_TCP_CC`, `SETUP_QDISC`, `SETUP_STORAGE_CLASS`, `SETUP_PHP_WORKERS_PER_CPU`, `SETUP_BROTLI_LEVEL`, `SETUP_NGINX_COMPRESSION`, `SETUP_MARIADB_IO_CAPACITY` unset for the run and reported |

Feature choices still apply: `NODE_MAJOR`, `PHP_EXT_EXTRA`, WordPress/Chevereto
cache and security toggles, `CONFIG_*` source knobs.

| Preserved (never moved or edited) | Where |
|---|---|
| extra PHP `.ini` files, extra FPM pools, nginx `custom.d/*.conf` | `/etc/php`, `/etc/nginx/custom.d` |
| third-party sysctl drop-ins/units | `/etc/sysctl.d`, `/etc/systemd/system` |
| application config (`wp-config.php`, XF `config.php`, `.env`) | `/var/www` |

Third-party sysctl files stay but cannot win: `setup-sysctl-final.timer` runs
`setup-sysctl-final.service` 90 s after boot (after `multi-user.target`, a
hand-written `tcp-bbr.service`, `rc.local` or provider agents) to re-apply
`/etc/sysctl.conf` and the qdisc/congestion control. `--purge basic` removes
both units.

Verify a host after the run:

```bash
# optimize report: "## Tuning drift" lists live-vs-profile mismatches and
# every non-managed file that still defines a managed key
sudo bash setup.sh --diagnostics
# then search the diagnostics log
grep -A40 'tuning override sources and live drift' /path/to/diagnostics.log
```

The audit is read-only; "non-managed files that still define a managed
sysctl" is informational (the managed profile wins at boot).

Fleet rollout: `tools/fleet-update.sh` runs one host end to end
(packages are left to `--optimize`, which pauses the sites while MariaDB is
upgraded; snapd guard; free-space check; timestamped backup of the old checkout;
verified tarball extraction; dry run and real run with separate logs, the
real run as transient unit `setup-fleet-optimize` so a dropped SSH session
cannot stop it; reboot notice). Switches: `REF=`, `SKIP_APT=1`
(leave snapd alone), `SKIP_APT=0` (upgrade the packages first, as before
1.22.100; not with MariaDB on the host),
`DRY_RUN_ONLY=1`, `FORCE_SNAPD_PURGE=1`, `REBOOT=1`, `MIN_FREE_MB=` (default
6144, min 2048), `DETACH=0`.

```bash
scp tools/fleet-update.sh root@web1:/root/
ssh root@web1 'bash /root/fleet-update.sh'
```

## `--upgrade-php=X.Y`

Switches PHP to another series in place, newer or older: any series from 8.1
on, newest X.Y.Z release, never an RC. 8.0 and older are refused before any
change. 8.1 (end of life) builds with the newest OpenSSL 3.x. If the
extension set does not compile for the series, the build fails and nothing
changes.

| Option | Effect |
|---|---|
| `--upgrade-php=X.Y` | target series (e.g. `8.6`) |
| `--dry-run` | print the plan, extension set and application check; change nothing |

Standalone (not with install flags, `--optimize`, `--purge`,
`--diagnostics`, `--restart-all` or `--domain`). Refused below the 4 GB
class and on a 1.21-state host.

| Step | What happens |
|---|---|
| 1. Application check | finds WordPress, XenForo and Chevereto roots (below `/var/www` and in vhosts, including Redis-selecting object-cache drop-ins and XF `config.php`); stops before any change if a site would lose a required extension, unless `SETUP_PHP_ALLOW_MISSING_EXT=1` |
| 2. Build | builds X.Y (FPM, CLI) with the current extension set while the old version serves |
| 3. Layout | `/etc/php/X.Y` from current pools (listen lines kept), operator `conf.d` fragments and managed settings, `php.ini`, `php-fpm.conf`, unit, tmpfiles; `php-fpm -t` must pass clean before anything stops |
| 4. Handover | old unit stops, X.Y starts on the same socket(s) (about a second without PHP); active marker, `/usr/local/bin/php`, `/usr/bin/php` switched; tuner runs, nginx reloads |
| 5. Verify | unit, every pool listener, `php-fpm -t` without warnings, OPcache in FPM and CLI, HTTP probe of every PHP vhost that answered before. A hard failure rolls back `/etc/php` and `/etc/nginx` (restored only if `nginx -t` accepts it; the switched tree stays in the upgrade's state directory) |
| 6. Keep one rollback | previous version disabled (not masked), build and `/etc/php` tree kept: `--upgrade-php=OLD` switches back, rebuilding only if stale. Older versions are retired |

Report: `/var/log/setup-php-upgrade-<timestamp>.md`. After a switch, and
after a rebuild of the current series (1.22.60), PGO is queued for 5
minutes later and BOLT about an hour later (`SETUP_PHP_RETUNE_AFTER_UPGRADE=0`
leaves both to the next `--optimize`).  A configuration file it
could not write ends `--upgrade-php` with status 1. Only PHP and services on its socket are touched.

## Manual follow-ups (never automated)

setup.sh never rewrites application files and **never alters application
schemas** (no `ALTER TABLE`, indexes or data changes); that is the operator's
call, with the vendor's upgrade path in mind. Worth doing by hand:

- **XFMG gallery count (XenForo + XenForo Media Gallery).** The gallery
  index's `COUNT(*)` on `xf_mg_media_item` is a full table scan per member
  view. In a maintenance window:

  ```sql
  ALTER TABLE xf_mg_media_item
    ADD INDEX mg_count_cover (media_state, album_state, category_id),
    ALGORITHM=INPLACE, LOCK=NONE;
  ```
- **XenForo media widgets and job runner.** Disable the Members online /
  Trending / Featured forum-list widgets and set *Options > Performance > Job
  run trigger* to server-based (with the managed `xf:run-jobs` crontab
  entry). ACP settings: setup.sh only reports them.
- **A shop add-on that filters the thread list.** A DragonByte-style shop
  add-on can add a full `xf_thread` scan (`LEFT JOIN <shop>_thread_ban`) and
  a `SELECT xf_user.* WHERE is_banned = 0 AND user_state = 'valid'` to every
  member index view. Fix it in the add-on or its ACP widget, or index its ban
  table by hand.
## Hardware profile

Inputs: effective CPUs and RAM (cgroup-aware), storage class of the data
directory (NVMe / SSD / HDD), host class (`dedi`/`vps`).

| Area | Rule |
|---|---|
| PHP-FPM | `pm = static`; `pm.max_children` = CPUs x blocking factor (1.0 local DB on flash, 1.5 shared/virtual CPU or remote DB, 2.0 HDD), bounded by RAM; hand-sized pools are normalised to it. `pm.max_requests = threads x 1024`, `listen.backlog` = 128 per worker on a Unix socket (requests past it get 502 at once, 1.22.77), `request_terminate_timeout 300s`, slow log 10 s, `rlimit_files 524288`; unit `LimitNOFILE=524288`, `UMask=0027`, `KillSignal=SIGQUIT`. `opcache.max_accelerated_files` = PHP files in vhost roots x 1.5 (16384..128256), written as PHP's prime (32531, 65407 or 130987; 130987 if no root). `memory_limit`, OPcache, JIT and realpath sizes from one RAM profile (shared with the dry run) |
| MariaDB | pool = live data +5% (min 128 MB, shrunk online); io_capacity by disk x host; thread pool; connections from the PHP pool; table caches from connections; Aria cache `clamp(RAM/128, 16, 256) MB`. Non-pool memory (log buffer, Aria cache, 32 MB key buffer, `thread_pool_size` x (2.5 MB + `tmp_table_size`/2)) comes from the room PHP leaves, never from PHP workers; if short, `tmp_table_size`/`max_heap_table_size` are capped (16 MB steps, min 16 MB), the rest is reported and stays in the 20% OS margin |
| Elasticsearch | heap = store/4 (512 MB..25% RAM..31 GB); `node.processors` = CPUs; search threads cpus/2 (max 16), write cpus/4 (max 8); `xpack.ml.enabled: false` |
| Valkey | maxmemory = 2 x peak use (min 128 MB, at least peak +20% when the plan is tight; set online); fresh install with nothing to measure: `clamp(RAM/64, 128 MB, 1 GB)`; maxclients from the PHP pool; io-threads 1 (fixed) |
| nginx | `worker_processes` = **2/3 of CPUs** (`worker_cpu_affinity auto` commented out, with the reason, under a CPU quota, a reduced cpuset or multiple NUMA nodes); `worker_connections = clamp(cpus x 2048, 8192, 65535)`, `worker_rlimit_nofile = clamp(cpus x 8192, 65536, 524288)` (VPS: 1024/4096 per core); **no PHP upstream keepalive** (an idle FastCGI connection pins a worker); `open_file_cache max = clamp(RAM_MB x 8, 10000, 200000)` within `rlimit - connections`; FastCGI buffers and cache zones by RAM; cache disk budget 50% RAM nginx-only, 30% with PHP, 25% full stack, max half the cache filesystem's free space, never below a populated cache's live size; a zone no vhost or include uses (and that holds no objects) gets only 64M on disk and an 8m key zone, so the budget goes to the zones in use (1.22.60; a zone named by a variable keeps the even split); `directio 16m` (4m on HDD); Brotli 2 and gzip 4 (3 on 1-2 CPUs), fixed |
| Kernel / PHP | with 4 GB+ and PHP: `vm.nr_hugepages = (OPcache MB + JIT MB + 1)/2 + 8` (8..512) and `opcache.huge_code_pages=1`; booked in the memory plan |
| Kernel | `somaxconn`/SYN backlog `cpus x 4096` (VPS 2048, max 65536); conntrack `RAM_MB x 16` (VPS 8); `tcp_rmem`/`tcp_wmem` default 85 KB <4 GB, 128 KB <16 GB, else 256 KB; `netdev_budget 600/8000 us` (dedicated, 8+ CPUs); `vm.dirty_background_bytes = clamp(RAM/100, 64 MB, 512 MB)`, `vm.dirty_bytes` 4x (less on HDD); `vm.min_free_kbytes` 1% RAM (floor 66 MB; <4 GB: 16 MB or the kernel's own figure for huge pages, 22 MB per memory zone up to 5% of RAM; 256 MB cap); `vm.swappiness` 1 (HDD 10); `kernel.shmmax = min(1 GiB, RAM/4)`; `ip_local_reserved_ports` = 3306, 6379, 8000, 8001, 9000, 9200, 9300 and the sshd ports (ephemeral 1024-65535); BBR + fq (a NIC not on fq yet is reported and switches at reboot); `tcp_notsent_lowat` 16384; 1M-nofile PAM limits. `ip_forward`/`forwarding = 0` is skipped on forwarding hosts (bridge, Docker/LXD, WireGuard/Tailscale); IPv6 `autoconf`/`accept_ra = 0` on hosts using router advertisements |
| File descriptors | each unit's `LimitNOFILE` is sized with the service's own limit: nginx `worker_connections x 2 + open_file_cache + 64` (≥ `worker_rlimit_nofile`), PHP `rlimit_files 524288`, Valkey `maxclients + 32`, MariaDB `open_files_limit` as `mariadbd` computes it (min 524288), Elasticsearch 65535; rounded up to a power of two, floor 524288 (nginx, PHP, Valkey) / 1048576 (MariaDB, Elasticsearch), capped at `fs.nr_open` when above the floor. `fs.file-max` = RAM_MB x 1024 (1M..10M) or the units' sum if larger; `fs.nr_open` the same, ≥ 2x the largest unit. Not written when the system value is already higher (stock Ubuntu). Verify block lists each unit |
| Host | swap RAM/2, 1..8 GiB (VPS 4); CPU governor on dedicated hardware only (previous one kept for `--purge`; a leftover `cpufrequtils` package whose whole configuration is `GOVERNOR="performance"` is removed, any other configuration keeps it); THP `madvise`; `fstrim.timer` on flash; per-disk scheduler/readahead: NVMe `none`, flash `mq-deadline`/128k, HDD `mq-deadline`/1024k; flash md/dm arrays readahead 128k; HDD arrays, loop and zram untouched; rules re-triggered only for non-empty whole disks |

### Environment variables

- **Persisted** to `/etc/default/setup-tuning` (honoured by later
  `--optimize`): `SETUP_XF_JOB_CRON`, `SETUP_CF_SELF_SIGNED`,
  `SETUP_PHP_OPCACHE_FILE_OVERRIDE`, `SETUP_MARIADB_QUERY_CACHE`,
  `--php ext=` (`PHP_EXT_EXTRA`), XenForo gzip choice.
- **One-run**: all other `SETUP_*`; pass again to re-apply.
- **Tuning variables** are ignored with a warning; the profile comes from the
  hardware ([Profile pins and tuning overrides](#profile-pins-and-tuning-overrides)).

Feature choices:

| Variable | Values | Effect |
|---|---|---|
| `SETUP_XF_JOB_CRON` | `0\|1` | managed XenForo job-runner cron entry |
| `SETUP_XF_MEMBER_GZIP` | `nginx\|xenforo` | who compresses XenForo pages for logged-in visitors (default `nginx`) |
| `SETUP_CF_SELF_SIGNED` | `0\|1` | Cloudflare-proxied vhosts use the self-signed origin cert, certbot retired; saved as `CF_SELF_SIGNED` |
| `SETUP_SSL_REJECT_UNKNOWN_SNI` | `auto\|0\|1` | catch-all HTTPS refuses unknown/missing SNI (`ssl_reject_handshake on`). `auto` (default): off while a vhost trusts a non-Cloudflare proxy (`set_real_ip_from`), else 502s. Use `1` once every proxy sends SNI (`proxy_ssl_server_name on; proxy_ssl_name $host;`). Read from `SSL_REJECT_UNKNOWN_SNI` |
| `SETUP_NODE_MAJOR` | major | Node.js major for `--others nodejs` |
| `SETUP_NODE_ALLOW_MAJOR_UPGRADE` | `1` | allow a one-off Node.js major switch |
| `SETUP_UFW_SSH_LIMIT` | `0\|1` | `1` (default): `ufw limit` on SSH (6 new connections/30 s/address); `0`: plain `ufw allow` |
| `SETUP_PHP_OPCACHE_FILE_OVERRIDE` | `0\|1` | default `1`: `opcache.enable_file_override = 1`; saved as `PHP_OPCACHE_FILE_OVERRIDE` |
| `SETUP_MARIADB_QUERY_CACHE` | `0\|off\|no\|false`, `1\|on\|yes\|true` (any case; empty = `1`; else refused) | default `1`: query cache on; `0`: `query_cache_size = 0` / `query_cache_type = 0`; saved as `MARIADB_QUERY_CACHE` |
| `SETUP_ANUBIS` | same as above | default `0`; `1` enables the Anubis challenge; saved as `ANUBIS`; `--nginx anubis=` / `--optimize anubis=` win |
| `SETUP_OPTIMIZE_APT` | `0` | skip this `--optimize` run's OS package step (update, upgrade, dist-upgrade, autoremove --purge, autoclean, clean); not saved |
| `SETUP_WP_DB_SPLIT` | `0` | keep a WordPress `DB_USER` with global privileges |
| `SETUP_WP_ALLOW_FILE_MODS` | `1` | keep WordPress plugin installs enabled |
| `SETUP_WP_GUEST_CACHE` | `0` | keep the WordPress guest-cache include off |
| `SETUP_CHEV_GUEST_CACHE` | `1\|0` | force the Chevereto guest cache on/off |
| `SETUP_PURGE_MALWARE` | `1` | delete known webshells instead of quarantining |
| `SETUP_DOMAIN_OPTIMIZE` | `0` | skip the tuning pass after `--domain` |
| `SETUP_SERVICE_WATCHDOG` | `0\|1` | service watchdog (default on, below); `0` removes it (saved as `SERVICE_WATCHDOG`); `SETUP_SERVICE_WATCHDOG_HANG=0` (saved as `SERVICE_WATCHDOG_HANG`) keeps down restarts, disables hang restarts |
| `CONFIG_REPO_URL`, `CONFIG_REPO_REF`, `CONFIG_SOURCE_DIR` | URL, git ref (default: the pinned commit), local directory | nginx configuration tree source |
| `MYSQLBACKUP_REPO_URL`, `MYSQLBACKUP_REPO_REF`, `MYSQLBACKUP_SOURCE_DIR` | URL, git ref (default: the pinned commit), local directory | MariaDB backup utility source |
| `SETUP_STATE_DIR` | directory | private state dir for tests and image builds |

**Service watchdog** (installed by `--basic`/`--optimize`; `--purge` removes
it with the last service):

- Drop-in `zz-setup-watchdog.conf` sets `Restart=on-abnormal` (crash, OOM
  kill; not a clean exit 1 from the CPU gate or `nginx -t`) on nginx, every
  `phpX.Y-fpm`, `mariadb` and `elasticsearch` unless the unit has its own
  `Restart=` (MariaDB keeps `Restart=on-abort`).
- `setup-service-watchdog.timer` (30 s) restarts an enabled nginx, PHP-FPM,
  Valkey, MariaDB or Elasticsearch unit `failed` (or never started) for 60 s; `activating` never counts as down.
- Hang check: one 10 s probe per active unit (Valkey `PING`, `mariadb-admin
  --protocol=socket ping`, curl to Elasticsearch `/` and nginx
  `https://127.0.0.1/`, FastCGI `ping.path = /setup-fpm-ping`, added by `--optimize`, unreachable via nginx). Any answer
  is alive; only refused/no answer fails, and not while the cgroup is busy
  (2% of a core or 1 MB/s I/O). Restart after 3 failures (~90 s) for
  nginx/PHP-FPM/Valkey, 5 (~150 s) for MariaDB/Elasticsearch, never within
  600 s of start.
- Max 3 restarts per unit per hour (`journalctl -t setup-watchdog`; a probe failure and its recovery logged once each). Units
  stopped with `systemctl stop` stay down (except nginx/PHP-FPM a killed
  setup.sh left paused, `/run/setup-watchdog/<unit>.paused`; with the watchdog off,
  `setup-web-resume.service` starts those); idle while setup.sh or a build runs, and after a failed
  CPU-change rebuild until a successful `--optimize` or a reboot.

Builds (one-run):

| Variable | Values | Effect |
|---|---|---|
| `SETUP_PHP_ALLOW_MISSING_EXT` | `1` | accept losing an extension a detected app uses that the build cannot provide (install, `--upgrade-php`) |
| `SETUP_BUILD_MIRROR` | `off` or URL | disable the setup-build-sources mirror or use a fork |
| `SETUP_BUILD_JOBS` | number | parallel jobs (default min(CPUs, (MemAvailable - 1 GB) / 1.2 GB)) |
| `SETUP_BUILD_MAX_FILE_GB` | GB | largest file a build may write (default 20, `ulimit -f`) |
| `SETUP_NGINX_BUILD_BOLT`, `SETUP_PHP_BUILD_BOLT`, `SETUP_VALKEY_BUILD_BOLT` | `0` | skip that BOLT pass |
| `SETUP_BOLT_MIN_FREE_MB` | MB | default `4096`: a BOLT pass starts only with this much free on the build directory's filesystem (and `SETUP_BUILD_MIN_ROOT_MB`, default 2048, on `/`); else "BOLT skipped: low disk" and the next run retries. perf, perf2bolt and llvm-bolt run at nice 19, idle I/O class, `oom_score_adj` 900 and a file-size limit (1.22.60) |
| `SETUP_PHP_BUILD_PGO` | `0` (default `1`) | skip PHP's PGO pass for this run (`SETUP_PHP_PGO=0` turns PGO off for good) |
| `SETUP_MEM_TOTAL_MB` | MB | fake RAM for `--dry-run` and unit tests only |

Ignored and reported by install and `--optimize`:

| Variable | Would set |
|---|---|
| `SETUP_TCP_CC`, `SETUP_QDISC` | congestion control / qdisc (profile: BBR + fq) |
| `SETUP_STORAGE_CLASS` | `nvme\|ssd\|hdd` pin |
| `SETUP_PHP_WORKERS_PER_CPU` | PHP-FPM workers per CPU |
| `SETUP_BROTLI_LEVEL` | dynamic Brotli level |
| `SETUP_NGINX_COMPRESSION` | 0 = managed compression off |
| `SETUP_MARIADB_IO_CAPACITY` | `innodb_io_capacity`/`_max` |

## `--diagnostics`, `--restart-all`, `--purge`

| Command | What it does |
|---|---|
| `--diagnostics` | read-only; writes mode-600 `diagnostics.log` beside `setup.sh` (credentials redacted): hardware, network, sysctls, units, service config and stats, `builds` (build.info, CPU match, timers, logs), slow/error logs, ownership, UFW, SSH, cron, packages, effective FPM OPcache/JIT, Valkey `INFO`, CPU driver/EPP/boost, NIC IRQs/irqbalance, `LimitNOFILE` vs service limits, certificate `notAfter`. `--optimize` reports end with a **Verify** block (nginx/TLS library, PHP and JIT, Valkey version/io-threads/maxmemory policy/RDB save/TCP port, the fd plan vs `fs.file-max`, a note when every queue interrupt of a multi-queue NIC is pinned to one CPU on dedicated 4+ CPU hosts) and a **Certificates** block (warns on certs ending within 21 days, or self-signed, on vhosts not proven behind Cloudflare) |
| `--restart-all [--dry-run]` | fixes `/var/www` log ownership; stops nginx and PHP-FPM; restarts Valkey, Centrifugo (waits `/health`), Elasticsearch (waits HTTP), MariaDB (waits `SELECT 1`); starts PHP-FPM and nginx. Only active units; `--dry-run` prints the plan |
| `--purge [TARGET...]` | stops/disables services and their cron entries; removes source builds (nginx, PHP, Valkey) and Centrifugo's binary, includes and config.php blocks. Never deletes packages, databases, certificates, config or logs; reports files it cannot restore; no domain purge |

Run logs (`setup_<timestamp>-<pid>.log`) and `diagnostics.log` go to the
`sudo` caller (`SUDO_UID`), mode 600.

`--purge` targets (combinable; none = all):

| Target | Effect |
|---|---|
| `all` | every target below |
| `basic` | restores hostname (`127.0.1.1` line only), timezone, DNS, written sysctls, limits, previous CPU governor, `unattended-upgrades` file/state, UFW state. SSH rules and `/swapfile` stay |
| `nginx` | removes unit, build, `/var/cache/setup-nginx-build`, `/usr/local/sbin/nginx`, tmpfiles, build units, `*_temp` dirs in `/var/cache/nginx`; `nginx-build.sh restore` re-enables commented directives. `/etc/nginx`, logs, vhost caches, `/var/backups/setup-1.22` stay |
| `php [ver=X]` | removes unit, build, links (one version with `ver=X`); `/var/cache/setup-php-build` with the last one. `/etc/php`, logs, sessions stay |
| `mariadb` | stops and disables MariaDB |
| `valkey` | removes unit, build, links, build units, `/var/cache/setup-valkey-build`. `/etc/valkey`, `/var/lib/valkey` stay |
| `centrifugo` | removes unit, binaries, `/usr/local/bin/centrifugo`, includes, config.php blocks (runs first in `all`). `/etc/centrifugo` (secrets), `/etc/default/centrifugo`, credentials file, user, `/var/cache/setup-centrifugo` stay |
| `elastic` | stops and disables Elasticsearch |
| `others` | disables `smartmontools` and `sysstat` |

With the last build go the CPU-change unit, build lock and
LLVM toolchain (with its apt.llvm.org source). Purged packages leave the apt
pin, so the packaged version can be installed by hand.

## Idempotency

Re-runs are safe: current APT steps are no-ops; managed blocks (crontab,
`50-server.cnf`, `elasticsearch.yml`, `valkey.conf`, ini/pool files) are
replaced, never duplicated; `--basic` alone regenerates installed services'
cron entries; repos and keys are re-verified; current builds are not rebuilt;
`--domain` keeps existing vhosts and databases; an unchanged `--optimize`
restarts nothing.

## Embedded payloads

Embedded and test-verified: `sysctl.conf`, Elastic/NodeSource keys,
`configs/tools/mysqltuner.pl.gz`; nginx.org key fingerprints are pinned in
`tools/build-common.sh`. Downloaded: nginx config, `mysqlbackup`, Cloudflare
IP ranges, build sources.

## Testing

| Path | Purpose |
|---|---|
| `tests/test-tuning.sh` | unit tests (no root), including `tests/unit/t-*.sh` (e.g. `t-centrifugo.sh`) |
| `tests/test-dry-run-matrix.sh` | every flag, app type, purge mode and invalid input via `--dry-run` |
| CI | both above, `shellcheck`, `tools/check-public-ips.sh` |
| `tests/stress-site/` | synthetic site `stress.invalid` (`setup-stress-site.sh`); load: `run-stress.sh` (local `wrk`), `run-stress-remote.sh TARGET_IP DOMAIN` (`oha` + `collect-metrics.sh`), `bench-one.sh`, `loopback-tiers.sh`, `route-survey.sh`, `bench-slap.sh`; sweeps (restore the pool): `jit-sweep.sh`, `fpm-sweep.sh` + `set-fpm.sh`, `sweep-php.sh jit\|fpm\|stock`; apps: `deploy-three-apps.sh`, `exercise-apps.sh`, `compat-php.sh`; security: `security-probe.sh`, `guest-cache-cookie-test.sh`. Results: `RESULTS.md`, `AUDIT-20261210-1.22.58.md` |
| `tests/deploy-audit/` | `host-manifest.sh`, `state-snapshot.sh` (diff hosts/config), `restore-baseline.sh` + `compare-manifest.sh` (reset a test host) |
| `tests/bench-php-matrix/` | XenForo 2.3.13 PHP 8.1-8.6 harness: `install-php-series.sh`, `deploy-xf.sh` (`PLAIN=1`), `install-addons.sh`, `seed-xf.sh`, `bench-xf-php-series.sh`, `bench-thread-tiers.sh` |

Login/registration/password-reset POSTs and nginx 403/404s are rate-limited
per address (loopback exempt); remote load generators only hit this on
missing or denied URLs.

## Production checklist

- **TLS:** self-signed certs suit Cloudflare "Full"; for direct TLS use an
  external ACME client. The Cloudflare real-IP list
  (`http.d/cloudflare.conf`, daily via `scripts/cloudflare.sh`) is automatic,
  so the login limiter keys on the visitor.  A vhost that lists its own
  front proxy (`set_real_ip_from`) loses that list; `--optimize` adds
  `include http.d/cloudflare_ranges_conf;` after its lines when its header
  is CF-Connecting-IP or non-recursive X-Forwarded-For, and reports the
  rest (1.22.61).
- **No HTTP/3:** nginx is built without it (Cloudflare uses TCP to origins).
  Nothing listens on UDP 443; `--basic` opens only 80/tcp and 443/tcp, replacing any-protocol rules.
  `--nginx`/`--optimize` delete `include h5bp/tls/http3.conf;` and comment
  out `listen ... quic`, `http3*`/`quic_*` and `add_header Alt-Svc` lines
  (`# setup.sh: HTTP/3 removed (1.22.47): `) only if `nginx -t` passes;
  otherwise the report names the files.
- **PHP:** one pool and user per tenant, `open_basedir` in the pool (never via
  `fastcgi_param`); extend `disable_functions` where no app needs process execution.
- **MariaDB:** per-app users without `GRANT OPTION`; `flush_log_at_trx_commit=1`
  for critical data (a later-sorting drop-in, see the MariaDB section; default 2 can lose ~1 s on an OS crash); TLS, UFW source
  rules and per-client accounts for remote access; off-site encrypted,
  tested backups; binlogs for point-in-time recovery; replicas at scale.
- **Valkey:** socket only (`port 0`); an RDB snapshot at every clean stop keeps sessions across
  clean restarts (not crashes). Size `--valkey ram=` for sessions plus cache
  (`allkeys-lru` may evict them; never `volatile-*`, which evicts session
  keys first). Separate AOF instance for queues/locks; ACLs per app.
- **Elasticsearch:** never expose 9200/9300 without X-Pack security and TLS;
  external snapshots; dedicated node as traffic grows.
- **Host:** keys-only SSH, fail2ban or provider protection, monitoring, log
  shipping, alerts on 5xx/p99/disk/memory; remove `stress.invalid` and test data.
- **Builds:** keep 6 GB free on `/var/cache` and 2 GB on `/`; never delete
  `/var/cache/setup-*-build` (needed offline for CPU-change rebuilds).
- **Scale:** CDN/edge cache, FastCGI microcache, object cache, DB tuning and
  replicas, search cluster, then load-balanced web nodes with shared
  sessions and storage.

## Troubleshooting

| Symptom | Fix |
|---|---|
| Source build failed | log in `/usr/local/lib/setup-*/logs/`; nothing activated. Fix disk/network/pinned version (`*-build.conf`) and re-run |
| Build refuses: no space | needs 6 GB on the build cache filesystem and 2 GB on `/` |
| nginx/PHP-FPM/Valkey down after hardware change or VM migration | by design: waiting for the native rebuild. Watch `journalctl -u setup-build-cpu -f`; check `status` of each build tool or `--diagnostics` `builds`. After two failed attempts in one boot the chain gives up: run `--optimize` (nothing retries on its own) |
| "too little traffic, BOLT skipped" | not an error; next `--optimize` under traffic applies BOLT |
| Line prefixed `# setup-nginx-build-off: ` | module not built (e.g. `sub_filter`, `limit_conn`); `nginx-build.sh restore` restores it |
| `--php ext=NAME`: "cannot compile this extension" | not in the buildable list (shown); libraries outside the recipe (e.g. xsl) unsupported; imagick builds ImageMagick from source |
| `--php`/`--valkey`/`--mariadb`/`--elastic`/PHP `--domain` refused for RAM | under the 4 GB class (`MemTotal` < 3500 MB): nginx only |
| "This host is still in a setup.sh 1.21 state" | unfinished 1.21.x migration (reason in brackets: migration, `policy-rc.d`, 1.21 build trigger, Angie, or packaged PHP-FPM/valkey-server/redis-server next to Sury PHP or `/etc/angie`). Run setup.sh v1.22.35 `--optimize` first ([Upgrading from 1.21.x](#upgrading-from-121x)). Hosts never on 1.21 are not refused |
| "a packaged angie is serving" | remove the distribution Angie package first |
| "PHP X.Y is already installed and --php only performs a first installation" | use `--upgrade-php=X.Y` (keeps extensions and pools); `--php ver=X` never replaces a version |
| Cron `php` fails right after a CPU change | the CLI rebuilds with FPM; works when the chain finishes |
| "Installation of system tables failed" (MariaDB) | Ubuntu 26.04 AppArmor; override is added. After an interrupted install run `--purge --mariadb` and re-run |
| `smartd could not be enabled` | no SMART disk (VMs); warning only |
| `429` on logins behind a proxy | enable real-IP (`/etc/nginx/scripts/cloudflare.sh`, `cloudflare.conf`); tune `http.d/limit_req.conf`, `h5bp/limit_req/*.conf` |
| `429` on XenForo search/contact | `POST /search/search` and `POST /misc/contact` share the login limiter (20/min after a burst of 10); GET searches (`/search/search?keywords=...`, `/search/member`, `/search/N/older`, also as `index.php?search/search` or `_xfRoute=`) have their own bucket at that rate; `/search/N/` and other GETs unlimited. Needs real-IP behind Cloudflare |
| `429` instead of `403`/`404` | `h5bp/errors/limit_req_errors.conf`: after 10 denials or 10 missing files (separate buckets), 20/min each per address (IPv6 /64; loopback exempt). Pages with >~10 missing images hit it. Needs real-IP behind a proxy. PHP 404s not counted |
| `524` behind Cloudflare on long admin jobs | Cloudflare waits 100 s (below Enterprise), PHP up to 300 s; the job usually finished. Use CLI/cron (`php cmd.php`, WP-CLI) or a DNS-only admin host name |
| PHP-FPM slow log full of queued requests | timer starts at accept; check `listen queue` in `/fpm-status.php`, add workers or cache |
| "upstream prematurely closed connection" in a load test | worker recycling or FPM reload; use `pm.max_requests = 0` when benchmarking |
| `--domain`: nginx or MariaDB missing | install the stack first or combine flags |
| SSH "Connection refused" after rapid connections | `ufw limit` (6/30 s per address; retries extend it). Wait 1-2 min, reuse a connection (`ssh -M -S … -o ControlPersist=1h`) or use `SETUP_UFW_SSH_LIMIT=0`. See `ufw status numbered` |

## Files and state

| Path | Purpose |
|---|---|
| `/run/setup.sh.lock`, `/tmp/setup-optimize.*` | run lock; `--optimize` rollback backups |
| `/var/lib/setup.sh/` | `--purge basic` originals, UFW/swap state, package markers, `explicit-options.conf` (moved to `/tmp` by `--optimize`) |
| `/var/lib/setup.sh/migrate-1.22`, `/var/log/setup-migrate-1.22.log` | 1.21 migration history (read by the 1.21-state check) |
| `/var/backups/setup-1.22/` | build, distro-nginx, migration backups (0700, never deleted) |
| `/etc/default/setup-tuning` | host facts and feature choices (`NODE_MAJOR`, `PHP_EXT_EXTRA`, ...); tuning pins cleared each run |
| `/usr/local/lib/setup-nginx/` | `sbin/nginx` (+ `nginx.lto`, `nginx.prev`), `build/build.info`, `staging/`, `html/`, `logs/`, `nginx-build.sh`, `nginx-build.conf` |
| `/usr/local/lib/setup-php/` | `X.Y/sbin/php-fpm`, `X.Y/bin/php`, `X.Y/build.info` (`pgo=` 0 due, 1 applied, off, `skipped:<noapp\|nonginx\|memory\|disk\|noanswer\|interrupted\|thin>`, `failed:<stage>`; plus `pgo_why`, `pgo_tries`, `pgo_funcs`, `pgo_apps`, `pgo_requests`, `pgo_profile`, `pgo_built`, `pgo_cli=plain`), `X.Y/pgo.profdata` (active PGO profile, 0600, removed with a plain build), `X.Y/exts.want`, `logs/` (last 5 `pgo-X.Y-*.log`), `php-build.sh`, `php-pgo.sh`, `php-build.conf` |
| `/usr/local/lib/setup-centrifugo/` | `bin/centrifugo-<V>`, `centrifugo` link, `prev`, `build.info`, `prev.info`, `restart-pending`, `logs/`, `centrifugo-build.sh`, `centrifugo-build.conf`, `hold-ports.pl`, `active-b` (the second process is the active one); downloads in `/var/cache/setup-centrifugo` |
| `/etc/centrifugo/secrets.env`, `config.json`, `/etc/default/centrifugo`, `/root/centrifugo-credentials.txt`, `/etc/systemd/system/centrifugo.service`, `centrifugo-b.service`, `centrifugo-ports.service` | secrets (0600), config (0640 root:centrifugo), overrides, ACP values (0600), unit |
| `/usr/local/lib/setup-valkey/` | `bin/`, `lto/`, `build.info`, `prev/`, `logs/`, `valkey-build.sh`, `valkey-build.conf` |
| `/var/cache/setup-nginx-build`, `setup-php-build`, `setup-valkey-build` | sources for offline CPU-change rebuilds; keep |
| `/etc/systemd/system/nginx.service`, `phpX.Y-fpm.service`, `valkey-server.service` | service units |
| `setup-build-cpu.service`, `setup-nginx-build.service`, `setup-php-build@X.Y.service`, `setup-valkey-build.service` | build units (no update timer since 1.22.73); `/run/setup-build.lock` serialises them |
| `/etc/tmpfiles.d/setup-nginx.conf`, `setup-php.conf` | nginx temp/log dirs; `/run/php`, session dirs |
| `/etc/apt/preferences.d/setup-source-builds` | pins packaged nginx and Valkey out (plus replaced packages, PHP included, on migrated hosts) |
| `/etc/nginx/` | `conf.d/<domain>.conf`, `ssl/<domain>/`, `http.d/zz-setup-*.conf` |
| `/home/nginx_cache*`, `/home/xf_proxy_cache`, `/home/proxy_cache*` | nginx caches |
| `/etc/php/<ver>/fpm/conf.d/zz-setup-optimize.ini`, `custom_dan.ini`, `pool.d/www.conf`, `/etc/php/setup-active` | PHP tuning; active version |
| `/etc/mysql/mariadb.conf.d/50-server.cnf`, `99-setup-optimize.cnf` | MariaDB base and hardware profile |
| `/etc/valkey/valkey.conf`, `/run/valkey/valkey.sock` | Valkey |
| `/etc/elasticsearch/elasticsearch.yml`, `jvm.options.d/zz-setup-optimize.options` | Elasticsearch |
| `/etc/systemd/system/<unit>.service.d/limits.conf` | fd/memlock drop-ins (MariaDB, Elasticsearch) |
| `/etc/sysctl.d/90-setup-network.conf`, `/etc/security/limits.d/99-setup.conf`, `/etc/udev/rules.d/60-setup-io.rules`, `setup-io-tuning.service` | OS profile |
| `/var/www/logs/<service>/` | all service logs (`/etc/logrotate.d/setup-logs`, which also rotates `/var/www/error.log`, `/var/www/*/*error.log` and `/var/www/*/access.log`); a PHP-FPM pool's own slow log elsewhere: `/etc/logrotate.d/setup-php-fpm-slow` |
| `/usr/local/bin/mysqlbkup.sh`, `/etc/mysqlbkup.cnf`, `/root/mysqltuner.pl` | cron helpers, tools |
| `/var/log/setup-optimize-*.md`, `/var/log/setup-php-upgrade-*.md`, `diagnostics.log`, `setup_*.log` | reports and logs |

Credentials never enter the repository; the MariaDB password lives only in
`/etc/mysqlbkup.cnf` on the host. `--basic` changes hostname, resolver,
sysctls, limits, firewall and timezone: test on a disposable server first.
