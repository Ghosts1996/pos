import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/services/tips_service.dart';
import 'package:hookah_pos/widgets/closed_check_details.dart';
import 'package:hookah_pos/widgets/table_tips_card.dart';

// Просмотр закрытого чека (История чеков, SaaS) и чаевые гостя прямо в
// счёте стола: всё видно, ничего не вылезает за край при крупном шрифте.
// Настоящий шрифт Onest — тестовый квадратный даёт ложные «overflowed».
void main() {
  setUpAll(() async {
    final l = FontLoader('Onest');
    for (final w in ['Regular', 'Medium', 'SemiBold', 'Bold']) {
      l.addFont(Future.value(ByteData.sublistView(File('assets/fonts/Onest-$w.ttf').readAsBytesSync())));
    }
    await l.load();
  });

  SessionModel check() => SessionModel(
        id: 's1',
        tableId: 't4',
        tableName: 'Стол 4',
        employeeName: 'Константин',
        employeeId: 'e1',
        guests: 3,
        guestTag: 'День рождения',
        startTime: DateTime(2026, 12, 5, 19, 14),
        plannedEnd: DateTime(2026, 12, 5, 20, 44),
        closedAt: DateTime(2026, 12, 5, 21, 24),
        status: 'closed',
        discountPercent: 10,
        paymentCard: 1000,
        paymentCash: 593,
        tipsCard: 200,
        fiscalReceiptPrinted: true,
        orderItems: [
          OrderItem(menuItemId: 'a', name: 'Паста карбонара', price: 690, qty: 1, note: 'без перца', course: 2),
          OrderItem(menuItemId: 'b', name: 'Кола', price: 170, qty: 2, mods: const ['со льдом']),
          OrderItem(menuItemId: 'c', name: 'Светлое фильтрованное', price: 250, qty: 1),
          OrderItem(menuItemId: 'd', name: 'Чизкейк', price: 350, qty: 1),
        ],
      );

  test('длительность и гости — по-русски', () {
    expect(checkDurationText(const Duration(minutes: 130)), '2 ч 10 мин');
    expect(checkDurationText(const Duration(minutes: 45)), '45 мин');
    expect(guestsText(1), '1 гость');
    expect(guestsText(3), '3 гостя');
    expect(guestsText(11), '11 гостей');
  });

  testWidgets('гость с бонусной картой: имя, телефон, бонусы за чек', (t) async {
    expect([for (final n in [1.0, 3.0, 11.0, 145.0]) bonusCountText(n)], ['1 бонус', '3 бонуса', '11 бонусов', '145 бонусов']);
    await t.binding.setSurfaceSize(const Size(360, 1500));
    addTearDown(() => t.binding.setSurfaceSize(null));
    Future<void> show(CheckGuest g) => t.pumpWidget(MaterialApp(
          theme: ThemeData(fontFamily: 'Onest'),
          home: MediaQuery(
            data: const MediaQueryData(size: Size(360, 1500), textScaler: TextScaler.linear(1.6)),
            child: Scaffold(body: ClosedCheckDetails(key: ValueKey(g.name), session: check(), tips: const [], guest: g)),
          ),
        ));
    await show(const CheckGuest(name: 'Анна', phone: '79001112233', visits: 12, balance: 343, earned: 43, spent: 200));
    expect(find.text('Анна'), findsOneWidget);
    expect(find.text('+7 (900) 111-22-33'), findsOneWidget);
    expect(find.text('+43 бонуса'), findsOneWidget);
    expect(find.text('−200 бонусов'), findsOneWidget);
    expect(find.text('343 бонуса'), findsOneWidget);
    expect(find.text('с бонусной картой'), findsNothing);
    expect(t.takeException(), isNull);
    await show(const CheckGuest());
    expect(find.text('Имя не указано'), findsOneWidget);
    expect(find.text('0 бонусов'), findsOneWidget);
  });

  for (final scale in [1.0, 1.6]) {
    testWidgets('чек целиком, шрифт ×$scale', (t) async {
      await t.binding.setSurfaceSize(const Size(400, 900));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(MaterialApp(
        theme: ThemeData(fontFamily: 'Onest'),
        home: MediaQuery(
          data: MediaQueryData(size: const Size(400, 900), textScaler: TextScaler.linear(scale)),
          child: Scaffold(
            body: Padding(
              padding: const EdgeInsets.all(16),
              child: ClosedCheckDetails(
                session: check(),
                tips: [TipModel(id: 'x', amount: 200, employeeName: 'Анна', status: 'paid', createdAt: DateTime(2026, 12, 5))],
                actions: [FilledButton(onPressed: () {}, child: const Text('Оформить возврат'))],
              ),
            ),
          ),
        ),
      ));
      await t.pump();
      expect(t.takeException(), isNull);
      expect(find.text('Стол 4'), findsOneWidget);
      expect(find.text('Кассовый чек пробит'), findsOneWidget);
      expect(find.textContaining('Скидка 10'), findsOneWidget);
      expect(find.text('Оформить возврат'), findsOneWidget);
      await t.scrollUntilVisible(find.text('3 гостя'), 200, scrollable: find.byType(Scrollable).first);
      expect(find.text('2 ч 10 мин'), findsOneWidget);
      expect(find.textContaining('ЧАЕВЫЕ'), findsOneWidget);
      expect(t.takeException(), isNull);
    });

    testWidgets('чаевые гостя в счёте стола, шрифт ×$scale', (t) async {
      await t.binding.setSurfaceSize(const Size(360, 700));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final tips = [
        TipModel(id: '1', amount: 200, employeeName: 'Анна', comment: 'Спасибо за вечер', createdAt: DateTime(2026, 12, 5)),
        TipModel(id: '2', amount: 300, target: 'team', method: 'link', createdAt: DateTime(2026, 12, 5)),
      ];
      expect(tipsOnBill(tips), 200);
      await t.pumpWidget(MaterialApp(
        theme: ThemeData(fontFamily: 'Onest'),
        home: MediaQuery(
          data: MediaQueryData(size: const Size(360, 700), textScaler: TextScaler.linear(scale)),
          child: Scaffold(body: Padding(padding: const EdgeInsets.all(16), child: TableTipsCard(tips: tips))),
        ),
      ));
      await t.pump();
      expect(t.takeException(), isNull);
      expect(find.text('Чаевые от гостя'), findsOneWidget);
      expect(find.text('+ 200 ₽'), findsOneWidget);
      expect(find.text('Всей смене'), findsOneWidget);
      expect(find.textContaining('по ссылке'), findsOneWidget);
    });
  }
}
