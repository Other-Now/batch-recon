#!/usr/bin/env bash
# Fail CI if an incident's fixed path regresses.
set -euo pipefail
R="$(cd "$(dirname "$0")/.." && pwd)/results"
fail() { echo "ASSERT FAILED: $*"; exit 1; }
# 01: the fixed plan seeks the statement index
grep -A12 "== C: fixed" "$R/01_missing_index.txt" | grep -q "Index Seek \[stmt_line\]" || fail "01 no seek after fix"
# 02: zero deadlocks in every ordered run
awk '/^02_v2_ordered/ { if ($8 != 0) bad=1; n++ } END { exit (bad || n == 0) }' "$R/02_deadlock.txt" || fail "02 ordered deadlocks"
# 03: no blocking chain under SNAPSHOT
sed -n '/SNAPSHOT report/,/== summary/p' "$R/03_blocking.txt" | grep -q "LCK_M" && fail "03 still blocked"
# 04: safe path: postings == breaks, no unposted chunks, no balance mismatch -- and at
# least one kill must really have landed mid-post, or the check proves nothing
awk '$1 == "proc" { n++; if ($4 == "yes") k++; if ($7 != $6 || $11 != 0 || $12 != 0) bad=1 }
     END { exit (bad || n == 0 || k == 0) }' \
  "$R/04_kill.txt" || fail "04 safe path duplicates/mismatch"
echo "all incident assertions passed"
