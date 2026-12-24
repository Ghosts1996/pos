import 'package:flutter/material.dart';

import '../models/inventory_models.dart';
import '../services/egais_bottles.dart';
import '../services/firestore_service.dart';
import '../services/product_hints.dart';
import '../utils/egais_invoice.dart' show bottleName;
import '../utils/human_error.dart';
import '../utils/pack_size.dart';
import '../utils/parse.dart';
import '../utils/scan_code.dart';
import '../utils/stock_codes.dart';
import 'editor_parts.dart';
import 'stock_picker.dart';

/// По такому коду товар не узнать — [message] говорит, что сделать.
class ScanProblem implements Exception {
  final String message;
  const ScanProblem(this.message);
  @override
  String toString() => message;
}

/// Почему код не годится; null — товар по нему узнать можно.
String? scanProblem(ScanCode code) => switch (code.kind) {
      ScanKind.receipt => 'Это QR кассового чека. Отсканируйте штрихкод или маркировку на самой упаковке.',
      ScanKind.transport =>
        'Транспортная этикетка: что внутри, в ней не написано. Отсканируйте штрихкод товара на коробе или одну упаковку из него.',
      ScanKind.vet => 'Это ветеринарный документ «Меркурия». Его сканируют в «Приходе товара» — строки подставятся сами.',
      ScanKind.other => code.raw.contains('://')
          ? 'Это ссылка, а не код товара. Рядом на упаковке есть штрихкод — отсканируйте его.'
          : 'Код прочитался не полностью. Отсканируйте ещё раз или другой код на упаковке.',
      ScanKind.alcohol when code.key.isEmpty =>
        'Новая акцизная марка: что это за напиток, касса узнаёт из накладной ЕГАИС — примите её в «Интеграциях». '
            'Сейчас отсканируйте обычный штрихкод бутылки.',
      _ when code.key.isEmpty => 'Код прочитался не полностью. Отсканируйте ещё раз.',
      _ => null,
    };

/// Можно ли узнать товар по коду: в новой акцизной марке алкокода нет, но
/// бутылка уже есть в принятой накладной ЕГАИС. [ScanProblem] — нельзя.
Future<(ScanCode, ProductHint?)> identifyScan(ScanCode code) async {
  var c = code;
  ProductHint? known;
  if (c.kind == ScanKind.alcohol && c.key.isEmpty) {
    final b = await EgaisBottles.byMark(c.raw);
    final alc = '${b?['alcCode'] ?? ''}';
    if (alc.isNotEmpty) {
      c = c.withKey(alc);
      known = ProductHint(name: bottleName('${b!['name'] ?? ''}', '${b['capacity'] ?? ''}'), category: 'Алкоголь');
    }
  }
  final problem = scanProblem(c);
  if (problem != null) throw ScanProblem(problem);
  return (c, known);
}

/// Чей это код и сколько продукта в упаковке. Незнакомый — окно «Новый код —
/// что это?», короб или бутылка без объёма — «Сколько в упаковке?»; ответы
/// запоминаются за продуктом. null — закрыли, не ответив. [ScanProblem] — по
/// такому коду товар не узнать.
///
/// [known] — товар уже понятен из накладной, [pack] — и сколько его в штуке.
Future<ScanMatch?> resolveScan(
  BuildContext context,
  ScanCode code,
  List<InventoryItem> stock, {
  FirestoreService? service,
  bool needQty = true,
  InventoryItem? known,
  double? pack,
}) async {
  final fs = service ?? FirestoreService();
  var (c, hint) = await identifyScan(code);

  final match = known == null ? matchScan(c, stock) : ScanMatch(known, null);
  var item = match?.item;
  if (item == null) {
    if (!context.mounted) return null;
    final asked = hint != null ? Future.value(hint) : ProductHints.find(c.key);
    asked.then((h) => hint = h);
    item = await pickStockProduct(context, stock.where((i) => i.active).toList(), service: fs, code: c, hint: asked);
    if (item == null) return null;
  }
  // Короб или блок: сколько внутри, знает только человек.
  final first = !codesOf(item).contains(c.key), box = first && c.many;
  var qty = box ? null : qtyOfScan(item, c);
  double? learned;
  if (qty == null && pack != null) {
    learned = pack;
    qty = pack * c.count;
  }
  if (qty == null && (needQty || box)) {
    if (!context.mounted) return null;
    learned = await askPack(context, item, c, guess: packGuess(item, c, hint));
    if (learned == null) return null;
    qty = learned * c.count;
  }
  if (first || learned != null) {
    final marked = c.kind == ScanKind.mark;
    await fs.bindStockCode(item, c.key, qty: learned, marked: marked);
    item = item.copyWith(
      codes: {...item.codes, c.key}.toList(),
      codeQty: learned == null ? null : {...item.codeQty, c.key: learned},
      isMarked: item.isMarked || marked,
    );
  }
  return ScanMatch(item, qty);
}

/// Сколько предложить в «Сколько в упаковке?».
double packGuess(InventoryItem item, ScanCode code, ProductHint? hint) {
  if (hint != null && hint.pack > 0 && hint.unit == item.unit) return hint.pack;
  if (item.unit == InventoryUnit.pcs) return code.kind == ScanKind.mark ? 10 : 0; // блок табака — 10 пачек
  return PackSize.fromName(hint?.name ?? '')?.inUnit(item.unit) ?? 0;
}

/// «Сколько в упаковке?» — в единицах продукта, на одну упаковку.
Future<double?> askPack(BuildContext context, InventoryItem item, ScanCode code, {double guess = 0}) => showDialog<double>(
      context: context,
      builder: (_) => _PackDialog(item: item, code: code, guess: guess),
    );

class _PackDialog extends StatefulWidget {
  final InventoryItem item;
  final ScanCode code;
  final double guess;
  const _PackDialog({required this.item, required this.code, required this.guess});

  @override
  State<_PackDialog> createState() => _PackDialogState();
}

class _PackDialogState extends State<_PackDialog> {
  late InventoryUnit _unit = widget.item.unit;
  late final _ctrl = TextEditingController(text: widget.guess > 0 ? qtyText(widget.guess) : '');
  String? _error;

  bool get _pieces => widget.item.unit == InventoryUnit.pcs;
  List<InventoryUnit> get _units => InventoryUnit.values.where((u) => u.compatibleWith(widget.item.unit)).toList();

  @override
  void initState() {
    super.initState();
    _ctrl.selection = TextSelection(baseOffset: 0, extentOffset: _ctrl.text.length);
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _ok() {
    final v = parseNumber(_ctrl.text);
    if (v == null || v <= 0) return setState(() => _error = 'Впишите число больше нуля');
    if (_pieces && v != v.roundToDouble()) return setState(() => _error = 'Штуки — целым числом');
    Navigator.of(context).pop(_unit.convertTo(v, widget.item.unit));
  }

  @override
  Widget build(BuildContext context) {
    final block = widget.code.kind == ScanKind.mark && widget.code.many && !widget.code.isBoxGtin;
    return AlertDialog(
      scrollable: true,
      title: Text(!_pieces
          ? 'Сколько в одной упаковке?'
          : block
              ? 'Сколько штук в блоке?'
              : 'Сколько штук в коробе?'),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(widget.item.name, style: const TextStyle(fontWeight: FontWeight.w600)),
            const SizedBox(height: 12),
            TextField(
              key: const Key('pack-qty'),
              controller: _ctrl,
              autofocus: true,
              keyboardType: TextInputType.numberWithOptions(decimal: !_pieces),
              decoration: InputDecoration(labelText: _pieces ? 'Штук' : 'Количество', errorText: _error),
              onChanged: (_) {
                if (_error != null) setState(() => _error = null);
              },
              onSubmitted: (_) => _ok(),
            ),
            if (_pieces)
              Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Wrap(spacing: 8, runSpacing: 8, children: [
                  for (final n in const [6, 10, 12, 20, 24])
                    ActionChip(label: Text('$n'), onPressed: () => setState(() => _ctrl.text = '$n')),
                ]),
              )
            else if (_units.length > 1) ...[
              const SizedBox(height: 10),
              ChoiceBar<InventoryUnit>(
                items: [for (final u in _units) ChoiceBarItem(u, u.label)],
                value: _unit,
                onChanged: (u) => setState(() => _unit = u),
              ),
            ],
            EditorHint('Касса запомнит: в следующий раз прибавит сама.'),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Отмена')),
        FilledButton(key: const Key('pack-ok'), onPressed: _ok, child: const Text('Запомнить')),
      ],
    );
  }
}

/// Сообщение для человека: что не так с кодом или со связью.
String scanErrorText(Object e) => e is ScanProblem ? e.message : humanError(e);
