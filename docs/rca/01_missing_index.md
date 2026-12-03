# RCA 01: Nightly recon 10× slower after migration 0042

**Impact.** Batch runtime went from 2.6 s to 26.5 s, and the match phase from 1.9 s to 24.9 s.
Results were correct, just late. At production volume this blows the batch window.

**Detection.** The Perl log summary showed match-phase p50 per chunk going from 38 ms to 428 ms.
Post phase was unchanged, so the problem was in matching, not locking.

**Diagnosis** ([sql/diag/match_plan_stats.sql](../../sql/diag/match_plan_stats.sql)):
1. `sys.dm_exec_procedure_stats`: `usp_match_chunk` average logical reads per call went
   **1,478 → 50,712**. That points at a plan problem.
2. The cached plan XML for the `stmt_line` branch had changed from
   `Index Seek [IX_stmt_date_acct_ref]` to `Clustered Index Scan [PK_stmt_line]`.
   The table keeps 8 business days. Each of the 100 chunk calls was reading all
   ~8M statement lines to use one day's rows for 20 accounts.
3. `sys.dm_db_missing_index_details` asked for exactly the lost index: equality
   `[business_date]`, inequality `[account_id]`, include `[ext_ref], [amount]`, with 100 seeks
   wanted.
4. The schema history showed migration 0042 rebuilt `stmt_line` and re-created only the PK.

**Root cause.** A migration dropped the secondary index that the match query's predicate
(`business_date = @d AND account_id BETWEEN @lo AND @hi`, joined on `ext_ref`) depends on.
Without it the only access path is a full clustered scan, repeated once per chunk.

**Fix.** Restore `IX_stmt_date_acct_ref (business_date, account_id, ext_ref) INCLUDE (amount)`
([fix_01](../../sql/fixes/fix_01_restore_stmt_index.sql)). That gives back the seek plan and
1,480 reads/chunk. Batch time returned to 4.5 s (first run after the rebuild, cold cache)
and 2.6 s warm.

**Prevention.** Add an index-presence check to the migration test (diff `sys.indexes` against
the expected list). Alert on a per-proc logical-reads jump in the plan cache, or on Query Store
regressed queries.

**Side note, not fixed.** The estimated row count for the `stmt_line` branch is ~400k for a
20-account chunk. `@lo` / `@hi` are local variables, so the optimizer uses density guesses
instead of the histogram. That's why the plan uses a Hash Match even with the seek.
`OPTION (RECOMPILE)` or passing them as parameters would fix the estimate. It isn't the
regression, so it was left alone.
