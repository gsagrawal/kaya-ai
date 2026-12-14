"""The ad-hoc Shortcuts client (shortcuts/) must produce items the real validator accepts."""

import importlib.util
from datetime import UTC, datetime
from pathlib import Path

from kaya.ingest.validate import Upsert, validate_item

_path = Path(__file__).resolve().parents[2] / "shortcuts" / "simulate.py"
_spec = importlib.util.spec_from_file_location("shortcuts_simulate", _path)
simulate = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(simulate)


def test_derived_uuid_is_canonical_and_stable():
    first = simulate.derive_uuid("weight", "2026-12-13T07:30:00+05:30")
    assert first == simulate.derive_uuid("weight", "2026-12-13T07:30:00+05:30")
    assert first != simulate.derive_uuid("body_fat", "2026-12-13T07:30:00+05:30")
    assert len(first) == 36 and first == first.lower()


def test_simulated_payload_items_pass_validation():
    now = datetime.now(UTC)
    for body in simulate.payloads():
        assert body["schema"] == "kaya.v1"
        for item in body["items"]:
            assert isinstance(validate_item(body["stream"], item, now, None), Upsert)
