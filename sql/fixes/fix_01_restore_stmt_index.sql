-- Fix for incident 01: the index the match plan needs (key matches the join + range
-- predicate: business_date =, account_id BETWEEN, ext_ref =; amount covered).
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_stmt_date_acct_ref')
    CREATE INDEX IX_stmt_date_acct_ref ON dbo.stmt_line (business_date, account_id, ext_ref)
        INCLUDE (amount);
