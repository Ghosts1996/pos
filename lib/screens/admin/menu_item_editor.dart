import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import '../../build_info.dart';
import '../../models/fiscal_receipt.dart';
import '../../models/inventory_models.dart';
import '../../models/menu_models.dart';
import '../../services/firestore_service.dart';
import '../../services/kassa_service.dart';
import '../../services/storage_service.dart';
import '../../theme/app_colors.dart';
import '../../theme/app_theme.dart';
import '../../utils/hourly.dart';
import '../../utils/human_error.dart';
import '../../utils/money.dart';
import '../../utils/name_match.dart';
import '../../utils/pack_size.dart';
import '../../utils/parse.dart';
import '../../services/ai/ai_agents.dart';
import '../../utils/promo_policy.dart';
import '../../utils/recipe_math.dart';
import '../../utils/remote_sale.dart';
import '../../utils/sale_kind.dart';
import '../../utils/table_label.dart';
import '../../widgets/cost_price.dart';
import '../../widgets/editor_parts.dart';
import '../../widgets/menu_photo.dart';
import '../../widgets/modifier_group_editor.dart';
import '../../widgets/recipe_editor.dart';
import '../../widgets/save_bar.dart';
import '../../widgets/stock_picker.dart';

/// За что цена: за порцию, за килограмм (весовой товар), за час.
enum _Sale { portion, weight, hour }

/// Что списывать при продаже: ничего, один продукт или рецепт.
enum _Link { none, one, recipe }

enum _Bonus { none, rub, pct }

/// «В чеке это» человеческими словами. Каждый вариант — предмет расчёта
/// (тег 1212) и ограничения закона, которые из него следуют.
enum ReceiptKind { goods, service, alcohol, tobacco, soft, marked, job, deposit, other }

extension ReceiptKindX on ReceiptKind {
  String get title => switch (this) {
        ReceiptKind.goods => 'Блюдо, напиток или товар',
        ReceiptKind.service => 'Услуга',
        ReceiptKind.alcohol => 'Алкоголь или пиво',
        ReceiptKind.tobacco => 'Табак и никотин',
        ReceiptKind.soft => 'Сладкий напиток с акцизом',
        ReceiptKind.marked => 'Товар с маркой «Честный знак»',
        ReceiptKind.job => 'Работа',
        ReceiptKind.deposit => 'Залог',
        ReceiptKind.other => 'Другое',
      };

  String get hint => switch (this) {
        ReceiptKind.goods => 'Всё, что готовите и подаёте: кухня, кофе, десерты',
        ReceiptKind.service => 'Кальян, аренда, караоке, обслуживание, входной билет',
        ReceiptKind.alcohol => 'Подакцизный товар. Навынос и с доставкой не продаётся',
        ReceiptKind.tobacco => 'Подакцизный товар. Без скидок, гость видит только за столом',
        ReceiptKind.soft => 'Кола, энергетик, лимонад в банке или бутылке. Доставлять можно',
        ReceiptKind.marked => 'Вода, соки, молочное в заводской упаковке: код марки уйдёт в чек',
        ReceiptKind.job => 'Оформление зала, монтаж, выезд повара',
        ReceiptKind.deposit => 'За посуду, плед, ключ. Вернёте залог — оформите возврат чека',
        ReceiptKind.other => 'Когда ничего из списка не подошло',
      };

  FiscalPaymentObject get subject => switch (this) {
        ReceiptKind.goods => FiscalPaymentObject.commodity,
        ReceiptKind.service => FiscalPaymentObject.service,
        ReceiptKind.alcohol || ReceiptKind.tobacco || ReceiptKind.soft => FiscalPaymentObject.excise,
        ReceiptKind.marked => FiscalPaymentObject.markedGood,
        ReceiptKind.job => FiscalPaymentObject.job,
        ReceiptKind.deposit => FiscalPaymentObject.deposit,
        ReceiptKind.other => FiscalPaymentObject.other,
      };

  static ReceiptKind of(MenuItem m) => switch (FiscalPaymentObjectX.fromId(m.fiscalSubject)) {
        FiscalPaymentObject.service => ReceiptKind.service,
        FiscalPaymentObject.excise => m.exciseKind == MenuItem.exciseSoft
            ? ReceiptKind.soft
            : m.tobacco
                ? ReceiptKind.tobacco
                : ReceiptKind.alcohol,
        FiscalPaymentObject.markedGood => ReceiptKind.marked,
        FiscalPaymentObject.job => ReceiptKind.job,
        FiscalPaymentObject.deposit => ReceiptKind.deposit,
        FiscalPaymentObject.other => ReceiptKind.other,
        _ => ReceiptKind.goods,
      };
}

/// Карточка позиции меню на весь экран: фото, цена и как продаётся, что
/// списать со склада, чем это будет в чеке, бонус сотруднику, добавки.
/// Сохраняет только то, что поменяли.
class MenuItemEditorScreen extends StatefulWidget {
  /// null — новая позиция раздела [category].
  final MenuItem? item;

  /// «Создать похожую»: новая позиция с полями этой.
  final MenuItem? template;
  final MenuCategory category;

  const MenuItemEditorScreen({super.key, this.item, this.template, required this.category});

  /// Тесты: описания без настоящего ИИ.
  @visibleForTesting
  static Future<List<String>> Function(String name, List<String> ingredients)? describeWith;

  @override
  State<MenuItemEditorScreen> createState() => _MenuItemEditorScreenState();
}

class _MenuItemEditorScreenState extends State<MenuItemEditorScreen> {
  final _fs = FirestoreService();
  final _storage = StorageService();

  /// Позиция, какой она была при открытии, — с ней сравниваем при сохранении.
  late final MenuItem _was = widget.item ?? _blank();
  bool get _isNew => widget.item == null;

  late final _name = TextEditingController(text: _was.name);
  late final _price = TextEditingController(text: _was.price > 0 || !_isNew ? numText(_was.price) : '');
  late final _desc = TextEditingController(text: _was.description);
  late final _amount = TextEditingController(text: _was.inventoryItemId.isEmpty ? '' : _amountText(_was));
  late final _yield = TextEditingController(text: _was.inventoryItemId.isEmpty ? _amountText(_was) : '');
  late final _bonus = TextEditingController(
      text: _was.staffBonusPct > 0
          ? numText(_was.staffBonusPct)
          : _was.staffBonus > 0
              ? numText(_was.staffBonus)
              : '');
  final _amountFocus = FocusNode();
  final _keys = {for (final k in ['name', 'price', 'stock', 'yield', 'bonus']) k: GlobalKey()};

  late _Sale _sale = _was.byWeight
      ? _Sale.weight
      : _was.hourly
          ? _Sale.hour
          : _Sale.portion;
  late _Link _link = _was.isComposite
      ? _Link.recipe
      : _was.inventoryItemId.isNotEmpty
          ? _Link.one
          : _Link.none;
  late _Bonus _bonusKind = _was.staffBonusPct > 0
      ? _Bonus.pct
      : _was.staffBonus > 0
          ? _Bonus.rub
          : _Bonus.none;
  late String _linkedId = _was.inventoryItemId;
  late InventoryUnit _amountUnit = _was.weightUnit;
  late InventoryUnit _yieldUnit = _was.inventoryItemId.isEmpty ? _was.weightUnit : InventoryUnit.g;
  late List<MenuItemComponent> _components = List.of(_was.components);
  late int _portions = _was.recipePortions;
  late ReceiptKind _receipt = ReceiptKindX.of(_was);
  late bool _tobacco = _was.tobacco;
  late String _vat = _was.vat;
  late String _fiscalName = _was.fiscalName;
  late String _imageUrl = _was.imageUrl;
  late final List<ModifierGroup> _groups = List.of(_was.modifierGroups);

  StreamSubscription<List<InventoryItem>>? _sub;
  Map<String, InventoryItem>? _stock;
  XFile? _photo;
  Uint8List? _photoBytes;
  final Map<String, String> _errors = {};
  bool _saving = false, _leaving = false;

  MenuItem _blank() {
    final t = widget.template;
    if (t != null) {
      return MenuItem.fromMap({...t.toMap(), 'id': '', 'categoryId': widget.category.id, 'imageUrl': '', 'name': '', 'available': true});
    }
    final kind = widget.category.effectiveKind;
    return MenuItem(
      id: '',
      categoryId: widget.category.id,
      name: '',
      price: 0,
      // Кальян и услуги — в чеке услуга: не надо помнить об этом каждый раз.
      fiscalSubject: kind == SaleKind.hookah || kind == SaleKind.service ? 'service' : 'commodity',
    );
  }

  static String _amountText(MenuItem m) => m.weight > 0 ? exactText(m.weight) : '';

  @override
  void initState() {
    super.initState();
    _sub = _fs.inventoryItemsStream().listen((l) {
      if (!mounted) return;
      setState(() {
        final first = _stock == null;
        _stock = {for (final i in l) if (!i.ware) i.id: i};
        // Прежняя карточка разрешала привязать товар без количества.
        if (first && _was.bareLink && _amount.text.isEmpty && _linked?.unit == InventoryUnit.pcs) {
          _amountUnit = InventoryUnit.pcs;
          _amount.text = '1';
        }
      });
    }, onError: (Object _) {
      if (mounted) setState(() => _stock ??= const {});
    });
    if (widget.template != null) _name.text = '${widget.template!.name} (копия)';
  }

  @override
  void dispose() {
    _sub?.cancel();
    _amountFocus.dispose();
    for (final c in [_name, _price, _desc, _amount, _yield, _bonus]) {
      c.dispose();
    }
    super.dispose();
  }

  // ------------------------------------------------------------ данные

  List<InventoryItem> get _active =>
      (_stock ?? const {}).values.where((i) => i.active).toList()..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
  InventoryItem? get _linked => _stock?[_linkedId];

  bool _describing = false;

  /// ИИ «Редактор меню»: на табак описаний не пишем (ст. 16 закона № 15-ФЗ).
  bool get _canDescribe =>
      kSaasMode &&
      (MenuItemEditorScreen.describeWith != null || AiService.instance.canDescribe) &&
      !_tobacco &&
      !PromoPolicy.menuTobacco(_draft(), widget.category.name);

  Future<void> _describe() async {
    final name = _name.text.trim();
    final parts = [
      for (final c in _components)
        if ((_stock?[c.inventoryItemId]?.name ?? '').isNotEmpty) _stock![c.inventoryItemId]!.name,
    ];
    setState(() => _describing = true);
    var list = const <String>[];
    var problem = '';
    try {
      final f = MenuItemEditorScreen.describeWith?.call(name, parts) ??
          AiService.instance.describeMenuItem(name, section: widget.category.name, ingredients: parts, current: _desc.text.trim());
      list = await f.timeout(const Duration(seconds: 90));
      if (list.isEmpty) problem = 'ИИ не прислал описание — попробуйте ещё раз';
    } catch (e) {
      problem = 'Описание не получилось: ${humanError(e, lower: true)}';
    }
    if (!mounted) return;
    setState(() => _describing = false);
    if (problem.isNotEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(problem)));
      return;
    }
    final picked = await showChoiceSheet<String>(
      context,
      title: 'Описание для гостя',
      items: [for (final v in list) SheetChoice(v, v)],
      value: _desc.text.trim(),
      note: 'Проверьте состав: гость с аллергией верит меню.',
    );
    if (picked != null && mounted) _changed(() => _desc.text = picked);
  }

  /// Весовой товар со складом в граммах или килограммах списывается ровно на
  /// вес продажи — количество спрашивать незачем.
  bool get _amountIsWeight => _sale == _Sale.weight && _linked != null && _linked!.unit.family == InventoryUnit.kg.family;

  MenuItem _draft() {
    final one = _link == _Link.one, recipe = _link == _Link.recipe;
    final bonus = parsePrice(_bonus.text) ?? 0;
    return _was.copyWith(
      name: _name.text.trim(),
      price: parsePrice(_price.text) ?? 0,
      description: _desc.text.trim(),
      imageUrl: _imageUrl,
      byWeight: _sale == _Sale.weight,
      hourly: _sale == _Sale.hour,
      inventoryItemId: one ? _linkedId : '',
      weight: one ? (_amountIsWeight ? 1 : parsePrice(_amount.text) ?? 0) : parsePrice(_yield.text) ?? 0,
      weightUnit: one ? (_amountIsWeight ? InventoryUnit.kg : _amountUnit) : _yieldUnit,
      components: recipe ? List.of(_components) : const [],
      recipePortions: recipe ? _portions : 1,
      fiscalSubject: _receipt.subject.id,
      exciseKind: _receipt == ReceiptKind.soft ? MenuItem.exciseSoft : '',
      tobacco: _tobacco || _receipt == ReceiptKind.tobacco,
      vat: _vat,
      fiscalName: _fiscalName,
      staffBonus: _bonusKind == _Bonus.rub ? bonus : 0,
      staffBonusPct: _bonusKind == _Bonus.pct ? bonus : 0,
      modifierGroups: List.of(_groups),
    );
  }

  bool get _dirty => _photo != null || jsonEncode(_draft().toMap()) != jsonEncode(_was.toMap());

  /// Прикидка для подсказок: цена и рецепт с экрана.
  MenuItem get _calc => _draft();

  void _changed([VoidCallback? f]) => setState(() {
        f?.call();
        _errors.clear();
      });

  // ------------------------------------------------------------ действия

  void _setSale(_Sale v) => _changed(() {
        final from = _sale;
        _sale = v;
        // Время — услуга; вернулись к порции — снова блюдо.
        if (v == _Sale.hour && _receipt == ReceiptKind.goods) _receipt = ReceiptKind.service;
        if (from == _Sale.hour && _receipt == ReceiptKind.service && ReceiptKindX.of(_was) != ReceiptKind.service) {
          _receipt = ReceiptKind.goods;
        }
      });

  void _useProduct(InventoryItem p) {
    _changed(() {
      _link = _Link.one;
      _linkedId = p.id;
      final pack = PackSize.fromName(_name.text);
      final typed = parsePrice(_amount.text) ?? 0;
      if (p.unit == InventoryUnit.pcs) {
        _amountUnit = InventoryUnit.pcs;
        if (typed <= 0 || !_was.weightUnit.compatibleWith(p.unit)) _amount.text = '1';
      } else if (pack != null && pack.unit.compatibleWith(p.unit)) {
        // «Орешки 50 г», «Кола 0,33» — количество уже в названии.
        _amountUnit = pack.unit;
        _amount.text = exactText(pack.amount);
      } else {
        if (!_amountUnit.compatibleWith(p.unit)) _amount.text = '';
        _amountUnit = switch (p.unit) {
          InventoryUnit.kg => InventoryUnit.g,
          InventoryUnit.l => InventoryUnit.ml,
          final u => _amountUnit.compatibleWith(u) ? _amountUnit : u,
        };
      }
    });
    if (_amount.text.isEmpty && !_amountIsWeight) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _amountFocus.requestFocus();
      });
    }
  }

  Future<void> _pickProduct() async {
    final p = await pickStockProduct(context, _active, forName: _name.text, service: _fs);
    if (p == null || !mounted) return;
    // Только что созданный продукт может ещё не прийти в подписке.
    setState(() => _stock = {...?_stock, p.id: _stock?[p.id] ?? p});
    _useProduct(p);
  }

  Future<void> _openRecipe() async {
    final name = _name.text.trim();
    final r = await openRecipeEditor(
      context,
      title: name.isEmpty ? 'Новое блюдо' : name,
      lines: _components,
      portions: _portions,
      price: parsePrice(_price.text) ?? 0,
      dishId: _was.id,
    );
    if (r == null || !mounted) return;
    _changed(() {
      _components = List.of(r.lines);
      _portions = r.portions;
    });
  }

  Future<void> _pickPhoto() async {
    if (_draft().tobacco || PromoPolicy.menuTobacco(_draft(), widget.category.name)) {
      if (!await confirmTobaccoPhoto(context) || !mounted) return;
    }
    final source = await pickPhotoSource(context);
    if (source == null) return;
    final file = await _storage.pickImage(source: source);
    if (file == null) return;
    final bytes = await file.readAsBytes();
    if (!mounted) return;
    setState(() {
      _photo = file;
      _photoBytes = bytes;
    });
  }

  Future<void> _group(int? index) async {
    final g = await editModifierGroup(context, index == null ? null : _groups[index], stock: () => _active, fs: _fs);
    if (g == null) return;
    _changed(() => index == null ? _groups.add(g) : _groups[index] = g);
  }

  Future<void> _pickReceipt() async {
    final v = await showChoiceSheet<ReceiptKind>(
      context,
      title: 'В чеке это',
      value: _receipt,
      items: [for (final k in ReceiptKind.values) SheetChoice(k, k.title, k.hint)],
      note: 'От этого зависит признак в кассовом чеке. Не уверены — спросите своего бухгалтера.',
    );
    if (v != null) _setReceipt(v);
  }

  void _setReceipt(ReceiptKind v) => _changed(() {
        if (_receipt == ReceiptKind.tobacco && v != ReceiptKind.tobacco) _tobacco = false;
        if (v == ReceiptKind.tobacco) _tobacco = true;
        _receipt = v;
      });

  Future<void> _pickVat() async {
    final v = await showChoiceSheet<String>(
      context,
      title: 'Ставка НДС',
      value: _vat,
      items: [
        SheetChoice('', 'Как у заведения', kassaDefaultVat.label),
        for (final r in FiscalVatRate.values) SheetChoice(r.id, r.label),
      ],
    );
    if (v != null) _changed(() => _vat = v);
  }

  Future<void> _editFiscalName() async {
    final ctrl = TextEditingController(text: _fiscalName);
    final v = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: const Text('Название в чеке'),
        content: SizedBox(
          width: 420,
          child: TextField(
            controller: ctrl,
            autofocus: true,
            maxLength: 128,
            textCapitalization: TextCapitalization.sentences,
            decoration: InputDecoration(
              hintText: _name.text.trim(),
              helperText: 'Если в меню название красивое, а в чеке нужно понятное. Пусто — как в меню.',
              helperMaxLines: 3,
            ),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Отмена')),
          FilledButton(onPressed: () => Navigator.pop(ctx, ctrl.text.trim()), child: const Text('Готово')),
        ],
      ),
    );
    if (v != null) _changed(() => _fiscalName = v == _name.text.trim() ? '' : v);
  }

  /// Проверка полей: ошибки — у самих полей, экран прокручивается к первой.
  bool _check() {
    final e = <String, String>{};
    if (_name.text.trim().isEmpty) e['name'] = 'Укажите название';
    if (parsePrice(_price.text) == null) e['price'] = 'Только число, например 350 или 99,50';
    if (_link == _Link.one) {
      if (_linkedId.isEmpty) {
        e['stock'] = 'Выберите продукт или «Не списывать»';
      } else if (!_amountIsWeight && (parsePrice(_amount.text) ?? 0) <= 0) {
        e['stock'] = 'Впишите, сколько списывать';
      }
    } else if (_link == _Link.recipe && _components.isEmpty) {
      e['stock'] = 'Добавьте продукты в техкарту или выберите «Не списывать»';
    }
    if (_link != _Link.one && parsePrice(_yield.text) == null) e['yield'] = 'Только число';
    if (_bonusKind != _Bonus.none) {
      final b = parsePrice(_bonus.text);
      if (b == null || b <= 0) {
        e['bonus'] = 'Впишите число больше нуля';
      } else if (_bonusKind == _Bonus.pct && b > 100) {
        e['bonus'] = 'Не больше 100 %';
      } else if (_bonusKind == _Bonus.rub && b > 100000) {
        e['bonus'] = 'Слишком большая сумма';
      }
    }
    setState(() {
      _errors
        ..clear()
        ..addAll(e);
    });
    if (e.isEmpty) return true;
    final ctx = _keys[_keys.keys.firstWhere(e.containsKey)]!.currentContext;
    if (ctx != null) {
      Scrollable.ensureVisible(ctx, alignment: 0.2, duration: const Duration(milliseconds: 250), curve: Curves.easeOut);
    }
    return false;
  }

  Future<void> _save() async {
    if (_saving || !_check()) return;
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _saving = true);
    try {
      final now = _draft();
      var id = _was.id;
      if (_isNew) {
        id = await _fs.addMenuItem(now);
      } else {
        await _fs.saveMenuItemChanges(_was, now);
      }
      if (_photo != null) {
        try {
          final url = await _storage.uploadMenuImage(file: _photo!, folder: 'items', entityId: id);
          await _fs.updateMenuItemImage(id, url);
        } catch (e) {
          messenger.showSnackBar(SnackBar(content: Text('Позиция сохранена, а фото не загрузилось: ${humanError(e, lower: true)}')));
        }
      }
      if (!mounted) return;
      _leaving = true;
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      messenger.showSnackBar(SnackBar(content: Text('Не сохранилось. ${humanError(e)}')));
    }
  }

  Future<void> _askLeave() async {
    final go = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Сохранить изменения?'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Не сохранять')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Сохранить')),
        ],
      ),
    );
    if (go == null || !mounted) return;
    if (go) return _save();
    setState(() => _leaving = true);
    Navigator.of(context).pop();
  }

  Future<void> _delete() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Удалить позицию?'),
        content: Text('«${_was.name}» пропадёт из меню. Вернуть её не получится, старые чеки останутся.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: AppColors.danger),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Удалить'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    unawaited(_fs.deleteMenuItem(_was.id).catchError((Object _) {}));
    setState(() => _leaving = true);
    Navigator.of(context).pop();
  }

  void _duplicate() {
    setState(() => _leaving = true);
    Navigator.of(context).pushReplacement(MaterialPageRoute<bool>(
      builder: (_) => MenuItemEditorScreen(template: _draft(), category: widget.category),
    ));
  }

  // ------------------------------------------------------------ экран

  @override
  Widget build(BuildContext context) {
    final main = [_mainSection(), _priceSection(), _modifiersSection()];
    final side = [_stockSection(), _receiptSection(), _bonusSection(), _limitsSection()];
    return PopScope<Object?>(
      canPop: _leaving || !_dirty,
      onPopInvokedWithResult: (did, _) {
        if (!did) _askLeave();
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(_isNew ? 'Новая позиция' : 'Позиция меню'),
          actions: [
            if (!_isNew)
              PopupMenuButton<String>(
                tooltip: 'Ещё',
                onSelected: (v) => v == 'copy' ? _duplicate() : _delete(),
                itemBuilder: (_) => [
                  const PopupMenuItem(value: 'copy', child: Text('Создать похожую')),
                  PopupMenuItem(value: 'delete', child: Text('Удалить позицию', style: TextStyle(color: AppColors.danger))),
                ],
              ),
          ],
        ),
        body: LayoutBuilder(builder: (context, box) {
          final wide = box.maxWidth >= 860;
          return SingleChildScrollView(
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: Center(
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: wide ? 1120 : 640),
                child: wide
                    ? Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Expanded(child: Column(children: main)),
                        const SizedBox(width: 20),
                        Expanded(child: Column(children: side)),
                      ])
                    : Column(children: [main[0], main[1], ...side.take(3), main[2], side[3]]),
              ),
            ),
          );
        }),
        bottomNavigationBar: SaveBar(onPressed: _save, saving: _saving, label: _isNew ? 'Добавить в меню' : 'Сохранить'),
      ),
    );
  }

  Widget _mainSection() {
    return EditorSection(
      title: widget.category.name.isEmpty ? 'Позиция' : widget.category.name,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _photoBox(),
            const SizedBox(width: 14),
            Expanded(
              child: TextField(
                key: _keys['name'],
                controller: _name,
                autofocus: _isNew,
                minLines: 1,
                maxLines: 3,
                textInputAction: TextInputAction.next,
                textCapitalization: TextCapitalization.sentences,
                style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600, height: 1.25),
                decoration: InputDecoration(labelText: 'Название', errorText: _errors['name']),
                onChanged: (_) => _changed(),
              ),
            ),
          ],
        ),
        const SizedBox(height: 14),
        TextField(
          controller: _desc,
          minLines: 2,
          maxLines: 5,
          maxLength: 300,
          textCapitalization: TextCapitalization.sentences,
          buildCounter: (_, {required currentLength, required isFocused, maxLength}) =>
              currentLength > 220 ? Text('$currentLength / $maxLength', style: TextStyle(color: AppColors.textMuted)) : null,
          decoration: const InputDecoration(
            labelText: 'Состав и описание для гостя',
            hintText: 'Томаты, моцарелла, базилик',
            alignLabelWithHint: true,
          ),
          onChanged: (_) => _changed(),
        ),
        if (_canDescribe)
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              key: const Key('item-describe'),
              onPressed: _describing || _name.text.trim().isEmpty ? null : _describe,
              icon: _describing
                  ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.auto_awesome, size: 18),
              label: Text(_describing ? 'Пишу варианты…' : 'Предложить описание'),
            ),
          ),
        if (_link != _Link.one && _sale == _Sale.portion) ...[
          const SizedBox(height: 14),
          _amountRow(
            key: _keys['yield']!,
            label: 'Выход порции',
            controller: _yield,
            unit: _yieldUnit,
            units: {InventoryUnit.g, InventoryUnit.ml, InventoryUnit.pcs, _yieldUnit}.toList(),
            error: _errors['yield'],
            onUnit: (u) => _changed(() => _yieldUnit = u),
          ),
        ],
      ],
    );
  }

  Widget _photoBox() {
    final has = _photoBytes != null || _imageUrl.isNotEmpty;
    final empty = Icon(Icons.add_a_photo_outlined, size: 26, color: AppColors.textMuted);
    return Semantics(
      button: true,
      label: has ? 'Заменить фото' : 'Добавить фото',
      child: InkWell(
        key: const Key('item-photo'),
        borderRadius: BorderRadius.circular(16),
        onTap: _pickPhoto,
        onLongPress: has
            ? () => _changed(() {
                  _photo = null;
                  _photoBytes = null;
                  _imageUrl = '';
                })
            : null,
        child: Container(
          width: 88,
          height: 88,
          clipBehavior: Clip.antiAlias,
          decoration: BoxDecoration(
            color: AppColors.background,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: AppColors.border),
          ),
          child: _photoBytes != null
              ? Image.memory(_photoBytes!, fit: BoxFit.cover)
              : _imageUrl.isNotEmpty
                  ? CachedNetworkImage(imageUrl: _imageUrl, fit: BoxFit.cover, errorWidget: (_, __, ___) => empty)
                  : empty,
        ),
      ),
    );
  }

  Widget _priceSection() {
    final hourly = kSaasMode && (HourlySettings.enabled || _sale == _Sale.hour);
    final per = switch (_sale) { _Sale.portion => '₽', _Sale.weight => '₽ за кг', _Sale.hour => '₽ за час' };
    return EditorSection(
      title: 'Цена',
      children: [
        if (kSaasMode) ...[
          ChoiceBar<_Sale>(
            items: [
              const ChoiceBarItem(_Sale.portion, 'За порцию'),
              const ChoiceBarItem(_Sale.weight, 'За кг'),
              if (hourly) const ChoiceBarItem(_Sale.hour, 'За час'),
            ],
            value: _sale,
            onChanged: _setSale,
          ),
          const SizedBox(height: 14),
        ],
        TextField(
          key: _keys['price'],
          controller: _price,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w700, letterSpacing: -0.4, fontFeatures: AppFonts.tabular),
          decoration: InputDecoration(
            labelText: 'Цена',
            hintText: '0',
            errorText: _errors['price'],
            suffixText: per,
            suffixStyle: TextStyle(fontSize: 16, fontWeight: FontWeight.w500, color: AppColors.textMuted),
          ),
          onChanged: (_) => _changed(),
        ),
        ..._profit(),
        if (_sale == _Sale.weight) const EditorHint('Касса спросит вес, когда позицию добавят в счёт: с весов или вручную.'),
        if (_sale == _Sale.hour)
          const EditorHint('Следующий час касса добавит в счёт сама. На кухню такая позиция не уходит. '
              'Плату за время за столом включают в карточке самого стола.'),
      ],
    );
  }

  /// «Себестоимость 32 ₽ · фудкост 21 % · с порции остаётся 118 ₽».
  List<Widget> _profit() {
    final stock = _stock;
    if (stock == null || _link == _Link.none) return const [];
    final m = _calc;
    final cost = m.costPrice(stock);
    if (cost == null || m.price <= 0) return const [];
    final fc = cost / m.price * 100;
    final per = switch (_sale) { _Sale.portion => 'порции', _Sale.weight => 'килограмма', _Sale.hour => 'часа' };
    return [
      Padding(
        padding: const EdgeInsets.only(top: 10),
        child: Text.rich(
          TextSpan(children: [
            TextSpan(text: 'Себестоимость ${rub(cost)} · '),
            TextSpan(
              text: 'фудкост ${fc.toStringAsFixed(0)} %',
              style: TextStyle(fontWeight: FontWeight.w600, color: fc > 100 ? AppColors.danger : fc > 40 ? AppColors.warning : AppColors.success),
            ),
            TextSpan(text: ' · с $per остаётся ${rub(m.price - cost)}'),
          ]),
          style: TextStyle(fontSize: 13.5, height: 1.4, color: AppColors.textMuted),
        ),
      ),
    ];
  }

  Widget _amountRow({
    required Key key,
    required String label,
    required TextEditingController controller,
    required InventoryUnit unit,
    required List<InventoryUnit> units,
    required ValueChanged<InventoryUnit> onUnit,
    FocusNode? focus,
    String? error,
  }) {
    return Row(
      key: key,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: TextField(
            controller: controller,
            focusNode: focus,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: InputDecoration(
              labelText: label,
              errorText: error,
              errorMaxLines: 2,
              suffixText: units.length == 1 ? units.first.label : null,
            ),
            onChanged: (_) => _changed(),
          ),
        ),
        if (units.length > 1) ...[
          const SizedBox(width: 10),
          SizedBox(
            width: units.length * 50,
            child: ChoiceBar<InventoryUnit>(
              items: [for (final u in units) ChoiceBarItem(u, u.label)],
              value: unit,
              onChanged: onUnit,
            ),
          ),
        ],
      ],
    );
  }

  Widget _stockSection() {
    return EditorSection(
      title: 'Списание со склада',
      children: [
        ChoiceBar<_Link>(
          key: _keys['stock'],
          items: const [
            ChoiceBarItem(_Link.none, 'Не списывать'),
            ChoiceBarItem(_Link.one, 'Продукт'),
            ChoiceBarItem(_Link.recipe, 'Техкарта'),
          ],
          value: _link,
          onChanged: (v) => _changed(() => _link = v),
        ),
        if (_errors['stock'] != null) EditorHint(_errors['stock']!, color: AppColors.danger),
        ...switch (_link) {
          _Link.none => _noLink(),
          _Link.one => _oneProduct(),
          _Link.recipe => _recipe(),
        },
      ],
    );
  }

  List<Widget> _noLink() {
    final like = _name.text.trim().isEmpty ? const <InventoryItem>[] : suggestStock(_name.text, _active, limit: 1);
    return [
      if (like.isEmpty)
        const EditorHint('Остатки при продаже не изменятся. Продаёте готовый товар — выберите «Продукт», готовите сами — «Техкарта».')
      else
        EditorTip(
          text: 'На складе есть «${like.first.name}» · ${stockLine(like.first)}',
          action: 'Привязать',
          onAction: () => _useProduct(like.first),
        ),
    ];
  }

  List<Widget> _oneProduct() {
    final p = _linked;
    if (_linkedId.isEmpty) {
      final like = suggestStock(_name.text, _active);
      return [
        const SizedBox(height: 8),
        if (like.isNotEmpty) EditorHint('Похоже, это:', padding: const EdgeInsets.only(top: 4)),
        for (final i in like)
          ListTile(
            key: ValueKey('stock-like-${i.id}'),
            contentPadding: EdgeInsets.zero,
            minTileHeight: 52,
            title: Text(i.name, style: const TextStyle(fontWeight: FontWeight.w600)),
            subtitle: Text(stockLine(i)),
            trailing: Icon(Icons.add_link_rounded, color: AppColors.accent),
            onTap: () => _useProduct(i),
          ),
        const SizedBox(height: 8),
        OutlinedButton.icon(
          key: const Key('stock-pick'),
          style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
          onPressed: _pickProduct,
          icon: const Icon(Icons.search, size: 20),
          label: Text(like.isEmpty ? 'Выбрать продукт' : 'Другой продукт'),
        ),
      ];
    }
    final left = p == null ? null : portionsAvailable(_calc, _stock!);
    final per = switch (_sale) { _Sale.portion => 'за порцию', _Sale.weight => 'на 1 кг', _Sale.hour => 'за час' };
    return [
      const SizedBox(height: 6),
      EditorRow(
        label: p == null ? 'Продукт склада' : stockLine(p),
        value: p?.name ?? (_stock == null ? 'Загружаю склад…' : 'Продукт удалён — выберите другой'),
        muted: p == null,
        last: true,
        onTap: _pickProduct,
      ),
      if (p != null) ...[
        const SizedBox(height: 4),
        if (_amountIsWeight)
          const EditorHint('Спишется ровно столько, сколько взвесили.', padding: EdgeInsets.zero)
        else
          _amountRow(
            key: const ValueKey('stock-amount'),
            label: 'Списывать $per',
            controller: _amount,
            focus: _amountFocus,
            unit: _amountUnit,
            units: p.unit.compatibleUnits,
            onUnit: (u) => _changed(() => _amountUnit = u),
          ),
        if (left != null && !_amountIsWeight)
          EditorHint(left > 0
              ? 'Остатка хватит на $left ${pluralRu(left, 'порцию', 'порции', 'порций')}'
              : 'Сейчас на складе не хватает даже на одну порцию'),
        if (kSaasMode && !p.expandsOnSale && p.costPrice <= 0)
          EditorTip(
            text: 'Укажите цену закупки — посчитаю себестоимость и фудкост',
            action: 'Указать',
            onAction: () => showCostPriceDialog(context, p, service: _fs),
          ),
      ],
    ];
  }

  List<Widget> _recipe() {
    final stock = _stock ?? const <String, InventoryItem>{};
    final problems = _components.isEmpty || _stock == null ? const <String>[] : recipeProblems(_components, stock);
    const show = 4;
    return [
      const SizedBox(height: 10),
      if (_components.isEmpty)
        const EditorHint('Добавьте продукты и сколько их идёт в блюдо — касса спишет их при продаже и посчитает себестоимость.',
            padding: EdgeInsets.only(bottom: 10)),
      for (final c in _components.take(show))
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 5),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Expanded(
              child: Text(stock[c.inventoryItemId]?.name ?? (_stock == null ? '…' : 'Продукт удалён'),
                  style: TextStyle(fontSize: 14.5, color: _stock != null && stock[c.inventoryItemId] == null ? AppColors.danger : null)),
            ),
            const SizedBox(width: 12),
            Text(c.weightUnit.formatWithLabel(c.weight), style: TextStyle(fontSize: 14.5, color: AppColors.textMuted)),
          ]),
        ),
      if (_components.length > show)
        EditorHint('и ещё ${_components.length - show}', padding: const EdgeInsets.symmetric(vertical: 4)),
      if (_components.isNotEmpty && _portions > 1)
        EditorHint('Техкарта записана на $_portions ${pluralRu(_portions, 'порцию', 'порции', 'порций')}', padding: const EdgeInsets.only(top: 2)),
      for (final p in problems) EditorHint(p, color: AppColors.danger, padding: const EdgeInsets.only(top: 4)),
      const SizedBox(height: 10),
      OutlinedButton.icon(
        style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
        onPressed: _openRecipe,
        icon: const Icon(Icons.receipt_long_outlined, size: 20),
        label: Text(_components.isEmpty ? 'Составить техкарту' : 'Открыть техкарту'),
      ),
    ];
  }

  /// Подсказка к «В чеке это»: по складу, названию и разделу.
  (String, ReceiptKind)? get _receiptTip {
    final name = _name.text.toLowerCase(), section = widget.category;
    final p = _link == _Link.one ? _linked : null;
    ReceiptKind? want;
    var why = '';
    if (_sale == _Sale.hour) {
      (want, why) = (ReceiptKind.service, 'Время — это услуга');
    } else if (name.contains('кальян') || section.effectiveKind == SaleKind.hookah && !PromoPolicy.looksTobacco(name)) {
      (want, why) = (ReceiptKind.service, 'Кальян — это услуга');
    } else if (PromoPolicy.looksTobacco(name)) {
      (want, why) = (ReceiptKind.tobacco, 'Похоже на табак');
    } else if (p != null && p.alcohol.isAlcohol || RemoteSale.looksAlcohol(name) || RemoteSale.looksAlcohol(section.name)) {
      (want, why) = (ReceiptKind.alcohol, 'Похоже на алкоголь');
    } else if (p != null && p.isMarked) {
      (want, why) = (ReceiptKind.marked, 'Продукт с маркировкой');
    }
    // Выбрали руками что-то, кроме обычного товара, — не спорим.
    if (want == null || want == _receipt || _receipt != ReceiptKind.goods) return null;
    if (want == ReceiptKind.alcohol && name.contains('безалк')) return null;
    return (why, want);
  }

  Widget _receiptSection() {
    final tip = _receiptTip;
    return EditorSection(
      title: 'Чек и налоги',
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      children: [
        EditorRow(key: const Key('item-receipt'), label: 'В чеке это', value: _receipt.title, onTap: _pickReceipt),
        if (tip != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: EditorTip(text: tip.$1, action: tip.$2 == ReceiptKind.marked ? 'С маркой' : tip.$2.title.split(' ').first, onAction: () => _setReceipt(tip.$2)),
          ),
        EditorRow(
          key: const Key('item-vat'),
          label: 'Ставка НДС',
          value: _vat.isEmpty ? 'Как у заведения · ${kassaDefaultVat.label}' : FiscalVatRateX.fromId(_vat).label,
          onTap: _pickVat,
        ),
        EditorRow(
          key: const Key('item-fiscal-name'),
          label: 'Название в чеке',
          value: _fiscalName.isEmpty ? 'Как в меню' : _fiscalName,
          last: true,
          onTap: _editFiscalName,
        ),
      ],
    );
  }

  Widget _bonusSection() {
    final v = parsePrice(_bonus.text) ?? 0;
    final price = parsePrice(_price.text) ?? 0;
    final per = switch (_sale) { _Sale.portion => 'каждую порцию', _Sale.weight => 'каждую продажу', _Sale.hour => 'каждый час' };
    final hint = switch (_bonusKind) {
      _Bonus.none => 'Мотивация продавать десерт или коктейль дня: сумма сама попадёт в зарплату тому, кто добавил позицию в счёт.',
      _Bonus.rub => 'За $per — ${v > 0 ? rub(v) : 'эта сумма'} тому, кто добавил в счёт.',
      _Bonus.pct => v > 0 && v <= 100 && price > 0
          ? 'С продажи за ${rub(price)} — ${rub(price * v / 100)}. Считается от суммы со скидкой, которую гость заплатил деньгами.'
          : 'Процент от суммы со скидкой, которую гость заплатил деньгами.',
    };
    return EditorSection(
      title: 'Бонус сотруднику',
      children: [
        ChoiceBar<_Bonus>(
          items: const [
            ChoiceBarItem(_Bonus.none, 'Нет'),
            ChoiceBarItem(_Bonus.rub, 'В рублях'),
            ChoiceBarItem(_Bonus.pct, 'В процентах'),
          ],
          value: _bonusKind,
          onChanged: (k) => _changed(() => _bonusKind = k),
        ),
        if (_bonusKind != _Bonus.none) ...[
          const SizedBox(height: 14),
          TextField(
            key: _keys['bonus'],
            controller: _bonus,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: InputDecoration(
              labelText: _bonusKind == _Bonus.pct ? 'Процент от продажи' : 'Сумма за продажу',
              suffixText: _bonusKind == _Bonus.pct ? '%' : '₽',
              errorText: _errors['bonus'],
            ),
            onChanged: (_) => _changed(),
          ),
        ],
        EditorHint(hint),
      ],
    );
  }

  Widget _modifiersSection() {
    return EditorSection(
      title: 'Добавки и варианты',
      children: [
        if (_groups.isEmpty)
          const EditorHint('Молоко на выбор, сиропы, прожарка, соус. Комбо и бизнес-ланч собирают так же: группы «Первое», «Второе», «Напиток».',
              padding: EdgeInsets.only(bottom: 12)),
        for (var i = 0; i < _groups.length; i++)
          DecoratedBox(
            decoration: BoxDecoration(border: Border(bottom: BorderSide(color: AppColors.palette.divider))),
            child: ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(_groups[i].name, style: const TextStyle(fontWeight: FontWeight.w600)),
              subtitle: Text('${_groups[i].required ? 'обязательно' : 'по желанию'} · ${modifierOptionsText(_groups[i])}',
                  maxLines: 2, overflow: TextOverflow.ellipsis),
              onTap: () => _group(i),
              trailing: IconButton(
                tooltip: 'Убрать группу',
                icon: const Icon(Icons.close, size: 20),
                onPressed: () => _changed(() => _groups.removeAt(i)),
              ),
            ),
          ),
        if (_groups.isNotEmpty) const SizedBox(height: 12),
        OutlinedButton.icon(
          style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
          icon: const Icon(Icons.add, size: 20),
          label: const Text('Добавить группу'),
          onPressed: () => _group(null),
        ),
      ],
    );
  }

  Widget _limitsSection() {
    final byLaw = _receipt == ReceiptKind.tobacco;
    return EditorSection(
      title: 'Ограничения',
      padding: const EdgeInsets.fromLTRB(16, 6, 10, 6),
      children: [
        SwitchListTile(
          key: const Key('item-tobacco'),
          contentPadding: EdgeInsets.zero,
          value: _tobacco || byLaw,
          onChanged: byLaw ? null : (v) => _changed(() => _tobacco = v),
          title: const Text('Табак, кальян, никотин', style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w600)),
          subtitle: Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Text('Без скидок, бонусов и «Хита», гость видит только за столом (закон № 15-ФЗ)',
                style: TextStyle(fontSize: 13, height: 1.3, color: AppColors.textMuted)),
          ),
        ),
      ],
    );
  }
}
