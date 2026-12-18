import '../models/menu_models.dart';

/// Разделы и подкатегории меню («Пиво» → «Светлое», «Тёмное»). Вложенность —
/// один уровень. Подкатегория без живого раздела (раздел удалили, данные
/// старой версии) показывается как обычный раздел — позиции не теряются.
class MenuTree {
  final List<MenuCategory> all;
  late final Map<String, MenuCategory> _byId = {for (final c in all) c.id: c};
  MenuTree(this.all);

  /// Раздел верхнего уровня для категории (у подкатегории — её раздел).
  bool isTop(MenuCategory c) {
    if (!c.isSub) return true;
    final p = _byId[c.parentId];
    return p == null || p.isSub || p.id == c.id;
  }

  /// Разделы верхнего уровня, в порядке списка.
  List<MenuCategory> get tops => [
        for (final c in all)
          if (isTop(c)) c
      ];

  /// Подкатегории раздела, в порядке списка.
  List<MenuCategory> childrenOf(String id) => [
        for (final c in all)
          if (c.parentId == id && !isTop(c)) c
      ];

  /// id раздела и всех его подкатегорий — для «сколько позиций» и выбора.
  Set<String> familyIds(String id) => {id, for (final c in childrenOf(id)) c.id};

  /// Название с разделом: «Пиво · Светлое».
  String fullName(MenuCategory c) {
    if (isTop(c)) return c.name;
    return '${_byId[c.parentId]!.name} · ${c.name}';
  }

  /// Раздел верхнего уровня, в котором лежит категория.
  MenuCategory topOf(MenuCategory c) => isTop(c) ? c : _byId[c.parentId]!;
}
