import 'dart:collection';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' show Offset, Path, PathOperation, RRect, Radius, Rect;

import '../models/hall_wall.dart';
import 'hall_layout.dart';

/// Где в зале пол: контуры помещений внутри стен.
///
/// Стены рисуют как придётся — отдельными кусками, с проёмами дверей и
/// открытыми входами, — и «замкнутого контура» чаще всего нет. Поэтому
/// проёмы закрываем мысленно и заливаем снаружи: куда заливка не дошла — там
/// пол. Проём сначала считаем до трёх клеток, а если столы остались «на
/// улице» — шире: побеждает вариант, где под полом больше столов. Колонна
/// (замкнутое место меньше стола) — не пол. То же в веб-версии гостя —
/// hallRoomContours в saas/guest-web/app/hall-art.js (сверяет
/// test/hall_art_parity_test.dart).
const double kHallRoomCell = 6;

final _cache = LinkedHashMap<String, List<List<Offset>>>();

List<List<Offset>> hallRoomContours(List<HallWall> walls, [List<Rect> tables = const []]) {
  final shown = [for (final w in walls) if (w.isValid) w];
  if (shown.isEmpty) return const [];
  final key = [for (final w in shown) '${w.closed ? 1 : 0}${w.points.map((p) => '${p.dx.round()},${p.dy.round()}').join(' ')}'].join('|');
  var best = const <List<Offset>>[];
  var most = -1;
  for (final reach in const [3, 6, 10]) {
    for (final toWalls in const [false, true]) {
      final id = '$reach$toWalls$key';
      final hit = _cache.remove(id);
      final c = _cache[id] = hit ??
          _trace(shown, [
            ..._gaps(shown, reach * kHallTile, toWalls: false),
            if (toWalls) ..._gaps(shown, reach * kHallTile, toWalls: true),
          ]);
      if (_cache.length > 48) _cache.remove(_cache.keys.first);
      if (c.isEmpty) continue;
      final p = _pathOf(c);
      final n = tables.where((t) => p.contains(t.center)).length;
      if (n > most) {
        most = n;
        best = c;
      }
      if (most == tables.length) return best;
    }
    // Столов не спросили — хватает обычных дверей.
    if (tables.isEmpty) return best;
  }
  return best;
}

Path _pathOf(List<List<Offset>> loops) {
  final p = Path();
  for (final loop in loops) {
    p.addPolygon(loop, true);
  }
  return p;
}

/// Площадки под столами, которые стоят вне стен (веранда, летник): соседние
/// — одной площадкой.
List<Rect> hallPatches(List<List<Offset>> rooms, List<Rect> tables) {
  final inside = _pathOf(rooms);
  final out = <Rect>[
    for (final t in tables)
      if (!inside.contains(t.center)) t.inflate(30),
  ];
  for (var i = 0; i < out.length; i++) {
    for (var j = i + 1; j < out.length; j++) {
      if (!out[i].inflate(26).overlaps(out[j])) continue;
      out[i] = out[i].expandToInclude(out[j]);
      out.removeAt(j);
      i = -1; // площадка выросла — проверяем всех заново
      break;
    }
  }
  return out;
}

/// Весь пол зала; null — стены помещения не образуют.
Path? hallFloorPath(List<List<Offset>> rooms, List<Rect> patches) {
  if (rooms.isEmpty) return null;
  var p = _pathOf(rooms);
  for (final r in patches) {
    p = Path.combine(PathOperation.union, p, Path()..addRRect(RRect.fromRectAndRadius(r, const Radius.circular(30))));
  }
  return p;
}

typedef _Line = (Offset, Offset);

Iterable<_Line> _segments(HallWall w) sync* {
  for (var i = 0; i + 1 < w.points.length; i++) {
    yield (w.points[i], w.points[i + 1]);
  }
  if (w.closed) yield (w.points.last, w.points.first);
}

Offset _nearest(Offset p, _Line s) {
  final d = s.$2 - s.$1;
  final len2 = d.distanceSquared;
  if (len2 == 0) return s.$1;
  final t = (((p.dx - s.$1.dx) * d.dx + (p.dy - s.$1.dy) * d.dy) / len2).clamp(0.0, 1.0);
  return s.$1 + d * t;
}

/// Проёмы: от каждого свободного конца стены.
List<_Line> _gaps(List<HallWall> walls, double reach, {required bool toWalls}) {
  final free = <(Offset, HallWall)>[];
  for (final w in walls) {
    if (w.closed) continue;
    for (final e in [w.points.first, w.points.last]) {
      final touches = walls.any((o) => !identical(o, w) && _segments(o).any((s) => (_nearest(e, s) - e).distance <= 10));
      if (!touches) free.add((e, w));
    }
  }
  final out = <_Line>[];
  for (var i = 0; i < free.length; i++) {
    Offset? best;
    var d = reach + 0.01;
    void take(Offset p) {
      final x = (p - free[i].$1).distance;
      if (x > 0.5 && x < d) {
        d = x;
        best = p;
      }
    }

    if (toWalls) {
      for (final o in walls) {
        if (identical(o, free[i].$2)) continue;
        for (final s in _segments(o)) {
          take(_nearest(free[i].$1, s));
        }
      }
    } else {
      for (var j = 0; j < free.length; j++) {
        if (j != i) take(free[j].$1);
      }
    }
    if (best != null) out.add((free[i].$1, best!));
  }
  return out;
}

List<List<Offset>> _trace(List<HallWall> walls, List<_Line> gaps) {
  const c = kHallRoomCell;
  var l = double.infinity, t = double.infinity, r = -double.infinity, b = -double.infinity;
  for (final p in walls.expand((w) => w.points)) {
    l = math.min(l, p.dx);
    t = math.min(t, p.dy);
    r = math.max(r, p.dx);
    b = math.max(b, p.dy);
  }
  final ox = (l / c).floor() - 2, oy = (t / c).floor() - 2;
  final w = (r / c).floor() + 3 - ox, h = (b / c).floor() + 3 - oy;
  // 0 — не знаем, 1 — стена, 2 — улица, 3 — пол.
  final g = Uint8List(w * h);
  for (final (p, q) in [...walls.expand(_segments), ...gaps]) {
    final n = math.max(1, ((q - p).distance / 2).ceil());
    for (var i = 0; i <= n; i++) {
      final x = ((p.dx + (q.dx - p.dx) * i / n) / c).floor() - ox, y = ((p.dy + (q.dy - p.dy) * i / n) / c).floor() - oy;
      g[y * w + x] = 1;
    }
  }
  final stack = <int>[0];
  g[0] = 2;
  while (stack.isNotEmpty) {
    final i = stack.removeLast(), x = i % w, y = i ~/ w;
    for (final (nx, ny) in [(x + 1, y), (x - 1, y), (x, y + 1), (x, y - 1)]) {
      if (nx < 0 || ny < 0 || nx >= w || ny >= h || g[ny * w + nx] != 0) continue;
      g[ny * w + nx] = 2;
      stack.add(ny * w + nx);
    }
  }
  // Замкнутые места по одному: меньше клетки стола — колонна или щель.
  var any = false;
  for (var i = 0; i < g.length; i++) {
    if (g[i] != 0) continue;
    final part = <int>[i];
    g[i] = 3;
    for (var k = 0; k < part.length; k++) {
      final x = part[k] % w, y = part[k] ~/ w;
      for (final (nx, ny) in [(x + 1, y), (x - 1, y), (x, y + 1), (x, y - 1)]) {
        final n = ny * w + nx;
        if (g[n] != 0) continue;
        g[n] = 3;
        part.add(n);
      }
    }
    if (part.length * c * c < kHallTile * kHallTile) {
      for (final n in part) {
        g[n] = 4;
      }
    } else {
      any = true;
    }
  }
  if (!any) return const [];
  // Пол доходит до середины стены: клетки стен рядом с полом — тоже пол.
  bool floor(int x, int y) {
    if (x < 0 || y < 0 || x >= w || y >= h) return false;
    final v = g[y * w + x];
    if (v != 1) return v == 3;
    for (var dy = -1; dy <= 1; dy++) {
      for (var dx = -1; dx <= 1; dx++) {
        final nx = x + dx, ny = y + dy;
        if (nx >= 0 && ny >= 0 && nx < w && ny < h && g[ny * w + nx] == 3) return true;
      }
    }
    return false;
  }

  // Стороны клеток на границе, по часовой стрелке, — в замкнутые линии.
  final next = <int, List<int>>{};
  final vw = w + 1;
  void edge(int x0, int y0, int x1, int y1) => (next[y0 * vw + x0] ??= []).add(y1 * vw + x1);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      if (!floor(x, y)) continue;
      if (!floor(x, y - 1)) edge(x, y, x + 1, y);
      if (!floor(x + 1, y)) edge(x + 1, y, x + 1, y + 1);
      if (!floor(x, y + 1)) edge(x + 1, y + 1, x, y + 1);
      if (!floor(x - 1, y)) edge(x, y + 1, x, y);
    }
  }
  final out = <List<Offset>>[];
  while (next.isNotEmpty) {
    final start = next.keys.first;
    final loop = <int>[];
    var at = start;
    do {
      loop.add(at);
      final to = next[at]!;
      final n = to.removeLast();
      if (to.isEmpty) next.remove(at);
      at = n;
    } while (at != start);
    final pts = <Offset>[];
    for (var i = 0; i < loop.length; i++) {
      final p = loop[(i - 1 + loop.length) % loop.length], q = loop[i], n = loop[(i + 1) % loop.length];
      if ((q % vw - p % vw) * (n ~/ vw - q ~/ vw) == (q ~/ vw - p ~/ vw) * (n % vw - q % vw)) continue;
      pts.add(Offset((q % vw + ox) * c, (q ~/ vw + oy) * c));
    }
    if (pts.length >= 3) out.add(pts);
  }
  return out;
}

