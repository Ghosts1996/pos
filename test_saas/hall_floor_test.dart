// Пол на схеме зала: шесть вариантов в редакторе (просьба владельца
// 02.01.2027). Снимки — SHOTS=<папка> ICONS=<шрифт> --update-goldens.
// ignore_for_file: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 10))
library;

import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart' show SetOptions;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/hall_wall.dart';
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/screens/admin/floor_plan_editor_screen.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/services/venue_service.dart';
import 'package:hookah_pos/theme/app_colors.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/widgets/hall_floor.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/close_screen.dart';
import 'support/harness_lock.dart';

class _TestAuth implements EngineAuth {
  _TestAuth(this.uid);
  @override
  final String uid;
  @override
  Future<String?> token({bool force = false}) async => 'test:$uid';
  @override
  Stream<String> get uidChanges => const Stream.empty();
}

final _url = Platform.environment['LOCAL_DB_URL'] ?? '';


void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;
  late final fs = FirestoreService();

  Future<void> wipe(List<String> cols) async {
    for (final c in cols) {
      for (final d in (await AppScope.col(c).get()).docs) {
        await d.reference.delete();
      }
    }
  }

  // Столы стенда нужны и соседним проверкам — вернём.
  final before = <String, Map<String, dynamic>>{};
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    final l = FontLoader('Onest');
    for (final w in ['Regular', 'Medium', 'SemiBold', 'Bold']) {
      l.addFont(Future.value(ByteData.sublistView(File('assets/fonts/Onest-$w.ttf').readAsBytesSync())));
    }
    await l.load();
    // Значки — чтобы на снимках были не пустые квадраты.
    if (Platform.environment['ICONS'] case final f?) {
      await (FontLoader('MaterialIcons')..addFont(Future.value(ByteData.sublistView(File(f).readAsBytesSync())))).load();
    }
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('fix'), auth: _TestAuth('ownerA'));
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
    VenueService.instance.watch();
    for (final d in (await AppScope.col('tables').get()).docs) {
      before[d.id] = d.data();
    }
  });
  setUp(() async {
    await wipe(['tables', 'hallWalls', 'hallLabels']);
    await fs.addTable(TableModel(id: 'fx-1', name: 'Стол 1', x: 0.12, y: 0.2));
    await fs.addTable(TableModel(id: 'fx-2', name: 'Стол 2', x: 0.5, y: 0.2));
    await fs.saveHallWall('fx-w', const HallWall(id: 'fx-w', zone: '', closed: true, points: [Offset(52, 52), Offset(780, 52), Offset(780, 624), Offset(52, 624)]));
  });
  tearDownAll(() async {
    await VenueService.instance.saveHallFloor('');
    await wipe(['tables', 'hallWalls', 'hallLabels']);
    for (final e in before.entries) {
      await AppScope.col('tables').doc(e.key).set(e.value);
    }
    engine.dispose();
  });

  Future<void> settle(WidgetTester t, [int n = 8]) async {
    for (var i = 0; i < n; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
      await t.pump(const Duration(milliseconds: 60));
    }
  }

  Future<void> open(WidgetTester t, {double scale = 1, Size size = const Size(390, 844)}) async {
    t.view.physicalSize = size * 2;
    t.view.devicePixelRatio = 2;
    t.view.padding = const FakeViewPadding(top: 60, bottom: 48);
    t.platformDispatcher.textScaleFactorTestValue = scale;
    addTearDown(() {
      t.view.reset();
      t.platformDispatcher.clearTextScaleFactorTestValue();
    });
    await t.pumpWidget(MaterialApp(debugShowCheckedModeBanner: false, theme: AppTheme.current, home: const FloorPlanEditorScreen()));
    await settle(t, 25);
  }

  Future<void> shot(WidgetTester t, String name) async {
    if (Platform.environment['SHOTS'] case final dir?) {
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('$dir/$name.png'));
    }
  }


  Future<String?> saved(WidgetTester t) async =>
      (await t.runAsync(() async => (await AppScope.doc('meta/venueProfile').get()).data()?['hallFloor'])) as String?;

  for (final (mode, scale, size, name) in [
    (ThemeMode.dark, 1.0, const Size(390, 844), 'phone-dark'),
    (ThemeMode.light, 1.6, const Size(360, 720), 'phone-light-big'),
    (ThemeMode.light, 1.0, const Size(1280, 800), 'tablet-light'),
    (ThemeMode.dark, 1.0, const Size(1280, 800), 'tablet-dark'),
  ]) {
    testWidgets('пол зала: выбор сразу виден на схеме и сохраняется ($name)', (t) async {
      AppColors.palette = mode == ThemeMode.dark ? AppPalette.dark : AppPalette.light;
      addTearDown(() => AppColors.palette = AppPalette.dark);
      await t.runAsync(() => VenueService.instance.saveHallFloor(''));
      await open(t, scale: scale, size: size);
      await settle(t);
      expect(HallStone.instance.kind, 'stone', reason: 'не выбирали — мрамор, как раньше');
      await shot(t, '$name-bar');
      await t.tap(find.text('Пол'));
      await settle(t, 12);
      for (final f in kHallFloors) {
        expect(find.text(f.$2), findsOneWidget);
        final box = t.getSize(find.ancestor(of: find.text(f.$2), matching: find.byType(InkWell)).first);
        expect(box.height, greaterThanOrEqualTo(48));
      }
      for (final f in kHallFloors.reversed) {
        await t.tap(find.text(f.$2));
        await settle(t, 10);
        expect(HallStone.instance.kind, f.$1);
        expect(await saved(t), f.$1);
        expect(HallStone.instance.of(light: mode == ThemeMode.light)?.width, f.$1 == 'stone' ? 1024 : 1536, reason: 'картинка ${f.$1} на месте');
        await shot(t, '$name-${f.$1}');
      }
      // «Назад» закрывает выбор, а не редактор.
      await t.binding.handlePopRoute();
      await settle(t);
      expect(find.text('Лепестки'), findsNothing);
      expect(find.text('Двери'), findsOneWidget);
      await closeScreen(t);
    });
  }

  testWidgets('пол сменили на другой кассе — схема перерисовалась; незнакомый — мрамор; профиль пол не стирает', (t) async {
    await open(t);
    await t.runAsync(() => AppScope.doc('meta/venueProfile').set({'hallFloor': 'fans'}, SetOptions(merge: true)));
    await settle(t);
    expect(HallStone.instance.kind, 'fans');
    await t.runAsync(() => VenueService.instance.save(VenueService.instance.cached.copyWith(name: 'Кафе')));
    await settle(t);
    expect(await saved(t), 'fans');
    expect(HallStone.instance.kind, 'fans');
    await t.runAsync(() => VenueService.instance.saveHallFloor('из-будущего'));
    await settle(t);
    expect(HallStone.instance.kind, 'stone');
    await closeScreen(t);
  });
}
