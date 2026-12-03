# Deploy TeamFlow at teamflow.abhishekjoon.com

Keep the existing Java API with Supabase PostgreSQL and Auth. The domain is active in Cloudflare; the portfolio site stays separate. The TeamFlow subdomain has no deployment/DNS record yet. The connected Cloudflare account reports that Java Containers require a Workers Paid plan. No plan upgrade or paid resource has been created.

## Release package

The root `Dockerfile` builds React, embeds its assets in the Spring Boot jar, and runs Java 21 as a non-root user. One service serves the website and `/api` on one HTTPS origin. Browser deep links load React while business APIs remain authenticated. The `production` profile requires an HTTPS origin, enables Secure cookies and disables OpenAPI. Activate `supabase,production`, without `dev`.

The host builds the image from repository root; local Docker is not required. For a standalone jar on Windows:

```powershell
powershell -ExecutionPolicy Bypass -File scripts/build-release.ps1
```

The result is `.tools/release/teamflow.jar`. Isolated staging preserves the running development jar. The jar build was verified without Docker; the root container image still needs its provider build.

## Runtime configuration

Use [.env.production.example](../../.env.production.example) to configure the selected host's secret settings. Keep database/Auth credentials server-side. Local environment files and runtime tools are excluded from the container build context.

Set `APP_ORIGIN=https://teamflow.abhishekjoon.com`. The app listens on the provider's `PORT` (8080 by default). Supply the existing CA as a mounted file named by `SUPABASE_DB_SSL_ROOT_CERT`, or inject the complete multiline `SUPABASE_DB_SSL_ROOT_CERT_PEM` value. The container entrypoint writes that value to a private temporary file before Java starts; certificate and hostname verification remain enabled.

Workspace invitations require a real SMTP provider and verified `MAIL_FROM`. Supabase separately sends authentication emails. Mailpit is only for local development/smoke tests. Render Free blocks outbound SMTP ports 25, 465 and 587. Use a provider-supported TLS port such as 2525, or implement/verify an HTTPS email adapter before selecting that plan; another port is not supported by every provider.

## Hosting and domain activation

Select a hosting account/plan before creating the service. A free Render web service supports custom domains/TLS and is suitable for a demo, but sleeps after inactivity; Render advises against using Free instances for production. Always-on hosting needs an approved provider/plan. Keep Supabase as the database; do not create a replacement database on the application host.

After the hosted app is healthy:

1. Add `teamflow.abhishekjoon.com` as its custom domain.
2. Create a Cloudflare CNAME using the exact target assigned by the host. For Render, start DNS-only for domain/certificate validation. Do not create a placeholder record.
3. Set Supabase Auth Site URL to `https://teamflow.abhishekjoon.com`. Allow `https://teamflow.abhishekjoon.com/auth/callback?flow=signup` and `https://teamflow.abhishekjoon.com/auth/callback?flow=recovery`. Retain localhost redirects for development if needed.
4. Verify HTTPS, real signup/confirmation, login/refresh/logout, recovery, delivered invitations, project/task writes and cross-workspace denial with dedicated accounts.

Connected Supabase tools cannot edit Auth URL Configuration; the account owner must complete that dashboard step. DNS activation and real email tests remain pending until hosting and email configuration are supplied.

References: [Render Free limits](https://render.com/docs/free), [Render Cloudflare DNS](https://render.com/docs/configure-cloudflare-dns), [Cloudflare Containers](https://developers.cloudflare.com/containers/), [Supabase setup](SUPABASE.md).
