// Акт разделки (переработки) — одно сырьё → несколько выходов (только SaaS).
// Тот же расчёт, что в кабинете (saas/console/stock-processing.js):
// себестоимость сырья вместе с отходом делится между выходами по весу ×
// «ценность» (по умолчанию 1), копейки округления — в самый дорогой выход,
// сумма выходов = стоимости сырья. Выходы — в том же семействе единиц,
// что сырьё: вес к весу, объём к объёму, штуки к штукам.

import '../models/inventory_models.dart';
import 'parse.dart' show costKop;

enum UnitFamily { mass, volume, pieces }

UnitFamily familyOf(InventoryUnit u) => switch (u) {
      InventoryUnit.g || InventoryUnit.kg => UnitFamily.mass,
      InventoryUnit.ml || InventoryUnit.l => UnitFamily.volume,
      _ => UnitFamily.pieces,
    };

/// В граммах / миллилитрах / штуках.
double inBase(double qty, InventoryUnit u) => switch (u) {
      InventoryUnit.kg || InventoryUnit.l => qty * 1000,
      _ => qty,
    };

/// В единицах цены склада (кг, л, шт) — как costPrice.
double inPriceUnit(double qty, InventoryUnit u) => switch (u) {
      InventoryUnit.g || InventoryUnit.ml => qty / 1000,
      _ => qty,
    };

double _r2(double x) => costKop(x);
double _r3(double x) => (x * 1000).roundToDouble() / 1000;

class ProcessingOutput {
  /// id позиции склада или null — новая позиция.
  final String? itemId;
  final String name;
  final InventoryUnit unit;
  final double qty;
  final double coef;
  const ProcessingOutput({this.itemId, required this.name, required this.unit, required this.qty, this.coef = 1});
}

class PlannedOutput {
  final ProcessingOutput out;
  final double cost;
  final double unitCost; // ₽ за кг / л / шт
  const PlannedOutput(this.out, this.cost, this.unitCost);
}

class ProcessingPlan {
  final double rawCost;
  final UnitFamily family;
  final List<PlannedOutput> outputs;
  final double waste; // в граммах или миллилитрах
  final double wastePct;
  const ProcessingPlan(this.rawCost, this.family, this.outputs, this.waste, this.wastePct);
}

/// План акта; ошибка — [ArgumentError] с понятным текстом в message.
ProcessingPlan planProcessing(InventoryItem raw, double take, List<ProcessingOutput> outputs) {
  if (!(take > 0) || take > 1e7) throw ArgumentError('Укажите, сколько сырья взяли');
  final rows = outputs.where((o) => o.qty > 0).toList();
  if (rows.isEmpty) throw ArgumentError('Добавьте хотя бы один выход');
  if (rows.length > 30) throw ArgumentError('Не больше 30 выходов в одном акте');
  final fam = familyOf(raw.unit);
  for (final o in rows) {
    if (o.name.trim().isEmpty) throw ArgumentError('У выхода нет названия');
    if (familyOf(o.unit) != fam) {
      throw ArgumentError(fam == UnitFamily.pieces
          ? '«${o.name}»: сырьё в штуках — выходы тоже в штуках'
          : '«${o.name}»: выход должен быть в ${fam == UnitFamily.mass ? 'весе (г или кг)' : 'объёме (мл или л)'}, как сырьё');
    }
    if (o.qty > 1e7) throw ArgumentError('«${o.name}»: слишком большое количество');
    if (o.itemId != null && o.itemId == raw.id) throw ArgumentError('Выход не может быть тем же продуктом, что и сырьё');
  }
  final rawBase = inBase(take, raw.unit);
  final outBase = rows.fold<double>(0, (s, o) => s + inBase(o.qty, o.unit));
  if (fam != UnitFamily.pieces && outBase > rawBase * 1.0005) {
    throw ArgumentError('Выходов по весу больше, чем сырья — проверьте количества');
  }
  final rawCost = _r2(inPriceUnit(take, raw.unit) * raw.costPrice);
  final weights = [for (final o in rows) inBase(o.qty, o.unit) * (o.coef > 0 ? o.coef.clamp(0.01, 100) : 1)];
  final wsum = weights.fold<double>(0, (s, w) => s + w);
  final costs = [for (final w in weights) _r2(rawCost * w / wsum)];
  final diff = _r2(rawCost - costs.fold<double>(0, (s, c) => s + c));
  if (diff != 0) {
    var big = 0;
    for (var i = 1; i < costs.length; i++) {
      if (costs[i] > costs[big]) big = i;
    }
    costs[big] = _r2(costs[big] + diff);
  }
  final waste = fam == UnitFamily.pieces ? 0.0 : (rawBase - outBase).clamp(0, double.infinity).toDouble();
  return ProcessingPlan(
    rawCost,
    fam,
    [
      for (var i = 0; i < rows.length; i++)
        PlannedOutput(rows[i], costs[i], _r2(costs[i] / inPriceUnit(rows[i].qty, rows[i].unit))),
    ],
    _r3(waste),
    fam == UnitFamily.pieces || rawBase == 0 ? 0 : (waste / rawBase * 1000).roundToDouble() / 10,
  );
}

/// Прошлый акт разделки: сырьё и выходы (для «как в прошлый раз»).
typedef ActRow = ({String itemId, String name, InventoryUnit unit, double delta, double coef});

class ProcessingAct {
  final String id;
  DateTime? at;
  ActRow? raw;
  final List<ActRow> outs = [];
  ProcessingAct(this.id);

  /// Доля выхода от сырья (по базовым единицам: г к г, мл к мл, шт к шт).
  double ratioOf(ActRow o) {
    final r = raw;
    if (r == null || r.delta >= 0) return 0;
    return inBase(o.delta, o.unit) / inBase(-r.delta, r.unit);
  }
}
