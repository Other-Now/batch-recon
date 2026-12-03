# batch-recon

A nightly **reconciliation batch on SQL Server**: a C++ program over ODBC drives T-SQL
stored procedures, a bash driver adds logging/retry/single-instance locking, and a Perl
script summarises the logs. Four production-style incidents are staged, root-caused from
SQL Server's own evidence (execution plans, DMVs, the `system_health` deadlock graph),
fixed, and re-measured.

All numbers come from SQL Server 2022 Developer (16.0.4325) on Linux, 4 workers, 1M ledger
txns for the run date + 7 days of history (8M rows per table). CI reruns everything at a smaller scale in
the official `mcr.microsoft.com/mssql/server:2022-latest` container.

## Results

| Incident | Before | After fix |
|---|---|---|
| **01 Missing index → plan regression** | batch **26.5 s** (match phase 24.9 s); `Clustered Index Scan` on `stmt_line`, **50,712** logical reads / chunk | batch **2.6–4.5 s**; `Index Seek`, **1,478** reads / chunk (34× fewer) |
| **02 Deadlock** (parallel posting) | **59** deadlocks over 5 runs (4–26 per run), post phase 6.5–14.2 s; one run exhausted retries and was rerun by the driver | **0** deadlocks over 5 runs, post phase 0.5–1.6 s |
| **03 Blocking** (EOD report, REPEATABLE READ) | post phase **17.8 s** (one chunk waited 16.6 s on `LCK_M_X`) | post phase **0.5 s** with the report on SNAPSHOT; no blocking chain |
| **04 `kill -9` mid-batch, then rerun** | naive control: duplicates in **10/10** trials (30–240 extra postings, 41–114 accounts with wrong balances) | **0** duplicate postings, **0** balance mismatches in **10/10** trials (each killed 26–60 chunks into the post phase) |

The deadlock count is checked from both sides: **59 client-side 1205 retries = 59
`xml_deadlock_report` events** in `system_health`.

Raw output: [results/](results/). Write-ups: [docs/rca/](docs/rca/).

## What the batch does

```
ledger_txn (internal) ─┐                        ┌─ recon_break ── gl_posting (double entry)
                       ├─ usp_match_chunk ──────┤                    │
stmt_line (bank file) ─┘   FULL OUTER JOIN      └─ recon_chunk       └─ account_balance
                           per account range        PENDING→MATCHED→POSTED  (checkpoint)
```

1. `usp_begin_run` creates or **resumes** the run for a business date and splits the
   accounts into 100 chunks.
2. **Match**: workers call `usp_match_chunk` in parallel, one chunk each. It finds breaks
   (missing on either side, or amount mismatches): 13,003 per run.
3. **Post**: `usp_post_chunk` writes the correcting postings, updates both legs of
   `account_balance`, and marks the chunk `POSTED`, **all in one transaction**.
   `UNIQUE (run_id, account_id, ext_ref)` makes a second posting for the same break
   impossible.
4. `usp_verify` checks the invariants: postings = breaks, no duplicates, and every
   account balance = opening + its break legs.

| Piece | File |
|---|---|
| C++ batch: ODBC, worker threads, 1205/1222 retry with backoff, key=value logs | [src/recon_batch.cpp](src/recon_batch.cpp) |
| Schema / procs / report proc | [sql/](sql/) |
| Driver: lock, log file, whole-batch retry, exit codes | [scripts/run_batch.sh](scripts/run_batch.sh) |
| Log summary (Perl) | [scripts/summarize_logs.pl](scripts/summarize_logs.pl) |
| Diagnosis queries | [sql/diag/](sql/diag/) |
| Incident scripts | [incidents/](incidents/) |

## Run it

```bash
# SQL Server: Docker (docker run -e ACCEPT_EULA=Y -e MSSQL_SA_PASSWORD=Recon_Pass_123 -p 1433:1433 \
#   mcr.microsoft.com/mssql/server:2022-latest), or without root/Docker:
scripts/wsl_sqlserver_noroot.sh install && scripts/wsl_sqlserver_noroot.sh start
cmake -S . -B build && cmake --build build
scripts/setup_db.sh                       # schema + 1M txns/day x 8 days (TXNS=... to shrink)
scripts/run_batch.sh                      # one nightly run, log in logs/
perl scripts/summarize_logs.pl logs/*.log
incidents/01_missing_index.sh             # ... 02_deadlock.sh, 03_blocking.sh, 04_kill.sh
```

## Sybase ASE mapping

SQL Server descends from Sybase SQL Server, and both speak T-SQL, so the procs here are
close to what ASE runs. Deadlock is error **1205** in both. Differences that matter for
these incidents:

| Here (SQL Server) | Sybase ASE |
|---|---|
| `sys.dm_exec_requests.blocking_session_id`, `sys.dm_tran_locks` | `sp_who`, `sp_lock`, `master..sysprocesses.blocked` |
| `system_health` XE deadlock graph | `sp_configure 'print deadlock information'`, `monDeadlock` (MDA tables) |
| plan cache DMVs, `dm_db_missing_index_*` | `set showplan on`, `set statistics io on`, `monCachedProcedures` |
| row-versioning `SNAPSHOT` isolation | not available: ASE readers take shared locks; the fix there is a short read transaction / isolation level 1, or datarows locking + reading from a reporting copy |
| `SET LOCK_TIMEOUT` (error 1222) | `set lock wait n` |
| `sqlcmd` | `isql` |

## Honest limits

- Local runs are SQL Server for Linux started **without root inside WSL2**: an unprivileged
  `unshare -rm` namespace bind-mounts a data dir over `/var/opt`. The dev box has no
  Docker, and Smart App Control blocks unsigned Windows exes. The timings come from one
  laptop with SQL Server capped at 2 GB, so treat the ratios as the result, not the
  absolute milliseconds.
- The data is synthetic, but the breaks are planted at known rates (0.5% missing,
  0.5% amount, 0.3% extra), so the totals can be checked.
- The 04 naive path is a deliberately unsafe **control**, written to show what the
  checkpoint + unique key prevent.
- Each incident is **staged**: the missing index is dropped by a "migration", the report's
  isolation level is chosen, and the posting order is the v1 code. The diagnosis steps and
  numbers are real.
- Sybase is covered by analogy only. Nothing here ran on ASE.
