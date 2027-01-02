#!/usr/bin/env bash
# Unit tests for setup.sh --centrifugo (1.22.48): the release-binary tool
# (tools/centrifugo-build.sh: fetch and fail-closed verification against
# checksums.txt, GitHub's asset digest, the host's own record and the
# project mirror, cosign when installed, single-member extraction, the v6
# version policy, activation with checkconfig and rollback, the hardened
# unit text), and lib/centrifugo.sh (secrets
# generated once and never sourced, takeover import, rotation, the rendered
# config.json, the cheapest reload, the loopback check, foreign units and
# busy ports, origins from the add-on's vhosts, the nginx include with its
# nginx -t rollback, the XenForo config.php block, the credentials file,
# the handshake probe, the removed engine= option, purge, the dry-run
# plan), and the
# integration points (nginx connection table, nofile plan, memory booking,
# profile-reset pins, watchdog, purge order, shared build units, no
# automatic refresh, diagnostics redaction).
# No root, no services and no system changes are required: systemctl,
# curl, ss, sleep and php are fakes on PATH, chown, getent and nginx -t
# are shell functions, every path is a test hook
# under a private /tmp directory, and no value of a fake secret ever
# reaches a fake command's argv.
# Usage: bash tests/unit/t-centrifugo.sh
# The suites assign globals the sourced helpers read; ShellCheck cannot
# follow that across the source boundary.  The stubs are called indirectly.
# shellcheck disable=SC2034,SC2317,SC2329,SC2016
set -Eeuo pipefail

# tests/test-tuning.sh sources every unit file in a subshell after it has
# sourced setup.sh itself; setup.sh cannot be sourced twice, so run this
# file in a fresh shell instead.
if [[ -n ${SCRIPT_VERSION:-} ]]; then
  exec bash "${BASH_SOURCE[0]}"
fi

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
USS_REPO=$ROOT
PASS=0
FAIL=0
TMP=$(mktemp -d /tmp/setup-test-centrifugo.XXXXXX)
trap 'rm -rf -- "$TMP"' EXIT

STUB=$TMP/stub                 # fake commands (PATH)
export CF_STUB=$TMP/stub-state # their state and call logs
mkdir -p "$STUB" "$CF_STUB" "$TMP/units" "$TMP/etc" "$TMP/www" "$TMP/nginx/conf.d" \
  "$TMP/nginx/h5bp/location" "$TMP/nginx/http.d" "$TMP/root" "$TMP/wd-state"

export SETUP_TEST_SOURCE_ONLY=1
export SETUP_STATE_DIR="$TMP/state"
export CENTRIFUGO_ETC=$TMP/etc/centrifugo CENTRIFUGO_DEFAULTS=$TMP/etc/default-centrifugo
export CENTRIFUGO_CREDENTIALS=$TMP/root/centrifugo-credentials.txt CENTRIFUGO_NGINX_ETC=$TMP/nginx
export CENTRIFUGO_BUILD_ROOT=$TMP/cf-root CENTRIFUGO_BUILD_SYSTEMD_DIR=$TMP/units
export CENTRIFUGO_BUILD_CACHE=$TMP/cf-cache CENTRIFUGO_BUILD_LINK_DIR=$TMP/links
export VALKEY_BUILD_SYSTEMD_DIR=$TMP/units
export SETUP_WWW_ROOT=$TMP/www SETUP_TUNING_FILE=$TMP/setup-tuning
export SETUP_WATCHDOG_SYSTEMD_DIR=$TMP/wd-units SETUP_WATCHDOG_UNIT_DIRS=$TMP/wd-units
export SETUP_WATCHDOG_STATE_DIR=$TMP/wd-state SETUP_WATCHDOG_BIN=$TMP/wd-bin
export SETUP_WATCHDOG_CENTRIFUGO_HEALTH=http://127.0.0.1:8001/health
export CENTRIFUGO_RUN_DIR=$TMP/run SETUP_WATCHDOG_CENTRIFUGO_SLOT=$TMP/cf-root/active-b
export NOFILE_NR_OPEN=1048576
unset CENTRIFUGO CENTRIFUGO_VERSION CENTRIFUGO_DOMAINS CENTRIFUGO_PREFIXES CENTRIFUGO_CONNS \
  CENTRIFUGO_XF CENTRIFUGO_NGINX SETUP_CENTRIFUGO SETUP_CENTRIFUGO_VERSION \
  SETUP_CENTRIFUGO_DOMAINS SETUP_CENTRIFUGO_PREFIXES SETUP_CENTRIFUGO_CONNS SETUP_CENTRIFUGO_XF \
  SETUP_CENTRIFUGO_NGINX NGINX_CENTRIFUGO_CONNS
# shellcheck disable=SC1090,SC1091
source "$ROOT/setup.sh"
trap - ERR
trap 'rm -rf -- "$TMP"' EXIT
set +e

t_pass() { PASS=$((PASS + 1)); printf 'PASS  %s\n' "$*"; }
t_fail() {
  FAIL=$((FAIL + 1))
  printf 'FAIL  %s\n' "$*"
  printf '::error file=tests/unit/t-centrifugo.sh,title=Centrifugo test failed::%s\n' "$*"
}
check() {
  local desc=$1
  shift
  if "$@"; then t_pass "$desc"; else t_fail "$desc"; fi
}
not() { ! "$@"; }
quiet() { "$@" >/dev/null 2>&1; }
quiet_not() { ! "$@" >/dev/null 2>&1; }
has() { [[ $1 == *"$2"* ]]; }
lacks() { [[ $1 != *"$2"* ]]; }
eq() { [[ $1 == "$2" ]]; }
line_in() { grep -qxF -- "$2" "$1"; }
no_line() { ! grep -qxF -- "$2" "$1"; }
md5() { md5sum "$1" 2>/dev/null | awk '{ print $1 }'; }
hex96() { [[ $1 =~ ^[0-9a-f]{96}$ ]]; }
no_hex96() { ! grep -qE '[0-9a-f]{96}' <<<"$1"; }

ALL_SRC_FILE=$TMP/all-source.sh
cat "$ROOT/setup.sh" "$ROOT"/lib/*.sh > "$ALL_SRC_FILE"

# ---------------------------------------------------------------------------
# Fakes
# ---------------------------------------------------------------------------
# systemctl: state in $CF_STUB/active, every call in systemctl.log.
cat > "$STUB/systemctl" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$CF_STUB/systemctl.log"
case ${1:-} in
  is-active)
    if [[ -f $CF_STUB/active ]]; then [[ $* == *--quiet* ]] || echo active; exit 0; fi
    [[ $* == *--quiet* ]] || echo inactive; exit 3 ;;
  is-enabled) echo enabled ;;
  show) echo "${CF_STUB_PID:-4242}" ;;
  start|restart) [[ -f $CF_STUB/start-fails ]] && exit 1; : > "$CF_STUB/active" ;;
  stop) rm -f "$CF_STUB/active" ;;
  kill) [[ -f $CF_STUB/kill-fails ]] && exit 1 ;;
  disable) [[ $* == *--now* ]] && rm -f "$CF_STUB/active" ;;
esac
exit 0
EOF
# curl: argv to curl.argv, stdin of "-H @-" calls to curl.stdin.  /health
# answers while $CF_STUB/healthy exists (and current does not point at
# the binary named in unhealthy-target); the WebSocket probe prints the
# codes in ws-good / ws-evil.
cat > "$STUB/curl" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$CF_STUB/curl.argv"
args=" $* "
if [[ $args == *" -H @- "* ]]; then
  cat >> "$CF_STUB/curl.stdin"
  printf '{"result":{"nodes":[{"name":"n1","num_clients":7},{"name":"n2","num_clients":5}]}}'
  exit 0
fi
case $args in
  *"/connection/websocket"*)
    if [[ $args == *"Origin: https://evil.example"* ]]; then cat "$CF_STUB/ws-evil" 2>/dev/null || printf 403
    else cat "$CF_STUB/ws-good" 2>/dev/null || printf 101; fi
    exit 0 ;;
  *"/health"*)
    if [[ -f $CF_STUB/unhealthy-target && -n ${CF_STUB_ROOT:-} ]] \
       && [[ $(readlink "$CF_STUB_ROOT/centrifugo" 2>/dev/null) == "$(cat "$CF_STUB/unhealthy-target")" ]]; then exit 7; fi
    [[ -f $CF_STUB/healthy ]] && exit 0
    exit 7 ;;
esac
exit 7
EOF
printf '#!/bin/sh\ncat "$CF_STUB/ss.out" 2>/dev/null\nexit 0\n' > "$STUB/ss"
printf '#!/bin/sh\nexit 0\n' > "$STUB/sleep"
printf '#!/bin/sh\n[ -f "$CF_STUB/php-l-fails" ] && { echo "PHP Parse error" >&2; exit 255; }\nexit 0\n' > "$STUB/php"
chmod 755 "$STUB"/*
export PATH="$STUB:$PATH"

# A fake release binary: "version" reports V, "checkconfig" fails while
# $CF_STUB/checkconfig-fails (or checkconfig-fails-V) exists.
mk_fake_bin() { # path version
  cat > "$1" <<EOF
#!/bin/bash
case \${1:-} in
  version) printf 'Centrifugo v%s (Go version: go1.25.4)\n' '$2' ;;
  checkconfig) printf '%s %s\n' '$2' "\$*" >> "\$CF_STUB/checkconfig.log"
    # As the real binary (1.22.48 live test): the config format comes from
    # the file extension, so "config.json.new" is refused.
    case \${!#} in *.json|*.yaml|*.yml|*.toml) ;; *) echo "error reading config file \${!#}: Unsupported Config Type" >&2; exit 1 ;; esac
    if [[ -f \$CF_STUB/checkconfig-fails || -f \$CF_STUB/checkconfig-fails-$2 ]]; then echo 'config error' >&2; exit 1; fi ;;
esac
exit 0
EOF
  chmod 755 "$1"
}

chown() { printf '%s\n' "$*" >> "$CF_STUB/chown.log"; return 0; }
getent() { return 0; }
php_cli_path() { printf '%s' "$STUB/php"; }
nginx_test_tree() { printf '%s\n' "$*" >> "$CF_STUB/nginx-t.log"; [[ ! -f $CF_STUB/nginx-t-fails ]]; }
setup_build_remove_shared_units_if_last() { printf '%s\n' "$*" >> "$CF_STUB/shared-units.log"; return 0; }
mem_total_mb() { printf '%s' "${CF_TEST_MEM_MB:-8192}"; }
stub_reset() { rm -rf "$CF_STUB"; mkdir -p "$CF_STUB"; : > "$CF_STUB/healthy"; }
calls() { cat "$CF_STUB/systemctl.log" 2>/dev/null; }
# Calls that change a unit (is-active / show only read).
changing_calls() { grep -E '^(start|restart|stop|kill|reload|reset-failed|disable|enable|daemon-reload)' "$CF_STUB/systemctl.log" 2>/dev/null || true; }
stub_reset

# The JSON value of config.json at a perl expression ($d is the document).
cfj() { perl -MJSON::PP -e 'local $/; open my $f, "<", $ARGV[0] or exit 2; my $d = JSON::PP->new->decode(<$f>); '"$2" "$1" 2>/dev/null; }

# ===========================================================================
# Part 1: tools/centrifugo-build.sh
# ===========================================================================
TT=$TMP/tool
mkdir -p "$TT/srv" "$TT/mirror" "$TT/fx"
V=6.10.4
TAR=centrifugo_${V}_linux_amd64.tar.gz
SUMS=centrifugo_${V}_checksums.txt
# The release tarball as upstream ships it (CHANGELOG, LICENSE, README,
# the binary, all at the top level), and the hostile variants.
mk_tar() { # name kind -> $TT/fx/name
  local d=$TT/fx/$1.d
  rm -rf "$d"; mkdir -p "$d"
  case $2 in
    good) mk_fake_bin "$d/centrifugo" "$V"; printf 'MIT\n' > "$d/LICENSE"; printf '# c\n' > "$d/README.md"; printf '# log\n' > "$d/CHANGELOG.md" ;;
    wrongver) mk_fake_bin "$d/centrifugo" 6.9.0 ;;
    symlink) printf 'x\n' > "$d/target"; ln -s target "$d/centrifugo" ;;
    hardlink) mk_fake_bin "$d/aaa" "$V"; ln "$d/aaa" "$d/centrifugo" ;;
    nomember) printf 'MIT\n' > "$d/LICENSE" ;;
    evil) mk_fake_bin "$d/centrifugo" "$V"; printf '# evil\n' >> "$d/centrifugo" ;;
  esac
  ( cd "$d" && tar czf "$TT/fx/$1" --owner=0 --group=0 * )
}
for k in good wrongver symlink hardlink nomember evil; do mk_tar "$k.tgz" "$k"; done
GOOD_SHA=$(sha256sum "$TT/fx/good.tgz" | awk '{ print $1 }')
printf '%s  %s\n%s  %s\n' "$(printf 'x' | sha256sum | awk '{ print $1 }')" "centrifugo_${V}_linux_arm64.tar.gz" "$GOOD_SHA" "$TAR" > "$TT/fx/sums"
SUMS_SHA=$(sha256sum "$TT/fx/sums" | awk '{ print $1 }')

# Runs SNIPPET with the tool sourced (SOURCE_ONLY) and every path a hook
# under $TT/run; the network (http_get, gh_digest, git_latest) is faked.
tool_env() {
  export CENTRIFUGO_BUILD_SOURCE_ONLY=1 CENTRIFUGO_BUILD_ROOT=$TT/run/root CENTRIFUGO_BUILD_CACHE=$TT/run/cache \
    CENTRIFUGO_BUILD_UNIT_DIR=$TT/run/units CENTRIFUGO_BUILD_LINK_DIR=$TT/run/links CENTRIFUGO_BUILD_ETC=$TT/run/etc \
    CENTRIFUGO_BUILD_DEFAULTS=$TT/run/default-centrifugo CENTRIFUGO_BUILD_TUNING_FILE=$TT/run/setup-tuning \
    CENTRIFUGO_BUILD_CONF=$USS_REPO/centrifugo-build.conf CENTRIFUGO_BUILD_ARCH=amd64 \
    CENTRIFUGO_BUILD_HEALTH_URL=http://127.0.0.1:8001/health SETUP_BUILD_LOCK_HELD=1 \
    SETUP_BUILD_MIRROR=${TOOL_MIRROR:-off} CF_STUB_ROOT=$TT/run/root
}
tool_fakes() {
  set +eE; trap - ERR
  need_root() { :; }
  cmd_ensure_user() { :; }
  chown() { :; }
  install() { local -a a=(); while (( $# )); do case $1 in -o|-g) shift 2 ;; *) a+=("$1"); shift ;; esac; done; command install "${a[@]}"; }
  http_get() {
    local d=$TT/srv f
    [[ $1 == https://mirror.example/* ]] && d=$TT/mirror
    f=$d/${1##*/}
    printf '%s\n' "$1" >> "$TT/run/http.log"
    [[ -f $f ]] || return 22
    if [[ -n ${2:-} ]]; then cp "$f" "$2"; else cat "$f"; fi
  }
  gh_digest() {
    case $3 in
      *checksums.txt) cat "$TT/run/gh-sums" 2>/dev/null ;;
      *.tar.gz) cat "$TT/run/gh-tar" 2>/dev/null ;;
    esac
    return 0
  }
  git_latest() { printf '%s\n' v5.4.9 v6.10.4 v6.12.3 v7.0.1 v6.13.0-rc.1 | sed -nE "s/$2/\\1/p" | sort -V | tail -n 1; }
}
tool_fresh() { # wipe the run dir, serve the good release
  rm -rf "$TT/run" "$TT/srv"/* "$TT/mirror"/*; mkdir -p "$TT/run/etc" "$TT/run/units"
  cp "$TT/fx/good.tgz" "$TT/srv/$TAR"; cp "$TT/fx/sums" "$TT/srv/$SUMS"
  printf '%s' "$SUMS_SHA" > "$TT/run/gh-sums"; printf '%s' "$GOOD_SHA" > "$TT/run/gh-tar"
}

# fetch_centrifugo under SCENARIO -> "ok:<check>" or "refused".
fetch_case() (
  tool_fresh
  case $1 in
    github) ;;
    gh-differs) printf '%064d' 1 > "$TT/run/gh-tar" ;;
    tar-swapped) cp "$TT/fx/evil.tgz" "$TT/srv/$TAR" ;;
    sums-swapped) printf '%064d' 2 > "$TT/run/gh-sums" ;;
    nogh-nopin) : > "$TT/run/gh-sums"; : > "$TT/run/gh-tar" ;;
    nogh-pin) : > "$TT/run/gh-sums"; : > "$TT/run/gh-tar"; mkdir -p "$TT/run/cache/sums"; printf '%s' "$GOOD_SHA" > "$TT/run/cache/sums/$TAR" ;;
    nogh-badpin) : > "$TT/run/gh-sums"; : > "$TT/run/gh-tar"; mkdir -p "$TT/run/cache/sums"; printf '%064d' 3 > "$TT/run/cache/sums/$TAR" ;;
    mirror-good) rm -f "$TT/srv/$TAR"; cp "$TT/fx/good.tgz" "$TT/mirror/$TAR" ;;
    mirror-evil) rm -f "$TT/srv/$TAR"; cp "$TT/fx/evil.tgz" "$TT/mirror/$TAR" ;;
    cosign-ok|cosign-fail) printf '{}' > "$TT/srv/$SUMS.sigstore.json" ;;
    cosign-nobundle) ;;
  esac
  TOOL_MIRROR=off
  [[ $1 == mirror-* ]] && TOOL_MIRROR=https://mirror.example
  tool_env
  # shellcheck disable=SC1090,SC1091
  source "$USS_REPO/tools/centrifugo-build.sh" >/dev/null 2>&1
  tool_fakes
  case $1 in
    cosign-*) cosign() { case $1 in version) printf 'GitVersion:    v3.0.2\n' ;; verify-blob) [[ $CASE == cosign-ok ]] ;; esac; } ;;
  esac
  CASE=$1
  local out
  if out=$(fetch_centrifugo "$V" 2>/dev/null) && [[ -s ${out%% *} ]]; then printf 'ok:%s' "${out##* }"; else printf refused; fi
)
check "fetch: checksums.txt and the tarball match GitHub's digests -> accepted (github+checksums)" eq "$(fetch_case github)" "ok:github+checksums"
check "fetch: GitHub's asset digest differs from checksums.txt -> refused" eq "$(fetch_case gh-differs)" refused
check "fetch: a tarball that is not the one checksums.txt lists -> refused" eq "$(fetch_case tar-swapped)" refused
check "fetch: a checksums.txt that is not the one GitHub recorded -> refused" eq "$(fetch_case sums-swapped)" refused
check "fetch: GitHub's API unreachable and no hash recorded on this host -> refused" eq "$(fetch_case nogh-nopin)" refused
check "fetch: GitHub's API unreachable, the host's earlier record matches -> accepted (pin+checksums)" eq "$(fetch_case nogh-pin)" "ok:pin+checksums"
check "fetch: GitHub's API unreachable, the host's record differs -> refused" eq "$(fetch_case nogh-badpin)" refused
check "fetch: the project mirror serves the same file -> accepted" eq "$(fetch_case mirror-good)" "ok:github+checksums"
check "fetch: the project mirror serves another file -> refused" eq "$(fetch_case mirror-evil)" refused
check "fetch: cosign v3 installed and the bundle verifies -> +cosign" eq "$(fetch_case cosign-ok)" "ok:github+checksums+cosign"
check "fetch: cosign installed and the bundle fails -> refused" eq "$(fetch_case cosign-fail)" refused
check "fetch: cosign installed and no bundle -> refused" eq "$(fetch_case cosign-nobundle)" refused
if ! command -v cosign >/dev/null 2>&1; then
  check "fetch: without cosign the check is skipped (no +cosign)" eq "$(fetch_case github)" "ok:github+checksums"
fi

# extract_binary on each tarball -> "ok:<files in dest>" or "refused".
extract_case() (
  tool_fresh; tool_env
  # shellcheck disable=SC1090,SC1091
  source "$USS_REPO/tools/centrifugo-build.sh" >/dev/null 2>&1
  tool_fakes
  local d=$TT/run/x
  mkdir -p "$d"
  if ( extract_binary "$TT/fx/$1.tgz" "$V" "$d" ) >/dev/null 2>&1; then
    printf 'ok:%s:%s' "$(find "$d" -mindepth 1 | sed "s|^$d/||" | tr '\n' ' ')" "$(stat -c '%a' "$d/centrifugo")"
  else printf refused; fi
)
check "extract: the real layout (CHANGELOG, LICENSE, README, binary) gives the binary alone, 0755" eq "$(extract_case good)" "ok:centrifugo :755"
check "extract: a symlink member 'centrifugo' is refused" eq "$(extract_case symlink)" refused
check "extract: a hard-link member 'centrifugo' is refused" eq "$(extract_case hardlink)" refused
check "extract: a tarball without the member is refused" eq "$(extract_case nomember)" refused
check "extract: a binary that does not report v${V} is refused" eq "$(extract_case wrongver)" refused

# resolve_version under WANT [tuning-line] [build.info version] -> version or "refused".
resolve_case() (
  tool_fresh; tool_env
  export CENTRIFUGO_BUILD_WANT=$1
  [[ -n ${2:-} ]] && printf '%s\n' "$2" > "$TT/run/setup-tuning"
  # shellcheck disable=SC1090,SC1091
  source "$USS_REPO/tools/centrifugo-build.sh" >/dev/null 2>&1
  tool_fakes
  [[ ${4:-} == offline ]] && git_latest() { return 0; }
  if [[ -n ${3:-} ]]; then mkdir -p "$TT/run/root"; printf 'centrifugo=%s\n' "$3" > "$TT/run/root/build.info"; fi
  local v
  if v=$(resolve_version 2>/dev/null); then printf '%s' "$v"; else printf refused; fi
)
CONFV=$(awk -F= '$1 == "CENTRIFUGO_VERSION" { print $2 }' "$ROOT/centrifugo-build.conf")
check "versions: the conf builds the latest 6.x by default (1.22.70)" eq "$CONFV" latest
# The fakes publish 6.12.3 as the newest v6 tag.
[[ $CONFV == latest ]] && CONFV=6.12.3
check "versions: pin is the conf's version" eq "$(resolve_case pin)" "$CONFV"
check "versions: with no WANT (the timer) the host pin wins over the conf (quotes stripped, never sourced)" \
  eq "$(resolve_case '' 'CENTRIFUGO_VERSION="6.9.1"'),$(resolve_case '' 'CENTRIFUGO_VERSION=6.9.2'),$(resolve_case '' 'CENTRIFUGO_VERSION=pin')" "6.9.1,6.9.2,$CONFV"
check "versions: an explicit version=pin is the conf, never the host's older pin (applied in the same run)" \
  eq "$(resolve_case pin 'CENTRIFUGO_VERSION="6.9.1"')" "$CONFV"
check "versions: an exact v6 version is taken" eq "$(resolve_case 6.11.0)" 6.11.0
check "versions: v5 and v7 are refused" eq "$(resolve_case 5.4.0),$(resolve_case 7.0.0)" "refused,refused"
check "versions: latest is the newest stable v6 (never v7, never a pre-release)" eq "$(resolve_case latest)" 6.12.3
check "versions: latest offline keeps the active version, refuses without one" \
  eq "$(resolve_case latest '' 6.10.4 offline),$(resolve_case latest '' '' offline)" "6.10.4,refused"
check "versions: a malformed host pin is refused" eq "$(resolve_case '' 'CENTRIFUGO_VERSION=6.x')" refused
out=$( tool_fresh; tool_env; source "$USS_REPO/tools/centrifugo-build.sh" >/dev/null 2>&1; tool_fakes; ( cmd_stage 7.0.1 ) >/dev/null 2>&1 && echo staged || echo refused )
check "stage: a v7 version is refused before any download" eq "$out" refused

# ---------------------------------------------------------------------------
# Activation, rollback, layout
# ---------------------------------------------------------------------------
# A host running 6.10.4 with 6.11.0 verified and staged.  The rollback
# re-runs the tool as a new process: $TT/rerun sources it with the same
# hooks (need_root and the user creation stubbed).
cat > "$TT/rerun" <<'EOF'
#!/bin/bash
export CENTRIFUGO_BUILD_SOURCE_ONLY=1
tool=$1; shift
source "$tool"
set +eE; trap - ERR
need_root() { :; }
main "$@"
EOF
chmod 755 "$TT/rerun"
act_setup() {
  tool_fresh
  local r=$TT/run/root
  mkdir -p "$r/bin" "$TT/run/etc"
  mk_fake_bin "$r/bin/centrifugo-6.10.4" 6.10.4
  mk_fake_bin "$r/bin/centrifugo-6.11.0" 6.11.0
  mk_fake_bin "$r/bin/centrifugo-6.9.0" 6.9.0
  ln -s bin/centrifugo-6.10.4 "$r/centrifugo"
  printf 'centrifugo=6.10.4\narch=amd64\n' > "$r/build.info"
  printf 'centrifugo=6.11.0\narch=amd64\n' > "$r/staged.info"
  printf '{}\n' > "$TT/run/etc/config.json"
  stub_reset
}
# activate under SCENARIO -> "rc current prev marker build.info-version"
act_case() (
  act_setup
  case $1 in
    nostart) export CENTRIFUGO_BUILD_NO_START=1; : > "$CF_STUB/active" ;;
    reject) export CENTRIFUGO_BUILD_NO_START=1; : > "$CF_STUB/active"; : > "$CF_STUB/checkconfig-fails-6.11.0" ;;
    unhealthy) export CENTRIFUGO_BUILD_NO_START=0; : > "$CF_STUB/active"; printf 'bin/centrifugo-6.11.0' > "$CF_STUB/unhealthy-target" ;;
    healthy) export CENTRIFUGO_BUILD_NO_START=0; : > "$CF_STUB/active" ;;
  esac
  tool_env
  # shellcheck disable=SC1090,SC1091
  source "$USS_REPO/tools/centrifugo-build.sh" >/dev/null 2>&1
  tool_fakes
  BASH=$TT/rerun
  SELF=$USS_REPO/tools/centrifugo-build.sh
  local rc=0 r=$TT/run/root
  ( cmd_activate ) >"$TT/run/activate.out" 2>&1 || rc=$?
  printf '%s %s %s %s %s' "$rc" "$(readlink "$r/centrifugo")" "$(readlink "$r/prev" 2>/dev/null || echo -)" \
    "$(cut -d' ' -f1 "$r/restart-pending" 2>/dev/null || echo -)" "$(awk -F= '$1 == "centrifugo" { print $2 }' "$r/build.info")"
)
check "activate (setup.sh, NO_START): links swapped, previous kept, restart left to the caller" \
  eq "$(act_case nostart)" "0 bin/centrifugo-6.11.0 bin/centrifugo-6.10.4 binary 6.11.0"
check "activate (NO_START): no restart of the running unit" not grep -qE '^restart' "$CF_STUB/systemctl.log"
check "activate: a binary that rejects the live config (checkconfig) is never swapped in" \
  eq "$(act_case reject)" "1 bin/centrifugo-6.10.4 - - 6.10.4"
out=$(act_case unhealthy)
check "activate: a new binary that does not answer /health after its restart is rolled back" \
  eq "$out" "1 bin/centrifugo-6.10.4 bin/centrifugo-6.10.4 - 6.10.4"
check "activate: a healthy restart clears the marker" eq "$(act_case healthy)" "0 bin/centrifugo-6.11.0 bin/centrifugo-6.10.4 - 6.11.0"
check "activate: binaries other than current, prev and staged are pruned" \
  bash -c '[[ ! -e $1/bin/centrifugo-6.9.0 && -x $1/bin/centrifugo-6.10.4 && -x $1/bin/centrifugo-6.11.0 ]]' _ "$TT/run/root"

layout_out=$( act_setup; tool_env; source "$USS_REPO/tools/centrifugo-build.sh" >/dev/null 2>&1; tool_fakes
  export CENTRIFUGO_LIMIT_NOFILE=131072
  l1=$(cmd_layout 2>/dev/null); l2=$(cmd_layout 2>/dev/null)
  printf 'op\n' >> "$TT/run/default-centrifugo"; l3=$(cmd_layout 2>/dev/null)
  printf '%s|%s|%s|%s|%s' "$l1" "$l2" "$l3" "$(tail -n1 "$TT/run/default-centrifugo")" "$(readlink "$TT/run/links/centrifugo")" )
check "layout: the unit is written once (unit-changed), then left alone" \
  bash -c '[[ $1 == "unit-changed||"* ]]' _ "$layout_out"
check "layout: an operator's /etc/default/centrifugo is never rewritten" bash -c '[[ $(cut -d"|" -f4 <<<"$1") == op ]]' _ "$layout_out"
check "layout: the PATH link points at ROOT/centrifugo" bash -c '[[ $(cut -d"|" -f5 <<<"$1") == $2 ]]' _ "$layout_out" "$TT/run/root/centrifugo"
out=$( act_setup; tool_env; source "$USS_REPO/tools/centrifugo-build.sh" >/dev/null 2>&1; tool_fakes
  mkdir -p "$TT/run/links"; printf 'hand-installed\n' > "$TT/run/links/centrifugo"
  cmd_layout >/dev/null 2>&1; cat "$TT/run/links/centrifugo" )
check "layout: a hand-installed /usr/local/bin/centrifugo (not a link) is never replaced" eq "$out" hand-installed

out=$( act_setup; ln -s bin/centrifugo-6.9.0 "$TT/run/root/prev"; printf 'centrifugo=6.9.0\n' > "$TT/run/root/prev.info"
  tool_env; source "$USS_REPO/tools/centrifugo-build.sh" >/dev/null 2>&1; tool_fakes
  ( cmd_rollback ) >/dev/null 2>&1; printf '%s %s' "$(readlink "$TT/run/root/centrifugo")" "$(awk -F= '{ print $2 }' "$TT/run/root/build.info")" )
check "rollback: prev becomes current, with its build record" eq "$out" "bin/centrifugo-6.9.0 6.9.0"

# check: 0 current, 10 stale or missing, 2 lookup failed.
out=$( act_setup; tool_env; export CENTRIFUGO_BUILD_WANT=6.10.4; source "$USS_REPO/tools/centrifugo-build.sh" >/dev/null 2>&1; tool_fakes
  r1=0; ( cmd_check ) >/dev/null 2>&1 || r1=$?
  export CENTRIFUGO_BUILD_WANT=6.11.0; r2=0; ( cmd_check ) >/dev/null 2>&1 || r2=$?
  export CENTRIFUGO_BUILD_WANT=latest; git_latest() { return 0; }; rm -f "$TT/run/root/build.info"; r3=0; ( cmd_check ) >/dev/null 2>&1 || r3=$?
  printf '%s,%s,%s' "$r1" "$r2" "$r3" )
check "check: current 0, stale 10, lookup failed 2" eq "$out" "0,10,2"

# ---------------------------------------------------------------------------
# The unit
# ---------------------------------------------------------------------------
unit_of() { # nofile [tuning-line] [current-unit-text]
  ( tool_fresh; tool_env
    [[ -n ${2:-} ]] && printf '%s\n' "$2" > "$TT/run/setup-tuning"
    [[ -n ${3:-} ]] && printf '%b' "$3" > "$TT/run/units/centrifugo.service"
    if [[ -n $1 ]]; then export CENTRIFUGO_LIMIT_NOFILE=$1; else unset CENTRIFUGO_LIMIT_NOFILE; fi
    source "$USS_REPO/tools/centrifugo-build.sh" >/dev/null 2>&1; tool_fakes
    unit_text )
}
UF=$TMP/unit.txt
unit_of 131072 > "$UF"
check "unit: carries the setup.sh marker line" line_in "$UF" '# setup-centrifugo-unit 1.22'
absent=""
for l in 'Type=exec' 'User=centrifugo' 'Group=centrifugo' 'Restart=on-failure' 'RestartSec=2' 'StartLimitIntervalSec=60' \
  'StartLimitBurst=5' 'TimeoutStopSec=35' 'KillMode=mixed' 'LimitCORE=0' 'UMask=077' 'NoNewPrivileges=yes' \
  'CapabilityBoundingSet=' 'AmbientCapabilities=' 'PrivateTmp=yes' 'PrivateDevices=yes' 'PrivateUsers=yes' \
  'ProtectHome=yes' 'ProtectSystem=strict' 'ProtectProc=invisible' 'ProtectKernelTunables=yes' \
  'ProtectKernelModules=yes' 'ProtectKernelLogs=yes' 'ProtectControlGroups=yes' 'ProtectClock=yes' 'ProtectHostname=yes' \
  'RestrictRealtime=yes' 'RestrictSUIDSGID=yes' 'RestrictNamespaces=yes' 'LockPersonality=yes' 'MemoryDenyWriteExecute=yes' \
  'SystemCallArchitectures=native' 'SystemCallFilter=@system-service' 'SystemCallFilter=~@privileged' \
  'RestrictAddressFamilies=AF_INET AF_UNIX' 'IPAddressDeny=any' 'IPAddressAllow=localhost' 'NoExecPaths=/' \
  "ExecPaths=$TT/run/root/bin" "ExecStart=$TT/run/root/centrifugo -c $TT/run/etc/config.json" \
  "ExecStartPre=$TT/run/root/centrifugo checkconfig -c $TT/run/etc/config.json" "EnvironmentFile=-$TT/run/default-centrifugo" \
  'LimitNOFILE=131072' 'After=network.target'; do
  grep -qxF -- "$l" "$UF" || absent+="[$l] "
done
check "unit: every hardening, restart and path line, exactly ${absent:+(missing: $absent)}" test -z "$absent"
check "unit: no ExecReload (systemd delivers the SIGHUP), no writable path, no GOMEMLIMIT" \
  not grep -qE '^(ExecReload|ReadWritePaths|Environment=.*GOMEMLIMIT|GOMEMLIMIT)' "$UF"
check "unit: no valkey group and no ordering after valkey-server (memory engine only)" not grep -q valkey "$UF"
check "unit: no ProcSubset=pid (Go reads /proc/sys/net/core/somaxconn for its listen backlog)" not grep -q '^ProcSubset' "$UF"
check "unit: LimitNOFILE never below 65536" bash -c 'grep -qx "LimitNOFILE=65536" <<<"$1"' _ "$(unit_of 1000)"
check "unit: a stale CENTRIFUGO_ENGINE=valkey in setup-tuning adds nothing" \
  bash -c '! grep -q valkey <<<"$1" && grep -qx "After=network.target" <<<"$1"' _ "$(unit_of 131072 CENTRIFUGO_ENGINE=valkey)"
check "unit: without the planner the current unit's LimitNOFILE is kept; its valkey group is dropped" \
  bash -c '! grep -q valkey <<<"$1" && grep -qx "LimitNOFILE=262144" <<<"$1"' _ \
  "$(unit_of '' '' '# setup-centrifugo-unit 1.22\nSupplementaryGroups=valkey\nLimitNOFILE=262144\n')"

# ===========================================================================
# Part 2: lib/centrifugo.sh
# ===========================================================================
mkdir -p "$CENTRIFUGO_BUILD_ROOT/bin"
mk_fake_bin "$CENTRIFUGO_BUILD_ROOT/bin/centrifugo-6.10.4" 6.10.4
ln -sfn bin/centrifugo-6.10.4 "$CENTRIFUGO_BUILD_ROOT/centrifugo"
printf 'centrifugo=6.10.4\n' > "$CENTRIFUGO_BUILD_INFO"
cf_reset() {
  rm -rf "$CENTRIFUGO_ETC"; mkdir -p "$CENTRIFUGO_ETC"
  OPT=(); CF_CTX=install
  CENTRIFUGO_DOMAINS=auto CENTRIFUGO_PREFIXES=xf CENTRIFUGO_CONNS=10000 CENTRIFUGO_WANT_VERSION=pin
  CENTRIFUGO_XF=auto CENTRIFUGO_NGINX=auto CENTRIFUGO_ROTATE="" CENTRIFUGO_TAKEOVER=0
  CENTRIFUGO_BUILD_PENDING=0
  CENTRIFUGO_ORIGINS=(https://site-a.example https://www.site-a.example)
  stub_reset
}
cf_reset

# ---------------------------------------------------------------- secrets
centrifugo_secrets_ensure >/dev/null 2>&1; rc=$?
s1=$CF_HMAC_SECRET k1=$CF_API_KEY m1=$(md5 "$CENTRIFUGO_SECRETS")
check "secrets: generated on the first run (state generated)" bash -c '[[ $1 == 0 && $2 == generated ]]' _ "$rc" "$CF_SECRETS_STATE"
check "secrets: the token secret and the API key are 96 hex characters, and differ" \
  bash -c '[[ $1 =~ ^[0-9a-f]{96}$ && $2 =~ ^[0-9a-f]{96}$ && $1 != "$2" ]]' _ "$s1" "$k1"
check "secrets: secrets.env is 0600 and root:root" \
  bash -c '[[ $(stat -c %a "$1") == 600 ]] && grep -qx "root:root $1.new" "$2"' _ "$CENTRIFUGO_SECRETS" "$CF_STUB/chown.log"
check "secrets: exactly HMAC_SECRET and API_KEY lines" \
  test "$(cut -d= -f1 "$CENTRIFUGO_SECRETS" | tr '\n' ' ')" = "HMAC_SECRET API_KEY "
same=1
for _ in 1 2 3; do
  centrifugo_secrets_ensure >/dev/null 2>&1
  [[ $CF_HMAC_SECRET == "$s1" && $CF_API_KEY == "$k1" && $CF_SECRETS_STATE == kept && $(md5 "$CENTRIFUGO_SECRETS") == "$m1" ]] || same=0
done
check "secrets: kept byte for byte across three more runs" test "$same" = 1
check "secrets: no secret value ever reached a fake command's argv" \
  bash -c '! grep -qF -- "$1" "$3"/*.log "$3"/curl.argv 2>/dev/null && ! grep -qF -- "$2" "$3"/*.log "$3"/curl.argv 2>/dev/null' _ "$s1" "$k1" "$CF_STUB"

printf 'HMAC_SECRET=$(touch %s/pwned)\nAPI_KEY=%s\n' "$TMP" "$k1" > "$CENTRIFUGO_SECRETS"
cp "$CENTRIFUGO_SECRETS" "$TMP/sec.bad"
out=$(centrifugo_secrets_ensure 2>&1); rc=$?
check "secrets: a malformed value refuses the run and the file is never sourced" \
  bash -c '[[ $1 != 0 && ! -e $2/pwned ]] && cmp -s "$3" "$4" && [[ $5 == *"malformed HMAC_SECRET"* ]]' _ "$rc" "$TMP" "$CENTRIFUGO_SECRETS" "$TMP/sec.bad" "$out"
printf 'HMAC_SECRET=%s\nAPI_KEY=%s\nEXTRA=1\n' "$s1" "$k1" > "$CENTRIFUGO_SECRETS"
check "secrets: an unknown line refuses the run" quiet_not centrifugo_secrets_ensure
printf 'HMAC_SECRET=%s\n' "$s1" > "$CENTRIFUGO_SECRETS"
check "secrets: a missing API_KEY refuses the run" quiet_not centrifugo_secrets_ensure

# Rotation.
printf 'HMAC_SECRET=%s\nAPI_KEY=%s\n' "$s1" "$k1" > "$CENTRIFUGO_SECRETS"
CENTRIFUGO_ROTATE=secret
now=$(date +%s)
centrifugo_secrets_ensure >/dev/null 2>&1
check "rotate=secret: a new token secret, the old one kept as previous" \
  bash -c '[[ $1 =~ ^[0-9a-f]{96}$ && $1 != "$2" && $3 == "$2" && $4 == "$5" ]]' _ "$CF_HMAC_SECRET" "$s1" "$CF_HMAC_PREVIOUS" "$CF_API_KEY" "$k1"
check "rotate=secret: the previous key stays valid 24 h + 5 min" \
  bash -c '(( $1 >= $2 + 86700 && $1 <= $2 + 86705 ))' _ "$CF_HMAC_PREVIOUS_UNTIL" "$now"
check "rotate=secret: secrets.env records HMAC_PREVIOUS and its expiry" \
  bash -c 'grep -q "^HMAC_PREVIOUS=$2$" "$1" && grep -qE "^HMAC_PREVIOUS_UNTIL=[0-9]+$" "$1"' _ "$CENTRIFUGO_SECRETS" "$s1"
s2=$CF_HMAC_SECRET
# The build or apply of that run failed: config.json still signs with s1.
printf '{"client":{"token":{"hmac_secret_key":"%s"}},"http_api":{"key":"%s"}}\n' "$s1" "$k1" > "$CENTRIFUGO_CONFIG"
centrifugo_secrets_ensure >/dev/null 2>&1
check "rotate=secret re-run after an undeployed rotation: no second rotation, the live secret stays previous" \
  bash -c '[[ $1 == "$2" && $3 == "$4" ]] && grep -q "^HMAC_PREVIOUS=$4$" "$5"' _ "$CF_HMAC_SECRET" "$s2" "$CF_HMAC_PREVIOUS" "$s1" "$CENTRIFUGO_SECRETS"
printf '{"client":{"token":{"hmac_secret_key":"%s"}},"http_api":{"key":"%s"}}\n' "$s2" "$k1" > "$CENTRIFUGO_CONFIG"
centrifugo_secrets_ensure >/dev/null 2>&1
check "rotate=secret once deployed rotates again (the deployed secret becomes previous)" \
  bash -c '[[ $1 != "$2" && $3 == "$2" ]]' _ "$CF_HMAC_SECRET" "$s2" "$CF_HMAC_PREVIOUS"
rm -f "$CENTRIFUGO_CONFIG"
printf 'HMAC_SECRET=%s\nAPI_KEY=%s\n' "$s2" "$k1" > "$CENTRIFUGO_SECRETS"
CENTRIFUGO_ROTATE=apikey
centrifugo_secrets_ensure >/dev/null 2>&1
check "rotate=apikey: a new API key, the token secret unchanged" \
  bash -c '[[ $1 =~ ^[0-9a-f]{96}$ && $1 != "$2" && $3 == "$4" ]]' _ "$CF_API_KEY" "$k1" "$CF_HMAC_SECRET" "$s2"
k2=$CF_API_KEY
CENTRIFUGO_ROTATE=""
printf 'HMAC_SECRET=%s\nAPI_KEY=%s\nHMAC_PREVIOUS=%s\nHMAC_PREVIOUS_UNTIL=1000000000\n' "$s2" "$k2" "$s1" > "$CENTRIFUGO_SECRETS"
centrifugo_secrets_ensure >/dev/null 2>&1
check "secrets: an expired previous token secret is dropped" \
  bash -c '[[ -z $1 ]] && ! grep -q "^HMAC_PREVIOUS" "$2"' _ "$CF_HMAC_PREVIOUS" "$CENTRIFUGO_SECRETS"
OPT["centrifugo.rotate"]=secret OPT["centrifugo.takeover"]=1
CF_CTX=optimize; centrifugo_opts_resolve
check "rotate/takeover are one-shot: the --optimize context ignores them" bash -c '[[ -z $1 && $2 == 0 ]]' _ "$CENTRIFUGO_ROTATE" "$CENTRIFUGO_TAKEOVER"
CF_CTX=install; centrifugo_opts_resolve
check "rotate/takeover apply in the --centrifugo step" bash -c '[[ $1 == secret && $2 == 1 ]]' _ "$CENTRIFUGO_ROTATE" "$CENTRIFUGO_TAKEOVER"
cf_reset

# Takeover import (v6 nested keys, v5 flat keys).
TK_S=takeover-token-secret-0123456789abcdef01234567 TK_K=takeover-api-key-0123456789abcdef0123456789ab
printf '{"client":{"token":{"hmac_secret_key":"%s"}},"http_api":{"key":"%s"}}\n' "$TK_S" "$TK_K" > "$CENTRIFUGO_CONFIG"
CENTRIFUGO_TAKEOVER=1
centrifugo_secrets_ensure >/dev/null 2>&1
check "takeover=1: the v6 token secret and API key are imported, not regenerated" \
  bash -c '[[ $1 == imported && $2 == "$4" && $3 == "$5" ]]' _ "$CF_SECRETS_STATE" "$CF_HMAC_SECRET" "$CF_API_KEY" "$TK_S" "$TK_K"
cf_reset; CENTRIFUGO_TAKEOVER=1
printf '{"token_hmac_secret_key":"%s","api_key":"%s"}\n' "$TK_S" "$TK_K" > "$CENTRIFUGO_CONFIG"
centrifugo_secrets_ensure >/dev/null 2>&1
check "takeover=1: v5 flat keys are imported too" bash -c '[[ $1 == "$3" && $2 == "$4" ]]' _ "$CF_HMAC_SECRET" "$CF_API_KEY" "$TK_S" "$TK_K"
cf_reset; CENTRIFUGO_TAKEOVER=1
printf '{"client":{"token":{"hmac_secret_key":"short"}}}\n' > "$CENTRIFUGO_CONFIG"
check "takeover=1: an unusable foreign secret refuses the run" quiet_not centrifugo_secrets_ensure
cf_reset

# ----------------------------------------------------------------- config
CF_HMAC_SECRET=$s1 CF_API_KEY=$k1
CJ=$TMP/config.json
centrifugo_render_config > "$CJ"
check "config: valid JSON" eq "$(cfj "$CJ" 'print 1')" 1
check "config: exactly the expected top-level keys" \
  eq "$(cfj "$CJ" 'print join(",", sort keys %$d)')" "admin,channel,client,debug,health,http_api,http_server,http_stream,log,prometheus,swagger,usage_stats,websocket"
check "config: both listeners on 127.0.0.1, ws 8000, internal 8001 (a string, as v6 types it)" \
  bash -c '[[ $(perl -MJSON::PP -e "local \$/; my \$d = decode_json(<>); my \$h = \$d->{http_server}; print join(q(,), @\$h{qw(address port internal_address internal_port)})" "$1") == "127.0.0.1,8000,127.0.0.1,8001" ]] && grep -qF "\"internal_port\": \"8001\"" "$1"' _ "$CJ"
check "config: client and API insecure flags are false" \
  eq "$(cfj "$CJ" 'print join(",", map { JSON::PP::is_bool($_) && !$_ ? "false" : "?" } $d->{client}{insecure}, $d->{http_api}{insecure})')" "false,false"
check "config: admin, prometheus, swagger, debug off; usage stats disabled; health on" \
  eq "$(cfj "$CJ" 'print join(",", map { $d->{$_}{enabled} ? 1 : 0 } qw(admin prometheus swagger debug health)), ",", $d->{usage_stats}{disabled} ? 1 : 0')" "0,0,0,0,1,1"
check "config: the origins, exactly" eq "$(cfj "$CJ" 'print join(" ", @{ $d->{client}{allowed_origins} })')" "https://site-a.example https://www.site-a.example"
check "config: the token secret and API key from secrets.env" \
  eq "$(cfj "$CJ" 'print $d->{client}{token}{hmac_secret_key}, ",", $d->{http_api}{key}')" "$s1,$k1"
check "config: connection_limit is LimitNOFILE - 4096 (10000 sockets: 65536 - 4096)" \
  bash -c '[[ $1 == 61440 && $1 == $(( $2 - 4096 )) ]]' _ "$(cfj "$CJ" 'print $d->{client}{connection_limit}')" "$(centrifugo_nofile)"
check "config: two namespaces per prefix (xf, xf_typing), each with exactly the add-on's keys (no allow_*_for_client; history on the main one)" \
  eq "$(cfj "$CJ" 'my $n = $d->{channel}{namespaces}; print scalar(@$n), ":", join(" ", map { $_->{name} } @$n), ":", join(",", sort keys %{ $n->[0] }), ":", join(",", sort keys %{ $n->[1] })')" \
  "2:xf xf_typing:allow_presence_for_subscriber,allow_publish_for_subscriber,force_push_join_leave,force_recovery,history_size,history_ttl,join_leave,name,presence,publication_data_format:allow_presence_for_subscriber,allow_publish_for_subscriber,force_push_join_leave,join_leave,name,presence,publication_data_format"
check "config: the main namespace is server-publish only with presence; the typing twin is subscriber-publish without presence" \
  eq "$(cfj "$CJ" 'print join(";", map { my $x = $_; join(",", (map { $x->{$_} ? 1 : 0 } qw(presence allow_presence_for_subscriber allow_publish_for_subscriber join_leave force_push_join_leave)), $x->{publication_data_format}) } @{ $d->{channel}{namespaces} })')" \
  "1,1,0,0,0,json_object;0,0,1,0,0,json_object"
check "config: a browser message is capped at 16384 bytes (websocket.message_size_limit)" \
  eq "$(cfj "$CJ" 'print $d->{websocket}{message_size_limit}')" 16384
check "config: HTTP streaming is on, its request body capped at 16384 bytes (1.22.88)" \
  eq "$(cfj "$CJ" 'print $d->{http_stream}{enabled} ? 1 : 0, ",", $d->{http_stream}{max_request_body_size}')" 1,16384
check "config: the main namespace keeps a 32-message, 120 s history with force_recovery (reconnect recovery, 1.22.73); the typing twin keeps none" \
  eq "$(cfj "$CJ" 'my $n = $d->{channel}{namespaces}; print join(",", $n->[0]{force_recovery} ? 1 : 0, $n->[0]{history_size}, $n->[0]{history_ttl}, exists $n->[1]{history_size} ? 1 : 0)')" "1,32,120s,0"
check "config: nothing grants a client publish/subscribe without a token" not grep -q 'for_client' "$CJ"
CENTRIFUGO_PREFIXES=xf,xf2,board3
centrifugo_render_config > "$CJ.3"
check "config: N prefixes give N namespace pairs in order" eq "$(cfj "$CJ.3" 'print join(" ", map { $_->{name} } @{ $d->{channel}{namespaces} })')" "xf xf_typing xf2 xf2_typing board3 board3_typing"
check "config: more prefixes change only namespace lines (SIGHUP class)" \
  eq "$(centrifugo_config_skeleton "$CJ")" "$(centrifugo_config_skeleton "$CJ.3")"
CENTRIFUGO_PREFIXES=xf
check "config: no wildcard address and no empty address" bash -c '! grep -qE "0\.0\.0\.0|\"address\": \"\"|\[::\]" "$1"' _ "$CJ"
centrifugo_render_config > "$CJ.2"
check "config: rendering is deterministic (byte-identical)" cmp -s "$CJ" "$CJ.2"
check "config: the memory engine: no engine section" eq "$(cfj "$CJ" 'print exists $d->{engine} ? 1 : 0')" 0
CENTRIFUGO_CONNS=50000
check "config: 50000 sockets: LimitNOFILE 131072, connection_limit 126976" \
  eq "$(centrifugo_nofile),$(centrifugo_connection_limit)" "131072,126976"
CENTRIFUGO_CONNS=10000
CENTRIFUGO_ENGINE=valkey centrifugo_render_config > "$CJ.vk"
check "config: a stale CENTRIFUGO_ENGINE=valkey changes nothing" cmp -s "$CJ" "$CJ.vk"
CF_HMAC_PREVIOUS=$s2 CF_HMAC_PREVIOUS_UNTIL=1900000000
centrifugo_render_config > "$CJ.prev"
check "config: during a rotation both token keys and the expiry (a number) are rendered" \
  eq "$(cfj "$CJ.prev" 'my $t = $d->{client}{token}; print join(",", $t->{hmac_previous_secret_key}, $t->{hmac_previous_secret_key_valid_until}, $t->{hmac_secret_key})')" "$s2,1900000000,$s1"
check "config: the token-secret lines are the only skeleton difference of a rotation (SIGHUP class)" \
  eq "$(centrifugo_config_skeleton "$CJ")" "$(centrifugo_config_skeleton "$CJ.prev")"
CF_HMAC_PREVIOUS="" CF_HMAC_PREVIOUS_UNTIL=""

# ------------------------------------------------------------------ apply
cf_reset; CF_HMAC_SECRET=$s1 CF_API_KEY=$k1
rm -f "$CF_STUB/active"
centrifugo_apply_config >/dev/null 2>&1; rc=$?
check "apply: first run: checked with --strict, written 0640 root:centrifugo, started" \
  bash -c '[[ $1 == 0 && $2 == start && $(stat -c %a "$3") == 640 ]] && grep -qx "root:centrifugo ${3%.json}.new.json" "$4/chown.log" && grep -q -- "checkconfig --strict -c ${3%.json}.new.json" "$4/checkconfig.log" && grep -qx "start centrifugo" "$4/systemctl.log"' \
  _ "$rc" "$CENTRIFUGO_APPLIED" "$CENTRIFUGO_CONFIG" "$CF_STUB"
check "apply: no .new or .prev file is left" bash -c '[[ ! -e ${1%.json}.new.json && ! -e $1.new && ! -e $1.prev ]]' _ "$CENTRIFUGO_CONFIG"
# The staged file keeps a .json extension: Centrifugo picks the format from
# it, and "config.json.new" failed checkconfig on the 1.22.48 live test.
check "apply: the staged config keeps the .json extension Centrifugo needs" \
  bash -c '! grep -q -- "-c [^ ]*\.json\.new" "$1/checkconfig.log"' _ "$CF_STUB"
m=$(md5 "$CENTRIFUGO_CONFIG"); : > "$CF_STUB/systemctl.log"
centrifugo_apply_config >/dev/null 2>&1
check "apply: a re-run changes nothing: no reload, no restart, same bytes" \
  bash -c '[[ $1 == none && -z $2 && $3 == "$4" ]]' _ "$CENTRIFUGO_APPLIED" "$(changing_calls)" "$m" "$(md5 "$CENTRIFUGO_CONFIG")"
: > "$CF_STUB/systemctl.log"; CF_HMAC_SECRET=$s2
centrifugo_apply_config >/dev/null 2>&1
check "apply: a new token secret is a SIGHUP through systemd (sockets kept)" \
  bash -c '[[ $1 == hup ]] && grep -qx "kill --kill-who=main --signal=HUP centrifugo.service" "$2" && ! grep -qE "^restart" "$2"' _ "$CENTRIFUGO_APPLIED" "$CF_STUB/systemctl.log"
: > "$CF_STUB/systemctl.log"; CENTRIFUGO_PREFIXES=xf,xf2
centrifugo_apply_config >/dev/null 2>&1
check "apply: a new namespace is a SIGHUP too" eq "$CENTRIFUGO_APPLIED" hup
: > "$CF_STUB/systemctl.log"; : > "$CF_STUB/kill-fails"; CENTRIFUGO_PREFIXES=xf,xf3
centrifugo_apply_config >/dev/null 2>&1
check "apply: a SIGHUP systemd does not deliver is a restart, never reported as a reload" \
  bash -c '[[ $1 == restart ]] && grep -qx "restart centrifugo" "$2"' _ "$CENTRIFUGO_APPLIED" "$CF_STUB/systemctl.log"
rm -f "$CF_STUB/kill-fails"; CENTRIFUGO_PREFIXES=xf,xf2
centrifugo_apply_config >/dev/null 2>&1
: > "$CF_STUB/systemctl.log"; rm -f "$CF_STUB/curl.argv" "$CF_STUB/curl.stdin"
CENTRIFUGO_ORIGINS=(https://site-a.example)
out=$(centrifugo_apply_config 2>&1); CENTRIFUGO_APPLIED=$(sed -n 's/.*\(restart\)ing (drops.*/\1/p' <<<"$out" | head -n1)
check "apply: any other change is one restart, after counting the sockets it drops" \
  bash -c '[[ $1 == restart && $2 == *"drops 12 sockets"* ]] && grep -qx "restart centrifugo" "$3"' _ "$CENTRIFUGO_APPLIED" "$out" "$CF_STUB/systemctl.log"
check "apply: the API key goes to curl on stdin, never on its argv (ps)" \
  bash -c 'grep -qx "X-API-Key: $1" "$2/curl.stdin" && ! grep -qF -- "$1" "$2/curl.argv" && grep -q -- "-H @-" "$2/curl.argv"' _ "$k1" "$CF_STUB"
m=$(md5 "$CENTRIFUGO_CONFIG"); : > "$CF_STUB/systemctl.log"
: > "$CF_STUB/checkconfig-fails"; CENTRIFUGO_ORIGINS=(https://xf.test.local)
centrifugo_apply_config >/dev/null 2>&1; rc=$?
check "apply: a configuration checkconfig refuses is never installed (no restart)" \
  bash -c '[[ $1 != 0 && $2 == "$3" && ! -e $4.new && -z $5 ]]' _ "$rc" "$m" "$(md5 "$CENTRIFUGO_CONFIG")" "$CENTRIFUGO_CONFIG" "$(changing_calls)"
rm -f "$CF_STUB/checkconfig-fails" "$CF_STUB/healthy"; : > "$CF_STUB/systemctl.log"
centrifugo_apply_config >/dev/null 2>&1; rc=$?
check "apply: a configuration that does not come up is replaced by the previous one" \
  bash -c '[[ $1 != 0 && $2 == "$3" && ! -e $4.prev ]]' _ "$rc" "$m" "$(md5 "$CENTRIFUGO_CONFIG")" "$CENTRIFUGO_CONFIG"
# Its fast-failing restarts can use up StartLimitBurst: the rollback's
# restart is refused unless the counter is cleared first.
check "apply: ... the rollback clears the start limit (reset-failed) before its restart" \
  eq "$(grep -E '^(restart|reset-failed) ' "$CF_STUB/systemctl.log" | tr '\n' '|')" "restart centrifugo|reset-failed centrifugo|restart centrifugo|"
: > "$CF_STUB/rollback.log"
centrifugo_build_rollback() { printf 'rollback\n' >> "$CF_STUB/rollback.log"; : > "$CF_STUB/healthy"; return 0; }
CENTRIFUGO_BUILD_PENDING=1
out=$(centrifugo_apply_config 2>&1); rc=$?
check "apply: a new binary that does not come up is rolled back (the previous binary serves)" \
  bash -c '[[ $1 != 0 && $2 == *"previous binary serves"* ]] && grep -qx rollback "$3"' _ "$rc" "$out" "$CF_STUB/rollback.log"
unset -f centrifugo_build_rollback
# shellcheck disable=SC1090,SC1091
source "$ROOT/lib/centrifugo-build.sh"
CENTRIFUGO_BUILD_PENDING=1; : > "$CENTRIFUGO_BUILD_MARKER"; : > "$CF_STUB/healthy"; : > "$CF_STUB/systemctl.log"
CENTRIFUGO_ORIGINS=(https://site-a.example)
centrifugo_apply_config >/dev/null 2>&1
centrifugo_apply_config >/dev/null 2>&1
CENTRIFUGO_BUILD_PENDING=1; : > "$CENTRIFUGO_BUILD_MARKER"; : > "$CF_STUB/systemctl.log"
centrifugo_apply_config >/dev/null 2>&1
check "apply: a pending binary/unit with an unchanged config costs one restart and clears the marker" \
  bash -c '[[ $1 == restart && ! -e $2 && $(grep -c "^restart centrifugo" "$3") == 1 ]]' _ "$CENTRIFUGO_APPLIED" "$CENTRIFUGO_BUILD_MARKER" "$CF_STUB/systemctl.log"

# --------------------------------------------------------------- loopback
lp_case() { # ss lines... -> "rc stopped"
  : > "$CF_STUB/systemctl.log"; : > "$CF_STUB/active"
  printf '%s\n' "$@" > "$CF_STUB/ss.out"
  local rc=0
  centrifugo_assert_loopback >/dev/null 2>&1 || rc=$?
  printf '%s %s' "$rc" "$(grep -c '^stop centrifugo' "$CF_STUB/systemctl.log")"
}
L8000='LISTEN 0 4096 127.0.0.1:8000 0.0.0.0:* users:(("centrifugo",pid=4242,fd=7))'
L8001='LISTEN 0 4096 127.0.0.1:8001 0.0.0.0:* users:(("centrifugo",pid=4242,fd=8))'
check "loopback: 127.0.0.1:8000 and :8001 only -> ok" eq "$(lp_case "$L8000" "$L8001" 'LISTEN 0 511 0.0.0.0:443 0.0.0.0:* users:(("nginx",pid=1,fd=6))')" "0 0"
check "loopback: 0.0.0.0:8000 -> the unit is stopped, the step fails" \
  eq "$(lp_case 'LISTEN 0 4096 0.0.0.0:8000 0.0.0.0:* users:(("centrifugo",pid=4242,fd=7))' "$L8001")" "1 1"
check "loopback: [::]:8001 -> stopped" eq "$(lp_case "$L8000" 'LISTEN 0 4096 [::]:8001 [::]:* users:(("centrifugo",pid=4242,fd=8))')" "1 1"
check "loopback: an extra listener of the process -> stopped" \
  eq "$(lp_case "$L8000" "$L8001" 'LISTEN 0 4096 127.0.0.1:9000 0.0.0.0:* users:(("centrifugo",pid=4242,fd=9))')" "1 1"

# ---------------------------------------------- ports, foreign installs
pf_case() { # ss line -> "rc"
  printf '%s\n' "$1" > "$CF_STUB/ss.out"
  local rc=0
  centrifugo_ports_free >/dev/null 2>&1 || rc=$?
  printf '%s' "$rc"
}
rm -f "$CENTRIFUGO_UNIT_FILE" "$CF_STUB/active"; CENTRIFUGO_TAKEOVER=0
check "ports: free -> ok" eq "$(pf_case '')" 0
printf '%s\n' 'LISTEN 0 4096 127.0.0.1:8000 0.0.0.0:* users:(("python3",pid=999,fd=3))' > "$CF_STUB/ss.out"
centrifugo_ports_free >/dev/null 2>&1; rc=$?
check "ports: 8000 held by another process -> refused, named" bash -c '[[ $1 == 1 && $2 == *"port 8000 is already in use (pid 999, python3)"* ]]' _ "$rc" "$REPLY"
check "ports: another port (18000) does not count" eq "$(pf_case 'LISTEN 0 4096 127.0.0.1:18000 0.0.0.0:* users:(("x",pid=9,fd=3))')" 0
printf '%s\n' '# setup-centrifugo-unit 1.22' > "$CENTRIFUGO_UNIT_FILE"; : > "$CF_STUB/active"
check "ports: held by our running unit -> ok" eq "$(pf_case "$L8000")" 0
rm -f "$CF_STUB/active"
check "ports: held by a centrifugo while ours is stopped -> refused" eq "$(pf_case "$L8000")" 1
CENTRIFUGO_TAKEOVER=1
check "ports: takeover=1 accepts the centrifugo being adopted" eq "$(pf_case "$L8000")" 0
CENTRIFUGO_TAKEOVER=0; : > "$CF_STUB/ss.out"
rm -f "$CENTRIFUGO_UNIT_FILE"; rm -rf "$CENTRIFUGO_ETC"; mkdir -p "$CENTRIFUGO_ETC"
check "foreign: nothing installed -> not foreign" not centrifugo_foreign_reason
printf '[Service]\nExecStart=/usr/local/bin/centrifugo\n' > "$CENTRIFUGO_UNIT_FILE"
centrifugo_foreign_reason; rc=$?
check "foreign: a centrifugo.service without our marker is foreign" bash -c '[[ $1 == 0 && $2 == *"no setup.sh marker"* ]]' _ "$rc" "$REPLY"
printf '%s\n' '# setup-centrifugo-unit 1.22' > "$CENTRIFUGO_UNIT_FILE"
check "foreign: our unit is not" not centrifugo_foreign_reason
printf '{}\n' > "$CENTRIFUGO_CONFIG"
centrifugo_foreign_reason; rc=$?
check "foreign: a config.json without secrets.env was not written by setup.sh" bash -c '[[ $1 == 0 && $2 == *"not written by setup.sh"* ]]' _ "$rc" "$REPLY"
rm -f "$CENTRIFUGO_UNIT_FILE" "$CENTRIFUGO_CONFIG"
vo_case() ( # key=value... -> ok | the refusal
  cf_reset; OPT=()
  [[ -n ${VO_SS:-} ]] && printf '%s\n' "$VO_SS" > "$CF_STUB/ss.out"
  local kv
  for kv in "$@"; do OPT["centrifugo.${kv%%=*}"]=${kv#*=}; done
  ENABLED=(); NGINX_BIN=$STUB/sleep
  out=$( (centrifugo_validate_opts) 2>&1 ) && { printf ok; return; }
  sed -n 's/.*\[FAIL\][^ ]* //p' <<<"$out" | head -n1
)
check "validate: the defaults pass" eq "$(vo_case)" ok
check "validate: a wildcard origin is refused" has "$(vo_case 'domain=*.site-a.example')" "wildcard origins are refused"
check "validate: a one-character prefix is refused" has "$(vo_case prefix=x)" "prefix=x is invalid"
check "validate: a duplicated prefix is refused" has "$(vo_case prefix=xf,xf)" "listed twice"
check "validate: a prefix equal to another prefix's typing namespace is refused, in either order" \
  bash -c '[[ $1 == *"collides with the typing namespace"* && $2 == *"collides with the typing namespace"* && $3 == ok ]]' _ "$(vo_case prefix=xf,xf_typing)" "$(vo_case prefix=xf_typing,xf)" "$(vo_case prefix=xf_typing)"
check "validate: conns must be auto or 100-500000" \
  bash -c '[[ $1 == *"conns=abc is invalid"* && $2 == *"conns=50 is invalid"* && $3 == ok ]]' _ "$(vo_case conns=abc)" "$(vo_case conns=50)" "$(vo_case conns=500000)"
check "validate: v5 and v7 are refused" bash -c '[[ $1 == *"only Centrifugo v6"* && $2 == *"only Centrifugo v6"* ]]' _ "$(vo_case version=7.0.0)" "$(vo_case version=5.4.0)"
check "validate: version=latest and 6.X.Y pass" eq "$(vo_case version=latest)$(vo_case version=6.11.0)" okok
check "validate: rotate= is secret or apikey" has "$(vo_case rotate=all)" "secret or apikey"
printf '[Service]\n' > "$CENTRIFUGO_UNIT_FILE"
check "validate: a foreign centrifugo.service is refused without takeover=1" has "$(vo_case)" "takeover=1 adopts it"
check "validate: takeover=1 adopts it" eq "$(vo_case takeover=1)" ok
rm -f "$CENTRIFUGO_UNIT_FILE"
VO_SS='LISTEN 0 4096 127.0.0.1:8001 0.0.0.0:* users:(("python3",pid=999,fd=3))'
check "validate: a busy port is refused" has "$(vo_case)" "port 8001 is already in use"
VO_SS=""
# --optimize re-applies SETUP_CENTRIFUGO_* / setup-tuning values: the same
# checks, a refused value changes nothing (no unit call, no config, no
# recorded choice).
cv_case() ( # VAR=value -> rc|changing calls|config|tuning|warning
  local out rc
  cf_reset; : > "$SETUP_TUNING_FILE"
  eval "$1"
  out=$(centrifugo_converge optimize 2>&1); rc=$?
  printf '%s|%s|%s|%s|%s' "$rc" "$(changing_calls | wc -l | tr -d ' ')" "$([[ -e $CENTRIFUGO_CONFIG ]] && echo config || echo none)" \
    "$(wc -c < "$SETUP_TUNING_FILE" | tr -d ' ')" "$(grep -o 'Centrifugo left as it is' <<<"$out" | head -n1)"
)
check "optimize: a recorded wildcard domain is refused like --centrifugo refuses it" \
  eq "$(cv_case "CENTRIFUGO_DOMAINS='*.site-a.example'")" "1|0|none|0|Centrifugo left as it is"
check "optimize: a quote in a recorded prefix never reaches config.json" \
  eq "$(cv_case "CENTRIFUGO_PREFIXES='xf\"'")" "1|0|none|0|Centrifugo left as it is"
check "optimize: a recorded conns outside 100-500000 is refused" \
  eq "$(cv_case CENTRIFUGO_CONNS=5)" "1|0|none|0|Centrifugo left as it is"
check "optimize: the warning names the value and where it came from" \
  bash -c '[[ $1 == *"domain=*.site-a.example: wildcard origins are refused"*"SETUP_CENTRIFUGO_*"* ]]' _ \
  "$(cf_reset; CENTRIFUGO_DOMAINS='*.site-a.example'; centrifugo_converge optimize 2>&1)"
check "optimize: valid recorded values pass the same checks" \
  eq "$(cf_reset; CENTRIFUGO_DOMAINS=site-a.example,www.site-a.example CENTRIFUGO_PREFIXES=xf,xf2 CENTRIFUGO_CONNS=auto; centrifugo_opts_resolve; centrifugo_values_check && echo ok)" ok
check "options: a final dot is dropped from each name, given or recorded (1.22.102)" \
  eq "$(cf_reset; CENTRIFUGO_DOMAINS=Site-a.example.,www.site-a.example,xf.test.local.; centrifugo_opts_resolve; centrifugo_values_check && centrifugo_origins_detect; echo "$CENTRIFUGO_DOMAINS ${CENTRIFUGO_ORIGINS[*]}")" \
  "site-a.example,www.site-a.example,xf.test.local https://site-a.example https://www.site-a.example https://xf.test.local"
check "options: two final dots are refused" \
  eq "$(cf_reset; CENTRIFUGO_DOMAINS=site-a.example..; centrifugo_opts_resolve; centrifugo_values_check || echo "$REPLY")" "--centrifugo domain=site-a.example. is not a valid domain name"

# ------------------------------------------- XenForo boards and vhosts
XF_ORIG="<?php

\$config['db']['host'] = 'localhost';
\$config['db']['port'] = '3306';
\$config['db']['username'] = 'xf_user';
\$config['db']['password'] = 'placeholder';
\$config['db']['dbname'] = 'xf_test';
"
mk_board() { # name addon(0|1) -> sets BOARD (the XenForo root)
  BOARD=$SETUP_WWW_ROOT/$1/public
  mkdir -p "$BOARD/src/addons/USS/Accelerator"
  : > "$BOARD/src/XF.php"
  printf '%s' "$XF_ORIG" > "$BOARD/src/config.php"
  chmod 640 "$BOARD/src/config.php"
  if [[ $2 == 1 ]]; then printf '{}\n' > "$BOARD/src/addons/USS/Accelerator/addon.json"; fi
}
mk_vhost() { # name root [extra line in the main block]
  cat > "$CENTRIFUGO_NGINX_ETC/conf.d/$1.conf" <<EOF
server {
    listen      80;
    listen [::]:80;
    server_name $1 www.$1;
    return 301 https://$1\$request_uri;
}

server {
    listen      443 ssl;
    listen [::]:443 ssl;
    server_name www.$1;
    http2 on;
    return 301 https://$1\$request_uri;
}

server {
    listen      443 ssl;
    listen [::]:443 ssl;
    server_name $1;
    http2 on;

    root      $2;
    error_log /var/www/logs/nginx/$1.error.log;

    client_max_body_size 20m;
    include h5bp/xf2.conf;
    #include h5bp/location/xf_centrifugo.conf;
${3:-}
    location /socket/ {
        proxy_pass http://xf_websocket;
        include h5bp/proxy_ws.conf;
    }

    include h5bp/php_xf.conf;
    include h5bp/basic_xf_headers.conf;
}

server {
    listen 443 ssl;
    server_name *.$1 _;
    return 444;
}
EOF
}
fx_reset() {
  rm -rf "$SETUP_WWW_ROOT" "$CENTRIFUGO_NGINX_ETC"
  mkdir -p "$SETUP_WWW_ROOT" "$CENTRIFUGO_NGINX_ETC/conf.d" "$CENTRIFUGO_NGINX_ETC/h5bp/location" "$CENTRIFUGO_NGINX_ETC/http.d"
  : > "$CENTRIFUGO_NGINX_ETC/h5bp/location/xf_centrifugo.conf"; : > "$CENTRIFUGO_NGINX_ETC/http.d/xf_centrifugo.conf"
  mk_board site-a.example 1; BOARD_A=$BOARD; mk_vhost site-a.example "$BOARD_A"
  mk_board site-c.example 0; BOARD_C=$BOARD; mk_vhost site-c.example "$BOARD_C"
  VH_A=$CENTRIFUGO_NGINX_ETC/conf.d/site-a.example.conf VH_C=$CENTRIFUGO_NGINX_ETC/conf.d/site-c.example.conf
  cp "$VH_A" "$TMP/vh_a.orig"; cp "$VH_C" "$TMP/vh_c.orig"
  CONF_A=$BOARD_A/src/config.php CONF_C=$BOARD_C/src/config.php
  cp "$CONF_A" "$TMP/conf_a.orig"
  stub_reset
}
cf_reset; fx_reset; CF_HMAC_SECRET=$s1 CF_API_KEY=$k1

# ---------------------------------------------------------------- origins
check "boards: only XenForo roots that run the add-on" eq "$(centrifugo_xf_roots | tr '\n' ' ')" "$BOARD_A "
check "message limit: an add-on without a 1.1.2+ version_id keeps Centrifugo's 65536" eq "$(centrifugo_ws_message_limit)" 65536
printf '{ "version_id": 1010170 }\n' > "$BOARD_A/$CENTRIFUGO_ADDON_JSON"
check "message limit: add-on 1.1.1 keeps 65536" eq "$(centrifugo_ws_message_limit)" 65536
printf '{ "version_id": 1010270 }\n' > "$BOARD_A/$CENTRIFUGO_ADDON_JSON"
check "message limit: every board on 1.1.2+ gets 16384" eq "$(centrifugo_ws_message_limit)" 16384
printf '{}\n' > "$BOARD_A/$CENTRIFUGO_ADDON_JSON"
centrifugo_origins_detect
check "origins (auto): every 443 server_name of the add-on's vhost, www included; port-80, wildcard and catch-all names never" \
  eq "${CENTRIFUGO_ORIGINS[*]}" "https://site-a.example https://www.site-a.example"
CENTRIFUGO_DOMAINS=xf.test.local,site-a.example
centrifugo_origins_detect
check "origins: domain=LIST is used as given (sorted)" eq "${CENTRIFUGO_ORIGINS[*]}" "https://site-a.example https://xf.test.local"
CENTRIFUGO_DOMAINS=auto; centrifugo_origins_detect

# ------------------------------------------------------------------ nginx
: > "$CF_STUB/systemctl.log"
centrifugo_nginx_wire >/dev/null 2>&1; rc=$?
check "nginx: wired one server block (CENTRIFUGO_WIRED=1), one nginx -t, one reload" \
  bash -c '[[ $1 == 0 && $2 == 1 && $(grep -c "^reload nginx" "$3") == 1 && -s $4 ]]' _ "$rc" "$CENTRIFUGO_WIRED" "$CF_STUB/systemctl.log" "$CF_STUB/nginx-t.log"
check "nginx: only the add-on's serving 443 block, before its closing brace" \
  bash -c 'diff <(grep -vE "setup\.sh centrifugo|^    include h5bp/location/xf_centrifugo\.conf;$" "$1") "$2" >/dev/null && [[ $(grep -c "# BEGIN setup.sh centrifugo" "$1") == 1 ]] && awk "/basic_xf_headers/ { h = NR } /# BEGIN setup.sh centrifugo/ { b = NR } /# END setup.sh centrifugo/ { e = NR } END { exit !(h < b && e == b + 2) }" "$1" && [[ $(sed -n "$(( $(grep -n "# END setup.sh centrifugo" "$1" | cut -d: -f1) + 1 ))p" "$1") == "}" ]]' _ "$VH_A" "$TMP/vh_a.orig"
check "nginx: the include is the lean location file between the markers" \
  bash -c 'grep -A1 "# BEGIN setup.sh centrifugo" "$1" | grep -qx "    include h5bp/location/xf_centrifugo.conf;"' _ "$VH_A"
check "nginx: a vhost whose board has no add-on is untouched" cmp -s "$VH_C" "$TMP/vh_c.orig"
m=$(md5 "$VH_A"); : > "$CF_STUB/systemctl.log"
centrifugo_nginx_wire >/dev/null 2>&1
check "nginx: a re-run changes nothing and does not reload" bash -c '[[ $1 == "$2" ]] && ! grep -q reload "$3"' _ "$m" "$(md5 "$VH_A")" "$CF_STUB/systemctl.log"
centrifugo_nginx_unwire >/dev/null 2>&1
check "nginx: unwire gives the vhost back byte for byte" cmp -s "$VH_A" "$TMP/vh_a.orig"
: > "$CF_STUB/nginx-t-fails"; : > "$CF_STUB/systemctl.log"
centrifugo_nginx_wire >/dev/null 2>&1; rc=$?
check "nginx: nginx -t failing puts every file back, no reload" \
  bash -c '[[ $1 != 0 ]] && cmp -s "$2" "$3" && ! grep -q reload "$4"' _ "$rc" "$VH_A" "$TMP/vh_a.orig" "$CF_STUB/systemctl.log"
rm -f "$CF_STUB/nginx-t-fails"
mk_vhost site-a.example "$BOARD_A" '    location = /connection/websocket { proxy_pass http://127.0.0.1:8000; }'
cp "$VH_A" "$TMP/vh_a.op"
out=$(centrifugo_nginx_wire 2>&1)
check "nginx: an operator's own /connection/websocket location is respected (skipped, named)" \
  bash -c 'cmp -s "$1" "$2" && [[ $3 == *"already has its own /connection/websocket"* ]]' _ "$VH_A" "$TMP/vh_a.op" "$out"
mk_vhost site-a.example "$BOARD_A"
printf '    # BEGIN setup.sh centrifugo\n' >> "$VH_A"; cp "$VH_A" "$TMP/vh_a.unbal"
out=$(centrifugo_nginx_wire 2>&1)
check "nginx: unbalanced markers are left as they are" bash -c 'cmp -s "$1" "$2" && [[ $3 == *"unbalanced"* ]]' _ "$VH_A" "$TMP/vh_a.unbal" "$out"
mk_vhost site-a.example "$BOARD_A"; rm -f "$CENTRIFUGO_NGINX_ETC/h5bp/location/xf_centrifugo.conf"
out=$(centrifugo_nginx_wire 2>&1); rc=$?
check "nginx: without server-configs-nginx 1.7.8 nothing is wired" \
  bash -c '[[ $1 != 0 && $2 == *"1.7.8"* ]] && cmp -s "$3" "$4"' _ "$rc" "$out" "$VH_A" "$TMP/vh_a.orig"
check "nginx: ... it asks for --optimize, then --centrifugo" \
  has "$out" "run setup.sh --optimize to sync it, then --centrifugo again"
# The closing pass (lib/restart.sh run_post_domain_optimize): a standalone
# --centrifugo ends wired and tuned in one run; this run's explicit sizes are kept.
pdo_case() ( # centrifugo-status [enabled service...] -> what the pass did
  local s=$1 k pdo=none
  shift
  run_optimize() { pdo="optimize=$OPTIMIZE keep=$OPT_KEEP_EXPLICIT"; CENTRIFUGO_WIRED=1; }
  info() { :; }
  ok() { :; }
  # shellcheck disable=SC2154  # associative key, not a variable
  SVC_STATUS=([centrifugo]=$s); ENABLED=([centrifugo]=1)
  for k in "$@"; do ENABLED[$k]=1; done
  OPTIMIZE=0 OPT_KEEP_EXPLICIT=0
  run_post_domain_optimize
  printf '%s status=%s failed=%s after=%s%s' "$pdo" "${SVC_STATUS[centrifugo]}" "$(services_failed && echo 1 || echo 0)" "$OPTIMIZE" "$OPT_KEEP_EXPLICIT"
)
: > "$CF_STUB/healthy"
check "closing pass: --basic --php ... --centrifugo (no --domain) keeps this run's explicit sizes" \
  eq "$(pdo_case OK basic php mariadb)" "optimize=1 keep=1 status=OK failed=0 after=00"
check "closing pass: --centrifugo alone resets the profile like --optimize" \
  eq "$(pdo_case OK)" "optimize=1 keep=0 status=OK failed=0 after=00"
: > "$CENTRIFUGO_NGINX_ETC/h5bp/location/xf_centrifugo.conf"
check "closing pass: a FAILED --centrifugo step gets no pass" \
  eq "$(pdo_case FAILED)" "none status=FAILED failed=1 after=00"
printf 'events {\n    worker_connections 8192;\n}\n' > "$CENTRIFUGO_NGINX_ETC/nginx.conf"
out=$(NGINX_CENTRIFUGO_CONNS=50000 centrifugo_nginx_capacity_check 2>&1)
check "nginx: a standalone --centrifugo asks for --optimize when worker_connections is too small" has "$out" "run setup.sh --optimize"
printf 'events {\n    worker_connections 524288;\n}\n' > "$CENTRIFUGO_NGINX_ETC/nginx.conf"
out=$(NGINX_CENTRIFUGO_CONNS=2000 centrifugo_nginx_capacity_check 2>&1)
check "nginx: no warning when the table already fits" lacks "$out" "run setup.sh --optimize"

# ---------------------------------------------------------------- XenForo
fx_reset; centrifugo_origins_detect
centrifugo_xf_block >/dev/null 2>&1
exp=$TMP/conf_a.exp
{ printf '%s\n' "$XF_ORIG"; centrifugo_xf_block_text; } > "$exp"
check "xf: the block is appended after one blank line" cmp -s "$CONF_A" "$exp"
check "xf: the block carries apiUrl :8001/api, the key, the secret, empty wsUrl and audience, and both slots' APIs (1.22.104)" \
  bash -c 'grep -qxF "\$config['"'"'ussAccelerator'"'"']['"'"'realtime'"'"'] = ['"'"'apiUrl'"'"' => '"'"'http://127.0.0.1:8001/api'"'"', '"'"'apiKey'"'"' => '"'"'$2'"'"', '"'"'secret'"'"' => '"'"'$3'"'"', '"'"'wsUrl'"'"' => '"'"''"'"', '"'"'audience'"'"' => '"'"''"'"', '"'"'apis'"'"' => [['"'"'url'"'"' => '"'"'http://127.0.0.1:8001/api'"'"', '"'"'key'"'"' => '"'"'$2'"'"'], ['"'"'url'"'"' => '"'"'http://127.0.0.1:8003/api'"'"', '"'"'key'"'"' => '"'"'$2'"'"']]];" "$1"' _ "$CONF_A" "$k1" "$s1"
check "xf: the board without the add-on is untouched" bash -c '[[ $(cat "$1") == "$2" ]]' _ "$CONF_C" "${XF_ORIG%$'\n'}"
m=$(md5 "$CONF_A"); ino=$(stat -c '%i %a' "$CONF_A")
out=$(centrifugo_xf_block 2>&1)
check "xf: a re-run is a no-op (already current)" bash -c '[[ $1 == "$2" && $3 == *"already current"* ]]' _ "$m" "$(md5 "$CONF_A")" "$out"
printf "\$config['after'] = 1;\n" >> "$CONF_A"
CF_API_KEY=$k2
centrifugo_xf_block >/dev/null 2>&1
check "xf: a changed value replaces the block where it is (later lines kept)" \
  bash -c '[[ $(grep -c "// BEGIN setup.sh centrifugo" "$1") == 1 && $(tail -n1 "$1") == "\$config['"'"'after'"'"'] = 1;" ]] && grep -qF "$2" "$1"' _ "$CONF_A" "$k2"
check "xf: owner and mode are kept (a new inode: the file is replaced, never written through a link, 1.22.53)" eq "$(stat -c '%a' "$CONF_A")" "${ino#* }"
m=$(md5 "$CONF_A"); : > "$CF_STUB/php-l-fails"; CF_API_KEY=$k1
out=$(centrifugo_xf_block 2>&1)
check "xf: php -l failing leaves the file untouched" bash -c '[[ $1 == "$2" && $3 == *"would not parse"* ]]' _ "$m" "$(md5 "$CONF_A")" "$out"
rm -f "$CF_STUB/php-l-fails"
centrifugo_xf_unblock >/dev/null 2>&1
printf "\$config['after'] = 1;\n" > "$TMP/after.line"
check "xf: removal takes the block and its blank line, byte for byte" \
  bash -c '[[ $(cat "$1") == "$(cat "$2" "$3")" ]]' _ "$CONF_A" "$TMP/conf_a.orig" "$TMP/after.line"
cp "$TMP/conf_a.orig" "$CONF_A"
centrifugo_xf_block >/dev/null 2>&1; centrifugo_xf_unblock >/dev/null 2>&1
check "xf: write then remove is a byte-exact round trip" cmp -s "$CONF_A" "$TMP/conf_a.orig"
out=$(centrifugo_xf_stale_warn 2>&1)
check "xf=off: no managed block, no warning" eq "$out" ""
centrifugo_xf_block >/dev/null 2>&1; m=$(md5 "$CONF_A")
out=$(centrifugo_xf_stale_warn 2>&1)
check "xf=off: a managed block left by xf=auto is named (never updated again), not changed" \
  bash -c '[[ $1 == *"$2 still carries setup.sh'"'"'s managed block"* && $3 == "$4" ]]' _ "$out" "$CONF_A" "$m" "$(md5 "$CONF_A")"
cp "$TMP/conf_a.orig" "$CONF_A"
{ cat "$TMP/conf_a.orig"; printf '?>\n'; } > "$CONF_A"
centrifugo_xf_block >/dev/null 2>&1
check "xf: a closing ?> is removed before the block is appended" \
  bash -c '! grep -qx "?>" "$1" && [[ $(tail -n1 "$1") == "// END setup.sh centrifugo" ]]' _ "$CONF_A"
# 1.22.102: with blank lines after the "?>" the block was appended below it
# and every page printed the secret.
for tail in '?>\n\n' '?>\r\n\r\n' '$x = 1; ?>\n \n\n'; do
  { cat "$TMP/conf_a.orig"; printf '%b' "$tail"; } > "$CONF_A"
  centrifugo_xf_block >/dev/null 2>&1
  check "xf: a closing ?> with blank lines after it is removed too ($tail)" \
    bash -c '! grep -qF "?>" "$1" && [[ $(tail -n1 "$1") == "// END setup.sh centrifugo" ]]' _ "$CONF_A"
done
{ cat "$TMP/conf_a.orig"; printf '\n\n'; } > "$CONF_A"; cp "$CONF_A" "$TMP/conf_a.blank"
centrifugo_xf_block >/dev/null 2>&1; centrifugo_xf_unblock >/dev/null 2>&1
check "xf: trailing blank lines without a ?> survive the round trip" cmp -s "$CONF_A" "$TMP/conf_a.blank"
real_php=$(type -aP php | grep -vF "$STUB/" | head -n1)
if [[ -n $real_php ]] && "$real_php" -r 'exit(function_exists("token_get_all") ? 0 : 1);'; then
  xf_real() ( php_cli_path() { printf '%s' "$real_php"; }; centrifugo_xf_block 2>&1 )
  # Bytes printed when the file is included | the secret PHP sees.
  xf_sees() { "$real_php" -n -r 'ob_start(); include $argv[1]; $n = strlen(ob_get_clean()); echo $n, "|", $config["ussAccelerator"]["realtime"]["secret"] ?? "";' "$1"; }
  { cat "$TMP/conf_a.orig"; printf '?>\n\n\n'; centrifugo_xf_block_text; } > "$CONF_A"
  out=$(xf_real)
  check "xf: a block that already leaks below ?> is repaired" eq "$(xf_sees "$CONF_A")" "0|$CF_HMAC_SECRET"
  # A page request skips the idle slot's API, the command line never does (1.22.105).
  xf_apis() { # sapi: the ports PHP publishes to
    ( CENTRIFUGO_IDLE_DIR=$TMP/idle; centrifugo_xf_line ) | sed "s/PHP_SAPI/'$1'/;1i<?php" > "$TMP/apis.php"
    "$real_php" -n -r 'include $argv[1]; foreach ($config["ussAccelerator"]["realtime"]["apis"] as $a) echo parse_url($a["url"], PHP_URL_PORT), " ";' "$TMP/apis.php"
  }
  mkdir -p "$TMP/idle"; r=$(xf_apis fpm-fcgi)
  : > "$TMP/idle/8003"; : > "$TMP/idle/8002"; r+="|$(xf_apis fpm-fcgi)|$(xf_apis cli)"
  rm -f "$TMP/idle/"*; : > "$TMP/idle/8001"; r+="|$(xf_apis fpm-fcgi)"; rm -rf "${TMP:?}/idle"
  check "xf: a page publishes to the slots that may run, a job to both (1.22.105)" eq "$r" "8001 8003 |8001 |8001 8003 |8003 "
  { cat "$TMP/conf_a.orig"; printf '$config["x"] = 1 ?>\n\n'; centrifugo_xf_block_text; } > "$CONF_A"
  xf_real >/dev/null
  check "xf: ... also when the last statement had no semicolon" eq "$(xf_sees "$CONF_A")" "0|$CF_HMAC_SECRET"
  check "xf: ... and the rotation is asked for, without a value" \
    bash -c '[[ $1 == *rotate=secret*rotate=apikey* && $1 != *"$2"* && $1 != *"$3"* ]]' _ "$out" "$CF_HMAC_SECRET" "$CF_API_KEY"
  m=$(md5 "$CONF_A"); out=$(xf_real)
  check "xf: ... once: the next run changes nothing" bash -c '[[ $1 == "$2" && $3 == *"already current"* && $3 != *rotate=* ]]' _ "$m" "$(md5 "$CONF_A")" "$out"
  { cat "$TMP/conf_a.orig"; printf '?>\n\n\n'; xf_gzip_block; } > "$CONF_A"
  xf_real >/dev/null
  check "xf: a leaked enableGzip block does not make this one leak" eq "$(xf_sees "$CONF_A")" "0|$CF_HMAC_SECRET"
  { cat "$TMP/conf_a.orig"; printf '?>\nfooter\n'; } > "$CONF_A"; cp "$CONF_A" "$TMP/conf_a.footer"
  out=$(xf_real)
  check "xf: text after ?>: no block is written, with a warning" \
    bash -c 'cmp -s "$1" "$2" && [[ $3 == *"printed as text"* ]]' _ "$CONF_A" "$TMP/conf_a.footer" "$out"
else
  printf 'SKIP  xf: blocks below ?> (no php tokenizer)\n'
fi
{ cat "$TMP/conf_a.orig"; printf '// BEGIN setup.sh centrifugo\n'; } > "$CONF_A"; cp "$CONF_A" "$TMP/conf_a.unbal"
out=$(centrifugo_xf_block 2>&1)
check "xf: unbalanced markers are refused" bash -c 'cmp -s "$1" "$2" && [[ $3 == *unbalanced* ]]' _ "$CONF_A" "$TMP/conf_a.unbal" "$out"
{ cat "$TMP/conf_a.orig"; printf "\$config['ussAccelerator']['realtime'] = ['apiUrl' => 'http://127.0.0.1:8001/api', 'apiKey' => 'operator-key-value-0123456789abcdef', 'secret' => '%s'];\n" "$s1"; } > "$CONF_A"
cp "$CONF_A" "$TMP/conf_a.op"
out=$(centrifugo_xf_block 2>&1)
check "xf: an operator's own realtime setting is respected and the differing keys are named" \
  bash -c 'cmp -s "$1" "$2" && [[ $3 == *"sets \$config['"'"'ussAccelerator'"'"']['"'"'realtime'"'"'] itself"* && $3 == *"differ from this Centrifugo: apiKey ("* ]]' _ "$CONF_A" "$TMP/conf_a.op" "$out"
check "xf: the warning never prints a value" bash -c '[[ $1 != *operator-key-value* && $1 != *"$2"* && $1 != *"$3"* ]]' _ "$out" "$k1" "$s1"
cp "$TMP/conf_a.orig" "$CONF_A"; chmod 644 "$CONF_A"
out=$(centrifugo_xf_block 2>&1)
check "xf: a world-readable config.php is warned about, not changed" \
  bash -c '[[ $1 == *"world-readable (mode 644)"* && $(stat -c %a "$2") == 644 ]]' _ "$out" "$CONF_A"
cp "$TMP/conf_a.orig" "$CONF_A"; chmod 640 "$CONF_A"
out=$(centrifugo_xf_block 2>&1)
check "xf: a 0640 config.php gets no mode warning" lacks "$out" "world-readable"
rm -f "$BOARD_A/src/addons/USS/Accelerator/addon.json"; cp "$TMP/conf_a.orig" "$CONF_A"
out=$(centrifugo_xf_block 2>&1)
check "xf: no board runs the add-on -> only a note, nothing written" \
  bash -c 'cmp -s "$1" "$2" && [[ $3 == *"no XenForo root runs the USS Accelerator add-on"* ]]' _ "$CONF_A" "$TMP/conf_a.orig" "$out"
printf '{}\n' > "$BOARD_A/src/addons/USS/Accelerator/addon.json"; printf '{}\n' > "$BOARD_C/src/addons/USS/Accelerator/addon.json"
out=$(centrifugo_xf_block 2>&1)
check "xf: two boards on one Centrifugo get the shared-secret trust warning" has "$out" "2 boards share one Centrifugo and one token secret"
check "xf: no secret reached a fake command's argv" bash -c '! grep -rqF -- "$1" "$2"' _ "$k1" "$CF_STUB"

# ------------------------------------------------------------ credentials
fx_reset; cf_reset; CF_HMAC_SECRET=$s1 CF_API_KEY=$k1
out=$(centrifugo_write_credentials 2>&1)
check "credentials: written 0600, the path printed, never a value" \
  bash -c '[[ $(stat -c %a "$1") == 600 && $2 == *"$1"* && $2 != *"$3"* && $2 != *"$4"* ]]' _ "$CENTRIFUGO_CREDENTIALS" "$out" "$k1" "$s1"
check "credentials: the ACP field map (API URL :8001/api, key, secret, prefix)" \
  bash -c 'grep -q "ussAccRealtimeApiUrl  *http://127.0.0.1:8001/api$" "$1" && grep -q "ussAccRealtimeApiKey  *$2$" "$1" && grep -q "ussAccRealtimeSecret  *$3$" "$1" && grep -q "ussAccRealtimeChannelPrefix  *xf$" "$1"' _ "$CENTRIFUGO_CREDENTIALS" "$k1" "$s1"
ino=$(stat -c %i "$CENTRIFUGO_CREDENTIALS")
out=$(centrifugo_write_credentials 2>&1)
check "credentials: unchanged on a re-run (same file)" bash -c '[[ $1 == *unchanged* && $2 == "$3" ]]' _ "$out" "$ino" "$(stat -c %i "$CENTRIFUGO_CREDENTIALS")"

# ------------------------------------------------------- handshake probe
CENTRIFUGO_WIRED=1 CENTRIFUGO_ORIGINS=(https://site-a.example)
rm -f "$CF_STUB/curl.argv"
check "probe: real Origin 101, foreign Origin 403 -> ok" quiet centrifugo_handshake_probe
check "probe: HTTP/1.1 through nginx on loopback with the vhost's SNI" \
  bash -c 'grep -q -- "--http1.1" "$1" && grep -q -- "--resolve site-a.example:443:127.0.0.1" "$1" && grep -q "https://site-a.example/connection/websocket" "$1"' _ "$CF_STUB/curl.argv"
printf 101 > "$CF_STUB/ws-evil"
out=$(centrifugo_handshake_probe 2>&1); rc=$?
check "probe: a foreign Origin upgraded (101) fails the step" bash -c '[[ $1 != 0 && $2 == *"origin check is not in effect"* ]]' _ "$rc" "$out"
printf 403 > "$CF_STUB/ws-evil"; printf 502 > "$CF_STUB/ws-good"
out=$(centrifugo_handshake_probe 2>&1); rc=$?
check "probe: the real Origin not upgraded is a warning" bash -c '[[ $1 == 0 && $2 == *"returned 502"* ]]' _ "$rc" "$out"
rm -f "$CF_STUB/curl.argv"; CENTRIFUGO_WIRED=0
centrifugo_handshake_probe >/dev/null 2>&1
check "probe: nothing wired -> no probe" not test -e "$CF_STUB/curl.argv"

# -------------------------------------------------------------- plan
cf_reset; printf 'HMAC_SECRET=%s\nAPI_KEY=%s\n' "$s1" "$k1" > "$CENTRIFUGO_SECRETS"
out=$(centrifugo_plan 2>&1)
check "plan: existing secrets show as <kept>, never a value" bash -c '[[ $1 == *"secrets <kept>"* ]] && ! grep -qE "[0-9a-f]{96}" <<<"$1"' _ "$out"
rm -f "$CENTRIFUGO_SECRETS"
out=$(centrifugo_plan 2>&1)
check "plan: a fresh host shows <generated>" has "$out" "secrets <generated>"
OPT["centrifugo.rotate"]=secret
out=$(centrifugo_plan 2>&1)
check "plan: rotate=secret is announced (previous valid 24 h, SIGHUP)" has "$out" "token secret rotated (previous valid 24 h, SIGHUP)"
check "plan: the sizing line (conns -> LimitNOFILE, connection_limit, booking)" has "$out" "conns 10000 -> LimitNOFILE 65536, connection_limit 61440, memory booking 800 MB"
OPT=()

# ------------------------------------------------------------------ purge
pg_case() ( # recorded(1|0) -> summary
  fx_reset; cf_reset; CF_HMAC_SECRET=$s1 CF_API_KEY=$k1
  centrifugo_origins_detect
  centrifugo_nginx_wire >/dev/null 2>&1; centrifugo_xf_block >/dev/null 2>&1
  printf 'HMAC_SECRET=%s\nAPI_KEY=%s\n' "$s1" "$k1" > "$CENTRIFUGO_SECRETS"; printf '{}\n' > "$CENTRIFUGO_CONFIG"
  centrifugo_write_credentials >/dev/null 2>&1
  printf '%s\n' '# setup-centrifugo-unit 1.22' > "$CENTRIFUGO_UNIT_FILE"
  mkdir -p "$CENTRIFUGO_BUILD_LINK_DIR" "$CENTRIFUGO_BUILD_CACHE/src"; ln -sfn "$CENTRIFUGO_BUILD_ROOT/centrifugo" "$CENTRIFUGO_BUILD_LINK_DIR/centrifugo"
  : > "$CF_STUB/active"
  : > "$SETUP_TUNING_FILE"
  if [[ $1 == 1 ]]; then CENTRIFUGO=1; printf 'CENTRIFUGO=1\n' > "$SETUP_TUNING_FILE"; else CENTRIFUGO=0; fi
  centrifugo_purge >/dev/null 2>&1
  printf 'unit=%s root=%s link=%s cache=%s etc=%s secrets=%s creds=%s vhost=%s xf=%s shared=%s active=%s tuning=%s' \
    "$([[ -e $CENTRIFUGO_UNIT_FILE ]] && echo kept || echo gone)" "$([[ -e $CENTRIFUGO_BUILD_ROOT ]] && echo kept || echo gone)" \
    "$([[ -L $CENTRIFUGO_BUILD_LINK_DIR/centrifugo ]] && echo kept || echo gone)" "$([[ -d $CENTRIFUGO_BUILD_CACHE ]] && echo kept || echo gone)" \
    "$([[ -f $CENTRIFUGO_CONFIG ]] && echo kept || echo gone)" "$([[ -f $CENTRIFUGO_SECRETS ]] && echo kept || echo gone)" \
    "$([[ -f $CENTRIFUGO_CREDENTIALS ]] && echo kept || echo gone)" "$(cmp -s "$VH_A" "$TMP/vh_a.orig" && echo restored || echo wired)" \
    "$(cmp -s "$CONF_A" "$TMP/conf_a.orig" && echo restored || echo block)" "$(cat "$CF_STUB/shared-units.log" 2>/dev/null)" \
    "$([[ -f $CF_STUB/active ]] && echo yes || echo no)" "$(tr '\n' ' ' < "$SETUP_TUNING_FILE")"
)
cp -a "$CENTRIFUGO_BUILD_ROOT" "$TMP/cf-root.save"
check "purge: unit, binaries and link go; config, secrets, credentials and cache stay; vhost and config.php restored; last-consumer rule" \
  eq "$(pg_case 1)" "unit=gone root=gone link=gone cache=kept etc=kept secrets=kept creds=kept vhost=restored xf=restored shared=centrifugo active=no tuning=CENTRIFUGO=0 "
rm -rf "$CENTRIFUGO_BUILD_ROOT"; cp -a "$TMP/cf-root.save" "$CENTRIFUGO_BUILD_ROOT"
check "purge: a host that never recorded Centrifugo gets no CENTRIFUGO line (--purge all)" bash -c '[[ $1 == *"tuning=" ]]' _ "$(pg_case 0)"
rm -rf "$CENTRIFUGO_BUILD_ROOT"; cp -a "$TMP/cf-root.save" "$CENTRIFUGO_BUILD_ROOT"
build_po() { PURGE_TARGETS=("$@"); build_purge_order; printf '%s' "${PURGE_ORDER[*]}"; }
ENABLED=()
check "purge order: all puts centrifugo first (its unwire needs nginx)" \
  eq "$(build_po all)" "centrifugo nginx others php mariadb valkey elastic basic"
check "purge order: --purge centrifugo nginx keeps centrifugo before nginx" eq "$(build_po nginx centrifugo)" "centrifugo nginx"
check "purge order: the flag form --purge --centrifugo" eq "$(ENABLED=(); ENABLED["centrifugo"]=1; build_po)" centrifugo

# ===========================================================================
# Part 3: integration points
# ===========================================================================
cf_reset
saved_vps=$(declare -f host_is_vps)
host_is_vps() { return 1; }
nwl() { NGINX_CENTRIFUGO_CONNS=$2 nginx_worker_limits "$1"; printf '%s/%s/%s' "$NGINX_WORKER_PROCESSES" "$NGINX_WORKER_RLIMIT" "$NGINX_WORKER_CONNECTIONS"; }
check "nginx table: no Centrifugo (0) leaves the 1.22.47 values" eq "$(nwl 12 0),$(nwl 1 0)" "8/98304/24576,2/65536/8192"
unset NGINX_CENTRIFUGO_CONNS
check "nginx table: a host without our unit or --centrifugo is unchanged" \
  eq "$(nginx_worker_limits 12; printf '%s/%s/%s' "$NGINX_WORKER_PROCESSES" "$NGINX_WORKER_RLIMIT" "$NGINX_WORKER_CONNECTIONS")" "8/98304/24576"
check "nginx table: 10000 sockets add ceil(2 x 1.25 x 10000 / 8 workers) = 3125 per worker" eq "$(nwl 12 10000)" "8/98304/27701"
check "nginx table: the rlimit doubles until it holds the table plus 1024" eq "$(nwl 12 500000)" "8/196608/180826"
check "nginx table: capped at 524288 with 1024 fds of headroom" eq "$(nwl 1 500000)" "2/524288/523264"
eval "$saved_vps"
check "nofile: Centrifugo's unit floor is 65536" eq "$NOFILE_FLOOR_CENTRIFUGO" 65536
CENTRIFUGO_CONNS=10000
check "nofile: 10000 sockets -> unit 65536, internal (connection_limit) 61440" \
  eq "$(nofile_unit centrifugo),$(nofile_internal centrifugo),$(centrifugo_connection_limit)" "65536,61440,61440"
CENTRIFUGO_CONNS=50000
check "nofile: 50000 sockets -> 131072 / 126976" eq "$(nofile_unit centrifugo),$(nofile_internal centrifugo)" "131072,126976"
check "nofile: the build tool gets the planner's value" eq "$(centrifugo_nofile)" 131072
CENTRIFUGO_CONNS=10000
mkdir -p "$TMP/nf-marked" "$TMP/nf-plain"
printf '# setup-centrifugo-unit 1.22\n' > "$TMP/nf-marked/centrifugo.service"
printf '[Service]\n' > "$TMP/nf-plain/centrifugo.service"
check "nofile: only setup.sh's (marked) centrifugo.service counts as present" \
  bash -c '[[ $1 == *centrifugo* && $2 != *centrifugo* ]]' _ "$(NOFILE_UNIT_DIRS=$TMP/nf-marked nofile_present_services | tr '\n' ' ')" "$(NOFILE_UNIT_DIRS=$TMP/nf-plain nofile_present_services | tr '\n' ' ')"
mkdir -p "$TMP/nf-none"; : > "$TMP/nf-none/nginx.service"
np_rc=0; ( set -Eeuo pipefail; o=$(NOFILE_UNIT_DIRS=$TMP/nf-none nofile_present_services | tr '\n' ' '); [[ $o == "nginx " ]] ) || np_rc=$?
check "nofile: a host without centrifugo.service does not fail the caller under pipefail" test "$np_rc" = 0
out=$(NOFILE_UNIT_DIRS=$TMP/nf-marked NOFILE_FILE_MAX=10485760 NOFILE_CPUS=12 NOFILE_RAM_MB=32000 nofile_plan_report_lines)
check "nofile: the report names the unit value, connection_limit and expected sockets" \
  has "$out" "LimitNOFILE centrifugo: unit 65536 / connection_limit 61440 (10000 expected sockets)"
mb_case() { CENTRIFUGO_CONNS=auto CF_TEST_MEM_MB=$1; printf '%s:%s' "$(centrifugo_conns)" "$(centrifugo_mem_mb)"; }
check "memory: auto sockets one per MB of RAM in 256 MB steps, 2000..10000 (1, 2, 3.9, 8, 64 GB)" eq "$(mb_case 1024),$(mb_case 2048),$(mb_case 3900),$(mb_case 8192),$(mb_case 65536)" "2000:237,2048:240,3840:366,8192:672,10000:800"
check "memory: no cliff at the 4 GB class (3499 vs 3501 MB within 1 MB of booking)" bash -c '(( $2 - $1 <= 1 ))' _ "$(CENTRIFUGO_CONNS=auto CF_TEST_MEM_MB=3499; centrifugo_mem_mb)" "$(CENTRIFUGO_CONNS=auto CF_TEST_MEM_MB=3501; centrifugo_mem_mb)"
check "memory: a few MB of MemTotal drift (3797 vs 3800) plans the same sockets" eq "$(mb_case 3797)" "$(mb_case 3800)"
check "memory: the booking is capped at 2048 MB" eq "$(CENTRIFUGO_CONNS=200000; centrifugo_mem_mb)" 2048
CENTRIFUGO_CONNS=10000; CF_TEST_MEM_MB=8192
check "memory: booked off the services' share and counted as booked" \
  bash -c 'b=$(sed -n "/^plan_memory_budget()/,/^}/p" "$1"); [[ $b == *"svc_usable=\$(( usable - hp_mb - OPT_CENTRIFUGO_MB - OPT_NODE_MB - OPT_ANUBIS_MB ))"* && $b == *"+ hp_mb + OPT_CENTRIFUGO_MB + OPT_NODE_MB + OPT_ANUBIS_MB + OPT_GATED_PHP_MB ))"* && $b == *"OPT_CENTRIFUGO_MB=\$(centrifugo_mem_mb"* ]]' _ "$ALL_SRC_FILE"
out0=$(OPT_CENTRIFUGO_MB=0 memory_plan_summary Memory); out1=$(OPT_CENTRIFUGO_MB=299 memory_plan_summary Memory)
check "memory: the summary names Centrifugo only when booked (old string otherwise)" \
  bash -c '[[ $1 != *Centrifugo* && $2 == *" Centrifugo=299MB)" && ${2% Centrifugo=299MB)} == "${1%)}" ]]' _ "$out0" "$out1"
check "memory: an install with --centrifugo books it (plan_install_budget)" \
  bash -c 'sed -n "/^plan_install_budget()/,/^}/p" "$1" | grep -q "ENABLED\[centrifugo\]:-0} -eq 1 && .*OPT_DETECTED+=(centrifugo)"' _ "$ALL_SRC_FILE"
absent=""
for k in CENTRIFUGO CENTRIFUGO_VERSION CENTRIFUGO_DOMAINS CENTRIFUGO_PREFIXES CENTRIFUGO_CONNS CENTRIFUGO_XF CENTRIFUGO_NGINX; do
  [[ " ${RESET_KEEP_PINS[*]} " == *" $k "* ]] || absent+="$k "
done
check "overrides: the profile reset keeps every --centrifugo choice ${absent:+(missing: $absent)}" test -z "$absent"
check "overrides: the profile reset clears a stale CENTRIFUGO_ENGINE (removed engine= option)" \
  bash -c '[[ " $* " != *" CENTRIFUGO_ENGINE "* ]]' _ "${RESET_KEEP_PINS[@]}"
check "persist: the recorded choices are the seven keys and never a secret" \
  bash -c 'b=$(sed -n "/^centrifugo_persist()/,/^}/p" "$1"); [[ $(grep -c persist_tuning_var <<<"$b") == 7 ]] && ! grep -qiE "secret|api_key|hmac" <<<"$b"' _ "$ALL_SRC_FILE"
: > "$SETUP_TUNING_FILE"; CENTRIFUGO_WANT_VERSION=pin CENTRIFUGO_DOMAINS=site-a.example,www.site-a.example
centrifugo_persist
check "persist: a list survives a shell round trip; no engine line is written" \
  bash -c '. "$1"; [[ $CENTRIFUGO_DOMAINS == site-a.example,www.site-a.example && $CENTRIFUGO == 1 ]] && ! grep -q "^CENTRIFUGO_ENGINE=" "$1"' _ "$SETUP_TUNING_FILE"
CENTRIFUGO_DOMAINS=auto

# Watchdog.
mkdir -p "$TMP/wd-marked" "$TMP/wd-plain"
printf '# setup-centrifugo-unit 1.22\n' > "$TMP/wd-marked/centrifugo.service"
printf '[Service]\n' > "$TMP/wd-plain/centrifugo.service"
check "watchdog: setup.sh's centrifugo.service is watched, a foreign one is not" \
  bash -c '[[ $1 == centrifugo.service && -z $2 ]]' _ "$(WD_UNIT_DIRS=$TMP/wd-marked wd_units)" "$(WD_UNIT_DIRS=$TMP/wd-plain wd_units)"
: > "$CF_STUB/healthy"
check "watchdog: /health answering on 127.0.0.1:8001 is alive" bash -c '[[ $1 == alive* && $1 == *"http://127.0.0.1:8001/health"* ]]' _ "$(wd_probe centrifugo.service)"
rm -f "$CF_STUB/healthy"
check "watchdog: a refused /health is a failed probe" bash -c '[[ $1 == fail* ]]' _ "$(wd_probe centrifugo.service)"
: > "$CF_STUB/healthy"
mkdir -p "$WD_STATE_DIR"; : > "$WD_STATE_DIR/centrifugo.service.hang"; : > "$WD_STATE_DIR/nginx.service.hang"
( WD_UNIT_DIRS=$TMP/wd-marked; watchdog_purge_targets centrifugo ) >/dev/null 2>&1
check "watchdog: --purge centrifugo clears only its probe state" \
  bash -c '[[ ! -e $1/centrifugo.service.hang && -e $1/nginx.service.hang ]]' _ "$WD_STATE_DIR"
check "watchdog: no crash drop-in for centrifugo.service (its own Restart=)" \
  not grep -qE '_watchdog_(write|rm)_dropin centrifugo' "$ROOT/lib/watchdog.sh"

# Shared build units (1.22.73: Centrifugo is only staged by --optimize; it
# needs neither the CPU-change unit nor the old refresh timer).
sb_case() ( # except -> left|none
  T=$TMP/sb; rm -rf "$T"; mkdir -p "$T/cf"
  NGINX_ROOT=$T/nginx SETUP_BUILD_PHP_ROOT=$T/php SETUP_BUILD_VALKEY_ROOT=$T/valkey
  printf 'centrifugo=6.10.4\n' > "$T/cf/build.info"
  _setup_build_left "$1" && echo left || echo none
)
check "shared units: a Centrifugo build alone keeps no shared unit" eq "$(sb_case nginx),$(sb_case centrifugo)" "none,none"
check "shared units: centrifugo_build_purge applies the last-consumer rule with its name" \
  bash -c 'sed -n "/^centrifugo_build_purge()/,/^}/p" "$1" | grep -q "setup_build_remove_shared_units_if_last centrifugo"' _ "$ALL_SRC_FILE"
check "shared units: Centrifugo's build-common copy is not refreshed with the build tools" lacks "$SETUP_BUILD_COMMON_COPIES" "setup-centrifugo"
check "no automatic update: the tool has no refresh subcommand" not grep -qE '^[[:space:]]+refresh\)' "$ROOT/tools/centrifugo-build.sh"
check "no automatic update: Centrifugo is in no build-common chain" not grep -q CENTRIFUGO "$ROOT/tools/build-common.sh"

# Diagnostics redaction.
printf 'HMAC_SECRET=%s\nAPI_KEY=%s\nHMAC_PREVIOUS=%s\n  "hmac_secret_key": "%s",\n    "key": "%s",\n%s\nX-API-Key: %s\n' \
  "$s1" "$k1" "$s2" "$s1" "$k1" "$(centrifugo_xf_line)" "$k1" > "$TMP/diag.log"
redact_diagnostics "$TMP/diag.log"
check "diagnostics: secrets.env, config.json, config.php and header forms are all redacted" \
  bash -c '! grep -qF -- "$2" "$1" && ! grep -qF -- "$3" "$1" && ! grep -qF -- "$4" "$1" && [[ $(grep -c "\*\*\*" "$1") -ge 7 ]]' _ "$TMP/diag.log" "$s1" "$k1" "$s2"
check "diagnostics: centrifugo.service is inspected only when it is setup.sh's" \
  bash -c 'sed -n "/^run_diagnostics()/,/^}/p" "$1" | grep -qF "centrifugo_unit_is_ours && units+=(\"\${CENTRIFUGO_UNIT}.service\")"' _ "$ALL_SRC_FILE"
check "diagnostics: the API key is cleared from memory after the info call" \
  bash -c 'sed -n "/^diag_centrifugo()/,/^}/p" "$1" | grep -q "CF_HMAC_SECRET=\"\" CF_API_KEY=\"\""' _ "$ALL_SRC_FILE"

# CLI.
cli_refused() { local k; for k in secret key port apikey engine; do ( kv_set centrifugo "$k" x ) >/dev/null 2>&1 && return 1; done; return 0; }
cli_known() { local k; for k in domain prefix conns version xf nginx rotate takeover; do ( kv_set centrifugo "$k" x ) >/dev/null 2>&1 || return 1; done; return 0; }
check "cli: secret=, key=, apikey=, port= and the removed engine= are unknown --centrifugo options" cli_refused
check "cli: every documented option is accepted" cli_known
check "cli: an empty --centrifugo value is refused (no silent fall-back)" not eval '( kv_set centrifugo domain "" ) >/dev/null 2>&1'
out=$(usage 2>&1 | tr -s ' \n' '  ')
check "cli: --help gives conns=auto as one per MB of RAM and names nginx's connection table" \
  bash -c '[[ $1 == *"conns expected peak member sockets (auto: one per MB of RAM, 2000..10000;"* && $1 == *"booking and nginx'"'"'s connection table"* && $1 != *50000* ]]' _ "$out"
check "CI: tools/centrifugo-build.sh is syntax-checked and in the build-tools ShellCheck group" \
  bash -c '[[ $(grep -c "tools/centrifugo-build.sh" "$1") -ge 2 ]]' _ "$ROOT/.github/workflows/ci.yml"
check "CI: tests/bench-centrifugo/*.sh are syntax-checked and ShellChecked" \
  bash -c '[[ $(grep -c "tests/bench-centrifugo/\*\.sh" "$1") -ge 2 ]]' _ "$ROOT/.github/workflows/ci.yml"

printf '\nTOTAL pass=%d fail=%d\n' "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]]
