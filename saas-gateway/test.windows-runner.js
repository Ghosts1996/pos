// Правка окна Windows-кассы (.github/scripts/patch-windows-runner.js): на
// шаблоне Flutter — весь экран, смена разрешения, одна касса на компьютер.
const assert = require("assert");
const fs = require("fs");
const os = require("os");
const path = require("path");
const { execFileSync } = require("child_process");

const script = path.join(__dirname, "../.github/scripts/patch-windows-runner.js");
const WINDOW = `#include "flutter_window.h"
#include "flutter/generated_plugin_registrant.h"
bool FlutterWindow::OnCreate() {
  RegisterPlugins(flutter_controller_->engine());
  return true;
}
LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message, WPARAM const wparam, LPARAM const lparam) noexcept {
  switch (message) {
    case WM_FONTCHANGE:
      break;
  }
  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
`;
const MAIN = `#include <windows.h>
int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  if (!window.Create(L"ZalPOS", origin, size)) {
    return EXIT_FAILURE;
  }
}
`;
function run(win, main) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "winrun-"));
  const r = path.join(dir, "windows/runner");
  fs.mkdirSync(r, { recursive: true });
  fs.writeFileSync(path.join(r, "flutter_window.cpp"), win);
  fs.writeFileSync(path.join(r, "main.cpp"), main);
  const go = () => execFileSync(process.execPath, [script], { cwd: dir, encoding: "utf8" });
  const log = go();
  const read = () => [fs.readFileSync(path.join(r, "flutter_window.cpp"), "utf8"), fs.readFileSync(path.join(r, "main.cpp"), "utf8")];
  const first = read();
  go(); // повторный запуск ничего не дублирует
  assert.deepEqual(read(), first);
  fs.rmSync(dir, { recursive: true, force: true });
  return { log, w: first[0], m: first[1] };
}

const ok = run(WINDOW, MAIN);
assert(!ok.log.includes("::warning::"), ok.log);
assert(ok.w.includes('"zalpos/window"'));
assert(ok.w.indexOf("WM_DISPLAYCHANGE") < ok.w.indexOf("switch (message)"), "смена разрешения — до общего разбора");
assert(ok.m.includes('CreateMutexW(nullptr, TRUE, L"Local\\\\ZalPOS.Kassa")'), "косая черта в имени — ровно экранированная");
assert(ok.m.includes('FindWindowW(L"FLUTTER_RUNNER_WIN32_WINDOW", L"ZalPOS")'), "окно ищем по его настоящему заголовку");
assert(ok.m.includes("IsHungAppWindow"), "зависшая касса не мешает запустить новую");
const count = (s, c) => s.split(c).length - 1;
for (const s of [ok.w, ok.m]) assert.equal(count(s, "{"), count(s, "}"), "скобки сходятся");

// Шаблон Flutter сменился — предупреждение, а не сломанная сборка.
const odd = run(WINDOW.replace("case WM_FONTCHANGE:", "case WM_OTHER:"), MAIN.replace("wWinMain", "newMain"));
assert.equal(count(odd.log, "::warning::"), 2, odd.log);
assert(!odd.m.includes("CreateMutexW"));
console.log("windows-runner: ok");
