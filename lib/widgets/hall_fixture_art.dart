import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../models/hall_fixture.dart';
import 'hall_table_art.dart';

/// Рисует дверь или лестницу на схеме, середина — в точке [at]: вид сверху,
/// как настоящие — ореховые ступени с подсветкой под краем, стекло и
/// латунный поручень, приоткрытое полотно с ручкой, свет из проёма. Краски —
/// мебельные (HallArt), поэтому у гостя — в цветах заведения. На сайте то
/// же рисует hallFixtureSvg (saas/guest-web/app/hall-art.js).
void paintHallFixture(Canvas canvas, HallFixture f, Offset at, {required Color floor, required Color wall, Color? selected}) {
  final art = HallArt.now, light = HallArt.isLight;
  Color mix(Color a, Color b, double t) => Color.lerp(a, b, t)!;
  Paint fill(Color c) => Paint()..color = c;
  Paint line(Color c, double width) => Paint()
    ..color = c
    ..style = PaintingStyle.stroke
    ..strokeWidth = width
    ..strokeCap = StrokeCap.round
    ..strokeJoin = StrokeJoin.round;
  Path path(List<Offset> pts, bool close) => Path()..addPolygon(pts, close);
  Paint grad(HallFixturePart p, List<Color> colors, [List<double>? stops]) {
    final v = p.to - p.from, d = v.distanceSquared;
    final box = Rect.fromPoints(p.from, p.to).inflate(1);
    if (d < 0.01) return fill(colors.first);
    Alignment a(Offset o) => Alignment((o.dx - box.center.dx) / (box.width / 2), (o.dy - box.center.dy) / (box.height / 2));
    return Paint()..shader = LinearGradient(begin: a(p.from), end: a(p.to), colors: colors, stops: stops).createShader(box);
  }

  Paint shadow(double alpha, double blur) =>
      Paint()..color = Colors.black.withValues(alpha: light ? alpha * 0.5 : alpha)..maskFilter = MaskFilter.blur(BlurStyle.normal, blur);
  final wood = art.wood, woodLow = art.woodLow, brass = art.brass;
  final shine = mix(brass, Colors.white, 0.55);
  // Латунный шарик: стойка, петля, головка ручки.
  void knob(Offset c, double r) {
    canvas.drawCircle(c + const Offset(1, 2), r, shadow(0.55, 1.6));
    canvas.drawCircle(c, r, Paint()
      ..shader = RadialGradient(center: const Alignment(-0.4, -0.45), colors: [shine, brass, mix(brass, Colors.black, 0.35)], stops: const [0, 0.5, 1])
          .createShader(Rect.fromCircle(center: c, radius: r)));
  }

  canvas.save();
  canvas.translate(at.dx, at.dy);
  if (selected != null) {
    // Выбранное в редакторе: рамка, чтобы было видно, что тащат.
    if (f.isPath) {
      final edge = path(f.parts.firstWhere((p) => p.role == 'base').points, true);
      canvas.drawPath(edge, line(selected.withValues(alpha: 0.35), 20));
    } else {
      final box = RRect.fromRectAndRadius(f.bounds.inflate(9), const Radius.circular(12));
      canvas.drawRRect(box, fill(selected.withValues(alpha: 0.12)));
      canvas.drawRRect(box, line(selected, 2.2));
    }
  }
  for (final p in f.parts) {
    switch (p.role) {
      case 'base':
        canvas.drawPath(path(p.points, true).shift(const Offset(4, 9)), shadow(0.6, 9));
      case 'step':
        // Выше — светлее; к следующей ступени уходит в тень.
        final top = mix(mix(woodLow, wood, 0.30), light ? mix(wood, Colors.white, 0.12) : wood, p.t);
        canvas.drawPath(path(p.points, true), grad(p, [mix(top, Colors.white, 0.10), top, mix(top, Colors.black, 0.50)], const [0, 0.5, 1]));
      case 'grain':
        canvas.drawPath(path(p.points, false), line(Colors.black.withValues(alpha: 0.10), 0.8));
      case 'nose':
        // Подсветка под краем и латунная кромка.
        final edge = path(p.points, false);
        if (!light) {
          canvas.drawPath(edge, line(art.glow.withValues(alpha: 0.30), 5)..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2.6));
        }
        canvas.drawPath(edge, line(light ? brass : mix(brass, art.glow, 0.5), 1.4)..strokeCap = StrokeCap.butt);
      case 'rail':
        final r = path(p.points, false);
        canvas.drawPath(r.shift(const Offset(2, 4)), shadow(0.5, 2.4)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 5);
        canvas.drawPath(r, line(Colors.white.withValues(alpha: light ? 0.55 : 0.16), 7.5));
        canvas.drawPath(r, line(mix(brass, Colors.black, 0.28), 4));
        canvas.drawPath(r, line(brass, 2.8));
        canvas.drawPath(r.shift(const Offset(-0.5, -0.6)), line(shine.withValues(alpha: 0.85), 0.9));
      case 'dots':
        for (final o in p.points) {
          canvas.drawCircle(o, 2.5, fill(mix(brass, Colors.black, 0.4)));
          canvas.drawCircle(o + const Offset(-0.4, -0.5), 1.6, fill(shine));
        }
      case 'posts':
        for (final o in p.points) {
          knob(o, 4.8);
        }
      case 'pole':
        final c = p.points.fold(Offset.zero, (a, b) => a + b) / p.points.length.toDouble();
        final r = (p.points.first - c).distance;
        canvas.drawCircle(c + const Offset(2, 4), r, shadow(0.6, 4));
        knob(c, r);
        canvas.drawCircle(c, r * 0.62, fill(mix(woodLow, Colors.black, 0.2)));
        knob(c, r * 0.4);
      case 'glow':
        canvas.drawPath(path(p.points, true), grad(p, [art.glow.withValues(alpha: light ? 0.30 : 0.26), art.glow.withValues(alpha: light ? 0.10 : 0.09), art.glow.withValues(alpha: 0)], const [0, 0.45, 1])
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 9));
      case 'sill':
        // Порог из камня: прорезает стену.
        final stone = light ? mix(floor, brass, 0.30) : mix(floor, brass, 0.34);
        canvas.drawPath(path(p.points, true), fill(floor));
        canvas.drawPath(path(p.points, true), grad(p, [mix(stone, Colors.white, 0.12), stone, mix(stone, Colors.black, 0.22)]));
      case 'inlay':
        canvas.drawPath(path(p.points, false), line(brass.withValues(alpha: 0.75), 1)..strokeCap = StrokeCap.butt);
      case 'leaf':
        final s = path(p.points, true);
        canvas.drawPath(s.shift(const Offset(2, 5)), shadow(0.55, 3.5));
        canvas.drawPath(s, grad(p, [mix(wood, Colors.white, 0.34), mix(wood, Colors.white, 0.08), mix(woodLow, Colors.black, 0.08)], const [0, 0.35, 1])..strokeJoin = StrokeJoin.round);
        canvas.drawPath(s, line(mix(woodLow, Colors.black, 0.35), 0.9));
      case 'panel':
        canvas.drawPath(path(p.points, false), line(Colors.black.withValues(alpha: 0.28), 2.4));
        canvas.drawPath(path(p.points, false).shift(const Offset(0.4, 0.5)), line(Colors.white.withValues(alpha: 0.16), 0.8));
      case 'handle':
        canvas.drawPath(path(p.points, false), line(mix(brass, Colors.black, 0.3), 3.6));
        canvas.drawPath(path(p.points, false), line(brass, 2.4));
        canvas.drawPath(path(p.points, false).shift(const Offset(-0.3, -0.5)), line(shine, 0.8));
      case 'hinge':
        knob(p.points.first, 2.2);
      case 'glass':
        final s = path(p.points, true);
        canvas.drawPath(s.shift(const Offset(2, 4)), shadow(0.45, 3));
        canvas.drawPath(s, grad(p, [const Color(0xCCEAF4F6), const Color(0x66BCD3D8), const Color(0xB3E4F0F2)]));
        canvas.drawPath(s, line(brass, 1.3));
      case 'jamb':
        final s = path(p.points, true);
        canvas.drawPath(s.shift(const Offset(2, 4)), shadow(0.45, 3));
        canvas.drawPath(s, grad(p, [mix(wood, Colors.white, 0.26), wood, mix(woodLow, Colors.black, 0.05)]));
        canvas.drawPath(s, line(brass.withValues(alpha: 0.85), 1.1));
      case 'column':
        final c = p.points.first;
        canvas.drawCircle(c + const Offset(3, 6), 12, shadow(0.6, 5));
        final marble = light ? const Color(0xFFF4ECDF) : const Color(0xFFCDBCA3);
        canvas.drawCircle(c, 12, Paint()
          ..shader = RadialGradient(center: const Alignment(-0.4, -0.5), radius: 1.1, colors: [mix(marble, Colors.white, 0.5), marble, mix(marble, Colors.black, 0.45)], stops: const [0, 0.5, 1])
              .createShader(Rect.fromCircle(center: c, radius: 12)));
        canvas.drawCircle(c, 11.2, line(brass, 1.6));
        canvas.drawCircle(c, 7, line(mix(marble, Colors.black, 0.3).withValues(alpha: 0.6), 0.9));
        // Каннелюры колонны — тонкими лучами.
        for (var i = 0; i < 12; i++) {
          final v = Offset(math.cos(i * math.pi / 6), math.sin(i * math.pi / 6));
          canvas.drawLine(c + v * 7.6, c + v * 9.8, line(Colors.black.withValues(alpha: 0.16), 0.9));
        }
    }
  }
  canvas.restore();
}

/// Маленькая картинка вида — на кнопке выбора в редакторе зала.
class HallFixtureThumb extends StatelessWidget {
  final HallFixture fixture;
  final Color floor, wall;
  const HallFixtureThumb(this.fixture, {super.key, required this.floor, required this.wall});

  @override
  Widget build(BuildContext context) => CustomPaint(painter: _ThumbPainter(fixture, floor, wall), size: Size.infinite);
}

class _ThumbPainter extends CustomPainter {
  final HallFixture f;
  final Color floor, wall;
  _ThumbPainter(this.f, this.floor, this.wall);

  @override
  void paint(Canvas canvas, Size size) {
    final b = f.bounds.inflate(4);
    final k = math.min(size.width / b.width, size.height / b.height);
    canvas.translate(size.width / 2, size.height / 2);
    canvas.scale(k);
    paintHallFixture(canvas, f, -b.center, floor: floor, wall: wall);
  }

  @override
  bool shouldRepaint(covariant _ThumbPainter old) => old.f != f || old.floor != floor || old.wall != wall;
}
