import 'package:flutter/material.dart';

import '../services/bar/bar_bible.dart';
import '../services/bar/cocktails.dart';

/// Рисунок бокала линией (атлас «Библии бармена»). Поле 100×100.
class GlassPicture extends StatelessWidget {
  final BarGlass glass;
  final double size;
  final Color color;
  final Color? fill;
  const GlassPicture({super.key, required this.glass, this.size = 64, required this.color, this.fill});

  @override
  Widget build(BuildContext context) => SizedBox.square(
        dimension: size,
        child: CustomPaint(painter: _GlassPainter(glass, color, fill ?? color.withValues(alpha: .16))),
      );
}

/// Рисунок инструмента бармена.
class ToolPicture extends StatelessWidget {
  final BarTool tool;
  final double size;
  final Color color;
  const ToolPicture({super.key, required this.tool, this.size = 64, required this.color});

  @override
  Widget build(BuildContext context) =>
      SizedBox.square(dimension: size, child: CustomPaint(painter: _ToolPainter(tool, color)));
}

abstract class _AtlasPainter extends CustomPainter {
  final Color color;
  _AtlasPainter(this.color);

  late Canvas c;
  late double k;

  Paint get line => Paint()
    ..color = color
    ..style = PaintingStyle.stroke
    ..strokeWidth = 2.6 * k
    ..strokeCap = StrokeCap.round
    ..strokeJoin = StrokeJoin.round;

  Offset p(double x, double y) => Offset(x * k, y * k);
  Rect r(double l, double t, double w, double h) => Rect.fromLTWH(l * k, t * k, w * k, h * k);

  Path poly(List<List<double>> pts, {bool close = false}) {
    final path = Path()..moveTo(pts.first[0] * k, pts.first[1] * k);
    for (final q in pts.skip(1)) {
      path.lineTo(q[0] * k, q[1] * k);
    }
    if (close) path.close();
    return path;
  }

  void draw(Canvas canvas);

  @override
  void paint(Canvas canvas, Size size) {
    c = canvas;
    k = size.shortestSide / 100;
    draw(canvas);
  }

  @override
  bool shouldRepaint(covariant _AtlasPainter old) => old.color != color;
}

class _GlassPainter extends _AtlasPainter {
  final BarGlass glass;
  final Color fill;
  _GlassPainter(this.glass, super.color, this.fill);

  Paint get liquid => Paint()..color = fill;

  void stem(double top, double bottom, {double foot = 18}) {
    c.drawLine(p(50, top), p(50, bottom), line);
    c.drawLine(p(50 - foot, bottom), p(50 + foot, bottom), line);
  }

  @override
  void draw(Canvas canvas) {
    switch (glass) {
      case BarGlass.rocks:
        canvas.drawRect(r(30, 56, 40, 30), liquid);
        canvas.drawPath(poly([[28, 40], [31, 88], [69, 88], [72, 40]]), line);
        canvas.drawLine(p(31, 82), p(69, 82), line..strokeWidth = 4 * k);
        canvas.drawRRect(RRect.fromRectAndRadius(r(40, 58, 18, 18), Radius.circular(3 * k)), line..strokeWidth = 1.6 * k);
      case BarGlass.highball:
        canvas.drawRect(r(36, 34, 28, 54), liquid);
        canvas.drawPath(poly([[34, 18], [36, 90], [64, 90], [66, 18]]), line);
      case BarGlass.collins:
        canvas.drawRect(r(39, 26, 22, 64), liquid);
        canvas.drawPath(poly([[38, 8], [39, 92], [61, 92], [62, 8]]), line);
        canvas.drawLine(p(56, 2), p(50, 40), line..strokeWidth = 2 * k);
      case BarGlass.martini:
        canvas.drawPath(poly([[28, 26], [72, 26], [50, 50]], close: true), liquid);
        canvas.drawPath(poly([[22, 18], [50, 52], [78, 18]]), line);
        stem(52, 90);
      case BarGlass.coupe:
        final bowl = Path()
          ..moveTo(20 * k, 26 * k)
          ..quadraticBezierTo(22 * k, 52 * k, 50 * k, 52 * k)
          ..quadraticBezierTo(78 * k, 52 * k, 80 * k, 26 * k);
        canvas.drawPath(Path()
          ..moveTo(23 * k, 32 * k)
          ..quadraticBezierTo(26 * k, 50 * k, 50 * k, 50 * k)
          ..quadraticBezierTo(74 * k, 50 * k, 77 * k, 32 * k)
          ..close(), liquid);
        canvas.drawPath(bowl, line);
        stem(52, 90);
      case BarGlass.flute:
        canvas.drawPath(poly([[41, 22], [59, 22], [57, 56], [43, 56]], close: true), liquid);
        canvas.drawPath(Path()
          ..moveTo(38 * k, 8 * k)
          ..lineTo(42 * k, 56 * k)
          ..quadraticBezierTo(50 * k, 62 * k, 58 * k, 56 * k)
          ..lineTo(62 * k, 8 * k), line);
        stem(60, 92, foot: 14);
      case BarGlass.snifter:
        canvas.drawPath(Path()
          ..moveTo(27 * k, 56 * k)
          ..quadraticBezierTo(50 * k, 76 * k, 73 * k, 56 * k)
          ..close(), liquid);
        canvas.drawPath(Path()
          ..moveTo(36 * k, 18 * k)
          ..quadraticBezierTo(14 * k, 46 * k, 30 * k, 64 * k)
          ..quadraticBezierTo(50 * k, 80 * k, 70 * k, 64 * k)
          ..quadraticBezierTo(86 * k, 46 * k, 64 * k, 18 * k), line);
        stem(72, 90);
      case BarGlass.hurricane:
        canvas.drawPath(Path()
          ..moveTo(38 * k, 30 * k)
          ..quadraticBezierTo(30 * k, 44 * k, 40 * k, 56 * k)
          ..quadraticBezierTo(30 * k, 66 * k, 42 * k, 74 * k)
          ..lineTo(58 * k, 74 * k)
          ..quadraticBezierTo(70 * k, 66 * k, 60 * k, 56 * k)
          ..quadraticBezierTo(70 * k, 44 * k, 62 * k, 30 * k)
          ..close(), liquid);
        canvas.drawPath(Path()
          ..moveTo(36 * k, 8 * k)
          ..quadraticBezierTo(24 * k, 40 * k, 38 * k, 56 * k)
          ..quadraticBezierTo(26 * k, 68 * k, 42 * k, 78 * k)
          ..lineTo(58 * k, 78 * k)
          ..quadraticBezierTo(74 * k, 68 * k, 62 * k, 56 * k)
          ..quadraticBezierTo(76 * k, 40 * k, 64 * k, 8 * k), line);
        stem(78, 92, foot: 14);
      case BarGlass.shot:
        canvas.drawRect(r(38, 58, 24, 26), liquid);
        canvas.drawPath(poly([[34, 44], [38, 86], [62, 86], [66, 44]]), line);
        canvas.drawLine(p(38, 80), p(62, 80), line..strokeWidth = 4 * k);
      case BarGlass.wine:
        canvas.drawPath(Path()
          ..moveTo(28 * k, 40 * k)
          ..quadraticBezierTo(30 * k, 60 * k, 50 * k, 60 * k)
          ..quadraticBezierTo(70 * k, 60 * k, 72 * k, 40 * k)
          ..close(), liquid);
        canvas.drawPath(Path()
          ..moveTo(32 * k, 10 * k)
          ..quadraticBezierTo(20 * k, 40 * k, 30 * k, 54 * k)
          ..quadraticBezierTo(50 * k, 70 * k, 70 * k, 54 * k)
          ..quadraticBezierTo(80 * k, 40 * k, 68 * k, 10 * k), line);
        stem(62, 92);
      case BarGlass.mug:
        canvas.drawRect(r(26, 34, 36, 52), liquid);
        canvas.drawPath(poly([[24, 20], [26, 88], [62, 88], [64, 20]]), line);
        canvas.drawPath(Path()
          ..moveTo(64 * k, 34 * k)
          ..quadraticBezierTo(84 * k, 34 * k, 82 * k, 54 * k)
          ..quadraticBezierTo(80 * k, 70 * k, 63 * k, 70 * k), line);
      case BarGlass.irish:
        canvas.drawPath(poly([[34, 26], [66, 26], [62, 62], [38, 62]], close: true), liquid);
        canvas.drawRect(r(34, 26, 32, 8), Paint()..color = color.withValues(alpha: .35));
        canvas.drawPath(poly([[32, 12], [38, 66], [62, 66], [68, 12]]), line);
        canvas.drawPath(Path()
          ..moveTo(67 * k, 24 * k)
          ..quadraticBezierTo(82 * k, 26 * k, 78 * k, 42 * k)
          ..quadraticBezierTo(74 * k, 52 * k, 64 * k, 50 * k), line);
        stem(66, 90);
      case BarGlass.tiki:
        canvas.drawPath(poly([[34, 30], [66, 30], [64, 86], [36, 86]], close: true), liquid);
        canvas.drawPath(poly([[32, 14], [36, 90], [64, 90], [68, 14]]), line);
        // Лицо тики: глаза, нос, рот.
        canvas.drawLine(p(40, 40), p(47, 40), line);
        canvas.drawLine(p(53, 40), p(60, 40), line);
        canvas.drawLine(p(50, 44), p(50, 60), line);
        canvas.drawRect(r(41, 66, 18, 8), line);
        canvas.drawLine(p(60, 4), p(52, 30), line..strokeWidth = 2 * k);
    }
  }

  @override
  bool shouldRepaint(covariant _GlassPainter old) => old.glass != glass || old.color != color || old.fill != fill;
}

class _ToolPainter extends _AtlasPainter {
  final BarTool tool;
  _ToolPainter(this.tool, super.color);

  Paint get solid => Paint()..color = color.withValues(alpha: .18);

  @override
  void draw(Canvas canvas) {
    switch (tool) {
      case BarTool.boston:
        canvas.drawPath(poly([[30, 40], [34, 92], [62, 92], [66, 40]], close: true), solid);
        canvas.drawPath(poly([[30, 40], [34, 92], [62, 92], [66, 40]], close: true), line);
        canvas.drawPath(poly([[34, 46], [28, 8], [60, 8], [60, 46]]), line);
      case BarTool.cobbler:
        canvas.drawPath(poly([[30, 46], [34, 92], [66, 92], [70, 46]], close: true), solid);
        canvas.drawPath(poly([[30, 46], [34, 92], [66, 92], [70, 46]], close: true), line);
        canvas.drawPath(poly([[32, 46], [40, 24], [60, 24], [68, 46]], close: true), line);
        canvas.drawRRect(RRect.fromRectAndRadius(r(44, 10, 12, 14), Radius.circular(3 * k)), line);
      case BarTool.jigger:
        canvas.drawPath(poly([[30, 10], [70, 10], [54, 48], [46, 48]], close: true), solid);
        canvas.drawPath(poly([[30, 10], [70, 10], [54, 48], [46, 48]], close: true), line);
        canvas.drawPath(poly([[46, 52], [54, 52], [66, 90], [34, 90]], close: true), line);
        canvas.drawLine(p(40, 62), p(60, 62), line..strokeWidth = 1.6 * k);
      case BarTool.spoon:
        final twist = Path()..moveTo(50 * k, 6 * k);
        for (var y = 6.0; y < 80; y += 6) {
          twist.quadraticBezierTo((y ~/ 6).isEven ? 54 * k : 46 * k, (y + 3) * k, 50 * k, (y + 6) * k);
        }
        canvas.drawPath(twist, line);
        canvas.drawOval(r(42, 80, 16, 14), solid);
        canvas.drawOval(r(42, 80, 16, 14), line);
        canvas.drawCircle(p(50, 4), 3 * k, line);
      case BarTool.hawthorne:
        canvas.drawOval(r(18, 30, 52, 40), solid);
        canvas.drawOval(r(18, 30, 52, 40), line);
        final spring = Path()..moveTo(22 * k, 66 * k);
        for (var x = 22.0; x < 66; x += 6) {
          spring.quadraticBezierTo((x + 3) * k, 76 * k, (x + 6) * k, 66 * k);
        }
        canvas.drawPath(spring, line..strokeWidth = 1.8 * k);
        canvas.drawLine(p(70, 50), p(94, 50), line);
        for (final x in [32.0, 44.0, 56.0]) {
          canvas.drawCircle(p(x, 46), 2 * k, line..strokeWidth = 1.4 * k);
        }
      case BarTool.julep:
        canvas.drawOval(r(14, 32, 46, 36), solid);
        canvas.drawOval(r(14, 32, 46, 36), line);
        for (final pt in [[26, 44], [37, 42], [48, 44], [30, 54], [42, 56], [24, 54], [36, 62]]) {
          canvas.drawCircle(p(pt[0].toDouble(), pt[1].toDouble()), 2 * k, line..strokeWidth = 1.4 * k);
        }
        canvas.drawLine(p(60, 50), p(94, 42), line);
      case BarTool.fine:
        final cone = Path()
          ..moveTo(18 * k, 34 * k)
          ..quadraticBezierTo(40 * k, 80 * k, 62 * k, 34 * k)
          ..close();
        canvas.drawPath(cone, solid);
        canvas.drawPath(cone, line);
        for (var x = 26.0; x < 58; x += 6) {
          canvas.drawLine(p(x, 36), p(40 + (x - 40) * .5, 62), line..strokeWidth = 1 * k);
        }
        canvas.drawLine(p(62, 34), p(94, 30), line);
      case BarTool.muddler:
        canvas.drawRRect(RRect.fromRectAndRadius(r(42, 8, 16, 64), Radius.circular(6 * k)), solid);
        canvas.drawRRect(RRect.fromRectAndRadius(r(42, 8, 16, 64), Radius.circular(6 * k)), line);
        canvas.drawRRect(RRect.fromRectAndRadius(r(38, 72, 24, 18), Radius.circular(3 * k)), line);
        for (var x = 42.0; x < 60; x += 5) {
          canvas.drawLine(p(x, 90), p(x, 94), line..strokeWidth = 1.6 * k);
        }
      case BarTool.mixingGlass:
        canvas.drawRect(r(28, 40, 44, 50), solid);
        canvas.drawPath(poly([[24, 18], [28, 92], [72, 92], [76, 18]]), line);
        canvas.drawPath(poly([[24, 18], [16, 14], [24, 24]]), line);
        for (var x = 32.0; x < 72; x += 8) {
          canvas.drawLine(p(x, 60), p(x + 4, 86), line..strokeWidth = 1 * k);
        }
      case BarTool.peeler:
        canvas.drawRRect(RRect.fromRectAndRadius(r(44, 50, 12, 42), Radius.circular(5 * k)), solid);
        canvas.drawRRect(RRect.fromRectAndRadius(r(44, 50, 12, 42), Radius.circular(5 * k)), line);
        canvas.drawPath(poly([[50, 50], [30, 20], [30, 10]]), line);
        canvas.drawPath(poly([[50, 50], [70, 20], [70, 10]]), line);
        canvas.drawLine(p(30, 14), p(70, 14), line..strokeWidth = 2 * k);
      case BarTool.press:
        canvas.drawOval(r(18, 40, 40, 22), solid);
        canvas.drawOval(r(18, 40, 40, 22), line);
        canvas.drawLine(p(58, 51), p(92, 64), line);
        canvas.drawLine(p(18, 51), p(8, 36), line);
        canvas.drawArc(r(22, 28, 32, 26), 3.14, 3.14, false, line);
      case BarTool.pourer:
        canvas.drawPath(poly([[38, 92], [38, 56], [44, 48], [56, 48], [62, 56], [62, 92]]), line);
        canvas.drawRRect(RRect.fromRectAndRadius(r(42, 34, 16, 14), Radius.circular(3 * k)), solid);
        canvas.drawRRect(RRect.fromRectAndRadius(r(42, 34, 16, 14), Radius.circular(3 * k)), line);
        canvas.drawPath(poly([[48, 34], [62, 6], [66, 8], [54, 34]]), line);
    }
  }

  @override
  bool shouldRepaint(covariant _ToolPainter old) => old.tool != tool || old.color != color;
}
