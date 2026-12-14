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

# Refuse to start on a port something else already holds: it could answer our readiness check by mistake.
# This runs before any database work, so a refused start never changes passwords on a shared database.
for port in "$ingest_port" "$mcp_port"; do
  if (exec 3<>"/dev/tcp/$host/$port") 2>/dev/null; then
    echo "port $port on $host is already in use (an earlier dev-up still running?)" >&2
    exit 1
  fi
done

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
fresh_env=0
if [ ! -f "$env_file" ]; then
  fresh_env=1
  rm -f "$env_file.logins-done"  # new passwords are coming, so any earlier "done" marker is stale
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
# All migrations run in ONE transaction, so an interrupted first run leaves nothing behind and the "health
# schema exists" check below can only mean "fully migrated". The logins are (re)set only when the schema is new,
# the secrets file is new, the roles are not both login-enabled, or no earlier run finished the password step
# (a marker file is written after it commits); otherwise they are left alone, because the roles are shared by the whole Postgres cluster.
logins_done="$env_file.logins-done"  # written only after the password transaction commits
set_logins=$fresh_env
[ -f "$logins_done" ] || set_logins=1
if [ "$(psql "$ADMIN_DB_URL" -X -At -c "select to_regnamespace('health') is not null")" = f ]; then
  rm -f "$logins_done"  # a new database has none of our passwords yet, even if an earlier run left a marker
  args=()
  for f in supabase/migrations/*.sql; do args+=(-f "$f"); done
  psql "$ADMIN_DB_URL" -X -q -v ON_ERROR_STOP=1 --single-transaction "${args[@]}" >/dev/null
  echo "migrations applied"
  set_logins=1
fi
if [ "$(psql "$ADMIN_DB_URL" -X -At -c "select count(*) from pg_roles where rolcanlogin and rolname in ('ingest_writer','mcp_reader')")" != 2 ]; then
  set_logins=1
fi
if [ "$set_logins" = 1 ]; then
  psql "$ADMIN_DB_URL" -X -q -v ON_ERROR_STOP=1 --single-transaction -v ingest_pw="$INGEST_DB_PW" \
    -v mcp_pw="$MCP_DB_PW" -f supabase/setup_logins.sql >/dev/null
  touch "$logins_done"
fi

# Same server and database as ADMIN_DB_URL, but logging in as the two least-privilege roles. Any owner login
# written in the query string (?user=...&password=...) is dropped, since libpq would prefer it over ours.
swap_user() { python3 -c '
import sys
from urllib.parse import quote, unquote, urlsplit, urlunsplit
u = urlsplit(sys.argv[1])
host = u.hostname or ""
if ":" in host:  # an IPv6 literal needs its brackets back
    host = f"[{host}]"
password = quote(sys.argv[3], safe="")
netloc = f"{sys.argv[2]}:{password}@{host}" + (f":{u.port}" if u.port else "")
# Keep every other parameter byte for byte: libpq reads %20 as a space but a "+" literally.
query = "&".join(p for p in u.query.split("&") if p and unquote(p.split("=", 1)[0]) not in ("user", "password"))
print(urlunsplit((u.scheme, netloc, u.path, query, u.fragment)))' "$ADMIN_DB_URL" "$1" "$2"; }
INGEST_DB_URL="$(swap_user ingest_writer "$INGEST_DB_PW")"
MCP_DB_URL="$(swap_user mcp_reader "$MCP_DB_PW")"
export USER_TZ="${USER_TZ:-Asia/Kolkata}"

# 4. Services -------------------------------------------------------------------------------------------------
# Each service gets only its own token and database login, never the other's or the owner's.
# Job control gives each service its own process group, so cleanup also stops uvicorn behind `uv run`.
set -m
pids=()
cleanup() {
  for pid in ${pids[@]+"${pids[@]}"}; do kill -- "-$pid" 2>/dev/null || kill "$pid" 2>/dev/null || true; done
}
trap cleanup EXIT INT TERM

env -u ADMIN_DB_URL -u MCP_TOKEN -u MCP_DB_URL -u INGEST_DB_PW -u MCP_DB_PW INGEST_DB_URL="$INGEST_DB_URL" \
  uv run uvicorn apps.ingest.index:app --host "$host" --port "$ingest_port" --log-level warning &
pids+=($!)
env -u ADMIN_DB_URL -u INGEST_TOKEN -u INGEST_DB_URL -u INGEST_DB_PW -u MCP_DB_PW MCP_DB_URL="$MCP_DB_URL" \
  uv run uvicorn apps.mcp.index:app --host "$host" --port "$mcp_port" --log-level warning &
pids+=($!)

# Ready means the expected answer from OUR process: ingest answers /health with 200, and the MCP server answers
# 401 to a request without a token (it has no /health route). If a child exits (for example because another
# program already holds its port), stop instead of trusting whatever answers there.
all_alive() { # every launched service must still be running, not just the one being waited for
  for pid in "${pids[@]}"; do
    kill -0 "$pid" 2>/dev/null || { echo "a service exited during startup; is a port already in use?" >&2; return 1; }
  done
}
wait_for() { # wait_for <url> <expected-status>
  for _ in $(seq 1 30); do
    all_alive || exit 1
    [ "$(curl -s -o /dev/null -w '%{http_code}' "$1")" = "$2" ] && return 0
    sleep 1
  done
  echo "service did not start: $1" >&2
  exit 1
}
wait_for "http://$host:$ingest_port/health" 200
wait_for "http://$host:$mcp_port/mcp" 401
all_alive || exit 1

if [ "$smoke" = 1 ]; then
  INGEST_URL="http://$host:$ingest_port" MCP_URL="http://$host:$mcp_port/mcp" \
    INGEST_TOKEN="$INGEST_TOKEN" MCP_TOKEN="$MCP_TOKEN" scripts/smoke.sh
fi

all_alive || exit 1  # again after the smoke test: a service may have died while it ran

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
