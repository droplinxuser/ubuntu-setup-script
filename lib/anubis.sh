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
# Precedence like AUTO_UPDATES: the option, then SETUP_ANUBIS, then the host
# file; an option or SETUP_ANUBIS is recorded in the host file.

ANUBIS_BUILD_ROOT=/usr/local/lib/setup-anubis
ANUBIS_NGINX_DIR=/etc/nginx
# The verdict cache of the nginx tree (proxy_cache_path in
# h5bp/anubis/available/http.conf); nginx creates it, off removes it.
ANUBIS_CACHE_DIR=/home/anubis_cache
# Only the unit tests may point these elsewhere: a stray export in an
# operator shell must never steer the rm -rf of the off path (1.22.52).
if [[ ${SETUP_TEST_SOURCE_ONLY:-0} == 1 ]]; then
  ANUBIS_BUILD_ROOT=${SETUP_TEST_ANUBIS_BUILD_ROOT:-$ANUBIS_BUILD_ROOT}
  ANUBIS_NGINX_DIR=${SETUP_TEST_ANUBIS_NGINX_DIR:-$ANUBIS_NGINX_DIR}
  ANUBIS_CACHE_DIR=${SETUP_TEST_ANUBIS_CACHE_DIR:-$ANUBIS_CACHE_DIR}
fi
ANUBIS_BUILD_TOOL=$ANUBIS_BUILD_ROOT/anubis-build.sh
ANUBIS_CLI=""
ANUBIS_PERSIST=0
ANUBIS_INVALID=""
ANUBIS_SUMMARY=""

anubis_opts_load() {
  local v
  if [[ -n ${SETUP_ANUBIS+x} ]]; then
    if v=$(auto_updates_word "$SETUP_ANUBIS"); then
      ANUBIS=$v ANUBIS_PERSIST=1
    else
      # shellcheck disable=SC2034 # read by validate_all (lib/validate.sh)
      ANUBIS_INVALID=${SETUP_ANUBIS:-(empty)}
      ANUBIS=0 ANUBIS_PERSIST=0
    fi
    return 0
  fi
  ANUBIS=$(auto_updates_word "${ANUBIS:-0}") || ANUBIS=0
  return 0
}

# anubis= of --nginx or --optimize (validate_all): wins and is recorded.
anubis_cli_apply() {
  local v
  [[ -n ${ANUBIS_CLI:-} ]] || return 0
  v=$(auto_updates_word "$ANUBIS_CLI") || die "anubis= accepts on or off (got '${ANUBIS_CLI}')"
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

# Converge the host to ANUBIS.  REPORT is a function taking one line (info,
# opt_report_live).  A failure leaves the gate off and nginx serving.
anubis_apply() { # report-fn
  local out=${1:-info} bin=${NGINX_BIN:-/usr/local/sbin/nginx} rc=0
  if (( ANUBIS_PERSIST )); then persist_tuning_var ANUBIS "${ANUBIS:-0}"; fi
  if [[ ${ANUBIS:-0} != 1 ]]; then
    anubis_present || { ANUBIS_SUMMARY="off"; return 0; }
    if anubis_includes_sync off; then anubis_reload_nginx "$out" || rc=1; fi
    [[ -x $ANUBIS_BUILD_TOOL ]] && bash "$ANUBIS_BUILD_TOOL" remove >/dev/null 2>&1 || true
    if (( rc == 0 )); then rm -rf -- "$ANUBIS_CACHE_DIR"; fi
    ANUBIS_SUMMARY="off (gate, unit, binary, key and verdict cache removed)"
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
  local apps="XenForo, WordPress, Chevereto and PHP sites"
  [[ $scope == all ]] || apps="XenForo only: $why"
  ANUBIS_SUMMARY="on ($apps): $(bash "$ANUBIS_BUILD_TOOL" status 2>/dev/null)"
  "$out" "Anubis: ${ANUBIS_SUMMARY}"
  return 0
}

# --purge nginx: the gate goes with nginx.
anubis_purge() {
  [[ -x $ANUBIS_BUILD_TOOL ]] && bash "$ANUBIS_BUILD_TOOL" remove || true
  rm -rf "${ANUBIS_NGINX_DIR}/h5bp/anubis/enabled" "${ANUBIS_NGINX_DIR}/h5bp/anubis/seo-bots.geo" "$ANUBIS_CACHE_DIR"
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
