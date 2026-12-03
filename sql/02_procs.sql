-- batch-recon stored procedures (T-SQL; also the dialect of Sybase ASE).
SET NOCOUNT ON;
GO

-- Deterministic synthetic data: @txns ledger txns over @accounts accounts for @d.
-- Statement = ledger with planted breaks:
--   n % 200 = 0  -> line missing from the statement           (0.50 %)
--   n % 199 = 0  -> statement amount differs by a few cents   (0.50 %)
--   n % 333 = 0  -> extra statement line not in the ledger    (0.30 %)
CREATE OR ALTER PROCEDURE dbo.usp_seed
    @d date, @accounts int = 2000, @house int = 50, @txns int = 1000000, @history_days int = 7
AS
BEGIN
    SET NOCOUNT ON;
    TRUNCATE TABLE dbo.gl_posting; TRUNCATE TABLE dbo.gl_posting_naive;
    TRUNCATE TABLE dbo.recon_break; TRUNCATE TABLE dbo.recon_chunk;
    DELETE dbo.recon_run;
    TRUNCATE TABLE dbo.stmt_line; TRUNCATE TABLE dbo.ledger_txn;
    TRUNCATE TABLE dbo.account_balance;

    -- Exact-cardinality tally (10^6 rows from a 10-row VALUES list): the optimizer sizes
    -- memory grants from it. A cross join of sys.all_objects made Express wait forever on
    -- RESOURCE_SEMAPHORE for a grant sized to a billions-row estimate.
    CREATE TABLE #n (i bigint NOT NULL PRIMARY KEY);
    ;WITH d(x) AS (SELECT x FROM (VALUES (0),(1),(2),(3),(4),(5),(6),(7),(8),(9)) v(x)),
          t AS (SELECT a.x + 10*b.x + 100*c.x + 1000*e.x + 10000*f.x + 100000*g.x + 1 AS i
                FROM d a, d b, d c, d e, d f, d g)
    INSERT #n (i) SELECT i FROM t WHERE i <= @txns;

    INSERT dbo.account_balance (account_id, is_house, opening_balance, balance)
    SELECT i, CASE WHEN i <= @house THEN 1 ELSE 0 END,
           CAST((i * 7919) % 1000000 AS decimal(19,2)), CAST((i * 7919) % 1000000 AS decimal(19,2))
    FROM #n WHERE i <= @accounts;

    -- load heaps-with-clustered-PK only; build the secondary indexes afterwards
    DROP INDEX IF EXISTS IX_ledger_date_acct ON dbo.ledger_txn;
    DROP INDEX IF EXISTS IX_stmt_date_acct_ref ON dbo.stmt_line;

    INSERT dbo.ledger_txn WITH (TABLOCK) (business_date, account_id, contra_account_id, ext_ref, amount)
    SELECT @d,
           @house + 1 + (i * 2654435761) % (@accounts - @house),
           1 + (i * 40503) % @house,
           'R' + RIGHT('000000000000000' + CAST(i AS varchar(15)), 15),
           CAST(1 + (i * 48271) % 100000 AS decimal(19,2)) / 100
    FROM #n ORDER BY i;

    INSERT dbo.stmt_line WITH (TABLOCK) (business_date, account_id, ext_ref, amount)
    SELECT business_date, account_id, ext_ref,
           amount + CASE WHEN txn_id % 199 = 0 THEN (txn_id % 7 + 1) / 100.0 ELSE 0 END
    FROM dbo.ledger_txn
    WHERE txn_id % 200 <> 0
    UNION ALL
    SELECT business_date, account_id, 'X' + SUBSTRING(ext_ref, 2, 15), amount
    FROM dbo.ledger_txn
    WHERE txn_id % 333 = 0;

    -- Prior business days: the nightly job reads one date, but the tables keep history.
    -- This is what makes a missing index expensive: a scan reads every day, not one.
    DECLARE @h int = 1;
    WHILE @h <= @history_days
    BEGIN
        INSERT dbo.ledger_txn WITH (TABLOCK) (business_date, account_id, contra_account_id, ext_ref, amount)
        SELECT DATEADD(day, -@h, business_date), account_id, contra_account_id, ext_ref, amount
        FROM dbo.ledger_txn WHERE business_date = @d;
        INSERT dbo.stmt_line WITH (TABLOCK) (business_date, account_id, ext_ref, amount)
        SELECT DATEADD(day, -@h, business_date), account_id, ext_ref, amount
        FROM dbo.stmt_line WHERE business_date = @d;
        SET @h += 1;
    END

    CREATE INDEX IX_ledger_date_acct ON dbo.ledger_txn (business_date, account_id, ext_ref)
        INCLUDE (amount, contra_account_id);
    CREATE INDEX IX_stmt_date_acct_ref ON dbo.stmt_line (business_date, account_id, ext_ref)
        INCLUDE (amount);

    UPDATE STATISTICS dbo.ledger_txn WITH FULLSCAN;
    UPDATE STATISTICS dbo.stmt_line WITH FULLSCAN;
END
GO

-- Throw away run state and restore balances, keeping the seeded ledger/statement.
CREATE OR ALTER PROCEDURE dbo.usp_reset_run
AS
BEGIN
    SET NOCOUNT ON;
    TRUNCATE TABLE dbo.gl_posting; TRUNCATE TABLE dbo.gl_posting_naive;
    TRUNCATE TABLE dbo.recon_break; TRUNCATE TABLE dbo.recon_chunk;
    DELETE dbo.recon_run;
    UPDATE dbo.account_balance SET balance = opening_balance, updated_at = NULL;
END
GO

-- Create (or resume) the run for @d. Idempotent: a rerun after a crash gets the same run_id
-- and only the chunks that are not POSTED are worked again.
CREATE OR ALTER PROCEDURE dbo.usp_begin_run
    @d date, @chunk_accounts int, @run_id int OUTPUT, @status varchar(10) OUTPUT
AS
BEGIN
    SET NOCOUNT ON; SET XACT_ABORT ON;
    BEGIN TRAN;
    SELECT @run_id = run_id, @status = status
    FROM dbo.recon_run WITH (UPDLOCK, HOLDLOCK) WHERE business_date = @d;
    IF @run_id IS NULL
    BEGIN
        INSERT dbo.recon_run (business_date, chunk_accounts, status, started_at)
        VALUES (@d, @chunk_accounts, 'RUNNING', SYSUTCDATETIME());
        SET @run_id = SCOPE_IDENTITY(); SET @status = 'RUNNING';
        DECLARE @max int = (SELECT MAX(account_id) FROM dbo.account_balance);
        ;WITH c AS (SELECT TOP ((@max + @chunk_accounts - 1) / @chunk_accounts)
                           ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) - 1 AS k
                    FROM sys.all_objects)
        INSERT dbo.recon_chunk (run_id, chunk_id, acct_lo, acct_hi, status)
        SELECT @run_id, k + 1, k * @chunk_accounts + 1,
               CASE WHEN (k + 1) * @chunk_accounts > @max THEN @max ELSE (k + 1) * @chunk_accounts END,
               'PENDING'
        FROM c;
    END
    COMMIT;
END
GO

-- Match one chunk (an account range): full outer join ledger vs statement on (account, ref).
CREATE OR ALTER PROCEDURE dbo.usp_match_chunk @run_id int, @chunk_id int
AS
BEGIN
    SET NOCOUNT ON; SET XACT_ABORT ON;
    DECLARE @d date, @lo int, @hi int, @status varchar(10), @n int;
    BEGIN TRAN;
    SELECT @d = r.business_date, @lo = c.acct_lo, @hi = c.acct_hi, @status = c.status
    FROM dbo.recon_chunk c WITH (UPDLOCK) JOIN dbo.recon_run r ON r.run_id = c.run_id
    WHERE c.run_id = @run_id AND c.chunk_id = @chunk_id;

    IF @status <> 'PENDING' BEGIN COMMIT; RETURN 0; END

    DELETE dbo.recon_break WHERE run_id = @run_id AND chunk_id = @chunk_id;

    INSERT dbo.recon_break (run_id, chunk_id, account_id, ext_ref, contra_account_id,
                            break_type, ledger_amount, stmt_amount, delta)
    SELECT @run_id, @chunk_id,
           COALESCE(l.account_id, s.account_id),
           COALESCE(l.ext_ref, s.ext_ref),
           COALESCE(l.contra_account_id, 1),               -- unknown contra -> suspense (1)
           CASE WHEN s.ext_ref IS NULL THEN 'MISSING_IN_STMT'
                WHEN l.ext_ref IS NULL THEN 'MISSING_IN_LEDGER'
                ELSE 'AMOUNT' END,
           l.amount, s.amount,
           ISNULL(s.amount, 0) - ISNULL(l.amount, 0)
    FROM (SELECT account_id, ext_ref, amount, contra_account_id FROM dbo.ledger_txn
          WHERE business_date = @d AND account_id BETWEEN @lo AND @hi) l
    FULL OUTER JOIN
         (SELECT account_id, ext_ref, amount FROM dbo.stmt_line
          WHERE business_date = @d AND account_id BETWEEN @lo AND @hi) s
      ON s.account_id = l.account_id AND s.ext_ref = l.ext_ref
    WHERE l.ext_ref IS NULL OR s.ext_ref IS NULL OR l.amount <> s.amount;
    SET @n = @@ROWCOUNT;

    UPDATE dbo.recon_chunk
    SET status = 'MATCHED', breaks = @n, updated_at = SYSUTCDATETIME()
    WHERE run_id = @run_id AND chunk_id = @chunk_id;
    COMMIT;
    RETURN 0;
END
GO

-- Post the breaks of one chunk: postings + balance updates + chunk checkpoint in ONE
-- transaction, so a crash leaves either all of it or none of it.
--   @ordered = 0 : v1 - balances updated in break order (account, contra, account, contra ...)
--                  -> two chunks can lock house accounts in opposite orders -> deadlock (1205)
--   @ordered = 1 : v2 - net delta per account, applied in ascending account_id order
CREATE OR ALTER PROCEDURE dbo.usp_post_chunk @run_id int, @chunk_id int, @ordered bit = 1
AS
BEGIN
    SET NOCOUNT ON; SET XACT_ABORT ON;
    DECLARE @status varchar(10);
    DECLARE @new TABLE (account_id int, contra_account_id int, amount decimal(19,2), ext_ref char(16));
    DECLARE @legs TABLE (seq int IDENTITY PRIMARY KEY, account_id int, delta decimal(19,2));

    BEGIN TRAN;
    SELECT @status = status FROM dbo.recon_chunk WITH (UPDLOCK)
    WHERE run_id = @run_id AND chunk_id = @chunk_id;

    IF @status = 'POSTED' BEGIN COMMIT; RETURN 0; END
    IF @status <> 'MATCHED' BEGIN ROLLBACK; THROW 50001, 'chunk not matched', 1; END

    INSERT dbo.gl_posting (run_id, account_id, ext_ref, contra_account_id, amount)
    OUTPUT inserted.account_id, inserted.contra_account_id, inserted.amount, inserted.ext_ref
      INTO @new
    SELECT b.run_id, b.account_id, b.ext_ref, b.contra_account_id, b.delta
    FROM dbo.recon_break b
    WHERE b.run_id = @run_id AND b.chunk_id = @chunk_id
      AND NOT EXISTS (SELECT 1 FROM dbo.gl_posting p
                      WHERE p.run_id = b.run_id AND p.account_id = b.account_id
                        AND p.ext_ref = b.ext_ref);

    IF @ordered = 1
        INSERT @legs (account_id, delta)
        SELECT account_id, SUM(delta) FROM (
            SELECT account_id, amount AS delta FROM @new
            UNION ALL
            SELECT contra_account_id, -amount FROM @new) x
        GROUP BY account_id
        ORDER BY account_id;                -- identity follows ORDER BY: lock order = id order
    ELSE
        INSERT @legs (account_id, delta)
        SELECT account_id, delta FROM (
            SELECT ext_ref, 0 AS leg, account_id, amount AS delta FROM @new
            UNION ALL
            SELECT ext_ref, 1, contra_account_id, -amount FROM @new) x
        ORDER BY ext_ref, leg;              -- break order: contra accounts in random order

    DECLARE @i int = 1, @n int = (SELECT COUNT(*) FROM @legs), @a int, @v decimal(19,2);
    WHILE @i <= @n
    BEGIN
        SELECT @a = account_id, @v = delta FROM @legs WHERE seq = @i;
        UPDATE dbo.account_balance
        SET balance = balance + @v, updated_at = SYSUTCDATETIME()
        WHERE account_id = @a;
        SET @i += 1;
    END

    UPDATE dbo.recon_chunk SET status = 'POSTED', updated_at = SYSUTCDATETIME()
    WHERE run_id = @run_id AND chunk_id = @chunk_id;
    COMMIT;
    RETURN 0;
END
GO

-- Naive control (incident 04): one posting per call, autocommit, no idempotency key.
-- The client marks the chunk posted afterwards with usp_mark_posted_naive.
CREATE OR ALTER PROCEDURE dbo.usp_post_break_naive
    @run_id int, @account_id int, @ext_ref char(16)
AS
BEGIN
    SET NOCOUNT ON; SET XACT_ABORT ON;
    DECLARE @contra int, @amt decimal(19,2);
    SELECT @contra = contra_account_id, @amt = delta FROM dbo.recon_break
    WHERE run_id = @run_id AND account_id = @account_id AND ext_ref = @ext_ref;
    BEGIN TRAN;
    INSERT dbo.gl_posting_naive (run_id, account_id, ext_ref, contra_account_id, amount)
    VALUES (@run_id, @account_id, @ext_ref, @contra, @amt);
    UPDATE dbo.account_balance SET balance = balance + @amt WHERE account_id = @account_id;
    UPDATE dbo.account_balance SET balance = balance - @amt WHERE account_id = @contra;
    COMMIT;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_mark_posted_naive @run_id int, @chunk_id int
AS
    UPDATE dbo.recon_chunk SET status = 'POSTED', updated_at = SYSUTCDATETIME()
    WHERE run_id = @run_id AND chunk_id = @chunk_id;
GO

CREATE OR ALTER PROCEDURE dbo.usp_end_run @run_id int
AS
BEGIN
    SET NOCOUNT ON;
    IF EXISTS (SELECT 1 FROM dbo.recon_chunk WHERE run_id = @run_id AND status <> 'POSTED')
        THROW 50002, 'run has unposted chunks', 1;
    UPDATE dbo.recon_run SET status = 'DONE', finished_at = SYSUTCDATETIME()
    WHERE run_id = @run_id AND status <> 'DONE';
END
GO

-- Invariants checked after every experiment.
CREATE OR ALTER PROCEDURE dbo.usp_verify @d date
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @run_id int = (SELECT run_id FROM dbo.recon_run WHERE business_date = @d);
    SELECT
      (SELECT COUNT(*) FROM dbo.recon_break WHERE run_id = @run_id)                        AS breaks,
      (SELECT COUNT(*) FROM dbo.gl_posting WHERE run_id = @run_id)                         AS postings,
      (SELECT COUNT(*) FROM dbo.gl_posting_naive WHERE run_id = @run_id)                   AS naive_postings,
      (SELECT COUNT(*) FROM (SELECT account_id, ext_ref FROM dbo.gl_posting_naive
                             WHERE run_id = @run_id GROUP BY account_id, ext_ref
                             HAVING COUNT(*) > 1) d)                                       AS naive_dup_breaks,
      (SELECT ISNULL(SUM(c - 1), 0) FROM (SELECT COUNT(*) c FROM dbo.gl_posting_naive
                             WHERE run_id = @run_id GROUP BY account_id, ext_ref) d)       AS naive_extra_postings,
      (SELECT COUNT(*) FROM dbo.recon_chunk WHERE run_id = @run_id AND status <> 'POSTED') AS unposted_chunks,
      -- every account's balance must equal opening + what its breaks imply (each break once)
      (SELECT COUNT(*) FROM dbo.account_balance ab
        LEFT JOIN (SELECT account_id, SUM(amt) amt FROM (
                       SELECT account_id, delta amt FROM dbo.recon_break WHERE run_id = @run_id
                       UNION ALL SELECT contra_account_id, -delta FROM dbo.recon_break WHERE run_id = @run_id) x
                   GROUP BY account_id) p ON p.account_id = ab.account_id
        WHERE ab.balance <> ab.opening_balance + ISNULL(p.amt, 0))                          AS balance_mismatch_accts,
      (SELECT SUM(balance) - SUM(opening_balance) FROM dbo.account_balance)                AS net_balance_drift;
END
GO
