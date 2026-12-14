#!/usr/bin/env python3
"""Post kaya.v1 payloads built exactly the way the Shortcut builds them (MD5-derived UUIDs).

    INGEST_URL=http://localhost:8001 INGEST_TOKEN=... python3 shortcuts/simulate.py [--print]

--print only prints the payloads. Stdlib only.
"""

import hashlib
import json
import os
import sys
import urllib.error
import urllib.request
import uuid
from datetime import datetime, timedelta, timezone

IST = timezone(timedelta(hours=5, minutes=30))


def derive_uuid(metric: str, start: str) -> str:
    """MD5("<metric>|<start>") -> 8-4-4-4-12, lowercase: the Shortcut's Hash + Replace Text steps."""
    h = hashlib.md5(f"{metric}|{start}".encode()).hexdigest()
    return f"{h[:8]}-{h[8:12]}-{h[12:16]}-{h[16:20]}-{h[20:]}"


def envelope(stream: str, items: list[dict]) -> dict:
    return {
        "schema": "kaya.v1",
        "client_batch_id": str(uuid.uuid4()),
        "installation_id": "00000000-0000-4000-8000-0000000000bb",
        "app_version": "shortcut-1",
        "sent_at": datetime.now(IST).isoformat(timespec="seconds"),
        "stream": stream,
        "items": items,
    }


def payloads() -> list[dict]:
    day = datetime.now(IST).replace(hour=7, minute=30, second=0, microsecond=0) - timedelta(days=1)
    start = day.isoformat(timespec="seconds")
    q = [("weight", 72.4), ("body_fat", 21.8)]
    quantity = [{"uuid": derive_uuid(m, start), "metric": m, "start": start, "value": v} for m, v in q]
    bp = [{"uuid": derive_uuid("blood_pressure", start), "start": start, "systolic": 118, "diastolic": 76}]
    return [envelope("quantity", quantity), envelope("blood_pressure", bp)]


def main() -> int:
    bodies = payloads()
    if "--print" in sys.argv:
        print(json.dumps(bodies, indent=2))
        return 0
    url, token = os.environ["INGEST_URL"].rstrip("/"), os.environ["INGEST_TOKEN"]
    for body in bodies:
        req = urllib.request.Request(
            f"{url}/v1/batches",
            data=json.dumps(body).encode(),
            headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"},
        )
        try:
            with urllib.request.urlopen(req) as r:
                print(body["stream"], r.status, r.read().decode())
        except urllib.error.HTTPError as e:
            print(body["stream"], e.code, e.read().decode())
            return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
