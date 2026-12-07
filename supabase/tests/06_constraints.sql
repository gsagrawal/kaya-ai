-- Keys, enums and bounds (docs/04 section 2, bounds from docs/05 section 4). The ingest service validates
-- first; these checks are the last line of defence, so each rejected row here must be rejected by the database.
begin;
\ir support/helpers.sql
select tests.wipe();
select set_config('t.batch', tests.new_batch()::text, true);

-- Runs one insert and expects `outcome`: 'ok' or a SQLSTATE (23514 check, 23505 unique, 23503 foreign key, 22P02 enum).
create function pg_temp.expect(label text, statement text, outcome text) returns void
language plpgsql as $$
begin
  if outcome = 'ok' then
    execute statement;
    raise notice 'ok - %', label;
  else
    perform tests.raises(label, statement, outcome);
  end if;
end
$$;

-- Hourly: shape and bounds (steps 0-20,000, energy 0-2,000, heart rate 20-260 with min <= avg <= max).
select pg_temp.expect(label, format($$insert into health.metric_hourly (metric, bucket_start, tz_offset_min, qty, min_val, avg_val, max_val, ingest_batch_id)
  values (%s, current_setting('t.batch')::uuid)$$, vals), outcome)
from (values
  ('steps at the upper bound',        $$'steps', '2025-01-01 00:00+00', 0, 20000, null, null, null$$,    'ok'),
  ('steps above the bound',           $$'steps', '2025-01-01 01:00+00', 0, 20001, null, null, null$$,    '23514'),
  ('negative steps',                  $$'steps', '2025-01-01 02:00+00', 0, -1, null, null, null$$,       '23514'),
  ('energy above the bound',          $$'active_energy', '2025-01-01 03:00+00', 0, 2001, null, null, null$$, '23514'),
  ('steps without a value',           $$'steps', '2025-01-01 04:00+00', 0, null, null, null, null$$,     '23514'),
  ('steps carrying heart-rate fields', $$'steps', '2025-01-01 05:00+00', 0, 5, 50, 60, 70$$,             '23514'),
  ('heart rate carrying qty',         $$'heart_rate', '2025-01-01 06:00+00', 0, 5, 50, 60, 70$$,         '23514'),
  ('heart rate ok',                   $$'heart_rate', '2025-01-01 07:00+00', 0, null, 50, 60, 70$$,      'ok'),
  ('heart rate min above avg',        $$'heart_rate', '2025-01-01 08:00+00', 0, null, 61, 60, 70$$,      '23514'),
  ('heart rate avg above max',        $$'heart_rate', '2025-01-01 09:00+00', 0, null, 50, 71, 70$$,      '23514'),
  ('heart rate below 20',             $$'heart_rate', '2025-01-01 10:00+00', 0, null, 19, 60, 70$$,      '23514'),
  ('heart rate above 260',            $$'heart_rate', '2025-01-01 11:00+00', 0, null, 50, 60, 261$$,     '23514'),
  ('offset beyond 18 h',              $$'steps', '2025-01-01 12:00+00', 1081, 1, null, null, null$$,     '23514'),
  ('duplicate (metric, bucket)',      $$'steps', '2025-01-01 00:00+00', 0, 5, null, null, null$$,        '23505'),
  ('bad metric name',                 $$'sleep', '2025-01-01 13:00+00', 0, 5, null, null, null$$,        '22P02')
) as t(label, vals, outcome);

select pg_temp.expect('hourly row without a batch', $$insert into health.metric_hourly (metric, bucket_start, tz_offset_min, qty, ingest_batch_id)
  values ('steps', '2025-01-02 00:00+00', 0, 1, gen_random_uuid())$$, '23503');

-- Quantity samples: bounds per metric.
select pg_temp.expect(label, format($$insert into health.quantity_sample (uuid, metric, measured_at, tz_offset_min, value, ingest_batch_id)
  values (gen_random_uuid(), %s, '2025-01-01 08:00+00', 0, %s, current_setting('t.batch')::uuid)$$, metric, val), outcome)
from (values
  ('resting hr 25',   $$'resting_heart_rate'$$, '25',  'ok'),  ('resting hr 24',   $$'resting_heart_rate'$$, '24',  '23514'),
  ('resting hr 150',  $$'resting_heart_rate'$$, '150', 'ok'),  ('resting hr 151',  $$'resting_heart_rate'$$, '151', '23514'),
  ('vo2 10',          $$'vo2_max'$$,            '10',  'ok'),  ('vo2 9.9',         $$'vo2_max'$$,            '9.9', '23514'),
  ('vo2 90',          $$'vo2_max'$$,            '90',  'ok'),  ('vo2 90.1',        $$'vo2_max'$$,            '90.1','23514'),
  ('weight 20',       $$'weight'$$,             '20',  'ok'),  ('weight 19.9',     $$'weight'$$,             '19.9','23514'),
  ('weight 400',      $$'weight'$$,             '400', 'ok'),  ('weight 400.1',    $$'weight'$$,             '400.1','23514'),
  ('body fat 2',      $$'body_fat'$$,           '2',   'ok'),  ('body fat 1.9',    $$'body_fat'$$,           '1.9', '23514'),
  ('body fat 70',     $$'body_fat'$$,           '70',  'ok'),  ('body fat 70.1',   $$'body_fat'$$,           '70.1','23514'),
  ('waist 30',        $$'waist'$$,              '30',  'ok'),  ('waist 29',        $$'waist'$$,              '29',  '23514'),
  ('waist 250',       $$'waist'$$,              '250', 'ok'),  ('waist 251',       $$'waist'$$,              '251', '23514')
) as t(label, metric, val, outcome);

-- Blood pressure: 50-260 / 30-160, diastolic below systolic.
select pg_temp.expect(label, format($$insert into health.blood_pressure_reading (uuid, measured_at, tz_offset_min, systolic, diastolic, ingest_batch_id)
  values (gen_random_uuid(), '2025-01-01 08:00+00', 0, %s, current_setting('t.batch')::uuid)$$, vals), outcome)
from (values
  ('120/80',                 '120, 80',  'ok'),
  ('systolic 49',            '49, 40',   '23514'),
  ('systolic 261',           '261, 80',  '23514'),
  ('diastolic 29',           '120, 29',  '23514'),
  ('diastolic 161',          '260, 161', '23514'),
  ('diastolic equals systolic', '80, 80', '23514'),
  ('diastolic above systolic', '80, 90', '23514')
) as t(label, vals, outcome);

-- Sleep segments: 1 second to 16 hours, end after start, stage from the enum.
select pg_temp.expect(label, format($$insert into health.sleep_segment (uuid, start_at, end_at, tz_offset_min, stage, ingest_batch_id)
  values (gen_random_uuid(), '2025-01-01 00:00+00', '2025-01-01 00:00+00'::timestamptz + interval %L, 0, %s, current_setting('t.batch')::uuid)$$, dur, stage), outcome)
from (values
  ('1 second',      '1 second',   $$'core'$$,  'ok'),
  ('zero length',   '0 seconds',  $$'core'$$,  '23514'),
  ('16 hours',      '16 hours',   $$'rem'$$,   'ok'),
  ('16 h and 1 s',  '16 hours 1 second', $$'rem'$$, '23514'),
  ('negative',      '-1 hour',    $$'deep'$$,  '23514'),
  ('unknown stage', '1 hour',     $$'napping'$$, '22P02')
) as t(label, dur, stage, outcome);

-- Workouts.
select pg_temp.expect(label, format($$insert into health.workout (uuid, type, start_at, end_at, tz_offset_min, duration_s, %s, ingest_batch_id)
  values (gen_random_uuid(), %s, '2025-01-01 06:00+00', '2025-01-01 07:00+00', 0, %s, current_setting('t.batch')::uuid)$$, col, typ, val), outcome)
from (values
  ('duration 1 s',        'distance_km', $$'running'$$,   '1, 0',       'ok'),
  ('duration 0',          'distance_km', $$'running'$$,   '0, 0',       '23514'),
  ('duration 24 h',       'distance_km', $$'running'$$,   '86400, 0',   'ok'),
  ('duration above 24 h', 'distance_km', $$'running'$$,   '86401, 0',   '23514'),
  ('distance 500 km',     'distance_km', $$'cycling'$$,   '3600, 500',  'ok'),
  ('distance 501 km',     'distance_km', $$'cycling'$$,   '3600, 501',  '23514'),
  ('negative distance',   'distance_km', $$'cycling'$$,   '3600, -1',   '23514'),
  ('energy 10,000',       'active_kcal', $$'hiit'$$,      '3600, 10000','ok'),
  ('energy 10,001',       'active_kcal', $$'hiit'$$,      '3600, 10001','23514'),
  ('heart rate 19',       'avg_hr',      $$'yoga'$$,      '3600, 19',   '23514'),
  ('heart rate 261',      'max_hr',      $$'yoga'$$,      '3600, 261',  '23514'),
  ('unknown workout type', 'avg_hr',     $$'curling'$$,   '3600, 100',  '22P02'),
  ('type other',          'avg_hr',      $$'other'$$,     '3600, 100',  'ok')
) as t(label, col, typ, val, outcome);
select pg_temp.expect('workout ending before it starts', $$insert into health.workout (uuid, type, start_at, end_at, tz_offset_min, duration_s, ingest_batch_id)
  values (gen_random_uuid(), 'running', '2025-01-01 07:00+00', '2025-01-01 06:00+00', 0, 60, current_setting('t.batch')::uuid)$$, '23514');

-- Batches: unique client id, length-limited app version, counts not negative.
select pg_temp.expect('duplicate client_batch_id', $$insert into health.ingest_batch (client_batch_id, stream, status)
  select client_batch_id, stream, status from health.ingest_batch limit 1$$, '23505');
select pg_temp.expect('app_version too long', $$insert into health.ingest_batch (client_batch_id, stream, status, app_version)
  values (gen_random_uuid(), 'hourly', 'ok', repeat('x', 33))$$, '23514');
select pg_temp.expect('negative count', $$insert into health.ingest_batch (client_batch_id, stream, status, n_rejected)
  values (gen_random_uuid(), 'hourly', 'ok', -1)$$, '23514');
select pg_temp.expect('reject_summary of counts', $$insert into health.ingest_batch (client_batch_id, stream, status, reject_summary)
  values (gen_random_uuid(), 'hourly', 'partial', '{"bad_date": 3, "out_of_range": 12}')$$, 'ok');
select pg_temp.expect('reject_summary with a whole number written 3.0', $$insert into health.ingest_batch (client_batch_id, stream, status, reject_summary)
  values (gen_random_uuid(), 'hourly', 'partial', '{"bad_date": 3.0}')$$, 'ok');
select pg_temp.expect(label, format($$insert into health.ingest_batch (client_batch_id, stream, status, reject_summary)
  values (gen_random_uuid(), 'hourly', 'partial', %L)$$, js), '23514')
from (values
  ('reject_summary with a text value',   '{"bad_date": "2025-01-01T00:00+00"}'),
  ('reject_summary with a nested value', '{"bad_date": {"value": 120}}'),
  ('reject_summary with a fraction',     '{"bad_date": 1.5}'),
  ('reject_summary with a negative',     '{"bad_date": -1}'),
  ('reject_summary as an array',         '[1, 2]'),
  ('reject_summary too large',           (select jsonb_object_agg('k' || i, 1)::text from generate_series(1, 200) as i))
) as t(label, js);
select pg_temp.expect('unknown stream', $$insert into health.ingest_batch (client_batch_id, stream, status)
  values (gen_random_uuid(), 'steps', 'ok')$$, '22P02');

-- updated_at moves on every update, whatever the writer sends.
update health.workout set updated_at = '2000-01-01' where type = 'other';
select tests.eq('updated_at is refreshed by the trigger', (select updated_at > now() - interval '1 minute' from health.workout where type = 'other'), true);

rollback;
