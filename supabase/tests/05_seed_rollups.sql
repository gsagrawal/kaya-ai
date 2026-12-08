-- Expected rollups on the synthetic seed (supabase/seed/seed.sql), read the way the MCP server reads:
-- as mcp_reader, through the api views. Needs a freshly reset database.
begin;
\ir support/helpers.sql
set local role mcp_reader;

select tests.eq('7 days in the summary', (select count(*) from api.v_daily_summary), 7::bigint);
select tests.eq('no day is partial', (select bool_or(is_partial) from api.v_daily_summary), false);

-- A plain day: 12 h of steps, 24 h of both energies, uniform heart rate.
select tests.eq('03-01 steps', (select steps from api.v_daily_summary where local_date = '2025-03-01'), 4800::numeric);
select tests.eq('03-01 active', (select active_kcal from api.v_daily_summary where local_date = '2025-03-01'), 720::numeric);
select tests.eq('03-01 basal', (select basal_kcal from api.v_daily_summary where local_date = '2025-03-01'), 1680::numeric);
select tests.eq('03-01 total', (select total_kcal from api.v_daily_summary where local_date = '2025-03-01'), 2400::numeric);
select tests.eq('03-01 coverage', (select coverage_hours from api.v_daily_summary where local_date = '2025-03-01'), 24::bigint);
select tests.eq('03-01 hr min/avg/max', (select array[hr_min, hr_avg, hr_max] from api.v_daily_summary where local_date = '2025-03-01'), array[50, 70.0, 110]::numeric[]);
select tests.eq('03-01 resting hr', (select resting_hr from api.v_daily_summary where local_date = '2025-03-01'), 60::numeric);
select tests.eq('03-01 has no sleep (the first night ends on 03-02)', (select sleep_total_h from api.v_daily_summary where local_date = '2025-03-01'), null::numeric);

-- Run, heart-rate spike, a night and two blood-pressure readings.
select tests.eq('03-02 hr max with the spike', (select hr_max from api.v_daily_summary where local_date = '2025-03-02'), 150::numeric);
select tests.eq('03-02 hr avg of hourly averages', (select hr_avg from api.v_daily_summary where local_date = '2025-03-02'), 70.2::numeric);
select tests.eq('03-02 sleep', (select sleep_total_h from api.v_daily_summary where local_date = '2025-03-02'), 7.00::numeric);
select tests.eq('03-02 workouts', (select array[workouts_count, workouts_minutes] from api.v_daily_summary where local_date = '2025-03-02'), array[1, 45.0]::numeric[]);
select tests.eq('03-02 blood pressure mean', (select array[bp_systolic, bp_diastolic] from api.v_daily_summary where local_date = '2025-03-02'), array[126, 81]::numeric[]);

-- Two weights (latest wins), body fat, waist, a night plus a nap, a strength session.
select tests.eq('03-04 weight is the later reading', (select weight_kg from api.v_daily_summary where local_date = '2025-03-04'), 71.9::numeric);
select tests.eq('03-04 body fat', (select body_fat_pct from api.v_daily_summary where local_date = '2025-03-04'), 18.5::numeric);
select tests.eq('03-04 waist', (select waist_cm from api.v_daily_summary where local_date = '2025-03-04'), 84::numeric);
select tests.eq('03-04 sleep = night + nap', (select sleep_total_h from api.v_daily_summary where local_date = '2025-03-04'), 7.67::numeric);
select tests.eq('03-04 workout minutes', (select workouts_minutes from api.v_daily_summary where local_date = '2025-03-04'), 60.0::numeric);
select tests.eq('03-05 vo2 max', (select vo2_max from api.v_daily_summary where local_date = '2025-03-05'), 44.2::numeric);

-- Incomplete energy coverage.
select tests.eq('03-07 basal covers 12 h only', (select basal_kcal from api.v_daily_summary where local_date = '2025-03-07'), 840::numeric);
select tests.eq('03-07 total_kcal is null', (select total_kcal from api.v_daily_summary where local_date = '2025-03-07'), null::numeric);
select tests.eq('03-07 coverage_hours', (select coverage_hours from api.v_daily_summary where local_date = '2025-03-07'), 12::bigint);

-- Sleep: six nights and one nap, all at +05:30.
select tests.eq('7 sleep sessions', (select count(*) from api.v_sleep), 7::bigint);
select tests.eq('first night stages',
  (select array[total_h, core_h, deep_h, rem_h, awake_h, in_bed_h] from api.v_sleep where night_date = '2025-03-02'),
  array[7.00, 4.00, 1.50, 1.50, 0.50, 8.00]::numeric[]);
select tests.eq('first night starts 22:30 local the evening before', (select sleep_start from api.v_sleep where night_date = '2025-03-02'), timestamptz '2025-03-01 17:00+00');

-- Other views.
select tests.eq('3 workouts', (select count(*) from api.v_workouts), 3::bigint);
select tests.eq('run distance', (select distance_km from api.v_workouts where type = 'running'), 6.2::numeric);
select tests.eq('strength is indoor', (select is_indoor from api.v_workouts where type = 'strength'), true);
select tests.eq('3 blood-pressure readings', (select count(*) from api.v_blood_pressure), 3::bigint);
select tests.eq('classes', (select array_agg(classification order by measured_at) from api.v_blood_pressure), array['normal', 'stage_1', 'stage_2']);
select tests.eq('12 body samples', (select count(*) from api.v_body), 12::bigint);
select tests.eq('body units', (select unit from api.v_body where metric = 'vo2_max'), 'mL/kg/min');
select tests.eq('series: one steps point per day', (select count(*) from api.v_metric_series where metric = 'steps'), 7::bigint);
select tests.eq('series: total_energy skips the day with partial coverage', (select count(*) from api.v_metric_series where metric = 'total_energy'), 6::bigint);

-- Sync status: all five streams, first and last samples, ingested once.
select tests.eq('5 streams reported', (select count(*) from api.v_sync_status), 5::bigint);
select tests.eq('hourly first sample is local midnight 03-01', (select first_sample_at from api.v_sync_status where stream = 'hourly'), timestamptz '2025-02-28 18:30+00');
select tests.eq('hourly last sample is 23:00 local 03-07', (select last_sample_at from api.v_sync_status where stream = 'hourly'), timestamptz '2025-03-07 17:30+00');
select tests.eq('last ingested', (select last_ingested_at from api.v_sync_status where stream = 'sleep'), timestamptz '2025-03-08 06:00+00');
select tests.eq('hours_stale is computed', (select min(hours_stale) > 0 from api.v_sync_status), true);

rollback;
