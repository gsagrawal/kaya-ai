"""Shared fixtures for the ingest tests.

Tests that touch Postgres run against DATABASE_URL (default: the local Supabase stack) and TRUNCATE the
ingest tables between tests, so they only run when the database is declared disposable:
    supabase/tests/standalone.sh uv run pytest        # builds a throwaway cluster and sets the flag
    KAYA_DB_IS_DISPOSABLE=1 uv run pytest             # against a local stack you do not mind wiping
"""

import copy
import json
import os
from pathlib import Path

import psycopg
import pytest
from fastapi.testclient import TestClient
from psycopg.conninfo import make_conninfo

from kaya.ingest.app import create_app
from kaya.ingest.settings import Settings

TOKEN = "test-token-" + "x" * 40
FIXTURES = Path(__file__).resolve().parents[2] / "fixtures" / "kaya.v1"
DEFAULT_URL = "postgresql://postgres:postgres@127.0.0.1:54322/postgres"
WRITER_PASSWORD = "ingest-writer-test"
# Children before parents, so one TRUNCATE needs no CASCADE.
DATA_TABLES = (
    "raw_payload",
    "metric_hourly",
    "workout",
    "sleep_segment",
    "quantity_sample",
    "blood_pressure_reading",
    "ingest_batch",
)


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
def admin_url():
    if not os.environ.get("KAYA_DB_IS_DISPOSABLE"):
        pytest.skip("database tests wipe the ingest tables: set KAYA_DB_IS_DISPOSABLE=1 (see conftest)")
    url = os.environ.get("DATABASE_URL", DEFAULT_URL)
    try:
        psycopg.connect(url, connect_timeout=3).close()
    except psycopg.OperationalError as exc:
        pytest.skip(f"no database at DATABASE_URL: {exc}")
    return url


@pytest.fixture(scope="session")
def writer_url(admin_url):
    """ingest_writer is NOLOGIN in the migrations; hosted setup gives it a password, so do the same."""
    with psycopg.connect(admin_url, autocommit=True) as conn:
        conn.execute(f"alter role ingest_writer login password '{WRITER_PASSWORD}'")
    return make_conninfo(admin_url, user="ingest_writer", password=WRITER_PASSWORD)


def wipe(conn: psycopg.Connection) -> None:
    conn.execute("truncate " + ", ".join(f"health.{t}" for t in DATA_TABLES))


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
