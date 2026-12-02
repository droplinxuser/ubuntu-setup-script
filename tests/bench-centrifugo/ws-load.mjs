#!/usr/bin/env node
// Centrifugo v6 load generator and probe for setup.sh --centrifugo (spec
// 2.14 steps 4, 5 and 7).  Node 22+ (global WebSocket), no dependencies.
//
// Each client does what the USS Accelerator's realtime.js does: a JSON
// protocol connect with an HS256 token {sub, iat, exp, channels: [personal]}
// (the personal channel <prefix>:user_<id> is joined server-side), then one
// subscribe to <prefix>:thread_<id> with a subscription token {sub, channel,
// iat, exp}, and a {} pong for every {} ping.  The publisher posts to the
// internal API (:8001) like the add-on's Publisher, with a payload of
// t:'bench' (no add-on listener reacts to it, so a member browsing thread 1
// on the test forum sees nothing) carrying the run id and a send timestamp.
//
// Secrets come from the environment only (CF_HMAC, CF_APIKEY; ws-load.sh
// reads them from secrets.env): an argv shows in ps.
//
// Through nginx (default) the socket goes to wss://<host>/connection/websocket
// with <host> resolved to --connect-ip (curl --resolve): dns.lookup is
// replaced for that one name, so SNI and Host are the vhost's.  --spread N
// rotates 127.0.0.1..127.0.0.N as the destination: one (src, dst) pair has
// only ip_local_port_range ports, which 50k sockets exceed (EADDRNOTAVAIL,
// errno 99).  --direct goes to ws://127.0.0.1:8000, where Centrifugo binds
// 127.0.0.1 only, so no spread there.
//
// Output: progress lines on stderr, one JSON summary line on stdout.
//
// Delivery latency is receive time minus the publisher's stamp, both read
// from process.hrtime (CLOCK_MONOTONIC, one clock for every thread of the
// process: no skew, no NTP step).  performance.timeOrigin is per thread and
// set from the wall clock at thread start, so it is not used.
// Expected deliveries = for every accepted publish, the subscribers of its
// channel when the ramp finished; a socket that drops later shows as loss.

import { isMainThread, Worker, workerData, parentPort } from 'node:worker_threads';
import { createHmac, randomBytes } from 'node:crypto';
import dns from 'node:dns';
import http from 'node:http';
import https from 'node:https';
import os from 'node:os';

const now = () => Number(process.hrtime.bigint()) / 1e6;
const die = (msg) => { process.stderr.write(`ws-load: ${msg}\n`); process.exit(2); };
const bump = (o, k, n = 1) => { o[k] = (o[k] ?? 0) + n; };
const r2 = (x) => (x == null ? null : Math.round(x * 100) / 100);

// ------------------------------------------------------------ options

const FLAGS = {
  '--host': ['host', 's'], '--port': ['port', 'n'], '--connect-ip': ['connectIp', 's'],
  '--spread': ['spread', 'n'], '--direct': ['direct', 'b'], '--origin': ['origin', 's'],
  '--conns': ['conns', 'n'], '--ramp': ['ramp', 'n'], '--duration': ['duration', 'n'],
  '--rate': ['rate', 'n'], '--personal-rate': ['personalRate', 'n'], '--channels': ['channels', 'n'],
  '--users': ['users', 'n'], '--batch': ['batch', 'n'], '--prefix': ['prefix', 's'],
  '--workers': ['workers', 'n'], '--api': ['api', 's'], '--progress': ['progress', 'n'],
  '--drain': ['drain', 'n'], '--connect-timeout': ['connectTimeout', 'n'], '--inflight': ['inflight', 'n'],
  '--user-base': ['userBase', 'n'], '--thread-base': ['threadBase', 'n'], '--label': ['label', 's'],
  '--probe': ['probe', 'b'], '--help': ['help', 'b'],
};

const USAGE = `usage: ws-load.sh [--probe] [options]   (CF_HMAC / CF_APIKEY from the environment)
  --host NAME          vhost name: SNI, Host and the default Origin (xf.test.local)
  --connect-ip IP      where NAME connects, like curl --resolve (127.0.0.1)
  --spread N           rotate 127.0.0.1..N as destination (nginx mode; 1)
  --direct             ws://127.0.0.1:8000, bypassing nginx
  --port N             443 (nginx) or 8000 (direct)
  --origin URL         Origin header (https://NAME)
  --conns N            sockets (1000)          --ramp N     new sockets per s (500)
  --duration S         publish phase (60)      --rate N     thread msg/s (10)
  --personal-rate N    personal msg/s (0)      --channels N thread channels (1)
  --users N            distinct subs (= conns) --batch N    publishes per /api/batch (1: /api/publish)
  --prefix NS          namespace (xf)          --workers N  receiver threads (auto)
  --api URL            internal API (http://127.0.0.1:8001)
  --progress S (5)  --drain S (3)  --connect-timeout S (15)  --inflight N (256)
  --user-base N (900000000: no real member's channel)  --thread-base N (1)  --label TEXT`;

function parseArgs(argv) {
  const o = {
    host: 'xf.test.local', port: 0, connectIp: '127.0.0.1', spread: 1, direct: false, origin: '',
    conns: 1000, ramp: 500, duration: 60, rate: 10, personalRate: 0, channels: 1, users: 0, batch: 1,
    prefix: 'xf', workers: 0, api: 'http://127.0.0.1:8001', progress: 5, drain: 3, connectTimeout: 15,
    inflight: 256, userBase: 900000000, threadBase: 1, label: '', probe: false, help: false,
  };
  for (let i = 0; i < argv.length; i++) {
    let a = argv[i], v;
    const eq = a.indexOf('=');
    if (eq > 0) { v = a.slice(eq + 1); a = a.slice(0, eq); }
    const f = FLAGS[a];
    if (!f) die(`unknown option ${a}\n${USAGE}`);
    if (f[1] === 'b') { o[f[0]] = true; continue; }
    if (v === undefined) { v = argv[++i]; if (v === undefined) die(`${a} needs a value`); }
    if (f[1] === 'n') { const n = Number(v); if (!Number.isFinite(n) || n < 0) die(`${a} ${v}: not a number`); o[f[0]] = n; } else o[f[0]] = v;
  }
  if (o.help) { process.stdout.write(`${USAGE}\n`); process.exit(0); }
  if (!/^[A-Za-z0-9.-]+$/.test(o.host)) die(`--host ${o.host}: not a host name`);
  if (!/^[-a-zA-Z0-9_]{2,64}$/.test(o.prefix)) die(`--prefix ${o.prefix}: not a v6 namespace name`);
  if (!/^\d{1,3}(\.\d{1,3}){3}$/.test(o.connectIp)) die(`--connect-ip ${o.connectIp}: IPv4 only`);
  for (const k of ['conns', 'ramp', 'channels', 'batch', 'inflight', 'spread']) if (!(o[k] >= 1)) die(`--${k} must be >= 1`);
  if (o.spread > 1 && (o.direct || !o.connectIp.startsWith('127.') || o.spread > 254)) die('--spread: nginx mode, a 127.x --connect-ip and at most 254');
  o.conns = Math.floor(o.conns); o.channels = Math.floor(o.channels); o.batch = Math.floor(o.batch);
  o.users = Math.floor(o.users || o.conns);
  o.port = o.port || (o.direct ? 8000 : 443);
  o.origin = o.origin || `https://${o.host}`;
  o.url = o.direct
    ? `ws://${o.connectIp}:${o.port}/connection/websocket`
    : `wss://${o.host}${o.port === 443 ? '' : `:${o.port}`}/connection/websocket`;
  o.workers = Math.floor(o.workers) || Math.max(1, Math.min(os.availableParallelism() - 1, Math.ceil(o.conns / 10000)));
  o.workers = Math.min(o.workers, o.conns);
  o.api = o.api.replace(/\/+$/, '');
  return o;
}

// ------------------------------------------------------------- shared

// <host> -> --connect-ip (or the spread) for this thread's net/tls
// connects; undici's WebSocket resolves through dns.lookup.  Handles the
// {all: true} form autoSelectFamily uses.
function installLookup(o, salt = 0) {
  if (o.direct) return;
  const orig = dns.lookup;
  const base = o.connectIp.split('.').map(Number);
  let n = salt;
  dns.lookup = function lookup(name, options, cb) {
    if (typeof options === 'function') { cb = options; options = {}; }
    if (typeof options === 'number') options = { family: options };
    if (name !== o.host) return orig.call(dns, name, options, cb);
    const address = o.spread > 1 ? `${base[0]}.${base[1]}.${base[2]}.${1 + (n++ % o.spread)}` : o.connectIp;
    if (options?.all) process.nextTick(cb, null, [{ address, family: 4 }]);
    else process.nextTick(cb, null, address, 4);
  };
}

const jwt = (claims, key) => {
  const h = Buffer.from('{"alg":"HS256","typ":"JWT"}').toString('base64url');
  const p = Buffer.from(JSON.stringify(claims)).toString('base64url');
  return `${h}.${p}.${createHmac('sha256', key).update(`${h}.${p}`).digest('base64url')}`;
};
const nowS = () => Math.floor(Date.now() / 1000);
const connToken = (o, sub, personal, key = o.hmac, exp = nowS() + o.ttl) => jwt({ sub, iat: nowS(), exp, channels: [personal] }, key);
const subToken = (o, sub, channel) => jwt({ sub, channel, iat: nowS(), exp: nowS() + o.ttl }, o.hmac);

// An errno name from an error or its cause chain (undici wraps them), else
// handshake_rejected.  The whole chain first: undici's outer error says
// "network error or non-101 status code" for both, and only a cause tells
// EMFILE / EADDRNOTAVAIL apart from a refused upgrade.
function kindOf(e) {
  let rejected = false;
  for (let x = e, d = 0; x && d < 8; x = x.cause, d++) {
    if (typeof x.code === 'string' && /^E[A-Z]+$/.test(x.code)) return x.code;
    const msg = String(x.message ?? '');
    const m = /\b(E[A-Z]{3,})\b/.exec(msg);
    if (m) return m[1];
    if (/non-101|status code|unexpected server response/i.test(msg)) rejected = true;
  }
  return rejected ? 'handshake_rejected' : 'error';
}

// 0.1 ms buckets to 10 s; the last one holds the rest (reported as
// over_10s: a percentile of 10000 there means "10 s or more").  Mergeable.
const HB = 100001;
const hAdd = (h, ms) => { h[Math.min(HB - 1, Math.max(0, Math.floor(ms * 10)))]++; };
function hPct(h, q) {
  let total = 0;
  for (let i = 0; i < HB; i++) total += h[i];
  if (!total) return null;
  const want = Math.ceil(total * q);
  for (let i = 0, c = 0; i < HB; i++) { c += h[i]; if (c >= want) return i / 10; }
  return null;
}

// One socket: JSON protocol frames may carry several newline-separated
// replies; a bare {} is the server ping and wants a {} back.
function dial(o, h) {
  const ws = new WebSocket(o.url, { headers: { Origin: o.origin } });
  ws.onopen = () => h.open(ws);
  ws.onerror = (ev) => h.error(kindOf(ev.error ?? ev));
  ws.onclose = (ev) => h.close(ev.code, ev.reason);
  ws.onmessage = (ev) => {
    const text = typeof ev.data === 'string' ? ev.data : Buffer.from(ev.data).toString();
    for (const line of text.split('\n')) {
      if (!line) continue;
      if (line === '{}') { try { ws.send('{}'); } catch { /* closing */ } continue; }
      let m;
      try { m = JSON.parse(line); } catch { h.error('bad_json'); continue; }
      if (m.id) h.reply(m); else if (m.push) h.push(m.push);
    }
  };
  return ws;
}

const upgradeHeaders = (origin) => ({
  Connection: 'Upgrade', Upgrade: 'websocket', 'Sec-WebSocket-Version': '13',
  'Sec-WebSocket-Key': randomBytes(16).toString('base64'), Origin: origin,
});

// A raw HTTP/1.1 request to the vhost (SNI + Host) or to :8000, for the
// status the WebSocket API hides (101, 403, 404).  Resolves the status
// or an errno name.
function rawRequest(o, method, path, headers = {}) {
  return new Promise((resolve) => {
    const tls = !o.direct;
    const req = (tls ? https : http).request({
      host: o.connectIp, port: o.port, method, path, agent: false, timeout: 5000,
      ...(tls ? { servername: o.host, rejectUnauthorized: false } : {}),
      headers: { Host: o.host, ...headers },
    });
    req.on('upgrade', (res, sock) => { sock.destroy(); resolve(101); });
    req.on('response', (res) => { res.resume(); resolve(res.statusCode); });
    req.on('timeout', () => req.destroy(Object.assign(new Error('timeout'), { code: 'ETIMEDOUT' })));
    req.on('error', (e) => resolve(kindOf(e)));
    req.end();
  });
}

// Internal API: the key in a header (never a URL or argv).
async function api(o, method, body, key = o.apiKey) {
  const headers = { 'Content-Type': 'application/json' };
  if (key) headers['X-API-Key'] = key;
  const r = await fetch(`${o.api}/api/${method}`, { method: 'POST', headers, body: JSON.stringify(body) });
  const text = await r.text();
  let json = null;
  try { json = JSON.parse(text); } catch { /* not JSON */ }
  return { status: r.status, json };
}

// ------------------------------------------------------------- worker

function runWorker() {
  const { o, run, index: w, count: W } = workerData;
  installLookup(o, w);
  const mine = [];
  for (let i = w; i < o.conns; i += W) mine.push(i);
  const st = {
    attempts: 0, connected: 0, subscribed: 0, connectFail: 0, live: 0, delivered: 0, deliveredPersonal: 0,
    stale: 0, maxLat: 0, firstAttempt: 0, lastSubscribed: 0, connectErrors: {}, closes: {}, errors: {},
  };
  const lat = new Uint32Array(HB), conLat = new Uint32Array(HB);
  const threadSubs = new Uint32Array(o.channels), userConns = new Uint32Array(o.users);
  const socks = new Set();
  let opened = 0, resolved = 0, readySent = false, sampled = false;
  let iv = { n: 0, sum: 0, max: 0 };

  const maybeReady = () => {
    if (readySent || resolved < mine.length) return;
    readySent = true;
    parentPort.postMessage({ type: 'ready', threadSubs, userConns });
  };

  const onPush = (p) => {
    if (p.disconnect) { bump(st.closes, `push_${p.disconnect.code}`); return; }
    const d = p.pub?.data;
    if (!d) return;
    if (d.r !== run) { st.stale++; return; }
    const ms = now() - d.ts;
    hAdd(lat, ms);
    if (ms > st.maxLat) st.maxLat = ms;
    st.delivered++;
    if (p.channel?.includes(':user_')) st.deliveredPersonal++;
    iv.n++; iv.sum += ms; if (ms > iv.max) iv.max = ms;
  };

  function openClient(i) {
    const u = i % o.users, k = i % o.channels;
    const sub = String(o.userBase + u);
    const personal = `${o.prefix}:user_${sub}`, thread = `${o.prefix}:thread_${o.threadBase + k}`;
    const c = { ws: null, t0: now(), done: false, live: false, intentional: false, kind: '', timer: null };
    st.attempts++;
    if (!st.firstAttempt) st.firstAttempt = c.t0;
    const settle = () => { c.done = true; clearTimeout(c.timer); resolved++; };
    const fail = (kind) => {
      if (c.done) return;
      settle();
      st.connectFail++;
      bump(st.connectErrors, kind);
      // Which status refused the upgrade (403 origin, 502, 503): ask once.
      if (kind === 'handshake_rejected' && !sampled) {
        sampled = true;
        rawRequest(o, 'GET', '/connection/websocket', upgradeHeaders(o.origin)).then((s) => bump(st.errors, `handshake_status_${s}`));
      }
      c.intentional = true;
      socks.delete(c);
      try { c.ws?.close(); } catch { /* not open */ }
      maybeReady();
    };
    c.timer = setTimeout(() => fail('timeout'), o.connectTimeout * 1000);
    try {
      c.ws = dial(o, {
        open: (ws) => ws.send(JSON.stringify({ id: 1, connect: { token: connToken(o, sub, personal), name: 'ws-load' } })),
        error: (kind) => { if (kind === 'bad_json') bump(st.errors, kind); else c.kind = kind; },
        close: (code) => {
          if (c.intentional) return;
          socks.delete(c);
          if (!c.done) { fail(c.kind || `close_${code}`); return; }
          if (c.live) { c.live = false; st.live--; bump(st.closes, String(code)); }
        },
        reply: (m) => {
          if (m.id === 1) {
            if (c.done) return; // timed out meanwhile
            if (m.error) { fail(`connect_error_${m.error.code}`); return; }
            st.connected++;
            if (!m.connect?.subs?.[personal]) bump(st.errors, 'personal_not_in_subs');
            c.ws.send(JSON.stringify({ id: 2, subscribe: { channel: thread, token: subToken(o, sub, thread) } }));
          } else if (m.id === 2) {
            if (c.done) return;
            if (m.error) { fail(`subscribe_error_${m.error.code}`); return; }
            settle();
            const t = now();
            hAdd(conLat, t - c.t0);
            st.lastSubscribed = t;
            c.live = true; st.live++; st.subscribed++;
            threadSubs[k]++; userConns[u]++;
            maybeReady();
          }
        },
        push: onPush,
      });
    } catch (e) { fail(`ctor_${kindOf(e)}`); return; }
    socks.add(c);
  }

  const t0 = now(), perS = o.ramp / W;
  const rampTimer = setInterval(() => {
    const due = Math.min(mine.length, Math.floor(((now() - t0) / 1000) * perS) + 1);
    while (opened < due) openClient(mine[opened++]);
    if (opened >= mine.length) clearInterval(rampTimer);
  }, 10);
  const tickTimer = setInterval(() => {
    parentPort.postMessage({ type: 'tick', st, iv });
    iv = { n: 0, sum: 0, max: 0 };
  }, 1000);
  if (!mine.length) maybeReady();

  parentPort.on('message', (m) => {
    if (m.cmd !== 'stop') return;
    clearInterval(rampTimer); clearInterval(tickTimer);
    for (const c of socks) { c.intentional = true; try { c.ws.close(1000); } catch { /* gone */ } }
    parentPort.postMessage({ type: 'final', st, lat, conLat });
  });
}

// --------------------------------------------------------------- load

async function runLoad(o, run) {
  if ((o.rate > 0 || o.personalRate > 0) && !o.apiKey) die('CF_APIKEY is not set (publishing needs it)');
  const W = o.workers, last = new Array(W).fill(null), finals = new Array(W).fill(null);
  const threadSubs = new Uint32Array(o.channels), userConns = new Uint32Array(o.users);
  const ivAgg = { n: 0, sum: 0, max: 0 };
  let ready = 0, nFinal = 0, phase = 'ramp', readyResolve, finalResolve;
  const allReady = new Promise((r) => { readyResolve = r; });
  const allFinal = new Promise((r) => { finalResolve = r; });
  const workers = [];
  const pub = { ok: 0, failed: 0, requests: 0, seq: 0, expected: 0, expectedPersonal: 0, maxBacklog: 0, errors: {} };

  for (let w = 0; w < W; w++) {
    const wk = new Worker(new URL(import.meta.url), { workerData: { o, run, index: w, count: W } });
    wk.on('message', (m) => {
      if (m.type === 'tick') {
        last[w] = m.st;
        ivAgg.n += m.iv.n; ivAgg.sum += m.iv.sum; ivAgg.max = Math.max(ivAgg.max, m.iv.max);
      } else if (m.type === 'ready') {
        for (let k = 0; k < o.channels; k++) threadSubs[k] += m.threadSubs[k];
        for (let u = 0; u < o.users; u++) userConns[u] += m.userConns[u];
        if (++ready === W) readyResolve();
      } else if (m.type === 'final') {
        finals[w] = m; last[w] = m.st;
        if (++nFinal === W) finalResolve();
      }
    });
    wk.on('error', (e) => die(`worker ${w}: ${e.stack || e.message}`));
    workers.push(wk);
  }

  const tStart = now();
  let prevDelivered = 0, prevOk = 0, prevT = tStart;
  const sum = (k) => last.reduce((s, x) => s + (x ? x[k] : 0), 0);
  const progress = setInterval(() => {
    const t = now(), dt = (t - prevT) / 1000, d = sum('delivered');
    process.stderr.write(`[ws-load] ${phase} t=${Math.round((t - tStart) / 1000)}s `
      + `sockets ${sum('subscribed')}/${o.conns} live ${sum('live')} fail ${sum('connectFail')} | `
      + `pub ok ${pub.ok} (${Math.round((pub.ok - prevOk) / dt)}/s) err ${pub.failed} | `
      + `dlv ${d} (${Math.round((d - prevDelivered) / dt)}/s) mean ${ivAgg.n ? r2(ivAgg.sum / ivAgg.n) : '-'}ms max ${r2(ivAgg.max)}ms\n`);
    prevDelivered = d; prevOk = pub.ok; prevT = t;
    ivAgg.n = 0; ivAgg.sum = 0; ivAgg.max = 0;
  }, o.progress * 1000);

  await allReady;
  const rampS = (now() - tStart) / 1000;
  phase = 'publish';
  const tPub = now();
  await publishPhase(o, run, threadSubs, userConns, pub);
  const pubS = (now() - tPub) / 1000;
  phase = 'drain';
  await new Promise((r) => setTimeout(r, o.drain * 1000));
  for (const wk of workers) wk.postMessage({ cmd: 'stop' });
  await Promise.race([allFinal, new Promise((r) => setTimeout(r, 30000))]);
  clearInterval(progress);

  // Merge.
  const lat = new Uint32Array(HB), conLat = new Uint32Array(HB);
  const agg = { connectErrors: {}, closes: {}, errors: {} };
  let firstAttempt = Infinity, lastSubscribed = 0, maxLat = 0;
  for (const f of finals) {
    if (!f) continue;
    for (let i = 0; i < HB; i++) { lat[i] += f.lat[i]; conLat[i] += f.conLat[i]; }
    for (const k of ['connectErrors', 'closes', 'errors']) for (const [e, n] of Object.entries(f.st[k])) bump(agg[k], e, n);
    if (f.st.firstAttempt) firstAttempt = Math.min(firstAttempt, f.st.firstAttempt);
    lastSubscribed = Math.max(lastSubscribed, f.st.lastSubscribed);
    maxLat = Math.max(maxLat, f.st.maxLat);
  }
  const subscribed = sum('subscribed'), delivered = sum('delivered'), dPersonal = sum('deliveredPersonal');
  const span = (lastSubscribed - firstAttempt) / 1000;
  const summary = {
    tool: 'ws-load', label: o.label || undefined, run, mode: o.direct ? 'direct' : 'nginx', url: o.url,
    workers: W, workers_reported: nFinal, spread: o.spread, conns: o.conns, ramp_per_s: o.ramp,
    channels: o.channels, users: o.users, rate: o.rate, personal_rate: o.personalRate, batch: o.batch,
    duration_s: o.duration, ramp_s: r2(rampS), publish_s: r2(pubS),
    connect: {
      attempted: sum('attempts'), connected: sum('connected'), subscribed, failed: sum('connectFail'),
      rate_per_s: span > 0 ? r2(subscribed / span) : null,
      p50_ms: hPct(conLat, 0.5), p99_ms: hPct(conLat, 0.99), errors: agg.connectErrors,
    },
    drops: { live_at_end: sum('live'), closes: agg.closes },
    publish: {
      ok: pub.ok, failed: pub.failed, requests: pub.requests, max_backlog: pub.maxBacklog,
      per_s: pubS > 0 ? r2(pub.ok / pubS) : null, errors: pub.errors,
    },
    delivery: {
      expected: pub.expected, delivered, ratio: pub.expected ? Math.round((delivered / pub.expected) * 1e5) / 1e5 : null,
      personal_expected: pub.expectedPersonal, personal_delivered: dPersonal, stale: sum('stale'),
      latency_ms: { p50: hPct(lat, 0.5), p95: hPct(lat, 0.95), p99: hPct(lat, 0.99), max: r2(maxLat), over_10s: lat[HB - 1] },
    },
    errors: agg.errors,
  };
  process.stdout.write(`${JSON.stringify(summary)}\n`);
  await Promise.all(workers.map((wk) => wk.terminate()));
}

// Thread publishes round-robin over the channels, personal ones over the
// users; each 5 ms tick sends what is due, up to --batch per request, at
// most --inflight requests open.  The stamp is taken at send time, so a
// backlog shows in max_backlog, not in the delivery latency.
function publishPhase(o, run, threadSubs, userConns, pub) {
  const t0 = now(), end = t0 + o.duration * 1000, queue = [];
  let tSent = 0, pSent = 0, inflight = 0;
  const accept = (c) => { pub.ok++; pub.expected += c.exp; if (c.personal) pub.expectedPersonal += c.exp; };
  const reject = (c, why) => { pub.failed++; bump(pub.errors, why); };

  const send = (cmds) => {
    const ts = now();
    const items = cmds.map((c) => ({ channel: c.channel, data: { t: 'bench', r: run, s: pub.seq++, ts } }));
    const req = o.batch > 1 ? api(o, 'batch', { commands: items.map((x) => ({ publish: x })) }) : api(o, 'publish', items[0]);
    inflight++; pub.requests++;
    req.then((r) => {
      if (r.status !== 200) { cmds.forEach((c) => reject(c, `http_${r.status}`)); return; }
      if (r.json?.error) { cmds.forEach((c) => reject(c, `api_${r.json.error.code}`)); return; }
      if (o.batch > 1) {
        const reps = r.json?.replies ?? [];
        cmds.forEach((c, j) => (reps[j] && !reps[j].error ? accept(c) : reject(c, reps[j] ? `api_${reps[j].error.code}` : 'reply_missing')));
      } else accept(cmds[0]);
    }).catch((e) => cmds.forEach((c) => reject(c, kindOf(e)))).finally(() => { inflight--; });
  };

  return new Promise((resolve) => {
    const timer = setInterval(() => {
      const el = (Math.min(now(), end) - t0) / 1000;
      const wantT = Math.floor(el * o.rate), wantP = Math.floor(el * o.personalRate);
      while (tSent < wantT) { const k = tSent++ % o.channels; queue.push({ channel: `${o.prefix}:thread_${o.threadBase + k}`, exp: threadSubs[k], personal: false }); }
      while (pSent < wantP) { const u = pSent++ % o.users; queue.push({ channel: `${o.prefix}:user_${o.userBase + u}`, exp: userConns[u], personal: true }); }
      pub.maxBacklog = Math.max(pub.maxBacklog, queue.length);
      while (queue.length && inflight < o.inflight) send(queue.splice(0, o.batch));
      if (now() >= end && !queue.length) {
        clearInterval(timer);
        const wait = setInterval(() => { if (!inflight) { clearInterval(wait); resolve(); } }, 10);
      }
    }, 5);
  });
}

// -------------------------------------------------------------- probe

// One socket through the whole add-on path: connect (personal channel in
// subs), subscribe to the thread, publish to both, receive both.
function probeHappy(o, run) {
  return new Promise((resolve) => {
    const sub = String(o.userBase), personal = `${o.prefix}:user_${sub}`, thread = `${o.prefix}:thread_${o.threadBase}`;
    const r = { stage: 'open' }, got = {};
    let ws, settled = false;
    const finish = (x = {}) => {
      if (settled) return;
      settled = true; clearTimeout(t); Object.assign(r, x);
      try { ws?.close(1000); } catch { /* gone */ }
      resolve(r);
    };
    const t = setTimeout(() => finish({ timeout: true }), 10000);
    try {
      ws = dial(o, {
        open: (s) => { r.stage = 'connect'; s.send(JSON.stringify({ id: 1, connect: { token: connToken(o, sub, personal), name: 'ws-load-probe' } })); },
        error: (k) => { r.error = k; },
        close: (code, reason) => finish({ close: code, reason }),
        reply: (m) => {
          if (m.id === 1) {
            if (m.error) { finish({ connect_error: m.error }); return; }
            r.version = m.connect?.version; r.ping_s = m.connect?.ping; r.pong = m.connect?.pong;
            r.personal_in_subs = Boolean(m.connect?.subs?.[personal]);
            r.stage = 'subscribe';
            ws.send(JSON.stringify({ id: 2, subscribe: { channel: thread, token: subToken(o, sub, thread) } }));
          } else if (m.id === 2) {
            if (m.error) { finish({ subscribe_error: m.error }); return; }
            r.subscribed = true;
            if (!o.apiKey) { finish({ publish: 'skipped (no CF_APIKEY)' }); return; }
            r.stage = 'deliver';
            const ts = now();
            api(o, 'batch', { commands: [thread, personal].map((channel, s) => ({ publish: { channel, data: { t: 'bench', r: run, s, ts } } })) })
              .then((p) => { if (p.status !== 200 || p.json?.error || p.json?.replies?.some((x) => x.error)) finish({ publish_error: p.status === 200 ? p.json : p.status }); })
              .catch((e) => finish({ publish_error: kindOf(e) }));
          }
        },
        push: (p) => {
          const d = p.pub?.data;
          if (d?.r !== run) return;
          got[p.channel === thread ? 'thread_ms' : 'personal_ms'] = r2(now() - d.ts);
          if (got.thread_ms != null && got.personal_ms != null) finish({ delivered: got });
        },
      });
    } catch (e) { finish({ error: kindOf(e) }); }
  });
}

// A connect that must not succeed: an error reply or a close is a pass.
function probeRefused(o, connect) {
  return new Promise((resolve) => {
    let ws, settled = false, kind = '';
    const finish = (x) => { if (settled) return; settled = true; clearTimeout(t); try { ws?.close(); } catch { /* gone */ } resolve(x); };
    const t = setTimeout(() => finish({ refused: false, detail: 'no answer' }), 10000);
    try {
      ws = dial(o, {
        open: (s) => s.send(JSON.stringify({ id: 1, connect })),
        error: (k) => { kind = k; },
        close: (code, reason) => finish({ refused: true, close: code, reason, error: kind || undefined }),
        reply: (m) => {
          if (m.id !== 1) return;
          finish(m.error ? { refused: true, reply_error: m.error } : { refused: false, detail: 'connected' });
        },
        push: () => {},
      });
    } catch (e) { finish({ refused: false, detail: kindOf(e) }); }
  });
}

async function runProbe(o, run) {
  if (!o.hmac) die('CF_HMAC is not set');
  const checks = [];
  const add = (name, ok, detail) => {
    checks.push({ name, ok, ...detail });
    process.stderr.write(`[probe] ${ok ? 'PASS' : 'FAIL'} ${name} ${JSON.stringify(detail)}\n`);
  };
  const sub = String(o.userBase + 1), personal = `${o.prefix}:user_${sub}`;

  let s = await rawRequest(o, 'GET', '/connection/websocket', upgradeHeaders(o.origin));
  add('upgrade_own_origin', s === 101, { origin: o.origin, status: s });
  s = await rawRequest(o, 'GET', '/connection/websocket', upgradeHeaders('https://evil.example'));
  add('upgrade_foreign_origin_refused', typeof s === 'number' && s >= 400 && s < 500, { origin: 'https://evil.example', status: s, want: 403 });

  const happy = await probeHappy(o, run);
  add('connect_subscribe_deliver', Boolean(happy.personal_in_subs && happy.subscribed && (happy.delivered || !o.apiKey)), happy);

  let r = await probeRefused(o, { token: connToken(o, sub, personal, randomBytes(48).toString('hex')), name: 'ws-load-probe' });
  add('token_wrong_key_refused', r.refused, r);
  r = await probeRefused(o, { name: 'ws-load-probe' });
  add('token_missing_refused', r.refused, r);
  r = await probeRefused(o, { token: connToken(o, sub, personal, o.hmac, nowS() - 60), name: 'ws-load-probe' });
  add('token_expired_refused', r.refused, r);

  try {
    const a = await api(o, 'info', {}, '');
    add('api_without_key_401', a.status === 401, { status: a.status });
  } catch (e) { add('api_without_key_401', false, { error: kindOf(e) }); }

  // Through nginx only: the API, health and SSE stay unpublished (the
  // forum's 404), and a plain POST is not an upgrade.  /api is XenForo's own
  // REST API route (400 "no_api_key_in_request" on the live test), so there
  // the check is only that Centrifugo's API does not answer (its 401).
  if (!o.direct) {
    for (const p of ['/api', '/health', '/connection/sse']) {
      s = await rawRequest(o, 'GET', p, { Origin: o.origin });
      const ok = p === '/api' ? (typeof s === 'number' && s !== 401 && s !== 200) : s === 404;
      add(`nginx_hides_${p.slice(1).replace('/', '_')}`, ok, { status: s, want: p === '/api' ? 'not Centrifugo (401/200)' : 404 });
    }
    s = await rawRequest(o, 'POST', '/connection/websocket', { Origin: o.origin, 'Content-Length': '0' });
    add('nginx_post_websocket_403', s === 403, { status: s, want: 403 });
  }

  const failed = checks.filter((c) => !c.ok).length;
  process.stdout.write(`${JSON.stringify({ tool: 'ws-load', probe: true, run, mode: o.direct ? 'direct' : 'nginx', url: o.url, passed: checks.length - failed, failed, checks })}\n`);
  process.exitCode = failed ? 1 : 0;
}

// --------------------------------------------------------------- main

async function main() {
  if (typeof WebSocket !== 'function') die(`Node ${process.versions.node} has no global WebSocket (Node 22+)`);
  const o = parseArgs(process.argv.slice(2));
  o.hmac = process.env.CF_HMAC || '';
  o.apiKey = process.env.CF_APIKEY || '';
  if (!o.hmac) die('CF_HMAC is not set (run through ws-load.sh)');
  // Tokens outlive the run: no expiry disconnect inside a measurement.
  o.ttl = Math.ceil(o.conns / o.ramp + o.duration + o.drain + o.connectTimeout) + 3600;
  installLookup(o);
  const run = randomBytes(4).toString('hex');
  if (o.probe) await runProbe(o, run);
  else await runLoad(o, run);
  // fetch's keep-alive sockets to :8001 would hold the loop a few seconds.
  process.exit(process.exitCode ?? 0);
}

if (isMainThread) main().catch((e) => die(e.stack || e.message));
else runWorker();
