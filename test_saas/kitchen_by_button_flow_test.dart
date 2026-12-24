// «На кухню — только по кнопке» на сервере данных: позиция ждёт в счёте,
// «На кухню» отдаёт её экрану кухни; «Подать курс» тоже отправляет.
//   node saas-gateway/test-data-harness.js 8787 &
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/kitchen_by_button_flow_test.dart
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 5))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'support/harness_lock.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/client_models.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/models/reservation_model.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/services/guest_link_service.dart';
import 'package:hookah_pos/services/kitchen_print.dart';
import 'package:hookah_pos/services/printer_service.dart';
import 'package:hookah_pos/services/reservation_service.dart';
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
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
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

    // «+» в счёте — тоже новый заказ: кнопку не обходит.
    await fs.changeOrderItemQty(id, 'kb-soup', 1);
    s = await waitFor(fs, id, (s) => s.orderItems.firstWhere((i) => i.menuItemId == 'kb-soup').qty == 3);
    i = s.orderItems.firstWhere((i) => i.menuItemId == 'kb-soup');
    expect([i.draft, i.pending], [1, 2]);
    expect(await fs.releaseDrafts(id), 1);
    expect(await fs.releaseDrafts(id), 0);
  });

  test('услуга: «+» не вешает её на кухню', () async {
    final fs = FirestoreService();
    await AppScope.col('menuCategories').doc('kb-svc').set({'name': 'Разное', 'kind': 'service', 'order': 9});
    final table = TableModel(id: 'kb9', name: 'Стол КБ9', x: 0.6, y: 0.6);
    await fs.addTable(table);
    final id = await fs.openSession(table: table, employeeName: 'Тест Кассир');
    await fs.addOrderItem(id, MenuItem(id: 'kb-cork', categoryId: 'kb-svc', name: 'Пробковый сбор', price: 500));
    await waitFor(fs, id, (s) => s.orderItems.any((i) => i.menuItemId == 'kb-cork'));
    await fs.changeOrderItemQty(id, 'kb-cork', 1);
    final s = await waitFor(fs, id, (s) => s.orderItems.any((i) => i.menuItemId == 'kb-cork' && i.qty == 2));
    final i = s.orderItems.firstWhere((i) => i.menuItemId == 'kb-cork');
    expect([i.pending, i.unsent, i.served], [0, 0, 2]);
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

  test('заказ гостя приняли в чек — бегунок печатается сам, стол открывать не нужно', () async {
    final fs = FirestoreService();
    final got = BytesBuilder();
    final printer = await ServerSocket.bind('127.0.0.1', 9100);
    printer.listen((c) => c.listen(got.add, onDone: c.destroy));
    addTearDown(printer.close);
    kitchenByButton = true;
    printKitchenTickets = true;
    kitchenPrinterIp = '127.0.0.1';
    await AppScope.col('menuCategories').doc('kb-cat').set({'name': 'Горячее', 'kind': 'kitchen', 'order': 3});
    await AppScope.col('menuCategories').doc('kb-svc').set({'name': 'Разное', 'kind': 'service', 'order': 9});
    await AppScope.col('menuItems').doc('kb-g1').set(MenuItem(id: 'kb-g1', categoryId: 'kb-cat', name: 'Солянка', price: 420).toMap());
    await AppScope.col('menuItems').doc('kb-g2').set(MenuItem(id: 'kb-g2', categoryId: 'kb-svc', name: 'Плед', price: 100).toMap());
    final table = TableModel(id: 'kb5', name: 'Стол КБ5', x: 0.7, y: 0.7);
    await fs.addTable(table);
    final id = await fs.openSession(table: table, employeeName: 'Тест Кассир');
    // В счёте уже ждёт кнопки другая позиция — чужой заказ её не отправляет.
    await fs.addOrderItem(id, MenuItem(id: 'kb-soup', categoryId: 'kb-cat', name: 'Борщ', price: 390));
    final order = AppScope.col('guestOrders').doc('kb-order');
    // Заказ создаёт гость — от его имени кладём прямо в базу.
    await http.post(Uri.parse('$_url/__seed'), body: jsonEncode({
      'path': order.path,
      'data': {
        'sessionId': id, 'tableId': table.id, 'tableName': table.name, 'clientUid': '', 'status': 'new',
        'items': [
          {'menuItemId': 'kb-g1', 'name': 'x', 'price': 1, 'qty': 2},
          {'menuItemId': 'kb-g2', 'name': 'x', 'price': 1, 'qty': 1},
        ],
      },
      'times': {'createdAt': DateTime.now().millisecondsSinceEpoch},
    }));
    await GuestLinkService().acceptGuestOrder(GuestOrder.fromDoc(await order.get()), 'Тест Кассир');
    expect(await printAcceptedOrder(id), isNull);
    final s = await waitFor(fs, id, (s) => s.orderItems.any((i) => i.menuItemId == 'kb-g1' && i.sent == 2));
    final by = {for (final i in s.orderItems) i.menuItemId: i};
    expect(got.length, greaterThan(100), reason: 'бегунок вышел');
    expect([by['kb-soup']!.draft, by['kb-soup']!.sent], [1, 0]);
    expect([by['kb-g2']!.pending, by['kb-g2']!.served], [0, 1], reason: 'услугу не готовят');
    // Принтер выключили: заказ в счёте остаётся, кассиру — что не вышло.
    await printer.close();
    await fs.addOrderItem(id, MenuItem(id: 'kb-g1', categoryId: 'kb-cat', name: 'Солянка', price: 420));
    await fs.releaseDrafts(id);
    expect(await printAcceptedOrder(id), 'кухня');
  });

  test('предзаказ по брони: ждёт кнопки и печатается', () async {
    kitchenByButton = true;
    printKitchenTickets = true;
    kitchenPrinterIp = '192.168.1.50';
    final fs = FirestoreService();
    await AppScope.col('menuItems').doc('kb-g1').set(MenuItem(id: 'kb-g1', categoryId: 'kb-cat', name: 'Солянка', price: 420).toMap());
    final table = TableModel(id: 'kb6', name: 'Стол КБ6', x: 0.8, y: 0.8);
    await fs.addTable(table);
    final now = DateTime.now();
    final r = ReservationModel(id: 'kb-r', tableId: 'kb6', tableName: 'Стол КБ6', guestName: 'Гость', phone: '',
        guestsCount: 2, startTime: now, createdAt: now,
        preOrder: [OrderItem(menuItemId: 'kb-g1', name: 'x', price: 1, qty: 2)]);
    await AppScope.col('reservations').doc(r.id).set(r.toMap());
    final id = await ReservationService().seat(reservation: r, employeeName: 'Тест Кассир');
    var s = await waitFor(fs, id, (s) => s.orderItems.isNotEmpty);
    expect([s.orderItems.first.draft, s.orderItems.first.pending], [2, 0]);
    await fs.releaseDrafts(id);
    s = await waitFor(fs, id, (s) => s.orderItems.first.draft == 0);
    expect(s.orderItems.first.unsent, 2, reason: 'раньше бегунок на предзаказ не печатался');
  });
}
