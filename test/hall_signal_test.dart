import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/models/reservation_model.dart';
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/utils/hall_layout.dart';
import 'package:hookah_pos/widgets/hall_panel.dart';
import 'package:hookah_pos/widgets/hall_table_art.dart';
import 'package:hookah_pos/widgets/table_tile.dart';

void main() {
  test('свет стола — самое срочное, что с ним происходит', () {
    expect(hallSignal(TableState.free), HallSignal.free);
    expect(hallSignal(TableState.occupied), HallSignal.busy);
    expect(hallSignal(TableState.reserved), HallSignal.reserved);
    expect(hallSignal(TableState.ending), HallSignal.ending);
    expect(hallSignal(TableState.overdue), HallSignal.overdue);
    expect(hallSignal(TableState.overdue, toServe: 2), HallSignal.ready, reason: 'блюдо остывает — раньше времени');
    expect(hallSignal(TableState.ending, toServe: 2, order: true), HallSignal.order);
    expect(hallSignal(TableState.occupied, toServe: 2, order: true, call: true), HallSignal.call);
    // Пять разных цветов: зал читается без подписей.
    final tones = {for (final s in HallSignal.values) if (HallArt.now.tone(s) != null) HallArt.now.tone(s)};
    expect(tones.length, 5);
  });

  testWidgets('карточка зала: новый заказ гостя наверху, подсказка по цветам открывается', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    TableModel t(String id) => TableModel(id: id, name: id, seats: 4, status: 'free', x: 0, y: 0);
    final all = [
      HallTableInfo(
          table: t('Стол 1'),
          state: TableState.reserved,
          reservation: ReservationModel(
              id: 'r', tableId: 'Стол 1', createdAt: DateTime.now(), guestName: '', phone: '', startTime: DateTime.now().add(const Duration(minutes: 20)), guestsCount: 2)),
      HallTableInfo(table: t('Стол 3'), state: TableState.free, order: true),
    ];
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.bottomCenter,
          child: HallPanel(
              info: null, all: all, now: DateTime.now(), photos: const {}, wide: false, onOpen: () {}, onMenu: () {}, onPay: () {}, onStart: () {}, onPick: (_) {}),
        ),
      ),
    ));
    expect(tester.getTopLeft(find.text('Стол 3: новый заказ от гостя')).dy, lessThan(tester.getTopLeft(find.textContaining('бронь')).dy));
    await tester.tap(find.byKey(const Key('hall-legend')));
    await tester.pumpAndSettle();
    expect(find.text('Что значит свет над столом'), findsOneWidget);
    expect(find.text('Блюдо готово, заберите'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('плитка говорит о новом заказе и готовом блюде', (tester) async {
    final t = TableModel(id: 'a', name: 'Стол 1', seats: 4, status: 'occupied', x: 0, y: 0, activeSessionIds: const ['s']);
    await tester.pumpWidget(MaterialApp(home: Center(child: TableTile(table: t, newOrder: true, toServe: 2))));
    expect(find.bySemanticsLabel(RegExp('новый заказ от гостя, готово к выдаче: 2')), findsOneWidget);
  }, skip: !kSaasMode);
}
