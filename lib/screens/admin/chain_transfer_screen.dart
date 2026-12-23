import 'package:flutter/material.dart';

import '../../models/employee.dart';
import '../../services/app_scope.dart';
import '../../services/gateway_api.dart';
import '../../theme/app_colors.dart';
import '../../utils/parse.dart';

/// Перемещение продуктов со склада этой точки на склад другой точки сети
/// (только SaaS). Считает и пишет сервер (`/chainOps`): у отправителя минус,
/// у получателя плюс по закупочной цене, в журналах обеих точек — «Перемещение».
class ChainTransferScreen extends StatefulWidget {
  final Employee employee;
  const ChainTransferScreen({super.key, required this.employee});

  /// Тесты подменяют сервер.
  static Future<Map<String, dynamic>> Function(String path, Map<String, dynamic> body) call =
      (path, body) => GatewayApi.post(path, body);

  @override
  State<ChainTransferScreen> createState() => _ChainTransferScreenState();
}

class _Item {
  final String id, name, unit;
  final double quantity;
  _Item(this.id, this.name, this.unit, this.quantity);
}

const _units = {'g': 'г', 'kg': 'кг', 'ml': 'мл', 'l': 'л', 'pcs': 'шт'};

class _ChainTransferScreenState extends State<ChainTransferScreen> {
  List<Map<String, String>> _points = [];
  List<_Item> _items = [];
  final _qty = <String, double>{};
  String? _to;
  String? _error;
  String? _done;
  bool _loading = true;
  bool _busy = false;
  String _filter = '';
  final _note = TextEditingController();

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _note.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final p = await ChainTransferScreen.call('chainOps', {'action': 'points'});
      final s = await ChainTransferScreen.call('chainOps', {'action': 'stock'});
      final own = s['items'] is List ? s['items'] as List : const [];
      final me = (await _ownId());
      _points = [
        for (final x in (p['points'] as List? ?? const []))
          if (x is Map && x['id'] != me) {'id': '${x['id']}', 'name': '${x['name'] ?? x['id']}'}
      ];
      _items = [
        for (final x in own)
          if (x is Map) _Item('${x['id']}', '${x['name'] ?? ''}', '${x['unit'] ?? 'pcs'}', (x['quantity'] as num?)?.toDouble() ?? 0)
      ];
      _to ??= _points.isNotEmpty ? _points.first['id'] : null;
    } catch (e) {
      _error = '$e'.replaceFirst('GatewayException: ', '');
    }
    if (mounted) setState(() => _loading = false);
  }

  Future<String?> _ownId() async => _tenantId();
  String? _tenantId() => AppScope.tenantId;

  Future<void> _send() async {
    final lines = [
      for (final e in _qty.entries)
        if (e.value > 0) {'itemId': e.key, 'qty': e.value}
    ];
    if (lines.isEmpty || _to == null) return;
    setState(() {
      _busy = true;
      _error = null;
      _done = null;
    });
    try {
      final r = await ChainTransferScreen.call('chainOps', {
        'action': 'transfer',
        'from': _tenantId(),
        'to': _to,
        'lines': lines,
        'note': _note.text.trim(),
      });
      final name = _points.firstWhere((p) => p['id'] == _to, orElse: () => {'name': ''})['name'];
      _done = 'Перемещено ${lines.length} поз. в «$name» на ${(r['total'] as num? ?? 0).toStringAsFixed(2)} ₽';
      _qty.clear();
      _note.clear();
      await _load();
    } catch (e) {
      _error = '$e'.replaceFirst('GatewayException: ', '');
    }
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) {
    final shown = _items.where((x) => _filter.isEmpty || x.name.toLowerCase().contains(_filter)).toList();
    final n = _qty.values.where((v) => v > 0).length;
    return Scaffold(
      appBar: AppBar(title: const Text('Перемещение в другую точку')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _points.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                      Text(_error ?? 'Других точек в сети нет — перемещать некуда.', textAlign: TextAlign.center),
                      const SizedBox(height: 12),
                      OutlinedButton(onPressed: _load, child: const Text('Повторить')),
                    ]),
                  ),
                )
              : ListView(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 96),
                  children: [
                    DropdownButtonFormField<String>(
                      key: const ValueKey('ct-to'),
                      initialValue: _to,
                      isExpanded: true,
                      decoration: const InputDecoration(labelText: 'Куда отправить'),
                      items: [for (final p in _points) DropdownMenuItem(value: p['id'], child: Text(p['name'] ?? ''))],
                      onChanged: (v) => setState(() => _to = v),
                    ),
                    const SizedBox(height: 8),
                    TextField(controller: _note, maxLength: 120, decoration: const InputDecoration(labelText: 'Комментарий (необязательно)')),
                    TextField(
                      decoration: const InputDecoration(prefixIcon: Icon(Icons.search), hintText: 'Найти продукт'),
                      onChanged: (v) => setState(() => _filter = v.trim().toLowerCase()),
                    ),
                    const SizedBox(height: 8),
                    if (_done != null) Text(_done!, style: TextStyle(color: AppColors.success)),
                    if (_error != null) Text(_error!, style: TextStyle(color: AppColors.danger)),
                    for (final x in shown.take(300))
                      Card(
                        margin: const EdgeInsets.only(bottom: 6),
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(12, 6, 8, 6),
                          child: Row(children: [
                            Expanded(
                              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                Text(x.name, maxLines: 2, overflow: TextOverflow.ellipsis),
                                Text('На складе: ${_fmt(x.quantity)} ${_units[x.unit] ?? ''}',
                                    style: TextStyle(color: AppColors.textMuted, fontSize: 12.5)),
                              ]),
                            ),
                            SizedBox(
                              width: 110,
                              child: TextField(
                                key: ValueKey('ct-q-${x.id}'),
                                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                                decoration: InputDecoration(isDense: true, hintText: '0', suffixText: _units[x.unit] ?? ''),
                                onChanged: (v) {
                                  final q = parseNumber(v.replaceAll(',', '.').trim()) ?? 0;
                                  setState(() => q > 0 ? _qty[x.id] = q : _qty.remove(x.id));
                                },
                              ),
                            ),
                          ]),
                        ),
                      ),
                  ],
                ),
      bottomNavigationBar: _points.isEmpty
          ? null
          : SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                child: FilledButton(
                  key: const ValueKey('ct-send'),
                  style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(50)),
                  onPressed: _busy || n == 0 ? null : _send,
                  child: Text(_busy ? 'Перемещаем…' : n == 0 ? 'Укажите количество' : 'Переместить $n поз.'),
                ),
              ),
            ),
    );
  }

  static String _fmt(double v) => v == v.roundToDouble() ? v.toInt().toString() : v.toStringAsFixed(3).replaceFirst(RegExp(r'0+$'), '');
}
