#!/usr/bin/env bash
# Interleaved A/B rounds over the XenForo tiers (1.22.41).
#
# Usage: ab-rounds.sh OUT_DIR ROUNDS ARM...
#   Each round runs every arm once, the order rotated by one per round so no
#   arm always runs first (turbo budget, warm caches).  Before an arm is
#   measured `$ARM_CMD ARM` applies it (a script or function that switches
#   binaries or configuration and returns once the site answers), and the
#   guest cache directory is emptied (the HIT tiers prime it again).
#   Raw tables: OUT_DIR/raw-<round>-<arm>.md; summary: OUT_DIR/summary.md
#   (median, min-max and the change against the first arm, per tier).
# Environment: ARM_CMD (required), TIERS_FILE (default xf-audit.tiers),
#   CONNS (100), SECS (10), CACHE_DIR (/home/nginx_cache).
# Pin the clock first: set-clock.sh 3600.
set -Eeuo pipefail
OUT=${1:?out dir}; ROUNDS=${2:?rounds}; shift 2
ARMS=("$@"); (( ${#ARMS[@]} >= 1 )) || { echo "no arms" >&2; exit 1; }
: "${ARM_CMD:?ARM_CMD must name the command that applies an arm}"
R=$(cd "$(dirname "$0")" && pwd)
export TIERS_FILE=${TIERS_FILE:-$R/xf-audit.tiers}
CONNS=${CONNS:-100}; SECS=${SECS:-10}; CACHE_DIR=${CACHE_DIR:-/home/nginx_cache}
mkdir -p "$OUT"
n=${#ARMS[@]}
for (( r = 1; r <= ROUNDS; r++ )); do
  for (( i = 0; i < n; i++ )); do
    arm=${ARMS[$(( (i + r - 1) % n ))]}
    echo "== round $r arm $arm"
    $ARM_CMD "$arm"
    [[ -d $CACHE_DIR ]] && find "$CACHE_DIR" -mindepth 1 -delete
    bash "$R/loopback-tiers.sh" "$CONNS" "$SECS" > "$OUT/raw-$r-$arm.md"
    cat "$OUT/raw-$r-$arm.md"
  done
done

# Summary: per tier and arm, the median req/s and p99 with the min-max range.
{
  printf '| Tier | %s |\n' "$(printf '%s req/s (min-max) p99 | ' "${ARMS[@]}" | sed 's/ | $//')"
  printf '|---|%s\n' "$(printf -- '---:|%.0s' "${ARMS[@]}")"
  awk -F'|' -v arms="${ARMS[*]}" '
    FNR == 1 { split(FILENAME, p, "raw-"); split(p[2], q, "-"); arm = substr(p[2], length(q[1]) + 2); sub(/\.md$/, "", arm) }
    $2 ~ /[A-Za-z]/ && $3 + 0 > 0 {
      t = $2; gsub(/^ +| +$/, "", t); k = t SUBSEP arm
      n[k]++; v[k, n[k]] = $3 + 0; l[k, n[k]] = $5; gsub(/ /, "", l[k, n[k]])
      if (!(t in seen)) { seen[t] = 1; order[++nt] = t }
    }
    function med(k,   m, i, j, a, t) { m = n[k]; for (i = 1; i <= m; i++) a[i] = v[k, i]
      for (i = 1; i <= m; i++) for (j = i + 1; j <= m; j++) if (a[j] < a[i]) { t = a[i]; a[i] = a[j]; a[j] = t }
      lo = a[1]; hi = a[m]; return (m % 2) ? a[(m + 1) / 2] : (a[m / 2] + a[m / 2 + 1]) / 2 }
    END { na = split(arms, A, " ")
      for (x = 1; x <= nt; x++) { t = order[x]; line = "| " t; base = 0
        for (y = 1; y <= na; y++) { k = t SUBSEP A[y]
          if (!n[k]) { line = line " | -"; continue }
          m = med(k); if (y == 1) base = m
          d = (y > 1 && base) ? sprintf(" (%+.1f %%)", (m - base) * 100 / base) : ""
          line = line sprintf(" | %d%s [%d-%d] %s", m, d, lo, hi, l[k, 1]) }
        print line " |" } }' "$OUT"/raw-*.md
} > "$OUT/summary.md"
cat "$OUT/summary.md"
