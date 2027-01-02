import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:image_picker/image_picker.dart';

import '../data/app_db.dart';
import '../models/inventory_models.dart';
import '../models/invoice_doc.dart';
import '../utils/money.dart';
import '../utils/invoice_code.dart';
import '../utils/invoice_match.dart';
import '../utils/parse.dart';
import '../utils/stock_codes.dart';
import '../utils/stock_expiry.dart';
import 'app_scope.dart';
import 'egais_bottles.dart';
import 'firestore_service.dart';
import 'gateway_api.dart';
import 'receipts_journal.dart';
import 'hookah/photo_prep.dart';

export '../models/invoice_doc.dart';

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

  /// Номер накладной в ЕГАИС; null — документ не оттуда.
  static String? egaisRegOf(InvoiceDoc doc) =>
      doc.via == 'egais' && doc.key.startsWith('egais|') && !doc.key.startsWith('egais|rests|') ? doc.key.substring(6) : null;

  /// Товар этой накладной уже стоит на складе: запоминаем за продуктами
  /// алкокоды и объём бутылки, количество и цены не трогаем. Строки без
  /// выбранного продукта пропускаем. Возвращает, сколько связали.
  static Future<int> link(InvoiceDoc doc, Map<String, InventoryItem> stock) async {
    final batch = AppDb.instance.batch();
    var n = 0;
    for (final l in doc.active) {
      final it = stock[l.itemId];
      if (it == null) continue;
      for (final c in l.codes) {
        batch.update(AppScope.col('inventoryItems').doc(it.id),
            FirestoreService.stockCodeFields(it, c, qty: l.unit == InventoryUnit.pcs && it.unit != InventoryUnit.pcs ? l.perOne(it) : null));
      }
      n++;
    }
    if (n == 0) throw StateError('Выберите хотя бы один товар склада');
    await FirestoreService.settled(batch.commit(), wait: const Duration(seconds: 20));
    final reg = egaisRegOf(doc);
    if (reg != null) await EgaisBottles.markLinked(reg, {for (final l in doc.active) if (stock[l.itemId] != null) ...l.codes});
    return n;
  }

  static Set<String> _codesOf(InvoiceDoc doc) => {for (final l in doc.active) ...l.codes};

  /// Часть накладной уже связали с товарами склада — остаётся принять
  /// остальное: связанные строки убираем, иначе остаток удвоится. Связали
  /// всю — не трогаем, [alreadyPosted] предупредит. Возвращает, сколько убрали.
  static Future<int> dropLinked(InvoiceDoc doc) async {
    final reg = egaisRegOf(doc);
    if (reg == null) return 0;
    try {
      final linked = await EgaisBottles.linkedCodes(reg, _codesOf(doc));
      final done = [for (final l in doc.active) if (l.codes.any(linked.contains)) l];
      if (done.length == doc.active.length) return 0;
      for (final l in done) {
        l.skip = true;
      }
      return done.length;
    } catch (_) {
      return 0;
    }
  }

  /// Эта накладная уже проводилась (тот же поставщик, номер и дата)?
  /// Приход отменили в истории продукта — её можно провести заново.
  static Future<bool> alreadyPosted(InvoiceDoc doc) async {
    if (doc.key.isEmpty) return false;
    try {
      final reg = egaisRegOf(doc);
      if (reg != null) {
        final linked = await EgaisBottles.linkedCodes(reg, _codesOf(doc));
        if (doc.active.any((l) => l.codes.any(linked.contains))) return true;
      }
      final snap = await AppScope.col('inventoryMovements').where('invoiceKey', isEqualTo: doc.key).limit(300).get();
      return snap.docs.any((d) => d.data()['cancelled'] != true);
    } catch (_) {
      return false;
    }
  }

  /// Как у нас называется поставщик с таким признаком; пусто — ещё не было.
  static Future<String> supplierOf(String memo) async {
    if (memo.isEmpty) return '';
    try {
      final snap = await AppScope.col('inventoryMovements').where('supplierCode', isEqualTo: memo).limit(50).get().timeout(const Duration(seconds: 4));
      final rows = [for (final d in snap.docs) InventoryMovement.fromDoc(d)]..sort((a, b) => b.createdAt.compareTo(a.createdAt));
      return rows.map((r) => r.supplier).firstWhere((s) => s.isNotEmpty, orElse: () => '');
    } catch (_) {
      return '';
    }
  }

  /// Записать в шапку то, что прочли с бумаги. Возвращает, что подставили.
  static Future<String> fillHead(InvoiceDoc doc, InvoiceCode c) async {
    final known = await supplierOf(c.memo), name = known.isNotEmpty ? known : c.supplier;
    if (name.isNotEmpty) doc.supplier = name;
    if (c.inn.isNotEmpty) doc.inn = c.inn;
    if (c.number.isNotEmpty) doc.number = c.number;
    if (c.date.isNotEmpty) doc.date = c.date;
    if (c.sum > 0) doc.paper = c.sum;
    if (c.memo.isNotEmpty) doc.memo = c.memo;
    final got = [
      if (name.isNotEmpty) name,
      if (c.number.isNotEmpty) '№ ${c.number}',
      if (c.date.isNotEmpty) 'от ${c.date}',
      if (c.sum > 0) 'на ${rub(c.sum)}',
    ].join(' ');
    return name.isEmpty && c.memo.isNotEmpty ? '$got. Поставщика впишите один раз, дальше касса узнает его по коду' : got;
  }

  /// По этому ветсертификату приход уже проводили?
  static Future<bool> vetPosted(String uuid) async {
    try {
      final snap = await AppScope.col('inventoryMovements').where('vetUuid', isEqualTo: uuid).limit(20).get();
      return snap.docs.any((d) => d.data()['cancelled'] != true);
    } catch (_) {
      return false;
    }
  }

  /// «Накладная (по фото) № 15 от 24.12.2026, ООО «Вода»» — так приход
  /// подписан в истории продукта.
  static String reasonOf(InvoiceDoc doc) {
    final how = switch (doc.via) {
      'manual' => ' (вручную)',
      'scan' => ' (сканером)',
      'egais' => ' ЕГАИС',
      'order' => ' по заказу',
      _ => ' (по фото)',
    };
    final from = doc.supplier.isEmpty ? '' : ', ${doc.supplier}';
    if (doc.number.isEmpty && doc.date.isEmpty && const {'scan', 'manual', 'order'}.contains(doc.via)) return 'Приход$how$from';
    return 'Накладная$how № ${doc.number.isEmpty ? '—' : doc.number} от ${doc.date.isEmpty ? '—' : doc.date}$from';
  }

  /// Провести приход: остатки приращением, средняя цена закупки, строка
  /// журнала с ценой партии, поставщиком и сроком годности; новые позиции
  /// создаются, коды упаковок запоминаются за продуктом. Одной пачкой — без
  /// связи уходит в очередь. Возвращает (приходовано строк, новых позиций).
  /// [shiftId] — открытая смена: деньги за товар взяли из её ящика.
  static Future<(int, int)> post(InvoiceDoc doc, Map<String, InventoryItem> stock, {String shiftId = '', required String employeeName}) async {
    final now = DateTime.now();
    final ts = Timestamp.fromDate(now);
    final batch = AppDb.instance.batch();
    final reason = reasonOf(doc);
    final memo = doc.supplier.isEmpty ? '' : doc.memo.isNotEmpty ? doc.memo : doc.inn.isEmpty ? '' : 'inn:${doc.inn}';
    final key = doc.key.isEmpty ? '${doc.via == 'scan' ? 'scan' : 'photo'}|${now.millisecondsSinceEpoch}' : doc.key;
    var added = 0;
    final moves = <String, Map<String, dynamic>>{};
    final col = AppScope.col('inventoryMovements');
    final current = {for (final e in stock.entries) e.key: e.value};
    // Новый товар двумя строками (две страницы, два короба) — один продукт.
    final fresh = <String, InventoryItem>{};
    for (final l in doc.active) {
      final extra = <String, dynamic>{
        'invoiceKey': key,
        if (doc.supplier.isNotEmpty) 'supplier': doc.supplier,
        if (l.sum > 0) 'lineTotal': l.sum,
        if (memo.isNotEmpty) 'supplierCode': memo,
        if (l.expires != null) 'expiresAt': ymdOf(l.expires!),
        if (l.vet.isNotEmpty) 'vetUuid': l.vet,
      };
      final known = l.itemId == null ? null : current[l.itemId];
      final name = l.name.trim();
      if (known == null && name.isEmpty) throw StateError('У новой позиции нет названия — впишите его или выберите позицию склада');
      final freshKey = '${name.toLowerCase()}|${(l.unit ?? InventoryUnit.pcs).name}';
      final it = known ?? fresh[freshKey];
      if (it == null) {
        final made = l.asNew, unit = made.unit;
        final got = l.inStock(made);
        if (got == null) throw StateError('«$name»: впишите, сколько ${unit.label} в одной упаковке');
        final cost = l.costFor(made);
        final ref = AppScope.col('inventoryItems').doc();
        final item = InventoryItem(
          id: ref.id,
          name: name,
          category: made.category,
          unit: unit,
          quantity: got,
          costPrice: cost,
          codes: l.codes.toList(),
          gtin: l.codes.where((c) => c.length == 14).firstOrNull ?? '',
          isMarked: l.honestSign,
        );
        batch.set(ref, {...FirestoreService.newStockItemMap(item), 'updatedAt': ts});
        moves[col.doc().id] = {
          'itemId': ref.id, 'itemName': name, 'unit': unit.name, 'type': 'receipt', 'delta': got,
          'resultingQty': got, 'reason': reason, 'unitCost': cost, 'employeeName': employeeName, 'createdAt': ts, ...extra,
        };
        current[ref.id] = item;
        fresh[freshKey] = item;
        added++;
        continue;
      }
      final delta = l.inStock(it);
      if (delta == null) {
        throw StateError(l.unit == InventoryUnit.pcs
            ? '«${l.name}»: остаток ведётся в «${it.unit.label}» — впишите, сколько в одной упаковке'
            : '«${l.name}»: в накладной ${l.unitLabel}, а на складе ${it.unit.label} — выберите другую позицию или «Новая позиция»');
      }
      final cost = l.costFor(it);
      final pu = it.unit.priceUnit;
      final was = it.quantity < 0 ? 0.0 : it.quantity;
      final avg = averageCost(it.unit.convertTo(was, pu), it.costPrice, it.unit.convertTo(delta, pu), cost);
      final after = tidy(it.quantity + delta);
      final codes = [for (final c in l.codes) if (!codesOf(it).contains(c)) c];
      final next = it.copyWith(quantity: after, costPrice: avg, codes: [...it.codes, ...codes]);
      current[it.id] = next;
      if (known == null) fresh[freshKey] = next;
      batch.update(AppScope.col('inventoryItems').doc(it.id), {
        'quantity': FieldValue.increment(delta),
        'costPrice': avg,
        if (codes.isNotEmpty) 'codes': FieldValue.arrayUnion(codes),
        // Бутылка, а остаток в литрах — запоминаем, сколько в ней.
        if (l.unit == InventoryUnit.pcs && it.unit != InventoryUnit.pcs)
          for (final c in codes) 'codeQty.$c': l.perOne(it)!,
        if (it.gtin.trim().isEmpty && codes.any((c) => c.length == 14)) 'gtin': codes.firstWhere((c) => c.length == 14),
        if (l.honestSign && !it.isMarked) 'isMarked': true,
        'updatedAt': ts,
      });
      moves[col.doc().id] = {
        'itemId': it.id, 'itemName': it.name, 'unit': it.unit.name, 'type': 'receipt', 'delta': delta,
        'resultingQty': after, 'reason': reason, if (cost > 0) 'unitCost': cost, 'prevCost': it.costPrice,
        'employeeName': employeeName, 'createdAt': ts, ...extra,
      };
      added++;
    }
    if (added == 0) throw StateError('Нечего приходовать — все строки пропущены');
    ReceiptsJournal.payOnReceive(batch, doc, moves, shiftId: shiftId, employeeName: employeeName, now: now);
    for (final e in moves.entries) {
      batch.set(col.doc(e.key), e.value);
    }
    await FirestoreService.settled(batch.commit(), wait: const Duration(seconds: 20));
    // Привезли то, чего не хватало, — блюдо сразу снова в продаже.
    FirestoreService().syncStopLists({
      for (final m in moves.values)
        if (current[m['itemId']] case final InventoryItem i) i.id: (i.quantity, i.unit),
    }).ignore();
    return (added, fresh.length);
  }
}
