"""Response assembly: the `_meta` block, the fixed note allowlist and the size cap.

A response is compact JSON whose only strings are keys, ISO dates and times, and values from fixed sets
(enums, the allowlisted notes, the configured time zone name). See docs/06-mcp-design.md section 3.
"""

import json
from dataclasses import dataclass, field
from datetime import datetime

from kaya.mcp.arguments import DateRange
from kaya.mcp.format import Formatter

MAX_RESPONSE_BYTES = 8_000
_NOTE_RESERVE = 40  # room for the truncation note, which is added after rows are counted

NOTES = frozenset(
    {
        "today_is_partial",
        "daily_hr_avg_is_approximate",
        "energy_total_null_low_coverage",
        "truncated_narrow_the_range",
    }
)


@dataclass
class Result:
    """What a query produced, before it is framed with `_meta`."""

    key: str | None  # name of the list in the response, e.g. "days"; None when there is no list
    rows: list[dict]  # each row has a "date" field when it belongs to a local date
    range: DateRange | None = None
    extra: dict = field(default_factory=dict)  # other top-level fields, e.g. an average or a comparison
    notes: set[str] = field(default_factory=set)
    truncated: bool = False  # the query hit a row cap
    keep_newest: bool = False  # rows ascend by date: when trimming for size, drop the oldest, not the newest


def _dump(value: object) -> str:
    return json.dumps(value, separators=(",", ":"))


def render(result: Result, fmt: Formatter, now: datetime, data_through: datetime | None) -> tuple[str, int]:
    """The response text and the number of rows it contains, trimmed to the size cap."""
    assert result.notes <= NOTES
    window = result.range
    base = {
        "timezone": fmt.timezone.key,
        "generated_at": fmt.moment(now),
        "data_through": fmt.moment(data_through),
    }

    # Keep leading rows while the whole response still fits; the rest is reported as truncated.
    budget = MAX_RESPONSE_BYTES - _NOTE_RESERVE - len(_dump({**base, **result.extra, "range": [None, None]}))
    budget -= len(_dump(sorted(result.notes))) + 120  # fixed _meta keys and the list's own punctuation
    kept: list[dict] = []
    truncated = result.truncated
    for row in reversed(result.rows) if result.keep_newest else result.rows:
        budget -= len(_dump(row)) + 1
        if budget < 0:
            truncated = True
            break
        kept.append(row)

    if result.keep_newest:
        kept.reverse()
    notes = result.notes | ({"truncated_narrow_the_range"} if truncated else set())
    dates = [row["date"] for row in kept if "date" in row]
    if truncated and dates:  # say which dates the returned rows actually cover
        window_days = [min(dates), max(dates)]
    else:
        window_days = None if window is None else [fmt.day(window.start), fmt.day(window.end)]
    meta = {
        **base,
        "range": window_days,
        "rows": len(kept),
        "truncated": truncated,
        "notes": sorted(notes),
    }
    body = {"_meta": meta, **result.extra}
    if result.key:
        body[result.key] = kept
    return _dump(body), len(kept)
