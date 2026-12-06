// Verify lfs-dev's Unix-socket lfs-bridge wiring in vm-boot.sh and lfs-dev.sh.
// Run: node tools/orbstack/vm-boot-bridge-test.mjs
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const tools = dirname(fileURLToPath(import.meta.url));
const vmBootPath = join(tools, "vm-boot.sh");
const lfsDevPath = join(tools, "lfs-dev.sh");
const work = mkdtempSync(join(tmpdir(), "vm-boot-bridge-"));

function runServices(env, runningPatterns = []) {
  const bin = join(work, "bin");
  mkdirSync(bin, { recursive: true });
  const log = join(work, "socat.log");
  writeFileSync(log, "");

  const pgrepStub = join(bin, "pgrep");
  writeFileSync(
    pgrepStub,
    `#!/bin/sh
pat="$2"
for running in ${runningPatterns.map((p) => JSON.stringify(p)).join(" ")}; do
  [ "$pat" = "$running" ] && exit 0
done
exit 1
`,
  );
  chmodSync(pgrepStub, 0o755);

  // `ip -4 addr show` prints nothing (no alias yet); `ip addr add` is logged with the socat lines.
  const ipStub = join(bin, "ip");
  writeFileSync(
    ipStub,
    `#!/bin/sh
[ "$1 $2" = "addr add" ] && printf 'ip %s\\n' "$*" >> ${JSON.stringify(log)}
exit 0
`,
  );
  chmodSync(ipStub, 0o755);

  const socatStub = join(bin, "socat");
  writeFileSync(
    socatStub,
    `#!/bin/sh
printf '%s\\n' "$*" >> ${JSON.stringify(log)}
`,
  );
  chmodSync(socatStub, 0o755);

  // Source only the function definitions from vm-boot.sh (stop before the `case "${1:-}"` dispatch).
  const vmBootSrc = readFileSync(vmBootPath, "utf8");
  const dispatchIdx = vmBootSrc.indexOf('\ncase "${1:-}" in');
  assert.notEqual(dispatchIdx, -1, "vm-boot.sh must contain case dispatch");
  const defs = join(work, "vm-boot-defs.sh");
  writeFileSync(defs, vmBootSrc.slice(0, dispatchIdx) + "\nservices\nwait\n");

  const res = spawnSync("bash", [defs], {
    env: { ...process.env, PATH: `${bin}:${process.env.PATH || "/usr/bin:/bin"}`, ...env },
    encoding: "utf8",
  });
  assert.equal(res.status, 0, `services() failed: ${res.stderr}`);
  return readFileSync(log, "utf8")
    .split("\n")
    .map((line) => line.trim())
    .filter(Boolean)
    .sort(); // the stubs run in the background, so their order is not defined
}

try {
  // 1. Both scripts pass bash syntax check.
  for (const script of [vmBootPath, lfsDevPath]) {
    const check = spawnSync("bash", ["-n", script], { encoding: "utf8" });
    assert.equal(check.status, 0, `bash -n ${script} failed: ${check.stderr}`);
  }

  // 2. When both PROXY_UNIX_SOCK and BRIDGE_UNIX_SOCK are set, services() starts both socat bridges.
  const started = runServices({
    SERVICE_FORWARDS: "",
    PROXY_PORT: "14390",
    PROXY_UNIX_SOCK: "/run/lfs-host/av-proxy.sock",
    BRIDGE_PORT: "47111",
    BRIDGE_UNIX_SOCK: "/run/lfs-host/lfs-bridge.sock",
  });
  assert.deepEqual(started, [
    "TCP-LISTEN:14390,bind=127.0.0.1,fork,reuseaddr UNIX-CONNECT:/run/lfs-host/av-proxy.sock",
    "TCP-LISTEN:47111,bind=127.0.0.1,fork,reuseaddr UNIX-CONNECT:/run/lfs-host/lfs-bridge.sock",
  ]);

  // 3. Idempotency: an already-running 47111 listener is not duplicated.
  const deduped = runServices(
    {
      SERVICE_FORWARDS: "",
      PROXY_PORT: "14390",
      PROXY_UNIX_SOCK: "/run/lfs-host/av-proxy.sock",
      BRIDGE_PORT: "47111",
      BRIDGE_UNIX_SOCK: "/run/lfs-host/lfs-bridge.sock",
    },
    ["socat TCP-LISTEN:47111,"],
  );
  assert.deepEqual(deduped, [
    "TCP-LISTEN:14390,bind=127.0.0.1,fork,reuseaddr UNIX-CONNECT:/run/lfs-host/av-proxy.sock",
  ]);

  // 4. Unset safety: lfs-orb (no BRIDGE_UNIX_SOCK) starts no 47111 socat.
  const orb = runServices({
    SERVICE_FORWARDS: "",
    PROXY_PORT: "",
    PROXY_UNIX_SOCK: "",
    BRIDGE_PORT: "47111",
    BRIDGE_UNIX_SOCK: "",
  });
  assert.deepEqual(orb, []);

  // 4b. PROXY_IP names the proxy address: lo gets it and socat listens there, so a rootless Docker build
  // (slirp4netns, host loopback off) reaches the proxy as it does at OrbStack's gateway address on lfs-orb.
  const aliased = runServices({
    SERVICE_FORWARDS: "",
    PROXY_IP: "0.250.250.254",
    PROXY_PORT: "14390",
    PROXY_UNIX_SOCK: "/run/lfs-host/av-proxy.sock",
    BRIDGE_PORT: "47111",
    BRIDGE_UNIX_SOCK: "",
  });
  assert.deepEqual(aliased, [
    "TCP-LISTEN:14390,bind=0.250.250.254,fork,reuseaddr UNIX-CONNECT:/run/lfs-host/av-proxy.sock",
    "ip addr add 0.250.250.254/32 dev lo",
  ]);

  // 5. lfs-dev.sh provisions the supervised host Unix-socket bridge unit and boot.env BRIDGE_UNIX_SOCK.
  const lfsDevSrc = readFileSync(lfsDevPath, "utf8");
  assert.match(lfsDevSrc, /\$\{name\}-bridge-sock\.service/, "lfs-dev.sh must install ${name}-bridge-sock.service");
  assert.match(
    lfsDevSrc,
    /UNIX-LISTEN:\$root\/host-run\/lfs-bridge\.sock,fork,unlink-early,mode=600 TCP:127\.0\.0\.1:\$bridge_port/,
    "lfs-dev.sh must bridge host-run/lfs-bridge.sock to 127.0.0.1:$bridge_port",
  );
  assert.match(lfsDevSrc, /^PROXY_IP=0\.250\.250\.254$/m, "lfs-dev.sh must give the proxy the address lfs-orb has");
  assert.match(lfsDevSrc, /--shim 0\.250\.250\.254:14390/, "lfs-dev.sh must write proxy.env with that address");
  assert.match(
    lfsDevSrc,
    /^BRIDGE_UNIX_SOCK=\/run\/lfs-host\/lfs-bridge\.sock$/m,
    "lfs-dev.sh must write BRIDGE_UNIX_SOCK=/run/lfs-host/lfs-bridge.sock into /etc/lfs-vm/boot.env",
  );

  console.log("vm-boot-bridge-test: PASS");
} finally {
  rmSync(work, { recursive: true, force: true });
}
