const backend =
  "https://wuysvrufsnwyivqegfab.supabase.co/functions/v1/teamflow-api";
const authCookies = new Set([
  "tf_refresh",
  "tf_recovery",
  "tf_signup_verifier",
  "tf_recovery_verifier",
  "tf_email_flow",
]);

export async function proxy(request, env, upstream = fetch) {
  const url = new URL(request.url);
  const headers = new Headers({
    "Cache-Control": "no-store",
    "X-Content-Type-Options": "nosniff",
    "Referrer-Policy": "no-referrer",
    "X-TeamFlow-Release": env.RELEASE_SHA,
  });
  const problem = (status, detail) =>
    new Response(JSON.stringify({ status, detail }), {
      status,
      headers: new Headers([
        ...headers,
        ["Content-Type", "application/problem+json"],
      ]),
    });
  if (url.pathname !== "/api" && !url.pathname.startsWith("/api/"))
    return env.ASSETS.fetch(request);
  if (!url.pathname.startsWith("/api/v1/"))
    return problem(404, "Route not found");
  if (!["GET", "POST", "PATCH", "DELETE", "OPTIONS"].includes(request.method))
    return problem(405, "Method is not allowed");
  const origin = request.headers.get("Origin");
  if (
    (origin && origin !== url.origin) ||
    (!["GET", "OPTIONS"].includes(request.method) &&
      (!origin || request.headers.get("X-TeamFlow-Request") !== "TeamFlow"))
  )
    return problem(403, "Request origin and application header are required");
  const target = new URL(backend + url.pathname.slice("/api/v1".length));
  target.search = url.search;
  const forwarded = new Headers();
  for (const name of [
    "Authorization",
    "Content-Type",
    "Origin",
    "X-TeamFlow-Request",
    "Accept",
  ]) {
    const value = request.headers.get(name);
    if (value) forwarded.set(name, value);
  }
  const cookies = (request.headers.get("Cookie") || "")
    .split(";")
    .map((x) => x.trim())
    .filter((x) => authCookies.has(x.split("=")[0]));
  if (cookies.length) forwarded.set("Cookie", cookies.join("; "));
  // Replace caller-controlled forwarding headers with Cloudflare's client address.
  const client = request.headers.get("CF-Connecting-IP");
  if (client) forwarded.set("X-Forwarded-For", client);
  try {
    const response = await upstream(target, {
      method: request.method,
      headers: forwarded,
      body: request.body,
      // Workers supports follow/manual only. Never follow redirects with Auth headers.
      redirect: "manual",
      signal: AbortSignal.timeout(30000),
    });
    if (response.status >= 300 && response.status < 400) {
      await response.body?.cancel();
      throw new Error("Upstream redirect denied");
    }
    const result = new Response(response.body, response);
    for (const [name, value] of headers) result.headers.set(name, value);
    return result;
  } catch {
    const requestId = crypto.randomUUID();
    console.error(
      JSON.stringify({
        event: "api_proxy_failure",
        requestId,
        method: request.method,
        path: url.pathname,
      }),
    );
    headers.set("X-Request-ID", requestId);
    return problem(
      503,
      "The service is temporarily unavailable. Please try again.",
    );
  }
}
export default {
  fetch(request, env) {
    return proxy(request, env);
  },
};
