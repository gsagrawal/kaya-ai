"""The whole pipeline in one process: the phone's payloads go into the ingest service, and Claude's tools
read them back out of the MCP server, through the real database roles and views.

This is the local rehearsal of the personal setup (docs/13-personal-setup.md): same code, same database
schema, same roles; only the hosting and the HealthKit reads are missing.
"""

import json
import uuid
from pathlib import Path
from zoneinfo import ZoneInfo

import psycopg
import pytest
from starlette.testclient import TestClient

from kaya.ingest.app import create_app as create_ingest
from kaya.ingest.settings import Settings as IngestSettings
from kaya.mcp.server import create_app as create_mcp
from kaya.mcp.settings import Settings as McpSettings
from tests.conftest import wipe
from tests.mcp.conftest import HEADERS as MCP_HEADERS
from tests.mcp.conftest import Rpc

FIXTURES = Path(__file__).resolve().parents[2] / "fixtures" / "kaya.v1"
INGEST_TOKEN = "e2e-ingest-token-" + "i" * 40
DAYS = {"start_date": "2025-03-01", "end_date": "2025-03-03"}


@pytest.fixture
def phone(admin_url, writer_url):
    """What the iOS app does: POST kaya.v1 batches with the ingest token."""
    with psycopg.connect(admin_url, autocommit=True) as conn:
        wipe(conn)
    client = TestClient(
        create_ingest(IngestSettings(tokens=(INGEST_TOKEN,), db_url=writer_url)),
        headers={"Authorization": f"Bearer {INGEST_TOKEN}"},
    )

    def send(stream: str, **changes) -> dict:
        batch = json.loads((FIXTURES / f"{stream}.json").read_text())
        batch = {**batch, "client_batch_id": changes.pop("client_batch_id", None) or batch["client_batch_id"]}
        batch.update(changes)
        response = client.post("/v1/batches", json=batch)
        assert response.status_code == 200, response.text
        return response.json()

    return send


@pytest.fixture
def claude(reader_url):
    """What Claude does: call tools on the MCP server with the MCP token."""
    settings = McpSettings(
        tokens=(MCP_HEADERS["Authorization"].removeprefix("Bearer "),),
        db_url=reader_url,
        timezone=ZoneInfo("Asia/Kolkata"),
    )
    with TestClient(create_mcp(settings)) as client:
        yield Rpc(client)


def sync_everything(phone):
    return {stream: phone(stream) for stream in ("hourly", "workouts", "sleep", "quantity", "blood_pressure")}


def test_nothing_is_reported_before_the_first_sync(phone, claude):
    status = claude.ok("get_sync_status")
    assert status["status"] == "no_data" and status["_meta"]["data_through"] is None


def test_a_first_sync_shows_up_in_every_tool(phone, claude):
    results = sync_everything(phone)
    assert all(r["rejected"] == 0 for r in results.values())

    status = claude.ok("get_sync_status")
    assert status["status"] == "fresh"  # the batches were just received
    assert status["streams"]["workouts"]["last_ingested_at"] is not None

    day = claude.ok("get_daily_summary", **DAYS)["days"][0]
    assert day["date"] == "2025-03-01"
    assert day["steps"] == 2610  # 420 + 1310 + 880 over the three hours in the fixture
    assert day["coverage_hours"] == 3 and day["total_kcal"] is None  # too few hours for a daily total
    assert day["workouts_count"] == 1 and day["weight_kg"] == 72.4

    workouts = claude.ok("get_workouts", **DAYS)["workouts"]
    assert [w["type"] for w in workouts] == ["strength", "running"] or workouts[0]["type"] in {
        "running",
        "strength",
        "other",
    }
    run = claude.ok("get_workouts", workout_type="running", **DAYS)["workouts"][0]
    assert (run["distance_km"], run["duration_min"], run["is_indoor"]) == (6.2, 40, False)
    assert claude.ok("get_workout", workout_id=run["workout_id"])["workouts"] == [run]

    night = claude.ok("get_sleep", **DAYS)["nights"][0]
    assert night["date"] == "2025-03-01" and night["deep_h"] == 0.83 and night["awake_h"] == 0.17

    kinds = {m["kind"] for m in claude.ok("get_body_measurements", **DAYS)["measurements"]}
    assert kinds == {"weight", "body_fat", "waist", "vo2_max"}

    bp = claude.ok("get_blood_pressure", **DAYS)
    assert (bp["count"], [r["category"] for r in bp["readings"]]) == (2, ["normal", "stage_1"])

    trend = claude.ok("get_metric_trend", metric="steps", **DAYS)
    assert trend["buckets"][0]["avg"] == 2610


def test_resending_everything_changes_nothing_claude_can_see(phone, claude):
    sync_everything(phone)
    before = {tool: claude.ok(tool, **DAYS) for tool in ("get_daily_summary", "get_workouts", "get_sleep")}
    for body in before.values():
        body["_meta"].pop("generated_at")

    for stream in ("hourly", "workouts", "sleep", "quantity", "blood_pressure"):  # new batch ids, same data
        phone(stream, client_batch_id=str(uuid.uuid4()))
    after = {tool: claude.ok(tool, **DAYS) for tool in before}
    for body in after.values():
        body["_meta"].pop("generated_at")
    assert after == before


def test_a_correction_on_the_phone_reaches_claude(phone, claude):
    sync_everything(phone)
    corrected = json.loads((FIXTURES / "hourly.json").read_text())["items"]
    corrected[0]["qty"] = 1000  # the first hour's steps were re-read from the Watch
    phone("hourly", client_batch_id="22222222-2222-4222-8222-222222222222", items=corrected)
    assert claude.ok("get_daily_summary", **DAYS)["days"][0]["steps"] == 2610 - 420 + 1000


def test_a_workout_deleted_in_health_disappears_from_claude(phone, claude):
    sync_everything(phone)
    workout_id = claude.ok("get_workouts", workout_type="running", **DAYS)["workouts"][0]["workout_id"]
    phone(
        "workouts",
        client_batch_id="33333333-3333-4333-8333-333333333333",
        items=[{"uuid": workout_id, "deleted": True}],
    )
    assert claude.ok("get_workouts", **DAYS)["_meta"]["rows"] == 2
    body, is_error = claude.call("get_workout", workout_id=workout_id)
    assert is_error and body["error"] == "not_found"


def test_an_hour_dropped_from_a_resent_window_disappears_from_claude(phone, claude):
    sync_everything(phone)
    items = [
        i for i in json.loads((FIXTURES / "hourly.json").read_text())["items"] if "09:00" not in i["start"]
    ]
    phone("hourly", client_batch_id="44444444-4444-4444-8444-444444444444", items=items)
    assert claude.ok("get_daily_summary", **DAYS)["days"][0]["steps"] == 2610 - 1310


def test_claude_cannot_see_anything_the_phone_did_not_send_as_data(phone, claude):
    sync_everything(phone)
    text = json.dumps(
        [claude.ok(tool, **DAYS) for tool in ("get_workouts", "get_sleep", "get_daily_summary")]
    )
    assert "installation" not in text and "0.1.0" not in text  # envelope metadata stays server-side
