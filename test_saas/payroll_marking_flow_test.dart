// Зарплата и «Честный знак» (SaaS) на сервере данных: уволенный остаётся в
// расчёте, забытая смена, выплата из кассы; коды маркировки едут за
// позициями при делении, объединении и замене бутылки.
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/payroll_marking_flow_test.dart
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 4))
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
import 'package:hookah_pos/models/marking_code.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/models/payroll_adjustment.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/screens/admin/payroll_screen.dart';
import 'package:hookah_pos/services/piot_service.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/chestny_znak_service.dart';
import 'package:hookah_pos/services/firestore_service.dart';

import 'package:hookah_pos/theme/app_colors.dart';
import 'package:hookah_pos/theme/app_theme.dart';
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
  final cz = ChestnyZnakService();
  final run = DateTime.now().microsecondsSinceEpoch;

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
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('pay'), auth: _TestAuth());
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
  });
  tearDownAll(() => engine.dispose());

  Future<Map<String, dynamic>> raw(String c, String id) async =>
      (await AppScope.col(c).doc(id).get(_server)).data() ?? const {};

  // Смена, начатая давно: правила задним числом такую не пускают.
  Future<void> openShift(String id, String employee, DateTime since) => http.post(Uri.parse('$_url/__seed'),
      body: jsonEncode({
        'path': 'tenants/tenantA/staffShifts/$id',
        'data': {'employeeId': employee, 'endedAt': null, 'status': 'open', 'manual': false},
        'times': {'startedAt': since.millisecondsSinceEpoch},
      }));

  test('уволили — условия оплаты и отработанное остаются в расчёте', () async {
    final ref = AppScope.col('employees').doc('fired$run');
    final terms = {'hourlyRateEnabled': true, 'hourlyRate': 250, 'payHistory': const <Object>[]};
    await ref.set({'name': 'Олег', 'role': 'employee', 'pinHash': 'x', ...terms});
    // Смену забыли закрыть три дня назад.
    final since = DateTime.fromMillisecondsSinceEpoch(DateTime.now().millisecondsSinceEpoch).subtract(const Duration(days: 3));
    await openShift('f$run', ref.id, since);
    await fs.deleteEmployee(ref.id);
    expect((await ref.get(_server)).exists, isFalse);
    final e = (await fs.formerEmployeesOnce()).firstWhere((e) => e.id == ref.id);
    expect([e.hourlyRateEnabled, e.hourlyRate], [true, 250]);
    expect((await raw('formerEmployees', ref.id)).containsKey('pinHash'), isFalse);
    final s = await raw('staffShifts', 'f$run');
    expect((s['endedAt'] as Timestamp).toDate().difference(since).inHours, 8, reason: 'а не трое суток');
  });

  test('новую смену можно начать, даже если вчерашнюю забыли закрыть', () async {
    final e = Employee(id: 'late$run', name: 'Ира', pinCode: '1', role: 'employee');
    final since = DateTime.now().subtract(const Duration(hours: 30));
    await openShift('l$run', e.id, since);
    await AppScope.col('meta').doc('staffShiftState').set({
      'openByEmployee': {e.id: 'l$run'}
    }, SetOptions(merge: true));
    final id = await fs.clockIn(e);
    expect(id, isNot('l$run'));
    expect((await raw('staffShifts', 'l$run'))['autoClosed'], true);
  });

  test('выдали из кассы — выплата в ящике; отменили — вернулась', () async {
    await fs.addPayrollAdjustment(
        PayrollAdjustment(employeeId: 'p$run', type: PayrollAdjustment.payout, amount: 1500.5, at: DateTime.now()),
        cashShiftId: 'shift$run');
    final op = (await fs.cashOpsForShift('shift$run')).single;
    expect([op.amount, op.comment, op.signedAmount], [1500.5, 'Зарплата', -1500.5]);
    final now = DateTime.now();
    final a = (await fs.payrollAdjustmentsInRange(
            now.subtract(const Duration(hours: 1)), now.add(const Duration(hours: 1))))
        .firstWhere((a) => a.employeeId == 'p$run');
    await fs.cancelPayrollAdjustment(a, 'Анна');
    expect((await fs.cashOpsForShift('shift$run')).single.cancelled, isTrue);
  });

  test('коды маркировки: замена бутылки, деление, объединение, учебный чек', () async {
    czHoreca = false; // магазин: каждая бутылка по своему коду
    addTearDown(() => czHoreca = true);
    final p = await fs.createStockItem(
        InventoryItem(id: '', name: 'Вода $run', unit: InventoryUnit.pcs, quantity: 20, isMarked: true));
    final id = 'w$run';
    await AppScope.col('menuItems').doc(id).set(MenuItem(
          id: id,
          categoryId: '',
          name: 'Вода',
          price: 100,
          inventoryItemId: p.id,
          weight: 1,
          weightUnit: InventoryUnit.pcs,
        ).toMap());
    final water = (await fs.menuItemsByIds({id}))[id]!;
    final t = TableModel(id: 'm$run', name: 'Стол М', x: .1, y: .1);
    await fs.addTable(t);
    final a = await fs.openSession(table: t, employeeName: 'Анна');
    Future<SessionModel> bill(String id) async =>
        SessionModel.fromDoc(await AppScope.col('sessions').doc(id).get(_server));
    MarkingCode code(int n) => MarkingCode.tryParse('010460043993125621S$n${'$run'.substring(8)}\u001D93dGVz')!;
    String s(int n) => code(n).serial;
    Future<void> sell(String check, int n) async {
      await fs.addOrderItem(check, water);
      await cz.attachToReceipt(code(n), receiptId: check, menuItemId: water.id, itemName: water.name);
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }

    Future<Set<String>> codes(String check) async {
      final qty = qtyByItem((await bill(check)).orderItems);
      return {for (final c in await cz.codesForReceiptDetailed(check, qty: qty)) c.code.serial};
    }

    await sell(a, 1);
    await fs.changeOrderItemQty(a, (await bill(a)).orderItems.single.lineId, -1);
    for (var i = 0; i < 40 && (await cz.codesForReceipt(a)).isNotEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    await sell(a, 2);
    expect(await codes(a), {s(2)}, reason: 'в чек идёт бутылка, которую правда продали');
    expect(await cz.soldProblem(code(1), receiptId: a), isNull, reason: 'первая снова на полке');
    expect(await cz.soldProblem(code(2), receiptId: a), contains('уже в чеке'));

    await sell(a, 3);
    await sell(a, 4);
    await fs.addOrderItem(a, water); // добавили пальцем, без сканера
    expect(await fs.unscannedMarked(await bill(a)), ['Вода × 1']);
    final key = FirestoreService.splitKey((await bill(a)).orderItems.single);
    final b = await fs.splitOffItems(sessionId: a, tableId: t.id, employeeName: 'Анна', moveQty: {key: 2});
    final ca = await codes(a), cb = await codes(b);
    expect([ca.length, cb.length], [1, 2]);
    expect(ca.union(cb), {s(2), s(3), s(4)});
    await fs.mergeSessions(intoId: a, fromId: b);
    expect(await codes(a), {s(2), s(3), s(4)});

    await AppScope.col('sessions').doc(a).update({'training': true});
    expect(await cz.soldProblem(code(3), receiptId: 'x'), isNull, reason: 'учебный чек ничего не продал');
  });

  testWidgets('экран «Зарплата»: сумма, раскрыть сотрудника, выдать', (t) async {
    final id = 'scr$run', now = DateTime.now();
    await t.runAsync(() async {
      await AppScope.col('employees').doc(id).set({
        'name': 'Константин Великолепный',
        'role': 'employee',
        'shiftRateEnabled': true,
        'shiftRate': 3000,
        'payHistory': const <Object>[],
      });
      for (final (i, h) in [(1, 10.0), (2, .5)]) {
        final from = now.subtract(Duration(hours: 20 * i + 1));
        await http.post(Uri.parse('$_url/__seed'),
            body: jsonEncode({
              'path': 'tenants/tenantA/staffShifts/$id-$i',
              'data': {'employeeId': id, 'status': 'closed', 'manual': false},
              'times': {
                'startedAt': from.subtract(Duration(minutes: (h * 60).round())).millisecondsSinceEpoch,
                'endedAt': from.millisecondsSinceEpoch,
              },
            }));
      }
    });
    for (final (dark, scale, name) in [(true, 1.0, 'dark'), (false, 1.5, 'light')]) {
      await t.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => t.binding.setSurfaceSize(null));
      AppColors.palette = dark ? AppPalette.dark : AppPalette.light;
      addTearDown(() => AppColors.palette = AppPalette.dark);
      await t.pumpWidget(MaterialApp(
        theme: AppTheme.current,
        builder: (c, w) => MediaQuery(data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)), child: w!),
        home: PayrollScreen(actor: Employee(id: 'adm', name: 'Анна', pinCode: '1', role: 'admin')),
      ));
      final card = find.byKey(Key('payroll-$id'));
      for (var i = 0; i < 200 && card.evaluate().isEmpty; i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
        await t.pump(const Duration(milliseconds: 40));
      }
      await t.ensureVisible(card);
      await t.pump();
      // Смены могли попасть в прошлый месяц — тогда карточка пустая, это не ошибка экрана.
      await t.tap(card);
      await t.pump(const Duration(milliseconds: 400));
      expect(find.byKey(Key('payroll-pay-$id')), findsOneWidget);
      if (_shots.isNotEmpty) await expectLater(find.byType(MaterialApp), matchesGoldenFile('$_shots/pay-$name.png'));
      await closeScreen(t);
    }
  });
}
