#!/usr/bin/env bash
# Unit tests for the small operator tools (1.22.106):
#   - tools/ffmpeg-update.sh: installs the pinned archive, does nothing when
#     it is installed already, and leaves the installed binaries untouched
#     after a failed download, a wrong checksum or a binary that does not run;
#   - tools/pin-trees.sh: rewrites the four pin lines of setup.sh, CHECK=1
#     only compares, and a failed step never changes setup.sh.
# No root, no network and no system changes: the tools run as copies below a
# scratch directory (the fixed paths of ffmpeg-update.sh are rewritten to
# it), with fake curl, git, dpkg, id and apt-get first in PATH.
# Usage: bash tests/unit/t-tools.sh
# shellcheck disable=SC2016
if [[ ${BASH_SOURCE[0]} != "$0" ]]; then
  bash "${BASH_SOURCE[0]}"
  return
fi
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
PASS=0
FAIL=0
TMP=$(mktemp -d "${TMPDIR:-/tmp}/setup-test-tools.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
unset FORCE CHECK

t_pass() { PASS=$((PASS + 1)); printf 'PASS  %s\n' "$*"; }
t_fail() {
  FAIL=$((FAIL + 1))
  printf 'FAIL  %s\n' "$*"
  printf '::error file=tests/unit/t-tools.sh,title=tools test failed::%s\n' "$*"
}
check() {
  local desc=$1
  shift
  if "$@"; then t_pass "$desc"; else t_fail "$desc"; fi
}
has() { [[ $1 == *"$2"* ]]; }
sum() { sha256sum "$1" | cut -d' ' -f1; }
REAL_TAR=$(command -v tar) REAL_SUM=$(command -v sha256sum)
export REAL_TAR REAL_SUM

# ---------------------------------------------------------------------------
# tools/ffmpeg-update.sh
# ---------------------------------------------------------------------------
F=$TMP/ff; mkdir -p "$F/bin" "$F/inst" "$F/pkg/top/bin"
BUILD=$(sed -n 's/^BUILD=\([^ ]*\).*/\1/p' "$ROOT/tools/ffmpeg-update.sh")
mk_av() { # file name version [exit status]
  printf '#!/bin/sh\necho "%s version %s"\necho more\nexit %s\n' "$2" "$3" "${4:-0}" > "$1"; chmod 755 "$1"
}
mk_archive() { # out [ffprobe's exit status]
  mk_av "$F/pkg/top/bin/ffmpeg" ffmpeg "$BUILD-new"
  mk_av "$F/pkg/top/bin/ffprobe" ffprobe "$BUILD-new" "${2:-0}"
  "$REAL_TAR" -C "$F/pkg" -cJf "$1" top
}
# curl: logs its URL, fails with FAKE_CURL_RC, else serves FAKE_ARCHIVE.
cat > "$F/bin/curl" <<'EOF'
#!/bin/bash
echo "${!#}" >> "$FF/curl.log"
[[ ${FAKE_CURL_RC:-0} == 0 ]] || exit "$FAKE_CURL_RC"
while (( $# )); do [[ $1 == --output ]] && { cp "$FAKE_ARCHIVE" "$2"; exit; }; shift; done
exit 2
EOF
printf '#!/bin/sh\necho 0\n' > "$F/bin/id"
printf '#!/bin/sh\necho amd64\n' > "$F/bin/dpkg"
printf '#!/bin/sh\necho "apt-get $*" >> "$FF/apt.log"\n' > "$F/bin/apt-get"
chmod 755 "$F/bin/"*
printf 'ID=ubuntu\nVERSION_ID="26.04"\n' > "$F/os-release"; echo ca > "$F/ca.crt"
mk_archive "$F/good.tar.xz"; mk_archive "$F/broken.tar.xz" 1
ff_copy() { # ARCHIVE: the tool pinned to ARCHIVE's sum, every path below $F
  sed -e "s#^INSTALL_DIR=.*#INSTALL_DIR=$F/inst#" -e "s#^STATE_FILE=.*#STATE_FILE=$F/state/archive.sha256#" \
    -e "s#^LOCK_FILE=.*#LOCK_FILE=$F/lock#" -e "s#/etc/os-release#$F/os-release#" \
    -e "s#/etc/ssl/certs/ca-certificates.crt#$F/ca.crt#" -e "s#^SHA256_amd64=.*#SHA256_amd64=$(sum "$1")#" \
    "$ROOT/tools/ffmpeg-update.sh" > "$F/tool.sh"
}
ff_copy "$F/good.tar.xz"
# Nothing below runs unless every system path was rewritten.
if sed 's/#.*//' "$F/tool.sh" | grep -nE '(/usr/local|/var/lib|/run/|/etc/)'; then
  t_fail "ffmpeg-update.sh names a system path this test does not redirect"
  printf '\nTOTAL: %d passed, %d failed\n' "$PASS" "$FAIL"; exit 1
fi
ff() { # ARCHIVE-SERVED [VAR=value...] -> output, rc=N
  local a=$1 rc=0 o
  shift; : > "$F/curl.log"
  o=$(env PATH="$F/bin:$PATH" FF="$F" FAKE_ARCHIVE="$a" "$@" bash "$F/tool.sh" 2>&1) || rc=$?
  printf '%s\nrc=%s' "$o" "$rc"
}
ff_old() { rm -rf "$F/state"; mk_av "$F/inst/ffmpeg" ffmpeg old; mk_av "$F/inst/ffprobe" ffprobe old; OLD=$(ff_sums); }
ff_sums() { cat "$F/inst/ffmpeg" "$F/inst/ffprobe" | sha256sum; }
# The old pair serves, no state was written and no work directory stays.
ff_untouched() { [[ $(ff_sums) == "$OLD" && ! -e $F/state/archive.sha256 && $(ls -A "$F/inst" | tr '\n' ' ') == "ffmpeg ffprobe " ]]; }

ff_old
out=$(ff "$F/good.tar.xz" FAKE_CURL_RC=22)
check "ffmpeg: a failed download ends non-zero and says so" bash -c '[[ $1 == *"could not download"*"rc=1" ]]' _ "$out"
check "ffmpeg: ... and leaves the installed binaries untouched" ff_untouched
out=$(ff "$F/broken.tar.xz")
check "ffmpeg: a wrong checksum is refused" bash -c '[[ $1 == *"does not match the pinned checksum"*"rc=1" ]]' _ "$out"
check "ffmpeg: ... and leaves the installed binaries untouched" ff_untouched
ff_copy "$F/broken.tar.xz"
out=$(ff "$F/broken.tar.xz")
check "ffmpeg: a new ffprobe that does not run is refused" bash -c '[[ $1 == *"the new ffprobe does not run"*"rc=1" ]]' _ "$out"
check "ffmpeg: ... and neither binary is replaced" ff_untouched
printf 'not an archive\n' > "$F/junk"; ff_copy "$F/junk"
out=$(ff "$F/junk")
check "ffmpeg: an archive that cannot be unpacked changes nothing" bash -c '[[ $1 != *"rc=0" ]]' _ "$out"
check "ffmpeg: ... and leaves the installed binaries untouched" ff_untouched

ff_copy "$F/good.tar.xz"
out=$(ff "$F/good.tar.xz")
check "ffmpeg: the pinned archive is installed" bash -c '[[ $1 == *"FFmpeg installed:"*"ffmpeg version $2-new"*"ffprobe version $2-new"*"rc=0" ]]' _ "$out" "$BUILD"
check "ffmpeg: ... both binaries, mode 755, no work directory left" \
  test "$(cd "$F/inst" && stat -c '%n %a' ./* .ffmpeg* 2>/dev/null | tr '\n' ' ')" = "./ffmpeg 755 ./ffprobe 755 "
check "ffmpeg: ... and the checksum recorded" test "$(cat "$F/state/archive.sha256")" = "$(sum "$F/good.tar.xz")"
check "ffmpeg: the download comes from the pinned release over https" \
  grep -qE "^https://github.com/BtbN/FFmpeg-Builds/releases/download/autobuild-[0-9-]+/ffmpeg-$BUILD-linux64-gpl-[0-9.]+\.tar\.xz$" "$F/curl.log"
ino=$(stat -c %i "$F/inst/ffmpeg" "$F/inst/ffprobe")
out=$(ff "$F/good.tar.xz")
check "ffmpeg: a second run finds it installed and downloads nothing" \
  bash -c '[[ $1 == *"already installed"*"rc=0" && ! -s $2 && $3 == "$4" ]]' _ "$out" "$F/curl.log" "$ino" "$(stat -c %i "$F/inst/ffmpeg" "$F/inst/ffprobe")"
out=$(ff "$F/good.tar.xz" FORCE=1)
check "ffmpeg: FORCE=1 installs it again" bash -c '[[ $1 == *"FFmpeg installed:"*"rc=0" && -s $2 ]]' _ "$out" "$F/curl.log"
mk_av "$F/inst/ffprobe" ffprobe other
out=$(ff "$F/good.tar.xz")
check "ffmpeg: a replaced ffprobe is not current: installed again" has "$out" "ffprobe version $BUILD-new"
out=$( exec 8>"$F/lock"; flock 8; ff "$F/good.tar.xz" FORCE=1 )
check "ffmpeg: a second run at the same time is refused" bash -c '[[ $1 == *"already running"*"rc=1" ]]' _ "$out"
check "ffmpeg: no package was installed (curl, xz and the CA file are there)" test ! -e "$F/apt.log"

# ---------------------------------------------------------------------------
# tools/pin-trees.sh
# ---------------------------------------------------------------------------
P=$TMP/pin; mkdir -p "$P/repo/tools" "$P/bin" "$P/ngx/scripts" "$P/mbk" "$P/tmp"
cp "$ROOT/tools/pin-trees.sh" "$P/repo/tools/"
echo 'server {}' > "$P/ngx/a.conf"; echo 'echo x' > "$P/ngx/scripts/b.sh"; echo 'echo y' > "$P/mbk/c.sh"
NSHA=$(printf '1%.0s' {1..40}) MSHA=$(printf '2%.0s' {1..40})
echo "$NSHA" > "$P/ngx.sha"; echo "$MSHA" > "$P/mbk.sha"
# git -C DIR CMD: HEAD is DIR.sha; on the origin unless FAKE_UNPUSHED names
# DIR; the archive is DIR itself (FAKE_ARCHIVE_RC: it breaks off).
cat > "$P/bin/git" <<'EOF'
#!/bin/bash
d=$2
case $3 in
  rev-parse) cat "$d.sha" ;;
  fetch) exit "${FAKE_FETCH_RC:-0}" ;;
  branch) [[ ${FAKE_UNPUSHED:-} == "${d##*/}" ]] || echo "  origin/main" ;;
  archive) "$REAL_TAR" -C "$d" -cf - .; exit "${FAKE_ARCHIVE_RC:-0}" ;;
  *) exit 2 ;;
esac
EOF
# sha256sum: with FAKE_SUM_FAIL=1 the hash over the files breaks off.
cat > "$P/bin/sha256sum" <<'EOF'
#!/bin/bash
if (( $# )) && [[ ${FAKE_SUM_FAIL:-0} == 1 ]]; then "$REAL_SUM" "$1"; exit 1; fi
exec "$REAL_SUM" "$@"
EOF
chmod 755 "$P/bin/"*
pin_setup() {
  printf '#!/bin/bash\nreadonly CONFIG_REPO_PIN="old"\nreadonly CONFIG_TREE_SHA256="old"\nkeep="$1 @x"\nreadonly MYSQLBACKUP_REPO_PIN="old"\nreadonly MYSQLBACKUP_TREE_SHA256="old"\necho end\n' > "$P/repo/setup.sh"
  chmod 755 "$P/repo/setup.sh"; PIN0=$(sum "$P/repo/setup.sh")
}
pin() { # [VAR=value...] -> output, rc=N
  local rc=0 o
  o=$(env PATH="$P/bin:$PATH" TMPDIR="$P/tmp" "$@" bash "$P/repo/tools/pin-trees.sh" "$P/ngx" "$P/mbk" 2>&1) || rc=$?
  printf '%s\nrc=%s' "$o" "$rc"
}
pin_same() { [[ $(sum "$P/repo/setup.sh") == "$PIN0" ]]; }
th() { ( cd "$1" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum ) | sha256sum | cut -d' ' -f1; }

pin_setup
out=$(pin CHECK=1)
check "pin-trees: CHECK=1 on old pins exits 1 and shows both" bash -c '[[ $1 == *"pins differ"*"CONFIG_REPO_PIN=\"old\""*"$2"*"rc=1" ]]' _ "$out" "$NSHA"
check "pin-trees: ... and does not change setup.sh" pin_same
out=$(pin FAKE_UNPUSHED=mbk)
check "pin-trees: a commit its origin does not have is refused" bash -c '[[ $1 == *"$2/mbk HEAD "*"push it first"*"rc=1" ]]' _ "$out" "$P"
check "pin-trees: ... and setup.sh is unchanged (also the good repository's pin)" pin_same
out=$(pin FAKE_ARCHIVE_RC=1)
check "pin-trees: an archive that breaks off is refused" bash -c '[[ $1 != *"rc=0" ]]' _ "$out"
check "pin-trees: ... and setup.sh is unchanged" pin_same
out=$(pin FAKE_SUM_FAIL=1)
check "pin-trees: a hash that breaks off is refused" bash -c '[[ $1 != *"rc=0" ]]' _ "$out"
check "pin-trees: ... and setup.sh is unchanged" pin_same
check "pin-trees: a failed run leaves no unpacked tree behind" test -z "$(ls -A "$P/tmp")"

pin_setup
out=$(pin)
check "pin-trees: writes the pins" bash -c '[[ $1 == *"server-configs-nginx 111111111111 "*"rc=0" ]]' _ "$out"
want=$(printf '#!/bin/bash\nreadonly CONFIG_REPO_PIN="%s"\nreadonly CONFIG_TREE_SHA256="%s"\nkeep="$1 @x"\nreadonly MYSQLBACKUP_REPO_PIN="%s"\nreadonly MYSQLBACKUP_TREE_SHA256="%s"\necho end' \
  "$NSHA" "$(th "$P/ngx")" "$MSHA" "$(th "$P/mbk")")
check "pin-trees: ... exactly the four lines, commit and tree hash" test "$(cat "$P/repo/setup.sh")" = "$want"
check "pin-trees: ... and setup.sh stays executable" test -x "$P/repo/setup.sh"
PIN0=$(sum "$P/repo/setup.sh")
out=$(pin CHECK=1 FAKE_FETCH_RC=1)
check "pin-trees: CHECK=1 on current pins exits 0 (also when the fetch fails)" bash -c '[[ $1 == *"pins are current"*"rc=0" ]]' _ "$out"
out=$(pin)
check "pin-trees: a second run changes nothing" pin_same
echo 'server { listen 80; }' > "$P/ngx/a.conf"
out=$(pin CHECK=1)
check "pin-trees: CHECK=1 notices a tree that differs at the same commit" bash -c '[[ $1 == *"CONFIG_TREE_SHA256"*"rc=1" ]]' _ "$out"
check "pin-trees: no unpacked tree is left behind" test -z "$(ls -A "$P/tmp")"

printf '\nTOTAL: %d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
