"""Database fixtures shared by the ingest and MCP tests.

Tests that touch Postgres run against DATABASE_URL (default: the local Supabase stack) and empty the
data tables, so they only run when the database is declared disposable:
    supabase/tests/standalone.sh uv run pytest        # builds a throwaway cluster and sets the flag
    KAYA_DB_IS_DISPOSABLE=1 uv run pytest             # against a local stack you do not mind wiping
"""

import os

import psycopg
import pytest
from psycopg.conninfo import make_conninfo

DEFAULT_URL = "postgresql://postgres:postgres@127.0.0.1:54322/postgres"
# Children before parents, so one TRUNCATE needs no CASCADE.
DATA_TABLES = (
    "raw_payload",
    "metric_hourly",
    "workout",
    "sleep_segment",
    "quantity_sample",
    "blood_pressure_reading",
    "ingest_batch",
    "mcp_audit",
)


def wipe(conn: psycopg.Connection) -> None:
    conn.execute("truncate " + ", ".join(f"health.{t}" for t in DATA_TABLES))


@pytest.fixture(scope="session")
def admin_url():
    if not os.environ.get("KAYA_DB_IS_DISPOSABLE"):
        pytest.skip(
            "database tests wipe the data tables: set KAYA_DB_IS_DISPOSABLE=1 (see tests/conftest.py)"
        )
    url = os.environ.get("DATABASE_URL", DEFAULT_URL)
    try:
        psycopg.connect(url, connect_timeout=3).close()
    except psycopg.OperationalError as exc:
        pytest.skip(f"no database at DATABASE_URL: {exc}")
    return url


def login_url(admin_url: str, role: str) -> str:
    """The roles are NOLOGIN in the migrations; hosted setup gives them a password, so do the same."""
    password = f"{role}-test-password"
    with psycopg.connect(admin_url, autocommit=True) as conn:
        conn.execute(f"alter role {role} login password '{password}'")
    return make_conninfo(admin_url, user=role, password=password)


@pytest.fixture(scope="session")
def writer_url(admin_url):
    return login_url(admin_url, "ingest_writer")


@pytest.fixture(scope="session")
def reader_url(admin_url):
    return login_url(admin_url, "mcp_reader")
