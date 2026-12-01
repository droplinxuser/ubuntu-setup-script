# Full-stack stress test reports

One section per audit cycle, newest first, from 1.22.0 on.  The current
cycle report is `AUDIT-20261201-1.22.41.md`.  Older cycle reports and the
1.21.x sections of this file were removed from the tree;
every one is still in git history, for example
`git show b066be9:tests/stress-site/RESULTS.md` (sections back to 1.19.1)
or `git show b066be9:tests/stress-site/AUDIT-20261130-1.22.36.md`.

## 1.22.47 — Xeon E-2236 (2026-12-02)

HTTP/3 removed, guest-cache fixes; functional tests only (the cycle was
paused before its A/B).  Baseline recorded for the next A/B: XenForo
2.3.14 (seeded: 20k users, 10k threads, 100k posts; XFES, SV Redis), PHP
8.5.13, nginx recipe 8, nginx and PHP BOLTed, clock pinned at 3.6 GHz,
5 rounds (`ab-rounds.sh`, `xf-audit.tiers`, 100 connections, 10 s).

| Tier | req/s [min-max] | p99 |
|---|---:|---|
| guest home (cached) | 144,360 [140,952-147,932] | 0.77 ms |
| guest thread (cached) | 106,300 [105,266-108,923] | 1.34 ms |
| guest home (uncached) | 393 [391-395] | 336 ms |
| guest thread (uncached) | 297 [296-301] | 435 ms |
| member home | 349 [346-351] | 360 ms |
| member thread | 231 [230-232] | 654 ms |

The thread tiers are below 1.22.41's because this seed's median thread is
a heavier page; compare within one host state only.

- Suites: test-tuning 3,928/0 and dry-run matrix 278/0 (1.22.46, pristine
  host); security probe 38/0 and guest-cache cookie test 60/0 (APPS=xf,
  1.22.47 tree); production exercise 0 unexpected responses.
- `--optimize` 1.22.46 -> 1.22.47: UDP 443 sockets 16 -> 0, vhost edit
  limited to the two http3.conf includes, nginx recipe 7 -> 8; repeat run
  changes nothing.

## 1.22.46 — Xeon E-2236 (2026-12-02)

Application 404s through the compiled-in page (`app404_patch`).  XenForo
2.3.14 (PLAIN deploy, guest cache on), 1.22.45 vs 1.22.46 nginx LTO builds
(`build-arm`), same tree, clock pinned at 3.6 GHz, 5 rounds rotated, wrk 4
threads / 32 connections / 15 s, `Accept-Encoding: gzip, deflate, br`.

| Tier | 1.22.45 | 1.22.46 | p99 |
|---|---:|---:|---|
| guest home (cached) | 116,878 | 119,250 (+2.0 %, ranges overlap) | 0.56 -> 0.50 ms |
| random-URL thread 404 (PHP each) | 2,311 | 2,360 (+2.1 %) | 494.5 -> 494.9 ms |

Functional: XenForo, Chevereto 4.5.9 Pro and WordPress-style vhosts; HTML
404s replaced (plain and gzip), JSON/XML/AJAX/API/POST and valid pages
unchanged, guest cache stores the 404 marker after two misses, opt-out works.

## 1.22.45 — Xeon E-2236 (2026-12-02)

Compiled-in neutral error page vs nginx's stock page.  nginx 1.31.10 LTO
builds (`build-arm`, no BOLT), same tree (`switch-nginx-arm.sh ngtree-*`),
clock pinned at 3.6 GHz, 5 rounds with rotated arm order, wrk 4 threads /
64 connections / 15 s on loopback, a random URL per request (no file cache
help for either arm).

| Flood | stock | neutral page | p99 | nginx CPU / request |
|---|---:|---:|---|---|
| 404, gzip/br client | 143,179 | 186,998 (+30.6 %) | 0.74 -> 0.38 ms | 53.6 -> 30.8 ms/kreq (-42.6 %) |
| 403, gzip/br client | 150,224 | 185,938 (+23.8 %) | 0.64 -> 0.39 ms | |
| 404, no Accept-Encoding | 194,155 | 190,071 (-2.1 %, ranges overlap) | 0.38 -> 0.38 ms | 30.80 -> 30.99 ms/kreq (+0.6 %, ranges overlap) |

- Rejected on the way: a 1.9 KB page compressed per request (gzip floods
  -17 to -21 % req/s; plain +2.3 % CPU, ranges apart).
- Valid responses (20 cases) are identical between the two binaries; a
  live `--optimize` commented out the cosmetic vhost `error_page` lines and
  kept the routing ones.  test-tuning 3926/0, t-net 118/0.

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

Full report: `git show b066be9:tests/stress-site/AUDIT-20261130-1.22.36.md`.  XenForo only (seeded: 20k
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

Full report: `git show b066be9:tests/stress-site/AUDIT-20261130-1.22.34.md`.  XenForo only (seeded: 20k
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

Full report: `git show b066be9:tests/stress-site/AUDIT-20261127-1.22.5.md`.  XenForo only; an option at least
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

Full report: `git show b066be9:tests/stress-site/AUDIT-20261126-1.22.4.md`.  First AMD host (Zen 5, 6C/12T,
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

Full report: `git show b066be9:tests/stress-site/AUDIT-20261126-1.22.3.md`.  Replicas of deb-package hosts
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

Full report: `git show b066be9:tests/stress-site/AUDIT-20261126-1.22.2.md`.  Clock pinned at 3.6 GHz, 5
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
`git show b066be9:tests/stress-site/AUDIT-20261125-1.22.0.md`.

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
