# shellcheck shell=bash
# The optional Anubis challenge for uncached PHP pages (1.22.51).
#
#   --nginx anubis=on|off   with an install, --optimize anubis=on|off later;
#   ANUBIS=1 in /etc/default/setup-tuning (SETUP_ANUBIS for one run).
#
# Off by default.  On, every uncached PHP page of a XenForo, WordPress,
# Chevereto or generic PHP site (h5bp/php.conf; 1.22.56) gets Anubis's
# proof-of-work page in its place (429) at once (1.22.63; no per-minute
# counter); solving it sets a signed pass cookie (7 days, bound to the
# address).  Guest-cache hits, static files, WebSockets, loopback, the search
# engines' published crawler ranges, credential POSTs and resource routes
# never see it; AJAX, API routes and form POSTs are limited instead.  The nginx side is
# server-configs-nginx h5bp/anubis (available/ -> enabled/ here); the binary,
# unit, key and crawler list are tools/anubis-build.sh's.  Needs nginx with
# auth_request (recipe 9, 1.22.51).  Anubis down: nginx serves every page
# without the check (fail open).
#
# Precedence: the option, then SETUP_ANUBIS, then the host file; an option
# or SETUP_ANUBIS is recorded in the host file.

ANUBIS_BUILD_ROOT=/usr/local/lib/setup-anubis
ANUBIS_NGINX_DIR=/etc/nginx
# The verdict cache of the nginx tree (proxy_cache_path in
# h5bp/anubis/available/http.conf); nginx creates it, off removes it.
ANUBIS_CACHE_DIR=/home/anubis_cache
# The metrics login (1.22.67): user and password, root only.
ANUBIS_METRICS_CRED=/root/anubis-metrics.txt
# Only the unit tests may point these elsewhere: a stray export in an
# operator shell must never steer the rm -rf of the off path (1.22.52).
if [[ ${SETUP_TEST_SOURCE_ONLY:-0} == 1 ]]; then
  ANUBIS_BUILD_ROOT=${SETUP_TEST_ANUBIS_BUILD_ROOT:-$ANUBIS_BUILD_ROOT}
  ANUBIS_NGINX_DIR=${SETUP_TEST_ANUBIS_NGINX_DIR:-$ANUBIS_NGINX_DIR}
  ANUBIS_CACHE_DIR=${SETUP_TEST_ANUBIS_CACHE_DIR:-$ANUBIS_CACHE_DIR}
  ANUBIS_METRICS_CRED=${SETUP_TEST_ANUBIS_METRICS_CRED:-$ANUBIS_METRICS_CRED}
fi
ANUBIS_BUILD_TOOL=$ANUBIS_BUILD_ROOT/anubis-build.sh
ANUBIS_CLI=""
ANUBIS_PERSIST=0
ANUBIS_INVALID=""
ANUBIS_SUMMARY=""

# 0|1 for VALUE, status 1 when it is not a recognised word: off|no|false|0
# and on|yes|true|1, any case.
anubis_word() {
  case ${1,,} in
    off|no|false|0) printf '0' ;;
    on|yes|true|1) printf '1' ;;
    *) return 1 ;;
  esac
}

anubis_opts_load() {
  local v
  if [[ -n ${SETUP_ANUBIS+x} ]]; then
    if v=$(anubis_word "$SETUP_ANUBIS"); then
      ANUBIS=$v ANUBIS_PERSIST=1
    else
      # shellcheck disable=SC2034 # read by validate_all (lib/validate.sh)
      ANUBIS_INVALID=${SETUP_ANUBIS:-(empty)}
      ANUBIS=0 ANUBIS_PERSIST=0
    fi
    return 0
  fi
  ANUBIS=$(anubis_word "${ANUBIS:-0}") || ANUBIS=0
  return 0
}

# anubis= of --nginx or --optimize (validate_all): wins and is recorded.
anubis_cli_apply() {
  local v
  [[ -n ${ANUBIS_CLI:-} ]] || return 0
  v=$(anubis_word "$ANUBIS_CLI") || die "anubis= accepts on or off (got '${ANUBIS_CLI}')"
  ANUBIS=$v ANUBIS_PERSIST=1
  return 0
}

anubis_unit_is_ours() { [[ -f /etc/systemd/system/anubis.service ]] && grep -qxF '# setup-anubis-unit 1.22' /etc/systemd/system/anubis.service; }
anubis_enabled_files() { compgen -G "${ANUBIS_NGINX_DIR}/h5bp/anubis/enabled/*.conf" >/dev/null; }
# The tool alone counts (1.22.60): an install whose build died left it
# without a unit, and off must still remove it.
anubis_present() { anubis_unit_is_ours || anubis_enabled_files || [[ -e $ANUBIS_BUILD_TOOL ]]; }

# MB the memory plan books for Anubis: its GOMEMLIMIT (RAM/32 clamped to
# 64..512 MiB, the same formula as tools/anubis-build.sh); 0 when off.
anubis_mem_mb() { # [total-MB: the plan's, else /proc/meminfo]
  [[ ${ANUBIS:-0} == 1 ]] || { printf 0; return 0; }
  local m=${1:-}
  [[ $m =~ ^[0-9]+$ ]] || m=$(awk '/^MemTotal:/ { print int($2 / 1024); exit }' /proc/meminfo 2>/dev/null || echo 0)
  m=$(( m / 32 ))
  (( m < 64 )) && m=64; (( m > 512 )) && m=512
  printf '%s' "$m"
}

# The tool, build-common and the pinned conf into ROOT, only when changed.
anubis_install_support() {
  local f
  for f in tools/anubis-build.sh tools/build-common.sh anubis-build.conf; do
    [[ -f ${SCRIPT_DIR}/$f ]] || { warn "Anubis: ${f} is missing from this checkout"; return 1; }
  done
  install -d -m 755 "$ANUBIS_BUILD_ROOT"
  cmp -s "${SCRIPT_DIR}/tools/build-common.sh" "$ANUBIS_BUILD_ROOT/build-common.sh" \
    || install -m 644 "${SCRIPT_DIR}/tools/build-common.sh" "$ANUBIS_BUILD_ROOT/build-common.sh"
  cmp -s "${SCRIPT_DIR}/anubis-build.conf" "$ANUBIS_BUILD_ROOT/anubis-build.conf" \
    || install -m 644 "${SCRIPT_DIR}/anubis-build.conf" "$ANUBIS_BUILD_ROOT/anubis-build.conf"
  cmp -s "${SCRIPT_DIR}/tools/anubis-build.sh" "$ANUBIS_BUILD_TOOL" \
    || install -m 755 "${SCRIPT_DIR}/tools/anubis-build.sh" "$ANUBIS_BUILD_TOOL"
}

# An enabled gate follows the tree it was just synced with (1.22.52): the
# rsync of the nginx tree leaves enabled/ alone, so a host kept the old
# copies while the tree's own files (h5bp/anubis/locations.conf) already
# used the new ones' zones, and `nginx -t` refused the whole new tree
# ("zero size shared memory zone").  Runs before that test; a gate that is
# off (no enabled/ files) stays off, and anubis_apply converges later.
anubis_includes_refresh() { # NGINX_DIR
  local d=$1/h5bp/anubis f
  [[ -d $d/available ]] || return 0
  compgen -G "$d/enabled/*.conf" >/dev/null || return 0
  for f in "$d"/available/*.conf; do
    [[ -f $f ]] || continue
    # A file of the other applications is added by anubis_apply, after its
    # checks (1.22.56); here only the copies already enabled follow the tree.
    [[ -f $d/enabled/${f##*/} ]] || anubis_xf_file "${f##*/}" || continue
    cmp -s "$f" "$d/enabled/${f##*/}" || install -m 644 "$f" "$d/enabled/${f##*/}"
  done
  for f in "$d"/enabled/*.conf; do
    [[ -f $d/available/${f##*/} ]] || rm -f "$f"
  done
  return 0
}

# The XenForo-only set (1.22.56): the http-level file and XenForo's gate.
# Every other available file belongs to the WordPress, Chevereto and generic
# PHP gate (server.conf and the *_page_limit.conf counters).
anubis_xf_file() { [[ $1 == http*.conf || $1 == xf_*.conf ]]; }

# The vhosts (conf.d/*.conf) that include a WordPress, Chevereto or generic
# PHP file but no h5bp/basic.conf or basic_headers.conf, which carry the
# shared gate (server.conf): their counter would raise a status no location
# maps.  An XenForo vhost that nests h5bp/php.conf is one.
anubis_vhosts_unhooked() {
  local f body
  for f in "${ANUBIS_NGINX_DIR}"/conf.d/*.conf; do
    [[ -f $f ]] || continue
    body=$(sed -e 's/#.*//' "$f")
    grep -qE 'include[[:space:]]+h5bp/php(_wp|_chev|_chev_cache)?\.conf[[:space:]]*;' <<<"$body" || continue
    grep -qE 'include[[:space:]]+h5bp/basic(_headers)?\.conf[[:space:]]*;' <<<"$body" && continue
    printf '%s\n' "${f##*/}"
  done
  return 0
}

# 0 when enabled/ changed.  all: every available/*.conf copied; xf: only the
# XenForo set.  Nothing else is kept.
anubis_includes_sync() { # on|off [all|xf]
  local d=${ANUBIS_NGINX_DIR}/h5bp/anubis f changed=1 base scope=${2:-all}
  if [[ $1 == off ]]; then
    anubis_enabled_files || return 1
    rm -f "$d"/enabled/*.conf; return 0
  fi
  install -d -m 755 "$d/enabled"
  for f in "$d"/available/*.conf; do
    [[ -f $f ]] || continue
    base=${f##*/}
    [[ $scope == all ]] || anubis_xf_file "$base" || continue
    if ! cmp -s "$f" "$d/enabled/$base"; then install -m 644 "$f" "$d/enabled/$base"; changed=0; fi
  done
  for f in "$d"/enabled/*.conf; do
    [[ -f $f ]] || continue
    if [[ -f $d/available/${f##*/} ]]; then
      [[ $scope == all ]] || anubis_xf_file "${f##*/}" && continue
    fi
    rm -f "$f"; changed=0
  done
  return "$changed"
}

anubis_reload_nginx() { # report-fn
  local out=$1 bin=${NGINX_BIN:-/usr/local/sbin/nginx} log
  log=$(tmp_file)
  if ! "$bin" -t >"$log" 2>&1; then
    "$out" "Anubis: nginx -t failed: $(tail -n 3 "$log" | tr '\n' ' ')"
    return 1
  fi
  if systemctl is-active --quiet nginx; then
    systemctl reload nginx || { "$out" "Anubis: nginx reload failed"; return 1; }
  fi
  return 0
}

# 1.22.64: the public names of the gated vhosts, one per line: every
# server_name of a conf.d vhost that includes a gated PHP file (XenForo's
# only when SCOPE is xf).  Wildcards, regexes, bare words, IP literals and
# the reserved test domains are left out: they have no public path to test.
anubis_gated_names() { # all|xf
  local f body re='include[[:space:]]+h5bp/php_xf\.conf[[:space:]]*;'
  [[ $1 == xf ]] || re='include[[:space:]]+h5bp/php(_xf|_wp|_chev|_chev_cache)?\.conf[[:space:]]*;'
  for f in "${ANUBIS_NGINX_DIR}"/conf.d/*.conf; do
    [[ -f $f ]] || continue
    body=$(sed -e 's/#.*//' "$f")
    grep -qE "$re" <<<"$body" || continue
    tr '\n' ' ' <<<"$body" | grep -oE '(^|[;{[:space:]])server_name[[:space:]][^;]*' \
      | sed -E 's/^[;{[:space:]]*server_name[[:space:]]+//' | tr -s ' \t' '\n'
  done | tr 'A-Z' 'a-z' | grep -E '^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$' \
    | grep -vE '^[0-9.]+$|(^|\.)(localhost|local|test|example|invalid|internal|lan|home\.arpa)$|^example\.(com|net|org)$' \
    | sort -u || true
  return 0
}

# One probe of NAME through its public path (DNS, any CDN and proxies in
# front): ok (the probe's cookie arrived), dropped (its marker without the
# cookie: whatever is in front would drop the pass cookie too), challenged
# (Cloudflare challenged this server's own request), local (the name
# resolves here to loopback or to one of this server's own addresses, e.g.
# an /etc/hosts pin, so nothing in front is tested) or none (no answer from
# the probe: no gate on that name, DNS not here yet).
anubis_cdn_probe() { # NAME
  local n=$1 h addrs own
  addrs=$(anubis_resolve "$n" | awk '{print $1}' | sort -u) || true
  [[ -n $addrs ]] || { printf 'none\n'; return 0; }
  own=$(anubis_own_addrs)
  if grep -qE '^127\.' <<<"$addrs" || grep -qxF -f <(printf '%s\n' "$own") <<<"$addrs"; then
    printf 'local\n'; return 0
  fi
  h=$(curl -sS --proto '=https' --connect-timeout 4 --max-time 8 -o /dev/null -D - \
        -A 'ubuntu-setup-script anubis-cdn-check' \
        "https://${n}/.within.website/x/cmd/anubis/api/uss-cdn-probe?r=${RANDOM}${RANDOM}" 2>/dev/null | tr -d '\r') || true
  if grep -qiE '^x-uss-cdn-probe:' <<<"$h"; then
    if grep -qiE '^set-cookie:[[:space:]]*uss_cdn_probe=' <<<"$h"; then printf 'ok\n'; else printf 'dropped\n'; fi
  elif grep -qiE '^cf-mitigated:[[:space:]]*challenge' <<<"$h"; then
    printf 'challenged\n'
  else
    printf 'none\n'
  fi
}

# NAME's addresses as getent ahosts lists them (5 s at most: a broken
# resolver must not hold the run).
anubis_resolve() { # NAME
  timeout 5 getent ahosts "$1" 2>/dev/null || true
}

# This server's own addresses, one per line: loopback and every interface
# address (no prefix length).
anubis_own_addrs() {
  printf '127.0.0.1\n::1\n'
  ip -o addr show 2>/dev/null | awk '{ sub(/\/.*/, "", $4); print $4 }'
  return 0
}

# A reload returns once nginx has the signal; the old workers keep serving
# until the master has read the new tree, and they have no probe location on
# a first enable.  Wait (up to 10 s) until NAME's probe answers over
# loopback.  Returns 1 when nginx answered without it all that time (the
# check cannot run yet); a name not served on loopback at all waits 2 s.
anubis_cdn_wait() { # NAME
  local n=$1 i h answered=0 a
  for (( i = 0; i < 40; i++ )); do
    for a in 127.0.0.1 '[::1]'; do
      h=$(curl -sSk --max-time 2 -o /dev/null -D - --resolve "${n}:443:${a}" \
            "https://${n}/.within.website/x/cmd/anubis/api/uss-cdn-probe" 2>/dev/null | tr -d '\r') || true
      [[ -n $h ]] || continue
      answered=1
      grep -qiE '^x-uss-cdn-probe:' <<<"$h" && return 0
    done
    (( answered )) || { sleep 2; return 0; }
    sleep 0.25
  done
  return 1
}

# Probe every gated name (the gate must be on: the probe is its location).
# Sets ANUBIS_CDN_DROPPED, ANUBIS_CDN_CHALLENGED, ANUBIS_CDN_OK and
# ANUBIS_CDN_LOCAL (space-separated names), ANUBIS_CDN_SKIPPED (names past
# the first 16) and ANUBIS_CDN_NOTREADY (1: nginx never served the probe).
anubis_cdn_check() { # all|xf
  local n r i=0 names
  ANUBIS_CDN_DROPPED="" ANUBIS_CDN_CHALLENGED="" ANUBIS_CDN_OK="" ANUBIS_CDN_LOCAL="" ANUBIS_CDN_SKIPPED=0 ANUBIS_CDN_NOTREADY=0
  names=$(anubis_gated_names "$1")
  [[ -n $names ]] || return 0
  if ! anubis_cdn_wait "$(head -n 1 <<<"$names")"; then ANUBIS_CDN_NOTREADY=1; return 0; fi
  while IFS= read -r n; do
    [[ -n $n ]] || continue
    if (( ++i > 16 )); then ANUBIS_CDN_SKIPPED=$((ANUBIS_CDN_SKIPPED + 1)); continue; fi
    r=$(anubis_cdn_probe "$n")
    case $r in
      dropped) ANUBIS_CDN_DROPPED+="$n " ;;
      challenged) ANUBIS_CDN_CHALLENGED+="$n " ;;
      ok) ANUBIS_CDN_OK+="$n " ;;
      local) ANUBIS_CDN_LOCAL+="$n " ;;
    esac
  done <<<"$names"
  ANUBIS_CDN_DROPPED=${ANUBIS_CDN_DROPPED% } ANUBIS_CDN_CHALLENGED=${ANUBIS_CDN_CHALLENGED% } ANUBIS_CDN_OK=${ANUBIS_CDN_OK% } ANUBIS_CDN_LOCAL=${ANUBIS_CDN_LOCAL% }
  return 0
}

# The rule that fixes a dropped pass cookie, for the report.
ANUBIS_CDN_RULE='a Cloudflare Cache Rule "URI Path starts with /.within.website/x/cmd/anubis/api/" set to Bypass cache'

# Anubis's Prometheus metrics (1.22.67): the unit serves them on
# /run/anubis/metrics.sock (tools/anubis-build.sh) and every gated site
# answers GET /setup-anubis-metrics behind basic auth (server-configs-nginx
# h5bp/anubis/locations.conf).  The password is made once and kept: a
# root-only credentials file holds it, the nginx password file only its
# SHA-512 crypt hash (0640 root:<worker group>, nginx_secure_auth_files).
anubis_metrics_cred_file() { printf '%s' "$ANUBIS_METRICS_CRED"; }
anubis_metrics_htpasswd() { printf '%s' "${ANUBIS_NGINX_DIR}/htpasswd/anubis-metrics"; }
anubis_metrics_auth_ensure() {
  local cred htp pw hash group tmp
  cred=$(anubis_metrics_cred_file); htp=$(anubis_metrics_htpasswd)
  pw=""
  # A missing file is the first run, not an error (callers may run errexit).
  if [[ -f $cred && ! -L $cred ]]; then pw=$(sed -n 's/^password=//p' "$cred" | head -n 1 || true); fi
  if [[ ! $pw =~ ^[A-Za-z0-9]{20,}$ ]]; then
    pw=$(openssl rand -base64 48 2>/dev/null | tr -dc 'A-Za-z0-9' | cut -c1-24 || true)
    [[ ${#pw} -eq 24 ]] || { warn "Anubis metrics: could not make a password (openssl)"; return 1; }
    rm -f -- "$cred"
    if ! ( umask 077
           printf '%s\n' "# Anubis metrics (setup.sh): GET https://<gated site>/setup-anubis-metrics" \
             "user=metrics" "password=${pw}" > "$cred.new" && mv -f "$cred.new" "$cred" ); then
      rm -f -- "$cred.new"; warn "Anubis metrics: could not write $cred"; return 1
    fi
  fi
  chmod 600 "$cred" || return 1
  # Kept when it already holds this password (same salt, same hash).
  local cur="" salt=""
  [[ -f $htp ]] && cur=$(sed -n 's/^metrics://p' "$htp" | head -n 1)
  salt=$(sed -n 's/^\$6\$\([^$]*\)\$.*/\1/p' <<< "$cur")
  if [[ -n $salt && $(printf '%s' "$pw" | openssl passwd -6 -salt "$salt" -stdin 2>/dev/null) == "$cur" ]]; then
    return 0
  fi
  hash=$(printf '%s' "$pw" | openssl passwd -6 -stdin 2>/dev/null) || { warn "Anubis metrics: openssl passwd failed"; return 1; }
  [[ $hash == \$6\$* ]] || { warn "Anubis metrics: unexpected password hash"; return 1; }
  group=$(nginx_auth_group "$ANUBIS_NGINX_DIR" 2>/dev/null || echo www-data)
  install -d -m 755 "${htp%/*}" || return 1
  tmp=$(mktemp "${htp}.XXXXXX") || return 1
  # Every step checked: a short write (full disk) or a file nginx's workers
  # cannot read must never replace a working password file.
  if printf 'metrics:%s\n' "$hash" > "$tmp" && chown "root:${group}" "$tmp" \
     && chmod 640 "$tmp" && mv -f "$tmp" "$htp"; then
    return 0
  fi
  rm -f -- "$tmp"
  warn "Anubis metrics: could not write $htp"
  return 1
}
anubis_metrics_auth_remove() { rm -f -- "$(anubis_metrics_htpasswd)" "$(anubis_metrics_cred_file)"; }

# Converge the host to ANUBIS.  REPORT is a function taking one line (info,
# opt_report_live).  A failure leaves the gate off and nginx serving.
anubis_apply() { # report-fn
  local out=${1:-info} bin=${NGINX_BIN:-/usr/local/sbin/nginx} rc=0
  if (( ANUBIS_PERSIST )); then persist_tuning_var ANUBIS "${ANUBIS:-0}"; fi
  if [[ ${ANUBIS:-0} != 1 ]]; then
    anubis_present || { ANUBIS_SUMMARY="off"; return 0; }
    if anubis_includes_sync off; then anubis_reload_nginx "$out" || rc=1; fi
    [[ -x $ANUBIS_BUILD_TOOL ]] && bash "$ANUBIS_BUILD_TOOL" remove >/dev/null 2>&1 || true
    if (( rc == 0 )); then rm -rf -- "$ANUBIS_CACHE_DIR"; anubis_metrics_auth_remove; fi
    ANUBIS_SUMMARY="off (gate, unit, binary, key, verdict cache and metrics login removed)"
    "$out" "Anubis: ${ANUBIS_SUMMARY}"
    return "$rc"
  fi
  if [[ ! -d ${ANUBIS_NGINX_DIR}/h5bp/anubis/available ]]; then
    ANUBIS_SUMMARY="**FAILED**: the nginx tree has no h5bp/anubis (server-configs-nginx 1.7.10 or newer)"
    "$out" "Anubis: ${ANUBIS_SUMMARY}"; return 1
  fi
  if ! "$bin" -V 2>&1 | grep -q -- '--with-http_auth_request_module'; then
    ANUBIS_SUMMARY="**FAILED**: this nginx has no auth_request (rebuilt with recipe 9 by --optimize)"
    "$out" "Anubis: ${ANUBIS_SUMMARY}"; return 1
  fi
  anubis_install_support || return 1
  if ! bash "$ANUBIS_BUILD_TOOL" ensure; then
    ANUBIS_SUMMARY="**FAILED**: build or start (log above); the gate stays off"
    anubis_includes_sync off && anubis_reload_nginx "$out" || true
    "$out" "Anubis: ${ANUBIS_SUMMARY}"; return 1
  fi
  # Before the gate's includes reach nginx: its metrics location reads the
  # password file per request.  Without it the page refuses every login
  # (403): it fails closed.
  local metrics
  metrics="; metrics: GET /setup-anubis-metrics on a gated site (user and password in $(anubis_metrics_cred_file))"
  anubis_metrics_auth_ensure || metrics="; **metrics login not created** (log above): /setup-anubis-metrics refuses every login (403)"
  local geo=${ANUBIS_NGINX_DIR}/h5bp/anubis/seo-bots.geo g0 g1
  g0=$(cksum 2>/dev/null < "$geo" || true)
  ANUBIS_SEO_NO_RELOAD=1 bash "$ANUBIS_BUILD_TOOL" seo || true
  g1=$(cksum 2>/dev/null < "$geo" || true)
  # WordPress, Chevereto and generic PHP sites are gated too (1.22.56),
  # unless a vhost would raise a gate status without the shared gate, or
  # nginx rejects it (a basic*.conf next to XenForo's own gate repeats its
  # locations): then XenForo alone, as before.
  local scope=all why="" unhooked
  unhooked=$(anubis_vhosts_unhooked | tr '\n' ' ')
  if [[ -n $unhooked ]]; then
    scope=xf why="${unhooked% } include a PHP file without h5bp/basic*.conf"
  fi
  if anubis_includes_sync on "$scope" || [[ $g0 != "$g1" ]]; then
    if ! anubis_reload_nginx "$out"; then
      if [[ $scope == all ]] && anubis_includes_sync on xf && anubis_reload_nginx "$out"; then
        scope=xf why="nginx rejected the gate for the other sites"
      else
        anubis_includes_sync off && anubis_reload_nginx "$out" || true
        ANUBIS_SUMMARY="**FAILED**: nginx rejected the gate; it stays off"
        "$out" "Anubis: ${ANUBIS_SUMMARY}"; return 1
      fi
    fi
  fi
  # 1.22.64: a CDN that drops the pass cookie makes every visitor loop on
  # the challenge, so the gate goes off again (unit kept, ANUBIS=1 kept: the
  # next run checks again).  Not a failure of the run: --optimize would roll
  # /etc/nginx back to its snapshot, the old gate included.
  anubis_cdn_check "$scope"
  if [[ -n $ANUBIS_CDN_DROPPED ]]; then
    anubis_includes_sync off && anubis_reload_nginx "$out" || true
    ANUBIS_SUMMARY="**off: the CDN in front of ${ANUBIS_CDN_DROPPED} drops the pass cookie** (a cache rule stores the challenge's redirect), so every visitor would loop on the challenge; add ${ANUBIS_CDN_RULE}, then run --optimize again"
    "$out" "Anubis: ${ANUBIS_SUMMARY}"
    return 0
  fi
  local apps="XenForo, WordPress, Chevereto and PHP sites" cdn=""
  [[ $scope == all ]] || apps="XenForo only: $why"
  [[ -z $ANUBIS_CDN_OK ]] || cdn+="; CDN check passed: ${ANUBIS_CDN_OK}"
  [[ -z $ANUBIS_CDN_CHALLENGED ]] || cdn+="; **CDN check not possible for ${ANUBIS_CDN_CHALLENGED}** (Cloudflare challenged this server): make sure of ${ANUBIS_CDN_RULE}, or the pass cookie may be dropped"
  [[ -z $ANUBIS_CDN_LOCAL ]] || cdn+="; CDN not checked for ${ANUBIS_CDN_LOCAL}: the name resolves to this server here (an /etc/hosts entry?)"
  (( ANUBIS_CDN_NOTREADY == 0 )) || cdn+="; **CDN check not run**: nginx did not serve the new configuration within 10 s; run --optimize again to check"
  (( ANUBIS_CDN_SKIPPED == 0 )) || cdn+="; ${ANUBIS_CDN_SKIPPED} more names not checked (16 per run)"
  ANUBIS_SUMMARY="on ($apps): $(bash "$ANUBIS_BUILD_TOOL" status 2>/dev/null)${cdn}${metrics}"
  "$out" "Anubis: ${ANUBIS_SUMMARY}"
  return 0
}

# --purge nginx: the gate goes with nginx.
anubis_purge() {
  [[ -x $ANUBIS_BUILD_TOOL ]] && bash "$ANUBIS_BUILD_TOOL" remove || true
  rm -rf "${ANUBIS_NGINX_DIR}/h5bp/anubis/enabled" "${ANUBIS_NGINX_DIR}/h5bp/anubis/seo-bots.geo" "$ANUBIS_CACHE_DIR"
  anubis_metrics_auth_remove
}

# The dry-run plan line.
anubis_plan_text() {
  if [[ ${ANUBIS:-0} == 1 ]]; then
    printf 'Anubis challenge on (uncached PHP pages of XenForo, WordPress, Chevereto and generic PHP sites, challenged on the first uncached page; compiled on this host with a temporary Go toolchain)'
  elif anubis_present; then
    printf 'Anubis challenge off (gate, unit and binary removed)'
  else
    printf 'Anubis challenge off'
  fi
}
