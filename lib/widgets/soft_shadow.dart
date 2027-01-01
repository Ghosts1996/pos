import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

/// Мягкие тени без размытия на каждый кадр.
///
/// Размытие — самое дорогое, что есть в рисовании: на айфоне (веб-касса) тени
/// столов и карточек занимали больше половины кадра, и схема дёргалась, когда
/// её двигали или приближали. Поэтому каждая тень размывается один раз, хранится
/// маской и дальше только накладывается. Тень и так нечёткая — при любом
/// масштабе маска выглядит так же.
class SoftShadow {
  SoftShadow._();

  static final _masks = <Object, ui.Image>{};
  // Память: до 4 миллионов точек — с запасом на все столы и карточки.
  static const _keep = 4 * 1000 * 1000;
  static int _held = 0;

  static void rrect(Canvas canvas, RRect r, Color color, double sigma) {
    final w = _half(r.width), h = _half(r.height);
    if (w <= 0 || h <= 0) return;
    _draw(canvas, ('r', w, h, _half(r.tlRadiusX), _half(r.trRadiusX), _half(r.blRadiusX), _half(r.brRadiusX), sigma), r.outerRect, color, sigma,
        (c, p) => c.drawRRect(r.shift(-r.outerRect.topLeft), p));
  }

  static void circle(Canvas canvas, Offset center, double radius, Color color, double sigma) =>
      rrect(canvas, RRect.fromRectAndRadius(Rect.fromCircle(center: center, radius: radius), Radius.circular(radius)), color, sigma);

  /// Тень любой фигуры; [key] отличает её от других такого же размера.
  static void shape(Canvas canvas, Path path, Object key, Color color, double sigma) {
    final b = path.getBounds();
    _draw(canvas, ('p', key, _half(b.width), _half(b.height), sigma), b, color, sigma, (c, p) => c.drawPath(path.shift(-b.topLeft), p));
  }

  static double _half(double v) => (v * 2).roundToDouble() / 2;

  static void _draw(Canvas canvas, Object key, Rect box, Color color, double sigma, void Function(Canvas c, Paint p) paint) {
    final pad = sigma * 3 + 1;
    final area = box.inflate(pad);
    var mask = _masks.remove(key);
    if (mask == null) {
      // Чем мягче тень, тем меньше точек ей нужно.
      final k = math.min(2.0, 8 / math.max(1.0, sigma));
      try {
        final rec = ui.PictureRecorder();
        final c = Canvas(rec)
          ..scale(k)
          ..translate(pad, pad);
        paint(c, Paint()
          ..color = const Color(0xFFFFFFFF)
          ..maskFilter = MaskFilter.blur(BlurStyle.normal, sigma));
        final pic = rec.endRecording();
        mask = pic.toImageSync(math.max(1, (area.width * k).ceil()), math.max(1, (area.height * k).ceil()));
        pic.dispose();
      } catch (_) {
        // Видеокарта не дала картинку — размываем напрямую, как раньше.
        canvas
          ..save()
          ..translate(box.left, box.top);
        paint(canvas, Paint()
          ..color = color
          ..maskFilter = MaskFilter.blur(BlurStyle.normal, sigma));
        canvas.restore();
        return;
      }
      _held += mask.width * mask.height;
      while (_held > _keep && _masks.isNotEmpty) {
        final old = _masks.remove(_masks.keys.first)!;
        _held -= old.width * old.height;
        old.dispose();
      }
    }
    _masks[key] = mask; // в конец: последняя нужная
    canvas.drawImageRect(
        mask,
        Offset.zero & Size(mask.width.toDouble(), mask.height.toDouble()),
        area,
        Paint()
          ..filterQuality = FilterQuality.low
          ..colorFilter = ColorFilter.mode(color, BlendMode.srcIn));
  }
}

/// [BoxDecoration], у которой тени не размываются заново на каждый кадр.
class SoftBoxDecoration extends BoxDecoration {
  const SoftBoxDecoration({super.color, super.border, super.borderRadius, super.boxShadow, super.gradient, super.shape});

  @override
  BoxPainter createBoxPainter([VoidCallback? onChanged]) => _SoftBoxPainter(
      this,
      BoxDecoration(color: color, border: border, borderRadius: borderRadius, gradient: gradient, shape: shape).createBoxPainter(onChanged),
      onChanged);
}

class _SoftBoxPainter extends BoxPainter {
  _SoftBoxPainter(this.box, this.rest, super.onChanged);
  final SoftBoxDecoration box;
  final BoxPainter rest;

  @override
  void paint(Canvas canvas, Offset offset, ImageConfiguration configuration) {
    final rect = offset & configuration.size!;
    for (final s in box.boxShadow ?? const <BoxShadow>[]) {
      final r = rect.shift(s.offset).inflate(s.spreadRadius);
      final shape = box.shape == BoxShape.circle
          ? RRect.fromRectAndRadius(Rect.fromCircle(center: r.center, radius: r.shortestSide / 2), Radius.circular(r.shortestSide / 2))
          : (box.borderRadius ?? BorderRadius.zero).resolve(configuration.textDirection).toRRect(r);
      SoftShadow.rrect(canvas, shape, s.color, math.max(0.5, s.blurSigma));
    }
    rest.paint(canvas, offset, configuration);
  }

  @override
  void dispose() {
    rest.dispose();
    super.dispose();
  }
}
