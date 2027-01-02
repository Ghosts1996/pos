import 'package:cloud_firestore/cloud_firestore.dart';

import '../utils/promo_policy.dart';
import '../utils/parse.dart';
import '../utils/sale_kind.dart';
import 'delivery_status.dart';
import '../services/people_directory.dart';

class OrderItem {
  // Id позиции меню, из которой добавлена эта строка заказа.
  // Нужен, чтобы при повторном добавлении той же позиции увеличивалось
  // количество, а не создавалась вторая отдельная строка.
  final String menuItemId;
  final String name;
  final double price;
  final int qty;

  /// Табачная/никотиновая позиция (кальян) — без скидок и бонусов, см.
  /// PromoPolicy. Ставится при добавлении по названию позиции и категории.
  final bool noPromo;

  /// Вид продажи (SaleKind: kitchen, bar, hookah) — ставится при
  /// добавлении по категории меню. Пусто у старых строк, см. [effectiveKind].
  final String kind;

  /// Кто сколько штук добавил: id сотрудника → количество. Одна строка
  /// копит количество от разных людей (два «Мохито» от двух барменов),
  /// поэтому учёт — внутри строки. Сумма может быть меньше [qty]: штуки
  /// без автора (заказ гостя до обновления, старые чеки) идут в общий
  /// котёл смены, см. PayrollSales.
  final Map<String, int> by;

  /// Пожелание к строке: «без льда», «покрепче», «один лёгкий, один
  /// крепкий». Одно на всю строку — строка в счёте одна на позицию меню.
  /// Видно в счёте, в очереди заказов и на бумажном чеке.
  final String note;

  /// Длина пожелания: хватает на «два без льда, один с лимоном».
  static const noteMaxLength = 120;

  /// Сколько штук уже готово — отметили на экране «Кухня и бар». Остальные
  /// ([pending]) ждут повара, бармена или кальянщика.
  final int ready;

  /// С какого момента ждут неготовые штуки: ставится, когда у строки
  /// появляется неготовое (новая строка или «+» к уже готовой). Время
  /// устройства, которое добавило, — для «ждут 12 мин» на экране кухни.
  final DateTime? since;

  /// Сколько штук уже ушло на кухню или бар бумажным бегунком — чтобы
  /// следующий бегунок печатал только новое.
  final int sent;

  /// Выбранные модификаторы («Кокосовое молоко», «Medium»). Цена строки уже
  /// включает доплаты. Строки одной позиции с разными модификаторами — разные
  /// строки, см. [lineId].
  final List<String> mods;

  /// «Подать позже» (следующий курс): строка ждёт команды официанта — не
  /// уходит бегунком и не видна на экране кухни, пока её не «подали».
  final bool hold;

  /// Курс подачи (SaaS): 0 — без курса (сразу), 2, 3… — «второе», «третье».
  /// Строка курса 2+ добавляется отложенной ([hold]) и уходит на кухню, когда
  /// официант нажмёт «Подать курс N»; кухня заранее видит, что будет дальше.
  final int course;

  /// Сколько штук кухня (бар, кальянщик) приняла в работу — «Принять» на
  /// экране «Кухня и бар». Принятые, но не готовые — «готовится».
  final int accepted;

  /// Сколько готовых штук уже отдали гостю — «Подано» у официанта или
  /// «Выдано» на кухне. Готовые, но не поданные ждут на раздаче.
  final int served;

  /// Когда последние штуки стали готовыми — для «ждёт выдачи 4 мин» и
  /// напоминания официанту. Пусто у строк, отмеченных до этой версии:
  /// их давно вынесли, на раздаче они не висят.
  final DateTime? readyAt;

  /// Когда последний раз отдали гостю — «подано в 21:15» у строки счёта.
  final DateTime? servedAt;

  /// «Подано» отметили прямо в счёте, не дожидаясь «Готово» с кухни: сколько
  /// штук было готово до отметки. Отметку сняли — строка возвращается к этому
  /// числу. Пусто — готовность отмечала сама кухня.
  final int? kitchenReady;

  /// Почасовая услуга (SaaS): количество — начатые часы с [since], касса
  /// сама добавляет час, когда начинается следующий (HourlyLines).
  final bool hourly;

  /// Штук, которые ждут кнопки «На кухню» (SaaS, «На кухню — только по
  /// кнопке официанта»): в счёте они есть, но экран кухни их не видит и
  /// бегунок на них не печатается, пока официант не отправит заказ.
  final int draft;

  OrderItem({
    this.menuItemId = '',
    required this.name,
    required this.price,
    required this.qty,
    this.noPromo = false,
    this.kind = '',
    this.by = const {},
    this.note = '',
    int ready = 0,
    this.since,
    int sent = 0,
    this.mods = const [],
    this.hold = false,
    this.course = 0,
    int accepted = 0,
    int served = 0,
    this.readyAt,
    this.servedAt,
    int? kitchenReady,
    this.hourly = false,
    int draft = 0,
  })  : ready = _clampQty(ready, qty),
        kitchenReady = kitchenReady == null ? null : _clampQty(kitchenReady, _clampQty(ready, qty)),
        draft = _clampQty(draft, qty - _clampQty(ready, qty)),
        sent = _clampQty(sent, qty),
        accepted = _clampQty(accepted, qty),
        served = _clampQty(served, _clampQty(ready, qty));

  static int _clampQty(int v, int qty) => v < 0 ? 0 : (v > qty ? (qty < 0 ? 0 : qty) : v);

  /// Штук, которые кухня уже видит: всё, кроме ждущих кнопки «На кухню».
  int get live => qty - draft;

  /// Штук ещё не готово (из тех, что уже ушли на кухню).
  int get pending => live - ready;

  /// Ещё не приняты кухней — новые.
  int get fresh => live - (accepted > ready ? accepted : ready);

  /// Приняты, но ещё не готовы — готовятся.
  int get cooking => accepted > ready ? accepted - ready : 0;

  /// Готовы и ждут, пока их отдадут гостю.
  int get toServe => readyAt == null || ready <= served ? 0 : ready - served;

  /// Штук, которые официант может отметить «подано» прямо в счёте: всё, что
  /// ушло в работу и ещё не у гостя. Ждущие кнопки «На кухню» и команды
  /// «Подать курс» — нет: их ещё не готовили.
  int get toGive => hold || live <= served ? 0 : live - served;

  /// Кухня (бар) работала с этой строкой на своём экране: приняла или
  /// отметила «Готово». Отметка официанта в счёте — не в счёт.
  bool get seenByKitchen => accepted > 0 || (kitchenReady ?? (readyAt == null ? 0 : ready)) > 0;

  /// Ключ строки в счёте: позиция меню + её модификаторы.
  String get lineId => lineIdOf(menuItemId, mods);
  static String lineIdOf(String menuItemId, List<String> mods) =>
      mods.isEmpty ? menuItemId : '$menuItemId|${mods.join('|')}';

  /// Название с модификаторами — для чеков, бегунков и предчека.
  String get displayName => mods.isEmpty ? name : '$name (${mods.join(', ')})';

  /// Штук для следующего бегунка: не отправленные и не отмеченные готовыми.
  /// Строки без «ждёт с» — из чеков до бегунков, их давно вынесли.
  int get unsent => since == null || hold ? 0 : live - (sent > ready ? sent : ready);

  static String cleanNote(Object? raw) {
    final s = (raw ?? '').toString().replaceAll(RegExp(r'\s+'), ' ').trim();
    return s.length > noteMaxLength ? s.substring(0, noteMaxLength) : s;
  }

  /// Строки заказа приходят и от гостя (guestOrders, предзаказ) — дробное
  /// количество или цена строкой роняли бы разбор всего списка заказов.
  factory OrderItem.fromMap(Map<String, dynamic> m) {
    final rawBy = m['by'];
    final by = <String, int>{};
    if (rawBy is Map) {
      rawBy.forEach((k, v) {
        if (k is String && k.isNotEmpty && v is num && v > 0) by[k] = v.toInt();
      });
    }
    return OrderItem(
      menuItemId: m['menuItemId']?.toString() ?? '',
      name: m['name']?.toString() ?? '',
      price: m['price'] is num ? (m['price'] as num).toDouble() : 0,
      qty: m['qty'] is num ? (m['qty'] as num).toInt() : 1,
      noPromo: m['noPromo'] == true,
      kind: SaleKind.normalize(m['kind'] as String?),
      by: by,
      note: cleanNote(m['note']),
      ready: m['ready'] is num ? (m['ready'] as num).toInt() : 0,
      since: m['since'] is num ? DateTime.fromMillisecondsSinceEpoch((m['since'] as num).toInt()) : null,
      sent: m['sent'] is num ? (m['sent'] as num).toInt() : 0,
      hold: m['hold'] == true,
      course: m['course'] is num ? (m['course'] as num).toInt().clamp(0, 9) : 0,
      accepted: m['accepted'] is num ? (m['accepted'] as num).toInt() : 0,
      served: m['served'] is num ? (m['served'] as num).toInt() : 0,
      readyAt: m['readyAt'] is num ? DateTime.fromMillisecondsSinceEpoch((m['readyAt'] as num).toInt()) : null,
      servedAt: m['servedAt'] is num ? DateTime.fromMillisecondsSinceEpoch((m['servedAt'] as num).toInt()) : null,
      kitchenReady: m['kitchenReady'] is num ? (m['kitchenReady'] as num).toInt() : null,
      hourly: m['hourly'] == true,
      draft: m['draft'] is num ? (m['draft'] as num).toInt() : 0,
      mods: m['mods'] is List
          ? [
              for (final v in m['mods'] as List)
                if (v != null && v.toString().trim().isNotEmpty) v.toString().trim()
            ]
          : const [],
    );
  }

  Map<String, dynamic> toMap() => {
        'menuItemId': menuItemId,
        'name': name,
        'price': price,
        'qty': qty,
        if (noPromo) 'noPromo': true,
        if (kind.isNotEmpty) 'kind': kind,
        if (by.isNotEmpty) 'by': by,
        if (note.isNotEmpty) 'note': note,
        if (ready > 0) 'ready': ready,
        if (since != null) 'since': since!.millisecondsSinceEpoch,
        if (sent > 0) 'sent': sent,
        if (mods.isNotEmpty) 'mods': mods,
        if (hold) 'hold': true,
        if (course > 0) 'course': course,
        if (accepted > 0) 'accepted': accepted,
        if (served > 0) 'served': served,
        if (readyAt != null) 'readyAt': readyAt!.millisecondsSinceEpoch,
        if (servedAt != null) 'servedAt': servedAt!.millisecondsSinceEpoch,
        if (kitchenReady != null) 'kitchenReady': kitchenReady,
        if (hourly) 'hourly': true,
        if (draft > 0) 'draft': draft,
      };

  /// Всё готово: [ready] = [qty]; заодно и принято.
  OrderItem markReady() => pending <= 0 ? this : _with(ready: live, accepted: live, readyAt: DateTime.now());

  /// Кухня приняла все новые штуки в работу.
  OrderItem markAccepted() => fresh <= 0 ? this : _with(accepted: live);

  /// Официант нажал «На кухню»: ждущие кнопки штуки уходят в работу. Кухня
  /// до этого ничего по строке не ждала — ждут с этой минуты.
  OrderItem released() => draft <= 0
      ? this
      : OrderItem(
          menuItemId: menuItemId,
          name: name,
          price: price,
          qty: qty,
          noPromo: noPromo,
          kind: kind,
          by: by,
          note: note,
          ready: ready,
          since: pending <= 0 ? DateTime.now() : since,
          sent: sent,
          mods: mods,
          hold: hold,
          course: course,
          accepted: accepted,
          served: served,
          readyAt: readyAt,
          servedAt: servedAt,
          kitchenReady: kitchenReady,
          hourly: hourly);

  /// Строка появилась в счёте в [at]: с этого времени её ждёт цех (предзаказ
  /// по брони приходит без времени — и бегунок на него не печатался).
  OrderItem startedAt(DateTime at) => since != null ? this : _with(since: at);

  /// Ещё [n] штук ждут кнопки «На кухню».
  OrderItem withDraft(int n) => n == draft
      ? this
      : OrderItem(
          menuItemId: menuItemId,
          name: name,
          price: price,
          qty: qty,
          noPromo: noPromo,
          kind: kind,
          by: by,
          note: note,
          ready: ready,
          since: since,
          sent: sent,
          mods: mods,
          hold: hold,
          course: course,
          accepted: accepted,
          served: served,
          readyAt: readyAt,
          servedAt: servedAt,
          kitchenReady: kitchenReady,
          hourly: hourly,
          draft: n);

  /// Все готовые штуки отдали гостю.
  OrderItem markServed() => toServe <= 0 ? this : _with(served: ready, servedAt: DateTime.now());

  /// Официант отметил в счёте «подано»: всё, что ушло в работу, уже у гостя —
  /// даже если на кухне не нажимали «Готово».
  OrderItem markGiven() {
    if (toGive <= 0) return this;
    final now = DateTime.now();
    final early = ready < live;
    return _with(
      ready: live,
      served: live,
      readyAt: early ? now : (readyAt ?? now),
      servedAt: now,
      kitchenReady: early ? (kitchenReady ?? ready) : kitchenReady,
    );
  }

  /// Отметку «подано» сняли: гостю ещё не отдали. Сколько было готово на
  /// кухне, столько и остаётся.
  OrderItem unmarkGiven() {
    if (served <= 0) return this;
    final r = kitchenReady ?? ready;
    return OrderItem(
        menuItemId: menuItemId,
        name: name,
        price: price,
        qty: qty,
        noPromo: noPromo,
        kind: kind,
        by: by,
        note: note,
        ready: r,
        since: since,
        sent: sent,
        mods: mods,
        hold: hold,
        course: course,
        accepted: accepted,
        readyAt: r > 0 ? readyAt : null,
        hourly: hourly,
        draft: draft);
  }

  /// Бегунок напечатан: на кухню ушло [count] штук (сколько было в строке
  /// на момент печати — добавленное за это время уйдёт следующим).
  OrderItem markSent(int count) => count > sent ? _with(sent: count) : this;

  /// Та же строка с другим пожеланием (пусто — убрать).
  OrderItem withNote(String value) => _with(note: cleanNote(value));

  /// Курс подачи [n] (0 — сразу). Курс 2+ ждёт команды «Подать курс»,
  /// курс 0/1 — сразу в работу. Строку, которую кухня уже видит, двигаем
  /// только по курсу, в работе она остаётся.
  OrderItem withCourse(int n) {
    final c = n.clamp(0, 9);
    // Уже подали, но кухня ещё не взяла — можно отложить снова.
    if (c == course && (c < 2 || hold)) return this;
    final next = OrderItem(
        menuItemId: menuItemId,
        name: name,
        price: price,
        qty: qty,
        noPromo: noPromo,
        kind: kind,
        by: by,
        note: note,
        ready: ready,
        since: since,
        sent: sent,
        mods: mods,
        hold: hold,
        course: c,
        accepted: accepted,
        served: served,
        readyAt: readyAt,
        servedAt: servedAt,
        kitchenReady: kitchenReady,
        hourly: hourly,
        draft: draft);
    final started = sent > 0 || accepted > 0 || ready > 0;
    if (started) return next;
    return next.withHold(c >= 2);
  }

  /// Отложить до команды или «подать»: поданная строка ждёт с этой минуты.
  OrderItem withHold(bool value) => value == hold
      ? this
      : OrderItem(
          menuItemId: menuItemId,
          name: name,
          price: price,
          qty: qty,
          noPromo: noPromo,
          kind: kind,
          by: by,
          note: note,
          ready: ready,
          since: value ? since : DateTime.now(),
          sent: sent,
          mods: mods,
          hold: value,
          course: course,
          accepted: accepted,
          served: served,
          readyAt: readyAt,
          servedAt: servedAt,
          kitchenReady: kitchenReady,
          hourly: hourly,
          draft: draft);

  OrderItem _with({String? note, int? ready, int? sent, int? accepted, int? served, DateTime? readyAt, DateTime? servedAt, int? kitchenReady, DateTime? since}) => OrderItem(
      menuItemId: menuItemId,
      name: name,
      price: price,
      qty: qty,
      noPromo: noPromo,
      kind: kind,
      by: by,
      note: note ?? this.note,
      ready: ready ?? this.ready,
      since: since ?? this.since,
      sent: sent ?? this.sent,
      mods: mods,
      hold: hold,
      course: course,
      accepted: accepted ?? this.accepted,
      served: served ?? this.served,
      readyAt: readyAt ?? this.readyAt,
      servedAt: servedAt ?? this.servedAt,
      kitchenReady: kitchenReady ?? this.kitchenReady,
      hourly: hourly,
      draft: draft);

  /// Новое количество. Если штук стало меньше, учёт авторов урезается с
  /// самых крупных долей — сумма никогда не больше [qty].
  OrderItem copyWith({int? qty, double? price}) {
    final q = qty ?? this.qty;
    return OrderItem(
      menuItemId: menuItemId,
      name: name,
      price: price ?? this.price,
      qty: q,
      noPromo: noPromo,
      kind: kind,
      by: _fitBy(by, q),
      note: note,
      ready: ready,
      since: since,
      sent: sent,
      mods: mods,
      hold: hold,
      course: course,
      accepted: accepted,
      served: served,
      readyAt: readyAt,
      servedAt: servedAt,
      kitchenReady: kitchenReady,
      hourly: hourly,
      draft: q < this.qty ? (draft - (this.qty - q) > 0 ? draft - (this.qty - q) : 0) : draft,
    );
  }

  /// Ещё [n] штук от сотрудника [employeeId] (пусто — без автора).
  OrderItem plus(int n, {String employeeId = ''}) {
    final next = Map<String, int>.from(by);
    if (employeeId.isNotEmpty && n > 0) next[employeeId] = (next[employeeId] ?? 0) + n;
    return OrderItem(
      menuItemId: menuItemId,
      name: name,
      price: price,
      qty: qty + n,
      noPromo: noPromo,
      kind: kind,
      by: next,
      note: note,
      ready: ready,
      // Было всё готово — новые штуки ждут с этой минуты.
      since: n > 0 && pending <= 0 ? DateTime.now() : since,
      sent: sent,
      mods: mods,
      hold: hold, course: course,
      accepted: accepted,
      served: served,
      readyAt: readyAt,
      servedAt: servedAt,
      kitchenReady: kitchenReady,
      hourly: hourly,
      draft: draft,
    );
  }

  /// Минус [n] штук. Убираем сначала штуки того, кто убирает ([employeeId]),
  /// потом без автора, потом с самых крупных долей: свою позицию убрать
  /// можно, а «переписать» чужую на себя — нет.
  OrderItem minus(int n, {String employeeId = ''}) {
    final q = qty - n;
    if (q <= 0) return copyWith(qty: 0);
    final next = Map<String, int>.from(by);
    var left = n;
    final mine = next[employeeId] ?? 0;
    if (employeeId.isNotEmpty && mine > 0) {
      final take = mine < left ? mine : left;
      next[employeeId] = mine - take;
      left -= take;
    }
    final unattributed = qty - by.values.fold<int>(0, (a, b) => a + b);
    left -= unattributed < left ? (unattributed < 0 ? 0 : unattributed) : left;
    next.removeWhere((_, v) => v <= 0);
    return OrderItem(
      menuItemId: menuItemId,
      name: name,
      price: price,
      qty: q,
      noPromo: noPromo,
      kind: kind,
      by: _fitBy(next, q),
      note: note,
      ready: ready,
      since: since,
      sent: sent,
      mods: mods,
      hold: hold, course: course,
      accepted: accepted,
      served: served,
      readyAt: readyAt,
      servedAt: servedAt,
      kitchenReady: kitchenReady,
      hourly: hourly,
      // Убираем сначала то, что ещё не ушло на кухню.
      draft: draft - n > 0 ? draft - n : 0,
    );
  }

  /// Часть строки на [n] штук — для «Разделить счёт». Авторы уходят вместе
  /// со штуками: сначала забираем штуки без автора, потом по порядку.
  /// Возвращает (уходит, остаётся).
  (OrderItem, OrderItem?) split(int n) {
    if (n >= qty) return (this, null);
    final attributed = by.values.fold<int>(0, (a, b) => a + b);
    var unattributed = qty - attributed;
    final taken = <String, int>{};
    final kept = Map<String, int>.from(by);
    var left = n - (unattributed < n ? unattributed : n);
    unattributed = 0;
    for (final id in by.keys) {
      if (left <= 0) break;
      final have = kept[id] ?? 0;
      final take = have < left ? have : left;
      if (take <= 0) continue;
      taken[id] = take;
      kept[id] = have - take;
      left -= take;
    }
    kept.removeWhere((_, v) => v <= 0);
    // Готовые штуки уходят первыми — их уже вынесли гостю. Так же и
    // отправленные бегунком: их уже готовят.
    final readyOut = ready < n ? ready : n;
    final sentOut = sent < n ? sent : n;
    final acceptedOut = accepted < n ? accepted : n;
    final servedOut = served < readyOut ? served : readyOut;
    // Ждущие кнопки «На кухню» уходят последними.
    final liveLeft = qty - ready - draft;
    final draftOut = (n - readyOut) - liveLeft > 0 ? (n - readyOut) - liveLeft : 0;
    // Почасовая строка: унесли часть часов — они уже посчитаны и стоят, а
    // время дальше идёт в исходном счёте, без унесённых часов. Иначе касса
    // досчитала бы полный срок в обоих счетах.
    OrderItem part(int q, Map<String, int> b, int r, int sn, int a, int sv, int d, {required bool out}) => OrderItem(
        menuItemId: menuItemId,
        name: name,
        price: price,
        qty: q,
        noPromo: noPromo,
        kind: kind,
        by: b,
        note: note,
        ready: r,
        since: out || !hourly ? since : since?.add(Duration(hours: n)),
        sent: sn,
        mods: mods,
        hold: hold,
        course: course,
        accepted: a,
        served: sv,
        readyAt: readyAt,
        servedAt: servedAt,
        kitchenReady: kitchenReady,
        hourly: hourly && !out,
        draft: d);
    return (
      part(n, taken, readyOut, sentOut, acceptedOut, servedOut, draftOut, out: true),
      part(qty - n, kept, ready - readyOut, sent - sentOut, accepted - acceptedOut, served - servedOut,
          draft - draftOut, out: false),
    );
  }

  /// Вид продажи: записанный при добавлении, а у старых строк — по
  /// признаку табака (кальян) или «кухня».
  String get effectiveKind {
    if (kind.isNotEmpty) return kind;
    return noPromo || PromoPolicy.looksTobacco(name) ? SaleKind.hookah : SaleKind.kitchen;
  }

  /// Сумма строки до копейки (99,9 × 3 — ровно 299,70).
  double get total => toKop(price * qty);

  static Map<String, int> _fitBy(Map<String, int> by, int qty) {
    var sum = by.values.fold<int>(0, (a, b) => a + b);
    if (sum <= qty) return by;
    final next = Map<String, int>.from(by);
    final ids = next.keys.toList()..sort((a, b) => next[b]!.compareTo(next[a]!));
    for (final id in ids) {
      if (sum <= qty) break;
      final cut = sum - qty < next[id]! ? sum - qty : next[id]!;
      next[id] = next[id]! - cut;
      sum -= cut;
    }
    next.removeWhere((_, v) => v <= 0);
    return next;
  }
}

class RefillEvent {
  final DateTime time;
  RefillEvent(this.time);

  factory RefillEvent.fromMap(Map<String, dynamic> m) {
    final t = m['time'];
    return RefillEvent(t is Timestamp ? t.toDate() : DateTime.now());
  }

  Map<String, dynamic> toMap() => {'time': Timestamp.fromDate(time)};
}

/// Бонусы гостя, списанные в счёт чека: чей и сколько (sessions.bonusHold).
class BonusHold {
  final String uid;
  final double amount;
  const BonusHold(this.uid, this.amount);

  Map<String, dynamic> toMap() => {'uid': uid, 'amount': amount};

  static BonusHold? of(Map<String, dynamic>? session) {
    final h = session?['bonusHold'];
    if (h is! Map) return null;
    final uid = '${h['uid'] ?? ''}', amount = h['amount'];
    return uid.isEmpty || amount is! num || !amount.isFinite || amount <= 0 ? null : BonusHold(uid, amount.toDouble());
  }
}

/// Доставка: кассовый чек касса пробила сама и ещё не вернула.
bool _autoFiscal(Object? auto) {
  bool ok(String k) => auto is Map && auto[k] is Map && auto[k]['ok'] == true;
  return !ok('refund') && (ok('full') || ok('prepay'));
}

/// Модель сеанса (открытого счёта) за столом
class SessionModel {
  final String id;
  final String tableId;
  final String tableName;
  final String _employeeName;
  String get employeeName => Pd.staffName(employeeId, _employeeName);

  /// Id сотрудника, открывшего стол, — по нему, а не по имени, считается
  /// процент с продаж. Пусто у старых чеков — тогда сопоставляем по имени.
  final String employeeId;

  /// Подпись чека — кто сидит за столом / чей это счёт (например, имя
  /// гостя или номер компании: "Аня", "Компания у окна"). Задаётся и
  /// меняется сотрудником вручную на экране стола, не привязана к
  /// гостю/CRM — просто текстовая метка для наглядности на карте зала.
  final String guestTag;

  /// Сколько гостей за столом (0 — не указали). По нему тайм-кафе считает
  /// время за каждого, а гость в приложении видит сумму за стол.
  final int guests;

  final DateTime startTime;
  final DateTime plannedEnd;
  final int refillCount;
  final List<RefillEvent> refillHistory;
  final String? discountCardId;
  final double discountPercent;
  final List<OrderItem> orderItems;
  final String status; // 'active' | 'closed' | 'cancelled'
  final DateTime? closedAt;

  // ---- Оплата (заполняется на экране оплаты при закрытии чека) ----
  final double paymentCash; // сколько оплачено наличными
  final double paymentCard; // сколько оплачено картой (ручной ввод/сайт, без физического терминала)
  final double paymentTerminal; // сколько оплачено через платёжный терминал (эквайринг)
  /// Через какой банк прошла оплата терминалом («Сбер», «QR · Т-Банк») —
  /// деньги от каждого банка приходят своим платежом, сверка по ним.
  final String terminalBank;
  final double paymentComp; // сколько списано за счёт заведения

  /// Оплачено через агрегатор доставки (Яндекс Еда, Купер, Мегамаркет):
  /// гость заплатил в приложении агрегатора, заведению деньги придут от
  /// него позже, за вычетом комиссии. Не эквайринг и не наличные.
  final double paymentAggregator;

  /// Оплачено с депозита гостя (SaaS) — деньги, внесённые им заранее.
  final double paymentDeposit;

  /// Отдано в долг (SaaS) — гость заплатит позже.
  final double paymentDebt;

  /// Какой агрегатор (Aggregator.id) и его название на момент оплаты.
  final String aggregator;
  final String aggregatorName;

  /// Комиссия агрегатора на момент оплаты, % — для отчёта «к выплате»:
  /// договор могут поменять, а прошлые месяцы считаются по старой ставке.
  final double aggregatorCommission;

  /// Бонусы, уже списанные в счёт этого чека, пока он не оплачен.
  final BonusHold? bonusHold;

  /// Кассовый чек, пробитый до оплаты (SaaS), — как лежит в базе; разбирает
  /// `BillReceipt.of`. И сколько раз его пробивали.
  final Map<String, dynamic>? billReceipt;
  final int billReceiptNo;

  /// Гость уже оплатил со стола по СБП (пишет шлюз после подтверждения банка).
  final double guestPaidTotal;

  /// Часть [guestPaidTotal] — предоплата брони/банкета, по которой касса уже
  /// пробила чек «аванс» (SaaS). При закрытии она идёт зачётом аванса.
  /// Чек открыт по брони (SaaS) — предоплата в [guestPaidTotal] от брони.
  final String reservationId;

  final double advancePaid;

  /// '' — заказ за столом, 'takeaway' — с собой, 'delivery' — доставка.
  final String orderType;
  final String _customerPhone;
  String get customerPhone => Pd.phone('delivery', id, _customerPhone);
  final String _deliveryAddress;
  String get deliveryAddress => Pd.address('delivery', id, _deliveryAddress);

  /// Статус заказа с собой/доставки — см. DeliveryFlow.
  final String deliveryStatus;

  /// Курьер из приложения курьера (SaaS): его номер в заведении и шаг —
  /// toVenue, onWay, arrived, failed, returned, done (пишет шлюз, courier.js).
  final int courierNo;
  final String courierStage;
  final String _courierName;
  String get courierName => Pd.extra('delivery', id, 'courierName', _courierName);

  /// Рабочий номер курьера — гость видит кнопку «Позвонить курьеру», пока
  /// заказ в пути. Стирается, когда заказ доставлен или отменён.
  final String _courierPhone;
  String get courierPhone => Pd.extra('delivery', id, 'courierPhone', _courierPhone);

  /// Имя гостя для звонка (заказ из приложения или записанный кассиром).
  final String _customerName;
  String get customerName => Pd.name('delivery', id, _customerName);

  /// Порядковый номер заказа с собой или доставки в заведении: №1, №2, …
  /// Ставит шлюз (заказ из приложения) или касса при создании. 0 — старый
  /// заказ или созданный без связи: тогда номер — хвост id.
  final int orderNo;

  /// Пожелания гостя: подъезд, «позвоните за 10 минут», без лука.
  final String _deliveryComment;
  String get deliveryComment => Pd.extra('delivery', id, 'comment', _deliveryComment);

  /// 'app' — заказ оформил гость в приложении; пусто — касса.
  final String source;

  /// SaaS: откуда пришёл гость приложения — site, maps, vk, tg, qr (ссылка ?from=).
  final String channel;

  /// Гость приложения, оформивший заказ (видит его статус и платит онлайн).
  final String clientUid;

  /// Как гость собирается платить: 'online' — онлайн после подтверждения,
  /// 'on_receipt' — при получении. Пусто — касса не спрашивала.
  final String payMethod;

  /// Почему заказ отменили — видно гостю.
  final String cancelReason;

  /// Заказ отменили или счёт влили в другой: продажи не было.
  bool get isCancelled => status == 'cancelled';

  /// «отменён» / «объединён с другим счётом» — подпись в списках.
  String get cancelLabel =>
      cancelReason.startsWith('Объединён') ? 'объединён с другим счётом' : 'отменён';

  /// Заказ ещё в работе (не выдан, не доставлен и не отменён) — даже если
  /// чек уже закрыт: оплаченный заранее заказ остаётся в «С собой и
  /// доставка», пока его не вручат.
  final bool deliveryOpen;

  bool get isTakeaway => orderType == 'takeaway' || orderType == 'delivery';

  /// Номер заказа для гостя, кассы и Telegram — «12», у старых «LAMO».
  String get orderLabel => orderNumberLabel(id, orderNo);

  /// Заказ оформил гость в приложении.
  bool get fromApp => source == 'app';

  /// Телефон или email гостя для электронного чека, необязательно.
  final String _guestContact;
  String get guestContact => Pd.extra('session', id, 'guestContact', _guestContact);
  final bool closedWithoutPayment; // стол закрыт без фактической оплаты
  /// Когда печатали предчек (SaaS): позиция, убранная после него, — событие
  /// видеоконтроля ITEM_REMOVED_AFTER_PRECHECK. null — предчека не было.
  final DateTime? precheckAt;

  /// Учебный чек стажёра (SaaS): без ОФД, склада и бонусов, вне выручки и отчётов.
  final bool training;

  /// Гость отказался от процента за обслуживание (SaaS, ServiceCharge):
  /// строку «Обслуживание» в этот чек касса больше не добавляет.
  final bool serviceOff;
  final bool receiptPrinted;
  final bool fiscalReceiptPrinted;

  // ---- Чаевые, принятые вместе с оплатой ----
  // Не выручка: в paymentCash/paymentCard их нет, в фискальный чек они не
  // идут. Хранятся отдельно, чтобы X-отчёт сходился с наличными в кассе.
  final double tipsCash;
  final double tipsCard; // картой и с терминала

  // ---- Возврат чека (раздел "История чеков и возврат" у сотрудника) ----
  final bool refunded;
  final DateTime? refundedAt;

  /// Деньги за возвращённый чек выданы из кассы наличными — записан
  /// расход «Возврат наличными» (см. CashOp). У старых возвратов признака
  /// нет: они не считаются ни в приход, ни в расход наличных.
  final bool refundCashOut;

  // ---- Переоткрытие (Админ → «Чеки», см. ReopenCheck) ----
  /// Этот чек переоткрыли: по нему оформлен возврат, позиции перенесены в
  /// новый чек [reopenedTo]. Пусто — обычный чек.
  final String reopenedTo;

  /// Чек создан переоткрытием чека [reopenedFrom].
  final String reopenedFrom;

  /// Вернули часть блюд чека [refundOf]: в этом чеке — только они, и он уже
  /// возвращён. Гостей и визитов он не прибавляет.
  final String refundOf;

  /// Возвраты отдельных блюд из этого чека: {id, sum, at}.
  final List<Map<String, dynamic>> partRefunds;

  /// Гость из приложения, которому начислялся кешбэк за этот чек. В
  /// переоткрытом чеке — тот же гость: при новой оплате бонусы вернутся ему.
  final String loyaltyClientUid;

  SessionModel({
    required this.id,
    required this.tableId,
    required this.tableName,
    required String employeeName,
    this.employeeId = '',
    this.guestTag = '',
    this.guests = 0,
    required this.startTime,
    required this.plannedEnd,
    this.refillCount = 0,
    this.refillHistory = const [],
    this.discountCardId,
    this.discountPercent = 0,
    this.orderItems = const [],
    this.status = 'active',
    this.closedAt,
    this.paymentCash = 0,
    this.paymentCard = 0,
    this.paymentTerminal = 0,
    this.terminalBank = '',
    this.paymentComp = 0,
    this.paymentAggregator = 0,
    this.paymentDeposit = 0,
    this.paymentDebt = 0,
    this.aggregator = '',
    this.aggregatorName = '',
    this.aggregatorCommission = 0,
    this.bonusHold,
    this.billReceipt,
    this.billReceiptNo = 0,
    this.guestPaidTotal = 0,
    this.advancePaid = 0,
    this.reservationId = '',
    this.orderType = '',
    String customerPhone = '',
    String deliveryAddress = '',
    this.deliveryStatus = '',
    this.courierNo = 0,
    this.courierStage = '',
    String courierName = '',
    String courierPhone = '',
    String customerName = '',
    this.orderNo = 0,
    String deliveryComment = '',
    this.source = '',
    this.channel = '',
    this.clientUid = '',
    this.payMethod = '',
    this.cancelReason = '',
    this.deliveryOpen = false,
    String guestContact = '',
    this.closedWithoutPayment = false,
    this.precheckAt,
    this.training = false,
    this.serviceOff = false,
    this.receiptPrinted = false,
    this.fiscalReceiptPrinted = false,
    this.tipsCash = 0,
    this.tipsCard = 0,
    this.refunded = false,
    this.refundedAt,
    this.refundCashOut = false,
    this.reopenedTo = '',
    this.reopenedFrom = '',
    this.refundOf = '',
    this.partRefunds = const [],
    this.loyaltyClientUid = '',
  })  : _guestContact = guestContact,
        _employeeName = employeeName,
        _customerPhone = customerPhone,
        _deliveryAddress = deliveryAddress,
        _courierName = courierName,
        _courierPhone = courierPhone,
        _customerName = customerName,
        _deliveryComment = deliveryComment;

  factory SessionModel.fromDoc(DocumentSnapshot doc) {
    final data = doc.data() as Map<String, dynamic>? ?? {};
    final start = data['startTime'];
    final end = data['plannedEnd'];
    final now = DateTime.now();
    return SessionModel(
      id: doc.id,
      tableId: asText(data['tableId']),
      tableName: asText(data['tableName']),
      employeeName: asText(data['employeeName']),
      employeeId: asText(data['employeeId']),
      guestTag: asText(data['guestTag']),
      guests: (asNum(data['guests'])?.toInt() ?? 0).clamp(0, 99),
      startTime: start is Timestamp ? start.toDate() : now,
      plannedEnd: end is Timestamp ? end.toDate() : now,
      refillCount: data['refillCount'] ?? 0,
      refillHistory: asList(data['refillHistory'])
          .whereType<Map>()
          .map((e) => RefillEvent.fromMap(Map<String, dynamic>.from(e)))
          .toList(),
      discountCardId: data['discountCardId'],
      discountPercent: clampPercent(data['discountPercent']),
      orderItems: asList(data['orderItems'])
          .whereType<Map>()
          .map((e) => OrderItem.fromMap(Map<String, dynamic>.from(e)))
          .toList(),
      status: asText(data['status'], 'active'),
      closedAt: data['closedAt'] != null ? (data['closedAt'] as Timestamp).toDate() : null,
      paymentCash: (data['paymentCash'] ?? 0).toDouble(),
      paymentCard: (data['paymentCard'] ?? 0).toDouble(),
      paymentTerminal: (data['paymentTerminal'] ?? 0).toDouble(),
      terminalBank: asText(data['terminalBank']),
      paymentComp: (data['paymentComp'] ?? 0).toDouble(),
      paymentAggregator: (data['paymentAggregator'] as num?)?.toDouble() ?? 0,
      paymentDeposit: (data['paymentDeposit'] as num?)?.toDouble() ?? 0,
      paymentDebt: (data['paymentDebt'] as num?)?.toDouble() ?? 0,
      aggregator: asText(data['aggregator']),
      aggregatorName: asText(data['aggregatorName']),
      aggregatorCommission: (data['aggregatorCommission'] as num?)?.toDouble() ?? 0,
      bonusHold: BonusHold.of(data),
      billReceipt: data['billReceipt'] is Map ? Map<String, dynamic>.from(data['billReceipt'] as Map) : null,
      billReceiptNo: (data['billReceiptNo'] as num?)?.toInt() ?? 0,
      guestPaidTotal: (data['guestPaidTotal'] as num?)?.toDouble() ?? 0,
      advancePaid: (data['advancePaid'] as num?)?.toDouble() ?? 0,
      reservationId: (data['reservationId'] ?? '').toString(),
      orderType: asText(data['orderType']),
      customerPhone: asText(data['customerPhone']),
      deliveryAddress: asText(data['deliveryAddress']),
      deliveryStatus: asText(data['deliveryStatus']),
      courierNo: asNum(data['courierNo'])?.toInt() ?? 0,
      courierStage: asText(data['courierStage']),
      courierName: asText(data['courierName']),
      courierPhone: asText(data['courierPhone']),
      customerName: asText(data['customerName']),
      orderNo: asNum(data['orderNo'])?.toInt() ?? 0,
      deliveryComment: asText(data['deliveryComment']),
      source: asText(data['source']),
      channel: asText(data['channel']),
      clientUid: asText(data['clientUid']),
      payMethod: asText(data['payMethod']),
      cancelReason: asText(data['cancelReason']),
      deliveryOpen: data['deliveryOpen'] == true,
      guestContact: asText(data['guestContact']),
      closedWithoutPayment: data['closedWithoutPayment'] ?? false,
      precheckAt: data['precheckAt'] is num
          ? DateTime.fromMillisecondsSinceEpoch((data['precheckAt'] as num).toInt())
          : data['precheckAt'] is Timestamp
              ? (data['precheckAt'] as Timestamp).toDate()
              : null,
      training: data['training'] == true,
      serviceOff: data['serviceOff'] == true,
      receiptPrinted: data['receiptPrinted'] ?? false,
      fiscalReceiptPrinted: data['fiscalReceiptPrinted'] == true || _autoFiscal(data['fiscalAuto']),
      tipsCash: (data['tipsCash'] ?? 0).toDouble(),
      tipsCard: (data['tipsCard'] ?? 0).toDouble(),
      refunded: data['refunded'] ?? false,
      refundedAt: data['refundedAt'] != null ? (data['refundedAt'] as Timestamp).toDate() : null,
      refundCashOut: data['refundCashOut'] == true,
      reopenedTo: asText(data['reopenedTo']),
      reopenedFrom: asText(data['reopenedFrom']),
      refundOf: asText(data['refundOf']),
      partRefunds: [for (final x in asList(data['partRefunds']).whereType<Map>()) Map<String, dynamic>.from(x)],
      loyaltyClientUid: asText(data['loyaltyClientUid']),
    );
  }

  Map<String, dynamic> toMap() {
    return {
      'tableId': tableId,
      'tableName': tableName,
      if (Pd.mirror) 'employeeName': employeeName,
      'employeeId': employeeId,
      'guestTag': guestTag,
      if (guests > 0) 'guests': guests,
      if (orderType.isNotEmpty) 'orderType': orderType,
      if (Pd.mirror && customerPhone.isNotEmpty) 'customerPhone': customerPhone,
      if (Pd.mirror && deliveryAddress.isNotEmpty) 'deliveryAddress': deliveryAddress,
      if (orderType.isNotEmpty) 'deliveryStatus': deliveryStatus.isEmpty ? 'new' : deliveryStatus,
      if (Pd.mirror && courierName.isNotEmpty) 'courierName': courierName,
      if (Pd.mirror && courierPhone.isNotEmpty) 'courierPhone': courierPhone,
      if (Pd.mirror && customerName.isNotEmpty) 'customerName': customerName,
      if (orderNo > 0) 'orderNo': orderNo,
      if (Pd.mirror && deliveryComment.isNotEmpty) 'deliveryComment': deliveryComment,
      if (source.isNotEmpty) 'source': source,
      if (clientUid.isNotEmpty) 'clientUid': clientUid,
      if (payMethod.isNotEmpty) 'payMethod': payMethod,
      // Новый заказ с собой/доставка — в работе, пока его не вручат.
      if (orderType.isNotEmpty) 'deliveryOpen': deliveryOpen || !DeliveryFlow.isFinal(orderType, deliveryStatus),
      'startTime': Timestamp.fromDate(startTime),
      'plannedEnd': Timestamp.fromDate(plannedEnd),
      'refillCount': refillCount,
      'refillHistory': refillHistory.map((e) => e.toMap()).toList(),
      'discountCardId': discountCardId,
      'discountPercent': discountPercent,
      'orderItems': orderItems.map((e) => e.toMap()).toList(),
      'status': status,
      'closedAt': closedAt != null ? Timestamp.fromDate(closedAt!) : null,
      'paymentCash': paymentCash,
      'paymentCard': paymentCard,
      'paymentTerminal': paymentTerminal,
      if (terminalBank.isNotEmpty) 'terminalBank': terminalBank,
      'paymentComp': paymentComp,
      if (paymentAggregator > 0) 'paymentAggregator': paymentAggregator,
      if (paymentDeposit > 0) 'paymentDeposit': paymentDeposit,
      if (paymentDebt > 0) 'paymentDebt': paymentDebt,
      if (aggregator.isNotEmpty) 'aggregator': aggregator,
      if (aggregatorName.isNotEmpty) 'aggregatorName': aggregatorName,
      if (paymentAggregator > 0) 'aggregatorCommission': aggregatorCommission,
      if (Pd.mirror) 'guestContact': guestContact,
      'closedWithoutPayment': closedWithoutPayment,
      if (precheckAt != null) 'precheckAt': precheckAt!.millisecondsSinceEpoch,
      if (training) 'training': true,
      'receiptPrinted': receiptPrinted,
      'fiscalReceiptPrinted': fiscalReceiptPrinted,
      'tipsCash': tipsCash,
      'tipsCard': tipsCard,
      'refunded': refunded,
      'refundedAt': refundedAt != null ? Timestamp.fromDate(refundedAt!) : null,
      'refundCashOut': refundCashOut,
    };
  }

  double get orderTotal => toKop(orderItems.fold(0.0, (acc, item) => acc + item.total));

  /// Скидка — только на позиции, которые можно удешевлять (кальяны по
  /// умолчанию нет, см. PromoPolicy).
  double get promoBase => PromoPolicy.promoBase(orderItems);
  double get totalWithDiscount =>
      billAfterDiscount(total: orderTotal, promoBase: promoBase, percent: discountPercent);

  /// Сумма, фактически принятая при оплате (нал + карта + терминал + агрегатор
  /// + за счёт заведения).
  double get paymentTotal =>
      paymentCash + paymentCard + paymentTerminal + paymentAggregator + paymentComp + paymentDeposit + paymentDebt;

  /// Сколько агрегатор переведёт заведению за этот чек (за вычетом комиссии).
  double get aggregatorPayout => paymentAggregator * (1 - aggregatorCommission.clamp(0, 100) / 100);

  Duration get remaining => plannedEnd.difference(DateTime.now());
}

/// Номер заказа: порядковый, а если его нет (старый заказ) — последние 4
/// знака id. Тот же расчёт — saas-gateway (orderLabel) и веб-версия гостя.
String orderNumberLabel(String id, int orderNo) {
  if (orderNo > 0) return '$orderNo';
  return id.length <= 4 ? id.toUpperCase() : id.substring(id.length - 4).toUpperCase();
}

/// Сколько штук каждой позиции меню в счёте.
Map<String, int> qtyByItem(Iterable<OrderItem> items) {
  final out = <String, int>{};
  for (final i in items) {
    if (i.menuItemId.isNotEmpty) out[i.menuItemId] = (out[i.menuItemId] ?? 0) + i.qty;
  }
  return out;
}
