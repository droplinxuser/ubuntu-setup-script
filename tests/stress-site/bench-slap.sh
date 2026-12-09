#!/usr/bin/env bash
# MariaDB IO bench of the audit cycles (1.22.58): mariadb-slap on a scratch
# schema, the four loads of RESULTS.md (write, update, mixed, primary-key
# reads), 64 clients, 1M queries each.  Lower seconds is better.
#
# Usage (root, on the bench host): bench-slap.sh OUT_TSV [ROUNDS] [LABEL]
#   Appends "label round load seconds" rows to OUT_TSV and prints the
#   per-load median of this call.  The schema slapbench is dropped before
#   and after each load; no application database is touched.
# Environment: SLAP_CONC (64), SLAP_QUERIES (1000000), SLAP_LOADS
#   ("write update mixed key").
set -Eeuo pipefail
OUT=${1:?usage: bench-slap.sh OUT_TSV [ROUNDS] [LABEL]}
ROUNDS=${2:-3}
LABEL=${3:-run}
CONC=${SLAP_CONC:-64}
QUERIES=${SLAP_QUERIES:-1000000}
read -r -a LOADS <<<"${SLAP_LOADS:-write update mixed key}"
command -v mariadb-slap >/dev/null || { echo "mariadb-slap is not installed" >&2; exit 1; }

drop() { mariadb -e 'DROP DATABASE IF EXISTS slapbench' >/dev/null 2>&1 || true; }
trap drop EXIT

for (( r = 1; r <= ROUNDS; r++ )); do
  for load in "${LOADS[@]}"; do
    drop
    out=$(mariadb-slap --concurrency="$CONC" --number-of-queries="$QUERIES" \
      --auto-generate-sql --auto-generate-sql-load-type="$load" \
      --auto-generate-sql-add-autoincrement --auto-generate-sql-execute-number=0 \
      --create-schema=slapbench --engine=InnoDB --iterations=1 2>&1) \
      || { echo "mariadb-slap failed ($load):" >&2; printf '%s\n' "$out" >&2; exit 1; }
    secs=$(awk '/Average number of seconds to run all queries/ { print $(NF-1) }' <<<"$out")
    [[ $secs =~ ^[0-9.]+$ ]] || { echo "no timing in mariadb-slap output ($load)" >&2; exit 1; }
    printf '%s\t%s\t%s\t%s\n' "$LABEL" "$r" "$load" "$secs" | tee -a "$OUT"
  done
done
drop

echo "median of ${ROUNDS} (${LABEL}, seconds):"
for load in "${LOADS[@]}"; do
  awk -F'\t' -v l="$LABEL" -v k="$load" '$1 == l && $3 == k { print $4 }' "$OUT" | sort -n \
    | awk -v k="$load" '{ v[NR] = $1 } END { if (NR) printf "  %-7s %s [%s-%s]\n", k, v[int((NR + 1) / 2)], v[1], v[NR] }'
done
