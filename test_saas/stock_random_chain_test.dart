// Склад кассы под случайной нагрузкой (SaaS): приход, списание, «Приготовить»,
// продажа, возврат, разделка, отмена прихода — вперемешку, по два действия
// разом, с потерянными ответами сервера и работой без связи. В конце у каждого
// продукта остаток = начало + все строки журнала, цена — число ≥ 0.
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/stock_random_chain_test.dart
// Больше: STEPS=600 SEED=5
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 10))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/inventory_models.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/services/net_status.dart';
import 'package:hookah_pos/utils/stock_processing.dart';
import 'package:http/http.dart' as http;

import 'support/harness_lock.dart';

class _TestAuth implements EngineAuth {
  @override
  String get uid => 'ownerA';
  @override
  Future<String?> token({bool force = false}) async => 'test:ownerA';
  @override
  Stream<String> get uidChanges => const Stream.empty();
}

final _url = Platform.environment['LOCAL_DB_URL'] ?? '';
const _t = 'tenants/tenantA';
final _tag = '${DateTime.now().microsecondsSinceEpoch % 1000000}';

void main() {
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  final steps = int.tryParse(Platform.environment['STEPS'] ?? '') ?? 90;
  final seed = int.tryParse(Platform.environment['SEED'] ?? '') ?? 26;
  late LocalEngine engine;
  late LocalFirestore db;
  late FirestoreService fs;

  Future<void> post(String path, Object body) => http.post(Uri.parse('$_url$path'), body: jsonEncode(body));
  Future<void> sent() async {
    for (var i = 0; i < 400 && engine.pending.isNotEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(engine.pending, isEmpty, reason: 'очередь записей ушла');
  }

  setUpAll(() async {
    HttpOverrides.global = null;
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('rchain'), auth: _TestAuth());
    db = LocalFirestore(engine);
    AppDb.debugUse(db, engine: engine);
    fs = FirestoreService();
    engine.start();
    AppScope.enterTenant('tenantA');
    while (await fs.finishPendingStock() > 0) {}
  });
  tearDownAll(() async {
    await post('/__offline', {'on': false});
    engine.dispose();
  });

  test('без связи, два действия в одну секунду: приход не затирает списание', () async {
    final id = await fs.addInventoryItem(InventoryItem(id: '', name: 'Сахар $_tag', unit: InventoryUnit.kg, quantity: 10));
    final ref = db.doc('$_t/inventoryItems/$id');
    await ref.get();
    await post('/__offline', {'on': true});
    NetStatus.online.value = false;
    await ref.update({'quantity': FieldValue.increment(1)}).timeout(const Duration(seconds: 5), onTimeout: () {});
    var runs = 0;
    await db.runTransactionOffline((tx) async {
      final was = ((await tx.get(ref)).data()!['quantity'] as num).toDouble();
      // Между чтением и записью списали бой — своей записью этой же кассы.
      if (runs++ == 0) await ref.update({'quantity': FieldValue.increment(-3)}).timeout(const Duration(seconds: 5), onTimeout: () {});
      tx.update(ref, {'quantity': was + 5});
    });
    expect(runs, 2, reason: 'посчитали заново');
    await post('/__offline', {'on': false});
    NetStatus.online.value = true;
    engine.reconnectNow();
    await sent();
    expect((await ref.get(const GetOptions(source: Source.server))).data()!['quantity'], 13);
  });

  test('случайные действия склада: остаток = начало + журнал', () async {
    final rnd = Random(seed);
    double r3(double x) => (x * 1000).roundToDouble() / 1000;
    MenuItemComponent c(String id, double w, InventoryUnit u, [double loss = 0]) =>
        MenuItemComponent(inventoryItemId: id, weight: w, weightUnit: u, lossPercent: loss);
    Future<String> add(InventoryItem i) => fs.addInventoryItem(i);
    final beef = await add(InventoryItem(id: '', name: 'Говядина $_tag', unit: InventoryUnit.kg, costPrice: 900));
    final milk = await add(InventoryItem(id: '', name: 'Молоко $_tag', unit: InventoryUnit.ml, costPrice: 95.5));
    final egg = await add(InventoryItem(id: '', name: 'Яйцо $_tag', unit: InventoryUnit.pcs, costPrice: 11));
    final fillet = await add(InventoryItem(id: '', name: 'Филе $_tag', unit: InventoryUnit.g, costPrice: 0));
    final mix = await add(InventoryItem(
        id: '', name: 'Льезон $_tag', unit: InventoryUnit.ml, madeToOrder: true, recipeOutput: 300,
        recipe: [c(milk, 0.25, InventoryUnit.l), c(egg, 1, InventoryUnit.pcs)]));
    final soup = await add(InventoryItem(
        id: '', name: 'Суп $_tag', unit: InventoryUnit.l, recipeOutput: 2.5,
        recipe: [c(beef, 400, InventoryUnit.g, 12.5), c(mix, 100, InventoryUnit.ml)]));
    final ids = [beef, milk, egg, fillet, soup];
    Future<Map<String, dynamic>> doc(String path) async =>
        (await db.doc('$_t/$path').get(const GetOptions(source: Source.server))).data() ?? const {};
    Future<InventoryItem> item(String id) async => InventoryItem.fromMap(id, (await db.doc('$_t/inventoryItems/$id').get()).data()!);
    final dishId = await fs.addMenuItem(MenuItem(
        id: '', categoryId: 'c', name: 'Обед $_tag', price: 400,
        components: [c(soup, 300, InventoryUnit.ml), c(mix, 40, InventoryUnit.ml), c(fillet, 120, InventoryUnit.g, 5)]));
    final dish = MenuItem.fromMap({...await doc('menuItems/$dishId'), 'id': dishId});
    var tables = 0;
    final closed = <String>[];

    Future<void> sell(int qty) async {
      final t = TableModel(id: 'rnd${_tag}_${tables++}', name: 'Р$tables', x: 0.1, y: 0.1);
      await fs.addTable(t);
      final id = await fs.openSession(table: t, employeeName: 'Анна');
      await fs.addOrderItem(id, dish, qty: qty);
      final s = (await fs.sessionStream(id).firstWhere((s) => s != null && s.orderItems.isNotEmpty))!;
      final ok = await fs.closeSessionWithPayment(s.id, s.tableId,
          cash: s.totalWithDiscount, card: 0, comp: 0, orderItems: s.orderItems, employeeName: 'Анна', expectedTotal: s.totalWithDiscount);
      expect(ok, isTrue);
      closed.add(s.id);
    }

    Future<void> act() async {
      final id = ids[rnd.nextInt(ids.length)];
      final t = rnd.nextDouble();
      if (t < 0.25) {
        final it = await item(id);
        final qty = r3(rnd.nextDouble() * (it.unit == InventoryUnit.g || it.unit == InventoryUnit.ml ? 4000 : 9) + 0.001);
        return fs.adjustInventoryQuantity(
            itemId: id, itemName: it.name, unit: it.unit, delta: qty, type: 'receipt', employeeName: 'Анна', unitCost: r3(rnd.nextDouble() * 900 + 0.02), averageCost: true);
      }
      if (t < 0.4) {
        final it = await item(id);
        return fs.adjustInventoryQuantity(
            itemId: id, itemName: it.name, unit: it.unit, delta: -r3(rnd.nextDouble() * 2 + 0.001), type: 'writeoff', employeeName: 'Анна', reason: 'Порча');
      }
      if (t < 0.65) return sell(1 + rnd.nextInt(3));
      if (t < 0.77) return fs.producePrepared(await item(soup), r3(rnd.nextDouble() * 5 + 0.01), employeeName: 'Анна');
      if (t < 0.87) {
        final raw = await item(beef), out = await item(fillet);
        final take = r3(rnd.nextDouble() * 3 + 0.1);
        final plan = planProcessing(raw, take, [
          ProcessingOutput(itemId: fillet, name: out.name, unit: InventoryUnit.g, qty: (take * 700).roundToDouble(), coef: 2),
          ProcessingOutput(itemId: milk, name: 'Бульон', unit: InventoryUnit.kg, qty: r3(take * 0.2)),
        ].take(1).toList());
        await fs.processStock(raw: raw, take: take, plan: plan, employeeName: 'Анна');
        return;
      }
      if (closed.isEmpty) return;
      final sid = closed.removeAt(rnd.nextInt(closed.length));
      if (!NetStatus.online.value) return;
      await sent();
      await fs.refundSession(sid, employeeName: 'Анна');
      await fs.restockRefundedSession(sid, employeeName: 'Анна');
    }

    for (var i = 0; i < steps; i++) {
      final t = rnd.nextDouble();
      if (t < 0.12) await post('/__dropReply', {'count': 1});
      if (t > 0.85 && NetStatus.online.value) {
        await sent();
        await post('/__offline', {'on': true});
        NetStatus.online.value = false;
      } else if (!NetStatus.online.value && t < 0.5) {
        await post('/__offline', {'on': false});
        NetStatus.online.value = true;
        engine.reconnectNow();
      }
      // Второе действие — в ту же секунду: официант и администратор.
      await Future.wait([act(), if (rnd.nextDouble() < 0.35) act()]);
    }
    await post('/__offline', {'on': false});
    NetStatus.online.value = true;
    engine.reconnectNow();
    await sent();
    // Последнее действие могло дописывать склад после закрытия чека.
    await Future<void>.delayed(const Duration(milliseconds: 600));
    await sent();
    expect(engine.lastRejected.value, isNull);
    for (final id in ids) {
      final d = await doc('inventoryItems/$id');
      final s = await db.collection('$_t/inventoryMovements').where('itemId', isEqualTo: id).get(const GetOptions(source: Source.server));
      final sum = s.docs.fold<double>(0, (a, m) => a + (m.data()['delta'] as num).toDouble());
      final q = (d['quantity'] as num).toDouble(), cost = (d['costPrice'] as num?)?.toDouble() ?? 0;
      expect(q, closeTo(sum, 1e-4), reason: '${d['name']}: на складе $q, по журналу $sum (${s.docs.length} строк, seed $seed)');
      expect(cost.isFinite && cost >= 0, isTrue, reason: '${d['name']}: цена $cost');
    }
  });
}
