// «На кухню — только по кнопке» на сервере данных: позиция ждёт в счёте,
// «На кухню» отдаёт её экрану кухни; «Подать курс» тоже отправляет.
//   node saas-gateway/test-data-harness.js 8787 &
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/kitchen_by_button_flow_test.dart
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
import 'package:hookah_pos/services/printer_service.dart';
import 'package:hookah_pos/utils/kitchen_mode.dart';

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
    final dir = Directory.systemTemp.createTempSync('kbtn');
    engine = LocalEngine(baseUrl: _url, storageDir: dir, auth: _TestAuth('ownerA'));
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
  });
  tearDownAll(() {
    kitchenByButton = false;
    kitchenPrinterIp = '';
    printKitchenTickets = false;
    engine.dispose();
  });

  Future<SessionModel> waitFor(FirestoreService fs, String id, bool Function(SessionModel) ok) =>
      fs.sessionStream(id).where((s) => s != null && ok(s)).map((s) => s!).first.timeout(const Duration(seconds: 10));

  test('позиция ждёт кнопки, «На кухню» отправляет', () async {
    final fs = FirestoreService();
    kitchenByButton = true;
    printKitchenTickets = true;
    kitchenPrinterIp = '192.168.1.50';
    await AppScope.col('menuCategories').doc('kb-cat').set({'name': 'Горячее', 'kind': 'kitchen', 'order': 3});
    final table = TableModel(id: 'kb1', name: 'Стол КБ', x: 0.4, y: 0.4);
    await fs.addTable(table);
    final id = await fs.openSession(table: table, employeeName: 'Тест Кассир', guests: 2);
    final soup = MenuItem(id: 'kb-soup', categoryId: 'kb-cat', name: 'Борщ', price: 390);
    await fs.addOrderItem(id, soup, qty: 2);
    var s = await waitFor(fs, id, (s) => s.orderItems.any((i) => i.menuItemId == 'kb-soup'));
    var i = s.orderItems.firstWhere((i) => i.menuItemId == 'kb-soup');
    expect(i.draft, 2);
    expect(i.pending, 0, reason: 'кухня ещё не видит');

    // Убрать до отправки — просто минус, без отмены на кухне.
    await fs.changeOrderItemQty(id, 'kb-soup', -1);
    s = await waitFor(fs, id, (s) => s.orderItems.firstWhere((i) => i.menuItemId == 'kb-soup').qty == 1);
    expect(s.orderItems.firstWhere((i) => i.menuItemId == 'kb-soup').draft, 1);

    expect(await fs.releaseDrafts(id), 1);
    s = await waitFor(fs, id, (s) => s.orderItems.firstWhere((i) => i.menuItemId == 'kb-soup').draft == 0);
    i = s.orderItems.firstWhere((i) => i.menuItemId == 'kb-soup');
    expect(i.pending, 1);
    expect(i.unsent, 1, reason: 'теперь на неё печатается бегунок');

    // Ещё одна штука той же строки снова ждёт кнопки, отправленная — на кухне.
    await fs.addOrderItem(id, soup);
    s = await waitFor(fs, id, (s) => s.orderItems.firstWhere((i) => i.menuItemId == 'kb-soup').qty == 2);
    i = s.orderItems.firstWhere((i) => i.menuItemId == 'kb-soup');
    expect(i.draft, 1);
    expect(i.pending, 1);
    expect(await fs.releaseDrafts(id), 1);
    expect(await fs.releaseDrafts(id), 0);
  });

  test('у цеха нет своего принтера — позиция сразу в работе, без кнопки', () async {
    final fs = FirestoreService();
    kitchenByButton = true;
    printKitchenTickets = true;
    kitchenPrinterIp = '192.168.1.50';
    barPrinterIp = '';
    hookahPrinterIp = '';
    await AppScope.col('menuCategories').doc('kb-hk').set({'name': 'Миксы', 'kind': 'hookah', 'order': 4});
    final table = TableModel(id: 'kb2', name: 'Стол КБ2', x: 0.5, y: 0.5);
    await fs.addTable(table);
    final id = await fs.openSession(table: table, employeeName: 'Тест Кассир', guests: 2);
    await fs.addOrderItem(id, MenuItem(id: 'kb-mix', categoryId: 'kb-hk', name: 'Микс ягодный', price: 1000));
    final s = await waitFor(fs, id, (s) => s.orderItems.any((i) => i.menuItemId == 'kb-mix'));
    final i = s.orderItems.firstWhere((i) => i.menuItemId == 'kb-mix');
    expect(i.draft, 0, reason: 'принтера кальянов и бара нет — ничего не ждёт кнопки');
    expect(i.pending, 1);
    expect(stationHasPrinter('hookah'), isFalse);
    barPrinterIp = '192.168.1.51';
    expect(stationHasPrinter('hookah'), isTrue, reason: 'кальяны печатают на барный');
    printKitchenTickets = false;
    expect(stationHasPrinter('hookah'), isFalse, reason: 'бегунки выключены — адрес принтера не в счёт');
    barPrinterIp = '';
    printKitchenTickets = true;
  });
}
