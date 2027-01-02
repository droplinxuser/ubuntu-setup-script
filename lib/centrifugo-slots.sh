# shellcheck shell=bash
# shellcheck disable=SC2034 # read by lib/centrifugo.sh, centrifugo-build.sh, restart.sh, diagnostics.sh
# ---------------------------------------------------------------------------
# Centrifugo updates that close no websocket (1.22.104)
# ---------------------------------------------------------------------------
# A websocket lives in one process, so replacing the process always closes it.
# Instead two slots (tools/centrifugo-build.sh): the new version starts in the
# idle one, new connections go there, and the old process keeps the sockets it
# has until they leave.
#   slot A  centrifugo.service    ws 127.0.0.1:8000, API and /health :8001
#   slot B  centrifugo-b.service  ws 127.0.0.1:8002, API and /health :8003
# ROOT/active-b is the only record of the active slot: nginx looks it up for
# each new connection (server-configs-nginx 1.7.44; no reload), the units'
# start conditions at boot.  Creating or removing it is the switch.
#
# The two processes share nothing (memory engine), so PHP has to publish to
# both: config.php lists both APIs all the time ('apis'), and the add-on sends
# every batch to each.  A board whose add-on does not would leave the sockets of
# one slot open and silent, which is worse than a restart; so the switch needs
# the add-on on every board, and the config.php line old enough for OPcache.
# Without them --optimize holds the update back while sockets are open.
#
# The old slot is emptied by the browsers: the add-on's "move" push makes each
# one open a second connection, then close the old one.  The tool's "drain",
# once a minute from a transient timer, stops the old process when it is empty
# or after CENTRIFUGO_DRAIN_SECS.  A reboot starts the active slot only.

CENTRIFUGO_RUN_DIR=${CENTRIFUGO_RUN_DIR:-/run/setup-centrifugo}
CENTRIFUGO_SLOT_MARK="${CENTRIFUGO_BUILD_ROOT}/active-b"
CENTRIFUGO_DRAIN_STATE="${CENTRIFUGO_RUN_DIR}/drain"
CENTRIFUGO_DRAIN_TIMER=setup-centrifugo-drain
CENTRIFUGO_DRAIN_SECS=14400
CENTRIFUGO_UNIT_FILE_B="${CENTRIFUGO_BUILD_SYSTEMD_DIR}/centrifugo-b.service"
# Where USS Accelerator says how many processes it serves at once
# (REALTIME_SLOTS, 1.83.0+): publishes to both APIs and moves its sockets.
# Not its version number: an edition of its own may have the one without the
# other.
CENTRIFUGO_ADDON_SLOTS_FILE=src/addons/USS/Accelerator/Realtime/Config.php
# PHP reads a changed config.php within opcache.revalidate_freq (60 s).
CENTRIFUGO_XF_SETTLE_SECS=120
# PHP publishes to both.
CENTRIFUGO_API_URL=http://127.0.0.1:8001/api
CENTRIFUGO_API_URL_B=http://127.0.0.1:8003/api
CENTRIFUGO_SWITCH=0          # 1: this run may switch slots instead of restarting
CENTRIFUGO_HOLD=0            # 1: this run keeps the running binary
CENTRIFUGO_DRAIN_SEEN=""     # the slot that was being emptied when the run began
CENTRIFUGO_PORTS_UNIT=centrifugo-ports.service
CENTRIFUGO_PORTS_FOREIGN="${CENTRIFUGO_BUILD_ROOT}/ports-foreign"
# That service puts a file named after each port it holds here, so a file means
# that no Centrifugo can answer there: PHP then leaves the address out instead
# of being refused on every publish (1.22.105; the config.php line).
CENTRIFUGO_IDLE_DIR=/run/setup-centrifugo-idle
# A page that read config.php before the files went away publishes to the old
# slot only; a switch gives it this long before anyone is on the new one.
CENTRIFUGO_IDLE_SETTLE_SECS=60

centrifugo_slot() { if [[ -e $CENTRIFUGO_SLOT_MARK ]]; then printf b; else printf a; fi; }
centrifugo_slot_other() { if [[ $1 == b ]]; then printf a; else printf b; fi; }
centrifugo_slot_unit() { if [[ $1 == b ]]; then printf centrifugo-b; else printf centrifugo; fi; }
centrifugo_slot_ws() { if [[ $1 == b ]]; then printf 8002; else printf 8000; fi; }
centrifugo_slot_api() { if [[ $1 == b ]]; then printf 8003; else printf 8001; fi; }
# The active slot's unit, ports and health address, for every caller.
centrifugo_slot_use() {
  local s
  s=$(centrifugo_slot)
  CENTRIFUGO_UNIT=$(centrifugo_slot_unit "$s")
  CENTRIFUGO_ACTIVE_WS=$(centrifugo_slot_ws "$s")
  CENTRIFUGO_ACTIVE_API=$(centrifugo_slot_api "$s")
  CENTRIFUGO_HEALTH_URL="http://127.0.0.1:${CENTRIFUGO_ACTIVE_API}/health"
  # For a board that knows one API only ('apiUrl', the add-on's options).
  CENTRIFUGO_ACTIVE_API_URL="http://127.0.0.1:${CENTRIFUGO_ACTIVE_API}/api"
}
centrifugo_slot_use

# The slot being emptied, or nothing.
centrifugo_drain_slot() {
  local s
  [[ -f $CENTRIFUGO_DRAIN_STATE ]] || return 0
  s=$(centrifugo_build_info_get slot "$CENTRIFUGO_DRAIN_STATE")
  [[ $s =~ ^[ab]$ && $s != "$(centrifugo_slot)" ]] || return 0
  systemctl is-active --quiet "$(centrifugo_slot_unit "$s")" 2>/dev/null && printf '%s' "$s"
  return 0
}
# Open websockets of a slot, from the kernel; empty when unknown.
centrifugo_slot_sockets() { # slot
  local out
  out=$(ss -Htn state established "( sport = :$(centrifugo_slot_ws "$1") )" 2>/dev/null) || return 0
  if [[ -z $out ]]; then printf 0; else grep -c . <<<"$out"; fi
}

# Create or remove the marker: the one commit point of a switch.
centrifugo_slot_mark() { # a|b
  if [[ $1 == b ]]; then
    : > "${CENTRIFUGO_SLOT_MARK}.new" && chmod 644 "${CENTRIFUGO_SLOT_MARK}.new" \
      && mv -f "${CENTRIFUGO_SLOT_MARK}.new" "$CENTRIFUGO_SLOT_MARK" || return 1
  else
    rm -f "$CENTRIFUGO_SLOT_MARK" || return 1
  fi
  centrifugo_slot_use
}

# Empty SLOT: the state the tool's "drain" reads, a first look now (it sends
# the move signal), then one a minute.
centrifugo_drain_start() { # slot
  local now
  now=$(date +%s)
  install -d -m 755 "$CENTRIFUGO_RUN_DIR"
  printf 'slot=%s\ndeadline=%s\nzero=0\nmoved=0\n' "$1" "$(( now + CENTRIFUGO_DRAIN_SECS ))" > "$CENTRIFUGO_DRAIN_STATE" || return 1
  centrifugo_drain_timer
  "$CENTRIFUGO_BUILD_TOOL" drain >/dev/null 2>&1 || true
}
centrifugo_drain_timer() {
  systemctl is-active --quiet "${CENTRIFUGO_DRAIN_TIMER}.timer" 2>/dev/null && return 0
  systemctl reset-failed "${CENTRIFUGO_DRAIN_TIMER}.timer" "${CENTRIFUGO_DRAIN_TIMER}.service" >/dev/null 2>&1 || true
  systemd-run --quiet --collect --unit="$CENTRIFUGO_DRAIN_TIMER" --description="Stop the previous Centrifugo once its websockets have left (setup.sh)" \
    --on-calendar='*-*-* *:*:00' --timer-property=AccuracySec=5s "$CENTRIFUGO_BUILD_TOOL" drain >/dev/null 2>&1 \
    || cf_warn "the timer that stops the previous Centrifugo did not start; the next setup.sh run stops it"
}
# Stop the slot being emptied now (purge, --restart-all).
centrifugo_drain_abort() {
  local s
  s=$(centrifugo_drain_slot)
  [[ -z $s ]] || systemctl stop "$(centrifugo_slot_unit "$s")" 2>/dev/null || true
  rm -f "$CENTRIFUGO_DRAIN_STATE"
  systemctl stop "${CENTRIFUGO_DRAIN_TIMER}.timer" >/dev/null 2>&1 || true
}

# PHP sends each batch, with the API key, to both APIs, and any local account
# may listen on a free port above 1023.  So a small service keeps the idle
# slot's two ports bound without listening: a connection is refused, nobody
# else can take them.  It follows the marker; a switch stops it for the start.
# Never on a host where another program uses one of them: it would take the
# port while that program restarts.  ROOT/ports-foreign remembers that, for the
# unit's start condition too; removing the file turns the service on again.
centrifugo_ports_hold() {
  if [[ ! -e $CENTRIFUGO_PORTS_FOREIGN ]] && ! centrifugo_ports_free "$(centrifugo_slot_other "$(centrifugo_slot)")"; then
    cf_warn "${REPLY}; updates will not keep websockets open until it uses another port (then remove ${CENTRIFUGO_PORTS_FOREIGN})"
    : > "$CENTRIFUGO_PORTS_FOREIGN"
    centrifugo_ports_release
  fi
  [[ ! -e $CENTRIFUGO_PORTS_FOREIGN ]] || return 0
  systemctl start "$CENTRIFUGO_PORTS_UNIT" >/dev/null 2>&1 || true
}
centrifugo_ports_release() { systemctl stop "$CENTRIFUGO_PORTS_UNIT" >/dev/null 2>&1 || true; }

# What an interrupted run left: a slot started for a check but never switched
# to is stopped; a slot switched away from without its drain gets one.  The
# configuration's previous file still there means the running process never got
# the new one: put back, so that this run sees the difference again.
centrifugo_slots_repair() {
  local s other u
  [[ -f $CENTRIFUGO_BUILD_TOOL ]] || return 0
  s=$(centrifugo_slot) other=$(centrifugo_slot_other "$s") u=$(centrifugo_slot_unit "$other")
  if [[ -e ${CENTRIFUGO_RUN_DIR}/start-${s} ]] && systemctl is-active --quiet "$CENTRIFUGO_UNIT" 2>/dev/null; then
    # Switched: the new binary and configuration run.
    centrifugo_build_settled
    rm -f "${CENTRIFUGO_CONFIG}.prev"
  elif [[ -f ${CENTRIFUGO_CONFIG}.prev && -f $CENTRIFUGO_CONFIG ]]; then
    mv -f "${CENTRIFUGO_CONFIG}.prev" "$CENTRIFUGO_CONFIG"
  fi
  rm -f "${CENTRIFUGO_RUN_DIR}/start-${s}"
  centrifugo_slot_ours "$other" && systemctl is-active --quiet "$u" 2>/dev/null || {
    rm -f "${CENTRIFUGO_RUN_DIR}/start-${other}" "$CENTRIFUGO_DRAIN_STATE"
    return 0
  }
  if [[ -e ${CENTRIFUGO_RUN_DIR}/start-${other} ]]; then
    cf_note "${u}.service was started by an interrupted update and never used; stopped"
    systemctl stop "$u" 2>/dev/null || true
    rm -f "${CENTRIFUGO_RUN_DIR}/start-${other}"
  elif [[ -n $(centrifugo_drain_slot) ]]; then
    centrifugo_drain_timer
    "$CENTRIFUGO_BUILD_TOOL" drain >/dev/null 2>&1 || true
  else
    centrifugo_drain_start "$other" || true
  fi
}
centrifugo_slot_ours() { # slot
  local f=$CENTRIFUGO_UNIT_FILE
  [[ $1 == b ]] && f=$CENTRIFUGO_UNIT_FILE_B
  [[ -f $f ]] && grep -qxF "$CENTRIFUGO_BUILD_UNIT_MARKER" "$f"
}

# 0 when this host can switch slots now; else 1 with the reason in REPLY.
centrifugo_switch_ready() {
  local other u root conf n=0 now m avail need f
  other=$(centrifugo_slot_other "$(centrifugo_slot)")
  u=$(centrifugo_slot_unit "$other")
  REPLY="${u}.service is missing, masked or not setup.sh's"
  centrifugo_slot_ours "$other" || return 1
  [[ $(systemctl is-enabled "$u" 2>/dev/null || true) != masked ]] || return 1
  if grep -qE '^[[:space:]]*(export[[:space:]]+)?CENTRIFUGO_HTTP_SERVER_' "$CENTRIFUGO_DEFAULTS" 2>/dev/null; then
    REPLY="${CENTRIFUGO_DEFAULTS} sets the listeners itself"; return 1
  fi
  if ! grep -qF "$CENTRIFUGO_SLOT_MARK" "${CENTRIFUGO_NGINX_ETC}/h5bp/location/xf_centrifugo.conf" 2>/dev/null; then
    REPLY="nginx's configuration is older than server-configs-nginx 1.7.44"; return 1
  fi
  for f in "${CENTRIFUGO_NGINX_ETC}"/conf.d/*.conf; do
    [[ -f $f ]] && grep -qE '^[[:space:]]*# BEGIN setup\.sh centrifugo[[:space:]]*$' "$f" && n=$(( n + 1 ))
  done
  if (( n == 0 )); then REPLY="no vhost carries setup.sh's Centrifugo include"; return 1; fi
  if [[ $CENTRIFUGO_XF != auto ]]; then REPLY="xf=off: setup.sh does not write config.php"; return 1; fi
  n=0 now=$(date +%s)
  while IFS= read -r root; do
    n=$(( n + 1 )) conf=${root}/src/config.php
    f=${root}/${CENTRIFUGO_ADDON_SLOTS_FILE}
    if [[ ! -f $f ]] || ! grep -qE 'const[[:space:]]+(int[[:space:]]+)?REALTIME_SLOTS[[:space:]]*=[[:space:]]*([2-9]|[1-9][0-9]+);' "$f" 2>/dev/null; then
      REPLY="USS Accelerator in ${root} is too old to keep the websockets through an update (1.83.0 does)"; return 1
    fi
    if ! app_conf_read "$conf" 2>/dev/null | centrifugo_xf_block_current; then
      REPLY="${conf} does not list both Centrifugo APIs yet"; return 1
    fi
    m=$(stat -c %Y "$conf" 2>/dev/null || echo "$now")
    if (( now - m < CENTRIFUGO_XF_SETTLE_SECS )); then
      REPLY="${conf} was changed less than ${CENTRIFUGO_XF_SETTLE_SECS} s ago and PHP may still use the old one"; return 1
    fi
    # The same for the add-on's files; ctime, as unpacked files keep old mtimes.
    m=$(stat -c %Z "$f" 2>/dev/null || echo "$now")
    if (( now - m < CENTRIFUGO_XF_SETTLE_SECS )); then
      REPLY="USS Accelerator in ${root} was updated less than ${CENTRIFUGO_XF_SETTLE_SECS} s ago and PHP may still use the old one"; return 1
    fi
  done < <(centrifugo_xf_roots)
  if (( n == 0 )); then REPLY="no XenForo board runs the USS Accelerator add-on"; return 1; fi
  centrifugo_ports_free "$other" || return 1
  # Both processes for a while: the idle size plus the sockets that move over.
  avail=$(awk '$1 == "MemAvailable:" { print int($2 / 1024); exit }' /proc/meminfo 2>/dev/null || true)
  n=$(centrifugo_slot_sockets "$(centrifugo_slot)")
  need=$(( 128 + ${n:-0} * 72 / 1024 ))
  if [[ $avail =~ ^[0-9]+$ ]] && (( avail < need )); then
    REPLY="only ${avail} MB of memory are free and a second process needs about ${need} MB"; return 1
  fi
  REPLY=""
  return 0
}
# The part of the config.php line that lists both slots' APIs.
centrifugo_xf_apis() {
  printf "'apis' => [['url' => '%s', 'key' => '%s'], ['url' => '%s', 'key' => '%s']]" \
    "$CENTRIFUGO_API_URL" "$CF_API_KEY" "$CENTRIFUGO_API_URL_B" "$CF_API_KEY"
}
# config.php on stdin: both APIs with today's key, and today's token secret;
# not 'apiUrl', which changes with the slot and may be in an operator's own
# line.  The whole input is read (an early exit would fail the writer under
# pipefail).
centrifugo_xf_block_current() {
  local body
  body=$(cat)
  [[ -n $CF_API_KEY && $body == *"$(centrifugo_xf_apis)"* && $body == *"'secret' => '${CF_HMAC_SECRET}'"* ]]
}

# Decide before anything is fetched or changed: may this run switch slots
# (CENTRIFUGO_SWITCH), and must it keep the running binary (CENTRIFUGO_HOLD)?
centrifugo_slots_plan() {
  local s n why
  CENTRIFUGO_SWITCH=0 CENTRIFUGO_HOLD=0 CENTRIFUGO_DRAIN_SEEN=""
  systemctl is-active --quiet "$CENTRIFUGO_UNIT" 2>/dev/null || return 0
  s=$(centrifugo_drain_slot)
  if [[ -n $s ]]; then
    CENTRIFUGO_HOLD=1 CENTRIFUGO_DRAIN_SEEN=$s
    why="the previous update still empties ${s^^}: $(centrifugo_slot_sockets "$s") websockets are left on the old process, which stops by itself"
  elif centrifugo_switch_ready; then
    CENTRIFUGO_SWITCH=1
    return 0
  else
    why=$REPLY
    # An explicit --centrifugo, or nobody connected: restart as before.
    [[ $CF_CTX == optimize && ${CENTRIFUGO_TAKEOVER:-0} != 1 ]] || return 0
    n=$(centrifugo_slot_sockets "$(centrifugo_slot)")
    [[ $n == 0 ]] && return 0
    CENTRIFUGO_HOLD=1
  fi
  CENTRIFUGO_HOLD_WHY=$why
  return 0
}

# Does a new connection through nginx reach SLOT?  The handshake needs no token
# and stays open for a moment, so the kernel shows where it went.  Up to five
# names: with domain=, the first one may only redirect.
centrifugo_route_reaches() { # slot
  local port pid _ host tried=" "
  port=$(centrifugo_slot_ws "$1")
  for host in "$CENTRIFUGO_PROBE_HOST" "${CENTRIFUGO_ORIGINS[@]:0:5}"; do
    host=${host#https://}
    [[ -n $host && $tried != *" $host "* ]] || continue
    tried+="$host "
    centrifugo_ws_status "$host" "https://${host}" >/dev/null 2>&1 &
    pid=$!
    for _ in $(seq 1 25); do
      if [[ -n $(ss -Htn state established "( sport = :${port} )" 2>/dev/null) ]]; then
        wait "$pid" 2>/dev/null || true
        return 0
      fi
      sleep 0.1
    done
    wait "$pid" 2>/dev/null || true
  done
  return 1
}

# The switch: start the idle slot on the binary and config.json just put in
# place, check it, send new connections there, empty the old one.  Until the
# marker flips nobody notices anything; after a failure the old process is
# still the active one and the caller puts the files back.  1 on failure.
centrifugo_switch() {
  local from to u n t0
  from=$(centrifugo_slot) to=$(centrifugo_slot_other "$from")
  u=$(centrifugo_slot_unit "$to")
  (( ${#CENTRIFUGO_ORIGINS[@]} )) || { cf_warn "no forum address to check the new process with"; return 1; }
  install -d -m 755 "$CENTRIFUGO_RUN_DIR" && : > "${CENTRIFUGO_RUN_DIR}/start-${to}" || return 1
  systemctl reset-failed "$u" >/dev/null 2>&1 || true
  centrifugo_ports_release
  t0=$SECONDS
  if ! systemctl start "$u" 2>/dev/null || ! wait_for_cmd 10 centrifugo_healthy "$to"; then
    cf_warn "the new process (${u}.service) did not answer http://127.0.0.1:$(centrifugo_slot_api "$to")/health (journalctl -u ${u}); the running one stays, no websocket was closed"
    centrifugo_switch_abort "$to"; return 1
  fi
  if ! centrifugo_assert_loopback "$to" || ! centrifugo_api_answers "$to"; then
    cf_warn "the new process (${u}.service) failed its check; the running one stays, no websocket was closed"
    centrifugo_switch_abort "$to"; return 1
  fi
  n=$(( CENTRIFUGO_IDLE_SETTLE_SECS - SECONDS + t0 ))
  (( n <= 0 )) || sleep "$n"
  n=$(centrifugo_slot_sockets "$from")
  if ! centrifugo_slot_mark "$to" || ! centrifugo_route_reaches "$to"; then
    centrifugo_slot_mark "$from" || true
    cf_warn "nginx did not send a new connection to ${u}.service (reload it: systemctl reload nginx); the running process stays"
    centrifugo_switch_abort "$to"; return 1
  fi
  # Done from here on, also for a run that is interrupted now.
  centrifugo_build_settled
  rm -f "${CENTRIFUGO_CONFIG}.prev" "${CENTRIFUGO_RUN_DIR}/start-${to}"
  centrifugo_ports_hold
  sync -f "$CENTRIFUGO_BUILD_ROOT" 2>/dev/null || true
  centrifugo_drain_start "$from" || cf_warn "could not write ${CENTRIFUGO_DRAIN_STATE}; the next setup.sh run stops the previous process"
  cf_note "new connections go to ${u}.service; $(centrifugo_slot_unit "$from").service keeps its ${n:-open} websockets until the browsers have moved (at most $(( CENTRIFUGO_DRAIN_SECS / 3600 )) h)"
  return 0
}
# A few visitors may have reached the new process through the probe window:
# they reconnect to the old one.
centrifugo_switch_abort() { # slot
  systemctl stop "$(centrifugo_slot_unit "$1")" 2>/dev/null || true
  rm -f "${CENTRIFUGO_RUN_DIR}/start-$1"
  centrifugo_ports_hold
}
# The API of SLOT accepts our key.
centrifugo_api_answers() { # slot
  curl -fsS -m 3 -H @- -H 'Content-Type: application/json' -d '{}' "http://127.0.0.1:$(centrifugo_slot_api "$1")/api/info" \
    <<<"X-API-Key: ${CF_API_KEY}" 2>/dev/null | grep '"num_clients"' >/dev/null
}

# LimitNOFILE of the unit for the running process too, so that a raised
# connection_limit can follow by SIGHUP.  Never lowers it.
centrifugo_raise_nofile() {
  local pid have want
  want=$(centrifugo_nofile)
  pid=$(systemctl show -p MainPID --value "$CENTRIFUGO_UNIT" 2>/dev/null || true)
  [[ $pid =~ ^[1-9][0-9]*$ ]] || return 1
  have=$(awk '/^Max open files/ { print $4; exit }' "/proc/${pid}/limits" 2>/dev/null || true)
  [[ $have =~ ^[0-9]+$ ]] || return 1
  (( have >= want )) || prlimit --pid "$pid" --nofile="${want}:${want}" 2>/dev/null
}

# nginx's old workers keep open websockets this long after a reload or an
# upgrade (worker_shutdown_timeout); "30s", the tree's value, without
# Centrifugo.  Each reload leaves the old workers' memory behind meanwhile, so
# a small host gets less.
centrifugo_nginx_shutdown_timeout() {
  local mb
  if [[ $(nginx_centrifugo_sockets) == 0 ]]; then printf 30s; return 0; fi
  mb=$(mem_total_mb 2>/dev/null || echo 4096)
  if [[ $mb =~ ^[0-9]+$ ]] && (( mb >= 7000 )); then printf 4h; else printf 1h; fi
}
