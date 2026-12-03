#!/usr/bin/env bash
# Incident 02: parallel posting deadlocks on house accounts (inconsistent lock order).
#   RUNS=5 incidents/02_deadlock.sh
set -euo pipefail
source "$(dirname "$0")/common.sh"
RUNS="${RUNS:-5}"
OUT="$RES_DIR/02_deadlock.txt"; : > "$OUT"
say() { echo "$@" | tee -a "$OUT"; }

SINCE=$(date -u +%Y-%m-%dT%H:%M:%S)
logs_v1=(); for i in $(seq "$RUNS"); do
  fresh_run; logs_v1+=("$(batch "02_v1_unordered_$i" --workers 4 --post-order unordered)")
done
say "== v1 unordered: deadlock reports seen by system_health since $SINCE"
qf "$ROOT/sql/diag/deadlock_graphs.sql" -v SINCE="$SINCE" | tee -a "$OUT"
verify | tee -a "$OUT"

SINCE=$(date -u +%Y-%m-%dT%H:%M:%S)
logs_v2=(); for i in $(seq "$RUNS"); do
  fresh_run; logs_v2+=("$(batch "02_v2_ordered_$i" --workers 4 --post-order ordered)")
done
say "== v2 ordered: deadlock reports since $SINCE"
qf "$ROOT/sql/diag/deadlock_graphs.sql" -v SINCE="$SINCE" | tee -a "$OUT"
verify | tee -a "$OUT"

say "== summary (client-side deadlock retries per run)"
summ "${logs_v1[@]}" "${logs_v2[@]}" | tee -a "$OUT"
