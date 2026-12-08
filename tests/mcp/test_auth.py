"""Authentication: every HTTP request needs the token, and nothing is revealed without it."""

import pytest
from starlette.testclient import TestClient

from kaya.mcp.server import create_app
from kaya.mcp.settings import Settings
from tests.mcp.conftest import HEADERS, TOKEN


async def refuse_db(url):
    raise AssertionError("the database must not be used")


@pytest.fixture
def anonymous_app():
    settings = Settings.__new__(Settings)  # no database is involved, so no URL or time zone is needed
    object.__setattr__(settings, "tokens", (TOKEN, "next-" + "n" * 40))
    object.__setattr__(settings, "db_url", "unused")
    object.__setattr__(settings, "timezone", None)
    with TestClient(create_app(settings, connect_db=refuse_db)) as client:
        yield client


def rpc(method, **params):
    return {"jsonrpc": "2.0", "id": 1, "method": method, "params": params}


@pytest.mark.parametrize(
    "authorization",
    [None, "", "Bearer", "Bearer wrong", f"Basic {TOKEN}", TOKEN, f"Bearer {TOKEN}x"],
)
def test_requests_without_a_valid_token_get_401_and_no_detail(anonymous_app, authorization):
    headers = {k: v for k, v in HEADERS.items() if k != "Authorization"}
    if authorization is not None:
        headers["Authorization"] = authorization
    for method, path, body in [
        ("post", "/mcp", rpc("tools/list")),  # tool names stay hidden
        ("post", "/mcp", rpc("tools/call", name="get_sync_status", arguments={})),
        ("post", "/mcp", rpc("initialize")),
        ("get", "/mcp", None),
        ("delete", "/mcp", None),
        ("get", "/anything-else", None),
    ]:
        response = getattr(anonymous_app, method)(path, headers=headers, **({"json": body} if body else {}))
        assert response.status_code == 401, (method, path)
        assert response.json() == {"error": "unauthorized"}
        assert response.headers["www-authenticate"] == "Bearer"
        assert "get_sync_status" not in response.text


def test_both_token_slots_are_accepted(anonymous_app):
    for token in (TOKEN, "next-" + "n" * 40):
        headers = HEADERS | {"Authorization": f"Bearer {token}"}
        response = anonymous_app.post("/mcp", json=rpc("tools/list"), headers=headers)
        assert response.status_code == 200
        assert len(response.json()["result"]["tools"]) == 8


def test_startup_fails_without_a_strong_token(monkeypatch):
    monkeypatch.setenv("MCP_DB_URL", "unused")
    monkeypatch.delenv("MCP_TOKEN", raising=False)
    monkeypatch.delenv("MCP_TOKEN_NEXT", raising=False)
    with pytest.raises(ValueError):
        create_app()
    monkeypatch.setenv("MCP_TOKEN", "too-short")
    with pytest.raises(ValueError):
        create_app()
