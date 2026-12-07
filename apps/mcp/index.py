"""Vercel entrypoint for the MCP project (`kaya-mcp`). Configuration comes from the environment:
MCP_TOKEN, MCP_TOKEN_NEXT (optional), MCP_DB_URL (the mcp_reader pooler URL) and USER_TZ."""

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "src"))

from kaya.mcp.server import create_app  # noqa: E402

app = create_app()
