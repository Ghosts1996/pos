import 'package:flutter/material.dart';

import '../../models/menu_models.dart';
import '../../services/firestore_service.dart';
import '../../theme/app_colors.dart';
import '../../utils/human_error.dart';
import '../../utils/menu_tree.dart';
import '../../widgets/editor_parts.dart';
import '../../widgets/save_bar.dart';

/// Порядок разделов меню: как потянули — так и на кассе, и у гостя.
/// [parent] — порядок подкатегорий внутри раздела.
class CategoryOrderScreen extends StatefulWidget {
  final List<MenuCategory> categories;
  final MenuCategory? parent;
  const CategoryOrderScreen({super.key, required this.categories, this.parent});

  @override
  State<CategoryOrderScreen> createState() => _CategoryOrderScreenState();
}

class _CategoryOrderScreenState extends State<CategoryOrderScreen> {
  late final _tree = MenuTree(widget.categories);
  late final List<MenuCategory> _list = [...(widget.parent == null ? _tree.tops : _tree.childrenOf(widget.parent!.id))];
  bool _saving = false;

  /// Все категории в новом порядке: раздел, за ним его подкатегории.
  List<MenuCategory> get _all => [
        for (final top in widget.parent == null ? _list : _tree.tops) ...[
          top,
          ...(top.id == widget.parent?.id ? _list : _tree.childrenOf(top.id)),
        ],
      ];

  Future<void> _save() async {
    setState(() => _saving = true);
    try {
      await FirestoreService.settled(FirestoreService().reorderCategories(_all));
      if (mounted) Navigator.pop(context);
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Не сохранилось: ${humanError(e, lower: true)}')));
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: Text(widget.parent == null ? 'Порядок разделов' : 'Порядок: ${widget.parent!.name}')),
        bottomNavigationBar: SaveBar(onPressed: _saving ? null : _save, saving: _saving),
        body: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 640),
            child: Column(children: [
              const EditorHint('Потяните раздел за ручку справа. Так он встанет и в меню кассы, и у гостя.', padding: EdgeInsets.fromLTRB(20, 14, 20, 6)),
              Expanded(
                child: ReorderableListView.builder(
                  padding: const EdgeInsets.fromLTRB(16, 6, 16, 24),
                  buildDefaultDragHandles: false,
                  itemCount: _list.length,
                  onReorder: (from, to) => setState(() => _list.insert(to > from ? to - 1 : to, _list.removeAt(from))),
                  itemBuilder: (context, i) => Padding(
                    key: ValueKey(_list[i].id),
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Material(
                      color: AppColors.surface,
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18), side: BorderSide(color: AppColors.border)),
                      child: Padding(
                        padding: const EdgeInsets.only(left: 16),
                        child: Row(children: [
                          SizedBox(width: 30, child: Text('${i + 1}', style: TextStyle(color: AppColors.accent, fontWeight: FontWeight.w700))),
                          Expanded(
                            child: Padding(
                              padding: const EdgeInsets.symmetric(vertical: 16),
                              child: Text(_list[i].name, style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: AppColors.textPrimary)),
                            ),
                          ),
                          ReorderableDragStartListener(
                            key: Key('drag-${_list[i].id}'),
                            index: i,
                            child: Padding(padding: const EdgeInsets.all(16), child: Icon(Icons.drag_handle, color: AppColors.textMuted)),
                          ),
                        ]),
                      ),
                    ),
                  ),
                ),
              ),
            ]),
          ),
        ),
      );
}
