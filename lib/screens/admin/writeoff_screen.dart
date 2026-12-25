import 'dart:async';

import 'package:flutter/material.dart';

import '../../build_info.dart';
import '../../models/inventory_models.dart';
import '../../services/egais_bottles.dart';
import '../../services/egais_service.dart';
import '../../services/firestore_service.dart';
import '../../services/scanner_service.dart';
import '../../services/stock_writeoff.dart';
import '../../theme/app_colors.dart';
import '../../theme/app_theme.dart';
import '../../utils/adaptive.dart';
import '../../utils/human_error.dart';
import '../../utils/money.dart';
import '../../utils/parse.dart';
import '../../utils/recipe_math.dart';
import '../../utils/scan_code.dart';
import '../../utils/table_label.dart' show pluralRu;
import '../../widgets/dish_picker.dart';
import '../../widgets/editor_parts.dart';
import '../../widgets/scan_note_bar.dart';
import '../../widgets/scan_resolver.dart';
import '../../widgets/stock_picker.dart';

/// «Списание» (SaaS): причина, потом сканируем испорченное или разбитое —
/// касса узнаёт товар, считает упаковки и показывает, сколько останется.
/// Бутылка по акцизной марке — заодно акт в ЕГАИС.
class WriteOffScreen extends StatefulWidget {
  final String employeeName;

  /// Списываем посуду: причина сразу «Бой».
  final bool ware;
  const WriteOffScreen({super.key, required this.employeeName, this.ware = false});

  @override
  State<WriteOffScreen> createState() => _WriteOffScreenState();
}

class _WriteOffScreenState extends State<WriteOffScreen> with ScanNotes {
  final _fs = FirestoreService();
  final _comment = TextEditingController();
  final _doc = WriteOffDoc();
  StreamSubscription<List<InventoryItem>>? _sub;
  Map<String, InventoryItem>? _stock;
  late String _reason = widget.ware ? kWriteOffReasons[1] : kWriteOffReasons.first;
  bool _toEgais = true, _posting = false, _done = false;
  Future<void> _queue = Future.value();

  @override
  void initState() {
    super.initState();
    _sub = _fs.inventoryItemsStream().listen((l) {
      if (mounted) setState(() => _stock = {for (final i in l) i.id: i});
    }, onError: (Object _) {});
  }

  @override
  void dispose() {
    _sub?.cancel();
    _comment.dispose();
    super.dispose();
  }

  List<InventoryItem> get _active => [for (final i in _stock!.values) if (i.active) i];

  // ------------------------------------------------------------ сканер

  void _onHid(String raw) {
    _queue = _queue.then((_) async {
      if (!mounted) return;
      final n = await _accept(context, raw);
      if (mounted && n != null) showNote(n);
    });
  }

  Future<ScanNote?> _accept(BuildContext ctx, String raw) async {
    if (_stock == null) return const ScanNote('Склад ещё загружается — отсканируйте ещё раз', ok: false);
    if (_posting) return null;
    final code = ScanCode.parse(raw);
    if (code.kind == ScanKind.vet) {
      return const ScanNote('Это ветеринарный документ. Для списания отсканируйте сам товар.', ok: false);
    }
    if (_doc.hasMark(code)) return const ScanNote('Эта упаковка уже в списке', ok: false);
    try {
      final found = await resolveScan(ctx, code, _active, service: _fs);
      if (found == null || found.qty == null || !mounted) return null;
      final item = _stock![found.item.id] ?? found.item;
      _stock!.putIfAbsent(item.id, () => item);
      if (item.expandsOnSale) {
        setState(() => _addParts(flattenStock(item.id, found.qty!, _stock!)));
        return ScanNote('${item.name}: продукты по техкарте');
      }
      final line = _doc.add(item, found.qty!, code: code);
      if (line == null) return const ScanNote('Эта упаковка уже в списке', ok: false);
      setState(() {});
      return ScanNote('${item.name} · списать ${item.unit.formatWithLabel(line.qty)}');
    } catch (e) {
      return ScanNote(scanErrorText(e), ok: false);
    }
  }

  Future<void> _camera() => showCameraScannerLoop(context, title: 'Списание', onCode: _accept);

  Future<void> _pick() async {
    final p = await pickStockProduct(context, _active, service: _fs);
    if (p == null || !mounted) return;
    final qty = await _askQty(p, 0);
    if (qty == null || qty <= 0 || !mounted) return;
    // Заготовку «под заказ» на складе не держат — уходят продукты её рецепта.
    setState(() => p.expandsOnSale ? _addParts(flattenStock(p.id, qty, _stock!)) : _doc.add(p, qty));
  }

  void _addParts(Map<String, double> parts) => parts.forEach((id, q) {
        final item = _stock![id];
        if (item != null && q > 0) _doc.add(item, q);
      });

  /// Блюдо целиком: уронили тарелку, накормили персонал.
  Future<void> _pickDish() async {
    try {
      final menu = await _fs.menuItemsStream().first.timeout(const Duration(seconds: 10));
      if (!mounted) return;
      final got = await pickDish(context, [for (final m in menu) if (!m.hourly) m]);
      if (got == null || !mounted) return;
      final (dish, n) = got;
      final parts = await _fs.dishParts(dish, n);
      if (!mounted) return;
      if (parts.isEmpty) {
        showNote(ScanNote('У «${dish.name}» нет техкарты — списывать нечего. Заполните его: Склад → «Техкарты»', ok: false));
        return;
      }
      final what = '${dish.name} ${dish.byWeight ? '${numText(n)} кг' : '×${numText(n)}'}';
      setState(() {
        _addParts(parts);
        // В журнале останется, что это было за блюдо.
        _comment.text = [if (_comment.text.trim().isNotEmpty) _comment.text.trim(), what].join(', ');
      });
      showNote(ScanNote('$what — продуктов: ${parts.length}'));
    } catch (e) {
      if (mounted) showNote(ScanNote(humanError(e), ok: false));
    }
  }

  Future<double?> _askQty(InventoryItem item, double now) =>
      showDialog<double>(context: context, builder: (_) => _QtyDialog(item: item, value: now));

  // ------------------------------------------------------- проведение

  Future<void> _post() async {
    final stock = _stock!, lines = _doc.active;
    final minus = [for (final l in lines) if ((stock[l.itemId]?.quantity ?? 0) - l.qty < -1e-6) stock[l.itemId]!.name];
    if (minus.isNotEmpty) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          scrollable: true,
          title: const Text('Списать в минус?'),
          content: Text('На складе числится меньше, чем вы списываете: ${minus.join(', ')}. '
              'Проверьте количество — или, возможно, не проведён приход.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Проверю')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Списать')),
          ],
        ),
      );
      if (ok != true || !mounted) return;
    }
    setState(() => _posting = true);
    final nav = Navigator.of(context), messenger = ScaffoldMessenger.of(context);
    try {
      await StockWriteOff.post(_doc, stock, reason: _reason, comment: _comment.text, employeeName: widget.employeeName);
    } catch (e) {
      if (mounted) setState(() => _posting = false);
      messenger.showSnackBar(SnackBar(content: Text('Не списано: ${humanError(e, lower: true)}')));
      return;
    }
    // Склад уже списан. ЕГАИС отвечает отдельно: не вышло — говорим, с какой
    // бутылкой, но списание назад не откатываем.
    final failed = <String>[], utm = activeEgaisService;
    var acts = 0;
    if (_toEgais && utm != null) {
      for (final mark in _doc.excise) {
        try {
          await EgaisBottles.open(utm, mark,
              employeeName: widget.employeeName, type: StockWriteOff.egaisType(_reason), note: _reason);
          acts++;
        } catch (e) {
          failed.add('$e');
        }
      }
    }
    if (!mounted) return;
    if (failed.isNotEmpty) {
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          scrollable: true,
          title: const Text('На складе списано, в ЕГАИС — не всё'),
          content: Text('${acts > 0 ? 'Отправлено актов: $acts.\n\n' : ''}${failed.toSet().join('\n\n')}'),
          actions: [FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('Понятно'))],
        ),
      );
    }
    _done = true;
    messenger.showSnackBar(SnackBar(
        content: Text('Списано: ${lines.length == 1 ? stock[lines.first.itemId]?.name ?? '1 продукт' : 'продуктов — ${lines.length}'}'
            '${acts > 0 ? ' · актов ЕГАИС: $acts' : ''}')));
    if (mounted) nav.pop();
  }

  Future<void> _leave() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: const Text('Выйти без списания?'),
        content: const Text('Список не сохранится, остатки не изменятся.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Выйти')),
          FilledButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Остаться')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _done = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) Navigator.of(context).pop();
    });
  }

  // ------------------------------------------------------------ экран

  @override
  Widget build(BuildContext context) => HidScannerListener(
        enabled: kSaasMode,
        onCode: _onHid,
        child: PopScope(
          canPop: _done || (_doc.active.isEmpty && !_posting),
          onPopInvokedWithResult: (did, _) {
            if (!did && !_posting) _leave();
          },
          child: Scaffold(
            appBar: AppBar(
              title: const Text('Списание'),
              actions: [
                if (!isWindowsApp && _doc.lines.isNotEmpty)
                  IconButton(
                    key: const Key('writeoff-camera'),
                    tooltip: 'Сканировать камерой',
                    icon: const Icon(Icons.qr_code_scanner_rounded),
                    onPressed: _camera,
                  ),
              ],
            ),
            body: _stock == null
                ? const Center(child: CircularProgressIndicator())
                : CenteredBody(
                    maxWidth: 760,
                    child: Column(children: [ScanNoteBar(note), Expanded(child: _body())]),
                  ),
            bottomNavigationBar: _doc.lines.isEmpty || _stock == null ? null : _bar(),
          ),
        ),
      );

  Widget _body() => ListView(
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 32),
        children: [
          EditorSection(title: 'Почему списываем', children: [
            Wrap(spacing: 8, runSpacing: 8, children: [
              for (final r in kWriteOffReasons)
                ChoiceChip(
                  key: Key('writeoff-${kWriteOffReasons.indexOf(r)}'),
                  label: Text(r),
                  selected: _reason == r,
                  onSelected: (_) => setState(() => _reason = r),
                ),
            ]),
            const SizedBox(height: 14),
            TextField(
              key: const Key('writeoff-comment'),
              controller: _comment,
              maxLength: 120,
              decoration: const InputDecoration(labelText: 'Комментарий (необязательно)', counterText: ''),
            ),
          ]),
          if (_doc.lines.isEmpty)
            _start()
          else ...[
            OutlinedButton.icon(
              key: const Key('writeoff-add'),
              style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(50)),
              onPressed: _pick,
              icon: const Icon(Icons.add_rounded, size: 20),
              label: const Text('Добавить продукт'),
            ),
            const SizedBox(height: 14),
            EditorSection(
              title: 'Что списываем',
              padding: EdgeInsets.zero,
              children: [
                for (final (i, l) in _doc.lines.indexed) ...[
                  if (i > 0) Divider(height: 1, color: AppColors.border),
                  _line(l),
                ],
              ],
            ),
            const SizedBox(height: 10),
            _dishButton(),
            if (_doc.excise.isNotEmpty) ...[const SizedBox(height: 20), _egais()],
          ],
        ],
      );

  Widget _start() => EditorSection(title: 'Что списываем', padding: const EdgeInsets.all(18), children: [
        Row(children: [
          Container(
            width: 48,
            height: 48,
            decoration: BoxDecoration(color: AppColors.wash(AppColors.brass, .16), shape: BoxShape.circle),
            child: Icon(Icons.qr_code_scanner_rounded, size: 25, color: AppColors.accent),
          ),
          const SizedBox(width: 14),
          const Expanded(
            child: Text('Сканируйте товар', style: TextStyle(fontSize: 19, height: 1.25, fontWeight: FontWeight.w600)),
          ),
        ]),
        const SizedBox(height: 12),
        Text(
          'Штрихкод, «Честный знак» или акцизная марка: касса узнает продукт и посчитает упаковки. '
          'Остаток изменится, когда нажмёте «Списать».',
          style: TextStyle(fontSize: 13.5, height: 1.4, color: AppColors.textMuted),
        ),
        const SizedBox(height: 16),
        if (!isWindowsApp) ...[
          FilledButton.icon(
            key: const Key('writeoff-camera-start'),
            style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
            onPressed: _camera,
            icon: const Icon(Icons.photo_camera_rounded, size: 20),
            label: const Text('Сканировать камерой'),
          ),
          const SizedBox(height: 10),
        ],
        OutlinedButton.icon(
          key: const Key('writeoff-pick'),
          style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(52)),
          onPressed: _pick,
          icon: const Icon(Icons.search_rounded, size: 20),
          label: const Text('Выбрать со склада'),
        ),
        const SizedBox(height: 10),
        _dishButton(),
      ]);

  Widget _dishButton() => OutlinedButton.icon(
        key: const Key('writeoff-dish'),
        style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(52)),
        onPressed: _pickDish,
        icon: const Icon(Icons.restaurant_rounded, size: 20),
        label: const Text('Блюдо из меню'),
      );

  Widget _line(WriteOffLine l) {
    final item = _stock![l.itemId];
    if (item == null) return const SizedBox.shrink();
    final left = tidy(item.quantity - l.qty), bad = left < -1e-6;
    final step = item.unit.quickStep;
    void change(double v) => setState(() {
          final q = tidy(v);
          q <= 0 ? _doc.lines.remove(l) : l.qty = q;
        });
    // Упаковки с маркой считаются поштучно: лишнюю убираем вместе со строкой.
    final fixed = l.marks.isNotEmpty;
    return Padding(
      key: Key('writeoff-line-${item.id}'),
      padding: const EdgeInsets.fromLTRB(16, 12, 6, 12),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Expanded(
            child: Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Text(item.name, style: const TextStyle(fontSize: 15.5, height: 1.25, fontWeight: FontWeight.w600)),
            ),
          ),
          IconButton(
            tooltip: 'Убрать из списка',
            icon: Icon(Icons.close_rounded, size: 20, color: AppColors.textMuted),
            onPressed: () => setState(() => _doc.lines.remove(l)),
          ),
        ]),
        Wrap(crossAxisAlignment: WrapCrossAlignment.center, spacing: 12, runSpacing: 6, children: [
          Row(mainAxisSize: MainAxisSize.min, children: [
            if (!fixed) _round(Icons.remove_rounded, 'Меньше', () => change(l.qty - step)),
            InkWell(
              key: Key('writeoff-qty-${item.id}'),
              borderRadius: BorderRadius.circular(14),
              onTap: fixed
                  ? null
                  : () async {
                      final v = await _askQty(item, l.qty);
                      if (v != null && mounted) change(v);
                    },
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: fixed ? 0 : 12, vertical: 10),
                child: Text(item.unit.formatWithLabel(l.qty),
                    style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700, fontFeatures: AppFonts.tabular)),
              ),
            ),
            if (!fixed) _round(Icons.add_rounded, 'Больше', () => change(l.qty + step)),
          ]),
          Text(
            bad
                ? 'было ${item.unit.formatWithLabel(item.quantity)} — уйдёт в минус'
                : '${item.unit.format(item.quantity).replaceAll('.', ',')} → ${item.unit.formatWithLabel(left)}',
            style: TextStyle(fontSize: 13, color: bad ? AppColors.warning : AppColors.textMuted, fontFeatures: AppFonts.tabular),
          ),
        ]),
      ]),
    );
  }

  Widget _round(IconData icon, String tip, VoidCallback onTap) => IconButton.outlined(
        tooltip: tip,
        constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
        icon: Icon(icon, size: 20),
        onPressed: onTap,
      );

  Widget _egais() {
    final n = _doc.excise.length, on = activeEgaisService != null;
    return EditorSection(title: 'ЕГАИС', padding: const EdgeInsets.fromLTRB(4, 4, 4, 12), children: [
      SwitchListTile(
        key: const Key('writeoff-egais'),
        contentPadding: const EdgeInsets.symmetric(horizontal: 12),
        title: Text('Отправить акт списания: $n ${pluralRu(n, 'бутылка', 'бутылки', 'бутылок')}'),
        subtitle: Text('Причина в акте — «${StockWriteOff.egaisType(_reason)}». Отменить отправленный акт нельзя.'),
        value: on && _toEgais,
        onChanged: on ? (v) => setState(() => _toEgais = v) : null,
      ),
      if (!on)
        const EditorHint('Модуль УТМ не подключён (Админ → «Интеграции» → ЕГАИС). Спишется только склад, акт сделайте в личном кабинете.',
            padding: EdgeInsets.symmetric(horizontal: 12)),
    ]);
  }

  Widget _bar() {
    final cost = _doc.cost(_stock!), n = _doc.active.length;
    return Material(
      color: AppColors.surface,
      child: DecoratedBox(
        decoration: BoxDecoration(border: Border(top: BorderSide(color: AppColors.border))),
        child: SafeArea(
          top: false,
          child: Center(
            heightFactor: 1,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 760),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
                child: Row(children: [
                  if (cost > 0) ...[
                    ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * .38),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          Text('СЕБЕСТОИМОСТЬ', style: AppFonts.overline),
                          const SizedBox(height: 2),
                          Text(rub(cost), style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700, fontFeatures: AppFonts.tabular)),
                        ]),
                      ),
                    ),
                    const SizedBox(width: 14),
                  ],
                  Expanded(
                    child: FilledButton(
                      key: const Key('writeoff-post'),
                      style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                      onPressed: _posting || n == 0 ? null : _post,
                      child: _posting
                          ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                          : FittedBox(fit: BoxFit.scaleDown, child: Text('Списать · $n')),
                    ),
                  ),
                ]),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// «Сколько списать» — можно в граммах, если продукт ведут в килограммах.
class _QtyDialog extends StatefulWidget {
  final InventoryItem item;
  final double value;
  const _QtyDialog({required this.item, required this.value});

  @override
  State<_QtyDialog> createState() => _QtyDialogState();
}

class _QtyDialogState extends State<_QtyDialog> {
  late InventoryUnit _unit = widget.item.unit;
  late final _ctrl = TextEditingController(text: widget.value > 0 ? exactText(widget.value) : '');
  String? _error;

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _ok() {
    final v = parseNumber(_ctrl.text);
    if (v == null || v <= 0) return setState(() => _error = 'Впишите число больше нуля');
    Navigator.pop(context, tidy(_unit.convertTo(v, widget.item.unit)));
  }

  @override
  Widget build(BuildContext context) {
    final units = widget.item.unit.compatibleUnits;
    return AlertDialog(
      scrollable: true,
      title: const Text('Сколько списать?'),
      content: SizedBox(
        width: 420,
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
          Text('${widget.item.name} · на складе ${widget.item.unit.formatWithLabel(widget.item.quantity)}'),
          const SizedBox(height: 12),
          TextField(
            key: const Key('writeoff-ask'),
            controller: _ctrl,
            autofocus: true,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: InputDecoration(labelText: 'Количество', suffixText: _unit.label, errorText: _error),
            onSubmitted: (_) => _ok(),
          ),
          if (units.length > 1) ...[
            const SizedBox(height: 10),
            ChoiceBar<InventoryUnit>(
              items: [for (final u in units) ChoiceBarItem(u, u.label)],
              value: _unit,
              onChanged: (u) => setState(() => _unit = u),
            ),
          ],
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Отмена')),
        FilledButton(key: const Key('writeoff-ask-ok'), onPressed: _ok, child: const Text('Готово')),
      ],
    );
  }
}
