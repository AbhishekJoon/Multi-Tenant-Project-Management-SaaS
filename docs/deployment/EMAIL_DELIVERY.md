# Verification email delivery

Supabase Auth sends TeamFlow's confirmation, email sign-in and password-reset emails. After the backend migration, workspace invitations use an Edge Function and a private database outbox; configure `RESEND_API_KEY` and `TEAMFLOW_EMAIL_FROM` as Edge secrets. Mailpit belongs to the legacy Java mode. Changing the app's old `SMTP_*` variables does not configure Supabase Auth's email sender.

## Current failure

On 4 December, Auth logs showed duplicate signup attempts for already-confirmed accounts. Those accounts should use **Sign in**; creating the same account again does not send another confirmation. The signup screen uses a conditional message so it does not reveal whether an address has an account.

Confirmation resends use Supabase's `/resend` endpoint with `type: signup` and PKCE. They do not depend on passwordless `/otp`, which was disabled in this project and caused `otp_disabled`. Provider rejection must not report success or replace the browser's existing verification cookies.

Supabase Auth logs returned HTTP 429 with `over_email_send_rate_limit` on 1 December 2026. The rejected request did not send an email. The app now distinguishes this from generic throttling and preserves existing browser verification cookies when the provider rejects an email request.

Supabase's default sender currently allows only project team addresses and two messages per hour. These limits can change. Public signup needs a custom SMTP provider; upgrading the database plan alone does not configure one. See [Supabase SMTP requirements](https://supabase.com/docs/guides/auth/auth-smtp).

## Configure a sender

If you already have a transactional email provider, use its SMTP credentials. Resend is an alternative with a [free plan](https://resend.com/pricing). Configuration requires a provider account and a verified sending domain.

1. Add a dedicated sending domain in the provider, for example `mail.abhishekjoon.com`. Add the exact DNS records it supplies in Cloudflare. Keep existing website and mailbox records intact; do not guess the DKIM or SPF values. Wait for the provider to report the sending domain as verified.
2. Create a sending API key scoped to that domain where supported. Keep it in a password manager or an ignored local secret file, never a `VITE_*` variable or a committed file.
3. Open this Supabase project's Authentication email settings and enable custom SMTP. For Resend, use:

   | Setting | Value |
   | --- | --- |
   | Host | `smtp.resend.com` |
   | Port | `465` (implicit TLS) |
   | Username | `resend` |
   | Password | The private Resend sending API key |
   | Sender email | `no-reply@mail.abhishekjoon.com`, after verifying that domain |
   | Sender name | `TeamFlow` |

   These are [Resend's SMTP settings](https://resend.com/docs/send-with-smtp). This password is separate from the Supabase database password.

4. Keep email confirmation enabled. Keep confirmation and magic-link email templates using `{{ .ConfirmationURL }}`. Disable provider link tracking for authentication emails so verification links are not rewritten. Keep sensible Auth rate limits within the mail provider's quota.
5. For local testing, use Site URL `http://localhost:5173` and development Redirect URL `http://localhost:5173/**`. Public deployment will need the HTTPS application origin and its explicit signup/recovery callback URLs before activation.

The connected Supabase database tools cannot edit Auth SMTP settings. Configure these in the dashboard; never place a provider key in chat or frontend code.

## Verify once configured

1. Open `https://teamflow.abhishekjoon.com/resend-confirmation` (or the localhost URL for development) in the browser where you will open the email. For an unconfirmed account, request one fresh link after the rate limit permits it. Already-confirmed accounts should sign in instead.
2. Check that the provider accepted the message and that it arrived. Open the newest link in that same browser within one hour.
3. TeamFlow should exchange the PKCE code, establish the session and open `/org/<id>/dashboard`. Existing workspace members use their earliest active workspace; an account without one gets a personal workspace.
4. Reload the dashboard to check session restoration. Sign out and confirm that protected pages require sign-in again. Password-reset links must open the reset form, rather than an ordinary signed-in dashboard.

Do not repeatedly resend while testing a delivery failure. Expired or previously used links and links opened in a different browser cannot complete the PKCE exchange. Never share a verification URL or its token values.

The regression suites use controlled Auth HTTP fixtures and native PostgreSQL. They verify redirect encoding, cookie handling, callback routing and tenant behavior, but do not establish real inbox delivery. The hosted email-to-dashboard journey remains unverified until the steps above succeed. See [the active backend guide](SUPABASE_BACKEND.md).
