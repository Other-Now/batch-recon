-- Fix for incident 03: readers use row versions instead of shared locks.
-- The report switches to SNAPSHOT (same consistent point-in-time view it wanted from
-- REPEATABLE READ, no S locks). ALLOW_SNAPSHOT_ISOLATION must be on for the database.
ALTER DATABASE CURRENT SET ALLOW_SNAPSHOT_ISOLATION ON;
