import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:cloud_firestore/cloud_firestore.dart';

import '../../models/menu_models.dart';
import '../../models/table_model.dart';
import '../../services/app_scope.dart';
import '../../services/firestore_service.dart';
import '../../theme/app_colors.dart';
import '../../utils/human_error.dart';
import '../../utils/hourly.dart';
import '../../utils/money.dart';
import '../../utils/sale_kind.dart';

/// Почасовая оплата (SaaS): кабинки, караоке, бильярд, переговорная.
/// Цена часа — у каждой позиции; запас минут — на всё заведение. Позиции
/// живут в меню (раздел «Почасовые услуги»), отсюда их удобно завести и
/// поменять цену, не ища в меню.
class HourlySettingsScreen extends StatefulWidget {
  const HourlySettingsScreen({super.key});

  @override
  State<HourlySettingsScreen> createState() => _HourlySettingsScreenState();
}

class _HourlySettingsScreenState extends State<HourlySettingsScreen> {
  final _fs = FirestoreService();
  int _grace = HourlySettings.graceMin;

  Stream<List<MenuItem>> get _items => AppScope.col('menuItems')
      .where('hourly', isEqualTo: true)
      .snapshots()
      .map((s) => s.docs.map(MenuItem.fromDoc).toList()..sort((a, b) => a.name.compareTo(b.name)));

  Stream<List<TableModel>> get _tables => AppScope.col('tables').snapshots().map((s) => s.docs
      .map(TableModel.fromDoc)
      .where((t) => !t.isTakeaway)
      .toList()
    ..sort((a, b) => _natural(a.name, b.name)));

  static int _natural(String a, String b) {
    final re = RegExp(r'\d+');
    final na = int.tryParse(re.firstMatch(a)?.group(0) ?? '');
    final nb = int.tryParse(re.firstMatch(b)?.group(0) ?? '');
    final pa = a.replaceAll(re, '');
    final pb = b.replaceAll(re, '');
    final c = pa.compareTo(pb);
    if (c != 0 || na == null || nb == null) return c != 0 ? c : a.compareTo(b);
    return na.compareTo(nb);
  }

  Future<void> _editCabin(TableModel t) async {
    final res = await showDialog<double>(
      context: context,
      builder: (_) => _CabinDialog(table: t),
    );
    if (res == null) return;
    try {
      await AppScope.col('tables').doc(t.id).update({'hourlyPrice': res > 0 ? res : FieldValue.delete()});
      _toast(res > 0
          ? '«${t.name}» — кабинка, ${rub(res)} в час. Новые счета на ней считают время сами'
          : '«${t.name}» — обычный стол, время не платное');
    } catch (e) {
      _toast('Не сохранилось: ${humanError(e, lower: true)}');
    }
  }

  void _toast(String t) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(t)));

  Future<void> _setGrace(int v) async {
    setState(() => _grace = v);
    try {
      await HourlySettings.save(graceMin: v);
    } catch (e) {
      _toast('Не сохранилось: ${humanError(e, lower: true)}');
    }
  }

  /// Раздел меню для почасовых позиций: «Почасовые услуги» (вид «Услуги»).
  Future<String> _categoryId() async {
    final snap = await AppScope.col('menuCategories').get();
    for (final d in snap.docs) {
      final m = d.data();
      if ((m['name'] ?? '').toString().trim().toLowerCase() == 'почасовые услуги') return d.id;
    }
    final id = await _fs.addCategory('Почасовые услуги');
    await _fs.setCategoryKind(id, SaleKind.service);
    return id;
  }

  Future<void> _edit({MenuItem? item}) async {
    final res = await showDialog<({String name, double price})>(
      context: context,
      builder: (_) => _ItemDialog(item: item),
    );
    if (res == null) return;
    try {
      if (item == null) {
        await _fs.addMenuItem(MenuItem(
          id: '',
          categoryId: await _categoryId(),
          name: res.name,
          price: res.price,
          weight: 0,
          fiscalSubject: 'service',
          hourly: true,
        ));
        _toast('«${res.name}» добавлена — ищите её в меню кассы');
      } else {
        await _fs.updateMenuItem(item.copyWith(name: res.name, price: res.price));
        _toast('Сохранено. Новая цена — для новых счетов; идущие часы считаются по старой');
      }
    } catch (e) {
      _toast('Не сохранилось: ${humanError(e, lower: true)}');
    }
  }

  Future<void> _remove(MenuItem item) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Убрать почасовую оплату у «${item.name}»?'),
        content: const Text('Позиция останется в меню как обычная — с той же ценой, без счёта по часам. '
            'Идущие кабинки досчитаются как есть.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Отмена')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Убрать')),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await AppScope.col('menuItems').doc(item.id).update({'hourly': false});
    } catch (e) {
      _toast('Не сохранилось: ${humanError(e, lower: true)}');
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Почасовая оплата')),
      floatingActionButton: FloatingActionButton.extended(
        key: const Key('hourly-add'),
        onPressed: () => _edit(),
        icon: const Icon(Icons.add),
        label: const Text('Позиция меню по часам'),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 96),
        children: [
          Text(
            'Первый час — сразу, когда начинается следующий, касса сама добавляет ещё час. '
            'Гости ушли — нажмите на строку времени в счёте → «Остановить время».',
            style: TextStyle(color: AppColors.textMuted, height: 1.35),
          ),
          const SizedBox(height: 20),
          const Text('Запас до следующего часа', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
          const SizedBox(height: 4),
          Text('Гости задержались на пару минут — следующий час ещё не начисляется.',
              style: TextStyle(color: AppColors.textMuted, fontSize: 13)),
          const SizedBox(height: 10),
          Wrap(spacing: 8, runSpacing: 8, children: [
            for (final g in HourlySettings.graceChoices)
              ChoiceChip(
                key: Key('hourly-grace-$g'),
                label: Text(g == 0 ? 'Без запаса' : '$g мин'),
                selected: _grace == g,
                onSelected: (_) => _setGrace(g),
              ),
          ]),
          const SizedBox(height: 24),
          const Text('Кабинки — столы с оплатой по часам', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
          const SizedBox(height: 4),
          Text('Обычный стол — время бесплатное. Кабинка — время платное: открыли счёт, и строка «Время» '
              'с ценой часа уже в нём. Нажмите на стол, чтобы сделать его кабинкой или вернуть обычным.',
              style: TextStyle(color: AppColors.textMuted, fontSize: 13)),
          const SizedBox(height: 10),
          StreamBuilder<List<TableModel>>(
            stream: _tables,
            builder: (context, snap) {
              if (snap.hasError) {
                return Text('Не удалось загрузить столы: ${humanError(snap.error!, lower: true)}',
                    style: TextStyle(color: AppColors.danger));
              }
              if (!snap.hasData) {
                return const Padding(padding: EdgeInsets.all(24), child: Center(child: CircularProgressIndicator()));
              }
              final tables = snap.data!;
              if (tables.isEmpty) {
                return Text('Столов пока нет — добавьте их в «Схеме зала».', style: TextStyle(color: AppColors.textMuted));
              }
              final cabins = tables.where((t) => t.isCabin).toList();
              final plain = tables.where((t) => !t.isCabin).toList();
              Widget tile(TableModel t) => Material(
                    key: Key('cabin-${t.id}'),
                    color: t.isCabin ? AppColors.selection : AppColors.surface,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                      side: BorderSide(color: t.isCabin ? AppColors.brass : AppColors.border),
                    ),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(12),
                      onTap: () => _editCabin(t),
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(minHeight: 56, minWidth: 128),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(mainAxisSize: MainAxisSize.min, children: [
                                if (t.isCabin) ...[
                                  Icon(Icons.schedule, size: 16, color: AppColors.brass),
                                  const SizedBox(width: 6),
                                ],
                                Flexible(
                                  child: Text(t.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(fontWeight: FontWeight.w600)),
                                ),
                              ]),
                              Text(t.isCabin ? '${rub(t.hourlyPrice)} в час' : 'обычный стол',
                                  style: TextStyle(
                                      fontSize: 12,
                                      color: t.isCabin ? AppColors.brass : AppColors.textMuted,
                                      fontWeight: t.isCabin ? FontWeight.w600 : FontWeight.w400)),
                            ],
                          ),
                        ),
                      ),
                    ),
                  );
              return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                if (cabins.isNotEmpty) ...[
                  Text('Кабинки · ${cabins.length}', style: TextStyle(color: AppColors.brass, fontWeight: FontWeight.w700)),
                  const SizedBox(height: 8),
                  Wrap(spacing: 8, runSpacing: 8, children: [for (final t in cabins) tile(t)]),
                  const SizedBox(height: 14),
                ],
                if (plain.isNotEmpty) ...[
                  Text('Обычные столы · ${plain.length}',
                      style: TextStyle(color: AppColors.textMuted, fontWeight: FontWeight.w700)),
                  const SizedBox(height: 8),
                  Wrap(spacing: 8, runSpacing: 8, children: [for (final t in plain) tile(t)]),
                ],
              ]);
            },
          ),
          const SizedBox(height: 28),
          const Text('Почасовые позиции меню', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
          const SizedBox(height: 4),
          Text('Если по часам платят не за стол, а за услугу — караоке, бильярд, приставка. Добавляется в счёт из меню.',
              style: TextStyle(color: AppColors.textMuted, fontSize: 13)),
          const SizedBox(height: 8),
          StreamBuilder<List<MenuItem>>(
            stream: _items,
            builder: (context, snap) {
              if (snap.hasError) {
                return Text('Не удалось загрузить позиции: ${humanError(snap.error!, lower: true)}',
                    style: TextStyle(color: AppColors.danger));
              }
              if (!snap.hasData) {
                return const Padding(padding: EdgeInsets.all(24), child: Center(child: CircularProgressIndicator()));
              }
              final items = snap.data!;
              if (items.isEmpty) {
                return Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: AppColors.surface,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: AppColors.border),
                  ),
                  child: Text('Пока нет. Нажмите «Позиция меню по часам» — например, «Караоке» за 1 000 ₽ в час.',
                      style: TextStyle(color: AppColors.textMuted)),
                );
              }
              return Column(children: [
                for (final i in items)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: Material(
                      color: AppColors.surface,
                      clipBehavior: Clip.antiAlias,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                        side: BorderSide(color: AppColors.border),
                      ),
                      child: InkWell(
                        onTap: () => _edit(item: i),
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(16, 12, 4, 12),
                          child: Row(children: [
                            Icon(Icons.schedule, color: AppColors.brass),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                Text(i.name,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
                                const SizedBox(height: 2),
                                Text('${rub(i.price)} в час',
                                    style: TextStyle(color: AppColors.brass, fontWeight: FontWeight.w600)),
                              ]),
                            ),
                            IconButton(
                              tooltip: 'Изменить',
                              icon: const Icon(Icons.edit_outlined),
                              onPressed: () => _edit(item: i),
                            ),
                            IconButton(
                              tooltip: 'Убрать почасовую оплату',
                              icon: const Icon(Icons.close),
                              onPressed: () => _remove(i),
                            ),
                          ]),
                        ),
                      ),
                    ),
                  ),
              ]);
            },
          ),
        ],
      ),
    );
  }
}

class _ItemDialog extends StatefulWidget {
  final MenuItem? item;
  const _ItemDialog({this.item});
  @override
  State<_ItemDialog> createState() => _ItemDialogState();
}

class _ItemDialogState extends State<_ItemDialog> {
  late final _name = TextEditingController(text: widget.item?.name ?? '');
  late final _price =
      TextEditingController(text: widget.item == null ? '' : widget.item!.price.toStringAsFixed(widget.item!.price % 1 == 0 ? 0 : 2));
  String _error = '';

  @override
  void dispose() {
    _name.dispose();
    _price.dispose();
    super.dispose();
  }

  void _ok() {
    final name = _name.text.trim();
    final price = double.tryParse(_price.text.trim().replaceAll(',', '.').replaceAll(' ', '')) ?? 0;
    if (name.isEmpty) return setState(() => _error = 'Впишите название');
    if (price <= 0 || price > 1000000) return setState(() => _error = 'Цена часа — больше нуля');
    Navigator.pop(context, (name: name, price: double.parse(price.toStringAsFixed(2))));
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        scrollable: true,
        title: Text(widget.item == null ? 'Почасовая позиция' : 'Изменить'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          TextField(
            key: const Key('hourly-name'),
            controller: _name,
            autofocus: widget.item == null,
            maxLength: 60,
            textCapitalization: TextCapitalization.sentences,
            decoration: const InputDecoration(labelText: 'Название', hintText: 'Кабинка, Караоке, Бильярд', counterText: ''),
          ),
          const SizedBox(height: 8),
          TextField(
            key: const Key('hourly-price'),
            controller: _price,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.,\s]'))],
            decoration: const InputDecoration(labelText: 'Цена за 1 час, ₽', suffixText: '₽/час'),
            onSubmitted: (_) => _ok(),
          ),
          if (_error.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(_error, style: TextStyle(color: AppColors.danger)),
            ),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Отмена')),
          FilledButton(key: const Key('hourly-save'), onPressed: _ok, child: const Text('Сохранить')),
        ],
      );
}

class _CabinDialog extends StatefulWidget {
  final TableModel table;
  const _CabinDialog({required this.table});
  @override
  State<_CabinDialog> createState() => _CabinDialogState();
}

class _CabinDialogState extends State<_CabinDialog> {
  late bool _cabin = widget.table.isCabin;
  late final _price = TextEditingController(
      text: widget.table.isCabin ? widget.table.hourlyPrice.toStringAsFixed(widget.table.hourlyPrice % 1 == 0 ? 0 : 2) : '');
  String _error = '';

  @override
  void dispose() {
    _price.dispose();
    super.dispose();
  }

  void _ok() {
    if (!_cabin) return Navigator.pop(context, 0.0);
    final p = double.tryParse(_price.text.trim().replaceAll(',', '.').replaceAll(' ', '')) ?? 0;
    if (p <= 0 || p > 1000000) return setState(() => _error = 'Впишите цену часа');
    Navigator.pop(context, double.parse(p.toStringAsFixed(2)));
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        scrollable: true,
        title: Text(widget.table.name),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          SegmentedButton<bool>(
            key: const Key('cabin-kind'),
            segments: const [
              ButtonSegment(value: false, label: Text('Обычный стол'), icon: Icon(Icons.table_restaurant_outlined)),
              ButtonSegment(value: true, label: Text('Кабинка'), icon: Icon(Icons.schedule)),
            ],
            selected: {_cabin},
            onSelectionChanged: (v) => setState(() {
              _cabin = v.first;
              _error = '';
            }),
          ),
          const SizedBox(height: 12),
          if (_cabin) ...[
            TextField(
              key: const Key('cabin-price'),
              controller: _price,
              autofocus: true,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.,\s]'))],
              decoration: const InputDecoration(labelText: 'Цена за 1 час, ₽', suffixText: '₽/час'),
              onSubmitted: (_) => _ok(),
            ),
            const SizedBox(height: 6),
            Text('Новые счета на этом столе сами начнут считать время. Открытые — кнопкой «Начать» в счёте.',
                style: TextStyle(color: AppColors.textMuted, fontSize: 12)),
          ] else
            Text('Время за этим столом бесплатное.', style: TextStyle(color: AppColors.textMuted)),
          if (_error.isNotEmpty)
            Padding(padding: const EdgeInsets.only(top: 8), child: Text(_error, style: TextStyle(color: AppColors.danger))),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Отмена')),
          FilledButton(key: const Key('cabin-save'), onPressed: _ok, child: const Text('Сохранить')),
        ],
      );
}
