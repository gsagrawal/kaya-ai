"""Service configuration, read once at startup."""

import os
from dataclasses import dataclass

from kaya.core.auth import validate_tokens


@dataclass(frozen=True)
class Settings:
    tokens: tuple[str, ...]  # INGEST_TOKEN and, during rotation, INGEST_TOKEN_NEXT
    db_url: str  # connection string for the ingest_writer role

    @classmethod
    def from_env(cls) -> "Settings":
        return cls(
            tokens=validate_tokens(os.environ.get("INGEST_TOKEN"), os.environ.get("INGEST_TOKEN_NEXT")),
            db_url=os.environ["INGEST_DB_URL"],
        )
