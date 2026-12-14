"""Parsing and checking of the kaya.v1 request envelope (docs/05-ingestion-design.md section 2)."""

import json
import math
import uuid
from datetime import datetime, timedelta

from kaya.core.timestamps import TimestampError, parse_timestamp
from kaya.ingest.models import BadRequest, Envelope
from kaya.ingest.validate import Reject, Window, parse_plausible, valid_app_version

SCHEMA = "kaya.v1"
STREAMS = ("hourly", "workouts", "sleep", "quantity", "blood_pressure")
MAX_ITEMS = 2_000
# A window-replace marks every hourly row inside it that is missing from the payload as deleted, so a
# mistaken huge window would erase a lot. The app sends 3 to 7 days; a month leaves room.
MAX_WINDOW = timedelta(days=31)

REQUIRED = {"schema", "client_batch_id", "stream", "items"}
OPTIONAL = {"installation_id", "app_version", "sent_at", "window"}


class TooManyItems(Exception):
    """More than MAX_ITEMS items in one request (413)."""


def _no_constants(name: str):
    raise ValueError(f"{name} is not valid JSON")


def _finite_float(text: str) -> float:
    value = float(text)
    if not math.isfinite(value):  # 1e999 parses to infinity
        raise ValueError("number out of range")
    return value


def load_json(body: bytes) -> object:
    """Parse the body into something Postgres jsonb can store.

    The whole request is kept as jsonb in raw_payload, so values jsonb refuses must be turned away up
    front: NaN and Infinity (including 1e999) and the NUL character. Otherwise one bad item would fail
    the insert and the app would retry a batch that can never succeed.
    """
    try:
        document = json.loads(body, parse_constant=_no_constants, parse_float=_finite_float)
    except (ValueError, RecursionError) as exc:  # includes UnicodeDecodeError and JSONDecodeError
        raise BadRequest("not JSON") from exc
    # Checked on the decoded text, not the raw bytes: "\u0000" can also arrive in a UTF-16 body, and
    # "\ud800" decodes to a lone surrogate that Postgres refuses.
    if not _storable_text(document):
        raise BadRequest("text jsonb cannot store")
    return document


def _storable_text(document: object) -> bool:
    """True if every string and object key can be stored in jsonb (no NUL, no lone surrogate)."""
    pending = [document]
    while pending:
        node = pending.pop()
        if isinstance(node, dict):
            pending.extend(node.keys())
            pending.extend(node.values())
        elif isinstance(node, list):
            pending.extend(node)
        elif isinstance(node, str):
            if "\x00" in node:
                return False
            try:
                node.encode("utf-8")  # raises for lone surrogates; valid pairs were already combined
            except UnicodeEncodeError:
                return False
    return True


def _uuid(value: object) -> uuid.UUID:
    try:
        if not isinstance(value, str):
            raise ValueError
        return uuid.UUID(value)
    except ValueError:
        raise BadRequest("bad uuid") from None


def _window(value: object, now: datetime) -> Window:
    if not isinstance(value, dict) or set(value) != {"from", "to"}:
        raise BadRequest("bad window")
    try:
        start, end = parse_plausible(value["from"], now), parse_plausible(value["to"], now)
    except Reject:
        raise BadRequest("bad window") from None
    if not start.utc < end.utc <= start.utc + MAX_WINDOW:
        raise BadRequest("bad window")
    return Window(start.utc, end.utc)


def parse_envelope(document: object, now: datetime) -> Envelope:
    """Check everything except the items themselves. Raises BadRequest or TooManyItems."""
    if not isinstance(document, dict) or set(document) - REQUIRED - OPTIONAL or REQUIRED - set(document):
        raise BadRequest("bad envelope")
    if document["schema"] != SCHEMA:
        raise BadRequest("unknown schema")
    stream = document["stream"]
    if stream not in STREAMS:
        raise BadRequest("unknown stream")
    items = document["items"]
    if not isinstance(items, list):
        raise BadRequest("items is not a list")
    if len(items) > MAX_ITEMS:
        raise TooManyItems

    # The window exists for the hourly stream only (window-replace), and there it is mandatory.
    if (stream == "hourly") != ("window" in document):
        raise BadRequest("window is required for hourly and only for hourly")

    app_version = document.get("app_version")
    if app_version is not None and not valid_app_version(app_version):
        raise BadRequest("bad app_version")
    if "sent_at" in document:  # informational and not stored, but it must still be a timestamp
        try:
            parse_timestamp(document["sent_at"])
        except TimestampError:
            raise BadRequest("bad sent_at") from None
    installation_id = document.get("installation_id")

    return Envelope(
        client_batch_id=_uuid(document["client_batch_id"]),
        stream=stream,
        items=items,
        window=_window(document["window"], now) if stream == "hourly" else None,
        installation_id=None if installation_id is None else _uuid(installation_id),
        app_version=app_version,
    )
