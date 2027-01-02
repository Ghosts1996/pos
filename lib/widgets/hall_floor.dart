import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;

import '../services/venue_service.dart';
import '../theme/app_colors.dart';
import 'hall_table_art.dart';

/// Полы на выбор в редакторе зала: номер файла и название. Первый — обычный.
/// Плитку рисует tool/hall/floors.py; тот же список — HALL_FLOORS в
/// hall-art.js. Незнакомый номер (новый пол, старая касса) — мрамор.
const kHallFloors = [
  ('stone', 'Мрамор'),
  ('fans', 'Веера'),
  ('pattern', 'Звёзды'),
  ('cubes', 'Кубы'),
  ('deco', 'Ар-деко'),
  ('petals', 'Лепестки'),
];

String hallFloorId(String id) => kHallFloors.any((f) => f.$1 == id) ? id : kHallFloors.first.$1;

String hallFloorAsset(String id, {required bool light}) => 'assets/hall/$id-${light ? 'light' : 'dark'}.webp';

/// Картинка пола: мрамор или плитка, у каждого тёмная и светлая. Мрамор —
/// полупрозрачный, ложится на цвет пола: у гостя камень в тоне заведения.
/// Плитка — своего цвета. Те же файлы — в веб-версии гостя (app/hall/).
class HallStone extends ChangeNotifier {
  HallStone._() {
    VenueService.instance.notifier.addListener(_follow);
  }
  static final instance = HallStone._();

  final _ready = <(String, bool), ui.Image>{};
  final _asked = <(String, bool)>{};

  /// Последний готовый: пока грузится новый, на схеме лежит прежний.
  final _shown = <bool, ui.Image>{};
  late String _kind = hallFloorId(VenueService.instance.cached.hallFloor);

  /// Какой пол выбрало заведение (редактор зала).
  String get kind => _kind;

  void _follow() {
    final now = hallFloorId(VenueService.instance.cached.hallFloor);
    if (now == _kind) return;
    _kind = now;
    notifyListeners();
  }

  /// Ещё не загрузился — null: пол пока ровный, картинка придёт следом.
  ui.Image? of({required bool light}) {
    final got = _ready[(_kind, light)];
    if (got != null) return _shown[light] = got;
    if (!_asked.contains((_kind, light))) load(light: light);
    return _shown[light];
  }

  Future<void> load({required bool light}) async {
    final which = (_kind, light);
    _asked.add(which);
    try {
      final data = await rootBundle.load(hallFloorAsset(_kind, light: light));
      final codec = await ui.instantiateImageCodec(data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes));
      _ready[which] = (await codec.getNextFrame()).image;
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

/// Фриз: вдоль стен — полоса гладкого камня и две латунные нити. Рисунок
/// плитки не упирается в стену обрывком, а лежит ковром посреди зала.
void _frieze(Canvas canvas, Path room, Rect box, bool light) {
  final dim = light ? const Color(0xFFB08C56) : const Color(0xFF7C5D32), lit = light ? const Color(0xFFDCC08D) : const Color(0xFFE6C38A);
  final brass = LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: [dim, lit, dim, dim, lit, dim]).createShader(box);
  final stone = light ? const Color(0xFFEFE7DA) : const Color(0xFF17130F);
  canvas
    ..save()
    ..clipPath(room);
  for (final (edge, metal) in kHallFrieze) {
    final p = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = edge * 2;
    if (metal) {
      p.shader = brass;
    } else {
      p.color = stone;
    }
    canvas.drawPath(room, p);
  }
  canvas.restore();
}

/// Слои фриза от стены: докуда и латунь ли. То же — HALL_FRIEZE в hall-art.js.
const kHallFrieze = [(46.0, true), (44.4, false), (38.2, true), (37.4, false)];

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
  if (HallStone.instance.kind != kHallFloors.first.$1) _frieze(canvas, room, box, light);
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

/// Образец пола на кнопке выбора: освещённый кусок, где виден рисунок.
class HallFloorThumb extends StatelessWidget {
  final String id;
  const HallFloorThumb(this.id, {super.key});

  @override
  Widget build(BuildContext context) {
    final light = HallArt.isLight;
    return ClipRRect(
      borderRadius: BorderRadius.circular(10),
      child: ColoredBox(
        // Мрамор прозрачный — под ним пол, освещённый лампой.
        color: light ? AppColors.palette.hallFloor : Color.lerp(AppColors.palette.hallFloor, HallArt.now.glow, 0.17)!,
        child: OverflowBox(
          alignment: id == kHallFloors.first.$1 ? const Alignment(-0.5, 0.15) : Alignment.center,
          minWidth: 252,
          maxWidth: 252,
          minHeight: 252,
          maxHeight: 252,
          child: ColorFiltered(
            // На карточке рисунок заметнее, чем на полу: там он тихий, под столами.
            colorFilter: _bold(id, light),
            child: Image(
            // Мельче, чем на схеме: шесть полных картинок — лишняя память.
            image: ResizeImage(AssetImage(hallFloorAsset(id, light: light)), width: (252 * MediaQuery.devicePixelRatioOf(context)).round()),
            fit: BoxFit.fill,
            filterQuality: FilterQuality.medium,
            errorBuilder: (_, __, ___) => const SizedBox.expand(),
          )),
        ),
      ),
    );
  }

  static ColorFilter _bold(String id, bool light) {
    if (id == kHallFloors.first.$1) return const ColorFilter.mode(Color(0x00000000), BlendMode.dst);
    final (r, g, b) = light ? (243.0, 237.0, 227.0) : (34.0, 28.0, 23.0);
    return ColorFilter.matrix([1.5, 0, 0, 0, -r / 2, 0, 1.5, 0, 0, -g / 2, 0, 0, 1.5, 0, -b / 2, 0, 0, 0, 1, 0]);
  }
}
