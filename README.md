# TeamFlow

A multi-tenant project management SaaS built with React/TypeScript and Supabase Auth, PostgreSQL and Edge Functions. One person can belong to several organizations with different permissions. Private projects, tasks, comments, activity and analytics enforce organization and project boundaries.

The backend has migrated from Spring Boot to Supabase. Production target: **https://teamflow.abhishekjoon.com**. Releases promote through `Test` → `UAT` → `main`, with deployment built from `main`. See the [Cloudflare release guide](docs/deployment/CLOUDFLARE.md), [Supabase backend guide](docs/deployment/SUPABASE_BACKEND.md), [progress](PROGRESS.md) and [verification report](docs/VERIFICATION.md) for setup and observed validation.

## Features

- Registration, email verification, login, rotated sessions, logout, password recovery and profile management.
- Organization creation/switching, email invitations, membership roles, ownership transfer, leaving and archival.
- Organization-visible/private projects, project roles, paginated search/filter/sort, editing and archival.
- Persisted tasks with assignment, priorities, dates, estimates, locked human-readable task counters and optimistic conflict detection.
- dnd-kit Kanban status/order persistence, optimistic updates, rollback, keyboard controls and task details.
- Comments, structured activity, scoped notifications, restricted audits and database-backed dashboards/charts.

No demo accounts or fake data are inserted. Create an account to start. Automated browser tests create synthetic accounts only in a separate test stack.

## Preview

![TeamFlow workspace dashboard with synthetic test data](docs/screenshots/workspace-desktop.png)

The screenshot comes from an isolated browser-test workspace. See [screenshots and demo workflow](docs/screenshots/README.md).

## Public deployment

The [Cloudflare Worker](cloudflare/worker.mjs) serves the production frontend with a same-origin `/api/v1/*` proxy to Supabase. See the [release guide](docs/deployment/CLOUDFLARE.md) and [backend requirements](docs/deployment/SUPABASE_BACKEND.md). Auth SMTP, invitation email credentials and public Auth redirects require separate configuration. The older Java production guide and Dockerfile are retained for reference.

## Start locally

On this configured Windows machine, double-click `start.bat`, then open http://localhost:5173. It runs the React frontend and connects to the deployed Supabase backend. Java, Maven, local PostgreSQL, Mailpit and Docker are not required for normal startup. Double-click `stop.bat` to stop the frontend; Supabase remains online and data is retained. The launcher reuses a healthy session and safely replaces previously recorded Java processes when switching modes.

Requirements: Node 24, frontend dependencies (`npm.cmd ci` inside `frontend`), and `SUPABASE_URL` in the ignored `.env.supabase.local`. The default launcher reads only the project URL; database passwords and CA certificates are no longer needed to run the app. See [setup and tests](docs/deployment/SUPABASE_BACKEND.md).

Supabase sends authentication emails. Workspace invitation emails use a private transactional outbox and a configured sending provider; pending delivery is shown accurately in the UI. See [email setup](docs/deployment/EMAIL_DELIVERY.md).

### Legacy Spring Boot / Docker option

The following setup belongs to the previous Java backend. It is retained for fallback and historical tests; it is not used by `start.bat`. For native Java fallback use `scripts/start-local.ps1 -Database Supabase`; that script explicitly selects the Java API target.

Requirements: Docker Desktop/Engine with Compose **2.24.4+**. Development outside Docker also requires Java 21 and Node 24; Maven is supplied by the wrapper.

```powershell
Copy-Item .env.example .env
# Edit .env: set DATABASE_PASSWORD to a unique local value.
docker compose up -d --build --wait
```

| Service | Local URL |
|---|---|
| Application | http://localhost:5173 |
| Health | http://localhost:8080/actuator/health |
| Development email inbox | http://localhost:8025 |
| Development Swagger | http://localhost:8080/swagger-ui/index.html |

Mailpit receives real local SMTP messages. Verification, invitation and password-reset links appear there. Delivery failures reject the operation. Production requires a real SMTP provider. The ignored `.env` is required; no database password is committed. `docker compose down` stops services and retains PostgreSQL data.

### Develop outside Docker

Stop Compose backend/frontend first if they occupy ports 8080/5173. From repository root:

```powershell
docker compose up -d db mailpit
$env:DATABASE_PASSWORD = '<the password from your .env>'
$env:SPRING_PROFILES_ACTIVE = 'dev'
$env:SMTP_HOST = 'localhost'
$env:DEBUG = 'false'
Set-Location backend
.\mvnw.cmd spring-boot:run
```

For manual Java fallback, set `TEAMFLOW_API_TARGET=http://127.0.0.1:8080` in the frontend terminal before running `npm ci` and `npm run dev`. The default Vite target is now Supabase. Access tokens stay in memory; refresh tokens stay in an HttpOnly cookie.

## Verification

The replacement backend is tested with Deno and native PostgreSQL, without Spring Boot or Docker on this machine:

```powershell
npm.cmd exec --yes --package=deno@2.9.6 -- deno check supabase/functions/teamflow-api/index.ts
npm.cmd exec --yes --package=deno@2.9.6 -- deno test supabase/functions/teamflow-api/app.test.ts
node scripts/test-supabase-db.cjs
```

The database harness uses a random disposable local database and a controlled Auth provider. It covers API contracts, tenant boundaries, sessions, role limits, concurrency and legacy IDs. It never targets hosted or development data. See [test setup and limitations](docs/deployment/SUPABASE_BACKEND.md).

### Legacy Java checks

```powershell
Set-Location backend
.\mvnw.cmd -B -ntp verify
Set-Location ../frontend
npm ci
npm run lint
npm run typecheck
npm run test:coverage
npm run build
```

Backend integration tests require Docker and use Testcontainers PostgreSQL 17, never H2. Reports: `backend/target/site/jacoco/index.html` and `frontend/coverage/index.html`. Security-policy gates require 90% line / 70% branch coverage. Frontend thresholds cover shared forms/permission logic and are not a claim of whole-application coverage.

### Historical Java browser tests

```powershell
# Separate Compose project = separate PostgreSQL volume/network.
docker compose -p teamflow-e2e -f docker-compose.yml -f docker-compose.e2e.yml up -d --build --wait
Set-Location frontend
npx playwright install chromium
npm run test:e2e
```

Test application: http://localhost:5174. Test email: http://localhost:8026. Journeys use real APIs and PostgreSQL without mocked network responses. They cover email invitations, private-project denial/membership, assignment, pointer dragging, persistence after reload, comments, notifications, activity, mobile navigation, cross-organization denial and password reset. Failure traces/screenshots stay under `frontend/test-results`; screenshots are captured under `docs/screenshots`.

The historical browser journeys above cover the Java stack. Current GitHub Actions runs the Supabase function tests, replacement API/database contract tests and frontend lint/types/tests/build/audit. A remote CI pass is only established after the workflow runs on GitHub.

## Architecture

```mermaid
flowchart LR
    Browser[React / TypeScript] --> Proxy[Same-origin API proxy]
    Proxy --> API[Supabase Edge Function]
    API --> Auth[Supabase Auth]
    API --> RPC[Authenticated database functions]
    RPC --> DB[(Private Supabase PostgreSQL schema)]
    RPC --> Outbox[Private invitation outbox]
    API --> Email[Transactional email provider]
```

Every resource query uses tenant and parent IDs. Current membership determines permissions; composite foreign keys reject cross-tenant relationships. Organization Viewers cannot gain write permissions through project roles. Private projects require membership except for organization Owners/Admins. Versions detect stale writes. Organization row locks serialize initial tenant writes and membership changes, deliberately trading per-organization throughput for clear concurrency behavior.

Supabase Auth owns credentials and sessions. The Edge Function preserves the HTTP contract and browser-bound HttpOnly cookie flows. The database API derives identity from the verified JWT, checks managed session/account state and enforces current tenant/project permissions inside transactions. Application tables remain private; browser roles have no direct table access. Java sources remain as historical reference and an optional fallback.

Read [architecture decisions](ARCHITECTURE.md), [ER/schema design](docs/database/README.md), [API and permissions](docs/api/README.md), [threat model](docs/architecture/THREAT_MODEL.md), [deployment/backups](docs/deployment/README.md), [demo workflow](docs/screenshots/README.md), and [contribution rules](CONTRIBUTING.md).

## Release boundaries

Supabase Auth enforces provider rate limits; the Edge Function adds best-effort per-isolate throttling, not a global distributed limiter. HTTPS, production email, backups, monitoring and frontend hosting require operator configuration. Invitation delivery uses an outbox and an explicit retry action; scheduled background retries remain future work. Archival retains history indefinitely; restoration and scheduled purging remain future work. Boards load 100 tasks per page with “Load more”; analytics aggregate in PostgreSQL. Billing, uploads, realtime collaboration and Redis are outside this MVP.

The broader roadmap still includes advanced manager/date filters, an invitation inbox, account-disablement administration, broader form/board unit coverage, and extended accessibility/performance audits. These are tracked as incomplete, not implied working features.
