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

  test('часть отдали сразу, остальное в долг; всё из кассы; сумма — как в накладной', () async {
    final a = await add('Лосось', cost: 0);
    Future<ReceiptDoc> take(String n, void Function(InvoiceDoc) set) async {
      final d = InvoiceDoc(lines: [InvoiceLine(name: 'Лосось', unitLabel: 'кг', qty: 7, price: 1000 / 7)..itemId = a], supplier: 'Рыба $n', number: n, date: '20.12.2026', via: 'photo');
      set(d);
      await InvoicePhotoService.post(d, {a: await item(a)}, shiftId: 'sp-shift', employeeName: emp.name);
      return doc('Рыба $n');
    }

    var d = await take('41', (d) => d
      ..credit = true
      ..paidNow = 400
      ..fromDrawer = true
      ..payDays = 7);
    expect((d.sum, d.paid, d.debt), (1000, 400, 600), reason: '7 кг за 1000 ₽ — ровно 1000, а не 1000,02');
    expect(d.due!.difference(DateTime.now()).inDays, inInclusiveRange(6, 7));
    expect((await AppScope.col('cashOps').doc(d.pays.single.opId).get()).data()!['amount'], 400);
    expect((await ReceiptsJournal.debts().first).any((x) => x.supplier == 'Рыба 41'), isTrue);
    await ReceiptsJournal.undoPay(d, employeeName: emp.name);
    expect((await doc('Рыба 41')).debt, 1000);

    d = await take('42', (d) => d.fromDrawer = true);
    expect((d.paid, d.debt, d.pays.single.opId.isNotEmpty), (1000, 0, true));
    expect((await ReceiptsJournal.debts().first).any((x) => x.supplier == 'Рыба 42'), isFalse);

    d = await take('43', (d) => d
      ..credit = true
      ..paidNow = 5000);
    expect((d.paid, d.debt, d.over), (1000, 0, 0), reason: 'больше суммы накладной не записываем');
    d = await take('44', (_) {});
    expect((d.onCredit, d.debt, d.pays.length), (false, 0, 0));
    // Исправили количество — сумма считается заново.
    await ReceiptsJournal.fix(d.lines.single, qty: 14, price: d.lines.single.unitCost, employeeName: emp.name);
    expect((await doc('Рыба 44')).sum, 2000.04);
  });

  test('вернули поставщику часть: остаток, долг и переплата', () async {
    await bring('Возврат', '61', credit: true);
    var d = await doc('Возврат');
    final cheese = d.lines.firstWhere((l) => l.itemName.startsWith('Сыр'));
    final had = (await item(cheese.itemId)).quantity;
    await ReceiptsJournal.giveBack(cheese, 1.5, employeeName: emp.name);
    d = await doc('Возврат');
    expect((d.sum, d.debt), (3800, 3800), reason: '5000 − 1,5 кг по 800');
    expect((await item(cheese.itemId)).quantity, had - 1.5);
    expect(d.lines.firstWhere((l) => l.id == cheese.id).returned, 1.5);
    await expectLater(ReceiptsJournal.giveBack(d.lines.firstWhere((l) => l.id == cheese.id), 9, employeeName: emp.name), throwsStateError);
    await ReceiptsJournal.pay(d, 3800, employeeName: emp.name);
    // Уже заплатили — вернули остальное: поставщик должен нам.
    await ReceiptsJournal.giveBack((await doc('Возврат')).lines.firstWhere((l) => l.id == cheese.id), 3.5, employeeName: emp.name);
    d = await doc('Возврат');
    expect((d.sum, d.debt, d.over), (1000, 0, 2800));
    await ReceiptsJournal.refundOver(d, shiftId: 'sp-shift', employeeName: emp.name);
    d = await doc('Возврат');
    expect((d.paid, d.debt, d.over), (1000, 0, 0));
    final op = (await AppScope.col('cashOps').doc(d.pays.last.opId).get()).data()!;
    expect((op['type'], op['amount']), ('deposit', 2800));
    // Оплатили сразу, потом вернули брак: деньги за поставщиком, а не пропали.
    await bring('Возврат 2', '62', credit: false);
    d = await doc('Возврат 2');
    await ReceiptsJournal.giveBack(d.lines.firstWhere((l) => l.itemName.startsWith('Сыр')), 5, employeeName: emp.name);
    d = await doc('Возврат 2');
    expect((d.sum, d.paid, d.over), (1000, 5000, 4000));
  });

  test('предоплата, старый долг, переплата, срок и сверка', () async {
    const s = 'Овощи';
    Future<SupplierBook> until(bool Function(SupplierBook) ok) => ReceiptsJournal.book(s).firstWhere(ok).timeout(const Duration(seconds: 8), onTimeout: () async {
          final b = await ReceiptsJournal.book(s).first;
          throw TestFailure('не дождались: долг ${b.debt}, предоплата ${b.free}, переплата ${b.over}');
        });
    await ReceiptsJournal.addAdvance(s, 6000, shiftId: 'sp-shift', employeeName: emp.name);
    await ReceiptsJournal.addOldDebt(s, 700, payUntil: '2026-01-10', employeeName: emp.name);
    var b = await until((b) => b.docs.isNotEmpty && b.advances.isNotEmpty);
    expect((b.debt, b.free, b.balance, b.lateSum), (700, 6000, -5300, 700));
    await bring(s, '51', credit: true);
    // Две кассы зачитывают разом: предоплата уходит один раз.
    await Future.wait([for (var n = 0; n < 2; n++) ReceiptsJournal.useAdvances(s, employeeName: emp.name).then<Object>((v) => v, onError: (Object e) => e)]);
    b = await until((b) => b.debt == 0 && b.free == 300);
    expect((b.debt, b.free, b.balance), (0, 300, -300), reason: 'старый долг 700 + накладная 5000 из 6000');
    expect(b.docs.expand((d) => d.pays).fold<double>(0, (a, p) => a + p.amount), 5700);
    // Предоплату, которую уже зачли, не удалить.
    await expectLater(ReceiptsJournal.removeAdvance(b.advances.single, employeeName: emp.name), throwsStateError);
    final inv = b.docs.firstWhere((d) => !d.isOld);
    await ReceiptsJournal.undoPay(inv, employeeName: emp.name);
    b = await until((b) => b.debt == 5000 && b.free == 5300);
    expect((b.free, b.balance), (5300, -300));
    // Зачли снова, накладную отменили — деньги за поставщиком, их переносим в предоплату.
    expect(await ReceiptsJournal.useAdvances(s, employeeName: emp.name), 5000);
    await ReceiptsJournal.cancel((await until((b) => b.debt == 0 && b.free == 300)).docs.firstWhere((d) => !d.isOld), employeeName: emp.name);
    b = await until((b) => b.over > 0 && b.debt == 0);
    expect((b.over, b.free, b.balance), (5000, 300, -5300));
    await ReceiptsJournal.book().firstWhere((x) => x.of(s).over == 5000).timeout(const Duration(seconds: 8)); // видно и в общем списке
    await ReceiptsJournal.moveOver(b.docs.firstWhere((d) => d.over > 0), employeeName: emp.name);
    b = await until((b) => b.over == 0 && b.free == 5300);
    expect((b.free, b.balance), (5300, -5300));
    final act = b.act(s, 'Кафе', DateTime(2000), DateTime(2026, 12, 26));
    expect(act, contains('долг до начала учёта: 700 ₽'));
    expect(act, contains('предоплата: 6 000 ₽'));
    expect(act, contains('Итого: вы должны нам 5 300 ₽'));
    // Итог сверки — всегда тот же, что на экране.
    final rows = b.rows;
    expect(rows.fold<double>(0, (a, r) => a + r.got - r.paid), b.balance);
  });

  for (final scale in [1.0, 1.5]) {
    testWidgets('оплата в приходе: часть, долг, предоплата, шрифт ×$scale', (t) async {
      t.view.physicalSize = const Size(393, 1500) * 2;
      t.view.devicePixelRatio = 2;
      addTearDown(t.view.reset);
      final inv = InvoiceDoc(lines: [InvoiceLine(name: 'Молоко', unitLabel: 'кг', qty: 10, price: 100)]);
      await t.pumpWidget(MediaQuery(
        data: MediaQueryData(size: const Size(393, 1500), textScaler: TextScaler.linear(scale)),
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          useInheritedMediaQuery: true,
          theme: AppTheme.current,
          home: Scaffold(
            body: Padding(
              padding: const EdgeInsets.all(16),
              child: StatefulBuilder(
                builder: (_, set) => ReceivePay(
                  doc: inv,
                  drawer: true,
                  advance: 300,
                  onMode: (c, part) => set(() => inv
                    ..credit = c
                    ..paidNow = part ? 0 : null),
                  onChanged: () => set(() {}),
                ),
              ),
            ),
          ),
        ),
      ));
      expect(find.byKey(const Key('receive-drawer')), findsOneWidget);
      await t.tap(find.byKey(const Key('receive-part')));
      await t.pump(const Duration(milliseconds: 300));
      await t.enterText(find.byKey(const Key('receive-part-sum')), '400');
      await t.pump();
      expect(find.textContaining('останется 600'), findsOneWidget);
      final dir = Platform.environment['SHOTS'];
      if (dir != null) await expectLater(find.byType(MaterialApp), matchesGoldenFile('$dir/sp-part-$scale.png'));
      await t.enterText(find.byKey(const Key('receive-part-sum')), '1000');
      await t.pump();
      expect(find.textContaining('долга не будет'), findsOneWidget);
      await t.tap(find.byKey(const Key('receive-credit')));
      await t.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const Key('receive-drawer')), findsNothing, reason: 'денег не отдавали');
      expect((inv.credit, inv.paidNow), (true, null));
      expect(t.takeException(), isNull);
    });
  }
}
