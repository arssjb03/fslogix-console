#!/usr/bin/env bash
# PowerShell 7.6 comes from the .NET 10 SDK image: the same version the Function App uses.
# Runs the schema tests and the collector tests in containers. Needs Docker and Python 3. Nothing touches Azure.
set -euo pipefail
cd "$(dirname "$0")/.."
PW="Tst-$(openssl rand -hex 12)"
cleanup() { docker rm -f fslx-sql fslx-kusto >/dev/null 2>&1 || true; [ -n "${MOCK_PID:-}" ] && kill "$MOCK_PID" 2>/dev/null || true; }
trap cleanup EXIT; cleanup
docker run -d --name fslx-sql --network host -e ACCEPT_EULA=Y -e MSSQL_SA_PASSWORD="$PW" -e MSSQL_MEMORY_LIMIT_MB=2048 -v "$PWD/sql:/sql:ro" mcr.microsoft.com/mssql/server:2022-latest >/dev/null
docker run -d --name fslx-kusto --network host -m 3g -e ACCEPT_EULA=Y mcr.microsoft.com/azuredataexplorer/kustainer-linux:latest >/dev/null
sql() { docker exec fslx-sql /opt/mssql-tools18/bin/sqlcmd -C -S localhost -U sa -P "$PW" -b -I -W "$@"; }
for _ in $(seq 60); do sql -Q "select 1" >/dev/null 2>&1 && break; sleep 2; done
for _ in $(seq 60); do curl -sf -X POST -H 'Content-Type: application/json' -d '{"csl":".show cluster"}' http://localhost:8080/v1/rest/mgmt >/dev/null && break; sleep 2; done

echo "== schema"
sql -Q "create database fslx_schema"; sql -d fslx_schema -i /sql/01-schema.sql >/dev/null
sql -d fslx_schema -i /sql/test-schema.sql | tee /tmp/schema.out | grep -E '^(PASS|FAIL)'
! grep -q '^FAIL' /tmp/schema.out

echo "== collectors"
sql -Q "create database fslx"; sql -d fslx -i /sql/01-schema.sql >/dev/null
python3 tests/mock_azure.py & MOCK_PID=$!
docker run --rm --network host -v "$PWD:/repo:ro" -e MOCK=http://localhost:8099 \
  -e FSLX_SQL_CONNECTION="Server=localhost;Database=fslx;User Id=sa;Password=$PW;TrustServerCertificate=True" \
  -e IDENTITY_ENDPOINT=http://localhost:8099/token -e IDENTITY_HEADER=x -e FSLX_MI_CLIENT_ID=x -e FSLX_LAW_WORKSPACE_ID=w \
  -e FSLX_ENDPOINT_FILES='http://localhost:8099/files/{0}' -e FSLX_ENDPOINT_ARM=http://localhost:8099 -e FSLX_ENDPOINT_LOGS=http://localhost:8099 -e FSLX_ENDPOINT_GRAPH=http://localhost:8099 \
  -e FSLX_VDA_SCOPES='["/subscriptions/x"]' -e FSLX_INVENTORY_HOURS='{}' -e FSLX_INVENTORY_NOW=1 \
  mcr.microsoft.com/dotnet/sdk:10.0 pwsh -NoProfile -File /repo/tests/collectors.tests.ps1
