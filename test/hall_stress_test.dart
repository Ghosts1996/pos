import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/models/hall_fixture.dart';
import 'package:hookah_pos/models/hall_label.dart';
import 'package:hookah_pos/models/hall_wall.dart';
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/widgets/hall_plan_view.dart';
import 'package:hookah_pos/widgets/table_tile.dart';

/// Схему с чем угодно внутри касса рисует быстро и не падает: каракули,
/// мусор вместо чисел, сотни стен.
void main() {
  final r = math.Random(26);
  Object? junk() => [null, -1, 0, 1e9, -1e9, 0.1, double.nan, double.infinity, 'x', true, <int>[], <String, int>{}][r.nextInt(12)];
  List<Object?> points(int n, {double dirt = 0}) => [for (var i = 0; i < n * 2; i++) r.nextDouble() < dirt ? junk() : r.nextDouble() * 5000 - 2500];

  test('лестница из чужих данных: не длиннее предела, на сайте — та же', () {
    final docs = [
      for (var i = 0; i < 120; i++)
        {'kind': 'stairs', 'shape': 'path', 'w': [52, 78, 208, 1000][i % 4], 'points': [for (var k = 0; k < 2 + r.nextInt(60); k++) ...[r.nextInt(5000) - 2500, r.nextInt(5000) - 2500]]},
    ];
    final clock = Stopwatch()..start();
    final mine = [
      for (final d in docs)
        if (HallFixture.fromMap(d) case final f?) [for (final p in f.parts) p.points.length],
    ];
    for (final m in mine) {
      expect(m.length, lessThan(230));
    }
    expect(clock.elapsedMilliseconds, lessThan(4000));
    final web = Process.runSync('node', ['--input-type=module', '-e', '''
import { hallFixtureOf, hallFixtureParts } from './saas/guest-web/app/hall-art.js';
console.log(JSON.stringify(${jsonEncode(docs)}.map((d) => hallFixtureParts(hallFixtureOf(d)).map((p) => p.pts.length))));''']);
    expect(web.stderr, isEmpty);
    expect(jsonDecode(web.stdout as String), mine);
  }, skip: !kSaasMode);

  testWidgets('любая схема открывается: мусор в базе, 400 стен, 300 дверей и лестниц', (t) async {
    t.view.physicalSize = const Size(1080, 2400);
    t.view.devicePixelRatio = 2.75;
    addTearDown(t.view.reset);
    for (var round = 0; round < 8; round++) {
      final dirt = [0.0, 0.02, 0.3][round % 3], many = round < 2;
      final walls = [
        for (var i = 0; i < (many ? HallWall.maxCount : 12); i++)
          HallWall.fromMap('w$i', {'zone': '', 'points': many ? [for (var k = 0; k < 6; k++) r.nextDouble() * 2400] : points(2 + r.nextInt(199), dirt: dirt), 'closed': i.isEven}),
      ].where((w) => w.isValid).toList();
      final labels = [
        for (var i = 0; i < (many ? HallLabel.maxCount : 20); i++)
          HallLabel.fromMap('l$i', {
            'zone': '', 'text': r.nextDouble() < dirt ? junk() : 'Подпись', 'x': r.nextDouble() < dirt ? junk() : r.nextDouble() * 2400, 'y': r.nextDouble() * 2000,
            'kind': ['door', 'stairs', null, 'x'][i % 4], 'shape': ['path', 'spiral', 'single', 'double', junk()][r.nextInt(5)],
            'angle': r.nextDouble() < dirt ? junk() : r.nextDouble() * 360, 'mirror': junk(), 'w': junk(), 'len': junk(), 'points': r.nextDouble() < dirt ? junk() : points(r.nextInt(80), dirt: dirt),
          }),
      ].where((l) => l.isValid).toList();
      final tables = [for (var i = 0; i < 60; i++) TableModel(id: 't$i', name: 'Стол $i', x: r.nextDouble() * 2.5, y: r.nextDouble() * 3, seats: 1 + r.nextInt(12))];
      final clock = Stopwatch()..start();
      await t.pumpWidget(MaterialApp(home: Scaffold(body: HallPlanView(key: ValueKey(round), tables: tables, walls: walls, labels: labels, tileBuilder: (x) => TableTile(table: x)))));
      await t.pump(const Duration(milliseconds: 400));
      expect(t.takeException(), isNull, reason: 'круг $round');
      expect(clock.elapsedMilliseconds, lessThan(6000), reason: 'круг $round');
      debugPrint('круг $round: ${clock.elapsedMilliseconds} мс, стен ${walls.length}, рисунков ${labels.length}');
    }
  }, skip: !kSaasMode);
}
