"""Vercel entrypoint for the ingest project (`kaya-ingest`). Configuration comes from the environment:
INGEST_TOKEN, INGEST_TOKEN_NEXT (optional) and INGEST_DB_URL (the ingest_writer pooler URL)."""

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "src"))

from kaya.ingest.app import create_app  # noqa: E402

app = create_app()
