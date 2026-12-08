"""The idempotency cases of docs/05-ingestion-design.md section 5, against a real Postgres."""

import copy
import logging
import uuid
from decimal import Decimal

import pytest

from kaya.ingest import store
from tests.ingest.conftest import wipe

STREAM_TABLES = {
    "hourly": "metric_hourly",
    "workouts": "workout",
    "sleep": "sleep_segment",
    "quantity": "quantity_sample",
    "blood_pressure": "blood_pressure_reading",
}


def send(client, batch, expect=200):
    """POST a batch under a fresh client_batch_id (a new request, not a replay)."""
    batch = copy.deepcopy(batch) | {"client_batch_id": str(uuid.uuid4())}
    return resend(client, batch, expect)


def resend(client, batch, expect=200):
    response = client.post("/v1/batches", json=batch)
    assert response.status_code == expect, response.text
    return response.json()


def count(db, table, where="true"):
    return db.execute(f"select count(*) from health.{table} where {where}").fetchone()[0]


def snapshot(db, table):
    """Table contents without the bookkeeping columns, in a stable order."""
    cols = "select string_agg(column_name, ', ' order by column_name) from information_schema.columns "
    cols += f"where table_schema = 'health' and table_name = '{table}' "
    cols += "and column_name not in ('ingest_batch_id', 'updated_at', 'local_date')"
    names = db.execute(cols).fetchone()[0]
    return db.execute(f"select {names} from health.{table} order by {names}").fetchall()


def hours(batch, *starts_to_keep):
    """The hourly fixture reduced to the given hours (e.g. '08', '09')."""
    batch = copy.deepcopy(batch)
    batch["items"] = [i for i in batch["items"] if i["start"][11:13] in starts_to_keep]
    return batch


# --- replay -------------------------------------------------------------------------------------


@pytest.mark.parametrize("stream", STREAM_TABLES)
def test_replaying_a_fixture_three_times_changes_nothing(client, db, fixture, stream):
    batch = fixture(stream)
    first = resend(client, batch)
    before = snapshot(db, STREAM_TABLES[stream])
    assert first["rejected"] == 0 and first["upserted"] == len(batch["items"])

    assert resend(client, batch) == first  # exact replay: the stored result, no reprocessing
    assert resend(client, batch) == first
    assert snapshot(db, STREAM_TABLES[stream]) == before
    assert count(db, "ingest_batch") == 1


@pytest.mark.parametrize("stream", STREAM_TABLES)
def test_the_same_data_under_new_batch_ids_changes_nothing(client, db, fixture, stream):
    batch = fixture(stream)
    send(client, batch)
    before = snapshot(db, STREAM_TABLES[stream])
    send(client, batch)
    send(client, batch)
    assert snapshot(db, STREAM_TABLES[stream]) == before
    assert count(db, "ingest_batch") == 3


def test_a_replayed_request_does_not_count_towards_the_rate_limit(client, db, fixture):
    batch = fixture("workouts")
    for _ in range(3):
        resend(client, batch)
    assert count(db, "ingest_batch") == 1


def test_concurrent_requests_with_one_batch_id_commit_once(client, db, fixture, monkeypatch):
    """Both requests pass the replay check; the unique key lets one win and the other get its result."""
    batch = fixture("workouts")
    real_find = store.find_batch
    calls = iter([None])  # the first lookup, before the other request has committed, finds nothing
    monkeypatch.setattr(store, "find_batch", lambda conn, bid: next(calls, None) or real_find(conn, bid))

    first = resend(client, batch)
    calls = iter([None])
    second = resend(client, batch)
    assert second == first
    assert count(db, "ingest_batch") == 1


# --- overlap, correction, windows ----------------------------------------------------------------


def window_batch(fixture, *keep):
    """The hourly fixture restricted to some hours, with a window covering exactly those hours."""
    batch = hours(fixture("hourly"), *keep)
    first, last = int(keep[0]), int(keep[-1])
    batch["window"] = {
        "from": f"2025-03-01T{first:02d}:00:00+05:30",
        "to": f"2025-03-01T{last + 1:02d}:00:00+05:30",
    }
    return batch


def test_overlapping_hourly_windows_give_the_same_result_in_either_order(client, db, fixture):
    early, late = window_batch(fixture, "08", "09"), window_batch(fixture, "09", "10")

    send(client, early)
    send(client, late)
    one_order = snapshot(db, "metric_hourly")

    wipe(db)
    send(client, late)
    send(client, early)
    assert snapshot(db, "metric_hourly") == one_order
    assert count(db, "metric_hourly", "not is_deleted") == 12  # three hours x four metrics


def test_overlapping_anchored_batches_give_the_same_result_in_either_order(client, db, fixture):
    everything = fixture("workouts")
    first, second = copy.deepcopy(everything), copy.deepcopy(everything)
    first["items"], second["items"] = everything["items"][:2], everything["items"][1:]

    send(client, first)
    send(client, second)
    one_order = snapshot(db, "workout")

    wipe(db)
    send(client, second)
    send(client, first)
    assert snapshot(db, "workout") == one_order
    assert len(one_order) == 3


def test_a_corrected_value_overwrites_the_old_one(client, db, fixture):
    batch = fixture("hourly")
    send(client, batch)
    batch["items"][0]["qty"] = 999  # the first item is steps at 08:00
    result = send(client, batch)

    assert result["upserted"] == 12 and result["deleted"] == 0
    assert db.execute(
        "select qty from health.metric_hourly where metric = 'steps' order by bucket_start"
    ).fetchall()[0] == (999,)
    assert count(db, "metric_hourly") == 12


def test_an_hour_missing_from_a_resent_window_becomes_deleted(client, db, fixture):
    send(client, fixture("hourly"))
    result = send(client, hours(fixture("hourly"), "08", "10"))  # 09:00 is gone, same window

    assert result["deleted"] == 4  # four metrics for that hour
    assert db.execute(
        "select distinct bucket_start::text from health.metric_hourly where is_deleted"
    ).fetchall() == [("2025-03-01 03:30:00+00",)]
    assert count(db, "metric_hourly") == 12  # soft delete: the rows are still there


def test_a_removed_hour_comes_back_when_it_is_sent_again(client, db, fixture):
    send(client, fixture("hourly"))
    send(client, hours(fixture("hourly"), "08", "10"))
    send(client, fixture("hourly"))
    assert count(db, "metric_hourly", "is_deleted") == 0


def test_an_empty_window_removes_nothing(client, db, fixture):
    """A locked phone reads no hours; that must not erase what the window already holds."""
    send(client, fixture("hourly"))
    result = send(client, fixture("hourly") | {"items": []})
    assert (result["received"], result["deleted"]) == (0, 0)
    assert count(db, "metric_hourly", "is_deleted") == 0


def test_rows_outside_the_window_are_left_alone(client, db, fixture):
    send(client, fixture("hourly"))
    send(client, window_batch(fixture, "08"))  # a window covering only 08:00
    assert count(db, "metric_hourly", "is_deleted") == 0


# --- deletes -------------------------------------------------------------------------------------


def test_delete_then_re_add(client, db, fixture):
    workouts = fixture("workouts")
    target = workouts["items"][0]["uuid"]
    send(client, workouts)

    deleted = send(client, workouts | {"items": [{"uuid": target, "deleted": True}]})
    assert deleted["deleted"] == 1 and deleted["upserted"] == 0
    assert db.execute("select is_deleted from health.workout where uuid = %s", (target,)).fetchone() == (
        True,
    )
    assert count(db, "workout") == 3

    send(client, workouts)
    assert db.execute("select is_deleted from health.workout where uuid = %s", (target,)).fetchone() == (
        False,
    )


def test_deleting_an_unknown_uuid_is_harmless(client, db, fixture):
    result = send(client, fixture("sleep") | {"items": [{"uuid": str(uuid.uuid4()), "deleted": True}]})
    assert (result["deleted"], result["rejected"]) == (1, 0)
    assert count(db, "sleep_segment") == 0


# --- invalid items and failures ------------------------------------------------------------------


def test_one_invalid_item_is_counted_and_the_rest_are_committed(client, db, fixture):
    batch = fixture("quantity")
    batch["items"][1]["value"] = 5000  # body fat far out of range
    result = send(client, batch)

    assert result["received"] == 5 and result["upserted"] == 4 and result["rejected"] == 1
    assert result["reject_reasons"] == {"out_of_range": 1}
    assert count(db, "quantity_sample") == 4
    assert db.execute("select status, n_rejected, reject_summary from health.ingest_batch").fetchone() == (
        "partial",
        1,
        {"out_of_range": 1},
    )


def test_an_invalid_item_stops_the_window_from_removing_hours(client, db, fixture):
    send(client, fixture("hourly"))
    resent = hours(fixture("hourly"), "08", "10")  # 09:00 genuinely gone ...
    resent["items"][0]["qty"] = -1  # ... but another item is bad, so the window is not trusted
    result = send(client, resent)

    assert (result["rejected"], result["deleted"]) == (1, 0)
    assert count(db, "metric_hourly", "is_deleted") == 0


def test_a_failure_mid_transaction_commits_nothing(client, db, fixture, monkeypatch):
    def explode(*args):
        raise RuntimeError("simulated crash after the rows were written")

    monkeypatch.setattr(store, "finish_batch", explode)
    response = client.post("/v1/batches", json=fixture("hourly"))

    assert (response.status_code, response.json()) == (500, {"error": "retry"})
    for table in (*STREAM_TABLES.values(), "ingest_batch", "raw_payload"):
        assert count(db, table) == 0, table

    monkeypatch.undo()  # the same request succeeds once the service works again
    assert resend(client, fixture("hourly"))["upserted"] == 12


# --- what gets stored ----------------------------------------------------------------------------


def test_workout_values_are_converted_and_unknown_types_become_other(client, db, fixture):
    send(client, fixture("workouts"))
    rows = db.execute(
        "select type::text, distance_km, tz_offset_min, local_date::text "
        "from health.workout order by start_at"
    ).fetchall()
    assert [r[0] for r in rows] == ["running", "strength", "other"]
    assert rows[0][1:] == (Decimal("6.2"), 330, "2025-03-01")


def test_the_batch_and_the_exact_body_are_recorded(client, db, fixture):
    batch = fixture("sleep")
    send(client, batch)
    body = db.execute("select body from health.raw_payload").fetchone()[0]
    assert body["items"] == batch["items"]
    assert db.execute(
        "select stream::text, n_received, status::text, app_version from health.ingest_batch"
    ).fetchone() == (
        "sleep",
        4,
        "ok",
        "0.1.0",
    )


def test_logs_carry_counts_only(client, fixture, caplog):
    caplog.set_level(logging.DEBUG)
    send(client, fixture("workouts"))
    text = " ".join(record.getMessage() for record in caplog.records)
    assert "received=3" in text
    assert "0000-4000-8000" not in text  # no sample UUIDs
    assert "6200" not in text  # no values


# --- rate limit ----------------------------------------------------------------------------------


def test_the_121st_batch_in_an_hour_is_429_with_retry_after(client, db, fixture):
    db.execute(
        "insert into health.ingest_batch (client_batch_id, stream, status) "
        "select gen_random_uuid(), 'hourly', 'ok' from generate_series(1, 120)"
    )
    response = client.post("/v1/batches", json=fixture("workouts"))
    assert response.status_code == 429
    assert 0 < int(response.headers["Retry-After"]) <= 3600
    assert count(db, "workout") == 0


def test_the_120th_batch_is_still_accepted(client, db, fixture):
    db.execute(
        "insert into health.ingest_batch (client_batch_id, stream, status) "
        "select gen_random_uuid(), 'hourly', 'ok' from generate_series(1, 119)"
    )
    assert send(client, fixture("workouts"))["upserted"] == 3


def test_a_second_batch_waits_while_another_is_being_admitted(writer_url):
    """The advisory lock makes the rate-limit count and window-replace see every earlier batch."""
    import psycopg

    with (
        psycopg.connect(writer_url) as first,
        psycopg.connect(writer_url) as second,
        first.transaction(),
    ):
        store.start_transaction(first)
        with pytest.raises(psycopg.errors.QueryCanceled), second.transaction():
            second.execute("select set_config('statement_timeout', '200', true)")
            second.execute("select pg_advisory_xact_lock(%s)", (store.INGEST_LOCK_KEY,))
