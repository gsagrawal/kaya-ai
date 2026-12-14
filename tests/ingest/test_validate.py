"""Item validation: every reject code of docs/05-ingestion-design.md section 4."""

from datetime import UTC, datetime

import pytest

from kaya.ingest.validate import Delete, Reject, Upsert, Window, validate_item

NOW = datetime(2025, 3, 10, tzinfo=UTC)
WINDOW = Window(datetime(2025, 3, 1, tzinfo=UTC), datetime(2025, 3, 2, tzinfo=UTC))
U = "00000000-0000-4000-8000-000000000001"
START = "2025-03-01T07:30:00+05:30"


def reason(stream, item, window=None):
    with pytest.raises(Reject) as caught:
        validate_item(stream, item, NOW, window)
    return caught.value.code


def hourly(**changes):
    item = {"metric": "steps", "start": "2025-03-01T08:00:00+05:30", "qty": 100}
    return {**item, **changes}


def test_valid_items_become_rows():
    row = validate_item("hourly", hourly(), NOW, WINDOW)
    assert isinstance(row, Upsert)
    assert row.values["tz_offset_min"] == 330
    assert row.values["bucket_start"] == datetime(2025, 3, 1, 2, 30, tzinfo=UTC)


@pytest.mark.parametrize(
    ("stream", "item", "code"),
    [
        (
            "quantity",
            {"uuid": U, "metric": "weight", "start": "2025-03-01T07:30:00", "value": 70},
            "bad_date",
        ),
        ("quantity", {"uuid": U, "metric": "weight", "start": "yesterday", "value": 70}, "bad_date"),
        (
            "quantity",
            {"uuid": U, "metric": "weight", "start": "2014-12-31T10:00:00Z", "value": 70},
            "date_out_of_range",
        ),
        (
            "quantity",
            {"uuid": U, "metric": "weight", "start": "2025-03-12T10:00:00Z", "value": 70},
            "date_out_of_range",
        ),
        ("quantity", {"uuid": U, "metric": "weight", "start": START, "value": "70"}, "bad_number"),
        ("quantity", {"uuid": U, "metric": "weight", "start": START, "value": True}, "bad_number"),
        ("quantity", {"uuid": U, "metric": "weight", "start": START, "value": float("inf")}, "bad_number"),
        ("quantity", {"uuid": U, "metric": "weight", "start": START, "value": 19.9}, "out_of_range"),
        (
            "quantity",
            {"uuid": U, "metric": "weight", "start": START, "value": 70, "note": "x"},
            "unexpected_field",
        ),
        ("quantity", {"uuid": U, "metric": "mood", "start": START, "value": 5}, "bad_enum"),
        ("quantity", {"uuid": "not-a-uuid", "metric": "weight", "start": START, "value": 70}, "bad_uuid"),
        ("quantity", {"uuid": "{" + U + "}", "metric": "weight", "start": START, "value": 70}, "bad_uuid"),
        ("quantity", {"uuid": U, "metric": "weight", "start": START}, "missing_field"),
        ("quantity", "a string", "missing_field"),
    ],
)
def test_quantity_rejects(stream, item, code):
    assert reason(stream, item) == code


@pytest.mark.parametrize(
    ("item", "code"),
    [
        (hourly(start="2025-03-01T08:30:00+05:30"), "bad_date"),  # not on a local hour boundary
        (hourly(start="2025-03-02T08:00:00+05:30"), "date_out_of_range"),  # outside the window
        (hourly(qty=20_001), "out_of_range"),
        (hourly(metric="heart_rate"), "unexpected_field"),  # heart rate takes min/avg/max, not qty
        (
            {"metric": "heart_rate", "start": "2025-03-01T08:00:00+05:30", "min": 70, "avg": 60, "max": 90},
            "out_of_range",
        ),
        (
            {"metric": "heart_rate", "start": "2025-03-01T08:00:00+05:30", "min": 10, "avg": 60, "max": 90},
            "out_of_range",
        ),
    ],
)
def test_hourly_rejects(item, code):
    assert reason("hourly", item, WINDOW) == code


def test_hourly_boundary_is_in_the_samples_own_offset():
    # 08:00 at +05:30 is 02:30 UTC, which is not a UTC hour boundary but is a local one.
    assert validate_item("hourly", hourly(start="2025-03-01T08:00:00+05:30"), NOW, WINDOW)


def test_timestamps_at_the_edge_of_the_calendar_are_bad_dates_not_crashes():
    item = {"uuid": U, "metric": "weight", "start": "0001-01-01T00:00:00+05:00", "value": 70}
    assert reason("quantity", item) == "bad_date"


def test_metabolic_equivalent_has_an_upper_bound():
    item = {"uuid": U, "activity_type": 37, "start": START, "end": START, "duration_s": 60, "met": 1e300}
    assert reason("workouts", item) == "out_of_range"


def test_blood_pressure_is_compared_after_rounding():
    item = {"uuid": U, "start": START, "systolic": 100.4, "diastolic": 99.6}  # both store as 100
    assert reason("blood_pressure", item) == "out_of_range"


def test_blood_pressure_needs_diastolic_below_systolic():
    item = {"uuid": U, "start": START, "systolic": 100, "diastolic": 100}
    assert reason("blood_pressure", item) == "out_of_range"


def test_workout_rules():
    base = {
        "uuid": U,
        "activity_type": 37,
        "start": START,
        "end": "2025-03-01T08:00:00+05:30",
        "duration_s": 60,
    }
    assert validate_item("workouts", base, NOW, None).values["type"] == "running"
    assert validate_item("workouts", base | {"activity_type": 9999}, NOW, None).values["type"] == "other"
    assert validate_item("workouts", base | {"distance_m": 1500}, NOW, None).values["distance_km"] == 1.5
    assert reason("workouts", base | {"end": "2025-03-01T06:00:00+05:30"}) == "missing_field"  # end < start
    assert reason("workouts", base | {"duration_s": 86_401}) == "out_of_range"
    assert reason("workouts", base | {"avg_hr": 300}) == "out_of_range"
    assert reason("workouts", base | {"activity_type": "run"}) == "bad_number"
    assert reason("workouts", base | {"name": "Morning run"}) == "unexpected_field"


def test_sleep_segment_length_bounds():
    item = {
        "uuid": U,
        "start": "2025-03-01T00:00:00+05:30",
        "end": "2025-03-01T17:00:00+05:30",
        "stage": "core",
    }
    assert reason("sleep", item) == "out_of_range"  # over 16 hours
    assert reason("sleep", item | {"end": "2025-03-01T00:00:00+05:30"}) == "out_of_range"  # zero length
    assert reason("sleep", item | {"end": "2025-03-01T01:00:00+05:30", "stage": "dreaming"}) == "bad_enum"


def test_delete_items():
    assert validate_item("sleep", {"uuid": U, "deleted": True}, NOW, None) == Delete(U)
    assert reason("sleep", {"uuid": U, "deleted": False}) == "unexpected_field"
    assert reason("sleep", {"uuid": U, "deleted": True, "stage": "core"}) == "unexpected_field"
    assert reason("sleep", {"deleted": True}) == "missing_field"
