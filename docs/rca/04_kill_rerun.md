# RCA 04: Batch killed mid-run (`kill -9`), then rerun: double postings?

**Scenario.** The host or operator kills the batch in the middle of the post phase (OOM
killer, node reboot, someone's `kill -9`). The scheduler reruns it. Does the rerun post
any break twice?

**Experiment** ([incidents/04_kill.sh](../../incidents/04_kill.sh)): 10 independent trials per
mode. Each trial: fresh run, SIGKILL at a random 50–600 ms into the post phase, rerun
through the driver to completion, then `usp_verify`.

| | killed mid-post | trials with duplicates | extra postings | accounts with wrong balance |
|---|---|---|---|---|
| **naive control** (autocommit per break, chunk marked afterwards, no unique key) | 10/10 | **10/10** | 30–240 per trial | 41–114 per trial |
| **safe** (`usp_post_chunk`) | 10/10, at 26–60 of 100 chunks | **0/10** | 0 | 0 |

**Why the naive version double-posts.** Its unit of commit (one break) is smaller than its
unit of restart (one chunk). Postings committed before the kill aren't recorded anywhere the
rerun looks, because the chunk is still `MATCHED`, so the rerun posts them again, balance
updates included. Every balance is still internally consistent with its postings; the
postings themselves are wrong. `usp_verify` catches it by comparing balances with what the
breaks imply, not with what was posted.

**Why the safe version can't.**
1. **One transaction per chunk** covers the postings, both balance legs, and
   `recon_chunk.status = 'POSTED'`. A kill either loses the whole chunk or nothing. When the
   client's connection drops, SQL Server rolls back the open transaction (`XACT_ABORT ON`).
2. **The checkpoint is read under `UPDLOCK`** at the start of the transaction. A rerun skips
   POSTED chunks, and two concurrent reruns can't both post the same chunk.
3. **`UNIQUE (run_id, account_id, ext_ref)`** plus `NOT EXISTS` on insert. Even if someone
   breaks 1 or 2 later, the database refuses a second posting for the same break.
4. **Resume, not restart.** `usp_begin_run` returns the existing run_id for the date, and the
   C++ client only queues chunks that aren't POSTED.

**Driver side.** `run_batch.sh` takes a per-date `mkdir` lock that records its pid. A lock
left by a killed driver is detected as stale (`kill -0` fails) and taken over, so a crashed
night doesn't block the next run.
