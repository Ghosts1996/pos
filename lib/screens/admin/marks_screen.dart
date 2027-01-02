import 'package:flutter/material.dart';

import '../../models/session_model.dart';
import '../../services/app_scope.dart';
import '../../services/marks_journal.dart';
import '../../services/piot_service.dart' show czHoreca;
import '../../services/scanner_service.dart';
import '../../theme/app_colors.dart';
import '../../utils/adaptive.dart';
import '../../utils/human_error.dart';
import '../../utils/money.dart';
import '../../utils/table_label.dart';
import '../../widgets/app_backdrop.dart';
import '../../widgets/closed_check_details.dart';
import '../../widgets/data_wait.dart';
import '../../widgets/list_search_field.dart';
import '../../widgets/mark_check_sheet.dart';

String _two(int n) => n.toString().padLeft(2, '0');
String _day(DateTime d) => '${_two(d.day)}.${_two(d.month)}.${d.year}';
String _time(DateTime d) => '${_two(d.hour)}:${_two(d.minute)}';

Color _tone(MarkState s) => switch (s) {
      MarkState.sold => AppColors.success,
      MarkState.open => AppColors.warning,
      MarkState.refused => AppColors.danger,
      MarkState.returned || MarkState.free => AppColors.textMuted,
    };

/// Касса · Админ · «Склад» → «Ещё» → «Маркировка» (SaaS): все отсканированные
/// коды «Честного знака» — что за товар, в каком чеке, с какой кассы. Только
/// чтение: сами марки меняет продажа и возврат.
class MarksScreen extends StatefulWidget {
  const MarksScreen({super.key});

  @override
  State<MarksScreen> createState() => _MarksScreenState();
}

class _MarksScreenState extends State<MarksScreen> {
  static const _page = 200;
  int _limit = _page;
  String _q = '';
  MarkState? _only;
  late Stream<List<MarkRow>> _stream = MarksJournal.stream(limit: _limit);

  @override
  Widget build(BuildContext context) => HidScannerListener(
        onCode: (code) => showMarkCheck(context, code: code),
        child: AppBackdrop(
          child: Scaffold(
            backgroundColor: Colors.transparent,
            appBar: AppBar(
              backgroundColor: Colors.transparent,
              title: const Text('Маркировка'),
              actions: [
                IconButton(
                  key: const Key('marks-check'),
                  tooltip: 'Проверить марку',
                  icon: const Icon(Icons.qr_code_scanner_rounded),
                  onPressed: () => showMarkCheck(context),
                ),
                const SizedBox(width: 6),
              ],
            ),
            body: StreamBuilder<List<MarkRow>>(
              stream: _stream,
              builder: (context, snap) => snap.hasData ? _body(snap.data!) : DataWait(snap.error),
            ),
          ),
        ),
      );

  Widget _body(List<MarkRow> all) {
    final found = [for (final m in all) if (searchMatches(_q, [m.name, m.serial, m.gtin, m.table, m.device, m.fd])) m];
    final count = {for (final s in MarkState.values) s: found.where((m) => m.state == s).length};
    if (_only != null && count[_only] == 0 && _q.isEmpty) _only = null;
    final shown = [for (final m in found) if (_only == null || m.state == _only) m];
    final more = all.length >= _limit;
    return Column(children: [
      Padding(
        padding: centeredListPadding(context, maxWidth: 760, horizontal: 4, top: 0, bottom: 0),
        child: ListSearchField(hint: 'Товар, номер с марки или стол', onChanged: (v) => setState(() => _q = v)),
      ),
      if (all.isNotEmpty)
        SizedBox(
          height: 56,
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: centeredListPadding(context, maxWidth: 760, horizontal: 16, top: 4, bottom: 4),
            children: [
              ChoiceChip(label: Text('Все ${found.length}'), selected: _only == null, onSelected: (_) => setState(() => _only = null)),
              for (final s in MarkState.values)
                if (count[s]! > 0 || _only == s) ...[
                  const SizedBox(width: 8),
                  ChoiceChip(label: Text('${s.label} ${count[s]}'), selected: _only == s, onSelected: (_) => setState(() => _only = s)),
                ],
            ],
          ),
        ),
      Expanded(child: shown.isEmpty ? _empty(all.isEmpty) : _list(shown, more)),
    ]);
  }

  Widget _empty(bool none) => Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(32),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 460),
            child: Text(
              !none
                  ? 'Ничего не нашлось'
                  : czHoreca
                      ? 'Отсканированных марок пока нет. В режиме общепита бутылку и банку сканировать не нужно: товар списан при приёмке, в чек идёт код товара. Здесь появятся пачки табака и всё, что отсканируют.'
                      : 'Отсканированных марок пока нет. Они появятся, как только бутылку или пачку отсканируют в счёт.',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 15.5, height: 1.45, color: AppColors.textMuted),
            ),
          ),
        ),
      );

  Widget _list(List<MarkRow> shown, bool more) {
    final rows = <Widget>[];
    String? day;
    for (final m in shown) {
      final date = m.scannedAt == null ? 'Только что' : _day(m.scannedAt!);
      if (date != day) {
        day = date;
        rows.add(Padding(
          padding: EdgeInsets.fromLTRB(6, rows.isEmpty ? 4 : 16, 6, 8),
          child: Text(date, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700, letterSpacing: -0.2)),
        ));
      }
      rows.add(_MarkTile(key: ValueKey(m.id), mark: m, onTap: () => _open(m)));
    }
    if (more) {
      rows.add(Padding(
        padding: const EdgeInsets.only(top: 8),
        child: OutlinedButton(
          style: OutlinedButton.styleFrom(minimumSize: const Size(0, 50)),
          onPressed: () => setState(() {
            _limit += _page;
            _stream = MarksJournal.stream(limit: _limit);
          }),
          child: const Text('Показать раньше'),
        ),
      ));
    }
    return ListView.builder(
      padding: centeredListPadding(context, maxWidth: 760, horizontal: 14, top: 4, bottom: 28),
      itemCount: rows.length,
      itemBuilder: (_, i) => rows[i],
    );
  }

  Future<void> _open(MarkRow m) async {
    final show = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      constraints: const BoxConstraints(maxWidth: 640),
      builder: (ctx) => SafeArea(
        top: false,
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
            Text(m.name.isEmpty ? 'Товар без названия' : m.name, style: const TextStyle(fontSize: 20, height: 1.25, fontWeight: FontWeight.w700)),
            const SizedBox(height: 6),
            Text(m.state.label, style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w600, color: _tone(m.state))),
            if (m.note.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(m.note, style: const TextStyle(fontSize: 14.5, height: 1.4)),
            ],
            const SizedBox(height: 14),
            MarkFacts([
              ('Код товара', m.gtin),
              ('Номер упаковки', m.serial),
              if (m.scannedAt != null) ('Отсканировали', '${_day(m.scannedAt!)} ${_time(m.scannedAt!)}'),
              if (m.device.isNotEmpty) ('Касса', m.device),
              if (m.table.isNotEmpty) ('Счёт', tableLabel(m.table)),
              if (m.closedAt != null) (m.state == MarkState.returned ? 'Вернули' : 'Оплачен', '${_day(m.closedAt!)} ${_time(m.closedAt!)}'),
              if (m.total > 0) ('Сумма счёта', rub(m.total)),
              if (m.fd.isNotEmpty) ('Кассовый чек', '№ ${m.fd}'),
            ]),
            if (const {MarkState.sold, MarkState.returned}.contains(m.state) && m.closedAt != null) ...[
              const SizedBox(height: 16),
              FilledButton(
                style: FilledButton.styleFrom(minimumSize: const Size(0, 54)),
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('Показать счёт'),
              ),
            ],
          ]),
        ),
      ),
    );
    if (show != true || !mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    try {
      final d = await AppScope.col('sessions').doc(m.sessionId).get();
      if (!mounted) return;
      if (!d.exists) {
        messenger.showSnackBar(const SnackBar(content: Text('Этого счёта больше нет')));
        return;
      }
      await showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        builder: (_) => DraggableScrollableSheet(
          initialChildSize: 0.85,
          minChildSize: 0.5,
          maxChildSize: 0.95,
          expand: false,
          builder: (_, c) => Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 12),
            child: ClosedCheckDetails(session: SessionModel.fromDoc(d), controller: c, actions: const []),
          ),
        ),
      );
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('Счёт не открылся. ${humanError(e)}')));
    }
  }
}

class _MarkTile extends StatelessWidget {
  final MarkRow mark;
  final VoidCallback onTap;
  const _MarkTile({super.key, required this.mark, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final m = mark;
    final where = [if (m.scannedAt != null) _time(m.scannedAt!), if (m.table.isNotEmpty) tableLabel(m.table)].join(', ');
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(22),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(18, 14, 16, 14),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(m.name.isEmpty ? 'Товар без названия' : m.name,
                  maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 16.5, height: 1.25, fontWeight: FontWeight.w700, letterSpacing: -0.2)),
              const SizedBox(height: 3),
              Text('№ ${m.serial}', maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 14, color: AppColors.textMuted)),
              const SizedBox(height: 8),
              Wrap(spacing: 10, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
                Row(mainAxisSize: MainAxisSize.min, children: [
                  Container(width: 9, height: 9, decoration: BoxDecoration(color: _tone(m.state), shape: BoxShape.circle)),
                  const SizedBox(width: 7),
                  Flexible(child: Text(m.state.label, style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600))),
                ]),
                if (where.isNotEmpty) Text(where, style: TextStyle(fontSize: 14, color: AppColors.textMuted)),
              ]),
              if (m.note.isNotEmpty) ...[
                const SizedBox(height: 6),
                Text(m.note, maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13.5, height: 1.35, color: AppColors.danger)),
              ],
            ]),
          ),
        ),
      ),
    );
  }
}
