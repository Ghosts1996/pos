// Расчёты с поставщиками: «В долг» в приходе, оплата частями, отмена, отчёт
// двумя колонками (просьба клиента 26.12.2026).
// ignore_for_file: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 10))
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/employee.dart';
import 'package:hookah_pos/models/inventory_models.dart';
import 'package:hookah_pos/screens/admin/receipts_journal_screen.dart';
import 'package:hookah_pos/models/invoice_doc.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/invoice_photo_service.dart';
import 'package:hookah_pos/widgets/supplier_pay.dart';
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
  Future<String> add(String name, {InventoryUnit unit = InventoryUnit.kg, double qty = 10, double cost = 100}) =>
      fs.addInventoryItem(InventoryItem(id: '', name: name, unit: unit, quantity: qty, costPrice: cost));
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

  Future<ReceiptDoc> doc(String supplier) async => (await ReceiptsJournal.ofSupplier(supplier).firstWhere((l) => l.isNotEmpty)).first;
  Future<void> bring(String supplier, String number, {required bool credit}) async {
    final a = await add('Молоко $number', cost: 90), b = await add('Сыр $number', cost: 700);
    final stock = {a: await item(a), b: await item(b)};
    final d = InvoiceDoc(lines: [
      InvoiceLine(name: 'Молоко', unitLabel: 'кг', qty: 10, price: 100)..itemId = a,
      InvoiceLine(name: 'Сыр', unitLabel: 'кг', qty: 5, price: 800)..itemId = b,
    ], supplier: supplier, number: number, date: '20.12.2026', via: 'photo')
      ..credit = credit;
    await InvoicePhotoService.post(d, stock, employeeName: emp.name);
  }

  test('взяли в долг, заплатили частью из кассы, закрыли, отменили', () async {
    await bring('Ферма', '11', credit: true);
    var d = await doc('Ферма');
    expect((d.sum, d.debt), (5000, 5000));
    expect((await ReceiptsJournal.debts().first).where((x) => x.supplier == 'Ферма').length, 1);
    expect(await ReceiptsJournal.pay(d, 2000, shiftId: 'sp-shift', employeeName: emp.name), 3000);
    d = await doc('Ферма');
    expect((d.debt, d.pays.length), (3000, 1));
    final op = await AppScope.col('cashOps').doc(d.pays.single.opId).get();
    expect((op.data()!['amount'], op.data()!['type'], op.data()!['supplierPay']), (2000, 'payout', true));
    // Две кассы закрывают долг разом: платёж один.
    final r = await Future.wait([for (var n = 0; n < 3; n++) ReceiptsJournal.pay(d, 3000, employeeName: emp.name).then<Object>((v) => v, onError: (Object e) => e)]);
    expect(r.whereType<double>().length, 1);
    d = await doc('Ферма');
    expect((d.debt, d.paid, d.pays.length), (0, 5000, 2));
    expect((await ReceiptsJournal.debts().first).where((x) => x.supplier == 'Ферма'), isEmpty);
    await ReceiptsJournal.undoPay(d, employeeName: emp.name);
    await ReceiptsJournal.undoPay(await doc('Ферма'), employeeName: emp.name);
    d = await doc('Ферма');
    expect((d.debt, d.pays.length), (5000, 0));
    expect((await op.reference.get()).data()!['cancelled'], true, reason: 'деньги вернулись в ящик');
    await ReceiptsJournal.setCredit(d, false, employeeName: emp.name);
    expect((await doc('Ферма')).debt, 0);
  });

  test('исправили или отменили накладную после оплаты: долг и переплата', () async {
    await bring('Рынок', '31', credit: true);
    var d = await doc('Рынок');
    await ReceiptsJournal.pay(d, 5000, employeeName: emp.name);
    Future<bool> open() async => (await ReceiptsJournal.debts().first).any((x) => x.supplier == 'Рынок');
    expect(await open(), isFalse);
    final cheese = d.lines.firstWhere((l) => l.itemName.startsWith('Сыр'));
    // Привезли больше, чем записали: разница снова в долгах.
    await ReceiptsJournal.fix(cheese, qty: 6, price: 800, employeeName: emp.name);
    d = await doc('Рынок');
    expect((d.sum, d.debt, d.over), (5800, 800, 0));
    expect(await open(), isTrue);
    // Поправили вниз — переплата, долга нет.
    await ReceiptsJournal.fix(d.lines.firstWhere((l) => l.itemName.startsWith('Сыр')), qty: 4, price: 800, employeeName: emp.name);
    d = await doc('Рынок');
    expect((d.sum, d.debt, d.over), (4200, 0, 800));
    expect(await open(), isFalse);
    // Отменили целиком — всё, что отдали, должны вернуть.
    await ReceiptsJournal.cancel(d, employeeName: emp.name);
    d = await doc('Рынок');
    expect((d.sum, d.debt, d.over), (0, 0, 5000));
    expect(await open(), isFalse);
  });

  for (final scale in [1.0, 1.5]) {
    testWidgets('экраны: журнал, расчёты, поставщик, оплата, шрифт ×$scale', (t) async {
      HttpOverrides.global = null;
      t.view.physicalSize = const Size(393, 851) * 2;
      t.view.devicePixelRatio = 2;
      addTearDown(t.view.reset);
      final s = 'Молочная ферма «Луг» $scale';
      await t.runAsync(() async {
        await bring(s, '21$scale', credit: true);
        await bring(s, '22$scale', credit: false);
        await bring(s, '23$scale', credit: true);
        await ReceiptsJournal.pay(await doc(s), 1500, employeeName: emp.name);
      });
      Future<void> settle() async {
        for (var n = 0; n < 14; n++) {
          await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
          await t.pump(const Duration(milliseconds: 80));
        }
      }

      Future<void> shot(String n) async {
        final dir = Platform.environment['SHOTS'];
        if (dir != null) await expectLater(find.byType(MaterialApp), matchesGoldenFile('$dir/sp-$n-$scale.png'));
      }

      await t.pumpWidget(MediaQuery(
        data: MediaQueryData(size: const Size(393, 851), textScaler: TextScaler.linear(scale)),
        child: MaterialApp(debugShowCheckedModeBanner: false, useInheritedMediaQuery: true, theme: AppTheme.current, home: const ReceiptsJournalScreen()),
      ));
      await settle();
      await shot('journal');
      await t.tap(find.byKey(const Key('supplier-debts')));
      await settle();
      await shot('debts');
      await t.tap(find.text(s));
      await settle();
      expect(find.text('Привезли'), findsOneWidget);
      await shot('report');
      await t.tap(find.byKey(const Key('supplier-pay-all')));
      await settle();
      await shot('pay');
      await t.enterText(find.byKey(const Key('supplier-sum')), '99999');
      await t.ensureVisible(find.byKey(const Key('supplier-pay-ok')));
      await t.tap(find.byKey(const Key('supplier-pay-ok')));
      await t.pump();
      expect(find.textContaining('больше долга'), findsOneWidget);
      await t.enterText(find.byKey(const Key('supplier-sum')), '6000');
      await t.tap(find.byKey(const Key('supplier-pay-ok')));
      await settle();
      final left = await t.runAsync(() => ReceiptsJournal.ofSupplier(s).first);
      expect(left!.fold<double>(0, (a, d) => a + d.debt), 2500, reason: 'сначала закрылась старая накладная');
      expect(t.takeException(), isNull);
      await closeScreen(t);
    });
  }

  testWidgets('переключатель «Оплачено / В долг»', (t) async {
    var v = false;
    await t.pumpWidget(MaterialApp(home: Scaffold(body: StatefulBuilder(builder: (_, set) => PaidSwitch(credit: v, onChanged: (x) => set(() => v = x))))));
    await t.tap(find.text('В долг'));
    await t.pump();
    expect(v, isTrue);
  });
}
