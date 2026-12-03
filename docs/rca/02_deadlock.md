# RCA 02: Deadlocks in the parallel posting phase

**Impact.** 59 deadlocks over 5 runs (4–26 per run). The post phase went from about 1 s to
6.5–14.2 s because of retries and backoff. In one run a chunk was chosen as the victim 6 times,
went over `--max-retries 5`, and the exe exited with code 2. The shell driver then reran the
whole batch (resume skips POSTED chunks), so the night still finished, just late and noisy.
Data was never wrong: each chunk is one transaction, so the victim's work rolls back cleanly.

**Detection.** The C++ client logs `event=deadlock native=1205` for every victim. The Perl
summary counts them per run.

**Diagnosis** ([sql/diag/deadlock_graphs.sql](../../sql/diag/deadlock_graphs.sql)):
- The `system_health` Extended Events session (always on) holds an `xml_deadlock_report` for
  each one: **59 server-side = 59 client-side**.
- The graph: every process is `usp_post_chunk` at
  `UPDATE dbo.account_balance SET balance = balance + @v`. The resources are `keylock`s on
  `PK_account_balance`, each owned in X by one process and wanted in X by the next. Some
  cycles were three-way.
- Lock-order analysis: every break posts two legs, the customer account and a **house**
  contra account (1..50). v1 applied legs in break order (sorted by `ext_ref`), so the house
  accounts were locked in effectively random order. Chunk A locks house 37 then wants 5;
  chunk B already holds 5 and wants 37. That's a cycle.

**Root cause.** Concurrent transactions acquired X locks on the same small set of hot rows
in inconsistent order.

**Fix** (`usp_post_chunk @ordered = 1`):
1. Aggregate the chunk's legs into **one net delta per account**. That's fewer updates, and
   each row is locked once.
2. Apply them in **ascending `account_id`**. The identity column on the table variable follows
   the `ORDER BY` of the INSERT, and the loop walks the identity. When every transaction locks
   in the same global order, no cycle can form; sessions only wait.

Result: **0 deadlocks in 5/5 runs**, post phase 0.5–1.6 s.

**Defence in depth (kept).** The client still retries 1205 / 1222 with jittered exponential
backoff (20, 40, 80… ms). The driver retries the whole batch on a non-zero exit. Retries
only make deadlocks survivable; the lock order is what makes them stop.

**Trade-off.** All chunks now meet on the house accounts in the same order, so posting is
partly serialised on those rows. At this scale that's cheaper than the retries were.

**Tooling gotcha found on the way.** Filtering `fn_xe_file_target_read_file(...)` directly
on `timestamp_utc > '...'` returned **0 rows** while the events existed. Copying them into a
temp table first and filtering there returns them all. Also, on Linux the `.xel` path must
be absolute, so the query reads it from `sys.dm_xe_session_targets`.

**Sybase ASE.** The same error 1205. Get graphs from `print deadlock information` or
`monDeadlock`. Same fix.
