// Случайные цепочки действий кассы на сервере данных: открыть, добавить,
// убрать, скидка, пересадить, разделить, объединить, оплатить (и дважды сразу),
// вернуть, переоткрыть, потерянные ответы, без интернета. После каждой цепочки —
// законы: позиции не пропали и не задвоились, склад сошёлся с проданным и с
// журналом, оплата = счёт, стол занят ровно открытыми чеками.
//   CHAINS=2500 SEED=1 — большой прогон; по умолчанию 40 цепочек.
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 40))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/discount_card.dart';
import 'package:hookah_pos/models/inventory_models.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/services/net_status.dart';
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
final _chains = int.tryParse(Platform.environment['CHAINS'] ?? '') ?? 40;
final _seed = int.tryParse(Platform.environment['SEED'] ?? '') ?? 1;
const _who = 'Анна';

Future<void> _post(String path, Object body) => http.post(Uri.parse('$_url$path'), body: jsonEncode(body));

void main() {
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;
  late LocalFirestore db;
  late final fs = FirestoreService();
  late List<MenuItem> menu;
  final stock = <String>[];
  const server = GetOptions(source: Source.server);

  setUpAll(() async {
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('chain'), auth: _TestAuth());
    engine.start();
    db = LocalFirestore(engine);
    AppDb.debugUse(db, engine: engine);
    AppScope.enterTenant('tenantA');
    final tag = '$_seed-${DateTime.now().microsecondsSinceEpoch % 1000000}';
    for (final (name, unit) in [('Мука', InventoryUnit.kg), ('Сок', InventoryUnit.l), ('Кола', InventoryUnit.pcs)]) {
      final id = await fs.addInventoryItem(InventoryItem(id: '', name: '$name $tag', unit: unit, codes: const []));
      await AppScope.col('inventoryItems').doc(id).update({'quantity': 1000000, 'costPrice': 50});
      stock.add(id);
    }
    menu = [
      MenuItem(id: 'cf1$tag', categoryId: '', name: 'Блин', price: 150, recipePortions: 1, components: [
        MenuItemComponent(inventoryItemId: stock[0], weight: 70, weightUnit: InventoryUnit.g),
        MenuItemComponent(inventoryItemId: stock[1], weight: 33, weightUnit: InventoryUnit.ml),
      ]),
      MenuItem(id: 'cf2$tag', categoryId: '', name: 'Сок', price: 99.9, inventoryItemId: stock[1], weight: 250, weightUnit: InventoryUnit.ml),
      MenuItem(id: 'cf3$tag', categoryId: '', name: 'Кола', price: 180.55, inventoryItemId: stock[2], weight: 1, weightUnit: InventoryUnit.pcs),
    ];
    for (final m in menu) {
      await AppScope.col('menuItems').doc(m.id).set(m.toMap());
    }
    if (await fs.currentOpenShift() == null) {
      await AppScope.col('shifts').add({'openedAt': Timestamp.fromDate(DateTime.now()), 'openedBy': _who, 'status': 'open'});
    } // переоткрыть чек можно только в открытой смене
  });
  tearDownAll(() async {
    await _post('/__offline', {'on': false});
    await _post('/__dropReply', {'count': 0});
    NetStatus.online.value = true;
    engine.dispose();
  });

  Future<Map<String, dynamic>> raw(String path) async => (await AppScope.col(path.split('/').first).doc(path.split('/').last).get(server)).data() ?? const {};

  test('законы кассы держатся на случайных цепочках', () async {
    final rnd = Random(_seed);
    final trouble = <String>[];
    final done = <String, int>{}, refused = <String, int>{};
    // Сколько каждой позиции ушло со склада: по оплаченным и не возвращённым чекам.
    final sold = <String, int>{};
    final closedIds = <String>{};
    final sw = Stopwatch()..start();
    for (var c = 0; c < _chains; c++) {
      final log = <String>[];
      final tables = <String>['cfA$_seed-$c', 'cfB$_seed-$c'];
      for (final id in tables) {
        await fs.addTable(TableModel(id: id, name: 'Стол $id', x: 0.1, y: 0.1));
      }
      final ordered = <String, int>{};
      final all = <String>{};
      Future<SessionModel> live(String id) async => SessionModel.fromDoc(await AppScope.col('sessions').doc(id).get());
      Future<List<SessionModel>> open() async => [for (final id in all) await live(id)].where((s) => s.status == 'active').toList();
      Future<bool> pay(SessionModel s) => fs.closeSessionWithPayment(s.id, s.tableId,
          cash: 0, card: s.totalWithDiscount, comp: 0, orderItems: s.orderItems, employeeName: _who, expectedTotal: s.totalWithDiscount);
      Future<void> step(String name, Future<void> Function() run) async {
        log.add(name);
        try {
          await run().timeout(const Duration(seconds: 40));
          done[name] = (done[name] ?? 0) + 1;
        } on StateError catch (e) {
          log.add('  отказ: ${e.message}');
          final why = '$name: ${e.message}'.split(RegExp('[«0-9]')).first;
          refused[why] = (refused[why] ?? 0) + 1;
        } on TableFullException {
          log.add('  стол полон');
        } on TimeoutException {
          trouble.add('цепочка $c: «$name» висит 40 с\n${log.join('\n')}');
        } catch (e) {
          log.add('  сбой: $e');
          trouble.add('цепочка $c: «$name» упала: $e\n${log.join('\n')}');
        }
      }

      final steps = 5 + rnd.nextInt(8);
      for (var k = 0; k < steps && trouble.isEmpty; k++) {
        final now = await open();
        final s = now.isEmpty ? null : now[rnd.nextInt(now.length)];
        final lost = rnd.nextInt(12) == 0;
        if (lost) await _post('/__dropReply', {'count': 1});
        final dice = s == null ? 0 : rnd.nextInt(15);
        if (dice == 0) {
          await step('открыть', () async {
            final t = tables[rnd.nextInt(2)];
            all.add(await fs.openSession(table: TableModel.fromDoc(await AppScope.col('tables').doc(t).get()), employeeName: _who, guests: rnd.nextInt(5)));
          });
        } else if (dice <= 4) {
          final m = menu[rnd.nextInt(3)], q = 1 + rnd.nextInt(3);
          await step('добавить', () async {
            await fs.addOrderItem(s!.id, m, qty: q);
            ordered[m.id] = (ordered[m.id] ?? 0) + q;
          });
        } else if (dice == 5 && s!.orderItems.isNotEmpty) {
          final l = s.orderItems[rnd.nextInt(s.orderItems.length)];
          await step('убрать одну', () async {
            await fs.changeOrderItemQty(s.id, l.lineId, -1);
            ordered[l.menuItemId] = ordered[l.menuItemId]! - 1;
          });
        } else if (dice == 6) {
          final p = [0, 5, 7.5, 10, 33.33, 100][rnd.nextInt(6)].toDouble();
          await step('скидка', () => fs.applyDiscountCard(s!.id, p == 0 ? null : DiscountCard(id: 'dc$p', cardNumber: '1', guestName: 'Г', discountPercent: p)));
        } else if (dice == 7) {
          final to = tables.firstWhere((t) => t != s!.tableId);
          await step('пересадить', () => fs.moveSessionToTable(sessionId: s!.id, fromTableId: s.tableId, toTableId: to));
        } else if (dice == 8 && s!.orderItems.isNotEmpty) {
          final l = s.orderItems[rnd.nextInt(s.orderItems.length)];
          await step('разделить', () async {
            all.add(await fs.splitOffItems(sessionId: s.id, tableId: s.tableId, employeeName: _who, moveQty: {FirestoreService.splitKey(l): 1 + rnd.nextInt(l.qty)}));
          });
        } else if (dice == 9 && now.length > 1) {
          final other = now.firstWhere((x) => x.id != s!.id);
          await step('объединить', () => fs.mergeSessions(intoId: s!.id, fromId: other.id, employeeName: _who));
        } else if (dice <= 11 && s!.orderItems.isNotEmpty) {
          await step('оплатить', () async => pay(s));
        } else if (dice == 12 && s!.orderItems.isNotEmpty) {
          await step('оплатить дважды сразу', () async {
            final r = await Future.wait([pay(s), pay(s)].map((f) => f.then((v) => v, onError: (Object _) => false)));
            if (r.where((x) => x).length > 1) trouble.add('цепочка $c: чек закрыли дважды');
          });
        } else if (dice == 13 && s!.orderItems.isNotEmpty) {
          await step('оплатить без связи', () async {
            for (final m in menu) {
              await AppScope.col('menuItems').doc(m.id).get();
            }
            for (final i in stock) {
              await AppScope.col('inventoryItems').doc(i).get();
            }
            await engine.waitForPendingWrites();
            await _post('/__offline', {'on': true});
            NetStatus.online.value = false;
            try {
              await pay(s).timeout(const Duration(seconds: 10));
            } finally {
              await _post('/__offline', {'on': false});
              NetStatus.online.value = true;
              engine.reconnectNow();
            }
            await engine.waitForPendingWrites().timeout(const Duration(seconds: 25));
          });
        } else {
          final paid = [for (final id in all) await live(id)].where((x) => x.status == 'closed' && !x.refunded).toList();
          if (paid.isEmpty) continue;
          final p = paid[rnd.nextInt(paid.length)];
          if (rnd.nextBool()) {
            await step('вернуть', () async {
              if (await fs.refundSession(p.id, employeeName: _who)) await fs.restockRefundedSession(p.id, employeeName: _who);
            });
          } else {
            await step('переоткрыть', () async {
              final id = await fs.reopenSession(p, employeeName: _who);
              all.add(id);
              for (final i in p.orderItems) {
                ordered[i.menuItemId] = ordered[i.menuItemId]! + i.qty; // старый чек с возвратом тоже остаётся
              }
            });
          }
        }
        if (lost) await _post('/__dropReply', {'count': 0});
      }
      await engine.waitForPendingWrites().timeout(const Duration(seconds: 30));

      // 1. Позиции: сколько заказали (за вычетом убранного) — столько в чеках.
      final got = <String, int>{};
      for (final id in all) {
        final s = SessionModel.fromDoc(await AppScope.col('sessions').doc(id).get(server));
        for (final i in s.orderItems) {
          got[i.menuItemId] = (got[i.menuItemId] ?? 0) + i.qty;
        }
        if (s.status == 'closed') {
          closedIds.add(id);
          final paid = s.paymentCash + s.paymentCard + s.paymentTerminal + s.paymentComp;
          if ((paid - s.totalWithDiscount).abs() > 0.004) trouble.add('цепочка $c: чек $id: оплачено $paid, счёт ${s.totalWithDiscount}');
          if (!s.refunded) {
            for (final i in s.orderItems) {
              sold[i.menuItemId] = (sold[i.menuItemId] ?? 0) + i.qty;
            }
          }
        }
      }
      for (final m in menu) {
        if ((ordered[m.id] ?? 0) != (got[m.id] ?? 0)) trouble.add('цепочка $c: «${m.name}» заказали ${ordered[m.id]}, в чеках ${got[m.id]}');
      }
      // 2. Столы: заняты ровно открытыми чеками.
      for (final t in tables) {
        final d = await raw('tables/$t');
        final ids = {for (final x in d['activeSessionIds'] as List) '$x'};
        final want = {for (final s in await open()) if (s.tableId == t) s.id};
        if (ids.length != want.length || !ids.containsAll(want)) trouble.add('цепочка $c: стол $t числит $ids, открыты $want');
        if ((d['status'] == 'free') != want.isEmpty) trouble.add('цепочка $c: стол $t «${d['status']}», открытых ${want.length}');
      }
      // 3. Склад: остаток = было − продано. Раз в 20 цепочек — и с журналом.
      final use = [
        (sold[menu[0].id] ?? 0) * 0.07,
        (sold[menu[0].id] ?? 0) * 0.033 + (sold[menu[1].id] ?? 0) * 0.25,
        (sold[menu[2].id] ?? 0) * 1.0,
      ];
      for (var i = 0; i < 3; i++) {
        final q = ((await raw('inventoryItems/${stock[i]}'))['quantity'] as num).toDouble();
        if ((1000000 - use[i] - q).abs() > 1e-6) trouble.add('цепочка $c: склад $i: осталось $q, должно ${1000000 - use[i]}');
        if (c == _chains - 1) {
          final j = await AppScope.col('inventoryMovements').where('itemId', isEqualTo: stock[i]).get(server);
          final sum = j.docs.fold<double>(0, (a, d) => a + ((d.data()['delta'] as num?) ?? 0));
          if ((1000000 + sum - q).abs() > 1e-6) trouble.add('журнал склада $i: ${1000000 + sum}, остаток $q');
        }
      }
      if (engine.lastRejected.value != null) trouble.add('цепочка $c: сервер не принял запись: ${engine.lastRejected.value}');
      if (trouble.isNotEmpty) {
        fail('seed $_seed\n${trouble.join('\n')}\n--- шаги\n${log.join('\n')}');
      }
    }
    // ignore: avoid_print
    print('цепочек $_chains, seed $_seed, ${sw.elapsed.inSeconds} с, чеков закрыто ${closedIds.length}, действия: $done; отказы: $refused');
  });
}
