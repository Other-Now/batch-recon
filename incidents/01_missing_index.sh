#!/usr/bin/env bash
# Incident 01: a migration drops the statement index -> match plan flips from seek to scan.
set -euo pipefail
source "$(dirname "$0")/common.sh"
OUT="$RES_DIR/01_missing_index.txt"; : > "$OUT"
say() { echo "$@" | tee -a "$OUT"; }

qf "$ROOT/sql/fixes/fix_01_restore_stmt_index.sql" > /dev/null
say "== A: healthy (index present)"
fresh_run; A=$(batch 01_A_healthy --workers 4)
qf "$ROOT/sql/diag/match_plan_stats.sql" | tee -a "$OUT"

say "== B: after migration 0042 (index dropped)"
qf "$ROOT/sql/migrations/0042_rebuild_stmt_line.sql" > /dev/null
fresh_run; B=$(batch 01_B_regressed --workers 4)
qf "$ROOT/sql/diag/match_plan_stats.sql" | tee -a "$OUT"

say "== C: fixed (index restored from the plan / missing-index DMV evidence)"
qf "$ROOT/sql/fixes/fix_01_restore_stmt_index.sql" > /dev/null
fresh_run; C=$(batch 01_C_fixed --workers 4)
qf "$ROOT/sql/diag/match_plan_stats.sql" | tee -a "$OUT"

say "== summary"
summ "$A" "$B" "$C" | tee -a "$OUT"
verify | tee -a "$OUT"
