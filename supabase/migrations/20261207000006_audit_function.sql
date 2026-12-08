-- The one write mcp_reader can make: append a row to the audit log (docs/04-data-model.md section 2.8).
--
-- mcp_reader has no USAGE on schema health (see the roles migration), so it cannot insert into
-- health.mcp_audit itself. This SECURITY DEFINER function does the insert as the owner instead. It takes
-- typed arguments only and can do nothing but add one audit row; there is no way to read, update or
-- delete through it. search_path is pinned so the body cannot be redirected to other objects.

create function api.log_call(
  p_tool           text,
  p_arguments      jsonb,
  p_rows_returned  int,
  p_duration_ms    int,
  p_status         health.audit_status
) returns void
language sql
security definer
set search_path = ''
as $$
  insert into health.mcp_audit (tool, arguments, rows_returned, duration_ms, status)
  values (p_tool, p_arguments, p_rows_returned, p_duration_ms, p_status)
$$;

revoke execute on function api.log_call(text, jsonb, int, int, health.audit_status) from public;
grant execute on function api.log_call(text, jsonb, int, int, health.audit_status) to mcp_reader;
