// «Что заказать» на сервере данных: стоп → заявка → приход → заявка пуста.
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/purchase_flow_test.dart
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 2))
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'support/harness_lock.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/inventory_models.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/services/invoice_photo_service.dart';
import 'package:hookah_pos/services/purchase_service.dart';
import 'package:hookah_pos/utils/purchase_plan.dart';

class _TestAuth implements EngineAuth {
  @override
  String get uid => 'ownerA';
  @override
  Future<String?> token({bool force = false}) async => 'test:ownerA';
  @override
  Stream<String> get uidChanges => const Stream.empty();
}

final _url = Platform.environment['LOCAL_DB_URL'] ?? '';

MenuItemComponent _c(String id, double w, InventoryUnit u) => MenuItemComponent(inventoryItemId: id, weight: w, weightUnit: u);

void main() {
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;

  setUpAll(() {
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('buy'), auth: _TestAuth());
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
  });
  tearDownAll(() => engine.dispose());

  test('продали последнее — блюдо в стопе и продукт в заявке; привезли — заявка пуста', () async {
    final fs = FirestoreService();
    final cream = await fs.addInventoryItem(InventoryItem(
        id: '', name: 'Сливки для заявки', category: '', unit: InventoryUnit.l, quantity: 0.1, costPrice: 400));
    await AppScope.col('menuItems').doc('buy-pasta').set(MenuItem(
        id: 'buy-pasta', categoryId: 'c', name: 'Паста для заявки', price: 590, components: [_c(cream, 100, InventoryUnit.ml)]).toMap());
    await fs.adjustInventoryQuantity(itemId: cream, itemName: 'Сливки для заявки', unit: InventoryUnit.l, delta: -0.1, type: 'writeoff', reason: 'продажа', employeeName: 'Анна');
    await engine.waitForPendingWrites().timeout(const Duration(seconds: 10));
    (double, List<String>)? line;
    for (var n = 0; n < 40 && line == null; n++) {
      final plan = (await PurchaseData.load()).plan(3);
      final l = plan.lines.where((l) => l.item.id == cream).firstOrNull;
      if (l != null && plan.stopped.contains('Паста для заявки')) line = (l.order, l.dishes);
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(line?.$1, 1, reason: 'на 10 порций по 100 мл');
    expect(line?.$2, ['Паста для заявки']);
    await fs.adjustInventoryQuantity(itemId: cream, itemName: 'Сливки для заявки', unit: InventoryUnit.l, delta: 5, type: 'receipt', reason: 'приход', employeeName: 'Анна');
    await engine.waitForPendingWrites().timeout(const Duration(seconds: 10));
    final after = (await PurchaseData.load()).plan(3);
    expect(after.lines.where((l) => l.item.id == cream), isEmpty);
  });

  test('заказали — второй раз не просим; приняли по заказу — остаток, поставщик и заказ закрыт', () async {
    final fs = FirestoreService();
    final gin = await fs.addInventoryItem(InventoryItem(
        id: '', name: 'Джин заказной 0,7 л', category: '', unit: InventoryUnit.ml, quantity: 100, minQuantity: 700, costPrice: 2000));
    await PurchaseData.setSupplier(gin, 'Винный склад');
    await engine.waitForPendingWrites().timeout(const Duration(seconds: 10));
    PurchaseLine? of(PurchaseData d) => d.plan(3).lines.where((l) => l.item.id == gin).firstOrNull;
    var d = await PurchaseData.load();
    final line = of(d)!;
    expect([line.order, line.pack, line.supplier], [1400, 700, 'Винный склад']);
    final id = PurchaseData.placeOrders([line]).single;
    await engine.waitForPendingWrites().timeout(const Duration(seconds: 10));
    d = await PurchaseData.load();
    expect(of(d), isNull, reason: 'две бутылки уже едут');
    final order = d.orders.singleWhere((o) => o.id == id);
    final doc = order.toInvoice(d.stock);
    expect([doc.lines.single.qty, doc.lines.single.unit, doc.lines.single.price], [2, InventoryUnit.pcs, 1400]);
    await InvoicePhotoService.post(doc, d.stock, employeeName: 'Анна');
    await engine.waitForPendingWrites().timeout(const Duration(seconds: 10));
    d = await PurchaseData.load();
    expect(d.stock[gin]!.quantity, 1500);
    expect(d.orders.where((o) => o.id == id), isEmpty, reason: 'приехал — в пути его нет');
    await engine.waitForPendingWrites().timeout(const Duration(seconds: 10));
    expect((await AppScope.col('purchaseOrders').doc(id).get()).data()?['status'], 'received');
  });

}
