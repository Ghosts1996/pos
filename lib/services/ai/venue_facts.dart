import '../../models/inventory_models.dart';
import '../../models/menu_models.dart';
import '../../models/session_model.dart';
import '../../utils/promo_policy.dart';
import '../../utils/service_charge.dart';
import '../../utils/table_deposit.dart';

/// Готовые факты для ИИ (SaaS): цифры считает касса, ИИ делает выводы.
///
/// Так ответ точнее — модель не складывает чеки в уме и не выдумывает «рост»
/// без прошлого периода, — и дешевле: вместо сырых списков уходит одна
/// страница. Без имён гостей; сотрудники — под номерами ([alias]).
class VenueFacts {
  VenueFacts._();

  static const _days = ['пн', 'вт', 'ср', 'чт', 'пт', 'сб', 'вс'];

  static String n(num v) => '${v < 0 && v.round() != 0 ? '−' : ''}'
      '${v.round().abs().toString().replaceAllMapped(RegExp(r'\B(?=(\d{3})+(?!\d))'), (_) => ' ')}';

  /// «+12%»; прошлого нет — пусто.
  static String delta(num now, num before) {
    if (before <= 0) return '';
    final p = ((now - before) / before * 100).round();
    return p == 0 ? ' (как раньше)' : ' (${p > 0 ? '+' : '−'}${p.abs()}%)';
  }

  static bool _ok(SessionModel s) => s.status == 'closed' && !s.refunded && !s.training;

  /// Деньги гостей: «за счёт заведения» — не выручка.
  static double paid(SessionModel s) => s.paymentTotal - s.paymentComp;

  static Iterable<OrderItem> _dishes(SessionModel s) =>
      s.orderItems.where((i) => i.menuItemId.isNotEmpty && !ServiceCharge.isLine(i) && !TableDeposit.isLine(i));

  static ({double revenue, int checks, int items, int guests, double comp, double discount, int discounted}) _sum(List<SessionModel> list) {
    var r = 0.0, comp = 0.0, disc = 0.0;
    var items = 0, guests = 0, discounted = 0;
    for (final s in list) {
      r += paid(s);
      comp += s.paymentComp;
      guests += s.guests;
      if (s.discountPercent > 0) {
        discounted++;
        disc += s.orderTotal - s.totalWithDiscount;
      }
      for (final i in _dishes(s)) {
        items += i.qty;
      }
    }
    return (revenue: r, checks: list.length, items: items, guests: guests, comp: comp, discount: disc, discounted: discounted);
  }

  static Map<String, (String, int, double)> _byItem(List<SessionModel> list) {
    final out = <String, (String, int, double)>{};
    for (final s in list) {
      for (final i in _dishes(s)) {
        final p = out[i.menuItemId];
        out[i.menuItemId] = (i.name, (p?.$2 ?? 0) + i.qty, (p?.$3 ?? 0) + i.total);
      }
    }
    return out;
  }

  /// Ночь после полуночи — ещё вчерашний вечер.
  static DateTime _business(DateTime t) => t.hour < 6 ? t.subtract(const Duration(hours: 6)) : t;

  static Map<int, int> _calendar(DateTime from, DateTime to) {
    final out = <int, int>{};
    var d = DateTime(from.year, from.month, from.day);
    for (var k = 0; k < 400 && d.isBefore(to); k++) {
      out[d.weekday] = (out[d.weekday] ?? 0) + 1;
      d = DateTime(d.year, d.month, d.day + 1);
    }
    return out;
  }

  /// Продажи против такого же прошлого отрезка.
  static String sales({
    required List<SessionModel> now,
    required List<SessionModel> before,
    required DateTime from,
    required DateTime to,
    String Function(String name)? alias,
  }) {
    final a = now.where(_ok).toList(), b = before.where(_ok).toList();
    if (a.isEmpty) return 'Закрытых чеков за период нет.';
    final x = _sum(a), y = _sum(b);
    final days = (to.difference(from).inHours / 24).clamp(1, 400);
    final avg = x.revenue / x.checks, avgB = y.checks == 0 ? 0.0 : y.revenue / y.checks;
    final per = x.items / x.checks, perB = y.checks == 0 ? 0.0 : y.items / y.checks;
    String f1(double v) => v.toStringAsFixed(1).replaceAll('.', ',');

    final b1 = StringBuffer()
      ..writeln('Суммы в рублях. В скобках — против такого же прошлого отрезка${b.isEmpty ? ' (по нему данных нет, о росте и падении судить нельзя)' : ''}.')
      ..writeln('Выручка ${n(x.revenue)}${delta(x.revenue, y.revenue)}, в день ${n(x.revenue / days)}; чеков ${x.checks}${delta(x.checks, y.checks)}; '
          'средний чек ${n(avg)}${delta(avg, avgB)}; позиций в чеке ${f1(per)}${delta(per, perB)}');
    if (x.comp > 0 || y.comp > 0) b1.writeln('За счёт заведения ${n(x.comp)}${delta(x.comp, y.comp)}');
    if (x.discounted > 0) b1.writeln('Скидки: ${x.discounted} чеков на ${n(x.discount)}${delta(x.discount, y.discount)}');
    final refunds = now.where((s) => s.refunded && !s.training).toList();
    if (refunds.isNotEmpty) b1.writeln('Возвраты: ${refunds.length} на ${n(refunds.fold<double>(0, (s, e) => s + e.paymentTotal))}');

    String type(SessionModel s) => s.orderType == 'delivery' ? 'доставка' : s.orderType == 'takeaway' ? 'с собой' : 'в зале';
    final types = <String, (int, double)>{}, typesB = <String, double>{};
    for (final s in a) {
      final p = types[type(s)] ?? (0, 0.0);
      types[type(s)] = (p.$1 + 1, p.$2 + paid(s));
    }
    for (final s in b) {
      typesB[type(s)] = (typesB[type(s)] ?? 0) + paid(s);
    }
    if (types.length > 1) {
      b1.writeln('Каналы: ${types.entries.map((e) => '${e.key} ${n(e.value.$2)}${delta(e.value.$2, typesB[e.key] ?? 0)}').join('; ')}');
    }

    final cal = _calendar(from, to);
    if (cal.length > 1) {
      final wd = <int, double>{};
      for (final s in a) {
        final d = _business(s.closedAt ?? s.startTime).weekday;
        wd[d] = (wd[d] ?? 0) + paid(s);
      }
      b1.writeln('Средний день: ${[
        for (var d = 1; d <= 7; d++)
          if ((cal[d] ?? 0) > 0 && wd[d] != null) '${_days[d - 1]} ${n(wd[d]! / cal[d]!)}',
      ].join(', ')}');
    }

    final ia = _byItem(a), ib = _byItem(b);
    final top = ia.values.toList()..sort((p, q) => q.$3.compareTo(p.$3));
    b1.writeln('Больше всего денег: ${top.take(10).map((e) => '${e.$1} ${e.$2} шт/${n(e.$3)}').join('; ')}');
    if (b.isNotEmpty) {
      final moves = <(String, double, int, int)>[
        for (final id in {...ia.keys, ...ib.keys})
          ((ia[id] ?? ib[id])!.$1, (ia[id]?.$3 ?? 0) - (ib[id]?.$3 ?? 0), ib[id]?.$2 ?? 0, ia[id]?.$2 ?? 0),
      ]..sort((p, q) => q.$2.compareTo(p.$2));
      // Мелочь не показываем: шум, на котором модель строит теории.
      final floor = x.revenue * 0.005;
      String row((String, double, int, int) m) => '${m.$1} ${m.$3}→${m.$4} шт (${m.$2 > 0 ? '+' : '−'}${n(m.$2.abs())})';
      final up = moves.where((m) => m.$2 > floor).take(7), down = moves.reversed.where((m) => m.$2 < -floor).take(7);
      if (up.isNotEmpty) b1.writeln('Выросли: ${up.map(row).join('; ')}');
      if (down.isNotEmpty) b1.writeln('Просели: ${down.map(row).join('; ')}');
    }

    if (alias != null) {
      final staff = <String, (int, double, int)>{};
      for (final s in a) {
        final who = alias(s.employeeName);
        final p = staff[who] ?? (0, 0.0, 0);
        staff[who] = (p.$1 + 1, p.$2 + paid(s), p.$3 + _dishes(s).fold<int>(0, (q, i) => q + i.qty));
      }
      final list = staff.entries.toList()..sort((p, q) => q.value.$2.compareTo(p.value.$2));
      b1.writeln('Сотрудники (чеков/выручка/средний чек/позиций в чеке): ${list.take(12).map((e) {
        final v = e.value;
        return '${e.key} ${v.$1}/${n(v.$2)}/${n(v.$2 / v.$1)}/${f1(v.$3 / v.$1)}';
      }).join('; ')}');
    }
    return b1.toString().trimRight();
  }

  /// Матрица меню: популярность × прибыль с порции. Группы считает касса.
  static String menu({
    required List<SessionModel> now,
    required List<MenuItem> menu,
    required Map<String, InventoryItem> stock,
    required int days,
  }) {
    final sold = _byItem(now.where(_ok).toList());
    final rows = <(MenuItem, int, double, double)>[]; // блюдо, шт, прибыль с порции, фудкост %
    final noCost = <String>[], idle = <String>[];
    // Блюдо из комбо продаётся внутри комбо — отдельной строкой его в чеке нет.
    final inCombo = {for (final m in menu) for (final g in m.modifierGroups) for (final o in g.options) if (o.menuItemId.isNotEmpty) o.menuItemId};
    for (final m in menu) {
      if (m.price <= 0 || m.byWeight || m.hourly) continue;
      final q = sold[m.id]?.$2 ?? 0;
      if (q == 0) {
        if (m.available && !inCombo.contains(m.id)) idle.add(m.name);
        continue;
      }
      final c = m.costPrice(stock);
      if (c == null) {
        noCost.add('${m.name} $q шт');
        continue;
      }
      rows.add((m, q, m.price - c, c / m.price * 100));
    }
    if (rows.isEmpty && idle.isEmpty) return 'Продаж за период нет.';
    final out = StringBuffer();
    if (rows.isNotEmpty) {
      final total = rows.fold<int>(0, (s, r) => s + r.$2);
      // Классика меню-инжиниринга: популярное — от 70% средней доли.
      final often = total / rows.length * 0.7;
      final margin = rows.fold<double>(0, (s, r) => s + r.$3 * r.$2) / total;
      out.writeln('За $days дн. Прибыль с порции в среднем ${n(margin)} ₽. Формат: блюдо, цена, продано, прибыль с порции, фудкост.');
      String row((MenuItem, int, double, double) r) => '${r.$1.name} ${n(r.$1.price)}, ${r.$2} шт, ${n(r.$3)}, ${r.$4.round()}%';
      void group(String title, bool pop, bool rich) {
        final g = rows.where((r) => (r.$2 >= often) == pop && (r.$3 >= margin) == rich).toList()
          ..sort((a, b) => (b.$2 * b.$3).compareTo(a.$2 * a.$3));
        if (g.isEmpty) return;
        out.writeln('$title (${g.length}): ${g.take(10).map(row).join('; ')}${g.length > 10 ? '; и ещё ${g.length - 10}' : ''}');
      }

      group('ЗВЁЗДЫ — берут часто, прибыль высокая', true, true);
      group('ЛОШАДКИ — берут часто, прибыль ниже средней', true, false);
      group('ЗАГАДКИ — берут редко, прибыль высокая', false, true);
      group('БАЛЛАСТ — берут редко, прибыль низкая', false, false);
    }
    if (idle.isNotEmpty) out.writeln('Ни разу не продали (${idle.length}): ${idle.take(20).join(', ')}');
    if (noCost.isNotEmpty) out.writeln('Нет себестоимости (${noCost.length}), прибыль неизвестна: ${noCost.take(10).join(', ')}');
    return out.toString().trimRight();
  }

  /// Сколько чеков открывают по дням недели и трёхчасовкам — в среднем.
  static String load({required List<SessionModel> list, required DateTime from, required DateTime to}) {
    final ok = list.where(_ok).where((s) => !s.isTakeaway).toList();
    if (ok.isEmpty) return 'Чеков в зале за период нет.';
    final cal = _calendar(from, to);
    final grid = <(int, int), int>{};
    final money = <int, double>{};
    for (final s in ok) {
      final d = _business(s.startTime).weekday;
      final slot = s.startTime.hour ~/ 3;
      grid[(d, slot)] = (grid[(d, slot)] ?? 0) + 1;
      money[d] = (money[d] ?? 0) + paid(s);
    }
    String slotName(int k) => '${k * 3}–${k * 3 + 3}';
    final out = StringBuffer('В среднем за день: сколько счетов открывают по часам и выручка.\n');
    // День заведения начинается в 6 утра.
    const order = [2, 3, 4, 5, 6, 7, 0, 1];
    for (var d = 1; d <= 7; d++) {
      final weeks = cal[d] ?? 0;
      if (weeks == 0 || money[d] == null) continue;
      final cells = [
        for (final k in order)
          if ((grid[(d, k)] ?? 0) > 0) '${slotName(k)}: ${(grid[(d, k)]! / weeks).toStringAsFixed(1).replaceAll('.', ',')}',
      ];
      out.writeln('${_days[d - 1]} — ${cells.join(', ')}; выручка ${n(money[d]! / weeks)}');
    }
    return out.toString().trimRight();
  }

  /// Чеки, на которые стоит посмотреть: без имён, по сотрудникам под номерами.
  static String control(List<SessionModel> list, String Function(String) alias) {
    final rows = <String, List<String>>{};
    void add(String what, SessionModel s, String detail) => (rows[what] ??= []).add('${alias(s.employeeName)}: $detail');
    for (final s in list.where((s) => !s.training)) {
      final sum = s.totalWithDiscount;
      if (s.refunded) {
        add('Возвраты', s, n(s.paymentTotal));
        continue;
      }
      if (s.status != 'closed') continue;
      if (s.closedWithoutPayment && sum > 0) add('Закрыты без оплаты', s, n(sum));
      if (s.paymentComp > 0) add('За счёт заведения', s, n(s.paymentComp));
      if (s.discountPercent >= 15) add('Скидка от 15%', s, '${s.discountPercent.round()}% с ${n(s.orderTotal)}');
      if (s.orderItems.isEmpty && !s.isTakeaway && s.closedAt != null && s.closedAt!.difference(s.startTime).inMinutes > 40) {
        add('Сидели дольше 40 минут без заказа', s, '${s.closedAt!.difference(s.startTime).inMinutes} мин');
      }
    }
    if (rows.isEmpty) return 'Подозрительных чеков за период нет.';
    return rows.entries
        .map((e) => '${e.key} (${e.value.length}): ${e.value.take(12).join('; ')}${e.value.length > 12 ? '; и ещё ${e.value.length - 12}' : ''}')
        .join('\n');
  }

  // --------------------------------------------------------------- меню

  static String _norm(String s) => s.toLowerCase().replaceAll('ё', 'е').replaceAll(RegExp(r'[^a-zа-я0-9]+'), ' ').trim();

  /// Основа слова: «сливочный» и «сливками» — про одно.
  static String _stem(String w) => w.length <= 4 ? w : w.substring(0, w.length > 7 ? 5 : 4);

  static const _stop = {
    'что', 'как', 'есть', 'меня', 'вас', 'ваш', 'для', 'или', 'это', 'можно', 'хочу', 'хочется', 'какие', 'какой', 'какая',
    'посоветуйте', 'посоветуй', 'подскажите', 'взять', 'нибудь', 'без', 'нас', 'чем', 'мне', 'нам', 'про', 'под', 'сколько', 'стоит',
  };

  /// Меню под вопрос: все названия с ценами — одной строкой на раздел, а
  /// состав и выход — только у того, о чём спросили, и у хитов. Большое меню
  /// целиком стоило несколько тысяч токенов на каждое сообщение.
  /// [talk] — вопрос и прошлые реплики. Табак — лишь если о нём спросили.
  static String menuFor(String talk, List<(MenuItem, String category)> menu, {bool forGuest = true, int full = 40}) {
    final asked = {for (final w in _norm(talk).split(' ')) if (w.length > 2 && !_stop.contains(w)) _stem(w)};
    final smoke = RegExp(r'кальян|табак|микс').hasMatch(_norm(talk));
    final list = [
      for (final (m, c) in menu)
        if (m.available && (!m.byWeight || !forGuest) && (smoke || !PromoPolicy.menuTobacco(m, c))) (m, c),
    ];
    if (list.isEmpty) return 'Меню пустое.';
    int score((MenuItem, String) e) {
      final name = _norm('${e.$1.name} ${e.$2}').split(' ').map(_stem).toSet();
      final about = _norm(e.$1.description).split(' ').map(_stem).toSet();
      var s = 0;
      for (final w in asked) {
        if (name.contains(w)) s += 3;
        if (about.contains(w)) s += 1;
      }
      return s;
    }

    String price(MenuItem m) => n(m.price);
    String details((MenuItem, String) e) {
      final m = e.$1;
      return '- ${m.name} — ${price(m)}${m.weight > 0 ? ', ${m.weightUnit.formatWithLabel(m.weight)}' : ''}'
          '${m.popularRank > 0 && !PromoPolicy.menuTobacco(m, e.$2) ? ', хит №${m.popularRank}' : ''}'
          '${m.description.trim().isEmpty ? '. Состав не указан' : '. Состав: ${m.description.trim()}'}';
    }

    final small = list.length <= full;
    final picked = small
        ? list
        : (() {
            final hits = [for (final e in list) if (score(e) > 0) e]..sort((a, b) => score(b).compareTo(score(a)));
            final best = [for (final e in list) if (e.$1.popularRank > 0 && !PromoPolicy.menuTobacco(e.$1, e.$2)) e]
              ..sort((a, b) => a.$1.popularRank.compareTo(b.$1.popularRank));
            return <(MenuItem, String)>{...hits.take(14), ...best.take(6)}.toList();
          })();
    final out = StringBuffer('Цены в рублях.\n');
    if (!small) {
      final cats = <String, List<String>>{};
      for (final (m, c) in list) {
        (cats[c] ??= []).add('${m.name} ${price(m)}');
      }
      cats.forEach((c, names) => out.writeln('${c.isEmpty ? 'Другое' : c}: ${names.join(', ')}'));
      if (picked.isNotEmpty) out.writeln('ПОДРОБНО:');
    }
    for (final e in picked) {
      out.writeln(details(e));
    }
    if (!small) out.writeln('О составе остальных позиций скажи, что уточнишь у персонала, — не придумывай.');
    return out.toString().trimRight();
  }
}
