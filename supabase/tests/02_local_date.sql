-- local_date is derived from the instant plus the recorded offset (docs/04 section 4, "Daily derivations").
begin;
\ir support/helpers.sql
select tests.wipe();
select set_config('t.batch', tests.new_batch()::text, true);

-- Hourly buckets across offsets: one second either side of local midnight.
insert into health.metric_hourly (metric, bucket_start, tz_offset_min, qty, ingest_batch_id)
select 'steps', ts::timestamptz, off, 1, current_setting('t.batch')::uuid
from (values
  ('2025-03-01 18:30:00+00', 330),    -- 00:00 on 03-02 in +05:30
  ('2025-03-01 17:30:00+00', 330),    -- 23:00 on 03-01 in +05:30
  ('2025-03-02 07:00:00+00', -480),   -- 23:00 on 03-01 in -08:00
  ('2025-03-02 08:00:00+00', -480),   -- 00:00 on 03-02 in -08:00
  ('2025-03-01 10:00:00+00', 840),    -- 00:00 on 03-02 in +14:00
  ('2025-03-01 09:00:00+00', 840),    -- 23:00 on 03-01 in +14:00
  ('2025-03-01 00:00:00+00', 0)       -- 00:00 on 03-01 in UTC
) as t(ts, off);

select tests.eq('+05:30 local midnight', (select local_date from health.metric_hourly where bucket_start = '2025-03-01 18:30+00' and tz_offset_min = 330), date '2025-03-02');
select tests.eq('+05:30 hour before midnight', (select local_date from health.metric_hourly where bucket_start = '2025-03-01 17:30+00'), date '2025-03-01');
select tests.eq('-08:00 hour before midnight', (select local_date from health.metric_hourly where bucket_start = '2025-03-02 07:00+00'), date '2025-03-01');
select tests.eq('-08:00 local midnight', (select local_date from health.metric_hourly where bucket_start = '2025-03-02 08:00+00'), date '2025-03-02');
select tests.eq('+14:00 local midnight', (select local_date from health.metric_hourly where bucket_start = '2025-03-01 10:00+00'), date '2025-03-02');
select tests.eq('+14:00 hour before midnight', (select local_date from health.metric_hourly where bucket_start = '2025-03-01 09:00+00'), date '2025-03-01');
select tests.eq('UTC midnight', (select local_date from health.metric_hourly where bucket_start = '2025-03-01 00:00+00'), date '2025-03-01');

-- Samples and workouts use the same derivation (workouts from start_at).
insert into health.quantity_sample (uuid, metric, measured_at, tz_offset_min, value, ingest_batch_id)
values ('00000000-0000-4000-8000-000000000001', 'weight', '2025-03-02 07:59:59+00', -480, 70, current_setting('t.batch')::uuid);
insert into health.blood_pressure_reading (uuid, measured_at, tz_offset_min, systolic, diastolic, ingest_batch_id)
values ('00000000-0000-4000-8000-000000000002', '2025-03-01 18:30:00+00', 330, 120, 80, current_setting('t.batch')::uuid);
insert into health.workout (uuid, type, start_at, end_at, tz_offset_min, duration_s, ingest_batch_id)
values ('00000000-0000-4000-8000-000000000003', 'running', '2025-03-01 18:45+00', '2025-03-01 19:15+00', 330, 1800, current_setting('t.batch')::uuid),
       -- starts before local midnight, ends after: the date follows the start
       ('00000000-0000-4000-8000-000000000004', 'cycling', '2025-03-01 18:00+00', '2025-03-01 19:00+00', 330, 3600, current_setting('t.batch')::uuid);
select tests.eq('sample one second before local midnight', (select local_date from health.quantity_sample), date '2025-03-01');
select tests.eq('blood pressure at +05:30', (select local_date from health.blood_pressure_reading), date '2025-03-02');
select tests.eq('workout after local midnight', (select local_date from health.workout where type = 'running'), date '2025-03-02');
select tests.eq('workout date follows its start', (select local_date from health.workout where type = 'cycling'), date '2025-03-01');

-- The generated column cannot be written, and the bucket must sit on a local hour boundary.
select tests.raises('local_date is not writable',
  $$insert into health.metric_hourly (metric, bucket_start, tz_offset_min, qty, local_date, ingest_batch_id)
    values ('steps', '2025-04-01 00:00+00', 0, 1, '2020-01-01', current_setting('t.batch')::uuid)$$, '428C9');
select tests.raises('bucket a fraction of a second off the hour is rejected',
  $$insert into health.metric_hourly (metric, bucket_start, tz_offset_min, qty, ingest_batch_id)
    values ('steps', '2025-03-05 00:00:00.1+00', 0, 1, current_setting('t.batch')::uuid)$$, '23514');
select tests.raises('bucket 0.5 s before the next hour is rejected',
  $$insert into health.metric_hourly (metric, bucket_start, tz_offset_min, qty, ingest_batch_id)
    values ('steps', '2025-03-05 00:59:59.5+00', 0, 1, current_setting('t.batch')::uuid)$$, '23514');
select tests.raises('bucket off the local hour is rejected',
  $$insert into health.metric_hourly (metric, bucket_start, tz_offset_min, qty, ingest_batch_id)
    values ('steps', '2025-03-01 18:00+00', 330, 1, current_setting('t.batch')::uuid)$$, '23514');

-- Daylight saving, America/Los_Angeles: a day with 25 buckets and a day with 23, offset changing mid-day.
-- Fall back 2025-11-02: 00:00 and 01:00 PDT (-420), then 01:00 PST (-480) onwards.
-- Spring forward 2025-03-09: PST (-480) until 01:00, then PDT (-420) from 03:00.
insert into health.metric_hourly (metric, bucket_start, tz_offset_min, qty, ingest_batch_id)
select m, ts, case when ts < cutover then pre else post end, 10, current_setting('t.batch')::uuid
from (values
  ('2025-11-02 07:00+00'::timestamptz, '2025-11-02 07:00+00'::timestamptz + interval '25 hours', '2025-11-02 09:00+00'::timestamptz, -420, -480),
  ('2025-03-09 08:00+00'::timestamptz, '2025-03-09 08:00+00'::timestamptz + interval '23 hours', '2025-03-09 10:00+00'::timestamptz, -480, -420)
) as day(first_ts, end_ts, cutover, pre, post),
     generate_series(day.first_ts, day.end_ts - interval '1 hour', interval '1 hour') as ts,
     unnest(array['active_energy', 'basal_energy']::health.hourly_metric[]) as m;

select tests.eq('fall-back day has 25 buckets', (select count(*) from health.metric_hourly where metric = 'active_energy' and local_date = '2025-11-02'), 25::bigint);
select tests.eq('spring-forward day has 23 buckets', (select count(*) from health.metric_hourly where metric = 'active_energy' and local_date = '2025-03-09'), 23::bigint);
select tests.eq('v_daily_summary reports 25 hours of coverage', (select coverage_hours from api.v_daily_summary where local_date = '2025-11-02'), 25::bigint);
select tests.eq('v_daily_summary reports 23 hours of coverage', (select coverage_hours from api.v_daily_summary where local_date = '2025-03-09'), 23::bigint);

rollback;
