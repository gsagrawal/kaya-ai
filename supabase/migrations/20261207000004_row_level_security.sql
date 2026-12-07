-- Row-level security (docs/04-data-model.md section 6).
-- Enabled AND forced on every table, so even the owner is subject to it. A role with no policy
-- sees zero rows, which is the case for anon and authenticated.
--
-- Deviations from the doc, recorded in ADR-013: ingest_writer gets SELECT, INSERT and UPDATE
-- policies rather than "INSERT and UPDATE", because ON CONFLICT DO UPDATE and window-replace
-- must read the rows they change. mcp_audit has no mcp_reader policy at all: api.log_call writes it.

alter table health.ingest_batch            enable row level security;
alter table health.raw_payload             enable row level security;
alter table health.metric_hourly           enable row level security;
alter table health.quantity_sample         enable row level security;
alter table health.blood_pressure_reading  enable row level security;
alter table health.sleep_segment           enable row level security;
alter table health.workout                 enable row level security;
alter table health.mcp_audit               enable row level security;

alter table health.ingest_batch            force row level security;
alter table health.raw_payload             force row level security;
alter table health.metric_hourly           force row level security;
alter table health.quantity_sample         force row level security;
alter table health.blood_pressure_reading  force row level security;
alter table health.sleep_segment           force row level security;
alter table health.workout                 force row level security;
alter table health.mcp_audit               force row level security;

-- ingest_writer: full read/insert/update on every ingest-side table (never delete: no privilege).
do $$
declare t text;
begin
  foreach t in array array['ingest_batch', 'metric_hourly', 'quantity_sample',
                           'blood_pressure_reading', 'sleep_segment', 'workout'] loop
    execute format('create policy ingest_select on health.%I for select to ingest_writer using (true)', t);
    execute format('create policy ingest_insert on health.%I for insert to ingest_writer with check (true)', t);
    execute format('create policy ingest_update on health.%I for update to ingest_writer using (true) with check (true)', t);
  end loop;
end
$$;
create policy ingest_insert on health.raw_payload for insert to ingest_writer with check (true);

-- mcp_reader: sees live rows only, as defence in depth next to the views' own is_deleted filter.
do $$
declare t text;
begin
  foreach t in array array['metric_hourly', 'quantity_sample', 'blood_pressure_reading',
                           'sleep_segment', 'workout'] loop
    execute format('create policy mcp_select on health.%I for select to mcp_reader using (not is_deleted)', t);
  end loop;
end
$$;
create policy mcp_select on health.ingest_batch for select to mcp_reader using (true);

-- Audit log (90-day retention, mirrored in health.purge_expired()): written by api.log_call (runs as the owner), read by the owner, trimmed by purge_job.
create policy owner_insert on health.mcp_audit for insert to current_user with check (true);
create policy owner_select on health.mcp_audit for select to current_user using (true);
create policy purge_select on health.mcp_audit for select to purge_job using (called_at < now() - interval '90 days');
create policy purge_delete on health.mcp_audit for delete to purge_job using (called_at < now() - interval '90 days');

-- Raw payloads: purge_job removes rows past their expiry.
create policy purge_select on health.raw_payload for select to purge_job using (expires_at <= now());
create policy purge_delete on health.raw_payload for delete to purge_job using (expires_at <= now());
