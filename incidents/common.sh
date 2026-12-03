# Shared by the incident scripts.
source "$(dirname "${BASH_SOURCE[0]}")/../scripts/env.sh"
VERIFY_COLS="breaks postings naive_postings naive_dup_breaks naive_extra_postings unposted_chunks balance_mismatch_accts net_balance_drift"
verify() { echo "$VERIFY_COLS"; q "EXEC dbo.usp_verify '$RECON_DATE'"; }
# fresh_run: clear run state + plan cache, so each measured batch starts the same way
fresh_run() { q "EXEC dbo.usp_reset_run; ALTER DATABASE SCOPED CONFIGURATION CLEAR PROCEDURE_CACHE;"; }
# batch <label> [recon_batch args...] -> runs via the driver, prints the log path
batch() {
  local label="$1"; shift
  local before; before=$(ls "$LOG_DIR"/*.log 2>/dev/null | wc -l)
  MAX_ATTEMPTS="${MAX_ATTEMPTS:-3}" BACKOFF_S="${BACKOFF_S:-1}" \
    "$ROOT/scripts/run_batch.sh" --date "$RECON_DATE" "$@" > /dev/null
  local log; log=$(ls -t "$LOG_DIR"/recon_*.log | head -1)
  local named="$LOG_DIR/${label}.log"; mv "$log" "$named"; echo "$named"
}
summ() { perl "$ROOT/scripts/summarize_logs.pl" "$@"; }
