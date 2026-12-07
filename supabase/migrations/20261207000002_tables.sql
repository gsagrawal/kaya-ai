-- Tables in schema health (docs/04-data-model.md section 2).
-- Bounds mirror the validation table in docs/05-ingestion-design.md section 4 as a last line of defence.

-- 2.1 One row per received request ------------------------------------------------------------
create table health.ingest_batch (
  id               uuid primary key default gen_random_uuid(),
  client_batch_id  uuid not null unique,
  received_at      timestamptz not null default now(),
  stream           health.stream not null,
  installation_id  uuid,
  app_version      text check (char_length(app_version) <= 32),
  status           health.batch_status not null,
  n_received       int not null default 0 check (n_received >= 0),
  n_upserted       int not null default 0 check (n_upserted >= 0),
  n_deleted        int not null default 0 check (n_deleted >= 0),
  n_rejected       int not null default 0 check (n_rejected >= 0),
  reject_summary   jsonb not null default '{}' check (health.is_count_map(reject_summary)),  -- counts by reason code, never raw values
  duration_ms      int check (duration_ms >= 0)
);
create index ingest_batch_stream_received_idx on health.ingest_batch (stream, received_at desc);

-- 2.2 Exact request body, kept 14 days for replay and debugging ------------------------------
create table health.raw_payload (
  batch_id    uuid primary key references health.ingest_batch (id),
  body        jsonb not null,
  expires_at  timestamptz not null   -- always batch received_at + 14 days, set by the trigger below
);
create index raw_payload_expires_idx on health.raw_payload (expires_at);

-- The 14-day window starts at the batch's receipt, not at the write, so a late or repeated write cannot
-- extend it, and nothing can be attached to a batch whose window has closed.
create function health.set_payload_expiry()
returns trigger
language plpgsql
as $$
begin
  select received_at + interval '14 days' into new.expires_at
  from health.ingest_batch where id = new.batch_id;
  if new.expires_at <= clock_timestamp() then
    raise exception 'raw_payload retention window of batch % has closed', new.batch_id
      using errcode = 'check_violation';
  end if;
  return new;
end
$$;
create trigger set_expiry before insert on health.raw_payload
  for each row execute function health.set_payload_expiry();

-- 2.3 Hourly statistics -----------------------------------------------------------------------
create table health.metric_hourly (
  metric            health.hourly_metric not null,
  bucket_start      timestamptz not null,
  tz_offset_min     smallint not null check (tz_offset_min between -1080 and 1080),
  local_date        date generated always as (health.local_date(bucket_start, tz_offset_min)) stored,
  qty               numeric,   -- steps (count) or energy (kcal)
  min_val           numeric,   -- heart_rate only (bpm)
  avg_val           numeric,
  max_val           numeric,
  is_deleted        boolean not null default false,
  ingest_batch_id   uuid not null references health.ingest_batch (id),
  updated_at        timestamptz not null default now(),
  primary key (metric, bucket_start),
  -- the bucket starts on an hour boundary in its own offset
  constraint bucket_on_local_hour
    check ((extract(epoch from bucket_start) + tz_offset_min * 60) % 3600 = 0),
  -- cumulative metrics carry qty only, heart rate carries min/avg/max only
  constraint value_shape check (
    case metric
      when 'heart_rate' then qty is null and min_val is not null and avg_val is not null and max_val is not null
      else qty is not null and min_val is null and avg_val is null and max_val is null
    end),
  constraint value_bounds check (
    case metric
      when 'steps'         then qty between 0 and 20000
      when 'active_energy' then qty between 0 and 2000
      when 'basal_energy'  then qty between 0 and 2000
      when 'heart_rate'    then min_val >= 20 and max_val <= 260 and min_val <= avg_val and avg_val <= max_val
    end)
);
create index metric_hourly_local_date_idx on health.metric_hourly (local_date);

-- 2.4 Sparse measurements ---------------------------------------------------------------------
create table health.quantity_sample (
  uuid             uuid primary key,   -- HealthKit sample UUID
  metric           health.quantity_metric not null,
  measured_at      timestamptz not null,
  tz_offset_min    smallint not null check (tz_offset_min between -1080 and 1080),
  local_date       date generated always as (health.local_date(measured_at, tz_offset_min)) stored,
  value            numeric not null,   -- bpm, mL/kg/min, kg, percent 0-100, cm
  is_deleted       boolean not null default false,
  ingest_batch_id  uuid not null references health.ingest_batch (id),
  updated_at       timestamptz not null default now(),
  constraint value_bounds check (
    case metric
      when 'resting_heart_rate' then value between 25 and 150
      when 'vo2_max'            then value between 10 and 90
      when 'weight'             then value between 20 and 400
      when 'body_fat'           then value between 2 and 70
      when 'waist'              then value between 30 and 250
    end)
);
create index quantity_sample_metric_measured_idx on health.quantity_sample (metric, measured_at);

-- 2.5 Blood pressure --------------------------------------------------------------------------
create table health.blood_pressure_reading (
  uuid             uuid primary key,   -- UUID of the HealthKit correlation
  measured_at      timestamptz not null,
  tz_offset_min    smallint not null check (tz_offset_min between -1080 and 1080),
  local_date       date generated always as (health.local_date(measured_at, tz_offset_min)) stored,
  systolic         smallint not null check (systolic between 50 and 260),
  diastolic        smallint not null check (diastolic between 30 and 160),
  is_deleted       boolean not null default false,
  ingest_batch_id  uuid not null references health.ingest_batch (id),
  updated_at       timestamptz not null default now(),
  check (diastolic < systolic)
);
create index blood_pressure_measured_idx on health.blood_pressure_reading (measured_at);

-- 2.6 Sleep segments (nights are derived in api.v_sleep) --------------------------------------
create table health.sleep_segment (
  uuid             uuid primary key,
  start_at         timestamptz not null,
  end_at           timestamptz not null,
  tz_offset_min    smallint not null check (tz_offset_min between -1080 and 1080),  -- offset at end_at
  stage            health.sleep_stage not null,
  is_deleted       boolean not null default false,
  ingest_batch_id  uuid not null references health.ingest_batch (id),
  updated_at       timestamptz not null default now(),
  check (end_at - start_at between interval '1 second' and interval '16 hours')
);
create index sleep_segment_end_idx on health.sleep_segment (end_at);

-- 2.7 Workouts: no route, no per-sample heart rate, no name, no source ------------------------
create table health.workout (
  uuid             uuid primary key,   -- HKWorkout UUID
  type             health.workout_type not null,
  start_at         timestamptz not null,
  end_at           timestamptz not null,
  tz_offset_min    smallint not null check (tz_offset_min between -1080 and 1080),
  local_date       date generated always as (health.local_date(start_at, tz_offset_min)) stored,
  duration_s       int not null check (duration_s between 1 and 86400),
  distance_km      numeric check (distance_km between 0 and 500),
  active_kcal      numeric check (active_kcal between 0 and 10000),
  total_kcal       numeric check (total_kcal between 0 and 10000),
  avg_hr           smallint check (avg_hr between 20 and 260),
  max_hr           smallint check (max_hr between 20 and 260),
  min_hr           smallint check (min_hr between 20 and 260),
  intensity_met    numeric check (intensity_met >= 0),
  is_indoor        boolean,
  is_deleted       boolean not null default false,
  ingest_batch_id  uuid not null references health.ingest_batch (id),
  updated_at       timestamptz not null default now(),
  check (start_at <= end_at)
);
create index workout_local_date_idx on health.workout (local_date);

-- 2.8 One row per MCP tool call, kept 90 days -------------------------------------------------
create table health.mcp_audit (
  id             bigint generated always as identity primary key,
  called_at      timestamptz not null default now(),
  tool           text not null check (char_length(tool) <= 64),
  arguments      jsonb not null default '{}'    -- validated arguments only, small
                 check (pg_column_size(arguments) <= 4096),
  rows_returned  int check (rows_returned >= 0),
  duration_ms    int check (duration_ms >= 0),
  status         health.audit_status not null
);
create index mcp_audit_called_idx on health.mcp_audit (called_at);

-- updated_at maintenance on every table that has the column
create trigger touch_updated_at before update on health.metric_hourly
  for each row execute function health.touch_updated_at();
create trigger touch_updated_at before update on health.quantity_sample
  for each row execute function health.touch_updated_at();
create trigger touch_updated_at before update on health.blood_pressure_reading
  for each row execute function health.touch_updated_at();
create trigger touch_updated_at before update on health.sleep_segment
  for each row execute function health.touch_updated_at();
create trigger touch_updated_at before update on health.workout
  for each row execute function health.touch_updated_at();
