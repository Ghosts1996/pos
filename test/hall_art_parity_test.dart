import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/client/theme/kolibri_theme.dart';
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/models/tenant_models.dart';
import 'package:hookah_pos/models/hall_fixture.dart';
import 'package:hookah_pos/models/hall_wall.dart';
import 'package:hookah_pos/utils/hall_layout.dart';
import 'package:hookah_pos/utils/hall_room.dart';
import 'package:hookah_pos/widgets/hall_floor.dart';
import 'package:hookah_pos/widgets/hall_table_art.dart';

/// Карта зала у гостя на сайте (hall-art.js, palette.js) и в приложении
/// (hall_table_art.dart) — одна и та же: столешницы и цвета.
void main() {
  Object? node(String script) {
    final r = Process.runSync('node', ['--input-type=module', '-e', script], workingDirectory: Directory.current.path);
    expect(r.exitCode, 0, reason: '${r.stderr}');
    return jsonDecode(r.stdout as String);
  }

  test('полы: один список у кассы, сайта гостя и кабинета, картинки на месте', () {
    for (final dir in ['saas/guest-web/app', 'saas/console']) {
      final got = node("import { HALL_FLOORS, hallFloorId } from './$dir/hall-art.js'; console.log(JSON.stringify([HALL_FLOORS, hallFloorId('<x>'), hallFloorId(undefined), hallFloorId('fans')]));");
      expect(got, [[for (final f in kHallFloors) f.$1], 'stone', 'stone', 'fans'], reason: dir);
    }
    for (final (id, _) in kHallFloors) {
      for (final light in [true, false]) {
        final a = File(hallFloorAsset(id, light: light)).readAsBytesSync();
        expect(a.length, lessThan(460 * 1024), reason: '$id: картинка едет на каждый телефон');
        expect(File('saas/guest-web/app/hall/$id-${light ? 'light' : 'dark'}.webp').readAsBytesSync(), a);
        if (light) expect(File('saas/console/hall/$id-light.webp').readAsBytesSync(), a);
      }
    }
  });

  test('столешницы на тех же местах', () {
    final got = node('''
import { hallTopRect } from './saas/guest-web/app/hall-art.js';
const out = [];
for (const k of ['circle','square','long','oval','bar','corner']) for (const r of [0,1,2,3]) {
  const c = k === 'bar' ? 3 : ['long','oval','corner'].includes(k) ? 2 : 1;
  const w = 104 * (k === 'corner' || r % 2 === 0 ? c : 1), h = 104 * (k === 'corner' || r % 2 ? c : 1);
  const t = hallTopRect(k, r, w, h); out.push([k, r, t.x, t.y, t.w, t.h]);
}
console.log(JSON.stringify(out));''') as List;
    expect(got.length, 24);
    for (final g in got.cast<List>()) {
      final t = TableModel(id: 'a', name: 'a', seats: 4, status: 'free', x: 0, y: 0, shape: g[0] as String, rotation: g[1] as int);
      final r = hallTopRect(t, hallTileSize(t));
      expect([r.left, r.top, r.width, r.height], [for (final v in g.skip(2)) (v as num).toDouble()], reason: '${g[0]} ${g[1]}');
    }
  });

  test('двери и лестницы — тот же рисунок', () {
    final rnd = math.Random(26);
    final mine = <HallFixture>[
      for (final k in HallFixtureKind.values)
        for (final (shape, _) in k.shapes)
          for (var i = 0; i < 12; i++)
            HallFixture.fromMap(HallFixture.fromMap({
              'kind': k.id,
              'shape': shape,
              'angle': rnd.nextInt(8) * 45 + (i > 8 ? 13.5 : 0),
              'mirror': rnd.nextBool(),
              // Мусор из базы оба читают одинаково.
              'w': i == 10 ? 'x' : 26.0 * rnd.nextInt(12),
              'len': i == 11 ? null : 26.0 * rnd.nextInt(30),
              // Лестница по линии: прямая, с поворотами, петлёй, почти на месте.
              if (i > 0) 'points': [for (var k = 0; k < 2 + rnd.nextInt(12); k++) (rnd.nextDouble() - 0.5) * (i == 9 ? 30 : 600)],
              if (i == 8) 'points': [0, 100, 0, 0, 0, 100, 40, 100],
            })!.toMap())!,
    ];
    final got = node('''
import { hallFixtureOf, hallFixtureParts } from './saas/guest-web/app/hall-art.js';
console.log(JSON.stringify(${jsonEncode([for (final f in mine) f.toMap()])}.map((m) => hallFixtureParts(hallFixtureOf(m)).map((p) => [p.role, p.t, p.pts, p.from, p.to]))));''') as List;
    expect(got.length, mine.length);
    for (final (i, f) in mine.indexed) {
      final parts = f.parts, web = got[i] as List;
      expect([for (final p in web) (p as List)[0]], [for (final p in parts) p.role], reason: '${f.toMap()}');
      for (final (j, p) in parts.indexed) {
        expect((web[j] as List)[1], closeTo(p.t, 1e-9));
        final pts = (web[j] as List)[2] as List;
        expect(pts.length, p.points.length);
        for (final (k, o) in [(3, p.from), (4, p.to)]) {
          expect(((web[j] as List)[k] as List)[0], closeTo(o.dx, 1e-6));
          expect(((web[j] as List)[k] as List)[1], closeTo(o.dy, 1e-6));
        }
        for (final o in p.points) {
          expect(o.dx.isFinite && o.dy.isFinite, isTrue, reason: '${f.toMap()} ${p.role}');
        }
        for (final (n, o) in p.points.indexed) {
          expect((pts[n] as List)[0], closeTo(o.dx, 1e-6), reason: '${f.toMap()} ${p.role}');
          expect((pts[n] as List)[1], closeTo(o.dy, 1e-6), reason: '${f.toMap()} ${p.role}');
        }
      }
    }
    expect(node('''
import { hallFixtureOf } from './saas/guest-web/app/hall-art.js';
console.log(JSON.stringify([{}, { kind: 'constructor' }, { kind: 'door', len: 1e9, angle: NaN }].map(hallFixtureOf)));'''),
        [null, null, {'kind': 'door', 'shape': 'single', 'angle': 0, 'mirror': false, 'w': 13, 'len': 312}]);
  });

  test('пол — внутри стен: отдельные куски, проём двери, перегородки', () {
    const walls = [
      [[520.0, 200.0], [760.0, 200.0], [760.0, 60.0], [960.0, 60.0], [960.0, 600.0], [560.0, 600.0], [560.0, 800.0]],
      [[560.0, 800.0], [40.0, 800.0], [40.0, 200.0], [430.0, 200.0]],
      [[40.0, 400.0], [270.0, 400.0]],
      [[300.0, 540.0], [300.0, 800.0]],
    ];
    final mine = hallRoomContours([
      for (final (i, w) in walls.indexed) HallWall(id: '$i', zone: '', points: [for (final p in w) Offset(p[0], p[1])]),
    ]);
    expect(mine.length, 1, reason: 'одно помещение');
    final room = Path()..addPolygon(mine.single, true);
    expect(room.contains(const Offset(500, 400)), isTrue);
    expect(room.contains(const Offset(850, 100)), isTrue);
    expect(room.contains(const Offset(400, 100)), isFalse, reason: 'за стеной пола нет');
    expect(room.contains(const Offset(800, 700)), isFalse);
    final web = node('''
import { hallRoomContours } from './saas/guest-web/app/hall-art.js';
console.log(JSON.stringify(hallRoomContours(${jsonEncode(walls)}.map((pts) => ({ pts, closed: false })))));''') as List;
    expect([for (final p in mine.single) [p.dx, p.dy]], [for (final p in web.single as List) [for (final v in p as List) (v as num).toDouble()]]);
    // Две стены углом комнаты не делают.
    expect(hallRoomContours([HallWall(id: 'x', zone: '', points: const [Offset(0, 0), Offset(900, 0), Offset(900, 900)])]), isEmpty);
  });

  test('дверь закрывает помещение: тамбур с широким проёмом — с полом, у гостя так же', () {
    // Проём шире трёх клеток: без двери это улица.
    final walls = [
      [[0, 400], [900, 400], [900, 900], [0, 900], [0, 400]],
      [[100, 0], [700, 0], [700, 400]],
    ];
    final list = [for (final (i, w) in walls.indexed) HallWall(id: '$i', zone: '', points: [for (final p in w) Offset(p[0].toDouble(), p[1].toDouble())])];
    final tables = [const Rect.fromLTWH(300, 600, 104, 104)];
    final doors = [(const Offset(100, 0), const Offset(100, 400))];
    bool floor(List<List<Offset>> r) => hallFloorPath(r, const [])!.contains(const Offset(400, 200));
    expect(floor(hallRoomContours(list, tables)), isFalse);
    final mine = hallRoomContours(list, tables, doors);
    expect(floor(mine), isTrue);
    final web = node('''
import { hallRoomContours } from './saas/guest-web/app/hall-art.js';
console.log(JSON.stringify(hallRoomContours(${jsonEncode(walls)}.map((pts) => ({ pts, closed: false })), [{ left: 300, top: 600, w: 104, h: 104 }], [[[100, 0], [100, 400]]])));''') as List;
    expect(web, [for (final l in mine) [for (final p in l) [p.dx, p.dy]]]);
  });

  test('пол понимает, где зал: широкий вход, колонна, веранда, две комнаты, внутренняя комната', () {
    Rect at(double x, double y) => Rect.fromCenter(center: Offset(x, y), width: 104, height: 104);
    // (что проверяем, стены [точки, замкнута], столы, где пол, где пола нет, сколько площадок снаружи)
    final cases = <(String, List<(List<List<double>>, bool)>, List<Rect>, List<Offset>, List<Offset>, int)>[
      ('вход во всю стену: 7 клеток без стены', [([[1000, 900], [1000, 100], [100, 100], [100, 900], [260, 900]], false)],
        [at(300, 300), at(800, 700)], [const Offset(600, 500), const Offset(600, 850)], [const Offset(600, 1000), const Offset(50, 50)], 0),
      ('колонна посреди зала', [([[100, 100], [1000, 100], [1000, 900], [100, 900]], true), ([[500, 450], [560, 450], [560, 510], [500, 510]], true)],
        [at(300, 300)], [const Offset(400, 480), const Offset(700, 480)], [const Offset(530, 480)], 0),
      ('веранда без стен', [([[100, 100], [700, 100], [700, 700], [100, 700]], true)],
        [at(300, 300), at(1000, 200), at(1000, 360), at(1500, 600)], [const Offset(300, 600), const Offset(1000, 280), const Offset(1500, 600)], [const Offset(780, 300), const Offset(1250, 400)], 2),
      ('две комнаты отдельно', [([[100, 100], [500, 100], [500, 500], [100, 500]], true), ([[900, 100], [1400, 100], [1400, 500], [900, 500]], true)],
        [at(300, 300), at(1100, 300)], [const Offset(300, 200), const Offset(1300, 200)], [const Offset(700, 300)], 0),
      ('кабинет внутри зала', [([[100, 100], [1200, 100], [1200, 900], [100, 900]], true), ([[800, 100], [800, 400], [1000, 400]], false)],
        [at(300, 300), at(1000, 250)], [const Offset(900, 250), const Offset(1100, 700)], [const Offset(1300, 500)], 0),
      ('косая стена', [([[100, 900], [100, 100], [900, 100], [1300, 500], [1300, 900], [700, 900]], false)],
        [at(300, 300)], [const Offset(1000, 400), const Offset(1200, 800)], [const Offset(1200, 200)], 0),
      ('стены-обрывки: зала не складывается', [([[100, 100], [400, 100]], false), ([[1800, 1500], [2200, 1500]], false)], [at(300, 300)], [], [], 0),
    ];
    for (final (name, walls, tables, floor, empty, pads) in cases) {
      final rooms = hallRoomContours(
          [for (final (i, (pts, closed)) in walls.indexed) HallWall(id: '$i', zone: '', points: [for (final p in pts) Offset(p[0], p[1])], closed: closed)], tables);
      final patches = hallPatches(rooms, tables);
      final path = hallFloorPath(rooms, patches);
      if (floor.isEmpty) {
        // Зала нет — у стола своя площадка, а не чёрная пустота.
        expect(rooms, isEmpty, reason: name);
        expect(tables.every((t) => path!.contains(t.center)), isTrue, reason: name);
      } else {
        for (final p in floor) {
          expect(path!.contains(p), isTrue, reason: '$name: пол в $p');
        }
        for (final p in empty) {
          expect(path!.contains(p), isFalse, reason: '$name: пола нет в $p');
        }
        for (final t in tables) {
          expect(path!.contains(t.center), isTrue, reason: '$name: стол стоит на полу');
        }
        expect(patches.length, pads, reason: name);
      }
      final w = jsonEncode([for (final (pts, closed) in walls) {'pts': pts, 'closed': closed}]);
      final t = jsonEncode([for (final r in tables) {'left': r.left, 'top': r.top, 'w': r.width, 'h': r.height}]);
      final web = node('''
import { hallRoomContours, hallPatches } from './saas/guest-web/app/hall-art.js';
const r = hallRoomContours($w, $t); console.log(JSON.stringify([r, r.length ? hallPatches(r, $t) : []]));''') as List;
      num same(num v) => v.toDouble();
      expect([for (final l in rooms) [for (final p in l) [p.dx, p.dy]]], [for (final l in web[0] as List) [for (final p in l as List) [for (final v in p as List) same(v as num)]]], reason: name);
      if (rooms.isNotEmpty) expect([for (final r in patches) [r.left, r.top, r.right, r.bottom]], [for (final r in web[1] as List) [for (final k in ['l', 't', 'r', 'b']) same((r as Map)[k] as num)]], reason: name);
    }
  });

  test('зал нарисован не до конца (нет верхней стены, открытые углы): пол целиком', () {
    final d = jsonDecode(File('test/fixtures/hall_open_top.json').readAsStringSync()) as Map;
    double n(Object? v) => (v as num).toDouble();
    final walls = [for (final (i, w) in (d['walls'] as List).indexed) HallWall(id: '$i', zone: '', points: [for (final p in w as List) Offset(n(p[0]), n(p[1]))])];
    final tables = [for (final t in d['tables'] as List) Rect.fromLTWH(n(t[1]), n(t[2]), n(t[3]), n(t[4]))];
    final rooms = hallRoomContours(walls, tables);
    expect(rooms.length, 1);
    expect(hallPatches(rooms, tables), isEmpty);
    final path = hallFloorPath(rooms, const [])!;
    for (final t in tables) {
      expect(path.contains(t.center), isTrue);
    }
    for (final l in d['labels'] as List) {
      expect(path.contains(Offset(n(l[1]), n(l[2]))), isTrue, reason: '${l[0]}');
    }
    expect(path.contains(const Offset(150, 1200)), isFalse, reason: 'угол снаружи — без пола');
    // Верх без стены — ровной линией.
    expect(rooms.single.where((p) => p.dy < 120).map((p) => p.dy).toSet().length, 1);
    final web = node('''
import fs from 'node:fs'; import { hallRoomContours } from './saas/guest-web/app/hall-art.js';
const d = JSON.parse(fs.readFileSync('test/fixtures/hall_open_top.json', 'utf8'));
console.log(JSON.stringify(hallRoomContours(d.walls.map((pts) => ({ pts, closed: false })), d.tables.map(([, left, top, w, h]) => ({ left, top, w, h })))));''') as List;
    expect([for (final p in rooms.single) [p.dx, p.dy]], [for (final p in web.single as List) [n(p[0]), n(p[1])]]);
  });

  test('любые стены и без стен: каждый стол на полу, гость видит тот же пол', () {
    final rnd = math.Random(26);
    double v(int from, int to) => (from + rnd.nextInt(to - from)).toDouble();
    final halls = <(List<(List<List<double>>, bool)>, List<Rect>)>[];
    for (var i = 0; i < 260; i++) {
      final walls = <(List<List<double>>, bool)>[];
      for (var n = rnd.nextInt(6); n > 0; n--) {
        var p = [v(0, 1400), v(0, 1000)];
        final pts = [p];
        for (var k = 1 + rnd.nextInt(4); k > 0; k--) {
          // Прямые стены, изредка — косая.
          p = rnd.nextInt(6) == 0 ? [v(0, 1400), v(0, 1000)] : (rnd.nextBool() ? [v(0, 1400), p[1]] : [p[0], v(0, 1000)]);
          pts.add(p);
        }
        walls.add((pts, pts.length > 2 && rnd.nextInt(3) == 0));
      }
      halls.add((walls, [for (var n = rnd.nextInt(9); n > 0; n--) Rect.fromLTWH(v(0, 1300), v(0, 900), 104, 104)]));
    }
    final mine = <Object>[];
    for (final (i, (walls, tables)) in halls.indexed) {
      final list = [for (final (k, (pts, closed)) in walls.indexed) HallWall(id: '$i-$k', zone: '', points: [for (final p in pts) Offset(p[0], p[1])], closed: closed)];
      final rooms = hallRoomContours(list, tables);
      final patches = hallPatches(rooms, tables);
      final path = hallFloorPath(rooms, patches);
      for (final t in tables) {
        expect(path!.contains(t.center), isTrue, reason: 'зал $i: стол висит в пустоте');
      }
      if (path != null) {
        final box = path.getBounds();
        expect(box.left > -60 && box.top > -60 && box.right < 1480 && box.bottom < 1080, isTrue, reason: 'зал $i: пол убежал за стены');
      }
      hallFloorRim(rooms, patches, list);
      mine.add([[for (final l in rooms) [for (final p in l) [p.dx, p.dy]]], [for (final r in patches) [r.left, r.top, r.right, r.bottom]]]);
    }
    final input = File('${Directory.systemTemp.path}/zal-halls-$pid.json')
      ..writeAsStringSync(jsonEncode([for (final (walls, tables) in halls) {
        'w': [for (final (pts, closed) in walls) {'pts': pts, 'closed': closed}],
        't': [for (final r in tables) {'left': r.left, 'top': r.top, 'w': r.width, 'h': r.height}],
      }]));
    addTearDown(() => input.deleteSync());
    final web = node('''
import fs from 'node:fs'; import { hallRoomContours, hallPatches, hallRim } from './saas/guest-web/app/hall-art.js';
const out = JSON.parse(fs.readFileSync(${jsonEncode(input.path)}, 'utf8')).map(({ w, t }) => { const r = hallRoomContours(w, t); hallRim(r, w); return [r, hallPatches(r, t).map((p) => [p.l, p.t, p.r, p.b])]; });
console.log(JSON.stringify(out));''') as List;
    Object same(Object? o) => o is List ? [for (final x in o) same(x)] : (o as num).toDouble();
    for (var i = 0; i < halls.length; i++) {
      expect(same(web[i]), same(mine[i]), reason: 'зал $i: у гостя другой пол');
    }
  });

  test('цвета мебели из брендинга совпадают', () {
    for (final (bg, text, main) in [('#141414', '#F2F2F2', '#C49A5B'), ('#FAF7F2', '#2A211A', '#A8743A'), ('#0E1F1A', '#F1EFE6', '#C9A227'), ('#F4F7FB', '#14233A', '#1F6FEB')]) {
      final web = (node('''
import vm from 'node:vm'; import fs from 'node:fs';
const w = {}; vm.runInNewContext(fs.readFileSync('saas/guest-web/app/palette.js', 'utf8'), { window: w, document: {} });
console.log(JSON.stringify(w.brandPalette({ backgroundColor: '$bg', textColor: '$text', primaryColor: '$main' }).vars));''') as Map).cast<String, dynamic>();
      KolibriColors.applyBranding(BrandingConfig.fromMap({'backgroundColor': bg, 'textColor': text, 'primaryColor': main}));
      final a = HallArt.brand!;
      final mine = {'ground': a.ground, 'floor': a.floor, 'wall': a.wall, 'busy': a.busy, 'busylow': a.busyLow, 'ringon': a.ringOn(null), 'wood': a.wood, 'woodlow': a.woodLow, 'idle': a.idle, 'idlelow': a.idleLow, 'picked': a.picked,
        'chair': a.chair, 'chairoff': a.chairOff, 'sofa': a.sofa, 'sofaoff': a.sofaOff, 'sofaback': a.sofaBack, 'sofaoffback': a.sofaOffBack, 'ring': a.ring, 'glow': a.glow, 'brass': a.brass, 'textidle': a.textIdle, 'sub': a.sub, 'onpicked': a.onPicked};
      mine.forEach((k, c) {
        final hex = int.parse((web['--ha-$k'] as String).substring(1), radix: 16);
        final w = Color(0xFF000000 | hex);
        for (final (x, y) in [(w.r, c!.r), (w.g, c.g), (w.b, c.b)]) {
          expect((x - y).abs(), lessThan(0.012), reason: '$bg $k: $w и $c');
        }
      });
    }
    HallArt.brand = null;
  });
}
