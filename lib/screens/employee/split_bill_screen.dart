import 'package:flutter/material.dart';

import '../../build_info.dart';
import '../../models/employee.dart';
import '../../models/session_model.dart';
import '../../models/table_model.dart';
import '../../services/firestore_service.dart';
import '../../theme/app_colors.dart';
import '../../utils/bill_merge.dart';
import '../../utils/bill_split.dart';
import '../../utils/hall_layout.dart' show naturalCompare;
import '../../utils/human_error.dart';
import '../../utils/table_label.dart';
import '../../utils/money.dart';
import '../../utils/parse.dart';
import '../../utils/promo_policy.dart';
import '../../utils/service_charge.dart';
import '../../utils/table_deposit.dart';
import '../../widgets/data_wait.dart';

/// «Разделить счёт» — компания платит не одним чеком.
///
/// Два способа, как это бывает в зале:
///  • «Поровну» — сколько с каждого, если делят на N человек (с честным
///    распределением остатка, чтобы доли сходились со счётом до копейки);
///  • «По позициям» — выбранные позиции уходят в отдельный чек за тем же
///    столом, и его закрывают своей оплатой;
///  • «Объединить» (SaaS) — наоборот: другой открытый счёт вливается в этот.
///
/// Возвращает id нового чека, если позиции перенесли, или id этого же —
/// если к нему присоединили другой.
class SplitBillScreen extends StatefulWidget {
  final SessionModel session;
  final TableModel table;
  final Employee employee;
  const SplitBillScreen({super.key, required this.session, required this.table, required this.employee});

  @override
  State<SplitBillScreen> createState() => _SplitBillScreenState();
}

class _SplitBillScreenState extends State<SplitBillScreen> {
  final _fs = FirestoreService();
  int _mode = 0; // 0 — поровну, 1 — по позициям, 2 — объединить
  int _people = 2;

  /// Сколько штук каждой строки переносим в новый чек (по индексу строки).
  final Map<int, int> _move = {};
  final _tag = TextEditingController();
  bool _busy = false;

  SessionModel get s => widget.session;

  /// Процент за обслуживание и депозит стола касса считает у каждого счёта сама.
  bool _auto(OrderItem i) => kSaasMode && (ServiceCharge.isLine(i) || TableDeposit.isLine(i));

  double _sumOf(List<OrderItem> items) => billAfterDiscount(
      total: items.fold(0.0, (a, i) => a + i.total), promoBase: PromoPolicy.promoBase(items), percent: s.discountPercent);

  late final Stream<List<SessionModel>> _open = _fs.openChecksStream();

  @override
  void dispose() {
    _tag.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(_mode == 2 ? 'Объединить счета' : 'Разделить счёт')),
      body: LayoutBuilder(builder: (context, box) {
        final side = box.maxWidth > 632 ? (box.maxWidth - 600) / 2 : 16.0;
        return Column(
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(side, 12, side, 4),
              child: SizedBox(
                width: double.infinity,
                child: SegmentedButton<int>(
                  showSelectedIcon: false,
                  segments: [
                    ButtonSegment(value: 0, label: _tab('Поровну')),
                    ButtonSegment(value: 1, label: _tab('По позициям')),
                    if (kSaasMode) ButtonSegment(value: 2, label: _tab('Объединить')),
                  ],
                  selected: {_mode},
                  onSelectionChanged: (v) => setState(() => _mode = v.first),
                ),
              ),
            ),
            Expanded(child: _mode == 0 ? _evenMode(side) : (_mode == 1 ? _itemsMode(side) : _mergeMode(side))),
          ],
        );
      }),
    );
  }

  Widget _tab(String text) => FittedBox(fit: BoxFit.scaleDown, child: Text(text, maxLines: 1));

  // ---------- ПОРОВНУ ----------

  Widget _evenMode(double side) {
    final totalK = (s.totalWithDiscount * 100).round();
    final shares = splitEvenlyKopecks(totalK, _people);
    final equal = shares.isEmpty || shares.every((x) => x == shares.first);
    return ListView(
      padding: EdgeInsets.fromLTRB(side, 16, side, 24),
      children: [
        _card(
          child: Column(
            children: [
              Text('Сколько человек платят', style: TextStyle(color: AppColors.textMuted)),
              const SizedBox(height: 12),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  _roundBtn(Icons.remove, _people > 2 ? () => setState(() => _people--) : null, 'Меньше'),
                  SizedBox(
                    width: 96,
                    child: Text('$_people',
                        textAlign: TextAlign.center,
                        style: const TextStyle(fontSize: 44, fontWeight: FontWeight.w700)),
                  ),
                  _roundBtn(Icons.add, _people < 30 ? () => setState(() => _people++) : null, 'Больше'),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        _card(
          child: Column(
            children: [
              Text(totalK <= 0 ? 'Счёт пока пустой' : 'С каждого',
                  style: TextStyle(color: AppColors.textMuted)),
              const SizedBox(height: 4),
              if (totalK > 0)
                Text(
                  equal ? formatKopecks(shares.first) : '${formatKopecks(shares.last)} – ${formatKopecks(shares.first)}',
                  style: TextStyle(fontSize: 36, fontWeight: FontWeight.w700, color: AppColors.success),
                ),
              const SizedBox(height: 6),
              Text('Счёт ${formatKopecks(totalK)}${s.discountPercent > 0 ? ' (со скидкой ${percentText(s.discountPercent)}%)' : ''}',
                  style: TextStyle(color: AppColors.textMuted)),
              if (!equal) ...[
                const SizedBox(height: 10),
                Text(
                  'Поровну не делится: ${shares.where((x) => x == shares.first).length} '
                  '${pluralRu(shares.where((x) => x == shares.first).length, 'гость платит', 'гостя платят', 'гостей платят')} '
                  'по ${formatKopecks(shares.first)}, остальные — по ${formatKopecks(shares.last)}.',
                  textAlign: TextAlign.center,
                  style: const TextStyle(fontSize: 13),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 12),
        Text(
          'Оплату принимайте на экране «Закрыть стол» — по частям: наличными, '
          'картой, с терминала. Если каждый платит за своё, выберите «По позициям».',
          style: TextStyle(color: AppColors.textMuted, fontSize: 13),
        ),
      ],
    );
  }

  // ---------- ПО ПОЗИЦИЯМ ----------

  Widget _itemsMode(double side) {
    final max = widget.table.maxOpenSessions;
    // Части своего счёта — та же компания: лимит стола им не мешает.
    final limit = kSaasMode && max < kMaxSplitChecks ? kMaxSplitChecks : max;
    final full = widget.table.activeSessionIds.length >= limit;
    final items = s.orderItems;
    final out = <OrderItem>[], keep = <OrderItem>[];
    var movedCount = 0, all = 0;
    for (var i = 0; i < items.length; i++) {
      if (_auto(items[i])) continue;
      final m = _move[i] ?? 0;
      all += items[i].qty;
      movedCount += m;
      if (m <= 0) {
        keep.add(items[i]);
        continue;
      }
      final (a, b) = items[i].split(m);
      out.add(a);
      if (b != null) keep.add(b);
    }
    final movedSum = _sumOf(out), leftSum = _sumOf(keep);
    final everything = all > 0 && movedCount == all;

    return Column(
      children: [
        Expanded(
          child: ListView(
            padding: EdgeInsets.fromLTRB(side, 16, side, 16),
            children: [
              Text('Отметьте, что уходит в отдельный чек',
                  style: TextStyle(color: AppColors.textMuted)),
              const SizedBox(height: 10),
              Container(
                decoration: BoxDecoration(
                  color: AppColors.surface,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: AppColors.border),
                ),
                child: Column(
                  children: [
                    for (var i = 0; i < items.length; i++)
                      if (!_auto(items[i])) ...[
                        if (i > 0) Divider(height: 1, color: AppColors.border),
                        _itemRow(i),
                      ],
                  ],
                ),
              ),
              const SizedBox(height: 14),
              TextField(
                controller: _tag,
                maxLength: 24,
                decoration: const InputDecoration(
                  labelText: 'Чей новый чек (необязательно)',
                  hintText: 'Например, Иван',
                ),
              ),
              if (full)
                Text(
                  'За столом уже ${widget.table.activeSessionIds.length} из $limit '
                  '${pluralRu(limit, 'чека', 'чеков', 'чеков')} — '
                  'сначала закройте один или увеличьте лимит стола в «Карте зала».',
                  style: TextStyle(color: AppColors.warning),
                ),
              if (everything)
                Text(
                  'Все позиции уходят в новый чек — тогда проще не делить, а оплатить этот.',
                  style: TextStyle(color: AppColors.warning),
                ),
            ],
          ),
        ),
        Container(
          decoration: BoxDecoration(
            color: AppColors.surfaceElevated,
            border: Border(top: BorderSide(color: AppColors.border)),
          ),
          padding: EdgeInsets.fromLTRB(side, 12, side, 12 + MediaQuery.of(context).padding.bottom),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Expanded(child: _sum('Новый чек', movedSum, AppColors.success)),
                  Expanded(child: _sum('Останется здесь', leftSum, AppColors.textPrimary)),
                ],
              ),
              const SizedBox(height: 12),
              SizedBox(
                width: double.infinity,
                height: 52,
                child: FilledButton.icon(
                  onPressed: _busy || full || movedCount == 0 || everything ? null : _split,
                  icon: _busy
                      ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.call_split_rounded),
                  label: Text(movedCount == 0
                      ? 'Выберите позиции'
                      : 'Перенести в новый чек · $movedCount ${pluralRu(movedCount, 'позиция', 'позиции', 'позиций')}'),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _itemRow(int i) {
    final item = s.orderItems[i];
    final m = _move[i] ?? 0;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(item.name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: m > 0 ? AppColors.success : AppColors.textPrimary)),
                Text('${rub(item.price)} · в чеке ${item.qty}',
                    style: TextStyle(color: AppColors.textMuted, fontSize: 13)),
              ],
            ),
          ),
          _roundBtn(Icons.remove, m > 0 ? () => setState(() => _move[i] = m - 1) : null, 'Меньше', small: true),
          SizedBox(
            width: 34,
            child: Text('$m',
                textAlign: TextAlign.center,
                style: TextStyle(fontWeight: FontWeight.w700, color: m > 0 ? AppColors.success : AppColors.textMuted)),
          ),
          _roundBtn(Icons.add, m < item.qty ? () => setState(() => _move[i] = m + 1) : null, 'Больше', small: true),
        ],
      ),
    );
  }

  Future<void> _split() async {
    final moveQty = <String, int>{};
    for (final e in _move.entries) {
      if (e.value <= 0) continue;
      final key = FirestoreService.splitKey(s.orderItems[e.key]);
      moveQty[key] = (moveQty[key] ?? 0) + e.value;
    }
    setState(() => _busy = true);
    try {
      final id = await _fs.splitOffItems(
        sessionId: s.id,
        tableId: s.tableId,
        moveQty: moveQty,
        employeeName: widget.employee.name,
        employeeId: widget.employee.id,
        guestTag: _tag.text.trim(),
      );
      if (mounted) Navigator.of(context).pop(id);
    } on TableFullException catch (e) {
      _snack(e.toString());
    } on StateError catch (e) {
      _snack(e.message);
    } catch (_) {
      _snack('Не удалось разделить счёт — проверьте интернет');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // ---------- ОБЪЕДИНИТЬ ----------

  Widget _mergeMode(double side) => StreamBuilder<List<SessionModel>>(
        stream: _open,
        builder: (context, snap) {
          if (!snap.hasData) return DataWait(snap.error);
          final list = [for (final o in snap.data!) if (o.id != s.id && !o.isTakeaway) o]
            ..sort((a, b) {
              final here = (b.tableId == s.tableId ? 1 : 0) - (a.tableId == s.tableId ? 1 : 0);
              return here != 0 ? here : naturalCompare(a.tableName, b.tableName);
            });
          return ListView(
            padding: EdgeInsets.fromLTRB(side, 16, side, 24),
            children: [
              Text(
                list.isEmpty
                    ? 'Других открытых счетов за столами сейчас нет.'
                    : 'Какой счёт присоединить к этому? Все его позиции перейдут сюда, а он закроется.',
                style: TextStyle(color: AppColors.textMuted, height: 1.4),
              ),
              const SizedBox(height: 14),
              if (list.isNotEmpty)
                Container(
                  clipBehavior: Clip.antiAlias,
                  decoration: BoxDecoration(
                    color: AppColors.surface,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: AppColors.border),
                  ),
                  child: Column(children: [
                    for (final (k, o) in list.indexed) ...[
                      if (k > 0) Divider(height: 1, color: AppColors.border),
                      _mergeRow(o),
                    ],
                  ]),
                ),
            ],
          );
        },
      );

  Widget _mergeRow(SessionModel o) {
    final problem = BillMerge.problem(s, o);
    final n = o.orderItems.where((i) => !_auto(i)).fold<int>(0, (a, i) => a + i.qty);
    final title = [tableLabel(o.tableName), if (o.guestTag.isNotEmpty) o.guestTag].join(' · ');
    return InkWell(
      key: Key('merge-${o.id}'),
      onTap: _busy || problem != null ? null : () => _merge(o, title),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 13, 16, 13),
        child: Row(children: [
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(title,
                  style: TextStyle(
                      fontSize: 15.5, fontWeight: FontWeight.w600, color: problem == null ? null : AppColors.textMuted)),
              const SizedBox(height: 3),
              Text(problem ?? '$n ${pluralRu(n, 'позиция', 'позиции', 'позиций')}',
                  style: TextStyle(fontSize: 13, height: 1.35, color: AppColors.textMuted)),
            ]),
          ),
          const SizedBox(width: 12),
          Text(rub(o.totalWithDiscount),
              style: TextStyle(
                  fontSize: 16, fontWeight: FontWeight.w700, color: problem == null ? null : AppColors.textMuted)),
        ]),
      ),
    );
  }

  Future<void> _merge(SessionModel o, String title) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: const Text('Объединить счета?'),
        content: Text('Всё из счёта «$title» перейдёт в этот. '
            '${o.tableId == s.tableId ? 'За столом останется один общий счёт.' : 'Гости и заказ — теперь за столом «${s.tableName}».'}'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
          FilledButton(key: const Key('merge-ok'), onPressed: () => Navigator.pop(ctx, true), child: const Text('Объединить')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _busy = true);
    try {
      await _fs.mergeSessions(intoId: s.id, fromId: o.id, employeeName: widget.employee.name);
      if (mounted) Navigator.of(context).pop(s.id);
    } catch (e) {
      _snack(humanError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // ---------- ОБЩЕЕ ----------

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Widget _card({required Widget child}) => Container(
        width: double.infinity,
        padding: const EdgeInsets.all(18),
        decoration: BoxDecoration(
          color: AppColors.surface,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: AppColors.border),
        ),
        child: child,
      );

  Widget _sum(String label, double v, Color color) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: TextStyle(color: AppColors.textMuted, fontSize: 13)),
          Text(formatKopecks((v * 100).round()),
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700, color: color)),
        ],
      );

  Widget _roundBtn(IconData icon, VoidCallback? onTap, String tip, {bool small = false}) => SizedBox(
        width: small ? 40 : 56,
        height: small ? 40 : 56,
        child: IconButton.filledTonal(
          tooltip: tip,
          onPressed: onTap,
          iconSize: small ? 18 : 26,
          icon: Icon(icon),
        ),
      );
}
