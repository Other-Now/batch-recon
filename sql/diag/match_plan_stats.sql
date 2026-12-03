-- How the match proc is doing, from the plan cache, plus the plan shape it is using.
SET NOCOUNT ON;
SELECT OBJECT_NAME(ps.object_id)                       AS proc_name,
       ps.execution_count                              AS execs,
       ps.total_elapsed_time / ps.execution_count / 1000 AS avg_elapsed_ms,
       ps.total_logical_reads / ps.execution_count     AS avg_logical_reads
FROM sys.dm_exec_procedure_stats ps
WHERE ps.database_id = DB_ID() AND OBJECT_NAME(ps.object_id) IN ('usp_match_chunk', 'usp_post_chunk');

-- Access path chosen for stmt_line inside usp_match_chunk
WITH XMLNAMESPACES (DEFAULT 'http://schemas.microsoft.com/sqlserver/2004/07/showplan')
SELECT DISTINCT
       op.value('@PhysicalOp', 'varchar(40)')                    AS physical_op,
       op.value('(.//Object/@Table)[1]', 'varchar(40)')          AS tbl,
       op.value('(.//Object/@Index)[1]', 'varchar(60)')          AS idx,
       op.value('@EstimateRows', 'float')                        AS est_rows
FROM sys.dm_exec_procedure_stats ps
CROSS APPLY sys.dm_exec_query_plan(ps.plan_handle) qp
CROSS APPLY qp.query_plan.nodes('//RelOp') n(op)
WHERE ps.database_id = DB_ID() AND OBJECT_NAME(ps.object_id) = 'usp_match_chunk'
  AND op.value('@PhysicalOp', 'varchar(40)') IN ('Index Seek', 'Index Scan', 'Clustered Index Scan',
                                                 'Clustered Index Seek', 'Hash Match', 'Merge Join',
                                                 'Nested Loops')
  AND (op.value('(.//Object/@Table)[1]', 'varchar(40)') = '[stmt_line]'
       OR op.value('@PhysicalOp', 'varchar(40)') IN ('Hash Match', 'Merge Join', 'Nested Loops'));

-- What the optimizer itself asked for while the index was missing
SELECT d.equality_columns, d.inequality_columns, d.included_columns,
       CAST(s.avg_user_impact AS int) AS avg_impact_pct, s.user_seeks
FROM sys.dm_db_missing_index_details d
JOIN sys.dm_db_missing_index_groups g ON g.index_handle = d.index_handle
JOIN sys.dm_db_missing_index_group_stats s ON s.group_handle = g.index_group_handle
WHERE d.database_id = DB_ID() AND d.statement LIKE '%stmt_line%';
