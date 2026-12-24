import 'dart:math';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../services/hookah/packing.dart';

/// Чаша в разрезе: глиняные стенки, смесь, калауд с углями и ход воздуха.
/// Всё в условном поле 200×150, растягивается под место.
class BowlCutaway extends StatelessWidget {
  final PackStyle? pack;
  final BowlShape shape;

  /// Подписи на рисунке — только на крупном.
  final bool labels;
  final Color ink;
  const BowlCutaway({super.key, this.pack, this.shape = BowlShape.funnel, this.labels = false, required this.ink});

  @override
  Widget build(BuildContext context) => AspectRatio(
        aspectRatio: 200 / 150,
        child: RepaintBoundary(child: CustomPaint(painter: BowlPainter(pack: pack, shape: shape, labels: labels, ink: ink))),
      );
}

const _gold = Color(0xFFC98F3C), _ruby = Color(0xFFA8432F), _green = Color(0xFF4F8A62);

class BowlPainter extends CustomPainter {
  final PackStyle? pack;
  final BowlShape shape;
  final bool labels;
  final Color ink;
  BowlPainter({required this.pack, required this.shape, required this.labels, required this.ink});

  static const _rim = 50.0;

  /// Полость, куда кладут смесь.
  Path get _cavity => switch (shape) {
        BowlShape.funnel => Path()
          ..moveTo(36, _rim)
          ..cubicTo(37, 78, 50, 102, 74, 105)
          ..quadraticBezierTo(87, 105, 89, 96)
          ..lineTo(92, 67)
          ..quadraticBezierTo(93, 62, 96, 62)
          ..lineTo(104, 62)
          ..quadraticBezierTo(107, 62, 108, 67)
          ..lineTo(111, 96)
          ..quadraticBezierTo(113, 105, 126, 105)
          ..cubicTo(150, 102, 163, 78, 164, _rim)
          ..close(),
        BowlShape.classic => Path()
          ..moveTo(42, _rim)
          ..cubicTo(43, 82, 62, 104, 84, 110)
          ..lineTo(116, 110)
          ..cubicTo(138, 104, 157, 82, 158, _rim)
          ..close(),
        BowlShape.killer => Path()
          ..moveTo(40, _rim)
          ..lineTo(44, 88)
          ..quadraticBezierTo(45, 95, 53, 95)
          ..lineTo(147, 95)
          ..quadraticBezierTo(155, 95, 156, 88)
          ..lineTo(160, _rim)
          ..close(),
      };

  /// Отверстия для дыма и канал в ножке.
  Path get _holes {
    final p = Path();
    switch (shape) {
      case BowlShape.funnel:
        p.addRect(const Rect.fromLTRB(96, 58, 104, 124));
      case BowlShape.classic:
        for (final x in [90.0, 100.0, 110.0]) {
          p.addRect(Rect.fromLTRB(x - 1.8, 109, x + 1.8, 121));
        }
      case BowlShape.killer:
        for (final x in [76.0, 88.0, 100.0, 112.0, 124.0]) {
          p.addPath(
              Path()
                ..moveTo(x - 1.8, 94)
                ..lineTo(x + 1.8, 94)
                ..lineTo(100 + (x - 100) * .45 + 1.8, 119)
                ..lineTo(100 + (x - 100) * .45 - 1.8, 119)
                ..close(),
              Offset.zero);
        }
    }
    final neck = Path()
      ..moveTo(90, 117)
      ..lineTo(110, 117)
      ..lineTo(112, 152)
      ..lineTo(88, 152)
      ..close();
    return Path.combine(PathOperation.union, p, neck);
  }

  static final Path _outer = Path()
    ..moveTo(24, 46)
    ..quadraticBezierTo(20, 46, 20, 50)
    ..quadraticBezierTo(20, 55, 25, 56)
    ..cubicTo(28, 92, 48, 116, 76, 121)
    ..quadraticBezierTo(80, 123, 80, 130)
    ..lineTo(78, 152)
    ..lineTo(122, 152)
    ..lineTo(120, 130)
    ..quadraticBezierTo(120, 123, 124, 121)
    ..cubicTo(152, 116, 172, 92, 175, 56)
    ..quadraticBezierTo(180, 55, 180, 50)
    ..quadraticBezierTo(180, 46, 176, 46)
    ..close();

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / 200, size.height / 150);
    canvas.clipRect(const Rect.fromLTRB(0, 0, 200, 150));

    // Тёмное нутро чаши.
    final inside = Path.combine(PathOperation.union, _cavity, _holes);
    final open = Path()..addRect(const Rect.fromLTRB(36, 45, 164, 51));
    final hollow = Path.combine(PathOperation.union, inside, open);
    canvas.drawPath(hollow, Paint()..color = const Color(0xFF1A1310));

    if (pack != null) _tobacco(canvas, pack!);

    // Глина: срез светлее, к краям темнее.
    final clay = Path.combine(PathOperation.difference, _outer, hollow);
    canvas.drawPath(
        clay,
        Paint()
          ..shader = ui.Gradient.linear(const Offset(20, 40), const Offset(180, 130),
              const [Color(0xFFD08A62), Color(0xFFB36B48), Color(0xFF8C4C33)], const [0, .5, 1]));
    canvas.save();
    canvas.clipPath(clay);
    final rnd = Random(7), grain = Paint()..strokeCap = StrokeCap.round;
    for (var i = 0; i < 260; i++) {
      final o = Offset(20 + rnd.nextDouble() * 160, 45 + rnd.nextDouble() * 106);
      grain
        ..color = (rnd.nextBool() ? const Color(0xFFF0BE98) : const Color(0xFF6B3724)).withValues(alpha: .35)
        ..strokeWidth = .5 + rnd.nextDouble() * .7;
      canvas.drawLine(o, o + Offset(rnd.nextDouble() * 1.6, rnd.nextDouble()), grain);
    }
    // Глазурь по внутренней кромке.
    canvas.drawPath(
        _cavity,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.6
          ..color = const Color(0xFFF2D3B4).withValues(alpha: .75));
    canvas.restore();
    canvas.drawPath(
        _outer,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1
          ..color = const Color(0xFF5E2F20));

    if (pack != null) {
      _air(canvas);
      _heat(canvas);
      if (labels) _labels(canvas);
    }
    canvas.restore();
  }

  /// Верх смеси по способу забивки.
  double get _level => switch (pack) {
        PackStyle.touch => 44.5,
        PackStyle.overpack => 44.5,
        PackStyle.edges => 57,
        PackStyle.dense || PackStyle.well || PackStyle.layers => 53,
        _ => 50,
      };

  void _tobacco(Canvas canvas, PackStyle s) {
    var zone = Path.combine(
        PathOperation.union, _cavity, Path()..addRect(const Rect.fromLTRB(36, 44, 164, _rim + .5)));
    // Над отверстием смеси нет — иначе не будет тяги.
    zone = Path.combine(PathOperation.difference, zone,
        Path()..addRect(s == PackStyle.well ? const Rect.fromLTRB(91, 40, 109, 70) : const Rect.fromLTRB(96, 56, 104, 70)));
    canvas.save();
    canvas.clipPath(zone);
    switch (s) {
      case PackStyle.fluffy || PackStyle.well:
        _leaf(canvas, Rect.fromLTRB(34, _level, 166, 107), const [_gold], gap: .55, seed: s.index);
      case PackStyle.edges:
        _leaf(canvas, Rect.fromLTRB(34, _level, 166, 107), const [_ruby], gap: .6, seed: 3);
      case PackStyle.touch:
        _leaf(canvas, Rect.fromLTRB(34, _level, 166, 107), const [_gold], gap: .62, seed: 4);
      case PackStyle.dense:
        _leaf(canvas, Rect.fromLTRB(34, _level, 166, 107), const [_ruby], gap: 1.15, seed: 5);
      case PackStyle.overpack:
        _leaf(canvas, Rect.fromLTRB(34, _level, 166, 107), const [_ruby], gap: 1.35, seed: 6);
      case PackStyle.mixed:
        _leaf(canvas, Rect.fromLTRB(34, _level, 166, 107), const [_gold, _ruby, _green], gap: .7, seed: 8);
      case PackStyle.layers:
        _leaf(canvas, const Rect.fromLTRB(34, 88, 166, 107), const [_green], gap: .75, seed: 11);
        _leaf(canvas, const Rect.fromLTRB(34, 71, 166, 88), const [_gold], gap: .75, seed: 10);
        _leaf(canvas, Rect.fromLTRB(34, _level, 166, 71), const [_ruby], gap: .75, seed: 9);
      case PackStyle.sectors:
        _leaf(canvas, Rect.fromLTRB(34, _level, 74, 107), const [_gold], gap: .75, seed: 12);
        _leaf(canvas, Rect.fromLTRB(74, _level, 126, 107), const [_ruby], gap: .75, seed: 13);
        _leaf(canvas, Rect.fromLTRB(126, _level, 166, 107), const [_green], gap: .75, seed: 14);
    }
    canvas.restore();
  }

  /// Нарезанный лист: изогнутые волокна разных оттенков. [gap] — плотность.
  void _leaf(Canvas canvas, Rect r, List<Color> colors, {required double gap, required int seed}) {
    final rnd = Random(seed);
    canvas.save();
    canvas.clipRect(r);
    final base = colors.length == 1 ? colors.first : _gold;
    canvas.drawRect(r, Paint()..color = Color.lerp(base, Colors.black, .62)!.withValues(alpha: .35 + .45 * min(gap, 1)));
    final n = (r.width * r.height * .085 * gap).round();
    final p = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;
    for (var i = 0; i < n; i++) {
      final c = colors[rnd.nextInt(colors.length)], t = rnd.nextDouble();
      p
        ..color = t < .5 ? Color.lerp(c, Colors.black, .38 - t * .5)! : Color.lerp(c, Colors.white, (t - .5) * .5)!
        ..strokeWidth = 1 + rnd.nextDouble() * 1.3;
      final o = Offset(r.left + rnd.nextDouble() * r.width, r.top + 1 + rnd.nextDouble() * r.height);
      final a = (rnd.nextDouble() - .5) * (gap > 1 ? .9 : 2.6), l = 4 + rnd.nextDouble() * 5;
      final e = o + Offset(cos(a) * l, sin(a) * l);
      final m = Offset.lerp(o, e, .5)! + Offset(-sin(a), cos(a)) * ((rnd.nextDouble() - .5) * 4);
      canvas.drawPath(
          Path()
            ..moveTo(o.dx, o.dy)
            ..quadraticBezierTo(m.dx, m.dy, e.dx, e.dy),
          p);
    }
    canvas.restore();
  }

  /// Ход воздуха: сверху через смесь к отверстию и вниз.
  void _air(Canvas canvas) {
    final p = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 1.5
      ..color = const Color(0xFFFFF4E2).withValues(alpha: .85);
    final ways = pack == PackStyle.well
        ? [Path()..moveTo(100, 47)..lineTo(100, 138)]
        : [
            for (final k in [-1.0, 1.0])
              Path()
                ..moveTo(100 + 44 * k, 56)
                ..cubicTo(100 + 40 * k, 92, 100 + 18 * k, 86, 100 + 11 * k, 66)
                ..quadraticBezierTo(100 + 6 * k, 54, 100 + 1.6 * k, 62),
            Path()..moveTo(100, 72)..lineTo(100, 138),
          ];
    for (final w in ways) {
      for (final m in w.computeMetrics()) {
        for (var d = 0.0; d < m.length; d += 7) {
          canvas.drawPath(m.extractPath(d, min(d + 3.8, m.length)), p);
        }
      }
    }
    canvas.drawPath(
        Path()
          ..moveTo(96.5, 135)
          ..lineTo(100, 140)
          ..lineTo(103.5, 135),
        p);
  }

  /// Калауд с углями.
  void _heat(Canvas canvas) {
    final glow = pack == PackStyle.touch || pack == PackStyle.overpack;
    if (glow) {
      canvas.drawRect(
          const Rect.fromLTRB(38, 44, 162, 58),
          Paint()
            ..shader = ui.Gradient.linear(
                const Offset(0, 44), const Offset(0, 58), [const Color(0xFFFF7A2E).withValues(alpha: .5), const Color(0x00FF7A2E)]));
    }
    for (final (i, x) in [62.0, 100.0, 138.0].indexed) {
      final r = RRect.fromRectAndRadius(Rect.fromCenter(center: Offset(x, 26), width: 19, height: 19), const Radius.circular(3));
      canvas.drawRRect(
          r.inflate(2.5),
          Paint()
            ..color = const Color(0xFFFF6A1F).withValues(alpha: .35)
            ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3));
      canvas.drawRRect(
          r,
          Paint()
            ..shader = ui.Gradient.linear(Offset(x, 16), Offset(x, 36),
                const [Color(0xFF8D8680), Color(0xFF3B2C26), Color(0xFFF0692A)], const [0, .5, 1]));
      final rnd = Random(i + 1);
      for (var k = 0; k < 5; k++) {
        final o = Offset(x - 7 + rnd.nextDouble() * 12, 21 + rnd.nextDouble() * 11);
        canvas.drawLine(
            o,
            o + Offset(1 + rnd.nextDouble() * 3, rnd.nextDouble() * 3 - 1),
            Paint()
              ..strokeWidth = .8
              ..color = const Color(0xFFFFB067).withValues(alpha: .8));
      }
    }
    final plate = RRect.fromRectAndRadius(const Rect.fromLTRB(27, 37, 173, 43.5), const Radius.circular(3));
    canvas.drawRRect(
        plate,
        Paint()
          ..shader = ui.Gradient.linear(const Offset(0, 37), const Offset(0, 44),
              const [Color(0xFFE9E4DC), Color(0xFFA9A29A), Color(0xFF6F6962)], const [0, .5, 1]));
    for (var x = 44.0; x <= 156; x += 8) {
      canvas.drawRect(Rect.fromLTWH(x - 1, 38.5, 2, 4.4), Paint()..color = const Color(0xFF4A443F));
    }
  }

  void _labels(Canvas canvas) {
    void text(String s, Offset o, {bool right = false}) {
      final t = TextPainter(
        text: TextSpan(text: s, style: TextStyle(color: ink, fontSize: 6.4, fontFamily: 'Onest', fontWeight: FontWeight.w600)),
        textDirection: TextDirection.ltr,
      )..layout();
      t.paint(canvas, right ? o - Offset(t.width, 0) : o);
    }

    text('угли', const Offset(150.5, 21));
    text('калауд', const Offset(176, 36.5).translate(-1, 0));
    text('чаша', const Offset(166, 98));
    text('дым', const Offset(125, 138));
    if (_level > 52) {
      final p = Paint()
        ..strokeWidth = .9
        ..color = ink;
      final y = _level;
      canvas.drawLine(const Offset(14, 45), Offset(14, y), p);
      canvas.drawLine(const Offset(11, 45), const Offset(17, 45), p);
      canvas.drawLine(Offset(11, y), Offset(17, y), p);
      text('2–3', const Offset(1, 59));
      text('мм', const Offset(1, 66));
    }
  }

  @override
  bool shouldRepaint(BowlPainter old) =>
      old.pack != pack || old.shape != shape || old.labels != labels || old.ink != ink;
}
