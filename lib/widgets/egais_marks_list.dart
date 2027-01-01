import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/egais_bottles.dart';
import '../theme/app_colors.dart';
import 'list_search_field.dart';

/// Марки бутылок: серия и номер, где бутылка сейчас, полный код — по кнопке
/// «Скопировать». Длинный список показываем частями, ищем по номеру.
class EgaisMarksList extends StatefulWidget {
  const EgaisMarksList({super.key, required this.bottles, required this.acts, this.withName = false});

  /// Документы `egaisBottles`.
  final List<Map<String, dynamic>> bottles;

  /// Ответы по накладным (`settings/egaisActs`): принята ли, переведена ли в зал.
  final Map<String, dynamic> acts;

  /// Бутылки разные — подписываем названием.
  final bool withName;

  @override
  State<EgaisMarksList> createState() => _EgaisMarksListState();
}

class _EgaisMarksListState extends State<EgaisMarksList> {
  static const _page = 10;
  int _shown = _page;
  String _q = '';
  String? _copied;

  Future<void> _copy(String mark) async {
    await Clipboard.setData(ClipboardData(text: mark));
    // Сообщение внизу экрана закрыл бы сам лист — отмечаем галочкой.
    if (mounted) setState(() => _copied = mark);
  }

  @override
  Widget build(BuildContext context) {
    final muted = TextStyle(fontSize: 13, height: 1.35, color: AppColors.textMuted);
    final all = [for (final b in widget.bottles) (b: b, title: EgaisBottles.markTitle('${b['amc'] ?? ''}'), place: EgaisBottles.placeOf(b, widget.acts))]
      ..sort((a, b) => a.place.order != b.place.order ? a.place.order - b.place.order : a.title.compareTo(b.title));
    final list = [for (final x in all) if (searchMatches(_q, [x.title, '${x.b['amc']}', '${x.b['name']}', x.place.text])) x];
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (all.length > _page) ...[
        const SizedBox(height: 8),
        ListSearchField(hint: 'Номер марки', onChanged: (t) => setState(() {
              _q = t;
              _shown = _page;
            })),
      ],
      for (final x in list.take(_shown))
        Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Row(children: [
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                if (widget.withName) Text('${x.b['name'] ?? ''}', style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
                Text(x.title, style: const TextStyle(fontSize: 14.5, fontFeatures: [FontFeature.tabularFigures()])),
                Text(x.place.text, style: x.place.bad ? muted.copyWith(color: AppColors.danger) : muted),
              ]),
            ),
            IconButton(
              tooltip: _copied == '${x.b['amc']}' ? 'Код скопирован' : 'Скопировать код марки',
              constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
              onPressed: () => _copy('${x.b['amc']}'),
              icon: _copied == '${x.b['amc']}'
                  ? Icon(Icons.check_rounded, size: 20, color: AppColors.success)
                  : Icon(Icons.copy_rounded, size: 20, color: AppColors.textMuted),
            ),
          ]),
        ),
      if (list.isEmpty && _q.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 8), child: Text('Такой марки здесь нет', style: muted)),
      if (list.length > _shown)
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton(
            key: const ValueKey('egais-marks-more'),
            style: TextButton.styleFrom(padding: EdgeInsets.zero, minimumSize: const Size(48, 48)),
            onPressed: () => setState(() => _shown += 50),
            child: Text('Показать ещё: ${list.length - _shown}'),
          ),
        ),
    ]);
  }
}

/// Лист с марками: накладной или продукции торгового зала.
Future<void> showEgaisMarks(BuildContext context, {required String title, String note = '', required Stream<List<Map<String, dynamic>>> bottles, bool withName = false}) =>
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      constraints: const BoxConstraints(maxWidth: 560),
      builder: (_) => _MarksSheet(title: title, note: note, bottles: bottles, withName: withName),
    );

class _MarksSheet extends StatefulWidget {
  const _MarksSheet({required this.title, required this.note, required this.bottles, required this.withName});
  final String title, note;
  final Stream<List<Map<String, dynamic>>> bottles;
  final bool withName;

  @override
  State<_MarksSheet> createState() => _MarksSheetState();
}

class _MarksSheetState extends State<_MarksSheet> {
  late final _acts = EgaisBottles.acts();

  @override
  Widget build(BuildContext context) => SafeArea(
        top: false,
        child: Padding(
          padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
          child: StreamBuilder<List<Map<String, dynamic>>>(
            stream: widget.bottles,
            builder: (context, s) => StreamBuilder<Map<String, dynamic>>(
              stream: _acts,
              builder: (context, a) {
                final list = s.data;
                return ListView(shrinkWrap: true, padding: const EdgeInsets.fromLTRB(20, 0, 20, 20), children: [
                  Text(widget.title, style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700, height: 1.2)),
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      s.hasError
                          ? 'Марки не загрузились. Проверьте связь и откройте ещё раз.'
                          : list == null
                              ? 'Загружаю марки…'
                              : list.isEmpty
                                  ? (widget.note.isEmpty ? 'Марок этих бутылок касса пока не знает.' : widget.note)
                                  : 'Бутылок с марками: ${list.length}',
                      style: TextStyle(color: AppColors.textMuted, height: 1.4),
                    ),
                  ),
                  if (list != null && list.isNotEmpty) EgaisMarksList(bottles: list, acts: a.data ?? const {}, withName: widget.withName),
                ]);
              },
            ),
          ),
        ),
      );
}
