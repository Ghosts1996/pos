// Склад считают касса, сервер и кабинет — на одних данных числа обязаны
// совпасть. Образец (случайные склады, техкарты и цепочки действий вместе с
// ответами сервера) собирает saas-gateway/tools/stock-parity.js; здесь те же
// действия повторяет касса. Большой прогон — свой файл:
//   node saas-gateway/tools/stock-parity.js 50000 1 /tmp/p.jsonl
//   PARITY=/tmp/p.jsonl flutter test --dart-define=SAAS_MODE=true test/stock_parity_test.dart
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/models/inventory_models.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/utils/parse.dart';
import 'package:hookah_pos/utils/recipe_math.dart';
import 'package:hookah_pos/utils/stock_processing.dart';

bool _near(num? a, num? b) => a == null || b == null
    ? a == b
    : (a - b).abs() <= 1e-7 * [1.0, a.abs().toDouble(), b.abs().toDouble()].reduce(math.max);

void main() {
  test('касса, сервер и кабинет считают склад одинаково', () {
    final file = File(Platform.environment['PARITY'] ?? 'test/fixtures/stock_parity.jsonl');
    var cases = 0;
    final bad = <String>[];
    for (final row in file.readAsLinesSync()) {
      if (row.isEmpty) continue;
      cases++;
      final c = jsonDecode(row) as Map<String, dynamic>;
      final want = c['want'] as Map<String, dynamic>;
      void check(String what, num? got, num? server) {
        if (!_near(got, server)) bad.add('${c['seed']} $what: касса $got, сервер $server');
      }

      void checkMap(String what, Map<String, double> got, Map<String, dynamic> server) {
        for (final k in {...got.keys, ...server.keys}) {
          check('$what · $k', got[k] ?? 0, (server[k] as num?) ?? 0);
        }
      }

      final stock = {
        for (final e in (c['stock'] as Map<String, dynamic>).entries)
          e.key: InventoryItem.fromMap(e.key, Map<String, dynamic>.from(e.value as Map)),
      };
      final menu = {
        for (final e in (c['menu'] as Map<String, dynamic>).entries)
          e.key: MenuItem.fromMap({...(e.value as Map).cast<String, dynamic>(), 'id': e.key}),
      };
      for (final m in menu.values) {
        check('себестоимость ${m.id}', m.costPrice(stock), want['cost'][m.id] as num?);
        checkMap('расход ${m.id}', portionNeeds(m, stock, skipMissing: true)!, want['needs'][m.id] as Map<String, dynamic>);
      }
      (want['prepared'] as Map<String, dynamic>).forEach((id, v) => check('заготовка $id', preparedCostPrice(stock[id]!, stock), v as num?));

      void change(String id, double delta, [double? cost]) {
        final it = stock[id]!;
        stock[id] = it.copyWith(quantity: tidy(it.quantity + delta), costPrice: cost ?? it.costPrice);
      }

      double average(InventoryItem it, double qty, double price) =>
          toKop(averagedCost(have: it.quantity, oldCost: it.costPrice, output: qty, batchCost: price));
      for (final o in (c['ops'] as List).cast<Map<String, dynamic>>()) {
        final qty = (o['qty'] as num?)?.toDouble() ?? 0;
        switch (o['op']) {
          case 'receipt':
            final price = (o['cost'] as num).toDouble();
            change(o['id'] as String, qty, price > 0 ? average(stock[o['id']]!, qty, price) : null);
          case 'sale' || 'refund':
            final m = menu[o['dish']]!;
            final line = OrderItem(menuItemId: m.id, name: m.name, price: m.price, qty: qty.toInt(), mods: const [], since: DateTime(2026));
            for (final d in saleDraws([line], menu, stock).values) {
              change(d.inventoryItemId, o['op'] == 'sale' ? -d.qty : d.qty);
            }
          case 'produce':
            final it = stock[o['id']]!;
            if (!it.isPrepared) continue;
            final batch = preparedCostPrice(it, stock);
            final next = batch != null && batch > 0 ? average(it, qty, batch) : null;
            productionDraws(it, qty, stock).forEach((id, q) => change(id, -q));
            change(it.id, qty, next);
          case 'writeoff':
            change(o['id'] as String, -qty);
          case 'count':
            change(o['id'] as String, tidy((o['fact'] as num).toDouble() - stock[o['id']]!.quantity));
        }
      }
      (want['end'] as Map<String, dynamic>).forEach((id, v) {
        final (q, cost) = ((v as List)[0] as num, v[1] as num);
        // Остаток хранится до девятого знака: тысяча сложений — та же точность.
        if ((stock[id]!.quantity - q).abs() > 2e-7 * math.max(1.0, q.abs())) bad.add('${c['seed']} остаток $id: касса ${stock[id]!.quantity}, сервер $q');
        if ((stock[id]!.costPrice - cost).abs() > 0.0051) bad.add('${c['seed']} цена $id: касса ${stock[id]!.costPrice}, сервер $cost');
        expect(stock[id]!.costPrice.isFinite && stock[id]!.costPrice >= 0, isTrue);
      });

      final p = c['processing'] as Map<String, dynamic>;
      Map<String, dynamic> got;
      try {
        final raw = InventoryItem.fromMap('r0', Map<String, dynamic>.from((c['stock'] as Map)['r0'] as Map));
        final plan = planProcessing(raw, (p['take'] as num).toDouble(), [
          for (final o in (p['outs'] as List).cast<Map<String, dynamic>>())
            ProcessingOutput(
                name: o['name'] as String,
                unit: InventoryUnitX.fromName(o['unit'] as String?),
                qty: (o['qty'] as num).toDouble(),
                coef: (o['coef'] as num).toDouble()),
        ]);
        got = {'rawCost': plan.rawCost, 'costs': [for (final o in plan.outputs) o.cost], 'unit': [for (final o in plan.outputs) o.unitCost], 'waste': plan.waste};
      } on ArgumentError {
        got = {'error': true};
      }
      final server = want['processing'] as Map<String, dynamic>;
      if (got.containsKey('error') != server.containsKey('error')) {
        bad.add('${c['seed']} разделка: касса $got, кабинет $server');
      } else if (!got.containsKey('error')) {
        check('разделка: сырьё', got['rawCost'] as num, server['rawCost'] as num);
        check('разделка: отход', got['waste'] as num, server['waste'] as num);
        for (final k in ['costs', 'unit']) {
          for (var i = 0; i < (got[k] as List).length; i++) {
            check('разделка: $k $i', (got[k] as List)[i] as num, (server[k] as List)[i] as num);
          }
        }
      }
    }
    if (Platform.environment['PARITY'] != null) {
      final kinds = <String, List<String>>{};
      for (final b in bad) {
        kinds.putIfAbsent(b.replaceAll(RegExp(r'[rpd]\d+|[\d.,-]+(e-?\d+)?'), '#'), () => []).add(b);
      }
      // ignore: avoid_print
      print('складов $cases, расхождений ${bad.length}\n${(kinds.values.toList()..sort((a, b) => b.length - a.length)).take(14).map((l) => '×${l.length}  ${l.first}').join('\n')}');
    }
    expect(cases, greaterThan(100));
    expect(bad.take(12).join('\n'), isEmpty);
  }, skip: kSaasMode ? false : 'расчёт склада платформы — только в сборке SaaS', timeout: const Timeout(Duration(minutes: 5)));
}
