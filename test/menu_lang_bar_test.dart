import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart' hide Text;
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/client/i18n/guest_lang.dart';
import 'package:hookah_pos/client/i18n/tr_text.dart';
import 'package:hookah_pos/client/services/menu_translate.dart';
import 'package:hookah_pos/client/widgets/menu_lang_bar.dart';

Map<String, dynamic> _dict(String lang) =>
    (jsonDecode(File('assets/i18n/$lang.json').readAsStringSync()) as Map<String, dynamic>)['map'] as Map<String, dynamic>;

void main() {
  test('перевод меню: найденная строка переводится, остальное — как есть', () {
    final t = MenuTranslate.instance;
    t.debugSet(lang: 'en', dict: {'Кола': 'Cola'});
    expect(t.tr('Кола'), 'Cola');
    expect(t.tr(' Кола '), 'Cola');
    expect(t.tr('Чай'), 'Чай');
    t.debugSet(lang: 'ru');
    expect(t.tr('Кола'), 'Кола');
  });

  test('словари: 7 языков, у каждой строки столько же подстановок', () {
    final hole = RegExp(r'\{\d?\}');
    for (final lang in ['en', 'zh', 'es', 'de', 'tr', 'ar', 'os']) {
      final map = _dict(lang);
      expect(map.length, greaterThan(800), reason: lang);
      map.forEach((ru, out) {
        expect(hole.allMatches(out as String).length, hole.allMatches(ru).length, reason: '$lang: $ru');
        if (lang != 'os') expect(RegExp('[А-Яа-яЁё]').hasMatch(out), isFalse, reason: '$lang: $out');
      });
    }
  });

  test('шаблоны: числа, порядок подстановок, текст заведения не портится', () {
    final g = GuestLang.instance;
    g.compile(_dict('en'));
    // Обходим set(): язык ставим вручную (без rootBundle в тесте).
    // ignore: invalid_use_of_visible_for_testing_member
    g.debugCode = 'en';
    expect(g.tr('Меню'), 'Menu');
    expect(g.tr('  Меню  '), '  Menu  ');
    expect(g.tr('Заказ №17'), 'Order #17');
    // В английском переводе подстановки идут в другом порядке.
    expect(g.tr('До уровня «Серебро» осталось 10 000 ₽ — кешбэк вырастет до 5%'),
        '10 000 ₽ left until level “Silver” — cashback will grow to 5%');
    expect(g.tr('5 позиций'), '5 items');
    // «{} в {}» не трогает русский текст заведения.
    expect(g.tr('Облепиха согреет в любую погоду'), 'Облепиха согреет в любую погоду');
    g.debugCode = 'ru';
    expect(g.tr('Меню'), 'Меню');
  });

  for (final scale in [1.0, 1.6]) {
    testWidgets('кнопка «Язык» и список языков, шрифт ×$scale', (tester) async {
      tester.view.physicalSize = const Size(375 * 3, 760 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      GuestLang.instance.debugCode = 'ru';
      MenuTranslate.instance.debugSet(lang: 'ru', available: false);
      await tester.pumpWidget(MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(size: const Size(375, 760), textScaler: TextScaler.linear(scale)),
          child: GuestLangScope(
            child: Scaffold(body: Center(child: MenuLangBar(translate: MenuTranslate.instance))),
          ),
        ),
      ));
      expect(tester.takeException(), isNull);
      expect(find.text('Русский', findRichText: true), findsOneWidget);
      // Кнопка компактная, не во всю ширину.
      expect(tester.getSize(find.byKey(const ValueKey('lang-open'))).width, lessThan(300));
      await tester.tap(find.byKey(const ValueKey('lang-open')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      for (final l in GuestLang.langs) {
        expect(find.byKey(ValueKey('lang-${l.id}')), findsOneWidget);
      }
      expect(find.text('Ирон æвзаг', findRichText: true), findsOneWidget);
      expect(find.text('Español', findRichText: true), findsOneWidget);
    });
  }

  testWidgets('const Text перерисовывается при смене языка', (tester) async {
    final g = GuestLang.instance;
    g.compile(_dict('es'));
    g.debugCode = 'ru';
    await tester.pumpWidget(MaterialApp(home: GuestLangScope(child: const Scaffold(body: Text('Мой стол')))));
    expect(find.text('Мой стол'), findsOneWidget);
    g.debugCode = 'es';
    await tester.pump();
    expect(find.text('Mi mesa'), findsOneWidget);
    g.debugCode = 'ru';
    await tester.pump();
  });
}
