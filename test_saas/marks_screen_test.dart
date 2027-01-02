// «Маркировка» и «Проверить марку» (SaaS) на сервере данных: код отсканировали
// в счёт, счёт оплатили, вернули — экран показывает, где упаковка сейчас.
// Сам экран ничего не меняет. Марка с одной кассы видна на другой.
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/marks_screen_test.dart
// Снимки посмотреть глазами: SHOTS=<папка> … --update-goldens
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 10))
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/marking_code.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/screens/admin/marks_screen.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/chestny_znak_service.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/services/marks_journal.dart';
import 'package:hookah_pos/services/piot_service.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/widgets/mark_check_sheet.dart';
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
final _shots = Platform.environment['SHOTS'] ?? '';
String _mark(String serial) => '0104444444444441' '21$serial\u001d93dGVz';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;
  late FirestoreService fs;
  final t = 'marks${DateTime.now().microsecondsSinceEpoch}';
  Future<void> seed(String path, Map<String, Object?> data) =>
      http.post(Uri.parse('$_url/__seed'), body: jsonEncode({'path': path, 'data': data}));

  final cola = MenuItem(id: 'cola', categoryId: '', name: 'Кола классическая 0,33 в стеклянной бутылке из новой партии', price: 189);
  Future<String> bill(String table, List<String> marks) async {
    final tb = TableModel(id: table, name: table, x: .1, y: .1);
    await fs.addTable(tb);
    final id = await fs.openSession(table: tb, employeeName: 'Анна');
    await fs.addOrderItem(id, cola, qty: marks.length);
    for (final m in marks) {
      await ChestnyZnakService().attachToReceipt(MarkingCode.tryParse(m)!, receiptId: id, menuItemId: cola.id, itemName: cola.name);
    }
    await engine.waitForPendingWrites();
    return id;
  }

  Future<void> pay(String id, String table, int n) =>
      fs.closeSessionWithPayment(id, table, cash: 189.0 * n, card: 0, comp: 0, employeeName: 'Анна', expectedTotal: 189.0 * n);

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    FieldValueRecorder.install();
    final l = FontLoader('Onest');
    for (final n in ['Regular', 'Medium', 'SemiBold', 'Bold']) {
      l.addFont(Future.value(ByteData.sublistView(File('assets/fonts/Onest-$n.ttf').readAsBytesSync())));
    }
    await l.load();
    final icons = File('${Platform.environment['FLUTTER_ROOT'] ?? ''}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf');
    if (icons.existsSync()) await (FontLoader('MaterialIcons')..addFont(Future.value(ByteData.sublistView(icons.readAsBytesSync())))).load();
    await seed('tenants/$t', {'name': 'Марки', 'slug': t, 'status': 'active'});
    await seed('tenantMembers/${t}_ownerA', {'tenantId': t, 'userId': 'ownerA', 'role': 'owner', 'status': 'active'});
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('marks'), auth: _TestAuth())..start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant(t);
    fs = FirestoreService();
    await AppScope.col('menuItems').doc(cola.id).set(cola.toMap());
  });
  tearDownAll(() => engine.dispose());
  tearDown(() => activePiot = null);

  Future<void> wait(WidgetTester t, Finder f) async {
    for (var i = 0; i < 100 && f.evaluate().isEmpty; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
      await t.pump(const Duration(milliseconds: 60));
    }
    expect(f, findsWidgets);
    await t.pumpAndSettle(const Duration(milliseconds: 60), EnginePhase.sendSemanticsUpdate, const Duration(seconds: 3)).catchError((Object _) => 0);
  }

  test('пусто, в счёте, продана, вернули, убрали из счёта — статусы верные; видно с другой кассы', () async {
    expect(await MarksJournal.stream().first, isEmpty);
    final a = await bill('Стол 1', [_mark('A00001')]);
    final b = await bill('Веранда у окна 12', [_mark('B00001'), _mark('B00002')]);
    final c = await bill('Стол 3', [_mark('C00001')]);
    await pay(b, 'Веранда у окна 12', 2);
    await pay(c, 'Стол 3', 1);
    await fs.refundSession(c, employeeName: 'Анна');
    final d = await bill('Стол 4', [_mark('D00001')]);
    await AppScope.col('marking_codes_sold').where('receiptId', isEqualTo: d).get().then((s) => s.docs.single.reference.update({'refused': 'Честный знак: код заблокирован'}));

    final second = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('marks2'), auth: _TestAuth())..start();
    AppDb.debugUse(LocalFirestore(second), engine: second);
    final there = await MarksJournal.stream().firstWhere((l) => l.length == 5).timeout(const Duration(seconds: 10));
    expect({for (final m in there) m.serial: m.state}, {
      'A00001': MarkState.open, 'B00001': MarkState.sold, 'B00002': MarkState.sold, 'C00001': MarkState.returned, 'D00001': MarkState.refused, //
    });
    expect(there.firstWhere((m) => m.serial == 'B00002').total, 378);
    expect(there.every((m) => m.scannedAt != null), isTrue);
    second.dispose();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);

    // Проверка марки: своя база отвечает и без «Честного знака».
    Future<(String, bool)> ask(String raw) => MarksJournal.check(raw).then((r) => (r.title, r.ok));
    expect(await ask(_mark('A00001')), ('Уже в счёте', false));
    expect(await ask(_mark('B00001').replaceAll('\u001d', '')), ('Уже продана', false), reason: 'сканер потерял разделитель');
    expect(await ask(']d2${_mark('D00001')}'), ('Продавать нельзя', false));
    expect(await ask(_mark('C00001')), ('У вас не продавалась', true), reason: 'вернули — можно продать снова');
    expect(await ask(_mark('Z00009')), ('У вас не продавалась', true));
    expect(await ask('4607001234567'), ('Это не марка', false));
    expect(await ask('X' * 68), ('Такой бутылки нет', false));

    // «Честный знак» выключен — говорим, а не падаем.
    activePiot = PiotService(url: 'http://127.0.0.1:9');
    final off = await MarksJournal.check(_mark('Z00009'));
    expect([off.title, off.text.contains('не ответил')], ['У вас не продавалась', true]);
    expect((await AppScope.col('marking_codes_sold').get()).docs, hasLength(5), reason: 'проверка ничего не записала');
    expect(a, isNotEmpty);
  });

  for (final (name, size, scale) in [
    ('телефон', const Size(375, 812), 1.0),
    ('терминал', const Size(360, 640), 1.6),
    ('планшет', const Size(768, 1024), 1.0),
    ('моноблок', const Size(1440, 900), 1.0),
  ]) {
    testWidgets('экран «Маркировка»: $name', (tt) async {
      tt.view.physicalSize = size;
      tt.view.devicePixelRatio = 1;
      addTearDown(tt.view.reset);
      await tt.pumpWidget(MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: AppTheme.current,
        builder: (c, w) => MediaQuery(data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)), child: w!),
        home: const MarksScreen(),
      ));
      await wait(tt, find.text('№ D00001'));
      if (_shots.isNotEmpty) await expectLater(find.byType(MaterialApp), matchesGoldenFile('$_shots/marks-$name.png'));
      await tt.enterText(find.byType(TextField), 'веранда');
      await tt.pump();
      expect(find.text('№ B00001'), findsOneWidget);
      expect(find.text('№ A00001'), findsNothing);
      await tt.enterText(find.byType(TextField), 'C0000');
      await tt.pump();
      await tt.tap(find.text('№ C00001'));
      await tt.pump(const Duration(milliseconds: 400));
      await tt.pump(const Duration(milliseconds: 400));
      expect(find.text('Показать счёт'), findsOneWidget);
      if (_shots.isNotEmpty) await expectLater(find.byType(MaterialApp), matchesGoldenFile('$_shots/marks-$name-open.png'));
      expect(tt.takeException(), isNull);
      await closeScreen(tt);
    });

    testWidgets('«Проверить марку»: $name', (tt) async {
      tt.view.physicalSize = size;
      tt.view.devicePixelRatio = 1;
      addTearDown(tt.view.reset);
      var n = 0;
      await tt.pumpWidget(MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: AppTheme.current,
        builder: (c, w) => MediaQuery(data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)), child: w!),
        home: Scaffold(
          body: MarkCheckSheet(
            code: 'x',
            check: (_) async => ++n == 1
                ? throw const SocketException('нет сети')
                : const MarkCheck('Уже продана', 'Второй раз продать эту упаковку нельзя.',
                    ok: false, facts: [('Товар', 'Виски шотландский купажированный 12 лет выдержки, 0,7 л'), ('Номер', '12345678901234567890')]),
          ),
        ),
      ));
      await wait(tt, find.text('Не удалось проверить'));
      await tt.tap(find.text('Повторить'));
      await wait(tt, find.text('Уже продана'));
      expect(tt.getSize(find.byKey(const Key('mark-camera'))).height, greaterThanOrEqualTo(48));
      if (_shots.isNotEmpty) await expectLater(find.byType(MaterialApp), matchesGoldenFile('$_shots/mark-check-$name.png'));
      expect(tt.takeException(), isNull);
      await closeScreen(tt);
    });
  }
}
