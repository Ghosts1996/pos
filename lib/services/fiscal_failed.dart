import 'dart:async';
import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart' show FieldValue;
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../build_info.dart';
import '../models/fiscal_receipt.dart';
import 'app_scope.dart';
import 'fiscal_hub.dart';
import 'guest_receipt.dart';
import 'fiscal_queue.dart';
import 'kassa_service.dart';

/// Кассовый чек, который сам уже не пробьётся: касса его отклонила или
/// программа закрылась, не дождавшись её ответа.
class FailedReceipt {
  /// Состав чека; null — касса закрылась раньше, чем его собрала.
  final FiscalReceipt? receipt;
  final String key, sessionId, table, error;
  final double sum;
  final DateTime at;

  /// Касса ответила отказом — чека точно нет, повтор уйдёт новым номером.
  final bool rejected;
  final int tries;
  const FailedReceipt({
    required this.key,
    required this.at,
    this.receipt,
    this.sessionId = '',
    this.table = '',
    this.error = '',
    this.sum = 0,
    this.rejected = true,
    this.tries = 0,
  });

  Map<String, dynamic> toJson() => {
        'key': key,
        'failedAt': at.toIso8601String(),
        if (receipt != null) 'receipt': receipt!.toJson(),
        'sessionId': sessionId,
        'table': table,
        'error': error,
        'sum': sum,
        'rejected': rejected,
        'tries': tries,
      };

  static FailedReceipt? fromJson(Map<String, dynamic> j) {
    try {
      final r = j['receipt'] is Map ? FiscalReceipt.fromJson(Map<String, dynamic>.from(j['receipt'] as Map)) : null;
      return FailedReceipt(
        key: j['key'] as String? ?? r!.receiptId,
        at: DateTime.parse(j['failedAt'] as String),
        receipt: r,
        sessionId: j['sessionId'] as String? ?? '',
        table: j['table'] as String? ?? '',
        error: j['error'] as String? ?? '',
        sum: r?.total ?? (j['sum'] as num?)?.toDouble() ?? 0,
        rejected: j['rejected'] as bool? ?? true,
        tries: (j['tries'] as num?)?.toInt() ?? 0,
      );
    } catch (_) {
      return null;
    }
  }
}

/// Непробитые кассовые чеки этого устройства (54-ФЗ): список виден в зале,
/// пока чек не пробьют снова или не отметят «пробил вручную». Раньше чек,
/// отклонённый при повторной отправке, молча оставался в памяти устройства,
/// а в «Истории чеков» числился пробитым.
class FiscalFailed {
  FiscalFailed._();

  static const _key = 'fiscal_failed_v1', _openKey = 'fiscal_open_v1';
  static const _show = Duration(days: 7);

  static final ValueNotifier<List<FailedReceipt>> list = ValueNotifier(const []);
  static Future<void> _chain = Future.value();

  /// Каждый тест экрана живёт со своими часами — очередь начинается заново.
  @visibleForTesting
  static void debugReset() => _chain = Future.value();

  static Future<T> _turn<T>(Future<T> Function() job) {
    final next = _chain.then((_) => job());
    _chain = next.then((_) {}, onError: (_) {});
    return next;
  }

  static Future<List<Map<String, dynamic>>> _read(SharedPreferences p, String key) async {
    try {
      return [for (final e in jsonDecode(p.getString(key) ?? '[]') as List) Map<String, dynamic>.from(e as Map)];
    } catch (_) {
      return [];
    }
  }

  static List<FailedReceipt> _parse(List<Map<String, dynamic>> raw) {
    final from = DateTime.now().subtract(_show);
    return [
      for (final e in raw.map(FailedReceipt.fromJson))
        if (e != null && e.at.isAfter(from)) e
    ];
  }

  static Future<void> _update(List<FailedReceipt> Function(List<FailedReceipt> cur) change) => _turn(() async {
        final p = await SharedPreferences.getInstance();
        final next = change(_parse(await _read(p, _key)));
        final last = next.length > 50 ? next.sublist(next.length - 50) : next;
        await p.setString(_key, jsonEncode([for (final e in last) e.toJson()]));
        list.value = last;
      });

  /// Запуск кассы: показать прежние и подобрать чеки, на которых программа
  /// закрылась между оплатой и ответом онлайн-кассы.
  static Future<void> start() async {
    try {
      final p = await SharedPreferences.getInstance();
      final open = await _read(p, _openKey);
      await p.remove(_openKey);
      await _update((cur) => [
            ...cur,
            for (final o in open)
              if (!cur.any((e) => e.key == o['sessionId']))
                FailedReceipt(
                  key: '${o['sessionId']}',
                  sessionId: '${o['sessionId']}',
                  table: '${o['table'] ?? ''}',
                  sum: (o['sum'] as num?)?.toDouble() ?? 0,
                  at: DateTime.tryParse('${o['at']}') ?? DateTime.now(),
                  rejected: false,
                  error: 'программа закрылась, не дождавшись ответа кассы',
                ),
          ]);
      for (final o in open) {
        await _mark('${o['sessionId']}', {'fiscalReceiptPrinted': false, 'fiscalError': 'касса закрылась до ответа ККТ'});
      }
    } catch (_) {
      // Память устройства недоступна — чек виден в «Истории чеков».
    }
  }

  /// Счёт сейчас закроют, и чек пойдёт в онлайн-кассу.
  static Future<void> opened(String sessionId, String table, double sum) => _open((l) => [
        ...l.where((e) => e['sessionId'] != sessionId),
        {'sessionId': sessionId, 'table': table, 'sum': sum, 'at': DateTime.now().toIso8601String()},
      ]);

  /// Касса ответила (пробила, поставила в очередь или отказала).
  static Future<void> done(String sessionId) =>
      _open((l) => l.where((e) => e['sessionId'] != sessionId).toList());

  static Future<void> _open(List<Map<String, dynamic>> Function(List<Map<String, dynamic>>) change) =>
      _turn(() async {
        try {
          final p = await SharedPreferences.getInstance();
          await p.setString(_openKey, jsonEncode(change(await _read(p, _openKey))));
        } catch (_) {}
      });

  /// Чек продажи из счёта — его номер и есть номер счёта («-2» — второе
  /// юрлицо). Авансы, возвраты и чеки доставки к счёту не привязываем.
  static String sessionOf(FiscalReceipt r) {
    if (r.refund || r.advance || r.creditPayment || r.fullPrepayment) return '';
    if (RegExp(r'-(dprepay|dfull|refund)$').hasMatch(r.receiptId)) return '';
    // «-p» — повтор без кодов товара, «-b1» — чек, пробитый до оплаты.
    var id = r.receiptId.replaceFirst(RegExp(r'-p$'), '');
    if (r.entity == '2') id = id.replaceFirst(RegExp(r'-2$'), '');
    return id.replaceFirst(RegExp(r'-b\d+$'), '');
  }

  /// Чек из очереди касса отклонила: счёт давно закрыт и числится пробитым.
  static Future<void> fromQueue(FiscalReceipt r, String error) async {
    final id = sessionOf(r);
    await keep(r, error, sessionId: id);
    await _mark(id, {'fiscalReceiptPrinted': false, 'fiscalError': error});
  }

  /// Касса отклонила чек: запомнить до решения кассира.
  static Future<void> keep(FiscalReceipt r, String error, {String sessionId = '', String table = ''}) => _update((cur) => [
        ...cur.where((e) => e.key != r.receiptId),
        FailedReceipt(
            key: r.receiptId, at: DateTime.now(), receipt: r, sessionId: sessionId, table: table, error: error, sum: r.total),
      ]);

  /// Чек собрать не удалось — остаётся напоминание с суммой.
  static Future<void> remind(String sessionId, String table, double sum, String error) => _update((cur) => [
        ...cur.where((e) => e.key != sessionId),
        FailedReceipt(key: sessionId, at: DateTime.now(), sessionId: sessionId, table: table, error: error, sum: sum),
      ]);

  /// Пробить ещё раз. Отклонённый чек уходит под новым номером: на прежний
  /// номер онлайн-касса ответила бы прежним отказом.
  static Future<FiscalReceiptResult> retry(FailedReceipt f) async {
    final r = f.receipt!;
    final next = f.rejected ? r.copyWith(receiptId: '${f.key}-r${f.tries + 1}') : r;
    final res = FiscalHub.remote ? await FiscalHub.send(next) : await FiscalQueue.sendSafe(kassaFor(next), next);
    if (res.success) {
      if (kSaasMode && f.sessionId.isNotEmpty) await GuestReceipt.saveFiscal(next, res, sessionId: f.sessionId);
      await _solved(f, next);
    } else if (!res.unreachable) {
      await _update((cur) => [
            for (final e in cur)
              e.key != f.key
                  ? e
                  : FailedReceipt(
                      key: f.key,
                      at: f.at,
                      receipt: r,
                      sessionId: f.sessionId,
                      table: f.table,
                      error: res.errorMessage ?? f.error,
                      sum: f.sum,
                      tries: f.tries + 1)
          ]);
    }
    return res;
  }

  /// Кассир пробил чек на ККТ сам.
  static Future<void> byHand(FailedReceipt f) => _solved(f, null);

  static Future<void> _solved(FailedReceipt f, FiscalReceipt? sent) async {
    await _update((cur) => cur.where((e) => e.key != f.key).toList());
    if (f.sessionId.isEmpty || list.value.any((e) => e.sessionId == f.sessionId)) return;
    // Состав пробитого чека нужен для возврата. Два юрлица — чек второго
    // мог сохраниться раньше: свой кладём рядом, а не поверх.
    final saved = sent == null ? null : (sent.toJson()..remove('buyerContact'));
    var beside = false;
    if (saved != null) {
      try {
        final doc = await AppScope.col('sessions').doc(f.sessionId).get().timeout(const Duration(seconds: 5));
        beside = doc.data()?['fiscalReceipt'] is Map;
      } catch (_) {}
    }
    await _mark(f.sessionId, {
      'fiscalReceiptPrinted': true,
      'fiscalError': FieldValue.delete(),
      if (saved != null && !beside) 'fiscalReceipt': saved,
      if (saved != null && beside) 'fiscalReceiptMore': FieldValue.arrayUnion([saved]),
    });
  }

  static Future<void> _mark(String sessionId, Map<String, Object?> data) async {
    if (sessionId.isEmpty) return;
    try {
      await AppScope.col('sessions').doc(sessionId).update(data).timeout(const Duration(seconds: 5));
    } catch (_) {
      // Нет связи — запись уже в очереди; чека нет в базе — отметка не нужна.
    }
  }
}
