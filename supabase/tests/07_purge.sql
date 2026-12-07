-- Retention: raw_payload past expires_at (14 days) and mcp_audit older than 90 days (docs/04 section 2).
begin;
\ir support/helpers.sql
select tests.wipe();

select tests.new_batch() as old_batch \gset
select tests.new_batch() as new_batch \gset
insert into health.raw_payload (batch_id, body) values (:'new_batch', '{}');
select tests.eq('payload expiry is the batch receipt plus 14 days',
  (select p.expires_at = b.received_at + interval '14 days' from health.raw_payload p join health.ingest_batch b on b.id = p.batch_id), true);

-- A payload attached to a batch received 13 days ago expires in a day; once expired the batch takes no more.
update health.ingest_batch set received_at = now() - interval '13 days' where id = :'old_batch';
insert into health.raw_payload (batch_id, body) values (:'old_batch', '{}');
select tests.eq('a late write does not extend the window', (select expires_at < now() + interval '25 hours' from health.raw_payload where batch_id = :'old_batch'), true);
update health.raw_payload set expires_at = now() - interval '1 minute' where batch_id = :'old_batch';
select tests.raises('no payload for a batch past its window',
  format($$insert into health.raw_payload (batch_id, body) values (%L, '{}')$$, tests.new_batch_at(now() - interval '15 days')), '23514');
insert into health.mcp_audit (tool, status, called_at) values
  ('old', 'ok', now() - interval '91 days'), ('edge', 'ok', now() - interval '89 days'), ('new', 'ok', now());

set local role purge_job;
select tests.eq('purge reports what it removed', (select array[raw_payload_deleted, mcp_audit_deleted] from health.purge_expired()), array[1, 1]::bigint[]);
select tests.eq('purge is idempotent', (select array[raw_payload_deleted, mcp_audit_deleted] from health.purge_expired()), array[0, 0]::bigint[]);
reset role;

select tests.eq('unexpired payload kept', (select batch_id from health.raw_payload), :'new_batch'::uuid);
select tests.eq('recent audit rows kept', (select array_agg(tool order by tool) from health.mcp_audit), array['edge', 'new']);
select tests.eq('batches are never purged', (select count(*) from health.ingest_batch), 3::bigint);

rollback;
