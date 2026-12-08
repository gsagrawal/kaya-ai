-- Daily rollups on scenario data built inside the test (docs/04 section 4).
begin;
\ir support/helpers.sql
select tests.wipe();
select set_config('t.batch', tests.new_batch()::text, true);

-- n hourly rows of a metric starting at local midnight (UTC offset 0) of the given day.
create function pg_temp.hours(day date, m health.hourly_metric, n int, q numeric) returns void
language sql as $$
  insert into health.metric_hourly (metric, bucket_start, tz_offset_min, qty, ingest_batch_id)
  select m, day + make_interval(hours => h), 0, q, current_setting('t.batch')::uuid
  from generate_series(0, n - 1) as h
$$;

-- total_kcal needs 20 hours of BOTH energy metrics.
select pg_temp.hours('2025-01-01', 'active_energy', 24, 30);
select pg_temp.hours('2025-01-01', 'basal_energy', 19, 70);
select pg_temp.hours('2025-01-02', 'active_energy', 20, 30);
select pg_temp.hours('2025-01-02', 'basal_energy', 20, 70);
select pg_temp.hours('2025-01-03', 'active_energy', 19, 30);
select pg_temp.hours('2025-01-03', 'basal_energy', 24, 70);
select tests.eq('19 h of basal energy: total_kcal is null', (select total_kcal from api.v_daily_summary where local_date = '2025-01-01'), null::numeric);
select tests.eq('... and coverage_hours says why', (select coverage_hours from api.v_daily_summary where local_date = '2025-01-01'), 19::bigint);
select tests.eq('20 h of both: total_kcal is active + basal', (select total_kcal from api.v_daily_summary where local_date = '2025-01-02'), 2000::numeric);
select tests.eq('19 h of active energy: total_kcal is null', (select total_kcal from api.v_daily_summary where local_date = '2025-01-03'), null::numeric);
select tests.eq('the parts are still reported when the total is null', (select active_kcal from api.v_daily_summary where local_date = '2025-01-03'), 570::numeric);

-- Soft-deleted hours drop out of sums and coverage.
update health.metric_hourly set is_deleted = true
where metric = 'basal_energy' and bucket_start = '2025-01-02 00:00+00';
select tests.eq('deleted hour leaves the sum', (select basal_kcal from api.v_daily_summary where local_date = '2025-01-02'), 1330::numeric);
select tests.eq('deleted hour leaves the coverage, so the total goes null', (select total_kcal from api.v_daily_summary where local_date = '2025-01-02'), null::numeric);

-- Steps and heart rate.
insert into health.metric_hourly (metric, bucket_start, tz_offset_min, qty, min_val, avg_val, max_val, ingest_batch_id)
select m, ts, 0, q, lo, mid, hi, current_setting('t.batch')::uuid
from (values
  ('steps'::health.hourly_metric,      timestamptz '2025-02-01 08:00+00', 1000::numeric, null::numeric, null::numeric, null::numeric),
  ('steps',                            '2025-02-01 09:00+00',             250,           null,          null,          null),
  ('heart_rate',                       '2025-02-01 08:00+00',             null,          55,            60,            90),
  ('heart_rate',                       '2025-02-01 09:00+00',             null,          48,            71,            130)
) as t(m, ts, q, lo, mid, hi);
select tests.eq('steps are summed', (select steps from api.v_daily_summary where local_date = '2025-02-01'), 1250::numeric);
select tests.eq('hr_min is the lowest minimum', (select hr_min from api.v_daily_summary where local_date = '2025-02-01'), 48::numeric);
select tests.eq('hr_max is the highest maximum', (select hr_max from api.v_daily_summary where local_date = '2025-02-01'), 130::numeric);
select tests.eq('hr_avg is the mean of hourly averages', (select hr_avg from api.v_daily_summary where local_date = '2025-02-01'), 65.5::numeric);
select tests.eq('no sleep or workouts: sleep null, workouts zero',
  (select (sleep_total_h is null and workouts_count = 0 and workouts_minutes = 0) from api.v_daily_summary where local_date = '2025-02-01'), true);

-- "Last of day" for samples; a date with only a blood-pressure reading still gets a row.
insert into health.quantity_sample (uuid, metric, measured_at, tz_offset_min, value, ingest_batch_id)
values (gen_random_uuid(), 'weight', '2025-02-02 07:00+00', 0, 71.0, current_setting('t.batch')::uuid),
       (gen_random_uuid(), 'weight', '2025-02-02 20:00+00', 0, 70.5, current_setting('t.batch')::uuid);
insert into health.blood_pressure_reading (uuid, measured_at, tz_offset_min, systolic, diastolic, ingest_batch_id)
values (gen_random_uuid(), '2025-02-03 07:00+00', 0, 120, 80, current_setting('t.batch')::uuid),
       (gen_random_uuid(), '2025-02-03 19:00+00', 0, 131, 85, current_setting('t.batch')::uuid);
select tests.eq('weight is the latest of the day', (select weight_kg from api.v_daily_summary where local_date = '2025-02-02'), 70.5::numeric);
select tests.eq('blood pressure daily mean (systolic)', (select bp_systolic from api.v_daily_summary where local_date = '2025-02-03'), 126::numeric);
select tests.eq('blood-pressure-only day has a row', (select count(*) from api.v_daily_summary where local_date = '2025-02-03'), 1::bigint);

-- is_partial marks only today, in the offset of the newest hourly bucket.
insert into health.metric_hourly (metric, bucket_start, tz_offset_min, qty, ingest_batch_id)
values ('steps', date_trunc('hour', now()), 0, 5, current_setting('t.batch')::uuid);
select tests.eq('today is partial', (select is_partial from api.v_daily_summary where local_date = (now() at time zone 'UTC')::date), true);
select tests.eq('past days are not partial', (select bool_or(is_partial) from api.v_daily_summary where local_date < (now() at time zone 'UTC')::date), false);

-- v_metric_series is the same data, one row per metric and date.
select tests.eq('series carries steps', (select value from api.v_metric_series where metric = 'steps' and local_date = '2025-02-01'), 1250::numeric);
select tests.eq('series carries heart-rate min', (select min_value from api.v_metric_series where metric = 'heart_rate' and local_date = '2025-02-01'), 48::numeric);
select tests.eq('series carries heart-rate max', (select max_value from api.v_metric_series where metric = 'heart_rate' and local_date = '2025-02-01'), 130::numeric);
select tests.eq('series states the unit', (select unit from api.v_metric_series where metric = 'weight' and local_date = '2025-02-02'), 'kg');
select tests.eq('series omits metrics with no value', (select count(*) from api.v_metric_series where metric = 'vo2_max'), 0::bigint);
select tests.eq('series omits total_energy when it is null', (select count(*) from api.v_metric_series where metric = 'total_energy' and local_date = '2025-01-01'), 0::bigint);

-- v_blood_pressure thresholds, at and either side of each boundary.
insert into health.blood_pressure_reading (uuid, measured_at, tz_offset_min, systolic, diastolic, ingest_batch_id)
select gen_random_uuid(), '2025-03-01 00:00+00'::timestamptz + make_interval(mins => i), 0, sys, dia, current_setting('t.batch')::uuid
from (values (1, 119, 79), (2, 120, 79), (3, 129, 79), (4, 130, 70), (5, 119, 80), (6, 139, 89), (7, 140, 70),
             (8, 125, 90), (9, 180, 119), (10, 181, 100), (11, 150, 121)) as b(i, sys, dia);
select tests.eq('class ' || sys || '/' || dia, (select classification from api.v_blood_pressure where measured_at = '2025-03-01 00:00+00'::timestamptz + make_interval(mins => i)), expected)
from (values (1, 119, 79, 'normal'), (2, 120, 79, 'elevated'), (3, 129, 79, 'elevated'), (4, 130, 70, 'stage_1'),
             (5, 119, 80, 'stage_1'), (6, 139, 89, 'stage_1'), (7, 140, 70, 'stage_2'), (8, 125, 90, 'stage_2'),
             (9, 180, 119, 'stage_2'), (10, 181, 100, 'crisis'), (11, 150, 121, 'crisis')) as e(i, sys, dia, expected);

rollback;
