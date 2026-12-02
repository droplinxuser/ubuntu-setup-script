# bench-centrifugo

Load and probe tools for `setup.sh --centrifugo` (spec 2.14, steps 4, 5 and 7). They run on the
Centrifugo host itself, as root, from the test-host session. Nothing here is installed by setup.sh.

| File | What it does |
|---|---|
| `ws-load.sh` | Reads `HMAC_SECRET` and `API_KEY` from `/etc/centrifugo/secrets.env` (parsed, never sourced), raises `ulimit -n`, and runs `ws-load.mjs` with them in the environment (`CF_HMAC`, `CF_APIKEY`). The secrets never go on an argv. It sets `NODE_TLS_REJECT_UNAUTHORIZED=0` for this process only, because the test vhost's certificate is self-signed. |
| `ws-load.mjs` | A Centrifugo v6 JSON-protocol client and publisher with no dependencies (Node 22+: global `WebSocket`, `node:crypto` HS256). Clients behave like the add-on's `realtime.js`. The connect token joins `<prefix>:user_<id>` server-side, a subscription token joins `<prefix>:thread_<id>`, and every `{}` ping gets a `{}` pong. Publishes go to `http://127.0.0.1:8001/api/publish`, or to `/api/batch` with `--batch N`. |

## Probe

```sh
tests/bench-centrifugo/ws-load.sh --probe --host xf.test.local
tests/bench-centrifugo/ws-load.sh --probe --direct
```

The probe checks the following:

- The forum's own Origin upgrades (101), and a foreign one is refused (403).
- One socket connects with the personal channel in its subs, subscribes to the thread, and receives
  a publish on both channels.
- A token with the wrong key, no token, and an expired token are each refused.
- `:8001/api` without the key returns 401.
- Through nginx, `/api`, `/health` and `/connection/sse` return the forum's 404, and a plain POST to
  `/connection/websocket` returns 403.

It prints PASS/FAIL lines on stderr and one JSON line on stdout. It exits 1 on any failure.

## Load

```sh
# through nginx, like a browser (SNI/Host = vhost, resolved to 127.0.0.1)
tests/bench-centrifugo/ws-load.sh --host xf.test.local --conns 20000 --ramp 2000 \
  --rate 100 --channels 20 --duration 60 --spread 4 --label 20k-100 >> centrifugo.jsonl
# straight to 127.0.0.1:8000 (Centrifugo alone, no nginx)
tests/bench-centrifugo/ws-load.sh --direct --conns 5000 --rate 1000 --batch 50
```

A run has three phases:

1. **Ramp.** The tool opens `--conns` sockets at `--ramp` per second, split over `--workers`
   threads.
2. **Publish.** It publishes for `--duration` seconds: `--rate` msg/s round-robin over `--channels`
   thread channels, plus `--personal-rate` msg/s over the `--users` personal channels.
3. **Drain.** It waits `--drain` seconds, then closes the sockets.

While it runs, it prints a progress line on stderr every `--progress` seconds. At the end it prints
one JSON line with these fields:

- connect: attempted, subscribed, rate/s, p50 and p99, and errors by kind;
- drops: closes after subscribe, by close code;
- publish: ok, failed, and errors such as `http_401` or `api_<code>`;
- delivery: expected vs delivered and the ratio, plus latency p50, p95, p99 and max in ms.

Notes:

- **Fan-out.** Every message to a thread channel goes to all of its subscribers. 50k sockets on one
  channel at 1000 msg/s is 50M deliveries/s. Use `--channels` to keep the per-channel audience
  realistic.
- **Connect errors.**
  - `EMFILE` means the nofile limit was reached.
  - `EADDRNOTAVAIL` (errno 99) means the ephemeral ports ran out for one source/destination pair,
    which is about 28k with the default `ip_local_port_range`. `--spread N` rotates the destination
    over `127.0.0.1..N`, which works when nginx listens on all addresses. The nginx -> `127.0.0.1:8000`
    hop and `--direct` have the same limit, set by the host's `ip_local_port_range`.
  - `handshake_rejected` is a refused upgrade. The status of one sample (403 Origin, 502 or 503) is
    in `errors.handshake_status_*`.
  - `connect_error_<code>` and `subscribe_error_<code>` are Centrifugo reply errors, such as 109 for
    an expired token.
- **Close 3012** (no pong) after subscribe means a client answered a server ping later than
  `pong_timeout` (8 s). Under heavy load that is usually the tool's own event loop, not
  Centrifugo: check the tool's CPU before counting it against the server.
- **Latency clock.** Send and receive stamps come from `process.hrtime`, one monotonic clock for
  all threads. Values at or above 10 s land in `over_10s`.
- **CPU.** The tool runs on the measured host and takes CPU from nginx and Centrifugo. Pin it with
  `taskset` and record its CPU alongside the gate numbers. Run `wrk` on the thread page at the same
  time for the no-regression gate.
- **IDs.** User ids start at `--user-base` (900000000), so no real member's personal channel gets
  bench traffic. Thread publishes carry `t:'bench'`, which no add-on listener handles.
- **Secrets.** Do not pass them as options; there are none for them.
