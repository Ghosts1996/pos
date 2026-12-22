import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import '../../models/session_model.dart';
import '../../services/app_lock.dart';
import '../../services/bar/bar_ingredients.dart';
import '../../services/bar/bar_shelf.dart';
import '../../services/bar/cocktail_engine.dart';
import '../../services/bar/cocktails.dart';
import '../../services/bar/wine_pairing.dart';
import '../../services/firestore_service.dart';
import '../../theme/app_colors.dart';
import '../../theme/app_theme.dart';
import '../../utils/human_error.dart';
import 'bar_training_tab.dart';

/// «Барная полка» (меню персонала, SaaS): бутылки на полке по фото и
/// вручную, коктейли из того, что есть, и вино к блюдам стола. Подбор —
/// на кассе, без ИИ; ИИ нужен только для распознавания фото.
class BarShelfScreen extends StatefulWidget {
  /// Для тестов: полка без базы данных.
  final List<BarItem>? debugShelf;
  final List<SessionModel>? debugChecks;
  final int initialTab;

  /// Сотрудник — чтобы сохранить итог экзамена (без него экзамен работает,
  /// но результат не пишется).
  final String? employeeId;
  final String employeeName;

  /// Вкладка «Обучение».
  static const trainingTab = 3;
  const BarShelfScreen({
    super.key,
    this.debugShelf,
    this.debugChecks,
    this.initialTab = 0,
    this.employeeId,
    this.employeeName = '',
  });

  @override
  State<BarShelfScreen> createState() => _BarShelfScreenState();
}

class _BarShelfScreenState extends State<BarShelfScreen> {
  late final Stream<List<BarItem>> _shelf$ =
      widget.debugShelf != null ? Stream.value(widget.debugShelf!) : BarShelf.watch();
  bool _busy = false;

  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: 4,
      initialIndex: widget.initialTab,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Барная полка'),
          bottom: TabBar(
            isScrollable: true,
            tabAlignment: TabAlignment.start,
            labelColor: AppColors.primary,
            indicatorColor: AppColors.primary,
            tabs: const [
              Tab(key: Key('bar-tab-shelf'), text: 'Полка'),
              Tab(key: Key('bar-tab-cocktails'), text: 'Коктейли'),
              Tab(key: Key('bar-tab-wine'), text: 'Вино к блюду'),
              Tab(key: Key('bar-tab-training'), text: 'Обучение'),
            ],
          ),
        ),
        body: StreamBuilder<List<BarItem>>(
          stream: _shelf$,
          builder: (context, snap) {
            if (snap.hasError) {
              return Center(child: Padding(padding: const EdgeInsets.all(24), child: Text(humanError(snap.error))));
            }
            if (!snap.hasData) return const Center(child: CircularProgressIndicator());
            final shelf = snap.data!;
            return TabBarView(children: [
              _ShelfTab(shelf: shelf, busy: _busy, onScan: _scan, onEdit: _edit),
              _CocktailsTab(shelf: shelf),
              _WineTab(shelf: shelf, debugChecks: widget.debugChecks),
              BarTrainingTab(shelf: shelf, employeeId: widget.employeeId, employeeName: widget.employeeName),
            ]);
          },
        ),
      ),
    );
  }

  // ── Фото полки ──────────────────────────────────────────────────────
  Future<void> _scan(ImageSource source) async {
    final picker = ImagePicker();
    List<XFile> photos;
    try {
      if (source == ImageSource.gallery) {
        photos = (await AppLock.instance
                .whileAway(() => picker.pickMultiImage(maxWidth: 2400, maxHeight: 2400, imageQuality: 92, limit: 4)))
            .take(4)
            .toList();
      } else {
        final p = await AppLock.instance
            .whileAway(() => picker.pickImage(source: source, maxWidth: 2400, maxHeight: 2400, imageQuality: 92));
        photos = p == null ? [] : [p];
      }
    } catch (e) {
      _snack(humanError(e));
      return;
    }
    if (photos.isEmpty || !mounted) return;
    setState(() => _busy = true);
    try {
      final found = await BarShelf.scan(photos);
      if (!mounted) return;
      if (found.isEmpty) {
        _snack('Бутылки не узнаны — снимите ближе, этикетками к камере, или добавьте вручную.');
        return;
      }
      final picked = await showModalBottomSheet<List<BarItem>>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        builder: (_) => _ScanReview(found: found),
      );
      if (picked == null || picked.isEmpty) return;
      final n = await BarShelf.saveAll(picked);
      _snack('На полку добавлено: $n');
    } catch (e) {
      _snack(humanError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _edit(BarItem? item, {bool homemade = false}) async {
    final res = await showDialog<BarItem>(
      context: context,
      builder: (_) => _ItemDialog(item: item, homemade: homemade),
    );
    if (res == null) return;
    try {
      await BarShelf.save(res, replacesId: item?.id);
    } catch (e) {
      _snack(humanError(e));
    }
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }
}

// ═════════════════════════════════════════════════════════════════════
// Вкладка «Полка»
// ═════════════════════════════════════════════════════════════════════
class _ShelfTab extends StatelessWidget {
  final List<BarItem> shelf;
  final bool busy;
  final Future<void> Function(ImageSource) onScan;
  final Future<void> Function(BarItem?, {bool homemade}) onEdit;
  const _ShelfTab({required this.shelf, required this.busy, required this.onScan, required this.onEdit});

  @override
  Widget build(BuildContext context) {
    final groups = <BarGroup, List<BarItem>>{};
    for (final i in shelf) {
      groups.putIfAbsent(i.homemade ? BarGroup.other : i.group, () => []).add(i);
    }
    final inStock = shelf.where((i) => i.inStock).length;
    return ListView(
      key: const Key('bar-list-shelf'),
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 96),
      children: [
        _Card(
          children: [
            Text('Сфотографируйте полку — бутылки добавятся сами', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 6),
            Text(
              'По полке касса подбирает коктейли и вино без ИИ. Закончилась бутылка — снимите переключатель, '
              'и коктейли с ней пропадут из подбора.',
              style: TextStyle(color: AppColors.textMuted, fontSize: 13),
            ),
            const SizedBox(height: 12),
            if (busy)
              const Row(children: [
                SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2)),
                SizedBox(width: 12),
                Expanded(child: Text('Читаем этикетки… это до минуты')),
              ])
            else
              Wrap(spacing: 8, runSpacing: 8, children: [
                FilledButton.icon(
                  key: const Key('bar-scan-camera'),
                  onPressed: () => onScan(ImageSource.camera),
                  icon: const Icon(Icons.photo_camera_outlined),
                  label: const Text('Снять полку'),
                ),
                OutlinedButton.icon(
                  onPressed: () => onScan(ImageSource.gallery),
                  icon: const Icon(Icons.photo_library_outlined),
                  label: const Text('Из галереи'),
                ),
                OutlinedButton.icon(
                  key: const Key('bar-add-manual'),
                  onPressed: () => onEdit(null),
                  icon: const Icon(Icons.add),
                  label: const Text('Вручную'),
                ),
                OutlinedButton.icon(
                  onPressed: () => onEdit(null, homemade: true),
                  icon: const Icon(Icons.science_outlined),
                  label: const Text('Своя заготовка'),
                ),
              ]),
          ],
        ),
        const SizedBox(height: 8),
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Text(
            shelf.isEmpty ? 'На полке пока пусто' : 'На полке: ${shelf.length} · в наличии: $inStock',
            style: AppFonts.overline,
          ),
        ),
        Text(
          'Всегда считаем, что есть: ${kBarStaples.map(barLabel).join(', ').toLowerCase()}.',
          style: TextStyle(color: AppColors.textMuted, fontSize: 12),
        ),
        for (final g in BarGroup.values)
          if (groups[g] != null) ...[
            const SizedBox(height: 18),
            Text(g == BarGroup.other ? 'Свои заготовки и другое' : g.label, style: AppFonts.overline),
            const SizedBox(height: 6),
            _Card(
              padding: EdgeInsets.zero,
              children: [
                for (final (i, item) in groups[g]!.indexed) ...[
                  if (i > 0) Divider(height: 1, color: AppColors.border),
                  _ItemRow(item: item, onTap: () => onEdit(item)),
                ],
              ],
            ),
          ],
      ],
    );
  }
}

class _ItemRow extends StatelessWidget {
  final BarItem item;
  final VoidCallback onTap;
  const _ItemRow({required this.item, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final sub = [
      item.homemade ? 'своя заготовка' : item.kindLabel,
      if (item.style.isNotEmpty) item.style,
      if (item.volumeMl != null) '${item.volumeMl} мл',
    ].join(' · ');
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 8, 10),
        child: Row(children: [
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(item.name,
                  style: TextStyle(
                    fontWeight: FontWeight.w600,
                    color: item.inStock ? AppColors.textPrimary : AppColors.textMuted,
                    decoration: item.inStock ? null : TextDecoration.lineThrough,
                  )),
              const SizedBox(height: 2),
              Text(sub, style: TextStyle(color: AppColors.textMuted, fontSize: 12)),
            ]),
          ),
          Switch(
            value: item.inStock,
            onChanged: (v) => BarShelf.setInStock(item, v),
          ),
        ]),
      ),
    );
  }
}

/// Проверка найденного на фото: галочки, вид напитка правится.
class _ScanReview extends StatefulWidget {
  final List<BarItem> found;
  const _ScanReview({required this.found});
  @override
  State<_ScanReview> createState() => _ScanReviewState();
}

class _ScanReviewState extends State<_ScanReview> {
  late final List<BarItem> _items = [...widget.found];
  late final Set<String> _on = {for (final i in widget.found) i.id};

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text('Найдено бутылок: ${_items.length}', style: Theme.of(context).textTheme.titleLarge),
        const SizedBox(height: 4),
        Text('Снимите галочку с лишнего. Нажмите на бутылку, чтобы поправить вид.',
            style: TextStyle(color: AppColors.textMuted, fontSize: 13)),
        const SizedBox(height: 8),
        Flexible(
          child: ListView(shrinkWrap: true, children: [
            for (final (n, i) in _items.indexed)
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                value: _on.contains(i.id),
                onChanged: (v) => setState(() => v == true ? _on.add(i.id) : _on.remove(i.id)),
                title: Text(i.name),
                subtitle: InkWell(
                  onTap: () async {
                    final kind = await _pickKind(context, i.kind);
                    if (kind == null) return;
                    setState(() {
                      final upd = BarItem(
                          id: BarShelf.idOf(kind, i.name),
                          name: i.name,
                          brand: i.brand,
                          kind: kind,
                          style: i.style,
                          volumeMl: i.volumeMl);
                      _on.remove(i.id);
                      _on.add(upd.id);
                      _items[n] = upd;
                    });
                  },
                  child: Text(
                    '${i.kind.isEmpty ? 'Вид не узнан — нажмите, чтобы выбрать' : i.kindLabel}${i.style.isEmpty ? '' : ' · ${i.style}'}',
                    style: TextStyle(color: i.kind.isEmpty ? AppColors.warning : AppColors.primary, fontSize: 12),
                  ),
                ),
              ),
          ]),
        ),
        const SizedBox(height: 8),
        FilledButton(
          onPressed:
              _on.isEmpty ? null : () => Navigator.pop(context, _items.where((i) => _on.contains(i.id)).toList()),
          child: Text('Сохранить на полку: ${_on.length}'),
        ),
      ]),
    );
  }
}

/// Выбор вида напитка: группы справочника.
Future<String?> _pickKind(BuildContext context, String current) {
  return showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (ctx) => DraggableScrollableSheet(
      expand: false,
      initialChildSize: .8,
      builder: (ctx, ctl) => ListView(controller: ctl, padding: const EdgeInsets.fromLTRB(16, 12, 16, 24), children: [
        Text('Что это?', style: Theme.of(ctx).textTheme.titleLarge),
        for (final g in BarGroup.values) ...[
          const SizedBox(height: 12),
          Text(g.label, style: AppFonts.overline),
          Wrap(spacing: 6, runSpacing: 6, children: [
            for (final i in kBarIngredients.where((x) => x.group == g && x.key != 'other'))
              ChoiceChip(
                label: Text(i.label),
                selected: i.key == current,
                onSelected: (_) => Navigator.pop(ctx, i.key),
              ),
          ]),
        ],
      ]),
    ),
  );
}

class _ItemDialog extends StatefulWidget {
  final BarItem? item;
  final bool homemade;
  const _ItemDialog({this.item, this.homemade = false});
  @override
  State<_ItemDialog> createState() => _ItemDialogState();
}

class _ItemDialogState extends State<_ItemDialog> {
  late final _name = TextEditingController(text: widget.item?.name ?? '');
  late final _style = TextEditingController(text: widget.item?.style ?? '');
  late final _note = TextEditingController(text: widget.item?.note ?? '');
  late String _kind = widget.item?.kind ?? '';
  late bool _homemade = widget.item?.homemade ?? widget.homemade;

  @override
  void dispose() {
    _name.dispose();
    _style.dispose();
    _note.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    return AlertDialog(
      scrollable: true,
      title: Text(item == null ? (_homemade ? 'Своя заготовка' : 'Бутылка на полку') : 'Изменить'),
      content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        TextField(
          key: const Key('bar-item-name'),
          controller: _name,
          maxLength: 80,
          textCapitalization: TextCapitalization.sentences,
          decoration: InputDecoration(
              labelText: _homemade ? 'Название (например, «Кордиал из облепихи»)' : 'Название с этикетки'),
          onChanged: (v) {
            if (_kind.isEmpty) {
              final k = kindOfName(v);
              if (k.isNotEmpty) setState(() => _kind = k);
            }
          },
        ),
        OutlinedButton(
          onPressed: () async {
            final k = await _pickKind(context, _kind);
            if (k != null) setState(() => _kind = k);
          },
          child: Text(_kind.isEmpty ? 'Выбрать, что это' : barLabel(_kind)),
        ),
        const SizedBox(height: 8),
        TextField(
            controller: _style,
            maxLength: 60,
            decoration: const InputDecoration(labelText: 'Стиль, сорт, выдержка (необязательно)')),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          value: _homemade,
          onChanged: (v) => setState(() => _homemade = v),
          title: const Text('Своя заготовка бара'),
          subtitle: const Text('Инфьюз, кордиал, фреш, домашний сироп'),
        ),
        TextField(
            controller: _note,
            maxLength: 200,
            maxLines: 2,
            decoration: const InputDecoration(labelText: 'Заметка (рецепт, срок)')),
      ]),
      actions: [
        if (item != null)
          TextButton(
            onPressed: () async {
              await BarShelf.delete(item);
              if (context.mounted) Navigator.pop(context);
            },
            child: Text('Удалить', style: TextStyle(color: AppColors.danger)),
          ),
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Отмена')),
        FilledButton(
          onPressed: () {
            final name = _name.text.trim();
            if (name.length < 2) return;
            final kind = _kind.isEmpty ? kindOfName(name) : _kind;
            Navigator.pop(
              context,
              BarItem(
                id: BarShelf.idOf(kind, name),
                name: name,
                brand: item?.brand ?? '',
                kind: kind,
                style: _style.text.trim(),
                inStock: item?.inStock ?? true,
                homemade: _homemade,
                note: _note.text.trim(),
                volumeMl: item?.volumeMl,
              ),
            );
          },
          child: const Text('Сохранить'),
        ),
      ],
    );
  }
}

// ═════════════════════════════════════════════════════════════════════
// Вкладка «Коктейли»
// ═════════════════════════════════════════════════════════════════════
class _CocktailsTab extends StatefulWidget {
  final List<BarItem> shelf;
  const _CocktailsTab({required this.shelf});
  @override
  State<_CocktailsTab> createState() => _CocktailsTabState();
}

class _CocktailsTabState extends State<_CocktailsTab> with AutomaticKeepAliveClientMixin {
  final _wish = TextEditingController();
  final Set<String> _tags = {};

  /// 0 — можно сейчас, 1 — не хватает одного, 2 — весь справочник.
  int _mode = 0;

  @override
  bool get wantKeepAlive => true;

  @override
  void dispose() {
    _wish.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final have = CocktailEngine.haveFrom([for (final i in widget.shelf) (kind: i.kind, inStock: i.inStock)]);
    final wish = CocktailEngine.parseWish(_wish.text);
    final q = _norm(_wish.text);
    // По названию — из всего справочника, даже если полка пустая: бармен
    // ищет рецепт, а не только то, что можно сделать сейчас.
    final byName = q.length < 2
        ? const <CocktailMatch>[]
        : [
            for (final c in kCocktails)
              if (_norm(c.name).contains(q) || _norm(c.en).contains(q))
                CocktailMatch(c, CocktailEngine.missingFor(c, have), 0),
          ];
    final named = {for (final m in byName) m.cocktail.id};
    final list = _mode == 2
        ? CocktailEngine.match(have: have, tags: _tags, wish: wish.isEmpty ? null : wish, maxMissing: 99)
        : CocktailEngine.match(have: have, tags: _tags, wish: wish.isEmpty ? null : wish, maxMissing: _mode);
    final shown = [
      for (final m in (_mode == 1 ? list.where((m) => !m.ready) : list))
        if (!named.contains(m.cocktail.id)) m,
    ];
    return ListView(
      key: const Key('bar-list-cocktails'),
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 96),
      children: [
        TextField(
          key: const Key('bar-wish'),
          controller: _wish,
          onChanged: (_) => setState(() {}),
          decoration: InputDecoration(
            labelText: 'Что хочет гость',
            hintText: 'Например: кислое на джине, без апельсина',
            prefixIcon: const Icon(Icons.search),
            suffixIcon: _wish.text.isEmpty
                ? null
                : IconButton(icon: const Icon(Icons.close), onPressed: () => setState(_wish.clear)),
          ),
        ),
        if (!wish.isEmpty) ...[
          const SizedBox(height: 6),
          Text(
            [
              if (wish.tags.isNotEmpty) wish.tags.map((t) => kCocktailTags[t]!.toLowerCase()).join(', '),
              if (wish.want.isNotEmpty) 'с: ${wish.want.map(barLabel).join(', ').toLowerCase()}',
              if (wish.avoid.isNotEmpty) 'без: ${wish.avoid.map(barLabel).join(', ').toLowerCase()}',
            ].join(' · '),
            style: TextStyle(color: AppColors.textMuted, fontSize: 12),
          ),
        ],
        const SizedBox(height: 12),
        Wrap(spacing: 6, runSpacing: 6, children: [
          for (final e in kCocktailTags.entries)
            FilterChip(
              label: Text(e.value),
              selected: _tags.contains(e.key),
              onSelected: (v) => setState(() => v ? _tags.add(e.key) : _tags.remove(e.key)),
            ),
        ]),
        const SizedBox(height: 12),
        SegmentedButton<int>(
          showSelectedIcon: false,
          segments: const [
            ButtonSegment(value: 0, label: Text('Можно сейчас')),
            ButtonSegment(value: 1, label: Text('Не хватает одного')),
            ButtonSegment(value: 2, label: Text('Все')),
          ],
          selected: {_mode},
          onSelectionChanged: (s) => setState(() => _mode = s.first),
        ),
        const SizedBox(height: 12),
        if (byName.isNotEmpty) ...[
          Text('По названию: ${byName.length}', style: AppFonts.overline),
          const SizedBox(height: 8),
          for (final m in byName.take(30)) _CocktailCard(match: m, have: have),
          const SizedBox(height: 8),
        ] else if (q.length >= 2 && wish.isEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              'Коктейля «${_wish.text.trim()}» нет в справочнике (${kCocktails.length} рецептов). '
              'Попробуйте название по-русски или по-английски.',
              key: const Key('bar-name-miss'),
              style: TextStyle(color: AppColors.textMuted),
            ),
          ),
        if (shown.isEmpty && byName.isEmpty && !(q.length >= 2 && wish.isEmpty))
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 32),
            child: Text(
              widget.shelf.isEmpty
                  ? 'Добавьте бутылки на вкладке «Полка» — и здесь появятся коктейли, которые можно приготовить. '
                      'Весь справочник рецептов — кнопка «Все».'
                  : 'Под эту просьбу на полке ничего нет. Уберите фильтр или посмотрите «Не хватает одного».',
              textAlign: TextAlign.center,
              style: TextStyle(color: AppColors.textMuted),
            ),
          )
        else if (shown.isNotEmpty) ...[
          Text(
              switch (_mode) {
                1 => 'Докупите одно — и можно готовить: ${shown.length}',
                2 => 'Весь справочник: ${shown.length}',
                _ => 'Можно приготовить: ${shown.length}',
              },
              style: AppFonts.overline),
          const SizedBox(height: 8),
          for (final m in shown.take(_mode == 2 ? 400 : 80)) _CocktailCard(match: m, have: have),
        ],
      ],
    );
  }

  static String _norm(String s) =>
      s.toLowerCase().replaceAll('ё', 'е').replaceAll(RegExp(r'[^a-zа-я0-9]+'), ' ').trim();
}

class _CocktailCard extends StatelessWidget {
  final CocktailMatch match;
  final Set<String> have;
  const _CocktailCard({required this.match, required this.have});

  @override
  Widget build(BuildContext context) {
    final c = match.cocktail;
    final base = c.ingredients
        .where((i) => barIngredient(i.key) != null && !kBarStaples.contains(i.key))
        .map((i) => barLabel(i.key))
        .take(4);
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Material(
        color: AppColors.surface,
        shape:
            RoundedRectangleBorder(borderRadius: BorderRadius.circular(14), side: BorderSide(color: AppColors.border)),
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: () => showModalBottomSheet<void>(
            context: context,
            isScrollControlled: true,
            useSafeArea: true,
            builder: (_) => CocktailSheet(cocktail: c, have: have),
          ),
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Expanded(child: Text(c.name, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700))),
                if (c.alcoholFree) _Pill('б/а', AppColors.success) else if (c.iba) _Pill('классика', AppColors.brass),
              ]),
              const SizedBox(height: 4),
              Text('${c.method.label} · ${c.glass.label}', style: TextStyle(color: AppColors.textMuted, fontSize: 12)),
              const SizedBox(height: 6),
              Text(base.join(' · '), style: const TextStyle(fontSize: 13)),
              if (match.missing.isNotEmpty) ...[
                const SizedBox(height: 6),
                Text('Не хватает: ${match.missing.map(barLabel).join(', ')}',
                    style: TextStyle(color: AppColors.danger, fontSize: 12)),
              ],
            ]),
          ),
        ),
      ),
    );
  }
}

/// Карточка рецепта: пропорции, метод, бокал, лёд, гарнир, фраза гостю.
class CocktailSheet extends StatelessWidget {
  final Cocktail cocktail;
  final Set<String> have;
  const CocktailSheet({super.key, required this.cocktail, required this.have});

  @override
  Widget build(BuildContext context) {
    final c = cocktail;
    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: .85,
      builder: (ctx, ctl) => ListView(controller: ctl, padding: const EdgeInsets.fromLTRB(20, 16, 20, 32), children: [
        Text(c.name, style: AppFonts.display(30)),
        Text(c.en, style: TextStyle(color: AppColors.textMuted)),
        const SizedBox(height: 12),
        Wrap(spacing: 6, runSpacing: 6, children: [
          for (final t in c.tags)
            if (kCocktailTags[t] != null) _Pill(kCocktailTags[t]!, AppColors.brass),
          if (c.iba) _Pill('классика IBA', AppColors.primary),
        ]),
        const SizedBox(height: 16),
        Text('СОСТАВ', style: AppFonts.overline),
        const SizedBox(height: 6),
        for (final i in c.ingredients)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(children: [
              Icon(
                CocktailEngine.available(i.key, have)
                    ? Icons.check_circle
                    : (i.optional ? Icons.remove_circle_outline : Icons.cancel),
                size: 18,
                color: CocktailEngine.available(i.key, have)
                    ? AppColors.success
                    : (i.optional ? AppColors.textMuted : AppColors.danger),
              ),
              const SizedBox(width: 8),
              Expanded(
                  child: Text(
                      '${barIngredient(i.key) != null ? barLabel(i.key) : i.key}${i.optional ? ' (по желанию)' : ''}')),
              Text(i.amount, style: const TextStyle(fontWeight: FontWeight.w600, fontFeatures: AppFonts.tabular)),
            ]),
          ),
        const SizedBox(height: 16),
        _Fact('Метод', '${c.method.label}. ${c.method.how}'),
        _Fact('Бокал', c.glass.label),
        _Fact('Лёд', c.ice),
        _Fact('Гарнир', c.garnish),
        if (c.tip.isNotEmpty) _Fact('Совет', c.tip),
        const SizedBox(height: 12),
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: AppColors.brass.withValues(alpha: .10),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: AppColors.brass.withValues(alpha: .35)),
          ),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('КАК ПРЕДЛОЖИТЬ ГОСТЮ', style: AppFonts.overline),
            const SizedBox(height: 6),
            Text('«${c.pitch}»', style: const TextStyle(fontStyle: FontStyle.italic, fontSize: 15)),
          ]),
        ),
      ]),
    );
  }
}

// ═════════════════════════════════════════════════════════════════════
// Вкладка «Вино к блюду»
// ═════════════════════════════════════════════════════════════════════
class _WineTab extends StatefulWidget {
  final List<BarItem> shelf;
  final List<SessionModel>? debugChecks;
  const _WineTab({required this.shelf, this.debugChecks});
  @override
  State<_WineTab> createState() => _WineTabState();
}

class _WineTabState extends State<_WineTab> with AutomaticKeepAliveClientMixin {
  late final Stream<List<SessionModel>> _checks$ =
      widget.debugChecks != null ? Stream.value(widget.debugChecks!) : FirestoreService().openChecksStream();
  String? _sessionId;
  String? _dishId;

  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final wines = [
      for (final i in widget.shelf)
        if (i.inStock && (isWineKind(i.kind) || i.kind == 'port' || i.kind == 'sherry')) (kind: i.kind, name: i.name),
    ];
    return StreamBuilder<List<SessionModel>>(
      stream: _checks$,
      builder: (context, snap) {
        final checks = (snap.data ?? const <SessionModel>[]).where((s) => s.orderItems.isNotEmpty).toList();
        final check = checks.where((s) => s.id == _sessionId).firstOrNull;
        List<DishKind> dishes;
        if (check != null) {
          dishes = WinePairing.dishesOf(check.orderItems.map((i) => i.name));
        } else {
          dishes = [
            for (final d in kDishKinds)
              if (d.id == _dishId) d
          ];
        }
        final table = check == null ? null : WinePairing.forTable(dishes, wines);
        return ListView(
          key: const Key('bar-list-wine'),
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 96),
          children: [
            if (wines.isEmpty)
              _Card(children: [
                Text('На полке нет вина', style: Theme.of(context).textTheme.titleMedium),
                const SizedBox(height: 4),
                Text(
                    'Добавьте бутылки на вкладке «Полка» — подбор покажет, какие из них подходят. '
                    'Пока подскажем, какой стиль вина искать.',
                    style: TextStyle(color: AppColors.textMuted, fontSize: 13)),
              ]),
            const SizedBox(height: 12),
            Text('ОТКРЫТЫЙ СТОЛ', style: AppFonts.overline),
            const SizedBox(height: 6),
            if (checks.isEmpty)
              Text('Открытых столов с заказом нет — выберите блюдо ниже.',
                  style: TextStyle(color: AppColors.textMuted, fontSize: 13))
            else
              Wrap(spacing: 6, runSpacing: 6, children: [
                for (final s in checks.take(40))
                  ChoiceChip(
                    label: Text(s.tableName.isEmpty ? 'Чек' : s.tableName),
                    selected: s.id == _sessionId,
                    onSelected: (v) => setState(() {
                      _sessionId = v ? s.id : null;
                      _dishId = null;
                    }),
                  ),
              ]),
            const SizedBox(height: 16),
            Text('ИЛИ БЛЮДО', style: AppFonts.overline),
            const SizedBox(height: 6),
            Wrap(spacing: 6, runSpacing: 6, children: [
              for (final d in kDishKinds)
                ChoiceChip(
                  label: Text(d.label),
                  selected: d.id == _dishId && check == null,
                  onSelected: (v) => setState(() {
                    _dishId = v ? d.id : null;
                    _sessionId = null;
                  }),
                ),
            ]),
            const SizedBox(height: 16),
            if (check != null && dishes.isEmpty)
              Text('В чеке нет блюд, к которым мы знаем сочетание. Выберите блюдо вручную.',
                  style: TextStyle(color: AppColors.textMuted)),
            if (table != null)
              _Card(children: [
                Text('ОДНО ВИНО НА ВЕСЬ СТОЛ', style: AppFonts.overline),
                const SizedBox(height: 6),
                Text(table.bottles.join(', '), style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                Text('${table.style.label} · подача: ${table.style.serve}',
                    style: TextStyle(color: AppColors.textMuted, fontSize: 12)),
              ]),
            for (final d in dishes) _PairingCard(result: WinePairing.pair(d, wines)),
          ],
        );
      },
    );
  }
}

class _PairingCard extends StatelessWidget {
  final PairingResult result;
  const _PairingCard({required this.result});

  @override
  Widget build(BuildContext context) {
    final d = result.dish;
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: _Card(children: [
        Text(d.label, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
        const SizedBox(height: 6),
        Text(d.why, style: TextStyle(color: AppColors.textMuted, fontSize: 13)),
        const SizedBox(height: 10),
        for (final p in result.picks)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 5),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Container(
                width: 22,
                height: 22,
                alignment: Alignment.center,
                margin: const EdgeInsets.only(right: 10, top: 1),
                decoration: BoxDecoration(
                    shape: BoxShape.circle, color: AppColors.brass.withValues(alpha: p.rank == 0 ? .9 : .25)),
                child: Text('${p.rank + 1}',
                    style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: p.rank == 0 ? AppColors.onAccent : AppColors.textPrimary)),
              ),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(p.style.label, style: const TextStyle(fontWeight: FontWeight.w600)),
                  Text(
                    p.bottles.isEmpty
                        ? 'нет на полке · подача ${p.style.serve}'
                        : '${p.bottles.join(', ')} · подача ${p.style.serve}',
                    style: TextStyle(color: p.bottles.isEmpty ? AppColors.textMuted : AppColors.success, fontSize: 12),
                  ),
                ]),
              ),
            ]),
          ),
        const SizedBox(height: 8),
        Text('«${d.pitch}»', style: const TextStyle(fontStyle: FontStyle.italic)),
      ]),
    );
  }
}

// ═════════════════════════════════════════════════════════════════════
class _Card extends StatelessWidget {
  final List<Widget> children;
  final EdgeInsets padding;
  const _Card({required this.children, this.padding = const EdgeInsets.all(16)});
  @override
  Widget build(BuildContext context) => Container(
        padding: padding,
        decoration: BoxDecoration(
          color: AppColors.surface,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: AppColors.border),
        ),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
      );
}

class _Pill extends StatelessWidget {
  final String text;
  final Color color;
  const _Pill(this.text, this.color);
  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(color: color.withValues(alpha: .14), borderRadius: BorderRadius.circular(999)),
        child: Text(text, style: TextStyle(color: color, fontSize: 11, fontWeight: FontWeight.w600)),
      );
}

class _Fact extends StatelessWidget {
  final String label;
  final String value;
  const _Fact(this.label, this.value);
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 5),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          SizedBox(width: 72, child: Text(label, style: TextStyle(color: AppColors.textMuted))),
          Expanded(child: Text(value)),
        ]),
      );
}
