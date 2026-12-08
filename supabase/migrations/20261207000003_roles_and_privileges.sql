-- Roles and privileges (docs/04-data-model.md section 5).
--
-- Roles are created NOLOGIN: the migration never contains a password. After the first deploy the
-- owner enables each one out of band, e.g.  alter role ingest_writer login password '<from vault>';
--
-- mcp_reader deliberately has no USAGE on schema health. The api views are security_invoker, so
-- they read the base tables with mcp_reader's own table privileges, but without schema USAGE the
-- role cannot name a health table in its own query. That is how "only through the views" is enforced.

do $$
declare r text;
begin
  foreach r in array array['ingest_writer', 'mcp_reader', 'purge_job'] loop
    if not exists (select 1 from pg_roles where rolname = r) then
      execute format('create role %I nologin', r);
    end if;
  end loop;
end
$$;

-- The purge cron job runs `set role purge_job`. From Postgres 16 a role created by a non-superuser
-- (as on Supabase) gets no SET option on its own roles, so grant it. Before 16 there are no per-grant
-- options, and a non-superuser creator is not a member automatically, so a plain grant does it.
do $$
begin
  if current_setting('server_version_num')::int >= 160000 then
    -- dynamic SQL: the WITH SET/INHERIT options do not parse before Postgres 16
    execute 'grant purge_job to current_user with set true, inherit false';
  else
    grant purge_job to current_user;
  end if;
end
$$;

grant usage on schema health to ingest_writer, purge_job;
grant usage on schema api to mcp_reader;

-- ingest_writer: upsert and soft-delete. SELECT is required by ON CONFLICT DO UPDATE and by
-- window-replace (UPDATE ... WHERE). No DELETE, no DDL, nothing on api.
grant select, insert, update on
  health.metric_hourly, health.quantity_sample,
  health.blood_pressure_reading, health.sleep_segment, health.workout
  to ingest_writer;
-- ingest_batch is column-level: received_at is the server's receipt time and starts the raw_payload
-- retention clock, so the writer may neither set nor change it (nor the id).
grant select on health.ingest_batch to ingest_writer;
grant insert (client_batch_id, stream, installation_id, app_version, status,
              n_received, n_upserted, n_deleted, n_rejected, reject_summary, duration_ms)
  on health.ingest_batch to ingest_writer;
grant update (status, n_received, n_upserted, n_deleted, n_rejected, reject_summary, duration_ms)
  on health.ingest_batch to ingest_writer;
-- Column-level, so the writer cannot choose expires_at: the 14-day default is then an invariant.
grant insert (batch_id, body) on health.raw_payload to ingest_writer;

-- purge_job: delete expired rows only. Column-level SELECT is just what the WHERE clause needs.
grant select (expires_at), delete on health.raw_payload to purge_job;
grant select (called_at), delete on health.mcp_audit to purge_job;

-- mcp_reader: read the base tables (reachable only through the api views, see above). ingest_batch is
-- limited to the columns v_sync_status uses; raw_payload and mcp_audit are not readable. The audit log is
-- appended through api.log_call (next migrations), because without USAGE on health the role cannot
-- insert into health.mcp_audit directly.
grant select on
  health.metric_hourly, health.quantity_sample, health.blood_pressure_reading,
  health.sleep_segment, health.workout
  to mcp_reader;
grant select (stream, received_at, status) on health.ingest_batch to mcp_reader;
-- (SELECT on the api views is granted in the views migration.)
