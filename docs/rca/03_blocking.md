# RCA 03: Batch "hangs" while the EOD balance report runs

**Impact.** The post phase went from 0.7 s to **17.8 s**. One chunk waited 16.6 s. Nothing
failed; it just stalled until the report finished. With no lock timeout, the batch would
wait as long as the report's transaction stayed open.

**Detection.** The batch log showed the match phase normal and the post phase stalled, with
`max_ms` per chunk 16,633 against a p50 of 59 ms. That pattern means waiting, not work.

**Diagnosis** ([sql/diag/blocking_chain.sql](../../sql/diag/blocking_chain.sql), taken 6 s in):

| blocked | blocker | wait | resource | blocker |
|---|---|---|---|---|
| 61 | **58** | `LCK_M_X` | key in `PK_account_balance` | `sqlcmd`, isolation **3 (REPEATABLE READ)**, `EXEC usp_eod_balance_report` |
| 60 | 61 | `LCK_M_S` | key in `UQ_gl_posting_break` | `usp_post_chunk` |
| 59 | 61 | `LCK_M_X` | key in `PK_account_balance` | `usp_post_chunk` |
| 62 | 60 | `LCK_M_S` | key in `UQ_gl_posting_break` | `usp_post_chunk` |

`sys.dm_tran_locks`: session 58 held **2,000 granted S key locks**, one for every
`account_balance` row.

The head blocker was the ops report. It opens a transaction under REPEATABLE READ, reads all
balances, and keeps the transaction open while its client pages through the results. Under
REPEATABLE READ, S locks are held until commit, so every balance update in the batch queues
behind it. Other posting sessions then queued behind the blocked one (a convoy). Some waited
on its uncommitted `gl_posting` unique-key entries, which the idempotency `NOT EXISTS` check
reads.

**Root cause.** A long reader transaction at an isolation level that holds shared locks,
on the same rows the batch writes.

**Fix.** `ALTER DATABASE … SET ALLOW_SNAPSHOT_ISOLATION ON`, and the report runs under
`SNAPSHOT` ([fix_03](../../sql/fixes/fix_03_snapshot_isolation.sql)). The report still gets
one consistent point-in-time view, which was the reason it used REPEATABLE READ, but from
row versions in tempdb instead of S locks. Post phase **0.5 s** with the report running,
and the diagnostic query shows no blocking chain.

**Why not just READ_COMMITTED_SNAPSHOT.** RCSI changes the default for every reader and
wouldn't change a session that explicitly asks for REPEATABLE READ. Opting in to SNAPSHOT
is the targeted fix. Cost: version-store growth in tempdb while the report transaction is
open.

**Also available.** `recon_batch --lock-timeout-ms N` sets `SET LOCK_TIMEOUT`, so a blocked
chunk fails with 1222 and is retried and logged, instead of hanging silently.

**Sybase ASE.** No row-versioning snapshot. There you'd shorten the reader transaction
(read at isolation 1, page outside the transaction) or move the report to a replica.
Diagnose with `sp_who` / `sp_lock` / `sysprocesses.blocked`.
