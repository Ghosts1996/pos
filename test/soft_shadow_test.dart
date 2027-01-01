import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/widgets/soft_shadow.dart';

const _size = Size(240, 200);

Future<List<int>> _pixels(void Function(Canvas c) paint) async {
  final rec = ui.PictureRecorder();
  final c = Canvas(rec)..drawColor(const Color(0xFFE8E0D4), BlendMode.src);
  paint(c);
  final img = await rec.endRecording().toImage(_size.width.toInt(), _size.height.toInt());
  return (await img.toByteData())!.buffer.asUint8List();
}

/// Самое большое и среднее отличие по точкам, 0…255.
(int, double) _diff(List<int> a, List<int> b) {
  var worst = 0, sum = 0;
  for (var i = 0; i < a.length; i++) {
    final d = (a[i] - b[i]).abs();
    if (d > worst) worst = d;
    sum += d;
  }
  return (worst, sum / a.length);
}

void main() {
  final r = RRect.fromRectAndRadius(const Rect.fromLTWH(50, 40, 130, 90), const Radius.circular(24));
  const color = Color(0x80000000);

  // Готовая маска должна выглядеть так же, как настоящее размытие, — и при
  // первом рисовании, и когда берётся из памяти, и при любом масштабе.
  for (final (name, sigma) in [('мелкая', 1.6), ('обычная', 7.0), ('широкая', 15.5)]) {
    for (final zoom in [1.0, 0.5, 1.6]) {
      test('тень $name, масштаб $zoom — как размытие', () async {
        final want = await _pixels((c) => c
          ..scale(zoom)
          ..drawRRect(r, Paint()..color = color..maskFilter = MaskFilter.blur(BlurStyle.normal, sigma)));
        for (var pass = 0; pass < 2; pass++) {
          final got = await _pixels((c) {
            c.scale(zoom);
            SoftShadow.rrect(c, r, color, sigma);
          });
          final (worst, mean) = _diff(want, got);
          expect(worst, lessThan(22), reason: 'проход $pass');
          expect(mean, lessThan(1.2), reason: 'проход $pass');
        }
      });
    }
  }

  test('фигуры одного размера, но разной формы — разные тени', () async {
    Future<List<int>> tri(List<Offset> p) => _pixels((c) => SoftShadow.shape(c, Path()..addPolygon(p, true), '$p', color, 4));
    final a = await tri(const [Offset(40, 40), Offset(140, 40), Offset(40, 140)]);
    final b = await tri(const [Offset(140, 40), Offset(140, 140), Offset(40, 140)]);
    expect(_diff(a, b).$1, greaterThan(60));
  });

  test('карточка с тенью — как у обычного оформления', () async {
    const shadow = [BoxShadow(color: color, blurRadius: 26, offset: Offset(0, 10), spreadRadius: 2)];
    Future<List<int>> box(BoxDecoration d) => _pixels((c) => d.createBoxPainter(() {}).paint(c, const Offset(50, 40), const ImageConfiguration(size: Size(130, 90), textDirection: TextDirection.ltr)));
    final radius = BorderRadius.circular(20);
    final want = await box(BoxDecoration(color: Colors.white, borderRadius: radius, boxShadow: shadow));
    final got = await box(SoftBoxDecoration(color: Colors.white, borderRadius: radius, boxShadow: shadow));
    expect(_diff(want, got).$1, lessThan(22));
    final round = await box(const BoxDecoration(color: Colors.white, shape: BoxShape.circle, boxShadow: shadow));
    final soft = await box(const SoftBoxDecoration(color: Colors.white, shape: BoxShape.circle, boxShadow: shadow));
    expect(_diff(round, soft).$1, lessThan(22));
  });
}
