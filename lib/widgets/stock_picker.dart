import 'package:flutter/material.dart';

import '../build_info.dart';
import '../models/inventory_models.dart';
import '../services/firestore_service.dart';
import '../services/people_directory.dart';
import '../services/product_hints.dart';
import '../services/scanner_service.dart';
import '../theme/app_colors.dart';
import '../utils/adaptive.dart';
import '../utils/human_error.dart';
import '../utils/name_match.dart';
import '../utils/pack_size.dart';
import '../utils/parse.dart';
import '../utils/scan_code.dart';
import '../utils/stock_codes.dart';
import 'cost_price.dart';
import 'editor_parts.dart';
import 'list_search_field.dart';
import 'scan_resolver.dart' show identifyScan, scanErrorText;

/// Выбор продукта склада: сверху — похожие на название блюда, поиск по
/// словам, сканер или камера, «Новый продукт». Возвращает продукт или null.
///
/// [forName] — для чего подбираем («Орешки»); [used] — что уже в рецепте.
/// [code] — отсканировали код, которого на складе ещё нет: сверху «Новый код
/// — что это?», [hint] — что за товар по справочнику (приходит чуть позже).
Future<InventoryItem?> pickStockProduct(
  BuildContext context,
  List<InventoryItem> items, {
  String forName = '',
  Set<String> used = const {},
  FirestoreService? service,
  ScanCode? code,
  Future<ProductHint?>? hint,
}) =>
    showModalBottomSheet<InventoryItem>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      constraints: const BoxConstraints(maxWidth: 720),
      builder: (_) => _StockPicker(
          items: items, forName: forName, used: used, fs: service ?? FirestoreService(), code: code, hint: hint),
    );

/// «Остаток 2,4 кг · 640 ₽/кг» — чем продукты с похожими названиями отличаются.
String stockLine(InventoryItem i) => [
      i.expandsOnSale ? 'заготовка под заказ' : 'остаток ${i.unit.formatWithLabel(i.quantity)}',
      if (i.costPrice > 0) costPriceText(i),
    ].join(' · ');

class _StockPicker extends StatefulWidget {
  final List<InventoryItem> items;
  final String forName;
  final Set<String> used;
  final FirestoreService fs;
  final ScanCode? code;
  final Future<ProductHint?>? hint;
  const _StockPicker({
    required this.items,
    required this.forName,
    required this.used,
    required this.fs,
    this.code,
    this.hint,
  });

  @override
  State<_StockPicker> createState() => _StockPickerState();
}

class _StockPickerState extends State<_StockPicker> {
  final _q = TextEditingController();
  late String _for = widget.forName.trim();
  late List<InventoryItem> _similar = _like(_for);
  ProductHint? _hint;
  late bool _asking = widget.hint != null;
  bool _busy = false;

  List<InventoryItem> _like(String name) =>
      name.isEmpty ? const [] : suggestStock(name, widget.items.where((i) => !widget.used.contains(i.id)));

  @override
  void initState() {
    super.initState();
    widget.hint?.then((h) {
      if (!mounted) return;
      setState(() {
        _asking = false;
        _hint = h;
        if (_for.isEmpty && h != null) {
          _for = h.name;
          _similar = _like(_for);
        }
      });
    });
  }

  @override
  void dispose() {
    _q.dispose();
    super.dispose();
  }

  void _done(InventoryItem i) => Navigator.of(context).pop(i);

  Future<void> _create({ScanCode? code, ProductHint? hint}) async {
    final typed = _q.text.trim();
    final c = code ?? widget.code;
    final h = hint ?? _hint;
    final made = await showNewProduct(context,
        name: typed.isNotEmpty ? typed : (_for.isNotEmpty ? _for : h?.name ?? ''),
        code: c,
        hint: h,
        amounts: widget.code == null,
        items: widget.items,
        service: widget.fs);
    if (made != null && mounted) _done(made);
  }

  Future<void> _scan(String raw) async {
    if (_busy) return;
    final code = ScanCode.parse(raw);
    if (code.key.isEmpty || code.key == widget.code?.key) return;
    _busy = true;
    try {
      final match = matchScan(code, widget.items);
      if (match != null) return _done(match.item);
      if (widget.code != null) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
            SnackBar(content: Text('Код ${codeText(code.key)} тоже новый. Сначала скажите, что это за товар: ${codeText(widget.code!.key)}')));
        return;
      }
      final hint = await ProductHints.find(code.key);
      if (mounted) await _create(code: code, hint: hint);
    } catch (e) {
      if (mounted) ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(humanError(e))));
    } finally {
      _busy = false;
    }
  }

  /// «Новый код — что это?»: сам код, что говорит справочник.
  Widget _codeHeader(ScanCode code) {
    final muted = TextStyle(fontSize: 13, height: 1.35, color: AppColors.textMuted);
    final hint = _hint;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 6, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const SizedBox(height: 4),
                    const Text('Новый код — что это?', style: TextStyle(fontSize: 19, fontWeight: FontWeight.w600)),
                    const SizedBox(height: 3),
                    Text('${code.label} ${codeText(code.key)}. Ответите один раз — дальше касса узнает сама.', style: muted),
                  ],
                ),
              ),
              IconButton(
                tooltip: 'Закрыть',
                constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                icon: Icon(Icons.close_rounded, color: AppColors.textMuted),
                onPressed: () => Navigator.of(context).pop(),
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.only(right: 10),
            child: _asking
                ? Padding(
                    padding: const EdgeInsets.only(top: 12, bottom: 2),
                    child: Row(children: [
                      const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                      const SizedBox(width: 10),
                      Expanded(child: Text('Ищу код в справочнике…', style: muted)),
                    ]),
                  )
                : hint == null
                    ? const SizedBox.shrink()
                    : EditorTip(
                        key: const Key('stock-pick-hint'),
                        text: hint.box ? 'Похоже, это короб: ${hint.name}' : 'Похоже, это ${hint.name}',
                        action: 'Завести',
                        onAction: _create,
                      ),
          ),
        ],
      ),
    );
  }

  Widget _tile(InventoryItem i) => ListTile(
        key: ValueKey('stock-pick-${i.id}'),
        minTileHeight: 56,
        title: Text(i.name),
        subtitle: Text([
          if (i.category.isNotEmpty) i.category,
          stockLine(i),
          if (widget.used.contains(i.id)) 'уже в техкарте',
        ].join(' · ')),
        onTap: () => _done(i),
      );

  @override
  Widget build(BuildContext context) {
    final q = _q.text;
    // Похожие стоят сверху отдельно — в общем списке их не повторяем (и ключи
    // строк не повторяются: иначе список сбивается при поиске).
    final similar = q.trim().isEmpty ? _similar : const <InventoryItem>[];
    final shown =
        widget.items.where((i) => !similar.contains(i) && searchMatches(q, [i.name, i.category, i.gtin, ...i.codes])).toList();
    final head = TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: AppColors.textMuted);
    return HidScannerListener(
      enabled: kSaasMode,
      onCode: _scan,
      child: SafeArea(
        child: Padding(
          padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
          child: SizedBox(
            height: MediaQuery.of(context).size.height * 0.8,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (widget.code != null) _codeHeader(widget.code!),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                  child: TextField(
                    key: const Key('stock-pick-search'),
                    controller: _q,
                    // Есть похожие — сначала показываем их, а не клавиатуру.
                    autofocus: _similar.isEmpty && widget.code == null,
                    decoration: InputDecoration(
                      prefixIcon: const Icon(Icons.search),
                      hintText: 'Найти продукт на складе',
                      suffixIcon: kSaasMode && !isWindowsApp
                          ? IconButton(
                              tooltip: 'Сканировать код камерой',
                              icon: const Icon(Icons.qr_code_scanner),
                              onPressed: () async {
                                final code = await showCameraScanner(context, title: 'Код на упаковке');
                                if (code != null) await _scan(code);
                              },
                            )
                          : null,
                    ),
                    onChanged: (_) => setState(() {}),
                  ),
                ),
                ListTile(
                  key: const Key('stock-pick-new'),
                  minTileHeight: 56,
                  leading: Icon(Icons.add_circle_outline, color: AppColors.accent),
                  title: const Text('Новый продукт на склад'),
                  subtitle: Text(q.trim().isEmpty ? 'Если его ещё нет — заведите прямо здесь' : '«${q.trim()}»'),
                  onTap: _create,
                ),
                const Divider(height: 1),
                Expanded(
                  child: ListView(
                    children: [
                      if (similar.isNotEmpty) ...[
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 12, 16, 2),
                          child: Text('Похоже на «$_for»', style: head),
                        ),
                        for (final i in similar) _tile(i),
                        if (shown.isNotEmpty)
                          Padding(padding: const EdgeInsets.fromLTRB(16, 12, 16, 2), child: Text('Остальной склад', style: head)),
                      ],
                      if (shown.isEmpty && similar.isEmpty)
                        Padding(
                          padding: const EdgeInsets.all(28),
                          child: Text(
                              widget.items.isEmpty ? 'На складе пока ничего нет' : 'Ничего не нашлось — заведите новый продукт',
                              textAlign: TextAlign.center,
                              style: TextStyle(color: AppColors.textMuted)),
                        ),
                      for (final i in shown) _tile(i),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Новый продукт склада: название, в чём ведём остаток, сколько уже есть и
/// почём закупили. Сразу записывает на склад и возвращает продукт.
///
/// [code] — код с упаковки, запомнится за продуктом; [hint] — что о нём
/// знает справочник. [amounts] false — количество и цену не спрашивать: их
/// впишут в приход.
Future<InventoryItem?> showNewProduct(
  BuildContext context, {
  String name = '',
  ScanCode? code,
  ProductHint? hint,
  bool amounts = true,
  List<InventoryItem> items = const [],
  FirestoreService? service,
  bool ware = false,
}) =>
    showDialog<InventoryItem>(
      context: context,
      builder: (_) => _NewProductDialog(
          ware: ware, name: name, code: code, hint: hint, amounts: amounts, items: items, fs: service ?? FirestoreService()),
    );

class _NewProductDialog extends StatefulWidget {
  final String name;
  final ScanCode? code;
  final ProductHint? hint;
  final bool amounts, ware;
  final List<InventoryItem> items;
  final FirestoreService fs;
  const _NewProductDialog({
    required this.name,
    required this.items,
    required this.fs,
    this.code,
    this.hint,
    this.amounts = true,
    this.ware = false,
  });

  @override
  State<_NewProductDialog> createState() => _NewProductDialogState();
}

class _NewProductDialogState extends State<_NewProductDialog> {
  late final _name = TextEditingController(text: widget.name.trim());
  late final _category = TextEditingController(text: _guessCategory());
  final _qty = TextEditingController();
  final _cost = TextEditingController();
  late InventoryUnit _unit = _guessUnit();
  String? _nameError, _qtyError, _costError, _error;
  bool _saving = false;
  late bool _ware = widget.ware;

  /// Код с упаковки и что о нём знает справочник: пришли вместе с окном или
  /// отсканированы прямо в нём.
  late ScanCode? _code = widget.code;
  late ProductHint? _hint = widget.hint;
  bool _scanning = false, _unitTouched = false;
  String _filled = '';

  /// Что не так с кодом; [_owner] — у кого он уже есть.
  String? _codeNote;
  InventoryItem? _owner;

  InventoryItem? get _like => suggestStock(_name.text, widget.items, limit: 1).firstOrNull;

  Future<void> _scan(String raw) async {
    if (_scanning || _saving) return;
    setState(() {
      _scanning = true;
      _codeNote = null;
      _owner = null;
    });
    String? note;
    try {
      final (c, known) = await identifyScan(ScanCode.parse(raw));
      final owner = matchScan(c, widget.items)?.item;
      if (owner != null) {
        _owner = owner;
        note = 'Этот код уже у продукта «${owner.name}»';
      } else if (c.many) {
        note = 'Это код короба. Отсканируйте саму упаковку, а короб добавите в карточке продукта — «Коды упаковок»';
      } else {
        final hint = known ?? await ProductHints.find(c.key);
        if (!mounted) return;
        _code = c;
        _hint = hint;
        // Вписанное руками не трогаем; прежнюю подсказку заменяем новой.
        if (hint != null && (_name.text.trim().isEmpty || _name.text == _filled)) _name.text = _filled = hint.name;
        if (_category.text.trim().isEmpty) _category.text = _guessCategory();
        if (!_unitTouched) _unit = _guessUnit();
        _nameError = null;
      }
    } catch (e) {
      note = scanErrorText(e);
    }
    if (!mounted) return;
    setState(() {
      _scanning = false;
      _codeNote = note;
    });
  }

  Future<void> _camera() async {
    final raw = await showCameraScanner(context, title: 'Код на упаковке');
    if (raw != null && mounted) await _scan(raw);
  }

  /// Штрихкод — первым: из него касса заполнит остальное.
  Widget _codeBlock() {
    final muted = TextStyle(fontSize: 13, height: 1.35, color: AppColors.textMuted);
    final key = _code?.key ?? '';
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (key.isEmpty) ...[
          OutlinedButton.icon(
            key: const Key('new-product-scan'),
            style: OutlinedButton.styleFrom(minimumSize: const Size(0, 52)),
            onPressed: _scanning ? null : _camera,
            icon: _scanning
                ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.qr_code_scanner_rounded),
            label: Text(_scanning ? 'Узнаю товар…' : 'Сканировать штрихкод'),
          ),
          const SizedBox(height: 6),
          Text('Камерой или сканером — название, раздел и единица подставятся сами. Нет кода — впишите название.', style: muted),
        ] else
          Container(
            key: const Key('new-product-code'),
            padding: const EdgeInsets.fromLTRB(14, 6, 4, 6),
            decoration: BoxDecoration(
              color: AppColors.wash(AppColors.success, .14),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(children: [
              Icon(Icons.check_circle_rounded, size: 20, color: AppColors.success),
              const SizedBox(width: 10),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(codeText(key), style: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w600)),
                  Text(_hint == null ? 'Код запомнится за продуктом' : 'Узнали: ${_hint!.name}', style: muted),
                ]),
              ),
              IconButton(
                tooltip: 'Сканировать другой код',
                constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                onPressed: _scanning ? null : _camera,
                icon: const Icon(Icons.qr_code_scanner_rounded),
              ),
            ]),
          ),
        if (_codeNote != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(_codeNote!, key: const Key('new-product-code-note'), style: TextStyle(color: AppColors.warning, height: 1.35)),
              if (_owner != null)
                TextButton(
                  key: const Key('new-product-owner'),
                  onPressed: () => Navigator.pop(context, _owner),
                  child: const Text('Взять его'),
                ),
            ]),
          ),
      ]),
    );
  }

  /// Категория — как у самого похожего продукта, чтобы склад не расползался;
  /// нет похожих — раздел из справочника, если такой на складе уже есть.
  String _guessCategory() {
    if (widget.ware) return '';
    final like = _like;
    if (like != null && like.category.isNotEmpty) return like.category;
    final hint = _hint?.category.trim() ?? '';
    final same = widget.items.where((i) => i.category.trim().toLowerCase() == hint.toLowerCase()).firstOrNull;
    return same?.category.trim() ?? hint;
  }

  /// Весы — килограммы, акцизная марка — литры (порции наливают), прочее со
  /// штрихкодом или с объёмом в названии — штуки, остальное — килограммы.
  InventoryUnit _guessUnit() {
    if (widget.ware) return InventoryUnit.pcs;
    final code = _code, like = _like;
    if (code != null && code.weightKg > 0) return like != null && like.unit.compatibleWith(InventoryUnit.kg) ? like.unit : InventoryUnit.kg;
    final hinted = _hint?.unit;
    if (hinted != null && _hint!.pack > 0) return hinted;
    if (code?.kind == ScanKind.alcohol) {
      final bar = widget.items.where((i) => i.active && i.category == _guessCategory()).map((i) => i.unit);
      return bar.contains(InventoryUnit.ml) && !bar.contains(InventoryUnit.l) ? InventoryUnit.ml : InventoryUnit.l;
    }
    if (code != null || PackSize.fromName(_name.text) != null) return hinted ?? InventoryUnit.pcs;
    return like?.unit ?? InventoryUnit.kg;
  }

  /// Что выйдет из выбранной единицы: штуки или порции.
  String get _unitNote => _ware ? '' : switch (_unit) {
        InventoryUnit.pcs => 'Продаёте целиком: банка, бутылка, пачка — считаем штуками.',
        InventoryUnit.l || InventoryUnit.ml => 'Наливаете порциями — списывать будем по техкарте: 50 мл, 0,5 л.',
        _ => '',
      };

  @override
  void dispose() {
    for (final c in [_name, _category, _qty, _cost]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _save() async {
    final qty = widget.amounts ? parsePrice(_qty.text) : 0.0, cost = widget.amounts ? parsePrice(_cost.text) : 0.0;
    setState(() {
      _error = null;
      _nameError = _name.text.trim().isEmpty ? 'Укажите название' : null;
      _qtyError = qty == null ? 'Только число' : null;
      _costError = cost == null ? 'Только число, например 120 или 99,50' : null;
    });
    if (_nameError != null || qty == null || cost == null) return;
    setState(() => _saving = true);
    try {
      final code = _code;
      final key = code?.key ?? '', pack = _hint?.pack ?? 0;
      final made = await widget.fs.createStockItem(
        InventoryItem(
          id: '',
          name: _name.text.trim(),
          category: _category.text.trim(),
          unit: _unit,
          quantity: qty,
          costPrice: cost,
          // Код короба за самим продуктом не числим: сколько в нём штук,
          // касса спросит следующим вопросом и запомнит вместе с кодом.
          gtin: key.length == 14 && !code!.many ? key : '',
          codes: key.isEmpty || code!.many ? const [] : [key],
          codeQty: pack > 0 && _unit == _hint?.unit && key.isNotEmpty && !code!.many ? {key: pack} : const {},
          isMarked: code?.kind == ScanKind.mark,
          ware: _ware,
        ),
        employeeName: Pd.actorName,
      );
      if (mounted) Navigator.pop(context, made);
    } catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = humanError(e);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final categories = {
      for (final i in widget.items)
        if (i.ware == _ware && i.category.trim().isNotEmpty) i.category.trim(),
    }.toList()
      ..sort();
    return HidScannerListener(
      enabled: kSaasMode,
      onCode: _scan,
      child: AlertDialog(
      scrollable: true,
      title: Text(_ware ? 'Новая посуда' : 'Новый продукт на склад'),
      content: SizedBox(
        width: 460,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _codeBlock(),
            TextField(
              key: const Key('new-product-name'),
              controller: _name,
              // Клавиатура сама не выезжает: сначала — кнопка сканирования.
              autofocus: false,
              textCapitalization: TextCapitalization.sentences,
              decoration: InputDecoration(labelText: 'Название', hintText: _ware ? 'Бокал винный 350 мл' : 'Картофель', errorText: _nameError),
            ),
            const SizedBox(height: 14),
            if (kSaasMode) ...[
              ChoiceBar<bool>(
                items: const [ChoiceBarItem(false, 'Продукт'), ChoiceBarItem(true, 'Посуда')],
                value: _ware,
                onChanged: (v) => setState(() {
                  _ware = v;
                  if (v && !_unitTouched) _unit = InventoryUnit.pcs;
                }),
              ),
              const SizedBox(height: 14),
            ],
            Text('В чём ведём остаток', style: TextStyle(fontSize: 13, color: AppColors.textMuted)),
            const SizedBox(height: 6),
            ChoiceBar<InventoryUnit>(
              items: [
                for (final u in const [
                  InventoryUnit.pcs, InventoryUnit.kg, InventoryUnit.g, InventoryUnit.l, InventoryUnit.ml,
                ])
                  ChoiceBarItem(u, u.label),
              ],
              value: _unit,
              onChanged: (u) => setState(() {
                _unit = u;
                _unitTouched = true;
              }),
            ),
            if (_unitNote.isNotEmpty) EditorHint(_unitNote),
            const SizedBox(height: 14),
            if (widget.amounts) ...[
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: TextField(
                      key: const Key('new-product-qty'),
                      controller: _qty,
                      keyboardType: const TextInputType.numberWithOptions(decimal: true),
                      decoration: InputDecoration(
                          labelText: 'Остаток',
                          hintText: '0 ${_unit.label}',
                          floatingLabelBehavior: FloatingLabelBehavior.always,
                          errorText: _qtyError,
                          errorMaxLines: 2),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: TextField(
                      key: const Key('new-product-cost'),
                      controller: _cost,
                      keyboardType: const TextInputType.numberWithOptions(decimal: true),
                      decoration: InputDecoration(
                          labelText: 'Закупка',
                          hintText: '0 ₽/${_unit.priceUnit.label}',
                          floatingLabelBehavior: FloatingLabelBehavior.always,
                          errorText: _costError,
                          errorMaxLines: 3),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 14),
            ],
            Autocomplete<String>(
              // Раздел подставила подсказка — поле показывает его.
              key: ValueKey('cat-${_code?.key}'),
              initialValue: TextEditingValue(text: _category.text),
              optionsBuilder: (v) => categories.where((c) => c != v.text && c.toLowerCase().contains(v.text.trim().toLowerCase())),
              onSelected: (v) => _category.text = v,
              fieldViewBuilder: (_, ctrl, focus, __) => TextField(
                controller: ctrl,
                focusNode: focus,
                textCapitalization: TextCapitalization.sentences,
                decoration: InputDecoration(labelText: _ware ? 'Категория' : 'Категория склада', hintText: _ware ? 'Бокалы, Тарелки, Приборы…' : 'Бакалея, Бар, Молочное…'),
                onChanged: (v) => _category.text = v,
              ),
            ),
            const SizedBox(height: 8),
            Text(
                widget.amounts
                    ? 'Количество и цену можно не заполнять — они придут с первой поставкой.'
                    : 'Количество и цену впишете в приход.',
                style: TextStyle(color: AppColors.textMuted, fontSize: 13)),
            if (_error != null)
              Padding(padding: const EdgeInsets.only(top: 8), child: Text(_error!, style: TextStyle(color: AppColors.danger))),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: _saving ? null : () => Navigator.pop(context), child: const Text('Отмена')),
        FilledButton(onPressed: _saving ? null : _save, child: Text(_saving ? 'Создаю…' : 'Создать')),
      ],
      ),
    );
  }
}
