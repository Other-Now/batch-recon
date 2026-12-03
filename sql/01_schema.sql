-- batch-recon schema. Run against database [recon] (scripts/setup_db.sh creates it).
-- Domain: nightly reconciliation of the internal ledger against the bank/custodian
-- statement for one business date. Breaks are corrected with double-entry postings.
SET NOCOUNT ON;

IF OBJECT_ID('dbo.gl_posting_naive') IS NOT NULL DROP TABLE dbo.gl_posting_naive;
IF OBJECT_ID('dbo.gl_posting')       IS NOT NULL DROP TABLE dbo.gl_posting;
IF OBJECT_ID('dbo.recon_break')      IS NOT NULL DROP TABLE dbo.recon_break;
IF OBJECT_ID('dbo.recon_chunk')      IS NOT NULL DROP TABLE dbo.recon_chunk;
IF OBJECT_ID('dbo.recon_run')        IS NOT NULL DROP TABLE dbo.recon_run;
IF OBJECT_ID('dbo.stmt_line')        IS NOT NULL DROP TABLE dbo.stmt_line;
IF OBJECT_ID('dbo.ledger_txn')       IS NOT NULL DROP TABLE dbo.ledger_txn;
IF OBJECT_ID('dbo.account_balance')  IS NOT NULL DROP TABLE dbo.account_balance;
GO

-- Accounts 1..@house are "house" accounts (suspense, fees, nostro...). Account 1 is suspense.
CREATE TABLE dbo.account_balance (
    account_id      int            NOT NULL CONSTRAINT PK_account_balance PRIMARY KEY,
    is_house        bit            NOT NULL,
    opening_balance decimal(19,2)  NOT NULL,
    balance         decimal(19,2)  NOT NULL,
    updated_at      datetime2(3)   NULL
);

-- Internal ledger: every txn moves money between account_id and a house contra account.
CREATE TABLE dbo.ledger_txn (
    txn_id            bigint IDENTITY NOT NULL CONSTRAINT PK_ledger_txn PRIMARY KEY,
    business_date     date          NOT NULL,
    account_id        int           NOT NULL,
    contra_account_id int           NOT NULL,
    ext_ref           char(16)      NOT NULL,
    amount            decimal(19,2) NOT NULL
);
CREATE INDEX IX_ledger_date_acct ON dbo.ledger_txn (business_date, account_id, ext_ref)
    INCLUDE (amount, contra_account_id);

-- External statement (bank / custodian file, already loaded).
CREATE TABLE dbo.stmt_line (
    line_id       bigint IDENTITY NOT NULL CONSTRAINT PK_stmt_line PRIMARY KEY,
    business_date date          NOT NULL,
    account_id    int           NOT NULL,
    ext_ref       char(16)      NOT NULL,
    amount        decimal(19,2) NOT NULL
);
-- This is the index that "migration 0042" loses (incidents/01_missing_index.sh).
CREATE INDEX IX_stmt_date_acct_ref ON dbo.stmt_line (business_date, account_id, ext_ref)
    INCLUDE (amount);

CREATE TABLE dbo.recon_run (
    run_id         int IDENTITY NOT NULL CONSTRAINT PK_recon_run PRIMARY KEY,
    business_date  date         NOT NULL CONSTRAINT UQ_recon_run_date UNIQUE,
    chunk_accounts int          NOT NULL,
    status         varchar(10)  NOT NULL,          -- RUNNING / DONE
    started_at     datetime2(3) NOT NULL,
    finished_at    datetime2(3) NULL
);

-- Unit of work and of restart. PENDING -> MATCHED -> POSTED.
CREATE TABLE dbo.recon_chunk (
    run_id      int          NOT NULL,
    chunk_id    int          NOT NULL,
    acct_lo     int          NOT NULL,
    acct_hi     int          NOT NULL,
    status      varchar(10)  NOT NULL,
    breaks      int          NULL,
    attempts    int          NOT NULL CONSTRAINT DF_chunk_attempts DEFAULT 0,
    updated_at  datetime2(3) NULL,
    CONSTRAINT PK_recon_chunk PRIMARY KEY (run_id, chunk_id)
);

CREATE TABLE dbo.recon_break (
    run_id            int           NOT NULL,
    chunk_id          int           NOT NULL,
    account_id        int           NOT NULL,
    ext_ref           char(16)      NOT NULL,
    contra_account_id int           NOT NULL,
    break_type        varchar(20)   NOT NULL,  -- MISSING_IN_STMT / MISSING_IN_LEDGER / AMOUNT
    ledger_amount     decimal(19,2) NULL,
    stmt_amount       decimal(19,2) NULL,
    delta             decimal(19,2) NOT NULL,  -- stmt - ledger: what we post to account_id
    CONSTRAINT PK_recon_break PRIMARY KEY (run_id, chunk_id, account_id, ext_ref)
);

-- Correcting postings. The UNIQUE key is the idempotency guard: one posting per break.
CREATE TABLE dbo.gl_posting (
    posting_id        bigint IDENTITY NOT NULL CONSTRAINT PK_gl_posting PRIMARY KEY,
    run_id            int           NOT NULL,
    account_id        int           NOT NULL,
    ext_ref           char(16)      NOT NULL,
    contra_account_id int           NOT NULL,
    amount            decimal(19,2) NOT NULL,
    posted_at         datetime2(3)  NOT NULL CONSTRAINT DF_gl_posting_at DEFAULT SYSUTCDATETIME(),
    CONSTRAINT UQ_gl_posting_break UNIQUE (run_id, account_id, ext_ref)
);

-- Same shape, no unique key: used only by the --post-mode naive control in incident 04.
CREATE TABLE dbo.gl_posting_naive (
    posting_id        bigint IDENTITY NOT NULL CONSTRAINT PK_gl_posting_naive PRIMARY KEY,
    run_id            int           NOT NULL,
    account_id        int           NOT NULL,
    ext_ref           char(16)      NOT NULL,
    contra_account_id int           NOT NULL,
    amount            decimal(19,2) NOT NULL,
    posted_at         datetime2(3)  NOT NULL DEFAULT SYSUTCDATETIME()
);
GO
