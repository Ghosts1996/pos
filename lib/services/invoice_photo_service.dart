import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:image_picker/image_picker.dart';

import '../data/app_db.dart';
import 'net_status.dart';
import '../models/inventory_models.dart';
import '../utils/invoice_match.dart';
import '../utils/stock_expiry.dart';
import 'app_scope.dart';
import 'gateway_api.dart';
import 'hookah/photo_prep.dart';

/// Строка распознанной накладной (правится на кассе до проведения).
class InvoiceLine {
  String name;
  double qty;
  String unitLabel;
  InventoryUnit? unit;
  double price; // за единицу накладной, с НДС
  String? itemId; // позиция склада; null — новая позиция
  bool skip = false;
  DateTime? expires;
  InvoiceLine({required this.name, required this.qty, required this.unitLabel, required this.price, this.unit});
}

/// Распознанная (или введённая вручную) накладная.
class InvoiceDoc {
  String supplier;
  String inn;
  String number;
  String date;
  final List<InvoiceLine> lines;

  /// Как получены строки: ai — ИИ заведения, ocr — распознавание на сервере
  /// без ИИ, text — текст PDF, manual — введены на кассе.
  final String via;
  InvoiceDoc({this.supplier = '', this.inn = '', this.number = '', this.date = '', required this.lines, this.via = 'ai'});

  /// Пустая накладная для ввода вручную (без снимка, без ИИ и без связи).
  factory InvoiceDoc.manual() => InvoiceDoc(lines: [], via: 'manual');

  /// Ключ против повторного проведения — как в кабинете (upd-import).
  String get key => number.isEmpty ? '' : [inn.isNotEmpty ? inn : supplier, number, date].join('|');

  factory InvoiceDoc.fromServer(Map<String, dynamic> d) {
    final sup = (d['supplier'] as Map?) ?? const {};
    return InvoiceDoc(
      supplier: (sup['name'] ?? '').toString(),
      inn: (sup['inn'] ?? '').toString(),
      number: (d['number'] ?? '').toString(),
      date: (d['date'] ?? '').toString(),
      via: (d['via'] ?? 'ai').toString(),
      lines: [
        for (final l in (d['lines'] as List? ?? const []))
          if (l is Map)
            InvoiceLine(
              name: (l['name'] ?? '').toString(),
              qty: ((l['qty'] as num?) ?? 0).toDouble(),
              unitLabel: (l['unitLabel'] ?? '').toString(),
              unit: unitFromLabel((l['unitLabel'] ?? '').toString()),
              price: ((l['price'] as num?) ?? 0).toDouble(),
            ),
      ],
    );
  }

  /// Подобрать позиции склада по названию и единице.
  void matchTo(Iterable<InventoryItem> items) {
    for (final l in lines) {
      l.itemId = matchStockItem(l.name, l.unit, items)?.id;
    }
  }
}

/// Приход по фото бумажной накладной на кассе (только SaaS): снимки →
/// сервер (/invoiceImportAi заданием: ИИ заведения, без ИИ — распознавание
/// на сервере) → проверка на кассе → приход теми же строками журнала, что у
/// кабинета. Или строки вручную — без снимка и без связи.
class InvoicePhotoService {
  InvoicePhotoService._();

  /// Запрос к серверу (тесты подменяют).
  static Future<Map<String, dynamic>> Function(String path, Map<String, dynamic> body, Duration timeout) gatewayPost =
      GatewayApi.post;
  static Duration pollEvery = const Duration(seconds: 3);

  /// 1–4 снимка одной накладной → распознанная накладная.
  static Future<InvoiceDoc> recognize(List<XFile> photos) async {
    final list = photos.take(4).toList();
    if (list.isEmpty) throw GatewayException('Нет снимков');
    final budget = 940000 ~/ list.length;
    final pages = <Map<String, dynamic>>[];
    for (final p in list) {
      final bytes = await p.readAsBytes();
      final prepared = await preparePhoto(bytes, maxSide: list.length > 1 ? 1600 : 2048, maxBase64: budget).catchError((Object _) => null);
      final data = prepared?.base64 ?? base64Encode(bytes);
      if (data.length > budget + 20000) {
        throw GatewayException('Снимки слишком подробные — сделайте меньше снимков');
      }
      pages.add({'mediaType': prepared?.mediaType ?? 'image/jpeg', 'data': data});
    }
    return recognizePages(pages);
  }

  /// Распознать подготовленные снимки (для тестов — без камеры).
  static Future<InvoiceDoc> recognizePages(List<Map<String, dynamic>> pages) async {
    final start = await gatewayPost('invoiceImportAi', {'action': 'start', 'pages': pages}, const Duration(seconds: 90));
    final job = start['job'];
    if (job is! String || job.isEmpty) {
      // Сервер старой версии ответил сразу накладной.
      if (start['doc'] is Map) return InvoiceDoc.fromServer(Map<String, dynamic>.from(start['doc'] as Map));
      throw GatewayException('Сервер не принял снимок — попробуйте ещё раз');
    }
    final until = DateTime.now().add(const Duration(minutes: 4));
    var misses = 0;
    while (DateTime.now().isBefore(until)) {
      await Future<void>.delayed(pollEvery);
      Map<String, dynamic> r;
      try {
        r = await gatewayPost('invoiceImportAi', {'action': 'result', 'job': job}, const Duration(seconds: 25));
      } on GatewayException catch (e) {
        if (!e.message.startsWith('Нет связи') || ++misses > 10) rethrow;
        continue;
      }
      misses = 0;
      switch (r['status']) {
        case 'done':
          return InvoiceDoc.fromServer(Map<String, dynamic>.from(r['doc'] as Map));
        case 'failed':
          throw GatewayException((r['error'] ?? 'Накладная не прочитана').toString());
      }
    }
    throw GatewayException('Накладная читается дольше 4 минут — сфотографируйте по одной странице или введите вручную');
  }

  /// Эта накладная уже проводилась (тот же поставщик, номер и дата)?
  /// Приход отменили в истории продукта — её можно провести заново.
  static Future<bool> alreadyPosted(InvoiceDoc doc) async {
    if (doc.key.isEmpty) return false;
    try {
      final snap = await AppScope.col('inventoryMovements').where('invoiceKey', isEqualTo: doc.key).limit(300).get();
      return snap.docs.any((d) => d.data()['cancelled'] != true);
    } catch (_) {
      return false;
    }
  }

  /// Провести приход: остатки приращением, средняя цена закупки, строка
  /// журнала с ценой партии, поставщиком и сроком годности; новые позиции
  /// создаются. Одной пачкой — без связи уходит в очередь.
  /// Возвращает (приходовано строк, новых позиций).
  static Future<(int, int)> post(InvoiceDoc doc, Map<String, InventoryItem> stock, {required String employeeName}) async {
    final now = DateTime.now();
    final ts = Timestamp.fromDate(now);
    final batch = AppDb.instance.batch();
    final reason = 'Накладная (${doc.via == 'manual' ? 'вручную' : 'по фото'}) № ${doc.number.isEmpty ? '—' : doc.number} от ${doc.date.isEmpty ? '—' : doc.date}'
        '${doc.supplier.isEmpty ? '' : ', ${doc.supplier}'}';
    final key = doc.key.isEmpty ? 'photo|${now.millisecondsSinceEpoch}' : doc.key;
    var added = 0, created = 0;
    final current = {for (final e in stock.entries) e.key: e.value};
    for (final l in doc.lines) {
      if (l.skip || !(l.qty > 0)) continue;
      final extra = <String, dynamic>{
        'invoiceKey': key,
        if (doc.supplier.isNotEmpty) 'supplier': doc.supplier,
        if (l.expires != null) 'expiresAt': ymdOf(l.expires!),
      };
      final it = l.itemId == null ? null : current[l.itemId];
      if (it == null && l.name.trim().isEmpty) throw StateError('У новой позиции нет названия — впишите его или выберите позицию склада');
      if (it == null) {
        final unit = l.unit ?? InventoryUnit.pcs;
        final cost = costPerPriceUnit(l.price, unit, unit);
        final ref = AppScope.col('inventoryItems').doc();
        batch.set(ref, {
          ...InventoryItem(id: ref.id, name: l.name.trim(), unit: unit, quantity: l.qty, costPrice: cost).toMap(),
          'updatedAt': ts,
        });
        batch.set(AppScope.col('inventoryMovements').doc(), {
          'itemId': ref.id, 'itemName': l.name.trim(), 'unit': unit.name, 'type': 'receipt', 'delta': l.qty,
          'resultingQty': l.qty, 'reason': reason, 'unitCost': cost, 'employeeName': employeeName, 'createdAt': ts, ...extra,
        });
        created++;
        continue;
      }
      final delta = convertQty(l.qty, l.unit ?? it.unit, it.unit);
      if (delta == null) {
        throw StateError('«${l.name}»: в накладной ${l.unitLabel}, а на складе ${it.unit.label} — выберите другую позицию или «Новая позиция»');
      }
      final cost = costPerPriceUnit(l.price, l.unit ?? it.unit, it.unit);
      final pu = it.unit.priceUnit;
      final was = it.quantity < 0 ? 0.0 : it.quantity;
      final avg = averageCost(it.unit.convertTo(was, pu), it.costPrice, it.unit.convertTo(delta, pu), cost);
      final after = it.quantity + delta;
      current[it.id] = it.copyWith(quantity: after, costPrice: avg);
      batch.update(AppScope.col('inventoryItems').doc(it.id), {'quantity': FieldValue.increment(delta), 'costPrice': avg, 'updatedAt': ts});
      batch.set(AppScope.col('inventoryMovements').doc(), {
        'itemId': it.id, 'itemName': it.name, 'unit': it.unit.name, 'type': 'receipt', 'delta': delta,
        'resultingQty': after, 'reason': reason, if (cost > 0) 'unitCost': cost, 'prevCost': it.costPrice,
        'employeeName': employeeName, 'createdAt': ts, ...extra,
      });
      added++;
    }
    if (added + created == 0) throw StateError('Нечего приходовать — все строки пропущены');
    if (!NetStatus.online.value) {
      batch.commit().catchError((Object _) {});
    } else {
      await batch.commit();
    }
    return (added + created, created);
  }
}
