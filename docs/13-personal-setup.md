# 13 · Personal setup: from empty accounts to asking Claude about your health data

Status: written alongside the code, **not yet followed on real accounts**. Steps marked *(unverified)* depend on
hosting behaviour the design still lists as spikes ([08](08-feasibility-and-risks.md#spikes)). If one fails, note
what happened in the decision log; the local rehearsal in section 8 shows the code itself works.

You end up with: your iPhone app sending Health data to your ingest service, which writes to your Supabase
database, which your MCP server exposes read-only to Claude as a custom connector.

## 1. What you need

| Item | Notes |
|---|---|
| A Mac with Xcode that supports the iOS 27.2 SDK | To build and install the app ([11 §8](11-ios-app-design.md#8-build-signing-and-the-weekly-rebuild)) |
| An iPhone with Developer Mode on, and the Apple Watch paired | Free Apple account is enough, with the weekly rebuild |
| Supabase account (with MFA) | Free tier |
| Vercel account (GitHub login) | Hobby tier, two projects from this repo |
| Claude Pro | Custom connectors |
| `psql`, `uv` and the [Supabase CLI](https://supabase.com/docs/guides/cli) on the Mac | |

## 2. Make the secrets

Four random values, kept in a password manager. **Never commit them** and never paste them into chat or an issue.

```bash
scripts/new-token.sh   # run it for INGEST_TOKEN
scripts/new-token.sh   # MCP_TOKEN: must be a different value
scripts/new-token.sh   # database password for ingest_writer
scripts/new-token.sh   # database password for mcp_reader
```

## 3. Database (Supabase)

1. Create a project; note the project reference, region and database password. Set a long database password.
2. Apply the migrations from the repo root:

   ```bash
   supabase link --project-ref <project-ref>
   supabase db push
   ```

   Do **not** run `supabase/seed/seed.sql` on this project; it is invented data for local testing.
3. Give the two service roles a login (the migrations create them without one). Use the owner connection string
   from the dashboard (Connect → Direct or Session pooler) as `ADMIN_DB_URL`:

   ```bash
   psql "$ADMIN_DB_URL" -v ON_ERROR_STOP=1 --single-transaction -v ingest_pw='<ingest password>' -v mcp_pw='<mcp password>' \
        -f supabase/setup_logins.sql
   ```
4. Build the two service connection strings from the dashboard's **Transaction pooler** string (port 6543):
   replace its user and password with `ingest_writer.<project-ref>` and the ingest password for `INGEST_DB_URL`, and
   `mcp_reader.<project-ref>` and the MCP password for `MCP_DB_URL`. The pooler user is `<role>.<project-ref>`.
5. Optional but recommended: schedule the 14-day payload purge ([supabase/README.md](../supabase/README.md)).

### 3b. Using plain Postgres instead of Supabase

Supabase is the convenient default, not a requirement: the services use `psycopg` and a normal connection
string, with no Supabase client, auth or API. Any Postgres 15 or newer works (tested on 17): a Docker
container, a VPS, Neon, RDS.

1. **Create the database and apply the migrations** with plain `psql`, as the owner, in file order:
   ```bash
   export ADMIN_DB_URL='postgresql://postgres:<password>@<host>:5432/<db>'
   for f in supabase/migrations/*.sql; do psql "$ADMIN_DB_URL" -X -v ON_ERROR_STOP=1 -f "$f"; done
   ```
   Skip `supabase/seed/seed.sql` (invented test data). The `anon` and `authenticated` roles are not needed.
2. **Give the two roles a login** exactly as in step 3 (`supabase/setup_logins.sql`).
3. **Connection strings** are ordinary: `postgresql://ingest_writer:<pw>@<host>:5432/<db>` for `INGEST_DB_URL`
   and the same with `mcp_reader` for `MCP_DB_URL`. Use `?sslmode=require` on anything reachable over the
   internet.
4. **Connections from Vercel:** each serverless call opens a new connection, so put a pooler in front if your
   host has none (PgBouncer in transaction mode, or a host with built-in pooling such as Neon). The code
   already works through a transaction pooler.
5. **Purge job:** the migration creates `health.purge_expired()`, but `pg_cron` is Supabase's way of
   scheduling it. On plain Postgres, run it daily from system cron or any scheduler:
   ```bash
   psql "$ADMIN_DB_URL" -X -c "set role purge_job; select health.purge_expired();"
   ```
   The owner role can `SET ROLE` to `purge_job`, which holds only the delete rights the purge needs.
6. **Local Docker, for development:**
   ```bash
   docker run -d --name kaya-pg -e POSTGRES_PASSWORD=dev -p 127.0.0.1:54329:5432 postgres:17
   export ADMIN_DB_URL='postgresql://postgres:dev@localhost:54329/postgres'
   ```
   then step 1. To run the test suite against it, add `KAYA_DB_IS_DISPOSABLE=1` and `DATABASE_URL`, and create
   the stand-in roles first with `psql "$ADMIN_DB_URL" -f supabase/tests/support/supabase_roles.sql`.
   Your phone cannot reach `localhost`: for the full phone test the services need a public HTTPS URL.

## 4. Deploy the two services (Vercel) *(unverified)*

Create **two** Vercel projects from this GitHub repository. For each, set the *Root Directory* and leave
"Include source files outside of the Root Directory" on (the entrypoints import `src/`).

| Project | Root directory | Environment variables |
|---|---|---|
| `kaya-ingest` | `apps/ingest` | `INGEST_TOKEN`, `INGEST_DB_URL` |
| `kaya-mcp` | `apps/mcp` | `MCP_TOKEN`, `MCP_DB_URL`, `USER_TZ` (e.g. `Asia/Kolkata`; set it to the time zone your phone is in) |

The ingest project must never hold `MCP_DB_URL` and the MCP project must never hold `INGEST_DB_URL`
([03 §3](03-architecture.md#3-trust-boundaries)). Note the two HTTPS URLs Vercel gives you.

If a deployment fails to start, read its function logs first. The most likely causes are the Python runtime not
finding `src/` (check the root-directory setting) or not running the ASGI startup the MCP server needs; if the
second one, say so and the MCP service moves to Cloud Run per [ADR-005](10-decision-log.md#adr-005--mcp-and-ingest-hosting).

## 5. Smoke test

This writes the **invented** fixture data to the database and reads it back through the connector's tools.
**Run it only once, on a database that holds no real data yet, before the app's first sync.** The sample hourly
batch replaces whatever hourly rows sit in its March 2025 window, and the cleanup below deletes everything.

```bash
INGEST_URL=https://<ingest-host> INGEST_TOKEN=... \
MCP_URL=https://<mcp-host>/mcp MCP_TOKEN=... scripts/smoke.sh
```

Every line should say `ok`. Then empty the tables so the first real sync starts clean (run as the owner, and
only while the database holds nothing but the sample rows):

```sql
truncate health.raw_payload, health.metric_hourly, health.workout, health.sleep_segment,
         health.quantity_sample, health.blood_pressure_reading, health.ingest_batch, health.mcp_audit;
```

## 6. Connect Claude *(unverified: spike S3)*

1. Claude on the web: Customize → Connectors → Add custom connector. URL `https://<mcp-host>/mcp`.
2. Choose API key sign-in and enter `MCP_TOKEN`. (If your plan only offers OAuth, stop: that is the fallback in
   [ADR-006](10-decision-log.md#adr-006--mcp-authentication) and needs code.)
3. Start a chat, enable the connector, ask "How fresh is my health data?". It should call `get_sync_status`.
4. Check the connector also appears in the Claude mobile app.

## 7. Install the app on your phone

Follow [ios/README.md](../ios/README.md) (added with the app): copy `ios/Config.example.xcconfig` to
`ios/Config.xcconfig`, set your own team and bundle identifier, run on the phone, enter the ingest URL and
`INGEST_TOKEN` in the app's Settings, grant Health access (**All Recorded Data and Future Data**), press
"Sync now", then "Backfill 90 days".

Unlock the phone while it syncs: HealthKit is unreadable while locked. Rebuild every 6 days.

## 8. Check it worked

1. In the app, every stream shows a recent successful sync and non-zero counts.
2. In Claude: "How fresh is my data?" then ask the acceptance questions in [01 §8](01-requirements.md#8-acceptance-criteria-system-level).
3. Compare five days of steps and active energy with the Health app (spike S5).
4. In the database, `select tool, status, rows_returned from health.mcp_audit order by id desc limit 10` (as the owner)
   shows what Claude asked.

### Rehearsal without any accounts

The same code runs locally, which is the quickest way to see the flow or debug it:

```bash
supabase/tests/standalone.sh uv run pytest tests/e2e   # phone payloads in, Claude tools out, real roles and views
```

To start the whole backend on your own machine with one command (Postgres in Docker, migrations, ingest on 8101,
MCP on 8102, tokens kept in the git-ignored `.env.local-dev`), run `scripts/dev-up.sh` (use a database or cluster of your own for it: it sets passwords on the shared
`ingest_writer` and `mcp_reader` roles); add `--smoke` to also write
the invented fixture rows and check both services.

To run the services by hand against a local Supabase stack, apply the migrations, run `supabase/setup_logins.sql`
as above, set the env vars from `.env.example`, then `uv run uvicorn apps.ingest.index:app --port 8101` and
`uv run uvicorn apps.mcp.index:app --port 8102`, and point `scripts/smoke.sh` at them. To try the connector against
your laptop before deploying, expose port 8102 with a tunnel (for example `cloudflared tunnel --url http://localhost:8102`)
and use that HTTPS URL plus `/mcp` in step 6. Stop the tunnel afterwards.

## 8b. Device checklist for the background and cancellation paths *(unverified until run on a phone)*

The unit tests use fakes, so these behaviours of the real app have not been observed yet. Tick each one off once on
your phone, and note any surprise in the PR. Use a Debug build run from Xcode so you can watch the console.

- [ ] **Observer during backfill.** Tap **Backfill 90 days**. While it runs, add a Health sample (for example a weight
  entry in the Health app) and return to Kaya. Expect: the backfill finishes, the new sample appears at the server
  afterwards (the extra pass runs after the backfill), and no second batch is sent while the backfill is running.
- [ ] **Cancellation during an active sync.** Start **Sync now** with a large backlog (right after **Reset anchors**),
  then background the app and let iOS expire the task, or in Xcode use Debug → Simulate Background Fetch. Expect: no
  crash or hang, the streams already acknowledged keep their anchors, and the next launch resumes from them.
- [ ] **Cancellation during the trailing backfill pass.** Start a backfill, trigger an observer wake-up mid-run, then
  cancel by backgrounding. Expect: the background task is reported complete only after the replacement pass finishes
  or is itself cancelled, never earlier (watch for `setTaskCompleted` timing in the console).
- [ ] **Query stop.** During one of the above, confirm HealthKit work stops promptly after cancellation (no queries
  keep running in the Xcode debug gauges).
- [ ] **Backoff.** Stop the server, tap **Sync now** twice (each shows a growing wait), let an observer fire (it must
  not send), restart the server, tap **Sync now** (it must succeed and clear the "Waiting to retry" line).
- [ ] **Owed backfill.** Stop the server mid-backfill. Expect the orange "Backfill incomplete" banner to persist after
  relaunch, and the button to read "Retry N failed backfill window(s)". Restart the server and run it: the banner clears.
- [ ] **Rejected rows.** Not expected in normal use. If a stream shows "rows rejected", check the server logs for the
  reject reasons, then **Reset anchors** to re-read.

## 8c. What has been checked in the iOS Simulator

A simulator run against a local backend (`scripts/dev-up.sh`) has covered the parts that need no real phone. It does
**not** replace section 8b, and it says nothing about what Apple grants a free team on a physical device.

**Observed working**
- Health permission sheet, then weight, blood pressure and steps added in the simulator's Health app all reached
  Postgres through the app (`quantity_sample`, `blood_pressure_reading`, `metric_hourly`), with the right
  `tz_offset_min` and `local_date`. The server echoed each batch ID and the app stored its anchors.
- **Backoff:** with the ingest service stopped, **Sync now** showed "Last error: server" and a "Waiting to retry"
  line. With it back, **Sync now** succeeded and cleared both.
- **Owed backfill:** with the service stopped, **Backfill 90 days** reported "1 of 13 windows" incomplete, showed the
  orange banner, and changed the button to "Retry 1 failed backfill window(s)". With the service back, the retry
  cleared everything and the steps row was not duplicated.

**Not covered:** observer delivery during a backfill, cancellation (an active sync or the trailing backfill pass),
query stop, the persisted owed list across a force-quit, rejected rows, sleep, workouts and heart rate, and background
delivery (the entitlement is not in the simulator build).

**How the simulator build was made.** HealthKit works in the simulator with ad-hoc signing, so no team is needed:

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
cd ios && xcodebuild -project Kaya.xcodeproj -scheme Kaya -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath /tmp/kaya-dd CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=YES build
```

In the app, set the server to `http://127.0.0.1:8101` (plain `http` is allowed only for localhost) and paste
`INGEST_TOKEN` from `.env.local-dev`. Add samples in the simulator's Health app (Browse, search the type, **+**), then
reopen Kaya.

**If you have Docker but no `psql`.** `scripts/dev-up.sh` needs `psql` on the PATH. Put a one-line wrapper first on
the PATH that runs the client from the `postgres` image, for example:

```bash
#!/usr/bin/env bash
exec docker run --rm -i --network host postgres:17 psql "$@"
```

## 9. When something is wrong

| Symptom | Check |
|---|---|
| App says "token rejected" | `INGEST_TOKEN` in the app equals the Vercel value; no trailing space |
| App syncs but Claude sees nothing | `get_sync_status`; `select * from health.ingest_batch order by received_at desc limit 5` |
| `get_sync_status` says stale | Phone locked or app not opened; open the app and unlock the phone |
| Claude says the connector failed | `scripts/smoke.sh` against the MCP URL; Vercel function logs |
| Days look incomplete | `coverage_hours` in the daily summary; the app's earliest-sample date ("Past 30 Days" grant?) |
| Token leaked | Rotate: put the new value in `*_NEXT`, update the app or connector, then swap ([07](07-security-and-privacy.md#secret-rotation)) |
