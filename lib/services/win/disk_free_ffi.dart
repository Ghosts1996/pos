import 'dart:ffi';

import 'package:ffi/ffi.dart';

/// Свободное место на диске Windows с папкой [path]; null — не ответил.
int? winFreeBytes(String path) {
  final f = DynamicLibrary.open('kernel32.dll').lookupFunction<
      Int32 Function(Pointer<Utf16>, Pointer<Uint64>, Pointer<Uint64>, Pointer<Uint64>),
      int Function(Pointer<Utf16>, Pointer<Uint64>, Pointer<Uint64>, Pointer<Uint64>)>('GetDiskFreeSpaceExW');
  final p = path.toNativeUtf16(), out = calloc<Uint64>();
  try {
    return f(p, out, nullptr, nullptr) == 0 ? null : out.value;
  } finally {
    calloc.free(p);
    calloc.free(out);
  }
}
