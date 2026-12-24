import 'package:cloud_firestore/cloud_firestore.dart';
import '../../build_info.dart';
import '../app_scope.dart';
import '../purchase_service.dart';
import 'venue_facts.dart';
import '../../models/client_models.dart';
import '../../models/inventory_models.dart';
import '../../models/menu_models.dart';
import '../../models/reservation_model.dart';
import '../../models/session_model.dart';
import '../../models/staff_shift_model.dart';
import '../../models/table_model.dart';
import '../../utils/happy_price.dart';
import '../../utils/promo_policy.dart';
import '../../utils/table_label.dart';
import '../people_directory.dart';
import '../../utils/parse.dart';

/// Сборка компактного текстового контекста для ИИ-агентов.
///
/// Принцип: модели отдаём не «сырые» документы, а сжатую выжимку —
/// так дешевле по токенам (tooken.club считает именно их) и точнее ответ.
/// Ни телефоны гостей, ни ключи, ни персональные данные в промпт не идут.
class AiContextService {

  String money(num v) => '${v.toStringAsFixed(0)} ₽';

  /// Вместо имени гостя — только первая буква: ИИ-шлюз находится у
  /// стороннего провайдера (часто за рубежом), а имя с временем брони —
  /// уже персональные данные (152-ФЗ). Для рассадки буквы достаточно.
  static String guestAlias(String name) {
    final t = name.trim();
    if (t.isEmpty) return 'гость';
    return 'гость ${String.fromCharCode(t.runes.first).toUpperCase()}.';
  }

  static final _phoneLike = RegExp(r'\+?\d(?:[\s\-()]*\d){5,}');
  static final _emailLike = RegExp(r'[\w.+\-]+@[\w\-]+(?:\.[\w\-]+)+');

  /// Комментарии к броням пишут гости и персонал — там бывают телефоны
  /// и почта. Перед отправкой в ИИ вырезаем их.
  static String scrubContacts(String text) => text
      .replaceAll(_emailLike, '[почта скрыта]')
      .replaceAll(_phoneLike, '[телефон скрыт]');

  // ---------- ФАКТЫ ДЛЯ ИИ (SaaS, см. VenueFacts) ----------

  Future<List<SessionModel>> _checks(DateTime from, DateTime to) async => (await AppScope.col('sessions')
          .where('closedAt', isGreaterThanOrEqualTo: Timestamp.fromDate(from))
          .where('closedAt', isLessThan: Timestamp.fromDate(to))
          .get())
      .docs
      .map(SessionModel.fromDoc)
      .toList();

  /// Продажи и такой же прошлый отрезок: рост и падение считает касса.
  Future<String> salesFacts(DateTime from, DateTime to, {AiPseudonyms? staff}) async {
    final both = await Future.wait([_checks(from, to), _checks(from.subtract(to.difference(from)), from)]);
    return VenueFacts.sales(now: both[0], before: both[1], from: from, to: to, alias: staff?.of);
  }

  Future<String> menuFacts(DateTime from, DateTime to) async {
    final parts = await Future.wait([_checks(from, to), AppScope.col('menuItems').get(), _stockMap()]);
    return VenueFacts.menu(
      now: parts[0] as List<SessionModel>,
      menu: (parts[1] as QuerySnapshot<Map<String, dynamic>>).docs.map(MenuItem.fromDoc).toList(),
      stock: parts[2] as Map<String, InventoryItem>,
      days: (to.difference(from).inHours / 24).round().clamp(1, 400),
    );
  }

  Future<String> loadFacts(DateTime from, DateTime to) async =>
      VenueFacts.load(list: await _checks(from, to), from: from, to: to);

  Future<String> controlFacts(DateTime from, DateTime to, AiPseudonyms staff) async =>
      VenueFacts.control(await _checks(from, to), staff.of);

  /// Меню под вопрос — см. [VenueFacts.menuFor].
  Future<String> menuFor(String talk, {bool forGuest = true}) async {
    final both = await Future.wait([AppScope.col('menuCategories').orderBy('order').get(), AppScope.col('menuItems').get()]);
    // Раздел вне своих часов («Завтраки» вечером) ИИ не должен предлагать.
    final now = HappyPrices.clock();
    final byId = {for (final d in both[0].docs) d.id: MenuCategory.fromDoc(d)};
    String title(MenuCategory c) {
      final h = c.serve ?? byId[c.parentId]?.serve;
      return h == null ? c.name : '${c.name} (подают ${h.label}${h.matches(now) ? '' : ', сейчас НЕ подают'})';
    }

    final cats = {for (final c in byId.values) c.id: title(c)};
    final order = cats.keys.toList();
    final items = both[1].docs.map(MenuItem.fromDoc).toList()
      ..sort((a, b) => order.indexOf(a.categoryId).compareTo(order.indexOf(b.categoryId)));
    return VenueFacts.menuFor(talk, [for (final i in items) (i, cats[i.categoryId] ?? '')], forGuest: forGuest);
  }

  static final _hallRe = RegExp(r'стол|зал|свобод|занят|посад|пересад|рассад|счет|чек|гост|сид|ждет|ждут|кто |время|загру|смен');
  static final _bookRe = RegExp(r'брон|резерв|придут|посад|рассад|свобод|вечер|приш');
  static final _stockRe2 = RegExp(r'склад|остат|законч|заканч|мало|хват|заказат|докуп|закуп|стоп|приход|продукт');
  static final _menuRe = RegExp(
      r'меню|блюд|напит|коктейл|вин|пив|кофе|чай|десерт|закуск|салат|суп|горяч|предлож|посовет|порекоменд|подать|соче|аллерг|состав|веган|постн|остр|безалкогол|алкогол|цен|стоит|рубл|перекус|сладк|хит|популярн|дет|завтрак');

  /// Что ассистенту зала нужно для этого вопроса: про бронь — брони, про
  /// блюда — меню, про склад — чего не хватает. Раньше уходило одно и то же
  /// на любой вопрос, а меню ассистент не видел вовсе.
  Future<String> staffContext(String question, {String before = ''}) async {
    final q = question.toLowerCase().replaceAll('ё', 'е');
    // Короткое продолжение («а завтра?») — по смыслу прошлого вопроса.
    final talk = q.split(' ').length <= 4 ? '${before.toLowerCase().replaceAll('ё', 'е')} $q' : q;
    final menu = _menuRe.hasMatch(talk), stock = _stockRe2.hasMatch(talk), book = _bookRe.hasMatch(talk);
    final hall = _hallRe.hasMatch(talk) || !(menu || stock || book);
    Future<String> part(bool on, String title, Future<String> Function() f) async {
      if (!on) return '';
      final t = await f().timeout(const Duration(seconds: 10), onTimeout: () => '').catchError((Object _) => '');
      return t.isEmpty ? '' : '$title:\n$t';
    }

    final parts = await Future.wait([
      part(menu, 'МЕНЮ', () => menuFor(talk, forGuest: false)),
      part(hall, 'ЗАЛ СЕЙЧАС', hallSnapshot),
      part(book, 'БРОНИ', reservationsSnapshot),
      part(stock, 'СКЛАД И ЗАКУПКА', () => purchasePlan(days: 3)),
    ]);
    return parts.where((p) => p.isNotEmpty).join('\n\n');
  }

  // ---------- МЕНЮ ----------

  /// Меню в виде «Категория → позиция, цена, граммовка».
  /// [onlyAvailable] — не показывать ИИ позиции из стоп-листа, иначе он
  /// порекомендует то, чего нет.
  Future<String> menuSnapshot({bool onlyAvailable = true, int limit = 200}) async {
    final cats = await AppScope.col('menuCategories').orderBy('order').get();
    final items = await AppScope.col('menuItems').get();

    final byCat = <String, List<MenuItem>>{};
    for (final doc in items.docs) {
      final item = MenuItem.fromDoc(doc);
      if (onlyAvailable && !item.available) continue;
      byCat.putIfAbsent(item.categoryId, () => []).add(item);
    }

    final buf = StringBuffer();
    var count = 0;
    for (final catDoc in cats.docs) {
      final cat = MenuCategory.fromDoc(catDoc);
      final list = byCat[cat.id] ?? const [];
      if (list.isEmpty) continue;
      buf.writeln('## ${cat.name}');
      for (final i in list) {
        if (count++ >= limit) break;
        final weight = i.weight > 0 ? ', ${i.weightUnit.formatWithLabel(i.weight)}' : '';
        // Табак помечаем, чтобы ИИ не советовал его сам и не называл хитом.
        final tobacco = PromoPolicy.menuTobacco(i, cat.name);
        final hit = tobacco
            ? ', табак — только по вопросу гостя'
            : (i.popularRank > 0 ? ', хит продаж №${i.popularRank}' : '');
        final desc = i.description.isNotEmpty ? '. Состав: ${i.description}' : '';
        buf.writeln('- ${i.name} — ${money(i.price)}$weight$hit [id:${i.id}]$desc');
      }
    }
    return buf.toString();
  }

  // ---------- БЛЮДА: СОСТАВ, СЕБЕСТОИМОСТЬ, СТОП-ЛИСТ, ДОПРОДАЖА ----------

  Future<Map<String, InventoryItem>> _stockMap() async {
    final snap = await AppScope.col('inventoryItems').get();
    return {for (final d in snap.docs) d.id: InventoryItem.fromDoc(d)};
  }

  static String _amount(double v, InventoryUnit u) =>
      '${v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toStringAsFixed(1).replaceAll('.', ',')} ${u.label}';

  /// Состав блюда: описание, выход, техкарта (продукты склада и сколько на
  /// порцию), модификаторы с доплатами. [withCost] — себестоимость и фудкост
  /// (только персоналу). Ищет по id или по части названия.
  Future<String> dishDetails(String query, {bool withCost = false}) async {
    final q = query.trim().toLowerCase();
    if (q.isEmpty) return 'Укажите блюдо: название или id.';
    final items = (await AppScope.col('menuItems').get()).docs.map(MenuItem.fromDoc).toList();
    final hit = items.where((i) => i.id == query.trim()).toList();
    final found = hit.isNotEmpty ? hit : items.where((i) => i.name.toLowerCase().contains(q)).take(3).toList();
    if (found.isEmpty) return 'Блюда «$query» нет в меню.';
    final stock = await _stockMap();
    final buf = StringBuffer();
    for (final i in found) {
      buf.writeln('## ${i.name} — ${money(i.price)}${i.available ? '' : ' (сейчас в стоп-листе)'}');
      if (i.weight > 0) buf.writeln('Выход: ${_amount(i.weight, i.weightUnit)}');
      if (i.description.isNotEmpty) buf.writeln('Описание и состав от заведения: ${i.description}');
      final lines = i.isComposite
          ? [for (final c in i.components) if (c.inventoryItemId.isNotEmpty) c]
          : i.linesFor(stock);
      if (lines.isNotEmpty) {
        final n = i.recipePortions < 1 ? 1 : i.recipePortions;
        buf.writeln('Техкарта${n > 1 ? ' (на $n порц.)' : ''}:');
        for (final c in lines) {
          final inv = stock[c.inventoryItemId];
          buf.writeln('- ${inv?.name ?? 'продукт склада'}: ${_amount(c.weight, c.weightUnit)}'
              '${c.lossPercent > 0 ? ' (отход ${percentText(c.lossPercent)}%)' : ''}');
        }
      } else if (i.description.isEmpty) {
        buf.writeln('Состав не заполнен — уточните у кухни, не придумывайте.');
      }
      for (final g in i.modifierGroups) {
        buf.writeln('Модификаторы «${g.name}»: ${g.options.map((o) => o.price > 0 ? '${o.name} +${money(o.price)}' : o.name).join(', ')}');
      }
      if (withCost) {
        final cost = i.costPrice(stock);
        final fc = i.foodCostPercent(stock);
        buf.writeln(cost == null
            ? 'Себестоимость: не посчитать — нет техкарты или цены закупки у продукта.'
            : 'Себестоимость порции: ${money(cost)} · фудкост ${fc!.toStringAsFixed(0)}% · наценка ${money(i.price - cost)}');
      }
    }
    return buf.toString();
  }

  /// Фудкост меню: самые «тяжёлые» по себестоимости блюда и те, где её не
  /// посчитать. [over] — порог, %, выше которого блюдо в зоне внимания.
  Future<String> foodCostReport({double over = 35}) async {
    final items = (await AppScope.col('menuItems').get()).docs.map(MenuItem.fromDoc).where((i) => i.price > 0).toList();
    final stock = await _stockMap();
    final rows = <(MenuItem, double, double)>[];
    var unknown = 0;
    for (final i in items) {
      final c = i.costPrice(stock);
      if (c == null) {
        unknown++;
        continue;
      }
      rows.add((i, c, c / i.price * 100));
    }
    if (rows.isEmpty) return 'Себестоимость не посчитать ни по одному блюду: заполните техкарты и цены закупки на складе.';
    rows.sort((a, b) => b.$3.compareTo(a.$3));
    final avg = rows.fold<double>(0, (a, r) => a + r.$3) / rows.length;
    final buf = StringBuffer('Средний фудкост: ${avg.toStringAsFixed(0)}% по ${rows.length} блюдам'
        '${unknown > 0 ? ' (ещё $unknown без техкарты или цен закупки)' : ''}.\n');
    final high = rows.where((r) => r.$3 >= over).take(15).toList();
    buf.writeln(high.isEmpty ? 'Блюд с фудкостом от ${over.toStringAsFixed(0)}% нет.' : 'Фудкост от ${over.toStringAsFixed(0)}%:');
    for (final r in high) {
      buf.writeln('- ${r.$1.name}: себестоимость ${money(r.$2)} при цене ${money(r.$1.price)} — ${r.$3.toStringAsFixed(0)}%');
    }
    final low = rows.reversed.take(5).toList();
    buf.writeln('Самые выгодные: ${low.map((r) => '${r.$1.name} ${r.$3.toStringAsFixed(0)}%').join(', ')}');
    return buf.toString();
  }

  /// Стоп-лист: что сейчас не продаётся и почему (продукт закончился).
  Future<String> stopList() async {
    final items = (await AppScope.col('menuItems').get()).docs.map(MenuItem.fromDoc).toList();
    final off = items.where((i) => !i.available).toList();
    final stock = await _stockMap();
    final buf = StringBuffer();
    buf.writeln(off.isEmpty ? 'В стоп-листе ничего нет.' : 'В стоп-листе (${off.length}):');
    for (final i in off.take(40)) {
      buf.writeln('- ${i.name}');
    }
    // Ещё в меню, но продукта по техкарте нет на складе — скоро в стоп.
    final risky = <String>[];
    for (final i in items.where((i) => i.available)) {
      for (final c in i.linesFor(stock)) {
        final inv = stock[c.inventoryItemId];
        if (inv != null && inv.active && inv.quantity <= 0) {
          risky.add('${i.name} (нет «${inv.name}»)');
          break;
        }
      }
    }
    if (risky.isNotEmpty) buf.writeln('Продаётся, но продукта нет на складе: ${risky.take(20).join(', ')}');
    return buf.toString();
  }

  /// Что закупить: продукты ниже минимума и сколько взять, чтобы
  /// остаток стал двойным минимумом; с ценой закупки — примерная сумма.
  /// Заявку считает касса (стопы, порог, расход) — ИИ только объясняет её.
  Future<String> purchasePlan({int days = 7}) async {
    final p = (await PurchaseData.load()).plan(days);
    if (p.lines.isEmpty) return 'Докупать нечего: продуктов хватает на все блюда и на $days дн. по расходу.';
    final buf = StringBuffer('Заявка на $days дн. (посчитала касса, количества не менять):\n');
    for (final l in p.lines.take(80)) {
      buf.writeln('- ${l.item.name}: осталось ${_amount(l.item.quantity, l.item.unit)}'
          '${l.perDay > 0 ? ', расход ${_amount(l.perDay, l.item.unit)} в день' : ''}'
          '${l.daysLeft != null ? ', хватит на ${l.daysLeft} дн.' : ''} → взять ${l.amountText}'
          '${l.cost > 0 ? ' ≈ ${money(l.cost)}' : ''}'
          '${l.supplier.isEmpty ? '' : ', поставщик ${l.supplier}'}'
          '${l.dishes.isEmpty ? '' : '; без него не продать: ${l.dishes.take(5).join(', ')}'}');
    }
    if (p.cook.isNotEmpty) {
      buf.writeln('Приготовить заготовки: ${p.cook.map((c) => '${c.$1.name} ${_amount(c.$2, c.$1.unit)}').join(', ')}.');
    }
    if (p.stopped.isNotEmpty) buf.writeln('Сейчас не продать (${p.stopped.length}): ${p.stopped.take(30).join(', ')}.');
    if (p.cost > 0) buf.writeln('Примерно на ${money(p.cost)} по последним ценам закупки.');
    return buf.toString();
  }

  Future<String> reorderList() async {
    if (kSaasMode) return purchasePlan(days: 3);
    final items = (await _stockMap()).values.where((i) => i.active && i.minQuantity > 0 && i.quantity <= i.minQuantity).toList()
      ..sort((a, b) => (a.quantity / a.minQuantity).compareTo(b.quantity / b.minQuantity));
    if (items.isEmpty) return 'Всё выше минимума — закупать срочно нечего.';
    final buf = StringBuffer('Закупить (до двойного минимума):\n');
    var total = 0.0;
    for (final i in items.take(40)) {
      final need = i.minQuantity * 2 - i.quantity;
      final sum = i.costPrice > 0 ? i.costOf(need, i.unit) : 0.0;
      total += sum;
      buf.writeln('- ${i.name}: остаток ${_amount(i.quantity, i.unit)}, мин. ${_amount(i.minQuantity, i.unit)} → взять ${_amount(need, i.unit)}'
          '${sum > 0 ? ' ≈ ${money(sum)}' : ''}');
    }
    if (total > 0) buf.writeln('Примерно на ${money(total)} по последним ценам закупки.');
    return buf.toString();
  }

  /// Допродажа к столу: популярные позиции из категорий, которых в чеке
  /// ещё нет (табак сами не предлагаем — PromoPolicy).
  Future<String> upsellFor(String sessionId) async {
    if (sessionId.isEmpty) return 'Откройте экран стола — подскажу, что предложить к этому заказу.';
    final doc = await AppScope.col('sessions').doc(sessionId).get();
    if (!doc.exists) return 'Чек не найден.';
    final session = SessionModel.fromDoc(doc);
    final cats = {for (final c in (await AppScope.col('menuCategories').get()).docs) c.id: MenuCategory.fromDoc(c)};
    final items = (await AppScope.col('menuItems').get()).docs.map(MenuItem.fromDoc).where((i) => i.available).toList();
    final inCheck = session.orderItems.map((o) => o.menuItemId).toSet();
    final usedCats = items.where((i) => inCheck.contains(i.id)).map((i) => i.categoryId).toSet();
    final pool = items.where((i) => !inCheck.contains(i.id) && !usedCats.contains(i.categoryId)
        && !PromoPolicy.menuTobacco(i, cats[i.categoryId]?.name ?? '')).toList()
      ..sort((a, b) => (a.popularRank > 0 ? a.popularRank : 999).compareTo(b.popularRank > 0 ? b.popularRank : 999));
    final pick = <MenuItem>[];
    final seen = <String>{};
    for (final i in pool) {
      if (seen.add(i.categoryId)) pick.add(i);
      if (pick.length >= 4) break;
    }
    if (pick.isEmpty) return 'В чеке уже есть всё основное — можно предложить десерт или напиток на выбор гостя.';
    final buf = StringBuffer('В чеке: ${session.orderItems.isEmpty ? 'пока пусто' : session.orderItems.map((o) => o.displayName).take(8).join(', ')}.\n');
    buf.writeln('Предложить:');
    for (final i in pick) {
      buf.writeln('- ${i.name} — ${money(i.price)} (${cats[i.categoryId]?.name ?? 'меню'}${i.popularRank > 0 ? ', хит №${i.popularRank}' : ''}) [id:${i.id}]');
    }
    return buf.toString();
  }

  // ---------- СКЛАД ----------

  Future<String> stockSnapshot({bool onlyProblems = false}) async {
    final snap = await AppScope.col('inventoryItems').get();
    final items = snap.docs.map(InventoryItem.fromDoc).toList();

    final buf = StringBuffer();
    for (final i in items) {
      final low = i.minQuantity > 0 && i.quantity <= i.minQuantity;
      if (onlyProblems && !low) continue;
      buf.writeln(
        '- ${i.name}: ${i.unit.formatWithLabel(i.quantity)}'
        '${i.minQuantity > 0 ? ' (мин. ${i.unit.formatWithLabel(i.minQuantity)})' : ''}'
        '${low ? ' ← НИЖЕ МИНИМУМА' : ''}',
      );
    }
    return buf.isEmpty ? 'Склад в норме.' : buf.toString();
  }

  // ---------- ЗАЛ ПРЯМО СЕЙЧАС ----------

  /// Столы для гостя: места, зона и занят ли сейчас — без имён гостей,
  /// сумм и таймеров других столов.
  Future<String> tablesForGuest() async {
    final snap = await AppScope.col('tables').get();
    final tables = snap.docs.map(TableModel.fromDoc).where((t) => !t.isTakeaway).toList()
      ..sort((a, b) => a.name.compareTo(b.name));
    if (tables.isEmpty) return 'Столы не заведены.';
    return tables.map((t) {
      final busy = t.activeSessionIds.isNotEmpty || t.status == 'occupied';
      final zone = t.zone.isNotEmpty ? ', зона «${t.zone}»' : '';
      return '- ${t.name} (${seatsLabel(t.seats)}$zone): ${busy ? 'сейчас занят' : 'сейчас свободен'}';
    }).join('\n');
  }

  Future<String> hallSnapshot() async {
    final tablesSnap = await AppScope.col('tables').get();
    final tables = tablesSnap.docs.map(TableModel.fromDoc).where((t) => !t.isTakeaway).toList();

    final sessionsSnap =
        await AppScope.col('sessions').where('status', isEqualTo: 'active').get();
    final sessions = sessionsSnap.docs.map(SessionModel.fromDoc).toList();
    final byTable = <String, List<SessionModel>>{};
    for (final s in sessions) {
      byTable.putIfAbsent(s.tableId, () => []).add(s);
    }

    final buf = StringBuffer('Время: ${DateTime.now()}\n');
    for (final t in tables) {
      final list = byTable[t.id] ?? const [];
      if (list.isEmpty) {
        buf.writeln('- ${t.name} (${seatsLabel(t.seats)}): свободен');
      } else {
        for (final s in list) {
          final left = s.remaining.inMinutes;
          buf.writeln(
            '- ${t.name} (${seatsLabel(t.seats)}): занят, счёт ${money(s.orderTotal)}, '
            'до конца $left мин, перезабивок ${s.refillCount}'
            '${s.guestTag.isNotEmpty ? ', ${guestAlias(s.guestTag)}' : ''}',
          );
        }
      }
    }
    return buf.toString();
  }

  // ---------- БРОНИ ----------

  Future<String> reservationsSnapshot({int hours = 12}) async {
    final now = DateTime.now();
    final snap = await AppScope.col('reservations')
        .where('startTime', isGreaterThanOrEqualTo: Timestamp.fromDate(now))
        .where('startTime', isLessThan: Timestamp.fromDate(now.add(Duration(hours: hours))))
        .orderBy('startTime')
        .get();

    final list = snap.docs.map(ReservationModel.fromDoc).toList();
    if (list.isEmpty) return 'Броней на ближайшие $hours ч нет.';

    final buf = StringBuffer();
    for (final r in list) {
      buf.writeln(
        '- [id ${r.id}] ${r.startTime.hour.toString().padLeft(2, '0')}:'
        '${r.startTime.minute.toString().padLeft(2, '0')} '
        '${guestAlias(r.guestName)}, ${r.guestsCount} чел, стол ${r.tableName.isEmpty ? '—' : r.tableName}, '
        '${r.status.label}${r.comment.isNotEmpty ? ', «${scrubContacts(r.comment)}»' : ''}',
      );
    }
    return buf.toString();
  }

  // ---------- ПРОДАЖИ ----------

  /// Агрегат по закрытым чекам за период — основа для ИИ-аналитики.
  Future<String> salesSnapshot({required DateTime from, required DateTime to}) async {
    // Фильтр только по дате: связка status + closedAt потребовала бы
    // составного индекса Firestore, который пришлось бы создавать руками.
    // Статус и возвраты отсеиваем уже на устройстве — чеков за период
    // немного, и это дешевле, чем ручная настройка индексов.
    final snap = await AppScope.col('sessions')
        .where('closedAt', isGreaterThanOrEqualTo: Timestamp.fromDate(from))
        .where('closedAt', isLessThan: Timestamp.fromDate(to))
        .get();

    final sessions = snap.docs
        .map(SessionModel.fromDoc)
        .where((s) => s.status == 'closed' && !s.refunded)
        .toList();
    if (sessions.isEmpty) return 'Закрытых чеков за период нет.';

    var revenue = 0.0;
    var cash = 0.0, card = 0.0, terminal = 0.0, comp = 0.0, aggregator = 0.0;
    final byItem = <String, ({int qty, double sum})>{};
    final byHour = <int, double>{};
    var refills = 0;

    for (final s in sessions) {
      revenue += s.paymentTotal;
      cash += s.paymentCash;
      card += s.paymentCard;
      terminal += s.paymentTerminal;
      comp += s.paymentComp;
      aggregator += s.paymentAggregator;
      refills += s.refillCount;
      final h = (s.closedAt ?? s.startTime).hour;
      byHour[h] = (byHour[h] ?? 0) + s.paymentTotal;
      for (final i in s.orderItems) {
        final prev = byItem[i.name] ?? (qty: 0, sum: 0.0);
        byItem[i.name] = (qty: prev.qty + i.qty, sum: prev.sum + i.total);
      }
    }

    final top = byItem.entries.toList()..sort((a, b) => b.value.sum.compareTo(a.value.sum));
    final hours = byHour.entries.toList()..sort((a, b) => b.value.compareTo(a.value));

    final buf = StringBuffer()
      ..writeln('Период: ${from.toIso8601String()} — ${to.toIso8601String()}')
      ..writeln('Чеков: ${sessions.length}')
      ..writeln('Выручка: ${money(revenue)}')
      ..writeln('Средний чек: ${money(revenue / sessions.length)}')
      ..writeln('Перезабивок всего: $refills')
      ..writeln('Оплаты — нал ${money(cash)}, карта ${money(card)}, '
          'терминал ${money(terminal)}, за счёт заведения ${money(comp)}'
          '${aggregator > 0 ? ', агрегаторы доставки ${money(aggregator)}' : ''}')
      ..writeln('ТОП-15 позиций по выручке:');
    for (final e in top.take(15)) {
      buf.writeln('- ${e.key}: ${e.value.qty} шт, ${money(e.value.sum)}');
    }
    buf.writeln('Аутсайдеры (продавались, но мало):');
    for (final e in top.reversed.take(8)) {
      buf.writeln('- ${e.key}: ${e.value.qty} шт, ${money(e.value.sum)}');
    }
    buf.writeln('Выручка по часам (топ-5): '
        '${hours.take(5).map((e) => '${e.key}:00 — ${money(e.value)}').join('; ')}');

    return buf.toString();
  }

  // ---------- ГОСТЬ ----------

  /// Обезличенный портрет гостя для персональных рекомендаций.
  /// Телефон и полное имя в промпт не передаются.
  Future<String> guestSnapshot(String clientUid) async {
    final doc = await AppScope.loyaltyCol('clients').doc(clientUid).get();
    if (!doc.exists) return 'Новый гость, истории нет.';
    final p = ClientProfile.fromDoc(doc);

    // Список любимых позиций — best-effort: если индекс Firestore для
    // status+closedAt ещё строится или временно недоступен, гостю не
    // должно быть видно «Консьерж недоступен» из-за этого одного поля —
    // просто отвечаем без истории заказов.
    var top = const <MapEntry<String, int>>[];
    try {
      final past = await AppScope.col('sessions')
          .where('status', isEqualTo: 'closed')
          .orderBy('closedAt', descending: true)
          .limit(60)
          .get();

      final favNames = <String, int>{};
      for (final d in past.docs) {
        final s = SessionModel.fromDoc(d);
        if (s.guestTag.isEmpty || s.guestTag != p.name) continue;
        for (final i in s.orderItems) {
          favNames[i.name] = (favNames[i.name] ?? 0) + i.qty;
        }
      }
      top = favNames.entries.toList()..sort((a, b) => b.value.compareTo(a.value));
    } catch (_) {
      // Индекс не готов / нет сети — не роняем весь ответ ИИ из-за этого.
    }

    return [
      'Уровень: ${p.tier}, визитов ${p.visits}, бонусов ${p.bonusBalance.toStringAsFixed(0)}',
      if (p.aiProfile.isNotEmpty) 'Заметки о вкусах: ${p.aiProfile}',
      if (top.isNotEmpty) 'Часто заказывает: ${top.take(8).map((e) => '${e.key} (${e.value})').join(', ')}',
    ].join('\n');
  }

  // ---------- ОТЗЫВЫ ----------

  Future<String> reviewsSnapshot({int limit = 60}) async {
    final snap = await AppScope.col('reviews')
        .orderBy('createdAt', descending: true)
        .limit(limit)
        .get();
    if (snap.docs.isEmpty) return 'Отзывов пока нет.';
    final buf = StringBuffer();
    for (final d in snap.docs) {
      final r = GuestReview.fromDoc(d);
      buf.writeln('- ${r.rating}/5: ${r.text.isEmpty ? '(без текста)' : scrubContacts(r.text)}');
    }
    return buf.toString();
  }
}

/// Имена сотрудников уходят в ИИ под номерами («Сотрудник №1»): провайдер
/// ИИ чаще всего за рубежом, а имя — персональные данные (152-ФЗ). В ответе
/// номера меняются обратно на имена уже на устройстве — владелец видит
/// имена, провайдер ИИ — нет.
class AiPseudonyms {
  final _byName = <String, int>{};

  String of(String name) {
    final n = name.trim();
    if (n.isEmpty) return 'сотрудник без имени';
    return 'Сотрудник №${_byName.putIfAbsent(n, () => _byName.length + 1)}';
  }

  static final _alias = RegExp(r'([Сс]отрудник([а-яё]*))\s*№\s*(\d+)');

  /// «Сотрудник №1» → «Анна»: соответствие для разбора, который считает
  /// сервер, — имена подставляются уже на кассе ([restoreWith]).
  Map<String, String> get aliases => {for (final e in _byName.entries) 'Сотрудник №${e.value}': e.key};

  static String restoreWith(String text, Map<String, String> aliases) {
    if (aliases.isEmpty) return text;
    return text.replaceAllMapped(_alias, (m) {
      final name = aliases['Сотрудник №${m[3]}'];
      if (name == null) return m[0]!;
      return m[2]!.isEmpty ? name : '${m[1]} $name';
    });
  }

  /// «Сотрудник №1» → «Анна»; в косвенном падеже слово остаётся, чтобы
  /// фраза читалась: «Сотруднику №1 помочь» → «Сотруднику Анна помочь».
  String restore(String text) {
    if (_byName.isEmpty) return text;
    final names = {for (final e in _byName.entries) e.value: e.key};
    return text.replaceAllMapped(_alias, (m) {
      final name = names[int.parse(m[3]!)];
      if (name == null) return m[0]!;
      return m[2]!.isEmpty ? name : '${m[1]} $name';
    });
  }
}

/// Срез всего, что происходило в заведении за период, — для ИИ-разборов.
/// Без персональных данных: ни имён, ни телефонов, ни адресов гостей;
/// сотрудники — под номерами (AiPseudonyms); тексты отзывов и причин —
/// без телефонов и почты. Раздел, который этому устройству читать нельзя
/// (журнал кассы — только администратор), просто пропускается.
extension AiVenueDigest on AiContextService {
  static const _positions = {
    'waiter': 'официант',
    'hookah_master': 'кальянщик',
    'bartender': 'бармен',
    'universal': 'универсал',
  };
  static const _weekdays = ['пн', 'вт', 'ср', 'чт', 'пт', 'сб', 'вс'];
  static const _audit = {
    'order_item_removed': 'удаление позиции из чека',
    'order_item_voided': 'отмена позиции',
    'closed_without_payment': 'закрытие без оплаты',
    'discount_applied': 'ручная скидка',
    'refund': 'возврат',
    'timer_changed': 'изменение таймера',
    'inventory_adjusted': 'правка склада',
  };

  Future<String> venueDigest({required DateTime from, required DateTime to, required AiPseudonyms staff}) async {
    final parts = <String>[
      'Период: ${_d(from)} — ${_d(to)}',
      await _safe('ПРОДАЖИ', () => kSaasMode ? salesFacts(from, to, staff: staff) : _salesDigest(from, to, staff)),
      await _safe('СМЕНЫ ПЕРСОНАЛА', () => _shiftsDigest(from, to, staff)),
      await _safe('ЖУРНАЛ КАССЫ', () => _auditDigest(from, to, staff)),
      await _safe('БРОНИ', () => _reservationsDigest(from, to)),
      await _safe('ОТЗЫВЫ', () => _reviewsDigest(from, to)),
      await _safe('БОНУСЫ', () => _bonusDigest(from, to)),
      if (!kSaasMode) await _safe('СКЛАД (проблемы)', () => stockSnapshot(onlyProblems: true)),
      // Коротко: закупкой занимается «Закупщик», здесь важно, что теряем.
      if (kSaasMode)
        await _safe('СКЛАД', () async {
          final p = (await PurchaseData.load()).plan(3);
          if (p.lines.isEmpty) return '';
          return [
            if (p.stopped.isNotEmpty) 'Не продать, нет продуктов (${p.stopped.length}): ${p.stopped.take(12).join(', ')}',
            'Докупить: ${p.lines.take(12).map((l) => l.item.name).join(', ')}',
          ].join('\n');
        }),
    ];
    return parts.where((p) => p.isNotEmpty).join('\n\n');
  }

  /// Для «Контролёра смен»: подозрительные чеки и журнал кассы.
  Future<String> controlDigest({required DateTime from, required DateTime to, required AiPseudonyms staff}) async => [
        'Период: ${_d(from)} — ${_d(to)}',
        await _safe('ЧЕКИ', () => controlFacts(from, to, staff)),
        await _safe('ЖУРНАЛ КАССЫ', () => _auditDigest(from, to, staff)),
        await _safe('СМЕНЫ', () => _shiftsDigest(from, to, staff)),
        await _safe('ПРОДАЖИ', () => salesFacts(from, to, staff: staff)),
      ].where((p) => p.isNotEmpty).join('\n\n');

  static String _d(DateTime d) =>
      '${d.day.toString().padLeft(2, '0')}.${d.month.toString().padLeft(2, '0')} ${d.hour.toString().padLeft(2, '0')}:00';

  Future<String> _safe(String title, Future<String> Function() part) async {
    try {
      final text = (await part()).trim();
      return text.isEmpty ? '' : '$title:\n$text';
    } catch (_) {
      return '';
    }
  }

  Future<String> _salesDigest(DateTime from, DateTime to, AiPseudonyms staff) async {
    final snap = await AppScope.col('sessions')
        .where('closedAt', isGreaterThanOrEqualTo: Timestamp.fromDate(from))
        .where('closedAt', isLessThan: Timestamp.fromDate(to))
        .get();
    final all = snap.docs.map(SessionModel.fromDoc).toList();
    final closed = all.where((s) => s.status == 'closed' && !s.refunded).toList();
    if (closed.isEmpty) return 'Закрытых чеков за период нет.';

    var revenue = 0.0, cash = 0.0, card = 0.0, terminal = 0.0, comp = 0.0, online = 0.0, tips = 0.0;
    var aggregator = 0.0, aggregatorPayout = 0.0;
    var discounted = 0, minutes = 0, refills = 0;
    final byItem = <String, ({int qty, double sum})>{};
    final byHour = <int, double>{};
    final byWeekday = <int, double>{};
    final byEmployee = <String, ({int checks, double sum})>{};
    final byType = <String, ({int n, double sum})>{};
    for (final s in closed) {
      final total = s.paymentTotal;
      revenue += total;
      cash += s.paymentCash;
      card += s.paymentCard;
      terminal += s.paymentTerminal;
      comp += s.paymentComp;
      aggregator += s.paymentAggregator;
      aggregatorPayout += s.aggregatorPayout;
      online += s.guestPaidTotal;
      tips += s.tipsCash + s.tipsCard;
      refills += s.refillCount;
      if (s.discountPercent > 0) discounted++;
      final at = s.closedAt ?? s.startTime;
      byHour[at.hour] = (byHour[at.hour] ?? 0) + total;
      byWeekday[at.weekday] = (byWeekday[at.weekday] ?? 0) + total;
      if (s.closedAt != null) minutes += s.closedAt!.difference(s.startTime).inMinutes.clamp(0, 24 * 60);
      final who = staff.of(s.employeeName);
      final e = byEmployee[who] ?? (checks: 0, sum: 0.0);
      byEmployee[who] = (checks: e.checks + 1, sum: e.sum + total);
      final type = s.orderType == 'delivery' ? 'доставка' : s.orderType == 'takeaway' ? 'с собой' : 'в зале';
      final t = byType[type] ?? (n: 0, sum: 0.0);
      byType[type] = (n: t.n + 1, sum: t.sum + total);
      for (final i in s.orderItems) {
        final prev = byItem[i.name] ?? (qty: 0, sum: 0.0);
        byItem[i.name] = (qty: prev.qty + i.qty, sum: prev.sum + i.total);
      }
    }
    final refunded = all.where((s) => s.refunded).length;
    final cancelledDelivery = all.where((s) => s.deliveryStatus == 'cancelled').toList();
    final top = byItem.entries.toList()..sort((a, b) => b.value.sum.compareTo(a.value.sum));
    final hours = byHour.entries.toList()..sort((a, b) => b.value.compareTo(a.value));
    final staffTop = byEmployee.entries.toList()..sort((a, b) => b.value.sum.compareTo(a.value.sum));

    final buf = StringBuffer()
      ..writeln('Чеков: ${closed.length}, выручка ${money(revenue)}, средний чек ${money(revenue / closed.length)}')
      ..writeln('Среднее время за столом: ${(minutes / closed.length).round()} мин; перезабивок: $refills')
      ..writeln('Оплаты: нал ${money(cash)}, карта ${money(card)}, терминал ${money(terminal)}, '
          'онлайн из приложения ${money(online)}, за счёт заведения ${money(comp)}')
      ..writeln('Чаевые: ${money(tips)}; чеков со скидкой: $discounted; возвратов: $refunded')
      ..writeln('По типу: ${byType.entries.map((e) => '${e.key} — ${e.value.n} чеков, ${money(e.value.sum)}').join('; ')}');
    if (aggregator > 0) {
      buf.writeln('Агрегаторы доставки (Яндекс Еда и др.): ${money(aggregator)}, '
          'к выплате от них после комиссии ${money(aggregatorPayout)}');
    }
    if (cancelledDelivery.isNotEmpty) {
      buf.writeln('Отменённых заказов с собой и доставки: ${cancelledDelivery.length}; причины: '
          '${cancelledDelivery.map((s) => AiContextService.scrubContacts(s.cancelReason)).where((r) => r.isNotEmpty).take(8).join('; ')}');
    }
    buf.writeln('Выручка по дням недели: '
        '${(byWeekday.entries.toList()..sort((a, b) => a.key.compareTo(b.key))).map((e) => '${_weekdays[e.key - 1]} ${money(e.value)}').join(', ')}');
    buf.writeln('Пиковые часы: ${hours.take(5).map((e) => '${e.key}:00 — ${money(e.value)}').join('; ')}');
    buf.writeln('Продажи по сотрудникам: '
        '${staffTop.take(12).map((e) => '${e.key} — ${e.value.checks} чеков, ${money(e.value.sum)}').join('; ')}');
    buf.writeln('ТОП-15 позиций по выручке:');
    for (final e in top.take(15)) {
      buf.writeln('- ${e.key}: ${e.value.qty} шт, ${money(e.value.sum)}');
    }
    buf.writeln('Продаются хуже всего:');
    for (final e in top.reversed.take(8)) {
      buf.writeln('- ${e.key}: ${e.value.qty} шт, ${money(e.value.sum)}');
    }
    return buf.toString();
  }

  Future<String> _shiftsDigest(DateTime from, DateTime to, AiPseudonyms staff) async {
    final snap = await AppScope.col('staffShifts')
        .where('startedAt', isGreaterThanOrEqualTo: Timestamp.fromDate(from.subtract(const Duration(hours: 16))))
        .where('startedAt', isLessThan: Timestamp.fromDate(to))
        .get();
    final shifts = snap.docs.map(StaffShiftModel.fromDoc).where((s) => !s.cancelled).toList();
    if (shifts.isEmpty) return 'Смен за период нет.';
    final positions = <String, String>{};
    try {
      final emps = await AppScope.col('employees').get();
      for (final d in emps.docs) {
        final p = d.data()['position']?.toString() ?? '';
        final role = d.data()['role']?.toString() ?? '';
        positions[d.id] = role == 'admin' ? 'администратор' : (_positions[p] ?? 'сотрудник');
      }
    } catch (_) {}
    final byWho = <String, ({int n, double hours, int open, int manual})>{};
    for (final s in shifts) {
      final who = '${staff.of(s.employeeName)} (${positions[s.employeeId] ?? 'сотрудник'})';
      final v = byWho[who] ?? (n: 0, hours: 0.0, open: 0, manual: 0);
      byWho[who] = (
        n: v.n + 1,
        hours: v.hours + s.duration.inMinutes / 60,
        open: v.open + (s.status == 'open' ? 1 : 0),
        manual: v.manual + (s.manual ? 1 : 0),
      );
    }
    return byWho.entries
        .map((e) => '- ${e.key}: смен ${e.value.n}, ${e.value.hours.toStringAsFixed(1)} ч'
            '${e.value.open > 0 ? ', сейчас на смене' : ''}${e.value.manual > 0 ? ', правок вручную: ${e.value.manual}' : ''}')
        .join('\n');
  }

  Future<String> _auditDigest(DateTime from, DateTime to, AiPseudonyms staff) async {
    final snap = await AppScope.col('auditLog')
        .where('createdAt', isGreaterThanOrEqualTo: Timestamp.fromDate(from))
        .where('createdAt', isLessThan: Timestamp.fromDate(to))
        .get();
    if (snap.docs.isEmpty) return 'Отмен, возвратов и закрытий без оплаты не было.';
    final by = <String, ({int n, double sum})>{};
    final reasons = <String>[];
    for (final d in snap.docs) {
      final a = d.data();
      final action = _audit[a['action']] ?? a['action']?.toString() ?? '';
      final key = '$action — ${staff.of(Pd.whoName(a['employeeName']?.toString() ?? ''))}';
      final v = by[key] ?? (n: 0, sum: 0.0);
      by[key] = (n: v.n + 1, sum: v.sum + ((a['amount'] as num?)?.toDouble() ?? 0));
      final details = a['details'];
      final reason = details is Map ? (details['reason'] ?? '').toString() : '';
      if (reason.isNotEmpty && reasons.length < 10) reasons.add('$action: ${AiContextService.scrubContacts(reason)}');
    }
    final list = by.entries.toList()..sort((a, b) => b.value.sum.compareTo(a.value.sum));
    return [
      ...list.take(20).map((e) => '- ${e.key}: ${e.value.n} раз, на ${money(e.value.sum)}'),
      if (reasons.isNotEmpty) 'Причины: ${reasons.join('; ')}',
    ].join('\n');
  }

  Future<String> _reservationsDigest(DateTime from, DateTime to) async {
    final snap = await AppScope.col('reservations')
        .where('startTime', isGreaterThanOrEqualTo: Timestamp.fromDate(from))
        .where('startTime', isLessThan: Timestamp.fromDate(to))
        .get();
    if (snap.docs.isEmpty) return 'Броней на период не было.';
    final list = snap.docs.map(ReservationModel.fromDoc).toList();
    final byStatus = <ReservationStatus, int>{};
    var guests = 0, fromApp = 0;
    for (final r in list) {
      byStatus[r.status] = (byStatus[r.status] ?? 0) + 1;
      guests += r.guestsCount;
      if (r.source == 'app') fromApp++;
    }
    const names = {
      ReservationStatus.newRequest: 'не подтверждены',
      ReservationStatus.confirmed: 'подтверждены',
      ReservationStatus.seated: 'пришли',
      ReservationStatus.cancelled: 'отменены',
      ReservationStatus.noShow: 'не пришли',
    };
    return 'Броней ${list.length} на $guests гостей, из приложения $fromApp. '
        '${byStatus.entries.map((e) => '${names[e.key]}: ${e.value}').join(', ')}';
  }

  Future<String> _reviewsDigest(DateTime from, DateTime to) async {
    final snap = await AppScope.col('reviews')
        .where('createdAt', isGreaterThanOrEqualTo: Timestamp.fromDate(from))
        .where('createdAt', isLessThan: Timestamp.fromDate(to))
        .get();
    if (snap.docs.isEmpty) return 'Новых отзывов нет.';
    final list = snap.docs.map(GuestReview.fromDoc).toList();
    final avg = list.fold<int>(0, (a, r) => a + r.rating) / list.length;
    final low = list.where((r) => r.rating <= 3 && r.text.isNotEmpty).take(10);
    return [
      'Отзывов ${list.length}, средняя оценка ${avg.toStringAsFixed(1)}',
      for (final r in low) '- ${r.rating}/5: ${AiContextService.scrubContacts(r.text)}',
    ].join('\n');
  }

  Future<String> _bonusDigest(DateTime from, DateTime to) async {
    final snap = await AppScope.loyaltyCol('bonusOperations')
        .where('createdAt', isGreaterThanOrEqualTo: Timestamp.fromDate(from))
        .where('createdAt', isLessThan: Timestamp.fromDate(to))
        .get();
    if (snap.docs.isEmpty) return '';
    var accrued = 0.0, spent = 0.0;
    final guests = <String>{};
    for (final d in snap.docs) {
      final o = d.data();
      final bonus = (o['bonus'] as num?)?.toDouble() ?? (o['amount'] as num?)?.toDouble() ?? 0;
      if (o['type'] == 'accrual') accrued += bonus;
      if (o['type'] == 'redeem') spent += bonus.abs();
      final uid = o['clientUid']?.toString() ?? '';
      if (uid.isNotEmpty) guests.add(uid);
    }
    return 'Начислено бонусов ${money(accrued)}, списано ${money(spent)}, гостей с операциями: ${guests.length}';
  }
}
