// Песочница служб (server-shield.sh): saas-gateway выпускает сертификаты через
// sudo — ни одно ограничение, которое включает NoNewPrivileges, ему ставить нельзя.
const assert = require("assert");
const fs = require("fs");
const os = require("os");
const path = require("path");
const { execFileSync } = require("child_process");
const src = fs.readFileSync(path.join(__dirname, "server-shield.sh"), "utf8");
const from = src.indexOf("sandboxed=()\n");
const to = src.indexOf("# ---------------------------------------------------------------- итог для сводки");
assert(from > 0 && to > from);
const dir = fs.mkdtempSync(path.join(os.tmpdir(), "sandbox-"));
function run(health) {
  // Подставные systemctl/curl/sleep, папка systemd — временная.
  const code = `set -u; QUICK=0; say() { echo "$*"; }; systemctl() { echo "$*" >> "${dir}/calls"; return 0; }; curl() { return ${health}; }; sleep() { :; }\n`
    + src.slice(from, to).replaceAll("/etc/systemd/system", dir) + '\necho "итог: ${sandboxed[*]:-}"';
  return execFileSync("bash", ["-c", code], { encoding: "utf8" });
}
const file = (n) => path.join(dir, `${n}.service.d/zalpos-sandbox.conf`);
let out = run(0);
assert(out.includes("итог: saas-gateway pii-gateway"), out);
const saas = fs.readFileSync(file("saas-gateway"), "utf8");
const IMPLIES = /^(NoNewPrivileges|SystemCall\w*|RestrictAddressFamilies|RestrictNamespaces|RestrictRealtime|RestrictSUIDSGID|PrivateDevices|ProtectKernel\w+|ProtectClock|ProtectHostname|MemoryDenyWriteExecute|DynamicUser|LockPersonality)=/m;
assert(!IMPLIES.test(saas), "saas-gateway потеряет sudo:\n" + saas);
assert(/^\[Service\]$/m.test(saas) && saas.includes("InaccessiblePaths=-/etc/pii-gateway.env"));
assert(/^NoNewPrivileges=yes$/m.test(fs.readFileSync(file("pii-gateway"), "utf8")));
// Повтор — без перезапусков.
fs.writeFileSync(path.join(dir, "calls"), "");
run(0);
assert(!fs.readFileSync(path.join(dir, "calls"), "utf8").includes("restart"));
// Служба не ответила — ограничения сняты, служба перезапущена.
fs.rmSync(file("saas-gateway")); fs.rmSync(file("pii-gateway"));
out = run(1);
assert(out.includes("ограничения сняты") && !fs.existsSync(file("saas-gateway")) && !fs.existsSync(file("pii-gateway")), out);
fs.rmSync(dir, { recursive: true, force: true });
console.log("server-sandbox: ok");
