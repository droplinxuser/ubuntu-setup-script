#!/usr/bin/env bash
# Centrifugo v6 for the USS Accelerator XenForo add-on (setup.sh
# --centrifugo, 1.22.48): the verified upstream release binary, the one
# component setup.sh does not compile (static Go; see centrifugo-build.conf).
#
# Layout (ROOT = /usr/local/lib/setup-centrifugo):
#   ROOT/bin/centrifugo-<V>     the verified binaries (the active one and the
#                               previous one; older ones are pruned)
#   ROOT/centrifugo -> bin/centrifugo-<V>   what the unit runs
#   ROOT/prev    -> bin/centrifugo-<V>   the rollback target
#   ROOT/build.info             version, asset, SHA-256 and how it was checked
#   ROOT/staged.info            a verified binary waiting for "activate"
#   ROOT/restart-pending        a binary or unit change whose restart the
#                               caller (setup.sh) owns (NO_START)
#   ROOT/logs/                  ensure-<cmd>.log of setup.sh's calls
#   /usr/local/bin/centrifugo -> ROOT/centrifugo   (the path the add-on's README
#                               names; never a dpkg-owned path)
#   /etc/systemd/system/centrifugo.service      our unit (marker line)
#   /etc/centrifugo             root:centrifugo 0750 (setup.sh writes
#                               config.json and secrets.env, never this tool)
#   /etc/default/centrifugo     operator overrides (upstream CENTRIFUGO_*
#                               names); an empty commented stub when absent
#   /var/cache/setup-centrifugo downloads and their recorded hashes
#
# Verification (fail closed): the tarball's SHA-256 must equal its line in
# the release's checksums.txt AND the digest GitHub's API records for the
# asset (an upload-time hash: a CDN or mirror swap is caught, a compromised
# release is not).  With cosign v3+ already on the host, the Sigstore bundle
# of checksums.txt must verify against the tag's release workflow
# (provenance).  When the API is unreachable only a hash this host recorded
# for that exact file earlier is accepted.  Only the member "centrifugo" is
# extracted, and it must be a regular file that reports v<V>.
#
# Usage (root):
#   centrifugo-build.sh stage [V]   fetch + verify into ROOT/bin (not active)
#   centrifugo-build.sh activate    staged -> current (checkconfig of the live
#                                   config first), unit/layout, restart, /health;
#                                   the previous binary comes back on failure
#                                   (CENTRIFUGO_BUILD_NO_START=1: no restart,
#                                   ROOT/restart-pending for the caller)
#   centrifugo-build.sh update      stage + activate
#   centrifugo-build.sh rollback    prev -> current, restart, /health
#   centrifugo-build.sh refresh     daily timer: update when check says stale
#   centrifugo-build.sh check       0 current, 2 lookup failed, 10 stale
#   centrifugo-build.sh layout      user, dirs, defaults stub, unit, link
#   centrifugo-build.sh ensure-user | versions | status | unit-text
set -Eeuo pipefail
export LC_ALL=C

ROOT=${CENTRIFUGO_BUILD_ROOT:-/usr/local/lib/setup-centrifugo}
BIN=$ROOT/bin
CURRENT=$ROOT/centrifugo
PREV=$ROOT/prev
INFO=$ROOT/build.info
STAGED=$ROOT/staged.info
RESTART_MARKER=$ROOT/restart-pending
SRC_CACHE=${CENTRIFUGO_BUILD_CACHE:-/var/cache/setup-centrifugo}
UNIT_DIR=${CENTRIFUGO_BUILD_UNIT_DIR:-/etc/systemd/system}
UNIT=centrifugo
UNIT_FILE=$UNIT_DIR/$UNIT.service
LINK_DIR=${CENTRIFUGO_BUILD_LINK_DIR:-/usr/local/bin}
CONF=${CENTRIFUGO_BUILD_CONF:-$ROOT/centrifugo-build.conf}
ETC_DIR=${CENTRIFUGO_BUILD_ETC:-/etc/centrifugo}
CF_CONFIG=$ETC_DIR/config.json
DEFAULTS_FILE=${CENTRIFUGO_BUILD_DEFAULTS:-/etc/default/centrifugo}
TUNING_FILE=${CENTRIFUGO_BUILD_TUNING_FILE:-/etc/default/setup-tuning}
HEALTH_URL=${CENTRIFUGO_BUILD_HEALTH_URL:-http://127.0.0.1:8001/health}
UNIT_MARKER='# setup-centrifugo-unit 1.22'
LOG_TAG=setup-centrifugo-build
REPO=centrifugal/centrifugo
SELF=$(readlink -f "${BASH_SOURCE[0]}")
BUILD_COMMON=${CENTRIFUGO_BUILD_COMMON:-$(dirname "$SELF")/build-common.sh}
# shellcheck source=tools/build-common.sh
. "$BUILD_COMMON"

# shellcheck disable=SC2034 # read by build-common (resolve_all, conf_get)
COMPONENTS=(centrifugo)
# shellcheck disable=SC2034
declare -A VERS=()

info_get() { # file key
  [[ -f $1 ]] && awk -F= -v k="$2" '$1 == k { print substr($0, length(k) + 2); exit }' "$1"
  return 0
}
unit_is_ours() { [[ -f $UNIT_FILE ]] && grep -qxF "$UNIT_MARKER" "$UNIT_FILE"; }
unit_state() { systemctl is-enabled "$UNIT.service" 2>/dev/null || true; }
arch() {
  local a
  a=${CENTRIFUGO_BUILD_ARCH:-$(dpkg --print-architecture 2>/dev/null || true)}
  case $a in amd64|arm64) printf '%s' "$a" ;; *) die "Centrifugo: unsupported architecture '${a:-unknown}' (amd64 or arm64)" ;; esac
}
major() {
  local m
  m=$(awk -F= '$1 == "CENTRIFUGO_MAJOR" { v = $2 } END { gsub(/[^0-9]/, "", v); print v }' "$CONF" 2>/dev/null || true)
  printf '%s' "${m:-6}"
}
asset_tar() { printf 'centrifugo_%s_linux_%s.tar.gz' "$1" "$(arch)"; }
asset_sums() { printf 'centrifugo_%s_checksums.txt' "$1"; }
bin_reports() { # binary version
  local out
  out=$("$1" version 2>/dev/null || true)
  [[ $out =~ (^|[^0-9.])v?${2//./\\.}([^0-9]|$) ]]
}

# ---------------------------------------------------------------- versions
# The version asked for: CENTRIFUGO_BUILD_WANT (setup.sh's version= of
# this run, persisted only after it), else the host pin CENTRIFUGO_VERSION
# in /etc/default/setup-tuning (read, never sourced: the refresh timer
# passes no WANT), else the conf.  "pin" means the conf, so an explicit
# version=pin never falls back to the host's older pin.
want_spec() {
  local v=${CENTRIFUGO_BUILD_WANT:-}
  if [[ -z $v && -r $TUNING_FILE ]]; then
    v=$(awk -F= '$1 == "CENTRIFUGO_VERSION" { v = substr($0, 20) } END { print v }' "$TUNING_FILE" 2>/dev/null || true)
    v=${v//[\"\']/}
  fi
  [[ -z $v || $v == pin ]] && v=$(conf_get centrifugo)
  [[ $v == latest || $v =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Centrifugo version '$v' is neither latest nor X.Y.Z"
  printf '%s' "$v"
}

# The newest stable release of the configured major from the tag list (git's
# ref listing, not the rate-limited API); pre-releases never match.
centrifugo_latest() {
  git_latest "$REPO" "^v($(major)\\.[0-9]+\\.[0-9]+)\$"
}

# Only the active record counts (build-common's resolve() fallback).
last_known() { info_get "$INFO" "$1"; }

resolve_version() {
  local want cache v m
  m=$(major)
  want=$(want_spec)
  if [[ $want == latest ]]; then
    cache=$SRC_CACHE/resolve/centrifugo
    if [[ -s $cache ]] && (( $(date +%s) - $(stat -c %Y "$cache") < RESOLVE_TTL )); then
      v=$(cat "$cache")
    else
      v=$(centrifugo_latest || true)
      if [[ -n $v ]]; then
        mkdir -p "$SRC_CACHE/resolve"; printf '%s' "$v" > "$cache"
      else
        v=$(last_known centrifugo)
        [[ -n $v ]] || return 1
        say "Centrifugo: no release lookup answered; keeping $v"
      fi
    fi
  else
    v=$want
  fi
  [[ ${v%%.*} == "$m" ]] || die "Centrifugo $v is not a v$m release (setup.sh renders a v$m configuration only)"
  printf '%s' "$v"
}

resolve_all() {
  local v
  if v=$(resolve_version); then printf 'centrifugo=%s\n' "$v"; return 0; fi
  printf 'centrifugo=?\n'; return 1
}

# --------------------------------------------------------------- the lock
run_locked() { # command [args]
  if [[ ${SETUP_BUILD_LOCK_HELD:-0} == 1 ]]; then dispatch "$@"; return; fi
  build_lock_run env SETUP_BUILD_LOCK_HELD=1 "$BASH" "$SELF" "$@"
}
lock_busy() {
  [[ ${SETUP_BUILD_LOCK_HELD:-0} == 1 ]] && return 1
  command -v flock >/dev/null 2>&1 && ! flock -n "$BUILD_LOCK" true 2>/dev/null
}

# ------------------------------------------------------- download, verify
# 0 when cosign v3 or newer is installed (setup.sh never installs it).
cosign_usable() {
  local v
  command -v cosign >/dev/null 2>&1 || return 1
  v=$(cosign version 2>/dev/null | sed -nE 's/^GitVersion:[[:space:]]*v?([0-9]+)\..*/\1/p' | sed -n 1p)
  [[ $v =~ ^[0-9]+$ ]] && (( v >= 3 ))
}

# The tarball of V in SRC_CACHE/src, verified as the header describes.
# Prints "path check" (check: github+checksums, pin+checksums, +cosign).
fetch_centrifugo() { # version
  local v=$1 tar sums tsum ssum want gh check rel bundle p
  tar=$(asset_tar "$v"); sums=$(asset_sums "$v")
  rel="https://github.com/$REPO/releases/download/v$v"
  mkdir -p "$SRC_CACHE/src"; chmod 700 "$SRC_CACHE"
  # shellcheck disable=SC2034 # read by fetch_mirror in build-common
  FETCH_NAME=centrifugo
  # checksums.txt: GitHub's digest of it when the API answers, else the
  # hash pinned on this host's first download (tofu_check).
  ssum=$(gh_digest "$REPO" "v$v" "$sums")
  p=$(fetch_first "$rel/$sums|$SRC_CACHE/src/$sums|$ssum") || return 1
  want=$(awk -v f="$tar" '($2 == f || $2 == "*" f) && $1 ~ /^[0-9a-f]{64}$/ { print $1; exit }' "$p")
  [[ -n $want ]] || die "$sums lists no SHA-256 for $tar"
  gh=$(gh_digest "$REPO" "v$v" "$tar")
  if [[ -n $gh ]]; then
    [[ $gh == "$want" ]] || die "$tar: GitHub's asset digest ($gh) differs from $sums ($want): refusing it"
    check='github+checksums'
  else
    # Lookup failed (or no digest published): only this host's earlier,
    # fully verified record of the same file counts.
    tsum=$(cat "$SRC_CACHE/sums/$tar" 2>/dev/null || true)
    [[ -n $tsum ]] || die "GitHub's API is unreachable and this host never verified $tar: refusing an archive checked against checksums.txt alone (retry when api.github.com answers)"
    [[ $tsum == "$want" ]] || die "$tar: $sums ($want) differs from the hash this host recorded ($tsum): refusing it"
    check='pin+checksums'
  fi
  if cosign_usable; then
    bundle=$(fetch_first "$rel/$sums.sigstore.json|$SRC_CACHE/src/$sums.sigstore.json|") \
      || die "cosign is installed but the Sigstore bundle of $sums could not be fetched: refusing it"
    cosign verify-blob \
      --certificate-identity "https://github.com/$REPO/.github/workflows/release.yml@refs/tags/v$v" \
      --certificate-oidc-issuer https://token.actions.githubusercontent.com \
      --bundle "$bundle" "$p" >/dev/null 2>&1 \
      || die "cosign: the Sigstore bundle does not verify $sums for v$v: refusing it"
    check+='+cosign'
  fi
  p=$(fetch_first "$rel/$tar|$SRC_CACHE/src/$tar|$want") || return 1
  printf '%s %s %s' "$p" "$want" "$check"
}

# Only the member "centrifugo", as a regular file (no link of any kind, no
# path outside the staging directory), executable, reporting v<V>.
extract_binary() { # tarball version dest-dir
  local f=$1 v=$2 d=$3 line
  line=$(tar -tvzf "$f" centrifugo 2>/dev/null | sed -n 1p) || true
  [[ -n $line ]] || die "${f##*/} has no member 'centrifugo'"
  [[ ${line:0:1} == - ]] || die "${f##*/}: member 'centrifugo' is not a regular file (${line:0:1}): refusing it"
  tar -xzf "$f" --no-same-owner --no-same-permissions -C "$d" centrifugo
  [[ -f $d/centrifugo && ! -L $d/centrifugo ]] || die "${f##*/}: extraction produced no regular file"
  [[ $(find "$d" -mindepth 1 | wc -l) == 1 ]] || die "${f##*/}: extraction produced more than the one binary"
  chmod 0755 "$d/centrifugo"
  bin_reports "$d/centrifugo" "$v" || die "the extracted binary does not report Centrifugo v$v"
}

cmd_stage() { # [version]
  local v=${1:-} work arc sum check
  need_root
  if [[ -z $v ]]; then v=$(resolve_version) || die "cannot resolve the Centrifugo version (offline? pin CENTRIFUGO_VERSION in $CONF)"; fi
  [[ $v =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Centrifugo version '$v' is not X.Y.Z"
  [[ ${v%%.*} == "$(major)" ]] || die "Centrifugo $v is not a v$(major) release"
  read -r arc sum check <<<"$(fetch_centrifugo "$v")"
  [[ -s $arc ]] || die "Centrifugo $v: no verified archive"
  install -d -m 755 "$ROOT" "$BIN"
  work=$(mktemp -d "$ROOT/stage.XXXXXX")
  WORK_DIR=$work
  trap 'rm -rf "${WORK_DIR:-}"' EXIT
  extract_binary "$arc" "$v" "$work"
  install -m 755 -o root -g root "$work/centrifugo" "$BIN/centrifugo-$v.new"
  mv -f "$BIN/centrifugo-$v.new" "$BIN/centrifugo-$v"
  {
    printf 'centrifugo=%s\narch=%s\n' "$v" "$(arch)"
    printf 'src=%s\nsrc_sha256=%s\nsrc_check=%s\n' "${arc##*/}" "$sum" "$check"
    printf 'installed=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  } > "$STAGED.new"
  mv -f "$STAGED.new" "$STAGED"
  say "Centrifugo $v verified ($check) and staged"
}

# ----------------------------------------------------------------- layout
# LimitNOFILE: CENTRIFUGO_LIMIT_NOFILE from setup.sh (its planner), else the
# value the current unit carries (a timer-driven update must not undo what
# the last setup.sh run planned), never below 65536.
unit_nofile() {
  local v=${CENTRIFUGO_LIMIT_NOFILE:-}
  if ! [[ $v =~ ^[0-9]+$ ]]; then
    v=$(awk -F= '$1 == "LimitNOFILE" { print $2; exit }' "$UNIT_FILE" 2>/dev/null || true)
  fi
  [[ $v =~ ^[0-9]+$ ]] || v=65536
  if (( v < 65536 )); then v=65536; fi
  printf '%s' "$v"
}

# The whole unit is ours.  No ExecReload: setup.sh reloads token secrets
# and namespaces with `systemctl kill --kill-who=main --signal=HUP`, which
# systemd delivers itself, so nothing outside ROOT/bin is ever executed
# (NoExecPaths=/; the binary is static, so no ld.so or library tree).
# Restart=on-failure also restarts a Go panic or fatal OOM (exit 2); a
# config error stops in ExecStartPre (checkconfig), and StartLimit bounds a
# loop.  TimeoutStopSec 35 sits above Centrifugo's 30 s graceful shutdown.
# No writable path: logs go to the journal.  IPAddressDeny=any with
# localhost allowed: no egress (usage stats are off in the config too).
unit_text() {
  cat <<EOF
# Managed by setup.sh (tools/centrifugo-build.sh): Centrifugo v$(major), verified release binary.
# Rewritten on every activate; local changes belong in a drop-in.
$UNIT_MARKER
[Unit]
Description=Centrifugo v$(major) realtime server (setup.sh)
Documentation=https://centrifugal.dev/docs
After=network.target
StartLimitIntervalSec=60
StartLimitBurst=5

[Service]
Type=exec
User=centrifugo
Group=centrifugo
EnvironmentFile=-$DEFAULTS_FILE
ExecStartPre=$CURRENT checkconfig -c $CF_CONFIG
ExecStart=$CURRENT -c $CF_CONFIG
Restart=on-failure
RestartSec=2
TimeoutStopSec=35
KillMode=mixed
LimitNOFILE=$(unit_nofile)
LimitCORE=0
UMask=077
TasksMax=4096
NoNewPrivileges=yes
CapabilityBoundingSet=
AmbientCapabilities=
PrivateTmp=yes
PrivateDevices=yes
PrivateUsers=yes
ProtectHome=yes
ProtectSystem=strict
ProtectProc=invisible
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
ProtectClock=yes
ProtectHostname=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
RestrictNamespaces=yes
LockPersonality=yes
MemoryDenyWriteExecute=yes
SystemCallArchitectures=native
SystemCallFilter=@system-service
SystemCallFilter=~@privileged
SystemCallErrorNumber=EPERM
RestrictAddressFamilies=AF_INET AF_UNIX
IPAddressDeny=any
IPAddressAllow=localhost
NoExecPaths=/
ExecPaths=$BIN
InaccessiblePaths=-/var/www -/etc/mysql

[Install]
WantedBy=multi-user.target
EOF
}

defaults_stub() {
  cat <<'EOF'
# Operator overrides for centrifugo.service (setup.sh never writes this file
# after creating it).  Upstream environment names: CENTRIFUGO_ plus the
# configuration path in capitals, e.g. CENTRIFUGO_LOG_LEVEL=warn.  The
# listeners must stay on 127.0.0.1: setup.sh stops the unit when it finds
# Centrifugo bound anywhere else.
#GOMEMLIMIT=1GiB
EOF
}

cmd_ensure_user() {
  need_root
  getent group centrifugo >/dev/null 2>&1 || groupadd --system centrifugo
  if ! getent passwd centrifugo >/dev/null 2>&1; then
    useradd --system --gid centrifugo --home-dir /nonexistent --no-create-home \
      --shell /usr/sbin/nologin --comment "Centrifugo (setup.sh)" centrifugo
    say "created the centrifugo system user and group"
  fi
}

# Idempotent; never starts the service.  Prints "unit-changed" when the
# unit file was (re)written.
cmd_layout() {
  local t l=$LINK_DIR/centrifugo
  need_root
  cmd_ensure_user
  [[ -d $ETC_DIR ]] || install -d -o root -g centrifugo -m 750 "$ETC_DIR"
  [[ $(stat -c '%U:%G %a' "$ETC_DIR") == 'root:centrifugo 750' ]] || { chown root:centrifugo "$ETC_DIR"; chmod 750 "$ETC_DIR"; }
  if [[ ! -e $DEFAULTS_FILE ]]; then
    defaults_stub > "$DEFAULTS_FILE.new"; chmod 644 "$DEFAULTS_FILE.new"; mv -f "$DEFAULTS_FILE.new" "$DEFAULTS_FILE"
  fi
  t=$(unit_text)
  if [[ ! -f $UNIT_FILE || $(cat "$UNIT_FILE") != "$t" ]]; then
    printf '%s\n' "$t" > "$UNIT_FILE.new"; chmod 644 "$UNIT_FILE.new"; mv -f "$UNIT_FILE.new" "$UNIT_FILE"
    systemctl daemon-reload 2>/dev/null || true
    LAYOUT_UNIT_CHANGED=1
    echo unit-changed
  fi
  # Enabled only once a configuration exists (setup.sh writes it after this
  # step): an enabled unit without one would fail at every boot (1.22.48
  # live test: a failed first run left it enabled).  The first start
  # (lib/centrifugo.sh) enables it.
  if [[ -f $CF_CONFIG && $(unit_state) != masked ]]; then systemctl enable "$UNIT.service" >/dev/null 2>&1 || true; fi
  # ROOT/centrifugo (not "current", as the 1.22.48 test builds had): the unit
  # execs it, and the kernel names the process after that path, so ps, top
  # and journald show "centrifugo".  The old link is moved, not just removed:
  # an install whose binary is current is never re-activated.
  if [[ -L $ROOT/current ]]; then
    if [[ -L $CURRENT ]]; then rm -f "$ROOT/current"; else mv -f "$ROOT/current" "$CURRENT"; fi
  fi
  # A file that is not a link (a hand-installed binary) is never replaced.
  install -d -m 755 "$LINK_DIR"
  if [[ -e $l && ! -L $l ]]; then say "$l is not a link; left alone (the unit runs $CURRENT)"
  elif [[ $(readlink "$l" 2>/dev/null) != "$CURRENT" ]]; then ln -sfn "$CURRENT" "$l"
  fi
  return 0
}

# --------------------------------------------------------------- activate
main_pid() { systemctl show -p MainPID --value "$UNIT.service" 2>/dev/null || true; }
healthy() {
  local _
  for _ in $(seq 1 50); do
    curl -fsS -m 2 -o /dev/null "$HEALTH_URL" 2>/dev/null && return 0
    sleep 0.2
  done
  return 1
}
restart_checked() {
  systemctl reset-failed "$UNIT.service" >/dev/null 2>&1 || true
  systemctl restart "$UNIT.service" >/dev/null 2>&1 || return 1
  healthy
}
# Point LINK (current or prev) at TARGET atomically (rename of a new link).
swap_link() { # link target
  ln -sfn "$2" "$1.new"
  mv -Tf "$1.new" "$1"
}
prune_bins() {
  local f keep_c keep_p
  keep_c=$(readlink -f "$CURRENT" 2>/dev/null || true)
  keep_p=$(readlink -f "$PREV" 2>/dev/null || true)
  for f in "$BIN"/centrifugo-*; do
    [[ -f $f ]] || continue
    [[ $f == "$keep_c" || $f == "$keep_p" ]] && continue
    [[ -n $(info_get "$STAGED" centrifugo) && $f == "$BIN/centrifugo-$(info_get "$STAGED" centrifugo)" ]] && continue
    rm -f "$f"
  done
}

cmd_rollback() {
  local p
  need_root
  p=$(readlink "$PREV" 2>/dev/null || true)
  [[ -n $p && -x $ROOT/$p ]] || die "no previous Centrifugo binary to roll back to"
  swap_link "$CURRENT" "$p"
  [[ -f $ROOT/prev.info ]] && cp -f "$ROOT/prev.info" "$INFO"
  rm -f "$RESTART_MARKER"
  if systemctl is-active --quiet "$UNIT.service" || [[ $(unit_state) == enabled && -f $CF_CONFIG ]]; then
    restart_checked || die "Centrifugo did not answer $HEALTH_URL on the previous binary either (journalctl -u $UNIT)"
  fi
  say "Centrifugo: back on ${p#bin/centrifugo-}"
}

cmd_activate() {
  local staged=0 v new old
  need_root
  if [[ -f $STAGED ]]; then
    v=$(info_get "$STAGED" centrifugo)
    [[ -x $BIN/centrifugo-$v ]] || die "staged Centrifugo $v has no binary"
    staged=1
  elif [[ ! -x $CURRENT ]]; then die "no Centrifugo to activate (run: centrifugo-build.sh stage)"
  fi
  if (( staged )); then
    new=bin/centrifugo-$v
    old=$(readlink "$CURRENT" 2>/dev/null || true)
    # The new binary must accept the configuration that will run it.
    if [[ -f $CF_CONFIG ]]; then
      "$BIN/centrifugo-$v" checkconfig -c "$CF_CONFIG" >/dev/null 2>&1 \
        || die "Centrifugo $v rejects $CF_CONFIG (checkconfig); the running binary stays"
    fi
    if [[ $old != "$new" ]]; then
      if [[ -n $old ]]; then
        swap_link "$PREV" "$old"
        [[ -f $INFO ]] && cp -f "$INFO" "$ROOT/prev.info"
      fi
      swap_link "$CURRENT" "$new"
      printf 'binary pid=%s\n' "$(main_pid)" > "$RESTART_MARKER"
    fi
    mv -f "$STAGED" "$INFO"
  fi
  LAYOUT_UNIT_CHANGED=0
  cmd_layout >/dev/null
  if [[ $LAYOUT_UNIT_CHANGED == 1 ]] && systemctl is-active --quiet "$UNIT.service"; then
    [[ -f $RESTART_MARKER ]] || printf 'unit pid=%s\n' "$(main_pid)" > "$RESTART_MARKER"
  fi
  prune_bins
  v=$(info_get "$INFO" centrifugo)
  # setup.sh writes the configuration and owns the one restart.
  if [[ ${CENTRIFUGO_BUILD_NO_START:-0} == 1 ]]; then
    say "Centrifugo $v installed; the restart is left to the caller"
    return 0
  fi
  if ! systemctl is-active --quiet "$UNIT.service"; then
    rm -f "$RESTART_MARKER"
    say "Centrifugo $v installed; centrifugo.service ($(unit_state)) was not started"
    return 0
  fi
  if [[ ! -f $RESTART_MARKER ]]; then
    healthy || die "centrifugo runs but does not answer $HEALTH_URL"
    say "Centrifugo $v already active"
    return 0
  fi
  if restart_checked; then
    rm -f "$RESTART_MARKER"
    say "Centrifugo $v active"
    return 0
  fi
  if grep -qw binary "$RESTART_MARKER" 2>/dev/null && [[ -L $PREV ]]; then
    "$BASH" "$SELF" rollback || true
    die "Centrifugo $v did not answer $HEALTH_URL after its restart; the previous binary is back"
  fi
  rm -f "$RESTART_MARKER"
  die "Centrifugo $v did not answer $HEALTH_URL after its restart (journalctl -u $UNIT)"
}

cmd_update() { cmd_stage "$@"; cmd_activate; }

# ------------------------------------------------------------------ check
cmd_check() {
  local want have
  if ! want=$(resolve_version 2>/dev/null); then
    echo "version lookup failed"; return 2
  fi
  have=$(info_get "$INFO" centrifugo)
  if [[ -z $have || ! -x $CURRENT ]]; then
    if [[ $(info_get "$STAGED" centrifugo) == "$want" ]]; then echo "staged $want is current (waiting for activate)"; return 0; fi
    echo "no build"; return 10
  fi
  if [[ $have != "$want" ]]; then echo "stale: centrifugo $have -> $want"; return 10; fi
  [[ $(info_get "$INFO" arch) == "$(arch)" ]] || { echo "stale: arch $(info_get "$INFO" arch) -> $(arch)"; return 10; }
  echo current
}

cmd_refresh() {
  local rc=0 out
  unit_is_ours || { say "refresh skipped: centrifugo.service is not setup.sh's unit"; return 0; }
  lock_busy && { say "refresh skipped: build lock held"; return 0; }
  out=$(cmd_check 2>/dev/null) || rc=$?
  case $rc in
    0)  ;;
    10) say "Centrifugo refresh: $out"; "$BASH" "$SELF" update || say "Centrifugo refresh: update failed; the running binary keeps serving" ;;
    *)  say "Centrifugo refresh: version lookup failed; the running binary stays" ;;
  esac
  return 0
}

cmd_status() {
  local act
  if [[ -f $INFO ]]; then
    act=$(systemctl is-active "$UNIT.service" 2>/dev/null || true)
    printf 'Centrifugo: %s (%s, %s, checked %s), unit ours=%s (%s, %s)%s%s\n' \
      "$(info_get "$INFO" centrifugo)" "$(info_get "$INFO" arch)" "$(info_get "$INFO" src)" \
      "$(info_get "$INFO" src_check)" "$(unit_is_ours && echo yes || echo no)" "${act:-unknown}" "$(unit_state)" \
      "$( p=$(readlink "$PREV" 2>/dev/null) && printf ', previous %s' "${p#bin/centrifugo-}")" \
      "$( [[ -f $RESTART_MARKER ]] && printf ', restart pending')"
  elif [[ -f $STAGED ]]; then
    printf 'Centrifugo: %s staged, not active\n' "$(info_get "$STAGED" centrifugo)"
  else
    printf 'Centrifugo: not installed\n'
  fi
  return 0
}

dispatch() {
  local cmd=${1:-status}
  shift || true
  case $cmd in
    stage)    cmd_stage "$@" ;;
    activate) cmd_activate ;;
    update)   cmd_update "$@" ;;
    rollback) cmd_rollback ;;
    *) die "internal: $cmd is not a locked command" ;;
  esac
}

main() {
  local cmd=${1:-status}
  case $cmd in
    stage|activate|update|rollback) need_root; run_locked "$@" ;;
    refresh)     cmd_refresh ;;
    check)       cmd_check ;;
    versions)    resolve_all ;;
    layout)      cmd_layout ;;
    ensure-user) cmd_ensure_user ;;
    status)      cmd_status ;;
    unit-text)   unit_text ;;
    *) die "usage: $0 stage [X.Y.Z]|activate|update [X.Y.Z]|rollback|refresh|check|layout|ensure-user|versions|status|unit-text" ;;
  esac
}

[[ ${CENTRIFUGO_BUILD_SOURCE_ONLY:-0} == 1 ]] || main "$@"
