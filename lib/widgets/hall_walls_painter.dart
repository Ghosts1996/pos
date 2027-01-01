import 'package:flutter/foundation.dart' show listEquals, setEquals;
import 'package:flutter/material.dart';

import '../build_info.dart';
import '../models/hall_fixture.dart';
import '../models/hall_label.dart';
import '../models/hall_wall.dart';
import '../theme/app_colors.dart';
import '../theme/app_theme.dart';
import '../utils/hall_layout.dart';
import '../utils/hall_room.dart';
import 'hall_fixture_art.dart';
import 'hall_floor.dart';
import 'hall_table_art.dart';

/// Двери и проёмы схемы отрезками — ими закрыты помещения (hallRoomContours).
List<HallDoorLine> hallDoorLines(List<HallLabel> labels) => [
      for (final l in labels)
        if (l.fixture?.kind == HallFixtureKind.door) l.fixture!.doorLine(l.at),
    ];

/// Стены зала «как на чертеже»: мягкая тень под стеной, светлый контур и
/// тело стены между двумя линиями контура, помещение внутри замкнутого
/// контура чуть подсвечено.
///
/// Все стены рисуются слоями разом — сначала тени, потом контуры, потом
/// тела: там, где две стены сходятся, они сливаются в одну, без линий
/// внахлёст. Поверх — подписи («Вход», «Кухня», заметки) заглавными с
/// разрядкой, как на чертеже.
class HallWallsPainter extends CustomPainter {
  final List<HallWall> walls;
  final List<HallLabel> labels;

  /// Цвет контура стены.
  final Color line;

  /// Цвет пола: тело стены — между полом и контуром.
  final Color floor;

  /// Стены, выделенные цветом [highlightColor] (выбранная в редакторе).
  final Set<String> highlighted;
  final Color? highlightColor;

  /// Без тени — для черновика в редакторе, который рисуется поверх столов.
  final bool shadow;

  /// Где пол (см. hallRoomContours) и площадки под столами вне стен.
  final List<List<Offset>> rooms;
  final List<Rect> patches;

  HallWallsPainter({
    required this.walls,
    required this.line,
    required this.floor,
    this.labels = const [],
    this.highlighted = const {},
    this.highlightColor,
    this.shadow = true,
    this.rooms = const [],
    this.patches = const [],
  }) : super(repaint: HallStone.instance);

  /// Надпись подписи [text] цветом [color] — заглавными с разрядкой.
  static TextPainter labelPainter(String text, Color color) => TextPainter(
        text: TextSpan(
          // В SaaS — обычными буквами: «Вход», «Кухня».
          text: kSaasMode ? text : text.toUpperCase(),
          style: TextStyle(
            // Подпись рисуется прямо на холсте и шрифт темы не наследует —
            // без имени она была бы системным шрифтом, не как вся касса.
            fontFamily: AppFonts.sans,
            color: color,
            fontSize: kHallLabelFontSize,
            fontWeight: kSaasMode ? FontWeight.w600 : FontWeight.w800,
            letterSpacing: kSaasMode ? 0 : kHallLabelFontSize * 0.14,
            height: 1.1,
          ),
        ),
        textDirection: TextDirection.ltr,
        maxLines: 1,
      )..layout();

  /// Место подписи на холсте — для кадра схемы и касаний в редакторе.
  static Rect labelRect(HallLabel l) {
    if (l.fixture case final f?) {
      final box = f.bounds.shift(l.at);
      if (l.caption.isEmpty) return box;
      final tp = labelPainter(l.caption, const Color(0xFF000000));
      return box.expandToInclude(Rect.fromCenter(center: l.at + f.captionAt(tp.width), width: tp.width, height: tp.height + 4));
    }
    final tp = labelPainter(l.text, const Color(0xFF000000));
    return Rect.fromCenter(center: l.at, width: tp.width, height: tp.height);
  }

  /// Цвет подписи: приглушённый цвет стен.
  static Color labelColorFor(Color line) =>
      // Стены кассы светлее надписей; у приложения гостя цвета свои — от них и идём.
      HallArt.brand?.sub ??
      (kSaasMode && (line == const Color(0xFFFFFDF9) || line == const Color(0xFF5F4C3B))
          ? AppColors.textMuted
          : line.withValues(alpha: AppColors.isLight ? 0.85 : 0.55));

  static Path pathOf(HallWall w) {
    final p = Path()..moveTo(w.points.first.dx, w.points.first.dy);
    for (final pt in w.points.skip(1)) {
      p.lineTo(pt.dx, pt.dy);
    }
    if (w.closed) p.close();
    return p;
  }

  /// Помещение: замкнутый контур или почти замкнутый — с проёмом входа не
  /// шире трёх столов.
  static bool enclosesRoom(HallWall w) =>
      w.points.length >= 3 && (w.closed || (w.points.first - w.points.last).distance <= kHallTile * 3);

  Paint _stroke(Color color, double width) => Paint()
    ..color = color
    ..style = PaintingStyle.stroke
    ..strokeWidth = width
    ..strokeJoin = StrokeJoin.miter
    ..strokeMiterLimit = 4
    ..strokeCap = StrokeCap.square;

  @override
  void paint(Canvas canvas, Size size) {
    _paintWalls(canvas, size);
    // Двери — поверх стен: проём прорезает стену.
    _paintFixtures(canvas, HallFixtureKind.door);
    // Подписи — поверх стен: «Вход» у проёма, «Кухня» в комнате.
    for (final l in labels) {
      final text = l.caption;
      if (text.isEmpty) continue;
      final color = highlighted.contains(l.id) && highlightColor != null ? highlightColor! : labelColorFor(line);
      final tp = labelPainter(text, color);
      final at = l.fixture == null ? l.at : l.at + l.fixture!.captionAt(tp.width);
      tp.paint(canvas, at - Offset(tp.width / 2, tp.height / 2));
    }
  }

  /// Двери и лестницы, чьи тени лежат в картинке пола. Не там — та, что
  /// сейчас в руках (картинка менялась бы на каждый сантиметр), и далёкие от
  /// зала: из-за них пол стал бы грубее.
  late final Set<String> _onFloor = () {
    final box = kSaasMode && shadow ? hallFloorPath(rooms, patches)?.getBounds().inflate(200) : null;
    return {
      if (box != null)
        for (final l in labels)
          if (l.fixture != null && !highlighted.contains(l.id) && box.overlaps(l.fixture!.bounds.shift(l.at))) l.id,
    };
  }();

  void _paintFixtures(Canvas canvas, HallFixtureKind kind) {
    for (final l in labels) {
      if (l.fixture?.kind != kind) continue;
      paintHallFixture(canvas, l.fixture!, l.at, floor: floor, wall: line,
          shadows: !_onFloor.contains(l.id),
          selected: highlighted.contains(l.id) ? highlightColor : null);
    }
  }

  void _paintWalls(Canvas canvas, Size size) {
    final shown = [
      for (final w in walls)
        if (w.isValid) w
    ];
    if (shown.isEmpty && (patches.isEmpty || !kSaasMode)) return _paintFixtures(canvas, HallFixtureKind.stairs);
    final paths = {for (final w in shown) w.id: pathOf(w)};
    Color edgeOf(HallWall w) => highlighted.contains(w.id) && highlightColor != null ? highlightColor! : line;
    if (kSaasMode) {
      _paintRooms(canvas, shown, paths, edgeOf);
      return;
    }
    _paintFixtures(canvas, HallFixtureKind.stairs);

    // Пол помещения — лёгкий отсвет от края к центру.
    for (final w in shown.where(enclosesRoom)) {
      final b = w.bounds;
      final room = Path()..addPolygon(w.points, true);
      canvas.drawPath(
        room,
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [edgeOf(w).withValues(alpha: 0.075), edgeOf(w).withValues(alpha: 0.025)],
          ).createShader(b),
      );
    }

    if (shadow) {
      final soft = _stroke(Colors.black.withValues(alpha: AppColors.isLight ? 0.12 : 0.38), kHallWallWidth + 6)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 7);
      for (final p in paths.values) {
        canvas.drawPath(p.shift(const Offset(0, 5)), soft);
      }
    }

    // Контур: полная толщина стены цветом линии.
    for (final w in shown) {
      canvas.drawPath(paths[w.id]!, _stroke(edgeOf(w), kHallWallWidth));
    }

    // Тело стены поверх контура: от контура остаются две тонкие линии по
    // краям, как на чертеже. Перелив — чтобы стена не была плоской. Концы
    // — встык (см. hallWallBodyPoints): перегородка сливается со стеной,
    // в которую упирается, без засечки на её контуре.
    const body = kHallWallWidth - 4.5;
    final bounds = Offset.zero & size;
    for (final w in shown) {
      final edge = edgeOf(w);
      final bodyPath = w.closed
          ? paths[w.id]!
          : pathOf(HallWall(id: w.id, zone: w.zone, points: hallWallBodyPoints(w, shown, body / 2)));
      canvas.drawPath(
        bodyPath,
        _stroke(Colors.white, body)
          ..strokeCap = StrokeCap.butt
          ..shader = LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: AppColors.isLight
                ? [Color.lerp(floor, edge, 0.30)!, Color.lerp(floor, edge, 0.20)!]
                : [Color.lerp(floor, edge, 0.34)!, Color.lerp(floor, edge, 0.18)!],
          ).createShader(bounds),
      );
    }
  }

  /// Толщина стены в SaaS: с тенью, светлой гранью и латунной нитью.
  static const double _thick = 13;

  void _paintRooms(Canvas canvas, List<HallWall> shown, Map<String, Path> paths, Color Function(HallWall) edgeOf) {
    final room = hallFloorPath(rooms, patches);
    Paint stroke(Color c, double width) => Paint()
      ..color = c
      ..style = PaintingStyle.stroke
      ..strokeWidth = width
      ..strokeJoin = StrokeJoin.round
      ..strokeCap = StrokeCap.round;
    final still = [for (final l in labels) if (_onFloor.contains(l.id)) l];
    void shadows(Canvas c) {
      final soft = stroke(Colors.black.withValues(alpha: HallArt.isLight ? 0.2 : 0.5), _thick + 3)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 6);
      // Одной тенью: размытие на весь зал у каждой стены своё — долго и
      // много памяти видеочипа.
      final all = Path();
      for (final p in paths.values) {
        all.addPath(p, const Offset(2, 6));
      }
      c.drawPath(all, soft);
      for (final l in still) {
        paintHallFixtureShadows(c, l.fixture!, l.at);
      }
    }

    if (room != null) {
      paintHallFloor(canvas, room, floor,
          key: [for (final w in shown) '${w.closed}${w.points}'].join() + '${identityHashCode(rooms)}$patches${[for (final l in still) '${l.at}${l.fixture.hashCode}']}',
          around: [for (final l in still) l.fixture!.bounds.shift(l.at).inflate(16)],
          rim: () => hallFloorRim(rooms, patches, shown, hallDoorLines(labels)), shadows: shadow ? shadows : null);
    } else if (shadow) {
      shadows(canvas);
    }
    // Лестницы — на полу, стена их край закрывает.
    _paintFixtures(canvas, HallFixtureKind.stairs);
    final light = HallArt.isLight;
    // Слоями по всем стенам: перегородка врастает в стену без шва.
    for (final w in shown) {
      canvas.drawPath(paths[w.id]!, stroke(light ? Color.lerp(edgeOf(w), const Color(0xFF8A6A42), 0.42)! : Color.lerp(edgeOf(w), Colors.black, 0.45)!, _thick));
    }
    for (final w in shown) {
      canvas.drawPath(paths[w.id]!, stroke(edgeOf(w), _thick - 2.4));
    }
    for (final w in shown) {
      canvas.drawPath(paths[w.id]!, stroke(HallArt.now.brass.withValues(alpha: light ? 0.75 : 0.9), 1.7));
    }
  }

  static bool _same(HallWall a, HallWall b) =>
      identical(a, b) || (a.id == b.id && a.closed == b.closed && listEquals(a.points, b.points));

  @override
  bool shouldRepaint(covariant HallWallsPainter old) {
    if (old.line != line ||
        old.floor != floor ||
        old.highlightColor != highlightColor ||
        old.shadow != shadow ||
        !identical(old.rooms, rooms) && (old.rooms.isNotEmpty || rooms.isNotEmpty) ||
        !listEquals(old.patches, patches) ||
        !setEquals(old.highlighted, highlighted) ||
        old.walls.length != walls.length ||
        old.labels.length != labels.length) {
      return true;
    }
    for (var i = 0; i < labels.length; i++) {
      final a = old.labels[i], b = labels[i];
      if (a.id != b.id || a.text != b.text || a.at != b.at || a.fixture != b.fixture) return true;
    }
    for (var i = 0; i < walls.length; i++) {
      if (!_same(old.walls[i], walls[i])) return true;
    }
    return false;
  }
}
