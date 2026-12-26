import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../models/table_model.dart';
import '../theme/app_colors.dart';
import '../utils/hall_layout.dart';
import 'table_shape.dart';

/// Мебель зала: стол со стульями, стойка с табуретами, угловой диван.
///
/// Плитка на холсте прежнего размера (hallTileSize) — расстановка заведений
/// не сдвигается. Стулья живут в полях плитки, сам стол — внутри: соседние
/// столы, поставленные вплотную, стульями не пересекаются.

/// Что происходит со столом — этим цветом горит всё место: свет, стулья,
/// диван и кольцо. Порядок — кому помочь раньше.
enum HallSignal {
  call('Гость зовёт'),
  order('Новый заказ от гостя'),
  ready('Блюдо готово, заберите'),
  overdue('Время вышло'),
  ending('Скоро уходят'),
  reserved('Бронь'),
  busy('Гости сидят'),
  free('Свободен');

  final String label;
  const HallSignal(this.label);
}

HallSignal hallSignal(TableState state, {bool call = false, bool order = false, int toServe = 0}) => call
    ? HallSignal.call
    : order
        ? HallSignal.order
        : toServe > 0 && state.isBusy
            ? HallSignal.ready
            : switch (state) {
                TableState.overdue => HallSignal.overdue,
                TableState.ending => HallSignal.ending,
                TableState.reserved => HallSignal.reserved,
                _ => state.isBusy ? HallSignal.busy : HallSignal.free,
              };

/// Цвета мебели одной темы.
class HallArt {
  /// Свет места; null — стол не просит внимания (латунь или без света).
  Color? tone(HallSignal s) => switch (s) {
        HallSignal.call || HallSignal.overdue => call,
        HallSignal.order => isLight ? const Color(0xFF2C7DB8) : const Color(0xFF5BB2EA),
        HallSignal.ready => isLight ? const Color(0xFF23875A) : const Color(0xFF4CC48D),
        HallSignal.ending => amber,
        HallSignal.reserved => reserved,
        _ => null,
      };

  /// Занятый стол — полированная латунь, свободный — тёмный камень с латунным
  /// кантом: разницу видно с другого конца зала (владелец, 26.12.2026).
  final Color busy, busyLow;

  /// Столешница: у места, которое просит внимания, — цветом этого состояния.
  (Color, Color) top(Color? tone, {required bool busy}) {
    if (tone == null) return busy ? (this.busy, busyLow) : (idle, idleLow);
    // Янтарь рядом с латунью не отличить — «скоро уходят» оранжевые.
    final c = tone == amber ? const Color(0xFFE9702A) : tone;
    return (Color.lerp(c, Colors.black, 0.2)!, Color.lerp(c, Colors.black, 0.46)!);
  }

  Color onTop(Color? tone, {required bool busy}) => tone != null ? const Color(0xFFFFF8EC) : (busy ? text : textIdle);

  /// Кольцо времени на этой столешнице.
  Color ringOn(Color? tone) => tone != null
      ? Color.lerp(tone, Colors.white, 0.5)!
      : busy.computeLuminance() > 0.3
          ? text
          : ring;

  final Color wood, woodLow, idle, idleLow, picked, pickedLow;
  final Color chair, chairOff, sofa, sofaBack, sofaOff, sofaOffBack;
  final Color text, textIdle, sub, onPicked, onPickedSub, ring, ending, call;

  /// Свет лампы над занятым столом, латунь кантов.
  final Color glow, brass;

  /// Состояния на схеме — вся мебель места: скоро уходят, бронь.
  final Color amber, reserved;

  /// Приложение гостя: фон вокруг комнаты, пол, стены и кнопки схемы — в
  /// цветах заведения. У кассы — null: берутся её собственные.
  final Color? ground, floor, wall, button;
  final bool? _light;
  const HallArt._({
    required this.busy,
    required this.busyLow,
    required this.wood,
    required this.woodLow,
    required this.idle,
    required this.idleLow,
    required this.picked,
    required this.pickedLow,
    required this.chair,
    required this.chairOff,
    required this.sofa,
    required this.sofaBack,
    required this.sofaOff,
    required this.sofaOffBack,
    required this.text,
    required this.textIdle,
    required this.sub,
    required this.onPicked,
    required this.onPickedSub,
    required this.ring,
    required this.ending,
    required this.call,
    required this.glow,
    required this.brass,
    required this.amber,
    required this.reserved,
    this.ground,
    this.floor,
    this.wall,
    this.button,
    bool? light,
  }) : _light = light;

  static const _dusk = HallArt._(
    busy: Color(0xFFEBC381),
    busyLow: Color(0xFFC9964C),
    wood: Color(0xFFA87536),
    woodLow: Color(0xFF6E4A21),
    idle: Color(0xFF66594D),
    idleLow: Color(0xFF483D34),
    picked: Color(0xFFFDF6E9),
    pickedLow: Color(0xFFE6D7BF),
    chair: Color(0xFFC79A5C),
    chairOff: Color(0xFF8B8178),
    sofa: Color(0xFF99643A),
    sofaBack: Color(0xFF643D20),
    sofaOff: Color(0xFF7A7068),
    sofaOffBack: Color(0xFF4C443E),
    text: Color(0xFF24170A),
    textIdle: Color(0xFFEBDDC8),
    sub: Color(0xFF3A2611),
    onPicked: Color(0xFF20170F),
    onPickedSub: Color(0xFF6A5945),
    ring: Color(0xFFF3CF90),
    ending: Color(0xFFF2A644),
    call: Color(0xFFF0553A),
    glow: Color(0xFFFFCB84),
    brass: Color(0xFFD9AF6C),
    amber: Color(0xFFF2A32B),
    reserved: Color(0xFF9C87DC),
  );

  static const _day = HallArt._(
    busy: Color(0xFF7A5230),
    busyLow: Color(0xFF54351B),
    wood: Color(0xFF7A5230),
    woodLow: Color(0xFF54351B),
    idle: Color(0xFFE2C594),
    idleLow: Color(0xFFCBA76F),
    picked: Color(0xFF3B2D21),
    pickedLow: Color(0xFF231910),
    chair: Color(0xFFB07A3C),
    chairOff: Color(0xFFB08D62),
    sofa: Color(0xFF9C6637),
    sofaBack: Color(0xFF6B4220),
    sofaOff: Color(0xFFE6D0AC),
    sofaOffBack: Color(0xFFB99A6C),
    text: Color(0xFFFFF8EC),
    textIdle: Color(0xFF3A2A1A),
    sub: Color(0xFFF7E8D0),
    onPicked: Color(0xFFFBF4E7),
    onPickedSub: Color(0xFFD3C2A9),
    ring: Color(0xFFF3CF90),
    ending: Color(0xFFA54A06),
    call: Color(0xFFB93317),
    glow: Color(0xFFFFB95E),
    brass: Color(0xFFA87A38),
    amber: Color(0xFFE8941A),
    reserved: Color(0xFF7B62C8),
  );

  /// Мебель в цветах заведения. Те же формулы — hallColors в
  /// saas/guest-web/app/palette.js: гость видит одну карту в приложении и на
  /// сайте (test/hall_art_parity_test.dart).
  factory HallArt.tinted({
    required Color bg,
    required Color textColor,
    required Color surface,
    required Color brass,
    required bool light,
    required Color Function(Color) onColor,
    required Color Function(Color color, List<Color> on) readable,
  }) {
    Color mix(Color a, Color b, double t) => Color.lerp(a, b, t)!;
    Color up(double white, double warm) => mix(mix(bg, Colors.white, white), brass, warm);
    Color down(double dark, double warm) => mix(mix(bg, textColor, dark), brass, warm);
    final wood = light ? mix(brass, textColor, 0.30) : mix(bg, brass, 0.56);
    final woodLow = light ? mix(brass, textColor, 0.52) : mix(bg, brass, 0.34);
    final busy = light ? wood : mix(brass, Colors.white, 0.22);
    final busyLow = light ? woodLow : mix(brass, bg, 0.16);
    final idle = light ? mix(brass, Colors.white, 0.60) : up(0.26, 0.05);
    final idleLow = light ? mix(brass, Colors.white, 0.42) : up(0.16, 0.04);
    final chairOff = light ? down(0.26, 0.38) : up(0.38, 0.06);
    final picked = mix(textColor, brass, 0.06);
    final sofa = light ? mix(brass, textColor, 0.12) : mix(bg, brass, 0.62);
    // Самый светлый и самый тёмный край столешницы — надпись читается на обоих.
    final onWood = onColor(mix(busy, busyLow, 0.5));
    return HallArt._(
      busy: busy,
      busyLow: busyLow,
      wood: wood,
      woodLow: woodLow,
      idle: idle,
      idleLow: idleLow,
      picked: picked,
      pickedLow: mix(picked, bg, 0.14),
      chair: brass,
      chairOff: chairOff,
      sofa: sofa,
      sofaBack: light ? mix(brass, textColor, 0.42) : mix(bg, brass, 0.38),
      sofaOff: light ? down(0.05, 0.14) : mix(chairOff, idle, 0.25),
      sofaOffBack: light ? down(0.18, 0.30) : mix(chairOff, bg, 0.40),
      text: onWood,
      textIdle: readable(mix(textColor, idle, 0.12), [idle, idleLow]),
      sub: onWood,
      onPicked: onColor(picked),
      onPickedSub: onColor(picked),
      ring: mix(brass, Colors.white, 0.45),
      ending: brass,
      call: _dusk.call,
      glow: mix(brass, Colors.white, 0.35),
      brass: mix(brass, Colors.white, light ? 0.0 : 0.15),
      amber: brass,
      reserved: _dusk.reserved,
      ground: light ? down(0.05, 0.02) : mix(bg, Colors.black, 0.22),
      floor: light ? mix(surface, Colors.white, 0.6) : mix(mix(bg, Colors.black, 0.10), brass, 0.05),
      wall: light ? mix(surface, Colors.white, 0.9) : up(0.18, 0.14),
      button: light ? mix(bg, textColor, 0.05) : mix(bg, Colors.white, 0.10),
      light: light,
    );
  }

  /// Цвета заведения — ставит приложение гостя (KolibriColors.applyBranding).
  static HallArt? brand;

  static HallArt get now => brand ?? (AppColors.isLight ? _day : _dusk);

  static bool get isLight => brand?._light ?? AppColors.isLight;
}

/// Стулья — в полях плитки: от края стола до края плитки.
const double _margin = 15;

/// Где на плитке сам стол (столешница) — туда же встают подписи.
Rect hallTopRect(TableModel t, Size s) {
  switch (t.shape) {
    case 'bar':
      // Стойка прижата к стороне бармена (поворот), табуреты — напротив.
      const deep = 56.0, edge = 9.0;
      switch (t.rotation % 4) {
        case 1:
          return Rect.fromLTWH(s.width - edge - deep, edge, deep, s.height - edge * 2);
        case 2:
          return Rect.fromLTWH(edge, s.height - edge - deep, s.width - edge * 2, deep);
        case 3:
          return Rect.fromLTWH(edge, edge, deep, s.height - edge * 2);
        default:
          return Rect.fromLTWH(edge, edge, s.width - edge * 2, deep);
      }
    case 'corner':
      // Диван по двум сторонам, стол — в углу между ними.
      final e = cornerElbowRect(s, t.rotation);
      const back = 42.0, side = 78.0;
      final left = e.left == 0 ? back : s.width - back - side;
      final top = e.top == 0 ? back : s.height - back - side;
      return Rect.fromLTWH(left, top, side, side);
    default:
      return (Offset.zero & s).deflate(_margin);
  }
}

/// Рабочая полка бармена на стойке.
const double kHallBarShelf = 14;

/// Куда встают подписи: у стойки — мимо полки бармена.
Rect hallLabelRect(TableModel t, Rect top) {
  if (t.shape != 'bar') return top.deflate(t.shape == 'circle' ? 12 : 7);
  const shelf = kHallBarShelf + 2;
  return switch (t.rotation % 4) {
    1 => Rect.fromLTRB(top.left + 3, top.top + 7, top.right - shelf, top.bottom - 7),
    2 => Rect.fromLTRB(top.left + 7, top.top + 4, top.right - 7, top.bottom - shelf),
    3 => Rect.fromLTRB(top.left + shelf, top.top + 7, top.right - 3, top.bottom - 7),
    _ => Rect.fromLTRB(top.left + 7, top.top + shelf, top.right - 7, top.bottom - 4),
  };
}

/// Одно место: прямой стул, табурет или дуга у круглого стола.
class _Seat {
  final Offset at;
  final double angle; // радианы: куда смотрит спинка (0 — вверх)
  final double length;
  final bool stool;
  const _Seat(this.at, this.angle, this.length, {this.stool = false});
}

/// Сколько стульев у каждой стороны: верх, низ, лево, право.
({int top, int bottom, int left, int right}) hallSeatSides(int seats, Size top, {bool round = false}) {
  final n = math.max(0, seats);
  final wide = top.width >= top.height;
  final long = math.max(top.width, top.height), short = math.min(top.width, top.height);
  if (long < short * 1.3) {
    final c = [0, 0, 0, 0];
    for (var i = 0; i < math.min(n, 12); i++) {
      c[i % 4]++;
    }
    return (top: c[0], bottom: c[1], left: c[2], right: c[3]);
  }
  final cap = math.max(1, ((round ? long - short * 0.7 : long) / 27).floor());
  var ends = n > cap * 2 ? math.min(2, n - cap * 2) : (n.isOdd ? 1 : 0);
  if (n == 1) ends = 0;
  final rest = math.min(cap * 2, n - ends);
  final a = (rest / 2).ceil(), b = rest - a;
  final e1 = ends > 0 ? 1 : 0, e2 = ends > 1 ? 1 : 0;
  return wide ? (top: a, bottom: b, left: e2, right: e1) : (top: e2, bottom: e1, left: a, right: b);
}

List<_Seat> _seatsOf(TableModel t, Size size, Rect top) {
  if (t.shape == 'corner') return const [];
  final out = <_Seat>[];
  if (t.shape == 'bar') {
    final wide = t.rotation.isEven;
    final len = (wide ? top.width : top.height) - 14;
    final n = math.min(math.max(1, t.seats), math.max(1, (len / 26).floor()));
    final across = switch (t.rotation % 4) {
      1 => top.left - 17,
      2 => top.top - 17,
      3 => top.right + 17,
      _ => top.bottom + 17,
    };
    for (var i = 0; i < n; i++) {
      final along = (wide ? top.left : top.top) + 7 + len * (i + 0.5) / n;
      out.add(_Seat(wide ? Offset(along, across) : Offset(across, along), 0, 18, stool: true));
    }
    return out;
  }
  if (t.shape == 'circle') {
    final n = math.min(math.max(0, t.seats), 12);
    final r = top.width / 2;
    for (var i = 0; i < n; i++) {
      final a = math.pi * 2 * i / n;
      out.add(_Seat(top.center + Offset(math.sin(a), -math.cos(a)) * r, a, n > 8 ? 17 : (n > 6 ? 21 : 27)));
    }
    return out;
  }
  final oval = t.shape == 'oval';
  final sides = hallSeatSides(t.seats, top.size, round: oval);
  void line(int count, double angle, double across, double from, double to) {
    final horizontal = angle == 0 || angle == math.pi;
    // У овального стула сбоку сидят только вдоль прямой части.
    final trim = oval && (horizontal == (top.width >= top.height)) ? top.shortestSide * 0.32 : 4.0;
    final a = from + trim, len = to - from - trim * 2;
    for (var i = 0; i < count; i++) {
      final p = a + len * (i + 0.5) / count;
      out.add(_Seat(horizontal ? Offset(p, across) : Offset(across, p), angle, math.min(29, len / count - 5)));
    }
  }

  line(sides.top, 0, top.top, top.left, top.right);
  line(sides.bottom, math.pi, top.bottom, top.left, top.right);
  line(sides.left, -math.pi / 2, top.left, top.top, top.bottom);
  line(sides.right, math.pi / 2, top.right, top.top, top.bottom);
  return out;
}

/// Контур столешницы от середины верхней стороны по часовой стрелке —
/// кольцо времени убывает от «12 часов», как на часах.
Path _clockPath(Rect r, double radius) {
  final k = math.min(radius, r.shortestSide / 2);
  final c = Radius.circular(k);
  return Path()
    ..moveTo(r.center.dx, r.top)
    ..lineTo(r.right - k, r.top)
    ..arcToPoint(Offset(r.right, r.top + k), radius: c)
    ..lineTo(r.right, r.bottom - k)
    ..arcToPoint(Offset(r.right - k, r.bottom), radius: c)
    ..lineTo(r.left + k, r.bottom)
    ..arcToPoint(Offset(r.left, r.bottom - k), radius: c)
    ..lineTo(r.left, r.top + k)
    ..arcToPoint(Offset(r.left + k, r.top), radius: c)
    ..close();
}

/// Как выглядит стол сейчас.
class HallTableLook {
  /// Гости сидят: столешница светлее, места горят латунью.
  final bool busy;

  /// Выбран — слоновая кость (в светлой теме — шоколад).
  final bool picked;

  /// Гость зовёт — всё место красным.
  final bool call;

  /// Цвет кольца; null — обычный (латунь).
  final Color? alarm;

  /// Сколько времени осталось, 0…1; null — без ограничения.
  final double? left;

  /// Бронь: пунктир вместо кольца.
  final bool reserved;

  /// Сколько мест занято (гостей за столом).
  final int guests;
  const HallTableLook({
    this.busy = false,
    this.picked = false,
    this.call = false,
    this.alarm,
    this.left,
    this.reserved = false,
    this.guests = 0,
  });

  @override
  bool operator ==(Object other) =>
      other is HallTableLook &&
      other.busy == busy &&
      other.picked == picked &&
      other.call == call &&
      other.alarm == alarm &&
      other.left == left &&
      other.reserved == reserved &&
      other.guests == guests;

  @override
  int get hashCode => Object.hash(busy, picked, call, alarm, left, reserved, guests);
}

class HallTablePainter extends CustomPainter {
  final TableModel table;
  final HallTableLook look;
  final HallArt art;
  HallTablePainter(this.table, this.look) : art = HallArt.now;

  double _radius(Rect top) => switch (table.shape) {
        'circle' || 'oval' => top.shortestSide / 2,
        'bar' => 20,
        _ => 24,
      };

  static Color _dark(Color c, double t) => Color.lerp(c, Colors.black, t)!;
  static Color _pale(Color c, double t) => Color.lerp(c, Colors.white, t)!;

  static void _soft(Canvas canvas, RRect r, {double blur = 5, Offset by = const Offset(1.5, 4), double k = 1}) => canvas.drawRRect(
      r.shift(by),
      Paint()
        ..color = Colors.black.withValues(alpha: (HallArt.isLight ? 0.22 : 0.50) * k)
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, blur));

  static Paint _down(Color a, Color b, Rect r) =>
      Paint()..shader = LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [a, b]).createShader(r);

  @override
  void paint(Canvas canvas, Size size) {
    final top = hallTopRect(table, size);
    final radius = _radius(top);
    // Цвет состояния красит всё место: стулья, диван, свет и кольцо.
    final tone = look.call
        ? art.call
        : look.alarm != null
            ? look.alarm!
            : (look.reserved && !look.busy ? art.reserved : null);
    final lit = tone ?? art.chair;

    // Свет горит только там, где сидят или ждут: у свободного стола темно
    // (владелец, 26.12.2026: «за этим точно сидит человек, за тем нет»).
    final on = look.busy || tone != null;
    if (on || look.picked) {
    final pool = Size(top.width / 2 + 40, top.height / 2 + 40);
    canvas
      ..save()
      ..translate(top.center.dx, top.center.dy)
      ..scale(pool.width / 100, pool.height / 100)
      ..drawCircle(
          Offset.zero,
          100,
          Paint()
            ..shader = RadialGradient(colors: [art.glow.withValues(alpha: 0.3), art.glow.withValues(alpha: 0)], stops: const [0.45, 1])
                .createShader(Rect.fromCircle(center: Offset.zero, radius: 100)))
      ..restore();
    }

    // Над занятым столом горит лампа — занятые видно с другого конца зала.
    if (on) {
      final c = table.shape == 'corner' ? Offset.lerp(top.center, size.center(Offset.zero), 0.35)! : top.center;
      final r = table.shape == 'corner' ? 124.0 : math.max(top.shortestSide * 0.5 + 46, 84.0);
      // У длинного стола и стойки свет вытянут вдоль, а не огромным кругом.
      final far = table.shape == 'corner' ? r : math.max(r, top.longestSide * 0.5 + 58);
      canvas
        ..save()
        ..translate(c.dx, c.dy)
        ..scale(top.width > top.height ? far / r : 1, top.height > top.width ? far / r : 1);
      final glow = tone ?? art.glow;
      canvas.drawCircle(
          Offset.zero,
          r,
          Paint()
            ..shader = RadialGradient(colors: [
              glow.withValues(alpha: HallArt.isLight ? 0.54 : 0.58),
              glow.withValues(alpha: HallArt.isLight ? 0.26 : 0.24),
              glow.withValues(alpha: 0),
            ], stops: const [0.25, 0.6, 1]).createShader(Rect.fromCircle(center: Offset.zero, radius: r)));
      canvas.restore();
    }
    if (table.shape == 'corner') _sofa(canvas, size, tone);
    final seats = _seatsOf(table, size, top);
    for (var i = 0; i < seats.length; i++) {
      final s = seats[i];
      final taken = look.busy ? i < math.max(1, look.guests) : tone != null;
      // Пустые места занятого стола — вполсвета: видно и гостей, и что стол занят.
      final c = taken ? lit : (look.busy ? Color.lerp(art.chairOff, lit, 0.4)! : art.chairOff);
      s.stool ? _stool(canvas, s, c) : _chair(canvas, s, c);
    }

    final body = RRect.fromRectAndRadius(top, Radius.circular(radius));
    _soft(canvas, body, blur: 7, by: const Offset(2, 6));
    final (a, b) = look.picked ? (art.picked, art.pickedLow) : art.top(tone, busy: look.busy);
    // Кромка столешницы темнее, сверху — полированная поверхность с бликом.
    canvas
      ..drawRRect(body, Paint()..color = _dark(b, HallArt.isLight && !look.busy && !look.picked ? 0.24 : 0.35))
      ..drawRRect(body.deflate(1.4).shift(const Offset(0, -0.8)), _down(a, b, top));
    if (table.shape == 'bar') _counter(canvas, top);
    if (!look.busy && tone == null) {
      // Латунный кант.
      canvas.drawRRect(
          body.deflate(4.2),
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2
            ..color = (look.picked ? art.onPicked : art.brass).withValues(alpha: look.picked ? 0.22 : 0.7));
    }

    // Кольцо времени — по краю столешницы.
    final ring = look.picked ? tone ?? art.onPicked : art.ringOn(tone);
    final path = _clockPath(top.deflate(3.5), radius - 3.5);
    if (look.busy) {
      final stroke = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3
        ..strokeCap = StrokeCap.round;
      canvas.drawPath(path, stroke..color = ring.withValues(alpha: 0.22));
      final v = look.left;
      if (v == null) {
        // Без ограничения времени — ровная тонкая кайма.
        canvas.drawPath(path, stroke..color = ring.withValues(alpha: look.alarm != null || look.call ? 1 : 0.55));
      } else if (v > 0.004) {
        final m = path.computeMetrics().first;
        canvas.drawPath(m.extractPath(0, m.length * v.clamp(0.0, 1.0)), stroke..color = ring);
      } else {
        canvas.drawPath(path, stroke..color = ring);
      }
    } else if (look.reserved || look.call) {
      final m = path.computeMetrics().first;
      final n = (m.length / 9).round();
      final step = m.length / n;
      final dash = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2
        ..strokeCap = StrokeCap.round
        ..color = ring;
      for (var i = 0; i < n; i++) {
        canvas.drawPath(m.extractPath(i * step, i * step + step * 0.5), dash);
      }
    } else if (look.picked) {
      canvas.drawPath(
          path,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2
            ..color = ring.withValues(alpha: 0.18));
    }
  }

  /// Мягкий стул: сиденье уходит под стол, спинка — дугой снаружи.
  void _chair(Canvas canvas, _Seat s, Color color) {
    final w = s.length;
    canvas
      ..save()
      ..translate(s.at.dx, s.at.dy)
      ..rotate(s.angle);
    final seat = RRect.fromRectAndRadius(Rect.fromLTRB(-w / 2 + 1.5, -10.5, w / 2 - 1.5, 12), const Radius.circular(6.5));
    final back = RRect.fromRectAndRadius(Rect.fromLTRB(-w / 2, -14, w / 2, -7.5), const Radius.circular(3.4));
    _soft(canvas, seat, blur: 3, by: const Offset(0, 1), k: 0.8);
    canvas
      ..drawRRect(seat, _down(_pale(color, 0.10), _dark(color, 0.18), seat.outerRect))
      ..drawRRect(back, _down(_dark(color, 0.10), _dark(color, HallArt.isLight ? 0.30 : 0.42), back.outerRect))
      ..restore();
  }

  void _stool(Canvas canvas, _Seat s, Color color) {
    final r = s.length / 2 + 1;
    final box = Rect.fromCircle(center: s.at, radius: r);
    _soft(canvas, RRect.fromRectAndRadius(box, Radius.circular(r)), blur: 3, by: const Offset(1, 2.5));
    canvas
      ..drawCircle(s.at, r, Paint()..color = _dark(color, 0.45))
      ..drawCircle(
          s.at,
          r - 2.2,
          Paint()
            ..shader = RadialGradient(center: const Alignment(-0.3, -0.4), colors: [_pale(color, 0.22), _dark(color, 0.15)])
                .createShader(box));
  }

  /// Стойка: со стороны бармена рабочая полка пониже, отделена латунью.
  void _counter(Canvas canvas, Rect top) {
    const d = kHallBarShelf;
    final (a, b, shelf) = switch (table.rotation % 4) {
      1 => (Offset(top.right - d, top.top + 5), Offset(top.right - d, top.bottom - 5), Rect.fromLTRB(top.right - d, top.top, top.right, top.bottom)),
      2 => (Offset(top.left + 5, top.bottom - d), Offset(top.right - 5, top.bottom - d), Rect.fromLTRB(top.left, top.bottom - d, top.right, top.bottom)),
      3 => (Offset(top.left + d, top.top + 5), Offset(top.left + d, top.bottom - 5), Rect.fromLTRB(top.left, top.top, top.left + d, top.bottom)),
      _ => (Offset(top.left + 5, top.top + d), Offset(top.right - 5, top.top + d), Rect.fromLTRB(top.left, top.top, top.right, top.top + d)),
    };
    canvas
      ..save()
      ..clipRRect(RRect.fromRectAndRadius(top.deflate(1.4), const Radius.circular(18.6)))
      ..drawRect(shelf, Paint()..color = Colors.black.withValues(alpha: HallArt.isLight ? 0.10 : 0.30))
      ..restore()
      ..drawLine(
          a,
          b,
          Paint()
            ..strokeWidth = 1.6
            ..color = art.brass.withValues(alpha: 0.9));
  }

  /// Угловой диван: спинка по внешнему краю и пухлые подушки. Рисуем сгибом
  /// влево-вверх, остальные повороты — отражением. Плитка прежняя (места
  /// столов не сдвигаются), диван занимает её не целиком.
  void _sofa(Canvas canvas, Size s, Color? tone) {
    final e = cornerElbowRect(s, table.rotation);
    final (seat, back) = tone != null
        ? (_dark(tone, 0.26), _dark(tone, 0.54))
        : look.busy
            ? (art.sofa, art.sofaBack)
            : (art.sofaOff, art.sofaOffBack);
    canvas
      ..save()
      ..translate(e.left == 0 ? 0 : s.width, e.top == 0 ? 0 : s.height)
      ..scale(e.left == 0 ? 1 : -1, e.top == 0 ? 1 : -1);
    const inset = 4.0, arm = 122.0, deep = 32.0, r = Radius.circular(13);
    final shape = Path.combine(
      PathOperation.union,
      Path()..addRRect(RRect.fromRectAndRadius(const Rect.fromLTWH(inset, inset, deep, arm), r)),
      Path()..addRRect(RRect.fromRectAndRadius(const Rect.fromLTWH(inset, inset, arm, deep), r)),
    );
    canvas
      ..drawPath(
          shape.shift(Offset(e.left == 0 ? 2 : -2, e.top == 0 ? 5 : -5)),
          Paint()
            ..color = Colors.black.withValues(alpha: HallArt.isLight ? 0.22 : 0.5)
            ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 6))
      ..drawPath(shape, Paint()..color = back)
      ..drawPath(
          shape,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.2
            ..color = _pale(back, 0.16));
    const b = inset + 9.5, d = deep - 11.5; // от спинки до переднего края
    const span = (arm - deep - 6) / 2;
    final cushions = <Rect>[
      const Rect.fromLTWH(b, b, d, d),
      for (var i = 0; i < 2; i++) ...[
        Rect.fromLTWH(inset + deep + 1 + span * i, b, span - 2.2, d),
        Rect.fromLTWH(b, inset + deep + 1 + span * i, d, span - 2.2),
      ],
    ];
    for (final q in cushions) {
      final rr = RRect.fromRectAndRadius(q, const Radius.circular(7.5));
      canvas
        ..drawRRect(rr.shift(const Offset(0, 1.2)), Paint()..color = _dark(back, 0.35))
        ..drawRRect(
            rr,
            Paint()
              ..shader = RadialGradient(center: const Alignment(-0.2, -0.3), radius: 1.1, colors: [_pale(seat, 0.16), _dark(seat, 0.12)])
                  .createShader(q))
        ..drawRRect(
            rr.deflate(2.6),
            Paint()
              ..style = PaintingStyle.stroke
              ..strokeWidth = 0.7
              ..color = Colors.black.withValues(alpha: 0.16));
    }
    canvas.restore();
  }

  /// Нажатие у углового — по дивану и столу: пустая клетка не перехватывает
  /// касания у стола, который стоит в ней.
  @override
  bool? hitTest(Offset position) => table.shape == 'corner'
      ? cornerPath(const Size(208, 208), table.rotation).contains(position) || hallTopRect(table, const Size(208, 208)).contains(position)
      : null;

  @override
  bool shouldRepaint(HallTablePainter old) =>
      old.look != look ||
      !identical(old.art, art) ||
      old.table.shape != table.shape ||
      old.table.rotation != table.rotation ||
      old.table.seats != table.seats;
}

/// «Стол 4» → «4»: на схеме номер крупно, слово «Стол» не нужно. Свои
/// названия («VIP 1», «Барная стойка») — как есть.
String hallShortName(String name) {
  final m = RegExp(r'^\s*стол\s*№?\s*(\S{1,4})\s*$', caseSensitive: false).firstMatch(name);
  return m?.group(1) ?? name.trim();
}

/// Время на столе одной короткой строкой: «59 мин», «1 ч 38», «−4 мин».
String hallTimeLabel(Duration d) {
  final late = d.isNegative;
  final m = late ? (-d).inMinutes : (d.inSeconds / 60).ceil();
  final s = m < 60 ? '$m мин' : '${m ~/ 60} ч ${(m % 60).toString().padLeft(2, '0')}';
  return late ? '−$s' : s;
}

/// Идущее время с секундами: «1:29:47», «4:05», просрочено — «−2:10».
String hallClockLabel(Duration d) {
  final a = d.abs();
  String two(int n) => n.toString().padLeft(2, '0');
  final ms = '${two(a.inMinutes % 60)}:${two(a.inSeconds % 60)}';
  return '${d.isNegative ? '−' : ''}${a.inHours > 0 ? '${a.inHours}:$ms' : ms}';
}

/// Заголовок стола: «4» → «Стол 4», «VIP 1», «Барная стойка» — как есть.
String hallTitle(String name) {
  final n = name.trim();
  return RegExp(r'^\d').hasMatch(n) ? 'Стол $n' : (n.isEmpty ? 'Стол' : n);
}
