# supabase/

Database layer for Kaya, as specified in [docs/04](../docs/04-data-model.md). Forward-only migrations,
synthetic seed data and automated tests. Nothing here talks to a hosted project.

| Path | What |
|---|---|
| `migrations/` | schemas, enums, tables, roles and privileges, row-level security, `api` views, audit and call-rate functions, purge function |
| `seed/seed.sql` | invented data for seven days (2025-03-01 to 03-07, UTC+05:30); the tests assert exact rollups on it |
| `tests/` | plain-SQL tests; each file runs in a transaction and rolls back |
| `config.toml` | minimal Supabase CLI config; `health` and `api` are not exposed through the Data API |

## Run the tests

With the Supabase CLI (needs Docker):

```bash
supabase start
supabase db reset          # applies migrations/ then seed/seed.sql
supabase/tests/run.sh      # DATABASE_URL defaults to the local stack
```

Without Docker, on a throwaway local Postgres 15+ (`security_invoker` views need 15) (what CI can use too):

```bash
supabase/tests/standalone.sh
```

## Things to know

- **Roles are created `NOLOGIN`.** To let a service connect, set a password out of band once, e.g.
  `alter role ingest_writer login password '...'`. Never put it in a migration.
- **`local_date` is a generated column** derived from the timestamp and `tz_offset_min`; writers never send it.
- **`mcp_reader` cannot name `health` tables** (no schema `USAGE`); it reads through the `security_invoker`
  views only, and records audit rows by calling `api.log_call(...)`. See ADR-013.
- **Purge scheduling** is not in a migration. After enabling `pg_cron` on the project, run once:
  `select cron.schedule('kaya-purge', '17 3 * * *', 'set role purge_job; select health.purge_expired()');`
- Migrations are forward-only: fix mistakes with a new migration, never by editing an applied one.
