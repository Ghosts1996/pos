import '../../theme/app_colors.dart';
import '../../build_info.dart';
import 'package:flutter/material.dart';
import 'package:cached_network_image/cached_network_image.dart';
import '../../models/inventory_models.dart';
import '../../models/menu_models.dart';
import 'category_hours_screen.dart';
import 'category_order_screen.dart';
import '../../utils/sale_kind.dart';
import '../../utils/menu_tree.dart';
import '../../services/firestore_service.dart';
import '../../services/storage_service.dart';
import '../../utils/table_label.dart';
import '../../utils/human_error.dart';
import '../../utils/money.dart';
import '../../utils/promo_policy.dart';
import '../../utils/adaptive.dart';
import '../../widgets/menu_photo.dart';
import 'menu_item_editor.dart';
import '../../widgets/data_wait.dart';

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
      _inventoryItems = items.where((i) => i.active && !i.ware).toList()..sort((a, b) => a.name.compareTo(b.name));
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Меню'),
        actions: [
          IconButton(
            key: const Key('menu-order'),
            icon: const Icon(Icons.swap_vert),
            tooltip: 'Порядок разделов',
            onPressed: () => _order(),
          ),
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
            if (!catSnap.hasData) return DataWait(catSnap.error);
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

  /// Поменять разделы (или подкатегории [parent]) местами.
  Future<void> _order([MenuCategory? parent]) async {
    final all = await _fs.categoriesStream().first;
    if (!mounted) return;
    await Navigator.push<void>(context, MaterialPageRoute(builder: (_) => CategoryOrderScreen(categories: all, parent: parent)));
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
        if (cat.serve != null) 'подают ${cat.serve!.label}',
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
            onSelected: (a) => switch (a) {
              'order' => _order(cat),
              'hours' => Navigator.push<void>(
                  context, MaterialPageRoute(builder: (_) => CategoryHoursScreen(category: cat, parent: sub ? tree.topOf(cat) : null))),
              _ => _categoryAction(context, a, cat, tree, total),
            },
            itemBuilder: (_) => [
              const PopupMenuItem(value: 'rename', child: Text('Переименовать')),
              if (!sub) const PopupMenuItem(value: 'addSub', child: Text('Добавить подкатегорию')),
              if (kSaasMode) const PopupMenuItem(value: 'hours', child: Text('Когда подают')),
              if (kids.length > 1) const PopupMenuItem(value: 'order', child: Text('Порядок подкатегорий')),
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
                    onChanged: (v) => _fs.setMenuItemAvailable(item.id, v),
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
              onTap: () => _editItem(cat, item),
            )),
        ListTile(
          key: Key('menu-add-item-${cat.id}'),
          leading: const Icon(Icons.add),
          title: Text(kids.isEmpty ? 'Добавить позицию' : 'Добавить позицию в «${cat.name}»'),
          onTap: () => _editItem(cat, null),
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
    if (sub) return tile;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
      child: Material(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(24),
        clipBehavior: Clip.antiAlias,
        child: tile,
      ),
    );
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
      return '$priceStr · техкарта: $n ${pluralRu(n, 'продукт', 'продукта', 'продуктов')} 📦';
    }
    if (item.weight > 0) {
      return '$priceStr · ${item.weightUnit.formatWithLabel(item.weight)}'
          '${item.inventoryItemId.isNotEmpty ? ' · 📦' : ''}';
    }
    return priceStr;
  }

  Future<void> _pickAndUploadCategoryImage(MenuCategory cat) async {
    final source = await pickPhotoSource(context);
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
    if (PromoPolicy.menuTobacco(item, categoryName) && !await confirmTobaccoPhoto(context)) return;
    if (!mounted) return;
    final source = await pickPhotoSource(context);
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

  Future<void> _editItem(MenuCategory cat, MenuItem? item) async {
    await Navigator.of(context).push<bool>(
      MaterialPageRoute(builder: (_) => MenuItemEditorScreen(item: item, category: cat)),
    );
    // Там могли завести продукт или исправить цену закупки.
    await _reloadInventory();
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
              borderRadius: BorderRadius.circular(14),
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