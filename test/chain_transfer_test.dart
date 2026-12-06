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
}
