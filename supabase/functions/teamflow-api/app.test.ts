import { createHandler } from './app.ts';

function equal(actual: unknown, expected: unknown) {
  if (JSON.stringify(actual) !== JSON.stringify(expected)) {
    throw new Error(`Expected ${JSON.stringify(expected)}, got ${JSON.stringify(actual)}`);
  }
}
const origin = 'http://localhost:5173';
const user = {
  id: '7b35dca2-d56c-4da8-814d-808989c58a47',
  email: 'person@example.test',
  name: 'Test',
  emailVerified: true,
};
function fixture() {
  const calls: { url: URL; body: Record<string, unknown>; auth: string | null }[] = [];
  let limited = false;
  let rawFailure = false;
  let rejected = false;
  const handle = createHandler({
    url: 'http://127.0.0.1:9999',
    publicKey: 'sb_publishable_test',
    origins: [origin],
    fetch: (async (input: string | URL | Request, init?: RequestInit) => {
      const url = new URL(String(input));
      const body = init?.body ? JSON.parse(String(init.body)) : {};
      calls.push({ url, body, auth: new Headers(init?.headers).get('Authorization') });
      if (rawFailure) return Response.json({ message: 'private SQL detail' }, { status: 500 });
      if (url.pathname === '/auth/v1/otp') {
        return Response.json({ error_code: 'otp_disabled' }, { status: 422 });
      }
      if (rejected && url.pathname === '/auth/v1/resend') {
        return Response.json({ error_code: 'email_provider_disabled' }, { status: 400 });
      }
      if (
        limited && ['/auth/v1/resend', '/auth/v1/signup', '/auth/v1/recover'].includes(url.pathname)
      ) {
        return Response.json({
          error_code: 'over_email_send_rate_limit',
          msg: 'private account detail',
        }, { status: 429 });
      }
      if (url.pathname === '/auth/v1/user') {
        return Response.json({
          id: user.id,
          email: user.email,
          email_confirmed_at: '2026-12-01T00:00:00Z',
        });
      }
      if (url.pathname === '/auth/v1/token') {
        return Response.json({ access_token: 'test-access', refresh_token: 'test-refresh' });
      }
      if (url.pathname === '/rest/v1/rpc/teamflow_api') {
        return Response.json({ status: 200, body: user });
      }
      if (url.pathname === '/auth/v1/logout') {
        return new Response(null, { status: 204 });
      }
      return Response.json({});
    }) as typeof fetch,
  });
  const request = (
    path: string,
    body?: unknown,
    extra: Record<string, string> = {},
    method = 'POST',
  ) =>
    handle(
      new Request('http://local/functions/v1/teamflow-api' + path, {
        method,
        headers: {
          Origin: origin,
          'Content-Type': 'application/json',
          'X-TeamFlow-Request': 'TeamFlow',
          ...extra,
        },
        ...(body === undefined ? {} : { body: JSON.stringify(body) }),
      }),
    );
  return {
    request,
    handle,
    calls,
    limit: () => {
      limited = true;
    },
    fail: () => {
      rawFailure = true;
    },
    rejectResend: () => {
      rejected = true;
    },
  };
}
Deno.test('signup uses once-encoded callback and HttpOnly PKCE cookies', async () => {
  const f = fixture();
  const r = await f.request('/auth/register', {
    name: 'Person',
    email: user.email,
    password: 'long-password-123',
  });
  equal(r.status, 201);
  equal(await r.json(), { confirmationRequired: true });
  equal(f.calls[0].url.searchParams.get('redirect_to'), origin + '/auth/callback?flow=signup');
  equal(String(f.calls[0].body.code_challenge).length, 43);
  equal(
    r.headers.getSetCookie().some((c) =>
      c.startsWith('tf_signup_verifier=') && c.includes('HttpOnly') && c.includes('SameSite=Lax')
    ),
    true,
  );
});
Deno.test('confirmation resend works without passwordless OTP and binds the email to PKCE', async () => {
  const f = fixture();
  const r = await f.request('/auth/resend-confirmation', { email: user.email });
  equal(r.status, 202);
  equal(f.calls.length, 1);
  equal(f.calls[0].url.pathname, '/auth/v1/resend');
  equal(f.calls[0].url.searchParams.get('redirect_to'), origin + '/auth/callback?flow=signup');
  equal(f.calls[0].body.type, 'signup');
  equal(f.calls[0].body.code_challenge_method, 's256');
  equal(f.calls[0].body.create_user, undefined);
  const cookie = r.headers.getSetCookie().find((c) => c.startsWith('tf_signup_verifier='));
  if (!cookie) throw new Error('Missing signup verifier');
  const verifier = cookie.split(';')[0].slice('tf_signup_verifier='.length);
  const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(verifier));
  const expected = btoa(String.fromCharCode(...new Uint8Array(digest)))
    .replaceAll('+', '-').replaceAll('/', '_').replaceAll('=', '');
  equal(f.calls[0].body.code_challenge, expected);
});
Deno.test('rejected confirmation resend does not report success or replace PKCE state', async () => {
  const f = fixture();
  f.rejectResend();
  const r = await f.request('/auth/resend-confirmation', { email: user.email }, {
    Cookie: 'tf_signup_verifier=old; tf_email_flow=signup',
  });
  equal(r.status, 400);
  equal(r.headers.getSetCookie(), []);
  equal((await r.json()).detail.includes('email_provider_disabled'), false);
});
Deno.test('quota errors preserve browser state and hide provider details', async () => {
  const f = fixture();
  f.limit();
  const r = await f.request('/auth/resend-confirmation', { email: user.email }, {
    Cookie: 'tf_signup_verifier=old; tf_email_flow=signup',
  });
  equal(r.status, 429);
  equal(r.headers.getSetCookie(), []);
  equal(
    (await r.json()).detail,
    'Email sending limit reached. Please wait before requesting another email.',
  );
});
Deno.test('callback infers flow, exchanges once and returns a memory access token', async () => {
  const f = fixture();
  const v = 'a'.repeat(43);
  const r = await f.request('/auth/callback', { code: 'email-code' }, {
    Cookie: `tf_signup_verifier=${v}; tf_email_flow=signup`,
  });
  equal(r.status, 200);
  equal(await r.json(), { accessToken: 'test-access', user });
  equal(f.calls.filter((c) => c.url.pathname === '/auth/v1/token').length, 1);
  equal(f.calls[0].body.code_verifier, v);
  equal(
    r.headers.getSetCookie().some((c) => c.startsWith('tf_refresh=') && c.includes('HttpOnly')),
    true,
  );
  equal(
    r.headers.getSetCookie().some((c) =>
      c.startsWith('tf_signup_verifier=;') && c.includes('Max-Age=0')
    ),
    true,
  );
});
Deno.test('recovery does not expose a sign-in session or accept missing PKCE state', async () => {
  const f = fixture();
  const v = 'b'.repeat(43);
  const rejected = await f.request('/auth/callback', { code: 'email-code', flow: 'signup' });
  equal(rejected.status, 400);
  equal(f.calls.length, 0);
  const r = await f.request('/auth/callback', { code: 'email-code' }, {
    Cookie: `tf_recovery_verifier=${v}; tf_email_flow=recovery`,
  });
  equal(await r.json(), { recovery: true });
  equal(r.headers.getSetCookie().some((c) => c.startsWith('tf_refresh=')), false);
  equal(r.headers.getSetCookie().some((c) => c.startsWith('tf_recovery=')), true);
});
Deno.test('refresh accepts the existing empty-body frontend request', async () => {
  const f = fixture();
  const r = await f.request('/auth/refresh', undefined, { Cookie: 'tf_refresh=existing-refresh' });
  equal(r.status, 200);
  equal((await r.json()).user, user);
  equal(f.calls[0].body.refresh_token, 'existing-refresh');
  const emptyStream = await f.handle(
    new Request('http://local/api/v1/auth/refresh', {
      method: 'POST',
      headers: {
        Origin: origin,
        'Content-Type': 'application/json',
        'X-TeamFlow-Request': 'TeamFlow',
        Cookie: 'tf_refresh=existing-refresh',
      },
      body: '',
    }),
  );
  equal(emptyStream.status, 200);
});
Deno.test('CSRF checks precede provider calls and reject foreign origins', async () => {
  const f = fixture();
  const r = await f.request('/auth/login', { email: user.email, password: 'password' }, {
    Origin: 'https://evil.example',
  });
  equal(r.status, 403);
  const absent = await f.handle(
    new Request('http://local/api/v1/auth/refresh', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
    }),
  );
  equal(absent.status, 403);
  equal(f.calls.length, 0);
  const malformed = await f.request('/auth/login', {}, { Origin: 'bad origin' });
  equal(malformed.status, 403);
});
Deno.test('protected calls use the caller JWT and sanitized RPC failures', async () => {
  const f = fixture();
  const r = await f.request(
    '/organizations',
    undefined,
    { Authorization: 'Bearer caller-token' },
    'GET',
  );
  equal(r.status, 200);
  equal(f.calls[0].auth, 'Bearer caller-token');
  equal((f.calls[0].body.request as Record<string, unknown>).path, '/organizations');
  f.fail();
  const failed = await f.request('/organizations', undefined, {
    Authorization: 'Bearer caller-token',
  }, 'GET');
  equal(failed.status, 503);
  equal((await failed.text()).includes('private SQL detail'), false);
});
Deno.test('anonymous callers cannot reach database routes', async () => {
  const f = fixture();
  const r = await f.request('/organizations', undefined, {}, 'GET');
  equal(r.status, 401);
  equal(f.calls.length, 0);
});
Deno.test('oversized JSON and unknown auth fields are rejected', async () => {
  const f = fixture();
  const r = await f.request('/auth/login', { email: user.email, password: 'x'.repeat(70000) });
  equal(r.status, 413);
  const unknown = await f.request('/auth/login', {
    email: user.email,
    password: 'long-password-123',
    role: 'OWNER',
  });
  equal(unknown.status, 400);
  equal(f.calls.length, 0);
});
Deno.test('logout clears cookies and revokes the provider session', async () => {
  const f = fixture();
  const r = await f.request('/auth/logout', undefined, { Cookie: 'tf_refresh=refresh' });
  equal(r.status, 204);
  equal(r.headers.getSetCookie().length, 5);
  equal(f.calls.some((c) => c.url.pathname === '/auth/v1/logout'), true);
});

Deno.test('invitation delivery is queued on outage and hides private mail tokens', async () => {
  const org = '4f4ed6ec-9e58-4ac1-93f4-cf73e428e60c';
  const invitation = '3891176e-7d0b-4fb7-b181-dce839e19ff3';
  for (const accepted of [false, true]) {
    let acknowledged = false;
    let sent = false;
    const handle = createHandler({
      url: 'http://127.0.0.1:9999',
      publicKey: 'sb_publishable_test',
      origins: [origin],
      mail: { apiKey: 'test-sending-key', from: 'TeamFlow <test@example.test>' },
      fetch: (async (input: string | URL | Request, init?: RequestInit) => {
        const u = new URL(String(input));
        const payload = JSON.parse(String(init?.body));
        if (u.hostname === 'api.resend.com') {
          sent = true;
          equal(new Headers(init?.headers).get('Authorization'), 'Bearer test-sending-key');
          equal(new Headers(init?.headers).get('Idempotency-Key'), 'teamflow-invitation/job-1');
          return Response.json({}, { status: accepted ? 200 : 503 });
        }
        const r = payload.request;
        if (r.path === `/organizations/${org}/invitations`) {
          return Response.json({
            status: 201,
            body: { id: invitation, deliveryStatus: 'PENDING' },
          });
        }
        if (r.method === 'GET') {
          return Response.json({
            status: 200,
            body: {
              id: 'job-1',
              recipient: user.email,
              token: 'private-invite-token',
              status: 'PENDING',
            },
          });
        }
        acknowledged = true;
        return Response.json({ status: 204, body: null });
      }) as typeof fetch,
    });
    const response = await handle(
      new Request('http://local/api/v1/organizations/' + org + '/invitations', {
        method: 'POST',
        headers: {
          Origin: origin,
          'Content-Type': 'application/json',
          'X-TeamFlow-Request': 'TeamFlow',
          Authorization: 'Bearer caller-token',
        },
        body: JSON.stringify({ email: user.email, role: 'MEMBER' }),
      }),
    );
    equal(response.status, 201);
    const body = await response.json();
    equal(body.deliveryStatus, accepted ? 'SENT' : 'PENDING');
    equal(sent, true);
    equal(acknowledged, accepted);
    equal(JSON.stringify(body).includes('private-invite-token'), false);
    const hidden = await handle(
      new Request('http://local/api/v1/organizations/' + org + '/email-jobs/' + invitation, {
        headers: { Authorization: 'Bearer caller-token' },
      }),
    );
    equal(hidden.status, 404);
  }
});
