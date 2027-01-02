import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;

import '../models/fiscal_receipt.dart';
import '../utils/z_report.dart';
import 'kassa_service.dart';

/// Фискальный регистратор АТОЛ, который стоит в заведении, — через
/// «Веб-сервер ККТ» из драйвера АТОЛ 10 (JSON-задания, `/api/v2/requests`,
/// порт 16732). Веб-сервер ставится на компьютер или на саму смарт-кассу,
/// к которому подключён регистратор, касса ZalPOS отправляет ему задания по
/// локальной сети.
///
/// Интернет для этого не нужен: чек печатается и записывается в
/// фискальный накопитель сразу, а в ОФД ФН отправит его сам, когда связь
/// вернётся (на это у ФН есть 30 дней).
///
/// Номер задания — id чека ([FiscalReceipt.receiptId]): повторная отправка
/// того же чека после обрыва связи не пробьёт его второй раз — веб-сервер
/// ответит 409, и мы просто заберём результат первого задания.
class AtolLocalKassaService implements KassaService, LocalKkt {
  /// Адрес веб-сервера: `192.168.1.50`, `192.168.1.50:16732` или полный URL.
  final String baseUrl;
  final FiscalTaxSystem taxSystem;

  /// ФФД 1.2 (нужен для маркировки) или 1.05.
  final bool ffd12;

  /// Кассир (теги 1021/1203). Пусто — регистратор возьмёт кассира из своих
  /// настроек.
  final String cashierName;
  final String cashierInn;

  static const defaultPort = 16732;

  AtolLocalKassaService({
    required String address,
    this.taxSystem = FiscalTaxSystem.osn,
    this.ffd12 = true,
    this.cashierName = '',
    this.cashierInn = '',
  }) : baseUrl = normalizeAddress(address);

  static String normalizeAddress(String raw) {
    var a = raw.trim().replaceAll(RegExp(r'/+$'), '');
    if (a.isEmpty) return '';
    if (!a.startsWith('http://') && !a.startsWith('https://')) a = 'http://$a';
    final uri = Uri.tryParse(a);
    if (uri == null || uri.host.isEmpty) return '';
    return uri.hasPort ? '${uri.scheme}://${uri.host}:${uri.port}' : '${uri.scheme}://${uri.host}:$defaultPort';
  }

  @override
  bool get isAvailable => baseUrl.isNotEmpty;

  static String paymentType(String type) {
    switch (type) {
      case 'cash':
        return 'cash';
      case 'card':
        return 'electronically';
      case 'prepayment':
        return 'prepaid';
      case 'credit':
        return 'credit';
      default:
        return 'other';
    }
  }

  String _paymentObject(FiscalReceiptItem i, [bool fullPrepayment = false]) {
    final marked = ffd12 && !fullPrepayment && i.hasCode;
    switch (i.paymentObject) {
      case FiscalPaymentObject.service:
        return 'service';
      case FiscalPaymentObject.payment:
        return 'payment';
      case FiscalPaymentObject.excise:
        return marked ? 'exciseWithMarking' : 'excise';
      case FiscalPaymentObject.job:
        return 'job';
      case FiscalPaymentObject.deposit:
        return 'deposit';
      case FiscalPaymentObject.other:
        return 'another';
      case FiscalPaymentObject.commodity:
      case FiscalPaymentObject.markedGood:
        return marked ? 'commodityWithMarking' : 'commodity';
    }
  }

  /// Способ расчёта позиции (тег 1214) по протоколу ДТО 10.
  static String itemPaymentMethod(FiscalReceipt r) => r.creditPayment
      ? 'creditPayment'
      : r.hasCredit
          ? (r.creditOnly ? 'credit' : 'partialPayment')
          : r.advance
              ? 'advance'
              : r.fullPrepayment
                  ? 'fullPrepayment'
                  : 'fullPayment';

  /// Статус маркированного товара по протоколу ДТО 10: продан, мерный
  /// (разливное пиво) в стадии реализации или возвращён.
  static String markStatus(FiscalReceiptItem i, {bool refund = false}) =>
      refund ? (i.measured ? 'itemDryReturn' : 'itemPieceReturn') : (i.measured ? 'itemDryForSale' : 'itemPieceSold');

  Map<String, dynamic> _item(FiscalReceiptItem i, [bool fullPrepayment = false, bool advance = false, String? method, bool refund = false]) {
    // Код маркировки выбывает при передаче товара — в чек предоплаты не идёт.
    final marked = ffd12 && !fullPrepayment && i.hasCode;
    final info = i.industry;
    return {
      'type': 'position',
      'name': i.name,
      'price': roundKopecks(i.price),
      'quantity': i.quantity,
      'amount': i.sum,
      'paymentMethod': method ?? (advance ? 'advance' : fullPrepayment ? 'fullPrepayment' : 'fullPayment'),
      'paymentObject': _paymentObject(i, fullPrepayment),
      'tax': {'type': i.vat.providerCode},
      if (ffd12) 'measurementUnit': i.byKg ? 'kilogram' : i.byLiter ? 'liter' : 'piece',
      if (marked)
        'imcParams': {
          'imcType': 'auto',
          'imc': base64.encode(utf8.encode(i.markingCode!)),
          'itemEstimatedStatus': markStatus(i, refund: refund),
          'imcModeProcessing': 0,
        },
      if (marked && info != null)
        'industryInfo': [
          {
            'fois': IndustryInfo.federalId,
            'date': info.dateAtol, // драйвер АТОЛ ждёт год вперёд
            'number': info.number,
            'industryAttribute': info.value,
          },
        ],
    };
  }

  @visibleForTesting
  Map<String, dynamic> buildTask(FiscalReceipt receipt) {
    final contact = splitReceiptContact(receipt.buyerContact);
    final emailOrPhone = contact.email ?? contact.phone;
    final items = receipt.items
        .map((i) => _item(i, receipt.fullPrepayment || receipt.advance || receipt.creditPayment, receipt.advance,
            itemPaymentMethod(receipt), receipt.refund))
        .toList();
    return {
      'type': receipt.refund ? 'sellReturn' : 'sell',
      // Код маркировки регистратор проверяет перед чеком сам: без этой
      // отметки он отвечает «код не проверен» и чек по ФФД 1.2 не пробивает.
      if (items.any((i) => i.containsKey('imcParams'))) 'validateMarkingCodes': true,
      'taxationType': taxSystem.name,
      // Кассир из настроек кассы, иначе — кто провёл расчёт (тег 1021).
      if (cashierName.isNotEmpty || receipt.cashier.isNotEmpty)
        'operator': {'name': cashierName.isNotEmpty ? cashierName : receipt.cashier, if (cashierInn.isNotEmpty && cashierName.isNotEmpty) 'vatin': cashierInn},
      if (emailOrPhone != null) 'clientInfo': {'emailOrPhone': emailOrPhone},
      'items': items,
      'payments': receipt.payments
          .map((p) => {'type': paymentType(p.type), 'sum': roundKopecks(p.amount)})
          .toList(),
      'total': receipt.total,
    };
  }

  Future<http.Response> _post(String uuid, Map<String, dynamic> task) => http
      .post(
        Uri.parse('$baseUrl/api/v2/requests'),
        headers: {'Content-Type': 'application/json; charset=utf-8'},
        body: jsonEncode({
          'uuid': uuid,
          'request': [task],
        }),
      )
      .timeout(const Duration(seconds: 6));

  /// Результат задания: `ready` — выполнено, `error` — регистратор
  /// отказал, иначе ещё в очереди. null — так и не дождались.
  Future<Map<String, dynamic>?> _waitResult(String uuid, {int attempts = 30}) async {
    for (var i = 0; i < attempts; i++) {
      await Future.delayed(Duration(milliseconds: i == 0 ? 300 : 700));
      final resp = await http.get(Uri.parse('$baseUrl/api/v2/requests/$uuid')).timeout(const Duration(seconds: 5));
      if (resp.statusCode != 200) continue;
      final data = jsonDecode(utf8.decode(resp.bodyBytes, allowMalformed: true));
      final results = data is Map ? data['results'] : null;
      if (results is! List || results.isEmpty) continue;
      final r = Map<String, dynamic>.from(results.first as Map);
      final status = r['status'];
      if (status == 'ready' || status == 'error') return r;
    }
    return null;
  }

  static String _error(Map<String, dynamic> r) {
    final text = r['errorDescription'] ?? 'ошибка регистратора';
    return r['errorCode'] != null ? '$text (код ${r['errorCode']})' : '$text';
  }

  @override
  Future<FiscalReceiptResult> sendReceipt(FiscalReceipt receipt) async {
    if (!isAvailable) return const FiscalReceiptResult.failure('Не указан адрес веб-сервера АТОЛ');
    if (!ffd12 && receipt.items.any((i) => i.hasMark)) {
      return const FiscalReceiptResult.failure(
          'Маркированный товар пробивается только по ФФД 1.2 — переключите формат в Настройках → Интеграции.');
    }
    final uuid = receipt.receiptId;
    try {
      final resp = await _post(uuid, buildTask(receipt));
      // 409 — задание с этим номером уже есть (чек отправляли до обрыва
      // связи): не пробиваем заново, а берём его результат.
      if (resp.statusCode != 201 && resp.statusCode != 200 && resp.statusCode != 409) {
        return FiscalReceiptResult.failure('Веб-сервер АТОЛ не принял чек (HTTP ${resp.statusCode}): ${resp.body}');
      }
      // Проверка маркировки идёт через интернет регистратора — ждём дольше.
      final marked = receipt.items.any((i) => i.hasMark);
      final r = await _waitResult(uuid, attempts: marked ? 60 : 30);
      if (r == null) return FiscalReceiptResult.success(fiscalDocumentNumber: uuid, pending: true);
      if (r['status'] == 'error') return FiscalReceiptResult.failure('Регистратор отказал: ${_error(r)}');
      final result = r['result'];
      final fp = result is Map ? result['fiscalParams'] : null;
      final params = fp is Map ? fp : const {};
      return FiscalReceiptResult.success(
        fiscalDocumentNumber: params['fiscalDocumentNumber']?.toString(),
        fiscalSign: params['fiscalDocumentSign']?.toString(),
        fnNumber: params['fnNumber']?.toString(),
        fiscalTime: fiscalTimeOf(params['fiscalDocumentDateTime']),
      );
    } catch (e) {
      if (isNetworkError(e)) {
        return FiscalReceiptResult.unreachable(
            'Регистратор АТОЛ не отвечает по адресу $baseUrl — проверьте, что он включён и веб-сервер запущен');
      }
      return FiscalReceiptResult.failure('Ошибка обмена с регистратором: $e');
    }
  }

  /// Отчёт о закрытии смены на регистраторе (Z-отчёт ККТ). Регистратор
  /// печатает его сам и отправляет в ОФД. Смена уже закрыта — тоже успех:
  /// закрывать нечего.
  @override
  Future<ZFiscal> closeShift({String uuid = ''}) async {
    if (!isAvailable) return const ZFiscal(ok: false, error: 'Не указан адрес веб-сервера АТОЛ');
    final id = uuid.isEmpty ? 'z-${DateTime.now().millisecondsSinceEpoch}' : uuid;
    try {
      final resp = await _post(id, {
        'type': 'closeShift',
        if (cashierName.isNotEmpty) 'operator': {'name': cashierName, if (cashierInn.isNotEmpty) 'vatin': cashierInn},
      });
      if (resp.statusCode != 201 && resp.statusCode != 200 && resp.statusCode != 409) {
        return ZFiscal(ok: false, error: 'Веб-сервер АТОЛ не принял задание (HTTP ${resp.statusCode})');
      }
      final r = await _waitResult(id);
      if (r == null) return const ZFiscal(ok: false, error: 'Регистратор не ответил. Проверьте, что он включён, и повторите');
      if (r['status'] == 'error') {
        final text = _error(r);
        // «Смена закрыта» — Z на ККТ уже снят (или чеков в смене не было).
        if (RegExp(r'смена закрыта|shift.*closed', caseSensitive: false).hasMatch(text)) {
          return const ZFiscal(ok: true, error: 'смена на ККТ уже была закрыта');
        }
        return ZFiscal(ok: false, error: 'Регистратор отказал: $text');
      }
      final result = r['result'];
      final fp = result is Map && result['fiscalParams'] is Map ? result['fiscalParams'] as Map : const {};
      return ZFiscal(
        ok: true,
        shiftNumber: (fp['shiftNumber'] as num?)?.toInt() ?? 0,
        documentNumber: fp['fiscalDocumentNumber']?.toString() ?? '',
        fiscalSign: fp['fiscalDocumentSign']?.toString() ?? '',
        fnNumber: fp['fnNumber']?.toString() ?? '',
      );
    } catch (e) {
      return ZFiscal(
          ok: false,
          error: isNetworkError(e)
              ? 'Регистратор АТОЛ не отвечает по адресу $baseUrl'
              : 'Ошибка обмена с регистратором: $e');
    }
  }

  /// Проверка связи без чека: состояние регистратора (смена, бумага).
  @override
  Future<KassaState> checkStatus() async {
    if (!isAvailable) return const KassaState.down('Укажите адрес веб-сервера АТОЛ');
    final uuid = 'status-${DateTime.now().millisecondsSinceEpoch}';
    try {
      final resp = await _post(uuid, {'type': 'getDeviceStatus'});
      if (resp.statusCode != 201 && resp.statusCode != 200) {
        return KassaState.down('Веб-сервер ответил HTTP ${resp.statusCode}');
      }
      final r = await _waitResult(uuid, attempts: 12);
      if (r == null) return const KassaState.down('Веб-сервер на связи, но регистратор не ответил — проверьте кабель и питание');
      if (r['status'] == 'error') return KassaState.down('Регистратор: ${_error(r)}');
      final result = r['result'];
      final st = result is Map && result['deviceStatus'] is Map ? result['deviceStatus'] as Map : const {};
      final shift = switch (st['shift']) {
        'opened' || 'expired' => 'смена открыта',
        'closed' => 'смена закрыта (откроется с первым чеком)',
        _ => 'состояние смены неизвестно',
      };
      return KassaState(true, 'Регистратор на связи: $shift', warn: <String?>[
        if (st['shift'] == 'expired') 'Смена дольше 24 часов: касса не пробьёт чек, закройте смену Z-отчётом',
        if (st['paperPresent'] == false) 'Нет чековой ленты',
        if (st['coverOpened'] == true) 'Открыта крышка',
        if (st['blocked'] == true) 'Регистратор заблокирован',
        await _ofd('$uuid-ofd'),
      ].nonNulls.toList());
    } catch (e) {
      return KassaState.down(isNetworkError(e)
          ? 'Нет связи с $baseUrl — проверьте адрес, что регистратор включён и веб-сервер АТОЛ запущен'
          : 'Ошибка: $e');
    }
  }

  /// Сколько чеков не ушло в ОФД. Старый драйвер такого задания не знает —
  /// тогда молчим, а не пугаем.
  Future<String?> _ofd(String uuid) async {
    try {
      final resp = await _post(uuid, {'type': 'ofdExchangeStatus'});
      if (resp.statusCode != 201 && resp.statusCode != 200) return null;
      final r = await _waitResult(uuid, attempts: 6);
      final result = r?['result'];
      final st = result is Map && result['status'] is Map ? result['status'] as Map : const {};
      return KassaState.ofd((st['notSentCount'] as num?)?.toInt() ?? 0, DateTime.tryParse('${st['notSentFirstDocDateTime'] ?? ''}'));
    } catch (_) {
      return null;
    }
  }
}
