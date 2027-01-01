// Ревизия и посуда (SaaS) на сервере данных: продажи во время подсчёта,
// досчитали вторую полку, обрыв на середине проведения, без интернета, бой
// посуды со счётом и без; экраны — на телефоне и моноблоке.
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/revision_flow_test.dart
// Снимки: SHOTS=<папка> … --update-goldens
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 8))
library;

import 'dart:convert';
import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/employee.dart';
import 'package:hookah_pos/models/inventory_models.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/screens/admin/inventory_count_screen.dart';
import 'package:hookah_pos/screens/admin/inventory_screen.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/services/net_status.dart';
import 'package:hookah_pos/services/ware_break.dart';
import 'package:hookah_pos/theme/app_colors.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/widgets/ware_break_sheet.dart';
import 'package:http/http.dart' as http;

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
const _server = GetOptions(source: Source.server);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;
  late final fs = FirestoreService();
  final emp = Employee(id: 'e1', name: 'Анна', pinCode: '1111', role: 'admin');
  var n = 0;

  setUpAll(() async {
    FieldValueRecorder.install();
    for (final (f, files) in [
      ('Onest', ['Onest-Regular', 'Onest-Medium', 'Onest-SemiBold', 'Onest-Bold']),
      ('CormorantGaramond', ['CormorantGaramond-SemiBold']),
    ]) {
      final l = FontLoader(f);
      for (final n in files) {
        l.addFont(Future.value(ByteData.sublistView(File('assets/fonts/$n.ttf').readAsBytesSync())));
      }
      await l.load();
    }
    final icons = File('${Platform.environment['FLUTTER_ROOT'] ?? ''}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf');
    if (icons.existsSync()) {
      await (FontLoader('MaterialIcons')..addFont(Future.value(ByteData.sublistView(icons.readAsBytesSync())))).load();
    }
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('rev'), auth: _TestAuth());
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
  });
  tearDownAll(() => engine.dispose());

  Future<Map<String, dynamic>> raw(String c, String id) async => (await AppScope.col(c).doc(id).get(_server)).data() ?? const {};
  Future<double> left(String id) async => ((await raw('inventoryItems', id))['quantity'] as num).toDouble();
  Future<InventoryItem> item(String name, double qty,
          {double cost = 100, bool ware = false, String cat = 'Рев', InventoryUnit unit = InventoryUnit.pcs}) =>
      fs.createStockItem(InventoryItem(id: '', name: '$name ${++n}', unit: unit, quantity: qty, costPrice: cost, ware: ware, category: cat));
  Future<void> sell(InventoryItem i, double q) => fs.adjustInventoryQuantity(
      itemId: i.id, itemName: i.name, unit: i.unit, delta: -q, type: 'writeoff', employeeName: 'Анна', reason: 'Продажа');
  Future<String> start(List<InventoryItem> list, {bool blind = false}) async {
    for (final d in (await AppScope.col('inventoryCounts').where('status', isEqualTo: 'in_progress').get(_server)).docs) {
      await d.reference.update({'status': 'cancelled'});
    }
    final ids = {for (final i in list) i.id};
    return fs.startInventoryCount('Анна', where: (i) => ids.contains(i.id), scope: ['Проверка'], blind: blind);
  }

  Future<int> counts(String id) async =>
      (await AppScope.col('inventoryMovements').where('itemId', isEqualTo: id).get(_server)).docs.where((d) => d.data()['type'] == 'count').length;

  group('расчёт', () {
    test('продали после подсчёта, досчитали вторую полку, пересчитали заново', () async {
      final a = await item('Кола', 12), b = await item('Сок', 20), c = await item('Чай', 5);
      final id = await start([a, b, c]);
      await fs.setInventoryCountValue(id, a.id, 10); // не хватает двух
      await sell(a, 1);
      await fs.setInventoryCountValue(id, b.id, 8); // бар
      await sell(b, 2); // из бара
      await fs.setInventoryCountValue(id, b.id, 20, expr: '8+12', addition: true); // и склад — сошлось
      await fs.setInventoryCountValue(id, c.id, 1);
      await sell(c, 1);
      await fs.setInventoryCountValue(id, c.id, 4); // пересчитали заново: сошлось
      await fs.completeInventoryCount(id, 'Анна');
      expect([await left(a.id), await left(b.id), await left(c.id)], [9, 18, 4]);
      expect([await counts(a.id), await counts(b.id), await counts(c.id)], [1, 0, 0]);
      final d = await raw('inventoryCounts', id);
      expect([d['status'], d['applied'], (d['result'] as Map)['short']], ['completed', true, 200]);
      await expectLater(fs.setInventoryCountValue(id, a.id, 1), throwsStateError, reason: 'закрытую не поправить');
    });

    test('обрыв на середине: остальное доделывается, дважды не применяется', () async {
      final list = [for (var i = 0; i < 130; i++) await item('Много', 10)];
      final id = await start(list);
      final ref = AppScope.col('inventoryCounts').doc(id);
      final entries = [
        for (final e in ((await raw('inventoryCounts', id))['entries'] as List).cast<Map>()) {...e, 'countedQty': 7, 'systemAtCount': 10},
      ];
      // Касса выключилась сразу после «Провести».
      await ref.update({'entries': entries, 'status': 'completed', 'applied': false, 'applyParts': 0, 'closedBy': 'Анна'});
      await Future.wait([fs.resumeInventoryCounts(), fs.resumeInventoryCounts()]);
      await fs.resumeInventoryCounts();
      expect({for (final i in list) await left(i.id)}, {7.0});
      expect(await counts(list.first.id), 1);
      expect((await raw('inventoryCounts', id))['applied'], true);
      // Старая ревизия без отметки частей — не трогаем.
      await ref.update({'applied': false, 'applyParts': FieldValue.delete()});
      await fs.resumeInventoryCounts();
      expect(await left(list.first.id), 7);
    });

    test('без интернета: число и момент подсчёта сохраняются', () async {
      final a = await item('Офлайн', 12);
      final id = await start([a]);
      await AppScope.col('inventoryItems').doc(a.id).get();
      await AppScope.col('inventoryCounts').doc(id).get();
      await engine.waitForPendingWrites();
      await http.post(Uri.parse('$_url/__offline'), body: jsonEncode({'on': true}));
      NetStatus.online.value = false;
      try {
        await fs.setInventoryCountValue(id, a.id, 10).timeout(const Duration(seconds: 15));
        await sell(a, 3).timeout(const Duration(seconds: 10), onTimeout: () {});
        await expectLater(fs.completeInventoryCount(id, 'Анна'), throwsStateError);
      } finally {
        await http.post(Uri.parse('$_url/__offline'), body: jsonEncode({'on': false}));
        NetStatus.online.value = true;
        engine.reconnectNow();
      }
      await engine.waitForPendingWrites().timeout(const Duration(seconds: 30));
      final e = ((await raw('inventoryCounts', id))['entries'] as List).single as Map;
      expect([e['countedQty'], e['systemAtCount']], [10, 12], reason: 'момент — когда считали, а не когда вернулась связь');
      await fs.completeInventoryCount(id, 'Анна');
      expect(await left(a.id), 7);
    });

    test('в список не попадают заготовки «под заказ» и выключенное; начатая — одна', () async {
      final a = await item('Обычный', 1), off = await item('Выключен', 1), sauce = await item('Соус', 0);
      await fs.setInventoryItemActive(off.id, false);
      await AppScope.col('inventoryItems').doc(sauce.id).update({
        'madeToOrder': true, 'recipeOutput': 1, 'recipe': [{'inventoryItemId': a.id, 'weight': 1, 'weightUnit': 'pcs'}],
      });
      final id = await start([a, off, sauce]);
      expect([for (final e in (await raw('inventoryCounts', id))['entries'] as List) (e as Map)['itemId']], [a.id]);
      expect(await fs.startInventoryCount('Борис'), id, reason: 'второй сотрудник входит в ту же ревизию');
    });

    test('бой посуды: со счётом и без — остаток уходит сразу и один раз', () async {
      final glass = await item('Бокал', 24, cost: 350, ware: true, cat: 'Бокалы');
      expect(await WareBreak.available(), isTrue);
      final t = TableModel(id: 'wareT', name: 'Стол 5', x: .1, y: .1);
      await fs.addTable(t);
      final sid = await fs.openSession(table: t, employeeName: 'Анна');
      Future<SessionModel> bill() async => SessionModel.fromDoc(await AppScope.col('sessions').doc(sid).get(_server));
      await WareBreak.post([(glass, 2, 350)], employeeName: 'Анна', employeeId: 'e1', session: await bill());
      await WareBreak.post([(glass, 1, 350)], employeeName: 'Анна', employeeId: 'e1', session: await bill());
      await WareBreak.post([(glass, 1, 0)], employeeName: 'Анна');
      await engine.waitForPendingWrites();
      expect(await left(glass.id), 20);
      final s = await bill();
      expect([s.orderItems.length, s.orderItems.single.qty, s.totalWithDiscount, s.orderItems.single.pending], [1, 3, 1050, 0]);
      expect(await fs.closeSessionWithPayment(sid, t.id, cash: 1050, card: 0, comp: 0, orderItems: s.orderItems, employeeName: 'Анна', expectedTotal: 1050), isTrue);
      await engine.waitForPendingWrites();
      expect(await left(glass.id), 20, reason: 'оплата второй раз не списывает');
    });
  });

  // ------------------------------------------------------------ экраны

  Future<void> wait(WidgetTester t, bool Function() ok, String what) async {
    for (var i = 0; i < 240 && !ok(); i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await t.pump(const Duration(milliseconds: 40));
    }
    if (!ok()) fail('не дождались: $what');
  }

  Future<void> show(WidgetTester t, Widget w, {Size size = const Size(390, 844), double scale = 1, bool dark = true}) async {
    await t.binding.setSurfaceSize(size);
    addTearDown(() => t.binding.setSurfaceSize(null));
    AppColors.palette = dark ? AppPalette.dark : AppPalette.light;
    addTearDown(() => AppColors.palette = AppPalette.dark);
    await t.pumpWidget(MaterialApp(
      theme: AppTheme.current,
      builder: (c, child) => MediaQuery(data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)), child: child!),
      home: w,
    ));
  }

  Future<void> shot(WidgetTester t, String name) async {
    await t.pump(const Duration(milliseconds: 500));
    if (_shots.isEmpty) return;
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('$_shots/$name.png'));
  }

  Finder key(String k) => find.byKey(Key(k));

  testWidgets('экран: посчитали, продали, завершили — продажа не потерялась', (t) async {
    late InventoryItem a, b, c, glass;
    late String id;
    await t.runAsync(() async {
      a = await item('Кола 0,33 л', 12, cost: 60, cat: 'Напитки');
      b = await item('Кола 0,5 л', 10, cost: 60, cat: 'Напитки');
      c = await item('Водка 0,7 л', 3.5, cost: 900, cat: 'Бар', unit: InventoryUnit.l);
      glass = await item('Бокал винный', 24, cost: 350, ware: true, cat: 'Бокалы');
      id = await start([a, b, c, glass]);
    });
    await show(t, InventoryCountScreen(countId: id, employee: emp), scale: 1.3);
    await wait(t, () => key('count-${a.id}').evaluate().isNotEmpty, 'список');
    await shot(t, 'rev-1-list');
    await t.ensureVisible(key('count-${a.id}'));
    await t.tap(key('count-${a.id}'));
    await wait(t, () => key('count-field').evaluate().isNotEmpty, 'окно подсчёта');
    await t.enterText(key('count-field'), '3+6');
    await t.pump();
    expect(find.textContaining('не хватает 3 шт'), findsOneWidget);
    await shot(t, 'rev-2-sheet');
    await t.tap(key('count-save'));
    await wait(t, () => find.text('9 шт').evaluate().isNotEmpty || find.textContaining('Посчитано 1').evaluate().isNotEmpty, 'сохранено');
    await wait(t, () => t.hasRunningAnimations == false, 'лист закрылся');
    // Пока считали остальное, одну продали.
    await t.runAsync(() async {
      for (var i = 0; i < 100; i++) {
        final e = ((await raw('inventoryCounts', id))['entries'] as List).cast<Map>().firstWhere((e) => e['itemId'] == a.id);
        if (e['countedQty'] == 9) break;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      await sell(a, 1);
      await fs.setInventoryCountValue(id, b.id, 13);
      await fs.setInventoryCountValue(id, c.id, 3.5);
      await fs.setInventoryCountValue(id, glass.id, 22);
    });
    await wait(t, () => find.text('Итог ревизии').evaluate().isNotEmpty, 'числа коллеги видны сразу');
    await shot(t, 'rev-3-counted');
    await t.tap(key('count-finish'));
    await wait(t, () => key('count-apply').evaluate().isNotEmpty, 'итог');
    await t.pump(const Duration(milliseconds: 600));
    expect(find.text('Похоже, перепутали'), findsOneWidget);
    await shot(t, 'rev-4-finish');
    await t.ensureVisible(key('count-apply'));
    await t.pump(const Duration(milliseconds: 300));
    await t.tap(key('count-apply'));
    var applied = false;
    await wait(t, () {
      raw('inventoryCounts', id).then((d) => applied = d['applied'] == true);
      return applied;
    }, 'остатки поменялись');
    await t.runAsync(() async {
      expect([await left(a.id), await left(b.id), await left(c.id), await left(glass.id)], [8, 13, 3.5, 22]);
    });
    await closeScreen(t);
    await show(t, InventoryCountScreen(countId: id, employee: emp, readOnly: true), dark: false);
    await wait(t, () => find.text('Похоже, перепутали').evaluate().isNotEmpty, 'итог в истории');
    await shot(t, 'rev-5-past');
    await closeScreen(t);
  });

  testWidgets('склад: раздел «Посуда», вкладка «Ревизия», бой', (t) async {
    late InventoryItem glass;
    await t.runAsync(() async {
      glass = await item('Тарелка десертная', 40, cost: 180, ware: true, cat: 'Тарелки');
      await start([glass]).then((id) => fs.cancelInventoryCount(id, 'Анна'));
    });
    await show(t, InventoryScreen(employee: emp), size: const Size(1024, 768));
    await wait(t, () => key('stock-section').evaluate().isNotEmpty, 'склад');
    expect(find.text(glass.name), findsNothing, reason: 'посуда — не среди продуктов');
    await t.tap(find.text('Посуда'));
    await wait(t, () => find.text('ПОСУДА И ИНВЕНТАРЬ').evaluate().isNotEmpty, 'раздел посуды');
    await shot(t, 'rev-6-ware');
    await t.tap(find.byType(Tab).last);
    await wait(t, () => key('revision-start').evaluate().isNotEmpty, 'вкладка ревизии');
    await t.pump(const Duration(milliseconds: 500));
    await wait(t, () => find.byType(CircularProgressIndicator).evaluate().isEmpty, 'история');
    await shot(t, 'rev-7-home');
    await t.tap(key('revision-start'));
    await wait(t, () => key('revision-ware').evaluate().isNotEmpty, 'что считаем');
    await t.pump(const Duration(milliseconds: 500)); // лист доехал
    await t.tap(key('revision-ware'));
    await shot(t, 'rev-8-start');
    await closeScreen(t);
    await show(t, Scaffold(body: Builder(builder: (c) => Center(child: FilledButton(onPressed: () => showWareBreak(c, employee: emp), child: const Text('бой'))))));
    await t.tap(find.text('бой'));
    await wait(t, () => key('ware-plus-${glass.id}').evaluate().isNotEmpty, 'что разбили');
    await t.ensureVisible(key('ware-plus-${glass.id}'));
    await t.pump(const Duration(milliseconds: 400));
    await t.tap(key('ware-plus-${glass.id}'));
    await t.pump();
    await shot(t, 'rev-9-break');
    await t.tap(key('ware-save'));
    var now = 0.0;
    await wait(t, () {
      // Часы теста бегут быстрее сети: ответ не успел — спросим ещё раз.
      left(glass.id).then((v) => now = v, onError: (Object _) => now);
      return now == 39;
    }, 'списано со склада');
    await closeScreen(t);
  });
}
