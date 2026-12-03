# Sourced by every script. Linux only: SQL Server 2022 Developer in Docker (CI) or
# unpacked in WSL without root (scripts/wsl_sqlserver_noroot.sh). Export to override.
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [ -f "$HOME/br-deps/odbc/odbcinst.ini" ] || [ -d "$HOME/br-deps/root" ]; then
  source <(bash "$ROOT/scripts/wsl_sqlserver_noroot.sh" env)
fi
RECON_DB="${RECON_DB:-recon}"
RECON_DATE="${RECON_DATE:-2026-12-01}"
MSSQL_SA_PASSWORD="${MSSQL_SA_PASSWORD:-Recon_Pass_123}"
SQLCMD="${SQLCMD:-$(command -v sqlcmd || echo /opt/mssql-tools18/bin/sqlcmd)}"
SQLCMD_CONN=(-S localhost -U sa -P "$MSSQL_SA_PASSWORD" -C)
# (built in two steps: a "}" inside ${VAR:-...} would end the expansion early)
_default_conn="Driver={ODBC Driver 18 for SQL Server};Server=localhost;Database=$RECON_DB;UID=sa;PWD=$MSSQL_SA_PASSWORD;TrustServerCertificate=yes"
export RECON_CONN="${RECON_CONN:-$_default_conn}"
BIN="${BIN:-$ROOT/build/recon_batch}"
LOG_DIR="${LOG_DIR:-$ROOT/logs}"
RES_DIR="${RES_DIR:-$ROOT/results}"
mkdir -p "$LOG_DIR" "$RES_DIR"

# q "<T-SQL>"  -> run in the recon db, terse output, fail on error
q()  { "$SQLCMD" "${SQLCMD_CONN[@]}" -d "$RECON_DB" -I -b -h -1 -W -Q "SET NOCOUNT ON; $1"; }
# qf file.sql [-v VAR=val ...] -> run a script file in the recon db
qf() { local f="$1"; shift; "$SQLCMD" "${SQLCMD_CONN[@]}" -d "$RECON_DB" -I -b -W -i "$f" "$@"; }
now_ms() { date +%s%3N; }
