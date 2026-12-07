# 07 · Security and privacy

Status: proposed. Health data is among the most sensitive personal data; this design treats the database as the crown jewel and the public repository as hostile.

## 1. Assets and actors

| Asset | Sensitivity | Where |
|---|---|---|
| Health samples and workouts | High | Postgres `health` schema |
| `INGEST_TOKEN` | High (allows writing false data) | iOS Keychain (app), Vercel env var (ingest project) |
| `MCP_TOKEN` | High (allows reading all health data via tools) | Claude connector settings, Vercel env var (MCP project) |
| Database credentials (`ingest_writer`, `mcp_reader`, owner) | Critical | Vercel env vars (each project gets only its own role), your password manager |
| Source code and docs | Low, but public | GitHub |

Actors considered: an internet attacker with no credentials; someone who finds a leaked token; a malicious or compromised third-party content source feeding Claude; a mistake by the owner (for example committing a secret).

## 2. Threat model

| ID | Threat | Impact | Controls |
|---|---|---|---|
| T1 | Anonymous caller hits ingest or MCP | Data written or read | Token required on every route, constant-time compare, 401 without detail, rate limits, no unauthenticated data endpoints (the health-check route returns no data) |
| T2 | Token leaked (repo, screenshot, logs, chat) | Read or write access | Secrets only in secret stores; secret scanning in CI and pre-commit; rotation slots; separate ingest and MCP tokens so a leaked one cannot do the other's job; ingest token cannot read, MCP token cannot write |
| T3 | SQL injection through ingest | Data loss or exfiltration | Parameterised statements only; typed validation; `ingest_writer` has no DELETE and no DDL |
| T4 | SQL injection or arbitrary query through MCP | Wide read | No SQL surface; fixed queries; enum and date arguments only; read-only role on views |
| T5 | Prompt injection through data | Model manipulated | No free text stored or returned ([06 §4](06-mcp-design.md#4-prompt-injection-and-safety-design)) |
| T6 | Prompt injection from other content leading to exfiltration of health data | Disclosure | Connector hygiene (separate chats, ask-before-use), read-only server cannot itself send data anywhere |
| T7 | Data API exposure (Supabase auto-REST with the `anon` key) | Public read of tables | `health` and `api` schemas not exposed; RLS enabled and forced; no policies for `anon` or `authenticated`; verified by an automated test using the `anon` key |
| T8 | Over-privileged service key used in a service | Total compromise on a bug | `service_role` is never used; scoped roles instead, and each Vercel project holds only one role's credential |
| T9 | Replay or tampering in transit | Wrong data | TLS only; ingest is idempotent so replays are harmless; tampering requires the token |
| T10 | Denial of service or cost overrun | Outage | Rate limits, payload caps, free-tier quotas are far above expected use |
| T11 | Vendor compromise (Supabase, Vercel) or a malicious dependency in the app | Disclosure | The iOS app has no third-party code and no telemetry; the phone holds only the ingest token, which cannot read; Supabase and Vercel accounts secured with MFA |
| T12 | Accidental publication of data or secrets in the public repo | Permanent disclosure | See §5 |
| T13 | Lost phone | Local data exposure, token theft | The token sits in the Keychain behind the device passcode; HealthKit is encrypted at rest and locked when the device is locked; rotate the ingest token (it can write but not read) |
| T15 | App source or signing identifiers in the public repo reveal personal details | Targeting, impersonation | Team ID, bundle identifier and server URL live in an ignored `Config.xcconfig`; only `Config.example.xcconfig` is committed |
| T16 | App reads more HealthKit data than needed | Over-collection | Read-only permissions for the listed types only; no routes, no clinical records ([11 §3](11-ios-app-design.md#3-permissions)) |
| T14 | Traffic spike or abuse exhausts Vercel Hobby limits | Feature paused for about 30 days | Token check is the first operation, cheap rejection, rate limiting, tiny normal usage; fallback host documented |

## 3. Authentication and secrets

| Secret | Strength | Storage | Rotation |
|---|---|---|---|
| Ingest token | 256-bit random, base64url | Vercel env var (ingest project); iOS Keychain | every 6–12 months or on suspicion |
| MCP token | 256-bit random, different value | Vercel env var (MCP project); Claude connector API-key field | same |
| DB role passwords | 32+ random chars | Vercel env vars; password manager | on suspicion |
| Supabase account | MFA enabled | – | – |

### Secret rotation

1. Generate the new token and set it as `*_TOKEN_NEXT`.
2. Update the client (the app's token setting or the Claude connector header) to the new value.
3. Confirm the new token works (`ingest_batch` shows a batch; an MCP call succeeds).
4. Promote `*_TOKEN_NEXT` to `*_TOKEN` and clear the old value.

During step 2 both are accepted, so there is no outage.

## 4. Database hardening

- Separate schemas; `health` not exposed through the Data API.
- RLS **enabled and forced** on every table; explicit per-role policies ([04 §6](04-data-model.md#6-row-level-security)).
- Roles with the minimum grants in [04 §5](04-data-model.md#5-roles-and-privileges).
- Views use `security_invoker`.
- Statement timeout on the `mcp_reader` role.
- Automated checks: connecting with the anon key returns nothing and errors on every table; `mcp_reader` cannot select from `health.*`; `ingest_writer` cannot delete.
- Backups: Free tier has no point-in-time recovery. The database is rebuildable from HealthKit through backfill (NFR-11); an optional periodic export to an encrypted private location is listed in the plan.

## 5. Public repository hygiene

| Rule | Mechanism |
|---|---|
| No real health data, ever | Only synthetic fixtures in the repo; `.gitignore` blocks `export.xml`, `exports/`, `backfill-input/` |
| No secrets | `.env` ignored; `.env.example` lists variable names only; secret scanning (gitleaks) in a pre-commit hook and in CI; GitHub secret scanning and push protection enabled on the repo |
| No identifying infrastructure details | Docs use placeholders (`<project>`); the Supabase project reference and function URLs are not committed |
| App identifiers | Team ID, bundle identifier and server URL stay in the ignored `ios/Config.xcconfig` |
| Fixtures labelled | Synthetic fixtures live in `fixtures/` with a README stating they are invented |
| Review before publishing | A pre-push checklist in the implementation plan; history is scanned before the repo is made public if it ever held anything questionable |
| Git history | Commit email privacy set to the GitHub no-reply address |

## 6. Prompt injection

See [06 §4](06-mcp-design.md#4-prompt-injection-and-safety-design) for the design controls and the residual risk. In short: the server removes the *data-borne* injection route by never returning free text, and the *conversation-borne* route is managed by how you use the connector.

## 7. Privacy

- **Where data goes:** phone → your Supabase project → Anthropic's cloud (only the tool results the model requests, and they become part of the conversation history and any conversation-derived memory). Choose chats deliberately.
- **Data residency:** pick the Supabase region closest to you (default Mumbai, Q8), confirming availability on the free tier.
- **Data minimisation:** no routes, no per-minute heart rate, no free text, no source names.
- **Retention:** samples kept as long as you want; raw payloads 14 days; audit log 90 days.
- **Deletion:** one SQL operation by the owner removes any range; because the system is a cache of HealthKit, deletion is real only if you also stop the automations.
- **Legal:** this is processing of your own personal data for personal use; if it ever expands to other people it would need consent and compliance work under India's data-protection law and is out of scope here.
- **Not medical advice:** blood-pressure labels and other derived text are descriptive thresholds, not diagnosis.

## 7a. Pre-launch security checklist

- [ ] MFA on Supabase and GitHub
- [ ] Both tokens set, distinct, 256-bit
- [ ] `anon` key test: zero rows, errors on all tables
- [ ] `mcp_reader` cannot read `health.*`
- [ ] `ingest_writer` cannot DELETE
- [ ] Wrong token returns 401 on both endpoints; `tools/list` without a token returns 401
- [ ] Contract test: no free-text fields in any MCP response schema
- [ ] gitleaks clean on full history
- [ ] GitHub push protection on
- [ ] Rotation rehearsed once
- [ ] iOS app: token only in the Keychain, no third-party packages, no logging of health values, `Config.xcconfig` ignored
- [ ] Connector only enabled in chats without untrusted-content tools
