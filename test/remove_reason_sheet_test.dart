import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/widgets/void_item_dialog.dart';

void main() {
  for (final scale in [1.0, 1.6]) {
    testWidgets('причина удаления: одно нажатие, своя причина, отмена (шрифт ×$scale)', (tester) async {
      tester.view.physicalSize = const Size(375 * 3, 720 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      String? got = 'не выбрано';
      final line = OrderItem(menuItemId: 'm1', name: 'Том ям', price: 590, qty: 1);
      await tester.pumpWidget(MaterialApp(
        builder: (c, w) => MediaQuery(data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)), child: w!),
        home: Builder(builder: (c) => Scaffold(body: Center(child: ElevatedButton(
          onPressed: () async => got = await askRemoveReason(c, line),
          child: const Text('убрать'))))),
      ));
      await tester.tap(find.text('убрать'));
      await tester.pumpAndSettle();
      expect(find.text('Отказ гостя'), findsOneWidget);
      expect(find.text('Ошибка официанта'), findsOneWidget);
      await tester.tap(find.text('Ошибка официанта'));
      await tester.pumpAndSettle();
      expect(got, 'Ошибка официанта');

      await tester.tap(find.text('убрать'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Другое — написать причину'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'Пролили');
      await tester.tap(find.text('Убрать'));
      await tester.pumpAndSettle();
      expect(got, 'Пролили');

      await tester.tap(find.text('убрать'));
      await tester.pumpAndSettle();
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();
      expect(got, isNull, reason: 'закрыли — позицию не убираем');
      expect(tester.takeException(), isNull);
    });
  }
}
