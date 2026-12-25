import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/session_model.dart';
import '../theme/app_colors.dart';
import '../utils/serve_marks.dart';

/// Кружок «подано» слева у строки счёта. Пустой — ещё не у гостя, с
/// колокольчиком — готово, пора нести, зелёный с галочкой — подано. Дуга —
/// подана часть («2 из 3»). Нажатие ставит и снимает отметку.
class ServeMark extends StatelessWidget {
  final OrderItem item;

  /// null — отмечать пока нечего (не отправлено на кухню, ждёт курса).
  final VoidCallback? onTap;

  /// Место под кружок: на узком экране терминала — меньше.
  final double width;
  const ServeMark({super.key, required this.item, this.onTap, this.width = 48});

  static const double _d = 26;

  @override
  Widget build(BuildContext context) {
    final done = item.served > 0 && item.served >= item.qty;
    final ready = !done && item.toServe > 0;
    final off = onTap == null && !done;
    final part = !done && item.qty > 0 ? item.served / item.qty : 0.0;
    final line = off ? AppColors.border : (ready ? AppColors.success : AppColors.textMuted);
    final tip = done
        ? 'Подано гостю. Нажмите, чтобы снять отметку'
        : off
            ? 'Ещё не ушло в работу'
            : 'Отметить: подано гостю';
    return Semantics(
      button: onTap != null,
      checked: done,
      label: 'Подано гостю: ${item.displayName}',
      child: Tooltip(
        message: tip,
        waitDuration: const Duration(milliseconds: 600),
        excludeFromSemantics: true,
        child: InkResponse(
          onTap: onTap == null
              ? null
              : () {
                  HapticFeedback.selectionClick();
                  onTap!();
                },
          radius: 26,
          child: SizedBox(
            width: width,
            height: 48,
            child: Center(
              child: TweenAnimationBuilder<double>(
                tween: Tween(end: done ? 1 : 0),
                duration: const Duration(milliseconds: 220),
                curve: Curves.easeOutCubic,
                builder: (_, v, __) => CustomPaint(
                  size: const Size.square(_d),
                  painter: _MarkPainter(
                    fill: v,
                    part: part,
                    line: line,
                    dashed: off,
                    green: AppColors.success,
                    tick: AppColors.on(AppColors.success),
                  ),
                  child: SizedBox.square(
                    dimension: _d,
                    child: ready && v == 0
                        ? Icon(Icons.room_service_outlined, size: 16, color: AppColors.success)
                        : null,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _MarkPainter extends CustomPainter {
  /// 0 — пустой кружок, 1 — залит, галочка нарисована.
  final double fill;
  final double part;
  final Color line;
  final Color green;
  final Color tick;
  final bool dashed;
  const _MarkPainter({
    required this.fill,
    required this.part,
    required this.line,
    required this.green,
    required this.tick,
    required this.dashed,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final c = size.center(Offset.zero);
    final r = size.width / 2 - 1.2;
    final ring = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.6
      ..color = line;
    if (fill < 1) {
      if (dashed) {
        const n = 10;
        for (var k = 0; k < n; k++) {
          canvas.drawArc(Rect.fromCircle(center: c, radius: r), k * 2 * math.pi / n, math.pi / n, false, ring);
        }
      } else {
        canvas.drawCircle(c, r, ring);
      }
      if (part > 0) {
        canvas.drawArc(
          Rect.fromCircle(center: c, radius: r),
          -math.pi / 2,
          2 * math.pi * part,
          false,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeCap = StrokeCap.round
            ..strokeWidth = 3
            ..color = green,
        );
      }
    }
    if (fill <= 0) return;
    canvas.drawCircle(c, (r + 1) * (0.55 + 0.45 * fill), Paint()..color = green.withValues(alpha: fill));
    // Галочка «дописывается» вслед за заливкой.
    final a = Offset(size.width * 0.29, size.height * 0.52);
    final b = Offset(size.width * 0.44, size.height * 0.67);
    final e = Offset(size.width * 0.72, size.height * 0.36);
    final path = Path()..moveTo(a.dx, a.dy);
    final first = (fill / 0.4).clamp(0.0, 1.0);
    final p1 = Offset.lerp(a, b, first)!;
    path.lineTo(p1.dx, p1.dy);
    if (fill > 0.4) {
      final p2 = Offset.lerp(b, e, ((fill - 0.4) / 0.6).clamp(0.0, 1.0))!;
      path.lineTo(p2.dx, p2.dy);
    }
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..strokeWidth = 2.2
        ..color = tick,
    );
  }

  @override
  bool shouldRepaint(_MarkPainter o) =>
      o.fill != fill || o.part != part || o.line != line || o.green != green || o.dashed != dashed || o.tick != tick;
}

/// Под заголовком «Заказ»: «Подано 2 из 5», «Подать всё» и отрезки по порциям.
class ServeProgress extends StatelessWidget {
  final List<OrderItem> items;
  final VoidCallback? onAll;
  const ServeProgress({super.key, required this.items, this.onAll});

  @override
  Widget build(BuildContext context) {
    final p = ServeMarks.progress(items);
    if (p.total == 0) return const SizedBox.shrink();
    final done = p.served >= p.total;
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 40),
            child: Row(
              children: [
                if (done) ...[
                  Icon(Icons.check_circle_rounded, size: 18, color: AppColors.success),
                  const SizedBox(width: 8),
                ],
                Expanded(
                  child: Text.rich(
                    done
                        ? const TextSpan(text: 'Всё подано')
                        : TextSpan(children: [
                            TextSpan(text: 'Подано ', style: TextStyle(color: AppColors.textMuted, fontWeight: FontWeight.w500)),
                            TextSpan(text: '${p.served} из ${p.total}'),
                          ]),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: AppColors.textPrimary,
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
                if (!done && onAll != null)
                  OutlinedButton.icon(
                    key: const Key('serve-all'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: AppColors.textPrimary,
                      side: BorderSide(color: AppColors.border),
                      shape: const StadiumBorder(),
                      padding: const EdgeInsets.fromLTRB(12, 0, 16, 0),
                      minimumSize: const Size(0, 40),
                    ),
                    onPressed: onAll,
                    icon: Icon(Icons.done_all_rounded, size: 18, color: AppColors.success),
                    label: const Text('Подать всё'),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          TweenAnimationBuilder<double>(
            tween: Tween(end: p.served.toDouble()),
            duration: const Duration(milliseconds: 260),
            curve: Curves.easeOutCubic,
            builder: (_, v, __) => SizedBox(
              height: 4,
              child: CustomPaint(
                painter: _SegmentsPainter(served: v, total: p.total, on: AppColors.success, off: AppColors.border),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Полоска по порциям: на каждую — свой отрезок. Порций много — сплошная:
/// отрезки мельче пальца ничего не скажут.
class _SegmentsPainter extends CustomPainter {
  final double served;
  final int total;
  final Color on, off;
  const _SegmentsPainter({required this.served, required this.total, required this.on, required this.off});

  @override
  void paint(Canvas canvas, Size size) {
    final n = total <= 12 ? total : 1;
    const gap = 4.0;
    final w = (size.width - gap * (n - 1)) / n;
    final done = n == 1 ? served / total : served;
    void bar(double x, double width, Color c) =>
        canvas.drawRRect(RRect.fromLTRBR(x, 0, x + width, size.height, const Radius.circular(2)), Paint()..color = c);
    for (var k = 0; k < n; k++) {
      final x = k * (w + gap), part = (done - k).clamp(0.0, 1.0);
      bar(x, w, off);
      if (part > 0) bar(x, w * part, on);
    }
  }

  @override
  bool shouldRepaint(_SegmentsPainter o) => o.served != served || o.total != total || o.on != on || o.off != off;
}

/// «Кухня ещё не отметила „Готово“» — вдруг нажали не ту строку. Возвращает
/// true — всё уже у гостя, false — отметить только готовое, null — ничего.
Future<bool?> askServeEarly(BuildContext context, List<OrderItem> early, {int ready = 0}) {
  final names = early.map((i) => i.toGive > 1 ? '${i.displayName} ×${i.toGive}' : i.displayName).join(', ');
  return showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      scrollable: true,
      title: const Text('Уже у гостя?'),
      content: Text('На экране «Кухня и бар» ещё не нажали «Готово»: $names. '
          'После отметки «подано» с экрана кухни это уйдёт.'),
      actionsOverflowButtonSpacing: 8,
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Отмена')),
        if (ready > 0) TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Только готовое')),
        FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Да, подано')),
      ],
    ),
  );
}
