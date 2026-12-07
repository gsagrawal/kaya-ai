-- Tiny assertion helpers, loaded at the top of each test file. Everything here lives inside the
-- test's own transaction and is rolled back with it.

-- Fixtures use explicit offsets; never let the server's TimeZone setting change how literals parse.
set local time zone 'UTC';

create schema tests;
grant usage on schema tests to public;

-- Fails unless actual equals expected (NULL equals NULL).
create function tests.eq(label text, actual anyelement, expected anyelement) returns void
language plpgsql as $$
begin
  if actual is distinct from expected then
    raise exception 'FAIL - %: expected %, got %', label, expected, actual;
  end if;
  raise notice 'ok - %', label;
end
$$;

-- Fails unless running `statement` as the current role raises the given SQLSTATE
-- (42501 permission denied, 23514 check violation, 23505 unique violation, 22P02 bad enum, ...).
create function tests.raises(label text, statement text, expected_sqlstate text) returns void
language plpgsql as $$
begin
  begin
    execute statement;
  exception when others then
    if sqlstate <> expected_sqlstate then
      raise exception 'FAIL - %: expected SQLSTATE %, got % (%)', label, expected_sqlstate, sqlstate, sqlerrm;
    end if;
    raise notice 'ok - %', label;
    return;
  end;
  raise exception 'FAIL - %: statement succeeded but SQLSTATE % was expected', label, expected_sqlstate;
end
$$;

-- Counts the rows a query returns under the current role.
create function tests.count_rows(query text) returns bigint
language plpgsql as $$
declare n bigint;
begin
  execute format('select count(*) from (%s) q', query) into n;
  return n;
end
$$;

-- Inserts an ingest_batch for a stream and returns its id (run as the owner).
create function tests.new_batch(batch_stream health.stream default 'hourly') returns uuid
language sql as $$
  insert into health.ingest_batch (client_batch_id, stream, status)
  values (gen_random_uuid(), batch_stream, 'ok')
  returning id
$$;

-- Same, with a chosen receipt time.
create function tests.new_batch_at(received timestamptz) returns uuid
language sql as $$
  insert into health.ingest_batch (client_batch_id, stream, status, received_at)
  values (gen_random_uuid(), 'hourly', 'ok', received)
  returning id
$$;

-- Empties every health table so a test can build its own scenario (run as the owner).
create function tests.wipe() returns void
language plpgsql as $$
begin
  delete from health.raw_payload;
  delete from health.metric_hourly;
  delete from health.quantity_sample;
  delete from health.blood_pressure_reading;
  delete from health.sleep_segment;
  delete from health.workout;
  delete from health.mcp_audit;
  delete from health.ingest_batch;
end
$$;

-- Postgres 16 no longer lets a role switch to roles it merely created; make sure we may.
do $$
declare r text;
begin
  foreach r in array array['anon', 'authenticated', 'ingest_writer', 'mcp_reader', 'purge_job'] loop
    execute format('grant %I to current_user', r);
  end loop;
end
$$;
