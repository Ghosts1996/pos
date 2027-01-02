import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:crypto/crypto.dart';

import '../data/app_db.dart';
import '../data/server_clock.dart';
import 'app_scope.dart';
import 'egais_service.dart';

/// Бутылки крепкого алкоголя и вина из принятых накладных ЕГАИС — по одной
/// на акцизную марку (`tenants/{t}/egaisBottles/{sha1 марки}`).
///
/// Как устроено у общепита (171-ФЗ, правила ФСРАР):
/// 1. Накладную поставщика принимаем актом — продукция на складе (регистр 1).
/// 2. Переводим её в торговый зал (TransferToShop, регистр 2).
/// 3. Бутылку вскрыли — в тот же день сканируем её акцизную марку, касса
///    отправляет акт списания «Реализация» с этой маркой (ActWriteOffShop_v2).
///    Списывается ровно та бутылка, чью марку отсканировали.
/// Продажа порций (50 мл) в ЕГАИС не передаётся — её учитывает касса
/// и склад по техкартам.
class EgaisBottles {
  EgaisBottles._();

  static CollectionReference<Map<String, dynamic>> get _col => AppScope.col('egaisBottles');
  static DocumentReference<Map<String, dynamic>> get _actsRef => AppScope.col('settings').doc('egaisActs');

  /// Марка без пробелов и переводов строки (сканер добавляет Enter/Tab).
  static String normalizeMark(String raw) => raw.replaceAll(RegExp(r'[\s\u001d]'), '').toUpperCase();

  /// Акцизная/федеральная марка: старая (PDF-417) — 68 знаков, новая
  /// (DataMatrix) — 150. Иначе это штрихкод бутылки, а не марка.
  static String? markProblem(String mark) {
    if (mark.isEmpty) return 'Отсканируйте акцизную марку на бутылке';
    if (RegExp(r'^\d{8,14}$').hasMatch(mark)) {
      return 'Это штрихкод бутылки, а не акцизная марка. Сканируйте марку — наклейку с большим квадратным или длинным кодом.';
    }
    if (mark.length != 68 && mark.length != 150) {
      return 'Код не похож на акцизную марку (${mark.length} знаков, а у марки 68 или 150). Отсканируйте марку ещё раз.';
    }
    return null;
  }

  /// Серия и номер, как напечатано на марке. В новой (150 знаков) они в
  /// начале кода: тип 3, серия 3, номер 8. В старой зашифрованы.
  static ({String series, String number})? markParts(String mark) =>
      mark.length == 150 && RegExp(r'^\d{14}').hasMatch(mark) ? (series: mark.substring(3, 6), number: mark.substring(6, 14)) : null;

  static String markTitle(String raw) {
    final mark = normalizeMark(raw), p = markParts(mark);
    if (p != null) return 'Серия ${p.series}, № ${p.number}';
    return mark.length <= 16 ? mark : '${mark.substring(0, 8)}…${mark.substring(mark.length - 6)}';
  }

  /// Где бутылка сейчас. То же — в кабинете (placeOf в egais-stock.js).
  static ({String text, int order, bool bad}) placeOf(Map<String, dynamic> b, Map<String, dynamic> acts) {
    if (b['rejected'] != null) return (text: 'списание не прошло: ${b['rejected']}', order: 0, bad: true);
    if (b['status'] == 'writtenOff') {
      final how = b['writeOffType'] == null ? 'вскрыта' : 'списана';
      return (text: '$how${_when(b['writtenOffAt'])}${b['proved'] == true ? '' : ', ждём ответ ЕГАИС'}', order: 3, bad: false);
    }
    final act = acts[b['regId']];
    if (act is Map && act['kind'] == 'rejected') return (text: 'от накладной отказались', order: 4, bad: false);
    final shop = b['inShop'] == true || (act is Map && act['shopAt'] != null);
    return shop ? (text: 'в торговом зале', order: 1, bad: false) : (text: 'на складе', order: 2, bad: false);
  }

  /// Ответы по накладным — для [placeOf].
  static Stream<Map<String, dynamic>> acts() =>
      _actsRef.snapshots().map((d) => Map<String, dynamic>.from((d.data()?['acts'] as Map?) ?? const {}));

  /// Бутылки накладной, партии (справки Б) или продукции.
  static Stream<List<Map<String, dynamic>>> where({String? regId, String? f2RegId, String? alcCode}) {
    final (field, value) = regId != null ? ('regId', regId) : f2RegId != null ? ('f2RegId', f2RegId) : ('alcCode', alcCode!);
    return _col.where(field, isEqualTo: value).snapshots().map((s) => [for (final d in s.docs) if ('${d.data()['amc'] ?? ''}'.isNotEmpty) d.data()]);
  }

  /// Накладную связали с товарами склада, не прибавляя количество.
  /// [codes] — алкокоды связанных строк: остальные строки ещё ждут прихода.
  static Future<void> markLinked(String regId, Iterable<String> codes) => _actsRef.set({
        'acts': {regId: {'linkedAt': (ServerClock.now() ?? DateTime.now()).millisecondsSinceEpoch, 'linkedCodes': FieldValue.arrayUnion([...codes])}},
      }, SetOptions(merge: true));

  /// Какие из алкокодов накладной [codes] уже связаны со складом. Отметка
  /// без списка (касса 01.01.2027) — связали всю.
  static Future<Set<String>> linkedCodes(String regId, Set<String> codes) async {
    final act = (await _acts())[regId] as Map?;
    if (act?['linkedAt'] == null) return const {};
    final linked = act?['linkedCodes'] as List?;
    return linked == null ? codes : codes.intersection({for (final c in linked) '$c'});
  }

  static String idOf(String mark) => sha1.convert(utf8.encode(mark)).toString();

  /// Документы бутылок по принятой накладной: по марке — бутылка. Позиции
  /// без марок (пиво, сидр) сюда не попадают — их вскрытие не списывается.
  /// [missing] — марки, которые не пришли (акт расхождений): их у нас нет.
  static List<Map<String, dynamic>> docsFromWaybill(EgaisWaybill wb, {Map<String, List<String>> missing = const {}}) {
    final skip = {for (final l in missing.values) for (final m in l) normalizeMark(m)};
    final out = <Map<String, dynamic>>[];
    for (final p in wb.positions) {
      final product = p.product;
      if (product == null || p.marks.isEmpty) continue;
      for (final m in p.marks) {
        final mark = normalizeMark(m);
        if (mark.isEmpty || skip.contains(mark)) continue;
        out.add({
          'id': idOf(mark),
          'amc': mark,
          'alcCode': product.alcCode,
          'name': product.fullName.isNotEmpty ? product.fullName : p.name,
          'capacity': product.capacity,
          'abv': product.alcVolume,
          'product': product.toMap(),
          'regId': wb.regId,
          'waybillNo': wb.number,
          'waybillDate': wb.date,
          'shipper': wb.shipper,
          'position': p.identity,
          'price': p.price,
          'f2RegId': p.informF2RegId,
        });
      }
    }
    return out;
  }

  /// Записать бутылки принятой накладной. Статус (вскрыта/списана) не
  /// трогаем — повторная запись той же накладной ничего не ломает.
  static Future<int> registerWaybill(EgaisWaybill wb, {Map<String, List<String>> missing = const {}}) async {
    final docs = docsFromWaybill(wb, missing: missing);
    for (var i = 0; i < docs.length; i += 300) {
      final batch = AppDb.instance.batch();
      for (final d in docs.skip(i).take(300)) {
        final data = Map<String, dynamic>.from(d)..remove('id');
        data['receivedAt'] = FieldValue.serverTimestamp();
        batch.set(_col.doc(d['id'] as String), data, SetOptions(merge: true));
      }
      await batch.commit();
    }
    return docs.length;
  }

  /// Можно ли списать бутылку: null — можно, иначе понятная причина.
  static String? openProblem(Map<String, dynamic>? bottle, Map<String, dynamic> acts) {
    if (bottle == null) {
      return 'Этой марки нет в принятых накладных. Проверьте: накладная принята через кассу? '
          'Бутылка с этой точки, а не с другой? Если накладную принимали в другой программе, '
          'найдите бутылку в остатках торгового зала.';
    }
    final status = bottle['status'];
    if (status == 'writtenOff') return 'Эту бутылку уже списали${_when(bottle['writtenOffAt'])} — второй раз нельзя.';
    // Касса выключилась посреди списания — через пять минут бутылка снова
    // свободна; если акт всё же ушёл, второй ЕГАИС отклонит сам.
    final since = bottle['openedAt'];
    final fresh = since is num &&
        (ServerClock.now() ?? DateTime.now()).millisecondsSinceEpoch - since < const Duration(minutes: 5).inMilliseconds;
    if (status == 'opening' && fresh) return 'Эту бутылку сейчас списывают на другой кассе — подождите минуту и обновите.';
    final act = acts[bottle['regId']];
    final kind = act is Map ? act['kind'] : null;
    if (kind == 'rejected') return 'От накладной № ${bottle['waybillNo']} отказались — бутылка не ваша.';
    if (bottle['inShop'] == true) return null; // перевели в зал из «Остатков ЕГАИС»
    if (bottle['source'] == 'rests') {
      return 'Бутылка числится на складе ЕГАИС, а не в торговом зале. Админ → «Склад» → «Ещё» → «Остатки ЕГАИС» → '
          '«В торговый зал», потом списывайте.';
    }
    if (act is! Map || act['shopAt'] == null) {
      return 'Накладная № ${bottle['waybillNo']} ещё не переведена в торговый зал. '
          'Админ → «Интеграции» → ЕГАИС → «Накладные» → «Перевести в торговый зал», потом списывайте.';
    }
    return null;
  }

  static String _when(Object? at) {
    final d = at is Timestamp ? at.toDate() : at is int ? DateTime.fromMillisecondsSinceEpoch(at) : null;
    if (d == null) return '';
    String two(int v) => v.toString().padLeft(2, '0');
    return ' ${two(d.day)}.${two(d.month)} в ${two(d.hour)}:${two(d.minute)}';
  }

  static Future<Map<String, dynamic>> _acts() async {
    final d = await _actsRef.get();
    return Map<String, dynamic>.from((d.data()?['acts'] as Map?) ?? const {});
  }

  /// Бутылка с этой маркой из принятых накладных; нет такой — null.
  static Future<Map<String, dynamic>?> byMark(String rawMark) async {
    final mark = normalizeMark(rawMark);
    if (markProblem(mark) != null) return null;
    try {
      final snap = await _col.doc(idOf(mark)).get().timeout(const Duration(seconds: 5));
      return snap.exists ? snap.data() : null;
    } catch (_) {
      return null;
    }
  }

  /// Найти бутылку по марке (для показа перед списанием).
  static Future<({Map<String, dynamic>? bottle, String? problem})> lookup(String rawMark) async {
    final mark = normalizeMark(rawMark);
    final bad = markProblem(mark);
    if (bad != null) return (bottle: null, problem: bad);
    final snap = await _col.doc(idOf(mark)).get();
    final bottle = snap.exists ? snap.data() : null;
    return (bottle: bottle, problem: openProblem(bottle, await _acts()));
  }

  /// Вскрыли бутылку: занимаем её транзакцией (две кассы не спишут одну
  /// марку дважды), отправляем акт списания в УТМ. Не ушло — бутылка снова
  /// свободна, ошибку видно кассиру.
  ///
  /// [type] — причина для ЕГАИС: «Реализация» (вскрыли на порции), «Порча»
  /// (разбилась, испортилась), «Иные цели».
  static Future<String> open(EgaisUtmService utm, String rawMark,
      {required String employeeName, String type = 'Реализация', String note = ''}) async {
    final mark = normalizeMark(rawMark);
    final bad = markProblem(mark);
    if (bad != null) throw EgaisException(bad);
    final ref = _col.doc(idOf(mark));
    final acts = await _acts();
    final now = ServerClock.now() ?? DateTime.now();
    final bottle = await AppDb.instance.runTransaction<Map<String, dynamic>>((tx) async {
      final snap = await tx.get(ref);
      final data = snap.exists ? snap.data() : null;
      final problem = openProblem(data, acts);
      if (problem != null) throw EgaisException(problem);
      tx.update(ref, {'status': 'opening', 'openedAt': now.millisecondsSinceEpoch, 'openedBy': employeeName});
      return data!;
    });
    try {
      final product = EgaisProduct.fromMap(Map<String, dynamic>.from(bottle['product'] as Map? ?? const {}));
      final req = await utm.writeOffOpened(product, [mark], date: now, type: type, note: note, price: (bottle['price'] as num?) ?? 0);
      await ref.update({
        'status': 'writtenOff',
        'writtenOffAt': now.millisecondsSinceEpoch,
        'writeOffReq': req,
        'rejected': FieldValue.delete(),
        if (type != 'Реализация') 'writeOffType': type,
      });
      return '${bottle['name']} — акт списания отправлен в УТМ. Квитанция ЕГАИС придёт во входящие.';
    } catch (e) {
      // Мог и принять: бутылка ещё пять минут занята, чтобы акт не ушёл дважды.
      if (e is EgaisException && e.unsure) {
        throw EgaisException('${e.message}. Подождите пять минут: если ЕГАИС акт принял, второй он отклонит.', unsure: true);
      }
      await ref.update({'status': FieldValue.delete(), 'openedAt': FieldValue.delete(), 'openedBy': FieldValue.delete()})
          .catchError((Object _) {});
      if (e is EgaisException) rethrow;
      throw EgaisException('Не удалось отправить акт: $e');
    }
  }

  /// Перевести принятую накладную в торговый зал. [real] — сколько пришло
  /// по позициям, если был акт расхождений.
  static Future<String> transferWaybill(EgaisUtmService utm, EgaisWaybill wb, {Map<String, num> real = const {}}) async {
    final lines = shopLines(wb, real: real);
    if (lines.isEmpty) throw EgaisException('В накладной нет позиций со справкой Б — дождитесь справки в УТМ и обновите');
    // Занимаем перевод: две кассы не переведут одну накладную дважды.
    await AppDb.instance.runTransaction<void>((tx) async {
      final snap = await tx.get(_actsRef);
      final act = ((snap.data()?['acts'] as Map?) ?? const {})[wb.regId];
      if (act is! Map || (act['kind'] != 'accepted' && act['kind'] != 'differences')) {
        throw EgaisException('Сначала примите накладную');
      }
      final busy = act['shopBusy'];
      final now = DateTime.now().millisecondsSinceEpoch;
      if (act['shopAt'] != null || (busy is num && now - busy < const Duration(minutes: 10).inMilliseconds)) {
        throw EgaisException('Накладная уже переведена в торговый зал');
      }
      tx.set(_actsRef, {'acts': {wb.regId: {'shopBusy': now, 'shopFailed': FieldValue.delete()}}}, SetOptions(merge: true));
    });
    try {
      final req = await utm.transferToShop(lines);
      await _actsRef.set({
        'acts': {
          wb.regId: {'shopBusy': FieldValue.delete(), 'shopAt': FieldValue.serverTimestamp(), 'shopReq': req},
        },
      }, SetOptions(merge: true));
      return 'Перевод в торговый зал отправлен в УТМ. Теперь бутылки можно списывать при вскрытии.';
    } catch (e) {
      if (e is EgaisException && e.unsure) {
        throw EgaisException('${e.message}. Прежде чем повторять, запросите «Остатки ЕГАИС»: перевод уже может быть там.', unsure: true);
      }
      await _actsRef.set({'acts': {wb.regId: {'shopBusy': FieldValue.delete()}}}, SetOptions(merge: true))
          .catchError((Object _) {});
      rethrow;
    }
  }

  /// Читает квитанции ЕГАИС на отправленные акты и списания. Отказал —
  /// накладную или бутылку можно отправить снова, причина видна.
  static Future<void> applyTickets(EgaisUtmService utm, [List<EgaisIncomingDoc>? docs]) async {
    final acts = await _acts();
    final since = DateTime.now().subtract(const Duration(days: 14)).millisecondsSinceEpoch;
    final bottles = [
      for (final d in (await _col.where('writtenOffAt', isGreaterThanOrEqualTo: since).get()).docs)
        if (d.data()['status'] == 'writtenOff' && d.data()['proved'] != true && '${d.data()['writeOffReq'] ?? ''}'.isNotEmpty) d,
    ];
    final wanted = <String>{
      for (final a in acts.values.whereType<Map>()) ...[
        if (a['proved'] != true && '${a['reply'] ?? ''}'.isNotEmpty) '${a['reply']}',
        if (a['shopProved'] != true && a['shopAt'] != null && '${a['shopReq'] ?? ''}'.isNotEmpty) '${a['shopReq']}',
      ],
      for (final d in bottles) '${d.data()['writeOffReq']}',
    };
    final got = await utm.tickets(wanted, docs);
    if (got.isEmpty) return;
    String why(EgaisTicket t) => t.comment.isEmpty ? 'без пояснения' : t.comment;
    // Всё сверяем с тем, что в базе сейчас: пока читали квитанции, другая
    // касса могла разобрать отказ, а бармен — отправить акт заново.
    await AppDb.instance.runTransaction<void>((tx) async {
      final patch = <String, dynamic>{};
      final now = ((await tx.get(_actsRef)).data()?['acts'] as Map?) ?? const {};
      for (final e in now.entries) {
        final a = e.value;
        if (a is! Map) continue;
        final act = got['${a['reply'] ?? ''}'], shop = got['${a['shopReq'] ?? ''}'];
        final p = <String, dynamic>{
          if (act != null && act.rejected) ...{
            'failed': why(act),
            'kind': FieldValue.delete(),
            'reply': FieldValue.delete(),
            'real': FieldValue.delete(),
            'missing': FieldValue.delete(),
          } else if (act != null && act.done)
            'proved': true,
          if (shop != null && shop.rejected) ...{
            'shopFailed': why(shop),
            'shopAt': FieldValue.delete(),
            'shopReq': FieldValue.delete(),
          } else if (shop != null && shop.done)
            'shopProved': true,
        };
        if (p.isNotEmpty) patch['${e.key}'] = p;
      }
      if (patch.isNotEmpty) tx.set(_actsRef, {'acts': patch}, SetOptions(merge: true));
    });
    for (final d in bottles) {
      final req = '${d.data()['writeOffReq']}', t = got[req];
      if (t == null || !(t.rejected || t.done)) continue;
      await AppDb.instance.runTransaction<void>((tx) async {
        if ((await tx.get(d.reference)).data()?['writeOffReq'] != req) return;
        tx.update(
            d.reference,
            t.rejected
                ? {
                    'rejected': why(t),
                    'status': FieldValue.delete(),
                    'writtenOffAt': FieldValue.delete(),
                    'writeOffReq': FieldValue.delete(),
                  }
                : {'proved': true});
      });
    }
  }

  /// Строки перевода в зал: по позиции — алкокод, количество (с учётом
  /// расхождений), справка Б. Без справки Б или с нулём — пропускаем.
  static List<EgaisShopLine> shopLines(EgaisWaybill wb, {Map<String, num> real = const {}}) => [
        for (final p in wb.positions)
          if ((p.product?.alcCode ?? '').isNotEmpty && p.informF2RegId.isNotEmpty && (real[p.identity] ?? p.quantity) > 0)
            EgaisShopLine(alcCode: p.product!.alcCode, quantity: real[p.identity] ?? p.quantity, f2RegId: p.informF2RegId),
      ];

  /// Бутылки, вскрытые за сегодня (по времени кассы).
  static Stream<List<Map<String, dynamic>>> openedSince(DateTime from) => _col
      .where('openedAt', isGreaterThanOrEqualTo: from.millisecondsSinceEpoch)
      .snapshots()
      .map((s) => [for (final d in s.docs) d.data()]
        ..sort((a, b) => ((b['openedAt'] as num?) ?? 0).compareTo((a['openedAt'] as num?) ?? 0)));
}
