import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'device_name.dart';
import 'app_scope.dart';
import '../utils/kitchen_mode.dart';
export '../utils/kitchen_mode.dart';
import 'package:esc_pos_utils_plus/esc_pos_utils_plus.dart';
import 'package:print_bluetooth_thermal/print_bluetooth_thermal.dart';
import 'package:cloud_firestore/cloud_firestore.dart' show SetOptions;
import 'package:flutter/foundation.dart' show kIsWeb;
import '../utils/adaptive.dart';
import '../utils/kitchen_slips.dart';
import 'printers/lan_scan.dart' show isPrivateLan;
import 'printers/raster_text.dart';
import 'signals/signal_settings.dart';
import '../models/aggregator.dart';
import '../build_info.dart';
import 'audit_log_service.dart';
import 'print_hub.dart';
import 'printers/device_printers.dart';
import '../utils/parse.dart';

/// Печать информационного (не фискального) чека на 58/80-мм принтере
/// командами ESC/POS: по Bluetooth (`print_bluetooth_thermal`) или по сети
/// (сырой ESC/POS на порт 9100). В SaaS ещё: USB на Android через
/// приложение RawBT, принтер Windows (USB, драйвер «Generic / Text Only»
/// или родной), облачная печать через кассу с принтером (print_hub.dart).
class ReceiptLine {
  final String left;
  final String right;
  final bool bold;

  /// Позиция чека (ZalPOS): название, количество и цена за штуку — чек
  /// печатает «Название» и под ним «2 x 250 ....... 500». Без них строка —
  /// просто текст [left] и сумма [right] (пожелание, тестовая строка).
  final String? name;
  final num? qty;
  final double? price;
  const ReceiptLine(this.left, {this.right = '', this.bold = false, this.name, this.qty, this.price});
}

/// Данные для печати одного чека — экран оплаты собирает эту структуру
/// из позиций стола и передаёт в [ReceiptPrinter.printReceipt].
class ReceiptData {
  final String venueName;

  /// Подзаголовок чека — «Кальяны» или «Кухня и бар», когда счёт
  /// печатается двумя чеками (см. [printHookahSeparately]).
  final String title;
  final String tableName;
  final String employeeName;
  final DateTime closedAt;
  final List<ReceiptLine> items;

  /// Между позициями и «ИТОГО» (SaaS): «Сумма», «Скидка 7,5%», «Бонусы» — без них
  /// цены строк не сходились с итогом, и чек выглядел посчитанным неверно.
  final List<(String, double)> adjustments;
  final double total;
  final String paymentMethod; // "Наличные" / "Карта"
  final String footerNote;

  /// Реквизиты продавца (SaaS): «ООО «Ромашка»», «ИНН …», «Место расчётов:
  /// адрес» — ст. 9 закона «О защите прав потребителей».
  final List<String> sellerLines;

  /// Данные чека, пробитого онлайн-кассой (SaaS): ФН, ФД, ФП — печатаются
  /// с QR-кодом для проверки чека в приложении ФНС. null — чек не пробит.
  final ReceiptFiscal? fiscal;

  /// Бумагу отдают до оплаты: «СЧЁТ К ОПЛАТЕ», а не «ОПЛАЧЕННЫЙ СЧЁТ».
  final bool beforePay;

  const ReceiptData({
    required this.venueName,
    this.title = '',
    required this.tableName,
    required this.employeeName,
    required this.closedAt,
    required this.items,
    this.adjustments = const [],
    required this.total,
    required this.paymentMethod,
    this.footerNote = 'Спасибо, ждём снова!',
    this.sellerLines = const [],
    this.fiscal,
    this.beforePay = false,
  });
}

/// Фискальные данные чека для печатной копии.
class ReceiptFiscal {
  final String fn;
  final String fd;
  final String fp;

  /// Время чека по часам кассы («ГГГГММДДTЧЧММ»): в QR должно быть оно.
  final String? time;
  const ReceiptFiscal({required this.fn, required this.fd, required this.fp, this.time});

  bool get complete => fn.isNotEmpty && fd.isNotEmpty && fp.isNotEmpty;

  /// Строка QR-кода чека по формату ФНС: t=ГГГГММДДTЧЧММ&s=сумма&fn&i&fp&n=1 (приход).
  String qr(DateTime at, double total) {
    String two(int v) => v.toString().padLeft(2, '0');
    final t = time ?? '${at.year}${two(at.month)}${two(at.day)}T${two(at.hour)}${two(at.minute)}';
    return 't=$t&s=${total.toStringAsFixed(2)}&fn=$fn&i=$fd&fp=$fp&n=1';
  }
}

abstract class ReceiptPrinter {
  bool get isConnected;
  Future<bool> connect();
  Future<void> disconnect();
  Future<void> printReceipt(ReceiptData data) async => printBytes(await buildReceiptBytes(data));

  /// Отправить готовые ESC/POS-байты — для отчётов (см. [ReportPrint]).
  Future<void> printBytes(List<int> bytes);

  /// Ящик открывает само устройство (Эвотор — при наличной оплате), команду
  /// ESC p ему не шлём.
  bool get drawerByDevice => false;

  /// Напечатать отчёт (X-отчёт смены и т. п.).
  Future<void> printReport(ReportPrint report) async => printBytes(await buildReportBytes(report));

  /// Напечатать предчек — счёт гостю до оплаты.
  Future<void> printPrecheck(PrecheckData data) async => printBytes(await buildPrecheckBytes(data));

  /// Напечатать бегунки — по листку на цех, каждый с отрезом.
  Future<void> printKitchenSlips(List<KitchenSlip> slips) async => printBytes(await buildKitchenSlipsBytes(slips));
}

/// Строка отчёта для печати: слева подпись, справа сумма. [separator] —
/// горизонтальная черта вместо строки.
class ReportLine {
  final String left;
  final String right;
  final bool bold;
  final bool separator;
  const ReportLine(this.left, {this.right = '', this.bold = false}) : separator = false;
  const ReportLine.separator()
      : left = '',
        right = '',
        bold = false,
        separator = true;
}

/// Отчёт для чекового принтера: заголовок, пара строк под ним и строки.
class ReportPrint {
  final String title;
  final List<String> subtitle;
  final List<ReportLine> lines;
  final String footer;
  const ReportPrint({required this.title, this.subtitle = const [], required this.lines, this.footer = ''});
}

/// ESC/POS-байты отчёта — для 58-мм бумаги (на 80-мм печатается так же,
/// просто с полями).
Future<List<int>> buildReportBytes(ReportPrint r, {PaperSize? paper}) async {
  final profile = await CapabilityProfile.load();
  final (g, codeTable) = escPosGenerator(profile, paper: paper);
  final bytes = <int>[...codeTable];
  bytes.addAll(g.text(r.title,
      styles:
          const PosStyles(align: PosAlign.center, bold: true, height: PosTextSize.size2, width: PosTextSize.size2)));
  for (final line in r.subtitle) {
    bytes.addAll(g.text(line, styles: const PosStyles(align: PosAlign.center, fontType: PosFontType.fontB)));
  }
  bytes.addAll(g.hr());
  for (final l in r.lines) {
    if (l.separator) {
      bytes.addAll(g.hr());
      continue;
    }
    if (l.right.isEmpty) {
      bytes.addAll(g.text(l.left, styles: PosStyles(bold: l.bold)));
      continue;
    }
    bytes.addAll(g.row([
      PosColumn(text: l.left, width: 7, styles: PosStyles(bold: l.bold)),
      PosColumn(text: l.right, width: 5, styles: PosStyles(align: PosAlign.right, bold: l.bold)),
    ]));
  }
  if (r.footer.isNotEmpty) {
    bytes.addAll(g.hr());
    bytes.addAll(g.text(r.footer, styles: const PosStyles(align: PosAlign.center, fontType: PosFontType.fontB)));
  }
  bytes.addAll(g.feed(2));
  bytes.addAll(g.cut());
  return bytes;
}

/// Предчек: счёт гостю до оплаты. Не кассовый чек — так и написано внизу;
/// кассовый чек (54-ФЗ) выдаёт онлайн-касса после оплаты.
class PrecheckLine {
  final String name;
  final int qty;
  final double price;
  const PrecheckLine(this.name, this.qty, this.price);
  double get total => price * qty;
}

class PrecheckData {
  final String venueName;
  final String tableName;
  final String guestTag;
  final String waiter;
  final DateTime at;
  final List<PrecheckLine> lines;
  final double subtotal;
  final double discountPercent;
  final double total;

  /// Страница счёта для оплаты с телефона (SaaS); null — QR не печатаем.
  final String? payUrl;
  const PrecheckData({
    required this.venueName,
    required this.tableName,
    this.guestTag = '',
    this.waiter = '',
    required this.at,
    required this.lines,
    required this.subtotal,
    this.discountPercent = 0,
    required this.total,
    this.payUrl,
  });
}

/// «1 200» или «1 200.50» — копейки только если они есть.
String precheckMoney(double v) {
  final cents = (v * 100).round();
  final whole = (cents ~/ 100).toString().replaceAllMapped(RegExp(r'\B(?=(\d{3})+(?!\d))'), (_) => ' ');
  final rest = cents % 100;
  return rest == 0 ? whole : '$whole.${rest.toString().padLeft(2, '0')}';
}

Future<List<int>> buildPrecheckBytes(PrecheckData d, {PaperSize? paper}) async {
  if (kSaasMode) return _buildPrecheckSaas(d, paper: paper);
  final profile = await CapabilityProfile.load();
  final (g, codeTable) = escPosGenerator(profile, paper: paper);
  final bytes = <int>[...codeTable];
  String two(int v) => v.toString().padLeft(2, '0');
  if (d.venueName.isNotEmpty) {
    bytes.addAll(g.text(d.venueName,
        styles:
            const PosStyles(align: PosAlign.center, bold: true, height: PosTextSize.size2, width: PosTextSize.size2)));
  }
  bytes.addAll(g.text('ПРЕДВАРИТЕЛЬНЫЙ СЧЁТ', styles: const PosStyles(align: PosAlign.center, bold: true)));
  bytes.addAll(g.feed(1));
  bytes.addAll(g.text([d.tableName, if (d.guestTag.isNotEmpty) d.guestTag].join(' · '),
      styles: const PosStyles(align: PosAlign.center)));
  if (d.waiter.isNotEmpty) {
    bytes.addAll(g.text('Вас обслуживает: ${d.waiter}',
        styles: const PosStyles(align: PosAlign.center, fontType: PosFontType.fontB)));
  }
  bytes.addAll(g.text('${two(d.at.day)}.${two(d.at.month)}.${d.at.year} ${two(d.at.hour)}:${two(d.at.minute)}',
      styles: const PosStyles(align: PosAlign.center, fontType: PosFontType.fontB)));
  bytes.addAll(g.hr());
  for (final l in d.lines) {
    bytes.addAll(g.text(l.name, styles: const PosStyles(bold: true)));
    bytes.addAll(g.row([
      PosColumn(text: '  ${l.qty} x ${precheckMoney(l.price)}', width: 7),
      PosColumn(text: precheckMoney(l.total), width: 5, styles: const PosStyles(align: PosAlign.right)),
    ]));
  }
  bytes.addAll(g.hr());
  if (d.discountPercent > 0 && d.subtotal > d.total) {
    bytes.addAll(g.row([
      PosColumn(text: 'Сумма', width: 7),
      PosColumn(text: precheckMoney(d.subtotal), width: 5, styles: const PosStyles(align: PosAlign.right)),
    ]));
    bytes.addAll(g.row([
      PosColumn(text: 'Скидка ${percentText(d.discountPercent)}%', width: 7),
      PosColumn(
          text: '-${precheckMoney(d.subtotal - d.total)}', width: 5, styles: const PosStyles(align: PosAlign.right)),
    ]));
  }
  bytes.addAll(g.row([
    PosColumn(text: 'К ОПЛАТЕ', width: 6, styles: const PosStyles(bold: true, height: PosTextSize.size2)),
    PosColumn(
        text: '${precheckMoney(d.total)} р.',
        width: 6,
        styles: const PosStyles(align: PosAlign.right, bold: true, height: PosTextSize.size2)),
  ]));
  bytes.addAll(g.hr());
  bytes.addAll(g.text('Не является кассовым чеком.',
      styles: const PosStyles(align: PosAlign.center, fontType: PosFontType.fontB)));
  bytes.addAll(g.text('Кассовый чек выдаётся после оплаты.',
      styles: const PosStyles(align: PosAlign.center, fontType: PosFontType.fontB)));
  bytes.addAll(g.feed(1));
  bytes.addAll(g.text('Спасибо, что пришли к нам!', styles: const PosStyles(align: PosAlign.center)));
  bytes.addAll(g.feed(2));
  bytes.addAll(g.cut());
  return bytes;
}

/// Предчек ZalPOS — как счёт в ресторане: название и «К оплате» крупно,
/// стол и позиции высокими буквами (видно издалека, в строку помещается
/// столько же), без мелкого шрифта, с воздухом между блоками. Одна позиция —
/// всё равно солидный, читаемый счёт, а не узкая полоска.
Future<List<int>> _buildPrecheckSaas(PrecheckData d, {PaperSize? paper}) async {
  final profile = await CapabilityProfile.load();
  final (g, codeTable) = escPosGenerator(profile, paper: paper);
  final bytes = <int>[...codeTable];
  String two(int v) => v.toString().padLeft(2, '0');
  const big = PosStyles(align: PosAlign.center, bold: true, height: PosTextSize.size2, width: PosTextSize.size2);
  const tallC = PosStyles(align: PosAlign.center, bold: true, height: PosTextSize.size2);
  const tall = PosStyles(bold: true, height: PosTextSize.size2);
  const center = PosStyles(align: PosAlign.center);
  bytes.addAll(g.feed(1));
  if (d.venueName.isNotEmpty) bytes.addAll(g.text(d.venueName, styles: big));
  bytes.addAll(g.text('ПРЕДВАРИТЕЛЬНЫЙ СЧЁТ', styles: tallC));
  bytes.addAll(g.hr());
  bytes.addAll(g.text([d.tableName, if (d.guestTag.isNotEmpty) d.guestTag].join(' · '), styles: big));
  if (d.waiter.isNotEmpty) bytes.addAll(g.text('Вас обслуживает: ${d.waiter}', styles: center));
  bytes.addAll(
      g.text('${two(d.at.day)}.${two(d.at.month)}.${d.at.year} ${two(d.at.hour)}:${two(d.at.minute)}', styles: center));
  bytes.addAll(g.hr());
  for (final l in d.lines) {
    bytes.addAll(g.text(l.name, styles: tall));
    bytes.addAll(g.row([
      PosColumn(
          text: '  ${l.qty} x ${precheckMoney(l.price)}', width: 7, styles: const PosStyles(height: PosTextSize.size2)),
      PosColumn(
          text: precheckMoney(l.total),
          width: 5,
          styles: const PosStyles(align: PosAlign.right, bold: true, height: PosTextSize.size2)),
    ]));
    bytes.addAll(g.feed(1));
  }
  bytes.addAll(g.hr());
  if (d.discountPercent > 0 && d.subtotal > d.total) {
    bytes.addAll(g.row([
      PosColumn(text: 'Сумма', width: 7, styles: const PosStyles(height: PosTextSize.size2)),
      PosColumn(
          text: precheckMoney(d.subtotal),
          width: 5,
          styles: const PosStyles(align: PosAlign.right, height: PosTextSize.size2)),
    ]));
    bytes.addAll(g.row([
      PosColumn(
          text: 'Скидка ${percentText(d.discountPercent)}%',
          width: 7,
          styles: const PosStyles(height: PosTextSize.size2)),
      PosColumn(
          text: '-${precheckMoney(d.subtotal - d.total)}',
          width: 5,
          styles: const PosStyles(align: PosAlign.right, height: PosTextSize.size2)),
    ]));
    bytes.addAll(g.hr());
  }
  final pcs = d.lines.fold<int>(0, (a, l) => a + l.qty);
  bytes.addAll(g.text('Позиций: $pcs', styles: center));
  bytes.addAll(g.feed(1));
  bytes.addAll(g.text('К ОПЛАТЕ', styles: tallC));
  bytes.addAll(g.text('${precheckMoney(d.total)} р.', styles: big));
  bytes.addAll(g.feed(1));
  if (d.payUrl != null) {
    bytes.addAll(g.hr());
    bytes.addAll(g.text('ОПЛАТИТЬ С ТЕЛЕФОНА', styles: tallC));
    bytes.addAll(g.qrcode(d.payUrl!, size: QRSize.size7));
    bytes.addAll(g.text('Наведите камеру на код.', styles: center));
    bytes.addAll(g.text('Можно оплатить только свою часть.', styles: center));
  }
  bytes.addAll(g.hr());
  bytes.addAll(g.text('Не является кассовым чеком.', styles: center));
  bytes.addAll(g.text('Кассовый чек выдаётся после оплаты.', styles: center));
  bytes.addAll(g.feed(1));
  bytes.addAll(g.text('Спасибо, что пришли к нам!', styles: tallC));
  // Запас бумаги до ножа: последние строки не уходят под отрезку.
  bytes.addAll(g.feed(4));
  bytes.addAll(g.cut());
  return bytes;
}

/// ESC/POS-байты бегунков: цех и стол крупно — чтобы повар прочитал с
/// расстояния, позиции крупно, пожелание под позицией. Без цен.
Future<List<int>> buildKitchenSlipsBytes(List<KitchenSlip> slips, {PaperSize? paper}) async {
  final profile = await CapabilityProfile.load();
  final (g, codeTable) = escPosGenerator(profile, paper: paper);
  final bytes = <int>[...codeTable];
  String two(int v) => v.toString().padLeft(2, '0');
  for (final slip in slips) {
    bytes.addAll(g.text(slip.title,
        styles:
            const PosStyles(align: PosAlign.center, bold: true, height: PosTextSize.size2, width: PosTextSize.size2)));
    bytes.addAll(g.text(slip.tableName,
        styles:
            const PosStyles(align: PosAlign.center, bold: true, height: PosTextSize.size2, width: PosTextSize.size2)));
    final who = [if (slip.guestTag.isNotEmpty) slip.guestTag, if (slip.waiter.isNotEmpty) 'официант ${slip.waiter}'];
    if (who.isNotEmpty) {
      bytes
          .addAll(g.text(who.join(', '), styles: const PosStyles(align: PosAlign.center, fontType: PosFontType.fontB)));
    }
    bytes.addAll(g.text('${two(slip.at.hour)}:${two(slip.at.minute)}  ${two(slip.at.day)}.${two(slip.at.month)}',
        styles: const PosStyles(align: PosAlign.center)));
    bytes.addAll(g.hr());
    for (final l in slip.lines) {
      bytes.addAll(g.text(
          slip.cancel ? 'НЕ ГОТОВИТЬ: ${l.qty} x ${l.name}' : '${l.qty} x ${l.name}${l.more ? ' (ещё)' : ''}',
          styles: const PosStyles(bold: true, height: PosTextSize.size2)));
      if (l.note.isNotEmpty) bytes.addAll(g.text(slip.cancel ? '   Причина: ${l.note}' : '   ! ${l.note}'));
    }
    bytes.addAll(g.hr());
    bytes.addAll(g.text('Всего: ${slip.pieces} шт.',
        styles: const PosStyles(align: PosAlign.right, fontType: PosFontType.fontB)));
    bytes.addAll(g.feed(2));
    bytes.addAll(g.cut());
  }
  // Повар слышит бегунок, даже не глядя на принтер.
  bytes.addAll(printerBeepBytes(signalSettings.printerBeep, signalSettings.printerBeepTimes));
  return bytes;
}

/// ESC/POS-команда зуммера. [PrinterBeep.builtIn] — ESC B n t (n раз по
/// t×50 мс): так пищат Xprinter, Gprinter, Rongta, HPRT, Sunmi и Epson с
/// зуммером. [PrinterBeep.drawer] — ESC p: импульс 200 мс в разъём
/// денежного ящика, куда подключают внешний звонок или лампу на 12–24 В.
/// Принтер без зуммера неизвестную команду просто пропускает.
List<int> printerBeepBytes(String mode, int times) {
  final n = times.clamp(1, 9);
  switch (mode) {
    case PrinterBeep.builtIn:
      return [0x1B, 0x42, n, 4];
    case PrinterBeep.drawer:
      return [
        for (var i = 0; i < n; i++) ...[0x1B, 0x70, 0x00, 0x64, 0xC8]
      ];
    default:
      return const [];
  }
}

/// Только пискнуть принтером цеха — без бумаги. Для нового заказа, если
/// бегунки не печатают ([SignalSettings.printerBeepOnOrder]).
Future<String?> beepStationPrinter(String station, {String? mode, int? times}) async {
  final bytes = printerBeepBytes(mode ?? signalSettings.printerBeep, times ?? signalSettings.printerBeepTimes);
  if (bytes.isEmpty) return 'зуммер выключен';
  final target = printerForStation(station);
  if (target == null) return 'принтер не подключён';
  try {
    await target.$1.printBytes(bytes);
    return null;
  } catch (e) {
    return '$e';
  }
}

/// Общая сборка ESC/POS-байтов из [ReceiptData] — не зависит от способа
/// доставки (Bluetooth/сеть), поэтому вынесена отдельно и переиспользуется
/// обеими реализациями ниже.
Future<List<int>> buildReceiptBytes(ReceiptData data, {PaperSize? paper}) async {
  if (kSaasMode) return _buildReceiptSaas(data, paper: paper);
  final profile = await CapabilityProfile.load();
  // По умолчанию библиотека кодирует текст в latin1, где кириллицы нет
  // вовсе: любой русский чек падал с «Contains invalid characters» и не
  // печатался. Чековые принтеры (Xprinter/Gprinter/Rongta/Epson) печатают
  // кириллицу в кодовой странице CP866 — включаем её командой ESC t и
  // кодируем текст тем же набором.
  final (generator, codeTable) = escPosGenerator(profile, paper: paper);
  final bytes = <int>[...codeTable];

  bytes.addAll(generator.text(
    data.venueName,
    styles: const PosStyles(align: PosAlign.center, bold: true, height: PosTextSize.size2, width: PosTextSize.size2),
  ));
  if (data.title.isNotEmpty) {
    bytes.addAll(generator.text(data.title, styles: const PosStyles(align: PosAlign.center, bold: true)));
  }
  bytes.addAll(generator.text('Стол: ${data.tableName}', styles: const PosStyles(align: PosAlign.center)));
  bytes.addAll(generator.text(
    'Официант: ${data.employeeName}',
    styles: const PosStyles(align: PosAlign.center, fontType: PosFontType.fontB),
  ));
  bytes.addAll(generator.hr());

  for (final line in data.items) {
    bytes.addAll(generator.row([
      PosColumn(text: line.left, width: 8, styles: PosStyles(bold: line.bold)),
      PosColumn(
        text: line.right,
        width: 4,
        styles: PosStyles(align: PosAlign.right, bold: line.bold),
      ),
    ]));
  }

  bytes.addAll(generator.hr());
  bytes.addAll(generator.row([
    PosColumn(text: 'ИТОГО', width: 6, styles: const PosStyles(bold: true, height: PosTextSize.size2)),
    PosColumn(
      text: '${data.total.toStringAsFixed(0)} ₽',
      width: 6,
      styles: const PosStyles(align: PosAlign.right, bold: true, height: PosTextSize.size2),
    ),
  ]));
  bytes.addAll(generator.text('Оплата: ${data.paymentMethod}', styles: const PosStyles(align: PosAlign.center)));
  bytes.addAll(generator.text(
    '${data.closedAt.day.toString().padLeft(2, '0')}.${data.closedAt.month.toString().padLeft(2, '0')}.${data.closedAt.year} '
    '${data.closedAt.hour.toString().padLeft(2, '0')}:${data.closedAt.minute.toString().padLeft(2, '0')}',
    styles: const PosStyles(align: PosAlign.center, fontType: PosFontType.fontB),
  ));
  bytes.addAll(generator.feed(1));
  bytes.addAll(generator.text(data.footerNote, styles: const PosStyles(align: PosAlign.center)));
  bytes.addAll(generator.cut());
  return bytes;
}

/// Строка «слева ..... справа» ровно в [chars] знаков — без команды
/// «позиция печати» (ESC $): дешёвые принтеры (Xprinter, POS-58) её не
/// понимают и печатают сумму строкой выше названия. Не помещается — левая
/// часть своей строкой, сумма — следующей, прижатой вправо.
List<String> receiptPadRow(String left, String right, int chars) {
  final l = left.trimRight();
  final r = right.trim();
  if (r.isEmpty) return [l];
  if (l.length + 1 + r.length <= chars) return ['$l${' ' * (chars - l.length - r.length)}$r'];
  return [l, r.padLeft(chars)];
}

/// Знаков в строке обычного шрифта: 58 мм — 32, 80 мм — 48 (шрифт 12 точек).
int receiptChars(PaperSize? paper) => (paper ?? printPaper) == PaperSize.mm80 ? 48 : 32;

/// Чек ZalPOS после оплаты — как в ресторане: название заведения крупно,
/// стол и официант, у каждой позиции «кол-во x цена ....... сумма» одной
/// строкой, «ИТОГО» крупно, способ оплаты. Строки собираются пробелами
/// (см. [receiptPadRow]) — одинаково ровно и текстом, и картинкой.
Future<List<int>> _buildReceiptSaas(ReceiptData d, {PaperSize? paper}) async {
  final profile = await CapabilityProfile.load();
  final (g, codeTable) = escPosGenerator(profile, paper: paper);
  final bytes = <int>[...codeTable];
  final chars = receiptChars(paper);
  String two(int v) => v.toString().padLeft(2, '0');
  const big = PosStyles(align: PosAlign.center, bold: true, height: PosTextSize.size2, width: PosTextSize.size2);
  const tallC = PosStyles(align: PosAlign.center, bold: true, height: PosTextSize.size2);
  const tall = PosStyles(bold: true, height: PosTextSize.size2);
  const tallPlain = PosStyles(height: PosTextSize.size2);
  const center = PosStyles(align: PosAlign.center);
  void line(String text, [PosStyles st = const PosStyles()]) => bytes.addAll(g.text(text, styles: st));
  void pad(String left, String right, [PosStyles st = const PosStyles()]) {
    for (final t in receiptPadRow(left, right, chars)) {
      line(t, st);
    }
  }

  if (d.venueName.isNotEmpty) line(d.venueName, big);
  for (final s in d.sellerLines) {
    if (s.trim().isNotEmpty) line(s.trim(), center);
  }
  if (d.title.isNotEmpty) line(d.title, tallC);
  final fiscal = d.fiscal != null && d.fiscal!.complete ? d.fiscal : null;
  // Слово «чек» на бумаге без ФН и ФПД путает гостя с кассовым чеком.
  line(fiscal != null ? 'КАССОВЫЙ ЧЕК · ПРИХОД' : d.beforePay ? 'СЧЁТ К ОПЛАТЕ' : 'ОПЛАЧЕННЫЙ СЧЁТ', center);
  bytes.addAll(g.hr());
  line('Стол: ${d.tableName}', tallC);
  if (d.employeeName.trim().isNotEmpty) line('Официант: ${d.employeeName.trim()}', center);
  pad('${two(d.closedAt.day)}.${two(d.closedAt.month)}.${d.closedAt.year}',
      '${two(d.closedAt.hour)}:${two(d.closedAt.minute)}');
  bytes.addAll(g.hr());
  var pieces = 0;
  for (final l in d.items) {
    if (l.name != null && l.qty != null) {
      line(l.name!, tall);
      final q = l.qty!;
      pieces += q is int ? q : q.ceil();
      final qty = q == q.roundToDouble() ? '${q.round()}' : q.toString();
      final each = l.price == null ? '' : ' x ${precheckMoney(l.price!)}';
      pad('  $qty$each', l.right, tallPlain);
    } else {
      pad(l.left, l.right, l.bold ? tall : const PosStyles());
    }
  }
  bytes.addAll(g.hr());
  if (pieces > 0) line('Позиций: $pieces', center);
  for (final (label, sum) in d.adjustments) {
    pad(label, sum < 0 ? '-${precheckMoney(-sum)}' : precheckMoney(sum), tallPlain);
  }
  bytes.addAll(g.feed(1));
  line('ИТОГО', tallC);
  line('${precheckMoney(d.total)} р.', big);
  bytes.addAll(g.feed(1));
  bytes.addAll(g.hr());
  // Счёт напечатан двумя чеками — оплата указана за весь счёт.
  line(d.title.isNotEmpty ? 'Оплата всего счёта:' : d.beforePay ? 'К оплате:' : 'Оплата:', center);
  line(d.paymentMethod, center);
  bytes.addAll(g.hr());
  if (fiscal != null) {
    pad('ФН', fiscal.fn);
    pad('ФД', fiscal.fd);
    pad('ФП', fiscal.fp);
    bytes.addAll(g.feed(1));
    bytes.addAll(g.qrcode(fiscal.qr(d.closedAt, d.total), size: QRSize.size5));
    line('Проверить чек: приложение', center);
    line('«Проверка чеков» ФНС', center);
  } else {
    line('Не является кассовым чеком', center);
  }
  bytes.addAll(g.feed(1));
  if (d.footerNote.isNotEmpty) line(d.footerNote, tallC);
  // Запас бумаги до ножа: последние строки не уходят под отрезку.
  bytes.addAll(g.feed(4));
  bytes.addAll(g.cut());
  return bytes;
}

// ---------------------------------------------------------------- лента и кодировка

/// Ширина ленты чекового принтера: 58 или 80 мм (settings/integrations.
/// printerPaper). На 80 мм в строку помещается больше — генератор сам
/// переносит строки по ширине, текст не обрезается.
PaperSize printPaper = PaperSize.mm58;

/// Кодировка русского текста (settings/integrations.printerEncoding).
/// Номер таблицы (ESC t n) у принтеров разный: у Epson CP866 — 17, а у
/// китайских Xprinter XP-58 / POS-58 под 17 стоит греческая таблица, CP866 —
/// под 7, Windows-1251 — под 6. Поэтому вариантов несколько, а кнопка
/// «Подобрать кодировку» печатает их все сразу (см. [buildEncodingTestBytes]):
/// какой номер строки читается — тот и выбирают.
class PrintEncodingOption {
  final String id;
  final String label;

  /// Номер кодовой таблицы для ESC t; null — не переключаем (UTF-8).
  final int? table;

  /// 'cp866', 'cp1251' или 'utf8'.
  final String charset;

  /// Перед ESC t выключить режим иероглифов (FS .) — китайские прошивки
  /// иначе читают русские буквы парами байтов.
  final bool kanjiOff;
  const PrintEncodingOption(this.id, this.label, this.table, this.charset, {this.kanjiOff = false});

  bool get isImage => charset == 'image';

  List<int> encode(String text) => switch (charset) {
        'cp1251' => Cp1251Codec.encodeString(text),
        'utf8' => utf8.encode(kSaasMode ? stripPrinterControls(text) : text),
        _ => Cp866Codec.encodeString(text),
      };

  /// Команды в начале документа.
  List<int> get prefix => [
        if (kanjiOff) ...const [0x1C, 0x2E],
        if (table != null) ...[0x1B, 0x74, table!]
      ];
}

/// Управляющие символы (кроме перевода строки) — пробелом: в тексте чека
/// и бегунка они стали бы командами принтера (ESC/POS).
String stripPrinterControls(String s) => s.replaceAll(RegExp(r'[\x00-\x09\x0B-\x1F\x7F]'), ' ');

/// Порядок — номера строк на полоске «Подобрать кодировку».
const printEncodingOptions = [
  // Касса рисует буквы сама и шлёт картинку — таблицы принтера не нужны.
  PrintEncodingOption('image', 'Картинкой — на любом принтере (рекомендуем)', null, 'image'),
  PrintEncodingOption('cp866', 'CP866, таблица 17 (Epson, Rongta, Gprinter)', 17, 'cp866'),
  PrintEncodingOption('cp866c', 'CP866, таблица 7 (Xprinter XP-58, POS-58 и похожие)', 7, 'cp866', kanjiOff: true),
  PrintEncodingOption('cp1251c', 'Windows-1251, таблица 6 (Xprinter, POS-58)', 6, 'cp1251', kanjiOff: true),
  PrintEncodingOption('cp1251', 'Windows-1251, таблица 46 (Epson и совместимые)', 46, 'cp1251'),
  PrintEncodingOption('cp1251x', 'Windows-1251, таблица 73', 73, 'cp1251'),
  PrintEncodingOption('cp866k', 'CP866, таблица 17 без иероглифов (китайские прошивки)', 17, 'cp866', kanjiOff: true),
  PrintEncodingOption('utf8', 'UTF-8 (принтер переключён в UTF-8 своей утилитой)', null, 'utf8'),
];

/// По умолчанию в ZalPOS — картинкой: русский текст на любом принтере.
/// В hookah-pos — как было, CP866.
final String defaultPrintEncoding = kSaasMode ? 'image' : 'cp866';
String printEncoding = defaultPrintEncoding;

/// id → подпись с номером строки полоски: «2 — CP866, таблица 7 (…)».
final Map<String, String> printEncodings = {
  for (var i = 0; i < printEncodingOptions.length; i++)
    printEncodingOptions[i].id: '${i + 1} — ${printEncodingOptions[i].label}',
};

PrintEncodingOption printEncodingOf(String id) =>
    printEncodingOptions.firstWhere((e) => e.id == id, orElse: () => printEncodingOf(defaultPrintEncoding));

/// Генератор ESC/POS с выбранными шириной ленты и кодировкой и команда
/// выбора кодовой страницы, с которой начинается каждый документ.
(Generator, List<int>) escPosGenerator(CapabilityProfile profile, {PaperSize? paper, String? encoding}) {
  final p = paper ?? printPaper;
  final e = printEncodingOf(encoding ?? printEncoding);
  if (e.isImage) return (RasterGenerator(p, profile), const <int>[]);
  if (e.id == 'cp866') {
    // Как было всегда: таблица CP866 профиля (ESC t 17) и в начале, и у строк.
    final g = Generator(p, profile, codec: const Cp866Codec());
    return (g, g.setGlobalCodeTable('CP866'));
  }
  final Encoding codec = switch (e.charset) {
    'cp1251' => const Cp1251Codec(),
    'utf8' => utf8,
    _ => const Cp866Codec(),
  };
  return (Generator(p, profile, codec: codec), e.prefix);
}

/// Полоска «Подобрать кодировку»: одна и та же русская фраза всеми
/// вариантами по очереди, перед каждой — номер (латиницей и цифрами, их
/// любая таблица печатает одинаково). Какая строка читается — тот номер и
/// выбирают в списке «Кодировка русского текста».
Future<List<int>> buildEncodingTestBytes({PaperSize? paper}) async {
  final profile = await CapabilityProfile.load();
  final g = Generator(paper ?? printPaper, profile, codec: const Cp866Codec());
  final out = <int>[0x1B, 0x40, 0x1C, 0x2E, 0x1B, 0x74, 0x00];
  void ascii(String t) => out
    ..addAll(t.codeUnits)
    ..add(0x0A);
  ascii('ZalPOS: podbor kodirovki');
  ascii('Najdite stroku s normalnym');
  ascii('russkim tekstom i vyberite');
  ascii('ee nomer v kasse.');
  ascii('--------------------------------');
  for (var i = 0; i < printEncodingOptions.length; i++) {
    final e = printEncodingOptions[i];
    if (e.isImage) {
      out.addAll(RasterGenerator(paper ?? printPaper, profile).text('${i + 1}) Привет! Ёж, щука, чек'));
      continue;
    }
    out.addAll(e.prefix);
    out.addAll('${i + 1}) '.codeUnits);
    out.addAll(e.encode('Привет! Ёж, щука, чек'));
    out.add(0x0A);
    // Следующий номер — снова в обычной таблице.
    out.addAll(const [0x1B, 0x74, 0x00]);
  }
  ascii('--------------------------------');
  out.addAll(g.feed(2));
  out.addAll(g.cut());
  return out;
}

/// Открывать денежный ящик при оплате наличными (settings/integrations.
/// printerDrawerOnCash). Ящик подключают к разъёму RJ-11 чекового принтера.
bool drawerOnCash = false;

/// Настройки ящика (SaaS, settings/integrations): контакт разъёма
/// ('both' — оба, '2', '5'), длинный импульс (тугой замок), когда открывать
/// кроме наличной продажи — возврат наличными, внесение/выплата/инкассация.
String drawerPin = 'both';
bool drawerLongPulse = false;
bool drawerOnRefund = true;
bool drawerOnCashOps = true;

/// ESC p m t1 t2: импульс на контакт 2 (m=0) и/или 5 (m=1) разъёма ящика.
/// Обычный — 100 мс, длинный — 200 мс. Ящики разных марок подключены к
/// разным контактам, а короткий импульс (50 мс) часть замков не отпускает.
List<int> drawerKick({String pin = 'both', bool long = false}) {
  final on = long ? 0x64 : 0x32; // ×2 мс
  return [
    if (pin != '5') ...[0x1B, 0x70, 0x00, on, 0xFA],
    if (pin != '2') ...[0x1B, 0x70, 0x01, on, 0xFA],
  ];
}

List<int> get drawerKickBytes => drawerKick(pin: drawerPin, long: drawerLongPulse);

/// Открыть денежный ящик через чековый принтер кассы. null — открыт,
/// иначе текст ошибки. [manual] — нажали кнопку (не продажа).
Future<String?> openCashDrawer({bool manual = false}) async {
  final printer = activeReceiptPrinter;
  if (printer == null) return 'чековый принтер не подключён';
  if (printer.drawerByDevice) {
    return manual ? 'на этом терминале ящик открывает сама касса при оплате наличными' : null;
  }
  try {
    await printer.printBytes(drawerKickBytes);
    return null;
  } catch (e) {
    return '$e';
  }
}

/// SaaS: открыть ящик, если он включён в «Интеграциях», и записать это в
/// журнал (видеоконтроль сверяет открытия с продажами). Ошибку — текстом.
Future<String?> kickDrawerFor({required String reason, String employeeName = '', String employeeId = '', String sessionId = ''}) async {
  if (!kSaasMode || !drawerOnCash) return null;
  if (reason == 'refund' && !drawerOnRefund) return null;
  if (reason == 'cash_op' && !drawerOnCashOps) return null;
  final err = await openCashDrawer(manual: reason == 'manual').timeout(const Duration(seconds: 8), onTimeout: () => 'принтер не ответил');
  if (err == null) {
    AuditLogService.instance
        .drawerOpened(employeeName: employeeName, employeeId: employeeId, reason: reason, sessionId: sessionId)
        .ignore();
  }
  return err;
}

/// Кодировка Windows-1251 для ESC/POS-принтеров. Символы, которых в ней
/// нет (₽, эмодзи), заменяются похожими или «?».
class Cp1251Codec extends Encoding {
  const Cp1251Codec();

  @override
  String get name => 'windows-1251';

  @override
  Converter<List<int>, String> get decoder => const _Cp1251Decoder();

  @override
  Converter<String, List<int>> get encoder => const _Cp1251Encoder();

  static int? _byte(int c) {
    // SaaS: управляющие байты (ESC, GS, DLE…) из текста — пробелом. Иначе
    // комментарий гостя на бегунке мог открыть ящик или отрезать бумагу.
    if (kSaasMode && ((c < 0x20 && c != 0x0A) || c == 0x7F)) return 0x20;
    if (c < 0x80) return c;
    if (c >= 0x0410 && c <= 0x044F) return c - 0x0410 + 0xC0; // А..я
    switch (c) {
      case 0x0401:
        return 0xA8; // Ё
      case 0x0451:
        return 0xB8; // ё
      case 0x00AB:
        return 0xAB; // «
      case 0x00BB:
        return 0xBB; // »
      case 0x2014:
        return 0x97; // —
      case 0x2013:
        return 0x96; // –
      case 0x2116:
        return 0xB9; // №
      case 0x00B0:
        return 0xB0; // °
      case 0x00B7:
        return 0xB7; // ·
      case 0x2026:
        return 0x85; // …
      case 0x00A0:
        return 0xA0;
    }
    return null;
  }

  static List<int> encodeString(String text) {
    final t = text.replaceAll('₽', 'р.').replaceAll('×', 'x');
    return [for (final rune in t.runes) _byte(rune) ?? 0x3F];
  }
}

class _Cp1251Encoder extends Converter<String, List<int>> {
  const _Cp1251Encoder();
  @override
  List<int> convert(String input) => Uint8List.fromList(Cp1251Codec.encodeString(input));
}

class _Cp1251Decoder extends Converter<List<int>, String> {
  const _Cp1251Decoder();
  @override
  String convert(List<int> input) => String.fromCharCodes(input.map((b) {
        if (b < 0x80) return b;
        if (b >= 0xC0) return b - 0xC0 + 0x0410;
        if (b == 0xA8) return 0x0401;
        if (b == 0xB8) return 0x0451;
        return 0x3F;
      }));
}

/// Кодировка CP866 («DOS-кириллица») для ESC/POS-принтеров. Символы,
/// которых в CP866 нет (₽, эмодзи, «ёлочки»), заменяются похожими или «?»,
/// а не роняют печать всего чека.
class Cp866Codec extends Encoding {
  const Cp866Codec();

  @override
  String get name => 'cp866';

  @override
  Converter<List<int>, String> get decoder => const _Cp866Decoder();

  @override
  Converter<String, List<int>> get encoder => const _Cp866Encoder();

  static const _replacements = {
    '₽': 'р.',
    '«': '"',
    '»': '"',
    '„': '"',
    '“': '"',
    '”': '"',
    '—': '-',
    '–': '-',
    '…': '...',
    '×': 'x',
    '‘': "'",
    '’': "'",
    '•': '*',
    '\u00A0': ' ',
  };

  static int? _byte(int c) {
    // SaaS: управляющие байты (ESC, GS, DLE…) из текста — пробелом. Иначе
    // комментарий гостя на бегунке мог открыть ящик или отрезать бумагу.
    if (kSaasMode && ((c < 0x20 && c != 0x0A) || c == 0x7F)) return 0x20;
    if (c < 0x80) return c;
    if (c >= 0x0410 && c <= 0x043F) return c - 0x0410 + 0x80; // А..п
    if (c >= 0x0440 && c <= 0x044F) return c - 0x0440 + 0xE0; // р..я
    switch (c) {
      case 0x0401:
        return 0xF0; // Ё
      case 0x0451:
        return 0xF1; // ё
      case 0x00B0:
        return 0xF8; // °
      case 0x00B7:
        return 0xFA; // ·
      case 0x2116:
        return 0xFC; // №
    }
    return null;
  }

  static List<int> encodeString(String text) {
    var t = text;
    _replacements.forEach((from, to) => t = t.replaceAll(from, to));
    final out = <int>[];
    for (final rune in t.runes) {
      out.add(_byte(rune) ?? 0x3F); // '?'
    }
    return out;
  }
}

class _Cp866Encoder extends Converter<String, List<int>> {
  const _Cp866Encoder();
  @override
  List<int> convert(String input) => Uint8List.fromList(Cp866Codec.encodeString(input));
}

class _Cp866Decoder extends Converter<List<int>, String> {
  const _Cp866Decoder();
  @override
  String convert(List<int> input) => String.fromCharCodes(input.map((b) {
        if (b < 0x80) return b;
        if (b >= 0x80 && b <= 0xAF) return b - 0x80 + 0x0410;
        if (b >= 0xE0 && b <= 0xEF) return b - 0xE0 + 0x0440;
        if (b == 0xF0) return 0x0401;
        if (b == 0xF1) return 0x0451;
        return 0x3F;
      }));
}

/// Bluetooth-принтер (в режиме классического SPP, как у подавляющего
/// большинства недорогих 58-мм принтеров).
class BluetoothReceiptPrinter extends ReceiptPrinter {
  /// MAC-адрес принтера — выбирается пользователем один раз на экране
  /// настроек из списка сопряжённых Bluetooth-устройств
  /// ([PrintBluetoothThermal.pairedBluetooths]) и сохраняется.
  final String macAddress;

  BluetoothReceiptPrinter({required this.macAddress});

  @override
  bool get isConnected => false; // проверяется асинхронно, см. connect()

  /// На Android 12+ плагин отказывает во ВСЕХ вызовах (список устройств,
  /// подключение, печать), пока приложение не получило разрешение
  /// «Устройства поблизости» (BLUETOOTH_CONNECT/SCAN) — его запрашивает
  /// только этот вызов, поэтому он идёт первым.
  static Future<void> ensurePermission() async {
    final granted = await PrintBluetoothThermal.isPermissionBluetoothGranted;
    if (!granted) {
      throw PrinterException('Нет разрешения «Устройства поблизости» (Bluetooth) — '
          'разрешите его приложению в настройках Android и повторите.');
    }
  }

  @override
  Future<bool> connect() async {
    await ensurePermission();
    final result = await PrintBluetoothThermal.connect(macPrinterAddress: macAddress);
    return result;
  }

  @override
  Future<void> disconnect() async {
    await PrintBluetoothThermal.disconnect;
  }

  @override
  Future<void> printReceipt(ReceiptData data) async => printBytes(await buildReceiptBytes(data));

  @override
  Future<void> printBytes(List<int> bytes) async {
    await ensurePermission();
    final connected = await PrintBluetoothThermal.connectionStatus;
    if (!connected) {
      final ok = await connect();
      if (!ok) {
        throw PrinterException('Не удалось подключиться к принтеру по Bluetooth ($macAddress)');
      }
    }
    final ok = await PrintBluetoothThermal.writeBytes(bytes);
    if (!ok) throw PrinterException('Принтер ($macAddress) не принял данные — проверьте, что он включён и рядом');
  }

  /// Список уже сопряжённых в системе Bluetooth-устройств — для экрана
  /// выбора принтера в настройках (сначала пара выполняется в системных
  /// настройках Bluetooth телефона, здесь только выбор из списка).
  static Future<List<BluetoothInfo>> pairedDevices() async {
    await ensurePermission();
    return PrintBluetoothThermal.pairedBluetooths;
  }
}

/// Сетевой принтер (Wi-Fi/LAN), сырой ESC/POS по TCP на порт 9100 —
/// стандартный "RAW/JetDirect" порт, которым пользуется большинство
/// сетевых чековых принтеров.
class NetworkReceiptPrinter extends ReceiptPrinter {
  final String ip;
  final int port;
  Socket? _socket;

  /// Принтер не виден с этого устройства (телефон на мобильной связи, другая
  /// сеть) — печатать через кассу, которая раздаёт печать.
  final bool viaHub;

  NetworkReceiptPrinter({required this.ip, this.port = 9100, this.viaHub = true});

  /// Адреса, до которых это устройство не достучалось: две минуты не ждём
  /// каждый раз по пять секунд, а сразу печатаем через раздающую кассу.
  static final _far = <String, DateTime>{};
  bool get _hub => kSaasMode && viaHub && printHubOn && !DevicePrinterPrefs.hub && port == 9100 && isPrivateLan(ip);

  @override
  bool get isConnected => _socket != null;

  @override
  Future<bool> connect() async {
    try {
      _socket = await Socket.connect(ip, port, timeout: const Duration(seconds: 5));
      return true;
    } catch (_) {
      _socket = null;
      return false;
    }
  }

  @override
  Future<void> disconnect() async {
    await _socket?.close();
    _socket = null;
  }

  @override
  Future<void> printReceipt(ReceiptData data) async => printBytes(await buildReceiptBytes(data));

  @override
  Future<void> printBytes(List<int> bytes) async {
    // Браузер к принтеру в сети не подключается — печатает касса, которая раздаёт печать.
    if (kIsWeb) return HubReceiptPrinter(ip: ip).printBytes(bytes);
    final far = _far[ip];
    if (_hub && far != null && DateTime.now().difference(far) < const Duration(minutes: 2)) {
      return HubReceiptPrinter(ip: ip).printBytes(bytes);
    }
    try {
      await _send(bytes);
    } catch (_) {
      // Удержанное соединение могло умереть (принтер перезагрузили, Wi-Fi
      // моргнул) — без сброса все следующие чеки падали бы до перезапуска.
      if (_socket == null) rethrow;
      _socket?.destroy();
      _socket = null;
      await _send(bytes);
    }
  }

  /// Принтеры, которые на вопрос о бумаге не отвечают, — больше не ждём их.
  static final _mute = <String>{};

  /// Почему печатать сейчас нельзя; null — можно или принтер не отвечает.
  Future<String?> _sensors(Socket socket) async {
    if (_socket != null || _mute.contains(ip)) return null;
    final got = <int>[];
    final sub = socket.listen(got.addAll, onError: (Object _) {});
    socket.add(const [0x10, 0x04, 0x02, 0x10, 0x04, 0x04]);
    await socket.flush();
    for (var i = 0; i < 16 && got.length < 2; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    if (got.isEmpty) _mute.add(ip);
    sub.onData((_) {});
    final issue = printerSensorIssue(got);
    return issue == 'бумага заканчивается' ? null : issue;
  }

  Future<void> _send(List<int> bytes) async {
    try {
      final Socket socket;
      try {
        socket = _socket ?? await Socket.connect(ip, port, timeout: const Duration(seconds: 5));
      } catch (_) {
        if (!_hub) rethrow;
        // Ничего ещё не отправлено — второй раз не напечатается.
        _far[ip] = DateTime.now();
        return await HubReceiptPrinter(ip: ip).printBytes(bytes);
      }
      _far.remove(ip);
      if (!kSaasMode) {
        socket.add(bytes);
        await socket.flush();
        if (_socket == null) await socket.close();
        return;
      }
      try {
        // Нет бумаги или открыта крышка: принтер молча взял бы чек в память, а
        // касса считала бы бегунок напечатанным.
        final stop = await _sensors(socket);
        if (stop != null) throw PrinterException('Принтер $ip: $stop');
        socket.add(bytes);
        // Принтер перестал читать — не оставляем печать висеть: иначе она
        // вышла бы позже, вместе с повтором.
        await socket.flush().timeout(const Duration(seconds: 12), onTimeout: () => throw PrinterException(
            'Принтер $ip не дочитал документ — проверьте бумагу и крышку, потом напечатайте ещё раз'));
        if (_socket == null) await socket.close();
      } catch (_) {
        socket.destroy();
        rethrow;
      }
    } on PrinterException {
      rethrow;
    } catch (e) {
      if (kSaasMode) throw PrinterException(networkPrinterError(ip, port, e));
      throw PrinterException('Не удалось напечатать на сетевом принтере $ip:$port — $e');
    }
  }
}

/// SaaS: понятная причина, почему сетевой принтер не напечатал. Без слов
/// «SocketException» — иначе общий разбор ошибок показывал «нет связи с
/// сервером», хотя не ответил именно принтер.
String networkPrinterError(String ip, int port, Object e) {
  final raw = '$e'.toLowerCase();
  final b = StringBuffer('Принтер $ip не отвечает');
  if (raw.contains('refused')) {
    b.write(' — по этому адресу есть устройство, но это не принтер (порт $port закрыт)');
  } else if (raw.contains('timed out') ||
      raw.contains('timeout') ||
      raw.contains('unreachable') ||
      raw.contains('no route')) {
    b.write(' — по этому адресу никого нет');
  }
  b.write('. ');
  if (RegExp(r'\.1$').hasMatch(ip.trim())) {
    b.write('Адрес на «.1» обычно у роутера, а не у принтера. ');
  }
  b.write('Узнайте адрес принтера: выключите его, зажмите FEED и включите — напечатается страница с IP. '
      'Телефон или планшет должен быть в той же сети, что и принтер.');
  return b.toString();
}

/// Что говорят датчики принтера на DLE EOT 2 и DLE EOT 4. null — всё в
/// порядке или принтер на них не отвечает (байт состояния узнаём по
/// постоянным битам 1 и 4).
String? printerSensorIssue(List<int> bytes) {
  final b = bytes.where((x) => x & 0x93 == 0x12).toList();
  if (b.length < 2) return null;
  final cause = b[0], paper = b[1];
  if (cause & 0x04 != 0) return 'открыта крышка';
  if (cause & 0x20 != 0 || paper & 0x60 == 0x60) return 'нет бумаги';
  if (cause & 0x40 != 0) return 'ошибка принтера, выключите и включите его';
  if (paper & 0x0C == 0x0C) return 'бумага заканчивается';
  return null;
}

class PrinterException implements Exception {
  final String message;
  PrinterException(this.message);
  @override
  String toString() => message;
}

/// Единая точка получения активного принтера — в настройках интеграций
/// пользователь выбирает тип подключения, здесь просто хранится текущий
/// выбор для остального приложения (аналогично [paymentTerminalService]
/// в payment_terminal_service.dart).
ReceiptPrinter? activeReceiptPrinter;

/// Кальяны печатать отдельным чеком, а кухню и бар — другим (настройка
/// settings/integrations.printSplitHookah, по умолчанию включена).
bool printHookahSeparately = true;

/// Печатать бегунки на кухню и бар: в счёте стола появляется кнопка «На
/// кухню» для новых позиций (settings/integrations.printKitchenTickets, по
/// умолчанию выключено — кому хватает экрана «Кухня и бар»).
bool printKitchenTickets = false;

/// Отправлять бегунок сам, как только официант вернулся из меню в счёт
/// (settings/integrations.printKitchenAuto).
bool printKitchenAuto = false;

/// Сетевые принтеры цехов (IP, порт 9100): бегунки кухни — на кухонный,
/// бара — на барный, кальянов — на принтер кальянщика (не указан — на
/// барный). Пусто — на чековый принтер кассы: он же печатает чеки гостям.
String kitchenPrinterIp = '';
String barPrinterIp = '';
String hookahPrinterIp = '';

/// Принтер для бегунка цеха [station] и ключ, по которому бегунки одного
/// принтера печатаются одним заходом. null — принтера нет совсем.
/// SaaS: у цеха есть свой принтер бегунков (23.12.2026, владелец: «если
/// подключён принтер кухни, бара или кальянов — показывать „отправить“, если
/// нет — не показывать»). Кальяны без своего принтера печатают на барный.
/// Своих принтеров цехов нет вовсе, но бегунки включены и есть чековый —
/// он печатает за все цеха, как раньше.
bool stationHasPrinter(String station) {
  // Бегунки выключены — адреса принтеров цехов остаются в настройках, но
  // печатать некому: позиции сразу в работу.
  if (!printKitchenTickets) return false;
  final k = kitchenPrinterIp.trim(), b = barPrinterIp.trim(), h = hookahPrinterIp.trim();
  if (k.isEmpty && b.isEmpty && h.isEmpty) return activeReceiptPrinter != null;
  return switch (station) {
    'kitchen' => k.isNotEmpty,
    'hookah' => h.isNotEmpty || b.isNotEmpty,
    'bar' => b.isNotEmpty,
    _ => false,
  };
}

(ReceiptPrinter, String)? printerForStation(String station) {
  final hookah = hookahPrinterIp.trim();
  final ip = (switch (station) {
    'kitchen' => kitchenPrinterIp,
    'hookah' => hookah.isNotEmpty ? hookah : barPrinterIp,
    _ => barPrinterIp,
  })
      .trim();
  if (ip.isNotEmpty) return (NetworkReceiptPrinter(ip: ip), 'ip:$ip');
  final main = activeReceiptPrinter;
  return main == null ? null : (main, 'main');
}

void _applyPrintFlags(Map<String, dynamic> data) {
  printHookahSeparately = data['printSplitHookah'] as bool? ?? true;
  printKitchenTickets = data['printKitchenTickets'] as bool? ?? false;
  printKitchenAuto = data['printKitchenAuto'] as bool? ?? false;
  kitchenByButton = kSaasMode && (data['kitchenByButton'] as bool? ?? true);
  kitchenPrinterIp = (data['kitchenPrinterIp'] as String? ?? '').trim();
  barPrinterIp = (data['barPrinterIp'] as String? ?? '').trim();
  hookahPrinterIp = (data['hookahPrinterIp'] as String? ?? '').trim();
  if (kSaasMode) {
    // Лента, кодировка, ящик и облачная печать — только SaaS; в обычной
    // сборке всё как раньше (58 мм, CP866).
    printPaper = '${data['printerPaper'] ?? ''}' == '80' ? PaperSize.mm80 : PaperSize.mm58;
    final enc = '${data['printerEncoding'] ?? ''}';
    printEncoding = printEncodings.containsKey(enc) ? enc : defaultPrintEncoding;
    drawerOnCash = data['printerDrawerOnCash'] as bool? ?? false;
    drawerPin = const {'2', '5'}.contains(data['drawerPin']) ? data['drawerPin'] as String : 'both';
    drawerLongPulse = data['drawerLongPulse'] as bool? ?? false;
    drawerOnRefund = data['drawerOnRefund'] as bool? ?? true;
    drawerOnCashOps = data['drawerOnCashOps'] as bool? ?? true;
    printHubOn = data['printHub'] as bool? ?? false;
    kassaPrints = data['kassaPrints'] as bool? ?? false;
  }
  // Сигналы (реле, зуммер, локальная сеть) — в том же документе.
  applySignalSettings(data);
  // Агрегаторы доставки — для окна оплаты: тот же документ настроек, и
  // так же подхватываются, если админ поменял их на другом устройстве.
  applyAggregatorSettings(data);
}

DateTime? _printFlagsAt;

/// Перечитывает флаги печати (кальяны отдельно, бегунки) без пересоздания
/// принтера — админ мог переключить их в «Интеграциях» на другом
/// устройстве, а планшет официанта работает сутками. Не чаще раза в 5 минут.
Future<void> refreshPrintFlags() async {
  final now = DateTime.now();
  if (_printFlagsAt != null && now.difference(_printFlagsAt!) < const Duration(minutes: 5)) return;
  _printFlagsAt = now;
  try {
    final data = (await AppScope.col('settings').doc('integrations').get()).data();
    if (data == null) return;
    _applyPrintFlags(data);
  } catch (_) {
    // Нет сети — остаются прежние значения.
  }
}

/// Подтягивает сохранённые настройки принтера (settings/integrations) и
/// заполняет [activeReceiptPrinter] — вызывается один раз при старте
/// приложения (см. main.dart), чтобы официанту не нужно было заново
/// заходить в настройки на каждом планшете/после переустановки.
Future<void> loadSavedPrinterSettings() async {
  try {
    final doc = await AppScope.col('settings').doc('integrations').get();
    final data = doc.data();
    if (data != null) {
      _applyPrintFlags(data);
      final shared = sharedPrinterFrom(data);
      if (shared != null) activeReceiptPrinter = shared;
      sharedReceiptPrinter = shared;
    }
  } catch (_) {
    // Нет сети/документа при первом запуске — не критично, принтер просто
    // останется не настроен до захода в Настройки → Интеграции.
  }
  if (kSaasMode) await applyDevicePrinter();
}

/// Настройки печати поменяли на другом устройстве (SaaS, см. LiveIntegrations).
void applyPrinterSettings(Map<String, dynamic> data) {
  _applyPrintFlags(data);
  sharedReceiptPrinter = sharedPrinterFrom(data);
  unawaited(applyDevicePrinter().catchError((Object _) {}));
}

/// Общий принтер заведения из settings/integrations (Bluetooth или сеть).
ReceiptPrinter? sharedPrinterFrom(Map<String, dynamic> data) {
  final type = data['printerType'] as String? ?? 'none';
  // На Windows print_bluetooth_thermal идёт через BLE (win_ble), а не
  // classic-SPP, на котором держится подавляющее большинство дешёвых
  // 58/80-мм принтеров — см. подробный комментарий в
  // integrations_settings_screen.dart._applyActivePrinter. Настройка
  // общая на все устройства заведения, поэтому Windows-планшет просто не
  // применяет её, вместо того чтобы обманчиво "подключаться".
  if (type == 'bluetooth' && !isWindowsApp && !kIsWeb) {
    final mac = data['printerBtMac'] as String? ?? '';
    if (mac.isNotEmpty) return BluetoothReceiptPrinter(macAddress: mac);
  } else if (type == 'network') {
    final ip = data['printerIp'] as String? ?? '';
    if (ip.isNotEmpty) return NetworkReceiptPrinter(ip: ip);
  }
  return null;
}

/// Принтер из общих настроек заведения (Bluetooth/сеть) — без поправок
/// этого устройства, чтобы [applyDevicePrinter] можно было вызвать снова.
ReceiptPrinter? sharedReceiptPrinter;

/// Включена облачная печать: в заведении есть касса «Печатать за всех»
/// (settings/integrations.printHub).
bool printHubOn = false;

/// У какой-то кассы есть свой принтер (USB, Windows): айфон печатает через неё.
bool kassaPrints = false;

/// SaaS: принтер этого устройства (USB через RawBT, принтер Windows)
/// главнее общего; без принтера и с облачной печатью — печать через кассу;
/// касса «Печатать за всех» с принтером начинает принимать задания.
Future<void> applyDevicePrinter() async {
  await DevicePrinterPrefs.load();
  pickDevicePrinter();
}

/// То же без чтения памяти устройства — после правки настроек на экране.
void pickDevicePrinter() {
  final own = DevicePrinterPrefs.printer() ?? sharedReceiptPrinter;
  if (DevicePrinterPrefs.hub) {
    activeReceiptPrinter = own;
    unawaited(DeviceName.label().then((l) => DevicePrinterPrefs.hub ? PrintHub.start(own, label: l) : null).catchError((Object _) => null));
    return;
  }
  PrintHub.stop();
  if (kIsWeb) {
    activeReceiptPrinter = printHubOn || kassaPrints || sharedReceiptPrinter != null ? HubReceiptPrinter() : null;
    return;
  }
  if (kSaasMode && AppScope.tenantId != null) {
    unawaited(PrintHub.start(own, webOnly: true).catchError((Object _) {}));
    if (DevicePrinterPrefs.printer() != null && !kassaPrints) {
      kassaPrints = true;
      unawaited(AppScope.col('settings').doc('integrations').set({'kassaPrints': true}, SetOptions(merge: true)).catchError((Object _) {}));
    }
  }
  activeReceiptPrinter = own ?? (printHubOn ? HubReceiptPrinter() : null);
}
