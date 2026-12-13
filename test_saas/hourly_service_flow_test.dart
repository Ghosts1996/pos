// Услуги и почасовая позиция на сервере данных: услуга сразу «подана»,
// почасовая не добавляется второй раз, следующий час встаёт сам.
//   node saas-gateway/test-data-harness.js 8787 &
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/hourly_service_flow_test.dart
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 5))
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'support/harness_lock.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';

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

  setUpAll(() {
    FieldValueRecorder.install();
    final dir = Directory.systemTemp.createTempSync('hourly');
    engine = LocalEngine(baseUrl: _url, storageDir: dir, auth: _TestAuth('ownerA'));
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
  });
  tearDownAll(() => engine.dispose());

  Future<SessionModel> waitFor(FirestoreService fs, String id, bool Function(SessionModel) ok) =>
      fs.sessionStream(id).where((s) => s != null && ok(s)).map((s) => s!).first.timeout(const Duration(seconds: 10));

  test('услуга без кухни, почасовая кабинка: час встаёт сам', () async {
    final fs = FirestoreService();
    await AppScope.col('menuCategories').doc('hsvc').set({'name': 'Разное', 'kind': 'service', 'order': 9});
    final table = TableModel(id: 'hour1', name: 'Кабинка 1', x: 0.3, y: 0.3);
    await fs.addTable(table);
    final id = await fs.openSession(table: table, employeeName: 'Тест Кассир', guests: 2);

    await fs.addOrderItem(id, MenuItem(id: 'h-cork', categoryId: 'hsvc', name: 'Пробковый сбор', price: 700));
    var s = await waitFor(fs, id, (s) => s.orderItems.any((i) => i.menuItemId == 'h-cork'));
    final cork = s.orderItems.firstWhere((i) => i.menuItemId == 'h-cork');
    expect(cork.kind, 'service');
    expect(cork.unsent, 0, reason: 'услуга не уходит бегунком');
    expect(cork.pending, 0, reason: 'и не висит на кухне');

    await fs.addOrderItem(id, MenuItem(id: 'h-cab', categoryId: 'hsvc', name: 'Кабинка', price: 500, hourly: true));
    s = await waitFor(fs, id, (s) => s.orderItems.any((i) => i.menuItemId == 'h-cab'));
    var cab = s.orderItems.firstWhere((i) => i.menuItemId == 'h-cab');
    expect(cab.hourly, isTrue);
    expect(cab.qty, 1);

    // Второе нажатие — не вторая кабинка.
    await fs.addOrderItem(id, MenuItem(id: 'h-cab', categoryId: 'hsvc', name: 'Кабинка', price: 500, hourly: true));
    await Future<void>.delayed(const Duration(milliseconds: 500));
    s = (await fs.sessionStream(id).first)!;
    expect(s.orderItems.where((i) => i.menuItemId == 'h-cab').single.qty, 1);

    // Кабинку взяли 2 ч 10 мин назад — пересчёт ставит 3 часа (1 500 ₽).
    final items = [
      for (final i in s.orderItems)
        if (i.menuItemId == 'h-cab')
          OrderItem.fromMap({...i.toMap(), 'since': DateTime.now().subtract(const Duration(hours: 2, minutes: 10)).millisecondsSinceEpoch})
        else
          i,
    ];
    await AppScope.col('sessions').doc(id).update({'orderItems': items.map((e) => e.toMap()).toList()});
    await waitFor(fs, id, (s) => s.orderItems.any((i) => i.menuItemId == 'h-cab' && i.since!.isBefore(DateTime.now().subtract(const Duration(hours: 2)))));
    await fs.syncServiceLine(id);
    s = await waitFor(fs, id, (s) => s.orderItems.firstWhere((i) => i.menuItemId == 'h-cab').qty == 3);
    cab = s.orderItems.firstWhere((i) => i.menuItemId == 'h-cab');
    expect(cab.total, 1500);
    expect(cab.unsent, 0);
  });
}
