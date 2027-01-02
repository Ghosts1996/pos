import 'dart:async';
import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:crypto/crypto.dart';
import '../data/app_db.dart';
import '../build_info.dart';
import 'app_scope.dart';
import 'device_name.dart';
import '../models/fiscal_receipt.dart';
import '../models/marking_code.dart';
import '../utils/human_error.dart';
import 'chestny_znak_api_service.dart';
import 'fiscal_hub.dart';
import 'piot_service.dart';

/// Итог проверки упаковки перед продажей.
typedef SellCheck = ({String? problem, String? note, MarkingPermit? permit, Future<ChestnyZnakCodeCheck?>? late});

/// Маркировка «Честный знак».
///
/// Выбытие кода при продаже происходит не вызовом API из приложения, а
/// через онлайн-кассу: она кладёт код в чек (тег 1162), и ОФД передаёт его
/// в ИС МП. Для законной продажи маркированного товара нужна касса с ФН и
/// договором с ОФД и её драйвер, принимающий код в позиции чека.
///
/// Этот сервис делает то, что не требует кассы:
///   • разбирает скан DataMatrix в GTIN и серийник ([MarkingCode.tryParse]);
///   • отличает код маркировки от обычного штрихкода;
///   • не даёт продать один экземпляр дважды на этой кассе;
///   • копит очередь кодов к списанию для передачи в SDK кассы
///     ([ChestnyZnakQueueEntry]).
class ChestnyZnakService {

  /// Распознаёт скан как код маркировки; null — обычный штрихкод, по нему
  /// ищут позицию меню или склада.
  MarkingCode? parse(String rawScan) => MarkingCode.tryParse(rawScan);

  /// true, если этот конкретный экземпляр (raw-код целиком) уже был
  /// продан ранее — по локальному журналу списаний. Проверять нужно перед
  /// добавлением позиции в чек, чтобы не продать одну бутылку дважды по
  /// одному коду (частая причина штрафа при проверке).
  ///
  /// Это только локальная (на этом кассовом месте) защита. Если в
  /// Настройках → Интеграции указан токен «Честного знака»
  /// ([activeChestnyZnakApi] не null), дополнительно смотрим
  /// [checkOnlineStatus] — он же в силах поймать код, проданный на ДРУГОЙ
  /// кассе/точке или вовсе поддельный, чего локальный журнал не увидит.
  Future<bool> isAlreadySold(MarkingCode code) async {
    final col = AppScope.col('marking_codes_sold');
    final docs = await Future.wait({for (final id in [_docId(code), _hash(code.raw), _legacyDocId(code)]) col.doc(id).get()});
    return docs.any((d) => d.exists);
  }

  /// Почему код продать нельзя; null — можно (SaaS). Позицию из чека убрали
  /// или чек вернули — упаковка снова на полке, её код свободен: раньше он
  /// навсегда оставался «проданным».
  Future<String?> soldProblem(MarkingCode code, {required String receiptId}) async {
    final col = AppScope.col('marking_codes_sold');
    final docs = await Future.wait({for (final id in [_docId(code), _hash(code.raw), _legacyDocId(code)]) col.doc(id).get()});
    final sold = docs.where((d) => d.exists).firstOrNull;
    if (sold == null) return null;
    final data = sold.data()!;
    final where = '${data['receiptId'] ?? ''}', itemId = '${data['menuItemId'] ?? ''}';
    const taken = 'Этот код маркировки уже продан — второй раз продать нельзя';
    if (where.isEmpty || itemId.isEmpty) return taken;
    final check = (await AppScope.col('sessions').doc(where).get()).data();
    if (check == null) return taken;
    // Возврат, отменённый заказ, учебный чек — упаковка осталась у вас.
    if (check['refunded'] == true || check['status'] == 'cancelled' || check['training'] == true) return null;
    var qty = 0;
    for (final o in (check['orderItems'] as List? ?? const [])) {
      if (o is Map && o['menuItemId'] == itemId) qty += (o['qty'] as num?)?.toInt() ?? 0;
    }
    final used = _used((await col.where('receiptId', isEqualTo: where).get()).docs, itemId, qty);
    if (used.every((d) => d.id != sold.id)) return null;
    return where == receiptId ? 'Эта упаковка уже в чеке' : taken;
  }

  /// Можно ли продать эту упаковку (SaaS): [problem] — нельзя и почему,
  /// [note] — проверить в «Честном знаке» не вышло, продаём по своей базе.
  ///
  /// Ответа ждём полторы секунды (ПП РФ № 1944): очередь у бара не стоит из-за
  /// связи. Не успел — продаём, а [late] приходит следом ([settleLate]).
  Future<SellCheck> sellCheck(MarkingCode m, {required String receiptId}) async {
    SellCheck no(String why) => (problem: why, note: null, permit: null, late: null);
    final sold = await soldProblem(m, receiptId: receiptId);
    if (sold != null) return no(sold);
    try {
      final asked = checkOnlineStatus(m);
      final ChestnyZnakCodeCheck? online;
      try {
        online = await asked.timeout(answerWithin);
      } on TimeoutException {
        return (
          problem: null,
          note: 'Честный знак не ответил вовремя — продаём, ответ придёт следом',
          permit: null,
          late: asked,
        );
      }
      if (online == null) return (problem: null, note: null, permit: null, late: null);
      final bad = refusalOf(online);
      if (bad != null) return no(bad);
      return (
        late: null,
        problem: null,
        note: null,
        permit: online.reqId.isEmpty ? null : MarkingPermit(reqId: online.reqId, reqTimestamp: online.reqTimestamp),
      );
    } on ChestnyZnakApiException catch (e) {
      return (
        problem: null,
        note: 'Честный знак: онлайн-проверка недоступна (${humanError(e, lower: true)}), код принят по локальной проверке',
        permit: null,
        late: null,
      );
    }
  }

  static const answerWithin = Duration(milliseconds: 1500);

  /// Почему «Честный знак» не даёт продать; null — можно.
  static String? refusalOf(ChestnyZnakCodeCheck c) => !c.valid
      ? activePiot != null && c.errorMessage != null
          ? 'Честный знак: ${c.errorMessage} — продавать нельзя'
          : 'Код не найден в системе «Честный знак» — похоже на подделку, продавать нельзя'
      : c.alreadyRetired
          ? 'Этот код в «Честном знаке» уже выведен из оборота. Если товар списан при приёмке, выберите в '
              '«Интеграции → Честный знак» режим «Общепит»'
          : null;

  /// Ответ пришёл, когда товар уже в чеке: результат проверки — в чек, а
  /// запрет — отметкой, с которой счёт не оплатить ([refusedIn]).
  Future<void> settleLate(MarkingCode code, Future<ChestnyZnakCodeCheck?> late,
      {required String receiptId, void Function(String problem)? onRefused}) async {
    try {
      final c = await late;
      if (c == null) return;
      final bad = refusalOf(c);
      if (bad == null && c.reqId.isEmpty) return;
      final ref = AppScope.col('marking_codes_sold').doc(_docId(code));
      // Бутылку за это время могли убрать и продать в другом счёте.
      if ((await ref.get()).data()?['receiptId'] != receiptId) return;
      await ref.update(bad != null ? {'refused': bad} : {'permitReqId': c.reqId, 'permitReqTimestamp': c.reqTimestamp});
      if (bad != null) onRefused?.call(bad);
    } catch (_) {
      // Так и не ответил — продажа осталась с проверкой по своей базе.
    }
  }

  /// Что в этом счёте «Честный знак» продавать запретил: название и причина.
  Future<List<String>> refusedIn(String receiptId, {required Map<String, int> qty}) async {
    final docs = (await AppScope.col('marking_codes_sold').where('receiptId', isEqualTo: receiptId).get()).docs;
    if (docs.every((d) => d.data()['refused'] == null)) return const [];
    return [
      for (final e in qty.entries)
        for (final d in _used(docs, e.key, e.value))
          if (d.data()['refused'] is String) '${d.data()['itemName']}: ${d.data()['refused']}',
    ];
  }

  /// Коды, которые правда в чеке: [qty] последних. Отсканировали бутылку,
  /// убрали её из счёта и взяли другую — код первой остаётся в базе, но
  /// продаётся вторая.
  static List<QueryDocumentSnapshot<Map<String, dynamic>>> _used(
      Iterable<QueryDocumentSnapshot<Map<String, dynamic>>> docs, String itemId, int qty) {
    // Время ставит сервер: пока его нет, код отсканирован только что.
    int at(QueryDocumentSnapshot<Map<String, dynamic>> d) {
      final t = d.data()['soldAt'];
      return t is Timestamp ? t.millisecondsSinceEpoch : 4000000000000000;
    }

    final list = docs.where((d) => d.data()['menuItemId'] == itemId).toList()..sort((a, b) => at(a).compareTo(at(b)));
    return list.length <= qty ? list : list.sublist(list.length - (qty < 0 ? 0 : qty));
  }

  /// Позиции [left] в счёте стало меньше (сколько осталось): лишние коды
  /// забываем — упаковка на полке, её продадут в другом чеке.
  Future<void> release(String receiptId, Map<String, int> left) async {
    final docs = (await AppScope.col('marking_codes_sold').where('receiptId', isEqualTo: receiptId).get()).docs;
    if (docs.isEmpty) return;
    final batch = AppDb.instance.batch();
    var any = false;
    for (final e in left.entries) {
      final keep = {for (final d in _used(docs, e.key, e.value)) d.id};
      for (final d in docs) {
        if (d.data()['menuItemId'] != e.key || keep.contains(d.id)) continue;
        batch.delete(d.reference);
        any = true;
      }
    }
    if (any) await batch.commit();
  }

  /// Счёт разделили или объединили: коды едут за своими позициями — иначе
  /// бутылка попала бы в кассовый чек без кода. [moved], [kept] — сколько
  /// штук позиции ушло в счёт [toId] и осталось в [fromId].
  Future<void> followItems(String fromId, String toId,
      {required Map<String, int> moved, Map<String, int> kept = const {}}) async {
    final docs = (await AppScope.col('marking_codes_sold').where('receiptId', isEqualTo: fromId).get()).docs;
    if (docs.isEmpty) return;
    final batch = AppDb.instance.batch();
    for (final e in moved.entries) {
      for (final d in _used(docs, e.key, e.value + (kept[e.key] ?? 0)).take(e.value)) {
        batch.update(d.reference, {'receiptId': toId});
      }
    }
    await batch.commit();
  }

  /// Онлайн-проверка кода напрямую в ИС МП «Честный знак» (методом
  /// `codes/check` — см. `chestny_znak_api_service.dart`). Возвращает null,
  /// если в Настройках → Интеграции не задан токен — тогда сканирование
  /// продолжает работать только на локальной проверке [isAlreadySold], без
  /// онлайн-части.
  Future<ChestnyZnakCodeCheck?> checkOnlineStatus(MarkingCode code) async {
    if (FiscalHub.remote) {
      return activePiot == null && activeChestnyZnakApi == null ? null : FiscalHub.checkCode(code.forKkt);
    }
    // ТС ПИоТ (с 2026 — обязательный способ проверки) — если подключён.
    final piot = activePiot;
    if (piot != null) {
      final results = await piot.checkCodes([code.forKkt]);
      return results.isEmpty ? null : results.first;
    }
    final api = activeChestnyZnakApi;
    if (api == null) return null;
    final results = await api.checkCodes([code.forKkt]);
    return results.isEmpty ? null : results.first;
  }

  /// Помечает код как использованный в чеке [receiptId] и кладёт его в
  /// очередь на фактическое списание в ИС МП (см. класс-докстринг — само
  /// списание произойдёт при пробитии чека через онлайн-кассу, когда она
  /// будет подключена; до этого момента запись в очереди носит учётный
  /// характер и не является легальным выводом из оборота).
  ///
  /// [menuItemId]/[itemName] — позиция меню, при сканировании которой был
  /// считан этот код. Нужны, чтобы на экране оплаты сопоставить код именно
  /// с той строкой чека (а не воткнуть его в чек "куда попало") — см.
  /// [codesForReceiptDetailed] и `payment_screen.dart`.
  Future<void> attachToReceipt(
    MarkingCode code, {
    required String receiptId,
    String menuItemId = '',
    String itemName = '',
    MarkingPermit? permit,
  }) async {
    final device = kSaasMode ? await DeviceName.label().catchError((Object _) => '') : '';
    await AppScope.col('marking_codes_sold').doc(_docId(code)).set({
      // На какой кассе отсканировали — для экрана «Маркировка».
      if (device.isNotEmpty) 'device': device,
      // Результат проверки в «Честном знаке» (разрешительный режим) — уйдёт
      // в чек отраслевым реквизитом.
      if (permit != null) 'permitReqId': permit.reqId,
      if (permit != null) 'permitReqTimestamp': permit.reqTimestamp,
      'gtin': code.gtin,
      'serial': code.serial,
      'raw': code.raw,
      'receiptId': receiptId,
      'menuItemId': menuItemId,
      'itemName': itemName,
      'soldAt': FieldValue.serverTimestamp(),
      // 'retiredAtOfd' проставится true после того, как SDK кассы
      // подтвердит, что код ушёл в чек и передан в ОФД.
      'retiredAtOfd': false,
    });
  }

  // SHA-256 от кода: одинаков на всех платформах. String.hashCode в вебе и
  // в Windows-сборке разный, да ещё и с коллизиями — по нему одну бутылку
  // можно было продать дважды с разных касс.
  String _docId(MarkingCode code) => _hash(code.uniqueKey);

  static String _hash(String v) => sha256.convert(utf8.encode(v)).toString();

  // Так назывались записи до перехода на SHA-256 — их тоже проверяем (как и
  // записи по коду целиком, до учёта «товар и номер»).
  String _legacyDocId(MarkingCode code) => code.raw.hashCode.toUnsigned(62).toString();

  /// Коды маркировки, привязанные к чеку [receiptId] (обычно — id сессии
  /// стола) — используются при сборке фискального чека, чтобы подставить
  /// их в позиции (тег ФФД 1162, см. `fiscal_receipt.dart`).
  Future<List<MarkingCode>> codesForReceipt(String receiptId) async {
    final detailed = await codesForReceiptDetailed(receiptId);
    return detailed.map((e) => e.code).toList();
  }

  /// То же самое, что [codesForReceipt], но вместе с позицией меню, к
  /// которой код был привязан при сканировании — по ней экран оплаты
  /// сопоставляет код с конкретной строкой чека (см. `payment_screen.dart`,
  /// `_sendToKassa`).
  ///
  /// [qty] — сколько штук позиции в чеке: лишние коды (упаковку убрали) не
  /// берём.
  Future<List<AttachedMarkingCode>> codesForReceiptDetailed(String receiptId, {Map<String, int>? qty}) async {
    final snap =
        await AppScope.col('marking_codes_sold').where('receiptId', isEqualTo: receiptId).get();
    final docs = qty == null ? snap.docs : [for (final e in qty.entries) ..._used(snap.docs, e.key, e.value)];
    return docs
        .map((d) => AttachedMarkingCode(
              code: MarkingCode(
                // Без жёстких приведений: запись без поля не должна ронять
                // отправку чека в ККТ (вся фискализация падала бы с ошибкой).
                raw: (d.data()['raw'] as String?) ?? '',
                gtin: (d.data()['gtin'] as String?) ?? '',
                serial: (d.data()['serial'] as String?) ?? '',
              ),
              menuItemId: (d.data()['menuItemId'] as String?) ?? '',
              itemName: (d.data()['itemName'] as String?) ?? '',
              permit: (d.data()['permitReqId'] as String?)?.isNotEmpty == true
                  ? MarkingPermit(
                      reqId: d.data()['permitReqId'] as String,
                      reqTimestamp: (d.data()['permitReqTimestamp'] ?? '').toString(),
                    )
                  : null,
            ))
        .toList();
  }
}

/// Код маркировки вместе с позицией меню, к которой он был привязан при
/// сканировании (см. [ChestnyZnakService.attachToReceipt]).
class AttachedMarkingCode {
  final MarkingCode code;
  final String menuItemId;
  final String itemName;
  final MarkingPermit? permit;
  const AttachedMarkingCode({required this.code, required this.menuItemId, required this.itemName, this.permit});
}