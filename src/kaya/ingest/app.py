"""The ingest HTTP API: POST /v1/batches and GET /health (docs/05-ingestion-design.md section 1)."""

import logging
from collections.abc import Callable
from datetime import UTC, datetime

import psycopg
from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse
from starlette.concurrency import run_in_threadpool

from kaya.core.auth import bearer_token, token_matches
from kaya.core.db import connect
from kaya.ingest.envelope import TooManyItems, load_json, parse_envelope
from kaya.ingest.models import BadRequest
from kaya.ingest.service import RateLimited, process_batch
from kaya.ingest.settings import Settings

MAX_BODY_BYTES = 1_000_000

log = logging.getLogger("kaya.ingest")


class ApiError(Exception):
    """An error response: a status and a short fixed code, never any detail about the cause."""

    def __init__(self, status: int, code: str, headers: dict[str, str] | None = None):
        super().__init__(code)
        self.status, self.code, self.headers = status, code, headers


async def _read_body(request: Request) -> bytes:
    """Read the body, refusing anything over the limit without buffering all of it."""
    declared = request.headers.get("content-length")
    if declared and declared.isdigit() and int(declared) > MAX_BODY_BYTES:
        raise ApiError(413, "too_large")
    body = bytearray()
    async for chunk in request.stream():
        body += chunk
        if len(body) > MAX_BODY_BYTES:
            raise ApiError(413, "too_large")
    return bytes(body)


def create_app(
    settings: Settings | None = None,
    connect_db: Callable[[str], psycopg.Connection] = connect,
) -> FastAPI:
    settings = settings or Settings.from_env()  # fails at startup on a missing or weak token
    # No generated docs or schema: the service reveals nothing to a caller without the token.
    app = FastAPI(docs_url=None, redoc_url=None, openapi_url=None)

    @app.exception_handler(ApiError)
    async def api_error(_: Request, error: ApiError) -> JSONResponse:
        return JSONResponse({"error": error.code}, status_code=error.status, headers=error.headers)

    @app.get("/health")
    async def health() -> dict:
        return {"ok": True}

    def handle(body: bytes) -> dict:
        """The blocking part of a request: parse, then talk to the database."""
        now = datetime.now(UTC)
        try:
            document = load_json(body)
            envelope = parse_envelope(document, now)
        except BadRequest:
            raise ApiError(400, "bad_request") from None
        except TooManyItems:
            raise ApiError(413, "too_large") from None

        try:
            with connect_db(settings.db_url) as conn:
                result = process_batch(conn, envelope, document, now)
        except RateLimited as limited:
            raise ApiError(429, "rate_limited", {"Retry-After": str(limited.retry_after)}) from None
        except Exception as exc:
            # Counts and the exception class only: messages can quote data.
            log.error("batch failed stream=%s error=%s", envelope.stream, type(exc).__name__)
            raise ApiError(500, "retry") from None

        log.info(
            "batch stream=%s received=%d upserted=%d deleted=%d rejected=%d reasons=%s",
            envelope.stream,
            result.received,
            result.upserted,
            result.deleted,
            result.rejected,
            result.reject_reasons,
        )
        return result.to_json()

    @app.post("/v1/batches")
    async def post_batch(request: Request) -> dict:
        if not token_matches(bearer_token(request.headers.get("authorization")), settings.tokens):
            raise ApiError(401, "unauthorized")
        if request.headers.get("content-type", "").split(";")[0].strip().lower() != "application/json":
            raise ApiError(415, "unsupported_media_type")
        body = await _read_body(request)
        return await run_in_threadpool(handle, body)

    return app
