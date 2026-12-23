import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import '../../models/employee.dart';
import '../../models/inventory_models.dart';
import '../../services/app_lock.dart';
import '../../services/firestore_service.dart';
import '../../services/gateway_api.dart';
import '../../services/invoice_photo_service.dart';
import '../../theme/app_colors.dart';
import '../../utils/adaptive.dart';
import '../../utils/invoice_match.dart';
import '../../widgets/expiry_field.dart';
import '../../utils/parse.dart';

/// Приход по накладной (касса, только SaaS): Админ → Склад → значок
/// документа. Снимки → сервер (ИИ заведения, без ИИ — распознавание на
/// сервере) или строки вручную (без снимка, без ИИ и без связи) → позиции
/// склада, скачок цены, срок годности → «Провести приход».
class InvoicePhotoScreen extends StatefulWidget {
  final Employee employee;
  const InvoicePhotoScreen({super.key, required this.employee});

  @override
  State<InvoicePhotoScreen> createState() => _InvoicePhotoScreenState();
}

double? _num(String s) => parseNumber(s.trim().replaceAll(' ', '').replaceAll(',', '.'));
String _fmt(double v) {
  final s = ((v * 1000).roundToDouble() / 1000).toString();
  return (s.endsWith('.0') ? s.substring(0, s.length - 2) : s).replaceAll('.', ',');
}

class _InvoicePhotoScreenState extends State<InvoicePhotoScreen> {
  final _fs = FirestoreService();
  late final Stream<List<InventoryItem>> _stock = _fs.inventoryItemsStream();
  InvoiceDoc? _doc;
  bool _busy = false;
  bool _posting = false;
  bool _dup = false;
  String? _error;

  Future<List<XFile>> _takePhotos(ImageSource source) async {
    final picker = ImagePicker();
    if (source == ImageSource.gallery) {
      final many = await AppLock.instance
          .whileAway(() => picker.pickMultiImage(maxWidth: 2400, maxHeight: 2400, imageQuality: 92, limit: 4));
      return many.take(4).toList();
    }
    final shots = <XFile>[];
    while (shots.length < 4) {
      final photo = await AppLock.instance
          .whileAway(() => picker.pickImage(source: source, maxWidth: 2400, maxHeight: 2400, imageQuality: 92));
      if (photo == null) break;
      shots.add(photo);
      if (shots.length >= 4 || !mounted) break;
      final more = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text('Страниц: ${shots.length}'),
          content: const Text('Накладная на нескольких листах — снимите следующую страницу. Все страницы читаются вместе.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Ещё страница')),
            FilledButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Распознать')),
          ],
        ),
      );
      if (more != true) break;
    }
    return shots;
  }

  Future<void> _scan(ImageSource source, List<InventoryItem> items) async {
    final photos = await _takePhotos(source);
    if (photos.isEmpty || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final doc = await InvoicePhotoService.recognize(photos);
      doc.matchTo(items);
      final dup = await InvoicePhotoService.alreadyPosted(doc);
      if (!mounted) return;
      setState(() {
        _doc = doc;
        _dup = dup;
      });
    } on GatewayException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      if (mounted) setState(() => _error = 'Не получилось прочитать накладную: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _post(InvoiceDoc doc, Map<String, InventoryItem> byId) async {
    if (_posting) return;
    // Пока проверяли строки, ту же накладную могли провести на другой кассе.
    if (!_dup) {
      setState(() => _posting = true);
      final dup = await InvoicePhotoService.alreadyPosted(doc).timeout(const Duration(seconds: 5), onTimeout: () => false);
      if (!mounted) return;
      setState(() {
        _posting = false;
        _dup = dup;
      });
    }
    if (_dup) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Накладная уже проводилась'),
          content: Text('Накладная № ${doc.number} от ${doc.date} уже есть в приходах. Провести ещё раз?'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Провести')),
          ],
        ),
      );
      if (ok != true) return;
    }
    setState(() => _posting = true);
    try {
      final (n, created) = await InvoicePhotoService.post(doc, byId, employeeName: widget.employee.name);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('Приход проведён: строк $n${created > 0 ? ', новых позиций склада — $created' : ''}. Остатки и цены обновлены.')));
      Navigator.of(context).pop();
    } catch (e) {
      if (!mounted) return;
      setState(() => _posting = false);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e is StateError ? e.message : 'Не проведено: $e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Накладная по фото')),
      body: CenteredBody(
        maxWidth: 760,
        child: StreamBuilder<List<InventoryItem>>(
          stream: _stock,
          builder: (context, snap) {
            if (!snap.hasData) return const Center(child: CircularProgressIndicator());
            final items = snap.data!.where((i) => i.active).toList()..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
            final byId = {for (final i in items) i.id: i};
            final doc = _doc;
            if (_busy) {
              return const Center(
                child: Padding(
                  padding: EdgeInsets.all(32),
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    CircularProgressIndicator(),
                    SizedBox(height: 16),
                    Text('Читаю накладную…\nобычно до минуты', textAlign: TextAlign.center),
                  ]),
                ),
              );
            }
            if (doc == null) return _start(items);
            return _review(doc, items, byId);
          },
        ),
      ),
    );
  }

  Widget _start(List<InventoryItem> items) {
    final muted = TextStyle(color: AppColors.textMuted, fontSize: 13.5, height: 1.4);
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 32),
      children: [
        Text('Бумажная накладная или ТОРГ-12 — сфотографируйте целиком, ровно и при хорошем свете. '
            'Поставщик и строки прочитаются сами, касса подберёт позиции склада.', style: muted),
        const SizedBox(height: 16),
        FilledButton.icon(
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
          onPressed: () => _scan(ImageSource.camera, items),
          icon: const Icon(Icons.photo_camera_outlined),
          label: const Text('Сфотографировать накладную'),
        ),
        const SizedBox(height: 10),
        OutlinedButton.icon(
          style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(52)),
          onPressed: () => _scan(ImageSource.gallery, items),
          icon: const Icon(Icons.photo_library_outlined),
          label: const Text('Выбрать снимки (до 4 страниц)'),
        ),
        const SizedBox(height: 10),
        TextButton.icon(
          style: TextButton.styleFrom(minimumSize: const Size.fromHeight(48)),
          onPressed: () => setState(() {
            _doc = InvoiceDoc.manual()..lines.add(_blankLine());
            _dup = false;
            _error = null;
          }),
          icon: const Icon(Icons.edit_note_outlined),
          label: const Text('Ввести строки вручную'),
        ),
        if (_error != null) ...[
          const SizedBox(height: 16),
          Text(_error!, style: TextStyle(color: AppColors.danger)),
        ],
        const SizedBox(height: 16),
        Text('ИИ не обязателен: без него снимок прочитает распознавание на сервере, с ИИ (Кабинет → «ИИ») — точнее на мятых '
            'и тёмных снимках. Вручную — без снимка и даже без интернета. Электронные накладные из ЭДО загружаются в кабинете.', style: muted),
      ],
    );
  }

  InvoiceLine _blankLine() => InvoiceLine(name: '', qty: 0, unitLabel: '', price: 0)..itemId = null;

  String get _viaNote => switch (_doc?.via) {
        'ocr' => 'Распознано без ИИ — внимательно сверьте названия, количество и цены с бумагой. Строки, где числа не сошлись, '
            'не попали — добавьте их кнопкой «＋ Строка».',
        'text' => 'Прочитано из текста документа — сверьте количество и цены с бумагой.',
        'manual' => 'Строки вручную: выберите позицию склада (или впишите новую), количество и цену за единицу.',
        _ => 'Распознано ИИ — сверьте количество и цены с бумагой, их можно поправить.',
      };

  Widget _review(InvoiceDoc doc, List<InventoryItem> items, Map<String, InventoryItem> byId) {
    final active = doc.lines.where((l) => !l.skip && l.qty > 0).length;
    final ups = doc.lines.where((l) {
      final it = l.itemId == null ? null : byId[l.itemId];
      if (it == null || l.skip) return false;
      final j = priceJumpPct(it.costPrice, costPerPriceUnit(l.price, l.unit ?? it.unit, it.unit));
      return j != null && j > 5;
    }).length;
    return Column(
      children: [
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
            children: [
              if (doc.via == 'manual') ...[
                TextFormField(
                  initialValue: doc.supplier,
                  textCapitalization: TextCapitalization.sentences,
                  decoration: const InputDecoration(labelText: 'Поставщик'),
                  onChanged: (v) => doc.supplier = v.trim(),
                ),
                const SizedBox(height: 8),
                Wrap(spacing: 10, runSpacing: 8, children: [
                  SizedBox(
                    width: 140,
                    child: TextFormField(
                      initialValue: doc.number,
                      decoration: const InputDecoration(labelText: '№ накладной'),
                      onChanged: (v) => doc.number = v.trim(),
                    ),
                  ),
                  SizedBox(
                    width: 160,
                    child: TextFormField(
                      initialValue: doc.date,
                      keyboardType: TextInputType.datetime,
                      decoration: const InputDecoration(labelText: 'Дата', hintText: 'ДД.ММ.ГГГГ'),
                      onChanged: (v) => doc.date = v.trim(),
                    ),
                  ),
                ]),
              ] else ...[
                Text(doc.supplier.isEmpty ? 'Поставщик не распознан' : doc.supplier, style: Theme.of(context).textTheme.titleMedium),
                const SizedBox(height: 2),
                Text('№ ${doc.number.isEmpty ? '—' : doc.number} от ${doc.date.isEmpty ? '—' : doc.date}'
                    '${doc.inn.isNotEmpty ? ' · ИНН ${doc.inn}' : ''} · строк ${doc.lines.length}',
                    style: TextStyle(color: AppColors.textMuted, fontSize: 13)),
              ],
              const SizedBox(height: 8),
              Text(_viaNote, style: TextStyle(color: doc.via == 'manual' ? AppColors.textMuted : AppColors.warning, fontSize: 13)),
              if (_dup)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text('Эта накладная уже проводилась.', style: TextStyle(color: AppColors.danger, fontWeight: FontWeight.w600)),
                ),
              if (ups > 0)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text('Подорожало больше чем на 5 %: $ups — отмечены ▲', style: TextStyle(color: AppColors.danger, fontSize: 13)),
                ),
              const SizedBox(height: 10),
              for (var i = 0; i < doc.lines.length; i++) _lineCard(doc.lines[i], i, items, byId),
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
                onPressed: () => setState(() => doc.lines.add(_blankLine())),
                icon: const Icon(Icons.add),
                label: const Text('＋ Строка'),
              ),
            ],
          ),
        ),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
            child: Row(children: [
              OutlinedButton(
                style: OutlinedButton.styleFrom(minimumSize: const Size(48, 52)),
                onPressed: _posting ? null : () => setState(() => _doc = null),
                child: const Text('Заново'),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: FilledButton(
                  style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                  onPressed: _posting || active == 0 ? null : () => _post(doc, byId),
                  child: _posting
                      ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                      : Text('Провести приход · $active'),
                ),
              ),
            ]),
          ),
        ),
      ],
    );
  }

  Widget _lineCard(InvoiceLine l, int i, List<InventoryItem> items, Map<String, InventoryItem> byId) {
    final it = l.itemId == null ? null : byId[l.itemId];
    final choices = items.where((x) => l.unit == null || convertQty(1, l.unit!, x.unit) != null).toList()
      ..sort((a, b) => nameSimilarity(l.name, b.name).compareTo(nameSimilarity(l.name, a.name)));
    final jump = it == null ? null : priceJumpPct(it.costPrice, costPerPriceUnit(l.price, l.unit ?? it.unit, it.unit));
    final value = l.skip ? '__skip' : (l.itemId ?? '__new');
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Expanded(
                child: TextFormField(
                  key: ValueKey('n${l.hashCode}${l.name.isEmpty}'),
                  initialValue: l.name,
                  textCapitalization: TextCapitalization.sentences,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                  decoration: const InputDecoration(labelText: 'Название в накладной', isDense: true),
                  onChanged: (v) => l.name = v,
                ),
              ),
              IconButton(
                tooltip: 'Убрать строку',
                constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                onPressed: () => setState(() => _doc?.lines.remove(l)),
                icon: Icon(Icons.close, color: AppColors.textMuted),
              ),
            ]),
            const SizedBox(height: 8),
            Wrap(spacing: 10, runSpacing: 8, crossAxisAlignment: WrapCrossAlignment.end, children: [
              SizedBox(
                width: 140,
                child: TextFormField(
                  key: ValueKey('q$i${l.hashCode}'),
                  initialValue: _fmt(l.qty),
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  decoration: const InputDecoration(labelText: 'Количество'),
                  onChanged: (v) => setState(() => l.qty = _num(v) ?? 0),
                ),
              ),
              SizedBox(
                width: 110,
                child: DropdownButtonFormField<InventoryUnit>(
                  key: ValueKey('u${l.hashCode}${l.unit ?? it?.unit}'),
                  initialValue: l.unit ?? it?.unit,
                  decoration: const InputDecoration(labelText: 'Единица'),
                  items: [for (final u in InventoryUnit.values) DropdownMenuItem(value: u, child: Text(u.label))],
                  onChanged: (u) => setState(() {
                    l.unit = u;
                    l.unitLabel = u?.label ?? '';
                  }),
                ),
              ),
              SizedBox(
                width: 140,
                child: TextFormField(
                  key: ValueKey('p$i${l.hashCode}'),
                  initialValue: _fmt(l.price),
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  decoration: const InputDecoration(labelText: 'Цена, ₽ с НДС'),
                  onChanged: (v) => setState(() => l.price = _num(v) ?? 0),
                ),
              ),
            ]),
            if (jump != null && jump.abs() > 5)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  '${jump > 0 ? '▲ +' : '▼ '}${_fmt(jump)} % к прошлой цене (было ${_fmt(it!.costPrice)} ₽/${it.unit.priceUnit.label})',
                  style: TextStyle(color: jump > 0 ? AppColors.danger : AppColors.success, fontSize: 12.5, fontWeight: FontWeight.w600),
                ),
              ),
            const SizedBox(height: 8),
            DropdownButtonFormField<String>(
              initialValue: value,
              isExpanded: true,
              decoration: const InputDecoration(labelText: 'Позиция склада'),
              items: [
                const DropdownMenuItem(value: '__new', child: Text('＋ Новая позиция склада')),
                const DropdownMenuItem(value: '__skip', child: Text('— не приходовать —')),
                for (final x in choices.take(40))
                  DropdownMenuItem(value: x.id, child: Text('${x.name} (${x.unit.label})', overflow: TextOverflow.ellipsis)),
              ],
              onChanged: (v) => setState(() {
                l.skip = v == '__skip';
                l.itemId = v == null || v.startsWith('__') ? null : v;
                // Вручную: выбрали позицию — её название и единица в строку.
                final picked = l.itemId == null ? null : byId[l.itemId];
                if (picked != null) {
                  if (l.name.trim().isEmpty) l.name = picked.name;
                  l.unit ??= picked.unit;
                }
              }),
            ),
            if (!l.skip) ...[
              const SizedBox(height: 8),
              ExpiryField(value: l.expires, onChanged: (d) => setState(() => l.expires = d)),
            ],
          ],
        ),
      ),
    );
  }
}
