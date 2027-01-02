#!/usr/bin/env bash
# Unit tests for Centrifugo updates that close no websocket (1.22.104):
# lib/centrifugo-slots.sh (the two slots, when a switch is allowed, the switch
# and each way it can fail, holding an update back, what an interrupted run
# left), the "drain" of tools/centrifugo-build.sh, both unit files, the
# watchdog's choice of slot and nginx's worker_shutdown_timeout.
# No root, no services: systemctl, curl, ss, systemd-run and prlimit are fakes
# on PATH that keep each unit's state in files under a private /tmp directory.
# Usage: bash tests/unit/t-centrifugo-slots.sh
# shellcheck disable=SC2034,SC2317,SC2329,SC2016
set -Eeuo pipefail
if [[ -n ${SCRIPT_VERSION:-} ]]; then exec bash "${BASH_SOURCE[0]}"; fi

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
PASS=0
FAIL=0
TMP=$(mktemp -d /tmp/setup-test-cfslots.XXXXXX)
trap 'rm -rf -- "${TMP:?}"' EXIT
STUB=$TMP/stub
export CFS=$TMP/s              # the fakes' state
mkdir -p "$STUB" "$CFS" "$TMP/units" "$TMP/root"

export SETUP_TEST_SOURCE_ONLY=1 SETUP_STATE_DIR="$TMP/state"
export CENTRIFUGO_ETC=$TMP/cfetc CENTRIFUGO_DEFAULTS=$TMP/default-centrifugo CENTRIFUGO_RUN_DIR=$TMP/cfrun
export CENTRIFUGO_CREDENTIALS=$TMP/root/creds.txt CENTRIFUGO_NGINX_ETC=$TMP/nginx
export CENTRIFUGO_BUILD_ROOT=$TMP/cf CENTRIFUGO_BUILD_SYSTEMD_DIR=$TMP/units
export CENTRIFUGO_BUILD_CACHE=$TMP/cache CENTRIFUGO_BUILD_LINK_DIR=$TMP/links
export SETUP_WWW_ROOT=$TMP/www SETUP_TUNING_FILE=$TMP/setup-tuning NOFILE_NR_OPEN=1048576
export SETUP_WATCHDOG_CENTRIFUGO_SLOT=$TMP/cf/active-b SETUP_WATCHDOG_STATE_DIR=$TMP/wd
# shellcheck disable=SC1091
source "$ROOT/setup.sh"
trap - ERR
trap 'rm -rf -- "${TMP:?}"' EXIT
set +e

check() {
  local desc=$1
  shift
  if "$@"; then PASS=$((PASS + 1)); printf 'PASS  %s\n' "$desc"
  else FAIL=$((FAIL + 1)); printf 'FAIL  %s\n' "$desc"; fi
}
eq() { [[ $1 == "$2" ]] || { printf '      got:  %s\n      want: %s\n' "$1" "$2"; return 1; }; }
has() { [[ $1 == *"$2"* ]] || { printf '      got:  %s\n' "$1"; return 1; }; }

# ------------------------------------------------------------------ fakes
# up/<unit>: active.  sick/<API port>: that port does not answer.
# sock/<ws port>: one line per open websocket.
cat > "$STUB/systemctl" <<'E'
#!/bin/bash
printf '%s\n' "$*" >> "$CFS/calls"
a=(); for x in "$@"; do [[ $x == -* ]] || a+=("${x%.service}"); done
case ${a[0]:-} in
  is-active) [[ -e $CFS/up/${a[1]} ]] ;;
  is-enabled) cat "$CFS/enabled/${a[1]}" 2>/dev/null || echo enabled ;;
  show) [[ ${a[*]} == *centrifugo-b* ]] && echo 5252 || echo 4242 ;;
  start|restart) [[ -e $CFS/nostart/${a[1]} ]] && exit 1
    [[ ${a[0]} == restart ]] && : > "$CFS/sock/$([[ ${a[1]} == *-b ]] && echo 8002 || echo 8000)"
    : > "$CFS/up/${a[1]}" ;;
  stop) rm -f "$CFS/up/${a[1]}" ;;
esac
E
cat > "$STUB/ss" <<'E'
#!/bin/bash
[[ -e $CFS/ss-fails ]] && exit 1
if [[ $* == *Hltnp* ]]; then
  [[ -e $CFS/up/centrifugo ]] && for p in 8000 8001; do echo "LISTEN 0 4096 127.0.0.1:$p 0.0.0.0:* users:((\"centrifugo\",pid=4242,fd=7))"; done
  [[ -e $CFS/up/centrifugo-b ]] && for p in 8002 8003; do echo "LISTEN 0 4096 $(cat "$CFS/b-addr" 2>/dev/null || echo 127.0.0.1):$p 0.0.0.0:* users:((\"centrifugo\",pid=5252,fd=7))"; done
  cat "$CFS/foreign" 2>/dev/null
else
  p=$(sed -nE 's/.*sport = :([0-9]+).*/\1/p' <<<"$*"); cat "$CFS/sock/$p" 2>/dev/null
fi
exit 0
E
cat > "$STUB/curl" <<'E'
#!/bin/bash
args=" $* "; key=""
[[ $args == *" -H @- "* ]] && key=$(cat)
port=$(sed -nE 's#.*http://127\.0\.0\.1:([0-9]+)/.*#\1#p' <<<"$args")
unit=centrifugo; [[ $port == 8003 ]] && unit=centrifugo-b
case $args in
  *"/connection/websocket"*)
    [[ $args == *evil.example* ]] && { printf 403; exit 0; }
    [[ -e $CFS/www-redirects && $args == *" https://www."* ]] && { printf 301; exit 0; }
    # nginx: the marker picks the slot, unless it still runs an old configuration
    p=8000; [[ -e $CENTRIFUGO_BUILD_ROOT/active-b && ! -e $CFS/old-nginx ]] && p=8002
    echo probe >> "$CFS/sock/$p"; /bin/sleep 0.3; sed -i '/^probe$/d' "$CFS/sock/$p"; printf 101; exit 0 ;;
esac
[[ -e $CFS/up/$unit && ! -e $CFS/sick/$port ]] || exit 7
case $args in
  *"/health "*) exit 0 ;;
esac
printf '%s %s\n' "$port" "$*" >> "$CFS/api"
[[ $key == "X-API-Key: $(cat "$CFS/key")" ]] || exit 22
case $args in
  *"/api/info "*) printf '{"result":{"nodes":[{"num_clients":%s}]}}' "$(grep -c . "$CFS/sock/$(( port - 1 ))" 2>/dev/null || true)" ;;
  *"/api/channels "*) printf '{"result":{"channels":{"xf:user#7":{"num_clients":1},"xf:thread_9":{"num_clients":2},"xf:online_0":{"num_clients":3},"xf2:online_0":{"num_clients":1}}}}' ;;
  *"/api/broadcast "*) f=${args##*--data-binary }; printf '%s\n' "${f%% *}" >> "$CFS/broadcast" ;;
esac
E
printf '#!/bin/bash\nprintf "systemd-run %%s\\n" "$*" >> "$CFS/calls"\n' > "$STUB/systemd-run"
printf '#!/bin/sh\necho "sleep $1 $(ls "$CENTRIFUGO_BUILD_ROOT" | grep -c active-b)" >> "$CFS/calls"\n' > "$STUB/sleep"
for c in sync php prlimit; do printf '#!/bin/sh\nexit 0\n' > "$STUB/$c"; done
chmod 755 "$STUB"/*
export PATH="$STUB:$PATH"
chown() { :; }
# A ctime cannot be set back: ten minutes ago unless a case says otherwise.
stat() { if [[ ${2:-} == %Z ]]; then echo $(( $(date +%s) - ${T_CTIME_AGE:-600} )); else command stat "$@"; fi; }
php_cli_path() { printf '%s' "$STUB/php"; }
mem_total_mb() { printf '%s' "${T_MEM:-32000}"; }
mk_bin() { # version
  cat > "$TMP/cf/bin/centrifugo-$1" <<E
#!/bin/bash
case \$1 in version) echo "Centrifugo v$1 (Go)" ;; checkconfig) [[ ! -e \$CFS/bad-config ]] ;; esac
E
  chmod 755 "$TMP/cf/bin/centrifugo-$1"
}

KEY=$(printf 'k%.0s' {1..40}) SECRET=$(printf 's%.0s' {1..40})
NEWLOC=$'if (-e '"$TMP/cf/active-b"$') { }\n'
# The installed tool, sourced with root, ownership and the network faked.
tool_wrap() {
  cat > "$TMP/cf/centrifugo-build.sh" <<E
#!/bin/bash
export CENTRIFUGO_BUILD_SOURCE_ONLY=1 CENTRIFUGO_BUILD_ROOT=$TMP/cf CENTRIFUGO_BUILD_UNIT_DIR=$TMP/units CENTRIFUGO_BUILD_ETC=$TMP/cfetc \\
  CENTRIFUGO_BUILD_DEFAULTS=$TMP/default-centrifugo CENTRIFUGO_BUILD_TUNING_FILE=$TMP/none CENTRIFUGO_BUILD_ARCH=amd64 SETUP_BUILD_LOCK_HELD=1 \\
  CENTRIFUGO_BUILD_COMMON=$ROOT/tools/build-common.sh CENTRIFUGO_BUILD_CONF=$ROOT/centrifugo-build.conf
. $ROOT/tools/centrifugo-build.sh
trap - ERR
need_root() { :; }; chown() { :; }; cmd_ensure_user() { :; }
install() { local -a a=(); while (( \$# )); do case \$1 in -o|-g) shift 2 ;; *) a+=("\$1"); shift ;; esac; done; command install "\${a[@]}"; }
cmd_stage() { printf 'centrifugo=%s\narch=amd64\n' "\$CENTRIFUGO_BUILD_WANT" > $TMP/cf/staged.info; echo "Centrifugo \$CENTRIFUGO_BUILD_WANT verified (test) and staged"; }
main "\$@"
E
  chmod 755 "$TMP/cf/centrifugo-build.sh"
}
# A host on 6.10.6 with three open websockets, both units, a current nginx
# configuration, and a board whose add-on publishes to both slots.
fresh() {
  rm -rf -- "${TMP:?}/s" "${TMP:?}/cf" "${TMP:?}/cfetc" "${TMP:?}/cfrun" "${TMP:?}/units" "${TMP:?}/nginx" "${TMP:?}/www" "${TMP:?}/wd"
  rm -f -- "${TMP:?}/default-centrifugo"
  mkdir -p "$CFS"/{up,sick,sock,nostart,enabled} "$TMP"/{cf/bin,cf/logs,cfetc,units,nginx/conf.d,nginx/h5bp/location,nginx/http.d,wd}
  printf '%s' "$KEY" > "$CFS/key"
  centrifugo_slot_use
  mk_bin 6.10.6; mk_bin 6.11.0
  ln -s bin/centrifugo-6.10.6 "$TMP/cf/centrifugo"; printf 'centrifugo=6.10.6\narch=amd64\n' > "$TMP/cf/build.info"
  cp "$ROOT/tools/build-common.sh" "$TMP/cf/"; cp "$ROOT/centrifugo-build.conf" "$TMP/cf/"
  tool_wrap
  printf 'HMAC_SECRET=%s\nAPI_KEY=%s\n' "$SECRET" "$KEY" > "$TMP/cfetc/secrets.env"
  CF_HMAC_SECRET=$SECRET CF_API_KEY=$KEY CF_HMAC_PREVIOUS="" CF_HMAC_PREVIOUS_UNTIL=""
  CF_CTX=optimize; CENTRIFUGO_DOMAINS=site-a.example CENTRIFUGO_PREFIXES=xf CENTRIFUGO_CONNS=10000
  CENTRIFUGO_XF=auto CENTRIFUGO_NGINX=auto CENTRIFUGO_ROTATE="" CENTRIFUGO_TAKEOVER=0 CENTRIFUGO_WANT_VERSION=6.10.6
  CENTRIFUGO_BUILD_PENDING=0 CENTRIFUGO_ORIGINS=(https://site-a.example) CENTRIFUGO_PROBE_HOST=site-a.example
  local b=$TMP/www/site-a.example/public
  mkdir -p "$b/src/addons/USS/Accelerator"; : > "$b/src/XF.php"
  printf '{}\n' > "$b/src/addons/USS/Accelerator/addon.json"; mkdir -p "$b/src/addons/USS/Accelerator/Realtime"
  printf '\tpublic const int REALTIME_SLOTS = 2;\n' > "$b/src/addons/USS/Accelerator/Realtime/Config.php"
  CONF=$b/src/config.php ADDON=$b/src/addons/USS/Accelerator/Realtime/Config.php
  { printf '<?php\n\n'; centrifugo_xf_block_text; } > "$CONF"; touch -d '10 minutes ago' "$CONF"
  printf '%s' "$NEWLOC" > "$TMP/nginx/h5bp/location/xf_centrifugo.conf"; : > "$TMP/nginx/http.d/xf_centrifugo.conf"
  printf '    # BEGIN setup.sh centrifugo\n' > "$TMP/nginx/conf.d/site-a.example.conf"
  centrifugo_render_config > "$TMP/cfetc/config.json"
  centrifugo_build_run info layout >/dev/null 2>&1
  : > "$CFS/up/centrifugo"; printf 's1\ns2\ns3\n' > "$CFS/sock/8000"; : > "$CFS/sock/8002"
  centrifugo_slot_use; : > "$CFS/calls"
  OUT=""
}
centrifugo_build_install_support() { :; }
getent() { return 0; }
nginx_test_tree() { return 0; }
running() { ls -I centrifugo-ports "$CFS/up" | tr '\n' ' '; }
bin_now() { readlink "$TMP/cf/centrifugo"; }
stops() { grep -cE "^(stop|restart) centrifugo(-b)?(\.service)?$" "$CFS/calls"; }
T=$TMP/cf/centrifugo-build.sh

# ------------------------------------------------------------- the units
fresh
ua=$TMP/units/centrifugo.service ub=$TMP/units/centrifugo-b.service
check "units: A starts when the marker is absent, B when it exists, either for setup.sh's check" \
  eq "$(grep -h '^ConditionPathExists' "$ua" "$ub" | sed "s#$TMP##" | tr '\n' ' ')" \
  "ConditionPathExists=|!/cf/active-b ConditionPathExists=|/cfrun/start-a ConditionPathExists=|/cf/active-b ConditionPathExists=|/cfrun/start-b "
check "units: B listens on 8002/8003 and differs from A in nothing else" \
  eq "$(diff "$ua" "$ub" | grep '^[<>]' | grep -vE 'ConditionPathExists|^[<>] Description=')" \
  "> Environment=CENTRIFUGO_HTTP_SERVER_PORT=8002 CENTRIFUGO_HTTP_SERVER_INTERNAL_PORT=8003"
printf '[Service]\n' > "$ub"; centrifugo_build_run info layout >/dev/null 2>&1
check "units: an operator's own centrifugo-b.service is left alone and no switch uses it" \
  bash -c '[[ $(cat "$1") == "[Service]" && $2 == 1 ]]' _ "$ub" "$(centrifugo_switch_ready; echo $?)"

# -------------------------------------------------------- when to switch
ready() { if centrifugo_switch_ready; then printf ready; else printf '%s' "$REPLY"; fi; }
fresh; check "ready: a current host may switch" eq "$(ready)" ready
fresh; : > "$ADDON"
check "ready: not with an add-on that publishes to one slot only" has "$(ready)" "is too old to keep the websockets"
fresh; mkdir -p "$TMP/www/site-b.example/public/src/addons/USS/Accelerator"; : > "$TMP/www/site-b.example/public/src/XF.php"
printf '{ "version_id": 1820070 }\n' > "$TMP/www/site-b.example/public/src/addons/USS/Accelerator/addon.json"; cp -p "$CONF" "$TMP/www/site-b.example/public/src/config.php"
check "ready: one board with an old add-on among several is enough to refuse" has "$(ready)" "site-b.example/public is too old"
fresh; sed -i "s/, 'apis' => .*\]\]/, 'x' => [[]]/" "$CONF"; touch -d '10 minutes ago' "$CONF"
check "ready: not while config.php lists one API" has "$(ready)" "does not list both Centrifugo APIs"
fresh; touch "$CONF"; check "ready: not within 120 s of a config.php change (OPcache)" has "$(ready)" "PHP may still use the old one"
fresh; printf 'old\n' > "$TMP/nginx/h5bp/location/xf_centrifugo.conf"; check "ready: not with an older nginx tree" has "$(ready)" "older than server-configs-nginx 1.7.44"
fresh; printf 'CENTRIFUGO_HTTP_SERVER_PORT=9999\n' > "$TMP/default-centrifugo"; check "ready: not when the operator sets the listeners" has "$(ready)" "sets the listeners itself"
fresh; echo 'LISTEN 0 1 127.0.0.1:8002 0.0.0.0:* users:(("python3",pid=9,fd=3))' > "$CFS/foreign"
check "ready: not while another program holds slot B's port" has "$(ready)" "port 8002 is already in use"
fresh; sed -i "s#'apiUrl' => 'http://127.0.0.1:8001#'apiUrl' => 'http://127.0.0.1:8003#;/setup.sh centrifugo/d" "$CONF"; touch -d '10 minutes ago' "$CONF"
check "ready: an operator's own line with both APIs counts, whichever slot its apiUrl names" eq "$(ready)" ready
fresh; T_CTIME_AGE=30; check "ready: not within 120 s of an add-on update (OPcache)" has "$(ready)" "was updated less than 120 s ago"; T_CTIME_AGE=600
fresh; CF_API_KEY=${KEY//k/z}; check "ready: not when the API key is being rotated (one key per process)" has "$(ready)" "does not list both"
fresh; CENTRIFUGO_XF=off; check "ready: not with xf=off" has "$(ready)" "xf=off"

# ------------------------------------------------------------ the switch
centrifugo_opts_resolve() { :; }
centrifugo_origins_detect() { :; }
centrifugo_nginx_wire() { CENTRIFUGO_WIRED=1; }
conv() { # version -> centrifugo_converge optimize, its output in OUT
  CENTRIFUGO_WANT_VERSION=$1
  centrifugo_converge optimize > "$TMP/out" 2>&1
  RC=$?
  OUT=$(cat "$TMP/out")
}
fresh; conv 6.11.0
check "update: the new version runs in slot B next to the old one; nothing was stopped or restarted" \
  eq "$RC $(running)$(bin_now) $(stops) $(centrifugo_slot)" "0 centrifugo centrifugo-b bin/centrifugo-6.11.0 0 b"
check "update: the report says how many websockets stay where they are" has "$OUT" "centrifugo.service keeps its 3 websockets"
check "update: a timer looks once a minute" bash -c 'grep -q "^systemd-run .*--unit=setup-centrifugo-drain .*--on-calendar" "$1"' _ "$CFS/calls"
check "update: the move signal went to the old slot only, to each board's online_0, without history" \
  eq "$(cat "$CFS/broadcast")|$(grep -c '^8003 .*broadcast' "$CFS/api")" '{"channels":["xf:online_0","xf2:online_0"],"data":{"t":"move","within":600},"skip_history":true}|0'
check "update: nobody is sent to the new process before pages that skipped it have ended (1.22.105)" \
  bash -c 'awk "/^start centrifugo-b/ { s = 1 } s && /^sleep (5[0-9]|60) 0\$/ { ok = 1 } END { exit !ok }" "$1"' _ "$CFS/calls"
check "update: the trial flag is gone; health, unit and ports now name slot B" \
  eq "$(ls "$TMP/cfrun")|$CENTRIFUGO_UNIT|$CENTRIFUGO_HEALTH_URL" "drain|centrifugo-b|http://127.0.0.1:8003/health"
check "update: the API key reached curl on stdin only" bash -c '! grep -qF "$1" "$2"' _ "$KEY" "$CFS/api"
m=$(md5sum < "$CONF"); conv 6.11.0
check "update: a second run during the drain changes nothing" eq "$RC $(running)$(stops) $(md5sum < "$CONF")" "0 centrifugo centrifugo-b 0 $m"
mk_bin 6.12.0; conv 6.12.0
check "update: a further version waits for the drain, named in the report" \
  eq "$(running)$(bin_now) $(grep -c 'update held back (stale: centrifugo 6.11.0 -> 6.12.0).*3 websockets are left' <<<"$OUT")" "centrifugo centrifugo-b bin/centrifugo-6.11.0 1"
CENTRIFUGO_ORIGINS=(https://site-a.example https://www.site-a.example); m=$(md5sum < "$TMP/cfetc/config.json"); conv 6.11.0
check "update: a setting that needs a new process waits for the drain; config.json stays" \
  eq "$(stops) $(md5sum < "$TMP/cfetc/config.json") $(grep -c 'not applied yet' <<<"$OUT")" "0 $m 1"
CENTRIFUGO_ORIGINS=(https://site-a.example); CENTRIFUGO_ROTATE=apikey; conv 6.11.0
check "update: rotate=apikey is refused during a drain, before the secrets change" \
  eq "$RC $(grep -c "^API_KEY=$KEY\$" "$TMP/cfetc/secrets.env")" "1 1"
CENTRIFUGO_ROTATE=""; CENTRIFUGO_PREFIXES=xf,xf2; : > "$CFS/calls"; centrifugo_apply_config >/dev/null 2>&1
check "update: a namespace change reaches both processes by SIGHUP" \
  eq "$(grep -o 'HUP .*' "$CFS/calls" | tr '\n' ' ')" "HUP centrifugo-b.service HUP centrifugo.service "

# back from B to A
fresh; conv 6.11.0; rm -f "$CFS/up/centrifugo" "$TMP/cfrun/drain"; : > "$CFS/sock/8000"; printf 'n1\nn2\n' > "$CFS/sock/8002"; : > "$CFS/calls"
check "update: 'apiUrl', for a board with an older add-on, now names slot B" grep -qF "'apiUrl' => 'http://127.0.0.1:8003/api'" "$CONF"
touch -d '10 minutes ago' "$CONF"; mk_bin 6.12.0; conv 6.12.0
check "update: the next one goes back to slot A, B keeps its websockets" \
  eq "$RC $(running)$(centrifugo_slot) $(stops) $(centrifugo_build_info_get slot "$TMP/cfrun/drain")" "0 centrifugo centrifugo-b a 0 b"

# An earlier step of the same run switched in a subshell: this shell still
# holds the old slot's names.
fresh; ( conv 6.11.0 ); rm -f "$CFS/up/centrifugo" "$TMP/cfrun/drain"; : > "$CFS/calls"; conv 6.11.0
check "update: a second pass in the parent shell finds the slot the first one switched to" \
  eq "$RC $CENTRIFUGO_UNIT $CENTRIFUGO_APPLIED $(grep -c '^start centrifugo$' "$CFS/calls")" "0 centrifugo-b none 0"
fresh; CENTRIFUGO_ORIGINS=(https://www.site-a.example https://site-a.example); CENTRIFUGO_PROBE_HOST=www.site-a.example; : > "$CFS/www-redirects"; conv 6.11.0
check "update: with domain= the first name may redirect; the next one proves the route" eq "$RC $(centrifugo_slot)" "0 b"
fresh; conv 6.11.0; CENTRIFUGO_ROTATE=secret; conv 6.11.0
check "update: rotate=secret is refused during a drain too" eq "$RC $(grep -c "^HMAC_SECRET=$SECRET\$" "$TMP/cfetc/secrets.env")" "1 1"
# The drain ends while this run looks for a new version.
fresh; conv 6.11.0; CENTRIFUGO_ORIGINS=(https://site-a.example https://www.site-a.example); : > "$CFS/calls";
centrifugo_slots_plan; rm -f "$CFS/up/centrifugo" "$TMP/cfrun/drain"; centrifugo_apply_config > "$TMP/out" 2>&1
check "update: a drain that ends during the run never turns a waiting setting into a restart" \
  eq "$(stops) $CENTRIFUGO_APPLIED $(grep -c 'not applied yet' "$TMP/out")" "0 none 1"

# ------------------------------------------------------- failed switches
untouched() { # the old process serves, old binary, no marker, no drain
  eq "$(running)$(bin_now) $(centrifugo_slot) $(ls "$TMP/cfrun" 2>/dev/null | tr '\n' ' ')$(grep -cE '^(stop|restart) centrifugo(\.service)?$' "$CFS/calls") $(grep -c . "$CFS/sock/8000")" \
    "centrifugo bin/centrifugo-6.10.6 a 0 3"
}
fresh; : > "$CFS/nostart/centrifugo-b"; conv 6.11.0
check "failure: the new process does not start: the old one is untouched, the old binary is back" untouched
check "failure: ... and the run reports it" eq "$RC" 1
fresh; : > "$CFS/sick/8003"; conv 6.11.0; check "failure: the new process does not answer /health" untouched
fresh; echo 0.0.0.0 > "$CFS/b-addr"; conv 6.11.0; check "failure: the new process listens beyond loopback" untouched
fresh; : > "$CFS/old-nginx"; conv 6.11.0; check "failure: nginx still sends new connections to the old process" untouched
check "failure: ... named in the report" has "$OUT" "nginx did not send a new connection to centrifugo-b.service"
fresh; CENTRIFUGO_ORIGINS=(https://site-a.example https://www.site-a.example); m=$(md5sum < "$TMP/cfetc/config.json"); : > "$CFS/sick/8003"; conv 6.10.6
check "failure: a changed configuration goes back to the previous file" eq "$(md5sum < "$TMP/cfetc/config.json")" "$m"

# --------------------------------------------------------- holding back
fresh; : > "$ADDON"; conv 6.11.0
check "hold: with an old add-on --optimize keeps the version and every websocket, and says why" \
  eq "$RC $(bin_now) $(stops) $(grep -c 'update held back (stale: centrifugo 6.10.6 -> 6.11.0).*too old' <<<"$OUT")" "0 bin/centrifugo-6.10.6 0 1"
mk_bin 6.11.0; printf 'centrifugo=6.11.0\n' > "$TMP/cf/staged.info"; conv 6.11.0
check "hold: a version an earlier run left staged is not activated either" eq "$(bin_now) $(stops)" "bin/centrifugo-6.10.6 0"
printf 'binary pid=4242\n' > "$TMP/cf/restart-pending"; conv 6.10.6
check "hold: an installed version that still waits for its restart is named, not called current" \
  eq "$(stops) $(grep -c 'waits for a restart, held back' <<<"$OUT")" "0 1"
CENTRIFUGO_CONNS=50000; conv 6.10.6
check "hold: a SIGHUP in such a run does not count as that restart" \
  eq "$CENTRIFUGO_APPLIED $([[ -e $TMP/cf/restart-pending ]] && echo waiting)" "hup waiting"
rm -f "$TMP/cf/restart-pending"; mk_bin 6.11.0; printf 'centrifugo=6.11.0\n' > "$TMP/cf/staged.info"; : > "$CFS/sock/8000"; conv 6.11.0
check "hold: with nobody connected it restarts at once" eq "$(bin_now) $(stops) $(running)" "bin/centrifugo-6.11.0 1 centrifugo "
fresh; : > "$ADDON"; CF_CTX=install; centrifugo_slots_plan
check "hold: an explicit --centrifugo is not held back" eq "$CENTRIFUGO_HOLD$CENTRIFUGO_SWITCH" 00
fresh; printf '# changed\n' >> "$ua"; conv 6.10.6
check "a changed unit text is written but closes no websocket" eq "$(stops) $(grep -c '^# changed' "$ua") $CENTRIFUGO_APPLIED" "0 0 none"
fresh; CENTRIFUGO_CONNS=50000; centrifugo_apply_config >/dev/null 2>&1
check "a changed connection_limit is a SIGHUP" eq "$CENTRIFUGO_APPLIED $(stops)" "hup 0"

# ------------------------------------------------------ interrupted runs
fresh; mkdir -p "$TMP/cfrun"; : > "$TMP/cfrun/start-b"; : > "$CFS/up/centrifugo-b"; centrifugo_slots_repair >/dev/null 2>&1
check "repair: a process started for the check but never switched to is stopped" eq "$(running)$(ls "$TMP/cfrun")" "centrifugo "
fresh; : > "$CFS/up/centrifugo-b"; : > "$TMP/cf/active-b"; centrifugo_slot_use; centrifugo_slots_repair >/dev/null 2>&1
check "repair: a switch without its drain gets one; the old process keeps running" \
  eq "$(running)$(centrifugo_build_info_get slot "$TMP/cfrun/drain")" "centrifugo centrifugo-b a"

fresh; cp "$TMP/cfetc/config.json" "$TMP/cfetc/config.json.prev"; CENTRIFUGO_ORIGINS=(https://site-a.example https://www.site-a.example)
centrifugo_render_config > "$TMP/cfetc/config.json"; mkdir -p "$TMP/cfrun"; : > "$TMP/cfrun/start-b"; : > "$CFS/up/centrifugo-b"; conv 6.10.6
check "repair: a configuration the running process never got is applied by the next run" \
  eq "$RC $CENTRIFUGO_APPLIED $(grep -c www.site-a.example "$TMP/cfetc/config.json") $([[ -e $TMP/cfetc/config.json.prev ]] && echo left)" "0 switch 1 "
fresh; : > "$CFS/up/centrifugo-b"; : > "$TMP/cf/active-b"; centrifugo_slot_use; mkdir -p "$TMP/cfrun"; : > "$TMP/cfrun/start-b"
printf 'binary pid=4242\n' > "$TMP/cf/restart-pending"; cp "$TMP/cfetc/config.json" "$TMP/cfetc/config.json.prev"; centrifugo_slots_repair >/dev/null 2>&1
check "repair: interrupted right after the switch: nothing is pending, the old process is emptied" \
  eq "$(find "$TMP/cf" "$TMP/cfetc" -name restart-pending -o -name '*.prev' | wc -l) $(running)$(centrifugo_build_info_get slot "$TMP/cfrun/drain")" "0 centrifugo centrifugo-b a"

# --------------------------------------------------------- the idle ports
fresh
check "ports: the service runs as its own user and is released for a start only" \
  bash -c 'grep -qx "DynamicUser=yes" "$1" && grep -q "hold-ports.pl .*/active-b$" "$1"' _ "$TMP/units/centrifugo-ports.service"
conv 6.11.0
check "ports: a switch stops it, starts the idle slot, then starts it again" \
  eq "$(grep -E '^(stop|start) centrifugo' "$CFS/calls" | head -n 3 | tr '\n' ' ')" "stop centrifugo-ports.service start centrifugo-b start centrifugo-ports.service "
fresh; echo 'LISTEN 0 1 127.0.0.1:8002 0.0.0.0:* users:(("python3",pid=9,fd=3))' > "$CFS/foreign"; conv 6.10.6; r1=$(grep -c '^start centrifugo-ports' "$CFS/calls"); rm -f "$CFS/foreign"; conv 6.10.6
check "ports: never on a host where another program uses one, also while that program is down" \
  eq "$r1 $(grep -c '^start centrifugo-ports' "$CFS/calls") $(grep -c 'ports-foreign$' "$TMP/units/centrifugo-ports.service")" "0 0 1"
# The real script on free high ports: nobody else gets the idle pair.
sed 's/(8000, 8001) : (8002, 8003)/(38460, 38461) : (38462, 38463)/' "$TMP/cf/hold-ports.pl" > "$TMP/hp.pl"
taken() { perl -MSocket -e 'for (@ARGV) { socket(my $s, PF_INET, SOCK_STREAM, 0); setsockopt($s, SOL_SOCKET, SO_REUSEADDR, 1); print bind($s, pack_sockaddr_in($_, INADDR_ANY)) && listen($s, 1) ? "free " : "held " }' "$@"; }
mkdir -p "$TMP/idle"
rm -f "$TMP/mark"; RUNTIME_DIRECTORY=$TMP/idle perl "$TMP/hp.pl" "$TMP/mark" & hp=$!; /bin/sleep 1.2; r1=$(taken 38460 38461 38462 38463); i1=$(ls "$TMP/idle" | tr '\n' ' ')
r2=$(perl -MSocket -e 'socket(my $s, PF_INET, SOCK_STREAM, 0); print connect($s, pack_sockaddr_in(38463, INADDR_LOOPBACK)) ? "open" : $!'); : > "$TMP/mark"; /bin/sleep 1.5; r3=$(taken 38460 38461 38462 38463); kill "$hp"; wait "$hp" 2>/dev/null
check "ports: the idle pair is held, refuses connections and follows the marker" \
  eq "$r1|$r2|$r3" "free free held held |Connection refused|held held free free "
check "ports: a file names each held port, readable by PHP, and goes with it (1.22.105)" \
  eq "$i1|$(ls "$TMP/idle" | tr '\n' ' ')|$(grep -cx 'RuntimeDirectory=setup-centrifugo-idle\|RuntimeDirectoryMode=0755' "$TMP/units/centrifugo-ports.service")|$CENTRIFUGO_IDLE_DIR" \
  "38462 38463 |38460 38461 |2|/run/setup-centrifugo-idle"
: > "$CFS/calls"; "$T" layout >/dev/null 2>&1; r1=$(grep -c '^try-restart centrifugo-ports' "$CFS/calls"); echo '# old' >> "$TMP/cf/hold-ports.pl"; "$T" layout >/dev/null 2>&1
check "ports: a changed script restarts the service, an unchanged one does not" eq "$r1 $(grep -c '^try-restart centrifugo-ports' "$CFS/calls")" "0 1"

# ------------------------------------------------------------- the drain
drained() { fresh; conv 6.11.0; : > "$CFS/calls"; : > "$CFS/broadcast"; }
st() { centrifugo_build_info_get "$1" "$TMP/cfrun/drain"; }
drained; "$T" drain >/dev/null 2>&1
check "drain: open websockets keep the old process; no second signal within 30 minutes" eq "$(running)$(grep -c . "$CFS/broadcast")" "centrifugo centrifugo-b 0"
sed -i 's/^moved=.*/moved=1/' "$TMP/cfrun/drain"; "$T" drain >/dev/null 2>&1
check "drain: the signal is repeated after 30 minutes" eq "$(grep -c . "$CFS/broadcast")" 1
: > "$CFS/sock/8000"; "$T" drain >/dev/null 2>&1; r1=$(running); "$T" drain >/dev/null 2>&1
check "drain: empty at two looks in a row stops it, the timer and the state" \
  eq "$r1| $(running)$(ls "$TMP/cfrun")$(grep -c '^stop setup-centrifugo-drain.timer' "$CFS/calls")" "centrifugo centrifugo-b | centrifugo-b 1"
drained; : > "$CFS/sock/8000"; "$T" drain >/dev/null 2>&1; echo x > "$CFS/sock/8000"; "$T" drain >/dev/null 2>&1
check "drain: a websocket in between starts the count again" eq "$(running)$(st zero)" "centrifugo centrifugo-b 0"
drained; sed -i 's/^deadline=.*/deadline=1/' "$TMP/cfrun/drain"; "$T" drain >/dev/null 2>&1
check "drain: the deadline stops it with websockets left" eq "$(running)" "centrifugo-b "
drained; sed -i 's/^deadline=.*/deadline=1/' "$TMP/cfrun/drain"; : > "$CFS/sick/8003"; "$T" drain >/dev/null 2>&1
check "drain: never while the active process does not answer, not even after the deadline" eq "$(running)" "centrifugo centrifugo-b "
drained; : > "$CFS/ss-fails"; "$T" drain >/dev/null 2>&1; "$T" drain >/dev/null 2>&1; "$T" drain >/dev/null 2>&1
check "drain: a failing ss is never taken for 'no websockets'" eq "$(running)" "centrifugo centrifugo-b "
rm -f "$CFS/ss-fails"; sed -i 's/^slot=.*/slot=b/;s/^deadline=.*/deadline=1/' "$TMP/cfrun/drain"; "$T" drain >/dev/null 2>&1
check "drain: a state naming the active slot stops nothing" eq "$(running)" "centrifugo centrifugo-b "

# ------------------------------------------- purge, watchdog, nginx, rest
drained; centrifugo_build_purge >/dev/null 2>&1
check "purge: both units, the marker and the drain go" eq "$(ls "$TMP/units")$([[ -e $TMP/cf || -e $TMP/cfrun ]] && echo left)|$CENTRIFUGO_UNIT" "|centrifugo"
fresh
check "watchdog: slot A is watched, B only when it is the active one" \
  eq "$(WD_UNIT_DIRS=$TMP/units wd_units | grep centrifugo) $(: > "$TMP/cf/active-b"; WD_UNIT_DIRS=$TMP/units wd_units | grep centrifugo)" \
  "centrifugo.service centrifugo-b.service"
check "nginx: old workers keep websockets 4 h, 1 h on a small host, 30 s without Centrifugo" \
  eq "$(NGINX_CENTRIFUGO_CONNS=5000 centrifugo_nginx_shutdown_timeout) $(T_MEM=4000; NGINX_CENTRIFUGO_CONNS=2000 centrifugo_nginx_shutdown_timeout) $(NGINX_CENTRIFUGO_CONNS=0 centrifugo_nginx_shutdown_timeout)" "4h 1h 30s"
check "the reserved ports cover both slots" grep -q "3306 6379 8000 8001 8002 8003" "$ROOT/lib/os.sh"

printf '\nTOTAL pass=%d fail=%d\n' "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]]
