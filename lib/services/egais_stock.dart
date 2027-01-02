import 'dart:async' show unawaited;

import 'package:cloud_firestore/cloud_firestore.dart';

import '../data/app_db.dart';
import '../data/server_clock.dart';
import '../models/inventory_models.dart';
import '../utils/stock_codes.dart';
import 'app_scope.dart';
import 'audit_log_service.dart';
import 'egais_bottles.dart';
import 'egais_service.dart';
import 'people_directory.dart';

/// Остатки ЕГАИС (`tenants/{t}/egaisStock`): склад (регистр 1, по справкам А
/// и Б) и торговый зал (регистр 2). Запрос уходит в УТМ документом, ответ
/// приходит во входящие через несколько минут — его забирает [collect].
///
/// Документы: `state` — что спрашивали и что уже прочитали, `wh` и `shop` —
/// строки остатков (большой список — продолжение в `wh_1`, `wh_2`…), `forms`
/// — содержание справок.
class EgaisStock {
  EgaisStock._();

  static CollectionReference<Map<String, dynamic>> get _col => AppScope.col('egaisStock');
  static DocumentReference<Map<String, dynamic>> get _state => _col.doc('state');
  static CollectionReference<Map<String, dynamic>> get _bottles => AppScope.col('egaisBottles');

  /// Чаще спрашивать нет смысла: ЕГАИС отвечает не сразу.
  static const askEvery = Duration(minutes: 10);
  static const _partRows = 500;

  static DateTime _now() => ServerClock.now() ?? DateTime.now();
  static String _key(bool shop) => shop ? 'shop' : 'wh';

  static Stream<EgaisStockView> stream() => _col.snapshots().map((s) => EgaisStockView.of({for (final d in s.docs) d.id: d.data()}));

  /// Запросить остатки обоих регистров. Второе нажатие и вторая касса ждут
  /// ответа на первый запрос.
  static Future<void> ask(EgaisUtmService utm) async {
    for (final shop in const [false, true]) {
      await _once('asks.${_key(shop)}', () => utm.askRests(shop: shop));
    }
  }

  /// Марки бутылок, которые числятся по справке Б.
  static Future<void> askMarks(EgaisUtmService utm, String f2RegId) => _once('marks.$f2RegId', () => utm.askMarks(f2RegId));

  /// Справка А или Б.
  static Future<void> askForm(EgaisUtmService utm, String regId) => _once('formAsks.$regId', () => utm.askForm(regId));

  /// Сколько справок спрашиваем за одно нажатие: по документу на каждую.
  static const formsAtOnce = 40;

  /// Содержание справок А и Б по всем партиям склада — что ещё не пришло.
  /// Возвращает, сколько запросили.
  static Future<int> askForms(EgaisUtmService utm, EgaisStockView v) async {
    final ids = v.formsToAsk(_now()).take(formsAtOnce).toList();
    for (final id in ids) {
      await askForm(utm, id);
    }
    return ids.length;
  }

  static Future<void> _once(String path, Future<String> Function() send) async {
    final dot = path.indexOf('.'), group = path.substring(0, dot), id = path.substring(dot + 1);
    final now = _now().millisecondsSinceEpoch;
    final free = await AppDb.instance.runTransaction<bool>((tx) async {
      final was = ((await tx.get(_state)).data()?[group] as Map?)?[id];
      if (waiting(was, _now())) return false;
      tx.set(_state, {group: {id: {'at': now, 'reply': FieldValue.delete(), 'failed': FieldValue.delete(), 'done': FieldValue.delete()}}}, SetOptions(merge: true));
      return true;
    });
    if (!free) return;
    try {
      final reply = await send();
      await _state.set({group: {id: {'reply': reply}}}, SetOptions(merge: true));
    } catch (_) {
      await _state.set({group: {id: FieldValue.delete()}}, SetOptions(merge: true)).catchError((Object _) {});
      rethrow;
    }
  }

  /// Запрос отправлен, ответа ещё нет.
  static bool waiting(Object? ask, DateTime now) =>
      ask is Map && ask['done'] != true && ask['failed'] == null && ask['at'] is num &&
      now.millisecondsSinceEpoch - (ask['at'] as num) < askEvery.inMilliseconds;

  /// Забрать из УТМ новые ответы: остатки, марки, справки, квитанции на
  /// переводы в зал. Возвращает, сколько новых бутылок записано по маркам.
  static Future<int> collect(EgaisUtmService utm) async {
    final docs = await utm.incomingDocuments(); // свежие — первыми
    final state = (await _state.get()).data() ?? const <String, dynamic>{};
    final seen = {for (final u in (state['seen'] as List? ?? const [])) '$u'};
    final fresh = <String>[];
    final patch = <String, dynamic>{};
    void put(String group, String id, Object? value) => (patch[group] ??= <String, dynamic>{})[id] = value;
    bool isType(EgaisIncomingDoc d, String t) => d.type.toLowerCase().startsWith(t);

    for (final shop in const [false, true]) {
      final k = _key(shop);
      for (final d in docs) {
        if (shop ? !isType(d, 'replyrestsshop') : !isType(d, 'replyrests_') && d.type.toLowerCase() != 'replyrests') continue;
        if (seen.contains(d.url)) break; // всё старше уже читали
        final rests = EgaisRests.parse(await utm.fetch(d.url));
        fresh.add(d.url);
        final was = '${(await _col.doc(k).get()).data()?['date'] ?? ''}';
        if (rests.date.compareTo(was) < 0) break; // ответ старее того, что уже записан
        await _save(k, rests);
        if (!shop) await _settle(rests, state, put);
        put('asks', k, {'done': true});
        break;
      }
    }

    var bottles = 0;
    for (final d in docs.reversed) {
      if (seen.contains(d.url)) continue;
      if (isType(d, 'replyrestbcode')) {
        final m = EgaisMarks.parse(await utm.fetch(d.url));
        fresh.add(d.url);
        if (m.f2RegId.isEmpty) continue;
        bottles += await _registerMarks(m);
        put('marks', m.f2RegId, {'done': true, 'count': m.marks.length});
      } else if (isType(d, 'replyform1') || isType(d, 'replyform2')) {
        final f = EgaisForm.parse(await utm.fetch(d.url));
        fresh.add(d.url);
        if (f.regId.isEmpty) continue;
        await _col.doc('forms').set({f.regId: f.fields}, SetOptions(merge: true));
        put('formAsks', f.regId, {'done': true});
      }
    }

    await _tickets(utm, docs, state, put);
    if (fresh.isNotEmpty) patch['seen'] = [...seen, ...fresh].reversed.take(300).toList().reversed.toList();
    if (patch.isNotEmpty) await _state.set(patch, SetOptions(merge: true));
    return bottles;
  }

  static Future<void> _save(String k, EgaisRests r) async {
    final old = (await _col.doc(k).get()).data();
    final parts = (r.rows.length / _partRows).ceil().clamp(1, 20);
    final batch = AppDb.instance.batch();
    for (var i = 0; i < parts; i++) {
      batch.set(_col.doc(i == 0 ? k : '${k}_$i'), {
        'rows': [for (final x in r.rows.skip(i * _partRows).take(_partRows)) x.toMap()],
        if (i == 0) ...{'date': r.date, 'at': _now().millisecondsSinceEpoch, 'parts': parts},
      });
    }
    for (var i = parts; i < ((old?['parts'] as num?) ?? 1); i++) {
      batch.set(_col.doc('${k}_$i'), {'rows': const <Object>[]});
    }
    await batch.commit();
  }

  /// Бутылки по маркам из ЕГАИС. Те, что касса уже знает из накладных, не
  /// трогаем; новых записываем — их потом вскрывают и списывают по марке.
  static Future<int> _registerMarks(EgaisMarks m) async {
    final view = EgaisStockView.of({for (final d in (await _col.get()).docs) d.id: d.data()});
    final rest = view.warehouse.where((r) => r.f2RegId == m.f2RegId).firstOrNull;
    if (rest == null) return 0;
    final inShop = view.moved(m.f2RegId);
    final marks = {for (final x in m.marks) EgaisBottles.normalizeMark(x)}..remove('');
    var added = 0;
    final list = marks.toList();
    for (var i = 0; i < list.length; i += 100) {
      final part = list.skip(i).take(100).toList();
      final known = await Future.wait(part.map((x) => _bottles.doc(EgaisBottles.idOf(x)).get()));
      final batch = AppDb.instance.batch();
      var n = 0;
      for (var j = 0; j < part.length; j++) {
        if (known[j].exists) continue;
        batch.set(_bottles.doc(EgaisBottles.idOf(part[j])), _bottleOf(part[j], rest, inShop: inShop));
        n++;
      }
      if (n > 0) await batch.commit();
      added += n;
    }
    return added;
  }

  static Map<String, dynamic> _bottleOf(String mark, EgaisRest rest, {required bool inShop}) => {
        'amc': mark,
        'alcCode': rest.product.alcCode,
        'name': rest.name,
        'capacity': rest.product.capacity,
        'abv': rest.product.alcVolume,
        'product': rest.product.toMap(),
        'source': 'rests',
        if (rest.f2RegId.isNotEmpty) 'f2RegId': rest.f2RegId,
        if (inShop) 'inShop': true,
        'receivedAt': FieldValue.serverTimestamp(),
      };

  /// Марки нет в накладных кассы, а бутылка числится в торговом зале (её
  /// принимали в другой программе): человек выбрал продукцию — записываем.
  static Future<void> adopt(String rawMark, EgaisRest rest) async {
    final mark = EgaisBottles.normalizeMark(rawMark);
    final bad = EgaisBottles.markProblem(mark);
    if (bad != null) throw EgaisException(bad);
    final code = alcCodeOfMark(mark);
    if (code != null && code != rest.product.alcCode) {
      throw EgaisException('Марка от другой продукции: её алкокод $code, а у «${rest.name}» — ${rest.product.alcCode}');
    }
    final ref = _bottles.doc(EgaisBottles.idOf(mark));
    final added = await AppDb.instance.runTransaction<bool>((tx) async {
      if ((await tx.get(ref)).exists) return false;
      tx.set(ref, _bottleOf(mark, rest, inShop: true));
      return true;
    });
    if (added) unawaited(AuditLogService.instance.log(action: 'egais_mark_added', employeeName: Pd.actorName, details: {'item': rest.name}));
  }

  /// Алкокод, зашитый в старую марку (68 знаков): 16 знаков с четвёртого —
  /// число в 36-ричной записи. В новой марке (150 знаков) его нет.
  static String? alcCodeOfMark(String mark) {
    if (mark.length != 68) return null;
    final n = BigInt.tryParse(mark.substring(3, 19), radix: 36);
    if (n == null || n <= BigInt.zero) return null;
    final s = '$n'.padLeft(19, '0');
    return s.length == 19 ? s : null;
  }

  /// Перевести продукцию со склада в торговый зал прямо из остатков.
  static Future<String> moveToShop(EgaisUtmService utm, EgaisRest rest, num quantity) async {
    final f2 = rest.f2RegId;
    if (f2.isEmpty) throw EgaisException('У этой строки нет справки Б — перевести её нельзя');
    if (rest.product.packed && quantity != quantity.roundToDouble()) throw EgaisException('Бутылки переводят целыми');
    if (!quantity.isFinite || quantity <= 0 || quantity > rest.quantity) throw EgaisException('Можно перевести от 1 до ${qtyOf(rest.quantity)}');
    final now = _now().millisecondsSinceEpoch;
    await AppDb.instance.runTransaction<void>((tx) async {
      final was = ((await tx.get(_state)).data()?['moves'] as Map?)?[f2];
      // Остаток на экране — на время ответа ЕГАИС: что уже перевели после
      // него, второй раз не переводим.
      if (was is Map && was['failed'] == null && was['restAt'] == restAtOf(rest)) {
        throw EgaisException('Эту продукцию уже перевели. Запросите остатки заново — и можно переводить дальше.');
      }
      tx.set(_state, {'moves': {f2: {'at': now, 'qty': quantity, 'restAt': restAtOf(rest), 'failed': FieldValue.delete(), 'done': FieldValue.delete(), 'reply': FieldValue.delete(), 'unsure': FieldValue.delete()}}}, SetOptions(merge: true));
    });
    try {
      final reply = await utm.transferToShop([EgaisShopLine(alcCode: rest.product.alcCode, quantity: quantity, f2RegId: f2)]);
      await _state.set({'moves': {f2: {'reply': reply}}}, SetOptions(merge: true));
    } catch (e) {
      if (e is EgaisException && e.unsure) {
        // Второй раз не отправляем: ответят свежие остатки — см. [_settle].
        await _state.set({'moves': {f2: {'unsure': true}}}, SetOptions(merge: true)).catchError((Object _) {});
        throw EgaisException('${e.message}. Запросите остатки: по ним будет видно, прошёл ли перевод.', unsure: true);
      }
      await _state.set({'moves': {f2: FieldValue.delete()}}, SetOptions(merge: true)).catchError((Object _) {});
      rethrow;
    }
    await _markShop(f2, true);
    unawaited(AuditLogService.instance.log(action: 'egais_to_shop', employeeName: Pd.actorName, details: {'item': rest.name, 'qty': qtyOf(quantity), 'f2': f2}));
    return 'Перевод в торговый зал отправлен в УТМ. Квитанция ЕГАИС придёт через несколько минут.';
  }

  /// Переводы, на которые УТМ не ответил, по свежему остатку: стало меньше —
  /// перевод прошёл, столько же — не дошёл, и его можно повторить.
  static Future<void> _settle(EgaisRests rests, Map<String, dynamic> state, void Function(String, String, Object?) put) async {
    final asked = (state['asks'] as Map?)?['wh'];
    for (final e in ((state['moves'] as Map?) ?? const {}).entries) {
      final m = e.value, f2 = '${e.key}';
      if (m is! Map || m['unsure'] != true || asked is! Map || (asked['at'] as num? ?? 0) <= (m['at'] as num? ?? 0)) continue;
      final left = rests.rows.where((r) => r.f2RegId == f2).firstOrNull;
      final passed = left == null || restAtOf(left) != m['restAt'];
      put('moves', f2, {'unsure': FieldValue.delete(), if (passed) 'done': true else 'failed': 'УТМ не получил документ'});
      if (passed) await _markShop(f2, true);
    }
  }

  /// Остаток, по которому переводили: справка и количество.
  static String restAtOf(EgaisRest r) => '${r.f2RegId}|${r.quantity}';

  static Future<void> _markShop(String f2, bool on) async {
    final list = (await _bottles.where('f2RegId', isEqualTo: f2).get()).docs;
    for (var i = 0; i < list.length; i += 300) {
      final batch = AppDb.instance.batch();
      for (final d in list.skip(i).take(300)) {
        batch.update(d.reference, {'inShop': on ? true : FieldValue.delete()});
      }
      await batch.commit();
    }
  }

  static Future<void> _tickets(EgaisUtmService utm, List<EgaisIncomingDoc> docs, Map<String, dynamic> state, void Function(String, String, Object?) put) async {
    final asks = <String, (String, String)>{}; // номер запроса → где он записан
    for (final g in const ['asks', 'marks', 'formAsks', 'moves']) {
      for (final e in ((state[g] as Map?) ?? const {}).entries) {
        final a = e.value;
        if (a is Map && a['done'] != true && a['failed'] == null && '${a['reply'] ?? ''}'.isNotEmpty) asks['${a['reply']}'] = (g, '${e.key}');
      }
    }
    final got = await utm.tickets(asks.keys.toSet(), docs);
    for (final e in got.entries) {
      final (g, id) = asks[e.key]!;
      if (e.value.rejected) {
        put(g, id, {'failed': e.value.comment.isEmpty ? 'без пояснения' : e.value.comment});
        if (g == 'moves') await _markShop(id, false);
      } else if (e.value.done && g == 'moves') {
        put(g, id, {'done': true});
      }
    }
  }

  static String qtyOf(num v) => v == v.roundToDouble() ? '${v.toInt()}' : '$v'.replaceAll('.', ',');
}

/// Остатки, как их видит экран.
class EgaisStockView {
  final List<EgaisRest> warehouse, shop;
  final DateTime? warehouseAt, shopAt;
  final Map<String, dynamic> state;
  final Map<String, Map<String, String>> forms;
  const EgaisStockView({this.warehouse = const [], this.shop = const [], this.warehouseAt, this.shopAt, this.state = const {}, this.forms = const {}});

  factory EgaisStockView.of(Map<String, Map<String, dynamic>> docs) {
    List<EgaisRest> rows(String k) => [
          for (var i = 0; i < ((docs[k]?['parts'] as num?) ?? 1); i++)
            for (final r in (docs[i == 0 ? k : '${k}_$i']?['rows'] as List? ?? const []))
              if (r is Map) EgaisRest.fromMap(Map<String, dynamic>.from(r)),
        ]..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    DateTime? at(String k) => docs[k]?['at'] is num ? DateTime.fromMillisecondsSinceEpoch((docs[k]!['at'] as num).toInt()) : null;
    return EgaisStockView(
      warehouse: rows('wh'),
      shop: rows('shop'),
      warehouseAt: at('wh'),
      shopAt: at('shop'),
      state: docs['state'] ?? const {},
      forms: {
        for (final e in (docs['forms'] ?? const <String, dynamic>{}).entries)
          if (e.value is Map) e.key: {for (final f in (e.value as Map).entries) '${f.key}': '${f.value}'},
      },
    );
  }

  Map? _of(String group, String id) => (state[group] as Map?)?[id] as Map?;
  Map? marksOf(String f2) => _of('marks', f2);
  Map? moveOf(String f2) => _of('moves', f2);
  Map? formAsk(String regId) => _of('formAsks', regId);

  /// Справки партий склада, содержания которых ещё нет и которые не ждём.
  List<String> formsToAsk(DateTime now) => {
        for (final r in warehouse)
          for (final id in [r.f1RegId, r.f2RegId])
            if (id.isNotEmpty && (forms[id] ?? const {}).isEmpty && !EgaisStock.waiting(formAsk(id), now)) id,
      }.toList();

  /// Продукцию по справке перевели в зал (и ЕГАИС не отказал).
  bool moved(String f2) => moveOf(f2) != null && moveOf(f2)!['failed'] == null && moveOf(f2)!['unsure'] != true;

  bool isWaiting(DateTime now) => ['wh', 'shop'].any((k) => EgaisStock.waiting(_of('asks', k), now));
  bool anyWaiting(DateTime now) =>
      isWaiting(now) || ['marks', 'formAsks'].any((g) => ((state[g] as Map?) ?? const {}).values.any((a) => EgaisStock.waiting(a, now)));

  /// Почему ЕГАИС отказал в остатках.
  String get refused => [for (final k in const ['wh', 'shop']) if (_of('asks', k)?['failed'] != null) '${_of('asks', k)!['failed']}'].firstOrNull ?? '';
}

/// Строка сверки: ЕГАИС (склад и зал вместе) против склада кассы.
class EgaisMatch {
  final EgaisRest rest;
  final num warehouse, shop;
  final InventoryItem? item;

  /// Сколько бутылок (у разливного — литров) на складе кассы; null — не
  /// посчитать: у продукта другая единица и неизвестен объём бутылки.
  final double? kassa;
  const EgaisMatch({required this.rest, required this.warehouse, required this.shop, this.item, this.kassa});

  num get egais => (warehouse + shop) * (rest.product.packed ? 1 : 10);

  /// Вскрытая бутылка в ЕГАИС уже списана, а в кассе ещё не допита —
  /// меньше одной бутылки расхождением не считаем.
  bool get same => kassa != null && (kassa! - egais).abs() < 1;

  static List<EgaisMatch> build(EgaisStockView v, List<InventoryItem> items) {
    final byCode = <String, InventoryItem>{};
    for (final i in items) {
      for (final c in codesOf(i)) {
        if (i.active || !byCode.containsKey(c)) byCode[c] = i;
      }
    }
    final groups = <String, ({EgaisRest rest, num wh, num shop})>{};
    for (final (list, shop) in [(v.warehouse, false), (v.shop, true)]) {
      for (final r in list) {
        final g = groups[r.product.alcCode];
        groups[r.product.alcCode] = (rest: g?.rest ?? r, wh: (g?.wh ?? 0) + (shop ? 0 : r.quantity), shop: (g?.shop ?? 0) + (shop ? r.quantity : 0));
      }
    }
    final out = [
      for (final g in groups.values)
        () {
          final item = byCode[stockKeyOf(g.rest.product.alcCode)];
          return EgaisMatch(rest: g.rest, warehouse: g.wh, shop: g.shop, item: item, kassa: item == null ? null : bottlesOf(item, g.rest.product));
        }(),
    ];
    int rank(EgaisMatch m) => m.item == null ? 0 : m.same ? 2 : 1;
    return out..sort((a, b) => rank(a) != rank(b) ? rank(a) - rank(b) : a.rest.name.toLowerCase().compareTo(b.rest.name.toLowerCase()));
  }

  /// Сколько бутылок этой продукции на складе кассы; null — не посчитать.
  static double? bottlesOf(InventoryItem i, EgaisProduct p) {
    final liters = switch (i.unit) { InventoryUnit.l => i.quantity, InventoryUnit.ml => i.quantity / 1000, _ => null };
    if (!p.packed) return liters;
    if (i.unit == InventoryUnit.pcs) return i.quantity;
    final cap = double.tryParse(p.capacity.replaceAll(',', '.')) ?? 0;
    return liters == null || cap <= 0 ? null : liters / cap;
  }
}

/// Бутылки, которых на складе кассы уже нет, а акта вскрытия в ЕГАИС нет:
/// разлили по порциям и забыли отсканировать марку. Считаем по остатку: на
/// 2,5 бутылки целых две, третью уже открыли. Бутылки, купленные до учёта
/// марок, делают остаток больше — тогда молчим.
class EgaisDue {
  final String name;
  final int bottles;
  const EgaisDue(this.name, this.bottles);

  static List<EgaisDue> of(Iterable<Map<String, dynamic>> bottles, List<InventoryItem> items) {
    final byCode = <String, InventoryItem>{
      for (final i in items)
        if (i.active)
          for (final c in codesOf(i)) c: i,
    };
    // Один продукт склада бывает с двумя алкокодами — считаем вместе.
    final left = <String, ({InventoryItem item, EgaisProduct product, int n})>{};
    for (final b in bottles) {
      if (b['status'] == 'writtenOff' || b['product'] is! Map) continue;
      final item = byCode[stockKeyOf('${b['alcCode'] ?? ''}')];
      if (item == null) continue;
      final product = EgaisProduct.fromMap(Map<String, dynamic>.from(b['product'] as Map));
      if (!product.packed) continue;
      left[item.id] = (item: item, product: product, n: (left[item.id]?.n ?? 0) + 1);
    }
    return [
      for (final l in left.values)
        if (EgaisMatch.bottlesOf(l.item, l.product) case final double have)
          // Недолив в пару граммов — ещё не начатая бутылка.
          if (l.n - (have <= 0 ? 0 : (have + 0.03).floor()) case final int due when due > 0) EgaisDue(l.item.name, due),
    ]..sort((a, b) => b.bottles.compareTo(a.bottles));
  }

  static Future<List<EgaisDue>> load(List<InventoryItem> items) async =>
      of((await AppScope.col('egaisBottles').limit(3000).get()).docs.map((d) => d.data()), items);
}
