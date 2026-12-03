type Json = Record<string, unknown>;
type RpcResult = { status: number; body: unknown };
type Config = {
  url: string;
  publicKey: string;
  origins: string[];
  mail?: { apiKey: string; from: string };
  fetch?: typeof fetch;
};
class Problem extends Error {
  status: number;
  constructor(status: number, message: string) {
    super(message);
    this.status = status;
  }
}
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const cookieNames = [
  'tf_refresh',
  'tf_recovery',
  'tf_signup_verifier',
  'tf_recovery_verifier',
  'tf_email_flow',
];
const encoder = new TextEncoder();
function object(value: unknown): Json {
  if (!value || typeof value !== 'object' || Array.isArray(value)) {
    throw new Problem(400, 'Invalid request format');
  }
  return value as Json;
}
function text(body: Json, key: string, max: number, min = 1): string {
  const value = body[key];
  if (
    typeof value !== 'string' || value.length > max || value.length < min ||
    (min > 0 && !value.trim())
  ) throw new Problem(400, `Invalid ${key}`);
  return value;
}
function fields(body: Json, allowed: string[]) {
  if (Object.keys(body).some((key) => !allowed.includes(key))) {
    throw new Problem(400, 'Invalid request format');
  }
}
function email(body: Json) {
  const value = text(body, 'email', 254).trim();
  if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(value)) {
    throw new Problem(400, 'Enter a valid email address');
  }
  return value;
}
function base64url(bytes: Uint8Array) {
  return btoa(String.fromCharCode(...bytes)).replaceAll('+', '-').replaceAll('/', '_').replace(
    /=+$/,
    '',
  );
}
function verifier() {
  return base64url(crypto.getRandomValues(new Uint8Array(32)));
}
async function challenge(value: string) {
  return base64url(new Uint8Array(await crypto.subtle.digest('SHA-256', encoder.encode(value))));
}
function cookieValue(request: Request, name: string): string | undefined {
  const found = (request.headers.get('cookie') || '').split(';').map((s) => s.trim()).filter((s) =>
    s.startsWith(name + '=')
  );
  if (found.length !== 1) return undefined;
  return found[0].slice(name.length + 1);
}
async function jsonBody(request: Request): Promise<Json> {
  if (request.headers.get('content-type')?.split(';')[0].trim() !== 'application/json') {
    throw new Problem(415, 'Use JSON for this request');
  }
  // Bound actual streamed bytes too; Content-Length alone is not trustworthy.
  const reader = request.body?.getReader();
  if (!reader) return {};
  const chunks: Uint8Array[] = [];
  let size = 0;
  while (true) {
    const { done, value } = await reader.read();
    if (done) break;
    size += value.byteLength;
    if (size > 65536) {
      await reader.cancel();
      throw new Problem(413, 'Request is too large');
    }
    chunks.push(value);
  }
  const bytes = new Uint8Array(size);
  if (size === 0) return {};
  let offset = 0;
  for (const chunk of chunks) {
    bytes.set(chunk, offset);
    offset += chunk.length;
  }
  try {
    return object(JSON.parse(new TextDecoder().decode(bytes)));
  } catch (error) {
    if (error instanceof Problem) throw error;
    throw new Problem(400, 'Invalid request format');
  }
}

/** Same-origin BFF contract. Business data/permissions execute in Supabase PostgreSQL. */
export function createHandler(config: Config) {
  const upstream = config.fetch ?? fetch;
  const base = new URL(config.url);
  if (base.protocol !== 'https:' && !(base.protocol === 'http:' && base.hostname === '127.0.0.1')) {
    throw new Error('Invalid Supabase origin');
  }
  if (base.pathname !== '/' || base.search || base.hash || base.username || base.password) {
    throw new Error('Invalid Supabase origin');
  }
  // The built-in legacy anon key is server-side public configuration, never a service key.
  if (!config.publicKey || config.publicKey.startsWith('sb_secret_')) {
    throw new Error('A public API key is required');
  }
  if (config.publicKey.startsWith('eyJ')) {
    try {
      if (
        JSON.parse(atob(config.publicKey.split('.')[1].replaceAll('-', '+').replaceAll('_', '/')))
          .role !== 'anon'
      ) throw new Error();
    } catch {
      throw new Error('A public API key is required');
    }
  } else if (!config.publicKey.startsWith('sb_publishable_')) {
    throw new Error('A public API key is required');
  }
  for (const origin of config.origins) {
    const u = new URL(origin);
    if (
      u.origin !== origin ||
      (u.protocol !== 'https:' &&
        !['http://localhost:5173', 'http://127.0.0.1:5173'].includes(origin))
    ) throw new Error('Invalid application origin');
  }
  async function auth(path: string, method: string, body?: unknown, token?: string): Promise<Json> {
    let response: Response;
    try {
      response = await upstream(new URL('/auth/v1' + path, base), {
        method,
        headers: {
          apikey: config.publicKey,
          'Content-Type': 'application/json',
          ...(token ? { Authorization: `Bearer ${token}` } : {}),
        },
        ...(body === undefined ? {} : { body: JSON.stringify(body) }),
        signal: AbortSignal.timeout(10000),
        redirect: 'error',
      });
    } catch {
      throw new Problem(503, 'Sign-in service is temporarily unavailable. Please try again.');
    }
    if (!response.ok) {
      let detail: Json = {};
      try {
        detail = object(await response.json());
      } catch { /* sanitize non-JSON errors */ }
      if (response.status === 429) {
        throw new Problem(
          429,
          detail.error_code === 'over_email_send_rate_limit'
            ? 'Email sending limit reached. Please wait before requesting another email.'
            : 'Too many requests. Please wait before trying again.',
        );
      }
      if (response.status >= 500 || response.status === 404) {
        throw new Problem(503, 'Sign-in service is temporarily unavailable. Please try again.');
      }
      if (path.startsWith('/token') || path.startsWith('/user') || path.startsWith('/logout')) {
        throw new Problem(401, 'Authentication is required or has expired');
      }
      throw new Problem(
        400,
        'Could not complete this request. Check the details or request a new email link.',
      );
    }
    if (response.status === 204) return {};
    try {
      return object(await response.json());
    } catch {
      throw new Problem(503, 'Sign-in service is temporarily unavailable. Please try again.');
    }
  }
  async function rpc(
    token: string,
    method: string,
    path: string,
    body: Json = {},
    query: Json = {},
  ): Promise<RpcResult> {
    let response: Response;
    try {
      response = await upstream(new URL('/rest/v1/rpc/teamflow_api', base), {
        method: 'POST',
        headers: {
          apikey: config.publicKey,
          Authorization: `Bearer ${token}`,
          'Content-Type': 'application/json',
        },
        body: JSON.stringify({ request: { method, path, body, query } }),
        signal: AbortSignal.timeout(12000),
        redirect: 'error',
      });
    } catch {
      throw new Problem(503, 'Workspace service is temporarily unavailable. Please try again.');
    }
    if (!response.ok) {
      if ([401, 403].includes(response.status)) {
        throw new Problem(401, 'Authentication is required or has expired');
      }
      // Never return raw PostgREST SQL errors, relation names, or database details.
      throw new Problem(503, 'Workspace service is temporarily unavailable. Please try again.');
    }
    const result = await response.json() as RpcResult;
    if (![200, 201, 202, 204, 400, 401, 403, 404, 409, 429].includes(result.status)) {
      throw new Problem(503, 'Workspace service is temporarily unavailable. Please try again.');
    }
    return result;
  }
  async function profile(token: string): Promise<unknown> {
    const verified = await auth('/user', 'GET', undefined, token);
    if (!verified.email_confirmed_at || verified.is_anonymous || !UUID.test(String(verified.id))) {
      throw new Problem(401, 'A confirmed email is required');
    }
    // PostgREST verifies the JWT; the dispatcher checks current session, bans and app account state.
    const result = await rpc(token, 'GET', '/auth/me');
    if (result.status !== 200) {
      throw new Problem(result.status, String(object(result.body).detail ?? 'Sign-in failed'));
    }
    return result.body;
  }
  async function deliver(
    token: string,
    org: string,
    invitation: string,
    origin: string,
  ): Promise<string> {
    // Fetch a scoped job even without a sender configured, so permissions are always checked.
    const result = await rpc(token, 'GET', `/organizations/${org}/email-jobs/${invitation}`);
    if (result.status !== 200) {
      throw new Problem(
        result.status,
        String(object(result.body).detail ?? 'Invitation delivery failed'),
      );
    }
    const job = object(result.body);
    if (job.status === 'SENT') return 'SENT';
    if (!config.mail?.apiKey || !config.mail.from) return 'PENDING';
    const link = new URL('/accept-invitation', origin);
    link.searchParams.set('token', String(job.token));
    try {
      const sent = await upstream('https://api.resend.com/emails', {
        method: 'POST',
        headers: {
          Authorization: `Bearer ${config.mail.apiKey}`,
          'Content-Type': 'application/json',
          'Idempotency-Key': `teamflow-invitation/${job.id}`,
        },
        body: JSON.stringify({
          from: config.mail.from,
          to: [job.recipient],
          subject: 'Join your team on TeamFlow',
          text:
            `You have been invited to a TeamFlow workspace. Sign in with this email and open this link within seven days: ${link.href}`,
        }),
        redirect: 'error',
        signal: AbortSignal.timeout(10000),
      });
      if (!sent.ok) return 'PENDING';
      const acknowledged = await rpc(
        token,
        'POST',
        `/organizations/${org}/email-jobs/${invitation}`,
      );
      return acknowledged.status === 204 ? 'SENT' : 'PENDING';
    } catch {
      return 'PENDING';
    } // Retain queued delivery; never lose the invitation on a provider outage.
  }
  const recent = new Map<string, { start: number; count: number }>();
  return async function handle(request: Request): Promise<Response> {
    const requestId = crypto.randomUUID();
    const headers = new Headers({
      'Cache-Control': 'no-store',
      'X-Content-Type-Options': 'nosniff',
      'X-Request-ID': requestId,
      Vary: 'Origin',
    });
    const origin = request.headers.get('origin');
    if (origin && config.origins.includes(origin)) {
      headers.set('Access-Control-Allow-Origin', origin);
      headers.set('Access-Control-Allow-Credentials', 'true');
    }
    const secure = !origin || origin.startsWith('https://');
    function cookie(name: string, value: string, age: number) {
      headers.append(
        'Set-Cookie',
        `${name}=${value}; Path=/api/v1/auth; Max-Age=${age}; HttpOnly; SameSite=Lax${
          secure ? '; Secure' : ''
        }`,
      );
    }
    function clear() {
      for (const name of cookieNames) cookie(name, '', 0);
    }
    function send(body: unknown, status = 200) {
      headers.set('Content-Type', status >= 400 ? 'application/problem+json' : 'application/json');
      return new Response(
        [202, 204].includes(status)
          ? null
          : JSON.stringify(status >= 400 ? { ...object(body), status, requestId } : body),
        { status, headers },
      );
    }
    async function session(result: Json, status = 200) {
      const access = text(result, 'access_token', 12000);
      const refresh = text(result, 'refresh_token', 2000);
      const user = await profile(access);
      cookie('tf_refresh', refresh, 7 * 86400);
      return send({ accessToken: access, user }, status);
    }
    try {
      if (origin && !config.origins.includes(origin)) {
        throw new Problem(403, 'Request origin is not allowed');
      }
      if (request.method === 'OPTIONS') {
        if (!origin) throw new Problem(403, 'Request origin is required');
        headers.set('Access-Control-Allow-Methods', 'GET,POST,PATCH,DELETE,OPTIONS');
        headers.set(
          'Access-Control-Allow-Headers',
          'Authorization,Content-Type,X-TeamFlow-Request',
        );
        return new Response(null, { status: 204, headers });
      }
      const url = new URL(request.url);
      let path = url.pathname;
      if (path.startsWith('/functions/v1/teamflow-api')) {
        path = path.slice('/functions/v1/teamflow-api'.length);
      } else if (path.startsWith('/teamflow-api')) path = path.slice('/teamflow-api'.length);
      else if (path.startsWith('/api/v1')) path = path.slice('/api/v1'.length);
      else throw new Problem(404, 'Route not found');
      if (path === '/health' && request.method === 'GET') {
        return send({ status: 'UP', backend: 'supabase' });
      }
      if (!['GET', 'POST', 'PATCH', 'DELETE'].includes(request.method)) {
        throw new Problem(405, 'Method is not allowed');
      }
      if (
        request.method !== 'GET' &&
        (!origin || request.headers.get('X-TeamFlow-Request') !== 'TeamFlow')
      ) throw new Problem(403, 'Request origin and application header are required');
      const body = ['POST', 'PATCH'].includes(request.method) ? await jsonBody(request) : {};
      const token = request.headers.get('Authorization')?.match(/^Bearer ([^\s]{1,12000})$/)?.[1];
      if (path.startsWith('/auth/')) {
        if (request.method === 'POST') {
          // Best-effort per-isolate protection; Supabase Auth also enforces project-wide limits.
          const ip = request.headers.get('x-forwarded-for')?.split(',')[0] || 'unknown';
          const now = Date.now();
          if (recent.size > 4096) {
            for (const [key, value] of recent) if (now - value.start > 60000) recent.delete(key);
          }
          const count = recent.get(ip);
          if (count && now - count.start < 60000) {
            if (++count.count > 40) {
              throw new Problem(429, 'Too many requests. Please wait before trying again.');
            }
          } else recent.set(ip, { start: now, count: 1 });
        }
        if (path === '/auth/register' && request.method === 'POST') {
          fields(body, ['email', 'name', 'password']);
          const codeVerifier = verifier();
          const redirect = `${origin}/auth/callback?flow=signup`;
          const result = await auth('/signup?redirect_to=' + encodeURIComponent(redirect), 'POST', {
            email: email(body),
            password: text(body, 'password', 72, 12),
            data: { name: text(body, 'name', 100).trim() },
            code_challenge: await challenge(codeVerifier),
            code_challenge_method: 's256',
          });
          if (result.access_token) return await session(result, 201);
          cookie('tf_signup_verifier', codeVerifier, 3600);
          cookie('tf_email_flow', 'signup', 3600);
          return send({ confirmationRequired: true }, 201);
        }
        if (path === '/auth/login' && request.method === 'POST') {
          fields(body, ['email', 'password']);
          return await session(
            await auth('/token?grant_type=password', 'POST', {
              email: email(body),
              password: text(body, 'password', 72),
            }),
          );
        }
        if (path === '/auth/refresh' && request.method === 'POST') {
          fields(body, []);
          const refresh = cookieValue(request, 'tf_refresh');
          if (!refresh || refresh.length > 2000) {
            throw new Problem(401, 'Please sign in to continue');
          }
          return await session(
            await auth('/token?grant_type=refresh_token', 'POST', { refresh_token: refresh }),
          );
        }
        if (path === '/auth/logout' && request.method === 'POST') {
          fields(body, []);
          try {
            let access = token;
            const refresh = cookieValue(request, 'tf_refresh');
            if (!access && refresh && refresh.length <= 2000) {
              try {
                access = String(
                  (await auth('/token?grant_type=refresh_token', 'POST', {
                    refresh_token: refresh,
                  })).access_token || '',
                );
              } catch (error) {
                if (!(error instanceof Problem) || error.status !== 401) throw error;
              }
            }
            if (access) {
              try {
                await auth('/logout?scope=local', 'POST', undefined, access);
              } catch (error) {
                if (!(error instanceof Problem) || error.status !== 401) throw error;
              }
            }
          } finally {
            clear();
          }
          return send(null, 204);
        }
        if (
          ['/auth/forgot-password', '/auth/resend-confirmation', '/auth/resend-verification']
            .includes(path) && request.method === 'POST'
        ) {
          fields(body, path === '/auth/resend-verification' ? [] : ['email']);
          const recovery = path === '/auth/forgot-password';
          const flow = recovery ? 'recovery' : 'signup';
          let recipient: string;
          if (path === '/auth/resend-verification') {
            if (!token) throw new Problem(401, 'Please sign in to continue');
            recipient = String(object(await profile(token)).email);
          } else recipient = email(body);
          const codeVerifier = verifier();
          try {
            await auth(
              (recovery ? '/recover' : '/otp') + '?redirect_to=' +
                encodeURIComponent(`${origin}/auth/callback?flow=${flow}`),
              'POST',
              {
                email: recipient,
                code_challenge: await challenge(codeVerifier),
                code_challenge_method: 's256',
                ...(!recovery ? { create_user: false } : {}),
              },
            );
          } catch (error) {
            if (!(error instanceof Problem) || error.status !== 400) {
              throw error; /* avoid account enumeration */
            }
          }
          cookie('tf_' + flow + '_verifier', codeVerifier, 3600);
          cookie('tf_email_flow', flow, 3600);
          return send(null, path === '/auth/resend-verification' ? 204 : 202);
        }
        if (path === '/auth/callback' && request.method === 'POST') {
          fields(body, ['code', 'flow']);
          const code = text(body, 'code', 2000);
          let flow = body.flow ?? cookieValue(request, 'tf_email_flow');
          if (flow === undefined) {
            const signup = cookieValue(request, 'tf_signup_verifier');
            const recovery = cookieValue(request, 'tf_recovery_verifier');
            if (!!signup !== !!recovery) flow = signup ? 'signup' : 'recovery';
          }
          if (flow !== 'signup' && flow !== 'recovery') {
            throw new Problem(400, 'Request a new email link and open it in the same browser');
          }
          const codeVerifier = cookieValue(request, 'tf_' + flow + '_verifier');
          if (!codeVerifier || !/^[A-Za-z0-9_-]{43}$/.test(codeVerifier)) {
            throw new Problem(
              400,
              'Start a new email request in this browser before opening the link',
            );
          }
          const result = await auth('/token?grant_type=pkce', 'POST', {
            auth_code: code,
            code_verifier: codeVerifier,
          });
          if (flow === 'recovery') {
            const access = text(result, 'access_token', 12000);
            await profile(access);
            cookie('tf_recovery', access, 600);
            cookie('tf_recovery_verifier', '', 0);
            cookie('tf_email_flow', '', 0);
            return send({ recovery: true });
          }
          const response = await session(result);
          cookie('tf_signup_verifier', '', 0);
          cookie('tf_email_flow', '', 0);
          // Response construction copies Headers, so construct after all cookies are added.
          return new Response(response.body, { status: response.status, headers });
        }
        if (path === '/auth/me' && request.method === 'GET') {
          if (!token) throw new Problem(401, 'Please sign in to continue');
          return send(await profile(token));
        }
        if (path === '/auth/me' && request.method === 'PATCH') {
          fields(body, ['name']);
          if (!token) throw new Problem(401, 'Please sign in to continue');
          await profile(token);
          const name = text(body, 'name', 100).trim();
          await auth('/user', 'PUT', { data: { name } }, token);
          const result = await rpc(token, 'PATCH', '/auth/me', { name });
          return send(result.body, result.status);
        }
        if (
          (path === '/auth/reset-password' || path === '/auth/change-password') &&
          request.method === 'POST'
        ) {
          fields(
            body,
            path === '/auth/reset-password' ? ['password'] : ['currentPassword', 'password'],
          );
          const password = text(body, 'password', 72, 12);
          let access = cookieValue(request, 'tf_recovery');
          let temporary = false;
          if (path === '/auth/change-password') {
            if (!token) throw new Problem(401, 'Please sign in to continue');
            const current = object(await profile(token));
            const checked = await auth('/token?grant_type=password', 'POST', {
              email: current.email,
              password: text(body, 'currentPassword', 72),
            });
            access = text(checked, 'access_token', 12000);
            temporary = true;
            const checkedProfile = object(await profile(access));
            if (checkedProfile.id !== current.id) {
              throw new Problem(401, 'Authentication is required or has expired');
            }
          }
          if (!access) {
            throw new Problem(400, 'Open a new password reset link in this browser first');
          }
          try {
            await profile(access);
            await auth('/user', 'PUT', { password }, access);
            await auth('/logout?scope=global', 'POST', undefined, access);
          } finally {
            clear();
            if (temporary) {
              try {
                await auth('/logout?scope=local', 'POST', undefined, access);
              } catch { /* global logout may have revoked it */ }
            }
          }
          return send(null, 204);
        }
        throw new Problem(404, 'Route not found');
      }
      if (!token) throw new Problem(401, 'Please sign in to continue');
      // Raw queued mail tokens are internal and must never be returned by this HTTP API.
      if (path.includes('/email-jobs/')) throw new Problem(404, 'Route not found');
      const retryMail = path.match(
        /^\/organizations\/([0-9a-f-]{36})\/invitations\/([0-9a-f-]{36})\/send$/i,
      );
      if (retryMail && request.method === 'POST') {
        fields(body, []);
        return send({ deliveryStatus: await deliver(token, retryMail[1], retryMail[2], origin!) });
      }
      // The database derives the actor from this JWT; request bodies cannot impersonate users.
      const result = await rpc(
        token,
        request.method,
        path,
        body,
        Object.fromEntries(url.searchParams),
      );
      const newInvite = path.match(/^\/organizations\/([0-9a-f-]{36})\/invitations$/i);
      if (newInvite && request.method === 'POST' && result.status === 201) {
        const invitation = object(result.body);
        invitation.deliveryStatus = await deliver(
          token,
          newInvite[1],
          String(invitation.id),
          origin!,
        );
      }
      return send(result.body, result.status);
    } catch (error) {
      if (error instanceof Problem) return send({ detail: error.message }, error.status);
      // No request bodies, JWTs, provider bodies or private SQL details in logs/responses.
      console.error('TeamFlow request failed', requestId);
      return send(
        { detail: 'An unexpected error occurred. Contact support with the request ID.' },
        500,
      );
    }
  };
}
