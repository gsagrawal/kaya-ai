-- Synthetic seed data. Every value below is INVENTED for tests and local development; it is not
-- real health data and does not describe any real person.
-- Seven local days, 2025-03-01 to 2025-03-07, recorded at UTC+05:30 (offset 330). Deterministic:
-- no random(), fixed ids, so tests can assert exact rollups (see tests/05_seed_rollups.sql).

-- Local wall-clock time at +05:30 -> instant.
create function pg_temp.at_ist(local_ts timestamp) returns timestamptz
language sql immutable as $$ select (local_ts at time zone 'UTC') - interval '330 minutes' $$;

-- One accepted batch per stream.
insert into health.ingest_batch (id, client_batch_id, received_at, stream, status, n_received, n_upserted)
select md5('seed-batch-' || s)::uuid, md5('seed-client-batch-' || s)::uuid,
       '2025-03-08 06:00+00', s::health.stream, 'ok', 0, 0
from unnest(array['hourly', 'workouts', 'sleep', 'quantity', 'blood_pressure']) as s;

-- Hourly: per day, steps 400/h for local hours 8-19 (4,800/day); active 30 kcal/h and basal 70 kcal/h
-- for all 24 hours (total 2,400/day); heart rate 50/70/110. Exceptions, for the tests:
--   * 2025-03-07 has basal energy for hours 0-11 only, so total_kcal must be null (coverage 12 h)
--   * 2025-03-02 hour 12 has a heart-rate spike (max 150, avg 75)
with days as (select generate_series(date '2025-03-01', date '2025-03-07', interval '1 day')::date as d),
     hours as (select generate_series(0, 23) as h),
     slots as (select d, h, pg_temp.at_ist(d + make_interval(hours => h)) as bucket_start from days, hours),
     batch as (select md5('seed-batch-hourly')::uuid as id)
insert into health.metric_hourly (metric, bucket_start, tz_offset_min, qty, min_val, avg_val, max_val, ingest_batch_id)
select 'steps'::health.hourly_metric, bucket_start, 330::smallint, 400::numeric, null::numeric, null::numeric, null::numeric, batch.id from slots, batch where h between 8 and 19
union all
select 'active_energy', bucket_start, 330, 30, null, null, null, batch.id from slots, batch
union all
select 'basal_energy', bucket_start, 330, 70, null, null, null, batch.id from slots, batch
  where d <> date '2025-03-07' or h <= 11
union all
select 'heart_rate', bucket_start, 330, null, 50,
       case when d = date '2025-03-02' and h = 12 then 75 else 70 end,
       case when d = date '2025-03-02' and h = 12 then 150 else 110 end,
       batch.id
from slots, batch;

-- Sparse measurements. Two weights on 2025-03-04 so "last of day" is testable (the later one wins).
insert into health.quantity_sample (uuid, metric, measured_at, tz_offset_min, value, ingest_batch_id)
select md5('seed-q-' || k)::uuid, m::health.quantity_metric, pg_temp.at_ist(t), 330, v, md5('seed-batch-quantity')::uuid
from (values
  ('rhr-1', 'resting_heart_rate', timestamp '2025-03-01 07:00', 60),
  ('rhr-2', 'resting_heart_rate', timestamp '2025-03-02 07:00', 59),
  ('rhr-3', 'resting_heart_rate', timestamp '2025-03-03 07:00', 58),
  ('rhr-4', 'resting_heart_rate', timestamp '2025-03-04 07:00', 58),
  ('rhr-5', 'resting_heart_rate', timestamp '2025-03-05 07:00', 57),
  ('rhr-6', 'resting_heart_rate', timestamp '2025-03-06 07:00', 57),
  ('rhr-7', 'resting_heart_rate', timestamp '2025-03-07 07:00', 56),
  ('weight-1', 'weight', timestamp '2025-03-04 07:10', 72.4),
  ('weight-2', 'weight', timestamp '2025-03-04 21:30', 71.9),
  ('bodyfat-1', 'body_fat', timestamp '2025-03-04 07:10', 18.5),
  ('waist-1', 'waist', timestamp '2025-03-04 07:15', 84),
  ('vo2-1', 'vo2_max', timestamp '2025-03-05 08:00', 44.2)
) as q(k, m, t, v);

-- Blood pressure: two readings on 03-02 (daily mean 126/81), one on 03-05.
insert into health.blood_pressure_reading (uuid, measured_at, tz_offset_min, systolic, diastolic, ingest_batch_id)
select md5('seed-bp-' || k)::uuid, pg_temp.at_ist(t), 330, sys, dia, md5('seed-batch-blood_pressure')::uuid
from (values
  ('1', timestamp '2025-03-02 07:30', 118, 76),
  ('2', timestamp '2025-03-02 20:00', 134, 86),
  ('3', timestamp '2025-03-05 07:30', 145, 92)
) as b(k, t, sys, dia);

-- Sleep: one night ending each morning 03-02 to 03-07, 22:30 to 06:30 (7 h asleep, 0.5 h awake,
-- 8 h in bed), plus a 40-minute nap on 03-04 (its own session, same date as that morning's night).
-- Offsets below are minutes from local midnight of the day BEFORE the morning the night ends.
insert into health.sleep_segment (uuid, start_at, end_at, tz_offset_min, stage, ingest_batch_id)
select md5('seed-sleep-' || m::date || '-' || s.stage || '-' || s.from_min)::uuid,
       pg_temp.at_ist((m::date - 1) + make_interval(mins => s.from_min)),
       pg_temp.at_ist((m::date - 1) + make_interval(mins => s.to_min)),
       330, s.stage::health.sleep_stage, md5('seed-batch-sleep')::uuid
from generate_series(date '2025-03-02', date '2025-03-07', interval '1 day') as m,
     (values ('in_bed', 1350, 1830), ('core', 1380, 1560), ('deep', 1560, 1650),
             ('rem', 1650, 1740), ('core', 1740, 1800), ('awake', 1800, 1830)) as s(stage, from_min, to_min);
insert into health.sleep_segment (uuid, start_at, end_at, tz_offset_min, stage, ingest_batch_id)
values (md5('seed-sleep-nap')::uuid, pg_temp.at_ist('2025-03-04 14:00'), pg_temp.at_ist('2025-03-04 14:40'),
        330, 'asleep_unspecified', md5('seed-batch-sleep')::uuid);

-- Workouts: a run, an indoor strength session and a walk.
insert into health.workout (uuid, type, start_at, end_at, tz_offset_min, duration_s, distance_km,
                            active_kcal, total_kcal, avg_hr, max_hr, min_hr, intensity_met, is_indoor, ingest_batch_id)
select md5('seed-workout-' || k)::uuid, ty::health.workout_type, pg_temp.at_ist(t), pg_temp.at_ist(t) + make_interval(secs => dur),
       330, dur, dist, act, tot, ahr, mhr, nhr, met, indoor, md5('seed-batch-workouts')::uuid
from (values
  ('run',      'running',  timestamp '2025-03-02 06:30', 2700, 6.2,  410, 470, 152, 176, 98,  9.8,  false),
  ('strength', 'strength', timestamp '2025-03-04 18:00', 3600, null, 300, 360, 118, 150, 80,  5.0,  true),
  ('walk',     'walking',  timestamp '2025-03-06 07:00', 1800, 2.1,  90,  130, 105, 124, 78,  3.5,  false)
) as w(k, ty, t, dur, dist, act, tot, ahr, mhr, nhr, met, indoor);
