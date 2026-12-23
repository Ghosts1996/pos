// Склад на кассе (SaaS) с настоящим сервером данных: приход со сроком
// годности → плашка «срок кончается» по FIFO; акт разделки → остатки,
// цена выходов, строки журнала с общим actId, «как в прошлый раз».
//   node saas-gateway/test-data-harness.js 8787 &
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/processing_flow_test.dart
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 5))
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'support/harness_lock.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/inventory_models.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/services/invoice_photo_service.dart';
import 'package:hookah_pos/utils/stock_processing.dart';

class _TestAuth implements EngineAuth {
  _TestAuth(this.uid);
  @override
  final String uid;
  @override
  Future<String?> token({bool force = false}) async => 'test:$uid';
  @override
  Stream<String> get uidChanges => const Stream.empty();
}

final _url = Platform.environment['LOCAL_DB_URL'] ?? '';

void main() {
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;
  late Directory tmp;

  setUpAll(() {
    FieldValueRecorder.install();
    tmp = Directory.systemTemp.createTempSync('proc');
    engine = LocalEngine(baseUrl: _url, storageDir: tmp, auth: _TestAuth('ownerA'));
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
  });
  tearDownAll(() => engine.dispose());

  test('приход со сроком → «срок кончается»; разделка → остатки, цены, журнал', () async {
    final fs = FirestoreService();
    final tag = DateTime.now().microsecondsSinceEpoch;
    // Сливки: старая партия годна до завтра, новая — через неделю.
    final creamId = await fs.addInventoryItem(InventoryItem(id: '', name: 'Сливки $tag', unit: InventoryUnit.l, costPrice: 400));
    final now = DateTime.now();
    await fs.adjustInventoryQuantity(itemId: creamId, itemName: 'Сливки', unit: InventoryUnit.l, delta: 2, type: 'receipt',
        employeeName: 'Анна', unitCost: 390, expiresAt: now.add(const Duration(days: 1)));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await fs.adjustInventoryQuantity(itemId: creamId, itemName: 'Сливки', unit: InventoryUnit.l, delta: 2, type: 'receipt',
        employeeName: 'Анна', unitCost: 410, expiresAt: now.add(const Duration(days: 8)));
    await fs.adjustInventoryQuantity(itemId: creamId, itemName: 'Сливки', unit: InventoryUnit.l, delta: -1, type: 'writeoff', employeeName: 'Анна');
    final exp = (await fs.expiringStock()).where((e) => e.$1.id == creamId).toList();
    expect(exp.length, 1, reason: 'истекает только старая партия');
    expect(exp.first.$2.left, 1, reason: 'из 4 л осталось 3: 2 новых + 1 из старой');

    // Разделка: курица 10 кг по 220 → филе 4 кг (новое), бедро 3 кг (уже на складе по 300).
    final chickId = await fs.addInventoryItem(InventoryItem(id: '', name: 'Курица $tag', unit: InventoryUnit.kg, quantity: 12, costPrice: 220));
    final thighId = await fs.addInventoryItem(InventoryItem(id: '', name: 'Бедро $tag', unit: InventoryUnit.kg, quantity: 1, costPrice: 300));
    final items = {for (final i in await fs.inventoryItemsStream().first) i.id: i};
    final raw = items[chickId]!;
    final plan = planProcessing(raw, 10, [
      ProcessingOutput(name: 'Филе $tag', unit: InventoryUnit.kg, qty: 4, coef: 2),
      ProcessingOutput(itemId: thighId, name: items[thighId]!.name, unit: InventoryUnit.kg, qty: 3),
    ]);
    expect(plan.outputs.fold<double>(0, (s, o) => s + o.cost), closeTo(2200, 1e-9));
    final actId = await fs.processStock(raw: raw, take: 10, plan: plan, employeeName: 'Повар');

    final after = {for (final i in await fs.inventoryItemsStream().first) i.id: i};
    expect(after[chickId]!.quantity, closeTo(2, 1e-9));
    expect(after[thighId]!.quantity, closeTo(4, 1e-9));
    final fillet = after.values.firstWhere((i) => i.name == 'Филе $tag');
    expect(fillet.quantity, closeTo(4, 1e-9));
    expect(fillet.costPrice, plan.outputs[0].unitCost);
    // Бедро: средняя цена — 1 кг по 300 и 3 кг по цене разделки.
    final thighCost = plan.outputs[1].unitCost;
    expect(after[thighId]!.costPrice, closeTo((300 + 3 * thighCost) / 4, 0.01));

    final acts = await fs.processingActs();
    final act = acts.firstWhere((a) => a.id == actId);
    expect(act.raw!.itemId, chickId);
    expect(act.outs.length, 2);
    expect(act.ratioOf(act.outs.firstWhere((o) => o.itemId == thighId)), closeTo(0.3, 1e-9));
  });

  test('накладная по фото: средняя цена, новая позиция, срок, повтор накладной', () async {
    final fs = FirestoreService();
    final tag = DateTime.now().microsecondsSinceEpoch;
    // Уникальное слово (цифры при подборе не считаются): буквы из метки времени.
    final word = String.fromCharCodes('$tag'.split('').reversed.map((d) => 0x430 + int.parse(d)));
    final milkId = await fs.addInventoryItem(InventoryItem(id: '', name: 'Молоко $word', unit: InventoryUnit.ml, quantity: 2000, costPrice: 80));
    final doc = InvoiceDoc.fromServer({
      'supplier': {'name': 'ИП Петров', 'inn': '123456789012'},
      'number': 'N$tag', 'date': '04.12.2026',
      'lines': [
        {'name': 'Молоко $word 1л', 'qty': 12, 'unitLabel': 'л', 'price': 90},
        {'name': 'Сахар $word', 'qty': 5, 'unitLabel': 'кг', 'price': 70},
        {'name': 'Пакеты', 'qty': 100, 'unitLabel': 'шт', 'price': 2},
      ],
    });
    final stock = {for (final i in await fs.inventoryItemsStream().first) i.id: i};
    doc.matchTo(stock.values);
    expect(doc.lines[0].itemId, milkId);
    doc.lines[1].itemId = null; // «＋ Новая позиция склада»
    doc.lines[1].expires = DateTime.now().add(const Duration(days: 1));
    doc.lines[2].skip = true;
    expect(await InvoicePhotoService.alreadyPosted(doc), isFalse);
    final (n, created) = await InvoicePhotoService.post(doc, stock, employeeName: 'Анна');
    expect((n, created), (2, 1));
    // Новая позиция приходит потоком склада чуть позже — ждём до 3 с.
    var after = <String, InventoryItem>{};
    for (var k = 0; k < 30; k++) {
      after = {for (final i in await fs.inventoryItemsStream().first) i.id: i};
      if (after.values.any((i) => i.name == 'Сахар $word')) break;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(after[milkId]!.quantity, closeTo(14000, 1e-6));
    expect(after[milkId]!.costPrice, closeTo((2 * 80 + 12 * 90) / 14, 0.01));
    final sugar = after.values.firstWhere((i) => i.name == 'Сахар $word');
    expect(sugar.unit, InventoryUnit.kg);
    expect(sugar.costPrice, 70);
    expect(await InvoicePhotoService.alreadyPosted(doc), isTrue, reason: 'повтор накладной узнаётся');
    // Срок годности сахара (завтра) — в плашке «срок кончается».
    final exp = (await fs.expiringStock()).where((e) => e.$1.id == sugar.id).toList();
    expect(exp.single.$2.left, 5);
    // Провели не ту накладную: отменили строки — остаток и цена как были, срок
    // больше не мешает, и накладную можно провести заново.
    final rows = await AppScope.col('inventoryMovements').where('invoiceKey', isEqualTo: doc.key).get();
    expect(rows.docs.length, 2);
    for (final d in rows.docs) {
      await fs.cancelInventoryMovement(InventoryMovement.fromDoc(d), employeeName: 'Анна');
    }
    final back = InventoryItem.fromDoc(await AppScope.col('inventoryItems').doc(milkId).get());
    expect((back.quantity, back.costPrice), (2000, 80));
    expect((await fs.expiringStock()).where((e) => e.$1.id == sugar.id), isEmpty);
    expect(await InvoicePhotoService.alreadyPosted(doc), isFalse, reason: 'отменённая накладная — не повтор');
  });

  test('накладная вручную: новая позиция без названия — понятная ошибка; с названием — создаётся', () async {
    final fs = FirestoreService();
    final tag = DateTime.now().microsecondsSinceEpoch;
    final word = String.fromCharCodes('$tag'.split('').reversed.map((d) => 0x430 + int.parse(d)));
    final stock = {for (final i in await fs.inventoryItemsStream().first) i.id: i};
    final doc = InvoiceDoc.manual()
      ..supplier = 'ИП Сидоров'
      ..number = 'R$tag';
    doc.lines.add(InvoiceLine(name: '', qty: 3, unitLabel: 'кг', unit: InventoryUnit.kg, price: 120));
    await expectLater(InvoicePhotoService.post(doc, stock, employeeName: 'Анна'), throwsA(isA<StateError>()));
    doc.lines.first.name = 'Гречка $word';
    final (n, created) = await InvoicePhotoService.post(doc, stock, employeeName: 'Анна');
    expect((n, created), (1, 1));
    InventoryItem? made;
    for (var k = 0; k < 30 && made == null; k++) {
      made = (await fs.inventoryItemsStream().first).where((i) => i.name == 'Гречка $word').firstOrNull;
      if (made == null) await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(made!.quantity, 3);
    expect(made.costPrice, 120);
  });
}
