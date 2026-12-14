# kaya-ingest

Vercel project for the ingest service. `index.py` exposes the FastAPI `app`; the logic is in
`src/kaya/ingest` (design: `docs/05-ingestion-design.md`, decisions: ADR-014).

Environment variables (names only, see `/.env.example`): `INGEST_TOKEN`, optional `INGEST_TOKEN_NEXT`,
and `INGEST_DB_URL`, the `ingest_writer` connection string through the Supabase pooler (transaction mode).

```bash
# run locally against the local Supabase stack
uv run uvicorn apps.ingest.index:app --reload

# tests: unit tests anywhere, database tests on a throwaway Postgres
supabase/tests/standalone.sh uv run pytest
```

The entrypoint imports `../../src`, so the Vercel project must include source files outside its root
directory (the default). `requirements.txt` is pinned from `uv.lock`.

Nothing here is deployed yet; hosting spikes S2 and S7 come first.
