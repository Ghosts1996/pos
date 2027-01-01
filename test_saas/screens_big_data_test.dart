// Каждый экран кассы в большом заведении: сотни блюд, столов, чеков и
// продуктов, названия в сотню знаков, суммы в миллионы, остатки в минус —
// на маленьком телефоне с крупным шрифтом и на моноблоке. Без ошибок,
// «переполнений», вечных крутилок и долгого открытия.
//   node saas-gateway/test-data-harness.js 8787 &
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true --dart-define=SAAS_GATEWAY_URL=http://127.0.0.1:9 test_saas/screens_big_data_test.dart
// BIG_SHOTS=<папка> — снимки.
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 20))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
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
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/theme/app_colors.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/utils/constants.dart';
import 'package:http/http.dart' as http;
import 'package:hookah_pos/widgets/system_bars_frame.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/all_screens.dart';
import 'support/harness_lock.dart';
import 'support/system_bars.dart';

class _TestAuth implements EngineAuth {
  @override
  String get uid => 'ownerA';
  @override
  Future<String?> token({bool force = false}) async => 'test:ownerA';
  @override
  Stream<String> get uidChanges => const Stream.empty();
}

final _url = Platform.environment['LOCAL_DB_URL'] ?? '';
final _shots = Platform.environment['BIG_SHOTS'];
const _t = 'tenantBig';
const _long = 'Стейк рибай мраморной говядины сухой выдержки двадцать восемь дней с печёными овощами и соусом «Перечный» на гриле';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;
  final emp = Employee(id: 'b-e0', name: 'Константинопольская-Преображенская Александра Владиславовна', pinCode: '', role: AppConstants.roleAdmin);
  final now = DateTime.now();
  final table = TableModel(id: 'b-t0', name: 'Веранда у большого панорамного окна № 1', x: 0.1, y: 0.1);
  final hot = MenuCategory(id: 'b-c0', name: 'Горячие блюда и гриль на открытом огне', kind: 'kitchen');
  List<Map<String, dynamic>> lines(int n) => [
        for (var i = 0; i < n; i++)
          {'menuItemId': 'b-m$i', 'name': i.isEven ? '$_long $i' : 'Борщ $i', 'price': i == 0 ? 999999.99 : 390.5, 'qty': i % 7 + 1, 'kind': 'kitchen'},
      ];
  final session = SessionModel(
    id: 'b-s0', tableId: table.id, tableName: table.name, employeeName: emp.name,
    startTime: now.subtract(const Duration(minutes: 30)), plannedEnd: now.add(const Duration(minutes: 60)),
    orderItems: [for (final l in lines(60)) OrderItem(menuItemId: l['menuItemId'] as String, name: l['name'] as String, price: (l['price'] as num).toDouble(), qty: l['qty'] as int)],
  );

  Future<void> seed(String path, Map<String, dynamic> data, [Map<String, DateTime> times = const {}]) async {
    final r = await http.post(Uri.parse('$_url/__seed'), body: jsonEncode({
      'path': path, 'data': data, 'times': times.map((k, v) => MapEntry(k, v.millisecondsSinceEpoch)),
    }));
    if (r.statusCode != 200) throw StateError('${r.statusCode} ${r.body}');
  }

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    for (final f in jsonDecode(await rootBundle.loadString('FontManifest.json')) as List) {
      final l = FontLoader(f['family'] as String);
      for (final x in f['fonts'] as List) {
        l.addFont(rootBundle.load(x['asset'] as String));
      }
      await l.load();
    }
    AndroidFlutterLocalNotificationsPlugin.registerWith();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('dexterous.com/flutter/local_notifications'), (_) async => true);
    FieldValueRecorder.install();
    await seed('tenants/$_t', {'name': 'Ресторан', 'slug': 'big', 'status': 'active'});
    await seed('tenantMembers/${_t}_ownerA', {'tenantId': _t, 'userId': 'ownerA', 'role': 'owner', 'status': 'active'});
    Future<void> many(int n, Future<void> Function(int i) put) async {
      for (var i = 0; i < n; i += 25) {
        await Future.wait([for (var j = i; j < i + 25 && j < n; j++) put(j)]);
      }
    }

    String p(String col, int i) => 'tenants/$_t/$col/b-${col[0]}$i';
    String name(String short, int i) => i % 5 == 0 ? '$_long $i' : '$short $i';
    await many(40, (i) => seed('tenants/$_t/menuCategories/b-c$i', {'name': name('Раздел', i), 'kind': ['kitchen', 'bar', 'hookah'][i % 3], 'order': i}));
    await many(600, (i) => seed('tenants/$_t/menuItems/b-m$i', {
          'name': name('Блюдо', i), 'categoryId': 'b-c${i % 40}', 'price': i % 50 == 0 ? 999999.99 : 100.5 + i, 'available': i % 9 != 0,
          'recipe': [for (var k = 0; k < 6; k++) {'inventoryItemId': 'b-i${(i + k) % 500}', 'qty': 0.1 * (k + 1)}],
        }));
    await many(120, (i) => seed('tenants/$_t/tables/b-t$i', {
          'name': i % 6 == 0 ? 'Веранда у большого панорамного окна № $i' : 'Стол $i', 'x': (i % 12) / 13, 'y': (i ~/ 12) / 11, 'seats': i % 12 + 1,
          'zone': i < 80 ? 'Основной зал' : 'Летняя терраса на втором этаже с видом на реку', 'status': i < 50 ? 'occupied' : 'free',
          if (i < 50) 'activeSessionIds': ['b-s$i'],
        }));
    await many(50, (i) => seed('tenants/$_t/sessions/b-s$i', {
          'tableId': 'b-t$i', 'tableName': i % 6 == 0 ? 'Веранда у большого панорамного окна № $i' : 'Стол $i', 'employeeName': emp.name, 'employeeId': emp.id,
          'status': 'active', 'orderItems': lines(i == 0 ? 60 : 12), 'guests': 4, 'guestTag': i % 4 == 0 ? 'День рождения Александры Владиславовны' : '',
        }, {'startTime': now.subtract(Duration(minutes: 5 * i)), 'plannedEnd': now.add(Duration(minutes: 60 - 5 * i))}));
    await many(300, (i) => seed('tenants/$_t/sessions/b-x$i', {
          'tableId': 'b-t${i % 120}', 'tableName': 'Стол ${i % 120}', 'employeeName': emp.name, 'employeeId': 'b-e${i % 40}', 'status': 'closed',
          'orderItems': lines(8), 'paymentCash': 1000000.55, 'paymentCard': 2345678.9, 'paidTotal': 3345679.45, 'guests': 3,
        }, {
          'startTime': now.subtract(Duration(minutes: 40 * i + 60)), 'plannedEnd': now.subtract(Duration(minutes: 40 * i)), 'closedAt': now.subtract(Duration(minutes: 40 * i + 1)),
        }));
    await many(500, (i) => seed('tenants/$_t/inventoryItems/b-i$i', {
          'name': name('Продукт', i), 'unit': ['kg', 'g', 'l', 'ml', 'pcs'][i % 5], 'quantity': i % 11 == 0 ? -1234567.891 : i * 1.333, 'costPrice': i % 13 == 0 ? 999999.99 : 120.4,
          'minQuantity': 5, 'category': name('Группа', i % 20), 'active': true, 'supplier': 'ООО «Северо-Западная торгово-закупочная компания продуктов питания»',
        }));
    await many(300, (i) => seed('tenants/$_t/inventoryMovements/b-mv$i', {
          'itemId': 'b-i${i % 40}', 'itemName': name('Продукт', i % 40), 'delta': i.isEven ? 100000.5 : -3.25, 'type': i.isEven ? 'receipt' : 'writeoff', 'unit': 'kg',
          'reason': _long, 'employeeName': emp.name,
        }, {'createdAt': now.subtract(Duration(hours: i))}));
    await many(60, (i) => seed(p('employees', i), {
          'name': i == 0 ? emp.name : name('Сотрудник', i), 'role': i % 9 == 0 ? 'admin' : 'employee', 'active': true, 'hourlyRateEnabled': true, 'hourlyRate': 99999.99, 'position': 'universal',
        }));
    await many(80, (i) => seed('tenants/$_t/reservations/b-r$i', {
          'guestName': i % 3 == 0 ? emp.name : 'Гость $i', 'phone': '', 'clientUid': '', 'guestsCount': i % 40 + 1, 'tableId': 'b-t$i', 'tableName': 'Веранда у большого панорамного окна № $i',
          'durationMinutes': 120, 'status': 'confirmed', 'comment': _long, 'source': 'app', 'preOrder': lines(5), 'kind': i % 10 == 0 ? 'banquet' : '',
        }, {'startTime': now.add(Duration(minutes: 11 * i + 15)), 'createdAt': now}));
    await many(200, (i) => seed('tenants/$_t/auditLog/b-a$i', {
          'action': ['order_item_voided', 'refund', 'discount_applied', 'drawer_opened'][i % 4], 'employeeName': emp.name, 'sessionId': 'b-x$i', 'tableName': table.name, 'amount': 1234567.89, 'details': {'reason': _long},
        }, {'createdAt': now.subtract(Duration(minutes: i))}));
    await seed('tenants/$_t/shifts/b-sh', {'openedBy': emp.name, 'status': 'open', 'openingCash': 1234567.89}, {'openedAt': now.subtract(const Duration(hours: 12))});
    await many(60, (i) => seed('tenants/$_t/reviews/b-rv$i', {'rating': i % 5 + 1, 'comment': '$_long. $_long.', 'tableName': table.name, 'employeeName': emp.name, 'clientUid': 'g'}, {'createdAt': now.subtract(Duration(hours: i))}));
    await many(60, (i) => seed('tenants/$_t/clients/b-g$i', {'name': i % 3 == 0 ? emp.name : 'Гость $i', 'phone': '+7900${1000000 + i}', 'bonusBalance': 1234567, 'totalSpent': 98765432.1, 'visits': 1234, 'debtBalance': i.isEven ? 1234567.5 : 0, 'depositBalance': 7654321.5}));
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('big'), auth: _TestAuth());
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant(_t);
  });
  tearDownAll(() {
    AppColors.palette = AppPalette.dark;
    engine.dispose();
  });

  final screens = allScreens(emp: emp, table: table, session: session, hot: hot, stockId: 'b-i0');
  for (final (label, size, scale) in [('телефон', const Size(360, 640), 1.3), ('моноблок', const Size(1366, 768), 1.0)]) {
    for (final e in screens.entries) {
      testWidgets('$label · ${e.key}', (t) async {
        AppColors.palette = AppPalette.light;
        SharedPreferences.setMockInitialValues({});
        t.view.physicalSize = size;
        t.view.devicePixelRatio = 1;
        if (label == 'телефон') phoneWithBars(t);
        t.platformDispatcher.textScaleFactorTestValue = scale;
        addTearDown(t.view.reset);
        addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
        final problems = <String>{};
        final old = FlutterError.onError;
        FlutterError.onError = (d) => problems.add(d.exceptionAsString().split('\n').first);
        addTearDown(() => FlutterError.onError = old);
        engine.debugResume();
        final edge = GlobalKey();
        final clock = Stopwatch()..start();
        var slowest = 0;
        await t.pumpWidget(RepaintBoundary(key: edge, child: MaterialApp(
              theme: AppTheme.current,
              // Как в приложении: кнопки телефона экран не закрывают.
              builder: (_, child) => SystemBarsFrame(color: AppColors.background, child: child!),
              home: e.value())));
        final busy = find.byType(CircularProgressIndicator).hitTestable();
        for (var i = 0; i < 16 || i < 60 && busy.evaluate().isNotEmpty; i++) {
          await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
          final before = clock.elapsedMilliseconds;
          await t.pump(const Duration(milliseconds: 200));
          final took = clock.elapsedMilliseconds - before;
          if (took > slowest) slowest = took;
        }
        if (busy.evaluate().isNotEmpty) problems.add('крутилка не ушла');
        // Прокрутить до низа: длинное ломается и ниже первого экрана.
        final lists = find.byType(Scrollable).hitTestable();
        if (lists.evaluate().isNotEmpty) {
          for (var i = 0; i < 3; i++) {
            await t.drag(lists.first, const Offset(0, -500), warnIfMissed: false);
            await t.pump(const Duration(milliseconds: 200));
          }
        }
        if (_shots != null) {
          await t.runAsync(() async {
            final box = edge.currentContext!.findRenderObject()! as RenderRepaintBoundary;
            final img = await box.toImage();
            final png = await img.toByteData(format: ui.ImageByteFormat.png);
            File('$_shots/$label — ${e.key}.png').writeAsBytesSync(png!.buffer.asUint8List());
          });
        }
        // Часы с камерой сверху и кнопки «назад / домой» снизу ничего не закрывают.
        // («Техкарты» — вкладка склада: часы обходит его шапка.)
        if (label == 'телефон' && e.key != 'техкарты') problems.addAll(await underBars(t));
        // Отладочная сборка медленнее рабочей в разы; больше — экран встаёт колом.
        if (slowest > 2500) problems.add('кадр строился $slowest мс');
        // ignore: avoid_print
        if (Platform.environment['BIG_TIMES'] != null) print('ВРЕМЯ $slowest $label ${e.key}');
        await t.pumpWidget(const SizedBox());
        for (var i = 0; i < 3; i++) {
          await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
          await t.pump(const Duration(seconds: 6));
        }
        // Заново не подключаться: иначе после проверки остаётся запрос в пути.
        engine.debugStop();
        for (var i = 0; i < 3; i++) {
          await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
          await t.pump(const Duration(hours: 2));
        }
        FlutterError.onError = old;
        expect(problems, isEmpty, reason: '$label, ${e.key}');
      });
    }
  }
}
