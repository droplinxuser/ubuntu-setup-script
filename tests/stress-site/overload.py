#!/usr/bin/env python3
"""Open-loop overload test of one uncached page (1.22.76, listen.backlog).

wrk is closed-loop: its N connections wait for their answers, so a queue never
grows past N.  Real visitors keep arriving and give up after a while.  This
sends RATE new requests a second for SECS seconds, each on its own HTTPS
connection, and drops the ones not answered within GIVEUP seconds.  Reported:
answered in time (ok), refused (5xx), given up; per 10 s and in total; then
how long the site needs after the last request to answer within a second again.
PROCS client processes share the rate, so the client is not the bottleneck
(behind= is the worst delay of its own schedule; discard a run over 1 s).

Usage: overload.py RATE SECS GIVEUP [PROCS]    (loopback, on the bench host)
"""
import asyncio, json, multiprocessing as mp, ssl, sys, time

RATE, SECS, GIVEUP = float(sys.argv[1]), float(sys.argv[2]), float(sys.argv[3])
PROCS = int(sys.argv[4]) if len(sys.argv) > 4 else 4
HOST = "xf.test.local"
CTX = ssl.create_default_context()
CTX.check_hostname = False
CTX.verify_mode = ssl.CERT_NONE
REQ = (f"GET / HTTP/1.1\r\nHost: {HOST}\r\nUser-Agent: setup-bench/1.0\r\n"
       "Cookie: xf_session=bench-bypass\r\nConnection: close\r\n\r\n").encode()


async def fetch():
    r, w = await asyncio.open_connection("127.0.0.1", 443, ssl=CTX, server_hostname=HOST)
    try:
        w.write(REQ)
        line = await r.readline()
        while await r.read(65536):
            pass
        return int(line.split()[1])
    finally:
        w.transport.abort()


async def client(n, start, rows, lat):
    behind, tasks = 0.0, []

    async def one(slot):
        t = time.monotonic()
        try:
            code = await asyncio.wait_for(fetch(), GIVEUP)
            kind = "ok" if code == 200 else "refused" if code >= 500 else "other"
            if kind == "ok":
                lat.append(time.monotonic() - t)
        except asyncio.TimeoutError:
            kind = "gaveup"
        except Exception:
            kind = "error"
        rows.setdefault(slot, {}).setdefault(kind, 0)
        rows[slot][kind] += 1

    for i in range(n, int(RATE * SECS), PROCS):
        wait = start + i / RATE - time.monotonic()
        if wait > 0:
            await asyncio.sleep(wait)
        else:
            behind = max(behind, -wait)
        tasks.append(asyncio.create_task(one(int(i / RATE // 10) * 10)))
    await asyncio.gather(*tasks)
    return behind


def worker(n, start, q):
    rows, lat = {}, []
    behind = asyncio.run(client(n, start, rows, lat))
    q.put(json.dumps([rows, lat, behind]))


async def recover(end):
    await asyncio.sleep(max(0, end - time.monotonic()))
    while time.monotonic() - end < 300:
        t = time.monotonic()
        try:
            if await asyncio.wait_for(fetch(), 1) == 200:
                break
        except Exception:
            pass
        await asyncio.sleep(max(0, 0.25 - (time.monotonic() - t)))
    return time.monotonic() - end


if __name__ == "__main__":
    q, start = mp.Queue(), time.monotonic() + 1
    ps = [mp.Process(target=worker, args=(n, start, q)) for n in range(PROCS)]
    for p in ps:
        p.start()
    back = asyncio.run(recover(start + SECS))
    rows, lat, behind, total = {}, [], 0, {}
    for _ in ps:
        r, l, b = json.loads(q.get())
        behind = max(behind, b)
        lat += l
        for s, kinds in r.items():
            for k, v in kinds.items():
                rows.setdefault(int(s), {}).setdefault(k, 0)
                rows[int(s)][k] += v
                total[k] = total.get(k, 0) + v
    for p in ps:
        p.join()
    for s in sorted(rows):
        print(f"t={s:>3}s  " + "  ".join(f"{k}={v}" for k, v in sorted(rows[s].items())))
    lat.sort()
    pc = lambda f: lat[min(len(lat) - 1, int(len(lat) * f))] if lat else 0
    print("TOTAL  " + "  ".join(f"{k}={v}" for k, v in sorted(total.items()))
          + f"  p50={pc(.5):.2f}s p99={pc(.99):.2f}s  recovered_after={back:.1f}s  behind={behind:.2f}s")
