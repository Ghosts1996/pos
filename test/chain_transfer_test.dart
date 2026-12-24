import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/models/employee.dart';
import 'package:hookah_pos/screens/admin/chain_transfer_screen.dart';

// Перемещение в другую точку сети с кассы: список, количество, отправка.
void main() {
  testWidgets('перемещение: выбрать точку, вписать количество, отправить', (t) async {
    final sent = <Map<String, dynamic>>[];
    ChainTransferScreen.call = (path, body) async {
      if (body['action'] == 'points') return {'points': [{'id': 'b', 'name': 'Север'}]};
      if (body['action'] == 'stock') return {'items': [{'id': 'milk', 'name': 'Молоко', 'unit': 'l', 'quantity': 20}]};
      sent.add(body);
      return {'ok': true, 'total': 400, 'lines': []};
    };
    await t.pumpWidget(MaterialApp(home: ChainTransferScreen(employee: Employee.fromMap(const {'id': 'e1', 'name': 'Админ', 'role': 'admin'}))));
    await t.pumpAndSettle();
    expect(find.text('Молоко'), findsOneWidget);
    expect(find.text('Север'), findsOneWidget);
    await t.enterText(find.byKey(const ValueKey('ct-q-milk')), '5,5');
    await t.pump();
    await t.tap(find.byKey(const ValueKey('ct-send')));
    await t.pumpAndSettle();
    expect(sent.single['to'], 'b');
    expect((sent.single['lines'] as List).single, {'itemId': 'milk', 'qty': 5.5});
    expect(find.textContaining('Перемещено 1 поз.'), findsOneWidget);
  });

  testWidgets('вписали количество и ищут следующий продукт — вписанное видно', (t) async {
    ChainTransferScreen.call = (path, body) async {
      if (body['action'] == 'points') return {'points': [{'id': 'b', 'name': 'Север'}]};
      return {'items': [
        for (var i = 0; i < 40; i++) {'id': 'p$i', 'name': i == 0 ? 'Молоко' : 'Сироп $i', 'unit': 'l', 'quantity': 20},
      ]};
    };
    await t.pumpWidget(MaterialApp(home: ChainTransferScreen(employee: Employee.fromMap(const {'id': 'e1', 'name': 'Админ', 'role': 'admin'}))));
    await t.pumpAndSettle();
    await t.enterText(find.byKey(const ValueKey('ct-q-p0')), '2,5');
    await t.enterText(find.widgetWithIcon(TextField, Icons.search), 'сироп 3');
    await t.pumpAndSettle();
    expect(find.text('Молоко'), findsNothing);
    await t.enterText(find.widgetWithIcon(TextField, Icons.search), '');
    await t.pumpAndSettle();
    expect(find.text('2,5'), findsOneWidget, reason: 'после поиска');
    await t.drag(find.byType(ListView), const Offset(0, -2500));
    await t.pumpAndSettle();
    await t.drag(find.byType(ListView), const Offset(0, 2500));
    await t.pumpAndSettle();
    expect(find.text('2,5'), findsOneWidget, reason: 'после прокрутки');
    expect(find.text('Переместить 1 поз.'), findsOneWidget);
  });

  testWidgets('ответ потерялся — повтор уходит с тем же номером, новое перемещение — с новым', (t) async {
    final ids = <String>[];
    var fail = true;
    ChainTransferScreen.call = (path, body) async {
      if (body['action'] == 'points') return {'points': [{'id': 'b', 'name': 'Север'}]};
      if (body['action'] == 'stock') return {'items': [{'id': 'milk', 'name': 'Молоко', 'unit': 'l', 'quantity': 20}]};
      ids.add('${body['opId']}');
      if (fail) throw Exception('Нет связи с сервером');
      return {'ok': true, 'total': 400, 'lines': []};
    };
    await t.pumpWidget(MaterialApp(home: ChainTransferScreen(employee: Employee.fromMap(const {'id': 'e1', 'name': 'Админ', 'role': 'admin'}))));
    await t.pumpAndSettle();
    Future<void> send(String qty) async {
      await t.enterText(find.byKey(const ValueKey('ct-q-milk')), qty);
      await t.pump();
      await t.tap(find.byKey(const ValueKey('ct-send')));
      await t.pumpAndSettle();
    }

    await send('5');
    expect(find.textContaining('Нет связи'), findsOneWidget);
    fail = false;
    await send('5');
    expect(ids[0], matches(RegExp(r'^[a-z0-9]{20}$')));
    expect(ids[1], ids[0], reason: 'то же самое ещё раз — тот же номер');
    await send('5');
    expect(ids[2], isNot(ids[1]), reason: 'прошлое прошло — это уже новое перемещение');
    fail = true;
    await send('7');
    await send('8');
    expect(ids[4], isNot(ids[3]), reason: 'поменяли количество — другое перемещение');
  });
}
