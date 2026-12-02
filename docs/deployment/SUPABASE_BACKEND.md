# Supabase backend

The active backend is Supabase Auth + PostgreSQL + the `teamflow-api` Edge Function. Spring Boot is no longer part of normal startup. Existing `teamflow` records, application user IDs and memberships are preserved. The Java source, Flyway history and legacy launch scripts remain available as reference/fallback.

## Run the app

On the configured Windows machine, double-click `start.bat` or run:

```powershell
powershell -ExecutionPolicy Bypass -File scripts/start-supabase.ps1 -ReuseRunning
```

Open http://localhost:5173. Node 24 and `frontend/node_modules` are required; install dependencies with `npm.cmd ci` inside `frontend` when needed. The ignored `.env.supabase.local` must contain:

```dotenv
SUPABASE_URL=https://wuysvrufsnwyivqegfab.supabase.co
```

The launcher reads only this URL and starts Vite. It does not load a database password, start Java/PostgreSQL/Mailpit, or start Docker. Vite forwards `/api/v1/*` to the Edge Function while keeping cookies on the app's origin. `stop.bat` stops the recorded frontend; it does not pause Supabase. An internet connection and an active Supabase project are required.

Normal API health: http://localhost:5173/api/v1/health. Its response identifies `backend: "supabase"`; it checks Edge availability, not a full database transaction. The database project is checked separately through Supabase.

For manual frontend development, `npm.cmd run dev` defaults to this project's Supabase API. An optional server-side `TEAMFLOW_API_TARGET` overrides the target. It is never included in the browser bundle. The legacy Java launch script sets this to `http://127.0.0.1:8080` explicitly.

## Backend boundaries

- `supabase/functions/teamflow-api/app.ts`: HTTP routing, Origin/CSRF checks, PKCE and HttpOnly cookies, public Auth requests, JWT-bearing database calls and invitation delivery. `index.ts` reads built-in Supabase server environment variables.
- `supabase/migrations/20261201092900_edge_backend.sql`: additive migration deployed to the existing project. Its timestamp matches the hosted migration history.
- `public.teamflow_api(jsonb)`: thin, security-invoker Data API entry point; executable by `authenticated` only.
- `teamflow_rpc.dispatch(jsonb)`: private, security-definer dispatcher. Definer access is intentional because callers cannot read app/Auth tables directly. It uses an empty search path, derives identity from `auth.uid()` and validates current managed session/account state before executing whitelisted operations. It accepts no SQL text or caller-supplied identity/permissions.
- `teamflow`: existing private tables. Browser roles still have no schema/table access. Internal helpers and mail tokens are not granted to callers. Tenant roles come from membership rows, never editable Auth metadata.

Database operations preserve parent predicates, row locks, task versions, owner constraints, private-project visibility and organization Viewer limits. Authentication uses Supabase credentials and refresh rotation. Access tokens remain in memory; refresh/PKCE/recovery state uses HttpOnly cookies. Sensitive API responses are not cached. Password reset remains separate from ordinary sign-in.

The Edge Function has `verify_jwt=false` because login, registration and health are public endpoints. Protected calls still require the user's JWT: PostgREST verifies it, and the dispatcher rejects expired/revoked sessions, unconfirmed/anonymous/banned/deleted users and disabled application accounts. No service-role key is used by this function, and no database password is sent to the browser.

## Email configuration

Supabase Auth needs **custom SMTP in the Supabase dashboard** for public confirmation/recovery emails. Its default sender has strict recipient/rate limits. [Email delivery setup](EMAIL_DELIVERY.md) covers this separately.

Workspace invitations use a private transactional outbox. Configure these **Edge Function secrets**, separately from Auth SMTP:

| Secret | Purpose |
| --- | --- |
| `RESEND_API_KEY` | Private sending key for the verified Resend domain |
| `TEAMFLOW_EMAIL_FROM` | Verified sender, e.g. `TeamFlow <no-reply@mail.abhishekjoon.com>` |

Do not overwrite built-in `SUPABASE_*` secrets. Do not put email keys in `VITE_*` variables, chat, source control or public configuration. Sender secrets have not yet been supplied.

Creating an invitation commits it and queues delivery. On a missing sender or provider outage, the response/UI says delivery is pending, rather than claiming it was sent. An authorized manager can choose **Retry email**. Delivery uses a stable provider idempotency key; acknowledged jobs scrub their raw token. Acceptance requires the invited, verified email and remains expiring/single-use. Scheduled background retries are not implemented. Historical invitations created by Java remain valid but do not have a new outbox job.

## Schema setup and changes

The existing hosted project already has the original tables and the additive migration. **Do not run the baseline on it.** Existing Flyway migrations remain immutable historical records.

For a brand-new empty Supabase project only, review/run `supabase/baseline.sql` first, then the incremental migrations. The baseline refuses to run when `teamflow.users` already exists. It contains SQL only and needs no Java runtime. The usual local `supabase db reset` cannot create this legacy table baseline automatically; use the documented baseline step before incremental migrations.

Scaffold future migration files with the pinned official Supabase CLI, inspect their SQL, test locally, then apply to the intended project. Check `supabase --help` and nested help before commands; CLI v3 distinguishes local and remote operations. Never push this development Auth configuration wholesale to production.

The Edge Function has no third-party runtime dependencies. To deploy a change, upload `index.ts`, `app.ts` and `deno.json` as `teamflow-api`, retaining function-owned authentication. Check deployed health and protected access after deployment.

## Tests

```powershell
npm.cmd exec --yes --package=deno@2.9.6 -- deno fmt --check supabase/functions/teamflow-api
npm.cmd exec --yes --package=deno@2.9.6 -- deno check supabase/functions/teamflow-api/index.ts
npm.cmd exec --yes --package=deno@2.9.6 -- deno test supabase/functions/teamflow-api/app.test.ts
node scripts/test-supabase-db.cjs
# In frontend:
npm.cmd run lint
npm.cmd run typecheck
npm.cmd test
npm.cmd run build
```

Database tests require a native local PostgreSQL server on `127.0.0.1:5432`. On this machine the portable binaries are under `.tools/native/postgresql/pgsql/bin`; ignored `.env` supplies the local test credentials. Alternatively set `TEAMFLOW_TEST_PG_BIN`, `TEAMFLOW_TEST_DATABASE_USER` and `TEAMFLOW_TEST_DATABASE_PASSWORD`. The harness always fixes the host/port locally and creates/drops only its random `teamflow_test_edge_*` database. It never targets Supabase or the development database. The CI service supplies an isolated PostgreSQL instance.

The harness exercises the actual migrated functions and actual Edge HTTP handler with controlled Auth responses and real PostgreSQL. These are not valid-user hosted email tests. Existing Java/Compose browser tests are historical coverage and do not establish browser behavior against the replacement backend.

## Next: publish the frontend

The backend is deployed. The public React application and `teamflow.abhishekjoon.com` have not been activated yet. The frontend host must serve the SPA and proxy `/api/v1/*` to `https://wuysvrufsnwyivqegfab.supabase.co/functions/v1/teamflow-api/*`, preserving Authorization, cookies, Origin and all Set-Cookie headers. A static upload alone does not provide this API proxy. Keep the API target fixed server-side.

Before public signup, configure Auth SMTP and invitation sender secrets. Set Supabase Auth Site URL to `https://teamflow.abhishekjoon.com` and allow the exact signup/recovery callbacks for that HTTPS origin. Verify fresh email confirmation → signed-in dashboard, reload, logout, password recovery and two-account tenant isolation on the hosted frontend. The local wildcard redirects are development settings only.

Supabase Free quotas, inactivity pausing and per-isolate throttling still apply. This migration does not upgrade plans or assert production capacity. See the [Free plan](https://supabase.com/pricing) and [Edge limits](https://supabase.com/docs/guides/functions/limits) before launch.
