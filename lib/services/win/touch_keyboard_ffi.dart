// Экранная клавиатура Windows (TabTip) для сенсорных моноблоков: Flutter на
// Windows сам её не вызывает, если в системе не включено «показывать
// сенсорную клавиатуру без планшетного режима». Показываем через COM
// ITipInvocation::Toggle — так делают обычные программы Windows.
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

final class _Guid extends Struct {
  @Uint32()
  external int d1;
  @Uint16()
  external int d2;
  @Uint16()
  external int d3;
  @Array(8)
  external Array<Uint8> d4;
}

void _setGuid(Pointer<_Guid> g, String s) {
  final h = s.replaceAll('-', '');
  g.ref.d1 = int.parse(h.substring(0, 8), radix: 16);
  g.ref.d2 = int.parse(h.substring(8, 12), radix: 16);
  g.ref.d3 = int.parse(h.substring(12, 16), radix: 16);
  for (var i = 0; i < 8; i++) {
    g.ref.d4[i] = int.parse(h.substring(16 + i * 2, 18 + i * 2), radix: 16);
  }
}

typedef _CoInitC = Int32 Function(Pointer<Void>, Uint32);
typedef _CoInitD = int Function(Pointer<Void>, int);
typedef _CoCreateC = Int32 Function(Pointer<_Guid>, Pointer<Void>, Uint32, Pointer<_Guid>, Pointer<Pointer<IntPtr>>);
typedef _CoCreateD = int Function(Pointer<_Guid>, Pointer<Void>, int, Pointer<_Guid>, Pointer<Pointer<IntPtr>>);
typedef _ToggleC = Int32 Function(Pointer<IntPtr>, IntPtr);
typedef _ToggleD = int Function(Pointer<IntPtr>, int);
typedef _ReleaseC = Uint32 Function(Pointer<IntPtr>);
typedef _ReleaseD = int Function(Pointer<IntPtr>);
typedef _FindC = IntPtr Function(Pointer<Utf16>, Pointer<Utf16>);
typedef _FindD = int Function(Pointer<Utf16>, Pointer<Utf16>);
typedef _FindExC = IntPtr Function(IntPtr, IntPtr, Pointer<Utf16>, Pointer<Utf16>);
typedef _FindExD = int Function(int, int, Pointer<Utf16>, Pointer<Utf16>);
typedef _LongC = Int32 Function(IntPtr, Int32);
typedef _LongD = int Function(int, int);
typedef _DeskC = IntPtr Function();
typedef _DeskD = int Function();
typedef _DwmC = Int32 Function(IntPtr, Uint32, Pointer<Uint32>, Uint32);
typedef _DwmD = int Function(int, int, Pointer<Uint32>, int);

bool _comReady = false;

/// Видна ли сейчас сенсорная клавиатура (Windows 10 — окно IPTip_Main_Window,
/// Windows 11 — окно «Microsoft Text Input Application», скрытое «плащом» DWM).
bool _visible() {
  try {
    final user = DynamicLibrary.open('user32.dll');
    final find = user.lookupFunction<_FindC, _FindD>('FindWindowW');
    final findEx = user.lookupFunction<_FindExC, _FindExD>('FindWindowExW');
    final getLong = user.lookupFunction<_LongC, _LongD>('GetWindowLongW');
    final cls = 'IPTip_Main_Window'.toNativeUtf16();
    try {
      final w = find(cls, nullptr);
      if (w != 0) {
        final style = getLong(w, -16);
        if (style & 0x10000000 != 0 && style & 0x08000000 == 0) return true;
      }
    } finally {
      calloc.free(cls);
    }
    final cls11 = 'Windows.UI.Core.CoreWindow'.toNativeUtf16();
    final title = 'Microsoft Text Input Application'.toNativeUtf16();
    final cloaked = calloc<Uint32>();
    final frame = 'ApplicationFrameWindow'.toNativeUtf16();
    try {
      final parent = findEx(0, 0, frame, nullptr);
      var w = findEx(0, 0, cls11, title);
      if (w == 0 && parent != 0) w = findEx(parent, 0, cls11, title);
      if (w == 0) return false;
      final dwm = DynamicLibrary.open('dwmapi.dll').lookupFunction<_DwmC, _DwmD>('DwmGetWindowAttribute');
      if (dwm(w, 14, cloaked, 4) != 0) return false;
      return cloaked.value == 0;
    } finally {
      calloc.free(cls11);
      calloc.free(title);
      calloc.free(frame);
      calloc.free(cloaked);
    }
  } catch (_) {
    return false;
  }
}

int _toggle() {
  final ole = DynamicLibrary.open('ole32.dll');
  if (!_comReady) {
    ole.lookupFunction<_CoInitC, _CoInitD>('CoInitializeEx')(nullptr, 2);
    _comReady = true;
  }
  final create = ole.lookupFunction<_CoCreateC, _CoCreateD>('CoCreateInstance');
  final clsid = calloc<_Guid>();
  final iid = calloc<_Guid>();
  final out = calloc<Pointer<IntPtr>>();
  try {
    _setGuid(clsid, '4ce576fa-83dc-4f88-951c-9d0782b4e376'); // UIHostNoLaunch
    _setGuid(iid, '37c994e7-432b-4834-a2f7-dce1f13b834b'); // ITipInvocation
    final hr = create(clsid, nullptr, 0x1 | 0x4, iid, out);
    if (hr != 0 || out.value == nullptr) return hr == 0 ? -1 : hr;
    final obj = out.value;
    final vtbl = Pointer<IntPtr>.fromAddress(obj.value);
    final toggle = Pointer<NativeFunction<_ToggleC>>.fromAddress(vtbl[3]).asFunction<_ToggleD>();
    final release = Pointer<NativeFunction<_ReleaseC>>.fromAddress(vtbl[2]).asFunction<_ReleaseD>();
    final desk = DynamicLibrary.open('user32.dll').lookupFunction<_DeskC, _DeskD>('GetDesktopWindow');
    toggle(obj, desk());
    release(obj);
    return 0;
  } finally {
    calloc.free(clsid);
    calloc.free(iid);
    calloc.free(out);
  }
}

typedef _LocC = Int32 Function(Pointer<IntPtr>, Pointer<Int32>);
typedef _LocD = int Function(Pointer<IntPtr>, Pointer<Int32>);

Pointer<IntPtr>? _pane;
bool _paneTried = false;

/// Где клавиатура на экране: [слева, сверху, справа, снизу] в точках экрана;
/// пустой список — спрятана, null — эта Windows не говорит.
List<int>? _paneRect() {
  try {
    if (_pane == null) {
      if (_paneTried) return null;
      _paneTried = true;
      final ole = DynamicLibrary.open('ole32.dll');
      if (!_comReady) {
        ole.lookupFunction<_CoInitC, _CoInitD>('CoInitializeEx')(nullptr, 2);
        _comReady = true;
      }
      final clsid = calloc<_Guid>(), iid = calloc<_Guid>();
      final out = calloc<Pointer<IntPtr>>();
      try {
        _setGuid(clsid, 'd5120aa3-46ba-44c5-822d-ca8092c1fc72'); // FrameworkInputPane
        _setGuid(iid, '5752238b-24f0-495a-82f1-2fd593056796'); // IFrameworkInputPane
        final hr = ole.lookupFunction<_CoCreateC, _CoCreateD>('CoCreateInstance')(clsid, nullptr, 0x1, iid, out);
        if (hr != 0 || out.value == nullptr) return null;
        _pane = out.value;
      } finally {
        calloc.free(clsid);
        calloc.free(iid);
        calloc.free(out);
      }
    }
    final rect = calloc<Int32>(4);
    try {
      // IUnknown (3) + Advise, AdviseWithHWND, Unadvise, Location.
      final loc = Pointer<NativeFunction<_LocC>>.fromAddress(Pointer<IntPtr>.fromAddress(_pane!.value)[6]).asFunction<_LocD>();
      if (loc(_pane!, rect) != 0) return null;
      final r = [rect[0], rect[1], rect[2], rect[3]];
      return r[2] > r[0] && r[3] > r[1] ? r : const [];
    } finally {
      calloc.free(rect);
    }
  } catch (_) {
    return null;
  }
}

typedef _RectC = Int32 Function(IntPtr, Pointer<Int32>);
typedef _RectD = int Function(int, Pointer<Int32>);

/// Клавиатура и окно кассы на экране — чтобы поднять поле ввода над ней.
({List<int> keyboard, List<int> window})? keyboardOverWindow() {
  final k = _paneRect();
  if (k == null || k.isEmpty) return null;
  try {
    final user = DynamicLibrary.open('user32.dll');
    final cls = 'FLUTTER_RUNNER_WIN32_WINDOW'.toNativeUtf16();
    final r = calloc<Int32>(4), at = calloc<Int32>(2);
    try {
      final w = user.lookupFunction<_FindC, _FindD>('FindWindowW')(cls, nullptr);
      if (w == 0) return null;
      if (user.lookupFunction<_RectC, _RectD>('GetClientRect')(w, r) == 0) return null;
      if (user.lookupFunction<_RectC, _RectD>('ClientToScreen')(w, at) == 0) return null;
      return (keyboard: k, window: [at[0], at[1], at[0] + r[2], at[1] + r[3]]);
    } finally {
      calloc.free(cls);
      calloc.free(r);
      calloc.free(at);
    }
  } catch (_) {
    return null;
  }
}

/// Видна ли клавиатура сейчас.
bool touchKeyboardVisible() {
  final r = _paneRect();
  return r == null ? _visible() : r.isNotEmpty;
}

/// Переключить: спрятана — выедет, видна — уедет. false — служба не отвечает.
bool toggleTouchKeyboard() {
  try {
    return _toggle() == 0;
  } catch (_) {
    return false;
  }
}

/// Служба клавиатуры не запущена — запускаем TabTip.exe; нет и его (совсем
/// старая система) — обычную экранную клавиатуру.
Future<void> startTouchKeyboard() async {
  try {
    final common = Platform.environment['CommonProgramW6432'] ??
        Platform.environment['CommonProgramFiles'] ??
        r'C:\Program Files\Common Files';
    final tabTip = '$common\\microsoft shared\\ink\\TabTip.exe';
    if (File(tabTip).existsSync()) {
      await Process.start(tabTip, const [], mode: ProcessStartMode.detached);
    } else {
      await Process.start('osk.exe', const [], mode: ProcessStartMode.detached, runInShell: true);
    }
  } catch (_) {}
}
