"""Request handling that happens before the database: auth, content type, size, envelope."""

import json

import pytest
from fastapi.testclient import TestClient

from kaya.core.auth import validate_tokens
from kaya.ingest.app import MAX_BODY_BYTES, create_app
from kaya.ingest.settings import Settings
from tests.ingest.conftest import TOKEN


def post(client, body, **kwargs):
    kwargs.setdefault("headers", {"Content-Type": "application/json"})
    content = body if isinstance(body, bytes) else json.dumps(body)
    return client.post("/v1/batches", content=content, **kwargs)


def anonymous(client) -> TestClient:
    return TestClient(client.app)


def test_health_needs_no_token_and_reveals_nothing(unused_db_client):
    response = anonymous(unused_db_client).get("/health")
    assert (response.status_code, response.json()) == (200, {"ok": True})


@pytest.mark.parametrize("headers", [{}, {"Authorization": "Bearer wrong"}, {"Authorization": TOKEN}])
def test_missing_or_wrong_token_is_401_without_detail(unused_db_client, fixture, headers):
    response = post(anonymous(unused_db_client), fixture("workouts"), headers=headers)
    assert (response.status_code, response.json()) == (401, {"error": "unauthorized"})
    assert unused_db_client.db_calls == []


def test_the_next_token_slot_is_accepted_during_rotation(fixture):
    next_token = "next-token-" + "y" * 40
    app = create_app(Settings(tokens=(TOKEN, next_token), db_url="unused"), connect_db=lambda _: 1 / 0)
    headers = {"Authorization": f"Bearer {next_token}", "Content-Type": "application/json"}
    # Authenticated, so it gets past 401 and fails at the (fake) database with the generic retry error.
    assert post(TestClient(app), fixture("workouts"), headers=headers).status_code == 500


def test_weak_or_missing_tokens_stop_startup():
    with pytest.raises(ValueError):
        validate_tokens("short")
    with pytest.raises(ValueError):
        validate_tokens(None, "")


def test_generated_docs_are_off(unused_db_client):
    for path in ("/docs", "/redoc", "/openapi.json"):
        assert anonymous(unused_db_client).get(path).status_code == 404


def test_other_content_types_are_415(unused_db_client, fixture):
    response = post(unused_db_client, fixture("workouts"), headers={"Content-Type": "text/plain"})
    assert response.status_code == 415


def test_charset_parameter_is_fine(unused_db_client):
    response = post(unused_db_client, b"{}", headers={"Content-Type": "application/json; charset=utf-8"})
    assert response.status_code == 400  # past the type check, rejected as an envelope


def test_oversized_body_is_413(unused_db_client):
    assert post(unused_db_client, b" " * (MAX_BODY_BYTES + 1)).status_code == 413


def test_more_than_2000_items_is_413(unused_db_client, fixture):
    batch = fixture("workouts")
    batch["items"] = [{}] * 2001
    assert post(unused_db_client, batch).status_code == 413


def bad_envelopes(fixture):
    unknown_schema = fixture("workouts") | {"schema": "kaya.v2"}
    return {
        "not json": b"{nope",
        "NaN constant": b'{"schema": NaN}',
        "not an object": b"[]",
        "number beyond float range": b'{"schema": "kaya.v1", "items": [{"qty": 1e999}]}',
        "NUL character": json.dumps(fixture("sleep") | {"items": [{"x": "a\u0000b"}]}).encode(),
        # Built from a valid fixture so that only the decoded text can make them fail.
        "NUL character as an object key": json.dumps(
            fixture("workouts") | {"items": [{"a\u0000": 1}]}
        ).encode(),
        "NUL in a UTF-16 body": json.dumps(fixture("workouts") | {"items": ["a\u0000"]}).encode("utf-16"),
        "lone surrogate": json.dumps(fixture("workouts") | {"items": [{"x": "\ud800"}]}).encode(),
        "nested too deep": b"[" * 200_000,
        "window from at the edge of the calendar": fixture("hourly")
        | {"window": {"from": "0001-01-01T00:00:00+05:00", "to": "2025-03-01T11:00:00+05:30"}},
        "sent_at at the edge of the calendar": fixture("workouts") | {"sent_at": "9999-12-31T23:59:59-05:00"},
        "unknown schema": unknown_schema,
        "extra field": fixture("workouts") | {"note": "hello"},
        "unknown stream": fixture("workouts") | {"stream": "mood"},
        "bad batch id": fixture("workouts") | {"client_batch_id": "nope"},
        "items not a list": fixture("workouts") | {"items": {}},
        "hourly without window": {k: v for k, v in fixture("hourly").items() if k != "window"},
        "window on another stream": fixture("workouts") | {"window": fixture("hourly")["window"]},
        "window ends before it starts": fixture("hourly")
        | {"window": {"from": "2025-03-01T11:00:00+05:30", "to": "2025-03-01T08:00:00+05:30"}},
        "window longer than a month": fixture("hourly")
        | {"window": {"from": "2025-01-01T00:00:00+05:30", "to": "2025-03-01T00:00:00+05:30"}},
        "app_version is prose": fixture("workouts") | {"app_version": "my phone, v1"},
        "sent_at without offset": fixture("workouts") | {"sent_at": "2025-03-01T12:00:00"},
    }


def test_bad_envelopes_are_400_and_never_reach_the_database(unused_db_client, fixture):
    for name, body in bad_envelopes(fixture).items():
        response = post(unused_db_client, body)
        assert (response.status_code, response.json()) == (400, {"error": "bad_request"}), name
    assert unused_db_client.db_calls == []


def test_a_valid_surrogate_pair_is_kept():
    from kaya.ingest.envelope import load_json

    assert load_json(b'{"x": "\\ud83d\\ude00"}') == {"x": "\U0001f600"}
