"""The MCP server: eight read-only tools over Streamable HTTP, stateless, JSON responses.

Every call goes through `KayaServer.call_tool`, which is where the cross-cutting rules live: the
60-per-minute limit, one read transaction with a 5 s statement timeout, typed errors, and one audit
row per call (docs/06-mcp-design.md).
"""

import asyncio
import logging
import time
from collections.abc import Awaitable, Callable
from contextvars import ContextVar
from dataclasses import dataclass, field
from datetime import UTC, date, datetime
from typing import Annotated, Literal

import psycopg
from mcp.server.fastmcp import FastMCP
from mcp.server.fastmcp.exceptions import ToolError
from mcp.server.transport_security import TransportSecuritySettings
from mcp.types import ToolAnnotations
from psycopg.types.json import Jsonb
from pydantic import Field, ValidationError
from starlette.applications import Starlette
from starlette.datastructures import Headers
from starlette.responses import JSONResponse
from starlette.types import ASGIApp, Receive, Scope, Send

from kaya.core.auth import bearer_token, token_matches
from kaya.core.db import connect_async
from kaya.core.enums import WORKOUT_TYPES
from kaya.mcp import queries
from kaya.mcp.arguments import DATE_PATTERN, resolve_range
from kaya.mcp.errors import ToolFailure
from kaya.mcp.format import Formatter
from kaya.mcp.response import Result, render
from kaya.mcp.settings import Settings

RATE_LIMIT_PER_MINUTE = 60
STATEMENT_TIMEOUT_MS = 5_000
CALL_TIMEOUT_S = 10  # a call may run several statements, so the whole call is bounded too
MAX_REQUEST_BYTES = 16_384  # arguments are a few dozen bytes; anything larger is not a legitimate call

log = logging.getLogger("kaya.mcp")

READ_ONLY = ToolAnnotations(
    readOnlyHint=True, destructiveHint=False, idempotentHint=True, openWorldHint=False
)

StartDate = Annotated[
    str | None,
    Field(
        description="First local calendar date, YYYY-MM-DD, in the user's time zone. "
        "Default: 6 days before end_date.",
        pattern=DATE_PATTERN,
    ),
]
EndDate = Annotated[
    str | None,
    Field(
        description="Last local calendar date (inclusive), YYYY-MM-DD. Default: today. "
        "At most 92 days from start_date.",
        pattern=DATE_PATTERN,
    ),
]
WorkoutType = Literal[WORKOUT_TYPES]  # type: ignore[valid-type]
Metric = Literal[tuple(queries.TREND_METRICS)]  # type: ignore[valid-type]
BodyKind = Literal[tuple(queries.BODY_KINDS)]  # type: ignore[valid-type]


@dataclass
class Call:
    """State of the call in progress, shared between the tool and the audit step."""

    reader: queries.Reader
    fmt: Formatter
    now: datetime
    arguments: dict = field(default_factory=dict)  # validated arguments only, for the audit row
    rows: int | None = None

    @property
    def today(self) -> date:
        return self.fmt.today(self.now)

    async def respond(self, result: Result) -> str:
        text, self.rows = render(result, self.fmt, self.now, await self.reader.data_through())
        return text


_current_call: ContextVar[Call] = ContextVar("kaya_current_call")


def _failure_from(error: ToolError) -> ToolFailure:
    """FastMCP wraps whatever a tool raised in a ToolError; recover the cause and type it."""
    cause = error.__cause__
    if isinstance(cause, ToolFailure):
        return cause
    if isinstance(cause, ValidationError):  # the arguments did not match the tool's schema
        return ToolFailure("invalid_argument")
    # Only the exception class is logged: messages from the database can quote data.
    log.error("tool failed error=%s", type(cause).__name__)
    return ToolFailure("internal")


class KayaServer(FastMCP):
    def __init__(self, settings: Settings, connect_db: Callable[[str], Awaitable[psycopg.AsyncConnection]]):
        super().__init__(
            name="kaya",
            instructions=(
                "Read-only access to one person's Apple Health data. Dates are local calendar dates in "
                "the time zone given in each response's _meta. Field names carry their units."
            ),
            stateless_http=True,
            json_response=True,
            max_request_body_size=MAX_REQUEST_BYTES,
            # The host is public and every request is token-authenticated, so Host-header checks
            # (meant for servers on localhost) would only reject the real hostname.
            transport_security=TransportSecuritySettings(enable_dns_rebinding_protection=False),
        )
        self.config = settings  # not `settings`: FastMCP owns that name
        self.connect_db = connect_db
        _register_tools(self)

    async def call_tool(self, name, arguments):
        if name not in TOOL_NAMES:  # never logged: the name would be caller-supplied text
            raise ToolError(ToolFailure("invalid_argument").to_json())
        try:
            # One deadline for everything that waits on the database: connecting, the rate check, the
            # tool's queries and the audit write. Nothing is returned if it expires.
            async with asyncio.timeout(CALL_TIMEOUT_S):
                return await self._run(name, arguments)
        except TimeoutError:
            log.error("call timed out")
            raise ToolError(ToolFailure("internal").to_json()) from None

    async def _run(self, name, arguments):
        try:
            conn = await self.connect_db(self.config.db_url)
        except Exception as exc:
            log.error("database unavailable error=%s", type(exc).__name__)
            raise ToolError(ToolFailure("internal").to_json()) from None

        async with conn:
            call = Call(queries.Reader(conn), Formatter(self.config.timezone), datetime.now(UTC))
            token = _current_call.set(call)
            started = time.monotonic()
            failure: ToolFailure | None = None
            content = None
            try:
                try:
                    limited = await _calls_in_last_minute(conn) >= RATE_LIMIT_PER_MINUTE
                except Exception as exc:  # never let database text reach the caller
                    log.error("rate limit check failed error=%s", type(exc).__name__)
                    raise ToolError(ToolFailure("internal").to_json()) from None
                if limited:
                    raise ToolError(ToolFailure("rate_limited").to_json())  # cheap, so not audited
                try:
                    async with conn.transaction():
                        # One snapshot for every read of the call, so a trend's buckets and its
                        # comparison cannot straddle an ingest commit. Must precede the first query.
                        await conn.execute("set transaction isolation level repeatable read")
                        await _bound_statements(conn)
                        content = await super().call_tool(name, arguments)
                except ToolError as error:
                    failure = _failure_from(error)
                except Exception as exc:  # e.g. the connection dropped while committing
                    log.error("tool failed error=%s", type(exc).__name__)
                    failure = ToolFailure("internal")

                status = failure.audit_status if failure else "ok"
                try:
                    await _audit(conn, name, call, status, int((time.monotonic() - started) * 1000))
                except Exception as exc:
                    # The log is a security control: without its row, nothing is returned.
                    log.error("audit failed error=%s", type(exc).__name__)
                    failure = ToolFailure("internal")
                if failure:
                    raise ToolError(failure.to_json())
                return content
            finally:
                _current_call.reset(token)


async def _bound_statements(conn: psycopg.AsyncConnection) -> None:
    """Statement timeout for the current transaction only (pooler-safe)."""
    await conn.execute("select set_config('statement_timeout', %s, true)", (str(STATEMENT_TIMEOUT_MS),))


async def _calls_in_last_minute(conn: psycopg.AsyncConnection) -> int:
    async with conn.transaction():
        await _bound_statements(conn)
        cur = await conn.execute("select api.calls_in_last_minute()")
        return (await cur.fetchone())[0]


async def _audit(conn: psycopg.AsyncConnection, tool: str, call: Call, status: str, duration_ms: int) -> None:
    async with conn.transaction():
        await _bound_statements(conn)
        await conn.execute(
            "select api.log_call(%s, %s, %s, %s, %s)",
            (tool, Jsonb(call.arguments), call.rows, duration_ms, status),
        )


# --- tools -------------------------------------------------------------------------------------


def _register_tools(mcp: FastMCP) -> None:
    def tool(description: str):
        return mcp.tool(description=description, annotations=READ_ONLY, structured_output=False)

    @tool(
        "Is the data fresh? Per stream (hourly, quantity, sleep, blood_pressure, workouts): first and "
        "last sample time, last time the phone synced it, and hours since then. Overall status is fresh, "
        "stale (nothing synced for over 24 hours) or no_data. Call this first when a question depends "
        "on recent data."
    )
    async def get_sync_status() -> str:
        call = _current_call.get()
        return await call.respond(await queries.sync_status(call.reader, call.fmt))

    @tool(
        "Day-by-day summary for a date range: steps, active/basal/total energy (kcal), heart rate "
        "min/avg/max (bpm; avg is approximate), resting heart rate, sleep hours, workouts, weight, body "
        "fat, waist, VO2 max, and coverage_hours (hours of the day with data). Null means not recorded, "
        "never zero. Default range: the last 7 days including today (today is partial)."
    )
    async def get_daily_summary(start_date: StartDate = None, end_date: EndDate = None) -> str:
        call = _current_call.get()
        rng = resolve_range(start_date, end_date, call.today)
        call.arguments = {"start_date": rng.start.isoformat(), "end_date": rng.end.isoformat()}
        return await call.respond(await queries.daily_summary(call.reader, call.fmt, rng))

    @tool(
        "List workouts in a date range, optionally of one type, newest first by default. Returns type, local "
        "date, start/end time, duration_min, distance_km, kcal, heart rate (bpm) and intensity_met. At most "
        "50 per call."
    )
    async def get_workouts(
        start_date: StartDate = None,
        end_date: EndDate = None,
        workout_type: WorkoutType | None = None,
        limit: Annotated[int, Field(ge=1, le=50, description="Maximum workouts to return.")] = 20,
        order: Annotated[Literal["asc", "desc"], Field(description="By start time.")] = "desc",
    ) -> str:
        call = _current_call.get()
        rng = resolve_range(start_date, end_date, call.today)
        call.arguments = {
            "start_date": rng.start.isoformat(),
            "end_date": rng.end.isoformat(),
            "workout_type": workout_type,
            "limit": limit,
            "order": order,
        }
        return await call.respond(
            await queries.workouts(call.reader, call.fmt, rng, workout_type, limit, order)
        )

    @tool("One workout in full, by the workout_id returned from get_workouts.")
    async def get_workout(
        workout_id: Annotated[str, Field(pattern=r"^[0-9a-fA-F-]{36}$", description="A workout_id.")],
    ) -> str:
        call = _current_call.get()
        call.arguments = {"workout_id": workout_id.lower()}
        return await call.respond(await queries.workout(call.reader, call.fmt, workout_id.lower()))

    @tool(
        "Nightly sleep for a date range: when it started and ended, and hours total, core, deep, REM, awake "
        "and in bed. The date is the local date the sleep ended on. A nap is its own entry."
    )
    async def get_sleep(start_date: StartDate = None, end_date: EndDate = None) -> str:
        call = _current_call.get()
        rng = resolve_range(start_date, end_date, call.today)
        call.arguments = {"start_date": rng.start.isoformat(), "end_date": rng.end.isoformat()}
        return await call.respond(await queries.sleep(call.reader, call.fmt, rng))

    @tool(
        "Weight (kg), body fat (percent), waist (cm) and VO2 max (mL/kg/min) measurements in time order. "
        "Optionally restrict to some kinds. At most 200 rows."
    )
    async def get_body_measurements(
        start_date: StartDate = None,
        end_date: EndDate = None,
        kinds: Annotated[
            list[BodyKind] | None, Field(max_length=4, description="Default: all four kinds.")
        ] = None,
    ) -> str:
        call = _current_call.get()
        rng = resolve_range(start_date, end_date, call.today)
        chosen = sorted(set(kinds or queries.BODY_KINDS))
        call.arguments = {
            "start_date": rng.start.isoformat(),
            "end_date": rng.end.isoformat(),
            "kinds": chosen,
        }
        return await call.respond(await queries.body_measurements(call.reader, call.fmt, rng, chosen))

    @tool(
        "Blood pressure readings (mmHg) in time order with a reference category each (normal, elevated, "
        "stage_1, stage_2, crisis), plus the count and average over the whole range. Descriptive only, not "
        "medical advice. At most 200 readings. Unlike other tools, start_date and end_date match each "
        "reading's own recorded local date (the UTC offset the phone saved), not the server time zone."
    )
    async def get_blood_pressure(start_date: StartDate = None, end_date: EndDate = None) -> str:
        call = _current_call.get()
        rng = resolve_range(start_date, end_date, call.today)
        call.arguments = {"start_date": rng.start.isoformat(), "end_date": rng.end.isoformat()}
        return await call.respond(await queries.blood_pressure(call.reader, call.fmt, rng))

    @tool(
        "Aggregated trend of one metric: per day, week (Monday start) or month bucket, the min, avg, max and "
        "count of days with data. With compare_to_previous, also the same totals for the equal-length period "
        "just before the range and the percent change of the average."
    )
    async def get_metric_trend(
        metric: Metric,
        start_date: StartDate = None,
        end_date: EndDate = None,
        granularity: Literal["day", "week", "month"] = "day",
        compare_to_previous: bool = False,
    ) -> str:
        call = _current_call.get()
        rng = resolve_range(start_date, end_date, call.today)
        call.arguments = {
            "metric": metric,
            "start_date": rng.start.isoformat(),
            "end_date": rng.end.isoformat(),
            "granularity": granularity,
            "compare_to_previous": compare_to_previous,
        }
        return await call.respond(
            await queries.metric_trend(call.reader, call.fmt, metric, rng, granularity, compare_to_previous)
        )


TOOL_NAMES = frozenset(
    {
        "get_sync_status",
        "get_daily_summary",
        "get_workouts",
        "get_workout",
        "get_sleep",
        "get_body_measurements",
        "get_blood_pressure",
        "get_metric_trend",
    }
)


# --- HTTP --------------------------------------------------------------------------------------


class RequireBearer:
    """Reject every HTTP request without a valid token, tools/list included, before MCP sees it."""

    def __init__(self, app: ASGIApp, tokens: tuple[str, ...]):
        self.app, self.tokens = app, tokens

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] == "http":
            presented = bearer_token(Headers(scope=scope).get("authorization"))
            if not token_matches(presented, self.tokens):
                response = JSONResponse(
                    {"error": "unauthorized"}, status_code=401, headers={"WWW-Authenticate": "Bearer"}
                )
                return await response(scope, receive, send)
        await self.app(scope, receive, send)


def create_app(
    settings: Settings | None = None,
    connect_db: Callable[[str], Awaitable[psycopg.AsyncConnection]] = connect_async,
) -> ASGIApp:
    """The ASGI app serving POST /mcp. Configuration errors (missing or weak token) fail here, at startup."""
    settings = settings or Settings.from_env()
    server = KayaServer(settings, connect_db)
    inner: Starlette = server.streamable_http_app()
    return RequireBearer(inner, settings.tokens)
