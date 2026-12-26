import 'package:flutter/material.dart';

import '../../models/employee.dart';
import '../../models/inventory_models.dart';
import '../../services/firestore_service.dart';
import '../../theme/app_colors.dart';
import '../../utils/adaptive.dart';
import '../../utils/stock_processing.dart';
import '../../utils/parse.dart';
import '../../widgets/data_wait.dart';
import '../../utils/human_error.dart';

/// Разделка и переработка (только SaaS): одно сырьё → несколько выходов.
/// Касса · Админ · Склад → значок ножниц. Тот же акт, что в кабинете:
/// себестоимость сырья с отходом делится по весу × «ценность», каждый
/// выход — своя партия с ценой. То же сырьё в следующий раз подставляет
/// прошлые выходы в тех же долях.
class ProcessingScreen extends StatefulWidget {
  final Employee employee;
  const ProcessingScreen({super.key, required this.employee});

  @override
  State<ProcessingScreen> createState() => _ProcessingScreenState();
}

class _Row {
  String? itemId;
  final name = TextEditingController();
  final qty = TextEditingController();
  final coef = TextEditingController(text: '1');
  InventoryUnit unit = InventoryUnit.kg;
  double ratio = 0;
  bool touched = false;
  void dispose() {
    name.dispose();
    qty.dispose();
    coef.dispose();
  }
}

double? _num(String s) => parseNumber(s.trim().replaceAll(' ', '').replaceAll(',', '.'));
String _fmt(double v) {
  final s = ((v * 1000).roundToDouble() / 1000).toString();
  return (s.endsWith('.0') ? s.substring(0, s.length - 2) : s).replaceAll('.', ',');
}

String _rub(double v) {
  final s = v.toStringAsFixed(v % 1 == 0 ? 0 : 2).replaceAll('.', ',');
  final parts = s.split(',');
  final intPart = parts[0].replaceAllMapped(RegExp(r'\B(?=(\d{3})+(?!\d))'), (_) => ' ');
  return '${parts.length > 1 ? '$intPart,${parts[1]}' : intPart} ₽';
}

class _ProcessingScreenState extends State<ProcessingScreen> {
  final _fs = FirestoreService();
  late final Stream<List<InventoryItem>> _stock = _fs.inventoryItemsStream();
  String? _rawId;
  final _take = TextEditingController();
  final List<_Row> _rows = [_Row(), _Row()];
  List<ProcessingAct> _acts = const [];
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _fs.processingActs().then((a) {
      if (mounted) setState(() => _acts = a);
    }).catchError((Object _) {});
  }

  @override
  void dispose() {
    _take.dispose();
    for (final r in _rows) {
      r.dispose();
    }
    super.dispose();
  }

  InventoryUnit _defaultUnit(InventoryItem? raw) => switch (raw == null ? UnitFamily.mass : familyOf(raw.unit)) {
        UnitFamily.mass => InventoryUnit.kg,
        UnitFamily.volume => InventoryUnit.l,
        UnitFamily.pieces => InventoryUnit.pcs,
      };

  List<ProcessingOutput> _outputs(Map<String, InventoryItem> byId) => [
        for (final r in _rows)
          if (r.itemId != null && byId[r.itemId] != null)
            ProcessingOutput(itemId: r.itemId, name: byId[r.itemId]!.name, unit: byId[r.itemId]!.unit, qty: _num(r.qty.text) ?? 0, coef: _num(r.coef.text) ?? 1)
          else
            ProcessingOutput(name: r.name.text.trim(), unit: r.unit, qty: _num(r.qty.text) ?? 0, coef: _num(r.coef.text) ?? 1),
      ];

  void _pickRaw(String? id, Map<String, InventoryItem> byId) {
    setState(() {
      _rawId = id;
      final raw = id == null ? null : byId[id];
      ProcessingAct? last;
      for (final a in _acts) {
        if (a.raw?.itemId == id) {
          last = a;
          break;
        }
      }
      for (final r in _rows) {
        r.dispose();
      }
      _rows.clear();
      if (last != null) {
        for (final o in last.outs) {
          if (!byId.containsKey(o.itemId)) continue;
          _rows.add(_Row()
            ..itemId = o.itemId
            ..unit = o.unit
            ..ratio = last.ratioOf(o)
            ..coef.text = _fmt(o.coef));
        }
      }
      while (_rows.length < 2) {
        _rows.add(_Row()..unit = _defaultUnit(raw));
      }
      _scale(byId);
    });
  }

  /// Выходы «как в прошлый раз» — в тех же долях от сырья.
  void _scale(Map<String, InventoryItem> byId) {
    final raw = _rawId == null ? null : byId[_rawId];
    final take = _num(_take.text);
    if (raw == null || take == null || take <= 0) return;
    for (final r in _rows) {
      if (r.ratio <= 0 || r.touched) continue;
      final it = r.itemId == null ? null : byId[r.itemId];
      final unit = it?.unit ?? r.unit;
      final base = inBase(take, raw.unit) * r.ratio;
      r.qty.text = _fmt(unit == InventoryUnit.kg || unit == InventoryUnit.l ? base / 1000 : base);
    }
  }

  Future<void> _post(InventoryItem raw, ProcessingPlan plan, double take) async {
    if (take > raw.quantity + 1e-9) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Остаток уйдёт в минус'),
          content: Text('На складе ${raw.unit.formatWithLabel(raw.quantity)} «${raw.name}», а в акте ${raw.unit.formatWithLabel(take)}. Провести всё равно?'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Провести')),
          ],
        ),
      );
      if (ok != true) return;
    }
    setState(() => _busy = true);
    try {
      await _fs.processStock(raw: raw, take: take, plan: plan, employeeName: widget.employee.name);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('Акт проведён: ${raw.name} → ${plan.outputs.map((o) => o.out.name).join(', ')}. Остатки и цены обновлены.')));
      Navigator.of(context).pop();
    } catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Не проведено: ${humanError(e, lower: true)}')));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Разделка и переработка')),
      body: CenteredBody(
        maxWidth: 760,
        child: StreamBuilder<List<InventoryItem>>(
          stream: _stock,
          builder: (context, snap) {
            if (!snap.hasData) return DataWait(snap.error);
            final items = snap.data!.where((i) => i.active && !i.ware).toList()..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
            final byId = {for (final i in items) i.id: i};
            final raw = _rawId == null ? null : byId[_rawId];
            final fam = raw == null ? null : familyOf(raw.unit);
            final take = _num(_take.text) ?? 0;
            ProcessingPlan? plan;
            String? error;
            if (raw != null && take > 0 && _rows.any((r) => (_num(r.qty.text) ?? 0) > 0)) {
              try {
                plan = planProcessing(raw, take, _outputs(byId));
              } on ArgumentError catch (e) {
                error = e.message.toString();
              }
            }
            final muted = TextStyle(color: AppColors.textMuted, fontSize: 13, height: 1.35);
            return ListView(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
              children: [
                Text('Курица → филе, бедро, кости; полутуша → корейка, шея, фарш. Себестоимость сырья с отходом делится между выходами, у каждого — своя партия с ценой.',
                    style: muted),
                const SizedBox(height: 14),
                DropdownButtonFormField<String>(
                  initialValue: _rawId,
                  isExpanded: true,
                  decoration: const InputDecoration(labelText: 'Сырьё'),
                  items: [
                    for (final i in items)
                      DropdownMenuItem(value: i.id, child: Text('${i.name} · ${i.unit.formatWithLabel(i.quantity)}', overflow: TextOverflow.ellipsis)),
                  ],
                  onChanged: (v) => _pickRaw(v, byId),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _take,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  decoration: InputDecoration(labelText: 'Сколько взяли${raw != null ? ', ${raw.unit.label}' : ''}'),
                  onChanged: (_) => setState(() => _scale(byId)),
                ),
                if (raw != null && raw.costPrice <= 0)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text('У сырья нет цены закупки — выходы встанут по 0 ₽. Проведите приход с ценой.',
                        style: TextStyle(color: AppColors.warning, fontSize: 13)),
                  ),
                const SizedBox(height: 16),
                Text('Выходы', style: Theme.of(context).textTheme.titleMedium),
                const SizedBox(height: 6),
                for (var i = 0; i < _rows.length; i++) _rowCard(i, items, byId, fam),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
                    onPressed: _rows.length >= 30 ? null : () => setState(() => _rows.add(_Row()..unit = _defaultUnit(raw))),
                    icon: const Icon(Icons.add),
                    label: const Text('Выход'),
                  ),
                ),
                const SizedBox(height: 8),
                if (error != null)
                  Text(error, style: TextStyle(color: AppColors.danger))
                else if (plan != null)
                  _planCard(plan)
                else
                  Text('Выберите сырьё, укажите количество и выходы — здесь появится расчёт.', style: muted),
                const SizedBox(height: 16),
                FilledButton.icon(
                  style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                  onPressed: _busy || plan == null || raw == null ? null : () => _post(raw, plan!, take),
                  icon: _busy ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.content_cut),
                  label: const Text('Провести акт'),
                ),
                if (_acts.isNotEmpty) ...[
                  const SizedBox(height: 22),
                  Text('Прошлые акты', style: Theme.of(context).textTheme.titleSmall),
                  for (final a in _acts.take(8))
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(
                        '${a.at == null ? '' : '${a.at!.day.toString().padLeft(2, '0')}.${a.at!.month.toString().padLeft(2, '0')} · '}'
                        '${a.raw!.name} ${a.raw!.unit.formatWithLabel(-a.raw!.delta)} → '
                        '${a.outs.map((o) => '${o.name} ${o.unit.formatWithLabel(o.delta)}').join(', ')}',
                        style: muted,
                      ),
                    ),
                ],
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _rowCard(int i, List<InventoryItem> items, Map<String, InventoryItem> byId, UnitFamily? fam) {
    final r = _rows[i];
    final choices = items.where((x) => x.id != _rawId && (fam == null || familyOf(x.unit) == fam)).toList();
    final it = r.itemId == null ? null : byId[r.itemId];
    final units = switch (fam ?? UnitFamily.mass) {
      UnitFamily.mass => const [InventoryUnit.kg, InventoryUnit.g],
      UnitFamily.volume => const [InventoryUnit.l, InventoryUnit.ml],
      UnitFamily.pieces => const [InventoryUnit.pcs],
    };
    if (!units.contains(r.unit)) r.unit = units.first;
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 4, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: DropdownButtonFormField<String?>(
                    initialValue: choices.any((x) => x.id == r.itemId) ? r.itemId : null,
                    isExpanded: true,
                    decoration: InputDecoration(labelText: 'Выход ${i + 1}'),
                    items: [
                      const DropdownMenuItem<String?>(value: null, child: Text('＋ новая позиция склада')),
                      for (final x in choices)
                        DropdownMenuItem<String?>(value: x.id, child: Text('${x.name} (${x.unit.label})', overflow: TextOverflow.ellipsis)),
                    ],
                    onChanged: (v) => setState(() {
                      r.itemId = v;
                      r.ratio = 0;
                    }),
                  ),
                ),
                IconButton(
                  tooltip: 'Убрать выход',
                  constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                  onPressed: _rows.length < 2
                      ? null
                      : () => setState(() {
                            _rows.removeAt(i).dispose();
                          }),
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
            if (it == null)
              Padding(
                padding: const EdgeInsets.only(right: 8, top: 6),
                child: TextField(
                  controller: r.name,
                  textCapitalization: TextCapitalization.sentences,
                  decoration: const InputDecoration(labelText: 'Название', hintText: 'Например, «Филе куриное»'),
                  onChanged: (_) => setState(() {}),
                ),
              ),
            const SizedBox(height: 6),
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: Wrap(
                spacing: 10,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.end,
                children: [
                  SizedBox(
                    width: 130,
                    child: TextField(
                      controller: r.qty,
                      keyboardType: const TextInputType.numberWithOptions(decimal: true),
                      decoration: InputDecoration(labelText: 'Сколько', suffixText: it?.unit.label),
                      onChanged: (_) => setState(() => r.touched = true),
                    ),
                  ),
                  if (it == null)
                    SizedBox(
                      width: 90,
                      child: DropdownButtonFormField<InventoryUnit>(
                        isExpanded: true,
                        initialValue: r.unit,
                        decoration: const InputDecoration(labelText: 'Ед.'),
                        items: [for (final u in units) DropdownMenuItem(value: u, child: Text(u.label))],
                        onChanged: (u) => setState(() => r.unit = u ?? r.unit),
                      ),
                    ),
                  SizedBox(
                    width: 110,
                    child: TextField(
                      controller: r.coef,
                      keyboardType: const TextInputType.numberWithOptions(decimal: true),
                      decoration: const InputDecoration(labelText: 'Ценность ×', helperText: 'филе 2, кости 0,5'),
                      onChanged: (_) => setState(() {}),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _planCard(ProcessingPlan plan) {
    final waste = plan.family == UnitFamily.pieces
        ? ''
        : ' · отход ${_fmt(plan.waste / 1000)} ${plan.family == UnitFamily.mass ? 'кг' : 'л'} (${_fmt(plan.wastePct)} %) — его стоимость уже в цене выходов';
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppColors.wash(AppColors.brass, 0.06),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: AppColors.brass.withValues(alpha: 0.25)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final o in plan.outputs)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Text('${o.out.name} · ${o.out.unit.formatWithLabel(o.out.qty)}${o.out.coef != 1 ? ' ×${_fmt(o.out.coef)}' : ''}'),
                  ),
                  const SizedBox(width: 8),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Text(_rub(o.cost), style: const TextStyle(fontWeight: FontWeight.w600, fontFeatures: [FontFeature.tabularFigures()])),
                      Text('${_rub(o.unitCost)}/${o.out.unit.priceUnit.label}', style: TextStyle(color: AppColors.textMuted, fontSize: 12)),
                    ],
                  ),
                ],
              ),
            ),
          Text('Сырьё: ${_rub(plan.rawCost)}$waste', style: TextStyle(color: AppColors.textMuted, fontSize: 13, height: 1.35)),
        ],
      ),
    );
  }
}
