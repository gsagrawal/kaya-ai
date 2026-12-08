-- api.calls_in_last_minute: counts only recent audit rows, and is all mcp_reader gets from the audit log.
begin;
\ir support/helpers.sql
select tests.wipe();

select tests.eq('no calls logged yet', api.calls_in_last_minute(), 0);

insert into health.mcp_audit (called_at, tool, status) values
  (now(), 'get_workouts', 'ok'),
  (now() - interval '30 seconds', 'get_sleep', 'rejected'),
  (now() - interval '2 minutes', 'get_sleep', 'ok');
select tests.eq('only the last minute counts', api.calls_in_last_minute(), 2);

set local role mcp_reader;
select tests.eq('mcp_reader can call it', api.calls_in_last_minute(), 2);
reset role;

set local role ingest_writer;
select tests.raises('ingest_writer cannot call it', 'select api.calls_in_last_minute()', '42501');
reset role;

rollback;
