"""Validation of the typed arguments (dates and the date range) shared by the tools."""

import re
from dataclasses import dataclass
from datetime import date, timedelta

from kaya.mcp.errors import ToolFailure

MAX_RANGE_DAYS = 92
DEFAULT_RANGE_DAYS = 7
DATE_PATTERN = r"^\d{4}-\d{2}-\d{2}$"
_DATE = re.compile(DATE_PATTERN)


@dataclass(frozen=True)
class DateRange:
    start: date
    end: date  # inclusive

    @property
    def days(self) -> int:
        return (self.end - self.start).days + 1

    def preceding(self) -> "DateRange":
        """The equal-length period that ends the day before this one starts."""
        try:
            return DateRange(self.start - timedelta(days=self.days), self.start - timedelta(days=1))
        except OverflowError:  # a range starting at the very beginning of the calendar
            raise ToolFailure("invalid_argument") from None


def parse_date(value: str) -> date:
    if not _DATE.fullmatch(value):
        raise ToolFailure("invalid_argument", "Dates must be YYYY-MM-DD.")
    try:
        return date.fromisoformat(value)
    except ValueError:
        raise ToolFailure("invalid_argument", "Dates must be real calendar dates, YYYY-MM-DD.") from None


def resolve_range(start_date: str | None, end_date: str | None, today: date) -> DateRange:
    """Local-date range, inclusive. Defaults to the last 7 days including today; at most 92 days."""
    end = parse_date(end_date) if end_date else today
    try:
        start = parse_date(start_date) if start_date else end - timedelta(days=DEFAULT_RANGE_DAYS - 1)
    except OverflowError:
        raise ToolFailure("invalid_argument") from None
    if start > end:
        raise ToolFailure("invalid_argument", "start_date must not be after end_date.")
    result = DateRange(start, end)
    if result.days > MAX_RANGE_DAYS:
        raise ToolFailure("range_too_large")
    return result
