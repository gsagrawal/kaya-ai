"""Fixtures for the MCP tests: the app over the synthetic seed, queried as the mcp_reader role."""

import json
from pathlib import Path
from zoneinfo import ZoneInfo

import psycopg
import pytest
from psycopg.conninfo import make_conninfo
from starlette.testclient import TestClient

from kaya.mcp.server import create_app
from kaya.mcp.settings import Settings
from tests.conftest import wipe

TOKEN = "mcp-test-token-" + "z" * 40
READER_PASSWORD = "mcp-reader-test"
SEED = Path(__file__).resolve().parents[2] / "supabase" / "seed" / "seed.sql"
HEADERS = {
    "Authorization": f"Bearer {TOKEN}",
    "Accept": "application/json, text/event-stream",
    "Content-Type": "application/json",
}
SEED_RANGE = {"start_date": "2025-03-01", "end_date": "2025-03-07"}


@pytest.fixture(scope="session")
def reader_url(admin_url):
    """mcp_reader is NOLOGIN in the migrations; hosted setup gives it a password, so do the same."""
    with psycopg.connect(admin_url, autocommit=True) as conn:
        conn.execute(f"alter role mcp_reader login password '{READER_PASSWORD}'")
    return make_conninfo(admin_url, user="mcp_reader", password=READER_PASSWORD)


@pytest.fixture
def db(admin_url):
    """An admin connection holding the freshly loaded seed, for assertions and extra data."""
    with psycopg.connect(admin_url, autocommit=True) as conn:
        wipe(conn)
        conn.execute(SEED.read_text())
        yield conn


@pytest.fixture
def settings(reader_url):
    return Settings(tokens=(TOKEN,), db_url=reader_url, timezone=ZoneInfo("Asia/Kolkata"))


class Rpc:
    """A tiny JSON-RPC client for one MCP endpoint."""

    def __init__(self, client: TestClient):
        self.client = client

    def post(self, method: str, params: dict | None = None, headers: dict | None = None):
        body = {"jsonrpc": "2.0", "id": 1, "method": method, "params": params or {}}
        return self.client.post("/mcp", json=body, headers=HEADERS if headers is None else headers)

    def tools(self) -> list[dict]:
        return self.post("tools/list").json()["result"]["tools"]

    def call(self, tool: str, **arguments):
        """(parsed JSON body, is_error) of a tool call."""
        result = self.post("tools/call", {"name": tool, "arguments": arguments}).json()["result"]
        return json.loads(result["content"][0]["text"]), result["isError"]

    def ok(self, tool: str, **arguments) -> dict:
        body, is_error = self.call(tool, **arguments)
        assert not is_error, body
        return body


@pytest.fixture
def rpc(db, settings):
    with TestClient(create_app(settings)) as client:  # the context manager runs the app's lifespan
        yield Rpc(client)
