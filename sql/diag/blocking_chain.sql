-- Who is blocked, by whom, on what (run while the batch looks "stuck").
-- Sybase ASE equivalent: sp_who / sp_lock / master..sysprocesses.blocked.
SET NOCOUNT ON;
SELECT r.session_id                          AS blocked_spid,
       r.blocking_session_id                 AS blocker_spid,
       r.wait_type,
       r.wait_time                           AS wait_ms,
       r.wait_resource,
       OBJECT_NAME(st.objectid, st.dbid)     AS blocked_proc,
       bs.program_name                       AS blocker_program,
       bt.transaction_isolation_level        AS blocker_iso,   -- 3 = REPEATABLE READ
       LEFT(ib.event_info, 80)               AS blocker_input
FROM sys.dm_exec_requests r
CROSS APPLY sys.dm_exec_sql_text(r.sql_handle) st
JOIN sys.dm_exec_sessions bs ON bs.session_id = r.blocking_session_id
LEFT JOIN sys.dm_exec_sessions bt ON bt.session_id = r.blocking_session_id
OUTER APPLY sys.dm_exec_input_buffer(r.blocking_session_id, NULL) ib
WHERE r.blocking_session_id <> 0
ORDER BY r.wait_time DESC;

SELECT request_session_id AS spid, resource_type, request_mode, request_status, COUNT(*) AS locks
FROM sys.dm_tran_locks
WHERE resource_database_id = DB_ID() AND resource_type IN ('KEY', 'PAGE', 'OBJECT')
GROUP BY request_session_id, resource_type, request_mode, request_status
ORDER BY spid, locks DESC;
