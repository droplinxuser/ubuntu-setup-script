# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Centrifugo v6 for the USS Accelerator XenForo add-on (1.22.48)
# ---------------------------------------------------------------------------
# setup.sh --centrifugo installs the verified upstream binary
# (lib/centrifugo-build.sh), then owns everything around it:
#   /etc/centrifugo/secrets.env   root:root 0600, the source of truth: the
#                                 HMAC token secret and the API key, each
#                                 generated once (openssl rand -hex 48),
#                                 never on the command line, never printed;
#                                 a previous HMAC key during a rotation
#   /etc/centrifugo/config.json   root:centrifugo 0640, fully setup-owned,
#                                 rendered from secrets.env and the options;
#                                 operator overrides go in
#                                 /etc/default/centrifugo (CENTRIFUGO_* env)
#   loopback only                 client WebSocket 127.0.0.1:8000, API and
#                                 /health on the internal port
#                                 127.0.0.1:8001; checked after every start
#                                 (8002 and 8003 for the second slot,
#                                 lib/centrifugo-slots.sh)
#   nginx                         "include h5bp/location/xf_centrifugo.conf"
#                                 between "# BEGIN/END setup.sh centrifugo"
#                                 in the 443 server block of each XenForo
#                                 vhost that runs the add-on
#                                 (server-configs-nginx 1.7.8)
#   XenForo                       $config['ussAccelerator']['realtime'] in
#                                 src/config.php between
#                                 "// BEGIN/END setup.sh centrifugo"
#   /root/centrifugo-credentials.txt  0600: the values and the ACP field map
# A re-run with the same options changes nothing: the same secrets, the
# same bytes in every file, no restart.  A change is applied the cheapest way:
# token secrets, namespaces and connection_limit by SIGHUP (sockets survive);
# a new binary or another setting by starting a second process next to the
# running one (sockets survive, lib/centrifugo-slots.sh); only where that is
# not possible by one restart (the sockets it drops are counted first), and
# --optimize holds a new binary back instead while sockets are open.
#
# Channels and presence live in the process (Centrifugo's memory engine,
# the only engine: the Redis engine on Valkey was measured and removed in
# 1.22.48, tests/stress-site/RESULTS.md).

CENTRIFUGO_ETC=${CENTRIFUGO_ETC:-/etc/centrifugo}
CENTRIFUGO_CONFIG="${CENTRIFUGO_ETC}/config.json"
CENTRIFUGO_SECRETS="${CENTRIFUGO_ETC}/secrets.env"
CENTRIFUGO_DEFAULTS=${CENTRIFUGO_DEFAULTS:-/etc/default/centrifugo}
CENTRIFUGO_CREDENTIALS=${CENTRIFUGO_CREDENTIALS:-/root/centrifugo-credentials.txt}
CENTRIFUGO_NGINX_ETC=${CENTRIFUGO_NGINX_ETC:-/etc/nginx}
CENTRIFUGO_WS_PORT=8000
CENTRIFUGO_API_PORT=8001
# The API and health addresses of both slots: lib/centrifugo-slots.sh.
# The add-on's maximum token lifetime (86400 s) plus 5 minutes: a token
# signed with the old key just before a rotation stays valid to its end.
CENTRIFUGO_PREV_WINDOW=86700
# The largest WebSocket message a browser may send
# (websocket.message_size_limit; Centrifugo's default is 65536).  The
# add-on sends a connect, batches of subscribe / sub_refresh commands
# (about 320 bytes each; USS Accelerator 1.1.2+ splits a batch into
# frames of at most half this limit) and small typing publishes.
CENTRIFUGO_WS_MESSAGE_LIMIT=16384
# Centrifugo's default, kept while any board runs an add-on older than
# 1.1.2 (version_id 1010270), which sends a reconnect's subscribes in one
# frame of up to ~50 KB.
CENTRIFUGO_WS_MESSAGE_LIMIT_LEGACY=65536
CENTRIFUGO_ADDON_SPLIT_VERSION_ID=1010270
CENTRIFUGO_NGINX_BEGIN='# BEGIN setup.sh centrifugo'
CENTRIFUGO_NGINX_END='# END setup.sh centrifugo'
CENTRIFUGO_NGINX_INCLUDE='include h5bp/location/xf_centrifugo.conf;'
CENTRIFUGO_XF_BEGIN='// BEGIN setup.sh centrifugo'
CENTRIFUGO_XF_END='// END setup.sh centrifugo'
CENTRIFUGO_ADDON_JSON='src/addons/USS/Accelerator/addon.json'
# Generated values are 96 hex characters; an adopted install (takeover=1)
# may carry another form.  Either way nothing that needs escaping in JSON
# or in a single-quoted PHP string.
CENTRIFUGO_SECRET_RE='^[A-Za-z0-9+/=._-]{32,512}$'
# A namespace per board prefix: Centrifugo v6's rule, capped at 32 (the
# add-on accepts up to 64; a longer prefix is a typo here).
CENTRIFUGO_PREFIX_RE='^[-a-zA-Z0-9_]{2,32}$'

CF_CTX=install
CF_HMAC_SECRET="" CF_API_KEY="" CF_HMAC_PREVIOUS="" CF_HMAC_PREVIOUS_UNTIL=""
CF_SECRETS_STATE=""          # kept | generated | imported
CENTRIFUGO_ORIGINS=()        # https://name, sorted
CENTRIFUGO_PROBE_HOST=""     # a name of the block that serves the forum (handshake probe)
CENTRIFUGO_APPLIED=none      # none | hup | switch | restart | start
CENTRIFUGO_WIRED=0           # server blocks carrying the managed include
CENTRIFUGO_XF_BLOCKS=0       # config.php files carrying the managed block

cf_note() { info "Centrifugo: $*"; [[ $CF_CTX != optimize ]] || opt_report "- Centrifugo: $*"; return 0; }
cf_warn() { warn "Centrifugo: $*"; [[ $CF_CTX != optimize ]] || opt_report "- **WARNING** Centrifugo: $*"; return 0; }

# ------------------------------------------------------------------ options
# A comma list, one item per line.  Callers loop over $(centrifugo_list
# ...) only after centrifugo_values_check has limited the whole string to
# characters without whitespace or glob meaning.
centrifugo_list() { local -a a=(); IFS=, read -ra a <<<"$1"; (( ${#a[@]} )) && printf '%s\n' "${a[@]}"; return 0; }
# OPT[centrifugo.KEY] (this run) > the value setup.sh read from SETUP_* or
# /etc/default/setup-tuning > the default.
centrifugo_opt() { # key current default
  local v=${OPT[centrifugo.$1]:-}
  [[ -n $v ]] || v=${2:-}
  [[ -n $v ]] || v=$3
  printf '%s' "$v"
}
centrifugo_opts_resolve() {
  CENTRIFUGO_DOMAINS=$(centrifugo_opt domain "${CENTRIFUGO_DOMAINS:-}" auto)
  # A pasted FQDN's final dot goes (also from a recorded list): no browser
  # sends it in an Origin and no server_name carries it.
  CENTRIFUGO_DOMAINS=${CENTRIFUGO_DOMAINS,,},
  CENTRIFUGO_DOMAINS=${CENTRIFUGO_DOMAINS//.,/,}
  CENTRIFUGO_DOMAINS=${CENTRIFUGO_DOMAINS%,}
  CENTRIFUGO_PREFIXES=$(centrifugo_opt prefix "${CENTRIFUGO_PREFIXES:-}" xf)
  CENTRIFUGO_CONNS=$(centrifugo_opt conns "${CENTRIFUGO_CONNS:-}" auto)
  CENTRIFUGO_CONNS=${CENTRIFUGO_CONNS,,}
  CENTRIFUGO_WANT_VERSION=$(centrifugo_opt version "${CENTRIFUGO_VERSION:-}" pin)
  CENTRIFUGO_WANT_VERSION=${CENTRIFUGO_WANT_VERSION,,}
  CENTRIFUGO_XF=$(centrifugo_opt xf "${CENTRIFUGO_XF:-}" auto)
  CENTRIFUGO_XF=${CENTRIFUGO_XF,,}
  CENTRIFUGO_NGINX=$(centrifugo_opt nginx "${CENTRIFUGO_NGINX:-}" auto)
  CENTRIFUGO_NGINX=${CENTRIFUGO_NGINX,,}
  # One-shot actions of the --centrifugo step only: the closing --optimize
  # of the same run (OPT still set) must not rotate a second time.
  CENTRIFUGO_ROTATE="" CENTRIFUGO_TAKEOVER=0
  if [[ $CF_CTX == install ]]; then
    CENTRIFUGO_ROTATE=${OPT[centrifugo.rotate]:-}
    CENTRIFUGO_ROTATE=${CENTRIFUGO_ROTATE,,}
    CENTRIFUGO_TAKEOVER=${OPT[centrifugo.takeover]:-0}
  fi
}

# Expected peak member sockets: conns=N, else by RAM class (one socket per
# member browser, members only).  It sizes nofile and the memory booking,
# never a cap on members.
centrifugo_conns() {
  local mb
  if [[ ${CENTRIFUGO_CONNS:-auto} =~ ^[0-9]+$ ]]; then printf '%s' "$CENTRIFUGO_CONNS"; return 0; fi
  mb=$(mem_total_mb 2>/dev/null || echo 4096)
  # 10000 at most (operator, 1.22.48): the largest boards peak near 10k
  # members online (3-4k typical); a bigger planned figure only books
  # memory, file descriptors and nginx connections nobody uses.  conns=N
  # plans more.
  # Below that, one socket per MB of RAM, 2000 at least (1.22.50): the old
  # step from 2000 to 10000 at the small-host gate booked ~800 MB of
  # Centrifugo on a 4 GB host.
  [[ $mb =~ ^[0-9]+$ ]] || mb=4096
  # Whole 256 MB steps (1.22.52): a few MB of MemTotal drift otherwise
  # resized nginx's connection table (a reload) and the memory booking.
  mb=$(( mb / 256 * 256 ))
  (( mb < 2000 )) && mb=2000
  (( mb > 10000 )) && mb=10000
  printf '%s' "$mb"
}
# One fd per socket plus a quarter of headroom and 4096 for everything else.
centrifugo_nofile_need() { local c=${1:-$(centrifugo_conns)}; printf '%s' $(( (c * 5 + 3) / 4 + 4096 )); }
# The unit's LimitNOFILE: the planner's value when it knows Centrifugo
# (lib/optimize.sh nofile_unit), else the same rule here (floor 65536).
centrifugo_nofile() {
  local v
  v=$(nofile_unit centrifugo 2>/dev/null || true)
  if [[ ! $v =~ ^[0-9]+$ ]]; then
    v=$(nofile_unit_value 65536 "$(centrifugo_nofile_need)" "$(nofile_nr_open 2>/dev/null || true)")
  fi
  printf '%s' "$v"
}
# client.connection_limit: an EMFILE guard only (4096 fds stay for the API,
# Valkey and the runtime), never tied to the conns estimate.
centrifugo_connection_limit() { local n; n=$(centrifugo_nofile); printf '%s' $(( n - 4096 )); }
# Memory the shared plan books: 96 MB plus 72 KB per expected socket,
# 128..2048 MB.  Measured on the Xeon E-2236 test host (1.22.48): Centrifugo
# idles at 84 MB and grows about 43 KB per member socket, nginx about 29 KB
# per tunnelled socket with the 8k lean buffers; the booking covers both.
centrifugo_mem_mb() {
  local c mb
  c=$(centrifugo_conns)
  mb=$(( 96 + (c * 72 + 1023) / 1024 ))
  (( mb < 128 )) && mb=128
  (( mb > 2048 )) && mb=2048
  printf '%s' "$mb"
}

# ------------------------------------------------------------- validation
# The value checks of the resolved CENTRIFUGO_* (this run, SETUP_* or
# /etc/default/setup-tuning): 1 with the refusal in REPLY.  --centrifugo
# dies on it; --optimize warns and leaves Centrifugo as it is (1.22.48: a
# wildcard or a quote there reached config.json unchecked).  Reads only.
centrifugo_values_check() {
  local d p seen=" " conf_major
  REPLY=""
  if [[ $CENTRIFUGO_DOMAINS != auto ]]; then
    [[ $CENTRIFUGO_DOMAINS != *'*'* ]] || { REPLY="--centrifugo domain=${CENTRIFUGO_DOMAINS}: wildcard origins are refused (list each name)"; return 1; }
    [[ $CENTRIFUGO_DOMAINS =~ ^[a-z0-9.,-]+$ ]] || { REPLY="--centrifugo domain=${CENTRIFUGO_DOMAINS} is invalid (comma-separated domain names)"; return 1; }
    for d in $(centrifugo_list "$CENTRIFUGO_DOMAINS"); do
      # validate_domain accepts one final dot; here it was a second one.
      if [[ $d == *. ]] || ! validate_domain "$d"; then REPLY="--centrifugo domain=${d} is not a valid domain name"; return 1; fi
    done
    [[ -n ${CENTRIFUGO_DOMAINS//,/} ]] || { REPLY="--centrifugo domain= is empty (use auto or a list)"; return 1; }
  fi
  [[ $CENTRIFUGO_PREFIXES =~ ^[-a-zA-Z0-9_,]+$ ]] || { REPLY="--centrifugo prefix=${CENTRIFUGO_PREFIXES} is invalid (comma-separated namespace names)"; return 1; }
  for p in $(centrifugo_list "$CENTRIFUGO_PREFIXES"); do
    [[ $p =~ $CENTRIFUGO_PREFIX_RE ]] || { REPLY="--centrifugo prefix=${p} is invalid (2-32 of a-z A-Z 0-9 _ -, the add-on's ussAccRealtimeChannelPrefix)"; return 1; }
    [[ $seen != *" $p "* ]] || { REPLY="--centrifugo prefix=${p} is listed twice"; return 1; }
    seen+="$p "
  done
  # Each prefix also owns <prefix>_typing; no prefix may be another's twin.
  for p in $(centrifugo_list "$CENTRIFUGO_PREFIXES"); do
    [[ $seen != *" ${p}_typing "* ]] || { REPLY="--centrifugo prefix=${p}_typing collides with the typing namespace of prefix=${p} (each board uses <prefix> and <prefix>_typing)"; return 1; }
  done
  [[ -n ${CENTRIFUGO_PREFIXES//,/} ]] || { REPLY="--centrifugo prefix= is empty"; return 1; }
  if [[ $CENTRIFUGO_CONNS != auto ]]; then
    [[ $CENTRIFUGO_CONNS =~ ^[1-9][0-9]*$ ]] && (( CENTRIFUGO_CONNS >= 100 && CENTRIFUGO_CONNS <= 500000 )) \
      || { REPLY="--centrifugo conns=${CENTRIFUGO_CONNS} is invalid (auto or 100-500000)"; return 1; }
  fi
  conf_major=$(awk -F= '$1 == "CENTRIFUGO_MAJOR" { v = $2 } END { print v }' "${SCRIPT_DIR}/centrifugo-build.conf" 2>/dev/null || true)
  conf_major=${conf_major:-6}
  case $CENTRIFUGO_WANT_VERSION in
    pin|latest) ;;
    *) [[ $CENTRIFUGO_WANT_VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
         || { REPLY="--centrifugo version=${CENTRIFUGO_WANT_VERSION} is invalid (pin, latest or ${conf_major}.X.Y)"; return 1; }
       [[ ${CENTRIFUGO_WANT_VERSION%%.*} == "$conf_major" ]] \
         || { REPLY="--centrifugo version=${CENTRIFUGO_WANT_VERSION}: only Centrifugo v${conf_major} is supported (the add-on's protocol and setup.sh's configuration)"; return 1; } ;;
  esac
  [[ $CENTRIFUGO_XF == auto || $CENTRIFUGO_XF == off ]] || { REPLY="--centrifugo xf=${CENTRIFUGO_XF} is invalid (auto or off)"; return 1; }
  [[ $CENTRIFUGO_NGINX == auto || $CENTRIFUGO_NGINX == off ]] || { REPLY="--centrifugo nginx=${CENTRIFUGO_NGINX} is invalid (auto or off)"; return 1; }
  case $CENTRIFUGO_ROTATE in ""|secret|apikey) ;; *) REPLY="--centrifugo rotate=${CENTRIFUGO_ROTATE} is invalid (secret or apikey)"; return 1 ;; esac
  [[ $CENTRIFUGO_TAKEOVER == 0 || $CENTRIFUGO_TAKEOVER == 1 ]] || { REPLY="--centrifugo takeover=${CENTRIFUGO_TAKEOVER} is invalid (1 adopts an existing Centrifugo)"; return 1; }
  return 0
}
# The refusals --dry-run shows too.  Reads only.
centrifugo_validate_opts() {
  centrifugo_opts_resolve
  centrifugo_values_check || die "$REPLY"
  if [[ $CENTRIFUGO_NGINX == auto ]] && (( ! ${ENABLED[nginx]:-0} )) && [[ ! -x ${NGINX_BIN:-/usr/local/lib/setup-nginx/sbin/nginx} ]]; then
    die "--centrifugo needs setup.sh's nginx (install it with --nginx), or nginx=off to print the include instead"
  fi
  if command -v dpkg >/dev/null 2>&1; then
    case $(dpkg --print-architecture 2>/dev/null) in
      amd64|arm64|"") ;;
      *) die "--centrifugo: upstream ships Linux release binaries for amd64 and arm64 only (found $(dpkg --print-architecture))" ;;
    esac
  fi
  if [[ $CENTRIFUGO_TAKEOVER != 1 ]] && centrifugo_foreign_reason; then
    die "existing Centrifugo not managed by setup.sh (${REPLY}); takeover=1 adopts it (keeps its secrets)"
  fi
  centrifugo_ports_free || die "$REPLY"
  return 0
}

# 0 (reason in REPLY) when a Centrifugo setup.sh did not install is here:
# a centrifugo.service without our marker, or a config.json without the
# secrets.env setup.sh writes first.
centrifugo_foreign_reason() {
  local f
  REPLY=""
  if [[ -f $CENTRIFUGO_UNIT_FILE ]] && ! centrifugo_unit_is_ours; then
    REPLY="${CENTRIFUGO_UNIT_FILE} has no setup.sh marker"; return 0
  fi
  if ! centrifugo_unit_is_ours; then
    for f in /lib/systemd/system/centrifugo.service /usr/lib/systemd/system/centrifugo.service; do
      [[ -f $f ]] && { REPLY="${f} (a package or hand-made unit)"; return 0; }
    done
  fi
  if [[ -f $CENTRIFUGO_CONFIG && ! -f $CENTRIFUGO_SECRETS ]]; then
    REPLY="${CENTRIFUGO_CONFIG} was not written by setup.sh"; return 0
  fi
  return 1
}

# 0 when a slot's two ports (the active one's by default: 127.0.0.1:8000 and
# :8001) are free or held by its running unit; else 1 with the message in
# REPLY.
centrifugo_ports_free() { # [slot]
  local pid="" line port owner slot=${1:-$(centrifugo_slot)} ws api u
  ws=$(centrifugo_slot_ws "$slot") api=$(centrifugo_slot_api "$slot") u=$(centrifugo_slot_unit "$slot")
  REPLY=""
  centrifugo_slot_ours "$slot" && systemctl is-active --quiet "$u" 2>/dev/null \
    && pid=$(systemctl show -p MainPID --value "$u" 2>/dev/null || true)
  while IFS= read -r line; do
    port=$(awk '{ n = split($4, a, ":"); print a[n] }' <<<"$line")
    [[ $port == "$ws" || $port == "$api" ]] || continue
    owner=$(sed -nE 's/.*pid=([0-9]+).*/\1/p' <<<"$line")
    [[ -n $pid && ( -z $owner || $owner == "$pid" ) ]] && continue
    # takeover=1: the Centrifugo being adopted holds them until our restart.
    [[ ${CENTRIFUGO_TAKEOVER:-0} == 1 && ( -z $owner || $line == *'"centrifugo"'* ) ]] && continue
    REPLY="port ${port} is already in use (${owner:+pid ${owner}, }$(sed -nE 's/.*users:\(\("([^"]+)".*/\1/p' <<<"$line")); Centrifugo needs 127.0.0.1:${ws} and :${api}"
    return 1
  done < <(ss -Hltnp 2>/dev/null || true)
  return 0
}

# --------------------------------------------------------------- secrets
# The line parser: the file is never sourced.  Every line must be one of
# the four keys with a well-formed value; anything else refuses the run.
centrifugo_secrets_read() {
  local line k v
  CF_HMAC_SECRET="" CF_API_KEY="" CF_HMAC_PREVIOUS="" CF_HMAC_PREVIOUS_UNTIL=""
  [[ -f $CENTRIFUGO_SECRETS ]] || return 1
  while IFS= read -r line || [[ -n $line ]]; do
    [[ -z $line || $line == \#* ]] && continue
    k=${line%%=*} v=${line#*=}
    case $k in
      HMAC_SECRET|API_KEY|HMAC_PREVIOUS)
        [[ $v =~ $CENTRIFUGO_SECRET_RE ]] || { REPLY="${CENTRIFUGO_SECRETS}: malformed ${k} value"; return 2; } ;;
      HMAC_PREVIOUS_UNTIL)
        [[ $v =~ ^[0-9]{9,12}$ ]] || { REPLY="${CENTRIFUGO_SECRETS}: malformed ${k} value"; return 2; } ;;
      *) REPLY="${CENTRIFUGO_SECRETS}: unknown line (${k:0:32})"; return 2 ;;
    esac
    case $k in
      HMAC_SECRET) CF_HMAC_SECRET=$v ;;
      API_KEY) CF_API_KEY=$v ;;
      HMAC_PREVIOUS) CF_HMAC_PREVIOUS=$v ;;
      HMAC_PREVIOUS_UNTIL) CF_HMAC_PREVIOUS_UNTIL=$v ;;
    esac
  done < "$CENTRIFUGO_SECRETS"
  [[ -n $CF_HMAC_SECRET && -n $CF_API_KEY ]] || { REPLY="${CENTRIFUGO_SECRETS}: HMAC_SECRET or API_KEY is missing"; return 2; }
  return 0
}

# Write the CF_* values (builtins only: no value reaches an argv); 0600
# root:root through .new and rename.  Only when the content changed.
centrifugo_secrets_write() {
  local body cur=""
  body="HMAC_SECRET=${CF_HMAC_SECRET}"$'\n'"API_KEY=${CF_API_KEY}"$'\n'
  if [[ -n $CF_HMAC_PREVIOUS ]]; then
    body+="HMAC_PREVIOUS=${CF_HMAC_PREVIOUS}"$'\n'"HMAC_PREVIOUS_UNTIL=${CF_HMAC_PREVIOUS_UNTIL}"$'\n'
  fi
  [[ -f $CENTRIFUGO_SECRETS ]] && cur=$(<"$CENTRIFUGO_SECRETS")$'\n'
  [[ $cur == "$body" ]] && return 0
  ( umask 077
    # Chained: errexit is off under a caller's `||`, and a full disk put a cut
    # file over the secrets (1.22.100).
    { printf '%s' "$body" > "${CENTRIFUGO_SECRETS}.new" \
        && chown root:root "${CENTRIFUGO_SECRETS}.new" && chmod 600 "${CENTRIFUGO_SECRETS}.new" \
        && mv -f "${CENTRIFUGO_SECRETS}.new" "$CENTRIFUGO_SECRETS"; } \
      || { rm -f "${CENTRIFUGO_SECRETS}.new"; exit 1; } )
}

centrifugo_secret_new() { openssl rand -hex 48; }

# The token secret and API key of a Centrifugo setup.sh adopts
# (takeover=1): v6 nested keys or v5 flat ones, parsed with perl's core
# JSON::PP (no PHP needed); printed on two lines for the caller's read.
centrifugo_import_secrets() { # config.json
  perl -MJSON::PP -e 'local $/; open my $f, "<", $ARGV[0] or exit 1; my $d = eval { JSON::PP->new->decode(<$f>) } or exit 1;
    my $s = eval { $d->{client}{token}{hmac_secret_key} } // $d->{token_hmac_secret_key} // "";
    my $k = eval { $d->{http_api}{key} } // $d->{api_key} // "";
    print "$s\n$k\n";' "$1" 2>/dev/null
}

# secrets.env once: kept when present (an expired previous key dropped),
# imported from an adopted config.json, else generated.  Then rotation.
centrifugo_secrets_ensure() {
  local rc=0 s k now live
  CF_SECRETS_STATE=kept
  centrifugo_secrets_read || rc=$?
  if (( rc == 2 )); then cf_warn "$REPLY; fix or remove that line (the file is never sourced)"; return 1; fi
  if (( rc == 1 )); then
    if [[ $CENTRIFUGO_TAKEOVER == 1 && -f $CENTRIFUGO_CONFIG ]]; then
      s="" k=""
      { IFS= read -r s || true; IFS= read -r k || true; } < <(centrifugo_import_secrets "$CENTRIFUGO_CONFIG" || true)
      [[ ${s:-} =~ $CENTRIFUGO_SECRET_RE && ${k:-} =~ $CENTRIFUGO_SECRET_RE ]] \
        || { cf_warn "takeover=1: could not import a usable token secret and API key from ${CENTRIFUGO_CONFIG}"; return 1; }
      CF_HMAC_SECRET=$s CF_API_KEY=$k
      CF_SECRETS_STATE=imported
    else
      CF_HMAC_SECRET=$(centrifugo_secret_new) && CF_API_KEY=$(centrifugo_secret_new) \
        || { cf_warn "openssl rand failed"; return 1; }
      CF_SECRETS_STATE=generated
    fi
  fi
  now=$(date +%s)
  if [[ -n $CF_HMAC_PREVIOUS ]] && (( CF_HMAC_PREVIOUS_UNTIL < now )); then
    CF_HMAC_PREVIOUS="" CF_HMAC_PREVIOUS_UNTIL=""
    cf_note "the previous token secret expired and was dropped"
  fi
  if [[ $CF_SECRETS_STATE == kept ]]; then
    # A rotation an earlier run wrote but never deployed (its build or
    # apply failed): the live config.json still signs with another secret.
    # Rotating again would drop that live one; the pending secret is
    # deployed instead, the live one kept as previous from now.
    live=""
    [[ $CENTRIFUGO_ROTATE == secret && -f $CENTRIFUGO_CONFIG ]] \
      && { IFS= read -r live || true; } < <(centrifugo_import_secrets "$CENTRIFUGO_CONFIG" || true)
    if [[ $live =~ $CENTRIFUGO_SECRET_RE && $live != "$CF_HMAC_SECRET" ]]; then
      CF_HMAC_PREVIOUS=$live CF_HMAC_PREVIOUS_UNTIL=$(( now + CENTRIFUGO_PREV_WINDOW ))
      cf_note "rotate=secret: an earlier run's rotation was never deployed; deploying it (not rotated again), the live secret valid $(( CENTRIFUGO_PREV_WINDOW / 3600 )) h more"
    else
      case $CENTRIFUGO_ROTATE in
        secret)
          CF_HMAC_PREVIOUS=$CF_HMAC_SECRET CF_HMAC_PREVIOUS_UNTIL=$(( now + CENTRIFUGO_PREV_WINDOW ))
          CF_HMAC_SECRET=$(centrifugo_secret_new) || return 1
          cf_note "token secret rotated; the previous one stays valid for $(( CENTRIFUGO_PREV_WINDOW / 3600 )) h (open sockets survive: SIGHUP)" ;;
        apikey)
          CF_API_KEY=$(centrifugo_secret_new) || return 1
          cf_note "API key rotated (needs a restart: publishes fail until PHP reads the new config.php, up to 60 s of OPcache revalidation)" ;;
      esac
    fi
  fi
  centrifugo_secrets_write
}

# ---------------------------------------------------------------- origins
# XenForo roots (the directory holding src/) that run the add-on.
centrifugo_xf_roots() { # [all]
  local conf root
  while IFS= read -r conf; do
    root=${conf%/src/config.php}
    [[ ${1:-} == all || -f ${root}/${CENTRIFUGO_ADDON_JSON} ]] && printf '%s\n' "$root"
  done < <(app_find_xenforo_configs)
  return 0
}

# websocket.message_size_limit: 16384 when every board with the add-on
# runs 1.1.2 or later (or none is found), else Centrifugo's 65536.
centrifugo_ws_message_limit() {
  local root v
  while IFS= read -r root; do
    v=$(grep -o '"version_id"[[:space:]]*:[[:space:]]*[0-9]*' "${root}/${CENTRIFUGO_ADDON_JSON}" 2>/dev/null | grep -o '[0-9]*$' || true)
    if [[ ! $v =~ ^[0-9]+$ ]] || (( v < CENTRIFUGO_ADDON_SPLIT_VERSION_ID )); then
      printf '%s' "$CENTRIFUGO_WS_MESSAGE_LIMIT_LEGACY"
      return 0
    fi
  done < <(centrifugo_xf_roots)
  printf '%s' "$CENTRIFUGO_WS_MESSAGE_LIMIT"
}

# Top-level server blocks of a vhost file, one line each:
# "endline<TAB>443<TAB>main<TAB>ws<TAB>names".  443: a listen on 443; main:
# a root or the XenForo PHP include (the block that serves, not a
# redirect); ws: an operator's own /connection/websocket or our include
# outside the markers.  Comments are ignored; braces counted per line.
centrifugo_vhost_blocks() { # file
  awk '
    { line = $0; sub(/#.*/, "", line) }
    !inb && depth == 0 && line ~ /^[[:space:]]*server[[:space:]]*\{/ { inb = 1; tls = 0; main = 0; ws = 0; names = "" }
    inb && depth == 1 {
      if (line ~ /^[[:space:]]*listen[[:space:]]/ && line ~ /(^|[^0-9])443([^0-9]|$)/) tls = 1
      if (line ~ /^[[:space:]]*root[[:space:]]/ || line ~ /^[[:space:]]*include[[:space:]]+h5bp\/(xf2|php_xf)\.conf;/) main = 1
      if (line ~ /^[[:space:]]*server_name[[:space:]]/) {
        t = line; sub(/^[[:space:]]*server_name[[:space:]]+/, "", t); sub(/;.*/, "", t)
        names = names " " tolower(t)
      }
    }
    inb && (line ~ /\/connection\/websocket/ || line ~ /h5bp\/location\/xf_centrifugo\.conf/) { ws = 1 }
    {
      o = gsub(/\{/, "{", line); c = gsub(/\}/, "}", line); depth += o - c
      if (inb && depth == 0 && (o || c)) { gsub(/[[:space:]]+/, " ", names); sub(/^ /, "", names)
        printf "%d\t%d\t%d\t%d\t%s\n", NR, tls, main, ws, names; inb = 0 }
    }' "$1" 2>/dev/null
}

# The vhost files of /etc/nginx/conf.d whose root is ROOT.
centrifugo_vhosts_for_root() { # root
  local f r
  for f in "${CENTRIFUGO_NGINX_ETC}"/conf.d/*.conf; do
    [[ -f $f ]] || continue
    r=$(nginx_vhost_root "$f" 2>/dev/null || true)
    [[ -n $r && ${r%/} == "${1%/}" ]] && printf '%s\n' "$f"
  done
  return 0
}

# A browser origin name: no catch-all, regex or wildcard server_name.
centrifugo_origin_name_ok() { [[ $1 != _ && $1 != '~'* && $1 != *'*'* && $1 != *'$'* ]] && validate_domain "$1"; }

# CENTRIFUGO_ORIGINS: https://<name> for domain=LIST, or (auto) every
# server_name of the 443 blocks (redirect aliases such as www included) of
# each XenForo vhost that runs the add-on.
centrifugo_origins_detect() {
  local root f n _e _t _m _w names
  local -a list=()
  CENTRIFUGO_PROBE_HOST=""
  if [[ $CENTRIFUGO_DOMAINS != auto ]]; then
    for n in $(centrifugo_list "$CENTRIFUGO_DOMAINS"); do list+=("$n"); done
    CENTRIFUGO_PROBE_HOST=${list[0]:-}
  else
    while IFS= read -r root; do
      while IFS= read -r f; do
        while IFS=$'\t' read -r _e _t _m _w names; do
          [[ $_t == 1 ]] || continue
          for n in $names; do
            centrifugo_origin_name_ok "$n" || continue
            list+=("$n")
            # The handshake probe needs the block that serves the forum, not a
            # redirect alias such as www (1.22.48 live test: it probed www and
            # got the 301).
            [[ $_m == 1 && -z $CENTRIFUGO_PROBE_HOST ]] && CENTRIFUGO_PROBE_HOST=$n
          done
        done < <(centrifugo_vhost_blocks "$f")
      done < <(centrifugo_vhosts_for_root "$root")
    done < <(centrifugo_xf_roots)
  fi
  CENTRIFUGO_ORIGINS=()
  (( ${#list[@]} )) || return 0
  mapfile -t CENTRIFUGO_ORIGINS < <(printf 'https://%s\n' "${list[@]}" | sort -u)
}

# ----------------------------------------------------------------- config
# The whole config.json on stdout, from the CF_* values and the options.
# Builtins only (no value on an argv).  One key per line where a reload
# class matters: the token secrets and each namespace object are the
# SIGHUP-reloadable lines (centrifugo_config_skeleton).
centrifugo_render_config() {
  local p first=1 o origins="" ns
  for o in "${CENTRIFUGO_ORIGINS[@]}"; do origins+="${origins:+, }\"${o}\""; done
  printf '{\n'
  printf '  "log": { "level": "info" },\n'
  printf '  "http_server": {\n    "address": "127.0.0.1",\n    "port": %s,\n' "$CENTRIFUGO_WS_PORT"
  printf '    "internal_address": "127.0.0.1",\n    "internal_port": "%s"\n  },\n' "$CENTRIFUGO_API_PORT"
  printf '  "client": {\n    "token": {\n'
  if [[ -n $CF_HMAC_PREVIOUS ]]; then
    printf '      "hmac_previous_secret_key": "%s",\n' "$CF_HMAC_PREVIOUS"
    printf '      "hmac_previous_secret_key_valid_until": %s,\n' "$CF_HMAC_PREVIOUS_UNTIL"
  fi
  printf '      "hmac_secret_key": "%s"\n    },\n' "$CF_HMAC_SECRET"
  printf '    "allowed_origins": [%s],\n' "$origins"
  printf '    "ping_interval": "25s",\n    "pong_timeout": "8s",\n    "insecure": false,\n'
  printf '    "connection_limit": %s\n  },\n' "$(centrifugo_connection_limit)"
  printf '  "channel": {\n    "namespaces": [\n'
  for p in $(centrifugo_list "$CENTRIFUGO_PREFIXES"); do
    # <p>: only the board (server API) publishes; presence for subscribers;
    # since 1.22.73 a 32-message, 120 s history with force_recovery (the
    # add-on's recommendation, uss-acc:centrifugo-config: a reconnecting
    # browser catches up from Centrifugo instead of through PHP).  Memory
    # engine; at most 32 small publications per active channel.
    ns="{ \"name\": \"${p}\", \"presence\": true, \"allow_presence_for_subscriber\": true, \"allow_publish_for_subscriber\": false, \"publication_data_format\": \"json_object\", \"join_leave\": false, \"force_push_join_leave\": false, \"force_recovery\": true, \"history_size\": 32, \"history_ttl\": \"120s\" }"
    if (( first )); then printf '      %s' "$ns"; first=0; else printf ',\n      %s' "$ns"; fi
    # <p>_typing: the only namespace browsers publish to (typing signals)
    ns="{ \"name\": \"${p}_typing\", \"presence\": false, \"allow_presence_for_subscriber\": false, \"allow_publish_for_subscriber\": true, \"publication_data_format\": \"json_object\", \"join_leave\": false, \"force_push_join_leave\": false }"
    printf ',\n      %s' "$ns"
  done
  printf '\n    ]\n  },\n'
  printf '  "websocket": { "message_size_limit": %s },\n' "$(centrifugo_ws_message_limit)"
  # HTTP streaming (1.22.88): the add-on (1.23.11+) asks once per page for the
  # online numbers over one POST, before its WebSocket is up.  Same token and
  # Origin checks; nginx passes the exact path (server-configs-nginx 1.7.36).
  printf '  "http_stream": { "enabled": true, "max_request_body_size": 16384 },\n'
  printf '  "http_api": {\n    "key": "%s",\n    "insecure": false\n  },\n' "$CF_API_KEY"
  printf '  "admin": { "enabled": false },\n  "prometheus": { "enabled": false },\n'
  printf '  "health": { "enabled": true },\n  "swagger": { "enabled": false },\n'
  printf '  "debug": { "enabled": false },\n  "usage_stats": { "disabled": true }\n}\n'
}

# The lines a SIGHUP cannot reload (everything but the token secrets, the
# namespace objects and, 1.22.104, connection_limit).  Equal skeletons: HUP is
# enough.
centrifugo_config_skeleton() { # file
  grep -vE '^[[:space:]]*("hmac_(previous_)?secret_key|"hmac_previous_secret_key_valid_until|"connection_limit|\{ "name": )' "$1" 2>/dev/null || true
}

# Sockets this node serves, from the API's info method on the internal port
# (the key goes to curl on stdin, never on its argv).  Empty when unknown.
centrifugo_connections() {
  [[ -n $CF_API_KEY ]] || return 0
  curl -sS -m 3 -H @- -H 'Content-Type: application/json' -d '{}' "http://127.0.0.1:${CENTRIFUGO_ACTIVE_API}/api/info" \
    <<<"X-API-Key: ${CF_API_KEY}" 2>/dev/null \
    | grep -oE '"num_clients":[0-9]+' | awk -F: '{ s += $2 } END { if (NR) print s }' || true
}

centrifugo_healthy() { # [slot], the active one by default
  local url=$CENTRIFUGO_HEALTH_URL
  [[ -z ${1:-} ]] || url="http://127.0.0.1:$(centrifugo_slot_api "$1")/health"
  curl -fsS -m 2 -o /dev/null "$url" 2>/dev/null
}

# Render, check (the active binary, --strict: an unknown key is an error)
# and swap config.json; then the cheapest action: nothing, SIGHUP, a switch to
# the other slot or else one restart (also for a new binary the build step
# left pending), or the first start.  A configuration that does not come up
# goes back to the previous file; a new binary that does not goes back to the
# previous one.
centrifugo_apply_config() {
  local new="${CENTRIFUGO_CONFIG%.json}.new.json" bak="${CENTRIFUGO_CONFIG}.prev" class=none n active=0 out old
  CENTRIFUGO_APPLIED=none
  ( umask 077; centrifugo_render_config > "$new" ) || { rm -f "$new"; return 1; }
  chown root:centrifugo "$new"; chmod 640 "$new"
  if ! out=$("$CENTRIFUGO_BIN" checkconfig --strict -c "$new" 2>&1); then
    # Its message names the key; any long hex run (a secret) is masked.
    out=$(printf '%s\n' "$out" | sed -E 's/[0-9a-fA-F]{16,}/<redacted>/g' | tail -n 3 | tr '\n' ' ')
    cf_warn "the rendered configuration fails checkconfig --strict (${out% }); ${CENTRIFUGO_CONFIG} left as it is"
    rm -f "$new"
    return 1
  fi
  if [[ -f $CENTRIFUGO_CONFIG ]] && cmp -s "$new" "$CENTRIFUGO_CONFIG"; then
    rm -f "$new"
  else
    if [[ -f $CENTRIFUGO_CONFIG ]]; then
      cp -p "$CENTRIFUGO_CONFIG" "$bak"
      if [[ $(centrifugo_config_skeleton "$new") == "$(centrifugo_config_skeleton "$CENTRIFUGO_CONFIG")" ]]; then class=hup; else class=restart; fi
    else
      class=restart
    fi
    mv -f "$new" "$CENTRIFUGO_CONFIG"
  fi
  systemctl is-active --quiet "$CENTRIFUGO_UNIT" 2>/dev/null && active=1
  (( ${CENTRIFUGO_BUILD_PENDING:-0} )) && class=restart
  # A held run leaves an installed binary waiting; a start or restart for
  # another reason runs it, so its rollback has to work then too.
  [[ -f $CENTRIFUGO_BUILD_MARKER && ( $class == restart || $active == 0 ) ]] && CENTRIFUGO_BUILD_PENDING=1
  old=$(centrifugo_drain_slot)
  if (( ! active )); then
    systemctl reset-failed "$CENTRIFUGO_UNIT" >/dev/null 2>&1 || true
    systemctl start "$CENTRIFUGO_UNIT" 2>/dev/null || true
    # Enabled here, with a checked config in place (never by the build step
    # before one exists); a masked unit stays masked.  Both slots: their start
    # conditions pick the one that runs.
    for n in centrifugo centrifugo-b; do
      [[ $n == centrifugo-b ]] && ! centrifugo_slot_ours b && continue
      [[ $(systemctl is-enabled "$n" 2>/dev/null || true) == masked ]] \
        || systemctl enable "${n}.service" >/dev/null 2>&1 || true
    done
    CENTRIFUGO_APPLIED=start
  elif [[ $class == restart && -n ${old:-${CENTRIFUGO_DRAIN_SEEN:-}} ]]; then
    # The idle slot is still in use, or was when this run decided not to
    # switch: the change waits for the next run.
    old=${old:-$CENTRIFUGO_DRAIN_SEEN}
    if [[ -f $bak ]]; then
      mv -f "$bak" "$CENTRIFUGO_CONFIG"
      cf_warn "the changed configuration is not applied yet: the previous update still empties $(centrifugo_slot_unit "$old").service ($(centrifugo_slot_sockets "$old") websockets); run this again once it has stopped"
      # config.php must not get a token secret that no process knows.
      if [[ $(cat "$CENTRIFUGO_CONFIG") != *"\"${CF_HMAC_SECRET}\""* ]]; then
        cf_warn "the token secret in ${CENTRIFUGO_SECRETS} is not in use yet either; config.php keeps the old one"
        return 1
      fi
    fi
    return 0
  elif [[ $class == restart && ${CENTRIFUGO_SWITCH:-0} == 1 ]]; then
    if centrifugo_switch; then
      CENTRIFUGO_APPLIED=switch
      centrifugo_build_settled
      rm -f "$bak"
      return 0
    fi
    # The running process never saw the new files; put the old ones back for
    # its next start.
    [[ ! -f $bak ]] || mv -f "$bak" "$CENTRIFUGO_CONFIG"
    (( ! ${CENTRIFUGO_BUILD_PENDING:-0} )) || centrifugo_build_rollback info keep || true
    return 1
  else
    # --kill-who: systemd 249 (22.04) has no --kill-whom (252+ takes both).
    # A signal not delivered is never reported as a reload: restart.
    if [[ $class == hup ]]; then
      centrifugo_raise_nofile || true
      if systemctl kill --kill-who=main --signal=HUP "${CENTRIFUGO_UNIT}.service" 2>/dev/null; then
        CENTRIFUGO_APPLIED=hup
        # The slot being emptied reads the same file and serves the same tokens.
        [[ -z $old ]] || systemctl kill --kill-who=main --signal=HUP "$(centrifugo_slot_unit "$old").service" 2>/dev/null || true
      else
        cf_warn "SIGHUP was not delivered to ${CENTRIFUGO_UNIT}.service; restarting instead"
        class=restart
      fi
    fi
    if [[ $class == restart ]]; then
      n=$(centrifugo_connections)
      cf_note "restarting (drops ${n:-the open} sockets; browsers reconnect)"
      systemctl restart "$CENTRIFUGO_UNIT" 2>/dev/null || true
      CENTRIFUGO_APPLIED=restart
    fi
  fi
  if [[ $CENTRIFUGO_APPLIED == none ]] || wait_for_cmd 10 centrifugo_healthy; then
    # Not after a SIGHUP: the process is still the previous binary.
    [[ $CENTRIFUGO_APPLIED != restart && $CENTRIFUGO_APPLIED != start ]] || centrifugo_build_settled
    rm -f "$bak"
    return 0
  fi
  if (( ${CENTRIFUGO_BUILD_PENDING:-0} )) && centrifugo_build_rollback info && wait_for_cmd 10 centrifugo_healthy; then
    cf_warn "the new binary did not answer ${CENTRIFUGO_HEALTH_URL}; the previous binary serves (journalctl -u centrifugo)"
    rm -f "$bak"
    return 1
  fi
  if [[ -f $bak ]]; then
    mv -f "$bak" "$CENTRIFUGO_CONFIG"
    # The failed restarts above can have hit StartLimitBurst: systemd would
    # refuse this one and leave the good config on disk, never started.
    systemctl reset-failed "$CENTRIFUGO_UNIT" >/dev/null 2>&1 || true
    systemctl restart "$CENTRIFUGO_UNIT" 2>/dev/null || true
    wait_for_cmd 10 centrifugo_healthy \
      && { cf_warn "Centrifugo did not answer with the new configuration; the previous one is back (journalctl -u centrifugo)"; return 1; }
  fi
  cf_warn "Centrifugo does not answer ${CENTRIFUGO_HEALTH_URL} (journalctl -u centrifugo)"
  return 1
}

# A slot's process (the active one's by default) listens on its two loopback
# ports (127.0.0.1:8000 and :8001) and nowhere else (an
# /etc/default/centrifugo override of CENTRIFUGO_HTTP_SERVER_ADDRESS
# to a wildcard or public address included).  Anything else stops
# the unit and fails the step.
centrifugo_assert_loopback() { # [slot]
  local pid addr bad="" seen="" _ slot=${1:-$(centrifugo_slot)} ws api u
  ws=$(centrifugo_slot_ws "$slot") api=$(centrifugo_slot_api "$slot") u=$(centrifugo_slot_unit "$slot")
  pid=$(systemctl show -p MainPID --value "$u" 2>/dev/null || true)
  [[ $pid =~ ^[1-9][0-9]*$ ]] || { cf_warn "${u}.service has no main process"; return 1; }
  for _ in $(seq 1 20); do
    seen=$(ss -Hltnp 2>/dev/null | awk -v p="pid=${pid}," 'index($0, p) { print $4 }' | sort -u || true)
    [[ $seen == *"127.0.0.1:${ws}"* && $seen == *"127.0.0.1:${api}"* ]] && break
    sleep 0.5
  done
  for addr in $seen; do
    case $addr in "127.0.0.1:${ws}"|"127.0.0.1:${api}") ;; *) bad+="${addr} " ;; esac
  done
  if [[ -n $bad || $seen != *"127.0.0.1:${api}"* || $seen != *"127.0.0.1:${ws}"* ]]; then
    systemctl stop "$u" 2>/dev/null || true
    cf_warn "listening on ${bad:-${seen:-nothing}} instead of 127.0.0.1:${ws} and :${api} only: stopped (check ${CENTRIFUGO_DEFAULTS})"
    return 1
  fi
  return 0
}

# ------------------------------------------------------------------ nginx
# FILE without our marked lines (BEGIN .. END), on stdout.
centrifugo_nginx_strip() { # file
  awk -v b="$CENTRIFUGO_NGINX_BEGIN" -v e="$CENTRIFUGO_NGINX_END" '
    { t = $0; sub(/^[[:space:]]+/, "", t); sub(/[[:space:]]+$/, "", t) }
    t == b { skip = 1; next }
    skip && t == e { skip = 0; next }
    !skip { print }' "$1"
}
centrifugo_nginx_markers_balanced() { # file
  local b e
  b=$(grep -cE '^[[:space:]]*# BEGIN setup\.sh centrifugo[[:space:]]*$' "$1" || true)
  e=$(grep -cE '^[[:space:]]*# END setup\.sh centrifugo[[:space:]]*$' "$1" || true)
  [[ $b == "$e" ]]
}

# What FILE should be: our include inside each 443 block that serves one of
# the origin names (none for unwire), on stdout.  A block with an operator's
# own location is skipped and named in NOTES.
centrifugo_nginx_render() { # file mode(wire|unwire) notes-file
  local f=$1 mode=$2 notes=$3 base ends=" " e t m w names n hit
  base=$(tmp_file) || return 1
  centrifugo_nginx_strip "$f" > "$base"
  if [[ $mode == wire ]]; then
    while IFS=$'\t' read -r e t m w names; do
      [[ $t == 1 && $m == 1 ]] || continue
      hit=0
      for n in $names; do [[ " ${CENTRIFUGO_ORIGINS[*]} " == *" https://${n} "* ]] && hit=1; done
      (( hit )) || continue
      if [[ $w == 1 ]]; then printf '%s: the server block ending at line %s already has its own /connection/websocket; left as it is\n' "$f" "$e" >> "$notes"; continue; fi
      ends+="$e "
    done < <(centrifugo_vhost_blocks "$base")
  fi
  awk -v ends="$ends" -v b="$CENTRIFUGO_NGINX_BEGIN" -v e="$CENTRIFUGO_NGINX_END" -v i="$CENTRIFUGO_NGINX_INCLUDE" '
    index(ends, " " NR " ") { print "    " b; print "    " i; print "    " e }
    { print }' "$base"
  rm -f "$base"
}

# The server-configs-nginx 1.7.8 files the managed include needs.
centrifugo_nginx_tree_ready() {
  [[ -f ${CENTRIFUGO_NGINX_ETC}/h5bp/location/xf_centrifugo.conf && -f ${CENTRIFUGO_NGINX_ETC}/http.d/xf_centrifugo.conf ]]
}

# Wire (or unwire) every vhost: changed files are kept as copies, the tree
# is tested with the compiled nginx, and a failure puts every file back.
# One reload for the lot.  CENTRIFUGO_WIRED counts the managed includes.
centrifugo_nginx_apply() { # wire|unwire
  local mode=$1 f r m new bak msg notes changed=0 rc=0
  local -a files=() baks=()
  local -A seen=()
  CENTRIFUGO_WIRED=0
  if [[ $mode == wire ]]; then
    if ! centrifugo_nginx_tree_ready; then
      cf_warn "${CENTRIFUGO_NGINX_ETC} lacks h5bp/location/xf_centrifugo.conf (server-configs-nginx 1.7.8 or newer): run setup.sh --optimize to sync it, then --centrifugo again; nothing wired"
      return 1
    fi
    while IFS= read -r f; do seen[$f]=1; done < <(while IFS= read -r r; do centrifugo_vhosts_for_root "$r"; done < <(centrifugo_xf_roots))
  fi
  # Files carrying our markers are always visited (unwire, or a vhost whose
  # root no longer runs the add-on).
  for f in "${CENTRIFUGO_NGINX_ETC}"/conf.d/*.conf; do
    [[ -f $f ]] && grep -qE '^[[:space:]]*# BEGIN setup\.sh centrifugo[[:space:]]*$' "$f" && seen[$f]=1
  done
  notes=$(tmp_file) || return 1
  m=wire
  [[ $mode == unwire || -z ${CENTRIFUGO_ORIGINS[*]:-} ]] && m=unwire
  while IFS= read -r f; do
    [[ -n $f ]] || continue
    if ! centrifugo_nginx_markers_balanced "$f"; then cf_warn "${f} has unbalanced setup.sh centrifugo markers; left as it is"; continue; fi
    new=$(tmp_file) || return 1
    centrifugo_nginx_render "$f" "$m" "$notes" > "$new"
    if ! cmp -s "$new" "$f"; then
      bak=$(tmp_file) || return 1
      cat -- "$f" > "$bak"
      cat -- "$new" > "$f"
      files+=("$f"); baks+=("$bak"); changed=1
    fi
    rm -f "$new"
  done < <(printf '%s\n' "${!seen[@]}" | sort)
  while IFS= read -r msg; do cf_warn "$msg"; done < "$notes"
  rm -f "$notes"
  if (( changed )); then
    if nginx_test_tree "${CENTRIFUGO_NGINX_ETC}/nginx.conf" >/dev/null 2>&1; then
      systemctl reload nginx 2>/dev/null || cf_warn "nginx reload failed"
      cf_note "nginx: ${#files[@]} vhost file(s) ${mode}d (${files[*]})"
    else
      local i
      for i in "${!files[@]}"; do cat -- "${baks[$i]}" > "${files[$i]}"; done
      cf_warn "nginx -t failed after the ${mode}; every vhost file is back as it was"
      rc=1
    fi
    rm -f "${baks[@]}"
  fi
  for f in "${CENTRIFUGO_NGINX_ETC}"/conf.d/*.conf; do
    [[ -f $f ]] || continue
    CENTRIFUGO_WIRED=$(( CENTRIFUGO_WIRED + $(grep -cE '^[[:space:]]*# BEGIN setup\.sh centrifugo[[:space:]]*$' "$f" || true) ))
  done
  return "$rc"
}
centrifugo_nginx_wire() { centrifugo_nginx_apply wire; }

# nginx's connection table must hold two connections per member socket on
# top of the request load (lib/optimize.sh nginx_worker_limits).  A
# --centrifugo run ends with the closing --optimize pass that sizes it; only
# with that pass off (SETUP_DOMAIN_OPTIMIZE=0) does this say the next
# --optimize must (in --optimize, nginx was tuned earlier in the run).
centrifugo_nginx_capacity_check() {
  local conf="${CENTRIFUGO_NGINX_ETC}/nginx.conf" have want
  local saved_wp=${NGINX_WORKER_PROCESSES:-} saved_wr=${NGINX_WORKER_RLIMIT:-} saved_wc=${NGINX_WORKER_CONNECTIONS:-}
  [[ -f $conf ]] || return 0
  have=$(awk '{ sub(/#.*/, "") } $1 == "worker_connections" { v = $2 + 0 } END { if (v) print v }' "$conf" 2>/dev/null || true)
  nginx_worker_limits "$(effective_cpus 2>/dev/null || printf 1)"
  want=$NGINX_WORKER_CONNECTIONS
  NGINX_WORKER_PROCESSES=$saved_wp NGINX_WORKER_RLIMIT=$saved_wr NGINX_WORKER_CONNECTIONS=$saved_wc
  if [[ $have =~ ^[0-9]+$ && $want =~ ^[0-9]+$ ]] && (( have < want )); then
    cf_warn "nginx worker_connections ${have} is below the ${want} this host needs with $(centrifugo_conns) member WebSockets (two nginx connections each): run setup.sh --optimize"
  fi
  return 0
}
centrifugo_nginx_unwire() { centrifugo_nginx_apply unwire; }

# ---------------------------------------------------------------- XenForo
centrifugo_xf_line() {
  # 'apis' (1.22.104): both slots, always.  The add-on publishes to each
  # (1.83.0+).  An older one ignores the key and uses 'apiUrl', the active slot.
  # The second line (1.22.105) takes the idle one out for this page request:
  # being refused there made each publish 60 µs slower.  Not on the command
  # line: a job may run through an update.
  printf "\$config['ussAccelerator']['realtime'] = ['apiUrl' => '%s', 'apiKey' => '%s', 'secret' => '%s', 'wsUrl' => '', 'audience' => '', %s];" \
    "$CENTRIFUGO_ACTIVE_API_URL" "$CF_API_KEY" "$CF_HMAC_SECRET" "$(centrifugo_xf_apis)"
  printf "\nif (PHP_SAPI !== 'cli') { if (@is_file('%s/%s')) { unset(\$config['ussAccelerator']['realtime']['apis'][1]); } elseif (@is_file('%s/%s')) { unset(\$config['ussAccelerator']['realtime']['apis'][0]); } }" \
    "$CENTRIFUGO_IDLE_DIR" "$(centrifugo_slot_api b)" "$CENTRIFUGO_IDLE_DIR" "$(centrifugo_slot_api a)"
}
centrifugo_xf_block_text() {
  printf '%s\n' "${CENTRIFUGO_XF_BEGIN} (setup.sh --centrifugo; values from ${CENTRIFUGO_SECRETS})"
  printf '%s\n' "$(centrifugo_xf_line)"
  printf '%s\n' "$CENTRIFUGO_XF_END"
}

# A realtime setting the operator wrote outside our markers.
centrifugo_xf_operator_block() { # file-without-our-block
  grep -qE "ussAccelerator['\"][[:space:]]*\\][[:space:]]*(\\[[[:space:]]*['\"]realtime|=)" "$1"
}

# Write (or remove) the managed block in every XenForo config.php: the
# block is replaced where it is, else appended after one blank line (a
# final "?>" goes first, with the blank lines after it); removal takes the
# block and that blank line, so a round trip gives a file without "?>" back
# byte for byte.  A block that stands below a "?>", where every page prints
# it with its secrets, is brought back into the PHP (app_conf_block_php).
# php -l before every write; owner and mode are kept (a new inode).
centrifugo_xf_apply() { # write|remove
  local mode=$1 conf orig="" root tmp blk php_bin m roots=0 kept=0 changed=0 nowners
  local -a confs=() owners=()
  CENTRIFUGO_XF_BLOCKS=0
  php_bin=$(php_cli_path || true)
  if [[ $mode == write ]]; then
    while IFS= read -r root; do confs+=("${root}/src/config.php"); roots=$(( roots + 1 )); done < <(centrifugo_xf_roots)
    if (( roots == 0 )); then
      cf_note "no XenForo root runs the USS Accelerator add-on: no config.php written (install the add-on, then re-run setup.sh --centrifugo)"
    fi
  fi
  # Every file that carries our block is visited (remove, or an add-on gone).
  while IFS= read -r conf; do
    grep -qF "$CENTRIFUGO_XF_BEGIN" "$conf" 2>/dev/null || continue
    [[ " ${confs[*]} " == *" ${conf} "* ]] || confs+=("$conf")
  done < <(app_find_xenforo_configs)
  blk=$(tmp_file) || return 1
  ( umask 077; centrifugo_xf_block_text > "$blk" )
  for conf in "${confs[@]}"; do
    [[ -f $conf ]] || continue
    # A snapshot read as the file's owner, written back by app_conf_replace
    # (1.22.53): src/ is the web user's, so a symlink swapped in is neither
    # read as root nor handed the API key and secret.
    rm -f "${orig:-}"
    orig=$(tmp_file) || { rm -f "$blk"; return 1; }
    if ! app_conf_read "$conf" > "$orig"; then
      cf_warn "${conf} is a symlink or unreadable as its owner; left as it is"; continue
    fi
    if [[ $(grep -cF "$CENTRIFUGO_XF_BEGIN" "$orig") != "$(grep -cF "$CENTRIFUGO_XF_END" "$orig")" ]]; then
      cf_warn "${conf} has unbalanced setup.sh centrifugo markers; left as it is"; continue
    fi
    tmp=$(tmp_file) || { rm -f "$blk"; return 1; }
    # Without our block (and the blank line before it).
    awk -v b="$CENTRIFUGO_XF_BEGIN" -v e="$CENTRIFUGO_XF_END" '
      index($0, b) == 1 { if (held && prev == "") held = 0; if (held) print prev; held = 0; skip = 1; next }
      skip { if (index($0, e) == 1) skip = 0; next }
      { if (held) print prev; prev = $0; held = 1 }
      END { if (held) print prev }' "$orig" > "$tmp"
    local wanted=0
    [[ $mode == write && " ${confs[*]:0:roots} " == *" ${conf} "* ]] && wanted=1
    if (( wanted )) && centrifugo_xf_operator_block "$tmp"; then
      local miss=""
      local body
      body=$(<"$orig")
      [[ $body == *"$CF_API_KEY"* ]] || miss+="apiKey "
      [[ $body == *"$CF_HMAC_SECRET"* ]] || miss+="secret "
      [[ $body == *"$(centrifugo_xf_apis)"* || $body == *apiUrl*"$CENTRIFUGO_ACTIVE_API_URL"* ]] || miss+="apiUrl "
      if [[ -n $miss ]]; then
        cf_warn "${conf} sets \$config['ussAccelerator']['realtime'] itself; not changed.  Values that differ from this Centrifugo: ${miss% } (see ${CENTRIFUGO_CREDENTIALS})"
      fi
      rm -f "$tmp"; continue
    fi
    local printed=0 had=0
    if (( wanted )); then
      if grep -qF "$CENTRIFUGO_XF_BEGIN" "$orig"; then
        had=1
        # In place: the block keeps its position (the enableGzip block of
        # tune_xenforo_gzip moves to the end on its own pass; both settle).
        awk -v b="$CENTRIFUGO_XF_BEGIN" -v e="$CENTRIFUGO_XF_END" -v bf="$blk" '
          index($0, b) == 1 { while ((getline l < bf) > 0) print l; close(bf); skip = 1; next }
          skip { if (index($0, e) == 1) skip = 0; next }
          { print }' "$orig" > "$tmp"
      else
        # Blank lines after a final "?>" go too: the tests below read the
        # last line, and a block appended after the tag is printed.
        if [[ $(grep -v '^[[:space:]]*$' "$tmp" | tail -n1) =~ \?\>[[:space:]]*$ ]]; then
          sed -i -e ':a' -e '/^[[:space:]]*$/{$d;N;ba' -e '}' "$tmp"
        fi
        if [[ $(tail -n1 "$tmp") =~ ^[[:space:]]*\?\>[[:space:]]*$ ]]; then sed -i '$d' "$tmp"
        elif [[ $(tail -n1 "$tmp") =~ \?\>[[:space:]]*$ ]]; then sed -i '$ s/?>[[:space:]]*$//' "$tmp"
        fi
        { printf '\n'; cat -- "$blk"; } >> "$tmp"
      fi
      app_conf_block_php "$php_bin" "$tmp" "$CENTRIFUGO_XF_BEGIN" || printed=$?
      if (( printed == 9 )); then
        if (( had )); then
          cf_warn "${conf} prints the managed block, with its secrets, on every page (it stands below a closing ?> and cannot be moved safely); delete that ?> and what follows it, re-run, then use rotate=secret and rotate=apikey and clear the guest page cache"
        else
          cf_warn "${conf}: the block would be printed as text (something follows the closing ?>); left as it is"
        fi
        rm -f "$tmp"; continue
      fi
    fi
    if cmp -s "$tmp" "$orig"; then
      kept=$(( kept + 1 )); rm -f "$tmp"
    elif [[ -n $php_bin ]] && ! "$php_bin" -l "$tmp" >/dev/null 2>&1; then
      cf_warn "${conf} would not parse after the change; left as it is"; rm -f "$tmp"; continue
    else
      app_conf_replace "$conf" "$tmp" \
        || { cf_warn "could not replace ${conf} (symlinked path or write error); left as it is"; rm -f "$tmp" "$orig"; continue; }
      rm -f "$tmp"
      changed=$(( changed + 1 ))
      (( printed == 8 && had )) && cf_warn "${conf} printed the managed block, with its secrets, on every page (it stood below a closing ?>); repaired.  Run --centrifugo rotate=secret, then rotate=apikey, and clear the guest page cache"
    fi
    if (( wanted )); then
      m=$(stat -c '%a' "$conf" 2>/dev/null || echo 0)
      (( 8#$m & 8#004 )) && cf_warn "${conf} is world-readable (mode ${m}) and now holds the Centrifugo secrets: consider chmod o-r (setup.sh does not change it)"
      (( 8#$m & 8#022 )) && cf_warn "${conf} is group- or world-writable (mode ${m})"
      owners+=("$(stat -c '%U' "$conf" 2>/dev/null || echo '?')")
    fi
  done
  rm -f "$blk" "${orig:-}"
  for conf in "${confs[@]}"; do grep -qF "$CENTRIFUGO_XF_BEGIN" "$conf" 2>/dev/null && CENTRIFUGO_XF_BLOCKS=$(( CENTRIFUGO_XF_BLOCKS + 1 )); done
  (( changed )) && cf_note "XenForo: ${changed} config.php $( [[ $mode == write ]] && echo updated || echo restored) (OPcache picks it up within 60 s; no PHP reload)"
  (( kept && ! changed )) && [[ $mode == write ]] && cf_note "XenForo: ${kept} config.php already current"
  if (( roots > 1 )); then
    nowners=$(printf '%s\n' "${owners[@]}" | sort -u | wc -l)
    cf_warn "${roots} boards share one Centrifugo and one token secret: any of their admins can sign tokens for the others' channels$( (( nowners > 1 )) && printf ' (their config.php files have different owners)'); run one Centrifugo per board when they do not trust each other"
  fi
  return 0
}
# xf=off leaves config.php alone, but a block an earlier xf=auto run wrote
# is then never updated, and the add-on prefers it over the ACP fields: a
# rotation would leave it signing with the old secret.  Named, not removed
# (removing it turns realtime off until the ACP fields are filled in).
centrifugo_xf_stale_warn() {
  local conf
  while IFS= read -r conf; do
    grep -qF "$CENTRIFUGO_XF_BEGIN" "$conf" 2>/dev/null || continue
    cf_warn "xf=off: ${conf} still carries setup.sh's managed block, no longer updated and preferred over the ACP fields; delete it (between the setup.sh centrifugo markers) once the ACP holds the values of ${CENTRIFUGO_CREDENTIALS}, or keep xf=auto"
  done < <(app_find_xenforo_configs)
  return 0
}
centrifugo_xf_block() { centrifugo_xf_apply write; }
centrifugo_xf_unblock() { centrifugo_xf_apply remove; }

# ------------------------------------------------------------ credentials
# /root/centrifugo-credentials.txt, 0600: what an admin types into the ACP
# (or the config.php line), the namespaces and the enable step.  Only the
# path is ever printed.  Rewritten only when it changed.
centrifugo_credentials_text() {
  local p v
  v=$(centrifugo_build_info_get centrifugo)
  printf '# Centrifugo for the USS Accelerator add-on (setup.sh --centrifugo).\n'
  printf '# Secret: keep this file 0600.  Source of truth: %s.\n\n' "$CENTRIFUGO_SECRETS"
  printf 'Centrifugo     v%s\n' "${v:-?}"
  printf 'WebSocket      127.0.0.1:%s or :8002, browsers: wss://<forum host>/connection/websocket\n' "$CENTRIFUGO_WS_PORT"
  printf 'API, health    127.0.0.1:%s or :8003 (never proxied; PHP publishes to both)\n' "$CENTRIFUGO_API_PORT"
  printf 'Origins        %s\n' "${CENTRIFUGO_ORIGINS[*]:-(none yet: re-run setup.sh --centrifugo once the add-on and its vhost exist)}"
  printf 'Namespaces     %s, each with its <prefix>_typing twin (ussAccRealtimeChannelPrefix must equal one of the prefixes)\n\n' "${CENTRIFUGO_PREFIXES//,/ }"
  printf 'src/config.php (setup.sh writes it between "%s" and "%s" with xf=auto):\n' "$CENTRIFUGO_XF_BEGIN" "$CENTRIFUGO_XF_END"
  printf '%s\n\n' "$(centrifugo_xf_line)"
  printf 'Or ACP > Options > USS Accelerator:\n'
  printf '  ussAccRealtimeApiUrl          %s\n' "$CENTRIFUGO_ACTIVE_API_URL"
  printf '  ussAccRealtimeApiKey          %s\n' "$CF_API_KEY"
  printf '  ussAccRealtimeSecret          %s\n' "$CF_HMAC_SECRET"
  printf '  ussAccRealtimeWsUrl           (empty: same origin)\n'
  for p in $(centrifugo_list "$CENTRIFUGO_PREFIXES"); do printf '  ussAccRealtimeChannelPrefix   %s\n' "$p"; done
  printf '\nThe add-on uses them as soon as they are saved (tab Live updates); there is no extra switch.\n'
  printf 'Cloudflare: enable WebSockets for the zone; a proxy host in front of this\n'
  printf 'origin needs the same /connection/websocket pass-through.\n'
}
centrifugo_write_credentials() {
  local body cur=""
  body=$(centrifugo_credentials_text)$'\n'
  [[ -f $CENTRIFUGO_CREDENTIALS ]] && cur=$(<"$CENTRIFUGO_CREDENTIALS")$'\n'
  if [[ $cur == "$body" ]]; then cf_note "credentials unchanged (${CENTRIFUGO_CREDENTIALS})"; return 0; fi
  ( umask 077
    { printf '%s' "$body" > "${CENTRIFUGO_CREDENTIALS}.new" \
        && chown root:root "${CENTRIFUGO_CREDENTIALS}.new" && chmod 600 "${CENTRIFUGO_CREDENTIALS}.new" \
        && mv -f "${CENTRIFUGO_CREDENTIALS}.new" "$CENTRIFUGO_CREDENTIALS"; } \
      || { rm -f "${CENTRIFUGO_CREDENTIALS}.new"; exit 1; } ) \
    || { warn "Could not write ${CENTRIFUGO_CREDENTIALS} (disk full?); the old file is kept"; return 1; }
  cf_note "credentials written to ${CENTRIFUGO_CREDENTIALS} (0600; the values are never printed)"
}

# -------------------------------------------------------- handshake probe
# Through nginx on loopback (SNI and Host of a wired origin): the real
# Origin must upgrade (101), a foreign one must be refused before the
# upgrade (403).  No token is needed for either.  HTTP/1.1: an h2 request
# cannot carry Upgrade.
centrifugo_ws_status() { # host origin
  local key
  key=$(openssl rand -base64 16 2>/dev/null || echo 'c2V0dXAuc2ggcHJvYmUgIQ==')
  curl -sk --http1.1 -o /dev/null -w '%{http_code}' --max-time 3 --resolve "${1}:443:127.0.0.1" \
    -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' \
    -H "Sec-WebSocket-Key: ${key}" -H "Origin: ${2}" "https://${1}/connection/websocket" 2>/dev/null || true
}
centrifugo_handshake_probe() {
  local host good evil
  (( CENTRIFUGO_WIRED > 0 && ${#CENTRIFUGO_ORIGINS[@]} > 0 )) || return 0
  host=${CENTRIFUGO_PROBE_HOST:-${CENTRIFUGO_ORIGINS[0]#https://}}
  good=$(centrifugo_ws_status "$host" "https://${host}")
  evil=$(centrifugo_ws_status "$host" "https://evil.example")
  if [[ $evil == 101 ]]; then
    cf_warn "a foreign Origin was upgraded on ${host} (101): the origin check is not in effect"
    return 1
  fi
  if [[ $good == 101 ]]; then cf_note "handshake through nginx: ${host} 101, foreign Origin ${evil:-no answer}"
  else cf_warn "handshake through nginx on ${host} returned ${good:-no answer} (expected 101; check the vhost and journalctl -u centrifugo)"
  fi
  return 0
}

# ------------------------------------------------------------------ flows
# Persisted choices (never secrets) in /etc/default/setup-tuning.
centrifugo_persist() {
  persist_tuning_var CENTRIFUGO 1
  persist_tuning_var CENTRIFUGO_VERSION "$CENTRIFUGO_WANT_VERSION"
  persist_tuning_var CENTRIFUGO_DOMAINS "$CENTRIFUGO_DOMAINS"
  persist_tuning_var CENTRIFUGO_PREFIXES "$CENTRIFUGO_PREFIXES"
  persist_tuning_var CENTRIFUGO_CONNS "$CENTRIFUGO_CONNS"
  persist_tuning_var CENTRIFUGO_XF "$CENTRIFUGO_XF"
  persist_tuning_var CENTRIFUGO_NGINX "$CENTRIFUGO_NGINX"
}

# Adopt a Centrifugo setup.sh did not install (takeover=1): its config and
# a hand-installed binary at the PATH link are moved aside (kept), its
# secrets are imported (centrifugo_secrets_ensure), our unit replaces its
# unit of the same name.
centrifugo_takeover_prepare() {
  local stamp f=${CENTRIFUGO_BUILD_LINK_DIR}/centrifugo
  [[ $CENTRIFUGO_TAKEOVER == 1 ]] && centrifugo_foreign_reason || return 0
  stamp=$(date -u +%Y%m%dT%H%M%SZ)
  cf_note "takeover=1: adopting the existing Centrifugo (${REPLY})"
  [[ -f $CENTRIFUGO_CONFIG && ! -f $CENTRIFUGO_SECRETS ]] && cp -p "$CENTRIFUGO_CONFIG" "${CENTRIFUGO_CONFIG}.setup-takeover-${stamp}"
  if [[ -e $f && ! -L $f ]]; then mv -f "$f" "${f}.setup-takeover-${stamp}"; cf_note "moved ${f} aside to ${f}.setup-takeover-${stamp}"; fi
  return 0
}

# The whole state, from install and from --optimize (CF_CTX): binary,
# secrets, origins, config and its one reload, loopback, nginx, XenForo,
# credentials, probe.  Returns 1 on a failure that leaves Centrifugo
# not serving as configured.
centrifugo_converge() { # install|optimize
  CF_CTX=$1
  local out=info rc=0 n
  # An earlier step may have switched slots in a subshell of its own.
  centrifugo_slot_use
  [[ $CF_CTX == optimize ]] && out=opt_report
  centrifugo_opts_resolve
  # --optimize re-applies the recorded or SETUP_CENTRIFUGO_* values: the
  # --centrifugo checks first (no wildcard origin, nothing JSON must escape).
  if ! centrifugo_values_check; then
    cf_warn "${REPLY} (from SETUP_CENTRIFUGO_* or ${SETUP_TUNING_FILE:-/etc/default/setup-tuning}); Centrifugo left as it is: fix it with setup.sh --centrifugo"
    return 1
  fi
  if [[ $CF_CTX != optimize && $CENTRIFUGO_TAKEOVER != 1 ]] && centrifugo_foreign_reason; then
    cf_warn "existing Centrifugo not managed by setup.sh (${REPLY}); takeover=1 adopts it (keeps its secrets)"; return 1
  fi
  centrifugo_ports_free || { cf_warn "$REPLY"; return 1; }
  centrifugo_slots_repair
  # Two processes, one set of secrets: the one being emptied would keep the old.
  if [[ -n ${CENTRIFUGO_ROTATE:-} && -n $(centrifugo_drain_slot) ]]; then
    n=$(centrifugo_slot_unit "$(centrifugo_drain_slot)")
    cf_warn "rotate=${CENTRIFUGO_ROTATE}: the previous update still empties ${n}.service; run this again once it has stopped (now: systemctl stop ${n}, which closes its websockets; browsers reconnect)"; return 1
  fi
  centrifugo_takeover_prepare
  # A takeover imports from the foreign config.json before ours replaces it.
  [[ -d $CENTRIFUGO_ETC ]] || install -d -o root -g root -m 750 "$CENTRIFUGO_ETC"
  centrifugo_secrets_ensure || return 1
  centrifugo_slots_plan
  centrifugo_build_ensure "$( (( CENTRIFUGO_HOLD )) && echo hold || echo full)" "$CF_CTX" "$out" || return 1
  centrifugo_origins_detect
  (( ${#CENTRIFUGO_ORIGINS[@]} )) \
    || cf_warn "no origin found (no XenForo vhost runs the add-on, and no domain= was given): browsers are refused until one exists"
  centrifugo_apply_config || return 1
  centrifugo_assert_loopback || return 1
  centrifugo_ports_hold
  case $CENTRIFUGO_APPLIED in
    none) cf_note "configuration unchanged (no reload)" ;;
    switch) cf_note "updated without closing a websocket; answering ${CENTRIFUGO_HEALTH_URL}" ;;
    hup) cf_note "token secrets / namespaces reloaded by SIGHUP (open sockets kept)" ;;
    restart|start) cf_note "${CENTRIFUGO_APPLIED}ed; answering ${CENTRIFUGO_HEALTH_URL}" ;;
  esac
  if [[ $CENTRIFUGO_NGINX == auto ]]; then
    centrifugo_nginx_wire || rc=1
    # A standalone run ends with the closing --optimize pass (lib/restart.sh
    # run_post_domain_optimize), which sizes nginx; only without it say so.
    [[ $CF_CTX == optimize || ${SETUP_DOMAIN_OPTIMIZE:-1} != 0 ]] || centrifugo_nginx_capacity_check
  else
    cf_note "nginx=off: add '${CENTRIFUGO_NGINX_INCLUDE}' to the 443 server block of each forum vhost (server-configs-nginx 1.7.8+)"
  fi
  if [[ $CENTRIFUGO_XF == auto ]]; then
    centrifugo_xf_block || rc=1
  else
    cf_note "xf=off: the config.php line is in ${CENTRIFUGO_CREDENTIALS}"
    centrifugo_xf_stale_warn
  fi
  centrifugo_write_credentials
  centrifugo_handshake_probe || rc=1
  cf_note "secrets ${CF_SECRETS_STATE} (${CENTRIFUGO_SECRETS}); Cloudflare zones need WebSockets on, and a proxy host in front of the origin the same /connection/websocket pass-through"
  centrifugo_persist
  printf '%s\n' "$(centrifugo_status)"
  return "$rc"
}

install_centrifugo() {
  step "Centrifugo v6 (verified release binary, loopback only)"
  centrifugo_converge install || { warn "Centrifugo: not fully set up (reason above); re-run setup.sh --centrifugo after fixing it"; return 1; }
  ok "Centrifugo installed and answering on loopback"
}

# --optimize: re-plan conns/nofile, re-derive origins (domain=auto), apply
# the pinned binary, config and unit the cheapest way, re-wire when
# nginx=/xf= are auto, verify.  Only a host setup.sh installed it on.
optimize_centrifugo() {
  centrifugo_unit_is_ours || return 0
  centrifugo_converge optimize
}

# --purge centrifugo: stop, remove the unit, links and binaries, unwire the
# vhosts, remove the config.php blocks (with no secret the add-on turns
# realtime off by itself).  /etc/centrifugo (secrets.env included),
# /etc/default/centrifugo, the credentials file, the user and the download
# cache stay: a reinstall serves with the same secrets.
centrifugo_purge() {
  CF_CTX=purge
  centrifugo_opts_resolve
  centrifugo_build_purge
  if [[ -d ${CENTRIFUGO_NGINX_ETC}/conf.d ]]; then centrifugo_nginx_unwire || true; fi
  centrifugo_xf_unblock || true
  # Only a host that recorded it (--purge all elsewhere writes nothing).
  if [[ ${CENTRIFUGO:-0} == 1 ]] || grep -q '^CENTRIFUGO=' "${SETUP_TUNING_FILE:-/etc/default/setup-tuning}" 2>/dev/null; then
    persist_tuning_var CENTRIFUGO 0
  fi
  CENTRIFUGO=0
  return 0
}

# ------------------------------------------------------------- reporting
centrifugo_status() {
  local v state=OK ns
  v=$(centrifugo_build_info_get centrifugo)
  systemctl is-active --quiet "$CENTRIFUGO_UNIT" 2>/dev/null || state=DOWN
  ns=${CENTRIFUGO_PREFIXES:-xf}
  printf 'centrifugo  %s  %s  ws 127.0.0.1:%s / api 127.0.0.1:%s  ns=%s  origins=%s  vhosts=%s  xf=%s  creds=%s' \
    "$state" "${v:-?}" "$CENTRIFUGO_ACTIVE_WS" "$CENTRIFUGO_ACTIVE_API" "$ns" \
    "${#CENTRIFUGO_ORIGINS[@]}" "$CENTRIFUGO_WIRED" "$CENTRIFUGO_XF_BLOCKS" "$CENTRIFUGO_CREDENTIALS"
}

# Dry-run lines (print_plan).  Secrets show only as <kept> or <generated>.
centrifugo_plan() {
  local secrets roots=0 r
  centrifugo_opts_resolve
  if [[ -r $CENTRIFUGO_SECRETS ]]; then secrets='<kept>'
  elif [[ -e $CENTRIFUGO_ETC && ! -r $CENTRIFUGO_ETC ]]; then secrets='<kept or generated: run the dry run as root to see>'
  elif [[ $CENTRIFUGO_TAKEOVER == 1 && -f $CENTRIFUGO_CONFIG ]]; then secrets='<imported from the existing config.json>'
  else secrets='<generated>'
  fi
  [[ $CENTRIFUGO_ROTATE == secret ]] && secrets+=', token secret rotated (previous valid 24 h, SIGHUP)'
  [[ $CENTRIFUGO_ROTATE == apikey ]] && secrets+=', API key rotated (one restart)'
  while IFS= read -r r; do roots=$(( roots + 1 )); done < <(centrifugo_xf_roots 2>/dev/null)
  printf '  %-10s %s\n' "" "$(centrifugo_build_plan 2>/dev/null || true)"
  printf '  %-10s unit %s (hardened, no egress, no writable path), user centrifugo; an update starts a second process (centrifugo-b.service, 8002/8003) and keeps open websockets on the old one\n' "" "$CENTRIFUGO_UNIT_FILE"
  printf '  %-10s ws 127.0.0.1:%s, api/health 127.0.0.1:%s; memory engine\n' "" "$CENTRIFUGO_WS_PORT" "$CENTRIFUGO_API_PORT"
  printf '  %-10s secrets %s: HMAC_SECRET, API_KEY in %s\n' "" "$secrets" "$CENTRIFUGO_SECRETS"
  printf '  %-10s origins %s; namespaces %s (each with its _typing twin)\n' "" "$( [[ $CENTRIFUGO_DOMAINS == auto ]] && echo "auto (server_name of the add-on's XenForo vhosts)" || echo "$CENTRIFUGO_DOMAINS")" "${CENTRIFUGO_PREFIXES//,/ }"
  printf '  %-10s conns %s -> LimitNOFILE %s, connection_limit %s, memory booking %s MB\n' "" "$(centrifugo_conns)" "$(centrifugo_nofile)" "$(centrifugo_connection_limit)" "$(centrifugo_mem_mb)"
  printf '  %-10s nginx=%s xf=%s: %s XenForo root(s) with the add-on; credentials %s (0600)\n' "" "$CENTRIFUGO_NGINX" "$CENTRIFUGO_XF" "$roots" "$CENTRIFUGO_CREDENTIALS"
}
