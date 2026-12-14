import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/client/services/menu_translate.dart';
import 'package:hookah_pos/client/widgets/menu_lang_bar.dart';

void main() {
  test('перевод: найденная строка переводится, остальное — как есть', () {
    final t = MenuTranslate.instance;
    t.debugSet(lang: 'en', dict: {'Кола': 'Cola'});
    expect(t.tr('Кола'), 'Cola');
    expect(t.tr(' Кола '), 'Cola');
    expect(t.tr('Чай'), 'Чай');
    t.debugSet(lang: 'ru');
    expect(t.tr('Кола'), 'Кола');
  });

  for (final scale in [1.0, 1.6]) {
    testWidgets('переключатель языка компактный, шрифт ×$scale', (tester) async {
      tester.view.physicalSize = const Size(375 * 3, 300 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      MenuTranslate.instance.debugSet(lang: 'en', dict: const {});
      await tester.pumpWidget(MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(size: const Size(375, 300), textScaler: TextScaler.linear(scale)),
          child: Scaffold(body: Padding(padding: const EdgeInsets.all(16), child: MenuLangBar(translate: MenuTranslate.instance))),
        ),
      ));
      expect(tester.takeException(), isNull);
      expect(find.text('RU'), findsOneWidget);
      expect(find.text('中文'), findsOneWidget);
      // Не во всю ширину: три сегмента занимают меньше половины экрана телефона.
      final w = tester.getSize(find.byType(AnimatedContainer).first).width;
      expect(w, lessThan(120));
      expect(find.text('Перевод автоматический'), findsOneWidget);
    });
  }
}
