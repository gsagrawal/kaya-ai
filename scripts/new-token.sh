#!/usr/bin/env bash
# Print a fresh 256-bit token (64 hex characters). Generate one per secret: INGEST_TOKEN and MCP_TOKEN
# must differ. Paste the value into Vercel (and the app or connector); never commit it.
set -euo pipefail
python3 -c 'import secrets; print(secrets.token_hex(32))'
