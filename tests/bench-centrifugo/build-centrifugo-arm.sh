#!/usr/bin/env bash
# Build Centrifugo from source for the A/B against the verified release
# binary setup.sh installs (tools/centrifugo-build.sh).  Nothing that serves
# changes: the toolchain lives in /opt/go-bench, the arms in
# /opt/centrifugo-arms/<arm>/centrifugo; arm-centrifugo.sh switches the unit.
#
# Arms (same tag, same Go, the upstream release flags and ldflags):
#   src-v3      CGO_ENABLED=0 GOAMD64=v3 -trimpath, -pgo=off
#   src-v3-pgo  src-v3 plus -pgo=/opt/centrifugo-arms/default.pgo
#   src-v1      optional control: GOAMD64=v1 like the release, so a gap
#               between release and src-v3 can be split into "our build"
#               and "v3" (the release is not reproducible bit for bit: it
#               embeds its own build time and usage-stats secrets)
#
# Go: the version the tag's release workflow builds with (release.yml's
# go-version matrix), so only GOAMD64 and PGO differ from the release; it
# must satisfy go.mod's `go` line (the minimum).  GO_VERSION= overrides.
# The tarball comes from go.dev and must match the SHA-256 go.dev's JSON
# index lists for it.  Modules come through the default GOPROXY and are
# checked against go.sum and sum.golang.org (GOFLAGS=-mod=readonly).
#
# Source: GitHub's archive of the tag, recorded by SHA-256 and accepted only
# when its tree equals `git archive` of the same tag from a clone whose tag
# commit matches `git ls-remote` (an archive is not byte-stable over time,
# the tree is).
#
# PGO profile.  Centrifugo serves pprof only with debug.enabled, which the
# setup.sh config keeps off (and the live unit must not change for a
# profile), so the profile comes from a SEPARATE loopback instance of src-v3
# on 127.0.0.1:18000 (ws) and :18001 (api, health, /debug/pprof), started
# as a transient unit with the live config.json plus environment overrides
# (ports, debug on, memory engine so it never shares the Valkey broker):
#   build-centrifugo-arm.sh profile-start
#   # load it directly, not through nginx: the same sockets and channels as
#   # the run (xf:thread_1 plus xf:user_<N>), Origin: https://xf.test.local,
#   # tokens signed with the live HMAC_SECRET, publishes with the live
#   # API_KEY: tests/bench-centrifugo/ws-load.sh --direct --port 18000 \
#   #   --api http://127.0.0.1:18001 --conns 5000 --rate 100 --duration 90
#   build-centrifugo-arm.sh profile-fetch 60     # while the load runs
#   build-centrifugo-arm.sh profile-stop
#   build-centrifugo-arm.sh build src-v3-pgo
#
# Usage (root, amd64 with AVX2): build-centrifugo-arm.sh [cmd]
#   all (default)   source, toolchain, build src-v3, show
#   source | toolchain | build [src-v3|src-v3-pgo|src-v1] | show
#   profile-start | profile-fetch [SECS] | profile-stop
set -Eeuo pipefail
export LC_ALL=C

CF_VER=${CF_VER:-6.10.4}
REPO=centrifugal/centrifugo
GO_ROOT_DIR=/opt/go-bench
ARMS=/opt/centrifugo-arms
SRC=$ARMS/src/v$CF_VER
PGO_FILE=$ARMS/default.pgo
CF_CONFIG=/etc/centrifugo/config.json
RELEASE_BIN=/usr/local/lib/setup-centrifugo/centrifugo
PGO_UNIT=centrifugo-pgo
PGO_WS_PORT=18000
PGO_API_PORT=18001
MODPATH=github.com/centrifugal/centrifugo/v6

die() { echo "build-centrifugo-arm: $*" >&2; exit 1; }
say() { echo "== $*"; }
fetch() { curl -fsSL --proto '=https' --proto-redir '=https' --retry 3 "$@"; }

[[ $EUID -eq 0 ]] || die "run as root"
[[ $(uname -m) == x86_64 ]] || die "amd64 only (GOAMD64 arms)"

# A GOAMD64=v3 binary refuses to start on a CPU without the v3 set.
cpu_v3() {
  local f flags
  flags=$(grep -m1 '^flags' /proc/cpuinfo)
  for f in avx2 bmi1 bmi2 fma f16c movbe abm; do
    [[ " $flags " == *" $f "* ]] || die "the CPU lacks $f: no x86-64-v3"
  done
}

# ----------------------------------------------------------------- source
cmd_source() {
  local tag=v$CF_VER dl=$ARMS/src/dl git=$ARMS/src/git a b want have arc sum
  install -d -m 755 "$ARMS" "$ARMS/src"
  rm -rf "$dl" "$git" "$SRC" "$ARMS/src/cmp"
  install -d "$dl" "$ARMS/src/cmp" "$SRC"
  arc=$dl/centrifugo-$CF_VER.tar.gz
  fetch -o "$arc" "https://github.com/$REPO/archive/refs/tags/$tag.tar.gz"
  sum=$(sha256sum "$arc" | cut -d' ' -f1)
  # The tag's commit as the remote states it (peeled when annotated).
  want=$(git ls-remote "https://github.com/$REPO.git" "refs/tags/$tag" "refs/tags/$tag^{}" \
    | awk '{ c = $1 } $2 ~ /\^\{\}$/ { p = $1 } END { print (p != "" ? p : c) }')
  [[ $want =~ ^[0-9a-f]{40}$ ]] || die "git ls-remote has no $tag"
  git -c advice.detachedHead=false clone -q --depth 1 --branch "$tag" --single-branch \
    "https://github.com/$REPO.git" "$git"
  have=$(git -C "$git" rev-parse "$tag^{commit}")
  [[ $have == "$want" ]] || die "clone of $tag is $have, ls-remote says $want"
  a=$ARMS/src/cmp/archive; b=$ARMS/src/cmp/git
  install -d "$a" "$b"
  tar -xzf "$arc" --no-same-owner --strip-components=1 -C "$a"
  git -C "$git" archive --format=tar "$tag" | tar -x --no-same-owner -C "$b"
  diff -r -q "$a" "$b" >/dev/null || die "GitHub's archive of $tag differs from the tag's tree"
  tar -xzf "$arc" --no-same-owner --strip-components=1 -C "$SRC"
  {
    printf 'tag=%s\ncommit=%s\narchive=%s\narchive_sha256=%s\n' "$tag" "$have" "${arc##*/}" "$sum"
    printf 'commit_time=%s\n' "$(git -C "$git" log -1 --format=%ct "$tag")"
  } > "$SRC.info"
  rm -rf "$ARMS/src/cmp"
  say "source $tag at $have, archive sha256 $sum (tree equals the tag)"
}

src_info() { awk -F= -v k="$1" '$1 == k { print substr($0, length(k) + 2); exit }' "$SRC.info" 2>/dev/null; }

# -------------------------------------------------------------- toolchain
# release.yml's go-version (the Go the release binary was built with), else
# go.mod's toolchain/go line.
go_version() {
  local v min
  [[ -f $SRC/go.mod ]] || die "no source (run: build-centrifugo-arm.sh source)"
  min=$(awk '$1 == "go" { print $2; exit }' "$SRC/go.mod")
  v=${GO_VERSION:-}
  [[ -n $v ]] || v=$(sed -nE 's/^[[:space:]]*go-version:[[:space:]]*\[?[[:space:]]*"?([0-9]+\.[0-9]+(\.[0-9]+)?)"?.*/\1/p' \
    "$SRC/.github/workflows/release.yml" 2>/dev/null | sed -n 1p)
  [[ -n $v ]] || v=$(awk '$1 == "toolchain" { sub(/^go/, "", $2); print $2; exit }' "$SRC/go.mod")
  [[ -n $v ]] || v=$min
  [[ $v =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || die "odd Go version '$v'"
  [[ $(printf '%s\n%s\n' "$min" "$v" | sort -V | sed -n 1p) == "$min" ]] || die "Go $v is older than go.mod's $min"
  printf '%s' "$v"
}
goroot() { printf '%s/go%s/go' "$GO_ROOT_DIR" "$(go_version)"; }

cmd_toolchain() {
  local v line file sum tar dir
  v=$(go_version)
  dir=$GO_ROOT_DIR/go$v
  if [[ -x $dir/go/bin/go && $("$dir/go/bin/go" env GOVERSION 2>/dev/null) == "go$v" ]]; then
    say "Go $v already in $dir"; return 0
  fi
  line=$(fetch 'https://go.dev/dl/?mode=json&include=all' | python3 -I -c '
import json, sys
want = sys.argv[1]
for r in json.load(sys.stdin):
    if r.get("version") == want:
        for f in r.get("files", []):
            if f.get("os") == "linux" and f.get("arch") == "amd64" and f.get("kind") == "archive":
                print(f["filename"], f["sha256"]); sys.exit(0)
sys.exit(1)' "go$v") || die "go.dev lists no linux-amd64 archive of go$v"
  read -r file sum <<<"$line"
  [[ $file =~ ^go[0-9.]+\.linux-amd64\.tar\.gz$ && $sum =~ ^[0-9a-f]{64}$ ]] || die "odd go.dev entry: $line"
  install -d -m 755 "$GO_ROOT_DIR"
  tar=$GO_ROOT_DIR/$file
  fetch -o "$tar.part" "https://go.dev/dl/$file"
  printf '%s  %s\n' "$sum" "$tar.part" | sha256sum -c --quiet - || die "$file does not match go.dev's SHA-256"
  mv -f "$tar.part" "$tar"
  rm -rf "$dir"; install -d "$dir"
  tar -xzf "$tar" --no-same-owner -C "$dir"
  [[ $("$dir/go/bin/go" env GOVERSION) == "go$v" ]] || die "$dir does not report go$v"
  printf 'go=%s\nfile=%s\nsha256=%s\n' "$v" "$file" "$sum" > "$dir.info"
  say "Go $v in $dir (sha256 $sum)"
}

# ------------------------------------------------------------------ build
# The release's ldflags, read from the tag's .goreleaser.yml: Version is the
# goreleaser version (no v), ReleaseTime the tag commit's time (the release
# uses its build time), the usage-stats endpoint and token empty (CI
# secrets; usage_stats is disabled in setup.sh's config anyway).  Any
# template left over means upstream changed the recipe: look again.
release_ldflags() {
  local y=$SRC/.goreleaser.yml l t
  t=$(src_info commit_time)
  [[ $t =~ ^[0-9]+$ ]] || die "no tag commit time in $SRC.info"
  grep -qE '^[[:space:]]*-[[:space:]]*-trimpath[[:space:]]*$' "$y" || die ".goreleaser.yml no longer builds with -trimpath"
  grep -qE '^[[:space:]]*-[[:space:]]*CGO_ENABLED=0[[:space:]]*$' "$y" || die ".goreleaser.yml no longer sets CGO_ENABLED=0"
  grep -qE '^[[:space:]]*tags:' "$y" && die ".goreleaser.yml sets build tags now: mirror them"
  l=$(sed -nE 's/^[[:space:]]*ldflags:[[:space:]]*(.*)$/\1/p' "$y" | sed -n 1p)
  [[ -n $l ]] || die ".goreleaser.yml has no single-line ldflags"
  l=$(sed -E \
    -e "s/\\{\\{ *\\.Version *\\}\\}/$CF_VER/g" \
    -e 's/\{\{ *\.Env\.STATS_(ENDPOINT|TOKEN) *\}\}//g' \
    -e "s/\\{\\{ *\\.Env\\.UNIX_NOW *\\}\\}/$t/g" <<<"$l")
  [[ $l != *'{{'* ]] || die "unmapped template in the release ldflags: $l"
  [[ $l == *"$MODPATH/internal/build.Version=$CF_VER"* ]] || die "the release ldflags no longer set the version"
  printf '%s' "$l"
}

cmd_build() {
  local arm=${1:-src-v3} amd64=v3 pgo=off gr ld out
  case $arm in
    src-v3) ;;
    src-v1) amd64=v1 ;;
    src-v3-pgo)
      [[ -s $PGO_FILE ]] || die "no $PGO_FILE (profile-start, load, profile-fetch)"
      pgo=$PGO_FILE ;;
    *) die "unknown arm $arm (src-v3, src-v3-pgo, src-v1)" ;;
  esac
  [[ $amd64 == v3 ]] && cpu_v3
  gr=$(goroot)
  [[ -x $gr/bin/go ]] || die "no Go in $gr (run: build-centrifugo-arm.sh toolchain)"
  ld=$(release_ldflags)
  out=$ARMS/$arm
  install -d -m 755 "$out"
  say "building $arm (GOAMD64=$amd64, -pgo=$pgo) with $("$gr/bin/go" env GOVERSION)"
  # -pgo=off for the plain arms: Go's default -pgo=auto would pick up a
  # default.pgo dropped into the tree.  GOTOOLCHAIN=local: never a silent
  # toolchain download behind the pinned one.
  ( cd "$SRC" && env PATH="$gr/bin:$PATH" GOROOT="$gr" \
      GOPATH=$GO_ROOT_DIR/gopath GOMODCACHE=$GO_ROOT_DIR/gopath/pkg/mod GOCACHE=$GO_ROOT_DIR/cache \
      GOTOOLCHAIN=local GOFLAGS=-mod=readonly CGO_ENABLED=0 GOOS=linux GOARCH=amd64 GOAMD64=$amd64 \
      "$gr/bin/go" build -trimpath -pgo="$pgo" -ldflags "$ld" -o "$out/centrifugo.new" . )
  chmod 755 "$out/centrifugo.new"
  "$out/centrifugo.new" version | grep -qF "$CF_VER" || die "$arm does not report $CF_VER"
  mv -f "$out/centrifugo.new" "$out/centrifugo"
  {
    printf 'arm=%s\ncentrifugo=%s\ncommit=%s\narchive_sha256=%s\n' "$arm" "$CF_VER" "$(src_info commit)" "$(src_info archive_sha256)"
    printf 'go=%s\nGOAMD64=%s\npgo=%s\n' "$("$gr/bin/go" env GOVERSION)" "$amd64" "$pgo"
    [[ $pgo == off ]] || printf 'pgo_sha256=%s\n' "$(sha256sum "$pgo" | cut -d' ' -f1)"
    printf 'ldflags=%s\nsha256=%s\nbuilt=%s\n' "$ld" "$(sha256sum "$out/centrifugo" | cut -d' ' -f1)" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  } > "$out/build.info"
  show_one "$arm" "$out/centrifugo"
}

show_one() { # label binary
  printf '%-11s %s  %s  %s\n' "$1" "$(sha256sum "$2" | cut -d' ' -f1)" "$("$2" version 2>&1 | head -1)" "$(readlink -f "$2")"
}
cmd_show() {
  local a
  [[ -x $RELEASE_BIN ]] && show_one release "$RELEASE_BIN"
  for a in src-v1 src-v3 src-v3-pgo; do
    [[ -x $ARMS/$a/centrifugo ]] && show_one "$a" "$ARMS/$a/centrifugo"
  done
  return 0
}

# ---------------------------------------------------------------- profile
port_busy() { [[ -n $(ss -Hltn "sport = :$1" 2>/dev/null) ]]; }

cmd_profile_start() {
  local bin=$ARMS/src-v3/centrifugo nofile _
  [[ -x $bin ]] || die "no $bin (build src-v3 first: the profile must come from the code PGO will optimise)"
  [[ -r $CF_CONFIG ]] || die "no $CF_CONFIG (setup.sh --centrifugo first)"
  systemctl is-active --quiet "$PGO_UNIT" && die "$PGO_UNIT already runs (profile-stop)"
  port_busy "$PGO_WS_PORT" && die "127.0.0.1:$PGO_WS_PORT is taken"
  port_busy "$PGO_API_PORT" && die "127.0.0.1:$PGO_API_PORT is taken"
  # The live unit's nofile, so the instance holds as many sockets as the run.
  nofile=$(systemctl show -p LimitNOFILE --value centrifugo 2>/dev/null || true)
  [[ $nofile =~ ^[0-9]+$ ]] || nofile=65536
  # No EnvironmentFile: /etc/default/centrifugo would win over --setenv and
  # could move the ports.  Loopback stays from config.json.
  systemd-run --quiet --unit="$PGO_UNIT" --collect \
    -p User=centrifugo -p Group=centrifugo -p LimitNOFILE="$nofile" \
    --setenv=CENTRIFUGO_HTTP_SERVER_PORT="$PGO_WS_PORT" \
    --setenv=CENTRIFUGO_HTTP_SERVER_INTERNAL_PORT="$PGO_API_PORT" \
    --setenv=CENTRIFUGO_DEBUG_ENABLED=true \
    --setenv=CENTRIFUGO_ENGINE_TYPE=memory \
    "$bin" -c "$CF_CONFIG"
  for _ in $(seq 1 50); do
    curl -fsS -m 2 -o /dev/null "http://127.0.0.1:$PGO_API_PORT/health" 2>/dev/null && break
    sleep 0.2
  done
  curl -fsS -m 2 -o /dev/null "http://127.0.0.1:$PGO_API_PORT/health" || die "$PGO_UNIT did not answer :$PGO_API_PORT/health (journalctl -u $PGO_UNIT)"
  ss -Hltnp 2>/dev/null | grep -E ":($PGO_WS_PORT|$PGO_API_PORT) " | grep -v '127\.0\.0\.1:' \
    && { systemctl stop "$PGO_UNIT"; die "$PGO_UNIT listened beyond loopback; stopped"; }
  say "$PGO_UNIT ($bin) on ws 127.0.0.1:$PGO_WS_PORT, api/health/pprof 127.0.0.1:$PGO_API_PORT"
}

# A CPU profile over SECS seconds of load.  pprof is served on the internal
# port when one is set; the external port is the fallback.
cmd_profile_fetch() {
  local secs=${1:-60} p url
  [[ $secs =~ ^[1-9][0-9]*$ ]] || die "seconds must be a positive integer"
  systemctl is-active --quiet "$PGO_UNIT" || die "$PGO_UNIT is not running (profile-start)"
  for p in "$PGO_API_PORT" "$PGO_WS_PORT"; do
    url="http://127.0.0.1:$p/debug/pprof/profile?seconds=$secs"
    say "profiling $secs s via :$p (keep the load running)"
    if curl -fsS -m $(( secs + 30 )) -o "$PGO_FILE.new" "$url" 2>/dev/null; then
      # A pprof profile is gzipped protobuf; an HTML error page is not.
      [[ $(head -c2 "$PGO_FILE.new" | od -An -tx1 | tr -d ' \n') == 1f8b ]] || die "$url did not return a profile"
      mv -f "$PGO_FILE.new" "$PGO_FILE"
      say "$PGO_FILE ($(stat -c %s "$PGO_FILE") bytes, sha256 $(sha256sum "$PGO_FILE" | cut -d' ' -f1))"
      return 0
    fi
  done
  rm -f "$PGO_FILE.new"
  die "no pprof endpoint answered on :$PGO_API_PORT or :$PGO_WS_PORT"
}

cmd_profile_stop() {
  systemctl stop "$PGO_UNIT" 2>/dev/null || true
  systemctl reset-failed "$PGO_UNIT" 2>/dev/null || true
  say "$PGO_UNIT stopped"
}

cmd=${1:-all}
shift || true
case $cmd in
  all)           cmd_source; cmd_toolchain; cmd_build src-v3; cmd_show ;;
  source)        cmd_source ;;
  toolchain)     cmd_toolchain ;;
  build)         cmd_build "$@" ;;
  show)          cmd_show ;;
  profile-start) cmd_profile_start ;;
  profile-fetch) cmd_profile_fetch "$@" ;;
  profile-stop)  cmd_profile_stop ;;
  *) die "usage: $0 all|source|toolchain|build [src-v3|src-v3-pgo|src-v1]|show|profile-start|profile-fetch [SECS]|profile-stop" ;;
esac
