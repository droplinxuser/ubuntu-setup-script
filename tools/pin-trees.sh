#!/usr/bin/env bash
# Pin the nginx tree and the MariaDB backup utility for a release (1.22.70).
#
# setup.sh downloads both from GitHub and runs code from them as root
# (scripts/cloudflare.sh daily, mysqlbkup.sh nightly).  It now accepts only
# the commit named in setup.sh, and only when its unpacked files hash to the
# recorded SHA-256 (lib/util.sh tree_content_sha256: every regular file,
# sorted by path, one "sha256  ./path" line each, hashed again).
#
# Run from the ubuntu-setup-script checkout after the other two repositories
# are committed and pushed:
#   bash tools/pin-trees.sh [NGINX_REPO_DIR] [MYSQLBACKUP_REPO_DIR]
# (defaults: ../server-configs-nginx and ../mysqlbackup).  It reads each
# repository's HEAD, refuses a commit its origin does not have, hashes the
# tree as GitHub's archive serves it (`git archive`, so export-ignore paths
# are left out as there) and rewrites the four pin lines of setup.sh.
# CHECK=1 only compares and exits 1 when setup.sh is out of date.
set -Eeuo pipefail
export LC_ALL=C
HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
NGX=${1:-$HERE/../server-configs-nginx}
MBK=${2:-$HERE/../mysqlbackup}
SETUP=$HERE/setup.sh

if command -v sha256sum >/dev/null 2>&1; then SHA=(sha256sum); else SHA=(shasum -a 256); fi

# The same lines as lib/util.sh tree_content_sha256.
tree_hash() { # dir
  ( cd -- "$1" && find . -type f -print0 | sort -z | xargs -0 "${SHA[@]}" ) \
    | "${SHA[@]}" | awk '{print $1}'
}

pin_of() { # repo-dir -> "sha hash"
  local dir=$1 sha t h
  sha=$(git -C "$dir" rev-parse HEAD)
  git -C "$dir" fetch -q origin 2>/dev/null || true
  if ! git -C "$dir" branch -r --contains "$sha" 2>/dev/null | grep -q 'origin/'; then
    echo "pin-trees: $dir HEAD $sha is not on its origin yet; push it first" >&2
    return 1
  fi
  t=$(mktemp -d)
  # shellcheck disable=SC2064 # the path is fixed now; pin_of runs in a subshell
  trap "rm -rf '$t'" EXIT
  git -C "$dir" archive "$sha" | tar --no-same-owner -xf - -C "$t"
  # Assigned first (1.22.106): as an argument of printf a failed hash went
  # unnoticed and the sum of a part of the tree was pinned.
  h=$(tree_hash "$t")
  printf '%s %s\n' "$sha" "$h"
}

read -r ngx_sha ngx_hash < <(pin_of "$NGX")
read -r mbk_sha mbk_hash < <(pin_of "$MBK")
[[ $ngx_sha =~ ^[0-9a-f]{40}$ && $ngx_hash =~ ^[0-9a-f]{64}$ && $mbk_sha =~ ^[0-9a-f]{40}$ && $mbk_hash =~ ^[0-9a-f]{64}$ ]] \
  || { echo "pin-trees: could not read both pins" >&2; exit 1; }

cur=$(grep -E '^readonly (CONFIG_REPO_PIN|CONFIG_TREE_SHA256|MYSQLBACKUP_REPO_PIN|MYSQLBACKUP_TREE_SHA256)=' "$SETUP")
want=$(printf 'readonly CONFIG_REPO_PIN="%s"\nreadonly CONFIG_TREE_SHA256="%s"\nreadonly MYSQLBACKUP_REPO_PIN="%s"\nreadonly MYSQLBACKUP_TREE_SHA256="%s"\n' \
  "$ngx_sha" "$ngx_hash" "$mbk_sha" "$mbk_hash")
if [[ ${CHECK:-0} == 1 ]]; then
  [[ $(sort <<<"$cur") == $(sort <<<"$want") ]] && { echo "pin-trees: setup.sh pins are current"; exit 0; }
  echo "pin-trees: setup.sh pins differ from the repositories' HEADs:"; diff <(sort <<<"$cur") <(sort <<<"$want") || true
  exit 1
fi
perl -pi -e '
  s/^readonly CONFIG_REPO_PIN=.*/readonly CONFIG_REPO_PIN="'"$ngx_sha"'"/;
  s/^readonly CONFIG_TREE_SHA256=.*/readonly CONFIG_TREE_SHA256="'"$ngx_hash"'"/;
  s/^readonly MYSQLBACKUP_REPO_PIN=.*/readonly MYSQLBACKUP_REPO_PIN="'"$mbk_sha"'"/;
  s/^readonly MYSQLBACKUP_TREE_SHA256=.*/readonly MYSQLBACKUP_TREE_SHA256="'"$mbk_hash"'"/;
' "$SETUP"
printf 'server-configs-nginx %s (tree %s)\nmysqlbackup          %s (tree %s)\n' "${ngx_sha:0:12}" "${ngx_hash:0:12}" "${mbk_sha:0:12}" "${mbk_hash:0:12}"
