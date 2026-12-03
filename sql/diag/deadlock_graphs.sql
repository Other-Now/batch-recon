-- Deadlock reports captured by the always-on system_health Extended Events session.
-- $(SINCE) is a UTC timestamp passed by incidents/02_deadlock.sh.
SET NOCOUNT ON;
-- the reader wants an absolute path on Linux: take it from the live session target
DECLARE @xel nvarchar(400) = (
    SELECT CAST(t.target_data AS xml).value('(EventFileTarget/File/@name)[1]', 'nvarchar(400)')
    FROM sys.dm_xe_session_targets t
    JOIN sys.dm_xe_sessions s ON s.address = t.event_session_address
    WHERE s.name = 'system_health' AND t.target_name = 'event_file');
SET @xel = LEFT(@xel, CHARINDEX('system_health', @xel) - 1) + 'system_health*.xel';

-- Materialise first: a timestamp_utc predicate written straight against the reader
-- returned 0 rows here (it is pushed down into the file reader) while the events existed.
SELECT f.timestamp_utc AS ts, CAST(f.event_data AS xml) AS x
INTO #dl
FROM sys.fn_xe_file_target_read_file(@xel, NULL, NULL, NULL) f
WHERE f.object_name = 'xml_deadlock_report';
DELETE #dl WHERE ts <= CONVERT(datetime2, '$(SINCE)', 126);

SELECT COUNT(*) AS deadlock_reports FROM #dl;

-- one graph, flattened: each process, what it waited on and its statement
;WITH g AS (SELECT TOP (1) x FROM #dl ORDER BY ts DESC)
SELECT p.value('@id', 'varchar(20)')                                  AS process,
       CASE WHEN p.value('@id','varchar(20)') = g.x.value('(//victim-list/victimProcess/@id)[1]','varchar(20)')
            THEN 'VICTIM' ELSE '' END                                 AS victim,
       p.value('@waitresource', 'varchar(60)')                        AS wait_resource,
       p.value('@lockMode', 'varchar(10)')                            AS lock_mode,
       LTRIM(LEFT(REPLACE(REPLACE(p.value('(executionStack/frame)[1]', 'varchar(300)'), CHAR(10), ' '), CHAR(13), ' '), 110)) AS statement
FROM g CROSS APPLY g.x.nodes('//process-list/process') n(p);

-- resource side: which rows, who owns, who waits
;WITH g AS (SELECT TOP (1) x FROM #dl ORDER BY ts DESC)
SELECT r.value('local-name(.)', 'varchar(20)')                         AS resource,
       r.value('@objectname', 'varchar(60)')                           AS object,
       r.value('@indexname', 'varchar(40)')                            AS idx,
       r.value('(owner-list/owner/@id)[1]', 'varchar(20)')             AS owner,
       r.value('(owner-list/owner/@mode)[1]', 'varchar(5)')            AS owner_mode,
       r.value('(waiter-list/waiter/@id)[1]', 'varchar(20)')           AS waiter,
       r.value('(waiter-list/waiter/@mode)[1]', 'varchar(5)')          AS waiter_mode
FROM g CROSS APPLY g.x.nodes('//resource-list/*') n(r);
