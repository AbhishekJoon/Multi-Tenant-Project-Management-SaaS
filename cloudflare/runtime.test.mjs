import { test } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs/promises";
import { Miniflare } from "miniflare";

test("actual Workers runtime proxies health and cookies and refuses redirects", async () => {
  const script = await fs.readFile(
    new URL("./worker.mjs", import.meta.url),
    "utf8",
  );
  let redirect = false;
  let requests = 0;
  const mf = new Miniflare({
    modules: true,
    script,
    compatibilityDate: "2026-07-30",
    bindings: { RELEASE_SHA: "runtime-check" },
    outboundService: () => {
      requests++;
      if (redirect)
        return new Response(null, {
          status: 302,
          headers: { Location: "https://outside.example.test/" },
        });
      const headers = new Headers({ "Content-Type": "application/json" });
      headers.append(
        "Set-Cookie",
        "tf_refresh=test; Path=/api/v1/auth; HttpOnly; Secure; SameSite=Lax",
      );
      headers.append(
        "Set-Cookie",
        "tf_email_flow=; Path=/api/v1/auth; Max-Age=0",
      );
      return new Response('{"status":"UP"}', { headers });
    },
  });
  try {
    const health = await mf.dispatchFetch(
      "https://teamflow.abhishekjoon.com/api/v1/health",
    );
    assert.equal(health.status, 200);
    assert.deepEqual(await health.json(), { status: "UP" });
    assert.equal(health.headers.getSetCookie().length, 2);
    assert.equal(health.headers.get("Cache-Control"), "no-store");
    redirect = true;
    const blocked = await mf.dispatchFetch(
      "https://teamflow.abhishekjoon.com/api/v1/health",
    );
    assert.equal(blocked.status, 503);
    assert.equal(blocked.headers.has("Location"), false);
    assert.equal(requests, 2, "No redirected fetch is made");
  } finally {
    await mf.dispose();
  }
});
