#!/usr/bin/env bash
# End-to-end smoke test of deployed (or locally running) services, using synthetic fixtures only.
# It writes the invented fixture data from fixtures/kaya.v1/ into the target database, so run it on a
# test database or accept that the March 2025 sample rows will be there until you delete them.
#
#   INGEST_URL=https://<ingest-host> INGEST_TOKEN=... \
#   MCP_URL=https://<mcp-host>/mcp   MCP_TOKEN=...    scripts/smoke.sh
set -euo pipefail

: "${INGEST_URL:?}" "${INGEST_TOKEN:?}" "${MCP_URL:?}" "${MCP_TOKEN:?}"
fixtures="$(cd "$(dirname "$0")/.." && pwd)/fixtures/kaya.v1"
ok() { echo "ok   - $1"; }
fail() { echo "FAIL - $1" >&2; exit 1; }

code() { curl -s -o /dev/null -w '%{http_code}' "$@"; }
rpc() { # rpc <method> <params-json>
  curl -s -X POST "$MCP_URL" -H "Authorization: Bearer $MCP_TOKEN" \
    -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
    -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$1\",\"params\":$2}"
}

[ "$(code "$INGEST_URL/health")" = 200 ] && ok "ingest /health" || fail "ingest /health"
[ "$(code -X POST "$INGEST_URL/v1/batches" -H 'Content-Type: application/json' -d '{}')" = 401 ] \
  && ok "ingest rejects a missing token" || fail "ingest should answer 401 without a token"

for stream in hourly workouts sleep quantity blood_pressure; do
  # A fresh batch id each run, so repeated smoke runs are new requests rather than replays.
  body="$(python3 -c "import json,sys,uuid; d=json.load(open(sys.argv[1])); d['client_batch_id']=str(uuid.uuid4()); print(json.dumps(d))" "$fixtures/$stream.json")"
  status="$(curl -s -o /tmp/kaya-smoke.out -w '%{http_code}' -X POST "$INGEST_URL/v1/batches" \
    -H "Authorization: Bearer $INGEST_TOKEN" -H 'Content-Type: application/json' -d "$body")"
  [ "$status" = 200 ] && ok "ingest accepted $stream: $(cat /tmp/kaya-smoke.out)" || fail "ingest $stream answered $status"
done

[ "$(code -X POST "$MCP_URL" -H 'Content-Type: application/json' -d '{}')" = 401 ] \
  && ok "mcp rejects a missing token" || fail "mcp should answer 401 without a token"
[ "$(rpc tools/list '{}' | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["result"]["tools"]))')" = 8 ] \
  && ok "mcp lists 8 tools" || fail "mcp tools/list"

summary="$(rpc tools/call '{"name":"get_daily_summary","arguments":{"start_date":"2025-03-01","end_date":"2025-03-03"}}')"
echo "$summary" | python3 -c '
import json, sys
result = json.load(sys.stdin)["result"]
assert not result["isError"], result
days = json.loads(result["content"][0]["text"])["days"]
assert days and days[0]["steps"] == 2610, days
' && ok "get_daily_summary returns the fixture's 2,610 steps" || fail "get_daily_summary"
echo "Smoke test passed."
