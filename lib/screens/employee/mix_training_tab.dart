import 'package:flutter/material.dart';

import '../../services/hookah/hookah_bible.dart';
import '../../theme/app_colors.dart';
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

/// «Забивка и жар»: схемы забивки, затем главы.
class _HeatPart extends StatelessWidget {
  const _HeatPart();

  @override
  Widget build(BuildContext context) {
    return ListView(
      key: const Key('mix-list-heat'),
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 32),
      children: [
        Text('Схемы забивки — в разрезе чаши. Ниже — жар, калауд и фольга, ход сеанса.',
            style: TextStyle(color: AppColors.textMuted)),
        const SizedBox(height: 10),
        LayoutBuilder(builder: (context, c) {
          final cols = c.maxWidth >= 560 ? 4 : 2;
          final w = (c.maxWidth - 10 * (cols - 1)) / cols;
          return Wrap(spacing: 10, runSpacing: 10, children: [
            for (final k in PackStyle.values) SizedBox(width: w, child: _PackCard(style: k)),
          ]);
        }),
        const SizedBox(height: 14),
        // Главы — тем же видом, что в других разделах (без своей прокрутки).
        for (final ch in kHookahHeat)
          StudyChapters(key: Key('mix-heat-${ch.id}'), prefix: 'mix', chapters: [ch], intro: '', embedded: true),
      ],
    );
  }
}

/// Способы забивки для схем.
enum PackStyle { fluffy, edges, layers, sectors }

extension PackStyleText on PackStyle {
  String get title => switch (this) {
        PackStyle.fluffy => 'Пушистая',
        PackStyle.edges => 'С отступом',
        PackStyle.layers => 'Слоями',
        PackStyle.sectors => 'Секторами',
      };
  String get note => switch (this) {
        PackStyle.fluffy => 'Светлый и смешанный лист: внасыпку до края, не прижимать.',
        PackStyle.edges => 'Тёмный лист: на 2–3 мм ниже края, воздух под фольгой.',
        PackStyle.layers => 'Жаростойкий сверху, нежный снизу, холодок — на дно.',
        PackStyle.sectors => 'Каждая доля — своим сектором: вкус меняется по ходу.',
      };
}

class _PackCard extends StatelessWidget {
  final PackStyle style;
  const _PackCard({required this.style});

  @override
  Widget build(BuildContext context) {
    return Container(
      key: Key('mix-pack-${style.name}'),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        AspectRatio(
          aspectRatio: 1.35,
          child: CustomPaint(
            painter: PackPainter(style,
                line: AppColors.textMuted, a: AppColors.brass, b: AppColors.primary, c: AppColors.success),
          ),
        ),
        const SizedBox(height: 6),
        Text(style.title, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 15)),
        const SizedBox(height: 2),
        Text(style.note, style: TextStyle(color: AppColors.textMuted, fontSize: 12, height: 1.3)),
      ]),
    );
  }
}

/// Разрез чаши: стенки, отверстие в центре, табак и фольга/калауд сверху.
class PackPainter extends CustomPainter {
  final PackStyle style;
  final Color line;
  final Color a;
  final Color b;
  final Color c;
  PackPainter(this.style, {required this.line, required this.a, required this.b, required this.c});

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width, h = size.height;
    final top = h * 0.30, bottom = h * 0.86;
    final left = w * 0.10, right = w * 0.90;
    final inL = w * 0.24, inR = w * 0.76;
    // Внутренняя полость чаши (трапеция).
    final cup = Path()
      ..moveTo(left, top)
      ..lineTo(inL, bottom)
      ..lineTo(inR, bottom)
      ..lineTo(right, top)
      ..close();
    final fill = Paint()..style = PaintingStyle.fill;
    final stroke = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2
      ..color = line
      ..strokeJoin = StrokeJoin.round;

    canvas.save();
    canvas.clipPath(cup);
    double level = top; // верх табака
    switch (style) {
      case PackStyle.fluffy:
        level = top;
        _crumbs(canvas, Rect.fromLTRB(left, level, right, bottom), fill..color = a.withValues(alpha: .85), loose: true);
      case PackStyle.edges:
        level = top + h * 0.06;
        _crumbs(canvas, Rect.fromLTRB(left, level, right, bottom), fill..color = b.withValues(alpha: .80),
            loose: false);
      case PackStyle.layers:
        level = top;
        final mid = top + (bottom - top) * 0.45;
        final low = top + (bottom - top) * 0.78;
        _crumbs(canvas, Rect.fromLTRB(left, top, right, mid), fill..color = b.withValues(alpha: .85), loose: true);
        _crumbs(canvas, Rect.fromLTRB(left, mid, right, low), fill..color = a.withValues(alpha: .85), loose: true);
        _crumbs(canvas, Rect.fromLTRB(left, low, right, bottom), fill..color = c.withValues(alpha: .75), loose: true);
      case PackStyle.sectors:
        level = top;
        final third = (right - left) / 3;
        _crumbs(canvas, Rect.fromLTRB(left, top, left + third, bottom), fill..color = a.withValues(alpha: .85),
            loose: true);
        _crumbs(
            canvas, Rect.fromLTRB(left + third, top, left + 2 * third, bottom), fill..color = b.withValues(alpha: .85),
            loose: true);
        _crumbs(canvas, Rect.fromLTRB(left + 2 * third, top, right, bottom), fill..color = c.withValues(alpha: .75),
            loose: true);
    }
    canvas.restore();

    // Центральная «юбка» фанела.
    final cx = w / 2;
    final skirt = Path()
      ..moveTo(cx - w * 0.06, bottom)
      ..lineTo(cx - w * 0.03, bottom - h * 0.22)
      ..lineTo(cx + w * 0.03, bottom - h * 0.22)
      ..lineTo(cx + w * 0.06, bottom);
    canvas.drawPath(skirt, Paint()..color = line.withValues(alpha: .35));
    canvas.drawPath(skirt, stroke);
    canvas.drawPath(cup, stroke);
    // Внешний край чаши и ножка.
    canvas.drawLine(Offset(left - w * 0.05, top), Offset(left, top), stroke);
    canvas.drawLine(Offset(right, top), Offset(right + w * 0.05, top), stroke);
    canvas.drawLine(Offset(cx - w * 0.04, bottom), Offset(cx - w * 0.04, h * 0.98), stroke);
    canvas.drawLine(Offset(cx + w * 0.04, bottom), Offset(cx + w * 0.04, h * 0.98), stroke);
    // Фольга/калауд и угли.
    final foil = top - h * 0.03;
    canvas.drawLine(Offset(left - w * 0.05, foil), Offset(right + w * 0.05, foil), stroke..strokeWidth = 2.5);
    stroke.strokeWidth = 2;
    final coal = Paint()..color = line.withValues(alpha: .75);
    final cs = h * 0.13;
    for (final x in [0.30, 0.50, 0.70]) {
      canvas.drawRRect(
          RRect.fromRectAndRadius(Rect.fromLTWH(w * x - cs / 2, foil - cs - 2, cs, cs), const Radius.circular(3)),
          coal);
    }
    // Отступ — подпись стрелкой «2–3 мм».
    if (style == PackStyle.edges) {
      final y1 = foil + 2, y2 = top + h * 0.06;
      final x = right - w * 0.10;
      final arrow = Paint()
        ..color = b
        ..strokeWidth = 1.6;
      canvas.drawLine(Offset(x, y1), Offset(x, y2), arrow);
      canvas.drawLine(Offset(x - 4, y1 + 4), Offset(x, y1), arrow);
      canvas.drawLine(Offset(x + 4, y1 + 4), Offset(x, y1), arrow);
    }
  }

  /// «Крошка» табака: мелкие кружки; рыхлая — с промежутками.
  void _crumbs(Canvas canvas, Rect r, Paint p, {required bool loose}) {
    final step = loose ? 7.0 : 5.0;
    final rad = loose ? 2.6 : 2.8;
    var row = 0;
    for (var y = r.top + rad; y < r.bottom + rad; y += step * 0.85, row++) {
      for (var x = r.left + (row.isOdd ? step / 2 : 0); x < r.right; x += step) {
        canvas.drawCircle(Offset(x, y), rad, p);
      }
    }
  }

  @override
  bool shouldRepaint(PackPainter old) => old.style != style || old.line != line || old.a != a;
}
