// Verify `lfs-dev.sh --refresh-tools <sha>`: it recopies the tools dir in place and reapplies the proxy
// in an existing container, and never creates, removes or restarts anything.
// Run: node tools/orbstack/lfs-dev-refresh-test.mjs
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const tools = dirname(fileURLToPath(import.meta.url));
const lfsDev = join(tools, "lfs-dev.sh");
const work = mkdtempSync(join(tmpdir(), "lfs-dev-refresh-"));
const sha = spawnSync("git", ["-C", tools, "rev-parse", "HEAD"], { encoding: "utf8" }).stdout.trim();

function refresh(args, { containerExists = true } = {}) {
  const root = join(work, "root");
  const bin = join(work, "bin");
  const log = join(work, "docker.log");
  mkdirSync(join(root, "opt/layerfs/tools"), { recursive: true });
  mkdirSync(bin, { recursive: true });
  writeFileSync(log, "");
  writeFileSync(join(root, "opt/layerfs/tools/vm-boot.sh"), "stale\n");
  // The docker stub records every call, drains stdin, and answers `container inspect`.
  writeFileSync(
    join(bin, "docker"),
    `#!/bin/sh
printf '%s\\n' "$*" | tr '\\n' ' ' >> ${JSON.stringify(log)}; echo >> ${JSON.stringify(log)}
[ "$1 $2" = "container inspect" ] && exit ${containerExists ? 0 : 1}
cat > /dev/null
exit 0
`,
  );
  chmodSync(join(bin, "docker"), 0o755);
  const res = spawnSync("bash", [lfsDev, ...args], {
    env: { ...process.env, PATH: `${bin}:${process.env.PATH}`, LFS_DEV_ROOT: root, LFS_DEV_VAULT: "shared" },
    encoding: "utf8",
  });
  return { res, root, calls: readFileSync(log, "utf8").split("\n").filter(Boolean) };
}

try {
  // 1. Refresh recopies the tools at the named SHA, in place (the container bind-mounts the directory).
  const dirInode = (root) => statSync(join(root, "opt/layerfs/tools")).ino;
  const first = refresh(["--refresh-tools", sha]);
  assert.equal(first.res.status, 0, `refresh failed: ${first.res.stderr}`);
  const ino = dirInode(first.root);
  const want = spawnSync("git", ["-C", tools, "show", `${sha}:tools/orbstack/vm-boot.sh`], { encoding: "utf8" }).stdout;
  assert.equal(readFileSync(join(first.root, "opt/layerfs/tools/vm-boot.sh"), "utf8"), want, "vm-boot.sh must come from the SHA");

  // 2. It reapplies the proxy address and runs vm-boot.sh apply in the container, and does nothing else.
  assert.ok(first.calls.some((c) => c.includes("-e PROXY_IP=0.250.250.254") && c.includes("-e PROXY_PORT=14390")), "proxy address not applied");
  for (const call of first.calls) {
    assert.match(call, /^(container inspect|exec) /, `refresh must only inspect or exec, got: ${call}`);
    assert.doesNotMatch(call, /\b(rm|run|create|stop|restart|kill|start)\b/, `forbidden docker call: ${call}`);
  }
  assert.ok(!existsSync(join(first.root, "vault-name")), "refresh must not rewrite VM data or unit files");

  // 3. Idempotent: a second run succeeds and keeps the same directory.
  const second = refresh(["--refresh-tools", sha]);
  assert.equal(second.res.status, 0, `second refresh failed: ${second.res.stderr}`);
  assert.equal(dirInode(second.root), ino, "tools directory must be refreshed in place");

  // 4. No container: refuse, change nothing.
  const none = refresh(["--refresh-tools", sha], { containerExists: false });
  assert.notEqual(none.res.status, 0, "refresh must fail without a container");
  assert.equal(readFileSync(join(none.root, "opt/layerfs/tools/vm-boot.sh"), "utf8"), "stale\n");

  // 5. An unknown SHA is refused before anything is copied.
  const bad = refresh(["--refresh-tools", "0".repeat(40)]);
  assert.notEqual(bad.res.status, 0, "unknown SHA must fail");
  assert.equal(readFileSync(join(bad.root, "opt/layerfs/tools/vm-boot.sh"), "utf8"), "stale\n");

  // 6. Image builds fetch Hex packages over HTTPS: a build container does not trust the broker CA that
  // re-signs proxied HTTPS, so the Hex hosts go direct, by exact name, like the npm registry (the firewall allows port 443).
  const env = spawnSync("sh", [join(tools, "lfs-proxy-env.sh"), "lfs-dev", "--vault", "shared"], { encoding: "utf8" });
  assert.equal(env.status, 0, env.stderr);
  const noProxy = env.stdout.match(/export NO_PROXY='([^']*)'/)[1].split(",");
  for (const host of ["builds.hex.pm", "repo.hex.pm"]) assert.ok(noProxy.includes(host), `NO_PROXY must list ${host} (Mix matches exactly)`);

  console.log("lfs-dev-refresh-test: PASS");
} finally {
  rmSync(work, { recursive: true, force: true });
}
