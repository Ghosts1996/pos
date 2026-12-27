import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// Моноблок: экран нажимается пальцем, батареи нет. Ноутбук с сенсорным
/// экраном и обычный компьютер с монитором — «Компьютер».
bool winIsMonoblock() {
  if (!Platform.isWindows) return false;
  try {
    // SM_MAXIMUMTOUCHES — сколько пальцев понимает экран.
    final metric = DynamicLibrary.open('user32.dll')
        .lookupFunction<Int32 Function(Int32), int Function(int)>('GetSystemMetrics');
    if (metric(95) <= 0) return false;
    final power = calloc<Uint8>(12); // SYSTEM_POWER_STATUS
    try {
      final ok = DynamicLibrary.open('kernel32.dll')
          .lookupFunction<Int32 Function(Pointer<Uint8>), int Function(Pointer<Uint8>)>('GetSystemPowerStatus')(power);
      return ok != 0 && power[1] != 255 && power[1] & 128 != 0; // 128 — батареи нет
    } finally {
      calloc.free(power);
    }
  } catch (_) {
    return false;
  }
}
