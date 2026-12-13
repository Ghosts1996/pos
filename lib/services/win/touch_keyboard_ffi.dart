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

/// Показать клавиатуру. Служба клавиатуры не запущена — запускаем TabTip.exe
/// и пробуем ещё раз.
Future<bool> showTouchKeyboard() async {
  try {
    if (_visible()) return true;
    if (_toggle() == 0) return true;
    final common = Platform.environment['CommonProgramW6432'] ??
        Platform.environment['CommonProgramFiles'] ??
        r'C:\Program Files\Common Files';
    final tabTip = '$common\\microsoft shared\\ink\\TabTip.exe';
    if (File(tabTip).existsSync()) {
      await Process.start(tabTip, const [], mode: ProcessStartMode.detached);
      for (var i = 0; i < 6; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
        if (_visible()) return true;
        if (_toggle() == 0) return true;
      }
    }
    // Совсем старая система — обычная экранная клавиатура.
    await Process.start('osk.exe', const [], mode: ProcessStartMode.detached, runInShell: true);
    return true;
  } catch (_) {
    return false;
  }
}

/// Спрятать, если видна.
Future<void> hideTouchKeyboard() async {
  try {
    if (_visible()) _toggle();
  } catch (_) {}
}
