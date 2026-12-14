"""Plain data types passed between the ingest modules."""

import uuid
from dataclasses import dataclass, field

from kaya.ingest.validate import Window


class BadRequest(Exception):
    """The body is not a valid kaya.v1 envelope; the whole request is refused with 400."""


@dataclass(frozen=True)
class Envelope:
    client_batch_id: uuid.UUID
    stream: str
    items: list
    window: Window | None = None  # required for (and only for) the hourly stream
    installation_id: uuid.UUID | None = None
    app_version: str | None = None


@dataclass(frozen=True)
class BatchResult:
    """What the service reports back for one batch (and what a replay returns again)."""

    client_batch_id: uuid.UUID
    received: int
    upserted: int
    deleted: int
    rejected: int
    reject_reasons: dict[str, int] = field(default_factory=dict)

    @property
    def status(self) -> str:
        return "partial" if self.rejected else "ok"

    def to_json(self) -> dict:
        return {
            "client_batch_id": str(self.client_batch_id),
            "received": self.received,
            "upserted": self.upserted,
            "deleted": self.deleted,
            "rejected": self.rejected,
            "reject_reasons": self.reject_reasons,
        }
