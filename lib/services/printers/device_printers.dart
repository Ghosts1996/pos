import 'dart:async';
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../utils/adaptive.dart';
import '../evotor/evotor.dart';
import '../printer_service.dart';
import 'usb_printer.dart';
import 'windows_spool_stub.dart' if (dart.library.ffi) 'windows_spool_ffi.dart' as spool;

/// Принтер, подключённый к САМОМУ устройству (только SaaS). Хранится в
/// памяти устройства, а не в общих настройках заведения: USB-принтер
/// воткнут в одну кассу, а телефоны официантов печатают через неё
/// (облачная печать, print_hub.dart).
///
/// * `rawbt` — Android: USB/OTG-принтер. Касса печатает на него сама
///   (usb_printer.dart); приложение RawBT (ссылка `rawbt:base64,…`) —
///   запасной путь: принтер подключён в нём не по USB.
/// * `system` — Windows: любой принтер из «Устройства и принтеры» (USB,
///   COM, общий сетевой), байты уходят сырыми в очередь печати Windows.
class DevicePrinterPrefs {
  DevicePrinterPrefs._();

  static const _kType = 'zal_print_device_type';
  static const _kName = 'zal_print_device_name';
  static const _kHub = 'zal_print_hub';

  /// '' — нет своего принтера (тогда — общий из настроек заведения).
  static String type = '';

  /// Имя принтера Windows (для `system`).
  static String name = '';

  /// Это устройство печатает за всех: принимает облачную печать.
  static bool hub = false;

  static Future<void> load() async {
    try {
      final p = await SharedPreferences.getInstance();
      type = p.getString(_kType) ?? '';
      name = p.getString(_kName) ?? '';
      hub = p.getBool(_kHub) ?? false;
      // Касса на терминале Эвотор: свой принтер не выбран — печатаем на
      // встроенном принтере Эвотора (в память не пишем: выбор кассира главнее).
      if (type.isEmpty && p.getString(_kType) == null && await Evotor.isEvotor()) type = 'evotor';
    } catch (_) {}
  }

  static Future<void> save({required String type, String name = '', required bool hub}) async {
    DevicePrinterPrefs.type = type;
    DevicePrinterPrefs.name = name;
    DevicePrinterPrefs.hub = hub;
    try {
      final p = await SharedPreferences.getInstance();
      await p.setString(_kType, type);
      await p.setString(_kName, name);
      await p.setBool(_kHub, hub);
    } catch (_) {}
  }

  /// Принтер этого устройства или null (не задан или не подходит к
  /// платформе: RawBT — только Android, принтер Windows — только Windows).
  static ReceiptPrinter? printer() {
    if (type == 'rawbt' && isAndroidApp) return RawBtReceiptPrinter();
    if (type == 'evotor' && isAndroidApp) return EvotorReceiptPrinter();
    if (type == 'system' && isWindowsApp && name.trim().isNotEmpty) return WindowsSystemPrinter(name.trim());
    return null;
  }
}

/// USB/OTG на Android. Принтер воткнут — касса пишет в него сама. RawBT
/// открывается поверх кассы, и когда оно зависало, кассир видел чёрный экран
/// вместо закрытого счёта; теперь оно только запасное.
class RawBtReceiptPrinter extends ReceiptPrinter {
  RawBtReceiptPrinter({this.launcher, this.usb = UsbPrinter.print});

  /// Для тестов: подмена запуска ссылки.
  final Future<bool> Function(Uri uri)? launcher;

  final Future<UsbPrintState> Function(List<int> bytes) usb;

  static Uri uriFor(List<int> bytes) => Uri.parse('rawbt:base64,${base64Encode(bytes)}');

  @override
  bool get isConnected => true;

  @override
  Future<bool> connect() async => true;

  @override
  Future<void> disconnect() async {}

  @override
  Future<void> printBytes(List<int> bytes) async {
    switch (await usb(bytes)) {
      case UsbPrintState.ok:
        return;
      case UsbPrintState.denied:
        throw PrinterException('Касса не получила доступ к USB-принтеру. Напечатайте ещё раз и в окне Android '
            'нажмите «ОК», отметив «Использовать по умолчанию».');
      case UsbPrintState.lost:
        throw PrinterException('USB-принтер перестал отвечать. Проверьте бумагу, крышку и кабель.');
      case UsbPrintState.none:
      case UsbPrintState.busy:
        break; // не по USB или занят самим RawBT — отдаём ему
    }
    final uri = uriFor(bytes);
    bool ok;
    try {
      ok = launcher != null ? await launcher!(uri) : await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      ok = false;
    }
    if (!ok) {
      throw PrinterException('USB-принтер не найден. Проверьте, что он включён и воткнут в это устройство '
          '(на планшете через переходник OTG).');
    }
  }
}

/// Принтер Windows по имени: байты ESC/POS уходят в очередь печати сырыми
/// (тип данных RAW), как у «Generic / Text Only». Подходит для USB-принтеров
/// с драйвером производителя и для принтера, расшаренного по сети.
class WindowsSystemPrinter extends ReceiptPrinter {
  WindowsSystemPrinter(this.name);
  final String name;

  @override
  bool get isConnected => true;

  @override
  Future<bool> connect() async => true;

  @override
  Future<void> disconnect() async {}

  @override
  Future<void> printBytes(List<int> bytes) async {
    if (!isWindowsApp) throw PrinterException('Принтер Windows доступен только в кассе для Windows');
    final err = await spool.rawPrint(name, bytes);
    if (err != null) throw PrinterException('Принтер «$name»: $err');
  }
}

/// Принтеры, установленные в Windows (пусто на других системах).
Future<List<String>> windowsPrinters() async => isWindowsApp ? await spool.listPrinters() : const <String>[];

/// Что мешает принтеру Windows печатать — по состоянию очереди
/// (`printerState`). null — всё в порядке или узнать не удалось.
/// [jobsStuck] — задание теста так и висит в очереди.
String? windowsPrinterIssue(Map<String, Object>? st, {bool afterTest = false}) {
  if (st == null) return null;
  final status = (st['status'] as int?) ?? 0;
  final attrs = (st['attributes'] as int?) ?? 0;
  final jobs = (st['jobs'] as int?) ?? 0;
  final port = (st['port'] as String?) ?? '';
  final why = <String>[];
  if (status & 0x1 != 0) why.add('печать приостановлена в Windows (снимите паузу в очереди принтера)');
  if (attrs & 0x400 != 0) why.add('в Windows включено «Работать автономно» — снимите эту галочку в очереди принтера');
  if (status & 0x80 != 0 || status & 0x1000 != 0) why.add('Windows не видит принтер: проверьте кабель USB и питание');
  if (status & 0x10 != 0) why.add('нет бумаги');
  if (status & 0x8 != 0) why.add('замялась бумага');
  if (status & 0x400000 != 0) why.add('открыта крышка');
  if (status & 0x2 != 0 && why.isEmpty) why.add('принтер сообщает об ошибке');
  if (afterTest && jobs > 0 && why.isEmpty) {
    why.add('чек висит в очереди Windows и не уходит на принтер. Частая причина — принтер установлен '
        'не на тот порт${port.isEmpty ? '' : ' (сейчас «$port»)'}: «Принтеры и сканеры» → принтер → '
        '«Свойства принтера» → «Порты» — выберите USB-порт, к которому он подключён (USB001, USB002…), '
        'очистите очередь и повторите');
  }
  if (why.isEmpty) return null;
  return why.join('; ');
}

/// Проверка принтера Windows по его очереди (см. [windowsPrinterIssue]).
Future<String?> windowsPrinterCheck(String name, {bool afterTest = false}) async =>
    isWindowsApp ? windowsPrinterIssue(await spool.printerState(name), afterTest: afterTest) : null;
