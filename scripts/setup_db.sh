#!/usr/bin/env bash
# Create the recon database, schema, procs, and seed one business date.
#   TXNS=1000000 scripts/setup_db.sh
set -euo pipefail
source "$(dirname "$0")/env.sh"
TXNS="${TXNS:-1000000}"
"$SQLCMD" "${SQLCMD_CONN[@]}" -b -Q "IF DB_ID('$RECON_DB') IS NULL CREATE DATABASE [$RECON_DB];"
q "ALTER DATABASE [$RECON_DB] SET RECOVERY SIMPLE; ALTER DATABASE [$RECON_DB] SET AUTO_CLOSE OFF;"
qf "$ROOT/sql/01_schema.sql"
qf "$ROOT/sql/02_procs.sql"
qf "$ROOT/sql/03_report.sql"
t0=$(now_ms)
q "EXEC dbo.usp_seed @d='$RECON_DATE', @txns=$TXNS;"
echo "seeded $TXNS ledger txns for $RECON_DATE in $(( $(now_ms) - t0 )) ms"
q "SELECT 'ledger rows', COUNT(*) FROM dbo.ledger_txn UNION ALL SELECT 'stmt rows', COUNT(*) FROM dbo.stmt_line UNION ALL SELECT 'stmt rows for run date', COUNT(*) FROM dbo.stmt_line WHERE business_date = '$RECON_DATE';"
