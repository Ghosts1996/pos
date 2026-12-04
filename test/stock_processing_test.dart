import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:hookah_pos/models/inventory_models.dart';
import 'package:hookah_pos/utils/stock_expiry.dart';
import 'package:hookah_pos/utils/stock_processing.dart';
import 'package:hookah_pos/widgets/expiring_stock_banner.dart';

/// Разделка и сроки годности на кассе (SaaS): тот же расчёт, что в кабинете
/// (saas/console/stock-processing.js, saas-gateway/test.production.js).
void main() {
  final raw = InventoryItem(id: 'chick', name: 'Курица целая', unit: InventoryUnit.kg, quantity: 10, costPrice: 220);

  test('разделка: по весу, копейки сходятся, отход', () {
    final plan = planProcessing(raw, 8, const [
      ProcessingOutput(itemId: 'fillet', name: 'Филе', unit: InventoryUnit.kg, qty: 4),
      ProcessingOutput(name: 'Кости', unit: InventoryUnit.g, qty: 3000),
    ]);
    expect(plan.rawCost, 1760);
    expect(plan.outputs.fold<double>(0, (s, o) => s + o.cost), closeTo(1760, 1e-9));
    expect(plan.waste, 1000);
    expect(plan.wastePct, 12.5);
    expect(plan.outputs[0].unitCost, 251.43);
    expect(plan.outputs[1].unitCost, 251.43, reason: 'выход в граммах — цена за кг');
  });

  test('разделка: ценность, копейки в самый дорогой, штуки', () {
    final v = planProcessing(raw, 8, const [
      ProcessingOutput(name: 'Филе', unit: InventoryUnit.kg, qty: 4, coef: 3),
      ProcessingOutput(name: 'Кости', unit: InventoryUnit.kg, qty: 3),
    ]);
    expect(v.outputs[0].unitCost, closeTo(3 * v.outputs[1].unitCost, 0.02));
    final k = planProcessing(InventoryItem(id: 'r', name: 'Сыр', unit: InventoryUnit.kg, costPrice: 100), 1, [
      for (var i = 0; i < 3; i++) ProcessingOutput(name: 'Кусок $i', unit: InventoryUnit.kg, qty: 0.3),
    ]);
    expect((k.outputs.fold<double>(0, (s, o) => s + o.cost) * 100).round(), 10000);
    final pcs = planProcessing(InventoryItem(id: 't', name: 'Тушка', unit: InventoryUnit.pcs, costPrice: 300), 1, const [
      ProcessingOutput(name: 'Филе', unit: InventoryUnit.pcs, qty: 2, coef: 2),
      ProcessingOutput(name: 'Крыло', unit: InventoryUnit.pcs, qty: 2),
    ]);
    expect(pcs.outputs.fold<double>(0, (s, o) => s + o.cost), 300);
  });

  test('разделка: ошибки понятным текстом', () {
    Matcher msg(Pattern p) => throwsA(isA<ArgumentError>().having((e) => e.message.toString(), 'message', contains(p)));
    expect(() => planProcessing(raw, 8, const [ProcessingOutput(name: 'Филе', unit: InventoryUnit.kg, qty: 9)]), msg('больше, чем сырья'));
    expect(() => planProcessing(raw, 8, const [ProcessingOutput(name: 'Бульон', unit: InventoryUnit.l, qty: 1)]), msg('в весе'));
    expect(() => planProcessing(raw, 0, const [ProcessingOutput(name: 'Филе', unit: InventoryUnit.kg, qty: 1)]), msg('сколько сырья'));
    expect(() => planProcessing(raw, -3, const [ProcessingOutput(name: 'Филе', unit: InventoryUnit.kg, qty: 1)]), msg('сколько сырья'));
    expect(() => planProcessing(raw, 8, const [ProcessingOutput(itemId: 'chick', name: 'Курица', unit: InventoryUnit.kg, qty: 1)]),
        msg('тем же продуктом'));
  });

  test('прошлый акт: доли выходов', () {
    final a = ProcessingAct('A')
      ..raw = (itemId: 'chick', name: 'Курица', unit: InventoryUnit.kg, delta: -10, coef: 1)
      ..outs.add((itemId: 'fillet', name: 'Филе', unit: InventoryUnit.g, delta: 4000, coef: 2));
    expect(a.ratioOf(a.outs.first), closeTo(0.4, 1e-9));
  });

  test('сроки годности: по FIFO — остаток из самых новых приходов', () {
    final now = DateTime(2026, 12, 5, 10);
    final moves = [
      ExpiryMove(itemId: 'cream', delta: 2, createdAt: DateTime(2026, 12, 1), expires: DateTime(2026, 12, 6)),
      ExpiryMove(itemId: 'cream', delta: 2, createdAt: DateTime(2026, 12, 3), expires: DateTime(2026, 12, 12)),
      ExpiryMove(itemId: 'milk', delta: 5, createdAt: DateTime(2026, 12, 1), expires: DateTime(2026, 12, 4)),
      ExpiryMove(itemId: 'milk', delta: 5, createdAt: DateTime(2026, 12, 4)), // новый приход без срока
    ];
    final list = expiringBatches({'cream': 3, 'milk': 4}, moves, now: now);
    // Сливки: осталось 3 = 2 новых + 1 из старой партии (до 06.12).
    expect(list.map((b) => (b.itemId, b.left)).toList(), [('cream', 1.0)],
        reason: 'молоко: остаток 4 из нового прихода — старая партия уже израсходована');
    expect(list.first.hoursLeft, inInclusiveRange(24, 48));
    expect(expiryNote(DateTime(2026, 12, 6), now), 'завтра последний день');
    expect(expiryNote(DateTime(2026, 12, 5), now), 'сегодня последний день');
    expect(expiryNote(DateTime(2026, 12, 4), now), 'срок вышел');
    expect(parseYmd('2026-02-30'), isNull);
    expect(ymdOf(DateTime(2026, 3, 7)), '2026-03-07');
  });

  for (final scale in [1.0, 1.6]) {
    testWidgets('плашка «срок кончается» на телефоне, шрифт ×$scale', (tester) async {
      tester.view.physicalSize = const Size(360 * 3, 760 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      final item = InventoryItem(id: 'cream', name: 'Сливки 33% для кофе и десертов', unit: InventoryUnit.l, quantity: 3);
      InventoryItem? opened;
      await tester.pumpWidget(MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(size: const Size(360, 760), textScaler: TextScaler.linear(scale)),
          child: Scaffold(
            body: ListView(children: [
              ExpiringStockBanner(
                onOpen: (i) => opened = i,
                load: () async => [(item, ExpiringBatch('cream', 1, DateTime.now().add(const Duration(days: 1)), 30))],
              ),
            ]),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.text('Срок годности кончается'), findsOneWidget);
      expect(find.textContaining('завтра последний день'), findsOneWidget);
      await tester.tap(find.textContaining('Сливки 33%'));
      expect(opened?.id, 'cream');
      expect(tester.takeException(), isNull);
    });
  }
}
