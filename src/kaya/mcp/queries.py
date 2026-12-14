"""The fixed, parameterised queries behind the eight tools. All of them read `api` views only.

Nothing is ever built from an argument: SQL text is constant, arguments are bound parameters, and the
few values that choose a keyword (sort direction, bucket size) come from fixed lookup tables.
"""

from datetime import date, datetime
from typing import Any

import psycopg
from psycopg.rows import dict_row

from kaya.mcp.arguments import DateRange
from kaya.mcp.errors import ToolFailure
from kaya.mcp.format import Formatter, num
from kaya.mcp.response import Result

STALE_AFTER_HOURS = 24
HEART_RATE_REFERENCE = "heart_rate_avg"

# get_metric_trend's metric names (06 section 2) -> the metric column of api.v_metric_series.
TREND_METRICS = {
    "steps": "steps",
    "active_kcal": "active_energy",
    "basal_kcal": "basal_energy",
    "total_kcal": "total_energy",
    "heart_rate_avg": "heart_rate",
    "resting_hr": "resting_heart_rate",
    "sleep_total_h": "sleep",
    "weight_kg": "weight",
    "body_fat_pct": "body_fat",
    "waist_cm": "waist",
    "vo2_max": "vo2_max",
    "workout_minutes": "workout_minutes",
}
BODY_KINDS = {"weight": "weight_kg", "body_fat": "body_fat_pct", "waist": "waist_cm", "vo2_max": "vo2_max"}
SORT = {"asc": "asc", "desc": "desc"}
BUCKET = {"day": "day", "week": "week", "month": "month"}

BODY_ROW_CAP = 200
BP_ROW_CAP = 200


class Reader:
    """Runs queries on the call's connection and returns rows as dicts."""

    def __init__(self, conn: psycopg.AsyncConnection):
        self.conn = conn

    async def rows(self, query: str, params: dict[str, Any] | None = None) -> list[dict]:
        async with self.conn.cursor(row_factory=dict_row) as cur:
            await cur.execute(query, params)
            return await cur.fetchall()

    async def one(self, query: str, params: dict[str, Any] | None = None) -> dict | None:
        rows = await self.rows(query, params)
        return rows[0] if rows else None

    async def data_through(self) -> datetime | None:
        row = await self.one("select max(last_sample_at) as at from api.v_sync_status")
        return row["at"]


def _bounds(rng: DateRange) -> dict[str, date]:
    return {"start": rng.start, "end": rng.end}


# 1 ---------------------------------------------------------------------------------------------


def _freshness(hours_stale: list[float]) -> str:
    """fresh if any stream was ingested within a day, stale if not, no_data if nothing was ever ingested."""
    if not hours_stale:
        return "no_data"
    return "fresh" if min(hours_stale) <= STALE_AFTER_HOURS else "stale"


async def sync_status(rd: Reader, fmt: Formatter) -> Result:
    rows = await rd.rows(
        "select stream::text as stream, first_sample_at, last_sample_at, last_ingested_at, hours_stale "
        "from api.v_sync_status order by stream"
    )
    streams = {
        r["stream"]: {
            "first_sample_at": fmt.moment(r["first_sample_at"]),
            "last_sample_at": fmt.moment(r["last_sample_at"]),
            "last_ingested_at": fmt.moment(r["last_ingested_at"]),
            "hours_stale": num(r["hours_stale"]),
        }
        for r in rows
    }
    ages = [s["hours_stale"] for s in streams.values() if s["hours_stale"] is not None]
    return Result(None, [], extra={"status": _freshness(ages), "streams": streams})


# 2 ---------------------------------------------------------------------------------------------


async def daily_summary(rd: Reader, fmt: Formatter, rng: DateRange) -> Result:
    rows = await rd.rows(
        "select local_date, steps, active_kcal, basal_kcal, total_kcal, hr_min, hr_avg, hr_max, resting_hr, "
        "sleep_total_h, workouts_count, workouts_minutes, weight_kg, body_fat_pct, waist_cm, vo2_max, "
        "coverage_hours, is_partial from api.v_daily_summary "
        "where local_date between %(start)s and %(end)s order by local_date",
        _bounds(rng),
    )
    days = [
        {
            "date": fmt.day(r["local_date"]),
            **{
                k: num(r[k])
                for k in (
                    "steps", "active_kcal", "basal_kcal", "total_kcal", "hr_min", "hr_avg", "hr_max",
                    "resting_hr", "sleep_total_h", "workouts_count", "workouts_minutes", "weight_kg",
                    "body_fat_pct", "waist_cm", "vo2_max", "coverage_hours",
                )
            },
            "is_partial": r["is_partial"],
        }
        for r in rows
    ]  # fmt: skip
    notes = set()
    if any(r["is_partial"] for r in rows):
        notes.add("today_is_partial")
    if any(r["hr_avg"] is not None for r in rows):
        notes.add("daily_hr_avg_is_approximate")
    if any(r["total_kcal"] is None and r["active_kcal"] is not None for r in rows):
        notes.add("energy_total_null_low_coverage")
    return Result("days", days, rng, notes=notes, keep_newest=True)


# 3, 4 ------------------------------------------------------------------------------------------

_WORKOUT_COLUMNS = (
    "uuid, type::text as type, local_date, start_at, end_at, duration_s, distance_km, active_kcal, "
    "total_kcal, avg_hr, max_hr, min_hr, intensity_met, is_indoor"
)


def _workout(r: dict, fmt: Formatter) -> dict:
    return {
        "workout_id": str(r["uuid"]),
        "type": r["type"],
        "date": fmt.day(r["local_date"]),
        "start_time": fmt.moment(r["start_at"]),
        "end_time": fmt.moment(r["end_at"]),
        "duration_min": num(r["duration_s"] / 60),
        "distance_km": num(r["distance_km"]),
        "active_kcal": num(r["active_kcal"]),
        "total_kcal": num(r["total_kcal"]),
        "avg_hr": r["avg_hr"],
        "max_hr": r["max_hr"],
        "min_hr": r["min_hr"],
        "intensity_met": num(r["intensity_met"]),
        "is_indoor": r["is_indoor"],
    }


async def workouts(
    rd: Reader, fmt: Formatter, rng: DateRange, workout_type: str | None, limit: int, order: str
) -> Result:
    rows = await rd.rows(
        f"select {_WORKOUT_COLUMNS} from api.v_workouts "
        "where local_date between %(start)s and %(end)s "
        "and (%(type)s::text is null or type::text = %(type)s::text) "
        f"order by start_at {SORT[order]} limit %(limit)s",
        {**_bounds(rng), "type": workout_type, "limit": limit + 1},  # one extra row detects the cap
    )
    return Result("workouts", [_workout(r, fmt) for r in rows[:limit]], rng, truncated=len(rows) > limit)


async def workout(rd: Reader, fmt: Formatter, workout_id: str) -> Result:
    row = await rd.one(
        f"select {_WORKOUT_COLUMNS} from api.v_workouts where uuid::text = %(id)s", {"id": workout_id}
    )
    if row is None:
        raise ToolFailure("not_found")
    return Result("workouts", [_workout(row, fmt)])


# 5 ---------------------------------------------------------------------------------------------


async def sleep(rd: Reader, fmt: Formatter, rng: DateRange) -> Result:
    rows = await rd.rows(
        "select night_date, sleep_start, sleep_end, total_h, core_h, deep_h, rem_h, awake_h, in_bed_h "
        "from api.v_sleep where night_date between %(start)s and %(end)s order by night_date, sleep_start",
        _bounds(rng),
    )
    nights = [
        {
            "date": fmt.day(r["night_date"]),
            "sleep_start": fmt.moment(r["sleep_start"]),
            "sleep_end": fmt.moment(r["sleep_end"]),
            **{k: num(r[k]) for k in ("total_h", "core_h", "deep_h", "rem_h", "awake_h", "in_bed_h")},
        }
        for r in rows
    ]
    return Result("nights", nights, rng, keep_newest=True)


# 6 ---------------------------------------------------------------------------------------------


async def body_measurements(rd: Reader, fmt: Formatter, rng: DateRange, kinds: list[str]) -> Result:
    rows = await rd.rows(
        "select metric::text as metric, measured_at, local_date, value, unit from api.v_body "
        "where local_date between %(start)s and %(end)s and metric::text = any(%(kinds)s) "
        "order by measured_at desc limit %(limit)s",  # newest first: the cap drops the oldest rows
        {**_bounds(rng), "kinds": kinds, "limit": BODY_ROW_CAP + 1},
    )
    capped = len(rows) > BODY_ROW_CAP
    rows = rows[:BODY_ROW_CAP][::-1]  # back to ascending order
    measurements = [
        {
            "date": fmt.day(r["local_date"]),
            "measured_at": fmt.moment(r["measured_at"]),
            "kind": r["metric"],
            "value": num(r["value"]),
            "unit": r["unit"],
        }
        for r in rows
    ]
    return Result("measurements", measurements, rng, truncated=capped, keep_newest=True)


# 7 ---------------------------------------------------------------------------------------------


async def blood_pressure(rd: Reader, fmt: Formatter, rng: DateRange) -> Result:
    readings = await rd.rows(
        "select measured_at, local_date, systolic, diastolic, classification from api.v_blood_pressure "
        "where local_date between %(start)s and %(end)s order by measured_at desc limit %(limit)s",
        {**_bounds(rng), "limit": BP_ROW_CAP + 1},  # newest first: the cap drops the oldest readings
    )
    capped = len(readings) > BP_ROW_CAP
    readings = readings[:BP_ROW_CAP][::-1]  # back to ascending order
    summary = await rd.one(
        "select count(*) as n, round(avg(systolic), 0) as systolic, round(avg(diastolic), 0) as diastolic "
        "from api.v_blood_pressure where local_date between %(start)s and %(end)s",
        _bounds(rng),
    )
    rows = [
        {
            "date": fmt.day(r["local_date"]),
            "measured_at": fmt.moment(r["measured_at"]),
            "systolic_mmhg": r["systolic"],
            "diastolic_mmhg": r["diastolic"],
            "category": r["classification"],
        }
        for r in readings
    ]
    extra = {  # over every reading in the requested range, not only the ones returned
        "summary_range": [fmt.day(rng.start), fmt.day(rng.end)],  # `_meta.range` shrinks when truncated
        "count": summary["n"],
        "average_systolic_mmhg": num(summary["systolic"]),
        "average_diastolic_mmhg": num(summary["diastolic"]),
    }
    return Result("readings", rows, rng, extra=extra, truncated=capped, keep_newest=True)


# 8 ---------------------------------------------------------------------------------------------


def _stats(row: dict | None) -> dict:
    row = row or {}
    return {k: num(row.get(k)) for k in ("min", "avg", "max")} | {"count": row.get("n", 0)}


async def metric_trend(
    rd: Reader, fmt: Formatter, metric: str, rng: DateRange, granularity: str, compare: bool
) -> Result:
    series = TREND_METRICS[metric]
    params = {"metric": series, **_bounds(rng)}
    buckets = await rd.rows(
        f"select date_trunc('{BUCKET[granularity]}', local_date)::date as bucket_start, "
        "min(coalesce(min_value, value)) as min, avg(value) as avg, max(coalesce(max_value, value)) as max, "
        "count(*) as n, min(unit) as unit, bool_or(is_partial) as partial "
        "from api.v_metric_series where metric = %(metric)s and local_date between %(start)s and %(end)s "
        "group by 1 order by 1",
        params,
    )
    rows = [{"date": fmt.day(r["bucket_start"]), **_stats(r)} for r in buckets]

    extra: dict = {
        "metric": metric,
        "granularity": granularity,
        "unit": buckets[0]["unit"] if buckets else None,
    }
    notes = {"today_is_partial"} if any(r["partial"] for r in buckets) else set()
    if metric == HEART_RATE_REFERENCE:
        notes.add("daily_hr_avg_is_approximate")

    if compare:
        overall = (
            "select min(coalesce(min_value, value)) as min, avg(value) as avg, "
            "max(coalesce(max_value, value)) as max, count(*) as n from api.v_metric_series "
            "where metric = %(metric)s and local_date between %(start)s and %(end)s"
        )
        before = rng.preceding()
        now_row = await rd.one(overall, params)
        prev_row = await rd.one(overall, {"metric": series, **_bounds(before)})
        now_stats, prev_stats = _stats(now_row), _stats(prev_row)
        change = None  # computed from the unrounded averages, so rounding cannot distort or zero it
        if now_row and prev_row and now_row["avg"] is not None and prev_row["avg"]:
            change = round(float((now_row["avg"] - prev_row["avg"]) / prev_row["avg"] * 100), 1)
        extra["comparison"] = {
            "current": now_stats,
            "previous_range": [fmt.day(before.start), fmt.day(before.end)],
            "previous": prev_stats,
            "avg_change_pct": change,
        }
    return Result("buckets", rows, rng, extra=extra, notes=notes, keep_newest=True)
