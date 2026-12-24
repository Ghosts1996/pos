import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/models/client_models.dart';
import 'package:hookah_pos/models/inventory_models.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/models/venue_models.dart';
import 'package:hookah_pos/services/ai/guest_brain.dart';
import 'package:hookah_pos/services/ai/venue_facts.dart';

SessionModel _s(DateTime at, Map<String, (double, int)> items,
        {String who = 'Анна', bool training = false, bool refunded = false, double comp = 0, double pct = 0, bool free = false}) {
  final lines = [for (final e in items.entries) OrderItem(menuItemId: e.key, name: 'Блюдо ${e.key}', price: e.value.$1, qty: e.value.$2)];
  final total = lines.fold(0.0, (a, i) => a + i.total) * (1 - pct / 100);
  return SessionModel(
    id: '$at', tableId: 't', tableName: '1', employeeName: who, startTime: at.subtract(const Duration(hours: 1)), plannedEnd: at,
    orderItems: lines, status: 'closed', closedAt: at, paymentCard: free ? 0 : total - comp, paymentComp: comp, training: training,
    refunded: refunded, discountPercent: pct, closedWithoutPayment: free,
  );
}

void main() {
  final from = DateTime(2026, 12, 14), to = DateTime(2026, 12, 21); // пн…вс

  test('продажи: рост и падение посчитаны, учебные чеки и угощения — не выручка', () {
    final t = VenueFacts.sales(
      from: from, to: to, alias: (n) => 'Сотрудник №${n == 'Анна' ? 1 : 2}',
      now: [
        _s(DateTime(2026, 12, 18, 21), {'a': (500, 4)}),
        _s(DateTime(2026, 12, 19, 1), {'b': (100, 2)}, who: 'Олег', comp: 200),
        _s(DateTime(2026, 12, 18, 20), {'a': (500, 9)}, training: true),
        _s(DateTime(2026, 12, 18, 19), {'a': (500, 1)}, refunded: true),
      ],
      before: [_s(DateTime(2026, 12, 11, 21), {'a': (500, 1), 'c': (300, 5)})],
    );
    expect(t, contains('Выручка 2 000 (как раньше)'));
    expect(t, contains('чеков 2 (+100%)'));
    expect(t, contains('За счёт заведения 200'));
    expect(t, contains('Возвраты: 1 на 500'));
    expect(t, contains('Выросли: Блюдо a 1→4 шт (+1 500)'));
    expect(t, contains('Просели: Блюдо c 5→0 шт (−1 500)'));
    expect(t, contains('пт 2 000'));
    expect(t, isNot(contains('сб')), reason: 'час ночи субботы — ещё пятничный вечер');
    expect(t, isNot(contains('Анна')), reason: 'имена в ИИ не уходят');
  });

  test('прошлого периода нет — о росте говорить нельзя, и это сказано', () {
    final t = VenueFacts.sales(from: from, to: to, now: [_s(DateTime(2026, 12, 18, 21), {'a': (500, 1)})], before: const []);
    expect(t, contains('данных нет, о росте и падении судить нельзя'));
    expect(t, isNot(contains('%')));
    expect(t, isNot(contains('Выросли')));
  });

  test('матрица меню: группы, себестоимость, залежалое', () {
    MenuItem m(String id, double price, {String? p, bool on = true}) =>
        MenuItem(id: id, categoryId: '', name: 'Блюдо $id', price: price, available: on, inventoryItemId: p ?? '', weight: p == null ? 0 : 1, weightUnit: InventoryUnit.pcs);
    final stock = {
      'p': InventoryItem(id: 'p', name: 'Дёшево', category: '', unit: InventoryUnit.pcs, costPrice: 100),
      'q': InventoryItem(id: 'q', name: 'Дорого', category: '', unit: InventoryUnit.pcs, costPrice: 450),
    };
    final t = VenueFacts.menu(
      days: 28, stock: stock,
      menu: [m('star', 600, p: 'p'), m('horse', 500, p: 'q'), m('riddle', 900, p: 'p'), m('idle', 300, p: 'p'), m('unknown', 200), m('off', 300, p: 'p', on: false), m('inside', 300, p: 'p'),
        MenuItem(id: 'combo', categoryId: '', name: 'Обед', price: 400, available: false, modifierGroups: [ModifierGroup(name: 'Первое', options: [ModifierOption(name: 'Борщ', menuItemId: 'inside')])])],
      now: [_s(DateTime(2026, 12, 18), {'star': (600, 50), 'horse': (500, 40), 'riddle': (900, 3), 'unknown': (200, 5)})],
    );
    expect(t, contains('ЗВЁЗДЫ — берут часто, прибыль высокая (1): Блюдо star 600, 50 шт, 500, 17%'));
    expect(t, contains('ЛОШАДКИ — берут часто, прибыль ниже средней (1): Блюдо horse 500, 40 шт, 50, 90%'));
    expect(t, contains('ЗАГАДКИ — берут редко, прибыль высокая (1): Блюдо riddle'));
    expect(t, contains('Ни разу не продали (1): Блюдо idle'));
    expect(t, contains('Нет себестоимости (1), прибыль неизвестна: Блюдо unknown 5 шт'));
  });

  test('загрузка: в среднем за день недели, ночь — к вечеру', () {
    final t = VenueFacts.load(from: DateTime(2026, 12, 7), to: to, list: [
      _s(DateTime(2026, 12, 11, 21, 30), {'a': (500, 1)}),
      _s(DateTime(2026, 12, 18, 21, 30), {'a': (500, 1)}),
      _s(DateTime(2026, 12, 19, 2), {'a': (500, 1)}),
    ]);
    expect(t, contains('пт — 18–21: 1,0, 0–3: 0,5; выручка 750'));
    expect(t, isNot(contains('сб')));
  });

  test('контроль: повод посмотреть, а не весь список', () {
    final d = DateTime(2026, 12, 18, 21);
    final t = VenueFacts.control([_s(d, {'a': (500, 2)}, free: true), _s(d, {'a': (500, 1)}, pct: 20), _s(d, {'a': (500, 1)}), _s(d, {'a': (9, 1)}, free: true, training: true)], (n) => 'Сотрудник №1');
    expect(t, 'Закрыты без оплаты (1): Сотрудник №1: 1 000\nСкидка от 15% (1): Сотрудник №1: 20% с 500');
    expect(VenueFacts.control([_s(d, {'a': (500, 1)})], (n) => n), 'Подозрительных чеков за период нет.');
  });

  group('меню под вопрос', () {
    final menu = <(MenuItem, String)>[
      for (var i = 0; i < 120; i++)
        (MenuItem(id: '$i', categoryId: '', name: 'Позиция номер $i', price: 300 + i.toDouble(), description: 'Мука, масло, соль, перец, зелень и секретный соус $i', popularRank: i < 3 ? i + 1 : 0), 'Раздел ${i ~/ 12}'),
      (MenuItem(id: 's', categoryId: '', name: 'Паста карбонара', price: 590, description: 'Сливки, бекон, яйцо'), 'Горячее'),
      (MenuItem(id: 'k', categoryId: '', name: 'Кальян классический', price: 1200, tobacco: true), 'Кальяны'),
      (MenuItem(id: 'off', categoryId: '', name: 'Устрицы', price: 990, available: false), 'Горячее'),
    ];

    test('состав — у того, о чём спросили; токенов в разы меньше', () {
      final all = VenueFacts.menuFor('что угодно', menu, full: 999), t = VenueFacts.menuFor('А что в карбонаре? Есть сливки?', menu);
      expect(t, contains('Паста карбонара — 590. Состав: Сливки, бекон, яйцо'));
      expect(t, contains('Позиция номер 77 377'), reason: 'названия и цены — у всех');
      expect(t, isNot(contains('соус 77')));
      expect(t.length, lessThan(all.length * 0.45));
    });
    test('табак — только если спросили, стоп-лист — никогда', () {
      expect(VenueFacts.menuFor('что посоветуете поесть', menu), isNot(contains('Кальян')));
      expect(VenueFacts.menuFor('сколько стоит кальян', menu), contains('Кальян классический — 1 200'));
      expect(VenueFacts.menuFor('устрицы есть?', menu), isNot(contains('Устрицы')));
    });
    test('маленькое меню — целиком', () {
      expect(VenueFacts.menuFor('привет', menu.sublist(0, 10)), contains('секретный соус 9'));
    });
  });

  group('гостю без ИИ', () {
    const venue = VenueProfile(
      name: 'Веранда', address: 'Невский, 28', phone: '+7 900 000-00-00',
      workingHours: {1: '12:00–00:00', 2: '12:00–00:00', 3: '12:00–00:00', 4: '12:00–00:00', 5: '12:00–02:00', 6: '12:00–02:00', 7: ''},
      faq: [VenueFaq('Есть ли у вас парковка?', 'Да, во дворе, 10 мест.'), VenueFaq('Какой пароль от Wi-Fi?', 'veranda2026')],
    );
    Future<String?> ask(String q, {ClientProfile? p}) =>
        GuestBrain.answer(q, venue: venue, profile: () async => p, at: DateTime(2026, 12, 24, 15));

    test('адрес, часы, телефон, вопросы заведения', () async {
      for (final q in ['Какой у вас адрес?', 'Где вы находитесь', 'как к вам добраться']) {
        expect(await ask(q), contains('Невский, 28'), reason: q);
      }
      for (final q in ['До скольки вы работаете сегодня?', 'часы работы', 'вы сейчас открыты?']) {
        expect(await ask(q), contains('Сегодня работаем: 12:00–00:00'), reason: q);
      }
      expect(await ask('часы работы'), contains('во вторник'));
      expect(await ask('ваш телефон'), contains('+7 900'));
      expect(await ask('а парковка у вас есть?'), 'Да, во дворе, 10 мест.');
      expect(await ask('пароль от wi-fi'), 'veranda2026');
    });
    test('не уверены — отвечает ИИ', () async {
      for (final q in [
        'Что у вас популярное?', 'Мы вчетвером, что взять?', 'Есть свободный стол на вечер?', 'Привезёте на адрес Садовая 5?',
        'до скольки кухня принимает заказы в пятницу если нас десять человек', 'есть веранда?', 'что из напитков есть без сахара', 'Сколько стоит паста?',
      ]) {
        expect(await ask(q), isNull, reason: q);
      }
    });
    test('бонусы: баланс — из профиля, правила — из уровней заведения', () async {
      expect(await ask('сколько у меня бонусов?'), isNull, reason: 'профиля нет — не выдумываем');
      expect(await ask('Как работают бонусы?'), contains('Бронза: с 0 ₽ — 3%'));
    });
  });
}
