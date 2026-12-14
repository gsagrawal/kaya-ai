#!/usr/bin/env bash
# Run the database tests on a throwaway local Postgres, without Docker or the Supabase CLI.
# Needs Postgres server binaries (initdb, pg_ctl) on PATH or in /usr/lib/postgresql/*/bin.
# Mirrors `supabase db reset`: empty database, migrations in order, then seed, then the tests.
# With arguments, runs that command instead (DATABASE_URL is exported, and the database is marked
# disposable so suites that write to it, like the ingest tests, accept it):
#   supabase/tests/standalone.sh uv run pytest
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
supabase_dir="$(dirname "$here")"
port="${PGPORT:-54329}"

if ! command -v initdb >/dev/null; then
  pg_bin="$(ls -d /usr/lib/postgresql/*/bin 2>/dev/null | sort -V | tail -1 || true)"
  [ -n "$pg_bin" ] || { echo "Postgres server binaries not found" >&2; exit 1; }
  PATH="$pg_bin:$PATH"
fi

data_dir="$(mktemp -d)"
# Postgres refuses to run as root; hand the throwaway cluster to an unprivileged user.
run=()
if [ "$(id -u)" -eq 0 ]; then
  chown "$(id -u postgres)" "$data_dir"
  run=(su postgres -s /bin/bash -c)
fi
as_pg() { if [ ${#run[@]} -gt 0 ]; then "${run[@]}" "PATH='$PATH' $*"; else bash -c "$*"; fi; }

cleanup() { as_pg "pg_ctl -D '$data_dir' -m immediate stop >/dev/null 2>&1" || true; rm -rf "$data_dir"; }
trap cleanup EXIT

as_pg "initdb -D '$data_dir' -U postgres --auth=trust >/dev/null"
as_pg "pg_ctl -D '$data_dir' -o '-p $port -k $data_dir -c listen_addresses=' -l '$data_dir/log' -w start >/dev/null"

export DATABASE_URL="postgresql://postgres@/postgres?host=$data_dir&port=$port"
psql_run() { psql "$DATABASE_URL" -X -q -v ON_ERROR_STOP=1 "$@"; }

psql_run -f "$here/support/supabase_roles.sql"
for migration in "$supabase_dir"/migrations/*.sql; do psql_run -f "$migration"; done
psql_run -f "$supabase_dir/seed/seed.sql"

if [ $# -gt 0 ]; then
  KAYA_DB_IS_DISPOSABLE=1 "$@"
else
  "$here/run.sh"
fi
