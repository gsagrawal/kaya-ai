"""Parsing of the ISO 8601 timestamps in the payload, which always carry a UTC offset."""

from dataclasses import dataclass
from datetime import UTC, datetime, timedelta

MAX_OFFSET = timedelta(hours=18)  # matches the tz_offset_min check in the database


class TimestampError(ValueError):
    """The value is not an ISO 8601 timestamp with a whole-minute UTC offset."""


@dataclass(frozen=True)
class Timestamp:
    local: datetime  # carries its own offset; fields like .minute are in the sample's local time
    utc: datetime
    offset_min: int


def parse_timestamp(value: object) -> Timestamp:
    if not isinstance(value, str):
        raise TimestampError("not a string")
    try:
        parsed = datetime.fromisoformat(value)
    except ValueError as exc:
        raise TimestampError("not ISO 8601") from exc
    offset = parsed.utcoffset()
    if offset is None:
        raise TimestampError("no UTC offset")
    if offset.total_seconds() % 60 or abs(offset) > MAX_OFFSET:
        raise TimestampError("unsupported UTC offset")
    try:
        utc = parsed.astimezone(UTC)
    except OverflowError:  # a date at the very edge of the calendar has no UTC equivalent
        raise TimestampError("out of range") from None
    return Timestamp(local=parsed, utc=utc, offset_min=int(offset.total_seconds() // 60))
