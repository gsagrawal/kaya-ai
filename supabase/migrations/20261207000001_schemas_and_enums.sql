-- Schemas, enums and helpers. See docs/04-data-model.md.
--   health : tables, never exposed through the Supabase Data API
--   api    : read-only views, the only thing mcp_reader can see

create schema health;
create schema api;

-- Nobody gets in by default; later migrations grant per role.
revoke all on schema health, api from public;

create type health.stream as enum ('hourly', 'workouts', 'sleep', 'quantity', 'blood_pressure');
create type health.batch_status as enum ('ok', 'partial', 'failed');
create type health.hourly_metric as enum ('steps', 'active_energy', 'basal_energy', 'heart_rate');
create type health.quantity_metric as enum ('resting_heart_rate', 'vo2_max', 'weight', 'body_fat', 'waist');
create type health.sleep_stage as enum ('in_bed', 'asleep_unspecified', 'awake', 'core', 'deep', 'rem');
-- Allowlist of workout types; the ingest service maps unknown activity numbers to 'other'.
create type health.workout_type as enum (
  'running', 'walking', 'cycling', 'swimming', 'hiit', 'strength', 'yoga', 'hiking',
  'rowing', 'elliptical', 'stairs', 'pilates', 'dance', 'other'
);
create type health.audit_status as enum ('ok', 'rejected', 'error');

-- Local calendar date of an instant, given the UTC offset (minutes) in effect when it was recorded.
-- Used by generated columns, so the date can never disagree with the timestamp and offset.
create function health.local_date(ts timestamptz, tz_offset_min smallint)
returns date
language sql immutable parallel safe
as $$ select ((ts at time zone 'UTC') + make_interval(mins => tz_offset_min))::date $$;

-- True for a small JSON object whose values are all non-negative whole numbers (3 or 3.0), e.g. {"bad_date": 3}.
-- Used to keep ingest_batch.reject_summary to counts by reason code, never raw values.
create function health.is_count_map(j jsonb)
returns boolean
language sql immutable parallel safe
as $$
  select jsonb_typeof(j) = 'object'
     and pg_column_size(j) <= 1024
     and not exists (
       select 1 from jsonb_each(j) as e(k, v)
       where case when jsonb_typeof(e.v) = 'number'
                  then e.v::text::numeric <> trunc(e.v::text::numeric) or e.v::text::numeric < 0
                  else true end
     )
$$;

-- Keeps updated_at honest on every UPDATE, whatever the writer sends.
create function health.touch_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.updated_at := now();
  return new;
end
$$;
