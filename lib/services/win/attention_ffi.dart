// Звук Windows и мигание кнопки кассы на панели задач — когда гость зовёт,
// а окно свёрнуто или закрыто другой программой.
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

final class _FlashInfo extends Struct {
  @Uint32()
  external int size;
  @IntPtr()
  external int window;
  @Uint32()
  external int flags;
  @Uint32()
  external int count;
  @Uint32()
  external int timeout;
}

void winAttention({required bool urgent}) {
  if (!Platform.isWindows) return;
  try {
    final play = DynamicLibrary.open('winmm.dll').lookupFunction<Int32 Function(Pointer<Utf16>, IntPtr, Uint32),
        int Function(Pointer<Utf16>, int, int)>('PlaySoundW');
    // Имя остаётся в памяти: звук играет, когда вызов уже вернулся.
    // SND_ALIAS | SND_ASYNC — системный звук, касса его не ждёт.
    play(urgent ? _urgent : _plain, 0, 0x00010000 | 0x0001);
  } catch (_) {/* звука нет — остаётся сообщение на экране */}
  try {
    final user = DynamicLibrary.open('user32.dll');
    final find = user.lookupFunction<IntPtr Function(Pointer<Utf16>, Pointer<Utf16>),
        int Function(Pointer<Utf16>, Pointer<Utf16>)>('FindWindowW');
    final flash =
        user.lookupFunction<Int32 Function(Pointer<_FlashInfo>), int Function(Pointer<_FlashInfo>)>('FlashWindowEx');
    final w = find(_windowClass, nullptr);
    if (w == 0) return;
    final info = calloc<_FlashInfo>();
    info.ref
      ..size = sizeOf<_FlashInfo>()
      ..window = w
      ..flags = 0x0000000E // кнопка на панели задач, пока окно не откроют
      ..count = 5
      ..timeout = 0;
    flash(info);
    calloc.free(info);
  } catch (_) {}
}

final _urgent = 'SystemExclamation'.toNativeUtf16();
final _plain = 'SystemAsterisk'.toNativeUtf16();
final _windowClass = 'FLUTTER_RUNNER_WIN32_WINDOW'.toNativeUtf16();
