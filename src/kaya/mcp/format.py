"""Turning database values into the JSON a response may contain: numbers, ISO dates and ISO times."""

from datetime import date, datetime
from decimal import Decimal
from zoneinfo import ZoneInfo


def num(value: Decimal | float | int | None) -> int | float | None:
    """A JSON number: whole values as integers, others rounded to two decimals; None stays None."""
    if value is None:
        return None
    rounded = round(float(value), 2)
    return int(rounded) if rounded.is_integer() else rounded


class Formatter:
    def __init__(self, timezone: ZoneInfo):
        self.timezone = timezone

    def day(self, value: date | None) -> str | None:
        return None if value is None else value.isoformat()

    def moment(self, value: datetime | None) -> str | None:
        """An instant as ISO 8601 in the user's time zone, to the second."""
        return None if value is None else value.astimezone(self.timezone).isoformat(timespec="seconds")

    def today(self, now: datetime) -> date:
        return now.astimezone(self.timezone).date()
