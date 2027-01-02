import 'package:cloud_firestore/cloud_firestore.dart';

import '../models/marking_code.dart';
import '../models/session_model.dart';
import '../utils/scan_code.dart';
import 'app_scope.dart';
import 'chestny_znak_api_service.dart';
import 'chestny_znak_service.dart';
import 'egais_bottles.dart';
import 'egais_service.dart';
import 'piot_service.dart';

/// Где сейчас упаковка с этим кодом.
enum MarkState {
  open('В открытом счёте'),
  sold('Продана'),
  returned('Вернули'),
  free('Не продана'),
  refused('Продавать нельзя');

  final String label;
  const MarkState(this.label);
}

/// Отсканированный код «Честного знака» и чек, в котором он стоит.
class MarkRow {
  final String id, name, gtin, serial, sessionId, table, device, note;
  final MarkState state;
  final DateTime? scannedAt, closedAt;
  final double total;

  /// Номер фискального документа, если касса его прислала.
  final String fd;
  const MarkRow({
    required this.id,
    required this.state,
    this.name = '',
    this.gtin = '',
    this.serial = '',
    this.sessionId = '',
    this.table = '',
    this.device = '',
    this.note = '',
    this.scannedAt,
    this.closedAt,
    this.total = 0,
    this.fd = '',
  });

  static DateTime? _at(Object? v) => v is Timestamp ? v.toDate() : null;

  /// [mark] — запись о коде, [check] — счёт, к которому он привязан (null —
  /// счёта больше нет).
  factory MarkRow.of(String id, Map<String, dynamic> mark, Map<String, dynamic>? check, {double total = 0}) {
    final refused = mark['refused'];
    final fiscal = check?['fiscalResult'];
    final main = fiscal is Map ? fiscal['main'] : null;
    final bill = check?['billReceipt'];
    final fd = '${(main is Map ? main['fd'] : null) ?? (bill is Map ? bill['fd'] : null) ?? ''}';
    final state = check == null
        ? MarkState.sold
        : check['training'] == true || check['status'] == 'cancelled'
            ? MarkState.free
            : check['refunded'] == true
                ? MarkState.returned
                : check['status'] == 'closed'
                    ? MarkState.sold
                    : refused is String
                        ? MarkState.refused
                        : MarkState.open;
    return MarkRow(
      id: id,
      state: state,
      name: '${mark['itemName'] ?? ''}',
      gtin: '${mark['gtin'] ?? ''}',
      serial: '${mark['serial'] ?? ''}',
      sessionId: '${mark['receiptId'] ?? ''}',
      table: '${check?['tableName'] ?? ''}',
      device: '${mark['device'] ?? ''}',
      note: refused is String
          ? refused
          : check == null
              ? 'Счёт удалён'
              : check['status'] == 'closed' && check['fiscalError'] is String && check['fiscalReceiptPrinted'] != true
                  ? 'Кассовый чек не пробит: ${check['fiscalError']}'
                  : '',
      scannedAt: _at(mark['soldAt']),
      closedAt: _at(check?['refunded'] == true ? check!['refundedAt'] : check?['closedAt']),
      total: total,
      fd: fd,
    );
  }
}

/// Ответ на «Проверить марку».
class MarkCheck {
  final String title, text;
  final bool ok;

  /// Подробности: «Алкоголь 40 %», «Накладная № …».
  final List<(String, String)> facts;
  const MarkCheck(this.title, this.text, {required this.ok, this.facts = const []});
}

/// Журнал марок — только чтение: что отсканировали, где упаковка и в каком
/// она чеке (SaaS).
class MarksJournal {
  MarksJournal._();

  static CollectionReference<Map<String, dynamic>> get _col => AppScope.col('marking_codes_sold');

  static Stream<List<MarkRow>> stream({int limit = 200}) => _col
      .orderBy('soldAt', descending: true)
      .limit(limit)
      .snapshots()
      .asyncMap((s) => _rows(s.docs));

  static Future<List<MarkRow>> _rows(List<DocumentSnapshot<Map<String, dynamic>>> docs) async {
    final ids = {for (final d in docs) '${d.data()?['receiptId'] ?? ''}'}.where((x) => x.isNotEmpty).toSet().toList();
    final checks = <String, Map<String, dynamic>>{}, sums = <String, double>{};
    await Future.wait([
      for (var i = 0; i < ids.length; i += 30)
        AppScope.col('sessions')
            .where(FieldPath.documentId, whereIn: ids.sublist(i, i + 30 > ids.length ? ids.length : i + 30))
            .get()
            .then((s) {
          for (final d in s.docs) {
            checks[d.id] = d.data();
            sums[d.id] = SessionModel.fromDoc(d).totalWithDiscount;
          }
        }),
    ]);
    return [
      for (final d in docs)
        if ('${d.data()?['receiptId'] ?? ''}' case final sid) MarkRow.of(d.id, d.data() ?? const {}, checks[sid], total: sums[sid] ?? 0),
    ];
  }

  /// Торгует ли заведение маркированным: иначе кнопка в счёте только мешает.
  static Future<bool> inUse() async {
    if (activeEgaisService != null || activePiot != null || activeChestnyZnakApi != null) return true;
    try {
      return (await AppScope.col('inventoryItems').where('isMarked', isEqualTo: true).limit(1).get()).docs.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  /// Запись об этой упаковке, если её уже сканировали.
  static Future<MarkRow?> find(MarkingCode code) async {
    final docs = (await _col.where('gtin', isEqualTo: code.gtin).where('serial', isEqualTo: code.serial).limit(1).get()).docs;
    return docs.isEmpty ? null : (await _rows(docs)).first;
  }

  /// Что это за упаковка и можно ли её продать. Ничего не записывает.
  static Future<MarkCheck> check(String raw) async {
    final code = ScanCode.parse(raw);
    if (code.kind == ScanKind.alcohol) return _bottle(raw);
    final mark = MarkingCode.tryParse(raw);
    if (mark == null) {
      return const MarkCheck('Это не марка', 'Нужен квадратный код «Честного знака» или акцизная марка на бутылке.', ok: false);
    }
    final facts = <(String, String)>[('Код товара', mark.gtin), ('Номер', mark.serial)];
    final was = await find(mark);
    if (was != null) {
      if (was.name.isNotEmpty) facts.insert(0, ('Товар', was.name));
      if (was.table.isNotEmpty) facts.add(('Счёт', was.table));
    }
    if (was != null && const {MarkState.sold, MarkState.open, MarkState.refused}.contains(was.state)) {
      return MarkCheck(
        was.state == MarkState.sold ? 'Уже продана' : was.state == MarkState.open ? 'Уже в счёте' : 'Продавать нельзя',
        was.note.isNotEmpty ? was.note : was.state == MarkState.sold ? 'Второй раз продать эту упаковку нельзя.' : 'Упаковка стоит в открытом счёте.',
        ok: false,
        facts: facts,
      );
    }
    try {
      final online = await ChestnyZnakService().checkOnlineStatus(mark).timeout(const Duration(seconds: 8));
      if (online == null) {
        return MarkCheck('У вас не продавалась', 'Проверка в «Честном знаке» не подключена — это ответ только по вашей базе.', ok: true, facts: facts);
      }
      final bad = ChestnyZnakService.refusalOf(online);
      return bad == null
          ? MarkCheck('Можно продавать', '«Честный знак» подтвердил: код настоящий, товар в обороте.', ok: true, facts: facts)
          : MarkCheck('Продавать нельзя', bad, ok: false, facts: facts);
    } on ChestnyZnakApiException catch (e) {
      return MarkCheck('У вас не продавалась', '«Честный знак» не ответил: ${e.message}', ok: true, facts: facts);
    } catch (_) {
      return MarkCheck('У вас не продавалась', '«Честный знак» не ответил вовремя — проверьте ещё раз.', ok: true, facts: facts);
    }
  }

  static Future<MarkCheck> _bottle(String raw) async {
    final r = await EgaisBottles.lookup(raw);
    final b = r.bottle;
    final facts = <(String, String)>[
      if (b != null) ...[
        ('Напиток', '${b['name'] ?? ''}'),
        if ('${b['capacity'] ?? ''}'.isNotEmpty) ('Объём', '${b['capacity']} л'),
        if ('${b['abv'] ?? ''}'.isNotEmpty) ('Крепость', '${b['abv']} %'),
        if ('${b['waybillNo'] ?? ''}'.isNotEmpty) ('Накладная', '№ ${b['waybillNo']}'),
      ],
      ('Марка', EgaisBottles.markTitle(raw)),
    ];
    return r.problem == null
        ? MarkCheck('Бутылка ваша', 'Пришла по накладной, её можно вскрывать.', ok: true, facts: facts)
        : MarkCheck(b == null ? 'Такой бутылки нет' : 'Вскрывать нельзя', r.problem!, ok: false, facts: facts);
  }
}
