// Перенос брони и порядок разделов меню на сервере данных.
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 2))
library;

import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart' show Timestamp;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/close_screen.dart';
import 'support/harness_lock.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/theme/app_colors.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/models/reservation_model.dart';
import 'package:hookah_pos/screens/admin/category_order_screen.dart';
import 'package:hookah_pos/screens/employee/reservation_edit_screen.dart';
import 'package:hookah_pos/services/reservation_service.dart';
import 'package:hookah_pos/services/venue_service.dart';

class _TestAuth implements EngineAuth {
  @override
  String get uid => 'ownerA';
  @override
  Future<String?> token({bool force = false}) async => 'test:ownerA';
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
  var others = <String, Map<String, dynamic>>{};
  final n = DateTime.now();
  final day = DateTime(n.year, n.month, n.day + 3);
  DateTime at(int h) => DateTime(day.year, day.month, day.day, h);

  ReservationModel res(String id, DateTime t, String table, {int guests = 2}) => ReservationModel(
      id: id, clientUid: '', guestName: 'Анна', phone: '+79001112233', guestsCount: guests, tableId: table, tableName: table,
      startTime: t, status: ReservationStatus.confirmed, source: 'phone', createdAt: DateTime.now());

  Future<void> put(ReservationModel r) async {
    await AppScope.col('reservations').doc(r.id).set({...r.toMap(), 'guestConfirmed': true});
    await AppScope.col('reservationSlots').doc(r.id).set({
      'tableId': r.tableId, 'clientUid': '', 'active': true,
      'startTime': Timestamp.fromDate(r.startTime), 'endTime': Timestamp.fromDate(r.endTime),
    });
  }

  setUpAll(() async {
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('resch'), auth: _TestAuth());
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
    final l = FontLoader('Onest');
    for (final n in ['Regular', 'Medium', 'SemiBold', 'Bold']) {
      l.addFont(Future.value(ByteData.sublistView(File('assets/fonts/Onest-$n.ttf').readAsBytesSync())));
    }
    await l.load();
    await AppScope.doc('meta/venueProfile').set({'workingHours': {for (var i = 1; i <= 7; i++) '$i': '12:00-23:00'}});
    await VenueService.instance.load();
    // Только столы этого теста: чужие со стенда мешали бы подбору.
    others = {for (final d in (await AppScope.col('tables').get()).docs) d.id: d.data()};
    for (final id in others.keys) {
      await AppScope.col('tables').doc(id).delete();
    }
    await AppScope.col('tables').doc('r1').set({'name': 'r1', 'seats': 2, 'status': 'free'});
    await AppScope.col('tables').doc('r2').set({'name': 'r2', 'seats': 6, 'status': 'free'});
    await AppScope.col('tables').snapshots().first;
  });
  tearDownAll(() async {
    for (final e in others.entries) {
      await AppScope.col('tables').doc(e.key).set(e.value);
    }
    for (final id in ['r1', 'r2']) {
      await AppScope.col('tables').doc(id).delete();
    }
    engine.dispose();
  });

  late final service = ReservationService();
  Future<Map<String, dynamic>> doc(String id) async => (await AppScope.col('reservations').doc(id).get()).data()!;

  test('перенос брони: своя бронь не помеха, занято — другой стол, чужой выбор не подменяем', () async {
    await put(res('ra', at(18), 'r1'));
    await put(res('rb', at(20), 'r1'));
    // На полчаса позже — тот же стол, хотя прежняя бронь на нём ещё числится.
    var r = await service.change(res('ra', at(18).add(const Duration(minutes: 30)), 'r1'));
    expect(r.tableId, 'r1');
    expect((await doc('ra'))['guestConfirmed'], false, reason: 'о новом времени гостя спросят заново');
    // На 20:00 стол занят другой бронью — подобрали свободный.
    r = await service.change(res('ra', at(20), 'r1'));
    expect(r.tableId, 'r2');
    final slot = (await AppScope.col('reservationSlots').doc('ra').get()).data()!;
    expect((slot['tableId'], (slot['startTime'] as Timestamp).toDate()), ('r2', at(20)), reason: 'сетка занятости — на новое время');
    // Стол выбрал сотрудник, а он занят — отказ, а не тихая подмена.
    await expectLater(service.change(res('ra', at(20), 'r1')), throwsA(isA<ReservationTimeException>()));
    await expectLater(service.change(res('ra', at(9), 'r2')), throwsA(isA<ReservationTimeException>()), reason: 'закрыто');
    expect(((await doc('ra'))['startTime'] as Timestamp).toDate(), at(20), reason: 'неудачный перенос ничего не меняет');

    // Гостей стало больше: маленький стол меняем на большой, а если большой занят — остаёмся.
    await put(res('rc', at(14), 'r1'));
    expect((await service.change(res('rc', at(14), 'r1', guests: 5))).tableId, 'r2');
    await put(res('rd', at(14), 'r1'));
    r = await service.change(res('rd', at(14), 'r1', guests: 4));
    expect((r.tableId, r.guestsCount), ('r1', 4));
    await AppScope.col('reservations').doc('rd').update({'status': 'cancelled'});
    await expectLater(service.change(res('rd', at(15), 'r1')), throwsA(isA<ReservationTimeException>()));
  });

  for (final (scale, dark) in [(1.0, false), (1.6, true)]) {
    testWidgets('экраны «Бронь» и «Порядок разделов», шрифт ×$scale', (t) async {
      await t.binding.setSurfaceSize(const Size(360, 780));
      addTearDown(() => t.binding.setSurfaceSize(null));
      AppColors.palette = dark ? AppPalette.dark : AppPalette.light;
      addTearDown(() => AppColors.palette = AppPalette.dark);
      final dir = Platform.environment['SHOTS'] ?? '';
      Future<void> shot(String n) async {
        if (dir.isNotEmpty) await expectLater(find.byType(MaterialApp), matchesGoldenFile('$dir/res_${n}_$scale.png'));
      }

      Future<void> open(Widget home) => t.pumpWidget(MaterialApp(
            key: UniqueKey(),
            debugShowCheckedModeBanner: false,
            theme: AppTheme.current,
            builder: (c, child) => MediaQuery(data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)), child: child!),
            home: home,
          ));

      ReservationModel? asked;
      await open(ReservationEditScreen(
        reservation: res('x', at(18), 'r1'),
        pickTable: (_, __, ___) async => null,
        save: (r) async {
          asked = r;
          throw ReservationTimeException('В это время заведение закрыто.');
        },
      ));
      await t.pump(const Duration(milliseconds: 300));
      await t.tap(find.byKey(const Key('res-guests-plus')));
      await t.pump();
      await shot('edit');
      await t.tap(find.text('Сохранить'));
      await t.pump(const Duration(milliseconds: 300));
      expect(asked!.guestsCount, 3);
      await t.scrollUntilVisible(find.byKey(const Key('res-error')), 120, scrollable: find.byType(Scrollable).first);
      expect(find.text('В это время заведение закрыто.'), findsOneWidget);
      await closeScreen(t);

      final cats = [
        MenuCategory(id: 'oa', name: 'Супы', order: 0),
        MenuCategory(id: 'ob', name: 'Бар', order: 1),
        MenuCategory(id: 'obk', name: 'Светлое', order: 2, parentId: 'ob'),
        MenuCategory(id: 'oc', name: 'Десерты', order: 3),
      ];
      await t.runAsync(() async {
        for (final c in cats) {
          await AppScope.col('menuCategories').doc(c.id).set({'name': c.name, 'order': c.order, if (c.parentId.isNotEmpty) 'parentId': c.parentId});
        }
      });
      await open(CategoryOrderScreen(categories: cats));
      await t.pump(const Duration(milliseconds: 300));
      // «Десерты» — на самый верх.
      final h = await t.startGesture(t.getCenter(find.byKey(const Key('drag-oc'))));
      await t.pump(const Duration(milliseconds: 100));
      for (var i = 0; i < 12; i++) {
        await h.moveBy(const Offset(0, -20));
        await t.pump(const Duration(milliseconds: 30));
      }
      await h.up();
      await t.pump(const Duration(milliseconds: 500));
      await t.pump(const Duration(milliseconds: 500));
      await shot('order');
      await t.tap(find.text('Сохранить'));
      for (var i = 0; i < 60; i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
        await t.pump(const Duration(milliseconds: 40));
      }
      final got = (await t.runAsync(() => AppScope.col('menuCategories').get()))!.docs.where((d) => d.id.startsWith('o')).toList()
        ..sort((a, b) => (a.data()['order'] as num).compareTo(b.data()['order'] as num));
      expect([for (final d in got) d.id], ['oc', 'oa', 'ob', 'obk']);
      await closeScreen(t);
    });
  }
}
