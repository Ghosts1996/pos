import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/foundation.dart' show listEquals;

import '../utils/parse.dart';

/// Двери и лестницы на схеме зала. Хранятся вместе с подписями (коллекция
/// hallLabels, поле kind): касса и приложение гостя, которые о них ещё не
/// знают, показывают вместо рисунка надпись «Дверь» или «Лестница».
enum HallFixtureKind {
  door('door', 'Дверь'),
  stairs('stairs', 'Лестница');

  const HallFixtureKind(this.id, this.title);
  final String id, title;

  static HallFixtureKind? of(Object? id) {
    for (final k in values) {
      if (k.id == id) return k;
    }
    return null;
  }

  /// Виды: что нарисовать и как назвать в редакторе.
  List<(String, String)> get shapes => this == door
      ? const [('single', 'Обычная'), ('double', 'Двойная'), ('slide', 'Раздвижная'), ('arch', 'Проём')]
      : const [('path', 'По линии'), ('spiral', 'Винтовая')];
}

/// Вид, поворот и размер: у двери [len] — ширина проёма вдоль стены, у
/// винтовой лестницы — поперечник. Лестница «по линии» нарисована пальцем,
/// как стена: [path] — её середина снизу вверх от точки на схеме, с любыми
/// поворотами, [w] — ширина.
class HallFixture {
  final HallFixtureKind kind;
  final String shape;

  /// Градусы по часовой стрелке; 0 — лестница ведёт вверх по схеме, дверь
  /// открывается вверх.
  final double angle;
  final bool mirror;
  final double w, len;
  final List<Offset> path;

  const HallFixture({required this.kind, required this.shape, this.angle = 0, this.mirror = false, required this.w, required this.len, this.path = const []});

  /// Новая — обычных размеров (плитка стола — 104).
  factory HallFixture.fresh(HallFixtureKind kind, String shape) => kind == HallFixtureKind.door
      ? HallFixture(kind: kind, shape: shape, w: 13, len: shape == 'double' || shape == 'slide' ? 104 : 78)
      : HallFixture(kind: kind, shape: shape, w: 78, len: 156, path: shape == 'path' ? const [Offset(0, 78), Offset(0, -78)] : const []);

  static const lenStep = 26.0;

  double get minLen => kind == HallFixtureKind.door ? 52 : 78;
  double get maxLen => kind == HallFixtureKind.door ? 312 : 624;
  static const minW = 52.0, maxW = 208.0;

  /// У винтовой и у двери ширины нет — только размер.
  bool get isPath => shape == 'path';
  bool get hasWidth => isPath;

  static const maxPathPoints = 40;

  static HallFixture? fromMap(Map<String, dynamic> d) {
    final kind = HallFixtureKind.of(d['kind']);
    if (kind == null) return null;
    double n(Object? v, double min, double max, double or) {
      final x = asNum(v)?.toDouble();
      return x == null || !x.isFinite ? or : x.clamp(min, max).toDouble();
    }

    final shape = kind.shapes.any((s) => s.$1 == d['shape']) ? d['shape'] as String : kind.shapes.first.$1;
    final fresh = HallFixture.fresh(kind, shape);
    return HallFixture(
      kind: kind,
      shape: shape,
      angle: n(d['angle'], -360, 720, 0) % 360,
      mirror: d['mirror'] == true,
      w: kind == HallFixtureKind.door ? fresh.w : n(d['w'], minW, maxW, fresh.w),
      len: n(d['len'], 40, fresh.maxLen, fresh.len),
      path: shape == 'path' ? _pathOf(d['points'], fresh.path) : const [],
    ).fitted();
  }

  static List<Offset> _pathOf(Object? raw, List<Offset> or) {
    if (raw is! List) return or;
    final out = <Offset>[];
    for (var i = 0; i + 1 < raw.length && out.length < maxPathPoints; i += 2) {
      final x = asNum(raw[i])?.toDouble(), y = asNum(raw[i + 1])?.toDouble();
      if (x == null || y == null || !x.isFinite || !y.isFinite) return or;
      final p = Offset(x.clamp(-2500, 2500).toDouble(), y.clamp(-2500, 2500).toDouble());
      if (out.isEmpty || (p - out.last).distance >= 4) out.add(p);
    }
    return out.length < 2 ? or : out;
  }

  Map<String, dynamic> toMap() => {
        'kind': kind.id,
        'shape': shape,
        'angle': (angle * 10).roundToDouble() / 10,
        'mirror': mirror,
        'w': w,
        'len': len,
        if (isPath)
          'points': [
            for (final p in path) ...[(p.dx * 10).roundToDouble() / 10, (p.dy * 10).roundToDouble() / 10],
          ],
      };

  HallFixture copyWith({String? shape, double? angle, bool? mirror, double? w, double? len, List<Offset>? path}) => HallFixture(
        kind: kind,
        shape: shape ?? this.shape,
        angle: (angle ?? this.angle) % 360,
        mirror: mirror ?? this.mirror,
        w: w ?? this.w,
        len: len ?? this.len,
        path: path ?? this.path,
      );

  HallFixture fitted() => copyWith(len: len.clamp(minLen, maxLen).toDouble());

  /// «Повернуть»: дверь — петли с другой стороны, потом в другую сторону;
  /// лестница — на четверть, винтовая после полного круга — зеркально.
  HallFixture turned() {
    if (kind == HallFixtureKind.door) {
      return mirror ? copyWith(mirror: false, angle: angle + 180) : copyWith(mirror: true);
    }
    if (isPath) return copyWith(path: [for (final p in path) Offset(-p.dy, p.dx)]);
    final next = (angle + 90) % 360;
    return copyWith(angle: next, mirror: next < 1 ? !mirror : mirror);
  }

  /// Попал ли палец (точка — от середины рисунка).
  bool hit(Offset p, double pad) {
    if (!isPath) return bounds.inflate(pad).contains(p);
    for (var i = 0; i + 1 < path.length; i++) {
      final a = path[i], v = path[i + 1] - a, l = v.distanceSquared;
      final t = l == 0 ? 0.0 : (((p - a).dx * v.dx + (p - a).dy * v.dy) / l).clamp(0.0, 1.0);
      if ((p - a - v * t).distance <= w / 2 + pad) return true;
    }
    return false;
  }

  @override
  bool operator ==(Object other) =>
      other is HallFixture &&
      other.kind == kind &&
      other.shape == shape &&
      other.angle == angle &&
      other.mirror == mirror &&
      other.w == w &&
      other.len == len &&
      listEquals(other.path, path);

  @override
  int get hashCode => Object.hash(kind, shape, angle, mirror, w, len, Object.hashAll(path));

  /// Рисунок по частям вокруг середины. Та же геометрия — hallFixtureParts
  /// в saas/guest-web/app/hall-art.js: правите одно — правьте другое
  /// (сверяет test/hall_art_parity_test.dart).
  List<HallFixturePart> get parts {
    final out = <HallFixturePart>[];
    final a = angle * math.pi / 180, cos = math.cos(a), sin = math.sin(a);
    Offset put((double, double) p) {
      final x = mirror ? -p.$1 : p.$1;
      return Offset(x * cos - p.$2 * sin, x * sin + p.$2 * cos);
    }

    void add(String role, List<(double, double)> pts, {double t = 0, (double, double)? from, (double, double)? to}) =>
        out.add(HallFixturePart(role, [for (final p in pts) put(p)], t, put(from ?? (0, 0)), put(to ?? (0, 0))));
    List<(double, double)> arc(double r, double from, double to, int n) => [
          for (var i = 0; i <= n; i++)
            if ((from + (to - from) * i / n) * math.pi / 180 case final g) (r * math.cos(g), r * math.sin(g)),
        ];
    if (kind == HallFixtureKind.door) {
      final h = len / 2;
      // Свет из проёма ложится на пол.
      add('glow', [(-h, -6), (h, -6), (h + len * 0.2, -len * 0.7), (-h - len * 0.2, -len * 0.7)], from: (0, -6), to: (0, -len * 0.7));
      add('sill', [(-h, -8), (h, -8), (h, 8), (-h, 8)], from: (0, -8), to: (0, 8));
      add('inlay', [(-h, -5), (h, -5)]);
      add('inlay', [(-h, 5), (h, 5)]);
      void leaf(double dir, double r) {
        // Полотно в проёме, чуть приоткрыто: видно, что это дверь, а в зал
        // оно почти не выступает.
        final hx = (2 - h) * dir, c = math.cos(12 * math.pi / 180), q = math.sin(12 * math.pi / 180);
        (double, double) at(double along, double across) => (hx + (c * along + q * across) * dir, across * c - along * q);
        add('leaf', [at(0, -4), at(r, -4), at(r, 4), at(0, 4)], from: at(0, -4), to: at(0, 4));
        add('panel', [at(r * 0.10, 0), at(r * 0.40, 0)]);
        add('panel', [at(r * 0.48, 0), at(r * 0.76, 0)]);
        add('handle', [at(r * 0.82, -5.4), at(r * 0.93, -5.4)]);
        add('hinge', [at(1, 0)]);
      }

      if (shape == 'single') leaf(1, len - 4);
      if (shape == 'double') {
        leaf(1, h - 3);
        leaf(-1, h - 3);
      }
      if (shape == 'slide') {
        add('glass', [(-h, -6), (6, -6), (6, -0.5), (-h, -0.5)], from: (-h, -6), to: (6, -0.5));
        add('glass', [(-6, 0.5), (h, 0.5), (h, 6), (-6, 6)], from: (-6, 0.5), to: (h, 6));
        add('handle', [(-12, -7), (0, -7)]);
        add('handle', [(0, 7), (12, 7)]);
      }
      if (shape == 'arch') {
        add('column', [(-h - 4, 0)]);
        add('column', [(h + 4, 0)]);
      } else {
        for (final x in [-h - 2, h + 2]) {
          add('jamb', [(x - 4, -10), (x + 4, -10), (x + 4, 10), (x - 4, 10)], from: (x, -10), to: (x, 10));
        }
      }
      return out;
    }
    // Ограждение: стекло, поручень, стойки, крепления — вдоль.
    void rail(List<(double, double)> raw, List<(double, double)> posts) {
      final line = <(double, double)>[];
      for (final p in raw) {
        if (line.isEmpty || (p.$1 - line.last.$1).abs() + (p.$2 - line.last.$2).abs() > 0.01) line.add(p);
      }
      final dots = <(double, double)>[];
      var left = 26.0;
      for (var i = 0; i + 1 < line.length; i++) {
        final (x0, y0) = line[i];
        final (x1, y1) = line[i + 1];
        final d = math.sqrt((x1 - x0) * (x1 - x0) + (y1 - y0) * (y1 - y0));
        var at = left;
        for (; at < d; at += 26) {
          dots.add((x0 + (x1 - x0) * at / d, y0 + (y1 - y0) * at / d));
        }
        left = at - d;
      }
      add('rail', line);
      add('dots', dots);
      add('posts', posts);
    }

    // Ступени: поперечники лестницы от низа к верху. at(s) — левый край,
    // середина и правый край на расстоянии s от начала; knots — где край
    // изгибается (между ними он прямой).
    void flight(int n, double total, ((double, double), (double, double), (double, double)) Function(double s) at, List<double> knots) {
      (double, double) mid((double, double) a, (double, double) b, double k) => (a.$1 + (b.$1 - a.$1) * k, a.$2 + (b.$2 - a.$2) * k);
      for (var i = 0; i < n; i++) {
        final s0 = total * i / n, s1 = total * (i + 1) / n, t = n == 1 ? 1.0 : i / (n - 1);
        final a = at(s0), b = at(s1);
        final inner = [for (final k in knots) if (k > s0 + 0.01 && k < s1 - 0.01) at(k)];
        add('step', [a.$1, a.$3, for (final k in inner) k.$3, b.$3, b.$1, for (final k in inner.reversed) k.$1], t: t, from: a.$2, to: b.$2);
        for (final (j, k) in const [0.32, 0.52, 0.7].indexed) {
          final c = at(s0 + (s1 - s0) * k), q = (i * 5 + j * 13) % 7 / 40;
          add('grain', [mid(c.$1, c.$3, 0.06 + q), mid(c.$1, c.$3, 0.94 - q / 2)]);
        }
        add('nose', [a.$1, a.$3]);
      }
    }

    if (shape == 'spiral') {
      final r = len / 2, r0 = math.max(7.0, r * 0.17);
      const from = 105.0, sweep = 330.0;
      (double, double) on(double q, double deg) => (q * math.cos(deg * math.pi / 180), q * math.sin(deg * math.pi / 180));
      add('base', [(0, 0), ...arc(r, from, from + sweep, 48)]);
      flight(15, sweep, (s) => (on(r0 * 0.7, from + s), on(r * 0.6, from + s), on(r, from + s)), [for (var g = 5.5; g < sweep; g += 5.5) g]);
      rail(arc(r, from, from + sweep, 48), arc(r, from, from + sweep, 6));
      add('pole', arc(r0, 0, 360, 24));
      return out;
    }

    // Лестница по линии: прямые куски и дуги на поворотах, внутренний угол
    // дуги — на внутреннем краю, поэтому ступени там расходятся веером.
    final p = [for (final o in path) (o.dx, o.dy)], hw = w / 2, last = p.length - 1;
    double dist((double, double) a, (double, double) b) => math.sqrt((a.$1 - b.$1) * (a.$1 - b.$1) + (a.$2 - b.$2) * (a.$2 - b.$2));
    (double, double) dir(int i) {
      final d = math.max(dist(p[i], p[i + 1]), 0.001);
      return ((p[i + 1].$1 - p[i].$1) / d, (p[i + 1].$2 - p[i].$2) / d);
    }

    final pieces = <({double at, double size, (double, double) p, (double, double) u, double r, double turn})>[];
    final knots = <double>[], corners = <(double, double)>[];
    var cur = p.first, total = 0.0;
    for (var i = 0; i < last; i++) {
      final u = dir(i);
      var cut = 0.0, turn = 0.0;
      if (i + 1 < last) {
        final v = dir(i + 1);
        turn = math.atan2(u.$1 * v.$2 - u.$2 * v.$1, u.$1 * v.$1 + u.$2 * v.$2);
        if (turn.abs() > 3.0) turn = turn.isNegative ? -3.0 : 3.0;
        if (turn.abs() > 0.03) {
          final room = math.min(dist(p[i], p[i + 1]) * (i == 0 ? 0.95 : 0.5), dist(p[i + 1], p[i + 2]) * (i + 2 == last ? 0.95 : 0.5));
          cut = math.min(hw * math.tan(turn.abs() / 2), room);
        }
      }
      final end = (p[i + 1].$1 - u.$1 * cut, p[i + 1].$2 - u.$2 * cut);
      final size = dist(cur, end);
      pieces.add((at: total, size: size, p: cur, u: u, r: 0, turn: 0));
      total += size;
      cur = end;
      if (cut > 0) {
        final r = cut / math.tan(turn.abs() / 2), arcLen = r * turn.abs(), n = math.max(1, (turn.abs() / 0.2).ceil());
        pieces.add((at: total, size: arcLen, p: end, u: u, r: r, turn: turn));
        for (var k = 0; k <= n; k++) {
          knots.add(total + arcLen * k / n);
        }
        if (turn.abs() > 0.5) {
          final side = turn > 0 ? 1.0 : -1.0;
          corners.add((end.$1 - u.$2 * side * r, end.$2 + u.$1 * side * r));
        }
        total += arcLen;
        final v = dir(i + 1);
        cur = (p[i + 1].$1 + v.$1 * cut, p[i + 1].$2 + v.$2 * cut);
      }
    }
    ((double, double), (double, double), (double, double)) at(double s) {
      var q = pieces.first;
      for (final x in pieces) {
        if (x.at <= s + 1e-9) q = x;
      }
      final along = math.min(s - q.at, q.size);
      var c = (q.p.$1 + q.u.$1 * along, q.p.$2 + q.u.$2 * along), u = q.u, left = hw, right = hw;
      if (q.r > 0) {
        final side = q.turn > 0 ? 1.0 : -1.0, g = along / q.r * side;
        final o = (q.p.$1 - q.u.$2 * side * q.r, q.p.$2 + q.u.$1 * side * q.r);
        u = (q.u.$1 * math.cos(g) - q.u.$2 * math.sin(g), q.u.$1 * math.sin(g) + q.u.$2 * math.cos(g));
        c = (o.$1 + u.$2 * side * q.r, o.$2 - u.$1 * side * q.r);
        if (side > 0) {
          right = math.min(hw, q.r);
        } else {
          left = math.min(hw, q.r);
        }
      }
      return ((c.$1 + u.$2 * left, c.$2 - u.$1 * left), c, (c.$1 - u.$2 * right, c.$2 + u.$1 * right));
    }

    final edge = [at(0), for (final k in knots) at(k), at(total)];
    final left = [for (final e in edge) e.$1], right = [for (final e in edge) e.$3];
    add('base', [...left, ...right.reversed]);
    flight(math.max(2, (total / 17).round()), total, at, knots);
    rail(left, [left.first, left.last]);
    rail(right, [right.first, right.last, ...corners]);
    return out;
  }

  /// Где подпись шириной [width]: под рисунком, а у двери в боковой стене —
  /// сбоку, куда она открывается: под ней стена (captionOf в hall-art.js).
  Offset captionAt(double width) {
    final side = kind == HallFixtureKind.door ? math.sin(angle * math.pi / 180) : 0.0;
    return side.abs() > 0.7 ? Offset(side.sign * (26 + width / 2), 0) : Offset(0, bounds.bottom + 14);
  }

  /// Рамка рисунка вокруг середины.
  Rect get bounds {
    var l = 0.0, t = 0.0, r = 0.0, b = 0.0;
    for (final p in parts) {
      if (p.role == 'glow') continue;
      for (final o in p.points) {
        l = math.min(l, o.dx);
        t = math.min(t, o.dy);
        r = math.max(r, o.dx);
        b = math.max(b, o.dy);
      }
    }
    return Rect.fromLTRB(l, t, r, b);
  }
}

/// Часть рисунка. Лестница: base — тень на полу, step — ступень (t — высота
/// 0…1), grain — волокна дерева, nose — её передний край, rail — поручень, dots — крепления,
/// posts — стойки, pole — столб. Дверь: glow — свет на полу, sill — порог,
/// inlay — латунь в пороге, leaf — полотно, panel — филёнка, handle — ручка,
/// hinge — петля, glass — стекло, jamb — наличник, column — колонна.
/// [from] и [to] — вдоль чего идёт свет и тень на этой части.
class HallFixturePart {
  final String role;
  final List<Offset> points;
  final double t;
  final Offset from, to;
  const HallFixturePart(this.role, this.points, this.t, this.from, this.to);
}
