// Разделить и объединить счета, пересадить из кабинки — на сервере данных.
//   node saas-gateway/test-data-harness.js 8787 &
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/split_merge_flow_test.dart
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 3))
library;

import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/harness_lock.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/models/reservation_model.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/services/reservation_service.dart';
import 'package:hookah_pos/services/wallet_service.dart';
import 'package:hookah_pos/utils/hourly.dart';
import 'package:hookah_pos/utils/service_charge.dart';
import 'package:hookah_pos/utils/table_deposit.dart';

class _TestAuth implements EngineAuth {
  @override
  String get uid => 'ownerA';
  @override
  Future<String?> token({bool force = false}) async => 'test:ownerA';
  @override
  Stream<String> get uidChanges => const Stream.empty();
}

final _url = Platform.environment['LOCAL_DB_URL'] ?? '';

void main() {
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;
  late final fs = FirestoreService();
  const who = 'Тест Кассир';
  var n = 0;

  setUpAll(() {
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('split'), auth: _TestAuth());
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
  });
  tearDown(() {
    HourlySettings.apply({'enabled': false});
    ServiceCharge.apply(null);
    WalletSettings.apply(null);
  });
  tearDownAll(() => engine.dispose());

  Future<Map<String, dynamic>> raw(String path) async =>
      (await AppDb.instance.doc('tenants/tenantA/$path').get(const GetOptions(source: Source.server))).data()!;
  Future<SessionModel> check(String id) async =>
      SessionModel.fromDoc(await AppScope.col('sessions').doc(id).get(const GetOptions(source: Source.server)));

  Future<TableModel> table({double hourly = 0, double deposit = 0}) async {
    final t = TableModel(id: 'sm${++n}', name: 'Стол $n', x: 0.1, y: 0.1);
    await fs.addTable(t);
    await AppScope.col('tables').doc(t.id).update({
      'activeSessionIds': <String>[],
      if (hourly > 0) 'hourlyPrice': hourly,
      if (deposit > 0) 'deposit': deposit,
    });
    return TableModel.fromDoc(await AppScope.col('tables').doc(t.id).get(const GetOptions(source: Source.server)));
  }

  MenuItem dish(String id, double price) => MenuItem(id: id, categoryId: '', name: 'Блюдо $id', price: price);
  Future<String> open(TableModel t, Map<String, (double, int)> what, {int guests = 0}) async {
    final id = await fs.openSession(table: t, employeeName: who, guests: guests);
    for (final e in what.entries) {
      await fs.addOrderItem(id, dish(e.key, e.value.$1), qty: e.value.$2);
    }
    return id;
  }

  Future<String> split(String id, String tableId, Map<String, int> qty) async {
    final s = await check(id);
    return fs.splitOffItems(
        sessionId: id,
        tableId: tableId,
        employeeName: who,
        moveQty: {for (final i in s.orderItems) if (qty[i.menuItemId] != null) FirestoreService.splitKey(i): qty[i.menuItemId]!});
  }

  test('учебный счёт остаётся учебным, отказ от процента — отказом', () async {
    final t = await table();
    final id = await open(t, {'a': (100, 2), 'b': (50, 1)});
    await AppScope.col('sessions').doc(id).update({'training': true, 'serviceOff': true});
    final part = await split(id, t.id, {'a': 1});
    final d = await raw('sessions/$part');
    expect([d['training'], d['serviceOff'], d['splitFrom']], [true, true, id]);
    expect((await check(part)).training, isTrue);
  });

  test('депозит стола — один на всю компанию, а не на каждую часть счёта', () async {
    WalletSettings.apply({'tableDepositOn': true, 'tableDepositBurn': true});
    final t = await table(deposit: 5000);
    final id = await open(t, {'a': (2000, 3)});
    final part = await split(id, t.id, {'a': 1});
    double lost(SessionModel s) => s.orderItems.where(TableDeposit.isLine).fold(0.0, (a, i) => a + i.total);
    await fs.syncTableDepositLine(id, t.id);
    await fs.syncTableDepositLine(part, t.id);
    expect([lost(await check(id)), lost(await check(part))], [0, 0], reason: 'вместе заказали 6000 из 5000');

    // Не добрали: недобор платит один раз тот, кто закрывает первым.
    final t2 = await table(deposit: 5000);
    final id2 = await open(t2, {'a': (1000, 2)});
    final part2 = await split(id2, t2.id, {'a': 1});
    await fs.syncTableDepositLine(part2, t2.id);
    expect(lost(await check(part2)), 3000);
    await fs.syncTableDepositLine(id2, t2.id);
    expect(lost(await check(id2)), 0);
  });

  test('процент за обслуживание у частей считается сразу и по всей компании', () async {
    ServiceCharge.apply({'enabled': true, 'percent': 10, 'minGuests': 6});
    final t = await table();
    final id = await open(t, {'a': (1000, 2)}, guests: 8);
    final part = await split(id, t.id, {'a': 1});
    double fee(SessionModel s) => s.orderItems.where(ServiceCharge.isLine).fold(0.0, (a, i) => a + i.total);
    expect([fee(await check(id)), fee(await check(part))], [100, 100]);
  });

  test('унесли час кабинки — он не считается второй раз', () async {
    HourlySettings.apply({'enabled': true, 'graceMin': 5});
    final t = await table(hourly: 500);
    final id = await open(t, {'a': (100, 1)});
    final items = (await check(id)).orderItems.map((i) => i.toMap()).toList();
    final cabin = items.firstWhere((i) => i['menuItemId'] == HourlyLines.cabinLineId);
    cabin['since'] = DateTime.now().subtract(const Duration(minutes: 90)).millisecondsSinceEpoch;
    cabin['qty'] = 2;
    await AppScope.col('sessions').doc(id).update({'orderItems': items});
    final part = await split(id, t.id, {HourlyLines.cabinLineId: 1});
    // Любая правка счёта досчитывает часы.
    await fs.addOrderItem(id, dish('b', 10));
    await fs.addOrderItem(part, dish('b', 10));
    int hours(SessionModel s) => s.orderItems.where(HourlyLines.isCabin).fold(0, (a, i) => a + i.qty);
    expect([hours(await check(id)), hours(await check(part))], [1, 1]);
  });

  test('пересадили из кабинки: её время стоит, у новой — идёт', () async {
    HourlySettings.apply({'enabled': true, 'graceMin': 5});
    final a = await table(hourly: 500), b = await table(), c = await table(hourly: 800);
    final id = await open(a, {'a': (100, 1)});
    await fs.moveSessionToTable(sessionId: id, fromTableId: a.id, toTableId: b.id);
    var cab = (await check(id)).orderItems.where(HourlyLines.isCabin).toList();
    expect([cab.length, cab.single.hourly, cab.single.total], [1, false, 500]);
    await fs.moveSessionToTable(sessionId: id, fromTableId: b.id, toTableId: c.id);
    cab = (await check(id)).orderItems.where(HourlyLines.isCabin).toList();
    expect(cab.map((i) => (i.price, i.hourly)).toSet(), {(500.0, false), (800.0, true)});
    expect(cab.map((i) => i.lineId).toSet().length, 2, reason: '«Остановить» не путает строки');
  });

  test('гость уже оплатил онлайн — его позиции из счёта не унести', () async {
    final t = await table();
    final id = await open(t, {'a': (500, 2)});
    await AppScope.col('sessions').doc(id).update({'guestPaidTotal': 1000});
    await expectLater(split(id, t.id, {'a': 1}), throwsA(isA<StateError>()));
    expect((await check(id)).orderItems.single.qty, 2);
  });

  test('на части делим сколько нужно, хотя за стол можно посадить двоих', () async {
    final t = await table();
    final id = await open(t, {'a': (100, 4)});
    for (var k = 0; k < 3; k++) {
      await split(id, t.id, {'a': 1});
    }
    expect(((await raw('tables/${t.id}'))['activeSessionIds'] as List).length, 4);
  });

  test('объединить: позиции складываются, второй счёт закрыт, стол свободен', () async {
    final a = await table(), b = await table();
    final into = await open(a, {'a': (100, 2), 'b': (50, 1)}, guests: 2);
    final from = await open(b, {'a': (100, 1), 'c': (70, 3)}, guests: 3);
    await fs.mergeSessions(intoId: into, fromId: from, employeeName: who);
    final s = await check(into);
    expect({for (final i in s.orderItems) i.menuItemId: i.qty}, {'a': 3, 'b': 1, 'c': 3});
    expect([s.totalWithDiscount, s.guests], [560, 5]);
    final old = await raw('sessions/$from');
    expect([old['status'], old['mergedInto'], old['orderItems']], ['cancelled', into, isEmpty]);
    final tb = await raw('tables/${b.id}');
    expect([tb['activeSessionIds'], tb['status']], [isEmpty, 'free']);
    // Второе устройство нажало то же самое — ничего не задвоилось.
    await expectLater(fs.mergeSessions(intoId: into, fromId: from), throwsA(isA<StateError>()));
    expect((await check(into)).totalWithDiscount, 560);
  });

  test('разделили и собрали обратно — счёт как был', () async {
    final t = await table();
    final id = await open(t, {'a': (100, 3), 'b': (50, 1)}, guests: 4);
    final part = await split(id, t.id, {'a': 2});
    await fs.mergeSessions(intoId: id, fromId: part, employeeName: who);
    final s = await check(id);
    expect([s.totalWithDiscount, s.guests, s.orderItems.length], [350, 4, 2]);
    expect((await raw('tables/${t.id}'))['activeSessionIds'], [id]);
  });

  test('посадка по брони: гости, процент за обслуживание и время кабинки — как у обычного счёта', () async {
    HourlySettings.apply({'enabled': true, 'graceMin': 5});
    ServiceCharge.apply({'enabled': true, 'percent': 10, 'minGuests': 6});
    final t = await table(hourly: 500);
    await AppScope.col('tables').doc(t.id).update({'activeSessionIds': ['давно-закрыт', 'и-этот']});
    await AppScope.col('menuItems').doc('book-dish').set(dish('book-dish', 1000).toMap());
    final now = DateTime.now();
    final r = ReservationModel(
        id: 'book-1', tableId: t.id, tableName: t.name, guestName: 'Гость', phone: '', guestsCount: 8,
        startTime: now, durationMinutes: 120, createdAt: now,
        preOrder: [OrderItem(menuItemId: 'book-dish', name: 'Блюдо', price: 1, qty: 1)]);
    await AppScope.col('reservations').doc(r.id).set(r.toMap());
    final s = await check(await ReservationService().seat(reservation: r, employeeName: who));
    expect(s.guests, 8);
    expect({for (final i in s.orderItems) i.name: i.total},
        {'Время · ${t.name}': 500, 'Блюдо book-dish': 1000, s.orderItems.last.name: 150});
    expect(ServiceCharge.isLine(s.orderItems.last), isTrue);
  });

  test('разные скидки и внесённые деньги — объединить не даёт', () async {
    final a = await table(), b = await table();
    final into = await open(a, {'a': (100, 1)}), from = await open(b, {'a': (100, 1)});
    await AppScope.col('sessions').doc(from).update({'discountPercent': 10});
    await expectLater(fs.mergeSessions(intoId: into, fromId: from), throwsA(isA<StateError>()));
    await AppScope.col('sessions').doc(from).update({'discountPercent': 0, 'guestPaidTotal': 50});
    await expectLater(fs.mergeSessions(intoId: into, fromId: from), throwsA(isA<StateError>()));
    expect((await raw('sessions/$from'))['status'], 'active');
  });
}
