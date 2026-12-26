// «Обезьяна»: на каждом экране кассы беспорядочно нажимает, тянет, вводит
// что попало и жмёт «Назад». Ни одной ошибки быть не должно.
//   node saas-gateway/test-data-harness.js 8787 &
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true --dart-define=SAAS_GATEWAY_URL=http://127.0.0.1:9 test_saas/monkey_test.dart
// SEED=<число> — другая последовательность, STEPS=<число> — нажатий на экран,
// PART=1/3 — треть экранов (гонять частями, на разных стендах).
// ignore_for_file: invalid_use_of_visible_for_testing_member, invalid_use_of_protected_member
@Timeout(Duration(minutes: 20))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/client/screens/kolibri_booking_screen.dart';
import 'package:hookah_pos/client/screens/kolibri_hall_map_screen.dart';
import 'package:hookah_pos/client/screens/kolibri_menu_screen.dart';
import 'package:hookah_pos/client/screens/kolibri_order_screen.dart';
import 'package:hookah_pos/client/screens/kolibri_shell.dart';
import 'package:hookah_pos/client/screens/kolibri_stories_screen.dart';
import 'package:hookah_pos/client/theme/kolibri_theme.dart';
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
import 'package:shared_preferences/shared_preferences.dart';

import 'support/all_screens.dart';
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
    orderItems: [for (final l in lines(6)) OrderItem(menuItemId: l['menuItemId'] as String, name: l['name'] as String, price: (l['price'] as num).toDouble(), qty: l['qty'] as int)],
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
    final box = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    box.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => Directory.systemTemp.path);
    box.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/url_launcher'), (_) async => true);
    // Камеры и галереи на стенде нет: снимок не сделали, сканер молчит.
    for (final c in ['plugins.flutter.io/image_picker', 'dev.steenbakker.mobile_scanner/scanner/method']) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(MethodChannel(c), (m) async => m.method == 'state' ? 2 : null);
    }
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockStreamHandler(
        const EventChannel('dev.steenbakker.mobile_scanner/scanner/event'), MockStreamHandler.inline(onListen: (_, __) {}));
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
    await many(8, (i) => seed('tenants/$_t/menuCategories/b-c$i', {'name': name('Раздел', i), 'kind': ['kitchen', 'bar', 'hookah'][i % 3], 'order': i}));
    await many(12, (i) => seed('tenants/$_t/menuItems/b-m$i', {
          'name': name('Блюдо', i), 'categoryId': 'b-c${i % 8}', 'price': i % 50 == 0 ? 999999.99 : 100.5 + i, 'available': i % 9 != 0,
          'recipe': [for (var k = 0; k < 6; k++) {'inventoryItemId': 'b-i${(i + k) % 30}', 'qty': 0.1 * (k + 1)}],
        }));
    await many(14, (i) => seed('tenants/$_t/tables/b-t$i', {
          'name': i % 6 == 0 ? 'Веранда у большого панорамного окна № $i' : 'Стол $i', 'x': (i % 12) / 13, 'y': (i ~/ 12) / 11, 'seats': i % 12 + 1,
          'zone': i < 80 ? 'Основной зал' : 'Летняя терраса на втором этаже с видом на реку', 'status': i < 6 ? 'occupied' : 'free',
          if (i < 6) 'activeSessionIds': ['b-s$i'],
        }));
    await many(6, (i) => seed('tenants/$_t/sessions/b-s$i', {
          'tableId': 'b-t$i', 'tableName': i % 6 == 0 ? 'Веранда у большого панорамного окна № $i' : 'Стол $i', 'employeeName': emp.name, 'employeeId': emp.id,
          'status': 'active', 'orderItems': lines(i == 0 ? 60 : 12), 'guests': 4, 'guestTag': i % 4 == 0 ? 'День рождения Александры Владиславовны' : '',
        }, {'startTime': now.subtract(Duration(minutes: 5 * i)), 'plannedEnd': now.add(Duration(minutes: 60 - 5 * i))}));
    await many(24, (i) => seed('tenants/$_t/sessions/b-x$i', {
          'tableId': 'b-t${i % 120}', 'tableName': 'Стол ${i % 120}', 'employeeName': emp.name, 'employeeId': 'b-e${i % 8}', 'status': 'closed',
          'orderItems': lines(8), 'paymentCash': 1000000.55, 'paymentCard': 2345678.9, 'paidTotal': 3345679.45, 'guests': 3,
        }, {
          'startTime': now.subtract(Duration(minutes: 40 * i + 60)), 'plannedEnd': now.subtract(Duration(minutes: 40 * i)), 'closedAt': now.subtract(Duration(minutes: 40 * i + 1)),
        }));
    await many(30, (i) => seed('tenants/$_t/inventoryItems/b-i$i', {
          'name': name('Продукт', i), 'unit': ['kg', 'g', 'l', 'ml', 'pcs'][i % 5], 'quantity': i % 11 == 0 ? -1234567.891 : i * 1.333, 'costPrice': i % 13 == 0 ? 999999.99 : 120.4,
          'minQuantity': 5, 'category': name('Группа', i % 20), 'active': true, 'supplier': 'ООО «Северо-Западная торгово-закупочная компания продуктов питания»',
        }));
    await many(24, (i) => seed('tenants/$_t/inventoryMovements/b-mv$i', {
          'itemId': 'b-i${i % 8}', 'itemName': name('Продукт', i % 40), 'delta': i.isEven ? 100000.5 : -3.25, 'type': i.isEven ? 'receipt' : 'writeoff', 'unit': 'kg',
          'reason': _long, 'employeeName': emp.name,
        }, {'createdAt': now.subtract(Duration(hours: i))}));
    await many(12, (i) => seed(p('employees', i), {
          'name': i == 0 ? emp.name : name('Сотрудник', i), 'role': i % 9 == 0 ? 'admin' : 'employee', 'active': true, 'hourlyRateEnabled': true, 'hourlyRate': 99999.99, 'position': 'universal',
        }));
    await many(10, (i) => seed('tenants/$_t/reservations/b-r$i', {
          'guestName': i % 3 == 0 ? emp.name : 'Гость $i', 'phone': '', 'clientUid': '', 'guestsCount': i % 40 + 1, 'tableId': 'b-t$i', 'tableName': 'Веранда у большого панорамного окна № $i',
          'durationMinutes': 120, 'status': 'confirmed', 'comment': _long, 'source': 'app', 'preOrder': lines(5), 'kind': i % 10 == 0 ? 'banquet' : '',
        }, {'startTime': now.add(Duration(minutes: 11 * i + 15)), 'createdAt': now}));
    await many(20, (i) => seed('tenants/$_t/auditLog/b-a$i', {
          'action': ['order_item_voided', 'refund', 'discount_applied', 'drawer_opened'][i % 4], 'employeeName': emp.name, 'sessionId': 'b-x$i', 'tableName': table.name, 'amount': 1234567.89, 'details': {'reason': _long},
        }, {'createdAt': now.subtract(Duration(minutes: i))}));
    await seed('tenants/$_t/shifts/b-sh', {'openedBy': emp.name, 'status': 'open', 'openingCash': 1234567.89}, {'openedAt': now.subtract(const Duration(hours: 12))});
    await many(12, (i) => seed('tenants/$_t/reviews/b-rv$i', {'rating': i % 5 + 1, 'comment': '$_long. $_long.', 'tableName': table.name, 'employeeName': emp.name, 'clientUid': 'g'}, {'createdAt': now.subtract(Duration(hours: i))}));
    await many(12, (i) => seed('tenants/$_t/clients/b-g$i', {'name': i % 3 == 0 ? emp.name : 'Гость $i', 'phone': '+7900${1000000 + i}', 'bonusBalance': 1234567, 'totalSpent': 98765432.1, 'visits': 1234, 'debtBalance': i.isEven ? 1234567.5 : 0, 'depositBalance': 7654321.5}));
  });
  setUp(() {
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('big'), auth: _TestAuth());
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant(_t);
  });
  tearDownAll(() => AppColors.palette = AppPalette.dark);

  final seedNo = int.parse(Platform.environment['SEED'] ?? '1'), steps = int.parse(Platform.environment['STEPS'] ?? '45');
  final part = (Platform.environment['PART'] ?? '1/1').split('/').map(int.parse).toList();
  final screens = {
    ...allScreens(emp: emp, table: table, session: session, hot: hot, stockId: 'b-i0'),
    // Приложение гостя.
    for (var i = 0; i < 5; i++) 'гость — вкладка ${i + 1}': () => KolibriShell(initialIndex: i),
    'гость — бронь': () => const Scaffold(body: KolibriBookingScreen()),
    'гость — меню': () => const Scaffold(body: KolibriMenuScreen()),
    'гость — заказ за стол': () => const Scaffold(body: KolibriMenuScreen(tableOrderMode: true)),
    'гость — карта зала': () => const KolibriHallMapScreen(),
    'гость — афиша': () => const KolibriStoriesScreen(),
    'гость — заказ': () => const KolibriOrderScreen(sessionId: 'b-s0'),
  }.entries.toList();
  const texts = ['-5', '999999999999999', '1e9', '0,5', '', 'абв', '<b>x</b>', '\u0000\u001D', '🔥🔥🔥', '01234567890123456789012345678901234567890123456789', ' ', '12.12.2012', 'NaN'];
  for (final (n, e) in screens.indexed) {
    if (n % part[1] != part[0] - 1) continue;
    testWidgets(e.key, (t) async {
      final r = math.Random(seedNo * 1000 + n);
      SharedPreferences.setMockInitialValues({});
      AppColors.palette = r.nextBool() ? AppPalette.light : AppPalette.dark;
      t.view.physicalSize = r.nextBool() ? const Size(390, 780) : const Size(1280, 800);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final problems = <String>{}, did = <String>[];
      final old = FlutterError.onError;
      // На стенде нет камеры и галереи; willPop — проверка самого Flutter у
      // экрана, который уже закрывается; manifest — его же, полёт сообщения.
      bool mine(Object x) => !'$x'.contains('MissingPluginException') && !'$x'.contains('scope != null') && !'$x'.contains('manifest.');
      FlutterError.onError = (d) => !mine(d.exception) ? null : problems.add('${d.exceptionAsString().split('\n').take(2).join(' ')} — после: ${did.reversed.take(5).toList().reversed.join(' → ')}\n${'${d.stack}'.split('\n').where((l) => l.contains('package:hookah_pos')).take(3).join('\n')}');
      addTearDown(() => FlutterError.onError = old);
      final nav = GlobalKey<NavigatorState>();
      await t.pumpWidget(MaterialApp(navigatorKey: nav, theme: e.key.startsWith('гость') ? KolibriTheme.dark : AppTheme.current, home: const Scaffold()));
      void open() => nav.currentState!.push(MaterialPageRoute<void>(builder: (_) => e.value()));
      Future<void> wait(int k) async {
        for (var i = 0; i < k; i++) {
          await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
          await t.pump(const Duration(milliseconds: 160));
        }
      }

      open();
      await wait(14);
      final hot = find.byWidgetPredicate((w) =>
          w is InkResponse && w.onTap != null || w is GestureDetector && w.onTap != null || w is ButtonStyleButton && w.enabled || w is Switch || w is Checkbox || w is Listener && w.onPointerDown != null);
      for (var i = 0; i < steps && problems.length < 4; i++) {
        final size = t.view.physicalSize, what = r.nextInt(12);
        final any = Offset(r.nextDouble() * size.width, r.nextDouble() * size.height);
        if (what < 7) {
          final list = hot.hitTestable().evaluate().toList();
          if (list.isEmpty) continue;
          final el = list[r.nextInt(list.length)], box = el.renderObject! as RenderBox;
          String? label;
          void look(Element x) {
            if (label == null && x.widget is Text) label = (x.widget as Text).data;
            x.visitChildren(look);
          }
          look(el);
          did.add('«${label ?? el.widget.runtimeType}»');
          await t.tapAt(box.localToGlobal(box.size.center(Offset.zero)));
        } else if (what < 9) {
          did.add('тянут');
          final g = await t.startGesture(any);
          for (var k = 0; k < 6; k++) {
            await g.moveBy(Offset(r.nextDouble() * 160 - 80, r.nextDouble() * 240 - 120));
          }
          r.nextInt(5) == 0 ? await g.cancel() : await g.up();
        } else if (what == 9) {
          did.add('долго держат');
          await t.longPressAt(any);
        } else if (what == 10) {
          final fields = find.byType(EditableText).hitTestable().evaluate().toList();
          if (fields.isEmpty) continue;
          final f = fields[r.nextInt(fields.length)], text = texts[r.nextInt(texts.length)];
          did.add('ввели «$text»');
          await t.showKeyboard(find.byWidget(f.widget));
          t.testTextInput.enterText(text);
          if (r.nextBool()) await t.testTextInput.receiveAction(TextInputAction.done);
        } else {
          did.add('Назад');
          // Не ждём: экран может спросить «Сохранить?».
          unawaited(t.binding.handlePopRoute().then((_) {}, onError: (_) {}));
        }
        await wait(2);
        // Ушли с экрана совсем — открываем снова.
        if (!nav.currentState!.canPop()) open();
      }
      await t.pumpWidget(const SizedBox());
      // Записи, сделанные нажатиями, пусть дойдут до стенда.
      for (var i = 0; i < 6; i++) {
        await wait(4);
        await t.pump(const Duration(seconds: 25));
      }
      engine.debugStop();
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
      for (var i = 0; i < 6; i++) {
        await wait(2);
        await t.pump(const Duration(hours: 2));
      }
      FlutterError.onError = old;
      final late = t.takeException();
      if (late != null && mine(late)) problems.add('$late');
      expect(problems, isEmpty, reason: e.key);
    });
  }
}
