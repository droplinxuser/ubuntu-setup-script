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

# 4. 1.22.70: a download failure (nothing served) at a source with a
#    published hash no longer falls through to an unhashed alternate: the
#    snapshot is not fetched or pinned, and only the mirror's copy with the
#    published hash may stand in.
rm -f "$TMP/www/https___php.example_php-9.9.9.tar.xz"
out=$(run "$TMP/c4" "fetch_first 'https://php.example/php-9.9.9.tar.xz|$TMP/c4/php-9.9.9.tar.xz|$GOOD' 'https://github.example/php-src-9.9.9.tar.gz|$TMP/c4/php-src-9.9.9.tar.gz|'")
check "an unreachable hashed source does not fall through to an unhashed one" grep -qvx 'rc=0' <<<"$out"
check "the unhashed snapshot is not fetched" test ! -e "$TMP/c4/php-src-9.9.9.tar.gz"
check "no first-use pin is written for the snapshot" test ! -e "$TMP/c4/sums/php-src-9.9.9.tar.gz"
check "the skip is reported" grep -q 'skipped https://github.example/php-src-9.9.9.tar.gz: no published hash' <<<"$out"
serve https://mirror/php/php-9.9.9.tar.xz "$good"
out=$(run "$TMP/c4b" "fetch_first 'https://php.example/php-9.9.9.tar.xz|$TMP/c4b/php-9.9.9.tar.xz|$GOOD' 'https://github.example/php-src-9.9.9.tar.gz|$TMP/c4b/php-src-9.9.9.tar.gz|'")
check "the mirror's copy with the published hash stands in" grep -qx 'rc=0' <<<"$out"
check "...and the snapshot is still not fetched" test ! -e "$TMP/c4b/php-src-9.9.9.tar.gz"
rm -f "$TMP/www/https___mirror_php_php-9.9.9.tar.xz"
# An alternate this host pinned earlier is still tried against its pin.
mkdir -p "$TMP/c4c/sums"; sha "$snap" | tr -d '\n' > "$TMP/c4c/sums/php-src-9.9.9.tar.gz"
out=$(run "$TMP/c4c" "fetch_first 'https://php.example/php-9.9.9.tar.xz|$TMP/c4c/php-9.9.9.tar.xz|$GOOD' 'https://github.example/php-src-9.9.9.tar.gz|$TMP/c4c/php-src-9.9.9.tar.gz|'")
check "an alternate pinned earlier is used when it matches its pin" grep -qx 'rc=0' <<<"$out"
# With no hashed source at all, first use still pins as before.
out=$(run "$TMP/c4d" "fetch_first 'https://github.example/php-src-9.9.9.tar.gz|$TMP/c4d/php-src-9.9.9.tar.gz|'")
check "a source list without any hash still pins on first use" test "$(cat "$TMP/c4d/sums/php-src-9.9.9.tar.gz" 2>/dev/null)" = "$(sha "$snap")"

# 4b. 1.22.76: the mirror's SHA256SUMS decides before first use does, and a
#     published hash that cannot be read ("?") never becomes first-use trust.
lib='libq release'; LIBQ=$(sha "$lib")
serve https://libq.example/libq-1.tar.gz "$lib"
serve https://mirror/php/SHA256SUMS "$LIBQ  libq-1.tar.gz"
out=$(run "$TMP/c4e" "fetch_first 'https://libq.example/libq-1.tar.gz|$TMP/c4e/libq-1.tar.gz|'")
check "no published hash: a file matching the mirror's record is accepted" grep -qx 'rc=0' <<<"$out"
check "...and the check is reported" grep -q 'libq-1.tar.gz: checked against the hash the project.s mirror recorded' <<<"$out"
check "...without a first-use message" bash -c '[[ $1 != *"pinned on first use"* ]]' _ "$out"
serve https://libq.example/libq-1.tar.gz "$evil"
out=$(run "$TMP/c4f" "fetch_first 'https://libq.example/libq-1.tar.gz|$TMP/c4f/libq-1.tar.gz|'")
check "no published hash: a file that differs from the mirror's record is refused (exit 65)" grep -qx 'rc=65' <<<"$out"
check "...and is not pinned" test ! -e "$TMP/c4f/sums/libq-1.tar.gz"
serve https://mirror/php/libq-1.tar.gz "$lib"
out=$(run "$TMP/c4g" "fetch_first 'https://libq.example/libq-1.tar.gz|$TMP/c4g/libq-1.tar.gz|'")
check "...unless the mirror's own copy matches: that one is used" test "$(cat "$TMP/c4g/libq-1.tar.gz" 2>/dev/null)" = "$lib"
serve https://libq.example/libq-1.tar.gz "$lib"
out=$(run "$TMP/c4h" "fetch_first 'https://libq.example/libq-1.tar.gz|$TMP/c4h/libq-1.tar.gz|?'")
check "an unreadable published hash: the mirror's record stands in" grep -qx 'rc=0' <<<"$out"
rm -f "$TMP/www/https___mirror_php_SHA256SUMS" "$TMP/www/https___mirror_php_libq-1.tar.gz"
out=$(run "$TMP/c4i" "fetch_first 'https://libq.example/libq-1.tar.gz|$TMP/c4i/libq-1.tar.gz|?' 'https://github.example/php-src-9.9.9.tar.gz|$TMP/c4i/php-src-9.9.9.tar.gz|'")
check "an unreadable published hash and no mirror record: refused, not trusted on first use" \
  bash -c '[[ $1 == *rc=1* && ! -e $2/sums/libq-1.tar.gz && ! -e $2/libq-1.tar.gz && ! -e $2/php-src-9.9.9.tar.gz ]]' _ "$out" "$TMP/c4i"
mkdir -p "$TMP/c4j/sums"; printf '%s' "$LIBQ" > "$TMP/c4j/sums/libq-1.tar.gz"
out=$(run "$TMP/c4j" "fetch_first 'https://libq.example/libq-1.tar.gz|$TMP/c4j/libq-1.tar.gz|?'")
check "an unreadable published hash: this host's earlier pin still counts" grep -qx 'rc=0' <<<"$out"
# gh_digest tells "none published" from "cannot know".
ghd() { # HTTP-code body-file|fail
  run "$TMP/ghd" "curl() { [[ $1 == fail ]] && return 28; printf '%s\n%s' '$2' '$1'; }; printf '[%s]' \"\$(gh_digest o/r v1 a.tgz)\"" | sed -n 1p
}
check "gh_digest: the asset's digest" test "$(ghd 200 "{\"assets\":[{\"name\":\"a.tgz\",\"digest\":\"sha256:$GOOD\"}]}")" = "[$GOOD]"
check "gh_digest: an asset without a digest, or no such release: empty" \
  test "$(ghd 200 '{"assets":[{"name":"a.tgz","digest":null}]}')$(ghd 404 '{}')" = "[][]"
check "gh_digest: rate limit, server error or no answer: unknown" \
  test "$(ghd 403 '{}')$(ghd 429 '{}')$(ghd 502 'x')$(ghd fail '')" = "[?][?][?][?]"
# The pinned phpredis pre-release carries its own hash.
serve https://pecl.php.net/get/redis-6.4.0RC1.tgz "$evil"
mkdir -p "$TMP/c4k/src"
out=$(CONF=$ROOT/php-build.conf run "$TMP/c4k" "fetch_component redis 6.4.0RC1")
check "phpredis: the pre-release php-build.conf pins is checked against its hash there" \
  bash -c '[[ $1 == *rc=65* && ! -e $2/sums/redis-6.4.0RC1.tgz ]]' _ "$out" "$TMP/c4k"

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

# 1.22.53: the source cache keeps only what a build record names; LLVM
# majors no record names go (finding 8).
P=$TMP/prune; mkdir -p "$P/root/8.5" "$P/root/8.4/staging" "$P/cache/src" "$P/cache/sums"
printf 'php=8.5.1\nllvm=21\ncurl=8.17.0\nngx-brotli=a71f931\nlog=/var/log/x\n' > "$P/root/8.5/build.info"
printf 'php=8.4.16\nllvm=21\n' > "$P/root/8.4/staging/build.info"
for f in php-8.5.1.tar.xz php-src-php-8.5.1.tar.gz php-8.5.0.tar.xz php-8.4.16.tar.xz curl-8.17.0.tar.xz curl-8.16.0.tar.xz ngx_brotli-a71f931.tar.gz LLVM-20.1.8-Linux-X64.tar.xz; do
  : > "$P/cache/src/$f"; : > "$P/cache/sums/$f"
done
run "$P/cache" "src_cache_prune '$P/root'" > "$P/out"
left=$(cd "$P/cache/src" && ls | sort | tr '\n' ' ')
check "prune: recorded archives stay (active and staged, every spelling)" \
  test "$left" = "curl-8.17.0.tar.xz ngx_brotli-a71f931.tar.gz php-8.4.16.tar.xz php-8.5.1.tar.xz php-src-php-8.5.1.tar.gz "
check "prune: the sums record of a removed archive goes with it" test ! -e "$P/cache/sums/php-8.5.0.tar.xz"
check "prune: the sums record of a kept archive stays" test -e "$P/cache/sums/php-8.5.1.tar.xz"
check "prune: the removal is reported" grep -q 'removed 3 archive' "$P/out"
# 1.22.57: ICU (both spellings) and SQLite (number form) archives stay.
mkdir -p "$P/r2/8.5" "$P/c3/src" "$P/c3/sums"
printf 'php=8.5.1\nicu=76.1\nsqlite=3.47.2\n' > "$P/r2/8.5/build.info"
printf 'php=8.4.16\nicu=78.1\nsqlite=3.50.10\n' > "$P/r2/8.5/build.info.prev"
for f in icu4c-76_1-src.tgz icu4c-78.1-sources.tgz icu4c-75_1-src.tgz sqlite-autoconf-3470200.tar.gz \
         sqlite-autoconf-3501000.tar.gz sqlite-autoconf-3460100.tar.gz; do
  : > "$P/c3/src/$f"; : > "$P/c3/sums/$f"
done
run "$P/c3" "src_cache_prune '$P/r2'" >/dev/null
left=$(cd "$P/c3/src" && ls | sort | tr '\n' ' ')
check "prune: recorded ICU (76_1-src, 78.1-sources) and SQLite (number form) archives stay; unrecorded ones go" \
  test "$left" = "icu4c-76_1-src.tgz icu4c-78.1-sources.tgz sqlite-autoconf-3470200.tar.gz sqlite-autoconf-3501000.tar.gz "
check "prune: build-arm never prunes the shared cache" \
  bash -c 'sed -n "/^cmd_build_arm()/,/^}/p" "$1" | grep -q "SETUP_BUILD_PRUNE=0 bash \"\$SELF\" build"' _ "$ROOT/tools/nginx-build.sh"
# 1.22.60: bolt=1, recipe=9, series=8.1, persists=1 are no versions.
mkdir -p "$P/r4/build" "$P/r4/8.1" "$P/r4/vk" "$P/c4/src" "$P/c4/sums"
printf 'recipe=9\nnginx=1.29.4\nllvm=21\naws-lc=1.61.0\nbrotli=1.2.0\nngx-brotli=a71f931\ntls_opts=%s\ncpu=abc1234\nbolt=1\n' \
  "$(sha 'aws-lc')" > "$P/r4/build/build.info"
printf 'recipe=9\nversion=8.1.33\nseries=8.1\nphp=8.1.33\nbolt=1\npgo=0\n' > "$P/r4/8.1/build.info"
printf 'recipe=3\nvalkey=8.1.4\nsrc=valkey-8.1.4.tar.gz\npersists=1\nseries=8.1\nbolt=1\n' > "$P/r4/vk/build.info"
for f in nginx-1.29.4.tar.gz nginx-1.29.4.tar.gz.asc nginx-1.29.3.tar.gz nginx-1.29.3.tar.gz.asc aws-lc-1.61.0.tar.gz \
         aws-lc-1.60.0.tar.gz brotli-1.2.0.tar.gz brotli-1.1.0.tar.gz ngx_brotli-a71f931.tar.gz LLVM-21.1.8-Linux-X64.tar.xz \
         php-8.1.33.tar.xz php-8.1.30.tar.xz valkey-8.1.4.tar.gz valkey-8.1.2.tar.gz pcre2-9.1.tar.gz; do
  : > "$P/c4/src/$f"; : > "$P/c4/sums/$f"
done
run "$P/c4" "src_cache_prune '$P/r4'" > "$P/out4"
left=$(cd "$P/c4/src" && ls | LC_ALL=C sort | tr '\n' ' ')
check "prune: bolt=1, recipe=9, series=8.1 and persists=1 keep nothing; superseded nginx, AWS-LC, Brotli, PHP and Valkey archives go" \
  test "$left" = "LLVM-21.1.8-Linux-X64.tar.xz aws-lc-1.61.0.tar.gz brotli-1.2.0.tar.gz nginx-1.29.4.tar.gz nginx-1.29.4.tar.gz.asc ngx_brotli-a71f931.tar.gz php-8.1.33.tar.xz valkey-8.1.4.tar.gz "
check "prune: ... and their sums records with them" test ! -e "$P/c4/sums/nginx-1.29.3.tar.gz"
vv() { run "$TMP/vv" "src_cache_version_value '$1' '$2' && echo y || echo n" | sed -n 1p; }
check "prune values: versions, a commit, an archive name and an LLVM major count" \
  test "$(vv nginx 1.29.4)$(vv ngx-brotli a71f931)$(vv src valkey-8.1.4.tar.gz)$(vv llvm 21)$(vv aws-lc v1.61.0)" = yyyyy
check "prune values: bolt, recipe, series, pgo, a bare number and a path do not" \
  test "$(vv bolt 1)$(vv recipe 9)$(vv series 8.1)$(vv pgo 0)$(vv redis 6)$(vv log /var/log/x)" = nnnnnn

mkdir -p "$P/empty" "$P/c2/src"; : > "$P/c2/src/php-8.5.0.tar.xz"
run "$P/c2" "src_cache_prune '$P/empty'" >/dev/null
check "prune: no record -> nothing removed" test -e "$P/c2/src/php-8.5.0.tar.xz"
# LLVM: only majors no record names; a record without llvm= keeps all.
mkdir -p "$P/n/build" "$P/v" "$P/opt/20" "$P/opt/21"
printf 'nginx=1.29.4\nllvm=21\n' > "$P/n/build/build.info"
printf 'valkey=9.0.1\nllvm=21\n' > "$P/v/build.info"
llvm_run() { SRC_CACHE=$P/cache NGINX_BUILD_ROOT=$P/n PHP_BUILD_ROOT=$P/root VALKEY_BUILD_ROOT=$P/v SETUP_BUILD_LLVM_OPT=$P/opt LOG_TAG=t \
  bash -c '. "$1/tools/build-common.sh"; set +eE; trap - ERR; logger() { :; }; dpkg-query() { return 1; }; llvm_prune_unused' _ "$ROOT" 2>&1; }
llvm_run >/dev/null
check "llvm prune: an unrecorded major's GitHub toolchain goes" test ! -d "$P/opt/20"
check "llvm prune: the recorded major stays" test -d "$P/opt/21"
mkdir -p "$P/opt/19"; printf 'valkey=9.0.1\n' > "$P/v/build.info"
llvm_run >/dev/null
check "llvm prune: a record without llvm= keeps every major" test -d "$P/opt/19"
check "prune: each tool prunes after a staged build" \
  test "$(grep -l 'build_cache_prune "\$ROOT"' "$ROOT"/tools/nginx-build.sh "$ROOT"/tools/php-build.sh "$ROOT"/tools/valkey-build.sh | wc -l | tr -d ' ')" = 3

check "tar: every extraction keeps root's ownership out (--no-same-owner)" \
  test -z "$(grep -nE 'tar [^|]*-x' "$ROOT"/tools/*.sh "$ROOT"/lib/*.sh | grep -v -- '--no-same-owner' || true)"

# Apport reports of configure probes (1.22.65): removed on every build exit,
# other crash reports kept.
CD=$TMP/crash; mkdir -p "$CD"
: > "$CD/_var_cache_setup-php-build_build-8.5.AbC123_src-libsodium_conftest.0.crash"
: > "$CD/_usr_sbin_mariadbd.0.crash"
SETUP_CRASH_DIR=$CD bash -c '. "$1/tools/build-common.sh"; set +eE; trap - ERR; build_log_keep "$2/nolog" php-' _ "$ROOT" "$TMP" >/dev/null 2>&1 || true
check "build exit: a configure probe's apport report is removed" test ! -e "$CD/_var_cache_setup-php-build_build-8.5.AbC123_src-libsodium_conftest.0.crash"
check "build exit: any other crash report is kept" test -e "$CD/_usr_sbin_mariadbd.0.crash"

# php.net's CDN (1.22.84): the plain URL is answered with the release before,
# or "Unknown version", for up to 30 days; only a query of its own per request
# reaches the current JSON.  The fake answers the same way.
cdn_run() { # CODE -> output of CODE behind that cache
  PHP_BUILD_SOURCE_ONLY=1 bash -c '. "$1/tools/php-build.sh"; set +eE; trap - ERR
    logger() { :; }
    git_latest() { :; }
    http_get() {
      case $1 in
        *"?json&version=8.5&t="[0-9]*) printf "{\"version\":\"8.5.14\"}" ;;
        *"?json&version=8.5.14&t="[0-9]*) printf "{\"version\":\"8.5.14\",\"source\":[{\"filename\":\"php-8.5.14.tar.xz\",\"sha256\":\"%064d\"}]}" 7 ;;
        *"?json&t="[0-9]*) printf "{\"8\":{\"version\":\"8.6.1\"}}" ;;
        *"?json&version=8.5") printf "{\"version\":\"8.5.13\"}" ;;
        *"?json") printf "{\"8\":{\"version\":\"8.6.0\"}}" ;;
        *) printf "{\"error\":\"Unknown version\"}" ;;
      esac
    }
    fetch_first() { printf "%s" "${1##*|}"; }
    BUILD_OFFLINE=0 SRC_CACHE=$2
    eval "$3"' _ "$ROOT" "$TMP" "$1" 2>/dev/null
}
check "php.net cache: the newest release of a series is the current one" \
  test "$(cdn_run 'latest_of php 8.5')" = 8.5.14
check "php.net cache: the newest series is the current one" \
  test "$(cdn_run php_newest_release)" = 8.6.1
check "php.net cache: the published SHA-256 of a new release is found" \
  test "$(cdn_run 'fetch_component php 8.5.14')" = "$(printf '%064d' 7)"
check "php.net cache: no tool asks for the release JSON past php_release_json" \
  test "$(cat "$ROOT"/tools/*.sh "$ROOT"/lib/*.sh "$ROOT"/setup.sh | grep -c 'php\.net/releases/?json')" = 1

# Saved lookups (1.22.85): a setup.sh run never uses one saved before it
# started, and looks each version up only once.
since_run() { # AGE-OF-SAVED-ANSWER SINCE-AGE(seconds ago, "" = unset) TOOL-CODE
  local c=$TMP/since now since=""
  rm -rf "$c"; mkdir -p "$c/resolve"; now=$(date +%s)
  printf 8.5.13 > "$c/resolve/php-8.5"; printf 6.0.1 > "$c/resolve/centrifugo"
  touch -d "@$((now - $1))" "$c/resolve/php-8.5" "$c/resolve/centrifugo"
  [[ -z $2 ]] || since=$((now - $2))
  SETUP_BUILD_RESOLVE_SINCE=$since bash -c '. "$1/tools/build-common.sh"; set +eE; trap - ERR
    logger() { :; }; conf_get() { echo latest; }; SRC_CACHE=$2
    latest_of() { echo x >> "$SRC_CACHE/asked"; echo 8.5.14; }
    eval "$3"' _ "$ROOT" "$c" "$3" 2>/dev/null
}
check "saved lookup: one from before the run is looked up again" \
  test "$(since_run 600 300 'resolve php 8.5')" = 8.5.14
check "saved lookup: one made during the run is kept" \
  test "$(since_run 100 300 'resolve php 8.5')" = 8.5.13
check "saved lookup: a run asks upstream once per version" \
  test "$(since_run 600 300 'resolve php 8.5 >/dev/null; resolve php 8.5 >/dev/null; grep -c x "$SRC_CACHE/asked"')" = 1
check "saved lookup: a tool run by hand keeps its hour" \
  test "$(since_run 600 "" 'resolve php 8.5')" = 8.5.13
check "saved lookup: an hour is the limit inside a long run too" \
  test "$(since_run 3700 7200 'resolve php 8.5')" = 8.5.14
check "saved lookup: setup.sh sets the start of its run, whatever the shell exports" \
  test "$(SETUP_BUILD_RESOLVE_SINCE=1 SETUP_TEST_SOURCE_ONLY=1 bash -c '. "$1/setup.sh" >/dev/null 2>&1; (( $(env | sed -n "s/^SETUP_BUILD_RESOLVE_SINCE=//p") > 1700000000 )) && echo ok' _ "$ROOT")" = ok
check "saved lookup: every tool goes through resolve_cache_fresh" \
  test -z "$(grep -n '< RESOLVE_TTL' "$ROOT"/tools/*.sh | grep -v 'm >= RESOLVE_SINCE' || true)"

# Waiting time of a fresh release (1.22.93): mimalloc, redis and igbinary are
# taken from GitHub's tag feed once RELEASE_WAIT_DAYS old.
atom_entry() { # tag days-old
  printf '  <entry>\n    <id>tag:github.com,2008:Repository/1/%s</id>\n    <updated>%s</updated>\n    <title>Release %s</title>\n  </entry>\n' \
    "$1" "$(date -u -d "@$(( $(date +%s) - $2 * 86400 ))" +%Y-%m-%dT%H:%M:%SZ)" "$1"
}
wait_run() { # CONF-LINE FEED(0|1) LAST-KNOWN TOOL-CODE [php-build]
  local tool=build-common
  [[ -z ${5:-} ]] || tool=php-build
  { printf '<feed>\n  <id>tag:github.com,2008:https://github.com/x/releases</id>\n  <updated>2020-01-01T00:00:00Z</updated>\n'
    atom_entry v3.7.3 4; atom_entry v2.5.6 4; atom_entry v3.7.2 26; atom_entry v2.5.5 26; atom_entry v3.7.1 33; printf '</feed>\n'
  } > "$TMP/mimalloc.atom"
  { printf '<feed>\n'; atom_entry 6.4.0 4; atom_entry 6.4.0RC3 20; atom_entry 6.3.0 400; printf '</feed>\n'; } > "$TMP/phpredis.atom"
  printf '%s\nREDIS_PHP86_VERSION=6.4.0RC1\n' "$1" > "$TMP/wait.conf"
  PHP_BUILD_SOURCE_ONLY=1 bash -c '. "$1/tools/$6.sh"; set +eE; trap - ERR
    CONF=$2/wait.conf t_known=$4 t_feed=$3
    logger() { :; }
    http_get() {
      case $1 in
        *microsoft/mimalloc/tags.atom) [[ $t_feed == 1 ]] && cat "$TMPD/mimalloc.atom" ;;
        *phpredis/phpredis/tags.atom)  [[ $t_feed == 1 ]] && cat "$TMPD/phpredis.atom" ;;
        *rest/r/redis/allreleases.xml) printf "<r><v>6.4.0</v><s>stable</s></r><r><v>6.3.0</v><s>stable</s></r>" ;;
        *) return 1 ;;
      esac
    }
    git_latest() { case $1 in microsoft/mimalloc) echo 3.7.3 ;; openssl/openssl) echo 4.1.1 ;; esac; }
    last_known() { printf "%s" "$t_known"; }
    eval "$5"' _ "$ROOT" "$TMP" "$2" "$3" "$4" "$tool" 2>/dev/null
}
export TMPD=$TMP
check "waiting time: a 4-day-old mimalloc is not taken, the newest settled one is" \
  test "$(wait_run '' 1 '' 'latest_of mimalloc')" = 3.7.2
check "waiting time: phpredis too, and never a release candidate" \
  test "$(wait_run '' 1 '' 'latest_of redis 8.5')" = 6.3.0
check "waiting time: RELEASE_WAIT_DAYS=3 takes the 4-day-old one" \
  test "$(wait_run 'RELEASE_WAIT_DAYS=3' 1 '' 'latest_of mimalloc')" = 3.7.3
check "waiting time: RELEASE_WAIT_DAYS=0 (with a comment) turns it off" \
  test "$(wait_run 'RELEASE_WAIT_DAYS=0  # at once' 1 '' 'latest_of mimalloc')" = 3.7.3
check "waiting time: an invalid value means the default" \
  test "$(wait_run 'RELEASE_WAIT_DAYS=soon' 1 '' 'latest_of mimalloc')" = 3.7.2
check "waiting time: 08 is eight days, not an octal error" \
  test "$(wait_run 'RELEASE_WAIT_DAYS=08' 1 '' 'latest_of mimalloc')" = 3.7.2
check "waiting time: without the feed the built version stands" \
  test "$(wait_run '' 0 3.7.1 'latest_of mimalloc')" = 3.7.1
check "waiting time: nothing old enough: the built version stands" \
  test "$(wait_run 'RELEASE_WAIT_DAYS=900' 1 3.7.1 'latest_of mimalloc')" = 3.7.1
check "waiting time: without the feed and without a build the newest is taken" \
  test "$(wait_run '' 0 '' 'latest_of mimalloc')" = 3.7.3
check "waiting time: OpenSSL never waits" \
  test "$(wait_run '' 1 '' 'latest_of openssl')" = 4.1.1
check "waiting time: php-build on 8.5 waits for phpredis" \
  test "$(wait_run '' 1 '' 'latest_of redis 8.5' php)" = 6.3.0
check "waiting time: php-build on 8.6 does not (6.3.0 does not compile there)" \
  test "$(wait_run '' 1 6.4.0 'latest_of redis 8.6' php)" = 6.4.0
check "waiting time: the shipped php-build.conf sets 14 days" \
  grep -qx 'RELEASE_WAIT_DAYS=14' "$ROOT/php-build.conf"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
