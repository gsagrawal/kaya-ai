"""Shared fixtures for the ingest tests.

The database fixtures (admin_url, wipe) are in tests/conftest.py.
"""

import copy
import json
from pathlib import Path

import psycopg
import pytest
from fastapi.testclient import TestClient
from psycopg.conninfo import make_conninfo

from kaya.ingest.app import create_app
from kaya.ingest.settings import Settings
from tests.conftest import wipe

TOKEN = "test-token-" + "x" * 40
FIXTURES = Path(__file__).resolve().parents[2] / "fixtures" / "kaya.v1"
WRITER_PASSWORD = "ingest-writer-test"


def load_fixture(name: str) -> dict:
    return json.loads((FIXTURES / f"{name}.json").read_text())


@pytest.fixture
def fixture():
    """A fresh, mutable copy of a fixture payload by name (e.g. fixture("workouts"))."""
    cache: dict[str, dict] = {}

    def get(name: str) -> dict:
        cache.setdefault(name, load_fixture(name))
        return copy.deepcopy(cache[name])

    return get


@pytest.fixture
def unused_db_client():
    """A client whose database must never be touched: for tests that fail before the database."""
    calls = []

    def refuse(url):
        calls.append(url)
        raise AssertionError("the database must not be used")

    app = create_app(Settings(tokens=(TOKEN,), db_url="unused"), connect_db=refuse)
    client = TestClient(app, headers={"Authorization": f"Bearer {TOKEN}"})
    client.db_calls = calls
    return client


@pytest.fixture(scope="session")
def writer_url(admin_url):
    """ingest_writer is NOLOGIN in the migrations; hosted setup gives it a password, so do the same."""
    with psycopg.connect(admin_url, autocommit=True) as conn:
        conn.execute(f"alter role ingest_writer login password '{WRITER_PASSWORD}'")
    return make_conninfo(admin_url, user="ingest_writer", password=WRITER_PASSWORD)


@pytest.fixture
def db(admin_url):
    """An admin connection for assertions, after emptying the data tables."""
    with psycopg.connect(admin_url, autocommit=True) as conn:
        wipe(conn)
        yield conn


@pytest.fixture
def client(db, writer_url):
    return TestClient(
        create_app(Settings(tokens=(TOKEN,), db_url=writer_url)),
        headers={"Authorization": f"Bearer {TOKEN}"},
    )
