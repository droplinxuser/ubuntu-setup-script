#!/usr/bin/env bash
# Run ws-load.mjs with Centrifugo's token secret and API key in its
# environment (CF_HMAC, CF_APIKEY).  Never on an argv: ps shows those, and
# `env K=V node` would put them there.  secrets.env is parsed, not sourced:
# it is data, and only the two KEY=value lines setup.sh writes are taken.
#
# Usage (root, on the Centrifugo host):
#   tests/bench-centrifugo/ws-load.sh --probe [--host xf.test.local]
#   tests/bench-centrifugo/ws-load.sh --conns 5000 --ramp 1000 --rate 100 --duration 60
# NODE=/path/to/node overrides the interpreter; CENTRIFUGO_SECRETS the file.
set -Eeuo pipefail
export LC_ALL=C.UTF-8

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
secrets=${CENTRIFUGO_SECRETS:-/etc/centrifugo/secrets.env}
node=${NODE:-node}

[[ -r $secrets ]] || { echo "ws-load.sh: cannot read ${secrets} (root:root 0600: run as root)" >&2; exit 1; }
command -v "$node" >/dev/null || { echo "ws-load.sh: ${node} not found (Node 22+ for the global WebSocket)" >&2; exit 1; }

hmac="" key=""
while IFS= read -r line || [[ -n $line ]]; do
  k=${line%%=*} v=${line#*=}
  # lib/centrifugo.sh's CENTRIFUGO_SECRET_RE: nothing a shell or JSON needs escaped.
  [[ $line == *=* && $v =~ ^[A-Za-z0-9+/=._-]{32,512}$ ]] || continue
  case $k in
    HMAC_SECRET) hmac=$v ;;
    API_KEY) key=$v ;;
  esac
done < "$secrets"
[[ -n $hmac ]] || { echo "ws-load.sh: no HMAC_SECRET line in ${secrets}" >&2; exit 1; }
[[ -n $key ]] || echo "ws-load.sh: no API_KEY line in ${secrets}; publishing will be refused" >&2

# One fd per socket, plus nginx's two when testing through it on the same
# host: take the hard limit (root may raise it first).
ulimit -n 1048576 2>/dev/null || ulimit -n "$(ulimit -Hn)" 2>/dev/null || true

# export is a builtin: the values reach node's environment (0400
# /proc/PID/environ), never an argv.  The vhost's certificate is
# self-signed on the test host; this applies to this process only.
export CF_HMAC=$hmac CF_APIKEY=$key NODE_TLS_REJECT_UNAUTHORIZED=0
unset hmac key
exec "$node" "${here}/ws-load.mjs" "$@"
