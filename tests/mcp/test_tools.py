"""Each tool against the synthetic seed (supabase/seed/seed.sql), 2025-03-01 to 2025-03-07."""

from tests.mcp.conftest import SEED_RANGE


def test_the_eight_tools_are_listed_read_only(rpc):
    tools = {t["name"]: t for t in rpc.tools()}
    assert sorted(tools) == [
        "get_blood_pressure", "get_body_measurements", "get_daily_summary", "get_metric_trend",
        "get_sleep", "get_sync_status", "get_workout", "get_workouts",
    ]  # fmt: skip
    for tool in tools.values():
        assert tool["annotations"]["readOnlyHint"] is True
        assert tool["annotations"]["openWorldHint"] is False


def test_sync_status(rpc):
    body = rpc.ok("get_sync_status")
    assert sorted(body["streams"]) == ["blood_pressure", "hourly", "quantity", "sleep", "workouts"]
    assert body["status"] == "stale"  # the seed was "ingested" in March 2025
    assert body["streams"]["hourly"]["first_sample_at"] == "2025-03-01T00:00:00+05:30"
    assert body["_meta"]["data_through"] == "2025-03-07T23:00:00+05:30"


def test_sync_status_is_no_data_on_an_empty_database(rpc, db):
    db.execute("truncate health.raw_payload, health.metric_hourly, health.workout, health.sleep_segment, "
               "health.quantity_sample, health.blood_pressure_reading, health.ingest_batch")  # fmt: skip
    body = rpc.ok("get_sync_status")
    assert body["status"] == "no_data"
    assert body["_meta"]["data_through"] is None


def test_daily_summary(rpc):
    body = rpc.ok("get_daily_summary", **SEED_RANGE)
    first = body["days"][0]
    assert first | {"date": "2025-03-01"} == first
    assert (first["steps"], first["total_kcal"], first["coverage_hours"]) == (4800, 2400, 24)
    assert (first["hr_min"], first["hr_avg"], first["hr_max"], first["resting_hr"]) == (50, 70, 110, 60)
    assert first["sleep_total_h"] is None  # nulls, not zeros
    by_date = {d["date"]: d for d in body["days"]}
    assert by_date["2025-03-02"]["sleep_total_h"] == 7
    assert (by_date["2025-03-02"]["workouts_count"], by_date["2025-03-02"]["workouts_minutes"]) == (1, 45)
    assert by_date["2025-03-04"]["weight_kg"] == 71.9  # the later of two readings
    assert body["_meta"]["rows"] == 7 and body["_meta"]["range"] == ["2025-03-01", "2025-03-07"]
    assert "daily_hr_avg_is_approximate" in body["_meta"]["notes"]


def test_a_range_with_no_data_says_so(rpc):
    body = rpc.ok("get_daily_summary", start_date="2024-01-01", end_date="2024-01-07")
    assert body["days"] == [] and body["_meta"]["rows"] == 0
    assert body["_meta"]["data_through"] == "2025-03-07T23:00:00+05:30"  # synced, just nothing then


def test_workouts_filter_order_and_limit(rpc):
    everything = rpc.ok("get_workouts", **SEED_RANGE)["workouts"]
    assert [w["date"] for w in everything] == ["2025-03-06", "2025-03-04", "2025-03-02"]  # newest first
    assert rpc.ok("get_workouts", order="asc", **SEED_RANGE)["workouts"][0]["date"] == "2025-03-02"

    only_strength = rpc.ok("get_workouts", workout_type="strength", **SEED_RANGE)["workouts"]
    assert [w["type"] for w in only_strength] == ["strength"]

    limited = rpc.ok("get_workouts", limit=2, **SEED_RANGE)
    assert len(limited["workouts"]) == 2 and limited["_meta"]["truncated"] is True


def test_workout_by_id(rpc):
    listed = rpc.ok("get_workouts", workout_type="running", **SEED_RANGE)["workouts"][0]
    one = rpc.ok("get_workout", workout_id=listed["workout_id"])
    assert one["workouts"] == [listed]
    assert one["_meta"]["range"] is None


def test_sleep(rpc):
    nights = rpc.ok("get_sleep", **SEED_RANGE)["nights"]
    assert len(nights) == 7
    assert nights[0] | {"date": "2025-03-02"} == nights[0]
    assert (nights[0]["total_h"], nights[0]["deep_h"], nights[0]["in_bed_h"]) == (7, 1.5, 8)


def test_body_measurements_and_kinds(rpc):
    everything = rpc.ok("get_body_measurements", **SEED_RANGE)["measurements"]
    assert sorted({m["kind"] for m in everything}) == ["body_fat", "vo2_max", "waist", "weight"]
    assert [m["unit"] for m in everything if m["kind"] == "weight"] == ["kg", "kg"]
    only_weight = rpc.ok("get_body_measurements", kinds=["weight"], **SEED_RANGE)["measurements"]
    assert {m["kind"] for m in only_weight} == {"weight"}


def test_blood_pressure_with_range_average(rpc):
    body = rpc.ok("get_blood_pressure", **SEED_RANGE)
    assert [r["category"] for r in body["readings"]] == ["normal", "stage_1", "stage_2"]
    assert (body["count"], body["average_systolic_mmhg"], body["average_diastolic_mmhg"]) == (3, 132, 85)
    assert body["readings"][0]["systolic_mmhg"] == 118


def test_metric_trend_buckets_and_comparison(rpc):
    days = rpc.ok("get_metric_trend", metric="steps", **SEED_RANGE)
    assert len(days["buckets"]) == 7 and days["unit"] == "count"
    assert "comparison" not in days

    weeks = rpc.ok(
        "get_metric_trend", metric="steps", granularity="week", compare_to_previous=True, **SEED_RANGE
    )
    assert [(b["date"], b["count"]) for b in weeks["buckets"]] == [("2025-02-24", 2), ("2025-03-03", 5)]
    assert weeks["comparison"]["previous_range"] == ["2025-02-22", "2025-02-28"]
    assert weeks["comparison"]["previous"]["count"] == 0 and weeks["comparison"]["avg_change_pct"] is None


def test_trend_percent_change_against_the_previous_period(rpc, db):
    # Halve one earlier day's steps so the previous period has a different average.
    db.execute(
        "update health.metric_hourly set qty = qty / 2 where metric = 'steps' and local_date = '2025-03-01'"
    )
    body = rpc.ok(
        "get_metric_trend",
        metric="steps",
        start_date="2025-03-02",
        end_date="2025-03-02",
        compare_to_previous=True,
    )
    assert body["comparison"]["current"]["avg"] == 4800
    assert body["comparison"]["previous"]["avg"] == 2400
    assert body["comparison"]["avg_change_pct"] == 100.0


def test_trend_heart_rate_uses_the_daily_min_and_max(rpc):
    body = rpc.ok("get_metric_trend", metric="heart_rate_avg", start_date="2025-03-01", end_date="2025-03-01")
    assert body["buckets"][0] | {"min": 50, "avg": 70, "max": 110} == body["buckets"][0]
    assert "daily_hr_avg_is_approximate" in body["_meta"]["notes"]


def test_default_range_is_the_last_seven_days_including_today(rpc):
    body = rpc.ok("get_daily_summary")  # the seed is old, so nothing falls in the default window
    start, end = body["_meta"]["range"]
    assert body["days"] == []
    assert (end >= start) and end == body["_meta"]["generated_at"][:10]
