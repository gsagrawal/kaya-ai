"""Caps, bad arguments, and the execution limits."""

from datetime import datetime

import pytest

from kaya.mcp import server
from kaya.mcp.response import MAX_RESPONSE_BYTES
from tests.mcp.conftest import SEED_RANGE


@pytest.mark.parametrize(
    ("tool", "arguments"),
    [
        ("get_daily_summary", {"start_date": "2025-02-30"}),  # not a calendar date
        ("get_daily_summary", {"start_date": "yesterday"}),
        ("get_daily_summary", {"start_date": "2025-03-07", "end_date": "2025-03-01"}),
        ("get_daily_summary", {"start_date": 20250301}),
        ("get_workouts", {"limit": 0}),
        ("get_workouts", {"limit": 51}),
        ("get_workouts", {"limit": "many"}),
        ("get_workouts", {"workout_type": "swimming; drop table health.workout"}),
        ("get_workouts", {"order": "sideways"}),
        ("get_workout", {"workout_id": "1' or '1'='1"}),
        ("get_workout", {}),
        ("get_body_measurements", {"kinds": ["height"]}),
        ("get_metric_trend", {"metric": "mood"}),
        ("get_metric_trend", {}),
        ("get_metric_trend", {"metric": "steps", "granularity": "year"}),
    ],
)
def test_bad_arguments_are_invalid_argument_and_never_echoed(rpc, tool, arguments):
    body, is_error = rpc.call(tool, **arguments)
    assert is_error and body["error"] == "invalid_argument"
    assert not any(str(v) in str(body) for v in arguments.values() if len(str(v)) > 4)


def test_unknown_tool_is_invalid_argument_and_not_logged(rpc, db):
    body, is_error = rpc.call("drop_everything")
    assert is_error and body["error"] == "invalid_argument"
    assert db.execute("select count(*) from health.mcp_audit").fetchone()[0] == 0


def test_range_over_92_days_is_rejected_but_92_is_fine(rpc):
    assert rpc.ok("get_daily_summary", start_date="2025-01-01", end_date="2025-04-02")  # 92 days
    body, is_error = rpc.call("get_daily_summary", start_date="2025-01-01", end_date="2025-04-03")  # 93
    assert is_error and body["error"] == "range_too_large"


def test_unknown_workout_is_not_found(rpc):
    body, is_error = rpc.call("get_workout", workout_id="00000000-0000-4000-8000-000000000000")
    assert is_error and body["error"] == "not_found"


def add_weights(db, n):
    db.execute(
        "insert into health.quantity_sample "
        "(uuid, metric, measured_at, tz_offset_min, value, ingest_batch_id) "
        "select gen_random_uuid(), 'weight', "
        "'2025-03-01 00:00+05:30'::timestamptz + make_interval(mins => i), 330, 70 + (i %% 5) / 10.0, "
        "(select id from health.ingest_batch limit 1) from generate_series(1, %s) i",
        (n,),
    )


def test_many_rows_are_cut_to_the_response_size_and_flagged(rpc, db):
    add_weights(db, 250)
    response = rpc.post("tools/call", {"name": "get_body_measurements", "arguments": SEED_RANGE})
    text = response.json()["result"]["content"][0]["text"]
    body = rpc.ok("get_body_measurements", **SEED_RANGE)

    assert len(text) <= MAX_RESPONSE_BYTES
    assert body["_meta"]["truncated"] is True
    assert "truncated_narrow_the_range" in body["_meta"]["notes"]
    assert body["_meta"]["rows"] == len(body["measurements"]) < 200


def test_a_long_daily_summary_keeps_the_newest_days(rpc, db):
    db.execute(
        "insert into health.metric_hourly (metric, bucket_start, tz_offset_min, qty, ingest_batch_id) "
        "select 'steps', '2025-01-01 00:00+05:30'::timestamptz + make_interval(days => d), 330, 1000, "
        "(select id from health.ingest_batch limit 1) from generate_series(0, 91) d"
    )
    body = rpc.ok("get_daily_summary", start_date="2025-01-01", end_date="2025-04-02")
    days = [d["date"] for d in body["days"]]
    assert body["_meta"]["truncated"] is True and len(days) < 92
    assert days[-1] == "2025-04-02" and days == sorted(days)  # the recent end survives, in date order
    assert body["_meta"]["range"] == [days[0], days[-1]]


def test_dates_at_the_edge_of_the_calendar_are_invalid_arguments(rpc):
    for arguments in ({"end_date": "0001-01-03"}, {"start_date": "0001-01-01", "end_date": "0001-01-02"}):
        body, is_error = rpc.call("get_metric_trend", metric="steps", compare_to_previous=True, **arguments)
        assert is_error and body["error"] == "invalid_argument", arguments


def test_a_database_error_in_the_rate_limit_check_is_a_typed_error(rpc, monkeypatch):
    async def broken(conn):
        raise RuntimeError("function api.calls_in_last_minute() does not exist")

    monkeypatch.setattr(server, "_calls_in_last_minute", broken)
    body, is_error = rpc.call("get_sleep", **SEED_RANGE)
    assert is_error and body["error"] == "internal" and "function" not in str(body)


def test_row_caps_flag_truncation_even_when_the_rows_fit(rpc, db):
    db.execute(
        "insert into health.blood_pressure_reading "
        "(uuid, measured_at, tz_offset_min, systolic, diastolic, ingest_batch_id) "
        "select gen_random_uuid(), '2025-03-01 00:00+05:30'::timestamptz + make_interval(mins => i), "
        "330, 120, 80, "
        "(select id from health.ingest_batch limit 1) from generate_series(1, 230) i"
    )
    body = rpc.ok("get_blood_pressure", **SEED_RANGE)
    assert body["_meta"]["truncated"] is True
    assert body["count"] == 233  # the average and count cover everything, not just what was returned
    assert body["summary_range"] == [
        SEED_RANGE["start_date"],
        SEED_RANGE["end_date"],
    ]  # the period of `count`
    # The cap drops the oldest readings: the seeded (later) ones must survive, in ascending order.
    stamps = [r["measured_at"] for r in body["readings"]]
    assert stamps == sorted(stamps)
    newest = db.execute("select max(measured_at) from health.blood_pressure_reading").fetchone()[0]
    assert datetime.fromisoformat(stamps[-1]) == newest


def test_the_61st_call_in_a_minute_is_rate_limited_and_not_logged(rpc, db):
    db.execute(
        "insert into health.mcp_audit (tool, status) select 'get_sleep', 'ok' from generate_series(1, 60)"
    )
    body, is_error = rpc.call("get_sleep", **SEED_RANGE)
    assert is_error and body["error"] == "rate_limited"
    assert db.execute("select count(*) from health.mcp_audit").fetchone()[0] == 60


def test_the_60th_call_is_still_served(rpc, db):
    db.execute(
        "insert into health.mcp_audit (tool, status) select 'get_sleep', 'ok' from generate_series(1, 59)"
    )
    assert rpc.ok("get_sleep", **SEED_RANGE)


def test_a_slow_query_hits_the_statement_timeout(rpc, db, monkeypatch):
    async def slow(reader, fmt, rng):
        await reader.rows("select pg_sleep(5)")

    monkeypatch.setattr(server.queries, "daily_summary", slow)
    monkeypatch.setattr(server, "STATEMENT_TIMEOUT_MS", 200)
    body, is_error = rpc.call("get_daily_summary", **SEED_RANGE)
    assert is_error and body["error"] == "internal"
    assert "sleep" not in str(body)  # no SQL or database text leaks
    assert db.execute("select status::text from health.mcp_audit").fetchone() == ("error",)


def test_a_stalled_audit_write_is_bounded_by_the_call_deadline(rpc, monkeypatch):
    import asyncio

    async def stalled(*args, **kwargs):
        await asyncio.sleep(5)

    monkeypatch.setattr(server, "_audit", stalled)
    monkeypatch.setattr(server, "CALL_TIMEOUT_S", 0.3)
    body, is_error = rpc.call("get_sleep", **SEED_RANGE)
    assert is_error and body["error"] == "internal"  # and no health data came back


def test_every_read_of_a_call_shares_one_snapshot(rpc, monkeypatch):
    seen = []

    async def probe(reader, fmt, rng):
        seen.append((await reader.one("show transaction_isolation"))["transaction_isolation"])
        from kaya.mcp.response import Result

        return Result(None, [])

    monkeypatch.setattr(server.queries, "daily_summary", probe)
    rpc.call("get_daily_summary", **SEED_RANGE)
    assert seen == ["repeatable read"]
