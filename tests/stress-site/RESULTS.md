# Full-stack stress test reports

One section per audit cycle, newest first, from 1.22.0 on.  The current
cycle report is `AUDIT-20270102-1.22.106.md`.  Older cycle reports and the
1.21.x sections of this file were removed from the tree;
every one is still in git history, for example
`git show b066be9:tests/stress-site/RESULTS.md` (sections back to 1.19.1)
or `git show b066be9:tests/stress-site/AUDIT-20261130-1.22.36.md`.

## 1.22.106 against 1.22.105 (2027-01-02)

No measurable difference on cached, PHP-built and static pages; numbers and method
in `AUDIT-20270102-1.22.106.md`.

## 1.22.101: nginx tree 1.7.42 against 1.7.41 (2027-01-01)

Xeon E-2236 test host, clock not pinned.  Only the location that fetches the
Anubis challenge changed, so only that was measured: one private nginx (2
workers, plain HTTP on loopback, a stand-in for Anubis), 4 keep-alive
connections, 3 rotated rounds of 5 s, means.

| | 1.7.41 | 1.7.42 | control |
|---|---:|---:|---:|
| challenge page, requests/s | 62,712 | 63,009 | 64,616 |

No difference beyond noise.

## 1.22.100: nginx tree 1.7.41 against 1.7.40 (2027-01-01)

Xeon E-2236 test host, clock not pinned.  Three private nginx copies (2
workers each, own network namespace, HTTPS on loopback): 1.7.40, 1.7.41 and a
second copy of 1.7.40 as control.  Real XenForo copy with Anubis in front.  6
rounds with rotated order, medians; difference per value against 1.7.40.

| | 1.7.40 req/s | 1.7.41 | control | p50 | 1.7.41 | control |
|---|---:|---:|---:|---:|---:|---:|
| stored guest page | 57,685 | +2.1 % | +3.7 % | 0.56 ms | -3.3 % | -4.9 % |
| member, thread | 149 | -0.9 % | +1.2 % | 79.3 ms | +0.2 % | -0.4 % |
| member, forum | 170 | +0.5 % | -0.2 % | 70.0 ms | +0.1 % | +0.4 % |
| guest page made by PHP | 161 | -1.5 % | -0.5 % | 74.6 ms | +1.0 % | +0.2 % |
| profile card (AJAX) | 742 | -0.2 % | -0.3 % | 16.0 ms | -0.1 % | +0.1 % |
| challenge page | 16,265 | -0.7 % | +1.8 % | 1.86 ms | +0.2 % | -1.8 % |
| POST (PHP stand-in) | 21,805 | -0.5 % | +0.2 % | 1.36 ms | +0.5 % | -1.5 % |
| static file | 9,090 | +0.4 % | +0.3 % | 3.65 ms | -1.6 % | +4.4 % |

p99 of the PHP pages moved between -7 % and +4 % for both copies.  With 2,000
stored pages, 1,000 challenges and 40 member pages a second at the same time (3
rounds), Valkey GET (270,514 requests/s, +0.5 %, control +1.1 %) and MariaDB at
2,000 queries a second did not change either.  All within the noise.

One hostile request, time to the answer:

| | 1.7.40 | 1.7.41 |
|---|---:|---:|
| login POST with 6,000 slashes | 1,918 ms | 17 ms |
| 16 KB address of `?&` | 424 ms | 15 ms |
| cookie of spaces and `%` (7 KB), 16 connections | 66 req/s | about 10,400 req/s |

The `setup.sh` part of 1.22.100 changes no tuning value and was not benchmarked.

## 1.22.93: mimalloc 3.7.2 and phpredis 6.3.0 against 3.7.3 and 6.4.0 (2026-12-26)

Xeon E-2236, clock pinned at 3.6 GHz, the same PHP 8.5.14 built twice (no
PGO), private php-fpm with 12 workers, a XenForo thread page of 207 KB through
nginx on loopback, 5 rounds with rotated order, medians, no errors.  The older
versions ran with `log_level = warning`, the newer with `error`.

| | 3.7.3 + 6.4.0 | 3.7.2 + 6.3.0 |
|---|---:|---:|
| 12 connections: req/s | 109 | 110 |
| p50 | 108.9 ms | 108.3 ms |
| p99 | 114.1 ms | 116.7 ms (ranges overlap) |
| one connection: p50 | 68.7 ms | 68.5 ms |
| memory of 12 workers (PSS) | 230 MB | 237 MB |

No difference in speed.  A worker ended by SIGSEGV left a line in the log at
`warning` and none at `error`.

## 1.22.92: Brotli level 2 instead of 1 (2026-12-26)

Xeon E-2236, `set-clock.sh 3600`, a separate nginx (4 workers on their own
cores, one port per level, plain HTTP on loopback) in front of the host's own
PHP-FPM, `Accept-Encoding: br, gzip`, PHP curl_multi as the load, 5 rounds with
rotated order, medians, no errors.

A XenForo 2.3 thread page made by PHP (172 KB plain), 24 connections:

| level | bytes | req/s | range | p50 | p99 | nginx CPU | one request alone |
|---|---:|---:|---:|---:|---:|---:|---:|
| Brotli 1 (before) | 33,236 | 167 | 161-169 | 142 ms | 155 ms | 0.95 ms | 44.3 ms |
| **Brotli 2** | 26,199 | 166 | 164-167 | 144 ms | 155 ms | 1.58 ms | 44.6 ms |
| Brotli 3 | 25,536 | 165 | 164-165 | 144 ms | 159 ms | 1.77 ms | 44.8 ms |
| Brotli 5 | 22,133 | 157 | 156-157 | 152 ms | 172 ms | 4.17 ms | 46.4 ms |
| gzip 4 | 26,887 | 164 | 164-166 | 145 ms | 159 ms | 1.81 ms | - |

Files from disk, compression only, 32 connections:

| level | thread page | req/s | core-compiled.js | req/s |
|---|---:|---:|---:|---:|
| 1 | 37,246 | 6,650 | 69,824 | 3,997 |
| 2 | 26,203 | 4,406 | 57,693 | 2,232 |
| 3 | 25,537 | 3,966 | 56,740 | 2,039 |
| 4 | 24,314 | 2,593 | 55,142 | 1,379 |
| 5 | 22,133 | 1,632 | 51,664 | 854 |
| 6 | 21,889 | 951 | 51,143 | 579 |

Not measured: TLS, and which encoding a CDN passes on to the browser.

## 1.22.91: Centrifugo's addresses refuse other methods without a log line (2026-12-25)

server-configs-nginx 1.7.37 (`limit_except`, 403) against 1.7.38 (`return
405`).  Xeon E-2236, `set-clock.sh 3600`, a separate nginx 1.31.11 per arm with
one worker on its own core, a stub behind it instead of Centrifugo, 24
keep-alive connections, 5 rounds of 2 s with the order swapped each round.
Medians:

| request to /connection/http_stream | arm | req/s | p50 | p99 |
|---|---|---|---|---|
| POST (served) | 1.7.37 | 47,406 | 504 us | 555 us |
| POST (served) | 1.7.38 | 46,660 | 512 us | 560 us |
| GET (refused) | 1.7.37 | 86,231 | 277 us | 298 us |
| GET (refused) | 1.7.38 | 110,663 | 216 us | 235 us |

A served request costs about 0.3 us more; each page asks once.  The refused
requests wrote 140 MB of error log on 1.7.37 and nothing on 1.7.38.

## 1.22.89 style sheet compression — Xeon E-2236 (2026-12-24)

XenForo 2.3.14 with a Redis CSS cache, one 346 KB sheet, HTTPS on loopback,
clock pinned at 3.6 GHz, 5 rounds with rotated order, wrk 4 threads / 5 s,
medians, no errors.  "All plain" means PHP never gets `gzip`, so nginx
compresses every answer.

| Request | ready gzip (today) | all plain, Brotli 1 | all plain, Brotli 5 |
|---|---:|---:|---:|
| sheet size | 48.4 KB | 58-68 KB | 43.5 KB |
| guest, cached, 64 conn: req/s | 28,391 | 4,580 | 1,021 |
| guest, cached: p50 / p99 | 1.66 / 3.31 ms | 11.9 / 26.1 ms | 61.1 / 104 ms |
| guest, cached: nginx CPU | 0.11 ms | 1.59 ms | 7.71 ms |
| member, not cached, 32 conn: req/s | 1,116 | 860 | 503 |
| member, not cached: p50 / p99 | 28.5 / 33.4 ms | 36.9 / 45.0 ms | 61.6 / 89.2 ms |
| one request, unloaded, member | 5.8 ms | 7.5 ms | 12.5 ms |
| guest home page: req/s | 41,939 | 40,892 | 39,053 (ranges overlap) |

- **Rejected:** Brotli 5 for every sheet: 5 KB less for 96 % less throughput.
- **Shipped:** level 5 only where nginx compresses a sheet anyway (no ready
  gzip copy yet).  With and without it, 5 rounds, sheets with a ready copy and
  the home page: guest sheet 28,693 / 28,890 req/s, uncached sheet 1,118 /
  1,115, guest home 42,783 / 42,019; all ranges overlap.

## 1.22.83 `sql=` import, old and new — EPYC 7401P, 12 threads (2026-12-16)

Private MariaDB 11.8.6 on 6 cores / 12 threads, NVMe.  Synthetic forum dump:
204 tables, 33 M rows (24 M in one table with 6 indexes, 7 M posts), 4.4 GB of
SQL, 1.7 GB as `.lz4`, 8.1 GB on disk.  One run per line; "old" is the 1.22.82
load without its refused statement.

| Load | Pool / redo | Time | Server CPU | On disk |
|---|---|---:|---:|---:|
| old | 128 MB / 256 MB | stopped after 31 min, 5.7 M of the 24 M rows | | |
| old | 12 GB / 3 GB | 841 s | 1,645 s | 10.0 GB |
| new, 6 connections, through `domain_provision_database` | 128 MB / 256 MB | 331 s | | |
| new, 8 | 128 MB / 256 MB | 336 s | 930 s | 8.2 GB |
| new, 8 | 12 GB / 3 GB | 321 s | 931 s | 8.2 GB |
| new, 4 | 12 GB / 3 GB | 323 s | 650 s | 8.1 GB |
| new, 12 | 12 GB / 3 GB | 334 s | 1,102 s | 8.2 GB |
| new, 8, indexes kept during the load | 12 GB / 3 GB | 218 s | 1,545 s | 9.9 GB |
| new, 8, `innodb_sort_buffer_size` 64 MB | 12 GB / 3 GB | 351 s | 963 s | 8.2 GB |
| new, 2, limited to 4 GB RAM and 1 core / 2 threads | 128 MB / 256 MB | 491 s; peak 2.9 GB, page cache included | | 8.1 GB |

The old load kept a second core busy for its whole length: the purge thread
(`ib_tpool_worker`) spins with a history length of 0-1 while one transaction
holds the table it wants to open.  It does not happen with short transactions.

## 1.22.82 Anubis gate with real XenForo and Anubis — Xeon E-2236 (2026-12-16)

Fresh install with `--nginx anubis=on`, seeded XenForo 2.3.14, PHP 8.6, 12
PHP workers.  `anubis-probe.sh` 72 pass, 0 fail (with the new checks for a
browser that moves from IPv4 to IPv6), `guest-cache-cookie-test.sh` 69/0,
`security-probe.sh` 77/0 with the gate off.

1,500 visitors without a pass, each from its own /64, each opening another
expired thread page (1.22.80 renews it in the background):

| Visitors at a time | Answered with the old copy | Wait median / p99 | Longest PHP queue | Member page meanwhile, slowest |
|---|---:|---:|---:|---:|
| 10 | 1,500 | 11 / 20 ms | 64 | 0.2 s |
| 200 | 1,500 | 67 / 149 ms | 867 of 1,536 | 1.8 s |

All 1,500 pages were renewed within seconds and nothing failed.  A second
pass within 10 seconds renewed none (one renewal per page every 10 seconds).

## 1.22.77 database freeze, PHP queue 1536 vs 49152 — Xeon E-2236 (2026-12-16)

`LOCK TABLES xf_session_activity WRITE` blocks every page.  Uncached guest
home, open loop for 60 s, visitors give up after 15 s; median of 3 rounds in
alternating order.

| Requests/s, freeze | 49152: answered | 1536: answered | 1536: instant 502 |
|---|---:|---:|---:|
| 100, 10 s | 6,000 of 6,000 | 6,000 of 6,000 | 0 |
| 300, 10 s | 18,000 of 18,000 | 16,667 of 18,000 | 1,333 |
| 100, 30 s | 4,121 of 6,000 | 3,060 of 6,000 | 1,391 |

Both queues are normal again within 0.1 s of the release.  Watchdog: pool
saturated at 600 requests/s for 150 s, and a 60 s freeze: no restart.  All
workers stopped with a full queue: restarted on the third failed probe, pages
answered again after about 70 s.

## 1.22.76 nginx tree A/B, settings, PHP queue — Xeon E-2236 (2026-12-16)

Seeded XenForo, PHP 8.6 PGO, clock 3.6 GHz, interleaved rounds
(AUDIT-20261216-1.22.76.md).

| Change | Result | Decision |
|---|---|---|
| nginx tree 1.7.29 vs 1.7.30 (search key, `_xfRoute` spellings, Anubis resources) | -0.5 to +1.8 %, within noise | shipped |
| `memory_limit` 128M instead of 512M | -0.5 to 0 %; pages peak at 12-35 MB | unchanged |
| Valkey `io-threads` 2 / 4 | -0.3 to +0.8 % | unchanged |
| `listen.backlog` 1536 instead of 49152 | normal load: -0.7 to +0.3 %; at 1.5x capacity 22,717 vs 8,608 pages answered in 60 s, back to normal after 3.7 vs 33.6 s | shipped in 1.22.77 (128 per worker) |

## 1.22.70 release A/B, Anubis 1.29.0 — Xeon E-2236 (2026-12-15)

Fresh 1.22.69 install, XenForo audit forum, clock 3.6 GHz, no PGO/BOLT
under load in either arm; 3 rounds each, not interleaved
(AUDIT-20261215-1.22.70.md).

| Tier | 1.22.69 | 1.22.70 | Verdict |
|---|---:|---:|---|
| guest home (cached) | 143,736 | 141,303 | within noise |
| guest thread (cached) | 107,865 | 108,082 | within noise |
| guest home (uncached) | 407 | 401 | within noise |
| guest thread (uncached) | 376 | 402 | not claimed (no PHP change) |
| member home | 362 | 360 | within noise |
| member thread | 292 | 309 | not claimed (no PHP change) |
| Anubis gate T1/T2/T3 (`bench-anubis.sh`) | 37,589 / 430 / 429 | 37,725 / 426 / 428 | within noise |

## 1.22.60 TLS, PGO huge pages and release A/B — Xeon E-2236 + AMD EPYC 7401P (2026-12-10)

Same forum and method as 1.22.58 (seeded XenForo 2.3.14, PHP 8.5 PGO +
BOLT, clock 3.6 GHz, `mitigations=off`, loopback HTTPS, 3 rounds rotated
on the Xeon, 6 on AMD, bodies confirmed).  Full method in
`AUDIT-20261210-1.22.60.md`.

| Change | Result | Decision |
|---|---|---|
| ECDSA P-256 vs RSA-2048 certificate | full handshakes/s +25 % (Xeon, p99 3.6 vs 30 ms), 2.1x (AMD) | every generated pair (operator decision) |
| `ssl_session_tickets on` | TLS 1.3 resumes only with tickets (AWS-LC); +15 % (Xeon) / +28 % (AMD) on top of ECDSA | on (operator decision) |
| `ssl_prefer_server_ciphers on` (AES-128) | AWS-LC keeps the client's TLS 1.3 order | closed |
| `huge_code_pages` working on PGO builds (recipe 6) | AMD +3.0 to +4.7 %, ranges apart; Xeon (BOLT) neutral | shipped |
| nginx tree 1.22.59 vs 1.22.60 (map/if merges, cache split) | AMD cached +6.3 / +4.5 %; Xeon -0.7 to +0.6 % | shipped |
| Anubis T1-T3, tree 1.22.59 vs 1.22.60 | within noise | — |
| 16 FPM workers (12) | -1.9 to 0 % | unchanged |
| JIT `aggressive` thresholds | 0 to +1.2 % | not adopted |
| `innodb_log_file_size = 1G` | -1.3 to +0.8 % (both hosts) | not adopted |
| `innodb_adaptive_hash_index = ON` | updates +9.7 % (AMD) / +13.7 % (Xeon) time | not adopted |

Uncached tiers after the release (Xeon, req/s): guest home 420-423,
guest thread 316-320, member home 372-377, member thread 245-248; cached
guest home ~145k, guest thread ~105k.

## 1.22.58 sweeps and release A/B — Xeon E-2236 (2026-12-10)

Same forum and method as 1.22.57 (seeded XenForo 2.3.14, PHP 8.5 with
PGO + BOLT, clock 3.6 GHz, `mitigations=off`, wrk -t4 -c100 over loopback
HTTPS, 3 rounds with the order rotated, bodies confirmed).  Full method in
`AUDIT-20261210-1.22.58.md`.

| Sweep | Result | Decision |
|---|---|---|
| JIT root/side traces and exit counters 8192 / 512 / 32768 (PHP: 1024 / 128 / 8192) | uncached +2.2 to +3.6 %, ranges apart; member p99 -5 to -8 %; JIT code 0.9 -> 2.0 MB | default on 3+ CPUs (AMD: -0.1 to +0.1 %, kept) |
| JIT limits 32768 / 1024 / 65536 | +1.1 to +2.6 % | not adopted (below 8192) |
| `innodb_log_write_ahead_size=4096` (drive reports 512) | inserts -2.5 % s, ranges apart; other loads equal | AMD: no load slower, key reads -3.8 %; default in 1.22.59 |
| `innodb_max_dirty_pages_pct_lwm=10` | no change | unchanged (0) |
| Cache HIT vs the same 15 KB body as a static file | 143.9-146.9k vs 146.1-147.2k req/s | no map/if rewrite (bound 1-2 %) |
| Route survey, 20 routes | static JS compressed per request: `core-compiled.js` 25,386 plain / 5,684 br / 2,706 gzip | open (operator decision) |
| php-fpm without pcntl/posix/phar (PHP 8.4, no PGO) | -1.1 to +0.7 %, ranges overlap | shipped (security, neutral; AMD +0.2 to +0.9 %) |

Release A/B (1.22.57 + tree 1.7.15 vs 1.22.58 + tree 1.7.16), req/s
median and change:

| Tier | 1.22.57 | 1.22.58 |
|---|---:|---:|
| guest home (cached) | 145,771 | 144,105 (-1.1 %) |
| guest thread (cached) | 109,082 | 111,475 (+2.2 %) |
| guest home (uncached) | 398 | 416 (+4.5 %) |
| guest thread (uncached) | 400 | 413 (+3.2 %) |
| member home | 358 | 371 (+3.6 %) |
| member thread | 307 | 320 (+4.2 %) |

Anubis gate on (5 rounds): cached 37,785 -> 38,001, uncached 431 -> 435,
pass holder 433 -> 435.

## Gladios vs the Anubis gate — Xeon E-2236 (2026-12-09)

[Gladios](https://gladios.dev) (github.com/endel/gladios, commit 202a57c,
MIT code; the gladiator artwork is all rights reserved) is a browser check
that lives inside nginx: a static challenge page, a SHA-256 proof of work
in the browser, and a pass cookie (`expires.HMAC(network, expires)`, IPv4
address or IPv6 /64, 7 days) that nginx's njs module checks on every
request.  No service of its own, nothing stored.  It fits the same place
as the 1.22.51 gate (nginx `auth_request`), so it was measured against it
on the 1.22.57 stack.

Setup.  Gladios needs njs, which the compiled nginx does not have.  Its
`curl | sh` installer would apt-get Ubuntu's `libnginx-mod-http-js` (built
for the distro nginx), so the files were copied by hand and njs 1.0.2 was
built as a dynamic module with the live recipe (`nginx-build.sh
build-arm`, nginx 1.31.10 pinned: a module only loads into the exact
version it was built for) and loaded into the running PGO+BOLT binary in
every arm.  Harness: `tests/bench-php-matrix/gladios/`.  Four arms rotated
every round:

- `off`: no gate.
- `anubis`: the shipped gate (Anubis 1.29.0-pre1-uss, difficulty 4 = 16 bits).
- `gl-gate`: the shipped gate with Gladios as the verifier: the same counter,
  cache hand-off and exemptions; `auth_request` asks njs instead of Anubis
  and the challenge is Gladios's static page.
- `gl-stock`: Gladios as its README installs it (`include
  snippets/gladios.conf;` in the server, difficulty 16), loopback without a
  pass exempt so T1/T2 compare.

Both Gladios arms needed `gladios` added to the guest cache's cookie
allowlist (`http.d/fastcgi_cache.conf`, where `uss_pass-` already is).
Without it every pass holder's page is uncacheable: pass holder on a
cached page 442 req/s instead of about 37,000 (smoke run).

Clock 3.6 GHz, `mitigations=off`, wrk -t4 -c100 -d10s over loopback
HTTPS, 5 rounds, every body checked before each run (90 runs, 0
failures).  Median req/s [min-max], p99, CPU per request (nginx + PHP-FPM
+ Anubis cgroups):

| Tier | off | anubis | gl-gate | gl-stock |
|---|---:|---:|---:|---:|
| T1 guest, cached home | 38,443 [37,352-40,115] | 37,574 [36,959-39,249] | 38,025 [37,508-39,188] | 37,454 [37,359-38,151] |
| p99 / CPU | 3.13 ms / 164 µs | 2.98 ms / 162 µs | 3.18 ms / 163 µs | 3.16 ms / 165 µs |
| T2 guest, uncached (exempt) | 442 [441-446] | 441 [426-445] | 445 [435-446] | 445 [440-447] |
| p99 / CPU | 239 ms / 24.6 ms | 243 ms / 24.6 ms | 239 ms / 24.5 ms | 238 ms / 24.5 ms |
| T3 pass holder, uncached | — | 441 [425-443] | 440 [436-442] | 439 [437-441] |
| p99 / nginx CPU | — | 262 ms / 394 µs | 240 ms / 446 µs | 245 ms / 446 µs |
| T1p pass holder, cached home | — | 37,817 [36,318-38,405] | 37,262 [36,885-39,645] | 34,560 [34,084-34,749] |
| p99 / CPU | — | 3.09 ms / 174 µs | 3.10 ms / 164 µs | 4.53 ms / 231 µs |
| T4 challenge page | — | 39,241 [39,034-39,347] | (same page) | 165,539 [164,886-166,285] |
| p99 / CPU | — | 8.95 ms / 158 µs (Anubis 100) | | 1.10 ms / 48 µs |
| T5 new puzzle (Gladios API) | — | (in T4) | | 137,293 [135,861-138,109] |
| T6 verify (Gladios API) | — | see below | | 110,404 [109,566-110,833] |

T1-T3 tie in every arm (PHP is 99 % of an uncached page's CPU).  The njs
check costs nginx 52 µs more per pass-holder page than Anubis, whose
verdict sits in nginx's 5-minute cache; it does not move req/s.  Stock
Gladios checks the pass on cached pages too: -8.6 % req/s and p99 3.1 ->
4.5 ms against the gate arms on T1p.  Gladios's challenge page is a static
file: 4.2x the rate at under a third of the CPU of Anubis's rendered page,
and no second process.  Anubis's solved challenge is single-use, so verify
was timed as 200 sequential round trips (challenge, solve, answer; new TLS
connection each), 3 rotated rounds: answer 3.92 ms vs 3.71 ms median,
Anubis CPU 583-601 µs per round trip vs none (194-198 of 200 Anubis
answers passed: the 1-in-64 no-gzip refusal noted in 1.22.51).

Visitor side: both ask for 16 bits (about 65,000 hashes).  Each project's
own worker in Chromium on the workstation, 2 x 25 solves: Anubis median
205 / 243 ms (6 workers), Gladios 196 / 240 ms (8 workers).  Both need
JavaScript.  Anubis's worker falls back to pure-JS SHA-256 in Firefox;
Gladios always uses WebCrypto.

| Behaviour (probes) | anubis | gl-gate | gl-stock |
|---|---|---|---|
| static files, cache HITs | never counted | never counted | challenged |
| uncached pages without a pass | 4 a minute, 5th challenged | 4 a minute, 5th challenged | 1st challenged |
| challenge answer | 429, no-store, noindex | 200, no-store, noindex | 200, no-store, noindex |
| pass bound to the client /64 | yes | yes | yes |
| replayed or forged pass | challenge | challenge + strike log line | challenge + strike log line |
| crawler address list (`seo-bots.geo`) | exempt | exempt | challenged (needs its own bypass map) |
| missing `.php`, `/job.php` | 404 / exempt | 404 / exempt | challenged |
| verifier down or misconfigured | Anubis down: fail open, 2/s per address | secret too short: fail closed, puzzle API 500 | same |
| puzzle API limit, 40 requests | anubis_api 5/s burst 20 | 31 x 200, 9 x 429 (60/min burst 30) | same |
| memory | Anubis 24.8 MiB RSS | njs: nginx RSS 180.8 -> 203.3 MiB (summed over 10 processes) | same |

`anubis-probe.sh`: 29 passed, 0 failed.  Not adopted: on the pages that
cost money the two verifiers tie, and Gladios trades the Anubis process
for a dynamic njs module (the build tool links every module statically
and would have to rebuild it with each nginx), a check on every pass
holder page and a six-week-old project.  Its one clear win is the
challenge page itself, which only matters during a challenge flood.

## 1.22.57 sweeps, Centrifugo and release A/B — Xeon E-2236 (2026-12-09)

Same forum and method as 1.22.53 (seeded XenForo 2.3.14, PHP 8.5 with
PGO + BOLT, clock 3.6 GHz, `mitigations=off`, wrk -t4 -c100 over loopback
HTTPS, 3 rounds with the order rotated, bodies confirmed).  This seed's
thread page is 19.8 KB compressed (16.4 KB before), so thread tiers sit
about 20 % lower than earlier sections.  Full method in
`AUDIT-20261209-1.22.57.md`.

| Sweep | Result | Decision |
|---|---|---|
| `innodb_adaptive_hash_index=ON` (`mariadb-slap`, 64 clients, 1M queries) | key and mixed equal; update +12.9 % s | unchanged (off) |
| `innodb_buffer_pool_dump_pct` 25 / 100, first 10 s after a restart | 256 / 256 req/s, p99 equal | unchanged (25) |
| Query cache off (re-check) | uncached tiers -7.9 to -9.1 % | unchanged (on) |
| `kernel.sched_autogroup_enabled=0`; php-fpm `CPUWeight=1000` | -2.2 to +1.8 % | unchanged |
| BOLT after 180 s of warm workers vs right after a restart | -1.1 to +0.9 % | not adopted |
| Centrifugo `GOGC` 100 / 200 / 400 (4k and 10k sockets) | 10k p50 8.0 ms, p99 17.1-17.2 ms in every arm | unchanged |
| Anubis gate off/on, 5 rounds | cached 37,674 / 38,282; uncached 430 / 429; pass holder 429 / 428 req/s | within noise |
| nginx CPU profile, cached HIT tier | nginx HTTP code about 3 % of worker samples; `kernel_init_pages` (init_on_alloc) 3.5 % | no route to remove |
| PHP VM kind, `Zend/bench.php` (8.4.28 / 8.5.13, gcc 15.2 vs clang 23) | 8.4 clang (CALL) +40 % without OPcache, +2.4 % with the JIT; 8.5 clang (TAILCALL) -1.8 % / equal | 8.5 unchanged; 8.1-8.4 open |

Centrifugo through nginx (100 thread + 20 personal publishes/s, 60 s,
`ws-load.sh --workers 4`): 4,000 sockets p50 3.3 / p99 6.2 ms, 10,000
sockets 7.9 / 16.8 ms, every message delivered, no drops.  The tool's
automatic single worker saturates one core at 10,000 sockets on Node 22
(p50 1.9 s, close 3012): pass `--workers` for large ladders.

Release A/B (nginx tree 1.7.14 vs 1.7.15, same binaries), req/s median
and change:

| Tier | 1.7.14 | 1.7.15 |
|---|---:|---:|
| guest home (cached) | 144,921 | 143,893 (-0.7 %) |
| guest thread (cached) | 103,495 | 106,555 (+3.0 %) |
| guest home (uncached) | 412 | 413 (+0.2 %) |
| guest thread (uncached) | 316 | 316 (0.0 %) |
| member home | 360 | 359 (-0.3 %) |
| member thread | 241 | 242 (+0.4 %) |


### Follow-up: `init_on_alloc=0` (2026-12-09)

The 1.22.57 nginx profile put `kernel_init_pages` at 3.5 % of worker
samples: Ubuntu's kernel is built with `CONFIG_INIT_ON_ALLOC_DEFAULT_ON`
and zeroes every page it hands out.  Measured with a reboot per arm (audit
GRUB drop-in after `zz-setup-mitigations.cfg`, `mitigations=off` in both),
5 rounds in alternating order, each boot warmed (exercise-apps, 80 s of
uncached traffic) before the tiers and `mariadb-slap`; the kernel log
confirmed `heap alloc:on` / `heap alloc:off` on every boot.  Median of 5
[min-max]:

| Tier | default (on) req/s | `init_on_alloc=0` req/s | p99 on / off |
|---|---:|---:|---:|
| guest home (cached) | 147,130 [141,351-150,185] | 147,371 (+0.2 %) [141,659-151,147] | 0.78 / 0.86 ms |
| guest thread (cached) | 106,521 [104,627-106,629] | 107,170 (+0.6 %) [105,884-111,128] | 1.20 / 1.21 ms |
| guest home (uncached) | 409 [406-414] | 413 (+1.0 %) [394-415] | 304 / 307 ms |
| guest thread (uncached) | 302 [298-303] | 300 (-0.7 %) [297-308] | 466 / 476 ms |
| member home | 358 [354-364] | 361 (+0.8 %) [356-364] | 370 / 375 ms |
| member thread | 232 [228-234] | 231 (-0.4 %) [229-236] | 632 / 626 ms |

`mariadb-slap` (seconds, median of 5, on / off): write 13.60 / 13.73,
update 20.25 / 20.37, mixed 12.02 / 12.06, key 5.86 / 5.75.  nginx CPU per
cached page 0.049 ms in both arms.

No tier gains 2 % and every difference is inside the spread; the cached
home p99 median is 0.08 ms higher with the option.  The 3.5 % profile
share did not turn into measurable throughput.
Decision: unchanged (the kernel default stays; not added to the
`mitigations=off` drop-in).


## 1.22.53 sweeps, Anubis 1.29.0-pre1 and release A/B — Xeon E-2236 (2026-12-08)

Same forum and method as 1.22.52 (seeded XenForo 2.3.14, PHP 8.5 with
PGO, clock 3.6 GHz, `mitigations=off`, wrk -t4 -c100 over loopback HTTPS,
3 rounds with the order rotated, bodies confirmed).  Full method in
`AUDIT-20261208-1.22.53.md`.

| Sweep | Result | Decision |
|---|---|---|
| `innodb_log_file_write_through` OFF/ON (`mariadb-slap`, 64 clients, 1M queries) | Xeon: write -18 %, update -19 %, mixed -1.8 % s; AMD EPYC (same drive class, private instance): write +8.6 %, update +1.5 %, mixed +7.2 % s | unchanged (AMD slower) |
| `innodb_data_file_write_through=ON`, `innodb_doublewrite=fast` | within 1 % on every load | unchanged |
| `output_buffers` 2 512k / 2 32k / 2 128k / 4 256k (1 MB, 256 KB js, 64 KB css) | 2 128k +5.4 % on 1 MB, -7.8 % on 256 KB; 2 32k -5.0 % on 1 MB; 4 256k -12.9 % on 256 KB | unchanged (2 512k) |
| nginx CPU profile, cached HIT tier | maps, regex and variables about 10 % of worker CPU; the rest TLS, TCP, kernel | no route to remove |
| Anubis 1.29.0-pre1 gate off/on (`bench-anubis.sh`) | cached 36,630/38,107; guest uncached 408/408; pass holder 406/410 req/s | within noise |

1.22.52 baseline (full stack, after its PGO retrain) and release A/B, req/s
median (change against the 1.7.11 tree, gate off):

| Tier | 1.22.52 off | 1.22.52 on | 1.7.11 off | 1.7.12 off | 1.7.11 on | 1.7.12 on |
|---|---:|---:|---:|---:|---:|---:|
| guest home (cached) | 141,574 | 141,323 | 140,050 | +0.7 % | +0.2 % | +0.3 % |
| guest thread (cached) | 106,696 | 108,005 | 106,280 | +0.8 % | -0.7 % | -1.0 % |
| guest home (uncached) | 384 | 383 | 398 | +0.3 % | -2.3 % | +0.0 % |
| guest thread (uncached) | 383 | 383 | 391 | +0.5 % | +0.5 % | +1.3 % |
| member home | 345 | 344 | 352 | -0.3 % | +0.9 % | +0.6 % |
| member thread | 293 | 295 | 300 | +0.3 % | +0.3 % | +1.0 % |

The tree arms run on 1.22.53's PHP, MariaDB and Anubis; the 1.22.52
columns are the whole previous release, measured earlier the same day.
Both ran the same PGO php-fpm build; the uncached tiers stand 2-4 %
higher on 1.22.53, but the two runs were not interleaved, so that
difference is not attributed to a change.

## 1.22.52 tuning sweeps and release A/B — Xeon E-2236 (2026-12-08)

Seeded XenForo 2.3.14 (XFES, XFMG; 20,000 users, 10,000 threads, 100,000
posts), PHP 8.5.13 with PGO, clock 3.6 GHz, `mitigations=off`, wrk -t4
-c100 over loopback HTTPS, 3 rounds with the order rotated, bodies
confirmed.  Full method in `AUDIT-20261208-1.22.52.md`.

| Sweep | Result | Decision |
|---|---|---|
| Guest-cache route ablation (6 maps/regex locations/`try_files` steps) | none beyond the spread (max 1.7 %); a HIT = a static file of the same size | unchanged |
| PHP-FPM workers 10/12/14/16/20 | 12 (1 per CPU) best; 10 -8 %; 14-20 within 1.2 % | unchanged |
| JIT tracing / function / off / lower counters | function -12 %, off -15 %, counters within 1.1 % | unchanged |
| InnoDB redo 64 MB / 256 MB / 1 GB (`mariadb-slap`) | 256 MB: write -3.6 %, update -2.7 %, mixed -1.8 % s; 1 GB like 256 MB | 256 MB floor (4 GB free), 4 GB cap |

Release A/B, req/s median (change against the 1.22.51 tree, gate off):

| Tier | 1.22.51 off | 1.22.52 off | 1.22.51 on | 1.22.52 on |
|---|---:|---:|---:|---:|
| guest home (cached) | 139,331 | -0.6 % | +0.2 % | +0.0 % |
| guest thread (cached) | 106,285 | +1.0 % | +0.6 % | -0.8 % |
| guest home (uncached) | 393 | +0.8 % | +0.0 % | +0.3 % |
| guest thread (uncached) | 394 | -1.0 % | -0.5 % | -0.5 % |
| member home | 352 | +0.0 % | +0.0 % | +0.0 % |
| member thread | 302 | +0.0 % | +0.0 % | -0.3 % |
| pass holder thread (uncached) | 395 | -0.8 % | -0.8 % | -0.8 % |

No tier moved beyond the spread: the 1.7.11 security fixes and the
Anubis gate cost nothing measurable.

## 1.22.51 Anubis gate on/off A/B — Xeon E-2236 (2026-12-08)

The same nginx (recipe 9), PHP and running Anubis, with the gate's
includes present (on) or removed (off).  `bench-anubis.sh`, clock 3.6 GHz,
5 interleaved rounds, wrk -t4 -c100 -d10s over loopback HTTPS (loopback
never counts, so T2 measures the gate's maps and `limit_req` without a
challenge).  T1 is the uncompressed 107 KB home page, so it is bounded by
TLS bytes, not by nginx's request path.

| Tier | off req/s [min-max] | on req/s [min-max] | p99 off → on |
|---|---:|---:|---:|
| T1 guest cached home | 31,172 [30,019-31,455] | 32,011 (+2.7 %) [31,128-32,777] | 4.33 → 3.68 ms |
| T2 guest uncached home | 401 [397-401] | 400 (-0.2 %) [397-401] | 263.7 → 263.7 ms |
| T3 pass holder, uncached | 401 [398-402] | 399 (-0.5 %) [395-403] | 263.3 → 263.5 ms |
| T4 Anubis check (verdict cache) | — | 91,791 [91,660-91,884] | 1.81 ms |

A tie on every tier (the arms' ranges overlap; T1's +2.7 % is not a gain
the gate can cause: a hit is served before it).  Before the verdict cache
(an unpinned-clock run) T3 was -3.1 % (459 → 445, p99 231 → 238 ms) and
the check answered 27,990/s from Anubis; with the cache the check answers
from nginx (110,834/s unpinned, 91,791/s at 3.6 GHz) and T3 ties, so the
cache ships as part of the gate.

nginx recipe 9 (`auth_request` compiled in, which every host gets) against
recipe 8, both unBOLTed from the installed recipe, gate off, 5 interleaved
rounds: guest cached home (br/gzip) 111,624 → 112,675 req/s (+0.9 %, p99
1.12 → 1.19 ms), guest uncached home 397 → 398 (+0.3 %, p99 274.8 → 270.3
ms).  A tie.  A challenge flood (500 /64s x 20 requests, 64 at a time)
peaked Anubis at 28.4 MiB.  Report: `AUDIT-20261208-1.22.51.md`.

## 1.22.50 nginx tree A/B — Xeon E-2236 (2026-12-08)

The whole 1.22.49 nginx tree against 1.22.50 (guest cache without CSRF
cookie or method in the key, HEAD as GET, archive deny at any depth,
403/404 limiter), the same binaries.  `ab-rounds.sh` + `arm-tree.sh`,
clock 3.6 GHz, 100 connections, 10 s, guest cache emptied per arm.

| Tier | 1.22.49 req/s [min-max] | 1.22.50 | p99 |
|---|---:|---:|---:|
| guest home (cached), 6 rounds | 140,474 [138,179-141,064] | 140,271 (-0.1 %) [138,438-142,535] | 1.22 → 0.99 ms |
| guest thread (cached), 6 rounds | 131,217 [129,636-131,966] | 130,496 (-0.5 %) [129,717-131,359] | 1.53 → 1.13 ms |
| guest home (uncached), 3 rounds | 409 [407-410] | 408 (-0.2 %) [408-409] | 286 → 302 ms |
| guest thread (uncached), 3 rounds | 517 [507-520] | 517 (0.0 %) [516-518] | 204 → 212 ms |
| member home, 3 rounds | 339 [338-339] | 340 (+0.3 %) [338-340] | 394 → 380 ms |
| member thread, 3 rounds | 369 [366-369] | 369 (0.0 %) [368-372] | 329 → 324 ms |

A tie within the spread on every tier.  The first three rounds showed
-2.8 % on cached home, inside the arms' overlapping ranges; six more
rounds put it at -0.1 %.  Report: `AUDIT-20261208-1.22.50.md`.

## PHP 8.5 LLVM IR PGO experiment — Xeon E-2236 (2026-12-02)

Not shipped; recorded so the next attempt starts from the numbers.  Same
PHP 8.5.13 sources and flags as the installed build (ThinLTO,
`-march=native`, mimalloc), plus `-fprofile-use` from an instrumented
build trained with the mixed XenForo load (`pm.max_children=1`: twelve
workers writing one profile corrupted it).  A = the production build,
I = the PGO build; `-lto` = before BOLT, `-bolt` = BOLT from 60 s of the
same load.  Clock 3.6 GHz, `ab-rounds.sh`, 100 connections, 10 s.

PGO alone (2 clean rounds; rounds 3-5 overlapped unrelated test runs and
were discarded):

| Tier | A-lto | I-lto | A-bolt |
|---|---:|---:|---:|
| guest home (uncached) | 370 | 391 (+5.7 %) | 394 (+6.5 %) |
| guest thread (uncached) | 284 | 303 (+6.7 %) | 305 (+7.4 %) |
| member home | 306 | 321 (+4.9 %) | 329 (+7.5 %) |
| member thread | 210 | 221 (+5.2 %) | 226 (+7.6 %) |

PGO + BOLT against the production BOLT build (5 rotated rounds):

| Tier | A-bolt req/s [min-max] | I-bolt |
|---|---:|---:|
| guest home (uncached) | 394 [393-397] | 400 (+1.5 %) [400-403] |
| guest thread (uncached) | 304 [302-305] | 310 (+2.0 %) [308-311] |
| member home | 328 [326-330] | 333 (+1.5 %) [330-334] |
| member thread | 224 [224-225] | 226 (+0.9 %) [225-229] |

The full 4-arm matrix, all four binaries in one run (5 rotated rounds,
change against the plain build; cached tiers omitted, they never reach PHP):

| Tier | plain (A-lto) | +BOLT (A-bolt, shipped) | +PGO (I-lto) | +PGO+BOLT (I-bolt) |
|---|---:|---:|---:|---:|
| guest home (uncached) | 380 [368-383] | 409 (+7.6 %) [407-412] | 407 (+7.1 %) [405-407] | 419 (+10.3 %) [403-421] |
| guest thread (uncached) | 286 [285-286] | 305 (+6.6 %) [305-308] | 306 (+7.0 %) [304-306] | 312 (+9.1 %) [310-313] |
| member home | 324 [310-331] | 352 (+8.6 %) [340-355] | 346 (+6.8 %) [335-351] | 348 (+7.4 %) [344-358] |
| member thread | 215 [209-217] | 232 (+7.9 %) [227-234] | 229 (+6.5 %) [221-230] | 236 (+9.8 %) [231-236] |

PGO+BOLT against the shipped BOLT build: +2.4, +2.3, -1.1 and +1.7 %
(member home slower, ranges overlapping): no default on Intel.

AMD EPYC 7401P (Zen 1, no LBR: setup.sh records `bolt=nolbr`, so its
production PHP has no layout optimisation at all), PHP 8.6.0, same flags
and extensions as that host's build, trained there on the same XenForo
data.  Run on a shared host inside one temporary directory (private
MariaDB, Valkey, php-fpm and nginx on loopback, plain HTTP, 12 static
workers, wrk -c48, CPUs pinned, clock not pinned), 5 rotated rounds:

| Tier (uncached) | A req/s [min-max] | I (PGO) | p99 A -> I |
|---|---:|---:|---:|
| guest home | 334 [315-341] | 355 (+6.2 %) [342-363] | 171 -> 159 ms |
| guest thread | 437 [411-439] | 475 (+8.7 %) [459-477] | 127 -> 118 ms |
| member home | 307 [301-309] | 335 (+9.1 %) [325-343] | 175 -> 164 ms |
| member thread | 347 [341-349] | 377 (+8.7 %) [369-384] | 161 -> 146 ms |

I won every tier in every round.  Caveats: half the training requests
were the measured pages (the Intel run kept them apart), so the gain may
be somewhat optimistic; and the JIT-on training left the interpreter's
VM handlers cold, so PHP without JIT got slower (`Zend/bench.php` +10 %
time, `micro_bench.php` +3.7 %): the CLI (cron `xf:run-jobs`, opcache
off) would regress with this profile unless the CLI is trained too or
built without it.  On hosts where BOLT cannot run, PGO is the only
layout optimisation and worth +6-9 % to XenForo.

(The cached tiers never reach PHP: -0.5 % and -2.2 % there with
overlapping ranges are nginx noise.)  BOLT already takes most of what
PGO gives (layout); on top of it PGO adds +0.9 to +2.0 %, one tier at
the 2 % line, measured on Intel only.  Productising it needs an
instrumented build per refresh, single-worker training under load and a
fixed build directory (static-function profile names embed it), for a
gain inside the 2 % rule's margin: not pursued where BOLT runs.  PGO for nginx and Valkey
was not tried: their CPU share of a XenForo request is a few percent.

## PHP 8.6 plain / +BOLT / +PGO / +PGO+BOLT — AMD EPYC 7401P (2026-12-02)

Second run on the Zen 1 machine (no LBR), same isolated method as the first,
fixing its two caveats: no measured page in the training set (251 other
URLs), and the CLI trained into the same profile (Zend benches and
XenForo `cmd.php` jobs, weighted 1:10 FPM:CLI, about 25 % of the counts).
BOLT here is the only kind this CPU allows, from plain `cycles:u` samples
(`perf2bolt -nl`), with setup.sh's llvm-bolt flags.  5 rotated rounds over
the 4 arms, 12 static workers, wrk -c48 per tier.

| Tier (uncached) | A req/s [min-max] | A+BOLT | PGO | PGO+BOLT |
|---|---:|---:|---:|---:|
| guest home | 327 [309-331] | 344 (+5.0 %) | 355 (+8.4 %) [342-366] | 339 (+3.6 %) |
| guest thread | 433 [402-440] | 451 (+4.3 %) | 466 (+7.8 %) [442-479] | 451 (+4.2 %) |
| member home | 305 [293-314] | 320 (+5.0 %) | 326 (+7.1 %) [322-336] | 320 (+5.0 %) |
| member thread | 346 [338-349] | 364 (+5.0 %) | 367 (+6.1 %) [364-370] | 357 (+3.2 %) |

PGO won all 20 tier/round pairs; p99 fell 5-8 % for all three variants.
Sample-based BOLT on top of PGO lost 1.9-4.4 % against PGO alone (it
re-lays out what the profile already laid out, from coarser data).  CLI
(`php -n`, median of 3): without JIT `bench.php` +4.8 % time with PGO
(+10.3 % in the first run), `micro_bench.php` +1.6 %; with JIT within 2 %.
So: PGO for php-fpm on CPUs without LBR, no sampled BOLT, and a CLI built
without the profile.

## Centrifugo 6.10.4 at forum scale — Xeon E-2236 (2026-12-02)

`setup.sh --centrifugo` (memory engine) behind nginx with the 8k lean
tunnel buffers, `tests/bench-centrifugo/ws-load.sh` on the same host:
N member sockets, each on one of 20 thread channels plus its personal
channel, 100 thread publishes/s + 20 personal/s for 60 s through the
internal API.  Every message delivered (ratio 1.0), no socket dropped.

| Sockets | Delivery p50 / p99 | Centrifugo RSS | nginx RSS | CPU Centrifugo / nginx |
|---:|---:|---:|---:|---:|
| 1,000 | 1.1 / 1.6 ms | +68 MB | +28 MB | 0.12 / 0.10 cores |
| 4,000 | 2.6 / 4.8 ms | +194 MB | +125 MB | 0.33 / 0.31 cores |
| 10,000 | 36 / 59 ms | +432 MB | +290 MB | 0.74 / 0.73 cores |

About 43 KB per socket in Centrifugo (84 MB idle) and 29 KB in nginx; the
memory plan books 96 MB + 72 KB per planned socket (800 MB for the default
10,000).  A first ladder to 50,000 (the old `conns=auto` on big hosts)
delivered 99.995 % but at 1.3 s p50 with the load generator, nginx and
Centrifugo sharing 12 threads; the operator's boards peak near 10k online,
so `conns=auto` now plans 10,000 at most.

## Centrifugo memory engine vs Valkey engine — Xeon E-2236 (2026-12-02)

Same ladder as above (through nginx, 100 thread + 20 personal publishes/s,
60 s), 3 rotated rounds per engine.  `engine=valkey` as first built (the
host's Valkey over its unix socket) never started: Centrifugo 6.10.4
accepts a `unix://` address but dials every Redis address over TCP
("dial tcp ... missing port"), so setup.sh rolled the config back.  The
Redis engine was therefore measured against a throwaway Valkey 9.2.1 on
127.0.0.1:16379 (no persistence, test host only, removed afterwards).

| Engine | 4,000 sockets p50 / p99 | 10,000 p50 / p99 (3 rounds) | 10,000 delivered | Centrifugo CPU at 10k |
|---|---|---|---|---|
| memory | 2.5-2.6 / 4.7 ms | 35-37 / 138, 171, 1,356 ms | 100 % every round | 0.73-0.77 cores |
| Valkey (TCP) | 2.6-2.7 / 4.8-4.9 ms | 7 / 282, 493, 8,799 ms | 100, 100, 96.2 % | 1.01-1.54 cores (+ Valkey 0.05-0.07) |

Equal at 4,000.  At 10,000 the Redis engine had a lower median but worse
p99, up to twice the CPU, and lost 3.8 % of the messages in one round; the
memory engine delivered everything every time.  Not faster, and the only
working path would open a password-less TCP port on Valkey: `engine=valkey`
is removed, Centrifugo keeps its in-process memory engine.

## 1.22.48 default-on PGO, the shipped feature — Xeon E-2236 (2026-12-02)

`setup.sh --optimize` with the 1.22.48 tree on the test host: instrumented
build, 184 s guest crawl of both test forums on a temporary php-fpm + nginx
(11,853 of 13,550 requests 2xx), 4,233 of 16,462 functions profiled,
profile-use build of php-fpm only (`bin/php` byte-identical, `pgo_cli=plain`),
then BOLT from 60 s of LBR samples under the mixed load (2,153 functions).
Against the previous production build (BOLT only), 5 rotated rounds, clock
pinned at 3.6 GHz:

| Tier | before (BOLT) req/s [min-max] | PGO + BOLT |
|---|---:|---:|
| guest home (uncached) | 407 [391-408] | 413 (+1.5 %) [411-418] |
| guest thread (uncached) | 307 [305-308] | 310 (+1.0 %) [308-311] |
| member home | 338 [336-340] | 343 (+1.5 %) [340-346] |
| member thread | 225 [223-229] | 228 (+1.3 %) [226-229] |

(Cached tiers never reach PHP: -1.5 % / +0.6 % with overlapping ranges.)
No PHP tier slower, member pages gained although training was guest-only.
The first live pass found the coverage-check bug (LLVM 23 prints no
`Function count:`); the fallback kept the BOLT build serving until it was
fixed.

## XenForo pages with Centrifugo sockets open (the gate) — Xeon E-2236 (2026-12-02)

`loopback-tiers.sh` (100 connections, 10 s) with no sockets vs with member
sockets held open through nginx by `ws-load.sh` on the same host (its CPU
counts against the pages, so the drop is an upper bound); 3 rotated rounds,
clock pinned at 3.6 GHz, medians.

Realistic: 4,000 sockets (the operator's typical peak), 5 thread + 5
personal publishes/s; every message delivered, p50 3 ms, p99 12 ms.

| Tier | no sockets | 4,000 sockets | change |
|---|---:|---:|---:|
| guest home (cached) | 144,261 | 142,090 | -1.5 % |
| guest thread (cached) | 106,975 | 104,359 | -2.4 % |
| member home | 351 | 338 | -3.7 % |
| member thread | 232 | 228 | -1.7 % |

Stress: 10,000 sockets, 100 thread + 20 personal publishes/s (about 50,000
WebSocket frames/s through nginx): guest home 145,400-147,738 -> 95,791-
107,821 (about -27 %), member home 338-339 -> 222-233 (about -32 %).
That is the box's capacity with the load generator on it, not a code
regression: Centrifugo is opt-in, and hosts without `--centrifugo` are
unchanged.

## Centrifugo release binary vs source builds — Xeon E-2236 (2026-12-02)

`tests/bench-centrifugo/build-centrifugo-arm.sh`: v6.10.4 from GitHub's tag
archive (tree checked against `git archive` of the tag), Go 1.27.4 (the
tag's release workflow version, go.dev SHA-256), the upstream ldflags,
CGO off, `-trimpath`.  src-v1 = GOAMD64=v1 like the release; src-v3 =
GOAMD64=v3 (AVX2 class).  Arms switched by a runtime unit drop-in
(`arm-centrifugo.sh`), same config and hardening, same ladder as above.
Round 3 was disturbed for every arm (CPU and latency up across the board)
and is left out.

| Arm | 4,000 p50 / p99 | 10,000 p50 / p99 | Centrifugo CPU at 10,000 |
|---|---|---|---|
| release | 2.5 / 4.7 ms (r2; r1 p99 14.9) | 37 / 46-50 ms | 0.73-0.74 cores |
| src-v1 | 2.5 / 4.7 ms | 35-36 / 45-46 ms | 0.73 cores |
| src-v3 | 2.5 / 4.7 ms | 37 / 46 ms | 0.73 cores |

No difference beyond run-to-run noise: the release binary stays (no Go
toolchain on servers), and a Go PGO build was not pursued since v3 alone
moved nothing.

## 1.22.46 -> 1.22.47 nginx A/B — Xeon E-2236 (2026-12-02)

Measured during the 1.22.48 cycle.  v46 and v47 are LTO builds from
`nginx-build.sh build-arm` with each release's tool (recipe 7 with HTTP/3,
recipe 8 without), same nginx 1.31.10 and libraries, no BOLT, each served
with its own release's `/etc/nginx`.  live is the installed BOLT build of
1.22.47.  Arms switched by a runtime unit drop-in and an nginx restart;
clock pinned at 3.6 GHz, 5 rotated rounds, `xf-audit.tiers`, 100
connections, 10 s.

| Tier | v46 req/s [min-max] | v47 | live (BOLT) |
|---|---:|---:|---:|
| guest home (cached) | 140,910 [140,788-143,990] | 141,460 (+0.4 %) [139,681-142,810] | 145,953 (+3.6 %) [142,685-149,277] |
| guest thread (cached) | 101,896 [99,129-104,757] | 101,442 (-0.4 %) [99,404-104,545] | 104,570 (+2.6 %) [103,908-106,040] |
| guest home (uncached) | 380 [380-382] | 382 (+0.5 %) [381-382] | 383 (+0.8 %) [381-385] |
| guest thread (uncached) | 291 [290-293] | 294 (+1.0 %) [292-294] | 292 (+0.3 %) [292-295] |
| member home | 314 [313-317] | 315 (+0.3 %) [313-318] | 316 (+0.6 %) [314-318] |
| member thread | 214 [214-215] | 214 (+0.0 %) [213-216] | 214 (+0.0 %) [214-216] |

No regression from removing HTTP/3.  The PHP tiers sit below the morning
baseline above because XenForo's `xf_content_activity_log` had collected
166k benchmark thread views for the day, which the home page's trending
query sums on every member request (MariaDB CPU per member-home request
+60 %): all arms ran on the same data, interleaved.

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
