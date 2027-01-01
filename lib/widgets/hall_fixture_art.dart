import 'dart:math' as math;
import 'dart:ui' show VertexMode, Vertices;

import 'package:flutter/material.dart';

import '../models/hall_fixture.dart';
import 'hall_table_art.dart';

/// Рисует дверь или лестницу на схеме, середина — в точке [at]: вид сверху,
/// как настоящие — каменные ступени с латунной кромкой и бортами в тон стен,
/// приоткрытое полотно с ручкой, свет из проёма. Краски —
/// мебельные (HallArt), поэтому у гостя — в цветах заведения. На сайте то
/// же рисует hallFixtureSvg (saas/guest-web/app/hall-art.js).
///
/// Тени и свет из проёма ([paintHallFixtureShadows]) размыты, а размытие на
/// каждый кадр дорого: в зале они лежат в готовой картинке пола, и [shadows]
/// здесь выключен. Живьём — только у того, что сейчас тащат в редакторе.
void paintHallFixture(Canvas canvas, HallFixture f, Offset at, {required Color floor, required Color wall, Color? selected, bool shadows = true}) {
  if (shadows) paintHallFixtureShadows(canvas, f, at);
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

  final wood = art.wood, woodLow = art.woodLow, brass = art.brass;
  final shine = mix(brass, Colors.white, 0.55);
  // Латунный шарик: стойка, петля, головка ручки.
  void knob(Offset c, double r) {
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
  // Ступени — одной заливкой: у каждой свой градиент перегружал видеочип.
  final steps = <Offset>[], shades = <Color>[], noses = Path();
  void flushSteps() {
    if (steps.isEmpty) return;
    canvas.drawVertices(Vertices(VertexMode.triangles, steps, colors: shades), BlendMode.dst, Paint());
    canvas.drawPath(noses, line(brass.withValues(alpha: 0.6), 1.1)..strokeCap = StrokeCap.butt);
    steps.clear();
    shades.clear();
    noses.reset();
  }

  for (final p in f.parts) {
    if (p.role != 'step' && p.role != 'nose') flushSteps();
    switch (p.role) {
      case 'base' || 'glow':
        break; // только тень и свет
      case 'step':
        // Каменные ступени в тон стенам (светлая тема — столам): ниже — темнее, почти как пол.
        final top = light ? mix(mix(art.idleLow, floor, 0.45), mix(art.idle, art.idleLow, 0.35), p.t) : mix(mix(wall, floor, 0.55), mix(wall, Colors.white, 0.08), p.t);
        final front = mix(top, Colors.white, 0.06), back = mix(top, Colors.black, light ? 0.14 : 0.32);
        // Пары «левый край — правый край» от передней кромки к задней.
        final pts = p.points, n = pts.length ~/ 2;
        var rows = [for (var i = 0; i < n; i++) (i == 0 ? pts[0] : pts[pts.length - i], pts[i + 1])];
        if (rows.length == 2) {
          rows = [rows[0], (Offset.lerp(rows[0].$1, rows[1].$1, 0.55)!, Offset.lerp(rows[0].$2, rows[1].$2, 0.55)!), rows[1]];
        }
        Color shade(int i) {
          final k = i / (rows.length - 1);
          return k <= 0.5 ? mix(front, top, k * 2) : mix(top, back, k * 2 - 1);
        }
        for (var i = 0; i + 1 < rows.length; i++) {
          final (a, b) = rows[i];
          final (c, d) = rows[i + 1];
          final s = shade(i), q = shade(i + 1);
          steps.addAll([a, b, d, a, d, c]);
          shades.addAll([s, s, q, s, q, q]);
        }
      case 'nose':
        noses.addPolygon(p.points, false);
      case 'rail':
        // Борт — та же стена с латунной нитью, только тоньше.
        final r = path(p.points, false);
        canvas.drawPath(r, line(light ? mix(wall, const Color(0xFF8A6A42), 0.42) : mix(wall, Colors.black, 0.45), 9));
        canvas.drawPath(r, line(wall, 7));
        canvas.drawPath(r, line(brass.withValues(alpha: light ? 0.75 : 0.9), 1.4));
      case 'pole':
        final c = p.points.fold(Offset.zero, (a, b) => a + b) / p.points.length.toDouble();
        final r = (p.points.first - c).distance;
        knob(c, r);
        canvas.drawCircle(c, r * 0.62, fill(mix(woodLow, Colors.black, 0.2)));
        knob(c, r * 0.4);
      case 'sill':
        // Порог из камня: прорезает стену.
        final stone = light ? mix(floor, brass, 0.30) : mix(floor, brass, 0.34);
        canvas.drawPath(path(p.points, true), fill(floor));
        canvas.drawPath(path(p.points, true), grad(p, [mix(stone, Colors.white, 0.12), stone, mix(stone, Colors.black, 0.22)]));
      case 'inlay':
        canvas.drawPath(path(p.points, false), line(brass.withValues(alpha: 0.75), 1)..strokeCap = StrokeCap.butt);
      case 'leaf':
        final s = path(p.points, true);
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
        canvas.drawPath(s, grad(p, [const Color(0xCCEAF4F6), const Color(0x66BCD3D8), const Color(0xB3E4F0F2)]));
        canvas.drawPath(s, line(brass, 1.3));
      case 'jamb':
        final s = path(p.points, true);
        canvas.drawPath(s, grad(p, [mix(wood, Colors.white, 0.26), wood, mix(woodLow, Colors.black, 0.05)]));
        canvas.drawPath(s, line(brass.withValues(alpha: 0.85), 1.1));
    }
  }
  canvas.restore();
}

/// Тени двери или лестницы и свет из проёма — всё, что размыто.
void paintHallFixtureShadows(Canvas canvas, HallFixture f, Offset at) {
  final art = HallArt.now, light = HallArt.isLight;
  Paint soft(double alpha, double blur) => Paint()
    ..color = Colors.black.withValues(alpha: light ? alpha * 0.5 : alpha)
    ..maskFilter = MaskFilter.blur(BlurStyle.normal, blur);
  void shape(HallFixturePart p, Offset by, double alpha, double blur) =>
      canvas.drawPath(Path()..addPolygon([for (final q in p.points) q + by], true), soft(alpha, blur));
  canvas
    ..save()
    ..translate(at.dx, at.dy);
  for (final p in f.parts) {
    switch (p.role) {
      case 'base':
        shape(p, const Offset(4, 9), 0.6, 9);
      case 'rail':
        canvas.drawPath(
            Path()..addPolygon([for (final q in p.points) q + const Offset(2, 4)], false),
            soft(0.5, 3)
              ..style = PaintingStyle.stroke
              ..strokeWidth = 9
              ..strokeCap = StrokeCap.round
              ..strokeJoin = StrokeJoin.round);
      case 'pole':
        final c = p.points.fold(Offset.zero, (a, b) => a + b) / p.points.length.toDouble();
        canvas.drawCircle(c + const Offset(2, 4), (p.points.first - c).distance, soft(0.6, 4));
      case 'glow':
        final v = p.to - p.from;
        if (v.distanceSquared < 0.01) break;
        final box = Rect.fromPoints(p.from, p.to).inflate(1);
        Alignment a(Offset o) => Alignment((o.dx - box.center.dx) / (box.width / 2), (o.dy - box.center.dy) / (box.height / 2));
        canvas.drawPath(
            Path()..addPolygon(p.points, true),
            Paint()
              ..shader = LinearGradient(begin: a(p.from), end: a(p.to), stops: const [0, 0.45, 1], colors: [
                art.glow.withValues(alpha: light ? 0.30 : 0.26),
                art.glow.withValues(alpha: light ? 0.10 : 0.09),
                art.glow.withValues(alpha: 0),
              ]).createShader(box)
              ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 9));
      case 'leaf':
        shape(p, const Offset(2, 5), 0.55, 3.5);
      case 'glass' || 'jamb':
        shape(p, const Offset(2, 4), 0.45, 3);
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
