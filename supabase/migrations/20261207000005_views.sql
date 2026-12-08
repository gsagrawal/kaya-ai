-- Views in schema api: everything mcp_reader can read (docs/04-data-model.md section 4).
-- All are security_invoker, so base-table privileges and RLS apply to the caller, and all exclude
-- soft-deleted rows. None expose ingest columns, UUIDs of sleep or body samples, or free text.

-- Workouts --------------------------------------------------------------------------------------
create view api.v_workouts with (security_invoker = true) as
select uuid, type, start_at, end_at, tz_offset_min, local_date, duration_s, distance_km,
       active_kcal, total_kcal, avg_hr, max_hr, min_hr, intensity_met, is_indoor
from health.workout
where not is_deleted;

-- Sleep: one row per session (a night or a nap) --------------------------------------------------
-- A session breaks where the gap since the latest end of all earlier segments is at least 3 hours
-- (the running maximum copes with overlapping segments such as in_bed). A session belongs to the
-- local date of its last end_at, using the offset recorded on that segment.
-- Stage hours are plain sums per stage; total_h excludes awake and in_bed. Overlapping segments of the
-- same stage (for example two sources recording one night) are NOT de-duplicated, so the app must send
-- one source's sleep.
create view api.v_sleep with (security_invoker = true) as
with ordered as (
  select *,
         max(end_at) over w as prev_end
  from health.sleep_segment
  where not is_deleted
  window w as (order by start_at, end_at, uuid rows between unbounded preceding and 1 preceding)
),
numbered as (
  select *,
         sum((prev_end is null or start_at - prev_end >= interval '3 hours')::int)
           over (order by start_at, end_at, uuid) as session_no
  from ordered
),
sized as (
  select *, extract(epoch from end_at - start_at) / 3600 as hours
  from numbered
)
select
  health.local_date(max(end_at), (array_agg(tz_offset_min order by end_at desc, start_at desc))[1]) as night_date,
  min(start_at) as sleep_start,
  max(end_at)   as sleep_end,
  round(sum(hours) filter (where stage in ('core', 'deep', 'rem', 'asleep_unspecified')), 2) as total_h,
  round(coalesce(sum(hours) filter (where stage = 'core'), 0), 2)     as core_h,
  round(coalesce(sum(hours) filter (where stage = 'deep'), 0), 2)     as deep_h,
  round(coalesce(sum(hours) filter (where stage = 'rem'), 0), 2)      as rem_h,
  round(coalesce(sum(hours) filter (where stage = 'awake'), 0), 2)    as awake_h,
  round(coalesce(sum(hours) filter (where stage = 'in_bed'), 0), 2)   as in_bed_h
from sized
group by session_no;

-- Blood pressure, with a fixed-threshold category (AHA bands; descriptive, not medical advice) ----
create view api.v_blood_pressure with (security_invoker = true) as
select measured_at, local_date, systolic, diastolic,
       case
         when systolic > 180 or diastolic > 120 then 'crisis'
         when systolic >= 140 or diastolic >= 90 then 'stage_2'
         when systolic >= 130 or diastolic >= 80 then 'stage_1'
         when systolic >= 120 then 'elevated'
         else 'normal'
       end as classification
from health.blood_pressure_reading
where not is_deleted;

-- Body measurements and resting heart rate samples ------------------------------------------------
create view api.v_body with (security_invoker = true) as
select metric, measured_at, local_date, value,
       case metric
         when 'resting_heart_rate' then 'bpm'
         when 'vo2_max'            then 'mL/kg/min'
         when 'weight'             then 'kg'
         when 'body_fat'           then 'percent'
         when 'waist'              then 'cm'
       end as unit
from health.quantity_sample
where not is_deleted;

-- One row per local date ---------------------------------------------------------------------------
-- Notes:
--  * hr_avg is the mean of hourly averages, so it is approximate.
--  * total_kcal needs at least 20 hours of both active and basal energy; coverage_hours is the
--    smaller of the two counts, so a caller can see why it is null.
--  * "last of day" values (weight, body fat, ...) take the latest sample of the local date.
--  * "today" is the local date of now() in the offset of the newest hourly bucket (the phone's zone);
--    that date is flagged is_partial.
create view api.v_daily_summary with (security_invoker = true) as
with today as (
  select ((now() at time zone 'UTC') + make_interval(mins => coalesce(
           (select tz_offset_min from health.metric_hourly where not is_deleted
            order by bucket_start desc limit 1), 0)::int))::date as local_date
),
hourly as (
  select local_date,
         sum(qty) filter (where metric = 'steps')         as steps,
         sum(qty) filter (where metric = 'active_energy') as active_kcal,
         sum(qty) filter (where metric = 'basal_energy')  as basal_kcal,
         count(*) filter (where metric = 'active_energy') as active_hours,
         count(*) filter (where metric = 'basal_energy')  as basal_hours,
         min(min_val)           as hr_min,
         round(avg(avg_val), 1) as hr_avg,
         max(max_val)           as hr_max
  from health.metric_hourly
  where not is_deleted
  group by local_date
),
samples as (
  select local_date,
         (array_agg(value order by measured_at desc) filter (where metric = 'resting_heart_rate'))[1] as resting_hr,
         (array_agg(value order by measured_at desc) filter (where metric = 'weight'))[1]             as weight_kg,
         (array_agg(value order by measured_at desc) filter (where metric = 'body_fat'))[1]           as body_fat_pct,
         (array_agg(value order by measured_at desc) filter (where metric = 'waist'))[1]              as waist_cm,
         (array_agg(value order by measured_at desc) filter (where metric = 'vo2_max'))[1]            as vo2_max
  from health.quantity_sample
  where not is_deleted
  group by local_date
),
workouts as (
  select local_date, count(*) as workouts_count, round(sum(duration_s) / 60.0, 1) as workouts_minutes
  from health.workout
  where not is_deleted
  group by local_date
),
sleep as (
  select night_date as local_date, round(sum(total_h), 2) as sleep_total_h
  from api.v_sleep
  group by night_date
),
bp as (
  select local_date, round(avg(systolic), 0) as bp_systolic, round(avg(diastolic), 0) as bp_diastolic
  from health.blood_pressure_reading
  where not is_deleted
  group by local_date
),
dates as (
  select local_date from hourly
  union select local_date from samples
  union select local_date from workouts
  union select local_date from sleep
  union select local_date from bp
)
select d.local_date,
       h.steps,
       h.active_kcal,
       h.basal_kcal,
       case when least(h.active_hours, h.basal_hours) >= 20 then h.active_kcal + h.basal_kcal end as total_kcal,
       least(coalesce(h.active_hours, 0), coalesce(h.basal_hours, 0)) as coverage_hours,
       h.hr_min, h.hr_avg, h.hr_max,
       s.resting_hr,
       sl.sleep_total_h,
       coalesce(w.workouts_count, 0)   as workouts_count,
       coalesce(w.workouts_minutes, 0) as workouts_minutes,
       s.weight_kg, s.body_fat_pct, s.waist_cm, s.vo2_max,
       bp.bp_systolic, bp.bp_diastolic,
       d.local_date = (select local_date from today) as is_partial
from dates d
left join hourly   h  using (local_date)
left join samples  s  using (local_date)
left join workouts w  using (local_date)
left join sleep    sl using (local_date)
left join bp          using (local_date);

-- Uniform long series for trend queries ---------------------------------------------------------
create view api.v_metric_series with (security_invoker = true) as
select m.metric, d.local_date, m.unit, m.value, m.min_value, m.max_value, d.is_partial
from api.v_daily_summary d
cross join lateral (values
  ('steps'::text,              'count'::text, d.steps,            null::numeric, null::numeric),
  ('active_energy',            'kcal',        d.active_kcal,      null,          null),
  ('basal_energy',             'kcal',        d.basal_kcal,       null,          null),
  ('total_energy',             'kcal',        d.total_kcal,       null,          null),
  ('heart_rate',               'bpm',         d.hr_avg,           d.hr_min,      d.hr_max),
  ('resting_heart_rate',       'bpm',         d.resting_hr,       null,          null),
  ('sleep',                    'hours',       d.sleep_total_h,    null,          null),
  ('workout_minutes',          'minutes',     d.workouts_minutes, null,          null),
  ('weight',                   'kg',          d.weight_kg,        null,          null),
  ('body_fat',                 'percent',     d.body_fat_pct,     null,          null),
  ('waist',                    'cm',          d.waist_cm,         null,          null),
  ('vo2_max',                  'mL/kg/min',   d.vo2_max,          null,          null),
  ('blood_pressure_systolic',  'mmHg',        d.bp_systolic,      null,          null),
  ('blood_pressure_diastolic', 'mmHg',        d.bp_diastolic,     null,          null)
) as m(metric, unit, value, min_value, max_value)
where m.value is not null;

-- Freshness per stream ------------------------------------------------------------------------------
-- hours_stale is time since the last accepted batch for the stream, not since the last sample.
create view api.v_sync_status with (security_invoker = true) as
with samples as (
  select 'hourly'::health.stream as stream, min(bucket_start) as first_sample_at, max(bucket_start) as last_sample_at
    from health.metric_hourly where not is_deleted
  union all
  select 'workouts', min(start_at), max(end_at) from health.workout where not is_deleted
  union all
  select 'sleep', min(start_at), max(end_at) from health.sleep_segment where not is_deleted
  union all
  select 'quantity', min(measured_at), max(measured_at) from health.quantity_sample where not is_deleted
  union all
  select 'blood_pressure', min(measured_at), max(measured_at) from health.blood_pressure_reading where not is_deleted
),
ingested as (
  select stream, max(received_at) as last_ingested_at
  from health.ingest_batch
  where status in ('ok', 'partial')
  group by stream
)
select s.stream, s.first_sample_at, s.last_sample_at, i.last_ingested_at,
       round(extract(epoch from now() - i.last_ingested_at) / 3600, 1) as hours_stale
from samples s
left join ingested i using (stream);

grant select on all tables in schema api to mcp_reader;
-- Views added by later migrations are readable too, without a per-view grant.
alter default privileges in schema api grant select on tables to mcp_reader;
