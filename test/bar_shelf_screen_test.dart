import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/screens/employee/bar_shelf_screen.dart';
import 'package:hookah_pos/services/bar/bar_shelf.dart';
import 'package:hookah_pos/services/bar/cocktails.dart';
import 'package:hookah_pos/services/bar/wine_pairing.dart';

// Экран «Барная полка» на телефоне: три вкладки, карточка рецепта,
// вино к столу — ничего не вылезает за край при обычном и крупном шрифте.
// Настоящий шрифт Onest — тестовый квадратный даёт ложные «overflowed».
void main() {
  setUpAll(() async {
    final l = FontLoader('Onest');
    for (final w in ['Regular', 'Medium', 'SemiBold', 'Bold']) {
      l.addFont(Future.value(ByteData.sublistView(File('assets/fonts/Onest-$w.ttf').readAsBytesSync())));
    }
    await l.load();
  });

  BarItem b(String kind, String name, {bool inStock = true, bool homemade = false}) =>
      BarItem(id: BarShelf.idOf(kind, name), name: name, kind: kind, inStock: inStock, homemade: homemade);

  final shelf = [
    b('gin', 'Beefeater London Dry'),
    b('vodka', 'Царская Оригинальная'),
    b('rum_white', 'Bacardi Carta Blanca'),
    b('tequila', 'Olmeca Blanco', inStock: false),
    b('vermouth_sweet', 'Martini Rosso'),
    b('campari', 'Campari'),
    b('tonic', 'Schweppes Indian Tonic'),
    b('wine_red_full', 'Каберне Совиньон Кубань'),
    b('wine_white_crisp', 'Рислинг Абрау'),
    b('other', 'Кордиал из облепихи с очень длинным названием для проверки переноса', homemade: true),
  ];

  final checks = [
    SessionModel(
      id: 's1',
      tableId: 't4',
      tableName: 'Стол 4',
      employeeName: 'Анна',
      startTime: DateTime(2026, 12, 18, 19),
      plannedEnd: DateTime(2026, 12, 18, 21),
      orderItems: [
        OrderItem(menuItemId: 'a', name: 'Стейк рибай', price: 1900, qty: 1),
        OrderItem(menuItemId: 'b', name: 'Дорадо на гриле', price: 1200, qty: 1),
      ],
    ),
  ];

  Finder list(String k) => find.descendant(of: find.byKey(Key(k)), matching: find.byType(Scrollable)).first;

  Widget app(double scale, {int tab = 0}) => MaterialApp(
        theme: ThemeData(fontFamily: 'Onest'),
        home: MediaQuery(
          data: MediaQueryData(size: const Size(360, 760), textScaler: TextScaler.linear(scale)),
          child: BarShelfScreen(debugShelf: shelf, debugChecks: checks, initialTab: tab),
        ),
      );

  for (final scale in [1.0, 1.6]) {
    testWidgets('полка, шрифт ×$scale', (t) async {
      await t.binding.setSurfaceSize(const Size(360, 760));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(app(scale));
      await t.pumpAndSettle();
      expect(find.text('Снять полку'), findsOneWidget);
      await t.scrollUntilVisible(find.text('Beefeater London Dry'), 200, scrollable: list('bar-list-shelf'));
      await t.scrollUntilVisible(find.textContaining('Кордиал из облепихи'), 300, scrollable: list('bar-list-shelf'));
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
    });

    testWidgets('коктейли и карточка рецепта, шрифт ×$scale', (t) async {
      await t.binding.setSurfaceSize(const Size(360, 760));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(app(scale, tab: 1));
      await t.pumpAndSettle();
      expect(find.textContaining('Можно приготовить'), findsOneWidget);
      // Негрони: джин, кампари, красный вермут — всё на полке.
      await t.enterText(find.byKey(const Key('bar-wish')), 'Негрони');
      await t.pumpAndSettle();
      final negroni = kCocktails.firstWhere((c) => c.en == 'Negroni');
      expect(find.text(negroni.name), findsWidgets);
      final card = find.descendant(of: find.byType(InkWell), matching: find.text(negroni.name));
      await t.scrollUntilVisible(card, 200, scrollable: list('bar-list-cocktails'));
      await t.tap(card.first);
      await t.pumpAndSettle();
      expect(find.text('СОСТАВ'), findsOneWidget);
      final sheet = find.descendant(of: find.byType(CocktailSheet), matching: find.byType(Scrollable));
      await t.scrollUntilVisible(find.text('КАК ПРЕДЛОЖИТЬ ГОСТЮ'), 200, scrollable: sheet.first);
      expect(t.takeException(), isNull);
    });

    testWidgets('вино к столу, шрифт ×$scale', (t) async {
      await t.binding.setSurfaceSize(const Size(360, 760));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(app(scale, tab: 2));
      await t.pumpAndSettle();
      await t.tap(find.text('Стол 4'));
      await t.pumpAndSettle();
      await t.scrollUntilVisible(find.text('ОДНО ВИНО НА ВЕСЬ СТОЛ'), 200, scrollable: list('bar-list-wine'));
      // Стейк и рыба: одна из бутылок полки — на весь стол.
      expect(
        find.textContaining('Каберне Совиньон Кубань').evaluate().isNotEmpty ||
            find.textContaining('Рислинг Абрау').evaluate().isNotEmpty,
        isTrue,
      );
      final fish = kDishKinds.firstWhere((d) => d.id == 'fish');
      await t.scrollUntilVisible(find.text('«${fish.pitch}»'), 300, scrollable: list('bar-list-wine'));
      expect(t.takeException(), isNull);
    });
  }
}
