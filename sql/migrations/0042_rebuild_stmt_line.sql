-- Migration 0042 (the staged mistake for incident 01): stmt_line was rebuilt to change its
-- clustered key/storage and the script re-created only the PK. The secondary index the
-- nightly match depends on was not re-created.
DROP INDEX IF EXISTS IX_stmt_date_acct_ref ON dbo.stmt_line;
