// Native PostgreSQL contract/security tests. Never accepts a hosted database URL.
const fs = require("node:fs");
const path = require("node:path");
const { execFileSync, spawn } = require("node:child_process");
const assert = require("node:assert/strict");
const { randomUUID } = require("node:crypto");
const root = path.resolve(__dirname, "..");
const bin =
  process.env.TEAMFLOW_TEST_PG_BIN ||
  path.join(root, ".tools/native/postgresql/pgsql/bin");
const config = Object.fromEntries(
  (fs.existsSync(path.join(root, ".env"))
    ? fs.readFileSync(path.join(root, ".env"), "utf8")
    : ""
  )
    .split(/\r?\n/)
    .filter((x) => /^[A-Z_]+=/.test(x))
    .map((x) => {
      const n = x.indexOf("=");
      return [x.slice(0, n), x.slice(n + 1)];
    }),
);
config.DATABASE_PASSWORD =
  process.env.TEAMFLOW_TEST_DATABASE_PASSWORD || config.DATABASE_PASSWORD;
config.DATABASE_USER =
  process.env.TEAMFLOW_TEST_DATABASE_USER || config.DATABASE_USER;
if (!config.DATABASE_PASSWORD)
  throw new Error("Local test PostgreSQL credentials are required.");
const executable = (name) =>
  path.join(bin, name + (process.platform === "win32" ? ".exe" : ""));
const database = "teamflow_test_edge_" + randomUUID().replaceAll("-", "");
const env = {
  ...process.env,
  PGPASSWORD: config.DATABASE_PASSWORD,
  PGOPTIONS: "-c client_min_messages=warning",
};
const connection = [
  "-h",
  "127.0.0.1",
  "-p",
  "5432",
  "-U",
  config.DATABASE_USER || "teamflow",
];
const sql = (text) =>
  execFileSync(
    executable("psql"),
    [...connection, "-d", database, "-X", "-qAt", "-v", "ON_ERROR_STOP=1"],
    { input: text, env, encoding: "utf8", maxBuffer: 8 * 1024 * 1024 },
  ).trim();
const quote = (x) => "'" + String(x).replaceAll("'", "''") + "'";
let created = false;
const roles = [];
let checks = 0;
function check(value, expected, message) {
  assert.deepEqual(value, expected, message);
  checks++;
}
function claims(person) {
  return JSON.stringify({
    sub: person.subject,
    session_id: person.session,
    role: "authenticated",
    exp: Math.floor(Date.now() / 1000) + 3600,
    aud: "authenticated",
  });
}
function statement(person, method, url, body = {}) {
  const u = new URL(url, "http://local");
  const req = {
    method,
    path: u.pathname,
    query: Object.fromEntries(u.searchParams),
    body,
  };
  return `BEGIN; SET LOCAL ROLE authenticated; SELECT set_config('request.jwt.claims',${quote(claims(person))},true); SELECT public.teamflow_api(${quote(JSON.stringify(req))}::jsonb); COMMIT;`;
}
function api(person, method, url, body = {}) {
  const output = sql(statement(person, method, url, body)).split("\n");
  return JSON.parse(
    output.find((x) => x.startsWith('{"body"')) ||
      output.findLast((x) => x.startsWith("{")),
  );
}
function person() {
  const p = {
    subject: randomUUID(),
    session: randomUUID(),
    email: randomUUID() + "@example.test",
  };
  sql(
    `INSERT INTO auth.users(id,email,email_confirmed_at,raw_user_meta_data) VALUES(${quote(p.subject)},${quote(p.email)},now(),'{"name":"Migration test","role":"OWNER"}'); INSERT INTO auth.sessions VALUES(${quote(p.session)},${quote(p.subject)},NULL);`,
  );
  const me = api(p, "GET", "/auth/me");
  check(me.status, 200, "profile");
  p.id = me.body.id;
  return p;
}
function join(owner, org, p, role) {
  const i = api(owner, "POST", `/organizations/${org}/invitations`, {
    email: p.email,
    role,
  });
  check(i.status, 201, "invite");
  const token = sql(
    `SELECT token FROM teamflow_rpc.email_outbox WHERE invitation_id=${quote(i.body.id)}`,
  );
  check(
    api(p, "POST", "/invitations/respond", { token, accept: true }).status,
    200,
    "accept",
  );
  return token;
}
function project(p, org, visibility = "ORGANIZATION", key = "TT") {
  const r = api(p, "POST", `/organizations/${org}/projects`, {
    name: "Migration project",
    projectKey: key,
    description: "",
    status: "ACTIVE",
    visibility,
    priority: "HIGH",
  });
  check(r.status, 201, "create project");
  return r.body;
}
const taskInput = {
  title: "Task",
  description: "Persisted",
  status: "TODO",
  priority: "HIGH",
};
async function main() {
  try {
    execFileSync(executable("createdb"), [...connection, database], {
      env,
      stdio: "pipe",
    });
    created = true;
    for (const role of ["anon", "authenticated", "service_role"]) {
      if (sql(`SELECT 1 FROM pg_roles WHERE rolname=${quote(role)}`) !== "1") {
        sql(`CREATE ROLE ${role} NOLOGIN;`);
        roles.push(role);
      }
    }
    const read = (f) => fs.readFileSync(path.join(root, f), "utf8");
    sql(read("supabase/baseline.sql"));
    sql(
      `CREATE SCHEMA auth; CREATE TABLE auth.users(id uuid PRIMARY KEY,email text,email_confirmed_at timestamptz,deleted_at timestamptz,banned_until timestamptz,is_anonymous boolean DEFAULT false,raw_user_meta_data jsonb DEFAULT '{}'); CREATE TABLE auth.sessions(id uuid PRIMARY KEY,user_id uuid,not_after timestamptz); CREATE FUNCTION auth.jwt() RETURNS jsonb LANGUAGE sql STABLE AS $$ SELECT coalesce(nullif(current_setting('request.jwt.claims',true),''),'{}')::jsonb $$; CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT (auth.jwt()->>'sub')::uuid $$;`,
    );
    for (const file of fs
      .readdirSync(path.join(root, "supabase/migrations"))
      .filter((x) => x.endsWith(".sql"))
      .sort())
      sql(read("supabase/migrations/" + file));
    const owner = person(),
      stranger = person(),
      member = person(),
      viewer = person();
    const org = api(owner, "POST", "/organizations", {
      name: "Workspace",
      description: "",
    }).body.id;
    check(
      api(stranger, "GET", `/organizations/${org}`).status,
      403,
      "tenant read",
    );
    check(
      api(stranger, "PATCH", `/organizations/${org}`, {
        name: "stolen",
        description: "",
      }).status,
      403,
      "tenant write",
    );
    check(
      api(owner, "DELETE", `/organizations/${org}/members/${owner.id}`).status,
      409,
      "final owner",
    );
    join(owner, org, member, "MEMBER");
    const used = join(owner, org, viewer, "VIEWER");
    const queued = api(owner, "POST", `/organizations/${org}/invitations`, {
      email: randomUUID() + "@example.test",
      role: "MEMBER",
    });
    check(
      api(owner, "GET", `/organizations/${org}/email-jobs/${queued.body.id}`)
        .body.token.length,
      64,
      "queued invitation token",
    );
    check(
      api(stranger, "GET", `/organizations/${org}/email-jobs/${queued.body.id}`)
        .status,
      403,
      "mail tenant isolation",
    );
    check(
      api(member, "GET", `/organizations/${org}/email-jobs/${queued.body.id}`)
        .status,
      403,
      "mail manager permission",
    );
    check(
      api(owner, "POST", `/organizations/${org}/email-jobs/${queued.body.id}`)
        .status,
      204,
      "delivery acknowledged",
    );
    check(
      sql(
        `SELECT token FROM teamflow_rpc.email_outbox WHERE invitation_id=${quote(queued.body.id)}`,
      ),
      "",
      "delivered token scrubbed",
    );
    check(
      api(viewer, "POST", "/invitations/respond", { token: used, accept: true })
        .status,
      400,
      "single use invitation",
    );
    check(
      api(viewer, "POST", `/organizations/${org}/projects`, {
        name: "Bad",
        projectKey: "BAD",
        description: "",
        status: "ACTIVE",
        visibility: "ORGANIZATION",
        priority: "LOW",
      }).status,
      403,
      "viewer project write",
    );
    const privateProject = project(owner, org, "PRIVATE", "PR");
    const publicProject = project(owner, org, "ORGANIZATION", "PU");
    const base = `/organizations/${org}/projects/${privateProject.id}`;
    check(api(member, "GET", base).status, 404, "private project");
    check(
      api(member, "GET", `/organizations/${org}/projects`).body.total,
      1,
      "private filtered list",
    );
    check(
      api(
        member,
        "POST",
        `/organizations/${org}/projects/${publicProject.id}/tasks`,
        taskInput,
      ).status,
      403,
      "no project contribution permission",
    );
    check(
      api(owner, "POST", base + "/members", {
        userId: member.id,
        role: "CONTRIBUTOR",
      }).status,
      204,
      "project membership",
    );
    check(
      api(owner, "POST", base + "/members", {
        userId: viewer.id,
        role: "PROJECT_MANAGER",
      }).status,
      204,
      "viewer project role",
    );
    check(
      api(viewer, "POST", base + "/tasks", taskInput).status,
      403,
      "viewer ceiling",
    );
    const task = api(member, "POST", base + "/tasks", {
      ...taskInput,
      assigneeId: member.id,
    });
    check(task.status, 201, "contributor task create");
    check(task.body.identifier, "PR-1", "identifier");
    check(task.body.organizationId, org, "API camel fields");
    check(
      api(
        owner,
        "GET",
        `/organizations/${org}/projects/${publicProject.id}/tasks/${task.body.id}`,
      ).status,
      404,
      "mixed parent",
    );
    check(
      api(owner, "PATCH", base + "/tasks/" + task.body.id, {
        ...taskInput,
        version: 999,
      }).status,
      409,
      "stale task",
    );
    const moved = api(
      member,
      "PATCH",
      base + "/tasks/" + task.body.id + "/move",
      { status: "DONE", version: 0 },
    );
    check(moved.status, 200, "move");
    check(moved.body.version, 1, "version increment");
    check(moved.body.completedAt !== null, true, "completion date");
    const comment = api(
      member,
      "POST",
      base + "/tasks/" + task.body.id + "/comments",
      { body: "Comment" },
    );
    check(comment.status, 201, "comment create");
    check(
      api(
        owner,
        "PATCH",
        base + "/tasks/" + task.body.id + "/comments/" + comment.body.id,
        { body: "Not author" },
      ).status,
      403,
      "comment authorship",
    );
    check(
      api(
        owner,
        "DELETE",
        base + "/tasks/" + task.body.id + "/comments/" + comment.body.id,
      ).status,
      204,
      "admin comment remove",
    );
    check(
      api(member, "GET", base + "/dashboard").body.stats.completedTasks,
      1,
      "dashboard",
    );
    check(
      api(member, "GET", `/organizations/${org}/audit`).status,
      403,
      "audit permission",
    );
    check(
      api(owner, "GET", `/organizations/${org}/audit`).body.total > 0,
      true,
      "audits persist",
    );
    check(
      api(member, "GET", base + "/activity").body.total > 0,
      true,
      "activity",
    );
    check(
      api(member, "GET", `/organizations/${org}/notifications`).status,
      200,
      "notifications",
    );
    check(
      api(member, "PATCH", `/organizations/${org}/notifications/read-all`)
        .status,
      204,
      "read notifications",
    );
    const second = api(member, "POST", base + "/tasks", {
      ...taskInput,
      title: "Second",
      assigneeId: member.id,
    }).body;
    const third = api(member, "POST", base + "/tasks", {
      ...taskInput,
      title: "Third",
    }).body;
    check(
      api(member, "PATCH", base + "/tasks/" + third.id + "/move", {
        status: "TODO",
        beforeId: second.id,
        version: 0,
      }).status,
      200,
      "reorder column",
    );
    check(
      api(member, "GET", base + "/tasks?status=TODO&size=1").body.items[0].id,
      third.id,
      "board order",
    );
    check(
      api(member, "GET", base + "/tasks/" + second.id).body.version,
      1,
      "shifted card version",
    );
    check(
      api(member, "GET", base + "/tasks?search=Second").body.total,
      1,
      "search",
    );
    check(
      api(member, "GET", base + "/tasks?priority=INVALID").status,
      400,
      "query enum validation",
    );
    check(
      api(member, "PATCH", base + "/tasks/" + second.id, {
        ...taskInput,
        title: "Updated",
        assigneeId: member.id,
        version: 1,
      }).status,
      200,
      "task edit",
    );
    check(
      api(member, "DELETE", base + "/tasks/" + second.id + "?version=2").status,
      204,
      "soft delete",
    );
    check(
      api(member, "GET", base + "/tasks/" + second.id).status,
      404,
      "deleted task hidden",
    );
    check(
      api(owner, "PATCH", base, {
        ...privateProject,
        name: "Renamed",
        projectKey: "CHANGED",
      }).status,
      400,
      "immutable project key",
    );
    check(
      api(owner, "PATCH", base, {
        name: "Renamed",
        projectKey: "PR",
        description: "Updated",
        status: "ACTIVE",
        priority: "MEDIUM",
        visibility: "PRIVATE",
      }).status,
      200,
      "project edit",
    );
    check(
      api(owner, "POST", base + "/tasks", {
        ...taskInput,
        assigneeId: viewer.id,
      }).status,
      400,
      "viewer assignee",
    );
    check(
      api(owner, "DELETE", base + "/members/" + member.id).status,
      204,
      "remove project member",
    );
    check(
      api(owner, "GET", base + "/tasks/" + task.body.id).body.assigneeId,
      null,
      "unassign removed member",
    );
    check(api(member, "GET", base).status, 404, "membership revocation");
    check(
      api(owner, "PATCH", `/organizations/${org}/members/${viewer.id}`, {
        role: "ADMIN",
      }).status,
      204,
      "org role change",
    );
    check(
      api(viewer, "PATCH", `/organizations/${org}/members/${owner.id}`, {
        role: "MEMBER",
      }).status,
      403,
      "admin cannot demote owner",
    );
    check(
      api(owner, "POST", `/organizations/${org}/transfer-ownership`, {
        userId: viewer.id,
      }).status,
      204,
      "ownership transfer",
    );
    check(
      api(owner, "GET", `/organizations/${org}`).body.role,
      "ADMIN",
      "former owner role",
    );
    check(
      api(
        owner,
        "POST",
        `/organizations/${org}/projects/${publicProject.id}/archive`,
      ).status,
      204,
      "archive",
    );
    check(
      api(
        owner,
        "POST",
        `/organizations/${org}/projects/${publicProject.id}/tasks`,
        taskInput,
      ).status,
      409,
      "archived write",
    );
    const personal = api(stranger, "POST", "/organizations/default");
    check(personal.status, 200, "default workspace");
    check(
      api(stranger, "POST", "/organizations/default").body.id,
      personal.body.id,
      "default idempotent",
    );
    check(
      sql("SELECT has_schema_privilege('authenticated','teamflow','USAGE')"),
      "f",
      "private schema",
    );
    check(
      sql(
        "SELECT has_function_privilege('anon','public.teamflow_api(jsonb)','EXECUTE')",
      ),
      "f",
      "anon RPC",
    );
    check(
      sql(
        "SELECT has_function_privilege('authenticated','teamflow_rpc.actor()','EXECUTE')",
      ),
      "f",
      "internal helper access",
    );
    check(
      sql(
        "SELECT has_table_privilege('authenticated','teamflow_rpc.email_outbox','SELECT')",
      ),
      "f",
      "mail tokens private",
    );
    // Concurrent calls use separate connections and transactions, as the hosted Data API does.
    const createdTasks = await Promise.all(
      Array.from(
        { length: 8 },
        (_, i) =>
          new Promise((resolve, reject) => {
            const child = spawn(
              executable("psql"),
              [
                ...connection,
                "-d",
                database,
                "-X",
                "-qAt",
                "-v",
                "ON_ERROR_STOP=1",
              ],
              { env },
            );
            let out = "",
              err = "";
            child.stdout.on("data", (b) => (out += b));
            child.stderr.on("data", (b) => (err += b));
            child.on("error", reject);
            child.on("close", (code) => {
              if (code) reject(new Error(err));
              else
                resolve(
                  JSON.parse(
                    out
                      .trim()
                      .split("\n")
                      .findLast((x) => x.startsWith("{")),
                  ),
                );
            });
            child.stdin.end(
              statement(owner, "POST", base + "/tasks", {
                ...taskInput,
                title: "Concurrent " + i,
              }),
            );
          }),
      ),
    );
    check(
      createdTasks.every((r) => r.status === 201),
      true,
      "concurrent task creation",
    );
    check(
      new Set(createdTasks.map((r) => r.body.taskNumber)).size,
      8,
      "unique concurrent task identifiers",
    );
    // Run the new HTTP/Auth handler with a controlled provider and the REAL migrated database.
    // No Spring Boot process participates in these calls.
    const { createHandler } = await import(
      require("node:url").pathToFileURL(
        path.join(root, "supabase/functions/teamflow-api/app.ts"),
      ).href
    );
    const httpUser = person();
    const handle = createHandler({
      url: "http://127.0.0.1:9999",
      publicKey: "sb_publishable_fixture",
      origins: ["http://localhost:5173"],
      fetch: async (input, init) => {
        const u = new URL(String(input)),
          payload = init.body ? JSON.parse(init.body) : {};
        if (u.pathname === "/auth/v1/token")
          return Response.json({
            access_token: "fixture-access",
            refresh_token: "fixture-refresh",
          });
        if (u.pathname === "/auth/v1/user")
          return Response.json({
            id: httpUser.subject,
            email: httpUser.email,
            email_confirmed_at: "2026-12-01T00:00:00Z",
          });
        if (u.pathname === "/rest/v1/rpc/teamflow_api") {
          assert.equal(
            new Headers(init.headers).get("Authorization"),
            "Bearer fixture-access",
          );
          const r = payload.request;
          return Response.json(
            api(
              httpUser,
              r.method,
              r.path + "?" + new URLSearchParams(r.query),
              r.body,
            ),
          );
        }
        throw new Error("Unexpected fixture URL");
      },
    });
    const http = async (method, url, body, extra = {}) => {
      const response = await handle(
        new Request("http://local/functions/v1/teamflow-api" + url, {
          method,
          headers: {
            Origin: "http://localhost:5173",
            "Content-Type": "application/json",
            "X-TeamFlow-Request": "TeamFlow",
            Authorization: "Bearer fixture-access",
            ...extra,
          },
          ...(body === undefined ? {} : { body: JSON.stringify(body) }),
        }),
      );
      return {
        status: response.status,
        body: [202, 204].includes(response.status)
          ? null
          : await response.json(),
        cookies: response.headers.getSetCookie(),
      };
    };
    const login = await http("POST", "/auth/login", {
      email: httpUser.email,
      password: "test-password-123",
    });
    check(login.status, 200, "HTTP sign-in");
    check(login.body.user.id, httpUser.id, "HTTP identity mapping");
    check(
      login.cookies.some(
        (c) =>
          c.startsWith("tf_refresh=fixture-refresh;") && c.includes("HttpOnly"),
      ),
      true,
      "HTTP refresh cookie",
    );
    const httpWorkspace = await http("POST", "/organizations/default");
    check(httpWorkspace.status, 200, "HTTP workspace provisioning");
    const httpOrg = "/organizations/" + httpWorkspace.body.id;
    const httpProject = await http("POST", httpOrg + "/projects", {
      name: "HTTP project",
      projectKey: "WEB",
      description: "",
      status: "ACTIVE",
      priority: "HIGH",
      visibility: "PRIVATE",
    });
    check(httpProject.status, 201, "HTTP create project");
    const httpTask = await http(
      "POST",
      httpOrg + "/projects/" + httpProject.body.id + "/tasks",
      taskInput,
    );
    check(httpTask.status, 201, "HTTP create task");
    check(
      (await http("GET", httpOrg + "/dashboard")).body.stats.totalTasks,
      1,
      "HTTP dashboard",
    );
    check(
      (await http("GET", `/organizations/${org}/projects`)).status,
      403,
      "HTTP tenant isolation",
    );
    check(
      (
        await http("POST", "/auth/refresh", undefined, {
          Cookie: "tf_refresh=fixture-refresh",
        })
      ).status,
      200,
      "HTTP session restore",
    );
    const optionalInput = {
      name: "Optional key demo",
      description: "",
      status: "ACTIVE",
      visibility: "PRIVATE",
      priority: "MEDIUM",
    };
    const automatic = api(
      owner,
      "POST",
      `/organizations/${org}/projects`,
      optionalInput,
    );
    check(automatic.status, 201, "omitted project key");
    check(
      /^[A-Z][A-Z0-9]{1,9}$/.test(automatic.body.projectKey),
      true,
      "generated key format",
    );
    const blank = api(owner, "POST", `/organizations/${org}/projects`, {
      ...optionalInput,
      projectKey: "   ",
    });
    check(blank.status, 201, "blank project key");
    check(
      blank.body.projectKey !== automatic.body.projectKey,
      true,
      "generated key collision",
    );
    const edited = api(
      owner,
      "PATCH",
      `/organizations/${org}/projects/${automatic.body.id}`,
      { ...optionalInput, name: "Renamed without a key" },
    );
    check(edited.status, 200, "edit without key");
    check(
      edited.body.projectKey,
      automatic.body.projectKey,
      "edit retains key",
    );
    const automaticTask = api(
      owner,
      "POST",
      `/organizations/${org}/projects/${automatic.body.id}/tasks`,
      taskInput,
    );
    check(
      automaticTask.body.identifier,
      automatic.body.projectKey + "-1",
      "generated task identifier",
    );
    check(
      api(owner, "POST", `/organizations/${org}/projects`, {
        ...optionalInput,
        projectKey: "bad-key",
      }).status,
      400,
      "invalid explicit key rejected",
    );
    check(
      api(owner, "POST", `/organizations/${org}/projects`, {
        ...optionalInput,
        name: "工作",
      }).body.projectKey,
      "PRJ",
      "non-ASCII name key fallback",
    );
    check(
      api(owner, "POST", `/organizations/${org}/projects`, {
        ...optionalInput,
        name: "2026 plan",
      }).body.projectKey.startsWith("P"),
      true,
      "numeric name key prefix",
    );
    const legacySubject = randomUUID(),
      legacySession = randomUUID(),
      legacyId = randomUUID(),
      legacyEmail = randomUUID() + "@example.test";
    sql(
      `INSERT INTO teamflow.users(id,email,name,password_hash) VALUES(${quote(legacyId)},${quote(legacyEmail)},'Existing account','old-hash'); INSERT INTO auth.users(id,email,email_confirmed_at) VALUES(${quote(legacySubject)},${quote(legacyEmail)},now()); INSERT INTO auth.sessions VALUES(${quote(legacySession)},${quote(legacySubject)},NULL)`,
    );
    check(
      api({ subject: legacySubject, session: legacySession }, "GET", "/auth/me")
        .body.id,
      legacyId,
      "legacy ID adoption",
    );
    check(
      sql(
        `SELECT password_hash IS NULL FROM teamflow.users WHERE id=${quote(legacyId)}`,
      ),
      "t",
      "legacy password removed",
    );
    sql(
      `UPDATE auth.users SET email_confirmed_at=NULL WHERE id=${quote(stranger.subject)}`,
    );
    check(api(stranger, "GET", "/auth/me").status, 401, "unconfirmed account");
    sql(
      `UPDATE auth.users SET email_confirmed_at=now() WHERE id=${quote(stranger.subject)}; UPDATE teamflow.users SET enabled=false WHERE id=${quote(stranger.id)}`,
    );
    check(api(stranger, "GET", "/auth/me").status, 401, "disabled app account");
    sql(
      `UPDATE auth.users SET banned_until=now()+interval '1 day' WHERE id=${quote(member.subject)}`,
    );
    check(api(member, "GET", base).status, 401, "ban invalidates JWT");
    sql(
      `UPDATE auth.users SET banned_until=NULL WHERE id=${quote(member.subject)}; DELETE FROM auth.sessions WHERE id=${quote(member.session)}`,
    );
    check(api(member, "GET", base).status, 401, "revoked session");
    console.log(
      JSON.stringify({
        checks,
        success: true,
        database: "disposable native PostgreSQL",
      }),
    );
  } finally {
    if (created && /^teamflow_test_edge_[a-f0-9]{32}$/.test(database))
      execFileSync(executable("dropdb"), [...connection, "--force", database], {
        env,
        stdio: "pipe",
      });
    for (const role of roles)
      execFileSync(
        executable("psql"),
        [
          ...connection,
          "-d",
          "postgres",
          "-X",
          "-q",
          "-c",
          `DROP ROLE ${role}`,
        ],
        { env, stdio: "pipe" },
      );
  }
}
main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
