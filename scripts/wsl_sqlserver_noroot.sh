#!/usr/bin/env bash
# Local dev only: SQL Server 2022 for Linux + ODBC 18 + sqlcmd, unpacked into ~/br-deps
# without root (dev box: WSL with no sudo, no Docker). CI uses the official Docker image.
#   scripts/wsl_sqlserver_noroot.sh install | start | stop | env
set -euo pipefail
DEPS="$HOME/br-deps"
R="$DEPS/root"
MS=https://packages.microsoft.com

case "${1:-}" in
install)
  mkdir -p "$DEPS/debs" "$R" && cd "$DEPS/debs"
  apt-get download libc++1 libc++abi1 libc++1-18 libc++abi1-18 libunwind-18 \
      libsss-nss-idmap0 unixodbc-dev unixodbc odbcinst 2>/dev/null || true
  pkg() {  # pkg <repo-path> <name>: newest .deb of <name> from a Microsoft repo
    local f
    f=$(curl -fsSL "$MS/$1/binary-amd64/Packages.gz" | gunzip |
        awk -v n="$2" '$1=="Package:"{p=($2==n)} p&&$1=="Filename:"{f=$2} END{print f}')
    curl -fsSLO "$MS/${1%%/dists/*}/$f"
  }
  pkg ubuntu/22.04/mssql-server-2022/dists/jammy/main mssql-server
  pkg ubuntu/24.04/prod/dists/noble/main msodbcsql18
  pkg ubuntu/24.04/prod/dists/noble/main mssql-tools18
  # sqlservr 2022 is built for jammy: it links liblber/libldap 2.5 (noble ships 2.6)
  f=$(curl -fsSL http://archive.ubuntu.com/ubuntu/dists/jammy-updates/main/binary-amd64/Packages.gz |
      gunzip | awk '$1=="Package:"{p=($2=="libldap-2.5-0")} p&&$1=="Filename:"{f=$2} END{print f}')
  curl -fsSLO "http://archive.ubuntu.com/ubuntu/$f"
  for d in *.deb; do dpkg-deb -x "$d" "$R"; done
  ;;
env)
  # source <(scripts/wsl_sqlserver_noroot.sh env)
  cat <<EOF
export LD_LIBRARY_PATH="$R/usr/lib/x86_64-linux-gnu:$R/opt/microsoft/msodbcsql18/lib64:\${LD_LIBRARY_PATH:-}"
export PATH="$R/opt/mssql-tools18/bin:$R/usr/bin:\$PATH"
export ODBCSYSINI="$DEPS/odbc"
export CPATH="$R/usr/include:$R/usr/include/x86_64-linux-gnu:\${CPATH:-}"
export LIBRARY_PATH="$R/usr/lib/x86_64-linux-gnu:\${LIBRARY_PATH:-}"
EOF
  mkdir -p "$DEPS/odbc"
  lib=$(ls "$R"/opt/microsoft/msodbcsql18/lib64/libmsodbcsql-18*.so* | head -1)
  printf '[ODBC Driver 18 for SQL Server]\nDescription=Microsoft ODBC Driver 18\nDriver=%s\nUsageCount=1\n' "$lib" \
    > "$DEPS/odbc/odbcinst.ini"
  : > "$DEPS/odbc/odbc.ini"
  ;;
start)
  # sqlservr hard-codes /var/opt/mssql. An unprivileged user+mount namespace (unshare -rm)
  # bind-mounts ~/br-deps/varopt over /var/opt -- no root, no proot, no syscall overhead.
  mkdir -p "$DEPS/varopt/mssql"
  cat > "$DEPS/run_sqlservr.sh" <<EOS
mount --bind "$DEPS/varopt" /var/opt || exit 1
export LD_LIBRARY_PATH="$R/usr/lib/x86_64-linux-gnu:$R/opt/mssql/lib"
export ACCEPT_EULA=Y MSSQL_PID=Developer MSSQL_SA_PASSWORD="${MSSQL_SA_PASSWORD:-Recon_Pass_123}"
export MSSQL_MEMORY_LIMIT_MB=2048 HOME=/var/opt/mssql
cd /var/opt/mssql && exec "$R/opt/mssql/bin/sqlservr"
EOS
  if LD_LIBRARY_PATH="$R/usr/lib/x86_64-linux-gnu:$R/opt/mssql/lib" ldd "$R/opt/mssql/bin/sqlservr" | grep "not found"; then
    echo "missing libs" >&2; exit 1; fi
  if [ "${2:-}" = fg ]; then exec unshare -rm sh "$DEPS/run_sqlservr.sh" > "$DEPS/sqlservr.out" 2>&1; fi
  nohup unshare -rm sh "$DEPS/run_sqlservr.sh" > "$DEPS/sqlservr.out" 2>&1 &
  echo $! > "$DEPS/sqlservr.pid"
  echo "started pid $(cat "$DEPS/sqlservr.pid"); log: $DEPS/sqlservr.out"
  ;;
stop)
  pkill -f "$R/opt/mssql/bin/sqlservr" || true
  ;;
*) echo "usage: $0 install|start [fg]|stop|env"; exit 64 ;;
esac
