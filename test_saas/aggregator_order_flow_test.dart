// ignore_for_file: invalid_use_of_visible_for_testing_member
// Заказ, оформленный на сервере (Яндекс Еда, доставка с наценкой): касса
// берёт цены заказа, а не зала, показывает стоп-лист, оплачивает «через
// агрегатор» и убирает отменённый заказ.
@Timeout(Duration(minutes: 5))
library;

import 'dart:convert';
import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/aggregator.dart';
import 'package:hookah_pos/models/employee.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/screens/employee/payment_screen.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/utils/constants.dart';
import 'package:hookah_pos/widgets/delivery_order_card.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'support/close_screen.dart';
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;
  late final fs = FirestoreService();
  final emp = Employee(id: 'ag-adm', name: 'Мария', pinCode: '', role: AppConstants.roleAdmin);

  Future<void> order(String id, String source, {String status = 'new'}) async {
    final table = AppScope.col('tables').doc(TableModel.takeawayId);
    final ids = (((await table.get()).data()?['activeSessionIds'] ?? []) as List).map((e) => '$e').toList();
    await AppScope.col('sessions').doc(id).set({
      'tableId': TableModel.takeawayId, 'tableName': 'Яндекс Еда · 555', 'employeeName': 'Яндекс Еда', 'orderType': 'takeaway',
      'orderNo': 41, 'deliveryStatus': status, 'deliveryOpen': true, 'source': source, 'payMethod': 'aggregator', 'status': 'active',
      'startTime': Timestamp.now(), 'plannedEnd': Timestamp.now(), 'orderItems': [],
      'pricedLines': [
        {'id': 'ag-1', 'name': 'Маргарита', 'qty': 2, 'price': 783.0, 'mods': ['Сырный']},
        {'id': 'ag-2', 'name': 'Морс', 'qty': 1, 'price': 230.0, 'mods': []},
        {'id': 'ag-gone', 'name': 'Пирог', 'qty': 1, 'price': 100.0, 'mods': []},
      ],
    });
    await table.set({'name': 'С собой и доставка', 'activeSessionIds': {...ids, id}.toList(), 'status': 'occupied', 'maxOpenSessions': 200});
    // Заявку пишет сервер — кладём мимо правил кассы.
    await http.post(Uri.parse('$_url/__seed'), body: jsonEncode({
      'path': 'tenants/tenantA/guestOrders/go-$id',
      'times': {'createdAt': DateTime.now().millisecondsSinceEpoch},
      'data': {
      'sessionId': id, 'tableId': TableModel.takeawayId, 'tableName': 'Яндекс', 'clientUid': '', 'guestName': '', 'orderType': 'takeaway',
      'status': 'new', 'source': source,
      'items': [
        {'menuItemId': 'ag-1', 'name': 'Маргарита', 'price': 783.0, 'qty': 2, 'mods': ['Сырный']},
        {'menuItemId': 'ag-2', 'name': 'Морс', 'price': 230.0, 'qty': 1},
        {'menuItemId': 'ag-gone', 'name': 'Пирог', 'price': 100.0, 'qty': 1},
      ],
    }}));
  }

  Future<SessionModel> read(String id) async => SessionModel.fromDoc(await AppScope.col('sessions').doc(id).get());

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('aggr'), auth: _TestAuth());
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
    await AppScope.col('menuCategories').doc('ag-c').set({'name': 'Пицца', 'kind': 'kitchen', 'order': 1});
    await AppScope.col('menuItems').doc('ag-1').set(MenuItem(
        id: 'ag-1', categoryId: 'ag-c', name: 'Маргарита', price: 590,
        modifierGroups: [ModifierGroup(name: 'Борт', min: 0, max: 1, options: [ModifierOption(name: 'Сырный', price: 90)])]).toMap());
    await AppScope.col('menuItems').doc('ag-2').set({...MenuItem(id: 'ag-2', categoryId: 'ag-c', name: 'Морс', price: 200).toMap(), 'available': false});
  });
  tearDownAll(() => engine.dispose());

  test('в чек идут цены заказа; стоп-лист и снятая позиция не теряются', () async {
    await order('ag-s1', 'yandex_eda');
    final stopped = await fs.acceptAppOrder(await read('ag-s1'), employeeName: 'Мария', employeeId: emp.id);
    expect(stopped, ['Морс']);
    final s = await read('ag-s1');
    expect(s.deliveryStatus, 'accepted');
    expect({for (final i in s.orderItems) i.displayName: (i.qty, i.price)},
        {'Маргарита (Сырный)': (2, 783.0), 'Морс': (1, 230.0), 'Пирог': (1, 100.0)});
    expect(s.orderTotal, 1896);
  });

  test('агрегатор отменил начатый заказ — чек можно убрать', () async {
    await order('ag-s2', 'yandex_eda');
    await fs.acceptAppOrder(await read('ag-s2'), employeeName: 'Мария');
    await AppScope.col('sessions').doc('ag-s2').update({'deliveryStatus': 'cancelled', 'deliveryOpen': false, 'cancelReason': 'Передумал'});
    await fs.cancelDeliveryOrder('ag-s2', reason: 'Передумал', employeeName: 'Мария');
    expect((await read('ag-s2')).status, 'cancelled');
    final ids = (await AppScope.col('tables').doc(TableModel.takeawayId).get()).data()!['activeSessionIds'] as List;
    expect(ids, isNot(contains('ag-s2')));
    await expectLater(fs.cancelDeliveryOrder('ag-s2', reason: 'х', employeeName: 'Мария'), throwsStateError);
  });

  testWidgets('оплата сразу через агрегатор, даже если его не отметили в «Интеграциях»', (t) async {
    enabledAggregators = const [];
    late SessionModel s;
    await t.runAsync(() async {
      await order('ag-s3', 'yandex_eda');
      await fs.acceptAppOrder(await read('ag-s3'), employeeName: 'Мария');
      s = await read('ag-s3');
    });
    await t.binding.setSurfaceSize(const Size(420, 2400));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(MaterialApp(theme: AppTheme.current, home: PaymentScreen(session: s, employeeId: emp.id, employeeName: emp.name)));
    for (var i = 0; i < 12; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
      await t.pump(const Duration(milliseconds: 50));
    }
    expect(find.text('Яндекс Еда'), findsWidgets);
    await t.tap(find.byKey(const ValueKey('pay-button')));
    for (var i = 0; i < 40; i++) {
      if (find.text('Без смены').evaluate().isNotEmpty) await t.tap(find.text('Без смены'));
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(t.takeException(), isNull);
    await t.runAsync(() async {
      final d = (await AppScope.col('sessions').doc('ag-s3').get()).data()!;
      expect([d['status'], d['paymentAggregator'], d['aggregator'], d['paymentCash']], ['closed', 1896, 'yandex_eda', 0]);
      expect(d['deliveryOpen'], true, reason: 'оплачен, но ещё не отдан — остаётся в списке');
    });
    await closeScreen(t);
  });

  testWidgets('карточка отменённого заказа объясняет, что делать', (t) async {
    late SessionModel s;
    await t.runAsync(() async {
      await order('ag-s4', 'kuper');
      await fs.acceptAppOrder(await read('ag-s4'), employeeName: 'Мария');
      await AppScope.col('sessions').doc('ag-s4').update({'deliveryStatus': 'cancelled', 'cancelReason': 'Нет курьера'});
      s = await read('ag-s4');
    });
    for (final scale in [1.0, 1.6]) {
      await t.binding.setSurfaceSize(const Size(360, 1200));
      await t.pumpWidget(MaterialApp(
          theme: AppTheme.current,
          builder: (c, w) => MediaQuery(data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)), child: w!),
          home: Scaffold(body: SingleChildScrollView(child: DeliveryOrderCard(session: s, employee: emp)))));
      await t.pump();
      expect(find.textContaining('Купер отменил заказ: Нет курьера'), findsOneWidget);
      expect(find.text('Убрать заказ'), findsOneWidget);
    }
    addTearDown(() => t.binding.setSurfaceSize(null));
    await closeScreen(t);
  });
}
