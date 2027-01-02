import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:esc_pos_utils_plus/esc_pos_utils_plus.dart' show PaperSize;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:image/image.dart' as img;

import '../../models/fiscal_receipt.dart';
import '../../utils/adaptive.dart';
import '../../utils/kitchen_slips.dart';
import '../../utils/z_report.dart';
import '../kassa_more.dart';
import '../kassa_service.dart';
import '../printer_service.dart';

/// Смарт-терминал Эвотор: встроенная ККТ и принтер (только Android, модуль
/// packages/zal_evotor на официальной библиотеке Эвотора).
///
/// Касса ZalPOS ставится на Эвотор из Эвотор.Маркета (или в режиме
/// разработчика). Фискальный чек пробивает сама система Эвотора по команде
/// «напечатать чек продажи/возврата», бегунки, предчеки и отчёты печатаются
/// на встроенный принтер картинкой (русский текст без кодировок).
class Evotor {
  Evotor._();

  static const channel = MethodChannel('zalpos/evotor');

  /// Тесты подменяют (и ставят [debugAnyPlatform]).
  static Future<dynamic> Function(String method, [Object? args]) invoke =
      (method, [args]) => channel.invokeMethod<dynamic>(method, args);

  @visibleForTesting
  static bool debugAnyPlatform = false;

  static bool? _isEvotor;

  /// Это терминал Эвотор. На Windows, в вебе и на обычном Android — false.
  static Future<bool> isEvotor() async {
    if (_isEvotor != null) return _isEvotor!;
    if (!isAndroidApp && !debugAnyPlatform) return _isEvotor = false;
    try {
      _isEvotor = await invoke('isEvotor').timeout(const Duration(seconds: 5)) == true;
    } catch (_) {
      _isEvotor = false;
    }
    return _isEvotor!;
  }

  @visibleForTesting
  static void debugReset({bool? isEvotor}) => _isEvotor = isEvotor;

  /// Понятный текст по коду ошибки Эвотора (PrintReceiptCommandResult).
  static String errorText(PlatformException e) {
    final code = int.tryParse(e.code.replaceFirst('EVOTOR_', '')) ?? 0;
    const known = {
      -1: 'на терминале нужно сверить дату и время',
      -2: 'смена на кассе Эвотора длится больше 24 часов — закройте её',
      -4: 'касса Эвотора занята — попробуйте ещё раз',
      -5: 'на Эвоторе никто не вошёл — войдите сотрудником Эвотора',
      -7: 'у кассы ZalPOS нет разрешения на печать чеков — установите её из Эвотор.Маркета',
      -10: 'встроенная касса Эвотора недоступна',
      -11: 'Эвотор отклонил операцию',
    };
    final why = known[code] ?? (e.message ?? 'Эвотор не пробил чек');
    return 'Эвотор: $why';
  }
}

/// Тело команды для модуля: позиции, оплаты, способ расчёта.
@visibleForTesting
Map<String, dynamic> evotorReceiptJson(FiscalReceipt r) {
  final pays = fiscalPaymentSums(r);
  final total = r.items.fold<double>(0, (a, i) => a + i.sum);
  final contact = splitReceiptContact(r.buyerContact);
  return {
    'method': fiscalMethodCode(r),
    // Частичный расчёт и кредит: какая доля позиции оплачена сейчас.
    'paidShare': total > 0 ? ((total - pays.credit) / total).clamp(0, 1) : 1,
    'items': [
      for (final i in r.items)
        {
          'name': i.name,
          'price': roundKopecks(i.price),
          'qty': i.quantity,
          'sum': i.sum,
          'unit': i.byKg ? 'kg' : (i.byLiter ? 'l' : ''),
          'vat': i.vat.name,
          'subject': switch (i.paymentObject) {
            FiscalPaymentObject.service || FiscalPaymentObject.other => 'service',
            FiscalPaymentObject.job => 'job',
            FiscalPaymentObject.deposit => 'deposit',
            FiscalPaymentObject.excise => 'excise',
            _ => 'commodity',
          },
          if (!r.fullPrepayment && !r.advance && !r.creditPayment && i.hasMark)
            'mark': i.markingCode,
        },
    ],
    'payments': [
      if (pays.cash > 0) {'type': 'cash', 'sum': pays.cash},
      if (pays.card > 0) {'type': 'card', 'sum': pays.card},
      if (pays.advance > 0) {'type': 'prepayment', 'sum': pays.advance},
      if (pays.credit > 0) {'type': 'credit', 'sum': pays.credit},
      if (pays.other > 0) {'type': 'other', 'sum': pays.other},
    ],
    if (contact.phone != null) 'phone': contact.phone,
    if (contact.email != null) 'email': contact.email,
  };
}

/// Встроенная ККТ Эвотора: чек продажи и возврата пробивает система
/// Эвотора, смену закрывает её Z-отчёт. Работает и без интернета (чеки
/// уходят в ОФД, когда связь появится — это делает сам Эвотор).
class EvotorKassaService implements KassaService, LocalKkt {
  @override
  bool get isAvailable => true;

  @override
  Future<FiscalReceiptResult> sendReceipt(FiscalReceipt receipt) async {
    if (!await Evotor.isEvotor()) {
      return const FiscalReceiptResult.failure(
          'Касса «Эвотор» выбрана, но это устройство не Эвотор — пробейте чек на терминале Эвотора');
    }
    try {
      final res = await Evotor.invoke(receipt.refund ? 'payback' : 'sell', {
        'json': jsonEncode(evotorReceiptJson(receipt)),
      }).timeout(const Duration(minutes: 2));
      final m = res is Map ? res : const {};
      final no = '${m['number'] ?? ''}';
      return FiscalReceiptResult.success(fiscalDocumentNumber: no.isNotEmpty ? no : (m['uuid'] ?? receipt.receiptId).toString());
    } on PlatformException catch (e) {
      return FiscalReceiptResult.failure(Evotor.errorText(e));
    } on TimeoutException {
      return const FiscalReceiptResult.failure('Эвотор не ответил за 2 минуты — проверьте чек в журнале Эвотора');
    } catch (e) {
      return FiscalReceiptResult.failure('Эвотор: $e');
    }
  }

  @override
  Future<KassaState> checkStatus() async {
    if (!await Evotor.isEvotor()) return const KassaState.down('Это устройство не Эвотор — выберите эту кассу на терминале Эвотора');
    try {
      final w = await Evotor.invoke('printerWidth').timeout(const Duration(seconds: 20));
      return KassaState(true, 'Встроенная касса Эвотора на связи${w is int && w > 0 ? ', принтер $w точек' : ''}');
    } on PlatformException catch (e) {
      return KassaState.down('Эвотор на связи, но принтер не ответил: ${e.message ?? e.code}');
    } catch (e) {
      return KassaState.down('Эвотор не ответил: $e');
    }
  }

  @override
  Future<ZFiscal> closeShift({String uuid = ''}) async {
    if (!await Evotor.isEvotor()) return const ZFiscal(ok: false, error: 'Это устройство не Эвотор');
    try {
      await Evotor.invoke('zReport').timeout(const Duration(minutes: 2));
      return const ZFiscal(ok: true);
    } on PlatformException catch (e) {
      return ZFiscal(ok: false, error: Evotor.errorText(e).replaceFirst('не пробил чек', 'не закрыл смену'));
    } on TimeoutException {
      return const ZFiscal(ok: false, error: 'Эвотор не ответил — закройте смену в меню Эвотора «Отчёты»');
    } catch (e) {
      return ZFiscal(ok: false, error: 'Эвотор: $e');
    }
  }
}

/// ESC/POS «картинкой» (GS v 0) → одна картинка PNG для принтера Эвотора.
/// Пробелы между кусками (подача бумаги) сохраняются, отрез — тоже пробелом.
@visibleForTesting
Uint8List? escPosRasterToPng(List<int> bytes) {
  final strips = <(int, int, Uint8List)>[]; // ширина в байтах, высота, данные
  final gaps = <int, int>{}; // перед полосой № — пустых точек
  var pendingGap = 0;
  var i = 0;
  while (i < bytes.length) {
    final b = bytes[i];
    if (b == 0x1D && i + 7 < bytes.length && bytes[i + 1] == 0x76 && bytes[i + 2] == 0x30) {
      final w = bytes[i + 4] | (bytes[i + 5] << 8);
      final h = bytes[i + 6] | (bytes[i + 7] << 8);
      final start = i + 8, end = start + w * h;
      if (w <= 0 || h <= 0 || end > bytes.length) break;
      if (pendingGap > 0) gaps[strips.length] = pendingGap;
      pendingGap = 0;
      strips.add((w, h, Uint8List.fromList(bytes.sublist(start, end))));
      i = end;
      continue;
    }
    if (b == 0x0A) {
      pendingGap += 24;
    } else if (b == 0x1B && i + 2 < bytes.length && bytes[i + 1] == 0x64) {
      pendingGap += 24 * bytes[i + 2]; // ESC d n — подача на n строк
      i += 3;
      continue;
    } else if (b == 0x1D && i + 1 < bytes.length && bytes[i + 1] == 0x56) {
      pendingGap += 48; // отрез — просто отступ (у Эвотора отрывной край)
      i += (i + 2 < bytes.length && (bytes[i + 2] == 65 || bytes[i + 2] == 66)) ? 4 : 3;
      continue;
    }
    i++;
  }
  if (strips.isEmpty) return null;
  final wBytes = strips.map((s) => s.$1).reduce((a, b) => a > b ? a : b);
  var height = 0;
  for (var k = 0; k < strips.length; k++) {
    height += (gaps[k] ?? 0) + strips[k].$2;
  }
  // Хвост подачи до ножа не печатаем: у Эвотора своя подача после печати.
  final image = img.Image(width: wBytes * 8, height: height, numChannels: 1);
  img.fill(image, color: img.ColorRgb8(255, 255, 255));
  var y0 = 0;
  for (var k = 0; k < strips.length; k++) {
    y0 += gaps[k] ?? 0;
    final (w, h, data) = strips[k];
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w * 8; x++) {
        if (data[y * w + (x >> 3)] & (0x80 >> (x & 7)) != 0) image.setPixelRgb(x, y0 + y, 0, 0, 0);
      }
    }
    y0 += h;
  }
  return img.encodePng(image);
}

/// Встроенный принтер Эвотора. Касса рисует чек, предчек, бегунки и отчёты
/// «картинкой» на ленте 57 мм и отдаёт её принтеру Эвотора.
class EvotorReceiptPrinter extends ReceiptPrinter {
  @override
  bool get isConnected => true;

  /// Ящик Эвотора открывает сама касса Эвотора при оплате наличными.
  @override
  bool get drawerByDevice => true;

  @override
  Future<bool> connect() async => Evotor.isEvotor();

  @override
  Future<void> disconnect() async {}

  /// Собрать байты «картинкой» на 58 мм, что бы ни стояло в настройках.
  static Future<List<int>> asImage(Future<List<int>> Function() build) async {
    final enc = printEncoding, paper = printPaper;
    printEncoding = 'image';
    printPaper = PaperSize.mm58;
    try {
      return await build();
    } finally {
      printEncoding = enc;
      printPaper = paper;
    }
  }

  @override
  Future<void> printReceipt(ReceiptData data) async => printBytes(await asImage(() => buildReceiptBytes(data)));

  @override
  Future<void> printReport(ReportPrint report) async => printBytes(await asImage(() => buildReportBytes(report)));

  @override
  Future<void> printPrecheck(PrecheckData data) async => printBytes(await asImage(() => buildPrecheckBytes(data)));

  @override
  Future<void> printKitchenSlips(List<KitchenSlip> slips) async =>
      printBytes(await asImage(() => buildKitchenSlipsBytes(slips)));

  @override
  Future<void> printBytes(List<int> bytes) async {
    if (!await Evotor.isEvotor()) {
      throw PrinterException('Встроенный принтер Эвотора есть только на терминале Эвотор');
    }
    final png = await compute(escPosRasterToPng, bytes);
    // Короткие команды без картинки (зуммер, ящик) встроенный принтер
    // Эвотора не выполняет — это не ошибка печати.
    if (png == null && bytes.length < 64) return;
    if (png == null) {
      throw PrinterException('Нечего печатать: включите печать «Картинкой» в настройках принтера');
    }
    try {
      await Evotor.invoke('printImage', {'png': png}).timeout(const Duration(seconds: 60));
    } on PlatformException catch (e) {
      throw PrinterException('Принтер Эвотора: ${e.message ?? e.code}. Проверьте бумагу и крышку принтера.');
    } on TimeoutException {
      throw PrinterException('Принтер Эвотора не ответил за минуту');
    }
  }
}
