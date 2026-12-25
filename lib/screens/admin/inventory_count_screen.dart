import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../build_info.dart';
import '../../models/employee.dart';
import '../../models/inventory_models.dart';
import '../../services/firestore_service.dart';
import '../../services/scanner_service.dart';
import '../../theme/app_colors.dart';
import '../../theme/app_theme.dart';
import '../../utils/adaptive.dart';
import '../../utils/human_error.dart';
import '../../utils/money.dart';
import '../../utils/pack_size.dart';
import '../../utils/parse.dart';
import '../../utils/revision.dart';
import '../../utils/scan_code.dart';
import '../../utils/table_label.dart' show pluralRu;
import '../../widgets/editor_parts.dart';
import '../../widgets/list_search_field.dart';
import '../../widgets/scan_note_bar.dart';
import '../../widgets/scan_resolver.dart';
import '../../widgets/share_text.dart';

enum _Show { left, diffs, all }

/// Ревизия: считаем полку за полкой — сканером, камерой или по списку. Каждое
/// число сохраняется сразу вместе с остатком по системе в эту минуту, поэтому
/// закрываться не нужно: проданное после подсчёта учтётся само. Считать могут
/// несколько человек с разных устройств — числа видны всем.
///
/// [readOnly] — прошлая ревизия из истории: итог и расхождения.
class InventoryCountScreen extends StatefulWidget {
  final String countId;
  final Employee employee;
  final bool readOnly;

  const InventoryCountScreen({super.key, required this.countId, required this.employee, this.readOnly = false});

  @override
  State<InventoryCountScreen> createState() => _InventoryCountScreenState();
}

class _InventoryCountScreenState extends State<InventoryCountScreen> with ScanNotes {
  final _fs = FirestoreService();
  StreamSubscription<InventoryCount?>? _sub;
  StreamSubscription<List<InventoryItem>>? _stockSub;
  Timer? _slow;
  InventoryCount? _count;
  Map<String, InventoryItem> _stock = const {};
  bool _loading = true, _finishing = false;
  Object? _error;
  late _Show _show = widget.readOnly ? _Show.diffs : _Show.left;
  String _q = '';

  /// Введённое, но ещё не вернувшееся с сервера: видно сразу.
  final _mine = <String, InventoryCountEntry>{};

  /// Не сохранилось: продукт → что ввели.
  final _failed = <String, (InventoryCountEntry, bool, InventoryItem?)>{};

  /// Записи — по одной: они меняют один документ.
  Future<void> _queue = Future.value();
  Future<void> _scans = Future.value();

  @override
  void initState() {
    super.initState();
    _listen();
    if (!widget.readOnly) {
      _stockSub = _fs.inventoryItemsStream().listen((l) {
        if (mounted) setState(() => _stock = {for (final i in l) i.id: i});
      }, onError: (Object _) {});
    }
  }

  void _listen() {
    _sub?.cancel();
    _slow?.cancel();
    // Нет связи и копии в памяти — не крутим загрузку вечно.
    _slow = Timer(const Duration(seconds: 15), () {
      if (mounted && _count == null) setState(() => _loading = false);
    });
    _sub = _fs.inventoryCountStream(widget.countId).listen((c) {
      if (!mounted) return;
      setState(() {
        _count = c;
        _loading = false;
        _error = null;
      });
    }, onError: (Object e) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = e;
        });
      }
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    _stockSub?.cancel();
    _slow?.cancel();
    super.dispose();
  }

  // ------------------------------------------------------------ данные

  bool get _blind => (_count?.blind ?? false) && !widget.readOnly;
  List<InventoryCountEntry> get _entries {
    final have = {for (final e in _count!.entries) e.itemId};
    return [
      for (final e in _count!.entries) _mine[e.itemId] ?? e,
      for (final e in _mine.values) if (!have.contains(e.itemId)) e,
    ];
  }

  /// Записать число: сразу на экран, потом — в базу. [addition] — досчитали
  /// ещё полку: момент подсчёта остаётся первым.
  void _put(InventoryCountEntry was, double? value, String expr, {InventoryItem? item}) {
    final addition = value != null && was.isCounted && isCountAddition(was.expr.isEmpty ? exactText(was.countedQty!) : was.expr, expr);
    final now = was.copyWith(
      countedQty: value,
      systemAtCount: addition ? was.systemAtCount : _stock[was.itemId]?.quantity,
      expr: expr,
      clear: value == null,
    );
    setState(() {
      _mine[was.itemId] = now;
      _failed.remove(was.itemId);
    });
    _save(now, addition, item);
  }

  void _save(InventoryCountEntry e, bool addition, InventoryItem? item) {
    _queue = _queue.then((_) async {
      try {
        await _fs.setInventoryCountValue(widget.countId, e.itemId, e.countedQty,
            expr: e.expr, addition: addition, item: item);
        if (mounted && identical(_mine[e.itemId], e)) setState(() => _mine.remove(e.itemId));
      } catch (err) {
        if (mounted && identical(_mine[e.itemId], e)) {
          setState(() {
            _failed[e.itemId] = (e, addition, item);
            _error = err;
          });
        }
      }
    });
  }

  void _retry() {
    final list = _failed.values.toList();
    setState(() {
      _failed.clear();
      _error = null;
    });
    for (final (e, addition, item) in list) {
      _save(e, addition, item);
    }
  }

  // ------------------------------------------------------------ сканер

  void _onHid(String raw) {
    _scans = _scans.then((_) async {
      if (!mounted) return;
      final n = await _accept(context, raw);
      if (mounted && n != null) showNote(n);
    });
  }

  Future<ScanNote?> _accept(BuildContext ctx, String raw) async {
    if (_count == null || _finishing) return null;
    if (_stock.isEmpty) return const ScanNote('Склад ещё загружается — отсканируйте ещё раз', ok: false);
    try {
      final found = await resolveScan(ctx, ScanCode.parse(raw), [for (final i in _stock.values) if (i.active) i],
          service: _fs, needQty: false);
      if (found == null || !mounted) return null;
      final item = _stock[found.item.id] ?? found.item;
      if (item.expandsOnSale) {
        return ScanNote('«${item.name}» готовят под заказ — остатка у неё нет', ok: false);
      }
      final row = _entries.where((e) => e.itemId == item.id).firstOrNull;
      final e = row ?? InventoryCountEntry.of(item);
      // Штуки и целые упаковки складываем сами, вес и открытое — спросим.
      final q = found.qty;
      if (q == null || q <= 0) {
        if (ctx.mounted) await _open(e, item: row == null ? item : null, inContext: ctx);
        return null;
      }
      final before = e.isCounted ? (e.expr.isEmpty ? exactText(e.countedQty!) : e.expr) : '';
      final expr = before.isEmpty ? exactText(q) : '$before+${exactText(q)}';
      final total = tidy((e.countedQty ?? 0) + q);
      // Двадцать банок подряд — не строка «1+1+1+…», а просто сумма.
      _put(e, total, expr.length > 60 ? exactText(total) : expr, item: row == null ? item : null);
      return ScanNote('${item.name} · ${item.unit.formatWithLabel(total)}');
    } catch (err) {
      return ScanNote(scanErrorText(err), ok: false);
    }
  }

  Future<void> _open(InventoryCountEntry e, {InventoryItem? item, BuildContext? inContext}) async {
    final got = await showModalBottomSheet<_Counted>(
      context: inContext ?? context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      constraints: const BoxConstraints(maxWidth: 560),
      builder: (_) => _CountSheet(entry: e, item: _stock[e.itemId] ?? item, blind: _blind),
    );
    if (got == null || !mounted) return;
    _put(e, got.value, got.expr, item: item);
    if (!got.next || inContext != null) return;
    // Следующая непосчитанная — в том же порядке, что на полках.
    final list = _visible(_entries, _Show.left);
    if (list.isEmpty) return;
    final all = _entries;
    final at = all.indexWhere((x) => x.itemId == e.itemId);
    final next = all.skip(at + 1).where((x) => !x.isCounted).firstOrNull ?? list.first;
    await _open(next);
  }

  // ------------------------------------------------------- завершение

  Future<void> _finish() async {
    final entries = _entries;
    final ok = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      constraints: const BoxConstraints(maxWidth: 620),
      builder: (ctx) => _FinishSheet(entries: entries, hidden: _blind && widget.employee.role != 'admin'),
    );
    if (ok != true || !mounted) return;
    setState(() => _finishing = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      if (_failed.isNotEmpty) _retry();
      await _queue;
      if (_failed.isNotEmpty) throw StateError('Не все числа сохранились — проверьте интернет и повторите');
      await _fs.completeInventoryCount(widget.countId, widget.employee.name);
    } catch (e) {
      if (mounted) setState(() => _finishing = false);
      messenger.showSnackBar(SnackBar(content: Text(e is StateError ? e.message : 'Не удалось завершить: ${humanError(e, lower: true)}')));
      return;
    }
    messenger.showSnackBar(const SnackBar(content: Text('Ревизия проведена — остатки обновлены')));
    if (mounted) Navigator.of(context).pop();
  }

  Future<void> _cancel() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: const Text('Отменить ревизию?'),
        content: const Text('Введённые числа не попадут в остатки склада.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Назад')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: AppColors.danger),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Отменить ревизию'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      await _fs.cancelInventoryCount(widget.countId, widget.employee.name).timeout(const Duration(seconds: 10), onTimeout: () {});
    } catch (_) {}
    if (mounted) Navigator.of(context).pop();
  }

  // ------------------------------------------------------------ экран

  List<InventoryCountEntry> _visible(List<InventoryCountEntry> all, _Show show) => [
        for (final e in all)
          if (_q.trim().isNotEmpty
              ? searchMatches(_q, [e.name, e.category])
              : switch (show) { _Show.left => !e.isCounted, _Show.diffs => e.isCounted && !e.isEven, _Show.all => true })
            e,
      ];

  @override
  Widget build(BuildContext context) {
    final count = _count;
    if (_loading) return Scaffold(appBar: AppBar(title: const Text('Ревизия')), body: const Center(child: CircularProgressIndicator()));
    if (count == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('Ревизия')),
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Text(_error == null ? 'Ревизия не открылась. Проверьте интернет.' : humanError(_error!), textAlign: TextAlign.center),
              const SizedBox(height: 16),
              FilledButton(
                onPressed: () {
                  setState(() => _loading = true);
                  _listen();
                },
                child: const Text('Повторить'),
              ),
            ]),
          ),
        ),
      );
    }
    final live = !widget.readOnly && count.status == 'in_progress';
    final entries = _entries;
    final totals = RevisionTotals.of(entries);
    // Всё посчитали — «Осталось» пусто, показываем весь список.
    final show = _show == _Show.left && totals.counted == totals.total ? _Show.all : _show;
    final list = _visible(entries, show);
    return HidScannerListener(
      enabled: kSaasMode && live,
      onCode: _onHid,
      child: Scaffold(
        appBar: AppBar(
          title: Text(live ? 'Ревизия' : 'Ревизия · итог'),
          actions: [
            if (live && !isWindowsApp)
              IconButton(
                key: const Key('count-camera'),
                tooltip: 'Сканировать камерой',
                icon: const Icon(Icons.qr_code_scanner_rounded),
                onPressed: () => showCameraScannerLoop(context, title: 'Ревизия', onCode: _accept),
              ),
            if (live)
              PopupMenuButton<String>(
                tooltip: 'Ещё',
                onSelected: (_) => _cancel(),
                itemBuilder: (_) => const [PopupMenuItem(value: 'cancel', child: Text('Отменить ревизию'))],
              )
            else
              IconButton(
                tooltip: 'Отправить итог',
                icon: const Icon(Icons.ios_share_rounded),
                onPressed: () => shareText(context, revisionText(count, totals), title: 'Итог ревизии'),
              ),
          ],
        ),
        bottomNavigationBar: !live
            ? null
            : SafeArea(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 14),
                  child: FilledButton(
                    key: const Key('count-finish'),
                    style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(54)),
                    onPressed: totals.counted == 0 || _finishing ? null : _finish,
                    child: Text(_finishing
                        ? 'Провожу…'
                        : totals.counted == totals.total
                            ? 'Итог ревизии'
                            : 'Итог · осталось ${totals.total - totals.counted}'),
                  ),
                ),
              ),
        body: CenteredBody(
          maxWidth: 820,
          child: Column(children: [
            ScanNoteBar(note),
            if (_failed.isNotEmpty) _failedBar(),
            Expanded(child: _body(count, entries, totals, list, show, live)),
          ]),
        ),
      ),
    );
  }

  Widget _failedBar() => Container(
        width: double.infinity,
        margin: const EdgeInsets.fromLTRB(16, 10, 16, 0),
        padding: const EdgeInsets.fromLTRB(14, 6, 6, 6),
        decoration: BoxDecoration(color: AppColors.wash(AppColors.danger, .13), borderRadius: BorderRadius.circular(14)),
        child: Row(children: [
          Expanded(
            child: Text(_error is StateError ? (_error! as StateError).message : 'Не сохранилось: ${_failed.length}',
                style: const TextStyle(fontWeight: FontWeight.w600)),
          ),
          TextButton(onPressed: _retry, child: const Text('Повторить')),
        ]),
      );

  Widget _body(InventoryCount count, List<InventoryCountEntry> entries, RevisionTotals totals, List<InventoryCountEntry> list,
      _Show show, bool live) {
    final rows = <Object>[];
    for (final (i, e) in list.indexed) {
      final head = _head(e);
      if (i == 0 || _head(list[i - 1]) != head) rows.add(head);
      rows.add(e);
    }
    final mixUps = live ? const <(InventoryCountEntry, InventoryCountEntry)>[] : likelyMixUps(entries);
    return CustomScrollView(
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      slivers: [
        if (_q.trim().isEmpty) ...[
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 0),
              child: _ProgressCard(count: count, totals: totals, blind: _blind, live: live),
            ),
          ),
          if (mixUps.isNotEmpty) SliverToBoxAdapter(child: Padding(padding: const EdgeInsets.fromLTRB(16, 12, 16, 0), child: _MixUps(mixUps))),
        ],
        SliverToBoxAdapter(child: ListSearchField(hint: 'Найти в ревизии', onChanged: (v) => setState(() => _q = v))),
        if (_q.trim().isEmpty)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
              child: Wrap(spacing: 8, runSpacing: 8, children: [
                if (live && totals.counted < totals.total) _chip(_Show.left, 'Осталось · ${totals.total - totals.counted}', show),
                if (!_blind && totals.diffs > 0) _chip(_Show.diffs, 'Расхождения · ${totals.diffs}', show),
                _chip(_Show.all, 'Все · ${totals.total}', show),
              ]),
            ),
          ),
        if (rows.isEmpty)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.all(28),
              child: Text(_q.trim().isNotEmpty ? 'Ничего не нашлось' : 'Всё сходится — расхождений нет',
                  textAlign: TextAlign.center, style: TextStyle(color: AppColors.textMuted)),
            ),
          ),
        SliverList.builder(
          itemCount: rows.length,
          itemBuilder: (context, n) {
            final r = rows[n];
            if (r is String) {
              return Padding(padding: const EdgeInsets.fromLTRB(20, 18, 20, 8), child: Text(r.toUpperCase(), style: AppFonts.overline));
            }
            final e = r as InventoryCountEntry;
            return _Row(
              entry: e,
              blind: _blind,
              first: rows[n - 1] is String,
              last: n + 1 == rows.length || rows[n + 1] is String,
              onTap: live ? () => _open(e) : null,
            );
          },
        ),
        const SliverToBoxAdapter(child: SizedBox(height: 28)),
      ],
    );
  }

  static String _head(InventoryCountEntry e) =>
      e.ware ? (e.category.isEmpty ? 'Посуда' : 'Посуда · ${e.category}') : (e.category.isEmpty ? 'Без категории' : e.category);

  Widget _chip(_Show s, String label, _Show now) => ChoiceChip(
        key: Key('count-f-${s.name}'),
        showCheckmark: false,
        label: Text(label),
        selected: now == s,
        onSelected: (_) => setState(() => _show = s),
      );
}

/// Итог словами — отправить владельцу или бухгалтеру.
String revisionText(InventoryCount c, RevisionTotals t) {
  String d(DateTime x) => '${'${x.day}'.padLeft(2, '0')}.${'${x.month}'.padLeft(2, '0')}.${x.year}';
  final diffs = [for (final e in c.entries) if (e.isCounted && !e.isEven) e]
    ..sort((a, b) => a.diffSum.compareTo(b.diffSum));
  return [
    'Ревизия ${d(c.closedAt ?? c.startedAt)}${c.scope.isEmpty ? '' : ' · ${c.scope.join(', ')}'}',
    'Посчитано ${t.counted} из ${t.total}, расхождений ${t.diffs}',
    if (t.short > 0) 'Недостача: ${rub(t.short)}',
    if (t.over > 0) 'Излишек: ${rub(t.over)}',
    '',
    for (final e in diffs) '${e.name}: ${_signed(e)}${e.diffSum == 0 ? '' : ' (${_money(e.diffSum)})'}',
  ].join('\n').trim();
}

String _signed(InventoryCountEntry e) => '${e.diff! > 0 ? '+' : '−'}${e.unit.formatWithLabel(e.diff!.abs())}';
String _money(double v) => '${v > 0 ? '+' : '−'}${rub(v.abs())}';

/// Сколько сделано и на какую сумму не сходится.
class _ProgressCard extends StatelessWidget {
  final InventoryCount count;
  final RevisionTotals totals;
  final bool blind, live;
  const _ProgressCard({required this.count, required this.totals, required this.blind, required this.live});

  @override
  Widget build(BuildContext context) {
    final part = totals.total == 0 ? 0.0 : totals.counted / totals.total;
    final muted = TextStyle(fontSize: 13, height: 1.35, color: AppColors.textMuted);
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: AppColors.border),
      ),
      child: Row(children: [
        SizedBox(
          width: 72,
          height: 72,
          child: CustomPaint(
            painter: _Ring(part, AppColors.border, part >= 1 ? AppColors.success : AppColors.brass),
            child: Center(
              child: MediaQuery.withClampedTextScaling(
                maxScaleFactor: 1.2,
                child: Text('${(part * 100).floor()} %',
                    style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700, fontFeatures: AppFonts.tabular)),
              ),
            ),
          ),
        ),
        const SizedBox(width: 16),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('Посчитано ${totals.counted} из ${totals.total}',
                key: const Key('count-progress'), style: const TextStyle(fontSize: 17, height: 1.2, fontWeight: FontWeight.w700)),
            const SizedBox(height: 6),
            if (blind)
              Text('Вслепую: сколько должно быть, покажем в итоге', style: muted)
            else if (totals.diffs == 0)
              Text(totals.counted == 0 ? 'Сканируйте товар или нажмите на строку' : 'Пока всё сходится', style: muted)
            else ...[
              if (totals.short > 0) _sum('Недостача', '−${rub(totals.short)}', AppColors.danger),
              if (totals.over > 0) _sum('Излишек', '+${rub(totals.over)}', AppColors.warning),
              if (totals.noCost > 0) Text('Без цены закупки: ${totals.noCost} — в сумму не вошли', style: muted),
            ],
            if (!live)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                    count.status == 'completed'
                        ? 'Провёл: ${count.closedBy.isEmpty ? count.startedBy : count.closedBy}'
                        : 'Отменена — остатки не менялись',
                    style: muted),
              ),
          ]),
        ),
      ]),
    );
  }

  Widget _sum(String label, String value, Color color) => Padding(
        padding: const EdgeInsets.only(bottom: 2),
        child: Text.rich(TextSpan(children: [
          TextSpan(text: '$label  ', style: TextStyle(fontSize: 13.5, color: AppColors.textMuted)),
          TextSpan(text: value, style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700, color: color, fontFeatures: AppFonts.tabular)),
        ])),
      );
}

class _Ring extends CustomPainter {
  final double part;
  final Color track, color;
  const _Ring(this.part, this.track, this.color);

  @override
  void paint(Canvas canvas, Size size) {
    final r = (Offset.zero & size).deflate(4);
    final p = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 7;
    canvas.drawArc(r, 0, math.pi * 2, false, p..color = track);
    if (part > 0) canvas.drawArc(r, -math.pi / 2, math.pi * 2 * part.clamp(0.0, 1.0), false, p..color = color);
  }

  @override
  bool shouldRepaint(_Ring o) => o.part != part || o.color != color || o.track != track;
}

/// «Похоже, перепутали»: одного не хватает, другого столько же лишнего.
class _MixUps extends StatelessWidget {
  final List<(InventoryCountEntry, InventoryCountEntry)> pairs;
  const _MixUps(this.pairs);

  @override
  Widget build(BuildContext context) => Container(
        width: double.infinity,
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(color: AppColors.wash(AppColors.brass, .14), borderRadius: BorderRadius.circular(16)),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('Похоже, перепутали', style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700)),
          const SizedBox(height: 4),
          for (final (a, b) in pairs.take(5))
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text('${a.name} ${_signed(a)}  /  ${b.name} ${_signed(b)}',
                  style: const TextStyle(fontSize: 13.5, height: 1.35)),
            ),
        ]),
      );
}

class _Row extends StatelessWidget {
  final InventoryCountEntry entry;
  final bool blind, first, last;
  final VoidCallback? onTap;
  const _Row({required this.entry, required this.blind, required this.first, required this.last, this.onTap});

  @override
  Widget build(BuildContext context) {
    final e = entry;
    final (color, text) = !e.isCounted
        ? (AppColors.textMuted, blind ? 'не посчитано' : 'по учёту ${e.unit.formatWithLabel(e.systemQty)}')
        : blind
            ? (AppColors.textMuted, e.expr.contains(RegExp('[+*]')) ? e.expr : 'посчитано')
            : e.isEven
                ? (AppColors.success, 'сходится')
                : (e.diff! < 0 ? AppColors.danger : AppColors.warning,
                    '${e.diff! < 0 ? 'не хватает' : 'лишнее'} ${e.unit.formatWithLabel(e.diff!.abs())}'
                        '${e.diffSum == 0 ? '' : ' · ${_money(e.diffSum)}'}');
    final radius = BorderRadius.vertical(
        top: Radius.circular(first ? 16 : 0), bottom: Radius.circular(last ? 16 : 0));
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Material(
        color: AppColors.surface,
        shape: RoundedRectangleBorder(borderRadius: radius, side: BorderSide(color: AppColors.border)),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: Key('count-${e.itemId}'),
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 64),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
              child: Row(children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Text(e.name, style: const TextStyle(fontSize: 15.5, height: 1.25, fontWeight: FontWeight.w600)),
                      const SizedBox(height: 3),
                      Text(text, style: TextStyle(fontSize: 13, height: 1.3, color: color, fontFeatures: AppFonts.tabular)),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                if (e.isCounted)
                  Text(e.unit.formatWithLabel(e.countedQty!),
                      style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700, fontFeatures: AppFonts.tabular))
                else if (onTap != null)
                  Text('Посчитать', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: AppColors.accent)),
              ]),
            ),
          ),
        ),
      ),
    );
  }
}

class _Counted {
  final double? value;
  final String expr;
  final bool next;
  const _Counted(this.value, this.expr, {this.next = false});
}

/// Ввод одной позиции: число или сумма «3+10+0,5», упаковки, открытая бутылка.
class _CountSheet extends StatefulWidget {
  final InventoryCountEntry entry;
  final InventoryItem? item;
  final bool blind;
  const _CountSheet({required this.entry, required this.item, required this.blind});

  @override
  State<_CountSheet> createState() => _CountSheetState();
}

class _CountSheetState extends State<_CountSheet> {
  late final InventoryCountEntry _e = widget.entry;
  late final _ctrl = TextEditingController(
      text: !_e.isCounted ? '' : (_e.expr.isEmpty ? exactText(_e.countedQty!) : _e.expr.replaceAll('.', ',')));

  /// Сколько в одной упаковке, в единицах продукта: из кодов или названия.
  late final double _pack = _packOf();
  double _packOf() {
    final known = widget.item?.codeQty.values.where((v) => v > 1e-6 && v != 1).toList() ?? const [];
    if (known.isNotEmpty) return known.reduce(math.min);
    if (_e.unit == InventoryUnit.pcs) return 0;
    return PackSize.fromName(_e.name)?.inUnit(_e.unit) ?? 0;
  }

  double? get _value => parseCountExpr(_ctrl.text);

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _add(double v) {
    final now = _ctrl.text.trim().replaceAll(RegExp(r'\++$'), '');
    _ctrl.text = now.isEmpty ? exactText(v) : '$now+${exactText(v)}';
    _ctrl.selection = TextSelection.collapsed(offset: _ctrl.text.length);
    setState(() {});
  }

  void _done(bool next) {
    final v = _value;
    if (v == null) return;
    Navigator.pop(context, _Counted(v, _ctrl.text.replaceAll(RegExp(r'\s'), '').replaceAll(RegExp(r'\++$'), ''), next: next));
  }

  @override
  Widget build(BuildContext context) {
    final v = _value, unit = _e.unit;
    final sys = widget.item?.quantity ?? _e.systemQty;
    final bad = _ctrl.text.trim().isNotEmpty && v == null;
    final liquid = unit == InventoryUnit.l || unit == InventoryUnit.ml;
    final adding = _e.isCounted && isCountAddition(_e.expr.isEmpty ? exactText(_e.countedQty!) : _e.expr, _ctrl.text);
    final diff = v == null ? null : tidy(v - (adding ? _e.systemQty : sys));
    return Padding(
      padding: EdgeInsets.fromLTRB(20, 0, 20, 16 + MediaQuery.viewInsetsOf(context).bottom),
      child: SingleChildScrollView(
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(_e.name, style: const TextStyle(fontSize: 20, height: 1.2, fontWeight: FontWeight.w700)),
          const SizedBox(height: 4),
          Text(
            widget.blind ? 'Впишите, сколько на самом деле' : 'По учёту сейчас ${unit.formatWithLabel(sys)}',
            style: TextStyle(fontSize: 14, color: AppColors.textMuted),
          ),
          const SizedBox(height: 14),
          TextField(
            key: const Key('count-field'),
            controller: _ctrl,
            autofocus: true,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w700, fontFeatures: AppFonts.tabular),
            decoration: InputDecoration(
              hintText: '0',
              suffixText: unit.label,
              errorText: bad ? 'Только числа: 12 или 3+10+0,5' : null,
            ),
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) => _done(true),
          ),
          const SizedBox(height: 10),
          Wrap(spacing: 8, runSpacing: 8, children: [
            // На цифровой клавиатуре у части телефонов нет «+».
            ActionChip(
              key: const Key('count-plus'),
              label: const Text('+ ещё место'),
              onPressed: v == null
                  ? null
                  : () {
                      _ctrl.text = '${_ctrl.text.trim().replaceAll(RegExp(r'\++$'), '')}+';
                      _ctrl.selection = TextSelection.collapsed(offset: _ctrl.text.length);
                      setState(() {});
                    },
            ),
            if (_pack > 0)
              ActionChip(
                key: const Key('count-pack'),
                label: Text('+ упаковка ${unit.formatWithLabel(_pack)}'),
                onPressed: () => _add(_pack),
              ),
            if (_pack > 0 && liquid)
              for (final (label, k) in const [('¼', .25), ('½', .5), ('¾', .75)])
                ActionChip(label: Text('+ $label бутылки'), onPressed: () => _add(tidy(_pack * k))),
            if (_pack <= 0)
              for (final n in unit == InventoryUnit.pcs ? const [1.0, 6.0, 12.0] : [unit.quickStep, unit.quickStep * 5])
                ActionChip(label: Text('+${exactText(n)}'), onPressed: () => _add(n)),
          ]),
          const SizedBox(height: 14),
          Container(
            key: const Key('count-live'),
            width: double.infinity,
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: AppColors.wash(
                  widget.blind || diff == null || diff.abs() <= 0.0001
                      ? (diff == null || widget.blind ? AppColors.brass : AppColors.success)
                      : diff < 0
                          ? AppColors.danger
                          : AppColors.warning,
                  .13),
              borderRadius: BorderRadius.circular(14),
            ),
            child: Text(
              v == null
                  ? 'Лежит в разных местах — складывайте: бар + склад + открытая, например 3+10+0,5'
                  : widget.blind
                      ? 'Итого ${unit.formatWithLabel(v)}'
                      : diff!.abs() <= 0.0001
                          ? 'Итого ${unit.formatWithLabel(v)} — сходится'
                          : 'Итого ${unit.formatWithLabel(v)} — ${diff < 0 ? 'не хватает' : 'лишнее'} ${unit.formatWithLabel(diff.abs())}'
                              '${_e.cost > 0 ? ' (${_money(unit.convertTo(diff, unit.priceUnit) * _e.cost)})' : ''}',
              style: const TextStyle(fontSize: 14, height: 1.35, fontWeight: FontWeight.w600),
            ),
          ),
          const SizedBox(height: 14),
          FilledButton(
            key: const Key('count-next'),
            style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(54)),
            onPressed: v == null ? null : () => _done(true),
            child: const Text('Сохранить и дальше'),
          ),
          const SizedBox(height: 8),
          Wrap(alignment: WrapAlignment.spaceBetween, children: [
            TextButton(
              key: const Key('count-save'),
              onPressed: v == null ? null : () => _done(false),
              child: const Text('Сохранить'),
            ),
            if (_e.isCounted)
              TextButton(onPressed: () => Navigator.pop(context, const _Counted(null, '')), child: const Text('Сбросить'))
            else
              TextButton(onPressed: () => Navigator.pop(context, const _Counted(0, '0', next: true)), child: const Text('Закончилось — 0')),
          ]),
        ]),
      ),
    );
  }
}

/// Перед проведением: что изменится, крупные потери и что не посчитали.
class _FinishSheet extends StatelessWidget {
  final List<InventoryCountEntry> entries;

  /// Вслепую считал не администратор: суммы увидит владелец.
  final bool hidden;
  const _FinishSheet({required this.entries, required this.hidden});

  @override
  Widget build(BuildContext context) {
    final t = RevisionTotals.of(entries);
    final left = t.total - t.counted;
    final top = [for (final e in entries) if (e.isCounted && !e.isEven) e]
      ..sort((a, b) => b.diffSum.abs().compareTo(a.diffSum.abs()));
    final mixUps = likelyMixUps(entries);
    final muted = TextStyle(fontSize: 14, height: 1.4, color: AppColors.textMuted);
    Widget sum(String label, String value, Color color) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 3),
          child: Row(children: [
            Expanded(child: Text(label, style: const TextStyle(fontSize: 15.5))),
            Text(value, style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: color, fontFeatures: AppFonts.tabular)),
          ]),
        );
    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(20, 0, 20, 20 + MediaQuery.viewInsetsOf(context).bottom),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text('Итог ревизии', style: AppFonts.display(30)),
        const SizedBox(height: 10),
        if (hidden)
          Text('Посчитано ${t.counted} из ${t.total}. Расхождения увидит администратор.', style: muted)
        else if (t.diffs == 0)
          Text('Всё посчитанное сходится с учётом.', style: muted)
        else ...[
          if (t.short > 0) sum('Недостача', '−${rub(t.short)}', AppColors.danger),
          if (t.over > 0) sum('Излишек', '+${rub(t.over)}', AppColors.warning),
          if (t.short > 0 && t.over > 0) sum('Итого', t.net == 0 ? rub(0) : _money(t.net), AppColors.textPrimary),
          const SizedBox(height: 10),
          for (final e in top.take(6))
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(children: [
                Expanded(child: Text(e.name, style: const TextStyle(fontSize: 14.5))),
                const SizedBox(width: 10),
                Text('${_signed(e)}${e.diffSum == 0 ? '' : ' · ${_money(e.diffSum)}'}',
                    style: TextStyle(fontSize: 14, color: e.diff! < 0 ? AppColors.danger : AppColors.warning, fontFeatures: AppFonts.tabular)),
              ]),
            ),
          if (top.length > 6) Text('и ещё ${top.length - 6}', style: muted),
          if (mixUps.isNotEmpty) ...[const SizedBox(height: 10), _MixUps(mixUps)],
        ],
        if (left > 0) ...[
          const SizedBox(height: 12),
          EditorHint('Не посчитано: $left ${pluralRu(left, 'позиция', 'позиции', 'позиций')} — их остатки не изменятся.'),
        ],
        const SizedBox(height: 18),
        FilledButton(
          key: const Key('count-apply'),
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(54)),
          onPressed: () => Navigator.pop(context, true),
          child: const Text('Провести ревизию'),
        ),
        const SizedBox(height: 6),
        TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Вернуться к подсчёту')),
      ]),
    );
  }
}
