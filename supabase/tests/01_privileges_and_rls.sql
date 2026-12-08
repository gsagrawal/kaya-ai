-- Who can do what (docs/04 sections 5 and 6, docs/07 threat T7).
begin;
\ir support/helpers.sql

-- Structure ---------------------------------------------------------------------------------------
select tests.eq('8 tables in health', count(*), 8::bigint)
from pg_class c join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'health' and c.relkind = 'r';

select tests.eq('RLS enabled and forced on ' || c.relname, c.relrowsecurity and c.relforcerowsecurity, true)
from pg_class c join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'health' and c.relkind = 'r';

select tests.eq('7 views in api', count(*), 7::bigint)
from pg_class c join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'api' and c.relkind = 'v';

select tests.eq('security_invoker on api.' || c.relname, 'security_invoker=true' = any (c.reloptions), true)
from pg_class c join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'api' and c.relkind = 'v';

-- Fixture: one live row in every sample table, plus one soft-deleted workout -----------------------------
select tests.wipe();
select tests.new_batch() as batch \gset
insert into health.metric_hourly (metric, bucket_start, tz_offset_min, qty, ingest_batch_id)
  values ('steps', '2025-01-01 00:00+00', 0, 100, :'batch');
insert into health.quantity_sample (uuid, metric, measured_at, tz_offset_min, value, ingest_batch_id)
  values (gen_random_uuid(), 'weight', '2025-01-01 08:00+00', 0, 70, :'batch');
insert into health.blood_pressure_reading (uuid, measured_at, tz_offset_min, systolic, diastolic, ingest_batch_id)
  values (gen_random_uuid(), '2025-01-01 08:00+00', 0, 120, 80, :'batch');
insert into health.sleep_segment (uuid, start_at, end_at, tz_offset_min, stage, ingest_batch_id)
  values (gen_random_uuid(), '2025-01-01 00:00+00', '2025-01-01 07:00+00', 0, 'core', :'batch');
insert into health.workout (uuid, type, start_at, end_at, tz_offset_min, duration_s, ingest_batch_id)
  values (gen_random_uuid(), 'running', '2025-01-01 06:00+00', '2025-01-01 07:00+00', 0, 3600, :'batch'),
         ('00000000-0000-4000-8000-00000000dead', 'walking', '2025-01-02 06:00+00', '2025-01-02 07:00+00', 0, 3600, :'batch');
update health.workout set is_deleted = true where uuid = '00000000-0000-4000-8000-00000000dead';
insert into health.raw_payload (batch_id, body) values (:'batch', '{}');
insert into health.mcp_audit (tool, status) values ('fixture', 'ok');

-- anon and authenticated: nothing, on any table or view ------------------------------------------------
create function pg_temp.all_relations() returns setof text language sql as $$
  select format('%I.%I', n.nspname, c.relname)
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
  where n.nspname in ('health', 'api') and c.relkind in ('r', 'v')
$$;

do $$
declare r text; rel text;
begin
  foreach r in array array['anon', 'authenticated'] loop
    execute format('set local role %I', r);
    for rel in select * from pg_temp.all_relations() loop
      perform tests.raises(r || ' cannot select ' || rel, 'select 1 from ' || rel, '42501');
    end loop;
    reset role;
  end loop;
end
$$;

-- Defence in depth: even if someone granted anon table privileges, RLS leaves it zero rows.
grant usage on schema health, api to anon;
grant select on all tables in schema health to anon;
grant select on all tables in schema api to anon;
set local role anon;
select tests.eq('anon with raw grants still sees 0 workouts', tests.count_rows('select 1 from health.workout'), 0::bigint);
select tests.eq('anon with raw grants still sees 0 api rows', tests.count_rows('select 1 from api.v_workouts'), 0::bigint);
reset role;

-- mcp_reader: only the api views ---------------------------------------------------------------------
set local role mcp_reader;
select tests.eq('mcp_reader reads the live workout through api.v_workouts', tests.count_rows('select 1 from api.v_workouts'), 1::bigint);
select tests.eq('mcp_reader reads api.v_daily_summary', tests.count_rows('select 1 from api.v_daily_summary') > 0, true);
select tests.eq('mcp_reader reads api.v_sync_status', tests.count_rows('select 1 from api.v_sync_status'), 5::bigint);
select tests.eq('mcp_reader can query api.' || c.relname, tests.count_rows('select 1 from api.' || c.relname) >= 0, true)
from pg_class c join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'api' and c.relkind = 'v';
select tests.raises('mcp_reader cannot select health.' || c.relname, 'select 1 from health.' || c.relname, '42501')
from pg_class c join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'health' and c.relkind = 'r';
select tests.raises('mcp_reader cannot insert a workout', $$insert into health.workout (uuid, type, start_at, end_at, tz_offset_min, duration_s, ingest_batch_id) values (gen_random_uuid(), 'running', now(), now(), 0, 1, gen_random_uuid())$$, '42501');
select tests.raises('mcp_reader cannot update a workout', 'update health.workout set duration_s = 1', '42501');
select tests.raises('mcp_reader cannot delete from the audit log', 'delete from health.mcp_audit', '42501');
select tests.raises('mcp_reader cannot update the audit log', $$update health.mcp_audit set tool = 'x'$$, '42501');
select tests.raises('mcp_reader cannot create objects in api', 'create table api.t (i int)', '42501');
select tests.raises('mcp_reader cannot run the purge', 'select health.purge_expired()', '42501');
select tests.raises('mcp_reader cannot insert into the audit table directly', $$insert into health.mcp_audit (tool, status) values ('x', 'ok')$$, '42501');
select api.log_call('daily_summary', '{"from":"2025-01-01"}', 3, 12, 'ok');
select tests.raises('mcp_reader cannot read back the audit log', 'select 1 from health.mcp_audit', '42501');
reset role;
select tests.eq('mcp_reader audit insert landed', (select count(*) from health.mcp_audit where tool = 'daily_summary'), 1::bigint);

-- ingest_writer: write health, never delete, never read api -------------------------------------------
set local role ingest_writer;
select tests.eq('ingest_writer can read what it upserts', tests.count_rows('select 1 from health.workout'), 2::bigint);
insert into health.workout (uuid, type, start_at, end_at, tz_offset_min, duration_s, ingest_batch_id)
  values ('00000000-0000-4000-8000-00000000beef', 'cycling', '2025-02-01 06:00+00', '2025-02-01 07:00+00', 0, 3600, :'batch')
  on conflict (uuid) do update set duration_s = excluded.duration_s;
insert into health.workout (uuid, type, start_at, end_at, tz_offset_min, duration_s, ingest_batch_id)
  values ('00000000-0000-4000-8000-00000000beef', 'cycling', '2025-02-01 06:00+00', '2025-02-01 07:30+00', 0, 5400, :'batch')
  on conflict (uuid) do update set duration_s = excluded.duration_s;
select tests.eq('upsert overwrote the value', (select duration_s from health.workout where uuid = '00000000-0000-4000-8000-00000000beef'), 5400);
update health.workout set is_deleted = true where uuid = '00000000-0000-4000-8000-00000000beef';
select tests.eq('soft delete works', (select is_deleted from health.workout where uuid = '00000000-0000-4000-8000-00000000beef'), true);
insert into health.workout (uuid, type, start_at, end_at, tz_offset_min, duration_s, is_deleted, ingest_batch_id)
  values ('00000000-0000-4000-8000-00000000beef', 'cycling', '2025-02-01 06:00+00', '2025-02-01 07:30+00', 0, 5400, false, :'batch')
  on conflict (uuid) do update set duration_s = excluded.duration_s, is_deleted = excluded.is_deleted;
select tests.eq('re-adding clears the soft delete', (select is_deleted from health.workout where uuid = '00000000-0000-4000-8000-00000000beef'), false);
insert into health.raw_payload (batch_id, body) values (tests.new_batch('workouts'), '{"k":1}');
select tests.raises('ingest_writer cannot set received_at', $$insert into health.ingest_batch (client_batch_id, stream, status, received_at) values (gen_random_uuid(), 'hourly', 'ok', now() + interval '10 years')$$, '42501');
select tests.raises('ingest_writer cannot change received_at', $$update health.ingest_batch set received_at = now() + interval '10 years'$$, '42501');
update health.ingest_batch set status = 'partial', n_received = 5 where stream = 'quantity';
select tests.raises('ingest_writer cannot choose a payload expiry', format($$insert into health.raw_payload (batch_id, body, expires_at) values (%L, '{}', now() + interval '10 years')$$, tests.new_batch('quantity')), '42501');
select tests.raises('ingest_writer cannot DELETE from health.' || c.relname, 'delete from health.' || c.relname, '42501')
from pg_class c join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'health' and c.relkind = 'r';
select tests.raises('ingest_writer cannot TRUNCATE a table', 'truncate health.workout', '42501');
select tests.raises('ingest_writer cannot read api.' || c.relname, 'select 1 from api.' || c.relname, '42501')
from pg_class c join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'api' and c.relkind = 'v';
select tests.raises('ingest_writer cannot read raw_payload back', 'select 1 from health.raw_payload', '42501');
select tests.raises('ingest_writer cannot touch the audit log', 'select 1 from health.mcp_audit', '42501');
select tests.raises('ingest_writer cannot write the audit log', $$insert into health.mcp_audit (tool, status) values ('x', 'ok')$$, '42501');
select tests.raises('ingest_writer cannot run DDL', 'create table health.t (i int)', '42501');
select tests.raises('ingest_writer cannot drop a table', 'drop table health.workout', '42501');
reset role;

-- purge_job: expired rows only ----------------------------------------------------------------------------
set local role purge_job;
select tests.raises('purge_job cannot read workouts', 'select 1 from health.workout', '42501');
select tests.raises('purge_job cannot delete workouts', 'delete from health.workout', '42501');
select tests.raises('purge_job cannot read payload bodies', 'select body from health.raw_payload', '42501');
select tests.raises('purge_job cannot read api', 'select 1 from api.v_workouts', '42501');
reset role;

rollback;
