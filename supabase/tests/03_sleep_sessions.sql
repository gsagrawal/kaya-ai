-- Night and session logic of api.v_sleep (docs/04 section 2.6): a session breaks at a gap of 3 hours or
-- more, and belongs to the local date of its last end_at.
begin;
\ir support/helpers.sql
select tests.wipe();
select set_config('t.batch', tests.new_batch('sleep')::text, true);

-- Adds one segment; times are UTC unless an offset is given.
create function pg_temp.seg(start_ts text, end_ts text, stage_name health.sleep_stage, off int default 0)
returns void language sql as $$
  insert into health.sleep_segment (uuid, start_at, end_at, tz_offset_min, stage, ingest_batch_id)
  values (gen_random_uuid(), start_ts::timestamptz, end_ts::timestamptz, off, stage_name, current_setting('t.batch')::uuid)
$$;

-- A gap of exactly 3 hours splits a session; 2h59 does not.
select pg_temp.seg('2025-01-10 22:00', '2025-01-10 23:00', 'core');
select pg_temp.seg('2025-01-11 02:00', '2025-01-11 06:00', 'core');
select pg_temp.seg('2025-01-20 22:00', '2025-01-20 23:00', 'core');
select pg_temp.seg('2025-01-21 01:59', '2025-01-21 06:00', 'core');
select tests.eq('gap of exactly 3 h makes two sessions', (select count(*) from api.v_sleep where sleep_start < '2025-01-12'), 2::bigint);
select tests.eq('gap of 2 h 59 min stays one session', (select count(*) from api.v_sleep where sleep_start > '2025-01-12'), 1::bigint);
select tests.eq('the later session of a split night owns its own date', (select night_date from api.v_sleep where sleep_start = '2025-01-11 02:00+00'), date '2025-01-11');
select tests.eq('the earlier session of a split night keeps its own end date', (select night_date from api.v_sleep where sleep_start = '2025-01-10 22:00+00'), date '2025-01-10');

-- A night crossing midnight belongs to the morning it ends; stage hours are summed per stage.
select pg_temp.seg('2025-02-01 22:00', '2025-02-02 06:00', 'in_bed');
select pg_temp.seg('2025-02-01 23:00', '2025-02-02 02:00', 'core');
select pg_temp.seg('2025-02-02 02:00', '2025-02-02 03:30', 'deep');
select pg_temp.seg('2025-02-02 03:30', '2025-02-02 05:00', 'rem');
select pg_temp.seg('2025-02-02 05:00', '2025-02-02 05:30', 'asleep_unspecified');
select pg_temp.seg('2025-02-02 05:30', '2025-02-02 06:00', 'awake');
select tests.eq('midnight-crossing night: date of last end', (select night_date from api.v_sleep where sleep_start = '2025-02-01 22:00+00'), date '2025-02-02');
select tests.eq('night start', (select sleep_start from api.v_sleep where night_date = '2025-02-02'), timestamptz '2025-02-01 22:00+00');
select tests.eq('night end', (select sleep_end from api.v_sleep where night_date = '2025-02-02'), timestamptz '2025-02-02 06:00+00');
select tests.eq('total_h = core + deep + rem + asleep_unspecified', (select total_h from api.v_sleep where night_date = '2025-02-02'), 6.50::numeric);
select tests.eq('core_h', (select core_h from api.v_sleep where night_date = '2025-02-02'), 3.00::numeric);
select tests.eq('deep_h', (select deep_h from api.v_sleep where night_date = '2025-02-02'), 1.50::numeric);
select tests.eq('rem_h', (select rem_h from api.v_sleep where night_date = '2025-02-02'), 1.50::numeric);
select tests.eq('awake_h', (select awake_h from api.v_sleep where night_date = '2025-02-02'), 0.50::numeric);
select tests.eq('in_bed_h', (select in_bed_h from api.v_sleep where night_date = '2025-02-02'), 8.00::numeric);

-- A short segment lying inside a long one must not create a false gap (running maximum of end times).
select pg_temp.seg('2025-02-10 22:00', '2025-02-11 06:00', 'in_bed');
select pg_temp.seg('2025-02-10 23:00', '2025-02-10 23:30', 'core');
select pg_temp.seg('2025-02-11 05:00', '2025-02-11 05:30', 'core');
select tests.eq('segment inside a long one stays in the session', (select count(*) from api.v_sleep where sleep_start = '2025-02-10 22:00+00'), 1::bigint);

-- 2h30 after the session's end joins it; 3h30 starts a new one (a nap).
select pg_temp.seg('2025-02-11 08:30', '2025-02-11 08:50', 'asleep_unspecified');
select pg_temp.seg('2025-02-11 13:30', '2025-02-11 14:10', 'asleep_unspecified');
select tests.eq('segment 2 h 30 min after the end extends the night', (select sleep_end from api.v_sleep where sleep_start = '2025-02-10 22:00+00'), timestamptz '2025-02-11 08:50+00');
select tests.eq('nap is its own session', (select total_h from api.v_sleep where sleep_start = '2025-02-11 13:30+00'), 0.67::numeric);

-- The date uses the offset recorded on the last segment: 19:00 UTC at +05:30 is 00:30 the next day.
select pg_temp.seg('2025-03-01 15:00', '2025-03-01 17:00', 'core', 0);
select pg_temp.seg('2025-03-01 17:00', '2025-03-01 19:00', 'deep', 330);
select tests.eq('date follows the offset of the last segment', (select night_date from api.v_sleep where sleep_start = '2025-03-01 15:00+00'), date '2025-03-02');

-- Soft-deleted segments are ignored, including as bridges between two sessions.
select pg_temp.seg('2025-04-01 20:00', '2025-04-01 21:00', 'core');
select pg_temp.seg('2025-04-01 22:30', '2025-04-01 23:30', 'core');
select pg_temp.seg('2025-04-02 00:30', '2025-04-02 06:00', 'core');
select tests.eq('with the middle segment live, one session', (select count(*) from api.v_sleep where sleep_start >= '2025-04-01'), 1::bigint);
update health.sleep_segment set is_deleted = true where start_at = '2025-04-01 22:30+00';
select tests.eq('with the middle segment deleted, two sessions', (select count(*) from api.v_sleep where sleep_start >= '2025-04-01'), 2::bigint);

-- The daily summary adds a night and a nap that end on the same local date.
select tests.eq('sleep_total_h adds night and nap of the same date', (select sleep_total_h from api.v_daily_summary where local_date = '2025-02-11'), 2.00::numeric);
rollback;
