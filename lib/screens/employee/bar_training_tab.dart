import 'package:flutter/material.dart';

import '../../services/bar/bar_atlas_more.dart';
import '../../services/bar/bar_bible.dart';
import '../../services/bar/bar_photos.dart';
import '../../services/bar/bar_shelf.dart';
import '../../services/bar/cocktail_engine.dart';
import '../../services/bar/cocktails.dart';
import '../../services/bar/training_results.dart';
import '../../theme/app_colors.dart';
import '../../theme/app_theme.dart';
import '../../widgets/bar_atlas.dart';
import 'bar_shelf_screen.dart' show CocktailSheet;

/// Разделы «Обучения» барной полки.
enum BarStudy { drinks, mixing, glasses, tools, exam }

extension on BarStudy {
  String get label => switch (this) {
        BarStudy.drinks => 'Напитки',
        BarStudy.mixing => 'Смешивание',
        BarStudy.glasses => 'Бокалы',
        BarStudy.tools => 'Инструменты',
        BarStudy.exam => 'Экзамен',
      };
}

/// Вкладка «Обучение» — «Библия бармена»: справочник, основы смешивания,
/// атлас бокалов и инструментов, экзамен. Всё работает без интернета; итог
/// экзамена пишется, если известен сотрудник.
class BarTrainingTab extends StatefulWidget {
  final List<BarItem> shelf;
  final String? employeeId;
  final String employeeName;
  final BarStudy initial;
  const BarTrainingTab({
    super.key,
    required this.shelf,
    this.employeeId,
    this.employeeName = '',
    this.initial = BarStudy.drinks,
  });

  @override
  State<BarTrainingTab> createState() => _BarTrainingTabState();
}

class _BarTrainingTabState extends State<BarTrainingTab> with AutomaticKeepAliveClientMixin {
  late BarStudy _part = widget.initial;

  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final have = CocktailEngine.haveFrom([for (final i in widget.shelf) (kind: i.kind, inStock: i.inStock)]);
    return DefaultTextStyle.merge(
      style: TextStyle(color: AppColors.textPrimary),
      child: Column(children: [
        SingleChildScrollView(
          key: const Key('bar-study-parts'),
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
          child: Row(children: [
            for (final p in BarStudy.values)
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: ChoiceChip(
                  key: Key('bar-study-${p.name}'),
                  label: Text(p.label),
                  selected: _part == p,
                  onSelected: (_) => setState(() => _part = p),
                ),
              ),
          ]),
        ),
        Expanded(
          child: switch (_part) {
            BarStudy.drinks =>
              const StudyChapters(key: Key('bar-list-drinks'), chapters: kBarEncyclopedia, intro: _drinksIntro),
            BarStudy.mixing => StudyChapters(
                key: const Key('bar-list-mixing'), chapters: [..._methodsChapter(), ...kBarMixology], intro: _mixIntro),
            BarStudy.glasses => _Glasses(have: have),
            BarStudy.tools => const _Tools(),
            BarStudy.exam => StudyExam(
                employeeId: widget.employeeId,
                employeeName: widget.employeeName,
                track: 'bar',
                title: 'Экзамен бармена',
                about: 'напитки, смешивание, сервис и классические рецепты',
                build: (n) => BarExam.build(count: n),
                passMark: BarExam.passMark,
              ),
          },
        ),
      ]),
    );
  }

  static const _drinksIntro = 'Что за напиток, из чего, как подают и что с ним смешивают. Без марок — виды и стили.';
  static const _mixIntro = 'Как устроен коктейль: методы, баланс, лёд, гарнир, рабочее место и сервис.';

  static List<BibleChapter> _methodsChapter() => [
        BibleChapter('methods', 'Методы приготовления', 'Шесть способов, которыми делают коктейли в рецептах кассы.', [
          for (final m in BarMethod.values) '${m.label}: ${m.how}',
        ]),
      ];
}

// ═════════════════════════════════════════════════════════════════════
/// Список глав справочника (бар и полка миксов).
class StudyChapters extends StatelessWidget {
  final List<BibleChapter> chapters;
  final String intro;

  /// Начало ключей виджетов: «bar» или «mix».
  final String prefix;

  /// Внутри другого списка: без своей прокрутки и отступов.
  final bool embedded;
  const StudyChapters(
      {super.key, required this.chapters, required this.intro, this.prefix = 'bar', this.embedded = false});

  @override
  Widget build(BuildContext context) {
    final children = <Widget>[
      if (intro.isNotEmpty) ...[
        Text(intro, style: TextStyle(color: AppColors.textMuted)),
        const SizedBox(height: 10),
      ],
      for (final c in chapters)
        Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: Material(
            color: AppColors.surface,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
              side: BorderSide(color: AppColors.border),
            ),
            clipBehavior: Clip.antiAlias,
            child: Theme(
              data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
              child: ExpansionTile(
                key: Key('$prefix-ch-${c.id}'),
                tilePadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
                childrenPadding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
                title: Text(c.title, style: AppFonts.display(20)),
                subtitle: Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Text(c.lead, style: TextStyle(color: AppColors.textMuted, fontSize: 13)),
                ),
                children: [
                  for (final p in c.points)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Padding(
                          padding: const EdgeInsets.only(top: 7, right: 10),
                          child: Container(
                            width: 6,
                            height: 6,
                            decoration: BoxDecoration(color: AppColors.brass, shape: BoxShape.circle),
                          ),
                        ),
                        Expanded(child: Text(p, style: const TextStyle(height: 1.35))),
                      ]),
                    ),
                ],
              ),
            ),
          ),
        ),
    ];
    if (embedded) return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children);
    return ListView(padding: const EdgeInsets.fromLTRB(16, 4, 16, 32), children: children);
  }
}

// ═════════════════════════════════════════════════════════════════════
class _Glasses extends StatelessWidget {
  final Set<String> have;
  const _Glasses({required this.have});

  @override
  Widget build(BuildContext context) {
    return ListView(
      key: const Key('bar-list-glasses'),
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 32),
      children: [
        Text('Какой бокал для чего. Нажмите на коктейль — откроется рецепт.',
            style: TextStyle(color: AppColors.textMuted)),
        const SizedBox(height: 4),
        for (final sec in kGlassSections) ...[
          _AtlasHeader(sec.title),
          for (final it in sec.items)
            if (it.glass != null)
              _GlassCard(info: kGlassAtlas.firstWhere((g) => g.glass == it.glass), have: have)
            else
              _ItemCard(item: it, tint: AppColors.brass),
        ],
      ],
    );
  }
}

class _GlassCard extends StatelessWidget {
  final GlassInfo info;
  final Set<String> have;
  const _GlassCard({required this.info, required this.have});

  @override
  Widget build(BuildContext context) {
    final examples = kCocktails.where((c) => c.glass == info.glass).take(5).toList();
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Container(
        key: Key('bar-glass-${info.glass.name}'),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: AppColors.surface,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: AppColors.border),
        ),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          _AtlasTile(
            photo: kGlassPhotos[info.glass],
            tint: AppColors.brass,
            drawing: GlassPicture(glass: info.glass, size: 76, color: AppColors.brass),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(info.glass.label, style: AppFonts.display(20)),
              Text(info.volume, style: TextStyle(color: AppColors.brass, fontWeight: FontWeight.w600, fontSize: 13)),
              const SizedBox(height: 4),
              Text(info.use, style: const TextStyle(fontSize: 13, height: 1.35)),
              if (examples.isNotEmpty) ...[
                const SizedBox(height: 8),
                Wrap(spacing: 6, runSpacing: 6, children: [
                  for (final c in examples)
                    ActionChip(
                      visualDensity: VisualDensity.compact,
                      label: Text(c.name, style: const TextStyle(fontSize: 12)),
                      onPressed: () => showModalBottomSheet<void>(
                        context: context,
                        isScrollControlled: true,
                        useSafeArea: true,
                        builder: (_) => CocktailSheet(cocktail: c, have: have),
                      ),
                    ),
                ]),
              ],
            ]),
          ),
        ]),
      ),
    );
  }
}

/// Заголовок раздела атласа: «Лёд», «Пиво»…
class _AtlasHeader extends StatelessWidget {
  final String title;
  const _AtlasHeader(this.title);

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(2, 14, 2, 8),
        child: Text(title.toUpperCase(),
            style: TextStyle(color: AppColors.brass, fontSize: 12, fontWeight: FontWeight.w700, letterSpacing: 1.2)),
      );
}

/// Карточка атласа без коктейлей: фото, название, размер, для чего.
class _ItemCard extends StatelessWidget {
  final AtlasItem item;
  final Color tint;
  final Widget? drawing;
  const _ItemCard({required this.item, required this.tint, this.drawing});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Container(
        key: Key('bar-tool-${item.tool?.name ?? item.asset}'),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: AppColors.surface,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: AppColors.border),
        ),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          _AtlasTile(
            photo: BarPhoto(item.path),
            tint: tint,
            drawing: drawing ?? Icon(Icons.local_bar_outlined, size: 40, color: tint),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(item.name, style: AppFonts.display(19)),
              if (item.size.isNotEmpty)
                Text(item.size, style: TextStyle(color: AppColors.brass, fontWeight: FontWeight.w600, fontSize: 13)),
              const SizedBox(height: 4),
              Text(item.use, style: const TextStyle(fontSize: 13, height: 1.35)),
            ]),
          ),
        ]),
      ),
    );
  }
}

/// Квадрат атласа: фото (если есть свободный снимок) или рисунок.
class _AtlasTile extends StatelessWidget {
  final BarPhoto? photo;
  final Color tint;
  final Widget drawing;
  const _AtlasTile({required this.photo, required this.tint, required this.drawing});

  @override
  Widget build(BuildContext context) {
    const side = 104.0;
    final ph = photo;
    return ClipRRect(
      borderRadius: BorderRadius.circular(14),
      child: Container(
        width: side,
        height: side,
        color: ph == null ? tint.withValues(alpha: .08) : const Color(0xFF0B0A09),
        foregroundDecoration: ph == null
            ? null
            : BoxDecoration(
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: tint.withValues(alpha: .22)),
              ),
        alignment: Alignment.center,
        child: ph == null
            ? drawing
            : Image.asset(
                ph.asset,
                width: side,
                height: side,
                fit: BoxFit.cover,
                filterQuality: FilterQuality.medium,
                cacheWidth: 320,
                errorBuilder: (_, e, s) => drawing,
              ),
      ),
    );
  }
}

// ═════════════════════════════════════════════════════════════════════
class _Tools extends StatelessWidget {
  const _Tools();

  @override
  Widget build(BuildContext context) {
    return ListView(
      key: const Key('bar-list-tools'),
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 32),
      children: [
        Text('Инструменты барной станции и зачем каждый нужен.', style: TextStyle(color: AppColors.textMuted)),
        const SizedBox(height: 10),
        for (final sec in kToolSections) ...[
          _AtlasHeader(sec.title),
          for (final it in sec.items)
            _ItemCard(
              item: it,
              tint: AppColors.primary,
              drawing: it.tool == null ? null : ToolPicture(tool: it.tool!, size: 76, color: AppColors.primary),
            ),
        ],
      ],
    );
  }
}

// ═════════════════════════════════════════════════════════════════════
// Экзамен
// ═════════════════════════════════════════════════════════════════════
/// Экзамен: вопросы с объяснением, итог — в «Обучение» сотрудника.
class StudyExam extends StatefulWidget {
  final String? employeeId;
  final String employeeName;

  /// «bar» или «mix» — дорожка итога и начало ключей виджетов.
  final String track;
  final String title;
  final String about;
  final List<ExamQuestion> Function(int count) build;
  final int Function(int count) passMark;
  const StudyExam({
    super.key,
    required this.employeeId,
    required this.employeeName,
    required this.track,
    required this.title,
    required this.about,
    required this.build,
    required this.passMark,
  });

  @override
  State<StudyExam> createState() => _StudyExamState();
}

class _StudyExamState extends State<StudyExam> {
  String get _p => widget.track;

  static const _count = 10;
  List<ExamQuestion>? _qs;
  int _i = 0;
  int _right = 0;
  int? _picked;
  bool _saved = false;
  String? _saveError;
  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  late final Stream<TrainingResult?>? _best$ =
      widget.employeeId == null ? null : TrainingResults.watch(widget.employeeId!, widget.track);

  void _start() => setState(() {
        _qs = widget.build(_count);
        _i = 0;
        _right = 0;
        _picked = null;
        _saved = false;
        _saveError = null;
      });

  void _pick(int k) {
    if (_picked != null) return;
    setState(() {
      _picked = k;
      if (k == _qs![_i].answer) _right++;
    });
    // На маленьком экране объяснение и «Дальше» — ниже: докрутить к ним.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      _scroll.animateTo(_scroll.position.maxScrollExtent,
          duration: const Duration(milliseconds: 250), curve: Curves.easeOut);
    });
  }

  void _next() {
    setState(() {
      _i++;
      _picked = null;
    });
    if (_scroll.hasClients) _scroll.jumpTo(0);
    if (_i >= _qs!.length) _save();
  }

  Future<void> _save() async {
    final id = widget.employeeId;
    if (id == null || _saved) return;
    _saved = true;
    try {
      await TrainingResults.record(
        employeeId: id,
        name: widget.employeeName,
        track: widget.track,
        score: _right,
        total: _qs!.length,
        passed: _right >= widget.passMark(_qs!.length),
      );
    } catch (_) {
      if (mounted) setState(() => _saveError = 'Результат не сохранился — нет связи. Пройдите ещё раз позже.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final qs = _qs;
    if (qs == null) return _intro();
    if (_i >= qs.length) return _finish(qs.length);
    final q = qs[_i];
    return ListView(
      key: Key('$_p-exam'),
      controller: _scroll,
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 32),
      children: [
        Row(children: [
          Text('Вопрос ${_i + 1} из ${qs.length}', style: AppFonts.overline),
          const Spacer(),
          Text('верно: $_right', style: TextStyle(color: AppColors.success, fontWeight: FontWeight.w600)),
        ]),
        const SizedBox(height: 6),
        ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: LinearProgressIndicator(value: (_i + (_picked == null ? 0 : 1)) / qs.length, minHeight: 6),
        ),
        const SizedBox(height: 16),
        Text(q.text, key: Key('$_p-exam-q'), style: AppFonts.display(22)),
        const SizedBox(height: 14),
        for (var k = 0; k < q.options.length; k++) _option(q, k),
        if (_picked != null) ...[
          const SizedBox(height: 6),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: (_picked == q.answer ? AppColors.success : AppColors.danger).withValues(alpha: .08),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Text(
              '${_picked == q.answer ? 'Верно.' : 'Неверно. Правильно: ${q.options[q.answer]}.'} ${q.why}',
              key: Key('$_p-exam-why'),
            ),
          ),
          const SizedBox(height: 12),
          FilledButton(
            key: Key('$_p-exam-next'),
            onPressed: _next,
            style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
            child: Text(_i + 1 < qs.length ? 'Дальше' : 'Результат'),
          ),
        ],
      ],
    );
  }

  Widget _option(ExamQuestion q, int k) {
    final picked = _picked;
    Color border = AppColors.border;
    Color? bg;
    IconData? icon;
    if (picked != null) {
      if (k == q.answer) {
        border = AppColors.success;
        bg = AppColors.success.withValues(alpha: .10);
        icon = Icons.check_circle;
      } else if (k == picked) {
        border = AppColors.danger;
        bg = AppColors.danger.withValues(alpha: .10);
        icon = Icons.cancel;
      }
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: bg ?? AppColors.surface,
        shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12), side: BorderSide(color: border, width: 1.4)),
        child: InkWell(
          key: Key('$_p-exam-opt-$k'),
          borderRadius: BorderRadius.circular(12),
          onTap: picked == null ? () => _pick(k) : null,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 52),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              child: Row(children: [
                Expanded(child: Text(q.options[k], style: const TextStyle(fontSize: 15))),
                if (icon != null) Icon(icon, color: border, size: 20),
              ]),
            ),
          ),
        ),
      ),
    );
  }

  Widget _intro() {
    return ListView(
      key: Key('$_p-exam-intro'),
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
      children: [
        Text(widget.title, style: AppFonts.display(26)),
        const SizedBox(height: 6),
        Text(
          '$_count вопросов: ${widget.about}. '
          'Сдан — от ${widget.passMark(_count)} верных. После каждого ответа — объяснение. '
          'Вопросы каждый раз новые.',
          style: const TextStyle(height: 1.4),
        ),
        const SizedBox(height: 14),
        if (_best$ != null)
          StreamBuilder<TrainingResult?>(
            stream: _best$,
            builder: (context, snap) {
              final r = snap.data;
              if (r == null) return const SizedBox.shrink();
              return Padding(
                padding: const EdgeInsets.only(bottom: 14),
                child: Text(
                  r.passed
                      ? 'Экзамен сдан. Лучший результат: ${r.best} из ${r.total}, попыток: ${r.attempts}.'
                      : 'Лучший результат: ${r.best} из ${r.total}, попыток: ${r.attempts}. Нужно ${widget.passMark(r.total)}.',
                  style:
                      TextStyle(color: r.passed ? AppColors.success : AppColors.textMuted, fontWeight: FontWeight.w600),
                ),
              );
            },
          ),
        FilledButton.icon(
          key: Key('$_p-exam-start'),
          onPressed: _start,
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
          icon: const Icon(Icons.school_outlined),
          label: const Text('Начать экзамен'),
        ),
      ],
    );
  }

  Widget _finish(int total) {
    final pass = _right >= widget.passMark(total);
    return ListView(
      key: Key('$_p-exam-done'),
      padding: const EdgeInsets.fromLTRB(16, 24, 16, 32),
      children: [
        Icon(pass ? Icons.emoji_events_outlined : Icons.menu_book_outlined,
            size: 56, color: pass ? AppColors.brass : AppColors.textMuted),
        const SizedBox(height: 10),
        Text('$_right из $total', textAlign: TextAlign.center, style: AppFonts.display(40)),
        const SizedBox(height: 6),
        Text(
          pass
              ? 'Экзамен сдан!'
              : 'Пока не сдан — нужно ${widget.passMark(total)} верных. Перечитайте разделы и попробуйте снова.',
          key: Key('$_p-exam-verdict'),
          textAlign: TextAlign.center,
          style: TextStyle(
              fontSize: 16, fontWeight: FontWeight.w600, color: pass ? AppColors.success : AppColors.textPrimary),
        ),
        if (_saveError != null) ...[
          const SizedBox(height: 10),
          Text(_saveError!, textAlign: TextAlign.center, style: TextStyle(color: AppColors.danger)),
        ],
        const SizedBox(height: 18),
        FilledButton(
          key: Key('$_p-exam-again'),
          onPressed: _start,
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
          child: const Text('Пройти ещё раз'),
        ),
      ],
    );
  }
}
