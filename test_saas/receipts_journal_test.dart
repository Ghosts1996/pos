// Журнал поступлений в кассе (SaaS) на сервере данных: группировка накладных,
// исправление прихода — теми же числами, что считает сервер, экран.
//   node saas-gateway/test-data-harness.js 8787 &
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/receipts_journal_test.dart
// Снимки посмотреть глазами: SHOTS=<папка> … --update-goldens
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 10))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/employee.dart';
import 'package:hookah_pos/models/inventory_models.dart';
import 'package:hookah_pos/screens/admin/receipts_journal_screen.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/services/receipts_journal.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/utils/constants.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/close_screen.dart';
import 'support/harness_lock.dart';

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
  late final fs = FirestoreService();
  final emp = Employee(id: 'rcj-adm', name: 'Мария Иванова', pinCode: '', role: AppConstants.roleAdmin);

  void startEngine() {
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('rcj'), auth: _TestAuth('ownerA'));
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
  }

  Future<InventoryItem> item(String id) async => InventoryItem.fromDoc(await AppScope.col('inventoryItems').doc(id).get());
  Future<List<InventoryMovement>> moves(String id) async =>
      (await AppScope.col('inventoryMovements').where('itemId', isEqualTo: id).orderBy('createdAt', descending: true).get())
          .docs
          .map(InventoryMovement.fromDoc)
          .toList();
  Future<String> add(String name, {InventoryUnit unit = InventoryUnit.kg, double qty = 10, double cost = 100}) =>
      fs.addInventoryItem(InventoryItem(id: '', name: name, unit: unit, quantity: qty, costPrice: cost));
  Future<void> receipt(InventoryItem i, double qty, double cost) => fs.adjustInventoryQuantity(
      itemId: i.id, itemName: i.name, unit: i.unit, delta: qty, type: 'receipt', employeeName: emp.name, unitCost: cost, averageCost: true);

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    final l = FontLoader('Onest');
    for (final w in ['Regular', 'Medium', 'SemiBold', 'Bold']) {
      l.addFont(Future.value(ByteData.sublistView(File('assets/fonts/Onest-$w.ttf').readAsBytesSync())));
    }
    await l.load();
    final icons = File('${Platform.resolvedExecutable.split('/bin/cache/').first}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf');
    if (icons.existsSync()) {
      await (FontLoader('MaterialIcons')..addFont(Future.value(ByteData.sublistView(icons.readAsBytesSync())))).load();
    }
    FieldValueRecorder.install();
    startEngine();
    AppScope.enterTenant('tenantA');
  });
  tearDownAll(() => engine.dispose());

  InventoryMovement mv({String id = 'm', String key = '', int at = 1000, double delta = 5, double after = 15, double cost = 200, double prev = 100, InventoryUnit unit = InventoryUnit.kg}) =>
      InventoryMovement(
          id: id, itemId: 'i', itemName: 'Мука $id', unit: unit, type: 'receipt', delta: delta, resultingQty: after,
          employeeName: '', createdAt: DateTime.fromMillisecondsSinceEpoch(at), unitCost: cost, prevCost: prev, invoiceKey: key);

  test('накладная — одна карточка, приход со сканера — своя; неполную последнюю не показываем', () {
    final all = [mv(id: 'a', key: 'k1', at: 30), mv(id: 'b', key: 'k1', at: 30), mv(id: 'c', at: 20), mv(id: 'd', key: 'k1', at: 10)];
    final docs = ReceiptsJournal.group(all);
    expect([for (final d in docs) d.lines.length], [2, 1, 1], reason: 'та же накладная, проведённая позже заново, — отдельно');
    expect(ReceiptsJournal.group(all, whole: false).length, 2);
    expect(docs.first.sum, 2000);
    expect(ReceiptDoc('x', [mv(unit: InventoryUnit.g, delta: 1500, cost: 400)]).sum, 600);
  });

  test('подпись без повтора поставщика', () {
    ReceiptDoc doc(String reason, String supplier) => ReceiptDoc('x', [
          InventoryMovement(
              id: 'x', itemId: 'i', itemName: 'Вода', unit: InventoryUnit.l, type: 'receipt', delta: 1, resultingQty: 1,
              employeeName: '', createdAt: DateTime(2026), reason: reason, supplier: supplier),
        ]);
    expect(doc('Накладная № 15 от 20.12.2026, ООО «Вода»', 'ООО «Вода»').note, 'Накладная № 15 от 20.12.2026');
    expect(doc('Приход, ООО «Вода»', 'ООО «Вода»').note, '');
    expect(ReceiptsJournal.reasonFor('Накладная № 1, Вода', 'Вода', 'Лёд'), 'Накладная № 1, Лёд');
    expect(ReceiptsJournal.reasonFor('Накладная № 1, Вода', 'Вода', ''), 'Накладная № 1');
  });

  test('касса и сервер считают исправление одинаково: 4000 случайных приходов', () async {
    final rnd = Random(7);
    double q() => (rnd.nextInt(20000) - 2000) / 100;
    double p() => rnd.nextInt(5) == 0 ? 0 : (rnd.nextInt(90000) + 1) / 100;
    final cases = [
      for (var n = 0; n < 4000; n++)
        () {
          final small = rnd.nextBool();
          final delta = (rnd.nextInt(5000) + 1) / 100, have = q(), prev = p(), cost = p();
          final m = mv(delta: delta, after: have + delta, cost: cost, prev: prev, unit: small ? InventoryUnit.g : InventoryUnit.kg);
          final same = ReceiptsJournal.plan(m, InventoryItem(id: 'i', name: '', unit: m.unit, costPrice: -1), qty: delta, price: cost);
          final item = InventoryItem(
              id: 'i', name: '', unit: rnd.nextBool() ? InventoryUnit.kg : InventoryUnit.g, quantity: q(),
              costPrice: rnd.nextInt(4) == 0 ? p() : (same.cost ?? prev));
          return (m, item, (rnd.nextInt(5000) + 1) / 100, p());
        }(),
    ];
    final input = File('${Directory.systemTemp.createTempSync('fix').path}/in.json')
      ..writeAsStringSync(jsonEncode([
        for (final (m, i, qty, price) in cases)
          {
            'm': {'unit': m.unit.name, 'delta': m.delta, 'resultingQty': m.resultingQty, 'unitCost': m.unitCost, 'prevCost': m.prevCost},
            'item': {'unit': i.unit.name, 'quantity': i.quantity, 'costPrice': i.costPrice},
            'to': {'qty': qty, 'price': price},
          }
      ]));
    final run = await Process.run('node', [
      '-e',
      "const {fixPlan}=require('./saas-gateway/stock.js');const a=JSON.parse(require('fs').readFileSync(process.argv[1]));console.log(JSON.stringify(a.map(x=>fixPlan(x.m,x.item,x.to))))",
      input.path,
    ]);
    expect(run.exitCode, 0, reason: '${run.stderr}');
    final js = jsonDecode(run.stdout as String) as List;
    var moved = 0;
    for (final (n, (m, i, qty, price)) in cases.indexed) {
      final r = ReceiptsJournal.plan(m, i, qty: qty, price: price);
      expect(r.quantity, closeTo((js[n]['quantity'] as num).toDouble(), 1e-5), reason: 'случай $n');
      final c = (js[n]['costPrice'] as num?)?.toDouble();
      expect(r.cost == null, c == null, reason: 'случай $n: касса ${r.cost}, сервер $c');
      if (c != null) {
        moved++;
        expect(r.cost, closeTo(c, 0.0101), reason: 'случай $n');
      }
    }
    expect(moved, greaterThan(300));
  });

  test('исправить количество и цену: остаток и средняя — как у правильного прихода', () async {
    final id = await add('Рис', qty: 10, cost: 100);
    await receipt(await item(id), 50, 200); // опечатка: было 5
    final r = await ReceiptsJournal.fix((await moves(id)).single, qty: 5, price: 130, expiresAt: '2027-01-15', employeeName: emp.name);
    expect((r.after, r.priceKept), (15, false));
    final i = await item(id);
    expect((i.quantity, i.costPrice), (15, 110));
    final m = (await moves(id)).single;
    expect((m.delta, m.wasQty, m.resultingQty, m.unitCost, m.expiresAt), (5, 50, 15, 130, '2027-01-15'));
    final log = (await AppScope.col('auditLog').where('action', isEqualTo: 'stock_receipt_fixed').get()).docs.map((d) => d.data()['details'] as Map);
    expect(log.where((d) => d['itemId'] == id).single, containsPair('to', 5));
  });

  test('товар уже продали — минус только с согласия; цену меняли позже — не трогаем', () async {
    final id = await add('Кофе', qty: 0, cost: 0);
    await receipt(await item(id), 10, 900);
    await fs.adjustInventoryQuantity(
        itemId: id, itemName: 'Кофе', unit: InventoryUnit.kg, delta: -8, type: 'writeoff', employeeName: emp.name);
    final m = (await moves(id)).firstWhere((x) => x.type == 'receipt');
    await expectLater(ReceiptsJournal.fix(m, qty: 3, price: 900, employeeName: emp.name), throwsA(isA<ReceiptMinus>()));
    expect((await item(id)).quantity, 2, reason: 'отказ ничего не записал');
    await ReceiptsJournal.fix(m, qty: 3, price: 900, force: true, employeeName: emp.name);
    expect((await item(id)).quantity, -5);
    await fs.setInventoryCost(await item(id), 1500, employeeName: emp.name);
    final r = await ReceiptsJournal.fix((await moves(id)).firstWhere((x) => x.type == 'receipt'), qty: 3, price: 950, employeeName: emp.name);
    expect(r.priceKept, isTrue);
    expect((await item(id)).costPrice, 1500);
  });

  test('две кассы исправляют один приход разом — остаток верный', () async {
    final id = await add('Масло', qty: 1, cost: 700);
    await receipt(await item(id), 20, 700);
    final m = (await moves(id)).single;
    await Future.wait([for (var n = 0; n < 4; n++) ReceiptsJournal.fix(m, qty: 2, price: 700, employeeName: emp.name)]);
    expect((await item(id)).quantity, 3);
  });

  testWidgets('экран: найти, исправить строку, сменить поставщика, отменить', (t) async {
    t.view.physicalSize = const Size(393, 851) * 2;
    t.view.devicePixelRatio = 2;
    addTearDown(t.view.reset);
    late String id;
    await t.runAsync(() async {
      id = await add('Сыр моцарелла', qty: 4, cost: 600);
      await receipt(await item(id), 6, 650);
    });
    await t.pumpWidget(MaterialApp(theme: AppTheme.current, home: const ReceiptsJournalScreen()));
    Future<void> wait(Finder f, {bool gone = false}) async {
      for (var n = 0; n < 80; n++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
        await t.pump(const Duration(milliseconds: 60));
        if (f.evaluate().isEmpty == gone) return;
      }
      fail('не дождались: $f');
    }

    await wait(find.byType(TextField));
    await t.enterText(find.byType(TextField).first, 'моцар');
    await wait(find.textContaining('Сыр моцарелла'));
    await t.tap(find.textContaining('Сыр моцарелла').last);
    await wait(find.byKey(const Key('journal-cancel')));
    await t.pump(const Duration(milliseconds: 400));
    await t.tap(find.text('Сыр моцарелла').last);
    await wait(find.byKey(const Key('journal-qty')));
    await t.pump(const Duration(milliseconds: 400));
    await t.enterText(find.byKey(const Key('journal-qty')), '2,5');
    await t.enterText(find.byKey(const Key('journal-price')), '700');
    await t.tap(find.byKey(const Key('journal-save')));
    await wait(find.byKey(const Key('journal-qty')), gone: true);
    await wait(find.textContaining('было 6'));
    await t.runAsync(() async => expect((await item(id)).quantity, 6.5));
    await t.tap(find.byKey(const Key('journal-edit-supplier')));
    await wait(find.byKey(const Key('journal-supplier')));
    await t.pump(const Duration(milliseconds: 400));
    await t.enterText(find.byKey(const Key('journal-supplier')), 'ООО «Сыроварня»');
    await t.tap(find.text('Сохранить'));
    await wait(find.text('ООО «Сыроварня»'));
    await wait(find.text('Поставщик сохранён'));
    await t.pump(const Duration(seconds: 5));
    await t.pump(const Duration(seconds: 1));
    await t.pump(const Duration(seconds: 1));
    await t.tap(find.byKey(const Key('journal-cancel')));
    await wait(find.byKey(const Key('journal-cancel-yes')));
    await t.pump(const Duration(milliseconds: 400));
    await t.tap(find.byKey(const Key('journal-cancel-yes')));
    await wait(find.text('Отменено'));
    await t.runAsync(() async {
      final i = await item(id);
      expect((i.quantity, i.costPrice), (4, 600));
    });
    expect(t.takeException(), isNull);
    await closeScreen(t);
  });
}
