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

  static const double _d = 28;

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
                    tick: AppColors.surface,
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
      ..strokeWidth = 2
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
        ..strokeWidth = 2.6
        ..color = tick,
    );
  }

  @override
  bool shouldRepaint(_MarkPainter o) =>
      o.fill != fill || o.part != part || o.line != line || o.green != green || o.dashed != dashed || o.tick != tick;
}

/// Полоска под заголовком «Заказ»: «Подано 2 из 5» и «Подать всё».
class ServeProgress extends StatelessWidget {
  final List<OrderItem> items;
  final VoidCallback? onAll;
  const ServeProgress({super.key, required this.items, this.onAll});

  @override
  Widget build(BuildContext context) {
    final p = ServeMarks.progress(items);
    if (p.total == 0) return const SizedBox.shrink();
    final done = p.served >= p.total;
    final color = done ? AppColors.success : AppColors.textPrimary;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            height: 40,
            child: Row(
              children: [
                Icon(done ? Icons.done_all : Icons.room_service_outlined,
                    size: 18, color: done ? AppColors.success : AppColors.textMuted),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    done ? 'Всё подано' : 'Подано ${p.served} из ${p.total}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: color,
                      fontWeight: FontWeight.w600,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
                if (!done && onAll != null)
                  TextButton.icon(
                    key: const Key('serve-all'),
                    style: TextButton.styleFrom(
                      foregroundColor: AppColors.success,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      minimumSize: const Size(0, 40),
                    ),
                    onPressed: onAll,
                    icon: const Icon(Icons.done_all, size: 18),
                    label: const Text('Подать всё'),
                  ),
              ],
            ),
          ),
          ClipRRect(
            borderRadius: BorderRadius.circular(2),
            child: TweenAnimationBuilder<double>(
              tween: Tween(end: p.total == 0 ? 0 : p.served / p.total),
              duration: const Duration(milliseconds: 260),
              curve: Curves.easeOutCubic,
              builder: (_, v, __) => LinearProgressIndicator(
                value: v,
                minHeight: 4,
                color: AppColors.success,
                backgroundColor: AppColors.border,
              ),
            ),
          ),
        ],
      ),
    );
  }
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
