// Каждый экран кассы, когда сервер не отвечает или отвечает ошибкой, а в
// памяти устройства пусто: без исключений, без вечной крутилки, без
// технических слов, с кнопкой «Назад» и с пометкой, что показано не всё.
// «отказ» — сервер отвечает, но прав на данные нет.
//   node saas-gateway/test-data-harness.js 8787 &
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true --dart-define=SAAS_GATEWAY_URL=http://127.0.0.1:9 test_saas/screens_server_errors_test.dart
// ERR_MODES=402,429,500,html — остальные ответы (долго); ERR_DUMP=<файл> — что на экранах.
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 20))
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/data/missing_data.dart';
import 'package:hookah_pos/models/employee.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/theme/app_colors.dart';
import 'package:hookah_pos/widgets/missing_data_frame.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/utils/constants.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'support/all_screens.dart';
import 'support/harness_lock.dart';

class _TestAuth implements EngineAuth {
  const _TestAuth(this.uid);
  @override
  final String uid;
  @override
  Future<String?> token({bool force = false}) async => 'test:$uid';
  @override
  Stream<String> get uidChanges => const Stream.empty();
}

/// Как отвечает сервер: код и тело. dead — не отвечает вовсе.
const _answers = <String, (int, String)>{
  'dead': (0, ''),
  '402': (402, '{"error":"Подписка не оплачена","code":"subscription-blocked"}'),
  '403': (403, '{"error":"Недостаточно прав","code":"permission-denied"}'),
  '429': (429, '{"error":"Слишком много запросов","code":"resource-exhausted"}'),
  '500': (500, '{"error":"Внутренняя ошибка сервера","code":"internal"}'),
  'html': (502, '<html><body>502 Bad Gateway</body></html>'),
};

final _url = Platform.environment['LOCAL_DB_URL'] ?? '';

final _tech = RegExp(
    r'Exception|Error\b|errno|Socket|Firebase|firestore|localhost|127\.0\.0\.1|permission-denied|unavailable|subscription-blocked|resource-exhausted|Bad Gateway|\bnull\b|StateError|Bad state|cloud_|HTTP|Instance of|TimeoutException|статус [45]\d\d',
    caseSensitive: false);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  requireSaasHarness(url: _url);
  final emp = Employee(id: 'se-adm', name: 'Мария Иванова', pinCode: '', role: AppConstants.roleAdmin);
  final table = TableModel(id: 'se-1', name: 'Стол 2', x: 0.2, y: 0.2);
  final hot = MenuCategory(id: 'lt-hot', name: 'Горячие блюда', kind: 'kitchen');
  final session = SessionModel(
    id: 'se-s', tableId: 'se-1', tableName: 'Стол 2', employeeName: 'Мария',
    startTime: DateTime.now().subtract(const Duration(minutes: 30)), plannedEnd: DateTime.now().add(const Duration(minutes: 60)),
    orderItems: [OrderItem(menuItemId: 'm1', name: 'Борщ', price: 390, qty: 2)],
  );
  final screens = allScreens(emp: emp, table: table, session: session, hot: hot);
  // Главные экраны и вкладка: назад с них некуда.
  const roots = {'зал — схема', 'управление', 'техкарты', 'вход по PIN', 'блокировка PIN'};

  final modes = (Platform.environment['ERR_MODES'] ?? 'dead,403,отказ').split(',');
  if (modes.contains('отказ')) useHarnessExclusively(_url);
  final dump = Platform.environment['ERR_DUMP'];
  late HttpServer server;
  late LocalEngine engine;
  LocalEngine? stranger;
  var mode = 'dead';
  var asked = 0;
  void use(LocalEngine e) {
    e.start();
    AppDb.debugUse(LocalFirestore(e), engine: e);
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
    server = await HttpServer.bind('127.0.0.1', int.parse(Platform.environment['ERR_PORT'] ?? '0'));
    server.listen((r) async {
      asked++;
      try {
        await r.drain<void>();
        final (status, body) = _answers[mode]!;
        if (status == 0) return (await r.response.detachSocket(writeHeaders: false)).destroy();
        r.response
          ..statusCode = status
          ..headers.contentType = body.startsWith('<') ? ContentType.html : ContentType.json
          ..add(utf8.encode(body));
        await r.response.close();
      } catch (_) {/* клиент ушёл */}
    });
    engine = LocalEngine(baseUrl: 'http://127.0.0.1:${server.port}', storageDir: Directory.systemTemp.createTempSync('serr'), auth: const _TestAuth('ownerA'));
    use(engine);
    AppScope.enterTenant('tenantA');
    // Пустой список сервер отдаёт и чужому — отказывать надо в чём-то.
    if (modes.contains('отказ')) {
      final now = DateTime.now().millisecondsSinceEpoch;
      for (final c in ['employees', 'menuItems', 'menuCategories', 'sessions', 'inventoryItems', 'shifts', 'reservations']) {
        await http.post(Uri.parse('$_url/__seed'), body: jsonEncode({
          'path': 'tenants/tenantA/$c/se-doc',
          'data': {'name': 'Чужое', 'status': 'active', 'tableId': 'se-1', 'tableName': 'Стол 2'},
          'times': {for (final f in ['startTime', 'plannedEnd', 'closedAt', 'startedAt', 'openedAt', 'createdAt']) f: now},
        }));
      }
    }
  });
  tearDownAll(() async {
    if (modes.contains('отказ')) {
      for (final c in ['employees', 'menuItems', 'menuCategories', 'sessions', 'inventoryItems', 'shifts', 'reservations']) {
        await http.post(Uri.parse('$_url/__seed'), body: jsonEncode({'path': 'tenants/tenantA/$c/se-doc', 'delete': true}));
      }
    }
    engine.dispose();
    await server.close(force: true);
    if (modes.any((m) => m != 'отказ')) expect(asked, greaterThan(0), reason: 'сервер никто не спросил — проверка пустая');
  });

  for (final m in modes) {
    for (final e in screens.entries) {
      testWidgets('$m · ${e.key}', (t) async {
        final denied = m == 'отказ';
        if (denied) {
          stranger ??= LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('serr'), auth: const _TestAuth('stranger'));
          use(stranger!);
        } else {
          mode = m;
        }
        AppColors.palette = AppPalette.light;
        SharedPreferences.setMockInitialValues({});
        t.view.physicalSize = const Size(393, 851);
        t.view.devicePixelRatio = 1;
        addTearDown(t.view.reset);
        final problems = <String>[];
        final old = FlutterError.onError;
        FlutterError.onError = (d) => problems.add(d.exceptionAsString().split('\n').take(2).join(' '));
        addTearDown(() => FlutterError.onError = old);
        final nav = GlobalKey<NavigatorState>();
        await t.pumpWidget(MaterialApp(navigatorKey: nav, navigatorObservers: [MissingData.observer], builder: (_, child) => MissingDataFrame(child: child!), theme: AppTheme.current, home: const Scaffold(body: Text('база'))));
        nav.currentState!.push<void>(MaterialPageRoute(builder: (_) => e.value())).ignore();
        // Сначала почти настоящее время — ответы успевают прийти, потом —
        // быстрой перемоткой до 40 секунд: сроки ожидания вышли.
        for (var i = 0; i < 26; i++) {
          await t.runAsync(() => Future<void>.delayed(Duration(milliseconds: i < 14 ? 30 : 12)));
          await t.pump(Duration(milliseconds: i < 14 ? 60 : 3300));
        }
        final texts = [
          for (final w in t.widgetList(find.byType(RichText).hitTestable()))
            if ((w as RichText).text.toPlainText().trim().length > 1) w.text.toPlainText().trim(),
        ];
        final spin = find.byType(CircularProgressIndicator).hitTestable().evaluate().length;
        if (spin > 0) problems.add('крутилка через 40 секунд ($spin)');
        for (final x in texts) {
          if (_tech.hasMatch(x)) problems.add('техническое: $x');
        }
        final back = [BackButton, CloseButton].any((b) => find.byType(b).evaluate().isNotEmpty) ||
            ['Назад', 'Закрыть'].any((x) => find.byTooltip(x).evaluate().isNotEmpty);
        if (!back && !roots.contains(e.key)) problems.add('нет «Назад»');
        if (!denied && (MissingData.waiting || MissingData.stale) != texts.contains(MissingDataFrame.offlineText)) problems.add('плашка «показано не всё» не совпала с данными');
        // Пустой список при отказе — не «ничего нет»: об отказе сказано.
        const core = {'меню', 'кухня', 'сотрудники', 'отчёты', 'история чеков', 'меню в админке', 'техкарты', 'брони', 'остатки склада', 'что заказать', 'зарплата'};
        if (denied && core.contains(e.key) && !texts.any((x) => x == MissingDataFrame.deniedText || x == MissingDataFrame.offlineText || x == MissingDataFrame.reopenText || x.contains('доступа'))) problems.add('об отказе не сказано');
        if (dump != null) {
          File(dump).writeAsStringSync('### $m · ${e.key} [$asked]\n${problems.map((p) => '!! $p\n').join()}${texts.join(' | ')}\n', mode: FileMode.append);
        }
        await t.pumpWidget(const SizedBox());
        for (var i = 0; i < 3; i++) {
          await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
          await t.pump(const Duration(seconds: 6));
        }
        (denied ? stranger! : engine).dispose();
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
        await t.pump(const Duration(hours: 2));
        FlutterError.onError = old;
        expect(problems, isEmpty, reason: '$m, ${e.key}');
      });
    }
  }
}
