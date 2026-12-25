// Карта зала в приложении гостя — та же мебель, что на кассе, в цветах
// заведения: масштаб, замок, нажатия; чужих сумм и времени гость не видит.
//   SHOTS=<папка> flutter test --update-goldens … — снимки.
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 5))
library;

import 'dart:convert';
import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart' show Timestamp;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/client/screens/kolibri_hall_map_screen.dart';
import 'package:hookah_pos/client/theme/kolibri_theme.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/tenant_models.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/services/hall_lock.dart';
import 'package:hookah_pos/widgets/hall_table_art.dart';
import 'package:hookah_pos/widgets/table_picker_map.dart';
import 'package:hookah_pos/widgets/table_tile.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/close_screen.dart';
import 'support/harness_lock.dart';

class _TestAuth implements EngineAuth {
  @override
  String get uid => 'ownerA';
  @override
  Future<String?> token({bool force = false}) async => 'test:ownerA';
  @override
  Stream<String> get uidChanges => const Stream.empty();
}

final _url = Platform.environment['LOCAL_DB_URL'] ?? '';
final _shots = Platform.environment['SHOTS'] ?? '';
const _zone = 'Карта гостя';

void main() {
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues({});
    for (final f in jsonDecode(await rootBundle.loadString('FontManifest.json')) as List) {
      final l = FontLoader(f['family'] as String);
      for (final x in f['fonts'] as List) {
        l.addFont(rootBundle.load(x['asset'] as String));
      }
      await l.load();
    }
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('ghall'), auth: _TestAuth());
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
    const tables = [
      ('g1', 'Стол 1', 'circle', 0, 2, 0.05, 0.05, true), ('g2', 'Стол 2', 'square', 0, 4, 0.22, 0.05, false),
      ('g3', 'Стол 3', 'long', 0, 6, 0.44, 0.05, true), ('g4', 'Стол 4', 'oval', 0, 8, 0.78, 0.05, false),
      ('g5', 'Барная стойка', 'bar', 0, 5, 0.05, 0.42, false), ('g6', 'VIP', 'corner', 1, 8, 0.52, 0.45, true),
      ('g7', 'Стол 7', 'corner', 3, 6, 0.86, 0.45, false), ('g8', 'Стол 8', 'bar', 1, 4, 0.05, 0.98, false),
      ('g9', 'Стол 9', 'long', 1, 6, 0.26, 0.98, false),
    ];
    for (final (id, name, shape, rot, seats, x, y, busy) in tables) {
      await AppScope.col('tables').doc(id).set({
        'name': name, 'shape': shape, 'rotation': rot, 'seats': seats, 'x': x, 'y': y, 'zone': _zone,
        'status': busy ? 'occupied' : 'free', 'activeSessionIds': busy ? ['s$id'] : <String>[],
        if (busy) 'busyUntil': Timestamp.fromDate(DateTime.now().add(const Duration(minutes: 47))),
      });
    }
  });
  tearDownAll(() async {
    HallArt.brand = null;
    for (var i = 1; i <= 9; i++) {
      await AppScope.col('tables').doc('g$i').delete();
    }
    engine.dispose();
  });

  Future<void> settle(WidgetTester t, [int n = 12]) async {
    for (var i = 0; i < n; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await t.pump(const Duration(milliseconds: 120));
    }
  }

  Future<void> shot(WidgetTester t, String name) async {
    if (_shots.isNotEmpty) await expectLater(find.byType(MaterialApp), matchesGoldenFile('$_shots/$name.png'));
  }

  const brands = {
    'graphite': {'backgroundColor': '#17120E', 'textColor': '#F6EEE1', 'primaryColor': '#C49A5B'},
    'light': {'backgroundColor': '#FAF7F2', 'textColor': '#2A211A', 'primaryColor': '#A8743A'},
    'blue': {'backgroundColor': '#F4F7FB', 'textColor': '#14233A', 'primaryColor': '#1F6FEB'},
  };

  for (final (device, size, scale, brand) in [
    ('phone', const Size(390, 844), 1.0, 'graphite'), ('phone-big-font', const Size(360, 640), 1.6, 'light'), ('tablet', const Size(1180, 820), 1.0, 'blue'),
  ]) {
    testWidgets('$device: карта зала и выбор стола', (t) async {
      t.view.physicalSize = size;
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      KolibriColors.applyBranding(BrandingConfig.fromMap(brands[brand]!));
      await HallLock.unlock();
      HallLock.views.clear();
      Widget app(Widget home) => MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: KolibriTheme.dark,
            builder: (c, w) => MediaQuery(data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)), child: w!),
            home: home,
          );
      await t.pumpWidget(app(const KolibriHallMapScreen()));
      await settle(t);
      final zone = find.text(_zone);
      if (zone.evaluate().isNotEmpty) {
        await t.ensureVisible(zone);
        await t.tap(zone);
        await settle(t, 4);
      }
      expect(find.byType(TableTile), findsNWidgets(9));
      expect(find.text('Занят'), findsNWidgets(3));
      expect(find.textContaining('мин'), findsNothing, reason: 'время гостей за столом — не для чужих глаз');
      expect(find.text('Свободно: 6'), findsOneWidget);
      await shot(t, 'guest-hall-$device');

      Offset at() => t.getCenter(find.byType(TableTile).first);
      final before = at();
      await t.drag(find.byType(InteractiveViewer), const Offset(-70, -12));
      await t.pump();
      if (size.width < 600) expect(at(), isNot(before), reason: 'палец двигает схему');
      await t.tap(find.byKey(const ValueKey('hall-zoom-in')));
      await t.pump();
      await t.tap(find.byKey(const ValueKey('hall-lock')));
      await t.pump(const Duration(seconds: 4));
      final held = at();
      await t.drag(find.byType(InteractiveViewer), const Offset(60, 30));
      await t.pump();
      expect(at(), held, reason: 'закреплённая схема стоит на месте');
      await t.tap(find.byKey(const ValueKey('hall-lock')));
      await settle(t, 3);
      await closeScreen(t);

      // Бронь: свободный выбирается, занятый — бледный.
      final all = (await t.runAsync(() => FirestoreService().tablesStream().first))!.where((x) => x.zone == _zone).toList();
      String? picked;
      await t.pumpWidget(app(Scaffold(
        body: TablePickerMap(
          tables: all,
          freeTableIds: {for (final x in all) if (x.activeSessionIds.isEmpty) x.id},
          busyIntervals: const [],
          start: DateTime.now(),
          durationMinutes: 90,
          onSelect: (x) => picked = x.name,
        ),
      )));
      await settle(t, 4);
      expect(t.widgetList<TableTile>(find.byType(TableTile)).where((x) => x.dimmed).length, 3);
      await shot(t, 'guest-pick-$device');
      await t.tap(find.byKey(const ValueKey('hall-zoom-fit')));
      await t.pump();
      await t.tap(find.byWidgetPredicate((w) => w is TableTile && w.table.id == 'g2'));
      await settle(t, 5);
      await t.tap(find.text('Выбрать этот стол'));
      await settle(t, 3);
      expect(picked, 'Стол 2');
      expect(t.takeException(), isNull);
      await closeScreen(t);
    });
  }
}
