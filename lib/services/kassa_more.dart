import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;

import '../models/fiscal_receipt.dart';
import '../utils/z_report.dart';
import 'kassa_service.dart';

/// Ещё три способа пробить чек (SaaS, просьба владельца 11.12.2026):
///
///  * [KkmServerKassaService] — программа kkmserver на компьютере в зале
///    (kkmserver.ru). Через неё работают регистраторы ШТРИХ-М, РР-Электро,
///    Дримкас-Ф, Эвотор, Меркурий, Пионер и другие: касса шлёт чек по
///    локальной сети, как в АТОЛ в зале, — без интернета тоже.
///  * [CloudKassirKassaService] — облачная касса CloudKassir
///    (api.cloudpayments.ru/kkt, сверено с developers.cloudkassir.ru).
///  * [DreamkasCloudKassaService] — касса Дримкас через «Кабинет Дримкас»
///    (kabinet.dreamkas.ru/api): чек уходит в облако, печатает сама касса.
///
/// Общие коды тегов ФФД (числами) — здесь же, одинаковые для kkmserver и
/// CloudKassir.

/// Способ расчёта (тег 1214) числом: 1 предоплата 100 %, 3 аванс,
/// 4 полный расчёт, 5 частичный расчёт и кредит, 6 передача в кредит,
/// 7 оплата кредита.
int fiscalMethodCode(FiscalReceipt r) => r.creditPayment
    ? 7
    : r.hasCredit
        ? (r.creditOnly ? 6 : 5)
        : r.advance
            ? 3
            : r.fullPrepayment
                ? 1
                : 4;

/// Код маркировки уходит в чек только при передаче товара — не в предоплату,
/// аванс и оплату кредита.
bool _markHere(FiscalReceipt r, FiscalReceiptItem i) =>
    !r.fullPrepayment && !r.advance && !r.creditPayment && i.hasCode;

/// Предмет расчёта (тег 1212) числом: 1 товар, 2 подакцизный, 3 работа,
/// 4 услуга, 10 платёж, 13 иное, 19 залог; маркированные по ФФД 1.2 — 31
/// (подакцизный) и 33 (товар).
int fiscalObjectCode(FiscalReceipt r, FiscalReceiptItem i) => i.paymentObject.ffd12Code(marked: _markHere(r, i));

/// Мера количества (тег 2108): 0 штуки, 11 килограммы, 41 литры.
int fiscalUnitCode(FiscalReceiptItem i) => i.byKg ? 11 : i.byLiter ? 41 : 0;

/// Ставка НДС числом, как у kkmserver и CloudKassir: null/−1 — без НДС.
int? fiscalVatNumber(FiscalVatRate v) {
  switch (v) {
    case FiscalVatRate.none:
      return null;
    case FiscalVatRate.vat0:
      return 0;
    case FiscalVatRate.vat5:
      return 5;
    case FiscalVatRate.vat7:
      return 7;
    case FiscalVatRate.vat10:
      return 10;
    case FiscalVatRate.vat20:
      return 20;
    case FiscalVatRate.vat22:
      return 22;
  }
}

/// Система налогообложения числом (0 ОСН … 5 патент) — kkmserver и CloudKassir.
int fiscalTaxCode(FiscalTaxSystem s) {
  switch (s) {
    case FiscalTaxSystem.osn:
      return 0;
    case FiscalTaxSystem.usnIncome:
      return 1;
    case FiscalTaxSystem.usnIncomeOutcome:
      return 2;
    case FiscalTaxSystem.envd:
      return 3;
    case FiscalTaxSystem.esn:
      return 4;
    case FiscalTaxSystem.patent:
      return 5;
  }
}

/// Суммы оплат чека по видам: наличные, безналичные, зачёт аванса, кредит,
/// встречное предоставление.
({double cash, double card, double advance, double credit, double other}) fiscalPaymentSums(FiscalReceipt r) {
  double cash = 0, card = 0, advance = 0, credit = 0, other = 0;
  for (final p in r.payments) {
    final a = roundKopecks(p.amount);
    switch (p.type) {
      case 'cash':
        cash += a;
      case 'card':
        card += a;
      case 'prepayment':
        advance += a;
      case 'credit':
        credit += a;
      default:
        other += a;
    }
  }
  return (
    cash: roundKopecks(cash),
    card: roundKopecks(card),
    advance: roundKopecks(advance),
    credit: roundKopecks(credit),
    other: roundKopecks(other),
  );
}

/// Фискальные признаки из строки QR-кода чека
/// («t=20261211T1430&s=100.00&fn=…&i=<ФД>&fp=<ФП>&n=1»).
({String? fd, String? fp, String? fn, String? t}) parseReceiptQr(String qr) {
  final q = qr.contains('?') ? qr.substring(qr.indexOf('?') + 1) : qr;
  final m = <String, String>{};
  for (final part in q.split('&')) {
    final eq = part.indexOf('=');
    if (eq > 0) m[part.substring(0, eq).trim()] = part.substring(eq + 1).trim();
  }
  String? v(String k) => (m[k] ?? '').isEmpty ? null : m[k];
  return (fd: v('i'), fp: v('fp'), fn: v('fn'), t: fiscalTimeOf(m['t']));
}

// =================================================================== kkmserver

/// Регистратор через kkmserver (ШТРИХ-М, РР-Электро, Дримкас-Ф, Эвотор,
/// Меркурий…). kkmserver — программа на компьютере в зале; касса шлёт ей
/// команду `RegisterCheck` по локальной сети (HTTP, обычно порт 5893),
/// при необходимости с логином и паролем kkmserver.
///
/// Повтор: номер команды (`IdCommand`) = номер чека. Если связь оборвалась
/// после отправки, повтор того же номера kkmserver не пробивает заново, а
/// отвечает «выполнена ранее»; итог берём командой `GetRezult`.
class KkmServerKassaService implements KassaService, LocalKkt {
  final String baseUrl;
  final String login;
  final String password;

  /// Номер устройства в kkmserver (0 — первое/по умолчанию).
  final int numDevice;
  final FiscalTaxSystem taxSystem;
  final String cashierName;
  final String cashierInn;

  /// Сколько ждать опроса результата (тесты укорачивают).
  final Duration pollEvery;

  static const defaultPort = 5893;

  KkmServerKassaService({
    required String address,
    this.login = '',
    this.password = '',
    this.numDevice = 0,
    this.taxSystem = FiscalTaxSystem.osn,
    this.cashierName = '',
    this.cashierInn = '',
    this.pollEvery = const Duration(seconds: 1),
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

  Map<String, String> get _headers => {
        'Content-Type': 'application/json; charset=utf-8',
        if (login.isNotEmpty) 'Authorization': 'Basic ${base64.encode(utf8.encode('$login:$password'))}',
      };

  Future<Map<String, dynamic>> _execute(Map<String, dynamic> cmd, {Duration timeout = const Duration(seconds: 45)}) async {
    final resp = await http
        .post(Uri.parse('$baseUrl/Execute'), headers: _headers, body: jsonEncode({if (numDevice > 0) 'NumDevice': numDevice, ...cmd}))
        .timeout(timeout);
    if (resp.statusCode == 401) throw const KassaException('kkmserver не принял логин и пароль — проверьте их в Интеграциях');
    final text = utf8.decode(resp.bodyBytes);
    Object? json;
    try {
      json = jsonDecode(text);
    } catch (_) {}
    if (json is! Map) throw KassaException('kkmserver ответил не так, как ожидалось (HTTP ${resp.statusCode})');
    return Map<String, dynamic>.from(json);
  }

  @visibleForTesting
  Map<String, dynamic> buildCheck(FiscalReceipt r) {
    final contact = splitReceiptContact(r.buyerContact);
    final client = contact.email ?? contact.phone;
    final cashier = cashierName.isNotEmpty ? cashierName : r.cashier;
    final pays = fiscalPaymentSums(r);
    final method = fiscalMethodCode(r);
    return {
      'Command': 'RegisterCheck',
      'IdCommand': r.receiptId,
      'Timeout': 30,
      'IsFiscalCheck': true,
      'TypeCheck': r.refund ? 1 : 0,
      'NotPrint': false,
      'TaxVariant': '${fiscalTaxCode(taxSystem)}',
      if (cashier.isNotEmpty) 'CashierName': cashier,
      if (cashierInn.isNotEmpty && cashierName.isNotEmpty) 'CashierVATIN': cashierInn,
      if (client != null) 'ClientAddress': client,
      'CheckStrings': [
        for (final i in r.items)
          {
            'Register': {
              'Name': i.name,
              'Quantity': i.quantity,
              'Price': roundKopecks(i.price),
              'Amount': i.sum,
              'Department': 0,
              'Tax': fiscalVatNumber(i.vat) ?? -1,
              'SignMethodCalculation': method,
              'SignCalculationObject': fiscalObjectCode(r, i),
              'MeasureOfQuantity': fiscalUnitCode(i),
              if (_markHere(r, i))
                // Общепит: код товара без номера упаковки.
                'GoodCodeData': {'BarCode': i.markingCode, 'ContainsSerialNumber': !i.horeca, 'AcceptOnBad': true},
            },
          },
      ],
      'Cash': pays.cash,
      'ElectronicPayment': pays.card,
      'AdvancePayment': pays.advance,
      'Credit': pays.credit,
      'CashProvision': pays.other,
    };
  }

  static int _status(Map<String, dynamic> m) => (m['Status'] as num?)?.toInt() ?? -1;

  /// 0 — выполнена, 5 — выполнена ранее (повтор), 1/4 — выполняется/ждёт,
  /// 2/3/6 — ошибка/не найдена/ошибка ЕГАИС.
  Future<Map<String, dynamic>?> _waitRezult(String id, {int attempts = 25}) async {
    for (var k = 0; k < attempts; k++) {
      await Future.delayed(pollEvery);
      final r = await _execute({'Command': 'GetRezult', 'IdCommand': id}, timeout: const Duration(seconds: 10));
      final inner = r['Rezult'] is Map ? Map<String, dynamic>.from(r['Rezult'] as Map) : r;
      final st = _status(inner);
      if (st == 1 || st == 4) continue;
      return inner;
    }
    return null;
  }

  FiscalReceiptResult _result(Map<String, dynamic> m, String id) {
    final qr = parseReceiptQr((m['QRCode'] ?? '').toString());
    final url = (m['URL'] ?? '').toString();
    final checkNo = m['CheckNumber'];
    return FiscalReceiptResult.success(
      fiscalDocumentNumber: qr.fd ?? (checkNo is num && checkNo >= 0 ? '$checkNo' : id),
      fiscalSign: qr.fp,
      fnNumber: qr.fn,
      fiscalTime: qr.t,
      receiptUrl: url.startsWith('http') ? url : null,
    );
  }

  @override
  Future<FiscalReceiptResult> sendReceipt(FiscalReceipt receipt) async {
    if (!isAvailable) return const FiscalReceiptResult.failure('Не указан адрес kkmserver');
    final id = receipt.receiptId;
    try {
      var r = await _execute(buildCheck(receipt));
      var st = _status(r);
      if (st == 1 || st == 4 || (st == 5 && (r['QRCode'] ?? r['CheckNumber']) == null)) {
        final got = await _waitRezult(id);
        if (got == null) return FiscalReceiptResult.success(fiscalDocumentNumber: id, pending: true);
        r = got;
        st = _status(r);
      }
      if (st == 0 || st == 5) return _result(r, id);
      final err = (r['Error'] ?? '').toString().trim();
      return FiscalReceiptResult.failure('Регистратор отказал: ${err.isEmpty ? 'код $st' : err}');
    } on KassaException catch (e) {
      return FiscalReceiptResult.failure(e.message);
    } catch (e) {
      if (isNetworkError(e) || e is TimeoutException) {
        return FiscalReceiptResult.unreachable(
            'kkmserver не отвечает по адресу $baseUrl — проверьте, что компьютер с ним включён и программа запущена');
      }
      return FiscalReceiptResult.failure('Ошибка обмена с kkmserver: $e');
    }
  }

  @override
  Future<ZFiscal> closeShift({String uuid = ''}) async {
    if (!isAvailable) return const ZFiscal(ok: false, error: 'Не указан адрес kkmserver');
    final id = uuid.isEmpty ? 'z-${DateTime.now().millisecondsSinceEpoch}' : uuid;
    try {
      var r = await _execute({
        'Command': 'CloseShift',
        'IdCommand': id,
        'Timeout': 30,
        if (cashierName.isNotEmpty) 'CashierName': cashierName,
        if (cashierInn.isNotEmpty && cashierName.isNotEmpty) 'CashierVATIN': cashierInn,
      });
      var st = _status(r);
      if (st == 1 || st == 4) {
        final got = await _waitRezult(id);
        if (got == null) return const ZFiscal(ok: false, error: 'Регистратор не ответил. Проверьте, что он включён, и повторите');
        r = got;
        st = _status(r);
      }
      final err = (r['Error'] ?? '').toString();
      if (st == 0 || st == 5) {
        return ZFiscal(
          ok: true,
          shiftNumber: (r['SessionNumber'] as num?)?.toInt() ?? 0,
          documentNumber: parseReceiptQr((r['QRCode'] ?? '').toString()).fd ?? '',
        );
      }
      if (RegExp(r'смена.*закрыт|shift.*closed', caseSensitive: false).hasMatch(err)) {
        return const ZFiscal(ok: true, error: 'смена на ККТ уже была закрыта');
      }
      return ZFiscal(ok: false, error: 'Регистратор отказал: ${err.isEmpty ? 'код $st' : err}');
    } on KassaException catch (e) {
      return ZFiscal(ok: false, error: e.message);
    } catch (e) {
      return ZFiscal(
          ok: false,
          error: isNetworkError(e) || e is TimeoutException ? 'kkmserver не отвечает по адресу $baseUrl' : 'Ошибка обмена с kkmserver: $e');
    }
  }

  /// kkmserver пишет «нет данных» нулевым годом.
  static DateTime? _year(String v) {
    final d = DateTime.tryParse(v);
    return d == null || d.year < 2000 ? null : d;
  }

  /// Проверка связи без чека: данные регистратора (`GetDataKKT`).
  @override
  Future<KassaState> checkStatus() async {
    if (!isAvailable) return const KassaState.down('Укажите адрес kkmserver');
    try {
      final r = await _execute({'Command': 'GetDataKKT', 'IdCommand': 'status-${DateTime.now().millisecondsSinceEpoch}'},
          timeout: const Duration(seconds: 20));
      final st = _status(r);
      if (st == 0) {
        final info = r['Info'] is Map ? r['Info'] as Map : const {};
        final open = info['SessionState'];
        final shift = open == 2 || open == 3 ? ', смена открыта' : open == 1 ? ', смена закрыта' : '';
        final ofdError = '${info['OFD_Error'] is String ? info['OFD_Error'] : ''}'.trim();
        return KassaState(true, 'Регистратор на связи через kkmserver$shift', warn: <String?>[
          if (open == 3) 'Смена дольше 24 часов: касса не пробьёт чек, закройте смену Z-отчётом',
          if (ofdError.isNotEmpty) 'ОФД: $ofdError',
          KassaState.ofd((info['OFD_NumErrorDoc'] as num?)?.toInt() ?? 0, _year('${info['OFD_DateErrorDoc'] ?? ''}')),
          KassaState.fn(_year('${info['FN_DateEnd'] ?? ''}')),
        ].nonNulls.toList());
      }
      final err = (r['Error'] ?? '').toString();
      return KassaState.down('kkmserver на связи, регистратор: ${err.isEmpty ? 'код $st' : err}');
    } on KassaException catch (e) {
      return KassaState.down(e.message);
    } catch (e) {
      return KassaState.down(isNetworkError(e) || e is TimeoutException
          ? 'Нет связи с $baseUrl — проверьте адрес и что kkmserver запущен'
          : 'Ошибка: $e');
    }
  }
}

// ================================================================== CloudKassir

/// Облачная касса CloudKassir: `POST /kkt/receipt` (Basic: Public ID и
/// пароль API), статус — `/kkt/receipt/status/get`, данные чека —
/// `/kkt/receipt/get`. Повтор по `X-Request-ID` = номер чека: CloudKassir
/// отдаёт прежний ответ, второй чек не создаёт.
class CloudKassirKassaService implements KassaService, KassaStatusCheck {
  final String baseUrl;
  final String publicId;
  final String apiSecret;
  final String inn;
  final FiscalTaxSystem taxSystem;
  final String cashierName;
  final Duration pollEvery;

  CloudKassirKassaService({
    String baseUrl = '',
    required this.publicId,
    required this.apiSecret,
    required this.inn,
    this.taxSystem = FiscalTaxSystem.osn,
    this.cashierName = '',
    this.pollEvery = const Duration(seconds: 2),
  }) : baseUrl = (baseUrl.trim().isEmpty ? 'https://api.cloudpayments.ru' : baseUrl.trim()).replaceAll(RegExp(r'/+$'), '');

  @override
  bool get isAvailable => publicId.isNotEmpty && apiSecret.isNotEmpty && inn.isNotEmpty;

  Map<String, String> _headers([String requestId = '']) => {
        'Content-Type': 'application/json; charset=utf-8',
        'Authorization': 'Basic ${base64.encode(utf8.encode('$publicId:$apiSecret'))}',
        if (requestId.isNotEmpty) 'X-Request-ID': requestId,
      };

  Future<Map<String, dynamic>> _post(String path, Object body, {String requestId = ''}) async {
    final resp = await http
        .post(Uri.parse('$baseUrl$path'), headers: _headers(requestId), body: jsonEncode(body))
        .timeout(const Duration(seconds: 30));
    if (resp.statusCode == 401) throw const KassaException('CloudKassir не принял Public ID и пароль API');
    if (isBusyStatus(resp.statusCode)) throw TimeoutException('CloudKassir перегружен (${resp.statusCode})');
    Object? json;
    try {
      json = jsonDecode(utf8.decode(resp.bodyBytes));
    } catch (_) {}
    if (json is! Map) throw KassaException('CloudKassir ответил ошибкой (HTTP ${resp.statusCode})');
    return Map<String, dynamic>.from(json);
  }

  @visibleForTesting
  Map<String, dynamic> buildReceipt(FiscalReceipt r) {
    final contact = splitReceiptContact(r.buyerContact);
    final pays = fiscalPaymentSums(r);
    final method = fiscalMethodCode(r);
    final cashier = cashierName.isNotEmpty ? cashierName : r.cashier;
    return {
      'Inn': inn,
      'Type': r.refund ? 'IncomeReturn' : 'Income',
      'InvoiceId': r.receiptId,
      'CustomerReceipt': {
        'Items': [
          for (final i in r.items)
            {
              'Label': i.name,
              'Price': roundKopecks(i.price),
              'Quantity': i.quantity,
              'Amount': i.sum,
              'Vat': fiscalVatNumber(i.vat),
              'Method': method,
              'Object': fiscalObjectCode(r, i),
              'UnitCode': fiscalUnitCode(i),
              if (_markHere(r, i)) ...{
                'RawMarkCode': i.markingCode, // как прочитал сканер, с разделителями GS
                'ExpectedMarkItemStatus': plannedMarkStatus(r, i),
                if (i.industry case final info?)
                  'IndustryRequisiteCollection': [
                    {
                      'Code': IndustryInfo.federalId,
                      'DocumentDate': info.dateIso,
                      'DocumentNumber': info.number,
                      'RequisiteValue': info.value,
                    },
                  ],
              },
            },
        ],
        'TaxationSystem': fiscalTaxCode(taxSystem),
        if (contact.email != null) 'Email': contact.email,
        if (contact.phone != null) 'Phone': contact.phone,
        if (cashier.isNotEmpty) 'CashierName': cashier,
        'Amounts': {
          'Cash': pays.cash,
          'Electronic': pays.card,
          'AdvancePayment': pays.advance,
          'Credit': pays.credit,
          'Provision': pays.other,
        },
      },
    };
  }

  @override
  Future<FiscalReceiptResult> sendReceipt(FiscalReceipt receipt) async {
    if (!isAvailable) return const FiscalReceiptResult.failure('Заполните Public ID, пароль API и ИНН CloudKassir');
    try {
      final r = await _post('/kkt/receipt', buildReceipt(receipt), requestId: receipt.receiptId);
      if (r['Success'] != true) {
        return FiscalReceiptResult.failure('CloudKassir не принял чек: ${(r['Message'] ?? 'без пояснения').toString()}');
      }
      final model = r['Model'] is Map ? r['Model'] as Map : const {};
      final id = (model['Id'] ?? '').toString();
      final localUrl = (model['ReceiptLocalUrl'] ?? '').toString();
      if (id.isEmpty) return FiscalReceiptResult.success(fiscalDocumentNumber: receipt.receiptId, pending: true);
      for (var k = 0; k < 10; k++) {
        await Future.delayed(pollEvery);
        // Чек уже принят: обрыв на опросе — не повод отправлять его снова.
        final Map<String, dynamic> s;
        try {
          s = await _post('/kkt/receipt/status/get', {'Id': id});
        } catch (_) {
          continue;
        }
        final st = (s['Model'] ?? '').toString();
        if (st == 'Error') {
          return FiscalReceiptResult.failure('CloudKassir: ${(s['Message'] ?? 'чек не пробит').toString()}');
        }
        if (st != 'Processed') continue;
        final g = await _post('/kkt/receipt/get', {'Id': id}).catchError((_) => <String, dynamic>{});
        final m = g['Model'] is Map ? g['Model'] as Map : const {};
        final ad = m['AdditionalData'] is Map ? m['AdditionalData'] as Map : const {};
        final ofd = (ad['OfdReceiptUrl'] ?? '').toString();
        return FiscalReceiptResult.success(
          fiscalDocumentNumber: ad['DocumentNumber']?.toString() ?? id,
          fiscalSign: ad['FiscalSign']?.toString(),
          fnNumber: ad['FiscalNumber']?.toString(),
          fiscalTime: fiscalTimeOf(ad['DateTime']),
          receiptUrl: ofd.startsWith('http') ? ofd : (localUrl.startsWith('http') ? localUrl : null),
        );
      }
      // Принят, но ещё в очереди CloudKassir — пробьётся сам.
      return FiscalReceiptResult.success(fiscalDocumentNumber: id, pending: true, receiptUrl: localUrl.startsWith('http') ? localUrl : null);
    } on KassaException catch (e) {
      return FiscalReceiptResult.failure(e.message);
    } catch (e) {
      if (isNetworkError(e) || e is TimeoutException) {
        return const FiscalReceiptResult.unreachable('CloudKassir не отвечает — нет интернета');
      }
      return FiscalReceiptResult.failure('Ошибка обмена с CloudKassir: $e');
    }
  }

  /// Проверка входа без чека: метод `/test`.
  @override
  Future<KassaState> checkStatus() async {
    if (!isAvailable) return const KassaState.down('Заполните Public ID, пароль API и ИНН CloudKassir');
    try {
      final r = await _post('/test', const {});
      return r['Success'] == true
          ? const KassaState(true, 'CloudKassir на связи, вход по Public ID и паролю API принят')
          : KassaState.down('CloudKassir: ${r['Message'] ?? 'отказ'}');
    } on KassaException catch (e) {
      return KassaState.down(e.message);
    } catch (e) {
      return KassaState.down(isNetworkError(e) || e is TimeoutException ? 'Нет связи с CloudKassir' : 'Ошибка: $e');
    }
  }
}

// ==================================================================== Дримкас

/// Касса Дримкас через «Кабинет Дримкас» (kabinet.dreamkas.ru/api): чек —
/// `POST /api/receipts` с токеном (Bearer) и номером кассы (`deviceId`).
/// Суммы — в копейках, количество — в тысячных; касса пробивает чек сама,
/// когда получает его из облака. Итог — по операции `/api/operations/{id}`.
class DreamkasCloudKassaService implements KassaService, KassaStatusCheck {
  final String baseUrl;
  final String token;
  final int deviceId;
  final FiscalTaxSystem taxSystem;
  final String cashierName;
  final Duration pollEvery;

  DreamkasCloudKassaService({
    String baseUrl = '',
    required this.token,
    required this.deviceId,
    this.taxSystem = FiscalTaxSystem.osn,
    this.cashierName = '',
    this.pollEvery = const Duration(seconds: 2),
  }) : baseUrl = (baseUrl.trim().isEmpty ? 'https://kabinet.dreamkas.ru/api' : baseUrl.trim()).replaceAll(RegExp(r'/+$'), '');

  @override
  bool get isAvailable => token.isNotEmpty && deviceId > 0;

  Map<String, String> get _headers => {
        'Content-Type': 'application/json; charset=utf-8',
        'Authorization': 'Bearer $token',
        'Cache-Control': 'no-cache',
      };

  static String taxMode(FiscalTaxSystem s) {
    switch (s) {
      case FiscalTaxSystem.osn:
        return 'DEFAULT';
      case FiscalTaxSystem.usnIncome:
        return 'SIMPLE';
      case FiscalTaxSystem.usnIncomeOutcome:
        return 'SIMPLE_WO';
      case FiscalTaxSystem.envd:
        return 'ENVD';
      case FiscalTaxSystem.esn:
        return 'AGRICULT';
      case FiscalTaxSystem.patent:
        return 'PATENT';
    }
  }

  static String tax(FiscalVatRate v) {
    switch (v) {
      case FiscalVatRate.none:
        return 'NDS_NO_TAX';
      case FiscalVatRate.vat0:
        return 'NDS_0';
      case FiscalVatRate.vat5:
        return 'NDS_5';
      case FiscalVatRate.vat7:
        return 'NDS_7';
      case FiscalVatRate.vat10:
        return 'NDS_10';
      case FiscalVatRate.vat20:
        return 'NDS_20';
      case FiscalVatRate.vat22:
        return 'NDS_22';
    }
  }

  static int _kop(double v) => (v * 100).round();

  @visibleForTesting
  Map<String, dynamic> buildReceipt(FiscalReceipt r) {
    final contact = splitReceiptContact(r.buyerContact);
    final pays = fiscalPaymentSums(r);
    final cashier = cashierName.isNotEmpty ? cashierName : r.cashier;
    return {
      'externalId': externalId(r.receiptId),
      'deviceId': deviceId,
      'type': r.refund ? 'REFUND' : 'SALE',
      'timeout': 5,
      'taxMode': taxMode(taxSystem),
      'positions': [
        for (final i in r.items)
          {
            'name': i.name,
            'type': const {
              FiscalPaymentObject.service,
              FiscalPaymentObject.payment,
              FiscalPaymentObject.job,
              FiscalPaymentObject.deposit,
              FiscalPaymentObject.other,
            }.contains(i.paymentObject)
                ? 'SERVICE'
                : i.measured
                    ? 'SCALABLE'
                    : 'COUNTABLE',
            // В тысячных: 1 шт. = 1000, 0,350 кг = 350.
            'quantity': (i.quantity * 1000).round(),
            // Цена за единицу (у весового — за 1 кг) в копейках.
            'price': _kop(i.price),
            'priceSum': _kop(i.sum),
            'tax': tax(i.vat),
          },
      ],
      'payments': [
        if (pays.cash > 0) {'sum': _kop(pays.cash), 'type': 'CASH'},
        if (pays.card > 0) {'sum': _kop(pays.card), 'type': 'CASHLESS'},
        if (pays.advance > 0) {'sum': _kop(pays.advance), 'type': 'PREPAID'},
        if (pays.credit > 0) {'sum': _kop(pays.credit), 'type': 'CREDIT'},
        if (pays.other > 0) {'sum': _kop(pays.other), 'type': 'CONSIDERATION'},
      ],
      'attributes': {
        if (contact.email != null) 'email': contact.email,
        if (contact.phone != null) 'phone': contact.phone,
      },
      'total': {'priceSum': _kop(r.total)},
      if (cashier.isNotEmpty)
        'tags': [
          {'tag': 1021, 'value': cashier},
        ],
    };
  }

  /// Номер операции для Дримкаса (UUIDv4) — всегда один и тот же у одного чека.
  @visibleForTesting
  static String externalId(String receiptId) {
    final h = sha256.convert(utf8.encode('zalpos|$receiptId')).toString();
    return '${h.substring(0, 8)}-${h.substring(8, 12)}-4${h.substring(13, 16)}-a${h.substring(17, 20)}-${h.substring(20, 32)}';
  }

  static String _errorOf(Map m) {
    final data = m['data'];
    if (data is Map && data['errors'] is List && (data['errors'] as List).isNotEmpty) {
      final e = (data['errors'] as List).first;
      return e is Map ? (e['message'] ?? e['code'] ?? e).toString() : e.toString();
    }
    final err = m['error'];
    if (err is Map) return (err['message'] ?? err['code'] ?? '').toString();
    return (m['message'] ?? m['error'] ?? '').toString();
  }

  @override
  Future<FiscalReceiptResult> sendReceipt(FiscalReceipt receipt) async {
    if (!isAvailable) return const FiscalReceiptResult.failure('Укажите токен Кабинета Дримкас и номер кассы');
    if (receipt.advance || receipt.fullPrepayment || receipt.creditPayment || receipt.hasCredit) {
      // Способ расчёта у Дримкаса задаётся иначе — такие чеки не отправляем
      // наугад, чтобы не пробить «полный расчёт» вместо аванса.
      return const FiscalReceiptResult.failure(
          'Чеки аванса, предоплаты и в долг через облако Дримкас пока не пробиваются — пробейте их на самой кассе Дримкас');
    }
    if (receipt.items.any((i) => _markHere(receipt, i))) {
      return const FiscalReceiptResult.failure(
          'Маркированный товар через облако Дримкас не пробивается: код не попал бы в чек. Пробейте его на самой кассе Дримкас');
    }
    try {
      // Прошлый ответ мог не дойти, а чек — уйти на кассу: сначала спрашиваем,
      // нет ли в кабинете операции с этим номером, — второй раз не пробьём.
      final ext = externalId(receipt.receiptId);
      final was = await http.get(Uri.parse('$baseUrl/operations/$ext'), headers: _headers).timeout(const Duration(seconds: 15));
      final resp = was.statusCode == 200
          ? was
          : await http
              .post(Uri.parse('$baseUrl/receipts'), headers: _headers, body: jsonEncode(buildReceipt(receipt)))
              .timeout(const Duration(seconds: 30));
      if (isBusyStatus(resp.statusCode)) return FiscalReceiptResult.unreachable('Кабинет Дримкас перегружен (${resp.statusCode})');
      if (resp.statusCode == 401 || resp.statusCode == 403) {
        return const FiscalReceiptResult.failure('Кабинет Дримкас не принял токен — выпустите новый в кабинете');
      }
      Object? json;
      try {
        json = jsonDecode(utf8.decode(resp.bodyBytes));
      } catch (_) {}
      final m = json is Map ? json : const {};
      if (resp.statusCode >= 300) {
        final e = _errorOf(m);
        return FiscalReceiptResult.failure('Дримкас не принял чек (HTTP ${resp.statusCode})${e.isEmpty ? '' : ': $e'}');
      }
      final opId = (m['id'] ?? (was.statusCode == 200 ? ext : '')).toString();
      if (opId.isEmpty) return FiscalReceiptResult.success(fiscalDocumentNumber: receipt.receiptId, pending: true);
      for (var k = 0; k < 10; k++) {
        await Future.delayed(pollEvery);
        http.Response s;
        try {
          s = await http.get(Uri.parse('$baseUrl/operations/$opId'), headers: _headers).timeout(const Duration(seconds: 15));
        } catch (_) {
          continue;
        }
        if (s.statusCode == 404) break;
        Object? sj;
        try {
          sj = jsonDecode(utf8.decode(s.bodyBytes));
        } catch (_) {}
        final op = sj is Map ? sj : const {};
        final st = (op['status'] ?? '').toString().toUpperCase();
        if (st == 'ERROR') {
          final e = _errorOf(op);
          return FiscalReceiptResult.failure('Касса Дримкас отказала${e.isEmpty ? '' : ': $e'}');
        }
        if (st == 'SUCCESS') {
          final data = op['data'] is Map ? op['data'] as Map : const {};
          return FiscalReceiptResult.success(fiscalDocumentNumber: (data['receiptId'] ?? opId).toString());
        }
      }
      // Принят облаком, касса пробьёт, когда заберёт задание.
      return FiscalReceiptResult.success(fiscalDocumentNumber: opId, pending: true);
    } catch (e) {
      if (isNetworkError(e) || e is TimeoutException) {
        return const FiscalReceiptResult.unreachable('Кабинет Дримкас не отвечает — нет интернета');
      }
      return FiscalReceiptResult.failure('Ошибка обмена с Кабинетом Дримкас: $e');
    }
  }

  /// Проверка без чека: касса с этим номером видна в кабинете.
  @override
  Future<KassaState> checkStatus() async {
    if (!isAvailable) return const KassaState.down('Укажите токен Кабинета Дримкас и номер кассы');
    try {
      final r = await http.get(Uri.parse('$baseUrl/devices/$deviceId'), headers: _headers).timeout(const Duration(seconds: 20));
      if (r.statusCode == 401 || r.statusCode == 403) return const KassaState.down('Кабинет Дримкас не принял токен');
      if (r.statusCode == 404) return KassaState.down('Кассы с номером $deviceId нет в кабинете — проверьте номер');
      if (r.statusCode != 200) return KassaState.down('Кабинет Дримкас ответил HTTP ${r.statusCode}');
      Object? j;
      try {
        j = jsonDecode(utf8.decode(r.bodyBytes));
      } catch (_) {}
      final name = j is Map ? (j['name'] ?? '').toString() : '';
      return KassaState(true, 'Касса Дримкас видна в кабинете${name.isEmpty ? '' : ': $name'}');
    } catch (e) {
      return KassaState.down(isNetworkError(e) || e is TimeoutException ? 'Нет связи с Кабинетом Дримкас' : 'Ошибка: $e');
    }
  }
}
