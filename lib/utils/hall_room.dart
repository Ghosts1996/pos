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
/// проёмы до трёх клеток закрываем мысленно и заливаем снаружи: куда заливка
/// не дошла — там пол. Нарисованная дверь закрывает проём любой ширины:
/// тамбур или лестница за ней — тоже помещение. Столы остались «на улице», а концы стен висят — зал
/// нарисован не до конца: пол по очертанию стен и столов (_outline). Колонна
/// (замкнутое место меньше стола) — не пол. То же в веб-версии гостя —
/// hallRoomContours в saas/guest-web/app/hall-art.js (сверяет
/// test/hall_art_parity_test.dart).
const double kHallRoomCell = 6;

final _cache = LinkedHashMap<String, List<List<Offset>>>();

List<List<Offset>> hallRoomContours(List<HallWall> walls, [List<Rect> tables = const [], List<HallDoorLine> doors = const []]) {
  final shown = [for (final w in walls) if (w.isValid) w];
  if (shown.isEmpty) return const [];
  final ways = [for (final d in doors) 'd${d.$1.dx.round()},${d.$1.dy.round()},${d.$2.dx.round()},${d.$2.dy.round()}'].join();
  final key = ways + [for (final w in shown) '${w.closed ? 1 : 0}${w.points.map((p) => '${p.dx.round()},${p.dy.round()}').join(' ')}'].join('|');
  var best = const <List<Offset>>[];
  var most = -1;
  List<List<Offset>> kept(String id, List<List<Offset>> Function() make) {
    final got = _cache[id] = _cache.remove(id) ?? make();
    if (_cache.length > 48) _cache.remove(_cache.keys.first);
    return got;
  }

  for (final toWalls in const [false, true]) {
    final c = kept('$toWalls$key', () => _trace(shown, [...doors, ..._gaps(shown, toWalls: false), if (toWalls) ..._gaps(shown, toWalls: true)]));
    if (c.isEmpty) continue;
    final p = _pathOf(c);
    final n = tables.where((t) => p.contains(t.center)).length;
    // Поровну — то, где закрыто больше проёмов: ниша и тамбур тоже с полом.
    if (n >= most) {
      most = n;
      best = c;
    }
  }
  if (tables.isNotEmpty && most == tables.length) return best;
  if (tables.isEmpty) {
    // Столов ещё нет, а стены уже обнимают зал с трёх сторон — пол виден сразу.
    if (best.isNotEmpty) return best;
    final hug = kept('e$key', () => _outline(shown, const []));
    return hug.isNotEmpty && _area(hug.single) > _boxArea(hug.single) * 0.5 ? hug : best;
  }
  // Конец стены вдали от найденного пола — здание не дорисовано.
  final p = _pathOf(best);
  bool loose(Offset e) => !const [Offset(12, 0), Offset(-12, 0), Offset(0, 12), Offset(0, -12), Offset(9, 9), Offset(-9, 9), Offset(9, -9), Offset(-9, -9)]
      .any((d) => p.contains(e + d));
  if (!_freeEnds(shown).any((e) => loose(e.$1))) return best;
  final whole = kept('o$key${tables.map((t) => '${t.left.round()},${t.top.round()},${t.width.round()}').join(';')}', () => _outline(shown, tables));
  return whole.isEmpty ? best : whole;
}

double _area(List<Offset> p) {
  var s = 0.0;
  for (var i = 0; i < p.length; i++) {
    final a = p[i], b = p[(i + 1) % p.length];
    s += a.dx * b.dy - b.dx * a.dy;
  }
  return s.abs() / 2;
}

double _boxArea(List<Offset> p) {
  var r = Rect.fromPoints(p.first, p.first);
  for (final o in p) {
    r = r.expandToInclude(Rect.fromPoints(o, o));
  }
  return r.width * r.height;
}

Path _pathOf(List<List<Offset>> loops) {
  final p = Path();
  for (final loop in loops) {
    p.addPolygon(loop, true);
  }
  return p;
}

/// Площадки под столами, которые стоят вне стен (веранда, летник): соседние
/// — одной площадкой. Стен нет вовсе — общий пол под всеми столами рядом, у
/// дальней группы — свой.
List<Rect> hallPatches(List<List<Offset>> rooms, List<Rect> tables) {
  final inside = _pathOf(rooms);
  final open = rooms.isEmpty;
  final pad = open ? 32.0 : 30.0, reach = open ? 220.0 : 26.0;
  final out = <Rect>[
    for (final t in tables)
      if (!inside.contains(t.center)) t.inflate(pad),
  ];
  for (var i = 0; i < out.length; i++) {
    for (var j = i + 1; j < out.length; j++) {
      if (!out[i].inflate(reach).overlaps(out[j])) continue;
      out[i] = out[i].expandToInclude(out[j]);
      out.removeAt(j);
      i = -1; // площадка выросла — проверяем всех заново
      break;
    }
  }
  return out;
}

/// Весь пол зала; null — ни помещений, ни столов.
Path? hallFloorPath(List<List<Offset>> rooms, List<Rect> patches) {
  if (rooms.isEmpty && patches.isEmpty) return null;
  var p = _pathOf(rooms);
  for (final r in patches) {
    p = Path.combine(PathOperation.union, p, Path()..addRRect(RRect.fromRectAndRadius(r, const Radius.circular(30))));
  }
  return p;
}

/// Латунная кромка — где край пола без стены: площадки и широкие открытые
/// стороны зала. Проём двери (до двух клеток) и сами стены обходятся без неё.
Path hallFloorRim(List<List<Offset>> rooms, List<Rect> patches, List<HallWall> walls, [List<HallDoorLine> doors = const []]) {
  final segs = [
    ...doors,
    for (final w in walls) if (w.isValid) ..._segments(w)];
  final out = Path();
  for (final r in patches) {
    out.addRRect(RRect.fromRectAndRadius(r, const Radius.circular(30)));
  }
  for (final loop in rooms) {
    final pts = <Offset>[];
    for (var i = 0; i < loop.length; i++) {
      final a = loop[i], b = loop[(i + 1) % loop.length];
      final n = math.max(1, ((b - a).distance / kHallRoomCell).ceil());
      for (var k = 0; k < n; k++) {
        pts.add(Offset.lerp(a, b, k / n)!);
      }
    }
    final open = [for (final p in pts) !segs.any((s) => (_nearest(p, s) - p).distance <= 14)];
    final from = open.indexOf(false);
    if (from < 0) {
      out.addPolygon(loop, true);
      continue;
    }
    var run = <Offset>[];
    for (var i = 1; i <= pts.length; i++) {
      final k = (from + i) % pts.length;
      if (open[k]) {
        run.add(pts[k]);
        continue;
      }
      if (run.length * kHallRoomCell > kHallTile * 2) out.addPolygon(run, false);
      run = <Offset>[];
    }
  }
  return out;
}

typedef _Line = (Offset, Offset);

/// Дверь или проём на схеме: от края до края.
typedef HallDoorLine = (Offset, Offset);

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

/// Концы стен, которые ни к чему не примыкают.
List<(Offset, HallWall)> _freeEnds(List<HallWall> walls) => [
      for (final w in walls)
        if (!w.closed)
          for (final e in [w.points.first, w.points.last])
            if (!walls.any((o) => !identical(o, w) && _segments(o).any((s) => (_nearest(e, s) - e).distance <= 10))) (e, w),
    ];

/// Проёмы: от каждого свободного конца стены.
List<_Line> _gaps(List<HallWall> walls, {required bool toWalls}) {
  const reach = kHallTile * 3;
  final free = _freeEnds(walls);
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

/// Сетка клеток над стенами: 0 — не знаем, 1 — стена, 2 — улица, 3 — пол,
/// 4 — колонна, 5 — проём.
class _Grid {
  _Grid(List<HallWall> walls, List<Rect> more) {
    var l = double.infinity, t = double.infinity, r = -double.infinity, b = -double.infinity;
    for (final p in [...walls.expand((w) => w.points), for (final m in more) ...[m.topLeft, m.bottomRight]]) {
      l = math.min(l, p.dx);
      t = math.min(t, p.dy);
      r = math.max(r, p.dx);
      b = math.max(b, p.dy);
    }
    ox = (l / kHallRoomCell).floor() - 2;
    oy = (t / kHallRoomCell).floor() - 2;
    w = (r / kHallRoomCell).floor() + 3 - ox;
    h = (b / kHallRoomCell).floor() + 3 - oy;
    g = Uint8List(w * h);
  }
  late final int ox, oy, w, h;
  late final Uint8List g;
  int x(double v) => (v / kHallRoomCell).floor() - ox;
  int y(double v) => (v / kHallRoomCell).floor() - oy;

  void line(Offset p, Offset q, int v) {
    final n = math.max(1, ((q - p).distance / 2).ceil());
    for (var i = 0; i <= n; i++) {
      final cx = x(p.dx + (q.dx - p.dx) * i / n), cy = y(p.dy + (q.dy - p.dy) * i / n);
      // Дверь бывает и вдали от стен, а крайние клетки — всегда улица.
      if (cx > 0 && cy > 0 && cx < w - 1 && cy < h - 1) g[cy * w + cx] = v;
    }
  }

  void box(Rect r, int v) {
    for (var j = y(r.top); j <= y(r.bottom); j++) {
      for (var i = x(r.left); i <= x(r.right); i++) {
        g[j * w + i] = v;
      }
    }
  }
}

/// Зал, нарисованный не до конца: пол — всё, что между стенами и столами по
/// горизонтали и по вертикали. Ниша, где ничего нет, остаётся без пола.
List<List<Offset>> _outline(List<HallWall> walls, List<Rect> tables) {
  var l = double.infinity, t = double.infinity, r = -double.infinity, b = -double.infinity;
  for (final p in walls.expand((w) => w.points)) {
    l = math.min(l, p.dx);
    t = math.min(t, p.dy);
    r = math.max(r, p.dx);
    b = math.max(b, p.dy);
  }
  final bounds = Rect.fromLTRB(l, t, r, b);
  // Запас под стулья, но не дальше линии стен.
  final spots = [
    for (final s in tables) bounds.contains(s.center) && bounds.overlaps(s) ? s.inflate(16).intersect(bounds) : s.inflate(16),
  ];
  final grid = _Grid(walls, spots), g = grid.g, w = grid.w, h = grid.h;
  final segs = [for (final x in walls) ..._segments(x)];
  for (final (p, q) in segs) {
    grid.line(p, q, 3);
  }
  for (final s in spots) {
    grid.box(s, 3);
  }
  // Отдельный уголок из двух коротких стен («Модер») — тоже место.
  bool lone(Offset e, _Line me) => !segs.any((s) => s != me && (_nearest(e, s) - e).distance <= 10);
  for (var i = 0; i < segs.length; i++) {
    for (var j = i + 1; j < segs.length; j++) {
      for (final (a, a2) in [(segs[i].$1, segs[i].$2), (segs[i].$2, segs[i].$1)]) {
        for (final (c, c2) in [(segs[j].$1, segs[j].$2), (segs[j].$2, segs[j].$1)]) {
          if ((a - c).distance > 10) continue;
          final box = Rect.fromPoints(a2, c2).expandToInclude(Rect.fromPoints(a, c));
          if (box.longestSide <= kHallTile * 4 && lone(a2, segs[i]) && lone(c2, segs[j])) grid.box(box, 3);
        }
      }
    }
  }
  bool span(int from, int step, int n) {
    var a = -1, z = -1;
    for (var k = 0; k < n; k++) {
      if (g[from + step * k] != 3) continue;
      if (a < 0) a = k;
      z = k;
    }
    var changed = false;
    for (var k = a + 1; a >= 0 && k < z; k++) {
      if (g[from + step * k] == 3) continue;
      g[from + step * k] = 3;
      changed = true;
    }
    return changed;
  }

  for (var more = true; more;) {
    more = false;
    for (var y = 0; y < h; y++) {
      if (span(y * w, 1, w)) more = true;
    }
    for (var x = 0; x < w; x++) {
      if (span(x, w, h)) more = true;
    }
  }
  // Стены кончаются почти вровень — край пола ровный, без ступенек.
  void level(int lines, int n, int Function(int line, int k) at) {
    var a = n, z = -1;
    final edges = <(int, int, int)>[];
    for (var i = 0; i < lines; i++) {
      var p = -1, q = -1;
      for (var k = 0; k < n; k++) {
        if (g[at(i, k)] != 3) continue;
        if (p < 0) p = k;
        q = k;
      }
      if (p < 0) continue;
      edges.add((i, p, q));
      a = math.min(a, p);
      z = math.max(z, q);
    }
    for (final (i, p, q) in edges) {
      if (p - a <= 5) {
        for (var k = a; k < p; k++) {
          g[at(i, k)] = 3;
        }
      }
      if (z - q <= 5) {
        for (var k = q + 1; k <= z; k++) {
          g[at(i, k)] = 3;
        }
      }
    }
  }

  level(w, h, (x, y) => y * w + x);
  level(h, w, (y, x) => y * w + x);
  _fillCorners(grid, segs);
  // Развалилось на куски — это не зал, а обрывки стен.
  final all = _contours(grid);
  return all.length == 1 ? all : const [];
}

/// Пустой угол зала, который стеной не отгорожен, — просто незанятое место:
/// пол там есть. Без пола остаётся только угол за стеной.
void _fillCorners(_Grid grid, List<_Line> segs) {
  final g = grid.g, w = grid.w, h = grid.h;
  var l = w, t = h, r = -1, b = -1;
  for (var i = 0; i < g.length; i++) {
    if (g[i] != 3) continue;
    final x = i % w, y = i ~/ w;
    l = math.min(l, x);
    r = math.max(r, x);
    t = math.min(t, y);
    b = math.max(b, y);
  }
  if (r < 0) return;
  bool walled(int x, int y) {
    final p = Offset((x + grid.ox + 0.5) * kHallRoomCell, (y + grid.oy + 0.5) * kHallRoomCell);
    return segs.any((s) => (_nearest(p, s) - p).distance <= kHallRoomCell * 2);
  }

  final seen = Uint8List(w * h);
  for (var y0 = t; y0 <= b; y0++) {
    for (var x0 = l; x0 <= r; x0++) {
      final from = y0 * w + x0;
      if (g[from] == 3 || seen[from] == 1) continue;
      final part = <int>[from];
      seen[from] = 1;
      var edge = 0, held = 0;
      for (var k = 0; k < part.length; k++) {
        final x = part[k] % w, y = part[k] ~/ w;
        for (final (nx, ny) in [(x + 1, y), (x - 1, y), (x, y + 1), (x, y - 1)]) {
          if (nx < l || ny < t || nx > r || ny > b) continue;
          final n = ny * w + nx;
          if (g[n] == 3) {
            edge++;
            if (walled(nx, ny)) held++;
          } else if (seen[n] == 0) {
            seen[n] = 1;
            part.add(n);
          }
        }
      }
      if (held * 2 >= edge || part.length > (r - l + 1) * (b - t + 1) * 0.4) continue;
      for (final n in part) {
        g[n] = 3;
      }
    }
  }
}

List<List<Offset>> _trace(List<HallWall> walls, List<_Line> gaps) {
  const c = kHallRoomCell;
  final grid = _Grid(walls, const []), g = grid.g, w = grid.w, h = grid.h;
  for (final (p, q) in gaps) {
    grid.line(p, q, 5);
  }
  for (final (p, q) in walls.expand(_segments)) {
    grid.line(p, q, 1);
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
  // Замкнутые места по одному: меньше клетки стола — колонна или щель, а
  // если в место есть проём — просто маленькая ниша.
  var any = false;
  for (var i = 0; i < g.length; i++) {
    if (g[i] != 0) continue;
    final part = <int>[i];
    var way = false;
    g[i] = 3;
    for (var k = 0; k < part.length; k++) {
      final x = part[k] % w, y = part[k] ~/ w;
      for (final (nx, ny) in [(x + 1, y), (x - 1, y), (x, y + 1), (x, y - 1)]) {
        final n = ny * w + nx;
        if (g[n] == 5) way = true;
        if (g[n] != 0) continue;
        g[n] = 3;
        part.add(n);
      }
    }
    if (part.length * c * c < kHallTile * kHallTile) {
      for (final n in part) {
        g[n] = way ? 3 : 4;
      }
    } else {
      any = true;
    }
  }
  return any ? _contours(grid) : const [];
}

List<List<Offset>> _contours(_Grid grid) {
  const c = kHallRoomCell;
  final g = grid.g, w = grid.w, h = grid.h, ox = grid.ox, oy = grid.oy;
  // Пол доходит до середины стены: клетки стен рядом с полом — тоже пол.
  bool floor(int x, int y) {
    if (x < 0 || y < 0 || x >= w || y >= h) return false;
    final v = g[y * w + x];
    if (v != 1 && v != 5) return v == 3;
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

