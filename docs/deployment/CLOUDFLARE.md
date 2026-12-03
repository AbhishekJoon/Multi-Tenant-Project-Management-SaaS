# Frontend release on Cloudflare

Production target: https://teamflow.abhishekjoon.com. Cloudflare hosts the built React assets and a same-origin API proxy; Supabase remains the backend. No Java/container host is involved. The root portfolio and its DNS records remain separate.

## Release order

Commit on a release branch, merge into `Test`, promote `Test` into `UAT`, then promote `UAT` into `main`. Wait for the replacement-backend/frontend/proxy checks before promotion. Build the production artifact from the exact `origin/main` commit in a clean main or detached-main checkout.

```powershell
# In the clean checkout of origin/main:
# Install/build frontend dependencies first with npm.cmd ci and npm.cmd run build.
node scripts/prepare-cloudflare-release.mjs
```

The preparer refuses another branch, a dirty checkout or a commit differing from `origin/main`. It packages only `frontend/dist`, refuses hidden files/config files/source maps/symlinks, and writes the manifest and non-secret metadata under ignored `.tools/cloudflare-release`. Do not publish the repository root or ignored local files.

Deploy through the connected Cloudflare API: register the complete asset manifest, upload the requested buckets using its short-lived upload token, then attach the completion token when uploading `cloudflare/worker.mjs` with `cloudflare/metadata.json`. The metadata gets a plain `RELEASE_SHA` binding with the main commit SHA. Upload/session tokens are credentials and must never be committed, logged or included in public release notes. No long-lived Cloudflare token is embedded in the app.

The Worker is named `teamflow`. Its assets use SPA fallback; `/api` routes always reach the Worker. `/api/v1/*` is proxied to the fixed Supabase function URL without redirects or mutation retries. The proxy preserves JWTs and separate Set-Cookie headers, forwards only TeamFlow cookies, rejects foreign/missing mutation origins, and prevents authenticated response caching. The browser never receives a database or service-role key. Query strings are redacted from logs/traces; custom error logs omit tokens and bodies.

The static asset metadata adds CSP, framing/content-type/referrer restrictions, HSTS and browser permissions restrictions. The workers.dev preview is marked noindex. The production domain uses Cloudflare's managed Worker custom-domain TLS. Create only the TeamFlow custom hostname after preview verification; do not replace the portfolio or global zone settings.

## Verification

```powershell
node --test cloudflare/worker.test.mjs
npm.cmd ci --prefix cloudflare
npm.cmd test --prefix cloudflare
```

Before activating the domain, check preview assets, deep-link fallback, API health, anonymous denial, cookie preservation and release metadata. After activation, check valid HTTPS, the landing page and an asset, `/auth/callback` and workspace deep links, `/api/v1/health`, anonymous/invalid-token denial, Origin enforcement and no-store headers. `X-TeamFlow-Release` on API responses identifies the built main commit.

The additional suite executes the handler inside the pinned local Workers runtime (compatibility date 2026-07-30 supported by that pinned runtime). It catches platform API differences that Node-only fetch mocks miss. Cloudflare fetch supports manual/follow redirect handling; the proxy uses manual and explicitly rejects redirects. The production compatibility date remains in metadata.json. Test-only transitive dependency overrides pin patched versions; CI audits them. These packages are not included in the deployed Worker module.

Production Auth URL configuration, custom Supabase Auth SMTP and invitation sender secrets are separate required setup. See [Supabase backend](SUPABASE_BACKEND.md) and [email delivery](EMAIL_DELIVERY.md). Do not describe a health check or controlled Auth fixture as a real hosted confirmation/login journey. Deployment does not upgrade service plans.

Cloudflare's upload API [documentation](https://developers.cloudflare.com/workers/static-assets/direct-upload/) and [asset headers](https://developers.cloudflare.com/workers/static-assets/headers/) describe the direct API workflow. The repository uses connected API deployment; it does not add a Wrangler project.
