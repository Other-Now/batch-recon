#!/usr/bin/env bash
# Nightly driver: one batch per business date, logged, retried, single-instance.
#   scripts/run_batch.sh [--date YYYY-MM-DD] [any recon_batch option...]
# Env: MAX_ATTEMPTS (3), BACKOFF_S (5), LOG_DIR.
# Exit: 0 ok, 1 another run holds the lock, 2 failed after all attempts.
set -uo pipefail
source "$(dirname "$0")/env.sh"

DATE="$RECON_DATE"
ARGS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --date) DATE="$2"; shift 2 ;;
    *) ARGS+=("$1"); shift ;;
  esac
done
MAX_ATTEMPTS="${MAX_ATTEMPTS:-3}"
BACKOFF_S="${BACKOFF_S:-5}"
LOG="$LOG_DIR/recon_${DATE}_$(date +%Y%m%dT%H%M%S).log"

log() { printf 'ts=%s level=%s src=driver %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "$2" | tee -a "$LOG"; }

# Single instance per date. mkdir is atomic; a lock left by a killed driver is detected
# through the pid it recorded and taken over.
LOCK="$LOG_DIR/.lock_$DATE"
if ! mkdir "$LOCK" 2>/dev/null; then
  old=$(cat "$LOCK/pid" 2>/dev/null || echo)
  if [ -n "$old" ] && kill -0 "$old" 2>/dev/null; then
    log ERROR "event=locked date=$DATE holder_pid=$old"; exit 1
  fi
  log WARN "event=stale_lock date=$DATE holder_pid=${old:-none}"
fi
echo $$ > "$LOCK/pid"
trap 'rm -rf "$LOCK"' EXIT

log INFO "event=driver_start date=$DATE max_attempts=$MAX_ATTEMPTS args=\"${ARGS[*]}\""
t0=$(now_ms)
for attempt in $(seq 1 "$MAX_ATTEMPTS"); do
  "$BIN" --date "$DATE" "${ARGS[@]}" >> "$LOG" 2>&1
  rc=$?
  log INFO "event=attempt_end attempt=$attempt rc=$rc"
  if [ $rc -eq 0 ]; then
    log INFO "event=driver_end status=OK attempts=$attempt ms=$(( $(now_ms) - t0 ))"
    exit 0
  fi
  if [ $rc -eq 64 ]; then break; fi                    # usage error: retrying won't help
  [ "$attempt" -lt "$MAX_ATTEMPTS" ] && sleep $(( BACKOFF_S * attempt ))
done
log ERROR "event=driver_end status=FAILED attempts=$attempt ms=$(( $(now_ms) - t0 ))"
exit 2
