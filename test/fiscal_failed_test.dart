// Непробитые кассовые чеки не теряются: отказ кассы и закрытие программы
// посреди оплаты видны в зале, пока чек не пробьют.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/models/fiscal_receipt.dart';
import 'package:hookah_pos/services/fiscal_failed.dart';
import 'package:hookah_pos/services/fiscal_queue.dart';
import 'package:hookah_pos/services/kassa_service.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/widgets/fiscal_failed_sheet.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Kassa implements KassaService {
  final asked = <String>[];
  FiscalReceiptResult answer = const FiscalReceiptResult.failure('нет бумаги');
  @override
  bool get isAvailable => true;
  @override
  Future<FiscalReceiptResult> sendReceipt(FiscalReceipt r) async {
    asked.add(r.receiptId);
    return answer;
  }
}

FiscalReceipt receipt(String id, {String entity = '', bool refund = false}) => FiscalReceipt(
      receiptId: id,
      entity: entity,
      refund: refund,
      items: const [FiscalReceiptItem(name: 'Стейк', price: 1450, quantity: 1)],
      payments: const [FiscalPayment('card', 1450)],
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Kassa kassa;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    kassaService = kassa = _Kassa();
    await FiscalFailed.start();
  });
  tearDown(() => kassaService = NoKassaService());

  test('чек из очереди отклонён — остаётся на виду; повтор — новым номером, пробит — уходит', () async {
    await FiscalQueue.enqueue(receipt('s1'));
    await FiscalQueue.flush();
    expect(FiscalQueue.pending.value, 0);
    expect(FiscalFailed.list.value.single.error, 'нет бумаги');
    expect(FiscalFailed.list.value.single.sessionId, 's1');

    kassa.answer = const FiscalReceiptResult.unreachable('выключена');
    expect((await FiscalFailed.retry(FiscalFailed.list.value.single)).unreachable, isTrue);
    expect(FiscalFailed.list.value, hasLength(1), reason: 'касса молчит — чек ждёт');
    kassa.answer = const FiscalReceiptResult.failure('смена истекла');
    await FiscalFailed.retry(FiscalFailed.list.value.single);
    expect(FiscalFailed.list.value.single.error, 'смена истекла');
    kassa.answer = const FiscalReceiptResult.success();
    await FiscalFailed.retry(FiscalFailed.list.value.single);
    expect(FiscalFailed.list.value, isEmpty);
    expect(kassa.asked, ['s1', 's1-r1', 's1-r1', 's1-r2'], reason: 'на старый номер касса ответила бы прежним отказом');
  });

  test('касса закрылась во время оплаты — после запуска напоминает; ответила — нет', () async {
    await FiscalFailed.opened('a', 'Стол 1', 500);
    await FiscalFailed.opened('b', 'VIP 2', 1450.5);
    await FiscalFailed.done('a');
    expect(FiscalFailed.list.value, isEmpty);
    await FiscalFailed.start();
    final f = FiscalFailed.list.value.single;
    expect([f.sessionId, f.table, f.sum, f.rejected, f.receipt], ['b', 'VIP 2', 1450.5, false, null]);
    await FiscalFailed.start();
    expect(FiscalFailed.list.value, hasLength(1), reason: 'второй запуск не задваивает');
    await FiscalFailed.byHand(f);
    await FiscalFailed.start();
    expect(FiscalFailed.list.value, isEmpty);
  });

  test('к какому счёту относится чек', () {
    expect(FiscalFailed.sessionOf(receipt('s1')), 's1');
    expect(FiscalFailed.sessionOf(receipt('s1-2', entity: '2')), 's1');
    expect(FiscalFailed.sessionOf(receipt('s1-refund', refund: true)), '');
    expect(FiscalFailed.sessionOf(receipt('s1-dfull')), '');
  });

  test('записи прежней версии читаются, старше недели и испорченные — нет', () async {
    String day(int n) => DateTime.now().subtract(Duration(days: n)).toIso8601String();
    SharedPreferences.setMockInitialValues({
      'fiscal_failed_v1': jsonEncode([
        {'receipt': receipt('old').toJson(), 'failedAt': day(30), 'error': 'x'},
        {'receipt': receipt('new').toJson(), 'failedAt': day(1), 'error': 'касса закрыта'},
        {'failedAt': day(0)},
        {'мусор': 1},
      ])
    });
    await FiscalFailed.start();
    expect(FiscalFailed.list.value.map((e) => e.key), ['new']);
    expect(FiscalFailed.list.value.single.sum, 1450);
  });

  for (final scale in [1.0, 1.6]) {
    testWidgets('список на телефоне, шрифт ×$scale', (t) async {
      await t.runAsync(() async {
        final font = FontLoader('Onest');
        for (final w in ['Regular', 'SemiBold', 'Bold']) {
          font.addFont(File('assets/fonts/Onest-$w.ttf').readAsBytes().then((b) => ByteData.view(b.buffer)));
        }
        await font.load();
        await FiscalFailed.keep(receipt('s1'), 'Нет бумаги в принтере чеков', sessionId: 's1', table: 'VIP 2');
        await FiscalFailed.opened('b', 'Стол 1', 500);
        await FiscalFailed.start();
      });
      await t.binding.setSurfaceSize(const Size(360, 900));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: AppTheme.current,
        home: MediaQuery(
          data: MediaQueryData(size: const Size(360, 900), textScaler: TextScaler.linear(scale)),
          child: const Scaffold(body: FiscalFailedSheet()),
        ),
      ));
      await t.pump();
      expect(find.textContaining(RegExp(r'^Чек на 1.?450 ₽ · VIP 2$')), findsOneWidget);
      expect(find.textContaining('Нет бумаги'), findsOneWidget);
      expect(find.text('Пробить снова'), findsOneWidget, reason: 'у чека без состава — только вручную');
      final dir = Platform.environment['SHOTS'] ?? '';
      if (dir.isNotEmpty) await expectLater(find.byType(MaterialApp), matchesGoldenFile('$dir/fiscal_failed_$scale.png'));
      kassa.answer = const FiscalReceiptResult.success();
      await t.runAsync(() async {
        await t.tap(find.text('Пробить снова'));
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await t.pump();
      expect(find.text('Пробить снова'), findsNothing);
      expect(FiscalFailed.list.value.map((e) => e.key), ['b']);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 5));
    });
  }
}
