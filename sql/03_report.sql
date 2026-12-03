-- The ops end-of-day balance report that collides with the batch (incident 03).
-- v1 ran under REPEATABLE READ and kept its transaction open while the client paged
-- through results (modelled with WAITFOR), holding S locks on every account_balance row.
SET NOCOUNT ON;
GO
CREATE OR ALTER PROCEDURE dbo.usp_eod_balance_report @isolation varchar(20) = 'REPEATABLE READ', @hold_s int = 20
AS
BEGIN
    SET NOCOUNT ON;
    IF @isolation = 'SNAPSHOT' SET TRANSACTION ISOLATION LEVEL SNAPSHOT;
    ELSE SET TRANSACTION ISOLATION LEVEL REPEATABLE READ;
    DECLARE @delay char(8) = CONVERT(char(8), DATEADD(second, @hold_s, 0), 108);
    BEGIN TRAN;
        SELECT COUNT(*) AS accounts, SUM(balance) AS total_balance FROM dbo.account_balance;
        WAITFOR DELAY @delay;          -- client still paging; transaction (and locks) open
    COMMIT;
END
GO
