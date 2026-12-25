import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../models/table_model.dart';
import '../theme/app_colors.dart';
import 'table_shape.dart';

/// Мебель зала: стол со стульями, стойка с табуретами, угловой диван.
///
/// Плитка на холсте прежнего размера (hallTileSize) — расстановка заведений
/// не сдвигается. Стулья живут в полях плитки, сам стол — внутри: соседние
/// столы, поставленные вплотную, стульями не пересекаются.

/// Цвета мебели одной темы.
class HallArt {
  final Color wood, woodLow, idle, idleLow, picked, pickedLow;
  final Color chair, chairOff, sofa, sofaBack, sofaOff, sofaOffBack, sofaCall;
  final Color text, textIdle, sub, onPicked, onPickedSub, ring, ending, call;
  const HallArt._({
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
    required this.sofaCall,
    required this.text,
    required this.textIdle,
    required this.sub,
    required this.onPicked,
    required this.onPickedSub,
    required this.ring,
    required this.ending,
    required this.call,
  });

  static const _dark = HallArt._(
    wood: Color(0xFF54473A),
    woodLow: Color(0xFF322820),
    idle: Color(0xFF372D24),
    idleLow: Color(0xFF2B231C),
    picked: Color(0xFFFDF6E9),
    pickedLow: Color(0xFFE6D7BF),
    chair: Color(0xFFC49A5B),
    chairOff: Color(0xFF453930),
    sofa: Color(0xFF6B5842),
    sofaBack: Color(0xFFB48D55),
    sofaOff: Color(0xFF362C24),
    sofaOffBack: Color(0xFF54453A),
    sofaCall: Color(0xFF85321D),
    text: Color(0xFFF6EEE1),
    textIdle: Color(0xFFC6B49D),
    sub: Color(0xFFCDBEAA),
    onPicked: Color(0xFF20170F),
    onPickedSub: Color(0xFF6A5945),
    ring: Color(0xFFE2BD7C),
    ending: Color(0xFFF5964A),
    call: Color(0xFFF0603F),
  );

  static const _light = HallArt._(
    wood: Color(0xFFFFFFFF),
    woodLow: Color(0xFFF1E6D4),
    idle: Color(0xFFEFE6D8),
    idleLow: Color(0xFFE6DBC9),
    picked: Color(0xFF3B2D21),
    pickedLow: Color(0xFF231910),
    chair: Color(0xFFA9783A),
    chairOff: Color(0xFFDACDBA),
    sofa: Color(0xFFD9BF96),
    sofaBack: Color(0xFFA9783A),
    sofaOff: Color(0xFFE4D9C7),
    sofaOffBack: Color(0xFFCFC0A9),
    sofaCall: Color(0xFFECB09B),
    text: Color(0xFF231A12),
    textIdle: Color(0xFF594B3C),
    sub: Color(0xFF5F5141),
    onPicked: Color(0xFFFBF4E7),
    onPickedSub: Color(0xFFD3C2A9),
    ring: Color(0xFFA9783A),
    ending: Color(0xFFA54A06),
    call: Color(0xFFB93317),
  );

  static HallArt get now => AppColors.isLight ? _light : _dark;
}

/// Стулья — в полях плитки: от края стола до края плитки.
const double _margin = 13;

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
      const back = 46.0, side = 86.0;
      final left = e.left == 0 ? back : s.width - back - side;
      final top = e.top == 0 ? back : s.height - back - side;
      return Rect.fromLTWH(left, top, side, side);
    default:
      return (Offset.zero & s).deflate(_margin);
  }
}

/// Одно место: прямой стул, табурет или дуга у круглого стола.
class _Seat {
  final Offset at;
  final double angle; // радианы: как повёрнута спинка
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
  const off = 7.5;
  if (t.shape == 'circle') {
    final n = math.min(math.max(0, t.seats), 12);
    final r = top.width / 2 + off;
    for (var i = 0; i < n; i++) {
      final a = -math.pi / 2 + math.pi * 2 * i / n;
      out.add(_Seat(top.center + Offset(math.cos(a), math.sin(a)) * r, a + math.pi / 2, n > 8 ? 15 : 20));
    }
    return out;
  }
  final oval = t.shape == 'oval';
  final sides = hallSeatSides(t.seats, top.size, round: oval);
  void line(int count, bool horizontal, double across, double from, double to) {
    // У овального стула сбоку сидят только вдоль прямой части.
    final trim = oval && (horizontal == (top.width >= top.height)) ? top.shortestSide * 0.32 : 4.0;
    final a = from + trim, len = to - from - trim * 2;
    for (var i = 0; i < count; i++) {
      final p = a + len * (i + 0.5) / count;
      out.add(_Seat(horizontal ? Offset(p, across) : Offset(across, p), horizontal ? 0 : math.pi / 2,
          math.min(24, len / count - 7)));
    }
  }

  line(sides.top, true, top.top - off, top.left, top.right);
  line(sides.bottom, true, top.bottom + off, top.left, top.right);
  line(sides.left, false, top.left - off, top.top, top.bottom);
  line(sides.right, false, top.right + off, top.top, top.bottom);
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

  @override
  void paint(Canvas canvas, Size size) {
    final top = hallTopRect(table, size);
    final radius = _radius(top);
    final lit = look.call ? art.call : (look.alarm ?? art.chair);

    if (table.shape == 'corner') _sofa(canvas, size);
    final seats = _seatsOf(table, size, top);
    for (var i = 0; i < seats.length; i++) {
      final s = seats[i];
      final on = look.busy && i < math.max(1, look.guests);
      final paint = Paint()..color = on ? lit : art.chairOff;
      if (s.stool) {
        canvas.drawCircle(s.at, s.length / 2, paint);
        continue;
      }
      canvas
        ..save()
        ..translate(s.at.dx, s.at.dy)
        ..rotate(s.angle);
      canvas.drawRRect(
          RRect.fromRectAndRadius(Rect.fromCenter(center: Offset.zero, width: s.length, height: 7), const Radius.circular(3.5)),
          paint);
      canvas.restore();
    }

    final body = RRect.fromRectAndRadius(top, Radius.circular(radius));
    if (look.busy || look.picked) {
      canvas.drawRRect(
          body.shift(const Offset(0, 5)),
          Paint()
            ..color = AppColors.isLight ? const Color(0x30402810) : const Color(0x73100800)
            ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 6));
    }
    final (a, b) = look.picked
        ? (art.picked, art.pickedLow)
        : look.busy
            ? (art.wood, art.woodLow)
            : (art.idle, art.idleLow);
    canvas.drawRRect(
        body,
        Paint()
          ..shader = LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [a, b]).createShader(top));

    // Кольцо времени — по краю столешницы.
    final ring = look.call
        ? art.call
        : look.alarm ?? (look.picked ? art.onPicked : art.ring);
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
            ..strokeWidth = 1.5
            ..color = ring.withValues(alpha: 0.18));
    }
  }

  /// Диван буквой «Г»: сиденья подушками и спинка по внешнему краю.
  void _sofa(Canvas canvas, Size s) {
    final e = cornerElbowRect(s, table.rotation);
    final left = e.left == 0, up = e.top == 0;
    const deep = 40.0, inset = 4.0;
    final column = Rect.fromLTWH(left ? inset : s.width - inset - deep, inset, deep, s.height - inset * 2);
    final row = Rect.fromLTWH(inset, up ? inset : s.height - inset - deep, s.width - inset * 2, deep);
    final (seat, back) = look.busy || look.call
        ? (look.call ? art.sofaCall : art.sofa, look.call ? art.call : (look.alarm ?? art.sofaBack))
        : (art.sofaOff, art.sofaOffBack);
    final shape = Path.combine(
      PathOperation.union,
      Path()..addRRect(RRect.fromRectAndRadius(column, const Radius.circular(14))),
      Path()..addRRect(RRect.fromRectAndRadius(row, const Radius.circular(14))),
    );
    canvas.drawPath(shape, Paint()..color = seat);
    // Швы между подушками.
    final seam = Paint()
      ..color = Colors.black.withValues(alpha: AppColors.isLight ? 0.1 : 0.24)
      ..strokeWidth = 1.5;
    final y0 = up ? column.top + deep : column.top, x0 = left ? row.left + deep : row.left;
    final h = column.height - deep, w = row.width - deep;
    for (var i = up ? 0 : 1; i <= (up ? 1 : 2); i++) {
      final y = y0 + h * i / 2, x = x0 + w * (i + (left == up ? 0 : (left ? -1 : 1))) / 2;
      canvas.drawLine(Offset(column.left + 9, y), Offset(column.right - 3, y), seam);
      if (x > row.left + 8 && x < row.right - 8) canvas.drawLine(Offset(x, row.top + 9), Offset(x, row.bottom - 3), seam);
    }
    // Спинка — по внешнему краю.
    final bx = left ? column.left + 5 : column.right - 5;
    final by = up ? row.top + 5 : row.bottom - 5;
    final ex = left ? row.right - 9 : row.left + 9;
    final ey = up ? column.bottom - 9 : column.top + 9;
    canvas.drawPath(
        Path()
          ..moveTo(bx, ey)
          ..lineTo(bx, by + (up ? 9 : -9))
          ..quadraticBezierTo(bx, by, bx + (left ? 9 : -9), by)
          ..lineTo(ex, by),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 5
          ..strokeCap = StrokeCap.round
          ..color = back);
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

/// Заголовок стола: «4» → «Стол 4», «VIP 1», «Барная стойка» — как есть.
String hallTitle(String name) {
  final n = name.trim();
  return RegExp(r'^\d').hasMatch(n) ? 'Стол $n' : (n.isEmpty ? 'Стол' : n);
}
