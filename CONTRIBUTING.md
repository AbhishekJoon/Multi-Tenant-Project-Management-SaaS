# Contributing

Work on a topic branch from `Test`. Read ARCHITECTURE.md and PROGRESS.md before changing behavior. Keep tenant and parent identifiers explicit in resource queries. Add a PostgreSQL integration assertion for every new authorization path; cover both permitted and denied actions. Validate inputs and return explicit projections.

The active backend lives in `supabase/`. Scaffold new migrations with the pinned Supabase CLI; never edit deployed migrations or historical Flyway files. The baseline is for empty projects only. Keep credentials in ignored environment files. Never commit tokens, email contents, database dumps or test traces containing personal production information.

Before review run the Deno checks/tests and native PostgreSQL contract/security harness in [SUPABASE_BACKEND.md](docs/deployment/SUPABASE_BACKEND.md), plus frontend lint/types/tests/build. Normal startup and replacement-backend tests on the configured machine do not use Java or Docker. Historical Java/Testcontainers/Compose tests cover the retained fallback only. Update documentation and PROGRESS.md with observed results and limitations.

Production account deletion, archival recovery, invitation inboxes and multi-instance rate limiting require explicit design and tests before release. Do not weaken permissions to make a UI action succeed.
