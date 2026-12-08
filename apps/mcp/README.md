# kaya-mcp

Vercel project for the MCP server. `index.py` exposes the ASGI `app` (`POST /mcp`); the logic is in
`src/kaya/mcp` (design: `docs/06-mcp-design.md`, decisions: ADR-015).

Environment variables (names only, see `/.env.example`): `MCP_TOKEN`, optional `MCP_TOKEN_NEXT`, `MCP_DB_URL`
(the `mcp_reader` connection string through the Supabase pooler, transaction mode) and `USER_TZ` (which should
match the phone's zone: the views decide "today" from the phone's offset).

```bash
# run locally against the local Supabase stack
uv run uvicorn apps.mcp.index:app

# tests: they list and call every tool with the official MCP client over HTTP
supabase/tests/standalone.sh uv run pytest
```

Nothing here is deployed yet. The hosting spike must confirm the Vercel Python runtime runs the ASGI
lifespan that the MCP session manager starts in.
