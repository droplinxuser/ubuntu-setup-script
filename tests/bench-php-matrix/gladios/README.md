# Gladios vs the Anubis gate (2026-12-09)

Harness for the comparison in `tests/stress-site/RESULTS.md` ("Gladios vs
the Anubis gate").  Run as root on a bench host with the 1.22.57 stack, the
XenForo audit vhost (`xf.test.local` -> 127.0.0.1) and wrk, from `/root/gl`
holding these scripts and Gladios's source in `src/gladios-main`:

1. `build-njs.sh`: njs as a dynamic module, built with the live nginx
   recipe (`nginx-build.sh build-arm`; give it `NGINX_BUILD_CONF` with the
   live versions pinned, or the module will not load).
2. Install Anubis if the host has none (`anubis-build.sh ensure` and `seo`).
3. `XFV=/etc/nginx/conf.d/xf.test.local.conf setup-gladios.sh`: Gladios's
   files by hand (not its curl|sh installer), the arms' config, two include
   hooks, `gladios` in the guest cache's cookie allowlist.
4. `tests/stress-site/set-clock.sh 3600`, then `ROUNDS=5 bench-gladios.sh`.
5. `post.sh`: verify cost, `anubis-probe.sh`, `gl-probe.sh` for both
   Gladios arms, memory.
6. `ANUBIS_REMOVE=1 gl-undo.sh`.
