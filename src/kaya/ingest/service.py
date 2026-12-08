"""Processing of one batch: replay check, validation, and one transaction of keyed writes."""

import time
from collections import Counter
from datetime import UTC, datetime

import psycopg
from psycopg.errors import UniqueViolation

from kaya.ingest import store
from kaya.ingest.models import BatchResult, Envelope
from kaya.ingest.validate import Delete, Reject, Upsert, validate_item


class RateLimited(Exception):
    def __init__(self, retry_after: int):
        super().__init__(retry_after)
        self.retry_after = retry_after


def _classify(envelope: Envelope, now: datetime) -> tuple[dict, Counter]:
    """Validate every item. Returns the surviving operations by key (last one wins) and reject counts."""
    key_columns = store.TABLES[envelope.stream][1]
    operations: dict[tuple, Upsert | Delete] = {}
    rejects: Counter = Counter()
    for item in envelope.items:
        try:
            op = validate_item(envelope.stream, item, now, envelope.window)
        except Reject as reject:
            rejects[reject.code] += 1
            continue
        key = (op.uuid,) if isinstance(op, Delete) else tuple(op.values[c] for c in key_columns)
        operations[key] = op
    return operations, rejects


def process_batch(
    conn: psycopg.Connection, envelope: Envelope, document: object, now: datetime | None = None
) -> BatchResult:
    """Commit one batch, or raise and leave nothing behind.

    Replaying a client_batch_id returns the stored result unchanged. Otherwise everything below happens
    in a single transaction, so the caller may send 2xx only once this function has returned.
    """
    started = time.monotonic()
    now = now or datetime.now(UTC)

    operations, rejects = _classify(envelope, now)
    upserts = [op for op in operations.values() if isinstance(op, Upsert)]
    deletes = [op.uuid for op in operations.values() if isinstance(op, Delete)]
    rejected = sum(rejects.values())

    try:
        with conn.transaction():
            store.start_transaction(conn)  # first, so the timeout covers every statement below
            if (replay := store.find_batch(conn, envelope.client_batch_id)) is not None:
                return replay
            if (wait := store.rate_limit_wait(conn)) is not None:
                raise RateLimited(wait)

            batch_id = store.insert_batch(conn, envelope)
            store.store_payload(conn, batch_id, document)
            store.upsert_rows(conn, envelope.stream, batch_id, upserts)
            store.mark_deleted(conn, envelope.stream, batch_id, deletes)
            removed = 0
            # Window-replace needs a window known to be complete. A rejected item may have been an hour
            # that exists, and an empty payload is what a locked phone or a client bug sends, so in
            # both cases nothing is removed; the next sync with data repairs the window.
            if envelope.window is not None and not rejected and upserts:
                removed = store.replace_window(conn, batch_id, envelope.window)
            result = BatchResult(
                client_batch_id=envelope.client_batch_id,
                received=len(envelope.items),
                upserted=len(upserts),
                deleted=len(deletes) + removed,
                rejected=rejected,
                reject_reasons=dict(rejects),
            )
            store.finish_batch(conn, batch_id, result, int((time.monotonic() - started) * 1000))
    except UniqueViolation:
        # Two requests carried the same client_batch_id at once; the other one won.
        if (replay := store.find_batch(conn, envelope.client_batch_id)) is None:
            raise
        return replay
    return result
