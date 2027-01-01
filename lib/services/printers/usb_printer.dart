import 'package:flutter/services.dart';

/// Чем кончилась печать на USB-принтер.
enum UsbPrintState {
  ok,

  /// По USB принтера нет.
  none,

  /// Кассир не разрешил доступ.
  denied,

  /// Принтер держит другое приложение.
  busy,

  /// Замолчал посреди чека: кончилась бумага, выключили, выдернули кабель.
  lost,
}

/// Принтер, воткнутый в планшет или моноблок на Android: касса пишет в него
/// сама (модуль packages/zal_usb_printer), ничего поверх не открывается.
class UsbPrinter {
  UsbPrinter._();

  static const channel = MethodChannel('zalpos/usb_printer');

  /// Название подключённого принтера; null — по USB ничего нет.
  static Future<String?> find() async {
    try {
      return (await channel.invokeMapMethod<String, Object?>('find').timeout(const Duration(seconds: 5)))?['name'] as String?;
    } catch (_) {
      return null;
    }
  }

  static Future<UsbPrintState> print(List<int> bytes) async {
    try {
      final r = await channel
          .invokeMapMethod<String, Object?>('print', {'bytes': Uint8List.fromList(bytes)})
          .timeout(const Duration(seconds: 150)); // окно доступа ждёт минуту
      return UsbPrintState.values.asNameMap()[r?['state']] ?? UsbPrintState.none;
    } on MissingPluginException {
      return UsbPrintState.none;
    } on PlatformException {
      return UsbPrintState.busy;
    }
  }
}
