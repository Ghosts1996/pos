// Касса на Windows: на весь экран без рамки (и обратно в окно) по команде
// из приложения — канал zalpos/window, метод setFullscreen(bool), см.
// lib/services/window_mode.dart.
//
// windows/ создаёт `flutter create` прямо в сборке, поэтому правим
// сгенерированный flutter_window.cpp. Не нашли нужные места (сменился
// шаблон Flutter) — предупреждаем и выходим без ошибки: касса просто
// откроется обычным окном, сборка не падает.
const fs = require('fs');

const file = 'windows/runner/flutter_window.cpp';
let src;
try {
  src = fs.readFileSync(file, 'utf8');
} catch (e) {
  console.log(`::warning::${file} не найден — режим «на весь экран» не добавлен`);
  process.exit(0);
}
if (src.includes('zalpos/window')) {
  console.log('Канал zalpos/window уже есть');
  process.exit(0);
}

const anchorInclude = '#include "flutter/generated_plugin_registrant.h"';
const anchorRegister = 'RegisterPlugins(flutter_controller_->engine());';
if (!src.includes(anchorInclude) || !src.includes(anchorRegister)) {
  console.log('::warning::шаблон flutter_window.cpp изменился — режим «на весь экран» не добавлен');
  process.exit(0);
}

const helpers = `${anchorInclude}

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <memory>
#include <variant>

namespace {

// Положение окна до перехода на весь экран — чтобы вернуть как было.
WINDOWPLACEMENT g_zal_placement = {sizeof(WINDOWPLACEMENT)};

// Занять весь монитор: при входе в режим и после смены разрешения,
// масштаба или поворота экрана моноблока.
void ZalFillMonitor(HWND hwnd, UINT flags) {
  MONITORINFO mi = {sizeof(mi)};
  if (!GetMonitorInfo(MonitorFromWindow(hwnd, MONITOR_DEFAULTTOPRIMARY), &mi)) {
    return;
  }
  SetWindowPos(hwnd, HWND_TOP, mi.rcMonitor.left, mi.rcMonitor.top,
               mi.rcMonitor.right - mi.rcMonitor.left,
               mi.rcMonitor.bottom - mi.rcMonitor.top,
               SWP_NOOWNERZORDER | SWP_FRAMECHANGED | flags);
}

bool ZalIsFullscreen(HWND hwnd) {
  return !(GetWindowLong(hwnd, GWL_STYLE) & WS_OVERLAPPEDWINDOW);
}

// Обычное окно — целиком на экране: на моноблоке 1024×768 окно 1280×720
// вылезало за край вместе с кнопкой закрытия.
void ZalClampToWorkArea(HWND hwnd) {
  MONITORINFO mi = {sizeof(mi)};
  RECT r;
  if (IsZoomed(hwnd) || IsIconic(hwnd) || !GetWindowRect(hwnd, &r) ||
      !GetMonitorInfo(MonitorFromWindow(hwnd, MONITOR_DEFAULTTOPRIMARY), &mi)) {
    return;
  }
  const RECT& a = mi.rcWork;
  LONG w = r.right - r.left;
  LONG h = r.bottom - r.top;
  if (w > a.right - a.left) w = a.right - a.left;
  if (h > a.bottom - a.top) h = a.bottom - a.top;
  LONG x = r.left;
  LONG y = r.top;
  if (x + w > a.right) x = a.right - w;
  if (y + h > a.bottom) y = a.bottom - h;
  if (x < a.left) x = a.left;
  if (y < a.top) y = a.top;
  SetWindowPos(hwnd, nullptr, x, y, w, h,
               SWP_NOZORDER | SWP_NOOWNERZORDER | SWP_NOACTIVATE);
}

// На весь экран без рамки и заголовка — или обратно обычным окном.
void ZalSetFullscreen(HWND hwnd, bool on) {
  const LONG style = GetWindowLong(hwnd, GWL_STYLE);
  const bool full = ZalIsFullscreen(hwnd);
  if (on && !full) {
    if (GetWindowPlacement(hwnd, &g_zal_placement)) {
      SetWindowLong(hwnd, GWL_STYLE, style & ~WS_OVERLAPPEDWINDOW);
      ZalFillMonitor(hwnd, 0);
    }
  } else if (!on && full) {
    SetWindowLong(hwnd, GWL_STYLE, style | WS_OVERLAPPEDWINDOW);
    SetWindowPlacement(hwnd, &g_zal_placement);
    SetWindowPos(hwnd, nullptr, 0, 0, 0, 0,
                 SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOOWNERZORDER |
                     SWP_FRAMECHANGED);
    ZalClampToWorkArea(hwnd);
  }
}

std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> g_zal_channel;

}  // namespace`;

const channel = `${anchorRegister}
  {
    HWND top = GetHandle();
    g_zal_channel = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
        flutter_controller_->engine()->messenger(), "zalpos/window",
        &flutter::StandardMethodCodec::GetInstance());
    g_zal_channel->SetMethodCallHandler(
        [top](const flutter::MethodCall<flutter::EncodableValue>& call,
              std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
          if (call.method_name() == "setFullscreen") {
            const auto* on = std::get_if<bool>(call.arguments());
            ZalSetFullscreen(top, on != nullptr && *on);
            result->Success();
          } else {
            result->NotImplemented();
          }
        });
  }`;

src = src.replace(anchorInclude, () => helpers).replace(anchorRegister, () => channel);

// Смена разрешения, масштаба или поворот экрана при работающей кассе
// (Windows так делает и сама — после сна или подключения второго экрана):
// окно подстраивается, а не остаётся прежнего размера.
const anchorMessage = '  switch (message) {\n    case WM_FONTCHANGE:';
if (src.includes(anchorMessage)) {
  src = src.replace(anchorMessage, () => `  if (message == WM_DISPLAYCHANGE || message == WM_DPICHANGED) {
    const LRESULT handled =
        Win32Window::MessageHandler(hwnd, message, wparam, lparam);
    if (ZalIsFullscreen(hwnd)) {
      ZalFillMonitor(hwnd, SWP_NOACTIVATE | SWP_NOZORDER);
    } else if (message == WM_DISPLAYCHANGE) {
      ZalClampToWorkArea(hwnd);
    }
    return handled;
  }

${anchorMessage}`);
} else {
  console.log('::warning::шаблон flutter_window.cpp изменился — смена разрешения экрана не обрабатывается');
}
fs.writeFileSync(file, src);
console.log('flutter_window.cpp: добавлен канал zalpos/window (на весь экран без рамки)');

// Одна касса на компьютер. Двойное нажатие на ярлык (на сенсорном
// моноблоке — обычное дело) открывало две кассы: обе пишут в одну папку
// данных и делят принтер и весы. Второй запуск показывает уже открытую
// кассу и закрывается. Прежняя касса ещё закрывается (обновление) — ждём
// её до 10 секунд; зависла — запускаемся, чтобы кассир не остался без кассы.
const mainFile = 'windows/runner/main.cpp';
let main = '';
try {
  main = fs.readFileSync(mainFile, 'utf8');
} catch (e) {
  main = '';
}
const title = (main.match(/window\.Create\((L"[^"]+")/) || [])[1];
const anchorMain = /(int APIENTRY wWinMain\([^)]*\)\s*\{\n)/;
if (!title || !anchorMain.test(main)) {
  console.log('::warning::шаблон main.cpp изменился — защита от двойного запуска не добавлена');
} else {
  main = main.replace(anchorMain, (m) => `// true — касса уже открыта (её окно показано), второй раз не запускаемся.
static bool ZalAlreadyRunning() {
  // Не закрываем: Windows освободит его вместе с процессом.
  HANDLE mutex = ::CreateMutexW(nullptr, TRUE, L"Local\\\\ZalPOS.Kassa");
  if (mutex == nullptr || ::GetLastError() != ERROR_ALREADY_EXISTS) {
    return false;
  }
  for (int i = 0; i < 50; i++) {
    HWND other = ::FindWindowW(L"FLUTTER_RUNNER_WIN32_WINDOW", ${title});
    if (other != nullptr) {
      if (::IsHungAppWindow(other)) return false;
      if (::IsIconic(other)) ::ShowWindow(other, SW_RESTORE);
      ::SetForegroundWindow(other);
      return true;
    }
    const DWORD got = ::WaitForSingleObject(mutex, 200);
    if (got == WAIT_OBJECT_0 || got == WAIT_ABANDONED) return false;
  }
  return false;
}

${m}  if (ZalAlreadyRunning()) {
    return EXIT_SUCCESS;
  }
  // Пока касса открыта, компьютер не засыпает: иначе встают облачная
  // печать, звонки и передача камер. Экран гаснет, как настроено в Windows.
  ::SetThreadExecutionState(ES_CONTINUOUS | ES_SYSTEM_REQUIRED);

`);
  fs.writeFileSync(mainFile, main);
  console.log('main.cpp: одна касса на компьютер, компьютер не засыпает');
}
