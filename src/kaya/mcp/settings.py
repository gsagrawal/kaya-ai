"""Service configuration, read once at startup."""

import os
from dataclasses import dataclass
from zoneinfo import ZoneInfo

from kaya.core.auth import validate_tokens

DEFAULT_TIMEZONE = "Asia/Kolkata"


@dataclass(frozen=True)
class Settings:
    tokens: tuple[str, ...]  # MCP_TOKEN and, during rotation, MCP_TOKEN_NEXT
    db_url: str  # connection string for the mcp_reader role
    timezone: ZoneInfo  # the user's zone: the meaning of every "date" argument and field

    @classmethod
    def from_env(cls) -> "Settings":
        return cls(
            tokens=validate_tokens(os.environ.get("MCP_TOKEN"), os.environ.get("MCP_TOKEN_NEXT")),
            db_url=os.environ["MCP_DB_URL"],
            timezone=ZoneInfo(os.environ.get("USER_TZ", DEFAULT_TIMEZONE)),
        )
