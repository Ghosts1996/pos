// ignore_for_file: invalid_use_of_visible_for_testing_member
// Экран оплаты (SaaS): способ — одной плиткой, сдача и «Оплатить» на виду,
// поля сумм — когда счёт делят. Снимки: SHOTS=<папка> --update-goldens.
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/payment_tiles_test.dart
@Timeout(Duration(minutes: 5))
library;

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/employee.dart';
import 'package:hookah_pos/models/fiscal_receipt.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/screens/employee/payment_screen.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/services/guest_link_service.dart';
import 'package:hookah_pos/services/payment_terminal_service.dart';
import 'package:hookah_pos/services/receipt_toggles.dart';
import 'package:hookah_pos/services/kassa_service.dart';
import 'package:hookah_pos/services/live_integrations.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/utils/constants.dart';
import 'package:hookah_pos/utils/money.dart';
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

final _old = paymentTerminalService;

/// Терминал банка: сколько раз и на какую сумму его просили списать.
class _Terminal extends PaymentTerminalService {
  final charges = <double>[];
  bool fail = false;
  @override
  bool get isAvailable => true;
  @override
  Future<TerminalPaymentResult> pay(double amount, {BuildContext? context}) async {
    charges.add(amount);
    if (fail) return const TerminalPaymentResult.failure('карта отклонена');
    return const TerminalPaymentResult.success(operationId: 'op', bank: 'Сбер');
  }
}

/// Онлайн-касса подключена (чек ей пробить нечем — ККТ в тесте нет).
class _OnKassa extends NoKassaService {
  @override
  bool get isAvailable => true;
}

/// Кассу подключили или отключили на другом устройстве, пока открыта оплата.
Future<void> _kassa(WidgetTester t, bool on) async {
  kassaService = on ? _OnKassa() : NoKassaService();
  LiveIntegrations.changes.value++;
  await t.pump(const Duration(milliseconds: 400));
}

void main() {
  tearDown(() => kassaService = NoKassaService());
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;
  late SessionModel session;
  final emp = Employee(id: 'pt-adm', name: 'Мария', pinCode: '', role: AppConstants.roleAdmin);

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('ptile'), auth: _TestAuth());
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
    final fs = FirestoreService();
    await AppScope.col('menuCategories').doc('pt-hk').set({'name': 'Кальяны', 'kind': 'hookah', 'order': 1});
    await AppScope.col('menuCategories').doc('pt-bar').set({'name': 'Бар', 'kind': 'bar', 'order': 2});
    final items = [
      MenuItem(id: 'pt-1', categoryId: 'pt-hk', name: 'Кальян классический', price: 1100),
      MenuItem(id: 'pt-2', categoryId: 'pt-bar', name: 'Чай', price: 230),
    ];
    for (final m in items) {
      await AppScope.col('menuItems').doc(m.id).set(m.toMap());
    }
    final table = TableModel(id: 'pt-t', name: 'Стол 1', x: 0.4, y: 0.4);
    await fs.addTable(table);
    final id = await fs.openSession(table: table, employeeName: emp.name, guests: 2);
    for (final m in items) {
      await fs.addOrderItem(id, m);
    }
    session = await fs
        .sessionStream(id)
        .where((s) => s != null && s.orderItems.length >= 2)
        .map((s) => s!)
        .first
        .timeout(const Duration(seconds: 15));
  });
  tearDownAll(() => engine.dispose());
  tearDown(() => paymentTerminalService = _old);

  Future<void> open(WidgetTester t, {double scale = 1, Size size = const Size(360, 760)}) async {
    await t.runAsync(() async {
      final font = FontLoader('Onest');
      for (final w in ['Regular', 'Medium', 'SemiBold', 'Bold']) {
        font.addFont(File('assets/fonts/Onest-$w.ttf').readAsBytes().then((b) => ByteData.view(b.buffer)));
      }
      await font.load();
      final icons = File('${Platform.environment['FLUTTER_ROOT'] ?? ''}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf');
      if (icons.existsSync()) {
        await (FontLoader('MaterialIcons')..addFont(icons.readAsBytes().then((b) => ByteData.view(b.buffer)))).load();
      }
    });
    await t.binding.setSurfaceSize(size);
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: AppTheme.current,
        home: Builder(
            builder: (c) => MediaQuery(
                data: MediaQuery.of(c).copyWith(size: size, textScaler: TextScaler.linear(scale)),
                child: PaymentScreen(session: session, employeeId: emp.id, employeeName: emp.name)))));
    for (var i = 0; i < 15; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
      await t.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> tap(WidgetTester t, Finder f) async {
    await t.ensureVisible(f);
    await t.tap(f);
    await t.pump(const Duration(milliseconds: 100));
    await t.pump(const Duration(milliseconds: 400));
  }

  Future<void> shot(WidgetTester t, String name) async {
    expect(t.takeException(), isNull, reason: name);
    final dir = Platform.environment['SHOTS'] ?? '';
    if (dir.isNotEmpty) await expectLater(find.byType(MaterialApp), matchesGoldenFile('$dir/pay_$name.png'));
  }

  String button(WidgetTester t) => t
      .widget<Text>(find.descendant(of: find.byKey(const ValueKey('pay-button')), matching: find.byType(Text)))
      .data!;
  bool enabled(WidgetTester t) => t.widget<FilledButton>(find.byKey(const ValueKey('pay-button'))).onPressed != null;

  String? change(WidgetTester t) => t.widget<Text>(find.byKey(const ValueKey('pay-change'))).data;

  testWidgets('касса выключилась после «Списать»: оплата открыта снова — бонусы зачтены, «назад» их возвращает', (t) async {
    final link = GuestLinkService(), was = session;
    Future<Map<String, dynamic>> guest() async => (await AppScope.loyaltyCol('clients').doc('pt-g').get()).data()!;
    Future<void> hold(double amount) => t.runAsync(() async {
          await AppScope.loyaltyCol('clients').doc('pt-g').set({'name': 'Анна', 'phone': '79005550055', 'bonusBalance': 500, 'visits': 1});
          expect(await link.redeemBonuses(clientUid: 'pt-g', sessionId: was.id, requested: amount), amount);
          session = SessionModel.fromDoc(await AppScope.col('sessions').doc(was.id).get());
        });
    await hold(100);
    await open(t);
    expect(button(t), 'Оплатить ${rub(1230)}');
    expect(find.textContaining('Списано ${rub(100)}'), findsOneWidget);
    await t.runAsync(() async => expect((await guest())['bonusBalance'], 400));
    await t.tap(find.byType(BackButton).first);
    for (var i = 0; i < 30; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
      await t.pump(const Duration(milliseconds: 50));
    }
    await t.runAsync(() async => expect((await guest())['bonusBalance'], 500, reason: 'не оплатили — вернулись'));
    await t.pumpWidget(const SizedBox());

    // Списали 500, а из счёта потом убрали еду: бонусами можно закрыть только чай за 230.
    await hold(500);
    await open(t);
    expect(button(t), 'Оплатить ${rub(1330)}');
    await t.runAsync(() async {
      for (var i = 0; i < 50 && (await guest())['bonusBalance'] != 500; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 40));
      }
      expect((await guest())['bonusBalance'], 500);
    });
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(minutes: 2)); // ожидания записи, начатой под часами теста
    session = was;
  });

  testWidgets('способ — одним нажатием, сдача и сумма всегда на виду', (t) async {
    paymentTerminalService = _Terminal();
    await open(t);
    expect(button(t), 'Оплатить ${rub(1330)}');
    expect(find.text('Наличными:'), findsNothing, reason: 'поля сумм спрятаны');
    await shot(t, 'cash');

    await tap(t, find.text(rub(5000).replaceAll(RegExp(r'\s?₽'), '')));
    expect(change(t), rub(3670));
    await shot(t, 'change');

    await tap(t, find.text('Без сдачи'));
    expect(change(t), rub(0));
    await tap(t, find.text('Другая'));
    await t.enterText(find.byType(TextField).first, '2050');
    await t.pump();
    expect(change(t), rub(720));
    expect(enabled(t), isTrue);
    await tap(t, find.text('Свернуть суммы'));

    await tap(t, find.text('Картой'));
    expect(find.byKey(const ValueKey('pay-change')), findsNothing);
    expect(find.text(rub(5000).replaceAll(RegExp(r'\s?₽'), '')), findsNothing, reason: 'купюры — только к наличным');
    expect(enabled(t), isTrue);
    await tap(t, find.text('Терминал'));
    expect(find.text('Провести ${rub(1330)} на терминале'), findsOneWidget);
    await shot(t, 'terminal');

    // Гость добавил чаевые, пока кассир смотрит на экран, — сумма выросла сама.
    await t.runAsync(() => AppScope.col('tips').doc('pt-tip').set({
          'sessionId': session.id, 'tableId': 'pt-t', 'tableName': 'Стол 1', 'amount': 200, 'status': 'pending',
          'onBill': true, 'employeeId': emp.id, 'employeeName': emp.name, 'createdAt': DateTime.now(),
        }));
    for (var i = 0; i < 60 && button(t) != 'Оплатить ${rub(1530)}'; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
      await t.pump(const Duration(milliseconds: 50));
    }
    expect(button(t), 'Оплатить ${rub(1530)}');
    expect(enabled(t), isTrue, reason: 'чаевые — на том же способе');
    expect(find.text('Провести ${rub(1530)} на терминале'), findsOneWidget);
    await _kassa(t, true);
    expect(button(t), 'Оплатить ${rub(1530)} на терминале');
    expect(find.textContaining('вместе с чаевыми'), findsOneWidget);
    await _kassa(t, false);
    await shot(t, 'no_kassa');

    // Делят: часть картой, остаток — наличными.
    await tap(t, find.text('Разделить оплату или другой способ'));
    final fields = find.byType(TextField);
    expect(find.text('Банковской картой:'), findsOneWidget);
    await shot(t, 'split');
    expect(fields, findsWidgets);
    await closeScreen(t);
    await ReceiptToggles.load();
    await open(t);
    expect(find.text('Наличными:'), findsOneWidget, reason: 'открыл суммы — касса помнит');
    await tap(t, find.text('Свернуть суммы'));
    await closeScreen(t);
  });

  for (final (name, size, scale) in [
    ('large_font', const Size(360, 760), 1.6),
    ('terminal5', const Size(360, 640), 1.3),
    ('monoblock', const Size(1366, 768), 1.0),
  ]) {
    testWidgets('$name — без переполнений', (t) async {
      paymentTerminalService = _Terminal();
      await open(t, scale: scale, size: size);
      expect(find.byKey(const ValueKey('pay-button')).hitTestable(), findsOneWidget);
      await tap(t, find.text('Терминал'));
      await shot(t, name);
      await closeScreen(t);
    });
  }

  // Онлайн-касса подключена: «Чек гостю» до оплаты и уже пробитый чек.
  for (final (name, size, scale) in [
    ('phone', const Size(390, 844), 1.0),
    ('large_font', const Size(360, 760), 1.6),
    ('terminal5', const Size(360, 640), 1.3),
    ('monoblock', const Size(1366, 768), 1.0),
  ]) {
    testWidgets('чек до оплаты, $name — без переполнений', (t) async {
      final was = session;
      kassaService = _OnKassa();
      await open(t, scale: scale, size: size);
      await tap(t, find.text('Картой'));
      expect(find.byKey(const ValueKey('pay-bill')).hitTestable(), findsOneWidget);
      expect(find.byKey(const ValueKey('pay-button')).hitTestable(), findsOneWidget);
      await shot(t, 'bill_$name');
      await closeScreen(t);
      session = (await t.runAsync(() async {
        final ref = AppScope.col('sessions').doc(was.id);
        await ref.update({
          'billReceipt': {
            'at': DateTime(2027, 1, 2, 21, 5).millisecondsSinceEpoch,
            'parts': [
              FiscalReceipt(
                receiptId: '${was.id}-b1',
                items: const [FiscalReceiptItem(name: 'Чай', price: 1330, quantity: 1)],
                payments: const [FiscalPayment('credit', 1330)],
              ).toJson()
            ],
          }
        });
        return SessionModel.fromDoc(await ref.get());
      }))!;
      await open(t, scale: scale, size: size);
      expect(find.byKey(const ValueKey('pay-bill-note')).hitTestable(), findsOneWidget);
      await shot(t, 'billed_$name');
      await closeScreen(t);
      await t.runAsync(() => AppScope.col('sessions').doc(was.id).update({'billReceipt': FieldValue.delete()}));
      session = was;
    });
  }
}
