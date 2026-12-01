# Full-stack stress test reports

One section per audit cycle, newest first.  The per-cycle reports, raw
manifests and run logs these sections cite (`AUDIT-*.md`,
`*-MANIFEST.txt`, `FINAL-*`, `TUNING-*`,
`cycle-*/`, `tests/deploy-audit/RESTORE-*`, `tests/upgrade-php/`) were
removed from the tree on 2026-11-19 to keep the repository lean; every one
is still in git history, for example
`git show 84b0db5:tests/stress-site/AUDIT-20261117-1.21.30.md`.  The current
cycle report is `AUDIT-20261201-1.22.41.md`.

## 1.22.41 — Xeon E-2236 (2026-12-01)

Full report: `AUDIT-20261201-1.22.41.md`.  XenForo 2.3.14 only (seeded: 20k
users, 10k threads, 100k posts, XFES on Elasticsearch), PHP 8.5.13, BOLTed
builds, clock pinned at 3.6 GHz, 3 rounds with rotated arm order.

- **Tengine trim filter: not shipped.**  Member pages 7-10 % smaller after
  gzip/Brotli, but every PHP-rendered tier -1.6 to -3.0 % (ranges apart);
  cached pages are reachable only with XenForo's gzip off (-86 to -94 %).
- **Defaults held:** 12 PHP-FPM workers (18/24: -1 to -5 %), tracing JIT
  64 MB (function -11 to -14 %, 128 MB -3 %), 8 nginx workers (12: -5 %
  cached), MariaDB pool-of-threads (per connection -2.5 to -4.5 %).
- **1.22.40 -> 1.22.41** (nginx tree only on the request path):

  | Tier | 1.22.40 | 1.22.41 | p99 |
  |---|---:|---:|---|
  | guest home (cached, 5 rounds) | 143,978 | 144,993 (+0.7 %) | 0.78 -> 0.79 ms |
  | guest thread (cached, 5 rounds) | 112,113 | 111,151 (-0.9 %) | 1.02 -> 1.08 ms |
  | guest home (uncached) | 395 | 396 (+0.3 %) | 319 -> 325 ms |
  | guest thread (uncached) | 401 | 399 (-0.5 %) | 312 -> 315 ms |
  | member home | 352 | 353 (+0.3 %) | 389 -> 386 ms |
  | member thread | 307 | 306 (-0.3 %) | 451 -> 432 ms |

- Suites (test host): test-tuning 0 fail, dry-run matrix 281 pass 0 fail;
  guest-cache cookie test 60/0 and security probe 36/0 (XenForo).  Fresh
  install 12 min 34 s, a repeat `--optimize` changes nothing (21 s, same
  MainPIDs).

## 1.22.39 (2026-11-30)

Live rollout of 1.22.38 `--optimize` to all 20 managed hosts (four batches
of 4-6 hosts, lowest risk first): 20 SUCCESS, 0 errors, 0 warnings in the
run logs; the query cache now on every MariaDB (10.11 and 11.8, all applied
online) and automatic updates off everywhere; every site 200 through its
front proxy.  Only one host restarted anything: its buffer-pool target
needed more than the startup maximum of a server started before
`innodb_buffer_pool_size_max` was written (one-time; about 6 s with the
web tier paused).  The same host retried BOLT on every run (perf "Failure
to open any events"), fixed here, as is the misleading "Applied buffer
pool online" line.

Suites (normal user, test host): test-tuning 3,944 pass, 0 fail, 1 skip;
dry-run matrix 296 pass, 0 fail; t-build-bolt 62 pass.  Live check: the
query cache switched off and on again by `--optimize` (only online keys
changed) reported no "Applied buffer pool" line, same MariaDB MainPID.

## 1.22.38 (2026-11-30)

Behaviour change, no benchmark: automatic updates are off by default
(`AUTO_UPDATES=0`).  unattended-upgrades is disabled by `--basic`,
`--optimize` and `--domain`, and `setup-build-refresh.timer` installs no
newer release (it only retries a failed CPU-change rebuild), unless
`/etc/default/setup-tuning` holds `AUTO_UPDATES=1`; no request path,
build or tuning value changes.

Upgrade test on the Xeon E-2236 (fresh 1.22.37 full stack, then 1.22.38
`--optimize`): unattended-upgrades enabled -> disabled, Periodic values
1 -> 0, the refresh timer stays enabled; nginx, PHP, MariaDB, Valkey and
Elasticsearch MainPIDs unchanged and the compiled binaries byte-identical
(no rebuild, no restart); a second run changes nothing; the refresh run by
hand logs that only a failed CPU-change rebuild is retried and touches
nothing; `auto_updates=on` enables both and a plain `--optimize` keeps it;
`auto_updates=off` disables them again.

Suites (normal user, test host): test-tuning 3,938 pass, 0 fail, 1 skip;
dry-run matrix 296 pass, 0 fail; unit suites 0 failures (t-auto-updates
122).

## 1.22.37 (2026-11-30)

Code removal only, no benchmark: the one-time 1.21 PHP extension leftover
removal (`php_ext_prune_leftovers`, `php_ext_drop_settle`, the
`PHP_EXT_DROP` carry-over filter) is gone; no build input changes on any
live host (none had `PHP_EXT_DROP`).  Stale `PHP_EXT_PRUNED`/`PHP_EXT_DROP`
lines are cleared by the next `--optimize` profile reset.

Suites on the test host (normal user, bare host): test-tuning 3,794 pass,
0 fail, 4 skip (no PHP installed); dry-run matrix 282 pass, 0 fail; unit
suites 0 failures (t-php-build 407).

## 1.22.36 — Xeon E-2236 (2026-11-30)

Full report: `AUDIT-20261130-1.22.36.md`.  XenForo only (seeded: 20k
users, 10k threads, 100k posts, XFES on Elasticsearch), PHP 8.5.13,
MariaDB 11.8.

- **MariaDB query cache on by default** (64 MB arm: +9.6-11.2 % on the
  uncached and member tiers; +9.2-11.9 % with a writer posting 2
  replies/s; +7.5-10.3 % at 48 workers, 200 connections and the writer).
  1.22.35 -> 1.22.36 on the same host and data (median of 5):

  | Tier | 1.22.35 | 1.22.36 | p99 |
  |---|---:|---:|---|
  | guest home (cached) | 116,271 | 115,673 (noise) | 1.02 -> 1.00 ms |
  | guest home (uncached) | 368 | 407 (+10.6 %) | 344 -> 326 ms |
  | guest thread (uncached) | 385 | 419 (+8.8 %) | 352 -> 298 ms |
  | member home | 329 | 364 (+10.6 %) | 410 -> 380 ms |
  | member thread | 298 | 325 (+9.1 %) | 471 -> 400 ms |

- Live enable verified on MariaDB 10.11.14 too (the first live
  `--optimize` with 1.22.36: OFF -> ON, 56 MB, same MainPID, no service
  restarted); the throughput numbers are from 11.8.
- The 1.21 migration and its leftovers removed (about 14,200 lines);
  fresh-install and `--optimize` parity with 1.22.35 apart from the query
  cache.  A read-only check of all 22 live hosts passed the new 1.21-state
  guard.

## 1.22.35 — live migration follow-up (2026-11-30)

- A 1.22 migration of a live XenForo origin (Angie, Sury PHP 8.5 and a
  `valkey-server` package without persistence, sessions in Valkey) with
  1.22.34: nginx and PHP switched with no gap and 117k Valkey keys were
  carried, but a 20 ms PING probe saw three Valkey restarts (cutover 1.1 s,
  the run's BOLT 0.1 s, the queued post-migration BOLT pass 0.1 s) and an
  uncached probe through the front proxy saw one 500 at each of the last
  two (2 at the cutover).  The third restart was redundant: the queued pass
  BOLTed binaries the run had just BOLTed.  1.22.35 reads `bolt=` under the
  build lock when the pass runs and skips them (unit tests in
  `tests/unit/t-migrate.sh`, removed with the migration in 1.22.36,
  including the pass waking during the run's own BOLT).

## 1.22.34 — Xeon E-2236 (2026-11-30)

Full report: `AUDIT-20261130-1.22.34.md`.  XenForo only (seeded: 20k
users, 10k threads, 100k posts, XFES on Elasticsearch), PHP 8.5.13.

- **Valkey restarts per `--optimize`** (20 ms PING probe, under load):

  | Pending | 1.22.33 | 1.22.34 |
  |---|---|---|
  | BOLT | 1 (0.209 s down) | 1 (0.243 s) |
  | BOLT + configuration | 2 (0.455 s) | 1 (0.200 s) |
  | new build + BOLT + configuration | 3 (0.697 s) | 1 (0.223 s) |

  Fresh install: 1 start + 2 restarts -> 1 start; `--optimize` right
  after it changes nothing.  No keys lost in any run.
- **No regression:** 1.22.34 and 1.22.33 measure the same on the same
  host state (member home 323-324, member thread 295-297, guest home
  uncached 361-362, cached 113-117k req/s); 1.22.33's `--optimize` on the
  1.22.34 state changes 0 files.  A 1.5-2.4 % gap to the cycle's first
  baseline is host-state drift (shown by that cross-run).
- Suites: test-tuning 4,767/0 (1 HUP skip), dry-run matrix 313/0,
  t-valkey 348/0.  Security probes: every XenForo and host row passes.
  PHP 8.5: XenForo production 0 deprecations.
- The cycle started on a drifted host with no baseline manifest; the
  pristine package set was rebuilt from `dpkg.log` (695 + kernel 6).

## 1.22.5 — Xeon E-2236 (2026-11-27)

Full report: `AUDIT-20261127-1.22.5.md`.  XenForo only; an option at least
2 % faster on a tier with none slower became the default.

- **New defaults:** nginx on AWS-LC (cached +2-5 %, nginx RSS -22-27 %), PHP on
  mimalloc (uncached +3.3-3.8 %, PHP-FPM RSS halved), dynamic Brotli level
  1 (uncached +4.2-4.7 %, responses about 16 % larger), kernel
  `mitigations=off`.
- **Before/after** (1.22.4 x3 vs 1.22.5 x2, interleaved, each applied by
  `--optimize` and a reboot; req/s: the mean of each arm's 5-round median):

  | Tier | 1.22.4 | 1.22.5 | Δ | p99 |
  |---|---:|---:|---:|---|
  | XF guest home (cached) | 121,862 | 160,848 | +32.0 % | 0.90 -> 0.77 ms |
  | XF guest home (uncached) | 545 | 657 | +20.6 % | 207 -> 172 ms |
  | XF guest thread (uncached) | 379 | 442 | +16.7 % | 338 -> 282 ms |
  | XF member home | 487 | 593 | +21.7 % | 242 -> 194 ms |
  | XF member thread | 290 | 339 | +16.9 % | 467 -> 402 ms |

  PHP-FPM RSS under load 641 -> 322 MB, nginx 224 -> 187 MB.
- **Found by the before/after:** the renamed 1.22.4 PHP library cache
  kept its old path in `.pc`/`.la` files and every 1.22.5 PHP build failed
  on an updated host; fixed before release.

## 1.22.4 — AMD EPYC 4245P, Ubuntu 24.04 and 26.04 (2026-11-26)

Full report: `AUDIT-20261126-1.22.4.md`.  First AMD host (Zen 5, 6C/12T,
32 GB, bare metal); the 1.21.71 deb-package stack migrated by `--optimize`
on 24.04, then again after an in-place upgrade to 26.04.

- **AMD:** clang 23 builds for `znver5`; BOLT profiles from AMD LbrExtV2
  (nginx 991, PHP 2,515, Valkey 398 functions).  Defaults on this host:
  tracing JIT 64 MB, 12 PHP workers (one per thread), 8 nginx workers (two
  thirds).
- **Chevereto session GC in requests** (1.22.0-1.22.3) cost the member
  explore tier half its throughput (2,220 -> ~1,100 req/s, p99 48 -> 457-753
  ms) and uncached guests ~20 %: now a timer.  Sessions in Valkey: 9,466
  req/s on member explore.
- **Before/after, Ubuntu 26.04** (req/s medians, 5 rounds):

  | Tier | Angie + Sury | source builds | Δ |
  |---|---:|---:|---:|
  | WP guest home (cached) | 362,529 | 378,834 | +4.5 % |
  | XF guest thread (cached) | 498,524 | 535,104 | +7.3 % |
  | Chev guest image (cached) | 524,983 | 560,326 | +6.7 % |
  | WP member home | 320 | 350 | +9.4 % |
  | XF member home | 1,040 | 1,135 | +9.1 % |
  | XF member thread | 636 | 632 | tie |
  | Chev guest home (uncached) | 3,578 | 4,238 | +18.4 % |
  | Chev member explore | 1,979 | 2,165 | +9.4 % |

- Also fixed: RDSEED in the CPU fingerprint (Zen 5 erratum), `--purge`
  refused on 24.04, cloud-init reverting the hostname, colliding BOLT
  passes, `apt-mark hold` against `apt-daily`.

## 1.22.3 — Xeon E-2236 + KVM replicas (2026-11-26)

Full report: `AUDIT-20261126-1.22.3.md`.  Replicas of deb-package hosts
built with the 1.21.71 installer, then migrated by `--optimize`.

- **Migration matrix:** Sury PHP 8.1, 8.2, 8.4, 8.6 (26.04 guests), 8.3 on
  Ubuntu 24.04 (Valkey 7.2 package), 8.5 plus a running 8.3 on bare metal,
  and a 2 vCPU/3.8 GB Angie-only proxy.  Every host migrated; 8.6 with
  Chevereto or a XenForo Redis cache is refused (phpredis has no 8.6
  release) and keeps Sury.  Functional walk 0 failures, security 78/78,
  cookie 109/109, zero segfaults after each migration.
- **Bugs the runs found:** cron ran Sury's CLI without extensions between
  cutover and purge; Valkey did not build on 24.04 (glibc 2.39 `sprintf`
  macro); a 495/61 MB OPcache/JIT pair (8 GB hosts) crashed PHP 8.1 workers
  and stopped 8.6; a reload whose master died was reported as OK.
- **Before/after the migration** (bare metal, PHP 8.5, `wrk -c100`, 5
  rounds, req/s medians):

  | Tier | Angie + Sury | source builds | Δ |
  |---|---:|---:|---:|
  | WP guest home (cached) | 99,561 | 113,001 | +13.5 % |
  | XF guest thread (cached) | 128,373 | 153,066 | +19.2 % |
  | Chev guest explore (cached) | 135,272 | 154,370 | +14.1 % |
  | WP member home | 141 | 152 | +7.8 % |
  | XF member home | 448 | 492 | +9.8 % |
  | Chev guest home (uncached) | 1,668 | 1,894 | +13.5 % |

  XF member thread, WP member post and Chevereto member explore tie within
  the spread.

## 1.22.2 — Xeon E-2236 (2026-11-26)

Full report: `AUDIT-20261126-1.22.2.md`.  Clock pinned at 3.6 GHz, 5
rotated rounds, medians; mitigations off.

- **XenForo on PHP 8.1-8.6** (plain nginx + PHP-FPM + MariaDB, same clang
  build and 27 extensions per arm, `wrk -c100`, req/s):

  | PHP | guest cached | guest uncached | member home | member thread |
  |---|---:|---:|---:|---:|
  | 8.1.34 | 135,658 | 343 | 308 | 319 |
  | 8.2.36 | 135,739 | 364 | 326 | 335 |
  | 8.3.37 | 135,855 | 362 | 325 | 333 |
  | 8.4.28 | 135,813 | 363 | 326 | 334 |
  | 8.5.13 | 135,786 | 380 | 336 | 342 |
  | 8.6.0 | 135,884 | 381 | 336 | 344 |

  8.5/8.6 +7 to +11 % over 8.1 on PHP-rendered pages; 8.2-8.4 tie at
  +4 to +6 %; spreads under 1.6 %.
- **TLS libraries** (nginx 1.31.10, nginx CPU ms per full handshake,
  ECDSA + X25519MLKEM768): OpenSSL 3.5.9 0.517, OpenSSL 4.1.0 0.482,
  AWS-LC 5.15.0 0.253.  Keep-alive and bulk throughput tie (client-bound
  at ~3.8-4.1 GB/s).
- **kTLS** (OpenSSL 4.1): at `tcp_notsent_lowat=16384`, kTLS `sendfile()`
  stalls.
- **Suites:** see the CHANGELOG entry.

## 1.22.1 — Xeon E-2236 (2026-11-26)

- **Change:** gzip_static and brotli_static removed from the nginx build,
  along with the static-asset precompression job.
- **Upgrade from 1.22.0:** a host with an operator vhost using both
  directives took one `--optimize` (133 s).
  - nginx was rebuilt with the Brotli filter only.
  - The vhost lines were commented out with the marker and reported.
  - nginx stayed active, `nginx -t` passes, and responses are compressed
    with `br` and `gzip`.
  - A second `--optimize` passed with no further changes.
- **Fresh install:** 89 s.  A vhost added after activation is also
  commented out by `--optimize` (fixed in this release).
- **Fix found by the test:** the filter-only ngx_brotli build needs
  `filter/deps`.
- **Suites:** see the CHANGELOG entry.

## 1.22.0 — Xeon E-2236 (2026-11-25)

Pair: `server-configs-nginx` 1.7.0 (branch `nginx`).  Details:
`AUDIT-20261125-1.22.0.md`.

- **Source-only nginx, PHP and Valkey** (new): nginx replaces Angie; no
  Angie, Sury PHP or valkey-server packages.  Why nginx (1.21.71, both
  compiled the same way, identical files): cached pages +0.5 to +1.5 %,
  PHP pages tie.
- **Fresh install** (`--basic --nginx --php ver=8.5 --mariadb --valkey
  --elastic --others all`): 10 min 15 s including building nginx 1.31.10,
  PHP 8.5.13 and Valkey 9.2.0 with LLVM 23.  `--optimize` under load
  BOLTed all three (nginx by in-place upgrade, no restart); a second
  `--optimize` found every build current.  No `Server` or `X-Powered-By`
  header; no "nginx" on the 404 page.
- **Migration of a 1.21.71 host** (Angie, Sury PHP 8.5, valkey-server
  package, three apps, an Angie ACME vhost, an `auth_basic`/`sub_filter`
  vhost; 1.21 suites 76/76 and 105/105 before): PHP and Valkey moved in the
  first run.  The nginx part found three bugs (a package file scanned as
  the operator's, a strict catch-all comparison, no retry by a fixed
  release); Angie kept serving each time.  After the fixes: Angie purged,
  `/etc/angie` in `/var/backups/setup-1.22`, ACME vhost on the self-signed
  certificate (200), `auth_basic` 401/200, `sub_filter` commented out, no
  Angie/PHP/Valkey packages left (valkey `rc` only), every extension Sury
  had loaded kept.  Reboot: all units active and enabled, every site 200.
- **`--upgrade-php`:**
  - **8.6:** the build failed safely (igbinary 3.2.16 does not compile on
    8.6), 8.5 kept serving, and the log stayed at 427 KB.
  - **8.0:** refused before anything changed.
  - **Down to 8.4, 8.3, 8.2 and 8.1:** each built and served, in 162-316 s.
    8.1 builds with OpenSSL 3.6.5.
  - **Back to 8.5:** 38 s from the kept build.
  - **Suites:** 78/78, 105/105 and 0 functional failures on 8.2-8.5.
  - **8.1 and Chevereto:** Chevereto 4.5 needs PHP 8.2, so that switch is
    now refused up front.
  - **Bugs found and fixed:** two link bugs (GNU ld instead of lld) in 8.4
    and older, the OpenSSL 4 incompatibility of 8.1, and an after-switch
    check that never reached PHP.
- **Fix:** BOLT on an idle server reported an error; now "too little
  traffic, BOLT skipped".
- Suites (final tree): unit 2,797 pass (0 fail, 1 skipped), dry runs 290,
  ShellCheck clean; fresh install and migrated
  host each: security 78/78, cookie 105/105, functional 0 failures.

## 1.21.71 — Xeon E-2236 (2026-11-25)

Pair: `server-configs-nginx` 1.6.61.  Details: `AUDIT-20261125-1.21.71.md`.
Mitigations off (operator request, test host only).

- **`--source=all|angie,php,valkey|none`** (new) through `setup.sh --optimize`
  under load: all three builds made and BOLTed in 25 minutes; each links
  only glibc (Angie also libcrypt for `auth_basic`, Valkey libgcc_s).  A
  plain `--optimize` kept all three; `--source=none` removed them.
- **Compiled Valkey** 9.2.0 + BOLT vs the 9.0.6 package: pipelined GET / SET
  +3.1 / +2.6 %, single requests 0 to +1.5 %.  The first prototype was
  32-41 % *slower*: `CFLAGS=` on make's command line built the bundled
  jemalloc and Lua unoptimised (9,430 instructions per request against
  6,152 for the package; 5,926 fixed).
- **Security:** BOLT's `-use-gnu-stack` removed `PT_GNU_STACK`, giving the
  BOLTed php-fpm and Angie (1.21.69/70) an executable stack; fixed and
  checked, recipes bumped.
- **PHP flags:** shipped LTO + BOLT vs the package +9.4 / +8.4 / +6.5 /
  +6.9 / +11.3 % (XenForo thread / home, WordPress home / post, Chevereto
  uncached).
- **nginx vs Angie**, both compiled the same way, identical files: nginx
  +0.5 to +1.5 % on cached pages, tie on PHP pages.
- **Not compiled:** Elasticsearch (ES 9 refuses a trimmed module set).
- **Auto-commented directives:** a test vhost's `sub_filter` (multi-line),
  `sub_filter_once`, `limit_conn` and `limit_conn_zone` were commented out
  on activation and restored byte for byte on `--source=none`;
  `auth_basic` answered 401/200 on the build; the login limiter answered
  429 from the 12th fast attempt.
- Suites: unit 1,721, dry runs 235; on the three builds through `setup.sh`:
  security 78/78, cookie 105/105, functional 0 failures.

## 1.21.70 — Xeon E-2236 (2026-11-25)

Pair: `server-configs-nginx` 1.6.60.  Details: `AUDIT-20261125-1.21.70.md`.
Mitigations off (operator request, test host only).

- **Compiled Angie** (`SETUP_ANGIE_BUILD=clang`, new): installed through
  `setup.sh --optimize` with BOLT, vs the package, 5 rotated rounds: cached
  WordPress home / post +12.4 / +11.5 %, XenForo thread / home +6.6 / +4.4 %,
  Chevereto image / explore +6.1 / +2.2 %; member and uncached pages
  unchanged.  Before BOLT: +3.6 to +6.1 %.
- **Compression:** Angie CPU per XenForo member page, gzip 1.19 ms
  (package) → 0.94 ms (zlib-ng, -21 %); Brotli 1.91 → 1.82 ms.  PHP with
  zlib-ng: uncached Chevereto +7.3 % (PHP gzips those pages).
- **Compiled php-fpm hardened** (stack protector, stack-clash, FORTIFY=3,
  CET, full RELRO were missing since 1.21.68): cost 0.5-2 % before BOLT.
  Hardened LTO + BOLT vs the package: XenForo thread / home +10.6 / +6.8 %,
  WordPress +6.5 %, Chevereto uncached +3.8 %.
- php-fpm links only libc and libm (libsystemd replaced by an `sd_notify`
  implementation); BOLTed binary 48.4 MB stripped (1.21.69: 60.4 MB
  unstripped).  A static glibc built from source was measured and dropped: it
  cannot load Ubuntu's NSS modules (workers abort switching to www-data).
- Suites: unit 1,681, dry runs 227; on both builds through `setup.sh`:
  security 78/78, cookie 105/105, functional 0 failures.

## 1.21.69 — Xeon E-2236 (2026-11-24)

Pair: `server-configs-nginx` 1.6.59.  Details: `AUDIT-20261124-1.21.69.md`.
Mitigations off (operator request, test host only).

- **One compiled php-fpm, from source** (`SETUP_PHP_BUILD=clang`): vs the
  package, XenForo member thread / home +11.0 % / +10.1 %, WordPress member
  home +7.9 %, Chevereto uncached +5.9 %, ahead of 1.21.68's clang build
  (+8.9 / +8.0 / +6.5 / +4.4 %) on every tier and every round.  Root cause of
  the earlier gap: ICU (intl) made the from-source binary 102 MB with 4.5x the
  data-TLB misses; without it the binary is 60 MB and links only glibc and
  libsystemd.
- Every download has a second source (project site, then GitHub or a second
  official mirror; LLVM falls back to its GitHub release).
- Suites: 1,651 unit checks, 227 dry runs; on the BOLTed build through
  `setup.sh --optimize`: security 78/78, cookie 105/105, functional 0
  failures; plain `--optimize` reports the build current; `=package` removes
  it cleanly.

## 1.21.68 — Xeon E-2236 (2026-11-24)

Pair: `server-configs-nginx` 1.6.59.  Details: `AUDIT-20261124-1.21.68.md`.
Mitigations off (operator request, test host only).

- **Compiled php-fpm** (primary focus), fresh install with WordPress,
  XenForo and Chevereto, 5 rotated rounds at 3.6 GHz, vs the package
  (Sury): XenForo member thread/home `clang` (Sury's core and extensions,
  LLVM 23 ThinLTO + BOLT) +5.8 % / +6.0 %; Chevereto uncached home
  +8.1 %; WordPress member home -5.0 % (bimodal); cached pages unchanged.
  With a XenForo-only BOLT profile on the 20k-user forum the drop-in
  reached +10 %.
- **php-fpm modules:** only what the three applications need (14 shared
  extensions disabled for php-fpm; the CLI keeps them).  Chevereto runs on
  GD; imagick is no longer installed.
- Suites: install 2:11 / 0 warnings, 1,651 unit checks, 227 dry runs,
  security 76/76 and 78/78, cookie 105/105, functional 0 failures on every
  build.  Restore: 696 packages plus upstream drift (kernel 7.0.0-44).

## 1.21.67 — Xeon E-2236 (2026-11-24)

Pair: `server-configs-nginx` 1.6.58.  Details: `AUDIT-20261124-1.21.67.md`.
Mitigations off (operator request, test host only).

- **OpenLiteSpeed + LSCache (XenForo):** the LSCache add-on's documented
  rules show members the cached guest page; the harness adds a
  `cache-vary` on the session cookies.
- **Security (1.6.58):** a Cookie with a control character bypasses every
  guest cache (it stored a page under the guest key on the old tree); the
  XenForo proxy cache never stores 403/429; the login limiter counts IPv6
  per /64.
- **Robustness:** `--optimize` reaches Valkey on its socket; the closing
  pass of `--domain` runs in the main process (signal-safe, `set -e`
  active) and keeps the same run's explicit sizes; MariaDB applies a
  `max_connections` change online; `--upgrade-php` runs its post-Angie
  refresh; `--purge` restores `/etc/hosts` byte for byte (the drift open since
  1.21.64 came from cloud-init rewriting the file after the rename);
  `--purge elastic` removes its sysctl drop-in.
- Baseline (Sury, standard data, 3 runs): WP cached 98.1k / 93.3k, XF cached
  136.7k / 126.3k, Chevereto cached 131.2k / 130.3k req/s; WP member 141 /
  133, XF member 448 / 251, Chevereto uncached 1,488, member 506.
- Suites: install 2:09 / 0 warnings, 1,595 unit checks, 227 dry runs,
  security 74/74, cookie 98/98, functional 0 unexpected, `--optimize` x2
  3,016 facts (4 lines: the pool following live data), `--upgrade-php` 8.6
  with a HUP mid-install and back.  Restore: 696 -> 696 packages, 0 `/etc`
  changes (after removing the one byte the pre-fix purge left; root cause
  fixed and reproduced).

## 1.21.66 — Xeon E-2236 (2026-11-23)

Pair: `server-configs-nginx` 1.6.57.  Details: `AUDIT-20261123-1.21.66.md`.
Mitigations off (operator request, test host only).

- **Harness fix:** the source builds since 1.21.64 had no zlib, so PHP's
  page gzip (WordPress and Chevereto) never ran on them; the harness now
  builds with `--with-zlib --with-sodium` and checks cache parity.
- **Security:** the XenForo proxy cache gained the unknown-cookie
  default-deny (a member page could be stored for guests); the catch-all
  refuses unknown SNI over QUIC; compressed SQL dumps are denied at any
  depth.  Tree A/B: every cached tier inside its spread, Angie CPU per hit
  unchanged.
- **Robustness:** an interrupted `--upgrade-php` rolls back; a rollback
  restarts FPM on the restored tree (it used to leave every site at 502);
  auto swap never switches the live file off first; a MariaDB install
  restores its config when the restart fails; the Valkey install pings its
  own socket; two running FPM versions share the planned pool.
- Baseline (Sury, 3 runs): WP cached 93.6k, XF cached 136.7k / 125.8k,
  Chevereto cached 130.5k / 129.7k req/s; WP member 140 / 133, XF member
  452 / 241, Chevereto uncached 1,467, member 504.
- Suites: install 2:07 / 0 warnings, 1,533 unit checks, 227 dry runs,
  security 73/73, cookie 86/86, functional 0 unexpected, `--optimize` x2
  0 of 3,043 facts, `--upgrade-php` 8.6 1:04 / 8.5 1:05.  Restore: 696 ->
  696 packages, 0 `/etc` changes (after a one-byte `/etc/hosts` fix; open
  item).

## 1.21.65 — Xeon E-2236 (2026-11-23)

Pair: `server-configs-nginx` 1.6.56.  Details: `AUDIT-20261123-1.21.64.md`,
section 7 (follow-up).

- redis 6.3.0 and imagick 3.8.1 built from source on PHP 8.5; igbinary
  3.2.16 does not compile on 8.5.  Harness in `tests/bench-php-matrix/`.

## 1.21.64 — Xeon E-2236 (2026-11-23)

Pair: `server-configs-nginx` 1.6.56.  Details: `AUDIT-20261123-1.21.64.md`.
Mitigations off (operator request, test host only).

- **Per-app PHP maximum re-verified**: WordPress 8.6, XenForo 8.5
  (production pages run on 8.6, but XenForo debug mode 500s on every page
  and two bundled vendor files still do not parse), Chevereto 8.6.  The
  `--upgrade-php` round trip carried 14 extensions with 0 skipped.
- Suites: install 3:24 / 0 warnings, 1,496 unit checks, 227 dry runs,
  security 67/67, cookie 86/86, functional 0 unexpected, `--optimize` x2
  0 of 3,285 facts.  Restore: 696 → 696 packages, 0 `/etc` changes.

## 1.21.63 — Xeon E-2236 (2026-11-23)

Pair: `server-configs-nginx` 1.6.56.  Details: `AUDIT-20261123-1.21.63.md`.
Mitigations off (operator request, test host only).

- **XenForo member pages compressed by Angie, not by XenForo** (primary
  focus).  `perf`: libz was 12 % of all PHP-FPM CPU on a member thread
  (XenForo gzips uncached pages at level 9); the 1.21.36 handover lived only
  in a `src/config.php` block written by `--optimize`.  The uncached handler
  now gives PHP an empty `Accept-Encoding` (install and `--optimize` alike).
  Pinned 3.6 GHz, 3 rotated rounds: member home 473 -> 497 req/s (+5.1 %),
  thread 261 -> 285 (+9.2 %), PHP 41.6 -> 34.7 ms per thread page, p99
  566 -> 503 ms; all other tiers inside the spread.
- **Zend heap on THP** (`USE_ZEND_ALLOC_HUGE_PAGES=1`) hangs the pool
  under load.
- **Method:** turbo is power-limited (PL2 112 W -> PL1 80 W, 4.5 -> 4.1 GHz
  mid-run) and PHP CPU per request follows the clock 1:1, which faked a
  +16-27 % "restart effect".  `set-clock.sh` pins the ceiling;
  `loopback-tiers.sh` prints per-service ms/request and the clock.
- Suites: install 2:36 / 0 warnings, 1,496 unit checks, 227 dry runs,
  security 67/67, cookie 86/86, functional 0 unexpected, `--optimize` x2
  0 of 3,034 facts.  Restore: 696 -> 696 packages, 0 `/etc` files added,
  removed or changed after the reboot (`restore-baseline.sh` now also removes
  the `--basic swap=` file, which `--purge` keeps by design).

## 1.21.62 — Xeon E-2236 (2026-11-23)

Pair: `server-configs-nginx` 1.6.55.  Details: `AUDIT-20261123-1.21.62.md`.

- **Anubis removed** (primary focus).  The optional Go bot filter, its TLS
  terminator generator, static-asset shadow, njs pass-cookie check and unit
  are deleted: 2,4xx lines with tests and documentation.  `anubis=…` and
  `SETUP_ANUBIS` now fail with an explanation, `setup.sh` refuses to run on a
  host that still carries the generated files, and `tools/remove-anubis.sh`
  migrates such a host (restore vhosts, reload, then stop/disable).
- **Cloudflare TLS is no longer suppressed** by that integration: the
  self-signed origin certificate, `real_ip` and certbot retirement now apply
  to every certbot vhost.
- **Zero regex `if` left in the Angie tree.**  Chevereto's front-controller
  redirect (`$request_uri ~ "^/index\.php…"`) is now the string comparison
  `$request_uri = "$uri$is_args$args"`, which identifies a direct hit and
  never a `try_files` redirect.  The remaining 14 `if`s are 0/1 variable
  tests a map cannot express.
- **Dead `http.d/referer_map.conf` deleted**, Anubis alternatives and
  `unix:` peers dropped from three maps.
- Measurements (3 passes per tree, same host, mitigations on): guest-cache
  tiers unchanged within the spread.  WordPress home 89,091 -> 89,737
  (+0.7 %), XenForo thread 121,844 -> 126,955, Chevereto explore 130,967 ->
  130,662; alternating A/B on the one changed path 141,765 -> 141,535
  (−0.2 %, ±0.6 % spread).  Angie CPU per cached request 0.086 / 0.058 /
  0.060 ms in both trees.
- Suites: 1,489 unit checks, 227 dry runs, security 67/67, cookie 86/86,
  functional 0 unexpected, install 3:09 / 0 warnings.

## 1.21.61 — Xeon E-2236 (2026-11-23)

Pair: `server-configs-nginx` 1.6.54.  Details: `AUDIT-20261123-1.21.61.md`.

- **Guest caches default-deny unknown cookies.**  The WordPress, XenForo,
  Chevereto and Flarum caches bypassed only a fixed session-cookie list and
  stored any other cookie's page for every guest.  `$guest_cookie_unlisted`
  (one PCRE pass, none without a Cookie header) accepts only page-neutral
  cookies; every app decision and `*_no_cache` line consumes it.
  Cookie suite 86/86.
- **MariaDB install rolls back a rejected configuration**, `opt_backup` fails
  closed instead of leaving a partial snapshot, every shipped cache path sets
  `min_free=512m` (Chevereto zone default 512 MiB), and the README now says
  which `SETUP_*` choices are persisted.
- Suites: 1,612 unit checks, 227 dry runs, security 67/67, cookie 86/86,
  functional 0 unexpected, `--optimize` x2 0 of 3,076 facts, `--diagnostics`
  and `--restart-all` clean.  Restore: 696 -> 696
  packages, 0 `/etc` files added or removed.

## 1.21.60 — Xeon E-2236 (2026-11-23)

Pair: `server-configs-nginx` 1.6.53.  Details: `AUDIT-20261123-1.21.60.md`.

- **Fresh installs no longer fail at swap.**  `/swapfile.new` was activated
  and then renamed, which Linux refuses for active swap; `--basic` failed
  and skipped sysctl, limits, cron and UFW.  Release -> rename-aside ->
  rename-in -> `swapon` -> rollback, with a 64 MiB validation floor.
- **Forwarded headers are trusted only from a local/declared proxy.**  A
  direct client could set `X-Forwarded-Host/-Proto/-For` and `X-Real-IP`
  for PHP (cache poisoning, spoofed allowlists).  Verified with a probe from
  the public address and from loopback.
- **`--optimize` keeps an adopted Elasticsearch `http.host` bind**, and
  `SETUP_CF_SELF_SIGNED=0` is now persisted as the README promises.
  Persisted tuning values are shell-quoted (`%q`).
- **Media/headers:** Chevereto `/images/` no longer disables `sendfile` or
  sends a second `Cache-Control`; Flarum/XenForo keep XFO, CORS and the
  security set; XenForo's `/proxy.php` cache no longer stores one-shot
  queries.
- Suites: 1,593 unit checks, 227 dry runs, security 67/67, cookie 80/80,
  functional 0 unexpected, `--optimize` x2 0 of 3,048 facts, PHP 8.5 -> 8.6
  -> 8.5 clean.  Restore: 696 -> 696 packages, 0 `/etc` files added or
  removed after the reboot (4 shadow-backup files changed by the OLS
  `lsadm` account removal; active account files match).

## 1.21.59 follow-up — Xeon E-2236 (2026-11-23)

Pair: `server-configs-nginx` 1.6.52.  Details: `AUDIT-20261123-1.21.59.md`.

- No packaged PHP Brotli extension (Sury: zstd and lz4 only); XenForo
  2.3.13 hard-codes gzip level 9.
- `deflate` / `gzip;q=0` were not a leak (Angie honoured `Vary`), but the
  same `Vary` split the guest cache per exact header: one XenForo thread
  stored three times.  Caches now ignore `Vary` and the application is
  given exactly the key's encoding: every gzip-capable header shares one
  entry (2 files per page: gzip, plain).  Storage guards: a body that does
  not match its key, or a response that varies on more than
  Accept-Encoding, is never stored.  Cached tiers unchanged.
- zstd removed (Cloudflare asks origins for `br, gzip` only): `--optimize`
  moves the 1.21.58 stanzas away and, after the reload, purges
  `angie-module-zstd`.  Adversarial review: 4 findings, all fixed.
- 1,582 unit checks, 225 dry runs, security 67/67, cookie 80/80,
  functional 0 unexpected, `--optimize` x2 0 of 3,032 facts.
  Restore: 696 -> 696 packages, 0 `/etc` files added, removed or changed.


## 1.21.58 compression cycle — Xeon E-2236 (2026-11-22)

Pair: `server-configs-nginx` 1.6.51.  Details: `AUDIT-20261122-1.21.58.md`.

- gzip vs Brotli vs zstd per tier, encodings interleaved round by round
  (back-to-back blocks favoured the first encoding by up to 24 % on this CPU).
- Static assets precompressed by default (`.br` Brotli 11 + `.gz`), rotated
  A/B: XenForo core JS 2.1k -> 62.8k req/s (Angie 3.9 -> 0.11 ms/req,
  54.6 -> 46.4 KB), WordPress CSS 4.3k -> 93k, jQuery 3.6k -> 82k.
- Dynamic responses: zstd 3 for clients that offer it (loaded after Brotli,
  or Brotli answers everyone), Brotli 4 for Cloudflare/Safari, gzip last.
  XenForo member thread: Brotli 4 18.3 KB at 2.1 ms vs zstd 3 19.4 KB at
  0.84 ms, 379 -> 404 req/s.
- Guest cache keeps the stored gzip body; WordPress/Chevereto store level 6
  instead of 4 (-5 % bytes per hit).  A stored Brotli page would be 14-22 %
  smaller but needs a PHP Brotli extension (none packaged).
- Security: member pages stored for guests via a folded cookie name
  (`xf.session`, reproduced and fixed in both repositories); `--optimize`
  stripping two XenForo cache guards; `gzip;q=0`; an edge proxy dropping an
  origin’s lockdown; password files reset to 0644.  21 audit findings
  upheld by two independent reviewers each, all fixed with tests.
- Zero-error cycle: install 2:13 / 0 warnings, install -> --optimize 0 of 3,030 facts, --optimize x2 0 of 3,034,
  1,554 unit checks, 225 dry runs, security 67/67, cookie 67/67, functional
  0 unexpected, 0 PHP 8.5 diagnostics.  PHP 8.6 now has redis, igbinary
  and imagick: `--upgrade-php` 8.5 -> 8.6 -> 8.5 clean (1:52 each); WordPress
  and Chevereto run on 8.6, XenForo 2.3.13 stays on 8.5 (debug mode 500s,
  Braintree and laminas-mail do not compile on 8.6).  Restore: 696 -> 696
  packages, 0 `/etc` files added or removed after the reboot.


## 1.21.50 audit cycle — Xeon E-2236 (2026-11-20)

Pair: `server-configs-nginx` 1.6.50.  Details: `AUDIT-20261120-1.21.50.md`.

- certbot retirement (1.21.48) never ran on fleet hosts: the consumer scan
  found the project's own checkout, a `server-configs-nginx` checkout and
  run logs under `/root`.  Fixed and verified live (certbot purged).
- A full `volatile-*` Valkey cache no longer grows maxmemory 20% per run;
  wildcard server names are no longer glob-expanded.
- PHP-FPM stops with SIGQUIT: 12 MariaDB "Aborted connection" warnings per
  restart -> 0, same 244 ms restart.
- Zero-error cycle: install 2:22 / 0 warnings, parity 0 of 3,029 facts,
  1,326 unit checks, 225 dry runs, security 65/65, cookie 62/62, 0 PHP
  diagnostics on 8.5 and 8.4, `--upgrade-php` 8.5 -> 8.4 -> 8.5 clean.
- Stock-kernel tiers: WP guest 93k, XF guest 99k, Chevereto cached 130k,
  XF member 258, WP member 169 req/s.

## 1.21.36 performance cycle — Xeon E-2236 (2026-11-20)

Pair: `server-configs-nginx` 1.6.48.  Details: `AUDIT-20261120-1.21.36.md`.

- CPU mitigations off (fresh boots): guest-cache hits +19 % XenForo, +25 %
  WordPress, +14 % Chevereto; PHP tiers +5-7 %.  Opt-in
  (`mitigations=off`), persisted, GRUB drop-in.
- XenForo gzip split (guests XenForo, members Angie): member thread +4 %,
  guest cache unchanged.
- Lean maps + lean location chain: regex+map share of Angie CPU 6.35 % ->
  2.89 %; cached tiers +3 % (maps) and +1.5-3.5 % (locations).  Three
  exposure fixes (/css.php/x, /proxy.php.bak, /data/.x.png); WordPress
  fingerprint files no longer refused.
- Tracking parameters out of the guest-cache key (utm_*, fbclid, gclid ...).
- PHP 8.6.0: not production-ready (php8.6-redis/-igbinary/-imagick
  unpublished and do not compile); WordPress clean, XenForo core clean
  without Redis, Chevereto cannot run.
- Clean host: install 2:04, 0 warnings; install -> `--optimize` and
  `--optimize` x2: 0 differences; 1,106 unit checks, 220 dry runs; restore
  705 -> 705, default kernel mitigations back after reboot.

## 1.21.30 re-audit (2026-11-17)

Fresh 505-package baseline, full install, three applications,
PHP 8.4 → 8.5 → 8.6 matrix, security and cookie suites
and a package-level restore.  Pair:
`server-configs-nginx` 1.6.43.

- Details: `AUDIT-20261117-1.21.30.md`.
- Parity: install → `--optimize` and `--optimize` ×2 are byte-identical
  (only volatile kernel counters and directory mtimes differ).
- Guest cache: WP 138k req/s, XF 216k, Chevereto 191k.
  Members: WP 288, XF 729 home / 439 thread.
- PHP: WordPress clean on 8.5, XenForo cleanest on 8.4 (two debug-mode 500s on
  8.5), Chevereto 8.4/8.5 functional but ~480 vendor deprecations; 8.6
  refused (redis/imagick/igbinary unpublished).
- Validation: 955 tuning checks, 213 dry runs, ShellCheck clean, 54/54
  security, 62/62 guest-cookie, 0 unexpected functional responses, 0 PHP
  diagnostics, 0 XenForo error rows.
- Restore: `--purge all` + purge of the 107 added packages, **505 → 505**
  packages, 0 version changes, 0 failed units, only `:22` and resolved
  listening, UFW inactive, baseline hostname/timezone/swap.  Manifest:
  `AUDIT-20261117-1.21.30-MANIFEST.txt`.

## 1.21.23 re-audit (2026-11-17)

Pristine 505-package baseline, full install, three applications,
PHP 8.5 → 8.6 → 8.4 → 8.5, security and cookie suites,
benchmarks against the published Host B reference, and a package-level
restore (505 → 505).  Pair: `server-configs-nginx` 1.6.37.

- Details: `AUDIT-20261117-1.21.23.md`; raw rows: `cycle-1.21.23/bench-summary.tsv`;
  restore proof: `cycle-1.21.23/restore-delta.md`.
- Headline: guest cache 90.2k req/s (reference 56.6k), member home 574
  (537), thread 550 (431).

## 1.21.20 re-audit (2026-11-16)

Fresh 526-package baseline, full install from the start, PHP
round trip, hardening and final restore on `16c-32g-1T` (16 vCPU, 27 812 MiB,
NVMe).  Pair: `server-configs-nginx` 1.6.35.

- **Parity:** install → `--optimize` → install snapshot diff empty; two
  consecutive `--optimize` runs byte-identical.  Full install, three
  domains and every service: 3:48 (0 ERR); repeat install: 1:08.
 - **Fresh-install checks:** no globally trusted Sury key;
  `ip_local_reserved_ports` includes 9000;
  THP oneshot ordered before the database units; `vm.max_map_count` recorded.
- **Loopback (100c, 10 s, new configs):** WP guest home 60 489,
  post 58 347; XF guest home 74 981, thread 63 752; Chevereto explore 63 895,
  home 2 451; WP member 261, XF member 722/456.
- **PHP:** 8.5 → 8.4 → 8.5 round trip: 14/15 extensions carried, 0 skipped,
  same pool/ini, Angie reloaded, functional suite clean on both versions.
- **Validation:** 929 tuning checks, 208 dry runs, ShellCheck clean, 54/54
  security, 61/61 guest-cookie, 0 unexpected functional responses, 0 PHP
  diagnostics, 0 XenForo error rows.
- **Angie 1.6.35:** `/attachments/*.php` 404 (was executable); WordPress
  backup archives denied in subdirectories; subdirectory `wp-cron.php`
  blocked; security headers restored on XenForo/Flarum/Chevereto PHP and
  cached responses; proxy includes now send `$app_scheme`/
  `$php_public_port`; proxy buffers 16 MiB → 256 KiB per request; cache keys
  include public scheme/port; `gzip;q=0` no longer receives gzip; encoded dot
  separators answer 400; Cloudflare refresh restores the old file on a
  rejected list; DHE suites removed.
- **Restore:** `--purge all` + baseline manifest: 97 packages purged,
  **526 → 526** packages, 0 added/removed, no `/var/www`, `/etc/angie` or
  `/etc/php`, UFW inactive, timezone/swap restored, 0 failed units, and after
  a reboot only sshd + systemd-resolved listen.

## 1.21.18 re-audit (2026-11-16)

Fresh 527-package baseline, full install and hardening on the same host.  Full report: `AUDIT-20261116-1.21.18.md`.

- **Parity:** install → `--optimize` → install snapshot diff empty (230
  files); two `--optimize` runs byte-identical.  The PHP ini is now written
  again after the Angie sync, so app-aware `[PATH=]` sections are stable.
- **Hardening (Angie 1.6.34):** credential limiter covers subdirectory
  installs and percent-encoded query routes (429 by #11 from the LAN);
  WordPress `ai1wm-backups`/`updraft` and the generic PHP template no longer
  execute uploads; subdirectory `wp-config.php`/`xmlrpc.php` denied; `^~`
  static blocks regained dotfile/credential denies; cache keys delimited and
  `min_uses 2`.  54/54 security, 61/61 cookie, functional clean.
- **Loopback (100c, 8 s):** WP guest 67 590, post 60 439, member
  287/267; XF guest 78 705/72 523, member 842/512; Chev explore 68 345, image
  67 304, home 2 606.
- **PHP:** 8.5 → 8.4 → 8.5 round trip clean (14/15 extensions carried, same
  pool/ini, Angie reloaded); XenForo has one app-level deprecation on 8.5 and
  none on 8.4; 8.6 refused before purge (imagick/redis unpublished).

## 1.21.15 re-audit (2026-11-16)

Angie hardening cycle on the same host.  Full report:
`AUDIT-20261116-1.21.15.md`.

- **Findings:** an encoded login POST bypassed the credential rate limiter
  (14/14 accepted; 429 after 11 now); PHP executed from writable upload/data
  trees on hand-written vhosts; XenForo's proxy locations were shadowed by
  the generic PHP handler; upstream TLS was unverified; `X-Forwarded-Proto`
  was trusted from any client; Chevereto built `https://host:/image/...` on
  the Unix-socket leg.  A file-global real-IP check could trust a client’s
  XFF.
- **Tuned (loopback, 100c, 8 s):** WordPress guest 77 482 req/s,
  XenForo guest 91 440, Chevereto explore 74 503; member XenForo home 821 /
  thread 442, WordPress member 285.
- **PHP matrix:** WordPress clean on 8.5, XenForo cleanest on 8.4 (a null
  array-offset E_DEPRECATED in `src/XF/App.php` on 8.5), Chevereto on 8.4;
  8.6 adds app-level deprecations to WordPress and XenForo and lacks
  redis/imagick.
- **Validation:** 871 tuning checks, 203 dry runs, install/optimize parity
  (2 746-line snapshot, empty diff), 61/61 cookie, 54/54 security,
  baseline restored to 526 packages.

## 1.21.8 re-audit (2026-11-15)

Freshly restored 16-thread / 27 812 MiB / NVMe bare-metal host, WordPress
7.1.4, XenForo 2.3.13 and Chevereto 4.5.9.  Full report:
`AUDIT-20261115-1.21.8.md`.

- **Distribution defaults -> shipped tuning (PHP 8.5, 100c, 8 s, Wi-Fi):**
  XenForo member thread 246 -> 534 req/s (+117 %), WordPress member home
  140 -> 292 (+109 %), WordPress member post 131 -> 269 (+105 %).
- **Guest tiers:** XenForo guest 7 309 req/s (p50 24.8 ms), WordPress guest
  5 368 (p50 32.3 ms), Chevereto `/explore` 5 654, image page 5 470, home
  2 613.  A later spot check measured 4 313 / 2 533 / 3 097 req/s: the
  workstation is on Wi-Fi and the cached tiers are link-bound, so treat
  these as one sample of the client, not the server ceiling.
- **Sustained 60 s, c=64:** 563 req/s, p50 112 ms, p99 131 ms, 33 691 x 200,
  CPU 94-97 % (PHP-bound), 15-16 workers busy, 0 slow queries, 0 error-log
  growth, 0 failed units.
- **Upgrade and purge fixes:** a distro-layout host (pool and Angie on
  `127.0.0.1:9000`) upgraded to 8.4 and back to 8.5 now ends on the Unix
  socket with the applications serving; `--purge` stops an adopted Redis and
  retires the units it wrote; `--upgrade-php=8.6` names redis+imagick for
  Chevereto and redis for XenForo before touching the host.
- **Harness:** wp-cron is probed from the LAN (403) and loopback (200); the
  probe covers encoded dot segments; the cookie test reads the Chevereto
  fixture password itself (61/61).  Security probe 54/54.

## 1.21.7 re-audit (2026-11-15)

Freshly restored 16-thread / 27 812 MiB / NVMe bare-metal host, WordPress
7.1.4, XenForo 2.3.13 and Chevereto 4.5.9.  Full report:
`AUDIT-20261115-1.21.7.md`.

- **Distribution defaults -> shipped tuning (PHP 8.5, 100c, 8 s, Wi-Fi):**
  XenForo member thread 269 -> 577 req/s (+114 %), WordPress member home
  144 -> 275 (+91 %), WordPress member post 134 -> 259 (+93 %).
- **Guest/static tiers:** XenForo guest 4 504 req/s (p50 43.7 ms), WordPress
  guest 2 944 (p50 66.9 ms), Chevereto `/explore` 1 353, Chevereto image
  2 993, a 30 KiB static asset 757 req/s (22 MiB/s).  The workstation is on
  Wi-Fi (802.11ax, 80 MHz, -48 dBm), so the cache tiers are client-bound;
  compare rows against each other, not against the wired runs in 1.21.6.
- **Sustained 60 s, c=64:** 559 req/s, p50 113 ms, p99 140 ms, 33 461 x 200,
  CPU 95 % (PHP-bound), all 16 workers busy, 0 slow queries, 0 error-log
  growth, 0 failed units.
- **Harness fixes:** the deploy script now writes XenForo options through the
  option repository and purges the guest cache (a raw SQL option change had
  pinned a `301 /index.php` for an hour and the `xf-guest` tier measured
  1 024 redirects/s); `RESET_DB=1` makes a repeat deploy possible; the
  cookie test got its missing fixtures (61/61) and a member-page marker that
  the members-online widget cannot fake; `security-probe.sh` adds 51
  read-only checks (all pass).

## 1.21.6 re-audit (2026-11-14)

Freshly restored 16-thread / 27 812 MiB / NVMe bare-metal host, WordPress
7.1.4, XenForo 2.3.13 and Chevereto 4.5.9.  Full report:
`AUDIT-20261114-1.21.6.md`.

- **Distribution defaults -> shipped tuning (PHP 8.5, 100c, 8 s, LAN):**
  XenForo member thread 255 -> 552 req/s (+116 %), WordPress member home
  141 -> 253 (+79 %), WordPress member post 128 -> 237 (+85 %).
- **Guest/static tiers:** XenForo guest 7 190, WordPress guest 5 203,
  Chevereto explore 5 338, Chevereto image 5 236, static CSS 20 030 req/s.
- **Sustained 60 s, c=64:** 492 req/s, p50 117 ms, p99 347 ms, 29 455 x 200,
  0 slow queries, 0 error-log growth, 0 failed units.  CPU peaks at 96 %
  (PHP-bound); every worker is busy.
- **Harness fixes:** a 429-throttled remote run now fails (exit 3) instead
  of reporting the limiter's rate as throughput, and `collect-metrics.sh`
  reports FPM pool occupancy without `cgi-fcgi`.

## 1.21.4 PHP version-management audit (2026-11-14)

Same 16-thread / 27 812 MiB / NVMe bare-metal host, WordPress 7.1.4,
XenForo 2.3.13 and Chevereto 4.5.9.  The full report is
`AUDIT-20261114-1.21.4.md`.

- **Distribution defaults -> shipped tuning (PHP 8.5, 64c, 8 s, loopback):**
  WordPress member 131 -> 278 req/s, WordPress post 108 -> 223, XenForo
  member thread 231 -> 458, Chevereto guest home 1 528 -> 2 677.  Cached
  guest tiers stay Angie-bound (63-82k req/s).
- **PHP versions:** 8.4 and 8.5 both run the three applications cleanly.
  PHP 8.6.0~rc5 runs WordPress/XenForo but publishes no `redis`, `imagick`
  or `igbinary`; the new `--upgrade-php` preflight refuses to purge a host
  whose Chevereto/XenForo/WordPress needs them.
- **Chevereto on 8.4+:** its bundled Intervention Image 2.x emits an
  implicit-nullable deprecation that its shutdown handler turns into a
  failed request after each FPM restart; the upstream one-line
  `?ImageManager` fix makes it clean.
- **Workstation (oha, Wi-Fi, 100/50c, 10 s, limiter exempted):** XenForo
  guest 6 502 req/s at p50 13.7 ms, WordPress guest 5 082 at 18.2 ms,
  XenForo member home 862 at 54.9 ms, WordPress member 260 at 193.6 ms.
  Every response was 2xx.  Chevereto member `/explore` measures 17 req/s
  because all connections share one `PHPSESSID` and PHP serialises the
  session file lock; it is not a server bottleneck.

## 1.19.2 re-audit: restore and refactor (2026-11-11)

Target: the same 16-thread / 27 812 MiB / NVMe bare-metal host, restored to a
526-package pristine Ubuntu 26.04.1 baseline before the run.  Fresh install
3 min 23 s (4 min 11 s on the first run before the apt cache was warm;
`--basic server=dedi --angie --php --mariadb user=demo pass=temp
--valkey --elastic --others all`), first `--optimize` 12 s, an `--optimize`
after WordPress/XenForo deployment 19 s.

- **Install/optimize parity.**  A 3 812-line host snapshot taken immediately
  after the install and again after `--optimize` differed in 144 lines, all
  volatile (`fs.dentry-state`, `fs.inode-nr`, `fs.quota.*`,
  `kernel.ns_last_pid`, `nf_conntrack_count`, memory counters, fd numbers).
  No managed file, unit state or sysctl changed between the two paths.
- **Run-log regression fixed.**  A `sudo` run started from `/tmp` (or any
  sticky world-writable directory) produced a 0-byte run log and a false
  `[ERR] command failed ... tee -a` line.  The log is now root-owned while
  tee holds it and handed to `SUDO_UID` after the final write, and a closed
  consumer pipe (`... | head`) no longer logs an error.  Verified from `/tmp`
  with `fs.protected_regular=2`: 1 361-byte log, exit 1 for the expected
  `--basic is required` failure, no `[ERR]`.
- **Guest caching still dominates:** cached XenForo 4 713 req/s vs 1 084
  uncached, WordPress 3 335 vs 273 (12.2x).  Full suite after the refactor:
  14 830 static, 17 143 PHP hello, 6 621 full-stack uncached, 15 129 cached,
  873 XenForo member home, 591 member thread, 264 WordPress member.  The
  member thread page is heavier than the 1.19.1 sample (60 members / 200
  threads / 2 600 posts); the other tiers repeat within 5-8%.
- **No server-side errors at peak:** Angie error logs empty, PHP-FPM slow log
  empty, MariaDB `Slow_queries=0`, `Max_used_connections=25`,
  `max children reached=0`, listen queue 0, no OOM kill.  `Aborted_connects`
  81 over the whole session (client-side connection teardown).

Raw: `FINAL-20261111-1.19.2.md`; host delta and baseline under
`tests/deploy-audit/`.

## Clean Ubuntu 26.04 host, setup.sh 1.19.1 - PHP 8.5.12 re-validation (2026-11-11)

Target: pristine Ubuntu 26.04.1 on the 16-thread / 27 812 MiB / NVMe
bare-metal host (`audit-host`), reached from the macOS workstation over Wi-Fi
(`oha` 1.16.0).  Stack: Angie 1.12.4, PHP 8.5.12-FPM, MariaDB 11.8.6,
Valkey 9.0.4, Elasticsearch 9.5.6, Node.js 26.  WordPress 7.1.4 (100 users,
400 posts, 300 comments) and XenForo 2.3.13 (60 users, 200 threads, 2 600
posts) were deployed from the local archives through
`setup.sh --domain ... app=wordpress|xf`, then seeded through each
application's own services.

Fresh install: 2 min 56 s (`--basic server=dedi --angie --php --mariadb
user=demo pass=temp --valkey --elastic --others all`).  `--optimize`: 11 s.
Tests: **601/601 tuning checks and 161/161 CLI/dry-run checks pass**.

### Install / optimize parity

A 3 794-line state snapshot (file digests under `/etc`, unit-file and active
unit lists, every sysctl, root crontab, PHP runtime, MariaDB global variables,
Valkey config, Angie checksums) was compared around the first `--optimize`:

```
DIFF_LINES=82   # only volatile values:
session-37.scope -> session-38.scope
fs.dentry-state, fs.file-nr, fs.inode-nr/state, fs.quota.{allocated_dquots,
cache_hits, drops, lookups, syncs}, kernel.ns_last_pid, kernel.random.uuid,
net.netfilter.nf_conntrack_count
```

After the applications were deployed, a second `--optimize` changed **no**
managed file and reloaded nothing; every service reported "configuration
already optimized".  The generated crontab, `/etc/angie`, `/etc/php`,
`/etc/mysql`, `/etc/valkey` and `/etc/elasticsearch` were byte-identical
across the two paths.

### Full suite, 10 s per scenario (200 connections, 100 for uncached/member)

Two seconds of the same load warm the FastCGI cache and OPcache first (1.19.1
adds this; without it a "cached" row could start cold and swing 3-4x).

| Scenario | req/s | p50 ms | p99 ms | status |
|---|---:|---:|---:|---|
| static | 14 987 | 13.1 | 20.2 | 200 |
| php-hello | 17 193 | 11.5 | 17.0 | 200 |
| mariadb-json | 15 703 | 12.5 | 18.9 | 200 |
| valkey-json | 15 536 | 12.6 | 19.2 | 200 |
| elasticsearch (100c) | 6 525 | 10.9 | 130.5 | 200 |
| node-proxy | 11 772 | 16.6 | 25.7 | 200 |
| full-uncached | 6 532 | 30.1 | 51.3 | 200 |
| full-cached | 14 845 | 13.1 | 20.6 | 200 |
| xf-guest (cached) | 4 701 | 41.7 | 67.3 | 200 |
| xf-guest-uncached | 1 078 | 92.0 | 109.2 | 200 |
| xf-member home | 1 066 | 92.3 | 109.9 | 200 |
| xf-member thread | 865 | 114.1 | 131.5 | 200 |
| wp-guest (cached) | 3 451 | 54.2 | 115.6 | 200 |
| wp-guest-uncached | 273 | 370.5 | 526.1 | 200 |
| wp-member home | 259 | 390.6 | 540.6 | 200 |
| wp-member post | 264 | 384.0 | 543.2 | 200 |
| slow-1s (200c) | 20 | - | - | queue-bound |

The cached guest tiers are link-bound on the shared Wi-Fi link (dedicated
runs below reach 7 451 / 5 308 req/s); the uncached and member tiers are
CPU-bound and repeat within 1-2%.  No `max children reached`, listen-queue
overflow, PHP-FPM slow-log entry, Angie error, MariaDB slow query or OOM
during any run.  FPM status after the suite: 16/16 processes, max listen
queue 0, max active 16.

### Guest cache is the largest lever

Dedicated runs with server-side cgroup sampling (`bench-one.sh` +
`sample-cpu.sh`, 8 s, 100/200 connections):

| Tier | req/s | p50 ms | PHP ms/req | Angie ms/req | MariaDB ms/req |
|---|---:|---:|---:|---:|---:|
| XenForo guest (cached, 200c) | 7 451 | 23.6 | 0 | 0.099 | 0 |
| XenForo guest (cache bypass) | 901 | 97.1 | 9.13 | 0.22 | 1.84 |
| XenForo member home | 1 066 | 92.3 | 12.4 | 0.26 | 2.54 |
| XenForo member thread | 865 | 114.1 | 15.8 | 0.26 | 1.91 |
| WordPress guest (cached, 200c) | 5 308 | 29.4 | 0 | 0.928 | 0 |
| WordPress guest (cache bypass) | 273 | 370.5 | 53.9 | 1.46 | 0.41 |
| WordPress member | 259 | 390.6 | 51.3 | 1.65 | 4.32 |

Caching removes PHP and MariaDB entirely for guests: 8.3x the XenForo guest
request rate and 19x the WordPress rate.  The remaining cached WordPress cost
is Angie compressing each hit (0.93 ms/request, ~4.9 cores at 5.3k req/s);
XenForo's PHP sends gzip itself and costs 0.10 ms.

### OPcache JIT (XenForo member thread, 100c, 8 s)

| configuration | req/s | p50 ms | PHP ms/req |
|---|---:|---:|---:|
| tracing, 64 MB (shipped) | **872** | 113.9 | **15.81** |
| JIT off | 821 | 119.6 | 17.11 |

The shipped tracing/64 MB profile at PHP's default hotness is worth 8.2% of
PHP throughput against JIT off.  WordPress member moved the same direction:
tracing 300 req/s at 50.0 ms, JIT off 284 at 54.0 (7.4%).
`opcache_get_status()` reports `kind=5, opt_level=4`, 857 KB of the 64 MB
buffer used, 99.99% hit rate and 740 cached scripts.

### PHP-FPM pool (XenForo member thread, 100c, 8 s)

| workers | req/s | p50 ms | PHP ms/req | PHP cores used |
|---:|---:|---:|---:|---:|
| **16** | **860** | **114.5** | **16.10** | **11.0** |

The host is saturated at 16 workers (`pm=static`, 16 = 1.0 per logical
CPU), and 200 connections do not raise throughput above 854 req/s (p50
doubles), which confirms the pool, not the link, is the ceiling.  WordPress
member at 16 workers: 292 req/s / 51.4 ms.

### Authenticated traffic

XenForo and WordPress bypass the FastCGI cache whenever a session cookie is
present, by design.  The member tiers are PHP CPU-bound (12-16 ms XenForo,
50-54 ms WordPress) with MariaDB at 2-4 ms; template/block rendering
dominates.  The measured levers are the pool size and JIT above; the largest remaining
application-level lever on XenForo is its sidebar widgets (previous audits:
+39% authenticated throughput when Members online / Trending / Featured are
disabled).  `--optimize` reports that recommendation rather than editing the
application.

### Brotli level on cached WordPress

| level | Angie ms/req | bytes (home) |
|---|---:|---:|
| 2 | 0.545 | 14 399 |
| 3 | 0.603 | 14 000 |
| 4 (shipped) | 0.921 | 13 396 |

Level 3 saves 35% of the compression CPU for 4.5% more bytes.
`SETUP_BROTLI_LEVEL` overrides the default level.

### Harness fixes made by this audit

- `sample-cpu.sh` summed the idle field of `/proc/stat`, so the "host CPU
  used" line always reported one core-second per core per second.  It now
  sums user/nice/system/irq/softirq/steal only.
- `run-stress-remote.sh` warms each scenario for 2 s, runs `slow-1s` last
  (its 200-connection backlog previously poisoned the next scenario: p99
  1.9 s on the XenForo thread page), and writes an explicit error row when a
  scenario's JSON cannot be parsed instead of dropping it.
- `bench-one.sh`, `set-jit.sh`, `deploy-apps.sh`, `seed-xf.php` and
  `seed-wp.php` reproduce the sweep and the application deployment.


## Live forum.example.com origin, audit 4 - pool right-sizing on 64 threads (2026-11-10)

Host: 64-thread Xeon, 128 GiB, RAID10, Ubuntu 24.04.5, PHP 8.0.30 FPM,
Angie 1.12.4, MariaDB 10.11.14, Valkey 7.2 (sessions and entity cache through
the SV/RedisCache add-on), XenForo with about 230 000 threads, 800 000 posts
and 75 000 members (about 700 live sessions).  The origin answers through its
front proxy, so the load generator (`oha` 1.16.0) ran on the host against
`127.0.0.1`; CPU per request is each service's cgroup `usage_usec` delta.
Member pages were exercised with a cache-bypassing `xf_session` cookie, which
runs the full render path without being logged in.

### The pool was eight times deeper than the thread count

Baseline: `pm = static`, **512 workers**, **51.8 GB resident** (~103 MB each).

| workers | resident | thread c=256 | p50 | p99 | login c=256 | p50 |
|---:|---:|---:|---:|---:|---:|---:|
| 512 | 51.8 GB | 852 req/s | 298 ms | 566 ms | 3139 req/s | 73 ms |
| 64  | ~4 GB | 746 req/s | **70 ms** | 305 ms | 1798 req/s | **11 ms** |

Throughput at 256 connections is flat within the noise of a live board, the
percentiles are 4-6x better once the pool is not 8x oversubscribed, and the
reload returns ~45 GB of RAM to the page cache.  This is the state the
shipped rule (one worker per thread when every PHP vhost is a local-database
XenForo/WordPress site) already produces; only the report was silent about
it before 1.18.0.

### Where the member time actually goes

The board index is the expensive page, and it is an application problem:

| statement (from the slow log at 50 ms) | per view | rows examined |
|---|---:|---:|
| `SELECT xf_user.* ... WHERE is_banned = 0 AND user_state = 'valid'` | 119 ms | ~67 000 |
| `SELECT thread_id FROM xf_thread LEFT JOIN <shop>_thread_ban ...` | 338 ms | 233 846 |

Six of the first and one of the second per index view: **~1.1 s of MariaDB
CPU per member view**, which is why the index page measures 28-45 req/s at
256 connections (p50 1.1-1.4 s) while a thread page does 750-880 req/s.  Both
statements come from third-party add-ons.  setup.sh does not alter an
application schema, so the fix is ACP/shop-add-on work or a hand-applied
index (README, *Manual follow-ups*).

### PHP 8.0 end-of-life

PHP 8.0 itself is end-of-life since 2023-11-26; the optimizer now says so in
its report.


## Live forum.example.com origin, audit 3 - member pages and the gallery count (2026-11-10)

Host: 8-thread Xeon E3-class, 32 GiB, RAID10, Ubuntu 26.04.1, PHP 8.5.12
FPM (`pm=static` 16), Angie 1.12.4, MariaDB 11.8.6, Valkey 9.0.4, XenForo
2.3.13 with XFMG 2.3.9 (about 48 000 users, about 3 500 threads, about 10 000 posts, about 74 000
media items, terabytes of media, tens of GB of `internal_data`).  The origin is reachable only through its front proxy, so the load
generator (`oha` 1.16.0) ran on the host against `127.0.0.1` with
`--connect-to`, exactly as in audit 2.  CPU per request is each service's
systemd cgroup `usage_usec` delta divided by the completed requests
(`sample-cpu.sh`/`analyze-cpu.py`).

Member pages were exercised with `Cookie: xf_session=bench`, which bypasses
the FastCGI guest cache without logging in: the full XenForo render path
(permissions, templates, session row) runs, with the guest identity.

### Baseline (8 connections, 8 s per scenario, loopback)

| scenario | req/s | p50 ms | p99 ms | PHP ms/req | Angie | MariaDB | Valkey |
|---|---:|---:|---:|---:|---:|---:|---:|
| `/login/` | 441 | 17.5 | 27.0 | 12.4 | 2.13 | 1.35 | 0.26 |
| gallery index `/` (uncached) | 62 | 126.8 | 204.0 | 38.9 | 4.80 | **54.0** | 0.30 |
| `/whats-new/` (uncached) | 137 | 57.3 | 78.5 | 37.4 | 3.90 | 10.0 | 0.34 |
| thread page (uncached) | 143 | 54.1 | 90.4 | 42.7 | 4.22 | 4.57 | 0.34 |

The 8-thread host is saturated at ~7.4 of 8 cores in the PHP scenarios, so
req/s is a direct proxy for CPU per request.  99.8 % OPcache hit rate, 607
scripts cached, JIT tracing on (`kind=5, opt_level=4`), and `strace -c`
showed 669 syscalls / 13 ms of system time per 5 s - the PHP cost is
user-space execution, not I/O.

A low-threshold slow log (`long_query_time=0.005`, `log_output=TABLE`)
captured the gallery index's database work: **383 of 391 slow queries were
one statement**, `SELECT COUNT(*) FROM xf_mg_media_item WHERE (album_state =
'visible' OR album_state IS NULL) AND category_id IN (<31 ids>) AND
media_state IN ('visible')`, at 47.7 ms average - one per view, a full scan
of about 74 000 rows.

### After the covering index (`mg_count_cover (media_state, album_state, category_id)`)

| scenario | req/s | p50 ms | p99 ms | PHP ms/req | Angie | MariaDB | Valkey |
|---|---:|---:|---:|---:|---:|---:|---:|
| gallery index `/` (uncached) | **90** | 86.7 | 126.3 | 40.7 | 4.28 | **30.7** | 0.30 |
| `/whats-new/` (unchanged) | 137 | 57.0 | 83.3 | 38.6 | 4.10 | 10.0 | 0.35 |

`EXPLAIN` now reports `type=range, key=mg_count_cover, rows=55482, Using
index`; the query is 23.4 ms (was 47.7 ms).  +45 % requests/s and -32 % p50
on the page every member lands on, with no application file touched.  The
`ALTER` ran with `ALGORITHM=INPLACE, LOCK=NONE` in 0.22 s on the live table.

This is a **manual, application-level change**: `setup.sh` never alters an
application schema (no `ALTER TABLE`, no index creation, no data change), so
`--optimize` reports the finding instead of applying it.  The statement is in
the README under *Manual follow-ups* and is safe to run online.

### OPcache JIT on this host (thread page, 100 conns equivalent)

| configuration | PHP ms/req | req/s |
|---|---:|---:|
| tracing 64 MB, 64/127/16/64 (shipped) | **42.8** | 143 |
| JIT off | 50.1 | 125 |

### Left alone, with reasons

- **`opcache.preload`**: could remove the per-request class linking, but a
  bad preload is fatal at FPM startup on a live board; not attempted.


## Clean Ubuntu 26.04 host, setup.sh 1.16.0 - PHP worker cap, JIT and parity (2026-11-10)

Test target: a pristine Ubuntu 26.04.1 install on a Ryzen 7-class (8 cores /
16 threads, 27 812 MiB, NVMe, no other workload), reached over the LAN from a
macOS workstation with `oha` 1.16.0.  XenForo 2.3.13 (8 forums, 600 threads,
2 983 posts, 201 members) and WordPress 7.1.4 (401 posts, 102 users, block
theme, `redis-cache` with PhpRedis to Valkey) were deployed from the local
archives through `setup.sh --domain ... app=xf|wordpress db=...`.

Method: every scenario is a 12 s keep-alive run at 100 connections with
`Accept-Encoding: gzip, br`; CPU is the delta of each service's systemd
cgroup `cpu.stat usage_usec` (`sample-cpu.sh` + `analyze-cpu.py` in this
directory), divided by the completed requests, so it is independent of the
client link.  The host was saturated (15.7-16.0 of 16 threads) in every PHP
scenario.

### End state (setup.sh 1.16.0: 16 workers, tracing JIT 64 MB, guest cache)

| scenario | req/s | p50 ms | p99 ms | KB/req | PHP ms/req | Angie | MariaDB | Valkey |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| XenForo guest (cached) | 8 266 | 11.3 | 18.5 | 7.2 | 0 | 0.10 | 0 | 0 |
| XenForo guest (cache bypassed) | 1 345 | 73.6 | 84.1 | 7.2 | 9.13 | 0.22 | 1.84 | 0.002 |
| XenForo member home | 1 024 | 96.4 | 160.8 | 7.9 | 11.36 | 0.24 | 3.29 | 0.002 |
| XenForo member thread | 678 | 146.7 | 240.2 | 15.0 | 18.20 | 0.30 | 4.19 | 0.002 |
| WordPress guest (cached) | 6 016 | 16.1 | 24.4 | 12.9 | 0 | 0.92 | 0 | 0 |
| WordPress guest (cache bypassed) | 247 | 412.4 | 488.8 | 12.9 | 53.93 | 1.46 | 0.41 | 1.39 |
| WordPress member | 238 | 429.8 | 478.5 | 14.0 | 55.59 | 1.55 | 0.42 | 1.53 |

The WordPress rows are link-bound: 53.9 ms of PHP per request across 16
workers caps the host at ~296 req/s and the Wi-Fi client delivered 247.  The
XenForo rows are host-bound.  Guest caching is the largest single lever:
XenForo 6.1x and WordPress 24x the uncached request rate, at 0.1 ms and
0.9 ms of Angie CPU per request.

### PHP-FPM worker count (XenForo, three repeats, 8 s, 100 connections)

At 16 workers the member page measured 1 044 req/s at 11.20 ms of PHP per
request (1 046 at 200 connections) and the thread page 686 req/s at
18.10 ms; WordPress used 51.6 ms of PHP per request.  The old install plan
wrote 144 workers for this host and the first `--optimize` wrote 32; the
ceiling (2 per thread generic, 1 per thread for local-database applications)
now makes both write 32 and 16 respectively, and `--domain` runs the
optimizer so a domain install lands on 16.

### OPcache JIT (XenForo member thread, 100 connections, 10 s)

| configuration | req/s | PHP ms/req | p99 ms |
|---|---:|---:|---:|
| tracing, 64 MB, 64/127/16/64 (default) | 636-655 | 19.27-19.40 | 250-360 |
| JIT off | 617 | 20.94 | 271 |

Tracing at PHP's default thresholds is worth 7.4% of PHP CPU against JIT
off.  Only ~0.8 MB of the 64 MB buffer was in use after 100 warm requests
(`opcache_get_status()` shows `kind=5, opt_level=4`), so the 32 MB floor the
script clamps to is safe on small hosts.  OPcache itself reached a 97.2% hit
rate with 626 scripts.

### Parity

1 113-file `/etc` snapshots (md5 per file, unit states, root crontab, PHP
runtime, MariaDB variables) taken around each step:

- install, then `--optimize`: identical apart from kernel counters.
- `--domain app=wordpress`, then `--optimize`: identical.
- `--domain app=xf`, then `--optimize`: identical.
- a second `--optimize`: no file changes (the only differences ever observed
  were `opcache.max_accelerated_files`, which follows the PHP file count when
  test artifacts are added to a document root).


## Live XenForo origin, audit 2 - non-cacheable pages, CPU per request (2026-11-10)

Host as in the first audit (8 vCPU Xeon E3-class, 32 GiB, PHP 8.5.12 FPM
`pm=static` 16, Angie 1.12.4, MariaDB 11.8, Valkey 9, XenForo 2.3.10 + XFMG
2.3.9).  The origin is reachable only through its front proxy and loopback, so
load ran on the host: `curl -Z --parallel-max 8 --http1.1` against
`https://live-origin.example` resolved to 127.0.0.1 with an `xf_session=nocache` cookie
(bypasses the guest cache like a member session), `Accept-Encoding: gzip,
deflate, br, zstd`, 300-400 requests per page.  CPU time per request is the
utime+stime delta of each service's processes divided by the requests.

### Real traffic (6-minute sample, 3,581 requests)

61% of guest PHP hits were cache HITs, 588 MISS + 213 STALE renders at 15 ms
average; 152 member page requests at 30 ms average; `css.php` served from
the cache for members too; 80 `job.php` calls (0.5 s total); 575 requests
(16%) answered **403** for `/data/xfmg/video/...` because the directories were
`root 2700` (created by a root CLI job run); `br` on 1105 of 1930 HTML
responses, `gzip` on 102.  The proxy keeps 13 HTTP/1.1 connections open
(TLS reuse, ECDSA P-256 certificate), so handshakes are not a cost.

### Baseline, CPU ms per request (c=8)

| Page (uncached) | p50 | p99 | PHP | Angie | MariaDB | Valkey | total |
|---|---:|---:|---:|---:|---:|---:|---:|
| `/login/` | 18.8 ms | 31.7 ms | 11.9 | 2.9 | 1.2 | 0.3 | 16.3 |
| `/` (XFMG gallery home) | 123.5 ms | 162.3 ms | 37.3 | 5.1 | **50.8** | 0.3 | 93.5 |
| `/whats-new/` | 55.5 ms | 74.0 ms | 36.0 | 5.0 | 8.9 | 0.3 | 50.2 |
| thread page | 55.0 ms | 86.2 ms | 41.6 | 5.6 | 4.3 | 0.4 | 51.8 |
| media item page | 41.7 ms | 60.5 ms | 23.4 | 4.5 | 8.8 | 0.3 | 36.9 |

The gallery home's MariaDB share is one statement: `SELECT COUNT(*) FROM
xf_mg_media_item WHERE (album_state = 'visible' OR album_state IS NULL) AND
category_id IN (<all 31 categories>) AND media_state = 'visible'` (the
pagination total), `type ALL`, about 74 000 rows, 36-56 ms, once per view.  A
covering `(media_state, album_state, category_id)` index turned it into an
index range scan of 55k entries: 47 -> 31 ms on a scratch copy.  The real
fix is for XFMG to cache that total.

### Compression level sweep (Angie CPU ms per request, bytes on the wire)

| Setting | `/login/` Angie CPU | `/login/` KB | thread Angie CPU | thread KB | thread total CPU |
|---|---:|---:|---:|---:|---:|
| brotli 5 (was default) | 2.73 | 13 | 6.47 | 21 | 52.9 |
| **brotli 4 (new default)** | 2.30 | 14 | 3.93 | 23 | 49.7 |
| brotli 3 (1-2 CPU default) | 1.17 | 15 | 2.70 | 24 | 49.1 |
| brotli 1 | 1.17 | 16 | 2.27 | 33 | 49.0 |
| gzip 5, brotli off | 1.73 | 14 | 4.30 | 25 | 49.5 |
| gzip 3 | 1.37 | 15 | 3.07 | 29 | 48.2 |
| gzip 1 | 1.23 | 15 | 2.87 | 31 | 48.2 |

About 1.2 ms of the Angie figure is TLS and request handling; the rest is
the compressor.  PHP, MariaDB and Valkey CPU did not move between rows.

### Dev-host validation of 1.15.0 (16 threads / 27 GiB / NVMe, same day)

Fresh 1.14.1 install from the 557-package baseline (3 min 16 s), XenForo
2.3.13 (51 users / 150 threads / 2,400 posts) and WordPress 7.1.4 (202 posts)
deployed from the local archives, `--optimize` (12 s), then the 1.15.0 code:
590 + 161 unit/dry-run checks pass, shellcheck findings unchanged, the
`--optimize` diff against the 1.14.1 tuned state is exactly the crontab
entry, `brotli_comp_level 4` and `gzip_comp_level 4`, the cron entry runs in
1.0 s by hand, and a repeat `--optimize` changes nothing.

Load from the workstation (oha, Wi-Fi, 15 s, 200 connections / 100 for the
uncached and member tiers):

| Scenario | 1.14.1 req/s (p50 / p99 ms) | 1.15.0 req/s (p50 / p99 ms) |
|---|---:|---:|
| xf-guest (cached) | 8023 (24 / 42) | 7991 (24 / 41) |
| xf-guest-uncached | 1210 (83 / 136) | 1043 (96 / 121) |
| xf-member | 1015 (99 / 159) | 893 (112 / 137) |
| xf-member-thread | 531 (189 / 240) | 543 (187 / 283) |
| wp-guest (cached) | 4498 (39 / 106) | 6404 (30 / 54) |
| wp-guest-uncached | 295 (345 / 415) | 301 (338 / 398) |
| wp-member | 286 (355 / 443) | 290 (348 / 440) |
| wp-member-post | 264 (386 / 531) | 268 (379 / 464) |

The two XenForo rows that moved were re-measured with the compression level
flipped back and forth on the same host state: brotli 5 gave 887 and 869
member req/s, brotli 4 gave 851 and 863 (uncached 1017-1038 in all four
runs), so the level does not change throughput at this scale; the samplers
show MariaDB's CPU share rising from 18% to 27% between the two suites
because the job runner executed XenForo's hourly cron for the first time
(the trending-content widget now has data to render, the cost the 1.13.0
audit measured).  The compression saving is the Angie CPU per request
measured on the live origin above, not a throughput change on a 16-thread
LAN host.
## Live XenForo origin audit - non-cacheable pages (2026-11-09)

Host: production XenForo origin, 8 vCPU (Xeon E3-class, 4 cores x 2 threads), 32 GiB,
RAID NVMe, Ubuntu 26.04.1, Angie 1.12.4, PHP 8.5 FPM (`pm=static`, 16
workers), MariaDB 11.8 (1.98 GB pool, 900 MB database, 169 disk reads),
Valkey (sessions + XF registry), XenForo 2.3.10 + XFMG. HTTP/3 already
enabled; Brotli dynamic + static; MariaDB `innodb_flush_log_at_trx_commit=2`;
governor `performance`.

Method: loopback requests to `https://live-origin.example/login/` with `--resolve`
(so the ~300 ms long-haul RTT is excluded), 64-128 requests at 8 concurrent
clients, CPU time from `/proc/<pid>/stat`, PHP-FPM/Angie worker states, and
`ss -x` connection counts. No production data was changed.

### Finding: idle FastCGI keepalive pinned every PHP worker

`upstream local_php` had `keepalive 16` (the tuner wrote `children/2`).  With
16 FPM workers and 16 idle upstream connections, every worker was blocked in
`unix_stream_data_wait` while Angie workers sat in `ep_poll`.  Requests that
landed on an Angie worker without a cached upstream connection waited for the
upstream `keepalive_timeout` (60 s default).

| `/login/`, 64 requests, 8 concurrent | p50 | p90 | p99 | max | >10 s |
|---|---:|---:|---:|---:|---:|
| keepalive 16, default timeout | 21 ms | 31 ms | 60.0 s | 71.5 s | 4-6 |
| keepalive 16 + `keepalive_timeout 5s` | 22 ms | 30 ms | 4.98 s | 4.99 s | 0 |
| keepalive 2 + `keepalive_timeout 5s` | 24 ms | 28 ms | 4.86 s | 4.86 s | 0 |
| **keepalive 1 + `keepalive_timeout 5s`** | **24 ms** | **29 ms** | **0.08 s** | **0.08 s** | **0** |
| **no upstream keepalive, `keep_conn off`** | **25 ms** | **30 ms** | **0.037 s** | **0.09 s** | **0** |

The no-keepalive configuration was validated with 3 x 128 requests: p50
24-25 ms, p99 33-38 ms, max 93 ms, and only the FPM listener socket remained
(`ss -x` = 1).  Sequential latency stayed at 14 ms.  It is the simplest safe
setting, so `setup.sh` now removes the directive and the config repo ships
`fastcgi_keep_conn off`.

### Other measurements

- **Guest pages:** cached `/` 5.4 ms, 200 rps at 8 clients; the FastCGI cache
  is not affected by the keepalive fix.
- **Perf:** 20% of samples were idle even during the 8-client burst; top PHP
  symbols were `zend_hash_find` (1.5%), `execute_ex` (1.2%), `_emalloc`
  (0.7%).  The page is not CPU-bound at current traffic.
- **MariaDB:** buffer pool holds the whole 900 MB database (`read_requests`
  95M vs `reads` 169); one 1.44 s `DELETE FROM xf_content_activity_log WHERE
  log_date < ...` (352k rows) was the only slow query, a scheduled cleanup.
- **Live bug (not performance):** Angie's error log repeats `open()
  /var/www/<site>/public/data/xfmg/video/... failed (13: Permission
  denied)`; the video subdirectories are `root:www-data 2710` while the rest
  of `data/` is `www-data`.  Videos served from those paths return 403.

## setup.sh 1.14.0 - dev-host JIT/PHP-FPM sweep, modularization and parity (2026-11-09)

Host: dev host, 16 threads (8 cores) / 27.2 GiB / NVMe, Ubuntu 26.04.1, clean
557-package baseline. Fresh install from the local checkouts
(`--basic server=dedi --angie --php --mariadb user=demo pass=temp --valkey
--elastic --others all`, 1 min 35 s), then `--optimize` (12 s). XenForo
2.3.13 (CLI `xf:install`, friendly URLs, 50 members / 150 threads / 2,250
replies) and WordPress 7.1.4 (`wp_install()` from the CLI, 200 posts / 201
comments, `/%postname%/`) were deployed from the local archives; a second
`--optimize` (10 s) capped the pool at 32 workers and enabled the WordPress
guest cache.

### Install/optimize parity

Captured 11 configuration trees (`/etc/angie`, `/etc/php`, `/etc/mysql`,
`/etc/valkey`, `/etc/elasticsearch`, `/etc/systemd/system`, `/etc/sysctl.d`,
`/etc/security/limits.d`, `/etc/logrotate.d`, `/etc/default`,
`/var/www/logs`) plus enabled units, active units, sysctls, crontab and the
package list. After install vs after `--optimize`: every configuration tree
digest was identical; only runtime counters (`fs.file-nr`,
`fs.dentry-state`, conntrack, ns_last_pid) and log contents changed. A repeat
`--optimize` changed nothing and reloaded nothing ("configuration already
optimized" for all five services).

The `lib/*.sh` split was verified by concatenating driver head + modules +
tail and diffing against the pre-split file: byte-for-byte identical.

### OPcache JIT (PHP 8.5.12, 32 workers, 100 connections, 20 s)

| Variant | xf member req/s (p50/p99 ms) | xf thread | wp member |
|---|---:|---:|---:|
| tracing, 64 MB buffer | **909** (69 / 99) | **485** | 234.5 (283 / 800) |
| JIT off | 864 (73 / 103) | 475 | 244.5 (273 / 658) |

Tracing beats JIT off by ~5% on XenForo members and ties on WordPress
members (WordPress guest-uncached is 7% better with tracing). The chosen
profile is tracing / OPcache÷8 (64 MB with a 512 MB OPcache) and PHP's
default thresholds on 4+ CPUs.

### PHP-FPM pool size (tracing/64 MB, 100 connections, 15 s, two runs)

| Workers | xf member req/s / p50 | xf thread req/s / p50 | wp member req/s / p50 |
|---:|---:|---:|---:|
| **32** | **942 / 33 ms** | **511 / 62 ms** | 241 / 130 ms |
| 64 (old cap) | 914 / 68 ms | 492 / 138 ms | 231 / 280 ms |

32 workers (2 per logical CPU) halves p50/p99 against the old 4-per-CPU cap.
CPU busy at 32 workers is 86-91% during the member runs, i.e. the pool is
sized to the cores rather than overcommitted.

### Full suite, before vs after (12 s, 200 connections cached / 100 otherwise)

| Scenario | 1.13.1 (64 workers, JIT 128M) | 1.14.0 (32 workers, JIT 64M) |
|---|---:|---:|
| xf-guest (cached) | 7668 (25 / 45 ms) | 8185 (24 / 41 ms) |
| xf-guest-uncached | 1059 (60 / 89) | 1045 (31 / 46) |
| xf-member | 930 (**70 / 99**) | 954 (**34 / 50**) |
| xf-member-thread | 495 (140 / 180) | 505 (**59 / 114**) |
| wp-guest (cached) | 6038 (32 / 61) | 4010 (43 / 129) *link-bound, Wi-Fi noise* |
| wp-guest-uncached | 285 (232 / 288) | 261 (**125 / 195**) |
| wp-member | 270 (254 / 352) | 249 (**130 / 218**) |
| wp-member-post | 244 (278 / 397) | 231 (**140 / 227**) |

Guest cached pages are served by the Angie FastCGI cache and stay link-bound
(7-8k req/s over the Wi-Fi link); the authenticated and uncached tiers are
CPU-bound and now run with half the latency. No 429s (the workstation is in
`LIMIT_REQ_EXEMPT`), no FPM `max children reached`, no new PHP-FPM/Angie/
MariaDB error entries, and the MariaDB slow log stayed empty. The PHP-FPM
slow log recorded WordPress block-render traces under 100 concurrent members
(at 10 s), the expected cost of CPU saturation at maximum throughput.

## setup.sh 1.13.0 - dev-host audit, refactor validation and authenticated-tier tuning (2026-11-09)

Host: dev host, 16 threads / 27.2 GiB / NVMe, Ubuntu 26.04.1, wiped to the
557-package baseline. Fresh install with the local checkouts (`--basic
--angie --php --mariadb --valkey --elastic --others all --domain
xf.test.local app=xf ... --domain wp.test.local app=wordpress ...`, 97 s)
followed by `--optimize` (11 s): the 308-file configuration snapshots were
identical except the root crontab, whose vixie header timestamp changed on
every run because `write_cron` reinstalled an unchanged crontab (fixed in
1.13.0; a repeat `--optimize` now changes no file at all). XenForo 2.3.13
(50 members / 150 threads / 2,400 posts) and WordPress 7.1.4 (10
subscribers / 200 posts / 996 comments) were installed into the vhosts plus
the synthetic `stress.invalid` site; the next `--optimize` enabled the
WordPress guest cache and hardened `wp-config.php`. The pool stayed at 144
workers (16 per core): the application cap (4 per core) applies only when
every PHP vhost is XenForo/WordPress, and the synthetic site is neither.

Load generator: `oha` from an Apple-silicon Mac over Wi-Fi, 15 s per
scenario, 200 connections (100 for uncached/member tiers), the Mac exempted
from Angie's rate limiter; `collect-metrics.sh` sampled the server. Health
counters (segfaults, `max children reached`, Angie/MariaDB error and slow
logs, journal errors) stayed at zero in every run except one XenForo
`request_slowlog_timeout` trace (below).

### Before and after the 1.13.0 refactor (same application state, PHP 8.5.12)

| Scenario | 1.12.0 code req/s (p50 / p99 ms) | 1.13.0 code req/s (p50 / p99 ms) |
|---|---:|---:|
| static | 20262 (9.6 / 17) | 20761 (9.4 / 14) |
| php-hello | 20122 (7.7 / 12) | 18045 (7.7 / 56) |
| mariadb-json | 16404 (8.9 / 15) | 15807 (8.8 / 15) |
| valkey-json | 15503 (8.9 / 21) | 16605 (8.8 / 15) |
| elasticsearch | 8825 (9.6 / 34) | 8236 (9.9 / 37) |
| node-proxy | 17273 (11 / 23) | 15477 (12 / 23) |
| full-uncached | 6880 (20 / 38) | 6371 (22 / 40) |
| full-cached | 19650 (9.7 / 20) | 22657 (8.6 / 15) |
| xf-guest (cached) | 8335 (22 / 42) | 8341 (23 / 41) |
| xf-guest-uncached | 1074 (93 / 128) | 1060 (94 / 134) |
| xf-member | 926 (108 / 148) | 845 (110 / 237) |
| xf-member-thread | 301s (bad URL) | 469 (226 / 285) |
| wp-guest (cached) | 4548 (41 / 89) | 4401 (45 / 80) |
| wp-guest-uncached | 251 (410 / 506) | 250 (413 / 486) |
| wp-member | 247 (425 / 553) | 243 (434 / 716) |
| wp-member-post | 223 (469 / 628) | 219 (478 / 583) |

The link-bound tiers move within the Wi-Fi noise band (the 1.12.0 column
ran while nothing else happened; the 1.13.0 full suite overlapped a
`test-tuning.sh` run on the host, and the XenForo/WordPress rows were
repeated on the idle host). The only real difference is `xf-member`: its
p99 doubled because XenForo's *Trending content* widget enqueued its job
(`XF\Job\Manager::_enqueue` on `xf_job`) under 100 concurrent members and
one request waited more than 10 s on that row lock (the single slow-log
entry). The 1.13.0 host changes measured here: `vm.swappiness=1`,
`ip_local_reserved_ports`, `netdev_budget 600/8000`, `directio 16m`,
`opcache.max_accelerated_files` 128256 -> 16384 (9.6k PHP files x 1.5,
rounded up by PHP to 32531 buckets), Aria page cache 108 -> 217 MB,
`node.processors: 16`. None of them moved a CPU-bound tier.

### Authenticated tier: what actually helps (PHP 8.5.12, idle host, 100 connections)

| Step | xf-guest-uncached | xf-member | xf-member-thread | wp-guest-uncached | wp-member |
|---|---:|---:|---:|---:|---:|
| widgets on, `localhost`, no cache | 1060 (94 / 134) | 845 (110 / 237) | 469 (226 / 285) | 250 (413 / 486) | 243 (434 / 716) |
| Members online / Trending / Featured widgets off | 1222 (75 / 185) | **1129 (88 / 123)** | 476 (223 / 282) | 253 (406 / 492) | 250 (426 / 528) |
| + XenForo `p:localhost` (persistent MariaDB) | **1328 (75 / 102)** | 1110 (90 / 131) | 459 (226 / 311) | WordPress 500 | WordPress 500 |
| Valkey + persistent, widgets back on | 1048 (95 / 127) | 912 (109 / 155) | 468 (223 / 295) | - | - |

- The three sidebar widgets cost a third of the authenticated throughput
  (845 -> 1129 req/s) and most of the tail latency; the forum list without
  them is CPU-bound in PHP, not in MariaDB. The report already recommended
  this; it is now backed by numbers from this host.
- A persistent MariaDB connection for XenForo adds 8-9% on the uncached
  guest page (one TCP/auth handshake less per request); the member page is
  unchanged (its cost is template rendering).
- **`define('DB_HOST', 'p:localhost')` breaks WordPress.**
  `wpdb::parse_db_host()` splits the value at the first colon and connects
  to host `p`, so every page is "Error establishing a database connection"
  (HTTP 500 for the whole run). The optimize report used to recommend it;
  1.13.0 flags a `p:` WordPress host as broken instead and no longer counts
  a plain host as an issue (WordPress core has no persistent-connection
  option).
- The thread page (476 req/s, 223 ms) is the slowest XenForo member tier:
  it renders 15 posts with bbcode and attachments per request and is pure
  PHP CPU.

### PHP 8.4 OPcache JIT through the script's own switches (XenForo, widgets off, persistent + Valkey)

The host was moved to PHP 8.4.27 with `--purge --php ver=8.5` and `--basic
--php ver=8.4` (64 s; both sites kept working on the new socket), then
`SETUP_PHP_JIT` drove `--optimize` (graceful PHP reload each time, the
OPcache file cache wiped before the measurement; the `[PATH=]` section kept
`opcache.jit` off for the WordPress root, verified with the status probe:
XenForo root `on=true`, WordPress root `on=false`, 837 KB compiled).

| Scenario | JIT off | tracing (WordPress roots off) | tracing everywhere |
|---|---:|---:|---:|
| xf-guest-uncached | 1109 (89 / 130) | 1132 (88 / 123) | 1110 (88 / 145) |
| xf-member | 959 (104 / 156) | 978 (102 / 150) | 980 (102 / 145) |
| xf-member-thread | 485 (216 / 288) | **509 (207 / 281)** | 506 (207 / 280) |

The tracing JIT is worth 2-5% on the XenForo tiers on 8.4 (the thread page
most, as in 1.12.0) and nothing crashed; the default stays off because the
php-fpm 8.3 segfault on a live WordPress site still stands. The WordPress rows of this run are not reported: they answered
"Too many connections" for 80% of the requests, which exposed the last
1.13.0 fix below.

### `max_connections` and persistent connections (found by this run)

With XenForo on `p:localhost`, each of the 144 PHP workers keeps one MariaDB
connection open for its lifetime; the WordPress requests served by the same
workers then open a second, transient connection, so the pool needed up to
288 connections against the `workers x 1.25 + 50 = 230` ceiling
(`Max_used_connections` 231, `Aborted_connects` 26,713). 1.13.0 counts the
XenForo configs with a persistent host and allows one extra connection per
worker for each of them (`144 x (1 + 1) x 1.25 + 50 = 410` here); the
optimize report says so. The clean WordPress JIT comparison was not repeated
in this session (credit limit); the 1.12.0 table for PHP 8.4 remains the
reference (JIT off vs tracing within 3-4% on WordPress).

## setup.sh 1.12.0 - dev-host re-validation and OPcache JIT benchmark (2026-11-09)

Host: dev host, 16 threads / 27.2 GiB / NVMe, Ubuntu 26.04.1, wiped to the
557-package baseline, installed with `--basic --angie --php --mariadb --valkey
--elastic --others all --domain xf.test.local app=xf ... --domain
wp.test.local app=wordpress ...` (2 min 24 s), then `--optimize` (11 s): the
post-install and post-optimize snapshots of 308 managed files were identical
except for the crontab's install-timestamp comment. XenForo 2.3.13 (CLI
`xf:install`, friendly URLs, 50 members / 150 threads / 2,400 posts seeded
through XF's own services) and WordPress 7.1.4 (`wp_install()` from the CLI,
10 subscribers / 200 posts / 996 comments, `/%postname%/` permalinks) were
installed into the two vhosts; a second `--optimize` then capped the pool at
64 workers (4 per core), enabled the WordPress guest cache and hardened
`wp-config.php`.

Load generator: `oha` from an Apple-silicon Mac over Wi-Fi (link-bound for
the cached guest tiers; the uncached and member tiers are server-CPU-bound at
100% and comparable between runs), 15 s per scenario, 200 connections for the
cached guest pages and 100 for everything else; `collect-metrics.sh` sampled
the server every 5 s. "uncached" guest requests carry a cookie that bypasses
the guest cache without being a login (`xf_session=bench`,
`comment_author_bench=1`); member requests carry a real session cookie.
Health counters (php-fpm segfaults, `max children reached`, slow log, Angie
error logs, MariaDB slow queries, journal errors) were zero before and after
every run.

### Per-application JIT switch (PHP 8.5.12, deb.sury.org)

The per-application mechanism was verified on the pool: with
`opcache.jit=tracing` pool-wide and a `[PATH=/var/www/wp.test.local/public]`
section setting `opcache.jit=off`, `opcache_get_status()` fetched through the
XenForo root reported `on=true` and through the WordPress root `on=false`
(both with the cache bypassed).

### PHP 8.4 (deb.sury.org), OPcache JIT

PHP 8.4 was installed with `--purge --php ver=8.5` followed by `--basic --php
ver=8.4` (the documented version switch; XenForo and WordPress kept working
on the new socket).

| Scenario | JIT off req/s (p50 / p99 ms) | tracing 64M, file cache cleared | tracing 64M, file cache kept |
|---|---:|---:|---:|
| xf-guest-cached | 8350 (23 / 39) | 8552 (23 / 41) | 8300 (24 / 38) |
| xf-guest-uncached | 1120 (57 / 87) | 1152 (55 / 87) | 1077 (59 / 87) |
| xf-guest-thread-u | 645 (100 / 137) | 672 (97 / 131) | 617 (106 / 143) |
| xf-member-home | 957 (68 / 97) | 986 (65 / 93) | 851 (71 / 182) |
| xf-member-forum | 670 (97 / 134) | 699 (93 / 128) | 628 (100 / 226) |
| xf-member-thread | 478 (142 / 186) | 500 (136 / 179) | 467 (145 / 191) |
| wp-guest-cached | 4307 (44 / 100) | 4186 (46 / 89) | 4563 (43 / 79) |
| wp-guest-uncached | 252 (261 / 343) | 261 (253 / 330) | 247 (265 / 368) |
| wp-guest-post-u | 229 (287 / 433) | 232 (277 / 662) | 226 (289 / 431) |
| wp-member-home | 244 (276 / 420) | 253 (265 / 393) | 241 (280 / 436) |
| wp-member-post | 223 (301 / 429) | 231 (291 / 413) | 221 (305 / 436) |

The first 8.4 pass (last column) was flat until `opcache_get_status()`
showed a 2.5 KB buffer use: scripts restored from `opcache.file_cache`
(`/var/cache/php/opcache`) are never JIT-compiled, and after a php-fpm
restart every script comes from that cache. With the directory cleared
before the restart the warm-up alone compiled 850 KB, and the tracing JIT
then gains 3-5% on every CPU-bound tier (XenForo member home 957 -> 986
req/s, member thread 478 -> 500, member forum 670 -> 699, WordPress
uncached 252 -> 261, member 244 -> 253; p50 3-5% lower) at 0.9 MB of
compiled code. Health counters stayed at zero (no segfault) in every run.
1.12.0 therefore leaves `opcache.file_cache` empty while `SETUP_PHP_JIT` is
on, defaults to off, and keeps WordPress roots off through the `[PATH=]`
section when it is on.

### Code changes measured after the review

The five reviews (PHP, MariaDB, Angie, Valkey/Elasticsearch, OS/CLI) and the
host runs produced the 1.12.0 fixes listed in CHANGELOG.md; the ones with a
measured effect on this host: `--optimize` now reloads Angie once per run
instead of twice (and not at all when the tree is unchanged), the first
`--optimize` on a host with `valkey.conf` changes keeps the cache (the
online `CONFIG SET` loop no longer fails on `io-threads-do-reads`), Valkey
starts at 434 MB instead of 128 MB on this 27 GB host, and XenForo PHP
responses carry HSTS and Referrer-Policy again.

## setup.sh 1.11.0 - dev-host audit run and XenForo profiling (2026-11-09)

Host: dev host, 16 threads / 27.2 GiB / NVMe (Crucial P3 Plus), Ubuntu 26.04.1,
Angie 1.12.4, PHP 8.5.12, MariaDB 11.8.6, Valkey 9.0.4, Elasticsearch 9.5.6,
reached over **Wi-Fi** only (the wired port had no carrier), so every
link-bound number tops out around 90 MB/s. The host was wiped to the
557-package headless baseline, installed in 1 min 42 s with `--basic --angie
--php --mariadb user=demo pass=temp --valkey --elastic --others all --domain
xf.test.local app=xf db=xenforo user=xfuser pass=...` from the local
`server-configs-nginx` checkout (`CONFIG_SOURCE_DIR`), then `--optimize`
was run: the 241-file configuration snapshots before and after were
identical apart from the crontab's install-timestamp comment. Static checks
(`bash -n`, shellcheck), the 101-case dry-run matrix, the tuning suite (439
checks before the changes, 479 after), `--optimize --dry-run`,
`--optimize`, `--diagnostics`, `--restart-all --dry-run`, `--restart-all`
and `--purge all` all completed without errors on the live host.

Load generator: `oha` 1.16.0 on the Mac mini (`run-stress-remote.sh`, 200
connections, 15 s per scenario, HTTPS keep-alive, Mac exempted from the rate
limiter with `SETUP_LIMIT_REQ_EXEMPT`); `collect-metrics.sh` sampled the
server every 5 s.

| Scenario | req/s | p50 | p90 | p99 | Status |
|---|---:|---:|---:|---:|---|
| static | 21,400 | 9.2 ms | 11.5 ms | 14.0 ms | 200 only |
| php-hello | 20,438 | 7.8 ms | 9.7 ms | 11.9 ms | 200 only |
| mariadb-json | 18,263 | 8.3 ms | 10.4 ms | 13.0 ms | 200 only |
| valkey-json | 16,637 | 8.7 ms | 10.9 ms | 13.1 ms | 200 only |
| elasticsearch (100 conns) | 9,777 | 8.9 ms | 14.1 ms | 28.4 ms | 200 only |
| node-proxy | 18,133 | 10.8 ms | 13.6 ms | 17.0 ms | 200 only |
| full-uncached-200 | 7,067 | 19.8 ms | 26.2 ms | 35.0 ms | 200 only |
| full-cached-200 | 21,120 | 9.3 ms | 11.7 ms | 14.4 ms | 200 only |
| slow-1s-200 | 148 | 1.02 s | 1.10 s | 1.24 s | 200 only |

Within a few percent of the 1.9.0 run below. Server-side samples showed no
PHP-FPM listen-queue growth or `max children reached`, no MariaDB slow
queries, disk temp tables or aborted connects, no Valkey evictions or
rejections, and no Elasticsearch search rejections. The only journal errors
during the runs came from the udev I/O rule firing on partitions (fixed in
1.11.0).

### XenForo 2.3.13: guest and member tiers

Installed into the `--domain xf.test.local app=xf` vhost from the local
archive (CLI `xf:install`, friendly URLs on) and seeded through XF's own
services (`XF\Service\User\RegistrationService`, `Thread\CreatorService`,
`Thread\ReplierService`) with 50 members, 150 threads and 2,400 posts.
Guest runs use 200 connections, uncached-guest and member runs 100, 12 s
each; "uncached guest" sends a dummy `xf_session` cookie to bypass the
guest cache.

| Tier / scenario | 144 workers (plan) | 48 workers | 64 workers (app cap) |
|---|---:|---:|---:|
| guest, cached home | 8,084 req/s, p50 24 ms | 8,191, 24 ms | 8,767, 22 ms |
| guest, cached thread | 6,465, 29 ms | 6,843, 28 ms | 7,033, 28 ms |
| guest, uncached home | 1,146, **87 ms** (p99 125) | 1,168, **41 ms** (p99 61) | 1,149, 56 ms (p99 79) |
| guest, uncached thread | 712, 143 ms | 706, 69 ms | 719, 91 ms |
| member home | 934, **107 ms** (p99 150) | 949, **51 ms** (p99 73) | 883, 73 ms (p99 102) |
| member thread | 516, 205 ms | 500, 101 ms | 495, 137 ms |
| member forum view | - | 687, 72 ms | 659, 100 ms |

| Static asset `/js/xf/core-compiled.js` (177 KB, 200 conns) | req/s | server CPU |
|---|---:|---|
| dynamic Brotli/gzip per request (`brotli_static off`, no siblings) | 1,859 (br) / 1,719 (gzip) / 512 (identity, 88 MB/s link limit) | **50-89%** of 16 cores |
| precompressed siblings (`SETUP_PRECOMPRESS_ASSETS=1`) | 1,675 (br) / 1,825 (gzip) / 562 (identity) | **2-5%** |

Findings and what was changed:

- **Guest pages are solved by the edge cache; the remaining origin cost was
  compression.** Cached guest pages are link-bound (8k req/s at 22 ms p50 is
  the Wi-Fi round trip, server ~20%). Every static-asset request was
  compressed on the fly (41% of the host for cached HTML was already fixed in
  1.9.0 by keying the cache on encoding); the JS/CSS assets a first-time
  visitor or a crawler fetches cost up to 89% of the host at under 2k req/s.
  1.11.0 adds opt-in precompressed siblings with `brotli_static`/`gzip_static`
  (2,575 files for this board, 50 s for the first `brotli -q 11` pass, no-op
  afterwards) and a 5-minute cron refresh; the same request rate then costs
  2-5%. It stays off by default for CDN-fronted origins.
- **The member tier is PHP CPU-bound and over-provisioned by the memory
  plan.** 144, 64 and 48 workers all deliver ~900-950 member req/s at 100%
  CPU; only latency changes (p50 107 / 73 / 51 ms). 1.11.0 caps the pool at
  4 workers per core (3 on a VPS) when every PHP vhost is XenForo/WordPress
  with a local database; 4 rather than 3 leaves headroom for the I/O-bound
  requests those applications still have (`proxy.php` image proxy,
  attachment downloads).
- MariaDB stayed below 20% CPU in every member scenario with no slow
  queries or disk temp tables.

Packages added to the 557-package baseline by this run: the 81 packages
listed for 1.9.0 (`angie ... valkey-tools`, without `fail2ban`, which 1.10.0
removed) plus `brotli` (`SETUP_PRECOMPRESS_ASSETS=1`) and the test tooling
`shellcheck`. `--purge all` stopped every service and restored the recorded
originals; `restore-baseline.sh` then purged the packages, trees, data and
state and left an empty package diff against the baseline.

## setup.sh 1.9.0 - dev-host re-validation from a macOS workstation (2026-11-09)

Host: dev host, 16 threads / 27.2 GiB / NVMe (Crucial P3 Plus), Ubuntu 26.04.1,
Angie 1.12.4, PHP 8.5.12 (144 static workers), MariaDB 11.8.6, Valkey 9.0.4,
Elasticsearch 9.5.6. The host was wiped to its 557-package headless baseline,
installed with `--basic --angie --php --mariadb --valkey --elastic --others
all --domain ...` from the refactored script, then `--optimize` was run: the
configuration snapshots before and after `--optimize` were byte-identical
(1.8.59 differed in the MariaDB buffer pool, sized from stale log files).

Load generator: `oha` 1.16.0 on an Apple-silicon Mac mini over 1 GbE
(`tests/stress-site/run-stress-remote.sh`, 200 connections, 15 s per
scenario, HTTPS keep-alive); `collect-metrics.sh` sampled the server every 5 s.

| Scenario | req/s | p50 | p90 | p99 | Status | Peak server CPU |
|---|---:|---:|---:|---:|---|---|
| static | 21,360 | 9.1 ms | 11.5 ms | 14.2 ms | 200 only | ~15% |
| php-hello | 21,023 | 7.6 ms | 9.4 ms | 12.2 ms | 200 only | ~50% |
| mariadb-json | 17,168-18,628 (re-runs) | 8.2 ms | 10.2 ms | 12.8 ms | 200 only | ~60% |
| valkey-json | 17,944 | 8.4 ms | 10.3 ms | 12.4 ms | 200 only | ~55% |
| elasticsearch (100 conns) | 9,745 | 8.8 ms | 13.5 ms | 34.3 ms | 200 only | ~60% |
| node-proxy | 18,159 | 10.7 ms | 13.5 ms | 17.0 ms | 200 only | ~20% |
| full-uncached-200 | 7,214 | 19.6 ms | 24.5 ms | 32.2 ms | 200 only | 94% (CPU bound) |
| full-cached-200 | 23,365 | 8.4 ms | 10.3 ms | 12.6 ms | 200 only | ~20% |
| slow-1s-200 | 142 | 1.02 s | 1.05 s | 1.07 s | 200 only | pool saturated |

Findings:

- **The rate limiter, not the stack, had been the ceiling of every earlier
  external run.** With the stock geo whitelist the same suite reported ~20k
  req/s per PHP scenario, but 99.5% of those responses were `429` (wrk, used
  before, does not report status codes). Angie also wrote one warning per
  rejection: 1.18 M lines / 266 MB of `stress.invalid.error.log` in two
  minutes. 1.9.0 sets `limit_req_log_level info` and adds
  `SETUP_LIMIT_REQ_EXEMPT` for the load generator; the exempt run above is
  the first valid remote measurement of this host.
- The static/cached/PHP-hello scenarios are bound by the single client and
  the LAN round trip (~8 ms p50 at 200 connections, server 15-50% busy), so
  they are not CPU-ceiling numbers; the loopback suite in `run-stress.sh`
  remains the ceiling test. `full-uncached` is the only scenario that
  saturates the server (94% CPU at 7.2k req/s, java ~35%, mariadbd ~14%,
  Angie workers ~9% each).
- No listen-queue overflows, no PHP-FPM `max children reached`, no MariaDB
  slow queries or disk temp tables, no Elasticsearch search rejections, no
  journal errors during the runs. TIME_WAIT peaked at 64k on the server
  (`tcp_tw_reuse=1`, loopback TCP to Elasticsearch/Node per request).
- The first MariaDB scenario after the fresh install measured 13.7k req/s
  with a 125 ms p99 (cold buffer pool/thread pool); two immediate re-runs
  gave 17.2k and 18.6k with a 13 ms p99, so the table shows the re-runs.

Packages added to the 557-package headless baseline by the full-stack test
(85, from `dpkg-query` minus the saved baseline; `shellcheck` and
`libfcgi-bin` are test tooling, everything else was installed by `setup.sh`
or pulled in as a dependency):

`angie angie-module-brotli apt-transport-https cpufrequtils curl elasticsearch
fail2ban fontconfig-config fonts-dejavu-core fonts-dejavu-mono galera-4 gawk
gifsicle git git-man libabsl20260107 libaio1t64 libaom3 libargon2-1 libavif16
libcpufreq0 libdav1d7 libdbi-perl libdeflate0 liberror-perl libfcgi-bin
libfcgi0t64 libfontconfig1 libgav1-2 libgd3 libheif-plugin-aomdec libheif1
libimagequant0 libjbig0 libjpeg-turbo8 libjpeg8 liblerc4 libmariadb3 libmpfr6
libnvme1t64 libpcre2-posix3 libsensors-config libsensors5 libsharpyuv0
libsodium23 libtiff6 liburing2 libwebp7 libx11-6 libx11-data libxau6 libxcb1
libxdmcp6 libxpm4 libxslt1.1 libyuv0 libzip5 mariadb-client
mariadb-client-core mariadb-common mariadb-server mariadb-server-core
mysql-common nodejs nvme-cli php-common php8.5-cli php8.5-common php8.5-curl
php8.5-fpm php8.5-gd php8.5-gmp php8.5-igbinary php8.5-mbstring php8.5-mysql
php8.5-readline php8.5-redis php8.5-xml php8.5-zip shellcheck smartmontools
socat sysstat valkey-server valkey-tools`

A restore script (`restore-baseline.sh`, kept on the host) purges this set
plus the service trees, data directories, state and the stress site and
returned the host to an empty diff against the baseline before each fresh
install in this session.


### XenForo 2.3.13 on the 1.9.0 host: guest and member tiers (2026-11-09)

XenForo 2.3.13 was installed into the `--domain xf.test.local app=xf` vhost
(CLI `xf:install`, friendly URLs on) and seeded through XF's own services with
50 members, 150 threads and 2,250 posts. Measured from the Mac mini over
**Wi-Fi** (the dev host's wired port had no carrier), 12-15 s runs, so absolute
guest numbers are link-bound; the member and uncached-guest numbers are
server-CPU-bound and comparable.

| Tier / scenario | Config | req/s | p50 | p99 | Server |
|---|---|---:|---:|---:|---|
| guest, cached home (200c, `X-5m-Cache: HIT`) | default | 8,190-8,250 | 24 ms | 38-44 ms | 41% CPU (Brotli per hit), ~67 MB/s |
| guest, cached home, `Accept-Encoding: identity` | default | 2,614 | 59 ms | 200 ms | 1-6% CPU, ~92 MB/s = Wi-Fi limit |
| guest, cached thread page (200c) | default | 6,240 | 30 ms | 67 ms | link-bound |
| static `css.php` (200c) | default | 20,513 | 9 ms | 15 ms | client-bound |
| guest, uncached home (100c, cookie bypass) | default, 144 workers | 1,111 | 90 ms | 131 ms | 98-100% CPU |
| guest, uncached thread (100c) | default, 144 workers | 715 | 142 ms | 191 ms | 100% CPU |
| member home (100c) | default, 144 workers | 967 | 104 ms | 149 ms | 100% CPU |
| member thread (100c) | default, 144 workers | 536 | 197 ms | 258 ms | 100% CPU |
| member forum list (100c) | default, 144 workers | 649 | 153 ms | 249 ms | 100% CPU |
| member home / thread, guest uncached home | + `--php children=48` (3 x cores) | 993 / 555 / 1,140 | **47 / 88 / 42 ms** | **71 / 133 / 65 ms** | 100% CPU |
| member home (200c) | 48 workers | 1,023 | 48 ms | 68 ms | 100% CPU |
| member home | 48 workers, forum-list sidebar widgets removed | 965 | 50 ms | 73 ms | no change on this data set |

Findings and what was changed:

- **Guest tier is solved by the edge cache; the remaining cost is per-hit
  compression.** Every cached hit was Brotli-compressed by Angie (level 5)
  because the cache held the identity body: 41% of 16 cores at 8k req/s,
  about 0.8 ms CPU per page. XenForo gzips its own output (level 9) when the
  client accepts gzip, but the cache key did not vary on encoding, so the
  first visitor's encoding was served to everyone for the TTL. 1.9.0 adds a
  normalised `$setup_cache_enc` (gzip or plain) map and appends it to the
  XenForo cache key, so a gzip client primes a gzip entry that is served
  without recompression and an identity client never receives gzip bytes.
- **A cached 301 outlives a configuration change.** `fastcgi_cache_valid 301
  404 24h` kept the pre-friendly-URL `/ -> /index.php` redirect for 24 h after
  friendly URLs were enabled, which made `/` a redirect loop for guests until
  the cache was purged. Purge `/home/nginx_cache` after changing XF's URL
  options; a shorter 301 TTL in the Angie repository would limit the blast
  radius.
- **The member tier is PHP CPU-bound at ~15 ms per page**, not database
  bound: MariaDB stayed at 14-18% CPU with no slow queries or disk temp
  tables.
- **Fewer PHP workers, same throughput, half the latency.** The 144-worker
  pool (sized by the memory plan) and a 48-worker pool (3 x cores) deliver
  the same ~1,000 req/s, but p50 drops from 102 ms to 47 ms and p99 from
  156 ms to 71 ms because a CPU-bound app gains nothing from 9 workers per
  core except contention. For XenForo on a host like this, pass
  `--php children=$((3 * $(nproc)))`; the memory plan then reserves the
  freed RAM for the page cache.
- Removing the featured/trending/members-online sidebar widgets did not
  change the member home page on this seeded board (the page was already
  35 KB); the +39% recorded on an earlier host depended on live widget data.


## Earlier validation runs (1.4.0 - 1.8.50)

Condensed record of the sessions before 1.9.0. Throughput figures are
`run-stress.sh` loopback runs (8 threads / 200 clients, load generator on the
tested host) unless the row says otherwise. Remote runs before the 1.9.0
rate-limiter exemption used `wrk`, which does not report status codes, so
they are indicative rather than ceilings.

| Release | Date | Host | static | PHP hello | Full-stack uncached | Full-stack cached | Finding |
|---|---|---|---:|---:|---:|---:|---|
| 1.4.0 | 2026-11-03 | 16 vCPU / 27.2 GiB | 258,491 | 117,403 | 7,168 | 181,987 | Baseline after the rate-limit, OPcache, thread-pool and Unix-socket fixes; remaining p99 tails were client ephemeral-port exhaustion |
| 1.6.0 | 2026-11-03 | 8 vCPU / 15.1 GiB VPS | 94,056 | 43,119 | 2,525 | 66,951 | CPU-bound on uncached PHP; FastCGI Unix socket +9%; cache ~27x on the same page |
| 1.6.0 soak | 2026-11-03 | same VPS | - | - | 3,212 (50c, 15 min) | 67,010 (200c, 5 min) | Zero errors; access logs reached 2.6 GB, which led to buffered logging and logrotate caps |
| 1.6.7 | 2026-11 | 16 vCPU / 30 GiB VPS | 181,190 | 124,445 | 7,398 | 169,602 | WordPress guest cache 242 -> 9,972 req/s; Valkey socket vs TCP measured; Node 4 -> 8 workers +16% |
| 1.6.8 | 2026-11 | 48 vCPU / 125 GiB dedicated | 130,949 | 112,498 | 6,601 | 135,207 | 500 clients exposed a MariaDB socket backlog and 500-connection cap; fixed with `back_log` and host-scaled `max_connections` |
| 24.04 `--optimize` | 2026-11 | 12 vCPU / 62.7 GiB live Ubuntu 24.04 | - | - | - | - | PHP-FPM migrated to the Unix socket (192 workers), 25 GB pool, Valkey 6.4 GB; second run idempotent; live XenForo stayed up |
| 1.6.11 | 2026-11-04 | 48 vCPU / 125 GiB dedicated | 128,738 | 117,206 | 6,163 | 128,811 | Re-validation after the socket migration; 280k static / 179k cached in the aggressive run; no errors |
| Remote origin | 2026-11-04 | 12 vCPU Ubuntu 24.04 origin, `wrk` over HTTPS | 29,118 (RTT-bound) | - | 2,844-2,972 | 4,363 | Uncached PHP CPU-bound at 0% idle with 128 workers; no server-side errors |
| 1.8.36 | 2026-11-05 | 8 vCPU / 15.1 GiB VPS | 156,990 | 68,619 | 3,618 | 93,116 | Every service at 94-100% CPU; WordPress cached 9,028 req/s; Valkey ~200k ops/s on one core |
| 1.8.50 | 2026-11 | dev host, 16 threads / 27.2 GiB / NVMe | 273,123 | 154,058 | 7,686 | 197,738 | Memory plan at 64 MB/worker (144 workers), ES heap 3 GB; XenForo guest HIT 41.9k/35.0k vs logged-in 983/936 req/s |

Durable findings behind the current defaults:

- Guest-page caching is the largest win on every host (2.5k -> 67k on 8 vCPU, 7.7k -> 198k on the dev host for the same page; WordPress 242 -> 9,972); the logged-in and POST bypasses were confirmed each time.
- PHP-FPM over `/run/php/php-fpm.sock` beat loopback TCP (+9% php-hello) and is the default everywhere.
- MariaDB and Valkey on Unix sockets removed the worst p99 tails; per-request loopback TCP (Elasticsearch, Node) exhausts the ephemeral port range, so TIME_WAIT is watched in later runs.
- Valkey: socket 132k/113k vs TCP 70k/76k SET/GET ops/s; one core tops out around 200k ops/s.
- MariaDB `pool-of-threads`, `back_log=65535` and host-scaled `max_connections` fixed the 500-client failure; `Aborted_connects` and `Slow_queries` stayed 0 afterwards.
- The uncached full-stack page is CPU-bound (~2.5-3.6k req/s on 8 vCPU, ~7.2-7.8k on 16 threads), not blocked on one service.
- A load generator sharing the server's cores inflates client-side p99 (Angie `$request_time` p50 was ~4.8 ms while `wrk` reported 900 ms tails); measure from another machine for final numbers.
- XenForo's authenticated ceiling is application work (the per-request `xf_job` upsert); disabling the forum-list widgets was the real win.
- Elasticsearch warms from ~7k to ~15.6k searches/s, so suite order matters for that row.
- Restart `php<ver>-fpm` after deploying new PHP files (`realpath_cache_ttl=43200` caused "Unable to open primary script" twice).
