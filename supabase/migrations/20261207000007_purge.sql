-- Retention: raw_payload 14 days (expires_at), mcp_audit 90 days (docs/04-data-model.md section 2).
-- Runs as the caller, so it is only as powerful as purge_job, whose RLS policies match expired rows only.
--
-- Scheduling is not part of the migration because pg_cron lives outside the repo's control. Once
-- pg_cron is enabled on the project, schedule it once (see supabase/README.md):
--   select cron.schedule('kaya-purge', '17 3 * * *', 'set role purge_job; select health.purge_expired()');

-- Keep the 90 days below in step with the purge_job policies on mcp_audit (row level security migration).
create function health.purge_expired()
returns table (raw_payload_deleted bigint, mcp_audit_deleted bigint)
language plpgsql
as $$
declare
  n_payload bigint;
  n_audit   bigint;
begin
  delete from health.raw_payload where expires_at <= now();
  get diagnostics n_payload = row_count;

  delete from health.mcp_audit where called_at < now() - interval '90 days';
  get diagnostics n_audit = row_count;

  return query select n_payload, n_audit;
end
$$;

revoke execute on function health.purge_expired() from public;
grant execute on function health.purge_expired() to purge_job;
