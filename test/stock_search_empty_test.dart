import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/widgets/list_search_field.dart';

// Поиск склада (23.12.2026): поле очищается крестиком, совпадения без
// регистра и «ё». Что поле видно и на пустом складе — inventory_screen.
void main() {
  testWidgets('поле поиска: ввод и крестик', (t) async {
    var q = '';
    await t.pumpWidget(MaterialApp(
        home: Scaffold(body: ListSearchField(hint: 'Найти продукт на складе', onChanged: (v) => q = v))));
    expect(find.text('Найти продукт на складе'), findsOneWidget);
    await t.enterText(find.byType(TextField), 'Сёмга');
    await t.pump();
    expect(q, 'Сёмга');
    expect(searchMatches(q, ['Семга слабосолёная']), isTrue);
    await t.tap(find.byTooltip('Очистить'));
    await t.pump();
    expect(q, '');
  });
}
