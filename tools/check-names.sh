#!/usr/bin/env bash
# Fail when a tracked file (or a commit message) contains a forbidden name:
# real hostnames, domains, site brands, database names.  The names themselves
# are never committed: they come from an untracked file or a CI secret, and a
# hit prints file:line and a hash prefix of the name, never the name.
#
# Usage: tools/check-names.sh [-m COMMIT_MSG_FILE] [REPO_DIR]
#        tools/check-names.sh --self-test
# Denylist, one name per line, "#" comments, matched case-insensitively as
# a fixed string:
#   NAMES_DENYLIST=FILE        e.g. ~/.config/uss/names.txt (outside the repo)
#   NAMES_DENYLIST_TEXT=TEXT   the same lines in a variable (CI secret)
# With neither set the check is skipped (status 0).
set -u
HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

# Short tag for a name: the first 10 hex digits of its lower-case SHA-256.
name_tag() {
  local n
  n=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
  if command -v sha256sum >/dev/null 2>&1; then
    printf '%s' "$n" | sha256sum | cut -c1-10
  else
    printf '%s' "$n" | shasum -a 256 | cut -c1-10
  fi
}
# The denylist lines on stdout, comments and blanks dropped, trimmed.
load_names() {
  [[ -z ${NAMES_DENYLIST:-} || -r ${NAMES_DENYLIST:-} ]] || return 2
  {
    [[ -z ${NAMES_DENYLIST:-} ]] || cat -- "$NAMES_DENYLIST"
    printf '%s\n' "${NAMES_DENYLIST_TEXT:-}"
  } | sed -e 's/#.*//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e '/^$/d' | sort -u
}
# Each hit of each name in $NAMES within the files listed (NUL-separated) in
# file $2, as "$1FILE:LINE name#TAG".
scan() {
  local label=$1 list=$2 name tag hit
  while IFS= read -r name; do
    tag=$(name_tag "$name")
    while IFS= read -r hit; do
      if [[ -n $hit ]]; then printf '%s%s name#%s\n' "$label" "$hit" "$tag"; fi
    done < <(xargs -0 grep -HIinF -e "$name" -- < "$list" 2>/dev/null | cut -d: -f1,2)
  done <<< "$NAMES"
}
# Each name in a tracked path (the list in $1), as "tracked path #N name#TAG":
# a file named after a real host leaks it as surely as its contents.
scan_paths() {
  local name tag n
  while IFS= read -r name; do
    tag=$(name_tag "$name")
    while IFS= read -r n; do
      if [[ -n $n ]]; then printf 'tracked path #%s name#%s\n' "$n" "$tag"; fi
    done < <(tr '\0' '\n' < "$1" | grep -inF -e "$name" | cut -d: -f1)
  done <<< "$NAMES"
}

self_test() {
  local dir out fail=0
  dir=$(mktemp -d)
  # Fixture names are made up at run time; neither is real.
  NAMES=$(printf '%s\n' "site-$((6 * 7))-alpha" "Brand$((9 * 9))Forum")
  printf 'clean line\nhost site-a.example\n' > "$dir/clean.txt"
  printf 'one\nproxy for SITE-42-ALPHA here\n' > "$dir/hit.txt"
  printf 'msg: tuned brand81forum\n' > "$dir/msg.txt"
  printf '%s\0' "$dir/clean.txt" > "$dir/l1"
  printf '%s\0' "$dir/hit.txt" > "$dir/l2"
  printf '%s\0' "$dir/msg.txt" > "$dir/l3"
  out=$(scan "" "$dir/l1")
  [[ -z $out ]] || { echo "self-test FAIL: clean.txt flagged"; fail=1; }
  out=$(scan "" "$dir/l2")
  [[ ${out#"$dir/hit.txt:2 name#"} =~ ^[0-9a-f]{10}$ ]] || { echo "self-test FAIL: hit.txt: got '$out'"; fail=1; }
  out=$(scan "commit message " "$dir/l3")
  [[ ${out#"commit message $dir/msg.txt:1 name#"} =~ ^[0-9a-f]{10}$ ]] || { echo "self-test FAIL: message: got '$out'"; fail=1; }
  printf 'docs/a.md\0tests/site-42-alpha.conf\0' > "$dir/l4"
  out=$(scan_paths "$dir/l4")
  [[ ${out#"tracked path #2 name#"} =~ ^[0-9a-f]{10}$ ]] || { echo "self-test FAIL: path: got '$out'"; fail=1; }
  rm -rf "$dir"
  (( fail == 0 )) || return 1
  echo "name check self-test: ok"
}

if [[ ${1:-} == --self-test ]]; then
  self_test
  exit
fi
MSG=
if [[ ${1:-} == -m ]]; then
  MSG=${2:?-m needs a file}
  shift 2
fi
ROOT=${1:-$(cd -- "$HERE/.." && pwd)}
NAMES=$(load_names) || { echo "denylist not readable: ${NAMES_DENYLIST:-}" >&2; exit 2; }
if [[ -z $NAMES ]]; then
  echo "name check: skipped (no NAMES_DENYLIST file or NAMES_DENYLIST_TEXT)"
  exit 0
fi
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
if [[ -n $MSG ]]; then
  [[ -r $MSG ]] || { echo "commit message file not readable: $MSG" >&2; exit 2; }
  printf '%s\0' "$(cd -- "$(dirname -- "$MSG")" && pwd)/${MSG##*/}" > "$WORK/msg"
fi
# Resolved before the cd: a relative NAMES_DENYLIST names a file under the
# caller's directory, not under REPO_DIR.
dl=
if [[ -n ${NAMES_DENYLIST:-} ]]; then
  dl=$(cd -- "$(dirname -- "$NAMES_DENYLIST")" && pwd -P)/${NAMES_DENYLIST##*/}
fi
cd "$ROOT" || exit 2
git ls-files -z -- . > "$WORK/files" || { echo "git ls-files failed in $ROOT" >&2; exit 2; }
[[ -s $WORK/files ]] || { echo "no tracked files in $ROOT" >&2; exit 2; }
# A denylist inside the tree would commit the names it protects.
top=$(git rev-parse --show-toplevel 2>/dev/null) && top=$(cd -- "$top" && pwd -P)
if [[ -n $dl && -n $top && $dl == "$top"/* ]] \
   && git -C "$top" ls-files --error-unmatch -- "${dl#"$top"/}" >/dev/null 2>&1; then
  echo "the denylist is a tracked file: move it out of the repository" >&2
  exit 2
fi
{
  scan "" "$WORK/files"
  scan_paths "$WORK/files"
  [[ ! -s $WORK/msg ]] || scan "commit message " "$WORK/msg"
} | sort -u > "$WORK/hits"
if [[ -s $WORK/hits ]]; then
  sed 's/^/forbidden name at /' "$WORK/hits"
  echo "Replace each with a neutral label (site-a.example, xf.test.local, 'a large XenForo host')." >&2
  exit 1
fi
echo "name check: clean ($(printf '%s\n' "$NAMES" | wc -l | tr -d ' ') names)"
