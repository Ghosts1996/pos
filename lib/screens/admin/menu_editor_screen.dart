import '../../theme/app_colors.dart';
import '../../build_info.dart';
import 'package:flutter/material.dart';
import '../../utils/hourly.dart';
import '../../models/fiscal_receipt.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:image_picker/image_picker.dart';
import '../../models/inventory_models.dart';
import '../../models/menu_models.dart';
import '../../utils/sale_kind.dart';
import '../../utils/menu_tree.dart';
import '../../services/firestore_service.dart';
import '../../services/storage_service.dart';
import '../../utils/table_label.dart';
import '../../utils/human_error.dart';
import '../../utils/money.dart';
import '../../utils/promo_policy.dart';
import '../../utils/adaptive.dart';
import '../../utils/recipe_math.dart';
import '../../widgets/cost_price.dart';
import '../../widgets/recipe_editor.dart';
import '../../utils/parse.dart';

/// Админ-редактор меню: категории, позиции и загрузка фото для них.
/// Фото загружается через системный выбор (галерея/камера) и хранится в
/// Firebase Storage — сразу видно на плитке категории и в списке позиций.
class MenuEditorScreen extends StatefulWidget {
  const MenuEditorScreen({super.key});

  @override
  State<MenuEditorScreen> createState() => _MenuEditorScreenState();
}

class _MenuEditorScreenState extends State<MenuEditorScreen> {
  final _fs = FirestoreService();
  late final Stream<List<MenuCategory>> _categories = _fs.categoriesStream();
  late final Stream<List<MenuItem>> _items = _fs.menuItemsStream();
  final _storage = StorageService();

  // Пока идёт загрузка фото конкретной категории/позиции — блокируем именно
  // её строку, а не весь экран, чтобы админ мог продолжать редактировать
  // остальное меню без ожидания.
  final Set<String> _uploadingIds = {};

  // Список активных позиций склада для дропдауна привязки в диалоге позиции.
  List<InventoryItem> _inventoryItems = [];

  @override
  void initState() {
    super.initState();
    _reloadInventory();
  }

  /// Перечитать склад — в рецепте могли завести новый продукт.
  Future<void> _reloadInventory() async {
    final items = await _fs.inventoryItemsStream().first;
    if (!mounted) return;
    setState(() {
      _inventoryItems = items.where((i) => i.active).toList()..sort((a, b) => a.name.compareTo(b.name));
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Меню'),
        actions: [
          IconButton(
            icon: const Icon(Icons.create_new_folder_outlined),
            tooltip: 'Новая категория',
            onPressed: () async {
              final name = await _promptText(context, 'Новая категория', 'Название');
              if (name != null && name.isNotEmpty) {
                await _fs.addCategory(name);
              }
            },
          ),
        ],
      ),
      body: CenteredBody(
        maxWidth: 900,
        child: StreamBuilder<List<MenuCategory>>(
          stream: _categories,
          builder: (context, catSnap) {
            if (!catSnap.hasData) return const Center(child: CircularProgressIndicator());
            final categories = catSnap.data!;
            return StreamBuilder<List<MenuItem>>(
              stream: _items,
              builder: (context, itemSnap) {
                final items = itemSnap.data ?? [];
                if (categories.isEmpty) {
                  return const Center(child: Text('Добавьте первую категорию (значок папки вверху)'));
                }
                final tree = MenuTree(categories);
                return ListView(
                  padding: const EdgeInsets.only(bottom: 24),
                  children: [
                    for (final cat in tree.tops) _categoryTile(context, cat, tree, items),
                  ],
                );
              },
            );
          },
        ),
      ),
    );
  }

  /// Раздел меню или его подкатегория: позиции, подкатегории (у раздела),
  /// «Добавить позицию», «Добавить подкатегорию», перенос и удаление.
  Widget _categoryTile(BuildContext context, MenuCategory cat, MenuTree tree, List<MenuItem> items) {
    final sub = !tree.isTop(cat);
    final kids = sub ? const <MenuCategory>[] : tree.childrenOf(cat.id);
    final catItems = items.where((i) => i.categoryId == cat.id).toList();
    final total = items.where((i) => tree.familyIds(cat.id).contains(i.categoryId)).length;
    final tile = ExpansionTile(
      key: PageStorageKey('menu-cat-${cat.id}'),
      leading: _EditableThumb(
        imageUrl: cat.imageUrl,
        uploading: _uploadingIds.contains(cat.id),
        icon: sub ? Icons.subdirectory_arrow_right : Icons.restaurant_menu,
        onTap: () => _pickAndUploadCategoryImage(cat),
      ),
      title: Text(cat.name, style: sub ? null : const TextStyle(fontWeight: FontWeight.w600)),
      subtitle: Text([
        '$total ${pluralRu(total, 'позиция', 'позиции', 'позиций')}',
        if (kids.isNotEmpty) '${kids.length} ${pluralRu(kids.length, 'подкатегория', 'подкатегории', 'подкатегорий')}',
        if (!sub) '${SaleKind.label(cat.effectiveKind)}${cat.kind.isEmpty ? ' (по названию)' : ''}',
      ].join(' · ')),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Что в категории — для процентов и раздельной печати чеков.
          // У подкатегории вид — как у раздела.
          if (!sub)
            PopupMenuButton<String>(
              tooltip: 'Что в категории',
              icon: Icon(
                switch (cat.effectiveKind) {
                  SaleKind.hookah => Icons.local_fire_department_outlined,
                  SaleKind.bar => Icons.local_bar_outlined,
                  SaleKind.service => Icons.room_service_outlined,
                  _ => Icons.restaurant_outlined,
                },
                size: 20,
              ),
              onSelected: (k) => _fs.setCategoryKind(cat.id, k == 'auto' ? '' : k),
              itemBuilder: (_) => [
                const PopupMenuItem(enabled: false, child: Text('Что в категории')),
                for (final k in kSaasMode ? SaleKind.kinds : SaleKind.all)
                  CheckedPopupMenuItem(value: k, checked: cat.kind == k, child: Text(SaleKind.label(k))),
                CheckedPopupMenuItem(value: 'auto', checked: cat.kind.isEmpty, child: const Text('По названию')),
              ],
            ),
          PopupMenuButton<String>(
            key: Key('menu-cat-more-${cat.id}'),
            tooltip: 'Ещё',
            icon: const Icon(Icons.more_vert, size: 20),
            onSelected: (a) => _categoryAction(context, a, cat, tree, total),
            itemBuilder: (_) => [
              const PopupMenuItem(value: 'rename', child: Text('Переименовать')),
              if (!sub) const PopupMenuItem(value: 'addSub', child: Text('Добавить подкатегорию')),
              if (kids.isEmpty) PopupMenuItem(value: 'move', child: Text(sub ? 'Перенести в другой раздел' : 'Вложить в раздел')),
              if (sub) const PopupMenuItem(value: 'top', child: Text('Сделать отдельным разделом')),
              PopupMenuItem(
                value: 'delete',
                child: Text(sub ? 'Удалить подкатегорию' : 'Удалить категорию', style: TextStyle(color: AppColors.danger)),
              ),
            ],
          ),
          const Icon(Icons.expand_more),
        ],
      ),
      childrenPadding: sub ? const EdgeInsets.only(left: 12) : EdgeInsets.zero,
      children: [
        ...catItems.map((item) => ListTile(
              leading: _EditableThumb(
                imageUrl: item.imageUrl,
                uploading: _uploadingIds.contains(item.id),
                icon: Icons.fastfood_outlined,
                onTap: () => _pickAndUploadItemImage(item, cat.name),
              ),
              title: Text(item.name),
              subtitle: Text(_buildItemSubtitle(item)),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Switch(
                    value: item.available,
                    onChanged: (v) => _fs.updateMenuItem(item.copyWith(available: v)),
                  ),
                  IconButton(
                    icon: const Icon(Icons.delete_outline),
                    onPressed: () => _confirmDelete(
                      context,
                      title: 'Удалить позицию?',
                      message: '«${item.name}» будет удалена без возможности отмены.',
                      onConfirm: () => _fs.deleteMenuItem(item.id),
                    ),
                  ),
                ],
              ),
              onTap: () => _editItem(context, item, categoryId: cat.id),
            )),
        ListTile(
          key: Key('menu-add-item-${cat.id}'),
          leading: const Icon(Icons.add),
          title: Text(kids.isEmpty ? 'Добавить позицию' : 'Добавить позицию в «${cat.name}»'),
          onTap: () => _editItem(context, null, categoryId: cat.id),
        ),
        for (final k in kids)
          Padding(
            padding: const EdgeInsets.only(left: 12),
            child: Container(
              decoration: BoxDecoration(border: Border(left: BorderSide(color: AppColors.brass.withValues(alpha: .5), width: 2))),
              child: _categoryTile(context, k, tree, items),
            ),
          ),
        if (!sub)
          ListTile(
            key: Key('menu-add-sub-${cat.id}'),
            leading: const Icon(Icons.create_new_folder_outlined),
            title: const Text('Добавить подкатегорию'),
            subtitle: const Text('Например, «Пиво» → «Светлое», «Тёмное», «Безалкогольное»'),
            onTap: () => _categoryAction(context, 'addSub', cat, tree, total),
          ),
      ],
    );
    return tile;
  }

  Future<void> _categoryAction(BuildContext context, String a, MenuCategory cat, MenuTree tree, int total) async {
    final sub = !tree.isTop(cat);
    final messenger = ScaffoldMessenger.of(context);
    try {
      switch (a) {
        case 'rename':
          final name = await _promptText(context, sub ? 'Переименовать подкатегорию' : 'Переименовать категорию', 'Название',
              initial: cat.name);
          if (name != null && name.isNotEmpty) await _fs.renameCategory(cat.id, name);
        case 'addSub':
          final name = await _promptText(context, 'Подкатегория в «${cat.name}»', 'Название');
          if (name != null && name.isNotEmpty) await _fs.addCategory(name, parentId: cat.id);
        case 'top':
          await _fs.setCategoryParent(cat.id, '');
          messenger.showSnackBar(SnackBar(content: Text('«${cat.name}» — теперь отдельный раздел')));
        case 'move':
          final targets = [for (final t in tree.tops) if (t.id != cat.id && t.id != cat.parentId) t];
          if (targets.isEmpty) {
            messenger.showSnackBar(const SnackBar(content: Text('Нет другого раздела — сначала создайте его.')));
            return;
          }
          final to = await showDialog<MenuCategory>(
            context: context,
            builder: (ctx) => SimpleDialog(
              title: Text('Куда перенести «${cat.name}»?'),
              children: [
                for (final t in targets)
                  SimpleDialogOption(
                    onPressed: () => Navigator.pop(ctx, t),
                    child: Padding(padding: const EdgeInsets.symmetric(vertical: 6), child: Text(t.name)),
                  ),
              ],
            ),
          );
          if (to == null) return;
          await _fs.setCategoryParent(cat.id, to.id);
          messenger.showSnackBar(SnackBar(content: Text('«${cat.name}» — подкатегория раздела «${to.name}»')));
        case 'delete':
          if (!context.mounted) return;
          final kids = tree.childrenOf(cat.id);
          await _confirmDelete(
            context,
            title: sub ? 'Удалить подкатегорию?' : 'Удалить категорию?',
            message: total == 0 && kids.isEmpty
                ? '«${cat.name}» будет удалена.'
                : '«${cat.name}»${kids.isEmpty ? '' : ', её подкатегории (${kids.length})'} и все позиции ($total шт.) будут удалены без возможности отмены.',
            onConfirm: () => _fs.deleteCategoryCascade(cat.id),
          );
      }
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(humanError(e))));
    }
  }

  String _buildItemSubtitle(MenuItem item) => [_buildItemSubtitleBase(item), _costLine(item)].where((s) => s.isNotEmpty).join(' · ');

  /// «себест. 112 ₽ · фудкост 28%» — по ценам закупки склада.
  String _costLine(MenuItem item) {
    final stock = {for (final i in _inventoryItems) i.id: i};
    final cost = item.costPrice(stock);
    if (cost == null) return '';
    final fc = item.foodCostPercent(stock);
    return 'себест. ${rub(cost)}${fc == null ? '' : ' · фудкост ${fc.toStringAsFixed(0)}%'}';
  }

  String _buildItemSubtitleBase(MenuItem item) {
    final priceStr = rub(item.price);
    if (item.isComposite) {
      final n = item.components.length;
      return '$priceStr · рецепт: $n ${pluralRu(n, 'продукт', 'продукта', 'продуктов')} 📦';
    }
    if (item.weight > 0) {
      return '$priceStr · ${item.weightUnit.formatWithLabel(item.weight)}'
          '${item.inventoryItemId.isNotEmpty ? ' · 📦' : ''}';
    }
    return priceStr;
  }

  Future<void> _pickAndUploadCategoryImage(MenuCategory cat) async {
    final source = await _pickSource(context);
    if (source == null) return;
    final file = await _storage.pickImage(source: source);
    if (file == null || !mounted) return;
    setState(() => _uploadingIds.add(cat.id));
    try {
      final url = await _storage.uploadMenuImage(file: file, folder: 'categories', entityId: cat.id);
      await _fs.updateCategoryImage(cat.id, url);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Не удалось загрузить фото: ${humanError(e, lower: true)}')));
      }
    } finally {
      if (mounted) setState(() => _uploadingIds.remove(cat.id));
    }
  }

  Future<void> _pickAndUploadItemImage(MenuItem item, String categoryName) async {
    // Табак, кальяны и принадлежности гостю можно показывать только списком
    // без изображений (ст. 19 закона № 15-ФЗ), фото — лишь для персонала.
    if (PromoPolicy.menuTobacco(item, categoryName) && !await _confirmTobaccoPhoto()) return;
    if (!mounted) return;
    final source = await _pickSource(context);
    if (source == null) return;
    final file = await _storage.pickImage(source: source);
    if (file == null || !mounted) return;
    setState(() => _uploadingIds.add(item.id));
    try {
      final url = await _storage.uploadMenuImage(file: file, folder: 'items', entityId: item.id);
      await _fs.updateMenuItemImage(item.id, url);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Не удалось загрузить фото: ${humanError(e, lower: true)}')));
      }
    } finally {
      if (mounted) setState(() => _uploadingIds.remove(item.id));
    }
  }

  Future<bool> _confirmTobaccoPhoto() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Фото табачной позиции'),
        content: const Text(
          'Фото увидят только сотрудники в кассе. Гостям закон разрешает показывать табак, '
          'кальяны, чаши и другие принадлежности только списком — названием и ценой, без '
          'изображений (ст. 19 закона № 15-ФЗ), поэтому в меню гостя такие позиции идут '
          'отдельным чёрно-белым перечнем по алфавиту, без фото. '
          'За нарушение штрафуют заведение.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Понятно, загрузить')),
        ],
      ),
    );
    return ok == true;
  }

  Future<ImageSource?> _pickSource(BuildContext context) {
    return showModalBottomSheet<ImageSource>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Wrap(
          children: [
            ListTile(
              leading: const Icon(Icons.photo_library_outlined),
              title: const Text('Выбрать из галереи'),
              onTap: () => Navigator.pop(ctx, ImageSource.gallery),
            ),
            ListTile(
              leading: const Icon(Icons.photo_camera_outlined),
              title: const Text('Сделать фото'),
              onTap: () => Navigator.pop(ctx, ImageSource.camera),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _editItem(BuildContext context, MenuItem? item, {String? categoryId}) async {
    final nameCtrl = TextEditingController(text: item?.name ?? '');
    final priceCtrl = TextEditingController(text: item == null ? '' : numText(item.price));
    String? nameError, priceError, weightError;
    final scroll = ScrollController();
    final descCtrl = TextEditingController(text: item?.description ?? '');
    final weightCtrl = TextEditingController(
        text: (item != null && item.weight > 0) ? item.weightUnit.format(item.weight) : '');
    var weightUnit = item?.weightUnit ?? InventoryUnit.g;
    String? linkedInventoryId =
        (item?.inventoryItemId.isNotEmpty == true) ? item!.inventoryItemId : null;

    // Для составной позиции — рабочая копия списка компонентов
    final components = List<MenuItemComponent>.from(item?.components ?? []);
    var recipePortions = item?.recipePortions ?? 1;
    // Режим: false — один товар склада, true — рецепт из нескольких продуктов
    bool isComposite = item?.isComposite ?? false;
    // Фискальные реквизиты позиции (54-ФЗ)
    var vat = item?.vat ?? '';
    var fiscalSubject = item?.fiscalSubject ?? 'commodity';
    var tobacco = item?.tobacco ?? false;
    var byWeight = item?.byWeight ?? false;
    var hourly = item?.hourly ?? false;
    final groups = List<ModifierGroup>.from(item?.modifierGroups ?? const []);
    final bonusCtrl = TextEditingController(
        text: item != null && item.staffBonus > 0 ? numText(item.staffBonus) : '');

    final result = await showDialog<_ItemDialogResult>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: Text(item == null ? 'Новая позиция' : 'Редактировать'),
          content: SingleChildScrollView(
            controller: scroll,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(
                    controller: nameCtrl,
                    decoration: InputDecoration(labelText: 'Название', errorText: nameError)),
                const SizedBox(height: 12),
                TextField(
                  controller: priceCtrl,
                  decoration: InputDecoration(
                      errorText: priceError,
                      labelText: byWeight ? 'Цена за 1 кг, ₽' : (hourly ? 'Цена за 1 час, ₽' : 'Цена, ₽')),
                  keyboardType: TextInputType.number,
                ),
                // Весовой товар (SaaS): цена за кг, вес — при продаже.
                if (kSaasMode)
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    value: byWeight,
                    onChanged: (v) => setDialogState(() {
                      byWeight = v;
                      if (v) hourly = false;
                    }),
                    title: const Text('Продаётся на вес'),
                    subtitle: const Text(
                      'Цена — за 1 кг. При добавлении в счёт касса спросит вес (с весов или вручную). '
                      'Привязка к складу — расход на 1 кг.',
                      style: TextStyle(fontSize: 11),
                    ),
                  ),
                // Почасовая услуга (SaaS, функция включена в профиле заведения).
                if (kSaasMode && (HourlySettings.enabled || hourly))
                  SwitchListTile(
                    key: const Key('item-hourly'),
                    contentPadding: EdgeInsets.zero,
                    value: hourly,
                    onChanged: (v) => setDialogState(() {
                      hourly = v;
                      if (v) {
                        byWeight = false;
                        fiscalSubject = 'service';
                      }
                    }),
                    title: const Text('Почасовая оплата'),
                    subtitle: const Text(
                      'Цена — за час. Касса сама добавляет в счёт следующий час, когда он начинается '
                      '(кабинка, караоке, бильярд). На кухню не уходит.',
                      style: TextStyle(fontSize: 11),
                    ),
                  ),
                const SizedBox(height: 12),
                TextField(
                  controller: descCtrl,
                  maxLines: 3,
                  minLines: 1,
                  maxLength: 300,
                  decoration: const InputDecoration(
                    labelText: 'Состав / описание',
                    hintText: 'Что входит в блюдо — видит гость и ИИ-помощник',
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: bonusCtrl,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: 'Бонус сотруднику за штуку, ₽ (необязательно)',
                    helperText: 'Попадёт в зарплату тому, кто продал',
                  ),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  value: tobacco,
                  onChanged: (v) => setDialogState(() => tobacco = v),
                  title: const Text('Табак / никотин'),
                  subtitle: const Text(
                    'Кальян, табак, вейп: без скидок, бонусов и «Хита», гость '
                    'видит позицию только за столом (закон № 15-ФЗ)',
                    style: TextStyle(fontSize: 11),
                  ),
                ),
                const SizedBox(height: 8),
                DropdownButtonFormField<String>(
                  initialValue: fiscalSubject,
                  isExpanded: true,
                  decoration: const InputDecoration(labelText: 'В чеке это'),
                  items: const [
                    FiscalPaymentObject.commodity,
                    FiscalPaymentObject.service,
                    FiscalPaymentObject.excise,
                  ].map((o) => DropdownMenuItem(value: o.id, child: Text(o.label))).toList(),
                  onChanged: (v) => setDialogState(() => fiscalSubject = v ?? 'commodity'),
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<String>(
                  initialValue: vat,
                  isExpanded: true,
                  decoration: const InputDecoration(labelText: 'Ставка НДС'),
                  items: [
                    const DropdownMenuItem(value: '', child: Text('Как у заведения')),
                    ...FiscalVatRate.values.map((v) => DropdownMenuItem(value: v.id, child: Text(v.label))),
                  ],
                  onChanged: (v) => setDialogState(() => vat = v ?? ''),
                ),
                const SizedBox(height: 12),

                // ---- Переключатель простая / составная ----
                Row(
                  children: [
                    const Expanded(
                        child: Text('Рецепт из нескольких продуктов (техкарта)', style: TextStyle(fontSize: 13))),
                    Switch(
                      value: isComposite,
                      onChanged: (v) => setDialogState(() {
                        isComposite = v;
                        if (v) {
                          // Сбрасываем простую привязку
                          weightCtrl.clear();
                          linkedInventoryId = null;
                        } else {
                          // Сбрасываем компоненты
                          components.clear();
                        }
                      }),
                    ),
                  ],
                ),
                const SizedBox(height: 4),

                if (!isComposite) ...[
                  // ---- Простая позиция ----
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: weightCtrl,
                          decoration:
                              InputDecoration(labelText: 'Граммовка (необязательно)', errorText: weightError),
                          keyboardType: const TextInputType.numberWithOptions(decimal: true),
                        ),
                      ),
                      const SizedBox(width: 12),
                      // Единица — только совместимая со складом: «50 г» колы
                      // в штуках списали бы 50 банок.
                      Builder(builder: (_) {
                        final linked = _inventoryItems.where((i) => i.id == linkedInventoryId).firstOrNull;
                        final units = linked == null ? InventoryUnit.values : linked.unit.compatibleUnits;
                        if (!units.contains(weightUnit)) weightUnit = linked!.unit;
                        return DropdownButton<InventoryUnit>(
                          value: weightUnit,
                          items: units.map((u) => DropdownMenuItem(value: u, child: Text(u.label))).toList(),
                          onChanged: (u) {
                            if (u != null) setDialogState(() => weightUnit = u);
                          },
                        );
                      }),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text('Склад (автосписание)', style: TextStyle(fontSize: 12, color: AppColors.textMuted)),
                  const SizedBox(height: 4),
                  if (_inventoryItems.isEmpty)
                    Text('Нет позиций склада', style: TextStyle(fontSize: 13, color: AppColors.textMuted))
                  else
                    DropdownButton<String?>(
                      value: linkedInventoryId,
                      isExpanded: true,
                      hint: const Text('— не привязано —'),
                      items: [
                        const DropdownMenuItem<String?>(
                          value: null,
                          child: Text('— не привязано —'),
                        ),
                        ..._inventoryItems.map((inv) => DropdownMenuItem<String?>(
                              value: inv.id,
                              child: Text('${inv.name} (${inv.unit.label})'),
                            )),
                      ],
                      onChanged: (v) => setDialogState(() => linkedInventoryId = v),
                    ),
                  if (linkedInventoryId != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        'При продаже спишется: граммовка × количество',
                        style: TextStyle(fontSize: 11, color: AppColors.textMuted),
                      ),
                    ),
                  if (kSaasMode && linkedInventoryId != null)
                    Builder(builder: (_) {
                      final inv = _inventoryItems.where((i) => i.id == linkedInventoryId).firstOrNull;
                      if (inv == null || inv.expandsOnSale) return const SizedBox.shrink();
                      return Row(children: [
                        Text('Цена закупки:', style: TextStyle(fontSize: 13, color: AppColors.textMuted)),
                        Flexible(
                          child: CostPriceButton(
                            item: inv,
                            onTap: () async {
                              if (!await showCostPriceDialog(ctx, inv)) return;
                              await _reloadInventory();
                              if (ctx.mounted) setDialogState(() {});
                            },
                          ),
                        ),
                      ]);
                    }),
                ] else ...[
                  // ---- Рецепт ----
                  Builder(builder: (_) {
                    final stock = {for (final i in _inventoryItems) i.id: i};
                    final draft = MenuItem(
                      id: '',
                      categoryId: '',
                      name: '',
                      price: parseNumber(priceCtrl.text.replaceAll(',', '.')) ?? 0,
                      components: components,
                      recipePortions: recipePortions,
                    );
                    final cost = draft.costPrice(stock);
                    final fc = draft.foodCostPercent(stock);
                    final problems = recipeProblems(components, stock);
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          components.isEmpty
                              ? 'Рецепт пуст — добавьте продукты, они спишутся со склада при продаже'
                              : [
                                  '${components.length} ${pluralRu(components.length, 'продукт', 'продукта', 'продуктов')}',
                                  if (recipePortions > 1) 'на $recipePortions ${pluralRu(recipePortions, 'порцию', 'порции', 'порций')}',
                                  if (cost != null) 'себест. ${rub(cost)}',
                                  if (fc != null) 'фудкост ${fc.toStringAsFixed(0)} %',
                                ].join(' · '),
                          style: TextStyle(fontSize: 13, color: AppColors.textMuted),
                        ),
                        for (final p in problems)
                          Text(p, style: TextStyle(fontSize: 12, color: AppColors.danger)),
                        const SizedBox(height: 6),
                        OutlinedButton.icon(
                          icon: const Icon(Icons.receipt_long_outlined, size: 16),
                          label: Text(components.isEmpty ? 'Составить рецепт' : 'Открыть рецепт'),
                          onPressed: () async {
                            final r = await openRecipeEditor(
                              ctx,
                              title: nameCtrl.text.trim().isEmpty ? 'Рецепт' : 'Рецепт: ${nameCtrl.text.trim()}',
                              lines: components,
                              portions: recipePortions,
                              price: parseNumber(priceCtrl.text.replaceAll(',', '.')) ?? 0,
                            );
                            await _reloadInventory();
                            if (r == null) return;
                            setDialogState(() {
                              components
                                ..clear()
                                ..addAll(r.lines);
                              recipePortions = r.portions;
                            });
                          },
                        ),
                      ],
                    );
                  }),
                ],

                // ---- Модификаторы ----
                const SizedBox(height: 16),
                const Text('Модификаторы', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                Text('Молоко, сиропы, прожарка, соус — официант выбирает при добавлении. '
                    'Комбо и бизнес-ланч: группы «Первое», «Второе», «Напиток» с вариантами-блюдами из меню',
                    style: TextStyle(fontSize: 11, color: AppColors.textMuted)),
                ...groups.asMap().entries.map((e) => ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: Text(e.value.name, style: const TextStyle(fontSize: 13)),
                      subtitle: Text(
                        '${e.value.required ? 'обязательно' : 'по желанию'} · '
                        '${e.value.options.map((o) => o.price > 0 ? '${o.name} +${o.price.toStringAsFixed(0)}' : o.name).join(', ')}',
                        style: const TextStyle(fontSize: 12),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      onTap: () async {
                        final g = await _editModifierGroup(ctx, e.value);
                        if (g != null) setDialogState(() => groups[e.key] = g);
                      },
                      trailing: IconButton(
                        icon: const Icon(Icons.delete_outline, size: 18),
                        onPressed: () => setDialogState(() => groups.removeAt(e.key)),
                      ),
                    )),
                OutlinedButton.icon(
                  icon: const Icon(Icons.add, size: 16),
                  label: const Text('Добавить группу модификаторов'),
                  onPressed: () async {
                    final g = await _editModifierGroup(ctx, null);
                    if (g != null) setDialogState(() => groups.add(g));
                  },
                ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Отмена')),
            FilledButton(
              onPressed: () {
                // Опечатка в цене («350р», «-350») раньше молча сохраняла 0 ₽
                // или минус, а без названия правки просто пропадали.
                final price = parsePrice(priceCtrl.text);
                final weight = isComposite ? 0.0 : parsePrice(weightCtrl.text);
                setDialogState(() {
                  nameError = nameCtrl.text.trim().isEmpty ? 'Укажите название' : null;
                  priceError = price == null ? 'Только число, например 350 или 99,50' : null;
                  weightError = weight == null ? 'Только число' : null;
                });
                if (weight == null && nameError == null && price != null) return;
                if (nameError != null || price == null || weight == null) {
                  // Поля — вверху длинного окна: показать, что не так.
                  if (scroll.hasClients) scroll.jumpTo(0);
                  return;
                }
                Navigator.pop(
                  ctx,
                  _ItemDialogResult(
                    name: nameCtrl.text.trim(),
                    price: price,
                    // У блюда с техкартой поля «Граммовка» нет, но выход
                    // порции («180 г», из переноса меню) видит гость — не теряем.
                    weight: isComposite ? (item != null && item.isComposite ? item.weight : 0) : weight,
                    weightUnit: weightUnit,
                    inventoryItemId: isComposite ? '' : (linkedInventoryId ?? ''),
                    components: isComposite ? List.from(components) : [],
                    recipePortions: isComposite ? recipePortions : 1,
                    vat: vat,
                    fiscalSubject: fiscalSubject,
                    description: descCtrl.text.trim(),
                    tobacco: tobacco,
                    modifierGroups: List.from(groups),
                    staffBonus: (parseNumber(bonusCtrl.text.replaceAll(',', '.')) ?? 0).clamp(0, 100000).toDouble(),
                    byWeight: byWeight,
                    hourly: hourly,
                  ));
              },
              child: const Text('Сохранить'),
            ),
          ],
        ),
      ),
    );
    if (result == null || result.name.isEmpty) return;
    if (item == null) {
      await _fs.addMenuItem(MenuItem(
        id: '',
        categoryId: categoryId!,
        name: result.name,
        price: result.price,
        weight: result.weight,
        weightUnit: result.weightUnit,
        inventoryItemId: result.inventoryItemId,
        components: result.components,
        recipePortions: result.recipePortions,
        vat: result.vat,
        fiscalSubject: result.fiscalSubject,
        description: result.description,
        tobacco: result.tobacco,
        modifierGroups: result.modifierGroups,
        staffBonus: result.staffBonus,
        byWeight: result.byWeight,
        hourly: result.hourly,
      ));
    } else {
      await _fs.updateMenuItem(item.copyWith(
        name: result.name,
        price: result.price,
        weight: result.weight,
        weightUnit: result.weightUnit,
        inventoryItemId: result.inventoryItemId,
        components: result.components,
        recipePortions: result.recipePortions,
        vat: result.vat,
        fiscalSubject: result.fiscalSubject,
        description: result.description,
        tobacco: result.tobacco,
        modifierGroups: result.modifierGroups,
        staffBonus: result.staffBonus,
        byWeight: result.byWeight,
        hourly: result.hourly,
      ));
    }
  }

  /// Группа модификаторов: название, обязательность, сколько можно выбрать
  /// и варианты с доплатой и (по желанию) списанием со склада.
  Future<ModifierGroup?> _editModifierGroup(BuildContext ctx, ModifierGroup? group) {
    final nameCtrl = TextEditingController(text: group?.name ?? '');
    var required = group?.required ?? false;
    var multi = group != null && !group.single;
    final maxCtrl = TextEditingController(text: (group != null && group.max > 1) ? '${group.max}' : '');
    final options = List<ModifierOption>.from(group?.options ?? const []);
    return showDialog<ModifierGroup>(
      context: ctx,
      builder: (ctx2) => StatefulBuilder(
        builder: (ctx2, setSt) => AlertDialog(
          title: Text(group == null ? 'Группа модификаторов' : 'Изменить группу'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(
                  controller: nameCtrl,
                  decoration: const InputDecoration(labelText: 'Название', hintText: 'Молоко, Сироп, Прожарка'),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  value: required,
                  onChanged: (v) => setSt(() => required = v),
                  title: const Text('Обязательный выбор'),
                  subtitle: const Text('Без него позицию не добавить', style: TextStyle(fontSize: 11)),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  value: multi,
                  onChanged: (v) => setSt(() => multi = v),
                  title: const Text('Можно выбрать несколько'),
                ),
                if (multi)
                  TextField(
                    controller: maxCtrl,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(labelText: 'Не больше (пусто — без ограничения)'),
                  ),
                const SizedBox(height: 10),
                Text('Варианты', style: TextStyle(fontSize: 12, color: AppColors.textMuted)),
                ...options.asMap().entries.map((e) => ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: Text(e.value.name, style: const TextStyle(fontSize: 13)),
                      subtitle: Text(
                        [
                          e.value.price > 0 ? '+${e.value.price.toStringAsFixed(0)} ₽' : 'бесплатно',
                          if (e.value.hasInventoryLink) 'склад: ${e.value.weightUnit.formatWithLabel(e.value.weight)}',
                        ].join(' · '),
                        style: const TextStyle(fontSize: 12),
                      ),
                      onTap: () async {
                        final o = await _editModifierOption(ctx2, e.value);
                        if (o != null) setSt(() => options[e.key] = o);
                      },
                      trailing: IconButton(
                        icon: const Icon(Icons.delete_outline, size: 18),
                        onPressed: () => setSt(() => options.removeAt(e.key)),
                      ),
                    )),
                OutlinedButton.icon(
                  icon: const Icon(Icons.add, size: 16),
                  label: const Text('Добавить вариант'),
                  onPressed: () async {
                    final o = await _editModifierOption(ctx2, null);
                    if (o != null) setSt(() => options.add(o));
                  },
                ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx2), child: const Text('Отмена')),
            FilledButton(
              onPressed: () {
                final name = nameCtrl.text.trim();
                if (name.isEmpty || options.isEmpty) return;
                final max = multi ? (int.tryParse(maxCtrl.text.trim()) ?? 0) : 1;
                Navigator.pop(
                    ctx2, ModifierGroup(name: name, min: required ? 1 : 0, max: max < 0 ? 0 : max, options: options));
              },
              child: const Text('Готово'),
            ),
          ],
        ),
      ),
    );
  }

  /// Вариант модификатора: название, доплата, списание со склада.
  Future<ModifierOption?> _editModifierOption(BuildContext ctx, ModifierOption? option) async {
    // Блюда меню — для вариантов комбо («Первое: Борщ»).
    final dishes = await _fs.menuItemsStream().first.catchError((Object _) => <MenuItem>[]);
    dishes.sort((a, b) => a.name.compareTo(b.name));
    String? dishId = (option?.menuItemId.isNotEmpty == true) ? option!.menuItemId : null;
    if (dishId != null && !dishes.any((d) => d.id == dishId)) dishId = null;
    if (!ctx.mounted) return null;
    final nameCtrl = TextEditingController(text: option?.name ?? '');
    final priceCtrl = TextEditingController(text: (option != null && option.price > 0) ? numText(option.price) : '');
    final weightCtrl =
        TextEditingController(text: (option != null && option.weight > 0) ? option.weightUnit.format(option.weight) : '');
    String? invId = (option?.inventoryItemId.isNotEmpty == true) ? option!.inventoryItemId : null;
    var unit = option?.weightUnit ?? InventoryUnit.g;
    String? priceError, weightError;
    return showDialog<ModifierOption>(
      context: ctx,
      builder: (ctx2) => StatefulBuilder(
        builder: (ctx2, setSt) => AlertDialog(
          title: const Text('Вариант'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: nameCtrl,
                  decoration: const InputDecoration(labelText: 'Название', hintText: 'Кокосовое молоко'),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: priceCtrl,
                  keyboardType: TextInputType.number,
                  decoration: InputDecoration(labelText: 'Доплата, ₽ (пусто — бесплатно)', errorText: priceError),
                ),
                const SizedBox(height: 8),
                if (dishes.isNotEmpty)
                  DropdownButton<String?>(
                    value: dishId,
                    isExpanded: true,
                    hint: const Text('Блюдо из меню — для комбо (необязательно)'),
                    items: [
                      const DropdownMenuItem<String?>(value: null, child: Text('Не блюдо меню')),
                      ...dishes.map((d) => DropdownMenuItem<String?>(
                          value: d.id, child: Text(d.name, overflow: TextOverflow.ellipsis))),
                    ],
                    onChanged: (v) => setSt(() {
                      dishId = v;
                      if (v != null && nameCtrl.text.trim().isEmpty) {
                        nameCtrl.text = dishes.firstWhere((d) => d.id == v).name;
                      }
                    }),
                  ),
                if (dishId != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Text('Со склада спишется техкарта этого блюда',
                        style: TextStyle(fontSize: 12, color: AppColors.textMuted)),
                  ),
                if (_inventoryItems.isNotEmpty && dishId == null)
                  DropdownButton<String?>(
                    value: invId,
                    isExpanded: true,
                    hint: const Text('Склад — не списывать'),
                    items: [
                      const DropdownMenuItem<String?>(value: null, child: Text('Склад — не списывать')),
                      ..._inventoryItems.map((inv) =>
                          DropdownMenuItem<String?>(value: inv.id, child: Text('${inv.name} (${inv.unit.label})'))),
                    ],
                    onChanged: (v) => setSt(() {
                      invId = v;
                      if (v != null) unit = _inventoryItems.firstWhere((i) => i.id == v).unit;
                    }),
                  ),
                if (invId != null && dishId == null)
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: weightCtrl,
                          keyboardType: const TextInputType.numberWithOptions(decimal: true),
                          decoration: InputDecoration(labelText: 'Сколько списать', errorText: weightError),
                        ),
                      ),
                      const SizedBox(width: 12),
                      DropdownButton<InventoryUnit>(
                        value: unit,
                        items: InventoryUnit.values.map((u) => DropdownMenuItem(value: u, child: Text(u.label))).toList(),
                        onChanged: (u) {
                          if (u != null) setSt(() => unit = u);
                        },
                      ),
                    ],
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx2), child: const Text('Отмена')),
            FilledButton(
              onPressed: () {
                final name = nameCtrl.text.trim();
                if (name.isEmpty) return;
                final price = parsePrice(priceCtrl.text);
                // Поле «Сколько списать» видно только у варианта с продуктом склада.
                final w = dishId == null && invId != null ? parsePrice(weightCtrl.text) : 0.0;
                if (price == null || w == null) {
                  setSt(() {
                    priceError = price == null ? 'Только число' : null;
                    weightError = w == null ? 'Только число' : null;
                  });
                  return;
                }
                Navigator.pop(
                    ctx2,
                    ModifierOption(
                      name: name,
                      price: price,
                      inventoryItemId: dishId == null && invId != null && w > 0 ? invId! : '',
                      weight: dishId == null && invId != null && w > 0 ? w : 0,
                      weightUnit: unit,
                      menuItemId: dishId ?? '',
                    ));
              },
              child: const Text('Готово'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _confirmDelete(
    BuildContext context, {
    required String title,
    required String message,
    required VoidCallback onConfirm,
  }) async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text(title),
        content: Text(message),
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
    if (confirm == true) onConfirm();
  }

  Future<String?> _promptText(BuildContext context, String title, String label, {String? initial}) {
    final ctrl = TextEditingController(text: initial ?? '');
    return showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text(title),
        content: TextField(controller: ctrl, decoration: InputDecoration(labelText: label), autofocus: true),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Отмена')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
              child: Text(initial == null ? 'Создать' : 'Сохранить')),
        ],
      ),
    );
  }
}

/// Результат диалога создания/редактирования позиции меню.
class _ItemDialogResult {
  final String name;
  final double price;
  final double weight;
  final InventoryUnit weightUnit;
  final String inventoryItemId;
  final List<MenuItemComponent> components;
  final int recipePortions;
  final String vat;
  final String fiscalSubject;
  final String description;
  final bool tobacco;
  final List<ModifierGroup> modifierGroups;
  final double staffBonus;
  final bool byWeight;
  final bool hourly;

  _ItemDialogResult({
    required this.name,
    required this.price,
    required this.weight,
    required this.weightUnit,
    this.inventoryItemId = '',
    this.components = const [],
    this.recipePortions = 1,
    this.vat = '',
    this.fiscalSubject = 'commodity',
    this.description = '',
    this.tobacco = false,
    this.modifierGroups = const [],
    this.staffBonus = 0,
    this.byWeight = false,
    this.hourly = false,
  });
}

/// Круглая миниатюра фото с кликабельным оверлеем-камерой поверх — тап
/// открывает выбор источника (галерея/камера) и загружает новое фото.
class _EditableThumb extends StatelessWidget {
  final String imageUrl;
  final bool uploading;
  final IconData icon;
  final VoidCallback onTap;

  const _EditableThumb({
    required this.imageUrl,
    required this.uploading,
    required this.icon,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    // Отдельный узел доступности: иначе нажатие миниатюры сливалось с
    // нажатием всей строки, и для экранного диктора (TalkBack) двойной тап
    // по категории открывал выбор фото вместо списка позиций.
    return Semantics(
      container: true,
      button: true,
      label: 'Изменить фото',
      child: InkWell(
      borderRadius: BorderRadius.circular(24),
      onTap: uploading ? null : onTap,
      child: SizedBox(
        width: 44,
        height: 44,
        child: Stack(
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: SizedBox(
                width: 44,
                height: 44,
                child: imageUrl.isEmpty
                    ? Container(
                        color: AppColors.isLight ? AppColors.surface : AppColors.surfaceElevated,
                        child: Icon(icon, size: 20, color: AppColors.textMuted),
                      )
                    : CachedNetworkImage(
                        imageUrl: imageUrl,
                        fit: BoxFit.cover,
                        memCacheWidth: (MediaQuery.of(context).devicePixelRatio * 44).round(),
                        useOldImageOnUrlChange: true,
                        fadeInDuration: Duration.zero,
                        fadeOutDuration: Duration.zero,
                        errorWidget: (_, __, ___) => Container(
                          color: AppColors.surfaceElevated,
                          child: Icon(icon, size: 20, color: AppColors.textMuted),
                        ),
                      ),
              ),
            ),
            if (uploading)
              Container(
                color: Colors.black38,
                child: const Center(
                  child: SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                  ),
                ),
              )
            else
              Positioned(
                right: -2,
                bottom: -2,
                child: Container(
                  padding: const EdgeInsets.all(2),
                  decoration: const BoxDecoration(color: Colors.black, shape: BoxShape.circle),
                  child: const Icon(Icons.camera_alt, size: 10, color: Colors.white),
                ),
              ),
          ],
        ),
      ),
      ),
    );
  }
}