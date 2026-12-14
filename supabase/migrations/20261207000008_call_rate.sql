-- Lets mcp_reader ask how many tool calls were logged in the last minute, for the 60-per-minute limit
-- (docs/06-mcp-design.md section 1). Like api.log_call it is a SECURITY DEFINER function, because
-- mcp_reader cannot read health.mcp_audit, and it exposes nothing but one number.

create function api.calls_in_last_minute() returns int
language sql
stable
security definer
set search_path = ''
as $$
  select count(*)::int from health.mcp_audit where called_at > now() - interval '1 minute'
$$;

revoke execute on function api.calls_in_last_minute() from public;
grant execute on function api.calls_in_last_minute() to mcp_reader;
