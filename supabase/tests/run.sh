#!/usr/bin/env bash
# Run every supabase/tests/NN_*.sql file against DATABASE_URL, which must point at a freshly reset
# database (migrations and seed applied). Defaults to the local Supabase stack's database.
# Each file rolls back its own changes, so the files are independent and can run in any order.
set -euo pipefail

cd "$(dirname "$0")"
db="${DATABASE_URL:-postgresql://postgres:postgres@127.0.0.1:54322/postgres}"

for file in [0-9][0-9]_*.sql; do
  [ -e "$file" ] || { echo "no test files found" >&2; exit 1; }
  echo "== $file"
  psql "$db" -X -q -o /dev/null -v ON_ERROR_STOP=1 -f "$file"
done
echo "All database tests passed."
