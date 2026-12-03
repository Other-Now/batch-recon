#!/usr/bin/env bash
# Incident 03: the EOD report holds S locks (REPEATABLE READ, open txn) -> posting blocks.
set -euo pipefail
source "$(dirname "$0")/common.sh"
HOLD_S="${HOLD_S:-20}"
OUT="$RES_DIR/03_blocking.txt"; : > "$OUT"
say() { echo "$@" | tee -a "$OUT"; }

run_with_report() {   # <label> <isolation>
  fresh_run
  "$SQLCMD" "${SQLCMD_CONN[@]}" -d "$RECON_DB" -h -1 -W \
     -Q "EXEC dbo.usp_eod_balance_report @isolation='$2', @hold_s=$HOLD_S" > /dev/null &
  local rpt=$!
  sleep 1
  local log_file; log_file="$LOG_DIR/$1.log"
  ( batch "$1" --workers 4 > /dev/null ) &
  local b=$!
  sleep 6
  say "-- blocking chain 6 s into the batch ($2 report)"
  qf "$ROOT/sql/diag/blocking_chain.sql" | tee -a "$OUT"
  wait $b; wait $rpt
  echo "$log_file"
}

say "== v1: report under REPEATABLE READ, holding its transaction ${HOLD_S}s"
L1=$(run_with_report 03_v1_repeatable_read 'REPEATABLE READ' | tail -1)
say "== fix: ALLOW_SNAPSHOT_ISOLATION + report under SNAPSHOT"
qf "$ROOT/sql/fixes/fix_03_snapshot_isolation.sql" > /dev/null
L2=$(run_with_report 03_v2_snapshot 'SNAPSHOT' | tail -1)
fresh_run; L0=$(batch 03_v0_no_report --workers 4)
say "== summary (v0 = no report running, for reference)"
summ "$L0" "$L1" "$L2" | tee -a "$OUT"
verify | tee -a "$OUT"
