#!/usr/bin/env bash
# Anubis for the optional nginx challenge gate (setup.sh --nginx anubis=on,
# --optimize anubis=on; 1.22.51).  An uncached PHP page without a pass cookie
# gets Anubis's proof-of-work page instead (1.22.63; nginx side:
# server-configs-nginx h5bp/anubis).  This tool compiles, installs and runs
# the binary and keeps the search-engine crawler list nginx exempts.
#
# Layout (ROOT = /usr/local/lib/setup-anubis):
#   ROOT/bin/anubis-<commit12>-<level>   the compiled binaries (active + previous)
#   ROOT/anubis -> bin/...               what the unit runs
#   ROOT/build.info                      commit, Go, GOAMD64 level, binary hash
#   ROOT/anubis-build.conf               the pinned fork commit and Go toolchain
#   /etc/anubis/ed25519.key              the pass-cookie signing key (root:anubis 0640)
#   /etc/systemd/system/anubis.service   our unit (marker line)
#   /run/anubis/anubis.sock              0660 in an anubis 0750 directory; www-data
#                                        is in group anubis (nginx only)
#   /run/anubis/metrics.sock             Prometheus metrics, same mode (1.22.67)
#   /var/lib/anubis/metrics.prom         the metrics totals, kept across restarts
#                                        (anubis 0700/0600; 1.22.96)
#   NGINX/h5bp/anubis/seo-bots.geo       search-engine crawler ranges (each --optimize)
#   /var/cache/setup-anubis/seo/         the last good list of each engine
#
# Build: the fork's archive and a Go toolchain, both pinned by SHA-256, into a
# work directory that is removed afterwards (toolchain, module cache and
# sources included); only the binary stays.  Static (CGO off), -trimpath,
# stripped, for the GOAMD64 level this CPU supports (v3 with AVX2/BMI2/FMA,
# else v2 or v1; arm64: baseline).  A host moved to a CPU without that level
# rebuilds on the next setup.sh --optimize (`ensure`; 1.22.73: nothing rebuilds
# it on a schedule); until then Anubis does not start and nginx serves every
# page without the check (the gate fails open).
#
# Runtime (the unit, from the hardware): GOMAXPROCS half the CPUs (1..4),
# GOMEMLIMIT RAM/32 (64..512 MiB, a soft limit), GOGC 200, MemoryMax twice
# GOMEMLIMIT; no network access at all (AF_UNIX only).
#
# Usage (root):
#   anubis-build.sh ensure        build when stale, unit, key, start, health
#   anubis-build.sh build         compile the pinned commit (not activated)
#   anubis-build.sh check         0 current, 10 stale (missing, commit, level)
#   anubis-build.sh seo           refresh the crawler geo list (reload nginx
#                                 when it changed and nginx -t passes)
#   anubis-build.sh remove        stop and remove everything this tool made
#   anubis-build.sh status | unit-text | mem-mb | level
set -Eeuo pipefail
export LC_ALL=C

ROOT=${ANUBIS_BUILD_ROOT:-/usr/local/lib/setup-anubis}
BIN=$ROOT/bin
CURRENT=$ROOT/anubis
INFO=$ROOT/build.info
CONF=${ANUBIS_BUILD_CONF:-$ROOT/anubis-build.conf}
SRC_CACHE=${ANUBIS_BUILD_CACHE:-/var/cache/setup-anubis}
ETC_DIR=${ANUBIS_BUILD_ETC:-/etc/anubis}
KEY_FILE=$ETC_DIR/ed25519.key
UNIT_DIR=${ANUBIS_BUILD_UNIT_DIR:-/etc/systemd/system}
UNIT=anubis
UNIT_FILE=$UNIT_DIR/$UNIT.service
RUN_DIR=/run/anubis
SOCK=$RUN_DIR/anubis.sock
METRICS_SOCK=${ANUBIS_BUILD_METRICS_SOCK:-$RUN_DIR/metrics.sock}
STATE_DIR=${ANUBIS_BUILD_STATE_DIR:-/var/lib/anubis}
STATE_FILE=$STATE_DIR/metrics.prom
SINCE=anubis_metrics_since_timestamp_seconds
UNIT_LINKS=${ANUBIS_BUILD_UNIT_LINKS:-/run/systemd/units}
NGINX_DIR=${ANUBIS_BUILD_NGINX:-/etc/nginx}
NGINX_BIN=${ANUBIS_BUILD_NGINX_BIN:-/usr/local/sbin/nginx}
GEO_FILE=$NGINX_DIR/h5bp/anubis/seo-bots.geo
WEB_USER=${ANUBIS_BUILD_WEB_USER:-www-data}
UNIT_MARKER='# setup-anubis-unit 1.22'
LOG_TAG=setup-anubis-build
SELF=$(readlink -f "${BASH_SOURCE[0]}")
BUILD_COMMON=${ANUBIS_BUILD_COMMON:-$(dirname "$SELF")/build-common.sh}
# shellcheck source=tools/build-common.sh
. "$BUILD_COMMON"
# shellcheck disable=SC2034 # read by build-common
COMPONENTS=(anubis)
# shellcheck disable=SC2034
declare -A VERS=()

# The engines' own published crawler ranges (one JSON format: prefixes[] of
# ipv4Prefix / ipv6Prefix).  Name|URL; a list that fails keeps its last good
# copy, so one unreachable engine never drops the others.
SEO_SOURCES=(
  "google|https://developers.google.com/static/search/apis/ipranges/googlebot.json"
  "google-special|https://developers.google.com/static/search/apis/ipranges/special-crawlers.json"
  "bing|https://www.bing.com/toolbox/bingbot.json"
  "apple|https://search.developer.apple.com/applebot.json"
  "duckduckgo|https://duckduckgo.com/duckduckbot.json"
)

cfg() { # KEY: the value from CONF (never sourced)
  local v
  v=$(awk -F= -v k="$1" '{ sub(/\r$/, "") } $1 == k { v = substr($0, length(k) + 2) } END { print v }' "$CONF" 2>/dev/null || true)
  printf '%s' "${v//[\"\' ]/}"
}
info_val() { [[ -f $INFO ]] && awk -F= -v k="$1" '$1 == k { print substr($0, length(k) + 2); exit }' "$INFO"; return 0; }
unit_is_ours() { [[ -f $UNIT_FILE ]] && grep -qxF "$UNIT_MARKER" "$UNIT_FILE"; }
arch() {
  local a
  a=${ANUBIS_BUILD_ARCH:-$(dpkg --print-architecture 2>/dev/null || uname -m)}
  case $a in amd64|x86_64) printf amd64 ;; arm64|aarch64) printf arm64 ;; *) die "Anubis: unsupported architecture '$a' (amd64 or arm64)" ;; esac
}

# The highest GOAMD64 level every flag of which this CPU lists (v4 is never
# chosen: Go gains nothing measurable from AVX-512 here).  arm64: "-".
cpu_level() {
  [[ $(arch) == amd64 ]] || { printf -- '-'; return 0; }
  local f
  for f in avx avx2 bmi1 bmi2 f16c fma abm movbe xsave; do cpu_has_flag "$f" || { cpu_level_v2; return 0; }; done
  printf v3
}
cpu_level_v2() {
  local f
  for f in cx16 lahf_lm popcnt pni sse4_1 sse4_2 ssse3; do cpu_has_flag "$f" || { printf v1; return 0; }; done
  printf v2
}
level_rank() { case $1 in v3) echo 3 ;; v2) echo 2 ;; *) echo 1 ;; esac; }

# ------------------------------------------------------------- hardware
mem_total_mb() { awk '/^MemTotal:/ { print int($2 / 1024); exit }' "${SETUP_MEMINFO:-/proc/meminfo}" 2>/dev/null || echo 0; }
rt_gomaxprocs() { local c; c=$(( $(build_cpus) / 2 )); (( c < 1 )) && c=1; (( c > 4 )) && c=4; printf '%s' "$c"; }
rt_memlimit_mb() { local m; m=$(( $(mem_total_mb) / 32 )); (( m < 64 )) && m=64; (( m > 512 )) && m=512; printf '%s' "$m"; }
# What the memory plan books (setup.sh): GOMEMLIMIT.  MemoryMax (twice that)
# is the hard cap; the store holds at most one live challenge per address.
cmd_mem_mb() { printf '%s\n' "$(rt_memlimit_mb)"; }

unit_text() {
  local procs mem
  procs=$(rt_gomaxprocs); mem=$(rt_memlimit_mb)
  cat <<EOF
$UNIT_MARKER
# Written by setup.sh (tools/anubis-build.sh); edits are replaced.
[Unit]
Description=Anubis challenge for nginx (setup.sh)
After=network.target
Before=nginx.service

[Service]
Type=simple
User=anubis
Group=anubis
# The socket directory (systemd creates it at start, removes it at stop):
# user and group anubis only.  nginx's user is a member of group anubis
# (its workers take the group at spawn), no other local user is.
RuntimeDirectory=anubis
RuntimeDirectoryMode=0750
ExecStart=$CURRENT
Environment=SOCKET_MODE=0660 GOMAXPROCS=$procs GOMEMLIMIT=${mem}MiB GOGC=200
# Prometheus metrics (1.22.67) on a second socket in the same directory and
# mode; nginx serves them behind basic auth (/setup-anubis-metrics).  The
# counters exist either way; this only adds the listener.  No pprof: that
# needs the policy's metrics debug switch, which the gate never sets.
Environment=METRICS_BIND=$RUN_DIR/metrics.sock METRICS_BIND_NETWORK=unix
# The totals survive a restart (1.22.96): written every minute and at a stop
# to the one directory the service may write to.  The start times of these
# units come from systemd's own links in /run/systemd/units.
StateDirectory=anubis
StateDirectoryMode=0700
Environment=METRICS_STATE_FILE=$STATE_FILE
Environment="METRICS_UNITS=anubis.service nginx.service php*-fpm.service mariadb.service valkey-server.service"
Restart=always
RestartSec=2
LimitNOFILE=65536
MemoryMax=$(( mem * 2 ))M
UMask=0077
NoNewPrivileges=yes
CapabilityBoundingSet=
AmbientCapabilities=
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
ProtectClock=yes
ProtectHostname=yes
ProtectProc=invisible
ProcSubset=pid
RestrictAddressFamilies=AF_UNIX
RestrictNamespaces=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
LockPersonality=yes
MemoryDenyWriteExecute=yes
SystemCallArchitectures=native
SystemCallFilter=@system-service
SystemCallFilter=~@privileged
SystemCallErrorNumber=EPERM

[Install]
WantedBy=multi-user.target
EOF
}

# --------------------------------------------------------------- build
# 0 current, 10 stale (no binary, another commit, a level this CPU lacks or
# below what it supports).
cmd_check() {
  local cur lvl want
  [[ -x $CURRENT ]] || { say "anubis: no binary"; return 10; }
  [[ $(info_val commit) == "$(cfg ANUBIS_COMMIT)" ]] || { say "anubis: commit $(info_val commit) -> $(cfg ANUBIS_COMMIT)"; return 10; }
  lvl=$(info_val level); want=$(cpu_level)
  [[ $lvl == "$want" ]] || { say "anubis: built for ${lvl:-?}, this CPU: $want"; return 10; }
  cur=$(sha256sum "$(readlink -f "$CURRENT")" | awk '{print $1}')
  [[ $cur == "$(info_val sha256)" ]] || { say "anubis: binary hash differs from build.info"; return 10; }
  return 0
}

do_build() {
  local commit sha gov gosha a lvl work go_tgz src_tgz out dest
  need_root
  commit=$(cfg ANUBIS_COMMIT); sha=$(cfg ANUBIS_SHA256); gov=$(cfg GO_VERSION)
  [[ $commit =~ ^[0-9a-f]{40}$ && $sha =~ ^[0-9a-f]{64}$ && $gov =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] \
    || die "Anubis: $CONF needs ANUBIS_COMMIT (40 hex), ANUBIS_SHA256 and GO_VERSION"
  a=$(arch); gosha=$(cfg "GO_SHA256_${a^^}")
  [[ $gosha =~ ^[0-9a-f]{64}$ ]] || die "Anubis: $CONF has no GO_SHA256_${a^^}"
  lvl=$(cpu_level)
  ensure_packages ca-certificates curl tar
  install -d -m 755 "$SRC_CACHE" "$BIN"
  (( $(free_mb "$SRC_CACHE") >= 1536 )) || die "Anubis: the build needs 1.5 GB free under $SRC_CACHE (Go toolchain and modules)"
  work=$(mktemp -d "$SRC_CACHE/work.XXXXXX")
  # shellcheck disable=SC2064 # expand now: the trap outlives the local
  trap "rm -rf '$work'" EXIT
  go_tgz=$work/go.tgz; src_tgz=$work/anubis.tgz
  say "Anubis: fetching Go $gov ($a) and the fork at ${commit:0:12}"
  ( fetch_to "https://go.dev/dl/go${gov}.linux-${a}.tar.gz https://dl.google.com/go/go${gov}.linux-${a}.tar.gz" "$go_tgz" "$gosha" )
  ( fetch_to "https://codeload.github.com/$(cfg ANUBIS_REPO)/tar.gz/${commit}" "$src_tgz" "$sha" )
  tar --no-same-owner --no-same-permissions -xzf "$go_tgz" -C "$work"; rm -f "$go_tgz"
  mkdir "$work/src"; tar --no-same-owner --no-same-permissions -xzf "$src_tgz" -C "$work/src" --strip-components=1; rm -f "$src_tgz"
  out=$work/anubis
  say "Anubis: compiling (GOAMD64=${lvl}, CGO off, static)"
  (
    cd "$work/src"
    export PATH=$work/go/bin:$PATH GOROOT=$work/go GOPATH=$work/gopath GOCACHE=$work/gocache \
      GOMODCACHE=$work/gopath/pkg/mod GOTOOLCHAIN=local GOFLAGS=-mod=readonly CGO_ENABLED=0 \
      GOTELEMETRY=off HOME=$work
    [[ $a == amd64 ]] && export GOAMD64=$lvl
    # OOM score 900, idle I/O, nice 10 and the file-size cap of the other
    # builds: on a 4 GB host the kernel must pick the compiler, never mysqld.
    build_deprioritize
    go build -trimpath -buildvcs=false \
      -ldflags "-s -w -X github.com/TecharoHQ/anubis.Version=$(cfg ANUBIS_VERSION)" \
      -o "$out" ./cmd/anubis
  ) > "$work/build.log" 2>&1 || { tail -n 20 "$work/build.log" >&2; die "Anubis: go build failed"; }
  "$out" --version >/dev/null 2>&1 || die "Anubis: the new binary does not run"
  dest=$BIN/anubis-${commit:0:12}-${lvl}
  install -m 755 "$out" "$dest.new"; mv -f "$dest.new" "$dest"
  { printf 'commit=%s\nversion=%s\ngo=%s\nlevel=%s\nsha256=%s\nbuilt=%s\nbin=%s\n' "$commit" "$(cfg ANUBIS_VERSION)" "$gov" "$lvl" \
      "$(sha256sum "$dest" | awk '{print $1}')" "$(date -u +%FT%TZ)" "$dest"; } > "$ROOT/staged.info"
  say "Anubis: built $(du -k "$dest" | awk '{print $1}') KB ($dest)"
}
cmd_build() { build_lock_run do_build; }

# ---------------------------------------------------------------- layout
ensure_user() {
  getent group anubis >/dev/null || groupadd --system anubis
  getent passwd anubis >/dev/null || useradd --system --gid anubis --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin anubis
  # nginx (and only its user) reaches the socket through the group.
  if getent passwd "$WEB_USER" >/dev/null && ! id -nG "$WEB_USER" 2>/dev/null | tr ' ' '\n' | grep -qx anubis; then
    usermod -aG anubis "$WEB_USER"
  fi
}
# 32 random bytes as hex, generated once and kept across rebuilds (passes
# issued before stay valid).
ensure_key() {
  install -d -m 0750 -o root -g anubis "$ETC_DIR"
  if [[ ! -s $KEY_FILE ]] || ! grep -qxE '[0-9a-f]{64}' "$KEY_FILE"; then
    ( umask 077; od -An -tx1 -N32 /dev/urandom | tr -d ' \n' > "$KEY_FILE.new" )
    printf '\n' >> "$KEY_FILE.new"; mv -f "$KEY_FILE.new" "$KEY_FILE"
  fi
  chown root:anubis "$KEY_FILE"; chmod 0640 "$KEY_FILE"
}
# A build older than 1.22.96 keeps its totals in memory only: take them over
# once, before the restart that would lose them.  Never fails the update.
# The directory belongs to the service user, so that user writes the file:
# root following a name in there could be led to another file by a link.
# (After a rollback to such an older build the file stays as it was; what that
# build counts is not added to it.)
seed_state() {
  local began text
  [[ ! -e $STATE_FILE && -S $METRICS_SOCK ]] || return 0
  getent passwd anubis >/dev/null || return 0
  text=$(curl -fsS --max-time 5 --unix-socket "$METRICS_SOCK" http://anubis/metrics 2>/dev/null \
    | grep -E '^(# (HELP|TYPE) )?anubis_') || return 0
  # Counted since that build started (systemd's link of the running unit).
  began=$(stat -c %Y "$UNIT_LINKS/invocation:$UNIT.service" 2>/dev/null || date +%s)
  install -d -m 0700 -o anubis -g anubis "$STATE_DIR" || return 0
  # shellcheck disable=SC2016 # expanded by the inner shell
  if printf '%s\n# TYPE %s gauge\n%s %s\n' "$text" "$SINCE" "$SINCE" "$began" \
      | runuser -u anubis -- sh -c 'umask 077; cat > "$1.new" && mv -f "$1.new" "$1"' _ "$STATE_FILE"; then
    say "Anubis: metrics totals taken over from the running build"
  fi
  return 0
}
healthy() { # the check endpoint answers 401 to a request without a pass
  local _ code
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 --unix-socket "$SOCK" \
      -H 'X-Real-IP: 192.0.2.1' http://anubis/.within.website/x/cmd/anubis/api/check 2>/dev/null || true)
    [[ $code == 401 ]] && return 0
    sleep 0.5
  done
  return 1
}

do_ensure() {
  local rc=0 staged prev="" unit_new restart=0
  need_root
  cmd_check || rc=$?
  if (( rc == 10 )); then
    do_build
    staged=$(awk -F= '$1 == "bin" { print substr($0, 5) }' "$ROOT/staged.info")
    [[ -x $staged ]] || die "Anubis: no staged binary"
    # The rollback target: only a real binary under BIN (never the link
    # itself, never a dangling or looping link).
    prev=$(readlink -f "$CURRENT" 2>/dev/null || true)
    if [[ $prev != "$BIN"/anubis-* || ! -f $prev || $prev == "$staged" ]]; then prev=""; fi
    ln -sfn "${staged#"$ROOT"/}" "$CURRENT.new"; mv -Tf "$CURRENT.new" "$CURRENT"
    # The active build's record goes back with the binary on a rollback: a
    # build.info naming the failed binary made every later check report it
    # stale (10), so each ensure rebuilt it (1.22.52).
    if [[ -f $INFO ]]; then cp -pf "$INFO" "$INFO.prev"; else rm -f "$INFO.prev"; fi
    mv -f "$ROOT/staged.info" "$INFO"
    restart=1
  fi
  ensure_user; ensure_key
  unit_new=$(unit_text)
  if [[ ! -f $UNIT_FILE || $(cat "$UNIT_FILE") != "$unit_new" ]]; then
    printf '%s\n' "$unit_new" > "$UNIT_FILE.new"; mv -f "$UNIT_FILE.new" "$UNIT_FILE"
    systemctl daemon-reload; restart=1
  fi
  systemctl enable "$UNIT.service" >/dev/null 2>&1 || true
  if (( restart )) || ! systemctl is-active --quiet "$UNIT.service"; then
    seed_state
    systemctl restart "$UNIT.service" || true
  fi
  if ! healthy; then
    if [[ -n ${prev:-} && -x $prev && $prev != "$(readlink -f "$CURRENT")" ]]; then
      say "Anubis: the new binary does not answer; back to ${prev##*/}"
      ln -sfn "${prev#"$ROOT"/}" "$CURRENT.new"; mv -Tf "$CURRENT.new" "$CURRENT"
      if [[ -f $INFO.prev ]]; then mv -f "$INFO.prev" "$INFO"; fi
      systemctl restart "$UNIT.service" || true
    fi
    die "Anubis: no answer on $SOCK (journalctl -u $UNIT); nginx serves without the check meanwhile"
  fi
  # Keep the active binary and one previous.
  local b keep
  keep=$(readlink -f "$CURRENT")
  while IFS= read -r b; do
    [[ $b == "$keep" || $b == "${prev:-}" ]] || rm -f -- "$b"
  done < <(find "$BIN" -maxdepth 1 -type f -name 'anubis-*' -print)
  say "Anubis: $(info_val version) ($(info_val level)) answering on $SOCK"
}
cmd_ensure() { build_lock_run do_ensure; }

# ------------------------------------------------------------------- seo
# Strictly validated CIDRs only (IPv4 a.b.c.d/0-32, IPv6 hex groups/0-128),
# never a hostname, wildcard or anything nginx would read as a directive.
# 1.22.70: and never a range wider than one crawler can own: an IPv4
# prefix shorter than /8 or an IPv6 one shorter than /32 is dropped, so a
# broken or poisoned feed listing 0.0.0.0/0 cannot exempt every visitor
# from the gate (the published ranges are /19-/32 and /32-/128).
seo_extract() { # json-file
  perl -MJSON::PP -0777 -ne '
    my $d = eval { decode_json($_) } or exit 1;
    my $n = 0;
    for my $p (@{ $d->{prefixes} || [] }) {
      for my $c (grep { defined } $p->{ipv4Prefix}, $p->{ipv6Prefix}) {
        if ($c =~ m{^((?:25[0-5]|2[0-4]\d|1?\d?\d)(?:\.(?:25[0-5]|2[0-4]\d|1?\d?\d)){3})/(\d{1,2})$} && $2 >= 8 && $2 <= 32) { print "$c\n"; $n++ }
        elsif ($c =~ m{^([0-9a-fA-F:]{2,39})/(\d{1,3})$}) {
          # copies first: a later match would reset $1 and $2
          my ($a, $l) = ($1, $2);
          my @dc = $a =~ /::/g;
          next unless $l >= 32 && $l <= 128 && $a !~ /:::/ && @dc <= 1 && ($a =~ tr/://) <= 7 && ($a =~ tr/://) >= (@dc ? 2 : 7);
          print lc($c), "\n"; $n++
        }
      }
    }
    exit($n ? 0 : 1);' "$1"
}

cmd_seo() {
  local tmp rc=0
  need_root
  [[ -d $NGINX_DIR/h5bp/anubis ]] || { say "anubis seo: no $NGINX_DIR/h5bp/anubis (nginx tree without the gate)"; return 0; }
  install -d -m 755 "$SRC_CACHE/seo"
  tmp=$(mktemp -d)
  seo_update "$tmp" || rc=$?
  rm -rf "$tmp"
  return "$rc"
}
seo_update() { # work-dir
  local tmp=$1 s name url ok=0 lines new
  for s in "${SEO_SOURCES[@]}"; do
    name=${s%%|*}; url=${s#*|}
    if http_get "$url" "$tmp/$name.json" 2>/dev/null && seo_extract "$tmp/$name.json" > "$tmp/$name.txt"; then
      mv -f "$tmp/$name.txt" "$SRC_CACHE/seo/$name.txt"; ok=$(( ok + 1 ))
    else
      say "anubis seo: $name unavailable; keeping its last list"
    fi
  done
  new=$tmp/geo
  {
    printf '# Search-engine crawler ranges, written by tools/anubis-build.sh seo.\n'
    printf '# Never edit: replaced by each setup.sh --optimize.  Sources: Google, Bing, Apple, DuckDuckGo.\n'
    cat "$SRC_CACHE"/seo/*.txt 2>/dev/null | sort -u | awk '{ printf "%s 1;\n", $1 }'
  } > "$new"
  lines=$(grep -c ' 1;$' "$new" || true)
  (( lines > 0 )) || { say "anubis seo: no crawler list available yet"; [[ -f $GEO_FILE ]] || cp "$new" "$GEO_FILE"; return 0; }
  if [[ -f $GEO_FILE ]] && cmp -s "$new" "$GEO_FILE"; then say "anubis seo: $lines ranges, unchanged"; return 0; fi
  [[ -f $GEO_FILE ]] && cp -p "$GEO_FILE" "$tmp/old"
  install -m 644 "$new" "$GEO_FILE.new"; mv -f "$GEO_FILE.new" "$GEO_FILE"
  if [[ ${ANUBIS_SEO_NO_RELOAD:-0} == 1 ]]; then say "anubis seo: $lines ranges written"; return 0; fi
  if [[ -x $NGINX_BIN ]] && "$NGINX_BIN" -t >/dev/null 2>&1; then
    systemctl is-active --quiet nginx && systemctl reload nginx
    say "anubis seo: $lines ranges ($ok of ${#SEO_SOURCES[@]} sources fresh)"
  else
    if [[ -f $tmp/old ]]; then mv -f "$tmp/old" "$GEO_FILE"; else rm -f "$GEO_FILE"; fi
    say "anubis seo: nginx -t failed with the new list; the previous one is back"
    return 1
  fi
}

cmd_remove() {
  need_root
  if unit_is_ours; then
    systemctl disable --now "$UNIT.service" >/dev/null 2>&1 || true
    rm -f "$UNIT_FILE"; systemctl daemon-reload || true
  fi
  rm -rf "$ROOT" "$SRC_CACHE" "$ETC_DIR" "$RUN_DIR" "$STATE_DIR"
  rm -f "$GEO_FILE"
  getent passwd anubis >/dev/null && userdel anubis 2>/dev/null || true
  getent group anubis >/dev/null && groupdel anubis 2>/dev/null || true
  say "Anubis removed (unit, binaries, key, metrics totals, crawler list)"
}

cmd_status() {
  printf 'anubis: %s (%s, GOAMD64 %s, built %s); unit %s/%s; GOMAXPROCS=%s GOMEMLIMIT=%sMiB; crawler ranges %s\n' \
    "$(info_val version)" "$(info_val commit | cut -c1-12)" "$(info_val level)" "$(info_val built)" \
    "$(systemctl is-enabled "$UNIT.service" 2>/dev/null || true)" "$(systemctl is-active "$UNIT.service" 2>/dev/null || true)" \
    "$(rt_gomaxprocs)" "$(rt_memlimit_mb)" "$(grep -c ' 1;$' "$GEO_FILE" 2>/dev/null || echo 0)"
}

main() {
  case ${1:-} in
    ensure) cmd_ensure ;;
    build) cmd_build ;;
    check) cmd_check ;;
    seo) cmd_seo ;;
    remove) cmd_remove ;;
    status) cmd_status ;;
    unit-text) unit_text ;;
    mem-mb) cmd_mem_mb ;;
    level) cpu_level; echo ;;
    *) die "usage: ${0##*/} ensure|build|check|seo|remove|status|unit-text|mem-mb|level" ;;
  esac
}
if [[ ${ANUBIS_BUILD_SOURCE_ONLY:-0} != 1 ]]; then main "$@"; fi
