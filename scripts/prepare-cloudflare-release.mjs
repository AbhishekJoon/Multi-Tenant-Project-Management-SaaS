import fs from "node:fs";
import path from "node:path";
import crypto from "node:crypto";
import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";
const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
export function prepareRelease({ requireMain = true } = {}) {
  const git = (...args) =>
    execFileSync("git", args, { cwd: root, encoding: "utf8" }).trim();
  if (requireMain && !["main", ""].includes(git("branch", "--show-current")))
    throw Error(
      "Production artifacts must be built from main or a detached origin/main checkout.",
    );
  if (requireMain && git("status", "--porcelain"))
    throw Error("Production checkout must be clean.");
  const sha = git("rev-parse", "HEAD");
  if (requireMain && sha !== git("rev-parse", "origin/main"))
    throw Error("main must match origin/main.");
  const dir = path.join(root, "frontend/dist");
  const manifest = {};
  const files = {};
  const mime = {
    ".html": "text/html; charset=utf-8",
    ".js": "text/javascript; charset=utf-8",
    ".css": "text/css; charset=utf-8",
    ".svg": "image/svg+xml",
    ".png": "image/png",
    ".ico": "image/x-icon",
    ".woff2": "font/woff2",
  };
  function visit(current) {
    for (const entry of fs.readdirSync(current, { withFileTypes: true })) {
      const file = path.join(current, entry.name);
      if (entry.isSymbolicLink())
        throw Error("Symlinks are not allowed in the frontend artifact.");
      if (entry.isDirectory()) {
        visit(file);
        continue;
      }
      const name = "/" + path.relative(dir, file).replaceAll("\\", "/");
      if (/(^|\/)(\.|_headers|_redirects)|\.map$/.test(name))
        throw Error(
          "Unexpected private/config file in frontend build: " + name,
        );
      const bytes = fs.readFileSync(file);
      const hash = crypto
        .createHash("md5")
        .update(bytes)
        .update(path.extname(file))
        .digest("hex");
      manifest[name] = { hash, size: bytes.length };
      files[hash] = {
        path: file,
        mime: mime[path.extname(file)] || "application/octet-stream",
      };
    }
  }
  visit(dir);
  if (!manifest["/index.html"]) throw Error("Build the frontend first.");
  const metadata = JSON.parse(
    fs.readFileSync(path.join(root, "cloudflare/metadata.json"), "utf8"),
  );
  metadata.bindings.push({
    name: "RELEASE_SHA",
    type: "plain_text",
    text: sha,
  });
  const out = path.join(root, ".tools/cloudflare-release");
  fs.mkdirSync(out, { recursive: true });
  fs.writeFileSync(
    path.join(out, "release.json"),
    JSON.stringify({ sha, manifest, files, metadata }),
  );
  fs.copyFileSync(
    path.join(root, "cloudflare/worker.mjs"),
    path.join(out, "worker.mjs"),
  );
  return {
    sha,
    assetCount: Object.keys(manifest).length,
    totalBytes: Object.values(manifest).reduce((n, v) => n + v.size, 0),
  };
}
if (
  process.argv[1] &&
  path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)
)
  console.log(JSON.stringify(prepareRelease()));
