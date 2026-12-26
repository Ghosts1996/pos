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
import 'package:hookah_pos/utils/hall_layout.dart';
import 'package:hookah_pos/utils/hall_room.dart';
import 'package:hookah_pos/widgets/hall_plan_view.dart';
import 'package:hookah_pos/widgets/hall_walls_painter.dart';
import 'package:hookah_pos/widgets/table_tile.dart';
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
    await t.tap(find.text('Петли'));
    await settle(t);
    d = (await saved(t)).single;
    expect((d.fixture!.mirror, d.fixture!.angle), (!before.mirror, 180));
    await t.tap(find.text('В другую сторону'));
    await settle(t);
    d = (await saved(t)).single;
    expect((d.fixture!.mirror, d.fixture!.angle), (before.mirror, 0), reason: 'наружу, петли у того же косяка');
    await t.tap(find.text('Двойная'));
    await settle(t);
    expect(find.text('Петли'), findsNothing);
    await t.tap(find.text('В другую сторону'));
    await settle(t);
    expect((await saved(t)).single.fixture!.angle, 180, reason: 'двойная тоже распахивается в другую сторону');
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

  // Видео 26.12.2026: лестницу рисовали кругами одним движением — касса закрылась.
  testWidgets('лестница кругами и на весь зал: ступеней в меру, кадры быстрые, касса жива', (t) async {
    await open(t);
    await t.tap(find.text('Стены'));
    await settle(t);
    await t.tap(find.text('Лестница'));
    await settle(t);
    for (final straight in [true, false]) {
      if (!straight) await t.tap(find.text('Ровно'));
      await settle(t, 2);
      final g = await t.startGesture(at(t, const Offset(560, 340)));
      final clock = Stopwatch()..start();
      var worst = 0;
      for (var i = 0; i < 1500; i++) {
        final a = i / 24;
        await g.moveTo(at(t, Offset(420 + 140 * math.cos(a) + i % 7, 340 + 110 * math.sin(a * 1.02))));
        if (i % 4 == 0) {
          final from = clock.elapsedMilliseconds;
          await t.pump(const Duration(milliseconds: 16));
          worst = math.max(worst, clock.elapsedMilliseconds - from);
        }
      }
      if (straight) await shot(t, 'circles');
      await g.up();
      await settle(t);
      final f = (await saved(t)).single.fixture!;
      expect(f.parts.where((p) => p.role == 'step').length, lessThan(111));
      var run = 0.0;
      for (var i = 0; i + 1 < f.path.length; i++) {
        run += (f.path[i + 1] - f.path[i]).distance;
      }
      expect(run, lessThan(900), reason: 'круг один: сама сквозь себя лестница не идёт');
      expect(worst, lessThan(250), reason: 'кадр $worst мс');
      expect(t.takeException(), isNull);
      await t.tap(find.text('Удалить'));
      await settle(t);
      expect(await saved(t), isEmpty);
    }
    await closeScreen(t);
    // Рисовали долго: последний ответ сервера приходит позже обычного.
    await closeScreen(t);
  });

  // 27.12.2026: «Вернуть» вставало на место «Готово», и из режима стен было не выйти.
  for (final (scale, size) in const [(1.0, Size(360, 800)), (1.6, Size(320, 640))]) {
    testWidgets('стена удалена — «Готово» на месте и закрывает режим, ×$scale на ${size.width.toInt()}', (t) async {
      await open(t, scale: scale, size: size);
      await t.tap(find.text('Стены'));
      await settle(t);
      await t.tapAt(at(t, const Offset(300, 52)));
      await settle(t);
      await t.tap(find.text('Удалить стену'));
      await settle(t);
      expect(find.text('Вернуть').hitTestable(), findsOneWidget);
      await shot(t, 'removed-$scale');
      await t.tap(find.text('Готово').hitTestable());
      await settle(t);
      expect(find.text('Готово'), findsNothing);
      expect(find.text('Вернуть'), findsNothing);
      expect(find.text('Стены'), findsOneWidget);
      expect(t.takeException(), isNull);
      await closeScreen(t);
    });
  }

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
    await shot(t, 'wall-removed');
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

    // Зал владельца: тамбур и лестница за проёмом пристроены отдельной стеной.
    testWidgets('тамбур с лестницей: пол есть и там, ${light ? 'светлая' : 'тёмная'} тема', (t) async {
      AppColors.palette = light ? AppPalette.light : AppPalette.dark;
      addTearDown(() => AppColors.palette = AppPalette.dark);
      Offset p(double x, double y) => Offset((x - 10) / 0.88 + 26, (y - 638) / 0.88 + 26);
      const door = HallFixtureKind.door;
      HallLabel fx(String id, HallFixture f, Offset at) => HallLabel(id: id, zone: '', text: f.kind.title, at: at, fixture: f);
      final walls = [
        HallWall(id: 'a', zone: '', closed: true, points: [p(10, 785), p(697, 785), p(697, 638), p(892, 638), p(892, 1128), p(352, 1128), p(352, 1348), p(10, 1348)]),
        HallWall(id: 'b', zone: '', points: [p(328, 711), p(623, 711), p(623, 785)]),
        HallWall(id: 'c', zone: '', points: [p(671, 1128), p(671, 1324), p(892, 1324), p(892, 1128)]),
        HallWall(id: 'd', zone: '', points: [p(10, 982), p(230, 982)]),
        HallWall(id: 'e', zone: '', points: [p(181, 1348), p(181, 1175)]),
      ];
      final labels = [
        fx('1', HallFixture.fresh(door, 'arch').copyWith(angle: 90), p(328, 748)),
        fx('2', HallFixture.fresh(door, 'single').copyWith(angle: 270, len: 64), p(500, 748)),
        fx('3', HallFixture.fresh(door, 'double').copyWith(angle: 180), p(560, 785)),
        fx('4', HallFixture.fresh(door, 'single'), p(780, 1128)),
        fx('5', HallFixture.fresh(HallFixtureKind.stairs, 'path').copyWith(w: 58, path: const [Offset(-70, 0), Offset(70, 0)]), p(404, 748)),
        HallLabel(id: '6', zone: '', text: 'Выход', at: p(560, 748)),
        HallLabel(id: '7', zone: '', text: 'WC', at: p(780, 1224)),
      ];
      TableModel table(String n, String shape, double x, double y, int seats, {int rot = 0}) {
        final probe = TableModel(id: n, name: n, x: 0, y: 0, seats: seats, shape: shape, rotation: rot);
        final s = hallTileSize(probe), at = p(x, y) - s.center(Offset.zero);
        return TableModel(id: n, name: n, seats: seats, shape: shape, rotation: rot, x: at.dx / (kHallBasis.width - s.width), y: at.dy / (kHallBasis.height - s.height), status: 'free');
      }

      final tables = [
        table('4', 'long', 132, 884, 6), table('5', 'square', 84, 1055, 2), table('3', 'square', 328, 1080, 2), table('бар', 'bar', 548, 1030, 3),
        table('6', 'long', 793, 760, 8, rot: 1), table('VIP 2', 'corner', 96, 1262, 4, rot: 3), table('VIP 1', 'corner', 268, 1262, 4),
      ];
      final spots = [for (final x in tables) if (hallTileOffset(x) case final o) Offset(o.left, o.top) & hallTileSize(x)];
      final floor = hallFloorPath(hallRoomContours(walls, spots, hallDoorLines(labels)), const [])!;
      for (final (x, y, what) in [(560.0, 735.0, 'тамбур'), (404.0, 735.0, 'лестница'), (780.0, 1230.0, 'WC'), (560.0, 900.0, 'зал')]) {
        expect(floor.contains(p(x, y)), isTrue, reason: what);
      }
      expect(floor.contains(p(500, 1250)), isFalse, reason: 'двор между VIP и WC — не помещение');
      // Без самой двери проём тоже закрывается мысленно.
      expect(hallFloorPath(hallRoomContours(walls, spots), const [])!.contains(p(560, 735)), isTrue);
      t.view.physicalSize = const Size(1080, 1000);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.pumpWidget(MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: AppTheme.current,
        home: Scaffold(
          body: HallPlanView(
            tables: tables,
            walls: walls,
            labels: labels,
            tileBuilder: (x) {
              // Как у владельца: за 4, 5 и VIP 2 сидят по одному, остальные пусты.
              final left = {'4': 16, '5': 27, 'VIP 2': 32}[x.name];
              return TableTile(
                table: left == null ? x : TableModel(id: x.id, name: x.name, x: x.x, y: x.y, seats: x.seats, shape: x.shape, rotation: x.rotation, status: 'occupied'),
                startTime: left == null ? null : DateTime.now().subtract(const Duration(minutes: 20)),
                plannedEnd: left == null ? null : DateTime.now().add(Duration(minutes: left, seconds: 27)),
                billTotal: left == null ? null : 1350,
                guests: 1,
              );
            },
          ),
        ),
      ));
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 500)));
      await t.pump(const Duration(milliseconds: 300));
      expect(t.takeException(), isNull);
      await shot(t, light ? 'lobby-light' : 'lobby-dark');
      await closeScreen(t);
    });
  }
}
