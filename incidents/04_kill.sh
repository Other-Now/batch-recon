#!/usr/bin/env bash
# Incident 04: kill -9 the batch mid-posting, rerun through the driver, count duplicates.
# TRIALS independent trials per mode: fresh run -> SIGKILL 50..KILL_MAX_MS ms into posting
# -> rerun to completion -> usp_verify.
#   TRIALS=10 incidents/04_kill.sh
set -uo pipefail
source "$(dirname "$0")/common.sh"
TRIALS="${TRIALS:-10}"
KILL_MAX_MS="${KILL_MAX_MS:-600}"   # kill lands 50..KILL_MAX_MS ms into the post phase
OUT="$RES_DIR/04_kill.txt"; : > "$OUT"
say() { echo "$@" | tee -a "$OUT"; }

trial() {   # <mode> <n>  -> prints one result row
  local mode="$1" n="$2" log="$LOG_DIR/04_${1}_trial_$2.log"
  fresh_run
  "$BIN" --date "$RECON_DATE" --workers 4 --post-mode "$mode" > "$log" 2>&1 &
  local pid=$!
  for _ in $(seq 1200); do grep -q "phase=post" "$log" 2>/dev/null && break; sleep 0.01; done
  local delay_ms=$(( RANDOM % (KILL_MAX_MS - 49) + 50 ))
  sleep "$(printf '0.%03d' "$delay_ms")"
  local killed=no posted_at_kill=-
  if kill -9 "$pid" 2>/dev/null; then
    killed=yes; wait "$pid" 2>/dev/null
    posted_at_kill=$(q "SELECT COUNT(*) FROM dbo.recon_chunk WHERE status='POSTED'")
  else
    wait "$pid" 2>/dev/null
  fi
  batch "04_${mode}_trial_${n}_rerun" --workers 4 --post-mode "$mode" > /dev/null
  printf '%-6s %3d %6d %-6s %7s   %s\n' "$mode" "$n" "$delay_ms" "$killed" "$posted_at_kill" \
    "$(q "EXEC dbo.usp_verify '$RECON_DATE'" | tr -s ' ')"
}

say "mode   try delay  killed posted   $VERIFY_COLS"
for mode in naive proc; do
  for n in $(seq "$TRIALS"); do trial "$mode" "$n" | tee -a "$OUT"; done
done
