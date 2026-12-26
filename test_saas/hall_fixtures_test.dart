// Редактор зала: дверь встаёт в стену, лестница — на пол, размер, поворот,
// подпись, «Вернуть» — в панели, а не поверх «Готово» (скриншоты владельца
// 26.12.2026).
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/hall_fixtures_test.dart
// ignore_for_file: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 10))
library;

import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/hall_fixture.dart';
import 'package:hookah_pos/models/hall_label.dart';
import 'package:hookah_pos/models/hall_wall.dart';
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/screens/admin/floor_plan_editor_screen.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/theme/app_colors.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/widgets/hall_plan_view.dart';
import 'package:hookah_pos/widgets/hall_walls_painter.dart';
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
  });
  setUp(() async {
    await wipe(['tables', 'hallWalls', 'hallLabels']);
    await fs.addTable(TableModel(id: 'fx-1', name: 'Стол 1', x: 0.12, y: 0.2));
    await fs.addTable(TableModel(id: 'fx-2', name: 'Стол 2', x: 0.5, y: 0.2));
    await fs.saveHallWall('fx-w', const HallWall(id: 'fx-w', zone: '', closed: true, points: [Offset(52, 52), Offset(780, 52), Offset(780, 624), Offset(52, 624)]));
  });
  tearDownAll(() async {
    await wipe(['tables', 'hallWalls', 'hallLabels']);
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

  HallWallsPainter painter(WidgetTester t) => t
      .widgetList<CustomPaint>(find.byType(CustomPaint))
      .map((c) => c.painter)
      .whereType<HallWallsPainter>()
      .first;
  // Где на экране точка холста.
  Offset at(WidgetTester t, Offset canvas) {
    final box = t.renderObject<RenderBox>(find.byWidgetPredicate((w) => w is CustomPaint && w.painter is HallWallsPainter).first);
    return box.localToGlobal(canvas);
  }

  Future<List<HallLabel>> saved(WidgetTester t) async => (await t.runAsync(() async => [
        for (final d in (await AppScope.col('hallLabels').get()).docs) HallLabel.fromDoc(d),
      ]))!;
  Future<void> shot(WidgetTester t, String name) async {
    if (Platform.environment['SHOTS'] case final dir?) {
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('$dir/$name.png'));
    }
  }

  testWidgets('дверь: касание рядом со стеной — встаёт в стену, поворот, размер, вид, удалить и вернуть', (t) async {
    await open(t);
    await t.tap(find.text('Двери'));
    await settle(t);
    expect(find.text('Коснитесь стены там, где дверь'), findsOneWidget);
    // Палец — на 20 точек холста ниже стены.
    await t.tapAt(at(t, const Offset(300, 72)));
    await settle(t);
    var d = (await saved(t)).single;
    expect(d.fixture!.kind, HallFixtureKind.door);
    expect(d.at.dy, 52, reason: 'дверь — в самой стене');
    expect(d.text, 'Дверь', reason: 'старая касса покажет слово');
    expect(d.caption, '');
    expect(d.fixture!.angle, 180, reason: 'открывается внутрь — туда, где палец');
    await shot(t, 'door');
    final before = d.fixture!;
    await t.tap(find.text('Повернуть'));
    await settle(t);
    d = (await saved(t)).single;
    expect(d.fixture!.mirror, isNot(before.mirror));
    await t.tap(find.text('Двойная'));
    await settle(t);
    await t.tap(find.byTooltip('Размер: больше'));
    await settle(t);
    d = (await saved(t)).single;
    expect((d.fixture!.shape, d.fixture!.len), ('double', 130));
    expect(d.at.dy, 52);
    await t.tap(find.text('Удалить'));
    await settle(t);
    expect(await saved(t), isEmpty);
    // «Вернуть» — в панели; всплывающих сообщений нет, «Готово» не закрыта.
    expect(find.byType(SnackBar), findsNothing);
    expect(find.text('Дверь удалена'), findsOneWidget);
    await shot(t, 'removed');
    await t.tap(find.text('Вернуть'));
    await settle(t);
    expect((await saved(t)).single.fixture!.shape, 'double');
    expect(find.text('Готово'), findsOneWidget);
    // «Готово» выходит из рисования, дверь остаётся на схеме.
    await t.tap(find.text('Готово'));
    await settle(t);
    expect(painter(t).labels.single.fixture!.kind, HallFixtureKind.door);
    expect(t.takeException(), isNull);
    await closeScreen(t);
  });

  // Палец ведут по точкам холста мелкими шажками, как в жизни.
  Future<void> draw(WidgetTester t, List<Offset> canvas, {double shake = 0}) async {
    final g = await t.startGesture(at(t, canvas.first));
    var n = 0;
    for (var i = 0; i + 1 < canvas.length; i++) {
      final d = canvas[i + 1] - canvas[i], steps = (d.distance / 9).ceil();
      for (var k = 1; k <= steps; k++) {
        await g.moveTo(at(t, canvas[i] + d * (k / steps) + Offset(n.isEven ? shake : -shake, n % 3 == 0 ? shake : 0)));
        n++;
      }
      await t.pump(const Duration(milliseconds: 16));
    }
    await g.up();
    await settle(t);
  }

  testWidgets('лестница: рисуют пальцем с поворотами, тянут точку, двигают, подписывают', (t) async {
    await open(t);
    await t.tap(find.text('Стены'));
    await settle(t);
    await t.tap(find.text('Лестница'));
    await settle(t);
    expect(find.text('Ведите пальцем снизу вверх, с поворотами'), findsOneWidget);
    // Рука дрожит, а повороты ровные: вверх, налево, снова вверх.
    await draw(t, const [Offset(600, 560), Offset(603, 380), Offset(330, 372), Offset(325, 210)], shake: 4);
    var s = (await saved(t)).single;
    expect((s.fixture!.kind, s.fixture!.shape), (HallFixtureKind.stairs, 'path'));
    List<Offset> canvas(HallLabel l) => [for (final p in l.fixture!.path) l.at + p];
    var path = canvas(s);
    expect(path, hasLength(4), reason: '$path');
    expect(path[0].dx, path[1].dx, reason: 'ровно вверх');
    expect(path[1].dy, path[2].dy, reason: 'ровно налево');
    expect(path[2].dx, path[3].dx);
    for (final p in path) {
      expect(p.dx % 13, closeTo(0, 0.01), reason: 'по сетке');
      expect(p.dy % 13, closeTo(0, 0.01));
    }
    await shot(t, 'stairs');
    // Точку поворота потянули — остальные на месте.
    await t.timedDragFrom(at(t, path[3]), at(t, path[3] - const Offset(0, 52)) - at(t, path[3]), const Duration(milliseconds: 300));
    await settle(t);
    s = (await saved(t)).single;
    expect(canvas(s)[3], path[3] - const Offset(0, 52));
    expect(canvas(s).take(3), path.take(3));
    path = canvas(s);
    // За ступени — едет вся.
    final mid = (path[1] + path[2]) / 2 + const Offset(0, 10);
    await t.timedDragFrom(at(t, mid), at(t, mid + const Offset(26, 26)) - at(t, mid), const Duration(milliseconds: 300));
    await settle(t);
    s = (await saved(t)).single;
    expect(canvas(s), [for (final p in path) p + const Offset(26, 26)]);
    await t.tap(find.byTooltip('Ширина: больше'));
    await settle(t);
    await t.tap(find.text('Подпись'));
    await settle(t);
    await t.tap(find.text('2 этаж'));
    await t.pump();
    await t.tap(find.text('Сохранить'));
    await settle(t);
    s = (await saved(t)).single;
    expect((s.caption, s.fixture!.w), ('2 этаж', 104));
    await t.tap(find.text('Повернуть'));
    await settle(t);
    expect((await saved(t)).single.fixture!.path, hasLength(4));
    await t.tap(find.text('Готово'));
    await settle(t);
    // Плавно: без «Ровно» лестница ложится, как провели.
    await t.tap(find.text('Ровно'));
    await settle(t);
    await draw(t, [for (var k = 0; k <= 12; k++) Offset(120 + 60 * math.sin(k / 12 * math.pi), 580 - k * 25)]);
    final soft = (await saved(t)).firstWhere((l) => l.caption.isEmpty);
    expect(soft.fixture!.path.length, inInclusiveRange(4, 20));
    await shot(t, 'stairs-soft');
    // Повели совсем чуть-чуть — лестницы нет, есть подсказка.
    await t.tap(find.text('Готово'));
    await settle(t);
    await draw(t, const [Offset(690, 100), Offset(735, 100)]);
    expect(await saved(t), hasLength(2));
    expect(find.textContaining('подлиннее'), findsOneWidget);
    // Винтовая — касанием.
    await t.tap(find.text('Винтовая'));
    await settle(t);
    await t.tapAt(at(t, const Offset(700, 110)));
    await settle(t);
    expect((await saved(t)).where((l) => l.fixture!.shape == 'spiral'), hasLength(1));
    expect(t.takeException(), isNull);
    await closeScreen(t);
  });

  testWidgets('стена удалена — «Вернуть» в панели и возвращает; сообщения — над панелью', (t) async {
    await open(t, scale: 1.3);
    await t.tap(find.text('Стены'));
    await settle(t);
    await shot(t, 'walls');
    await t.tapAt(at(t, const Offset(300, 52)));
    await settle(t);
    await t.tap(find.text('Удалить стену'));
    await settle(t);
    expect(find.text('Стена удалена'), findsOneWidget);
    expect(painter(t).walls, isEmpty);
    await t.tap(find.text('Вернуть'));
    await settle(t);
    expect(painter(t).walls, hasLength(1));
    final done = find.text('Готово');
    ScaffoldMessenger.of(t.element(done)).showSnackBar(const SnackBar(content: Text('проверка')));
    await t.pump();
    await t.pump(const Duration(seconds: 1));
    final bar = t.getRect(find.descendant(of: find.byType(SnackBar), matching: find.byType(Material)).first);
    expect(bar.bottom, lessThanOrEqualTo(t.getRect(done).top));
    await closeScreen(t);
  });

  for (final light in [false, true]) {
    testWidgets('все виды на одной схеме, ${light ? 'светлая' : 'тёмная'} тема', (t) async {
      AppColors.palette = light ? AppPalette.light : AppPalette.dark;
      addTearDown(() => AppColors.palette = AppPalette.dark);
      await t.pumpWidget(const SizedBox());
      HallLabel fx(String id, HallFixtureKind k, String shape, Offset p, {double angle = 0, bool mirror = false, String? text}) =>
          HallLabel(id: id, zone: '', text: text ?? k.title, at: p, fixture: HallFixture.fresh(k, shape).copyWith(angle: angle, mirror: mirror));
      const door = HallFixtureKind.door, stairs = HallFixtureKind.stairs;
      t.view.physicalSize = const Size(2000, 1500);
      t.view.devicePixelRatio = 2;
      addTearDown(t.view.reset);
      await t.pumpWidget(MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: AppTheme.current,
        home: Scaffold(
          body: HallPlanView(
            tables: [TableModel(id: 'a', name: '1', x: 0.12, y: 0.2, seats: 4)],
            walls: const [HallWall(id: 'w', zone: '', closed: true, points: [Offset(52, 52), Offset(910, 52), Offset(910, 676), Offset(52, 676)])],
            labels: [
              fx('1', door, 'single', const Offset(300, 676), angle: 0, text: 'Вход'),
              fx('2', door, 'double', const Offset(500, 676)),
              fx('3', door, 'slide', const Offset(700, 676)),
              fx('4', door, 'arch', const Offset(910, 300), angle: 90),
              HallLabel(id: '5', zone: '', text: 'Лестница', at: const Offset(330, 330), fixture: HallFixture.fresh(stairs, 'path').copyWith(w: 78, path: const [Offset(-60, 170), Offset(-60, 40), Offset(20, -40), Offset(20, -170)])),
              HallLabel(id: '6', zone: '', text: '2 этаж', at: const Offset(640, 220), fixture: HallFixture.fresh(stairs, 'path').copyWith(w: 78, path: const [Offset(-150, 130), Offset(-150, -90), Offset(60, -90), Offset(60, 60), Offset(150, 60)])),
              fx('7', stairs, 'spiral', const Offset(800, 460), text: 'Терраса'),
            ],
            tileBuilder: (x) => const SizedBox(width: 104, height: 104),
          ),
        ),
      ));
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 500)));
      await t.pump(const Duration(milliseconds: 300));
      expect(t.takeException(), isNull);
      await shot(t, light ? 'all-light' : 'all-dark');
      await closeScreen(t);
    });
  }
}
