// Шаг сборки «Ensure required permissions…» — прямо из файла сборки, на
// шаблоне манифеста Flutter: какой фоновой службой живёт касса и приложение гостя.
const assert = require("assert");
const fs = require("fs");
const os = require("os");
const path = require("path");
const { execFileSync } = require("child_process");

const yml = fs.readFileSync(path.join(__dirname, "../.github/workflows/saas-on-demand-build.yml"), "utf8");
const step = yml.split("- name: Ensure required permissions and manifest entries")[1].split("\n      - name:")[0];
const run = step.split("run: |\n")[1].split("\n").map((l) => l.replace(/^ {10}/, "")).join("\n");
const TEMPLATE = `<manifest xmlns:android="http://schemas.android.com/apk/res/android">
    <application
        android:label="app"
        android:name="\${applicationName}"
        android:icon="@mipmap/ic_launcher">
        <activity
            android:name=".MainActivity"
            android:exported="true">
        </activity>
    </application>
</manifest>
`;

function manifestOf(app) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "zal-man-"));
  const file = path.join(dir, "android/app/src/main/AndroidManifest.xml");
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, TEMPLATE);
  const sh = run.replace(/\$\{\{ matrix\.app \}\}/g, app);
  assert.ok(!sh.includes("${{"), "все подстановки шага известны тесту");
  execFileSync("bash", ["-e", "-c", sh], { cwd: dir, env: { ...process.env, APP_LABEL: app === "pos" ? "" : "Кафе", DEFAULT_LABEL: "ZalPOS" }, stdio: ["ignore", "ignore", "pipe"] });
  execFileSync("python3", ["-c", "import sys, xml.dom.minidom as m; m.parse(sys.argv[1])", file]); // разбирается как XML
  const xml = fs.readFileSync(file, "utf8");
  fs.rmSync(dir, { recursive: true, force: true });
  return { type: /foregroundServiceType="([^"]*)"/.exec(xml)[1], perms: [...xml.matchAll(/uses-permission android:name="android\.permission\.(\w+)"/g)].map((m) => m[1]) };
}

const has = (m, ...p) => p.forEach((x) => assert.equal(m.perms.filter((y) => y === x).length, 1, x));
const pos = manifestOf("pos");
// Без лимита 6 часов в сутки; Android требует к этому типу разрешение и хотя бы одно из CHANGE_*.
assert.equal(pos.type, "connectedDevice");
has(pos, "FOREGROUND_SERVICE", "FOREGROUND_SERVICE_CONNECTED_DEVICE", "CHANGE_NETWORK_STATE", "CHANGE_WIFI_STATE", "WAKE_LOCK", "RECEIVE_BOOT_COMPLETED");
assert.ok(!pos.perms.includes("FOREGROUND_SERVICE_DATA_SYNC"));

const guest = manifestOf("kolibri");
assert.equal(guest.type, "dataSync");
has(guest, "FOREGROUND_SERVICE", "FOREGROUND_SERVICE_DATA_SYNC");
assert.ok(!guest.perms.includes("FOREGROUND_SERVICE_CONNECTED_DEVICE"));
console.log("android-manifest: касса и приложение гостя — ок");
