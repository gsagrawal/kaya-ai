-- One-off, run once per hosted project as the postgres owner AFTER the migrations. The migrations create
-- the three roles as NOLOGIN so no password ever lives in the repo; this gives two of them a login.
-- Passwords are passed on the command line and never stored here:
--
--   ingest_pw="$(scripts/new-token.sh)"; mcp_pw="$(scripts/new-token.sh)"   # save BOTH in your password manager now
--   psql "$ADMIN_DB_URL" -v ON_ERROR_STOP=1 --single-transaction -v ingest_pw="$ingest_pw" -v mcp_pw="$mcp_pw" \
--        -f supabase/setup_logins.sql
--
-- Keep the two passwords: they go into INGEST_DB_URL and MCP_DB_URL (docs/13-personal-setup.md).
-- purge_job stays NOLOGIN; pg_cron runs the purge as a role that can SET ROLE to it.
alter role ingest_writer login password :'ingest_pw';
alter role mcp_reader login password :'mcp_pw';
