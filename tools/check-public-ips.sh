#!/usr/bin/env bash
# Fail when a tracked file contains a public IPv4 address that is not on the
# allow-list.  Real server addresses must never be committed: documentation,
# tests and examples use RFC 5737 (192.0.2.0/24, 198.51.100.0/24,
# 203.0.113.0/24), private ranges, or example.com / .example / .test names.
#
# Usage: tools/check-public-ips.sh [REPO_DIR]
#        tools/check-public-ips.sh --self-test
# Allow-list: tools/public-ip-allowlist.txt (one address or prefix per line,
# a prefix ends with "."; "#" comments).  Only published third-party
# addresses belong there (Cloudflare ranges, public DNS resolvers, version
# strings that look like addresses).
set -u
HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ALLOW="$HERE/public-ip-allowlist.txt"
allowed() {
  local ip=$1 a
  while IFS= read -r a; do
    a=${a%%#*}; a=${a//[[:space:]]/}
    [[ -n $a ]] || continue
    if [[ $a == *. ]]; then [[ $ip == "$a"* ]] && return 0
    else [[ $ip == "$a" ]] && return 0; fi
  done < "$ALLOW"
  return 1
}
reserved() {
  local IFS=. a b
  read -r a b _ _ <<<"$1"
  (( a == 0 || a == 10 || a == 127 || a >= 224 )) && return 0
  (( a == 100 && b >= 64 && b <= 127 )) && return 0
  (( a == 169 && b == 254 )) && return 0
  (( a == 172 && b >= 16 && b <= 31 )) && return 0
  (( a == 192 && b == 168 )) && return 0
  [[ $1 == 192.0.2.* || $1 == 198.51.100.* || $1 == 203.0.113.* ]] && return 0
  (( a == 198 && (b == 18 || b == 19) )) && return 0
  return 1
}
# FILE:ADDRESS for each dotted quad in the NUL-separated file names on stdin.
# Each match is a whole run of digits and dots, so the separator after an
# address is never consumed: up to 1.22.59 the pattern ate it, and the second
# address of "a.b.c.d,e.f.g.h" or "a.b.c.d e.f.g.h" was never checked.  A run
# that is not exactly four octets (a version string such as 1.2.3.4.5) is
# not an address; dots before or after the run (end of a sentence) are dropped.
scan() {
  xargs -0 grep -HIoE '[0-9.]*([0-9]{1,3}\.){3}[0-9]{1,3}[0-9.]*' 2>/dev/null \
    | sed -E 's/:\.+([0-9.]*)$/:\1/; s/\.+$//' | grep -E ':([0-9]{1,3}\.){3}[0-9]{1,3}$' | sort -u
}
# Print each public, non-allow-listed address; status 1 when there is one.
report() {
  local line file ip bad=0
  while IFS= read -r line; do
    file=${line%:*} ip=${line##*:}
    [[ -n $ip ]] || continue
    reserved "$ip" && continue
    allowed "$ip" && continue
    printf 'public IPv4 %s in %s\n' "$ip" "$file"
    bad=1
  done
  return "$bad"
}

# Fixtures are written at run time: the public addresses are computed, so no
# real-looking address is committed.  Documentation addresses next to each
# other must pass; a public one after a comma, slash or space must fail.
self_test() {
  local dir fail=0 p1 p2 out
  dir=$(mktemp -d)
  p1="$((90 + 1)).$((200 - 2)).$((7 * 7)).$((3 + 4))"
  p2="$((40 + 5)).$((60 + 7)).$((8 * 8)).$((10 + 1))"
  printf 'bind=127.0.0.1,203.0.113.9\nnet 192.0.2.0/198.51.100.7\nx 10.0.0.1 203.0.113.10.\nver 1.2.3.4.5.6\n' > "$dir/clean.txt"
  printf 'bind=127.0.0.1,%s\n' "$p1" > "$dir/comma.txt"
  printf 'allow 203.0.113.0/%s\n' "$p2" > "$dir/slash.txt"
  printf 'x 1.1.1.1 %s\n' "$p1" > "$dir/space.txt"
  printf '%s.\n' "$p2" > "$dir/dot.txt"
  # A leading dot (host.ADDR) in a file whose name has a colon.
  printf "host.%s\n" "$p1" > "$dir/co:lon.txt"
  for f in clean comma slash space dot co:lon; do
    out=$(printf '%s\0' "$dir/$f.txt" | scan | report)
    if [[ $f == clean ]]; then
      [[ -z $out ]] || { echo "self-test FAIL: $f.txt flagged: $out"; fail=1; }
    else
      [[ -n $out ]] || { echo "self-test FAIL: $f.txt passed"; fail=1; }
    fi
  done
  rm -rf "$dir"
  (( fail == 0 )) || return 1
  echo "public IPv4 check self-test: ok"
}

if [[ ${1:-} == --self-test ]]; then
  self_test
  exit
fi
ROOT=${1:-$(cd -- "$HERE/.." && pwd)}
cd "$ROOT" || exit 2
FILES=$(git ls-files -- . ":!:.tools" ":!:tools/public-ip-allowlist.txt") || { echo "git ls-files failed in $ROOT" >&2; exit 2; }
[[ -n $FILES ]] || { echo "no tracked files in $ROOT" >&2; exit 2; }
if ! printf '%s\n' "$FILES" | tr '\n' '\0' | scan | report; then
  echo "Replace real addresses with RFC 5737 documentation addresses, or add a published third-party address to tools/public-ip-allowlist.txt." >&2
  exit 1
fi
echo "public IPv4 check: clean"
