// ignore_for_file: invalid_use_of_visible_for_testing_member
// Сквозная цепочка на настоящих экранах и сервисах: заказ (зал, весы,
// агрегатор с добавками), оплата, кассовый чек, бегунки по цехам, денежный
// ящик, склад по техкартам, возврат. Принтеры — подставные, по сети.
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/integration_chain_test.dart
@Timeout(Duration(minutes: 5))
library;

import 'dart:convert';
import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/employee.dart';
import 'package:hookah_pos/models/fiscal_receipt.dart';
import 'package:hookah_pos/models/inventory_models.dart';
import 'package:hookah_pos/models/marking_code.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/screens/employee/payment_screen.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/bill_receipt.dart';
import 'package:hookah_pos/services/payment_terminal_service.dart';
import 'package:hookah_pos/services/printer_service.dart';
import 'package:hookah_pos/services/kitchen_print.dart';
import 'package:hookah_pos/services/fiscal_failed.dart';
import 'package:hookah_pos/services/chestny_znak_service.dart';
import 'package:hookah_pos/services/chestny_znak_api_service.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/services/kassa_service.dart';
import 'package:hookah_pos/services/piot_service.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/utils/constants.dart';
import 'package:hookah_pos/services/fiscal_queue.dart';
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

/// Что и в каком порядке случилось: касса и терминал вместе.
final _log = <String>[];


/// Принтер чеков на порту 9100 своего адреса (127.0.0.2 — касса, .3 — кухня…).
class _Printer {
  _Printer(this.ip);
  final String ip;
  ServerSocket? _s;
  final jobs = <List<int>>[];
  Future<void> on() async {
    _s = await ServerSocket.bind(ip, 9100);
    _s!.listen((c) {
      final job = <int>[];
      c.listen(job.addAll, onDone: () => job.isNotEmpty ? jobs.add(job) : null, onError: (Object _) {});
    });
  }

  Future<void> off() async => _s?.close();

  /// Ящик открывает ESC p.
  int get kicks => jobs.where((j) {
        for (var i = 0; i + 1 < j.length; i++) {
          if (j[i] == 0x1B && j[i + 1] == 0x70) return true;
        }
        return false;
      }).length;
}

class _Kassa extends NoKassaService {
  final printed = <String, FiscalReceipt>{};
  bool dead = false;
  @override
  bool get isAvailable => true;
  @override
  Future<FiscalReceiptResult> sendReceipt(FiscalReceipt receipt) async {
    if (dead) return const FiscalReceiptResult.unreachable('нет связи');
    printed[receipt.receiptId] = receipt;
    return const FiscalReceiptResult.success();
  }

  Map<String, double> get money {
    final m = <String, double>{};
    for (final r in printed.values) {
      for (final p in r.payments) {
        m[p.type] = (m[p.type] ?? 0) + (r.refund ? -p.amount : p.amount);
      }
    }
    return m..removeWhere((_, v) => v.abs() < 0.005);
  }
}

/// Терминал по кабелю: касса знает, прошла ли оплата.
class _Terminal extends CliTerminalService {
  _Terminal() : super(exe: 'x', args: '');
  final asked = <double>[];
  bool fail = false;
  @override
  bool get isAvailable => true;
  @override
  Future<TerminalPaymentResult> pay(double amount, {BuildContext? context}) async {
    asked.add(amount);
    return fail ? const TerminalPaymentResult.failure('нет денег') : const TerminalPaymentResult.success(operationId: 'o', bank: 'Сбер');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;
  late FirestoreService fs;
  final emp = Employee(id: 'ic-adm', name: 'Мария', pinCode: '', role: AppConstants.roleAdmin);
  final cash = _Printer('127.0.0.2'), kitchen = _Printer('127.0.0.3'), bar = _Printer('127.0.0.4');
  final oldTerminal = paymentTerminalService;
  late _Kassa kassa;

  MenuItem item(String id, String cat, String name, double price, List<MenuItemComponent> recipe, {bool byWeight = false, List<ModifierGroup> mods = const []}) =>
      MenuItem(id: id, categoryId: cat, name: name, price: price, components: recipe, byWeight: byWeight, modifierGroups: mods);
  MenuItemComponent line(String id, double w, [InventoryUnit u = InventoryUnit.g]) => MenuItemComponent(inventoryItemId: id, weight: w, weightUnit: u);
  late final pizza = item('ic-pizza', 'ic-k', 'Маргарита', 600, [line('ic-flour', 200), line('ic-cheese', 100)], mods: [
    ModifierGroup(name: 'Борт', min: 0, max: 1, options: [
      ModifierOption(name: 'Сырный', price: 100, inventoryItemId: 'ic-cheese', weight: 50, weightUnit: InventoryUnit.g)
    ])
  ]);
  late final salad = item('ic-salad', 'ic-k', 'Салат на вес', 800, [line('ic-cheese', 1000)], byWeight: true);
  late final tea = item('ic-tea', 'ic-b', 'Чай', 200, [line('ic-leaf', 5)]);

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('chain9'), auth: _TestAuth());
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
    fs = FirestoreService();
    await AppScope.col('menuCategories').doc('ic-k').set({'name': 'Кухня', 'kind': 'kitchen', 'order': 1});
    await AppScope.col('menuCategories').doc('ic-b').set({'name': 'Бар', 'kind': 'bar', 'order': 2});
    await AppScope.col('tables').doc(TableModel.takeawayId).set({'name': 'С собой и доставка', 'activeSessionIds': [], 'status': 'free', 'maxOpenSessions': 200});
    for (final m in [pizza, salad, tea]) {
      await AppScope.col('menuItems').doc(m.id).set(m.toMap());
    }
    for (final p in [cash, kitchen, bar]) {
      await p.on();
    }
  });
  tearDownAll(() async {
    for (final p in [cash, kitchen, bar]) {
      await p.off();
    }
    engine.dispose();
  });
  setUp(() async {
    kassaService = kassa = _Kassa();
    activeReceiptPrinter = NetworkReceiptPrinter(ip: cash.ip, viaHub: false);
    printKitchenTickets = true;
    kitchenPrinterIp = kitchen.ip;
    barPrinterIp = bar.ip;
    drawerOnCash = true;
    for (final p in [cash, kitchen, bar]) {
      p.jobs.clear();
    }
  });
  tearDown(() {
    kassaService = NoKassaService();
    paymentTerminalService = oldTerminal;
    activeReceiptPrinter = null;
    printKitchenTickets = drawerOnCash = false;
    kitchenPrinterIp = barPrinterIp = '';
    applyBillFirst(const {});
  });

  Future<void> settle(WidgetTester t, [int k = 12]) async {
    for (var i = 0; i < k; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
      await t.pump(const Duration(milliseconds: 60));
      if (find.text('Без смены').evaluate().isNotEmpty) await t.tap(find.text('Без смены'), warnIfMissed: false);
    }
  }

  Future<void> open(WidgetTester t, SessionModel s) async {
    FiscalFailed.debugReset();
    await t.binding.setSurfaceSize(const Size(420, 2600));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(MaterialApp(key: UniqueKey(), theme: AppTheme.current, home: PaymentScreen(session: s, employeeId: emp.id, employeeName: emp.name)));
    await settle(t, 15);
  }

  Future<void> tap(WidgetTester t, Finder f) async {
    await t.ensureVisible(f);
    await t.tap(f);
    await settle(t);
  }

  final payB = find.byKey(const ValueKey('pay-button'));

  Future<T> live<T>(WidgetTester t, Future<T> Function() job) async => (await t.runAsync(job)) as T;
  Future<Map<String, dynamic>> doc(WidgetTester t, String path) => live(t, () async =>
      (await AppScope.col(path.split('/').first).doc(path.split('/').last).get(const GetOptions(source: Source.server))).data() ?? <String, dynamic>{});

  Future<void> fill(WidgetTester t) => live(t, () async {
        for (final (id, name) in const [('ic-flour', 'Мука'), ('ic-cheese', 'Сыр'), ('ic-leaf', 'Чай листовой')]) {
          await AppScope.col('inventoryItems').doc(id).set({'name': name, 'unit': 'g', 'quantity': 10000, 'active': true, 'costPrice': 500});
        }
      });
  Future<List<num>> left(WidgetTester t) async => [for (final id in ['ic-flour', 'ic-cheese', 'ic-leaf']) (await doc(t, 'inventoryItems/$id'))['quantity'] as num];

  Future<void> closed(WidgetTester t, String id) async {
    Map<String, dynamic> d = {};
    for (var i = 0; i < 120 && d['status'] != 'closed'; i++) {
      await settle(t, 3);
      d = await doc(t, 'sessions/$id');
    }
    await settle(t, 40);
    final seen = [for (final w in t.widgetList<Text>(find.byType(Text))) w.data].whereType<String>().join(' | ');
    expect(d['status'], 'closed', reason: seen);
  }

  var n = 0;
  Future<SessionModel> hall(WidgetTester t, {double weight = 0, int pizzas = 1}) => live(t, () async {
        final table = TableModel(id: 'ic-t${++n}', name: 'Стол $n', x: 0.4, y: 0.4);
        await fs.addTable(table);
        final id = await fs.openSession(table: table, employeeName: emp.name, guests: 1);
        for (var i = 0; i < pizzas; i++) {
          await fs.addOrderItem(id, pizza, mods: ['Сырный']);
        }
        if (weight > 0) await fs.addOrderItem(id, salad, weightKg: weight);
        await fs.addOrderItem(id, tea);
        final want = pizzas + 1 + (weight > 0 ? 1 : 0);
        return fs.sessionStream(id).where((s) => s != null && s.orderItems.fold<int>(0, (a, i) => a + i.qty) == want).map((s) => s!).first.timeout(const Duration(seconds: 15));
      });

  testWidgets('зал: добавка, весы, наличные и терминал → чек, бегунки, ящик, склад; возврат в потери и обратно', (t) async {
    await fill(t);
    final term = _Terminal();
    paymentTerminalService = term;
    final s = await hall(t, weight: 0.35);
    // 600+100 + 800×0,35 + 200 = 1180
    await live(t, () => fs.releaseDrafts(s.id));
    await live(t, () => printAcceptedOrder(s.id));
    expect([kitchen.jobs.length, bar.jobs.length, cash.jobs.length], [1, 1, 0], reason: 'бегунки — по цехам, чековый молчит');

    final fresh = await live(t, () async => SessionModel.fromDoc(await AppScope.col('sessions').doc(s.id).get()));
    await open(t, fresh);
    await tap(t, find.text('Разделить оплату или другой способ'));
    Finder field(String label) => find
        .descendant(of: find.ancestor(of: find.textContaining(label), matching: find.byType(Row)).first, matching: find.byType(TextField))
        .first;
    for (final (label, sum) in [('Наличными', '500'), ('терминала', '680')]) {
      await tap(t, field(label));
      await t.enterText(field(label), sum);
      await settle(t, 2);
    }
    await tap(t, payB);
    await closed(t, s.id);
    expect(term.asked, [680]);
    expect(kassa.money, {'cash': 500, 'card': 680});
    expect(kassa.printed.values.single.items.map((i) => '${i.name.split(' (').first} ${i.quantity}'), contains('Салат на вес 0.35'));
    expect(cash.kicks, 1, reason: 'наличные — ящик открылся один раз');
    expect(await left(t), [9800, 10000 - 150 - 350, 9995], reason: 'добавка и вес списаны');
    final d = await doc(t, 'sessions/${s.id}');
    expect([d['paymentCash'], d['paymentTerminal'], d['stockDone']], [500, 680, isNot(false)]);

    // Возврат: блюдо съели — остаток тот же, а в журнале пара строк.
    Future<List<String>> moves() => live(t, () async => [
          for (final m in (await AppScope.col('inventoryMovements').where('itemId', isEqualTo: 'ic-flour').get(const GetOptions(source: Source.server))).docs)
            if (m.data()['cancelled'] != true) '${m.data()['type']} ${m.data()['delta']} ${'${m.data()['reason']}'.split(':').first}'
        ]..sort());
    final before = await moves();
    await live(t, () => fs.refundSession(s.id, employeeName: 'Мария'));
    expect(await live(t, () => fs.writeOffRefundedSession(s.id, employeeName: 'Мария')), isTrue);
    expect(await live(t, () => fs.writeOffRefundedSession(s.id, employeeName: 'Мария')), isFalse, reason: 'второй раз — нет');
    expect((await moves()).length, before.length + 2);
    expect(await left(t), [9800, 9500, 9995], reason: 'остаток прежний');
    await closeScreen(t);
  });

  testWidgets('возврат: потери остаток не меняют, отмена возврата возвращает как было', (t) async {
    await fill(t);
    final s = await hall(t);
    await live(t, () async {
      await fs.closeSessionWithPayment(s.id, s.tableId, cash: 900, card: 0, terminal: 0, comp: 0, orderItems: s.orderItems, employeeName: 'Мария', expectedTotal: 900);
      await fs.finishPendingStock();
    });
    Future<Map<String, num>> sums() => live(t, () async {
          final m = <String, num>{};
          for (final d in (await AppScope.col('inventoryMovements').where('itemId', isEqualTo: 'ic-cheese').get(const GetOptions(source: Source.server))).docs) {
            final v = d.data();
            if (v['cancelled'] == true) continue;
            final kind = v['type'] == 'refund' ? 'возврат' : '${v['reason']}'.startsWith('Продажа') ? 'продажа' : 'потери';
            m[kind] = (m[kind] ?? 0) + (v['delta'] as num);
          }
          return m;
        });
    final base = await sums(), stock = await left(t);
    num diff(Map<String, num> a, String k) => (a[k] ?? 0) - (base[k] ?? 0);
    await live(t, () => fs.refundSession(s.id, employeeName: 'Мария'));
    expect(await live(t, () => fs.writeOffRefundedSession(s.id, employeeName: 'Мария')), isTrue);
    final after = await sums();
    expect([diff(after, 'возврат'), diff(after, 'потери'), diff(after, 'продажа')], [150, -150, 0]);
    expect(await left(t), stock);
    await live(t, () => fs.undoRefundSession(s.id, employeeName: 'Мария'));
    final undone = await sums();
    expect([diff(undone, 'возврат'), diff(undone, 'потери')], [0, 0], reason: 'снова обычная продажа');
    expect(await left(t), stock);
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 40));
  });

  testWidgets('агрегатор: добавка со склада, бегунок сразу, свой чек не двоится, ящик закрыт', (t) async {
    await fill(t);
    const id = 'ic-agg';
    await live(t, () async {
      await AppScope.col('sessions').doc(id).set({
        'tableId': TableModel.takeawayId, 'tableName': 'Яндекс №1', 'status': 'active', 'orderType': 'takeaway', 'deliveryStatus': 'new', 'deliveryOpen': true,
        'source': 'yandex_eda', 'payMethod': 'aggregator', 'employeeName': 'Яндекс Еда', 'startTime': Timestamp.now(), 'plannedEnd': Timestamp.now(), 'orderItems': [],
        'pricedLines': [{'id': 'ic-pizza', 'name': 'Маргарита', 'qty': 2, 'price': 840.0, 'mods': ['Сырный']}],
      });
      await AppScope.col('tables').doc(TableModel.takeawayId).set({'name': 'С собой и доставка', 'activeSessionIds': [id], 'status': 'occupied', 'maxOpenSessions': 200});
      await http.post(Uri.parse('$_url/__seed'), body: jsonEncode({
        'path': 'tenants/tenantA/guestOrders/go-$id',
        'times': {'createdAt': DateTime.now().millisecondsSinceEpoch},
        'data': {'sessionId': id, 'tableId': TableModel.takeawayId, 'tableName': 'Яндекс', 'clientUid': '', 'guestName': '', 'orderType': 'takeaway', 'status': 'new', 'source': 'yandex_eda',
          'items': [{'menuItemId': 'ic-pizza', 'name': 'Маргарита', 'price': 840.0, 'qty': 2, 'mods': ['Сырный']}]},
      }));
      await fs.acceptAppOrder(SessionModel.fromDoc(await AppScope.col('sessions').doc(id).get()), employeeName: 'Мария');
    });
    expect(await live(t, () => printAcceptedOrder(id)), isNull);
    expect([kitchen.jobs.length, bar.jobs.length], [1, 0]);
    final s = await live(t, () async => SessionModel.fromDoc(await AppScope.col('sessions').doc(id).get()));
    await open(t, s);
    await tap(t, payB);
    await closed(t, id);
    final d = await doc(t, 'sessions/$id');
    expect([d['paymentAggregator'], d['paymentCash'], d['paymentCard']], [1680, 0, 0]);
    expect(cash.kicks, 0);
    expect(await left(t), [9600, 9700, 10000], reason: 'две пиццы с сырным бортом');
    expect(kassa.printed.length, lessThanOrEqualTo(1));
    await closeScreen(t);
  });

  testWidgets('карта прошла, а ККТ и принтер умерли: счёт закрыт, склад списан, чек доходит потом один раз', (t) async {
    await fill(t);
    final term = _Terminal();
    paymentTerminalService = term;
    final s = await hall(t);
    kassa.dead = true;
    await live(t, cash.off);
    await open(t, s);
    await tap(t, find.text('Терминал'));
    await tap(t, payB);
    await closed(t, s.id);
    expect(term.asked, [900], reason: 'второго списания нет');
    expect(await left(t), [9800, 9850, 9995]);
    expect(cash.kicks, 0);
    await closeScreen(t);
    kassa.dead = false;
    await live(t, cash.on);
    for (var i = 0; i < 3; i++) {
      await live(t, FiscalQueue.flush);
    }
    expect(kassa.money, {'card': 900});
    expect(kassa.printed, hasLength(1));
  });

  testWidgets('терминал связан, а кассир жмёт «Картой»: касса переспросит и проведёт терминалом', (t) async {
    await fill(t);
    final term = _Terminal();
    paymentTerminalService = term;
    final s = await hall(t);
    await open(t, s);
    await tap(t, find.text('Картой'));
    await tap(t, payB);
    expect(find.text('Терминал эту оплату не подтвердил'), findsOneWidget);
    expect((await doc(t, 'sessions/${s.id}'))['status'], isNot('closed'));
    await tap(t, find.text('Провести терминалом'));
    await closed(t, s.id);
    expect(term.asked, [900]);
    final d = await doc(t, 'sessions/${s.id}');
    expect([d['paymentTerminal'], d['paymentCard']], [900, 0]);
    await closeScreen(t);
  });

  testWidgets('«Честный знак» ответил поздно и запретил — счёт не оплатить, пока товар в нём', (t) async {
    await fill(t);
    final s = await hall(t);
    final cz = ChestnyZnakService();
    final code = MarkingCode.tryParse('0104600439931256${'21'}${'a' * 13}')!;
    await live(t, () async {
      await cz.attachToReceipt(code, receiptId: s.id, menuItemId: 'ic-tea', itemName: 'Чай');
      await cz.settleLate(code, Future.value(const ChestnyZnakCodeCheck(code: 'x', valid: false, alreadyRetired: false)), receiptId: s.id);
      expect(await cz.refusedIn(s.id, qty: const {'ic-tea': 1}), hasLength(1));
      expect(await cz.refusedIn(s.id, qty: const {'ic-pizza': 1}), isEmpty, reason: 'убрали из счёта — можно платить');
    });
    await open(t, s);
    await tap(t, find.text('Картой'));
    await tap(t, payB);
    expect(find.text('Этот товар продавать нельзя'), findsOneWidget);
    expect(kassa.printed, isEmpty);
    await tap(t, find.text('Понятно'));
    await closeScreen(t);
  });
}
