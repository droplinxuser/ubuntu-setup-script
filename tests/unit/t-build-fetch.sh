#!/usr/bin/env bash
# Unit tests for the source download chain (tools/build-common.sh,
# fetch_first / fetch_to / tofu_check / fetch_mirror), 1.22.50:
#   - a file that downloads but fails its published SHA-256 (or the hash
#     pinned on this host's first download) is never replaced by another
#     upstream source: a Git tag snapshot has no published hash and used to
#     be accepted on first use after php.net's tarball was rejected;
#   - only the project's mirror may stand in, and only with the very hash
#     the first file failed; otherwise the build stops (exit 65);
#   - a download failure (no file) still moves on to the next source.
# No root, no network: http_get is a fake that serves files from a table.
# Usage: bash tests/unit/t-build-fetch.sh
# shellcheck disable=SC2016,SC2317,SC2329
if [[ ${BASH_SOURCE[0]} != "$0" ]]; then
  bash "${BASH_SOURCE[0]}"
  return
fi
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
PASS=0
FAIL=0
TMP=$(mktemp -d "${TMPDIR:-/tmp}/setup-test-build-fetch.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

t_pass() { PASS=$((PASS + 1)); printf 'PASS  %s\n' "$*"; }
t_fail() {
  FAIL=$((FAIL + 1))
  printf 'FAIL  %s\n' "$*"
  printf '::error file=tests/unit/t-build-fetch.sh,title=build fetch test failed::%s\n' "$*"
}
check() {
  local desc=$1
  shift
  if "$@"; then t_pass "$desc"; else t_fail "$desc"; fi
}

# Content served per URL: $TMP/www/<url with / replaced by _>; a missing
# entry is a failed download.  The mirror is BUILD_MIRROR=https://mirror.
mkdir -p "$TMP/www"
serve() { printf '%s' "$2" > "$TMP/www/$(printf '%s' "$1" | tr '/:' '__')"; }
sha() { printf '%s' "$1" | sha256sum | awk '{print $1}'; }

# run CACHE CODE: CODE with build-common sourced, the fake network and a
# fresh source cache; prints the output and "rc=N" last.
run() {
  local cache=$1 code=$2
  mkdir -p "$cache"
  SRC_CACHE=$cache SETUP_BUILD_MIRROR=https://mirror LOG_TAG=t-build-fetch WWW=$TMP/www \
    bash -c '. "$1/tools/build-common.sh"; set +eE; trap - ERR
      logger() { :; }
      http_get() {
        local f; f="$WWW/$(printf "%s" "$1" | tr "/:" "__")"
        [[ -f $f ]] || return 1
        if [[ -n ${2:-} ]]; then cat "$f" > "$2"; else cat "$f"; fi
      }
      FETCH_NAME=php
      out=$( eval "$2" ); rc=$?
      printf "%s\nrc=%s\n" "$out" "$rc"' _ "$ROOT" "$code" 2>&1
}

good='genuine php source'
evil='tampered php source'
snap='tag snapshot'
GOOD=$(sha "$good")

# 1. Tampered first source with a published hash: the snapshot is refused.
serve https://php.example/php-9.9.9.tar.xz "$evil"
serve https://github.example/php-src-9.9.9.tar.gz "$snap"
out=$(run "$TMP/c1" "fetch_first 'https://php.example/php-9.9.9.tar.xz|$TMP/c1/php-9.9.9.tar.xz|$GOOD' 'https://github.example/php-src-9.9.9.tar.gz|$TMP/c1/php-src-9.9.9.tar.gz|'")
check "a SHA-256 mismatch stops the build (exit 65)" grep -qx 'rc=65' <<<"$out"
check "the unverified tag snapshot is never fetched after a mismatch" test ! -e "$TMP/c1/php-src-9.9.9.tar.gz"
check "no hash is pinned for the snapshot" test ! -e "$TMP/c1/sums/php-src-9.9.9.tar.gz"
check "the report names the integrity failure" grep -q 'integrity check failed for php-9.9.9.tar.xz' <<<"$out"

# 2. The mirror may stand in with the published hash.
serve https://mirror/php/php-9.9.9.tar.xz "$good"
out=$(run "$TMP/c2" "fetch_first 'https://php.example/php-9.9.9.tar.xz|$TMP/c2/php-9.9.9.tar.xz|$GOOD' 'https://github.example/php-src-9.9.9.tar.gz|$TMP/c2/php-src-9.9.9.tar.gz|'")
check "after a mismatch the mirror's copy with the published hash is used" grep -qx 'rc=0' <<<"$out"
check "the file served is the genuine one" test "$(cat "$TMP/c2/php-9.9.9.tar.xz" 2>/dev/null)" = "$good"
check "the snapshot is still not fetched" test ! -e "$TMP/c2/php-src-9.9.9.tar.gz"

# 3. A mirror copy that does not match the failed hash is refused too.
serve https://mirror/php/php-9.9.9.tar.xz "$evil"
out=$(run "$TMP/c3" "fetch_first 'https://php.example/php-9.9.9.tar.xz|$TMP/c3/php-9.9.9.tar.xz|$GOOD' 'https://github.example/php-src-9.9.9.tar.gz|$TMP/c3/php-src-9.9.9.tar.gz|'")
check "a mirror copy with the wrong hash is refused (exit 65)" grep -qx 'rc=65' <<<"$out"
rm -f "$TMP/www/https___mirror_php_php-9.9.9.tar.xz"

# 4. A download failure (nothing served) still falls through to the next
#    source, which is pinned on first use as before.
rm -f "$TMP/www/https___php.example_php-9.9.9.tar.xz"
out=$(run "$TMP/c4" "fetch_first 'https://php.example/php-9.9.9.tar.xz|$TMP/c4/php-9.9.9.tar.xz|$GOOD' 'https://github.example/php-src-9.9.9.tar.gz|$TMP/c4/php-src-9.9.9.tar.gz|'")
check "an unreachable first source falls through to the next one" grep -qx 'rc=0' <<<"$out"
check "the next source is pinned on first use" test "$(cat "$TMP/c4/sums/php-src-9.9.9.tar.gz" 2>/dev/null)" = "$(sha "$snap")"

# 5. A pinned (first-use) file that changed upstream stops the build, and
#    the next upstream source is not tried.
serve https://lib.example/libx-1.tar.gz 'libx changed'
serve https://github.example/libx-1-snap.tar.gz 'libx snapshot'
mkdir -p "$TMP/c5/sums"; sha 'libx original' | tr -d '\n' > "$TMP/c5/sums/libx-1.tar.gz"
out=$(run "$TMP/c5" "fetch_first 'https://lib.example/libx-1.tar.gz|$TMP/c5/libx-1.tar.gz|' 'https://github.example/libx-1-snap.tar.gz|$TMP/c5/libx-1-snap.tar.gz|'")
check "a file that changed since its first-use pin stops the build (exit 65)" grep -qx 'rc=65' <<<"$out"
check "the second upstream source is not tried after a pin mismatch" test ! -e "$TMP/c5/libx-1-snap.tar.gz"
# ... while the mirror's copy of the original bytes is accepted (GitHub
# regenerated archives: the mirror keeps the pinned bytes).
serve https://mirror/php/libx-1.tar.gz 'libx original'
out=$(run "$TMP/c5" "fetch_first 'https://lib.example/libx-1.tar.gz|$TMP/c5/libx-1.tar.gz|' 'https://github.example/libx-1-snap.tar.gz|$TMP/c5/libx-1-snap.tar.gz|'")
check "the mirror's copy that matches the first-use pin is accepted" grep -qx 'rc=0' <<<"$out"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
