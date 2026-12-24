import 'package:flutter/material.dart';

import '../../services/hookah/hookah_bible.dart';
import '../../services/hookah/packing.dart';
import '../../theme/app_colors.dart';
import '../../theme/app_theme.dart';
import '../../widgets/bowl_cutaway.dart';
import 'bar_training_tab.dart' show StudyChapters, StudyExam;

/// Разделы «Обучения» полки миксов.
enum MixStudy { basics, heat, mixing, service, exam }

extension on MixStudy {
  String get label => switch (this) {
        MixStudy.basics => 'Основы',
        MixStudy.heat => 'Забивка и жар',
        MixStudy.mixing => 'Миксы',
        MixStudy.service => 'Сервис',
        MixStudy.exam => 'Экзамен',
      };
}

/// Вкладка «Обучение» полки миксов — «Библия мастера миксов»: устройство,
/// угли, забивка со схемами, миксы, сервис и безопасность, экзамен.
/// Без интернета; итог экзамена пишется, если известен сотрудник.
class MixTrainingTab extends StatefulWidget {
  final String? employeeId;
  final String employeeName;
  final MixStudy initial;
  const MixTrainingTab({super.key, this.employeeId, this.employeeName = '', this.initial = MixStudy.basics});

  @override
  State<MixTrainingTab> createState() => _MixTrainingTabState();
}

class _MixTrainingTabState extends State<MixTrainingTab> with AutomaticKeepAliveClientMixin {
  late MixStudy _part = widget.initial;

  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return DefaultTextStyle.merge(
      style: TextStyle(color: AppColors.textPrimary),
      child: Column(children: [
        SingleChildScrollView(
          key: const Key('mix-study-parts'),
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
          child: Row(children: [
            for (final p in MixStudy.values)
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: ChoiceChip(
                  key: Key('mix-study-${p.name}'),
                  label: Text(p.label),
                  selected: _part == p,
                  onSelected: (_) => setState(() => _part = p),
                ),
              ),
          ]),
        ),
        Expanded(
          child: switch (_part) {
            MixStudy.basics => const StudyChapters(
                key: Key('mix-list-basics'),
                prefix: 'mix',
                chapters: kHookahBasics,
                intro: 'Как устроен кальян, какой бывает лист, чаши, угли и вода.'),
            MixStudy.heat => const _HeatPart(),
            MixStudy.mixing => const StudyChapters(
                key: Key('mix-list-mixing'),
                prefix: 'mix',
                chapters: kHookahMixing,
                intro: 'Доли на 10 частей, проверенные пары вкусов и разговор с гостем.'),
            MixStudy.service => const StudyChapters(
                key: Key('mix-list-service'),
                prefix: 'mix',
                chapters: kHookahService,
                intro: 'Подача, мойка, безопасность и возраст гостя.'),
            MixStudy.exam => StudyExam(
                employeeId: widget.employeeId,
                employeeName: widget.employeeName,
                track: 'mix',
                title: 'Экзамен мастера миксов',
                about: 'устройство, угли и жар, забивка, миксы, сервис и безопасность',
                build: (n) => HookahExam.build(count: n),
                passMark: HookahExam.passMark,
              ),
          },
        ),
      ]),
    );
  }
}

/// «Забивка и жар»: схемы забивки, чаши, затем главы.
class _HeatPart extends StatelessWidget {
  const _HeatPart();

  @override
  Widget build(BuildContext context) {
    final big = MediaQuery.textScalerOf(context).scale(10) > 13;
    // Ряды одной высоты; одинокая последняя карточка — во всю ширину.
    Widget grid(List<Widget Function(bool wide)> cards) => LayoutBuilder(builder: (context, c) {
          final cols = c.maxWidth >= 560 ? 3 : (big ? 1 : 2);
          return Column(children: [
            for (var i = 0; i < cards.length; i += cols)
              Padding(
                padding: EdgeInsets.only(top: i == 0 ? 0 : 10),
                child: cols == 2 && i + 1 == cards.length
                    ? SizedBox(width: double.infinity, child: cards[i](true))
                    : IntrinsicHeight(
                        child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                          for (var k = i; k < i + cols; k++) ...[
                            if (k > i) const SizedBox(width: 10),
                            Expanded(child: k < cards.length ? cards[k](false) : const SizedBox()),
                          ],
                        ]),
                      ),
              ),
          ]);
        });
    List<Widget Function(bool)> packs(bool rated) => [
          for (final e in kPacking.entries)
            if (e.value.rated == rated) (wide) => _PackCard(style: e.key, wide: wide),
        ];
    return ListView(
      key: const Key('mix-list-heat'),
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 32),
      children: [
        const _HeatHead('Как уложить', 'Плотность и отступ от углей меняют вкус, крепость, дым и время. Нажмите на схему — как сделать и для чего.'),
        grid(packs(true)),
        const _HeatHead('Как разложить микс', 'Укладка та же, а вкус в чаше ведёт себя по-разному.'),
        grid(packs(false)),
        const _HeatHead('Чаши в разрезе', 'От формы зависит, куда уходит сироп и как идёт жар.'),
        grid([for (final b in BowlShape.values) (wide) => _BowlCard(shape: b, wide: wide)]),
        const SizedBox(height: 18),
        // Главы — тем же видом, что в других разделах (без своей прокрутки).
        for (final ch in kHookahHeat)
          StudyChapters(key: Key('mix-heat-${ch.id}'), prefix: 'mix', chapters: [ch], intro: '', embedded: true),
      ],
    );
  }
}

class _HeatHead extends StatelessWidget {
  final String title, text;
  const _HeatHead(this.title, this.text);

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 14, bottom: 10),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(title, style: AppFonts.display(22)),
          const SizedBox(height: 2),
          Text(text, style: TextStyle(color: AppColors.textMuted, fontSize: 13, height: 1.35)),
        ]),
      );
}

/// Рисунок над текстом, а у широкой карточки — слева от него.
Widget _split(bool wide, Widget picture, List<Widget> text) {
  final column = Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: text);
  return wide
      ? Row(children: [Expanded(child: picture), const SizedBox(width: 14), Expanded(child: column)])
      : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [picture, const SizedBox(height: 8), column]);
}

Color _bitterColor(int n) => switch (n) { 1 => AppColors.success, 2 => AppColors.warning, _ => AppColors.danger };

class _PackCard extends StatelessWidget {
  final PackStyle style;
  final bool wide;
  const _PackCard({required this.style, this.wide = false});

  @override
  Widget build(BuildContext context) {
    final p = kPacking[style]!;
    return Material(
      key: Key('mix-pack-${style.name}'),
      color: AppColors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: AppColors.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => _showPack(context, style),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
          child: _split(wide, BowlCutaway(pack: style, ink: AppColors.textMuted), [
            Text(p.title, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 15)),
            const SizedBox(height: 2),
            Text(p.rated ? p.note : p.effect, style: TextStyle(color: AppColors.textMuted, fontSize: 12, height: 1.3)),
            if (p.rated) ...[
              const SizedBox(height: 8),
              for (final (name, n) in p.scales) _Scale(name, n),
              const SizedBox(height: 4),
              Text.rich(
                TextSpan(text: 'Риск горечи: ', children: [
                  TextSpan(text: p.bitterText, style: TextStyle(color: _bitterColor(p.bitter), fontWeight: FontWeight.w600)),
                ]),
                style: TextStyle(color: AppColors.textMuted, fontSize: 12),
              ),
            ],
          ]),
        ),
      ),
    );
  }
}

/// «Вкус ●●●●○».
class _Scale extends StatelessWidget {
  final String name;
  final int value;
  final double size;
  const _Scale(this.name, this.value, {this.size = 12});

  @override
  Widget build(BuildContext context) => Semantics(
        label: '$name: $value из 5',
        excludeSemantics: true,
        child: Padding(
          padding: EdgeInsets.symmetric(vertical: size / 6),
          child: Row(children: [
            Expanded(child: Text(name, style: TextStyle(fontSize: size), maxLines: 1, overflow: TextOverflow.ellipsis)),
            for (var i = 0; i < 5; i++)
              Container(
                width: size * .75,
                height: size * .42,
                margin: const EdgeInsets.only(left: 3),
                decoration: BoxDecoration(
                  color: i < value ? AppColors.brass : AppColors.border,
                  borderRadius: BorderRadius.circular(size),
                ),
              ),
          ]),
        ),
      );
}

class _BowlCard extends StatelessWidget {
  final BowlShape shape;
  final bool wide;
  const _BowlCard({required this.shape, this.wide = false});

  @override
  Widget build(BuildContext context) {
    final (title, text) = kBowlShapes[shape]!;
    return Container(
      key: Key('mix-bowl-${shape.name}'),
      padding: EdgeInsets.fromLTRB(12, wide ? 12 : 0, 12, 12),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: AppColors.border),
      ),
      // Без углей сверху пусто — срезаем это место.
      child: _split(wide, ClipRect(
          child: Align(
            alignment: Alignment.bottomCenter,
            heightFactor: .78,
            child: BowlCutaway(shape: shape, ink: AppColors.textMuted),
          ),
        ), [
        Text(title, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 15)),
        const SizedBox(height: 2),
        Text(text, style: TextStyle(color: AppColors.textMuted, fontSize: 12, height: 1.3)),
      ]),
    );
  }
}

/// Схема крупно: как уложить, для чего и на что влияет.
Future<void> _showPack(BuildContext context, PackStyle style) {
  final p = kPacking[style]!;
  Widget part(String title, Widget child) => Padding(
        padding: const EdgeInsets.only(top: 14),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(title, style: TextStyle(color: AppColors.accent, fontWeight: FontWeight.w700, fontSize: 13)),
          const SizedBox(height: 4),
          child,
        ]),
      );
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    backgroundColor: AppColors.surface,
    constraints: const BoxConstraints(maxWidth: 560),
    builder: (context) => SingleChildScrollView(
      key: const Key('mix-pack-sheet'),
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 28),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 360),
            child: BowlCutaway(pack: style, labels: true, ink: AppColors.textMuted),
          ),
        ),
        const SizedBox(height: 10),
        Text(p.title, style: AppFonts.display(28)),
        Text(p.note, style: TextStyle(color: AppColors.textMuted, height: 1.35)),
        part('На что влияет', Text(p.effect, style: const TextStyle(height: 1.4))),
        if (p.rated) ...[
          const SizedBox(height: 8),
          for (final (name, n) in p.scales) _Scale(name, n, size: 15),
          const SizedBox(height: 6),
          Text('Риск горечи: ${p.bitterText}', style: TextStyle(color: _bitterColor(p.bitter), fontWeight: FontWeight.w600)),
        ],
        part(
          'Как сделать',
          Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            for (final (i, h) in p.how.indexed)
              Padding(padding: const EdgeInsets.only(bottom: 4), child: Text('${i + 1}. $h', style: const TextStyle(height: 1.4))),
          ]),
        ),
        part('Для чего подходит', Text(p.fits, style: const TextStyle(height: 1.4))),
        if (p.rated)
          Padding(
            padding: const EdgeInsets.only(top: 14),
            child: Text('Оценки — ориентир: многое решают лист, чаша и жар.', style: TextStyle(color: AppColors.textMuted, fontSize: 12)),
          ),
      ]),
    ),
  );
}
