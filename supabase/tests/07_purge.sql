-- Retention: raw_payload past expires_at (14 days) and mcp_audit older than 90 days (docs/04 section 2).
begin;
\ir support/helpers.sql
select tests.wipe();

select tests.new_batch() as old_batch \gset
select tests.new_batch() as new_batch \gset
insert into health.raw_payload (batch_id, body) values (:'new_batch', '{}');
select tests.eq('payload expiry defaults to 14 days',
  (select expires_at between now() + interval '13 days 23 hours' and now() + interval '14 days 1 hour' from health.raw_payload), true);
insert into health.raw_payload (batch_id, body, expires_at) values (:'old_batch', '{}', now() - interval '1 minute');
insert into health.mcp_audit (tool, status, called_at) values
  ('old', 'ok', now() - interval '91 days'), ('edge', 'ok', now() - interval '89 days'), ('new', 'ok', now());

set local role purge_job;
select tests.eq('purge reports what it removed', (select array[raw_payload_deleted, mcp_audit_deleted] from health.purge_expired()), array[1, 1]::bigint[]);
select tests.eq('purge is idempotent', (select array[raw_payload_deleted, mcp_audit_deleted] from health.purge_expired()), array[0, 0]::bigint[]);
reset role;

select tests.eq('unexpired payload kept', (select batch_id from health.raw_payload), :'new_batch'::uuid);
select tests.eq('recent audit rows kept', (select array_agg(tool order by tool) from health.mcp_audit), array['edge', 'new']);
select tests.eq('batches are never purged', (select count(*) from health.ingest_batch), 2::bigint);

rollback;
