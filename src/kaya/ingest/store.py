"""All SQL of the ingest service. Every function runs inside the caller's transaction.

The database role is `ingest_writer`: it can insert and update but never delete, so removals are soft
(`is_deleted`) and a later upsert of the same key brings the row back.
"""

import uuid
from datetime import datetime

import psycopg
from psycopg import sql
from psycopg.types.json import Jsonb

from kaya.ingest.models import BatchResult, Envelope
from kaya.ingest.validate import Upsert, Window

# stream -> (table, key columns). Names are fixed here, never taken from the request.
TABLES = {
    "hourly": ("metric_hourly", ("metric", "bucket_start")),
    "workouts": ("workout", ("uuid",)),
    "sleep": ("sleep_segment", ("uuid",)),
    "quantity": ("quantity_sample", ("uuid",)),
    "blood_pressure": ("blood_pressure_reading", ("uuid",)),
}

STATEMENT_TIMEOUT_MS = 8_000
INGEST_LOCK_KEY = 0x4B617961_0001  # arbitrary constant: "Kaya" + 1, shared by every ingest transaction
RATE_LIMIT_PER_HOUR = 120


def start_transaction(conn: psycopg.Connection) -> None:
    """Bound every statement of this transaction, then admit one batch at a time.

    SET LOCAL is pooler-safe, unlike session settings. The advisory lock is transaction-scoped and
    taken before anything is read, so the rate-limit count and window-replace each see every batch that
    committed before them. Under READ COMMITTED, two concurrent batches could otherwise both pass the
    count at 119, or both replace the same hourly window without seeing each other's rows. One user
    sends a handful of batches an hour, so serialising them costs nothing; a waiting batch is bounded
    by the statement timeout like every other statement.
    """
    conn.execute("select set_config('statement_timeout', %s, true)", (str(STATEMENT_TIMEOUT_MS),))
    conn.execute("select pg_advisory_xact_lock(%s)", (INGEST_LOCK_KEY,))


def rate_limit_wait(conn: psycopg.Connection) -> int | None:
    """Seconds to wait if the last hour already holds the maximum number of batches, else None.

    Counting committed batches keeps the limiter stateless, which a serverless host requires: instances
    share nothing but the database.
    """
    count, oldest = conn.execute(
        "select count(*), min(received_at) from health.ingest_batch "
        "where received_at > now() - interval '1 hour'"
    ).fetchone()
    if count < RATE_LIMIT_PER_HOUR:
        return None
    return max(1, int((oldest - datetime.now(oldest.tzinfo)).total_seconds()) + 3600)


def find_batch(conn: psycopg.Connection, client_batch_id: uuid.UUID) -> BatchResult | None:
    """The stored result of an already committed batch, for the replay short-circuit."""
    row = conn.execute(
        "select n_received, n_upserted, n_deleted, n_rejected, reject_summary "
        "from health.ingest_batch where client_batch_id = %s",
        (client_batch_id,),
    ).fetchone()
    return None if row is None else BatchResult(client_batch_id, *row)


def insert_batch(conn: psycopg.Connection, envelope: Envelope) -> uuid.UUID:
    """Create the batch row that every ingested row references. Counts are filled in by finish_batch."""
    return conn.execute(
        "insert into health.ingest_batch (client_batch_id, stream, installation_id, app_version, status) "
        "values (%s, %s, %s, %s, 'ok') returning id",
        (envelope.client_batch_id, envelope.stream, envelope.installation_id, envelope.app_version),
    ).fetchone()[0]


def store_payload(conn: psycopg.Connection, batch_id: uuid.UUID, document: object) -> None:
    """Keep the exact request body for 14 days (replay and debugging)."""
    conn.execute(
        "insert into health.raw_payload (batch_id, body) values (%s, %s)", (batch_id, Jsonb(document))
    )


def upsert_rows(conn: psycopg.Connection, stream: str, batch_id: uuid.UUID, rows: list[Upsert]) -> None:
    """Insert or overwrite rows by key (last write wins) and clear any earlier soft delete."""
    if not rows:
        return
    table, key = TABLES[stream]
    columns = list(rows[0].values)  # chosen by the validators, identical for every row of a stream
    statement = sql.SQL(
        "insert into health.{table} ({columns}, ingest_batch_id) "
        "values ({placeholders}, %(ingest_batch_id)s) "
        "on conflict ({key}) do update set {assignments}, is_deleted = false, "
        "ingest_batch_id = excluded.ingest_batch_id"
    ).format(
        table=sql.Identifier(table),
        columns=sql.SQL(", ").join(map(sql.Identifier, columns)),
        placeholders=sql.SQL(", ").join(sql.Placeholder(c) for c in columns),
        key=sql.SQL(", ").join(map(sql.Identifier, key)),
        assignments=sql.SQL(", ").join(
            sql.SQL("{c} = excluded.{c}").format(c=sql.Identifier(c)) for c in columns if c not in key
        ),
    )
    with conn.cursor() as cur:
        cur.executemany(statement, [{**row.values, "ingest_batch_id": batch_id} for row in rows])


def mark_deleted(conn: psycopg.Connection, stream: str, batch_id: uuid.UUID, uuids: list[str]) -> None:
    """Soft-delete rows by sample UUID. Unknown UUIDs are fine: there is nothing to hide."""
    if not uuids:
        return
    table, _ = TABLES[stream]
    statement = sql.SQL(
        "update health.{table} set is_deleted = true, ingest_batch_id = %s where uuid = %s"
    ).format(table=sql.Identifier(table))
    with conn.cursor() as cur:
        cur.executemany(statement, [(batch_id, u) for u in uuids])


def replace_window(conn: psycopg.Connection, batch_id: uuid.UUID, window: Window) -> int:
    """Soft-delete hourly rows inside the window that this batch did not (re)write; returns how many.

    Every row the batch upserted now carries its batch id, so "not in the payload" is "another batch id".
    """
    return conn.execute(
        "update health.metric_hourly set is_deleted = true, ingest_batch_id = %s "
        "where bucket_start >= %s and bucket_start < %s and not is_deleted and ingest_batch_id <> %s",
        (batch_id, window.start, window.end, batch_id),
    ).rowcount


def finish_batch(
    conn: psycopg.Connection, batch_id: uuid.UUID, result: BatchResult, duration_ms: int
) -> None:
    conn.execute(
        "update health.ingest_batch set status = %s, n_received = %s, n_upserted = %s, n_deleted = %s, "
        "n_rejected = %s, reject_summary = %s, duration_ms = %s where id = %s",
        (
            result.status,
            result.received,
            result.upserted,
            result.deleted,
            result.rejected,
            Jsonb(result.reject_reasons),
            duration_ms,
            batch_id,
        ),
    )
