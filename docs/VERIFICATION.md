# TeamFlow implementation and verification report

Date: 12 November 2026. Branch: `Test`. This is a verified local MVP checkpoint, not completion of every item in the original production roadmap.

| Area | Observed outcome |
|---|---|
| Architecture | Modular monolith; React → same-origin Nginx → Spring Boot → PostgreSQL; SMTP email |
| Backend | Java 21 / Spring Boot 3.5.16; executable Maven build succeeds |
| Frontend | React/TypeScript/Vite; production build, lint and type checking pass |
| Database | PostgreSQL 17; V1/V2 Flyway migrations initialize cleanly; composite tenant constraints exercised |
| Authentication | Registration/login, profile, password changes, verification/recovery, opaque access tokens, refresh rotation/replay revocation/logout |
| Tenant isolation | Current organization/project membership; explicit tenant/parent predicates; database constraints; positive and negative PostgreSQL tests |
| Backend tests | 21 passed, zero failures/errors/skips in `mvnw verify` |
| Backend coverage | Security package: 95.9% line / 77.5% branch; passes enforced 90% / 70% minimums; report under `backend/target/site/jacoco` |
| Frontend tests | 9 passed; shared-form/permission gate about 91% line / 78% branch coverage; board loading/error/permission tests also pass |
| Real browser tests | Expanded final rerun: **2 passed in 22 seconds** against the isolated full stack, including verification, reset/login/reload, switching and the collaboration/board/isolation workflow |
| Docker | Local and isolated Compose stacks build/start; backend and PostgreSQL health checks pass |
| Dependency review | npm audit reports zero vulnerabilities; dedicated Java CVE scan remains a release gate |
| CI/CD | GitHub Actions configured for backend/frontend, coverage, Docker and real E2E; no remote run claimed |
| Deployment | Local only; application at localhost:5173; no public deployment performed |

## Implemented modules

Authentication/accounts, organizations/memberships, email invitations and accept/decline/revoke, centralized organization/project policies, private projects and membership, tasks/assignments/versions/sequencing, persistent Kanban status/order and optimistic UI reconciliation, comments, task/project activity, scoped in-app notifications, restricted security audits, database-backed dashboards/analytics, responsive layouts and theme selection. Supporting artifacts include OpenAPI, migrations, ER diagram, threat model, Dockerfiles, Compose, CI, setup/deployment/backup documentation and test-only portfolio screenshots.

## Evidence and commands

- `backend/mvnw.cmd -B -ntp verify`: JUnit/Mockito/Spring Security Test + Testcontainers PostgreSQL; executable jar, JaCoCo report and security coverage checks pass.
- `npm run lint`, `npm run typecheck`, `npm run test:coverage`, `npm run build`: pass.
- `npm audit --audit-level=high`: zero reported vulnerabilities.
- `docker compose up -d --build`: all four services start; backend health UP.
- `docker compose -p teamflow-e2e -f docker-compose.yml -f docker-compose.e2e.yml up -d --build --wait`: separate test database/network/mail; services healthy.
- `npm run test:e2e`: real registration, organizations, email invitations, second account, private-project denial/grant, assignment, pointer dragging, persistence after reload, comments, notifications, activity, mobile navigation and cross-tenant rejection; recovery uses real SMTP messages and rejects reused links.

Frontend unit tests mock API calls only to exercise rendering states. E2E journeys do not mock network responses. PostgreSQL tests exercise actual foreign-key enforcement and simultaneous writes. Sources are formatted with Prettier and google-java-format. No generated `.env`, Maven cache, dependency directory, browser trace or coverage directory belongs in Git.

## Errors found and fixed

Maven wrapper bootstrap template needed generation through Maven; a test helper shadowed a package name; a completion-trend GROUP BY conflicted with a project name column; browser selectors matched duplicate labels/text. Screenshot review revealed animation timing artifacts; chart animation is disabled for a stable visual and screenshot capture finishes CSS transitions. Logout/reset use account locks to close revocation races. Sensitive DTO string representations are redacted. Mail has bounded network timeouts. Removed unused Vite demonstration assets.

## Incomplete scope and practical limits

The original roadmap is broader than this MVP. Advanced manager/date filters, a global invitation inbox and pre-membership in-app invitation notices remain incomplete. Organization/project archival is retained indefinitely, with no restoration or purge workflow. Account disabled flags are enforced and tested, but there is no global disablement admin UI. SMTP is synchronous; email outbox delivery and token cleanup need further operational work. Browsers without Web Locks lack cross-tab refresh serialization. Rate limiting is per process and requires a shared store before multiple replicas.

Broader form/rollback unit tests, cross-browser/screen-reader testing, load/query-plan benchmarks, a dedicated Java vulnerability scan, a backup restoration drill, hosted monitoring, HTTPS/SMTP secrets and remote CI execution remain production release gates. No known failing automated check is represented as passing. The repository must not be marketed as fully production-hardened on the strength of this checkpoint alone.

## Run and resume

Follow the [root setup guide](../README.md) and [native Windows instructions](deployment/LOCAL_WINDOWS.md) for the current Docker-free workflow. Open localhost:5173 and register; local email is in Mailpit on port 8025. No shared demo credentials exist. Resume the broader backlog from [PROGRESS.md](../PROGRESS.md), prioritizing missing filters/invitation notices and release security/recovery evidence.

## Supabase preparation and native-mode update

The user subsequently deferred Docker and selected **Supabase PostgreSQL with Spring Boot authentication**. See [native Windows startup](deployment/LOCAL_WINDOWS.md) and [Supabase setup](deployment/SUPABASE.md). Docker services remain stopped, and the application continues to use native local PostgreSQL until real Supabase credentials and a matching CA certificate are supplied.

The private-schema native PostgreSQL verification passed **29 tests with zero failures/errors/skips**, including the original business/security suite, five configuration-guard tests and three schema/API-role security tests. The ordinary public-schema regression passed **26 tests**, with the three private-schema-only cases intentionally skipped. Both runs passed the security coverage gates. GitHub CI is configured to test both schema modes via Testcontainers; no remote run is claimed.

The hosted connection was subsequently verified on 12 November 2026 after the user supplied valid credentials: client TLS 1.3, Session pooler authentication, successful application of all 3 migrations, 15 tables in the private schema, and denial of API-role schema/user-table access. The locally hosted application now connects to Supabase and passes health/unknown-token rejection checks. No local application data or synthetic demo users were uploaded. Existing V1/V2 migrations were not edited; the new grants migration is selected only by the Supabase profile. Dashboard Data API settings and a full hosted user-journey suite remain unverified; external application deployment and production release gates remain pending.

## Supabase Auth integration — 13 November 2026

Supabase Database and Auth are now enabled in the running native app at http://localhost:5173. Hosted V4 identity mapping applied; health and frontend return 200, a real unknown-account login is rejected with 401, and the private schema remains unavailable to browser API roles. Public API configuration is saved locally and ignored by Git. No hosted test/demo users were inserted. Supabase security advisors returned no findings.

Validation: 36 private-schema backend tests passed with coverage gates; public-schema reports show 33 passed and three private-only skips. All 12 frontend tests, lint/types and production build passed. Auth API/JWT/session scenarios use a controlled HTTP provider and real local PostgreSQL; they are not a claim of successful valid-user hosted authentication. Email callback dashboard configuration and a real signup/recovery journey remain pending. See deployment/SUPABASE.md. Historical sections above describe the earlier database-only stage.

## Production packaging checks — 1 December 2026

The root deployment image recipe combines React and Spring Boot; a standalone jar was built without local Docker. All 38 private-schema backend tests passed with security coverage gates. The actual jar passed loopback checks under supabase,production: database health, SPA shell/assets and deep links, anonymous business API rejection, disabled OpenAPI, and Secure/HttpOnly/SameSite cookies. Eight focused configuration/routing checks also passed. SMTP used the private local Mailpit test adapter; production email delivery and hosted valid-user journeys are not verified. Cloudflare confirms the domain is active and the TeamFlow record is absent. Backend hosting/SMTP choice is pending, so the domain is not live and no paid plan or DNS change was made. See deployment/TEAMFLOW_DOMAIN.md.

## Email callback and quota checks — 1 December 2026

The HTTP regression first reproduced double encoding of `redirect_to`, then passed after the URI fix. Callback tests cover the root return path, StrictMode single exchange, signed-in dashboard routing, password recovery, expired/error links, refusal of implicit URL tokens and workspace-provisioning failures. The frontend passed 16 tests plus lint, type checking and production build.

After the reported resend failure, Supabase Auth logs confirmed `over_email_send_rate_limit`. New tests verify a specific quota message without raw provider details, safe handling of malformed errors, and unchanged verification cookies after rejected signup/resend/recovery requests. All 42 private-schema backend tests passed with zero failures/errors/skips and security coverage gates. The native backend was rebuilt and restarted; no Docker was used.

The controlled Auth fixture and local PostgreSQL checks do not establish real inbox delivery. Supabase Auth SMTP configuration and the hosted email-to-dashboard journey remain pending; see deployment/EMAIL_DELIVERY.md. The requested Supabase-only backend migration and public domain deployment also remain outstanding.

## Supabase replacement backend — 1 December 2026

The backend migration is now implemented and deployed. The preceding outstanding-migration statement is historical. Supabase migration history records `20261201092900_edge_backend`; Edge Function `teamflow-api` version 2 is active. The 15 existing application/migration tables remain. Public frontend/domain activation remains pending.

Observed validation:

- **87 passing assertions** against a disposable native PostgreSQL database initialized from `supabase/baseline.sql` plus the actual incremental migration. Coverage includes tenant/parent denial, private lists, role ceilings, owner rules, task versions/order, search, comments, audits, notifications, delivery token access/scrubbing, legacy ID adoption, account/session rejection and eight separate-connection concurrent task creations. The harness also imports the actual Edge handler and exercises HTTP sign-in, cookie creation, default workspace, projects, tasks, dashboard, refresh and cross-tenant denial with a controlled Auth provider and real SQL.
- **11 passing Deno tests**, including once-encoded redirects, browser PKCE state, recovery separation, quota handling, empty request streams, Origin/CSRF checks, anonymous denial, error sanitization, bounded bodies, logout and invitation delivery success/outage privacy.
- **16 passing frontend tests**, plus lint, type checking and production build.
- Hosted Edge health **200**, anonymous business requests **401**, missing identity at the database entry point **401**, foreign-Origin mutation **403**, and unauthenticated empty-body refresh through the real local proxy **401**.
- Hosted grants: authenticated RPC execution allowed; anonymous RPC execution, direct private schema access, internal helper execution and outbox reads denied. Supabase security/performance/health issue checks completed with no new database findings. The existing [leaked-password-protection warning](https://supabase.com/docs/guides/auth/password-security#password-strength-and-leaked-password-protection) remains unchanged.
- Native launcher switched to the deployed function, stopped the recorded Java/Mailpit processes, and served the frontend/API at localhost:5173. Port 8080 was not listening after the switch. No Docker was used.

These checks do not establish successful valid-user hosted email delivery, production HTTPS cookie behavior or full browser journeys against the replacement backend. Supabase Auth SMTP and invitation sender secrets are pending; the frontend is local and the requested public domain is not active. Historical Java/Compose browser runs are not evidence of new-backend browser coverage. See deployment/SUPABASE_BACKEND.md for setup, test commands and launch requirements.
