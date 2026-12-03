import { test } from "node:test";
import assert from "node:assert/strict";
import { proxy } from "./worker.mjs";
const origin = "https://teamflow.abhishekjoon.com";
const env = {
  RELEASE_SHA: "test-release",
  ASSETS: { fetch: async () => new Response("SPA") },
};
test("proxy streams requests to the fixed backend and preserves separate auth cookies", async () => {
  const request = new Request(origin + "/api/v1/auth/callback?example=1", {
    method: "POST",
    headers: {
      Origin: origin,
      "X-TeamFlow-Request": "TeamFlow",
      Authorization: "Bearer caller",
      Cookie: "other_site=private; tf_signup_verifier=test",
      "X-Forwarded-For": "spoofed",
      "CF-Connecting-IP": "192.0.2.1",
    },
    body: '{"code":"test"}',
  });
  const response = await proxy(request, env, async (url, init) => {
    assert.equal(
      url.href,
      "https://wuysvrufsnwyivqegfab.supabase.co/functions/v1/teamflow-api/auth/callback?example=1",
    );
    assert.equal(init.headers.get("Authorization"), "Bearer caller");
    assert.equal(init.redirect, "manual");
    assert.equal(init.headers.get("Cookie"), "tf_signup_verifier=test");
    assert.equal(init.headers.get("X-Forwarded-For"), "192.0.2.1");
    assert.equal(await new Response(init.body).text(), '{"code":"test"}');
    const headers = new Headers({ "Content-Type": "application/json" });
    headers.append(
      "Set-Cookie",
      "tf_refresh=token; Secure; HttpOnly; SameSite=Lax; Path=/api/v1/auth",
    );
    headers.append(
      "Set-Cookie",
      "tf_email_flow=; Max-Age=0; Path=/api/v1/auth",
    );
    return new Response('{"ok":true}', { headers });
  });
  assert.equal(response.status, 200);
  assert.equal(response.headers.getSetCookie().length, 2);
  assert.equal(response.headers.get("Cache-Control"), "no-store");
  assert.equal(response.headers.get("X-TeamFlow-Release"), "test-release");
});
test("foreign and missing mutation origins are denied before contacting the backend", async () => {
  for (const headers of [{ Origin: "https://evil.example" }, {}]) {
    const response = await proxy(
      new Request(origin + "/api/v1/auth/refresh", { method: "POST", headers }),
      env,
      () => {
        throw Error("must not fetch");
      },
    );
    assert.equal(response.status, 403);
  }
});
test("API errors do not fall through to the SPA", async () => {
  const response = await proxy(new Request(origin + "/api/unknown"), env);
  assert.equal(response.status, 404);
  assert.match(response.headers.get("Content-Type"), /problem/);
});
test("non-API fallback uses the asset binding", async () => {
  assert.equal(
    await (
      await proxy(new Request(origin + "/org/example/dashboard"), env)
    ).text(),
    "SPA",
  );
});
