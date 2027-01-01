import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;

import 'hall_table_art.dart';

/// Полированный камень пола: тёмный «Портoро» с золотыми прожилками и белый
/// мрамор для светлой темы. Картинка полупрозрачная и бесшовная — ложится на
/// цвет пола, поэтому у приложения гостя камень в тоне заведения. Те же
/// файлы — в веб-версии гостя (app/hall/).
class HallStone extends ChangeNotifier {
  HallStone._();
  static final instance = HallStone._();

  final _ready = <bool, ui.Image>{};
  final _asked = <bool>{};

  /// Ещё не загрузился — null: пол пока ровный, картинка придёт следом.
  ui.Image? of({required bool light}) {
    final got = _ready[light];
    if (got == null && _asked.add(light)) load(light: light);
    return got;
  }

  Future<void> load({required bool light}) async {
    _asked.add(light);
    try {
      final data = await rootBundle.load('assets/hall/stone-${light ? 'light' : 'dark'}.webp');
      final codec = await ui.instantiateImageCodec(data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes));
      _ready[light] = (await codec.getNextFrame()).image;
      notifyListeners();
    } catch (_) {
      // Не прочиталась — остаётся ровный пол: схема работает и так.
    }
  }
}

/// Сколько точек холста занимает картинка камня.
const double kHallStoneSpan = 1180;

ui.Image? _baked;
Object? _bakedFor;
Rect _bakedBox = Rect.zero;

/// Пол зала. Рисуется один раз и дальше лежит готовой картинкой: размытые
/// тени во весь зал на каждый кадр прокрутки — рывки на слабых моноблоках.
/// [shadows] — тени стен, они ложатся на тот же пол; [key] — что нарисовано.
/// [rim] — где у пола латунная кромка (край без стены).
void paintHallFloor(Canvas canvas, Path room, Color floor, {required Object key, List<Rect> around = const [], Path Function()? rim, void Function(Canvas)? shadows}) {
  final light = HallArt.isLight;
  final want = (key, floor, light, HallArt.now.glow, HallStone.instance.of(light: light));
  if (_bakedFor != want) {
    // Полотно открытой двери выходит за край пола — его тень тоже.
    final box = around.fold(room.getBounds().inflate(26), (Rect a, b) => a.expandToInclude(b));
    final k = math.min(1.5, 2200 / math.max(1.0, box.longestSide));
    try {
      final rec = ui.PictureRecorder();
      final c = Canvas(rec)
        ..scale(k)
        ..translate(-box.left, -box.top);
      _floor(c, room, floor, rim?.call());
      shadows?.call(c);
      final image = rec.endRecording().toImageSync(math.max(1, (box.width * k).ceil()), math.max(1, (box.height * k).ceil()));
      _baked?.dispose();
      _baked = image;
      _bakedBox = Rect.fromLTWH(box.left, box.top, image.width / k, image.height / k);
      _bakedFor = want;
    } catch (_) {
      // Видеокарта не дала картинку — рисуем напрямую.
      _floor(canvas, room, floor, rim?.call());
      shadows?.call(canvas);
      return;
    }
  }
  final image = _baked!;
  canvas.drawImageRect(image, Offset.zero & Size(image.width.toDouble(), image.height.toDouble()), _bakedBox,
      Paint()..filterQuality = FilterQuality.medium);
}

/// Камень, свет из середины и мягкая тень вдоль стен.
void _floor(Canvas canvas, Path room, Color floor, Path? rim) {
  final box = room.getBounds();
  final light = HallArt.isLight;
  if (rim != null) {
    canvas.drawPath(
        rim,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 5
          ..strokeJoin = StrokeJoin.round
          ..color = HallArt.now.brass.withValues(alpha: 0.55));
  }
  canvas.drawPath(room, Paint()..color = floor);
  final stone = HallStone.instance.of(light: light);
  if (stone != null) {
    final k = kHallStoneSpan / stone.width;
    canvas.drawPath(
        room,
        Paint()
          ..shader = ui.ImageShader(stone, TileMode.repeated, TileMode.repeated,
              Float64List.fromList((Matrix4.translationValues(box.left, box.top, 0)..scaleByDouble(k, k, 1, 1)).storage),
              filterQuality: FilterQuality.medium));
  }
  // Свет люстры отражается в камне.
  final c = Offset(box.left + box.width * 0.46, box.top + box.height * 0.36);
  final r = math.max(box.width, box.height) * 0.62;
  // В маленьких координатах: на больших часть видеочипов обрывает свет кругом.
  final spot = Rect.fromCircle(center: Offset.zero, radius: 50);
  canvas
    ..save()
    ..clipPath(room)
    ..translate(c.dx, c.dy)
    ..scale(r / 50)
    ..drawRect(
        spot,
        Paint()
          ..shader = RadialGradient(colors: [
            (light ? Colors.white : HallArt.now.glow).withValues(alpha: light ? 0.40 : 0.11),
            (light ? Colors.white : HallArt.now.glow).withValues(alpha: 0),
          ]).createShader(spot))
    ..restore();
  canvas
    ..save()
    ..clipPath(room)
    ..drawPath(
        room,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 46
          ..color = light ? const Color(0x33735230) : const Color(0x80000000)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 14))
    ..restore();
}
