// Долгая смена: 12 часов подряд касса открывает столы, набирает заказы,
// принимает оплату и ходит по экранам. Подписки, очередь записей и память не
// растут от часа к часу, все чеки закрыты и дошли до сервера.
//   node saas-gateway/test-data-harness.js 8787 &
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true --dart-define=SAAS_GATEWAY_URL=http://127.0.0.1:9 test_saas/long_shift_test.dart
// SHIFT_HOURS=24 — дольше.
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 15))
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/employee.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/screens/employee/floor_plan_screen.dart';
import 'package:hookah_pos/screens/employee/kitchen_screen.dart';
import 'package:hookah_pos/screens/employee/payment_screen.dart';
import 'package:hookah_pos/screens/employee/table_detail_screen.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/utils/constants.dart';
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
  final emp = Employee(id: 'ls-e', name: 'Мария', pinCode: '', role: AppConstants.roleAdmin);
  final tables = [for (var i = 0; i < 6; i++) TableModel(id: 'ls-t$i', name: 'Стол $i', x: 0.1 + i * 0.12, y: 0.2)];
  final items = [
    MenuItem(id: 'ls-1', categoryId: 'ls-c', name: 'Борщ', price: 390),
    MenuItem(id: 'ls-2', categoryId: 'ls-c', name: 'Чай', price: 210.5),
  ];

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    AndroidFlutterLocalNotificationsPlugin.registerWith();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('dexterous.com/flutter/local_notifications'), (_) async => true);
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('shift'), auth: _TestAuth());
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
    final fs = FirestoreService();
    await AppScope.col('menuCategories').doc('ls-c').set({'name': 'Кухня', 'kind': 'kitchen', 'order': 1});
    for (final m in items) {
      await AppScope.col('menuItems').doc(m.id).set(m.toMap());
    }
    for (final t in tables) {
      await fs.addTable(t);
    }
    await fs.openShiftIfNeeded(emp.name);
  });

  testWidgets('12 часов работы: ничего не копится', (t) async {
    t.view.physicalSize = const Size(1180, 820);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final problems = <String>{};
    final old = FlutterError.onError;
    FlutterError.onError = (d) => problems.add(d.exceptionAsString().split('\n').first);
    addTearDown(() => FlutterError.onError = old);
    final nav = GlobalKey<NavigatorState>();
    await t.pumpWidget(MaterialApp(navigatorKey: nav, theme: AppTheme.current, home: FloorPlanScreen(employee: emp)));
    Future<void> settle(int n, [int fakeMs = 60]) async {
      for (var i = 0; i < n; i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 12)));
        await t.pump(Duration(milliseconds: fakeMs));
      }
    }

    await settle(20);
    final fs = FirestoreService();
    final hours = int.tryParse(Platform.environment['SHIFT_HOURS'] ?? '') ?? 12;
    final marks = <({int subs, int pending, int docs, double rss})>[];
    final closed = <String>[];
    for (var hour = 0; hour < hours; hour++) {
      for (var k = 0; k < 6; k++) {
        final table = tables[k];
        late String id;
        late SessionModel s;
        await t.runAsync(() async {
          id = await fs.openSession(table: table, employeeName: emp.name, employeeId: emp.id, guests: 2);
          for (final m in items) {
            await fs.addOrderItem(id, m, qty: k + 1);
          }
          s = await fs.sessionStream(id).where((x) => x != null && x.orderItems.length == 2).map((x) => x!).first.timeout(const Duration(seconds: 10));
        });
        // Официант открывает стол, кухню и оплату, как на смене.
        for (final page in [
          TableDetailScreen(table: table, employee: emp, sessionId: id),
          if (k == 0) KitchenScreen(employee: emp),
          PaymentScreen(session: s, employeeId: emp.id, employeeName: emp.name),
        ]) {
          nav.currentState!.push<void>(MaterialPageRoute(builder: (_) => page)).ignore();
          await settle(3, 400);
          nav.currentState!.pop();
          await settle(2, 400);
        }
        await t.runAsync(() => fs.closeSessionWithPayment(id, table.id, cash: 600.5 * (k + 1), card: 0, comp: 0, orderItems: s.orderItems, employeeName: emp.name));
        closed.add(id);
      }
      // Остаток часа касса стоит на экране зала: тикают таймеры и опросы.
      await settle(20, 60000 * 2);
      marks.add((subs: engine.debugSubs, pending: engine.pending.length, docs: engine.docs.length, rss: ProcessInfo.currentRss / 1048576));
    }
    // ignore: avoid_print
    print('ЧАСЫ ${marks.map((m) => '${m.subs}/${m.pending}/${m.docs}/${m.rss.round()}').join('  ')}');
    final from = marks[marks.length ~/ 3], last = marks.last;
    expect(problems, isEmpty);
    expect(last.subs, lessThanOrEqualTo(from.subs + 2), reason: 'подписки копятся');
    expect(last.pending, 0, reason: 'очередь не разошлась');
    // Чек — несколько документов; растёт не быстрее, чем сами чеки.
    expect(last.docs - from.docs, lessThan((marks.length - marks.length ~/ 3) * 6 * 12), reason: 'память базы растёт');
    late int done;
    await t.runAsync(() async {
      final all = await AppScope.col('sessions').get();
      done = all.docs.where((d) => closed.contains(d.id) && d.data()['status'] == 'closed').length;
    });
    expect(done, closed.length, reason: 'закрыты не все чеки');
    FlutterError.onError = old;
    await closeScreen(t);
  });
}
