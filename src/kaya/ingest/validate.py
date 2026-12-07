"""Item validation for the kaya.v1 streams (docs/05-ingestion-design.md section 4).

Every function here is pure: it takes parsed JSON and returns a database row or raises `Reject` with a
fixed reason code. Reasons are counted and reported, never the offending values.
"""

import math
import re
import uuid
from dataclasses import dataclass
from datetime import UTC, datetime, timedelta

from kaya.core.timestamps import Timestamp, TimestampError, parse_timestamp

EARLIEST = datetime(2015, 1, 1, tzinfo=UTC)
MAX_FUTURE = timedelta(days=1)

HOURLY_METRICS = ("steps", "active_energy", "basal_energy", "heart_rate")
QUANTITY_METRICS = ("resting_heart_rate", "vo2_max", "weight", "body_fat", "waist")
SLEEP_STAGES = ("in_bed", "asleep_unspecified", "awake", "core", "deep", "rem")

# Inclusive bounds in contract units (section 4). The database repeats them as a last line of defence.
HOURLY_QTY_BOUNDS = {"steps": (0, 20_000), "active_energy": (0, 2_000), "basal_energy": (0, 2_000)}
QUANTITY_BOUNDS = {
    "resting_heart_rate": (25, 150),
    "vo2_max": (10, 90),
    "weight": (20, 400),
    "body_fat": (2, 70),
    "waist": (30, 250),
}
HEART_RATE = (20, 260)

# HKWorkoutActivityType raw values mapped to the database allowlist; anything else becomes 'other'.
# The numbers come from Apple's enum and are confirmed against the real app in P3.
WORKOUT_TYPES = {
    37: "running", 52: "walking", 13: "cycling", 46: "swimming", 63: "hiit",
    50: "strength", 20: "strength", 57: "yoga", 24: "hiking", 35: "rowing",
    16: "elliptical", 44: "stairs", 68: "stairs", 66: "pilates", 14: "dance",
}  # fmt: skip


class Reject(Exception):
    """An item that can never be valid; `code` is one of the reason codes in section 4."""

    def __init__(self, code: str):
        super().__init__(code)
        self.code = code


@dataclass(frozen=True)
class Upsert:
    values: dict[str, object]  # column -> value, in the stream's table


@dataclass(frozen=True)
class Delete:
    uuid: str


@dataclass(frozen=True)
class Window:
    start: datetime
    end: datetime  # exclusive


# --- field helpers -----------------------------------------------------------------------------


def _check_keys(item: dict, required: set[str], optional: set[str] = frozenset()) -> None:
    if set(item) - required - optional:
        raise Reject("unexpected_field")
    if required - set(item):
        raise Reject("missing_field")


def _uuid(value: object) -> str:
    try:
        # uuid.UUID is lenient (braces, urn: prefix); the canonical form is the only accepted spelling.
        if not isinstance(value, str) or str(uuid.UUID(value)) != value.lower():
            raise Reject("bad_uuid")
    except ValueError:
        raise Reject("bad_uuid") from None
    return value.lower()


def _number(value: object, low: float, high: float) -> float:
    if isinstance(value, bool) or not isinstance(value, int | float):
        raise Reject("bad_number")
    if isinstance(value, float) and not math.isfinite(value):
        raise Reject("bad_number")
    if not low <= value <= high:
        raise Reject("out_of_range")
    return value


def _enum(value: object, allowed: tuple[str, ...]) -> str:
    if not isinstance(value, str) or value not in allowed:
        raise Reject("bad_enum")
    return value


def parse_plausible(value: object, now: datetime) -> Timestamp:
    """A timestamp with an offset, after 2015 and at most a day in the future."""
    try:
        ts = parse_timestamp(value)
    except TimestampError:
        raise Reject("bad_date") from None
    if not EARLIEST <= ts.utc <= now + MAX_FUTURE:
        raise Reject("date_out_of_range")
    return ts


def _interval(item: dict, now: datetime) -> tuple[Timestamp, Timestamp]:
    start, end = parse_plausible(item["start"], now), parse_plausible(item["end"], now)
    if start.utc > end.utc:
        raise Reject("missing_field")  # section 4 files "start <= end" under row shape
    return start, end


def _rounded_hr(value: object) -> int:
    return round(_number(value, *HEART_RATE))


# --- streams -----------------------------------------------------------------------------------


def _hourly(item: dict, now: datetime, window: Window) -> Upsert:
    metric = _enum(item.get("metric"), HOURLY_METRICS)
    shape = {"min", "avg", "max"} if metric == "heart_rate" else {"qty"}
    _check_keys(item, {"metric", "start"} | shape)
    start = parse_plausible(item["start"], now)
    if start.local.minute or start.local.second or start.local.microsecond:
        raise Reject("bad_date")  # buckets start on an hour boundary in their own offset
    if not window.start <= start.utc < window.end:
        raise Reject("date_out_of_range")

    values: dict[str, object] = {
        "metric": metric, "bucket_start": start.utc, "tz_offset_min": start.offset_min,
        "qty": None, "min_val": None, "avg_val": None, "max_val": None,
    }  # fmt: skip
    if metric == "heart_rate":
        low, avg, high = (_number(item[k], *HEART_RATE) for k in ("min", "avg", "max"))
        if not low <= avg <= high:
            raise Reject("out_of_range")
        values.update(min_val=low, avg_val=avg, max_val=high)
    else:
        values["qty"] = _number(item["qty"], *HOURLY_QTY_BOUNDS[metric])
    return Upsert(values)


def _workout(item: dict, now: datetime) -> Upsert:
    _check_keys(
        item,
        {"uuid", "activity_type", "start", "end", "duration_s"},
        {"distance_m", "active_kcal", "total_kcal", "avg_hr", "min_hr", "max_hr", "met", "is_indoor"},
    )
    activity = item["activity_type"]
    if isinstance(activity, bool) or not isinstance(activity, int):
        raise Reject("bad_number")
    start, end = _interval(item, now)
    is_indoor = item.get("is_indoor")
    if is_indoor is not None and not isinstance(is_indoor, bool):
        raise Reject("unexpected_field")

    def optional(key: str, low: float, high: float) -> float | None:
        return None if item.get(key) is None else _number(item[key], low, high)

    distance_m = optional("distance_m", 0, 500_000)
    return Upsert({
        "uuid": _uuid(item["uuid"]),
        "type": WORKOUT_TYPES.get(activity, "other"),
        "start_at": start.utc,
        "end_at": end.utc,
        "tz_offset_min": start.offset_min,
        "duration_s": round(_number(item["duration_s"], 1, 86_400)),
        "distance_km": None if distance_m is None else distance_m / 1000,
        "active_kcal": optional("active_kcal", 0, 10_000),
        "total_kcal": optional("total_kcal", 0, 10_000),
        "avg_hr": None if item.get("avg_hr") is None else _rounded_hr(item["avg_hr"]),
        "min_hr": None if item.get("min_hr") is None else _rounded_hr(item["min_hr"]),
        "max_hr": None if item.get("max_hr") is None else _rounded_hr(item["max_hr"]),
        "intensity_met": optional("met", 0, 100),
        "is_indoor": is_indoor,
    })  # fmt: skip


def _sleep(item: dict, now: datetime) -> Upsert:
    _check_keys(item, {"uuid", "start", "end", "stage"})
    stage = _enum(item["stage"], SLEEP_STAGES)
    start, end = _interval(item, now)
    if not timedelta(seconds=1) <= end.utc - start.utc <= timedelta(hours=16):
        raise Reject("out_of_range")
    return Upsert({
        "uuid": _uuid(item["uuid"]), "start_at": start.utc, "end_at": end.utc,
        "tz_offset_min": end.offset_min,  # the offset at the end of the segment, as in the table
        "stage": stage,
    })  # fmt: skip


def _quantity(item: dict, now: datetime) -> Upsert:
    _check_keys(item, {"uuid", "metric", "start", "value"})
    metric = _enum(item["metric"], QUANTITY_METRICS)
    start = parse_plausible(item["start"], now)
    return Upsert({
        "uuid": _uuid(item["uuid"]), "metric": metric, "measured_at": start.utc,
        "tz_offset_min": start.offset_min, "value": _number(item["value"], *QUANTITY_BOUNDS[metric]),
    })  # fmt: skip


def _blood_pressure(item: dict, now: datetime) -> Upsert:
    _check_keys(item, {"uuid", "start", "systolic", "diastolic"})
    start = parse_plausible(item["start"], now)
    # Compare what will be stored: 100.4 over 99.6 both round to 100 and would break the table's check.
    systolic = round(_number(item["systolic"], 50, 260))
    diastolic = round(_number(item["diastolic"], 30, 160))
    if diastolic >= systolic:
        raise Reject("out_of_range")
    return Upsert({
        "uuid": _uuid(item["uuid"]), "measured_at": start.utc, "tz_offset_min": start.offset_min,
        "systolic": systolic, "diastolic": diastolic,
    })  # fmt: skip


_ANCHORED = {"workouts": _workout, "sleep": _sleep, "quantity": _quantity, "blood_pressure": _blood_pressure}


def validate_item(stream: str, item: object, now: datetime, window: Window | None) -> Upsert | Delete:
    """Validate one item of `stream`, or raise Reject. `window` is required for the hourly stream."""
    if not isinstance(item, dict):
        raise Reject("missing_field")
    if stream == "hourly":
        assert window is not None
        return _hourly(item, now, window)
    if "deleted" in item:  # anchored streams only: {"uuid": ..., "deleted": true}
        _check_keys(item, {"uuid", "deleted"})
        if item["deleted"] is not True:
            raise Reject("unexpected_field")
        return Delete(_uuid(item["uuid"]))
    return _ANCHORED[stream](item, now)


_APP_VERSION = re.compile(r"[0-9A-Za-z.+\-]{1,32}")


def valid_app_version(value: object) -> bool:
    """app_version is stored, so it is held to a short non-prose alphabet like every other string."""
    return isinstance(value, str) and _APP_VERSION.fullmatch(value) is not None
