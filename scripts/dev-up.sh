#!/usr/bin/env bash
# Run the whole backend on this machine: Postgres, migrations, the ingest service (8101) and the MCP
# server (8102). For trying the app and the Claude connector before deploying anything.
#
#   scripts/dev-up.sh            # start everything and print the URLs and tokens
#   scripts/dev-up.sh --smoke    # also write the invented fixture rows and check both services
#
# Postgres: uses ADMIN_DB_URL if you set it (any empty Postgres 15+ database, as the owner); otherwise starts
# a Docker container named kaya-pg on port 54329. Tokens and database passwords are generated once and kept in
# .env.local-dev (git-ignored), so a restart reuses them and the phone app keeps working.
# Stop with Ctrl-C. Delete the database with: docker rm -f kaya-pg
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
env_file=".env.local-dev"
host="${HOST:-127.0.0.1}"
ingest_port="${INGEST_PORT:-8101}"
mcp_port="${MCP_PORT:-8102}"
smoke=0
[ "${1:-}" = "--smoke" ] && smoke=1

need() { command -v "$1" >/dev/null || { echo "missing: $1 ($2)" >&2; exit 1; }; }
need psql "install the PostgreSQL client tools, e.g. brew install libpq"
need uv "https://docs.astral.sh/uv/"
need curl "needed for the health checks"

# 1. Database -----------------------------------------------------------------------------------------------
if [ -z "${ADMIN_DB_URL:-}" ]; then
  need docker "or set ADMIN_DB_URL to your own Postgres"
  if ! docker inspect kaya-pg >/dev/null 2>&1; then
    docker run -d --name kaya-pg -e POSTGRES_PASSWORD=dev -p 127.0.0.1:54329:5432 postgres:17 >/dev/null
  else
    docker start kaya-pg >/dev/null
  fi
  ADMIN_DB_URL="postgresql://postgres:dev@127.0.0.1:54329/postgres"
fi
for _ in $(seq 1 30); do
  psql "$ADMIN_DB_URL" -X -q -c 'select 1' >/dev/null 2>&1 && break
  sleep 1
done
psql "$ADMIN_DB_URL" -X -q -c 'select 1' >/dev/null || { echo "cannot reach the database" >&2; exit 1; }

# 2. Secrets, generated once ----------------------------------------------------------------------------------
if [ ! -f "$env_file" ]; then
  umask 077
  {
    echo "INGEST_TOKEN=$(scripts/new-token.sh)"
    echo "MCP_TOKEN=$(scripts/new-token.sh)"
    echo "INGEST_DB_PW=$(scripts/new-token.sh)"
    echo "MCP_DB_PW=$(scripts/new-token.sh)"
  } >"$env_file"
fi
set -a
# shellcheck disable=SC1090
. "./$env_file"
set +a

# 3. Migrations and logins, only on a fresh database ----------------------------------------------------------
if [ "$(psql "$ADMIN_DB_URL" -X -At -c "select to_regnamespace('health') is not null")" = f ]; then
  for f in supabase/migrations/*.sql; do psql "$ADMIN_DB_URL" -X -q -v ON_ERROR_STOP=1 -f "$f" >/dev/null; done
  echo "migrations applied"
fi
psql "$ADMIN_DB_URL" -X -q -v ON_ERROR_STOP=1 -v ingest_pw="$INGEST_DB_PW" -v mcp_pw="$MCP_DB_PW" \
  -f supabase/setup_logins.sql >/dev/null

# Same server and database as ADMIN_DB_URL, but logging in as the two least-privilege roles.
swap_user() { python3 -c '
import sys
from urllib.parse import urlsplit, urlunsplit, quote
u = urlsplit(sys.argv[1])
password = quote(sys.argv[3], safe="")
netloc = f"{sys.argv[2]}:{password}@{u.hostname}" + (f":{u.port}" if u.port else "")
print(urlunsplit((u.scheme, netloc, u.path, u.query, u.fragment)))' "$ADMIN_DB_URL" "$1" "$2"; }
export INGEST_DB_URL MCP_DB_URL
INGEST_DB_URL="$(swap_user ingest_writer "$INGEST_DB_PW")"
MCP_DB_URL="$(swap_user mcp_reader "$MCP_DB_PW")"
export USER_TZ="${USER_TZ:-Asia/Kolkata}"

# 4. Services -------------------------------------------------------------------------------------------------
pids=()
cleanup() { [ ${#pids[@]} -gt 0 ] && kill "${pids[@]}" 2>/dev/null || true; }
trap cleanup EXIT INT TERM

uv run uvicorn apps.ingest.index:app --host "$host" --port "$ingest_port" --log-level warning &
pids+=($!)
uv run uvicorn apps.mcp.index:app --host "$host" --port "$mcp_port" --log-level warning &
pids+=($!)

# The MCP server has no /health route and answers 401 without a token: any HTTP answer means it is up.
for url in "http://$host:$ingest_port/health" "http://$host:$mcp_port/mcp"; do
  up=0
  for _ in $(seq 1 30); do
    if [ "$(curl -s -o /dev/null -w '%{http_code}' "$url")" != 000 ]; then up=1; break; fi
    sleep 1
  done
  [ "$up" = 1 ] || { echo "service did not start: $url" >&2; exit 1; }
done

if [ "$smoke" = 1 ]; then
  INGEST_URL="http://$host:$ingest_port" MCP_URL="http://$host:$mcp_port/mcp" \
    INGEST_TOKEN="$INGEST_TOKEN" MCP_TOKEN="$MCP_TOKEN" scripts/smoke.sh
fi

cat <<MSG

Kaya is running.
  ingest  http://$host:$ingest_port      (POST /v1/batches, GET /health)
  mcp     http://$host:$mcp_port/mcp
  tokens  in $env_file  (INGEST_TOKEN goes in the phone app, MCP_TOKEN in the Claude connector)

Phone or Claude need an HTTPS address. Open a tunnel per service in another terminal, for example:
  cloudflared tunnel --url http://$host:$ingest_port
  cloudflared tunnel --url http://$host:$mcp_port
Press Ctrl-C to stop.
MSG
wait
