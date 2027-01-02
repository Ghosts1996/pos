import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:basic_utils/basic_utils.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'app_scope.dart';
import 'evotor/evotor.dart';
import 'package:http/http.dart' as http;
import 'package:pointycastle/export.dart';
import '../models/fiscal_receipt.dart';
import 'atol_local_kassa.dart';
import 'bill_receipt.dart' show applyBillFirst;
import 'fiscal_hub.dart';
import 'kassa_more.dart';
import '../utils/z_report.dart';
import '../build_info.dart';
import '../models/delivery_status.dart';
import '../models/menu_models.dart';
import '../models/session_model.dart';
import '../utils/service_charge.dart';

/// Фискализация чека по 54-ФЗ. Экран оплаты знает только этот интерфейс,
/// провайдер выбирается в одном месте ([kassaService]), как и терминал в
/// `payment_terminal_service.dart`.
///
/// Подключить кассу к планшету можно двумя путями:
///   А) физическая ККТ в заведении — АТОЛ через его «Веб-сервер ККТ» в
///      локальной сети ([AtolLocalKassaService]): чеки пробиваются и без
///      интернета, ФН копит их и сам отдаёт в ОФД, когда связь вернётся;
///   Б) облачная касса — ККТ у провайдера, чек уходит по HTTPS. Так
///      работают [AtolCloudKassaService] (протокол «АТОЛ Онлайн», на нём же
///      часть реселлеров с другим `baseUrl`) и [OrangeDataKassaService]
///      (mTLS + RSA-подпись). Касса при этом зарегистрирована в ФНС на ваше
///      юрлицо или ИП, просто стоит в дата-центре провайдера.
///
/// В обоих случаях нужны договор с ОФД и регистрация ККТ в кабинете
/// налоговой. Пока реквизиты не вписаны в Настройки → Интеграции, касса не
/// подключена ([NoKassaService]) и чеки из приложения не уходят.
abstract class KassaService {
  bool get isAvailable;
  Future<FiscalReceiptResult> sendReceipt(FiscalReceipt receipt);
}

/// Что ответила касса на проверку связи. [warn] — пробивает, но скоро
/// перестанет или уже нарушает: смена дольше суток, чеки не ушли в ОФД,
/// кончается накопитель.
class KassaState {
  final bool ok;
  final String text;
  final List<String> warn;
  const KassaState(this.ok, this.text, {this.warn = const []});
  const KassaState.down(this.text)
      : ok = false,
        warn = const [];

  String get full => warn.isEmpty ? text : [text, ...warn].map((t) => t.endsWith('.') ? t : '$t.').join(' ');

  /// Чеки не уходят в ОФД: через 30 дней накопитель блокирует кассу.
  static String? ofd(int notSent, DateTime? first, [DateTime? now]) {
    if (notSent <= 0) return null;
    final days = first == null ? 0 : (now ?? DateTime.now()).difference(first).inDays;
    final n = 'В ОФД не ушло чеков: $notSent';
    if (days >= 30) return '$n, первый — $days дн. назад. Касса может перестать пробивать: проверьте интернет регистратора';
    return days >= 1 ? '$n, первый — $days дн. назад. Через 30 дней касса заблокируется: проверьте интернет регистратора' : n;
  }

  /// Срок фискального накопителя.
  static String? fn(DateTime? end, [DateTime? now]) {
    // «Нет данных» кассы пишут годом 1 или 2100.
    if (end == null || end.year < 2020 || end.year > 2090) return null;
    final days = end.difference(now ?? DateTime.now()).inDays;
    final d = '${'${end.day}'.padLeft(2, '0')}.${'${end.month}'.padLeft(2, '0')}.${end.year}';
    if (days < 0) return 'Срок фискального накопителя вышел $d — замените его, чеки недействительны';
    return days <= 30 ? 'Фискальный накопитель работает до $d — закажите замену' : null;
  }
}

/// Касса умеет проверить связь без чека (тестовый чек был бы настоящим).
abstract class KassaStatusCheck implements KassaService {
  Future<KassaState> checkStatus();
}

/// Регистратор в зале (АТОЛ в зале, kkmserver): пробивает и без интернета,
/// смену на нём закрывает Z-отчёт кассы.
abstract class LocalKkt implements KassaStatusCheck {
  Future<ZFiscal> closeShift({String uuid = ''});
}

/// Касса не подключена: заведение пробивает чеки на своей ККТ отдельно.
/// Ничего не имитирует — на экране оплаты кассир видит, что фискальный чек
/// из приложения не уйдёт, а не «успех» с выдуманным номером документа.
class NoKassaService implements KassaService {
  @override
  bool get isAvailable => false;

  @override
  Future<FiscalReceiptResult> sendReceipt(FiscalReceipt receipt) async => const FiscalReceiptResult.failure(
      'Касса не подключена — Настройки → Интеграции → «Онлайн-касса (54-ФЗ)»');
}

/// Система налогообложения заведения (тег ФФД 1055) — общая для всех
/// облачных касс форма записи, поэтому вынесена сюда, а не дублируется в
/// каждом клиенте.
enum FiscalTaxSystem { osn, usnIncome, usnIncomeOutcome, envd, esn, patent }

extension FiscalTaxSystemX on FiscalTaxSystem {
  /// Строковый код для протокола АТОЛ Онлайн (`company.sno`).
  String get atolCode {
    switch (this) {
      case FiscalTaxSystem.osn:
        return 'osn';
      case FiscalTaxSystem.usnIncome:
        return 'usn_income';
      case FiscalTaxSystem.usnIncomeOutcome:
        return 'usn_income_outcome';
      case FiscalTaxSystem.envd:
        return 'envd';
      case FiscalTaxSystem.esn:
        return 'esn';
      case FiscalTaxSystem.patent:
        return 'patent';
    }
  }

  /// Числовой код для протокола OrangeData (`checkClose.taxationSystem`).
  int get orangeDataCode {
    switch (this) {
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

  static FiscalTaxSystem fromId(String? id) {
    switch (id) {
      case 'usn_income':
        return FiscalTaxSystem.usnIncome;
      case 'usn_income_outcome':
        return FiscalTaxSystem.usnIncomeOutcome;
      case 'envd':
        return FiscalTaxSystem.envd;
      case 'esn':
        return FiscalTaxSystem.esn;
      case 'patent':
        return FiscalTaxSystem.patent;
      case 'osn':
      default:
        return FiscalTaxSystem.osn;
    }
  }
}

/// Код способа расчёта (тег 1214) для позиции чека: закрытие стола —
/// «полный расчёт»; заказ, оплаченный заранее (доставка, оплата онлайн), —
/// «предоплата 100%» ([FiscalReceipt.fullPrepayment]), а при вручении —
/// снова «полный расчёт» с зачётом предоплаты.
String atolPaymentMethod(FiscalReceipt r) => r.creditPayment
    ? 'credit_payment'
    : r.hasCredit
        ? (r.creditOnly ? 'credit' : 'partial_payment')
        : r.advance
            ? 'advance'
            : r.fullPrepayment
                ? 'full_prepayment'
                : 'full_payment';

/// Код способа расчёта (тег 1214) для OrangeData: 1 — предоплата 100%, 4 — полный расчёт.
/// Долги (SaaS): 6 — передача в кредит, 5 — частичный расчёт и кредит,
/// 7 — оплата кредита.
int orangeDataPaymentMethod(FiscalReceipt r) => r.creditPayment
    ? 7
    : r.hasCredit
        ? (r.creditOnly ? 6 : 5)
        : r.advance
            ? 3
            : r.fullPrepayment
                ? 1
                : 4;

/// Планируемый статус маркированного товара (тег 2003): 1 — штучный продан,
/// 2 — мерный (пиво из кеги) в стадии реализации, 3 — штучный возвращён,
/// 4 — возвращена часть мерного.
int plannedMarkStatus(FiscalReceipt r, FiscalReceiptItem i) => r.refund ? (i.measured ? 4 : 3) : (i.measured ? 2 : 1);

/// Код в формате GS1 («01» + 14 цифр GTIN + «21…»): вода, пиво, молочка.
/// Остальные («короткие», например пачка табака) касса пишет другим тегом.
bool isGs1Mark(String code) => RegExp(r'^01\d{14}').hasMatch(code);

/// Сервер кассы жив, но сейчас не принимает (перегружен, шлюз): чек не
/// отклонён — ставим в очередь. Второй раз с тем же номером касса не пробьёт.
bool isBusyStatus(int code) => code == 429 || code == 502 || code == 503 || code == 504;

int orangeDataVatCode(FiscalVatRate v) => v.orangeDataCode;

/// Вид оплаты (теги 1031/1081/1215/1217) в протоколе АТОЛ Онлайн:
/// 0 — наличные, 1 — безналичные, 2 — зачёт аванса (бонусы, сертификат),
/// 4 — встречное предоставление.
int atolPaymentTypeCode(String type) {
  switch (type) {
    case 'cash':
      return 0;
    case 'card':
      return 1;
    case 'prepayment':
      return 2;
    case 'credit':
      return 3;
    default:
      return 4;
  }
}

/// Предмет расчёта для АТОЛ v4 (ФФД 1.05) — строкой.
String atolPaymentObjectCode(FiscalPaymentObject o) {
  switch (o) {
    case FiscalPaymentObject.service:
      return 'service';
    case FiscalPaymentObject.payment:
      return 'payment';
    case FiscalPaymentObject.excise:
      return 'excise';
    case FiscalPaymentObject.job:
      return 'job';
    case FiscalPaymentObject.deposit:
      return 'deposit';
    case FiscalPaymentObject.other:
      return 'another';
    case FiscalPaymentObject.commodity:
    case FiscalPaymentObject.markedGood:
      return 'commodity';
  }
}

int orangeDataPaymentTypeCode(String type) {
  switch (type) {
    case 'cash':
      return 1;
    case 'card':
      return 2;
    case 'prepayment':
      return 14;
    case 'credit':
      return 15;
    default:
      return 16;
  }
}

/// Телефон покупателя для кассы: только цифры с «+» (АТОЛ принимает
/// `^\+?[0-9]{1,18}$`, OrangeData — `+{Ц}`). 8XXXXXXXXXX → +7XXXXXXXXXX.
String? normalizeReceiptPhone(String raw) {
  var d = raw.replaceAll(RegExp(r'[^0-9]'), '');
  if (d.isEmpty) return null;
  if (d.length == 11 && d.startsWith('8')) d = '7${d.substring(1)}';
  if (d.length == 10) d = '7$d';
  return '+$d';
}

/// Сумма в рублях с копейками: 333.33 * 3 в double даёт 999.9899999…,
/// а касса принимает только два знака после запятой.
double roundKopecks(double v) => (v * 100).roundToDouble() / 100;

String _normalizeBaseUrl(String url, String fallback) {
  final u = url.trim().replaceAll(RegExp(r'/+$'), '');
  return u.isEmpty ? fallback : u;
}

String _fiscalTimestamp(DateTime d) {
  String two(int n) => n.toString().padLeft(2, '0');
  return '${two(d.day)}.${two(d.month)}.${d.year} ${two(d.hour)}:${two(d.minute)}:${two(d.second)}';
}

/// email/телефон покупателя, определённые по формату строки — 54-ФЗ хочет
/// их в разных полях, а гость просто пишет один контакт, не выбирая тип.
({String? email, String? phone}) splitReceiptContact(String contact) {
  final c = contact.trim();
  if (c.isEmpty) return (email: null, phone: null);
  return c.contains('@') ? (email: c, phone: null) : (email: null, phone: normalizeReceiptPhone(c));
}

/// Клиент облачной кассы по протоколу «АТОЛ Онлайн» — v5 (ФФД 1.2, по
/// умолчанию; обязателен для маркированных товаров) или v4 (ФФД 1.05, для
/// касс, ещё не переведённых на 1.2). Тем же протоколом пользуются
/// некоторые реселлеры (Ferma/OFD.ru и др.) — у них свой `baseUrl`.
/// `login`/`password`/`groupCode` и реквизиты организации выдаёт провайдер
/// после договора; в коде их нет — только в Настройках → Интеграции.
///
/// Коды полей сверены с эталонными клиентами протокола (lamoda/atol-client
/// V4/V5, Platron/atol-sdk-api-v5): вид оплаты 0/1/2/4, предмет расчёта в
/// v5 — число (1 товар, 2 подакцизный, 4 услуга, 31/33 — с маркировкой),
/// `measure` 0 — штуки, код маркировки — `mark_code.gs1m` (base64).
class AtolCloudKassaService implements KassaService {
  final String baseUrl; // например https://online.atol.ru
  final String groupCode;
  final String login;
  final String password;

  /// ИНН, система налогообложения, e-mail и адрес расчётов организации —
  /// обязательные поля блока `company` протокола, без них касса отклоняет
  /// чек на этапе валидации (это не опция самой кассы, а требование 54-ФЗ:
  /// каждый фискальный чек обязан нести реквизиты продавца).
  final String companyInn;
  final FiscalTaxSystem companySno;
  final String companyEmail;

  /// Место расчётов (тег 1187) — для стационарного заведения это адрес
  /// заведения, а не сайт (сайт указывается только для дистанционных продаж).
  final String companyPaymentAddress;

  /// 'v5' (ФФД 1.2) или 'v4' (ФФД 1.05).
  final String apiVersion;

  String? _token;
  DateTime? _tokenExpiresAt;

  static const defaultBaseUrl = 'https://online.atol.ru';

  AtolCloudKassaService({
    required String baseUrl,
    required this.groupCode,
    required this.login,
    required this.password,
    required this.companyInn,
    required this.companyEmail,
    required this.companyPaymentAddress,
    this.companySno = FiscalTaxSystem.osn,
    String apiVersion = 'v5',
  })  : baseUrl = _normalizeBaseUrl(baseUrl, defaultBaseUrl),
        apiVersion = apiVersion == 'v4' ? 'v4' : 'v5';

  bool get _v5 => apiVersion == 'v5';

  @override
  bool get isAvailable =>
      login.isNotEmpty && password.isNotEmpty && groupCode.isNotEmpty && companyInn.isNotEmpty;

  /// Тело ответа кассы как JSON — у АТОЛ и реселлеров при сбоях приходит
  /// HTML-страница шлюза, её показываем понятным текстом, а не
  /// FormatException.
  static Map<String, dynamic> _json(http.Response resp) {
    try {
      final d = jsonDecode(utf8.decode(resp.bodyBytes, allowMalformed: true));
      return d is Map<String, dynamic> ? d : <String, dynamic>{};
    } catch (_) {
      throw KassaException('Касса ответила не в формате API (${resp.statusCode}) — проверьте «Адрес API провайдера»');
    }
  }

  /// Текст ошибки АТОЛ: `error` — объект {code, text, type}.
  static String _errorText(Map<String, dynamic> data, http.Response resp) {
    final e = data['error'];
    if (e is Map) return '${e['text'] ?? e['type'] ?? e}${e['code'] != null ? ' (код ${e['code']})' : ''}';
    if (e != null) return e.toString();
    return 'HTTP ${resp.statusCode}';
  }

  /// Принимает ли касса логин и пароль — без единого чека.
  Future<void> checkLogin() => _ensureToken();

  Future<String> _ensureToken() async {
    if (_token != null && _tokenExpiresAt != null && DateTime.now().isBefore(_tokenExpiresAt!)) {
      return _token!;
    }
    final resp = await http
        .post(
          Uri.parse('$baseUrl/possystem/$apiVersion/getToken'),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode({'login': login, 'pass': password}),
        )
        .timeout(const Duration(seconds: 10));
    final data = _json(resp);
    if (resp.statusCode != 200 || data['token'] == null) {
      throw KassaException('Не удалось авторизоваться в кассе: ${_errorText(data, resp)}');
    }
    _token = data['token'] as String;
    // Токен обычно живёт около 24 часов — обновляем заранее, за час до
    // истечения, чтобы не ловить протухший токен посреди смены.
    _tokenExpiresAt = DateTime.now().add(const Duration(hours: 23));
    return _token!;
  }

  @visibleForTesting
  Map<String, dynamic> buildReceiptBody(FiscalReceipt receipt) {
    final contact = splitReceiptContact(receipt.buyerContact);
    // Контакт покупателя обязателен (e-mail или телефон): облачная касса
    // не печатает бумажный чек. Гость контакт не оставил — чек уходит на
    // e-mail заведения, гостю можно показать QR чека на экране.
    final clientEmail = contact.email ?? (contact.phone == null ? companyEmail : null);
    return {
      'timestamp': _fiscalTimestamp(DateTime.now()),
      'external_id': receipt.receiptId,
      'receipt': {
        'client': {
          if (clientEmail != null && clientEmail.isNotEmpty) 'email': clientEmail,
          if (contact.phone != null) 'phone': contact.phone,
        },
        'company': {
          'email': companyEmail,
          'sno': companySno.atolCode,
          'inn': companyInn,
          'payment_address': companyPaymentAddress,
        },
        // Кассир (тег 1021): кто провёл расчёт.
        if (receipt.cashier.isNotEmpty) 'cashier': receipt.cashier.length > 64 ? receipt.cashier.substring(0, 64) : receipt.cashier,
        'items': receipt.items.map((i) => _v5 ? _itemV5(i, receipt) : _itemV4(i, receipt)).toList(),
        'payments': receipt.payments
            .map((p) => {'type': atolPaymentTypeCode(p.type), 'sum': roundKopecks(p.amount)})
            .toList(),
        'total': receipt.total,
      },
    };
  }

  Map<String, dynamic> _itemV5(FiscalReceiptItem i, FiscalReceipt r) {
    // Код маркировки выбывает при передаче товара — в чек предоплаты не идёт.
    final marked = !r.fullPrepayment && !r.advance && i.hasCode;
    final info = i.industry;
    return {
      'name': i.name,
      'price': roundKopecks(i.price),
      'quantity': i.quantity,
      'sum': i.sum,
      'measure': i.byKg ? 11 : i.byLiter ? 41 : 0, // 0 — штуки, 11 — килограммы, 41 — литры
      'payment_method': atolPaymentMethod(r),
      'payment_object': i.paymentObject.ffd12Code(marked: marked),
      'vat': {'type': i.vat.providerCode},
      if (marked) ...{
        'mark_processing_mode': '0',
        // Короткий код АТОЛ ждёт как есть (до 38 знаков), GS1 — в base64.
        // Код товара в общепите — тегом 1303, как просит «Честный знак».
        'mark_code': i.horeca ? {'itf14': i.markingCode} : isGs1Mark(i.markingCode!) || i.markingCode!.length > 38
            ? {'gs1m': base64.encode(utf8.encode(i.markingCode!))}
            : {'short': i.markingCode},
        'planned_status': plannedMarkStatus(r, i), // без него АТОЛ чек с маркировкой не примет
        if (info != null)
          'sectoral_item_props': [
            {
              'federal_id': IndustryInfo.federalId,
              'date': info.dateRu,
              'number': info.number,
              'value': info.value,
            },
          ],
      },
    };
  }

  Map<String, dynamic> _itemV4(FiscalReceiptItem i, FiscalReceipt r) => {
        'name': i.name,
        'price': roundKopecks(i.price),
        'quantity': i.quantity,
        'sum': i.sum,
        'measurement_unit': i.byKg ? 'кг' : i.byLiter ? 'л' : 'шт',
        'payment_method': atolPaymentMethod(r),
        'payment_object': atolPaymentObjectCode(i.paymentObject),
        'vat': {'type': i.vat.providerCode},
      };

  @override
  Future<FiscalReceiptResult> sendReceipt(FiscalReceipt receipt) async {
    if (!_v5 && receipt.items.any((i) => i.hasMark)) {
      return const FiscalReceiptResult.failure(
          'Маркированный товар пробивается только по ФФД 1.2 — выберите «АТОЛ Онлайн v5» в Настройках → Интеграции '
          '(и переведите кассу на ФФД 1.2 в кабинете АТОЛ, если ещё не переведена).');
    }
    String uuid;
    try {
      final body = jsonEncode(buildReceiptBody(receipt));
      Future<http.Response> sell() async => http
          .post(
            Uri.parse('$baseUrl/possystem/$apiVersion/$groupCode/${receipt.refund ? 'sell_refund' : 'sell'}'),
            headers: {'Content-Type': 'application/json; charset=utf-8', 'Token': await _ensureToken()},
            body: body,
          )
          .timeout(const Duration(seconds: 15));
      var resp = await sell();
      // Токен мог протухнуть раньше наших 23 часов (сменили пароль,
      // провайдер перезапустился) — берём новый и повторяем один раз.
      if (resp.statusCode == 401) {
        _token = null;
        resp = await sell();
      }

      if (isBusyStatus(resp.statusCode)) return FiscalReceiptResult.unreachable('АТОЛ Онлайн перегружен (${resp.statusCode})');
      final data = _json(resp);
      // Код 33: чек с этим номером касса уже приняла — в прошлый раз до нас
      // не дошёл ответ. Второй чек не нужен, берём первый.
      final err = data['error'];
      if (err is Map && '${err['code']}' == '33') {
        final first = '${data['uuid'] ?? ''}';
        return first.isEmpty ? FiscalReceiptResult.success(fiscalDocumentNumber: receipt.receiptId, pending: true) : await _pollReport(first);
      }
      if (resp.statusCode != 200 && resp.statusCode != 201) {
        return FiscalReceiptResult.failure('Касса отклонила чек: ${_errorText(data, resp)}');
      }
      final receivedUuid = data['uuid'] as String?;
      if (receivedUuid == null) {
        return FiscalReceiptResult.failure('Касса не вернула номер документа: ${resp.body}');
      }
      uuid = receivedUuid;
    } catch (e) {
      if (e is KassaException) return FiscalReceiptResult.failure(e.message);
      if (isNetworkError(e)) return FiscalReceiptResult.unreachable('Нет связи с кассой: $e');
      return FiscalReceiptResult.failure('Ошибка связи с кассой: $e');
    }

    // Отправка чека асинхронная: касса возвращает uuid документа сразу, а
    // фискальные признаки (ФД/ФПД) готовы чуть позже. Опрашиваем статус,
    // чтобы кассир увидел настоящий номер ФД, а не просто "принято в
    // обработку" — но не дольше ~20 секунд, чтобы не морозить экран оплаты,
    // если касса в этот момент перегружена.
    return _pollReport(uuid);
  }

  Future<FiscalReceiptResult> _pollReport(String uuid) async {
    for (var attempt = 0; attempt < 10; attempt++) {
      await Future.delayed(const Duration(seconds: 2));
      try {
        final token = await _ensureToken();
        final resp = await http
            .get(
              Uri.parse('$baseUrl/possystem/$apiVersion/$groupCode/report/$uuid'),
              headers: {'Token': token},
            )
            .timeout(const Duration(seconds: 10));
        if (resp.statusCode == 401) _token = null;
        final data = _json(resp);
        final status = data['status'] as String?;
        if (status == 'fail') {
          return FiscalReceiptResult.failure('Касса отклонила чек: ${_errorText(data, resp)}');
        }
        if (status == 'done') {
          final payload = data['payload'] as Map<String, dynamic>? ?? {};
          return FiscalReceiptResult.success(
            fiscalDocumentNumber: payload['fiscal_document_number']?.toString(),
            fiscalSign: payload['fiscal_document_attribute']?.toString(),
            fnNumber: payload['fn_number']?.toString(),
            receiptUrl: payload['fiscal_receipt_url'] as String?,
            fiscalTime: fiscalTimeOf(payload['receipt_datetime']),
          );
        }
        // status == 'wait' — касса ещё обрабатывает, пробуем ещё раз.
      } catch (_) {
        // Сбой на опросе статуса не значит, что чек не пробит — sell уже
        // вернул uuid успешно. Пробуем ещё раз на следующей итерации.
      }
    }
    // Не дождались "done" за отведённое время — чек уже принят кассой
    // (uuid получен), просто подтверждение задерживается. Это не ошибка.
    return FiscalReceiptResult.success(fiscalDocumentNumber: uuid, pending: true);
  }
}

/// Клиент облачной кассы OrangeData (Nebula API v2). В отличие от АТОЛ
/// Онлайн, OrangeData не использует логин/пароль и Bearer-токен — каждый
/// запрос подписывается RSA-SHA256 закрытым ключом организации (заголовок
/// `X-Signature`), а соединение дополнительно защищено клиентским
/// TLS-сертификатом (mTLS). И сертификат, и ключ подписи выдаёт OrangeData
/// после регистрации кассы в личном кабинете — это один и тот же ключ для
/// обеих ролей.
///
/// Документ — в формате ФФД 1.2 (`ffdVersion: 4`), поля сверены с
/// официальным описанием API OrangeData для ФФД 1.2 (github.com/
/// orangedata-official/API): мера количества 0 — штуки, код маркировки —
/// `itemCode` как его прочитал сканер, `plannedStatus` 1 — штучный товар
/// реализован, результат проверки «Честного знака» — `industryAttribute`.
class OrangeDataKassaService implements KassaService {
  /// Боевой контур. Тестовый — https://apip.orangedata.ru:2443/api/v2
  /// (с тестовыми сертификатами из документации OrangeData).
  static const defaultBaseUrl = 'https://api.orangedata.ru:12003/api/v2';
  static const testBaseUrl = 'https://apip.orangedata.ru:2443/api/v2';

  final String baseUrl;
  final String inn;
  final String? group;
  final String? keyName;

  /// Клиентский сертификат и его ключ (client.crt / client.key) — для
  /// защищённого соединения (mTLS).
  final String clientCertPem;
  final String clientKeyPem;
  final String? certPassphrase;

  /// Отдельный закрытый ключ ПОДПИСИ запросов (private_key.pem, его
  /// открытую часть загружают в личный кабинет OrangeData). Это НЕ ключ
  /// сертификата: подписанный ключом client.key чек OrangeData отклоняет.
  /// Пусто — для совместимости со старыми настройками подписываем
  /// ключом сертификата.
  final String signKeyPem;

  /// Корневой сертификат OrangeData (cacert.pem): их сервер подписан
  /// собственным центром сертификации, которого нет в системе.
  final String caCertPem;
  final FiscalTaxSystem taxationSystem;

  OrangeDataKassaService({
    String baseUrl = defaultBaseUrl,
    required this.inn,
    required this.clientCertPem,
    required this.clientKeyPem,
    this.signKeyPem = '',
    this.caCertPem = '',
    this.group,
    this.keyName,
    this.certPassphrase,
    this.taxationSystem = FiscalTaxSystem.osn,
  }) : baseUrl = _normalizeBaseUrl(baseUrl, defaultBaseUrl);

  @override
  bool get isAvailable => inn.isNotEmpty && clientCertPem.isNotEmpty && clientKeyPem.isNotEmpty;

  HttpClient _mtlsClient() {
    final ctx = SecurityContext(withTrustedRoots: true);
    if (caCertPem.trim().isNotEmpty) {
      ctx.setTrustedCertificatesBytes(Uint8List.fromList(utf8.encode(caCertPem)));
    }
    ctx.useCertificateChainBytes(Uint8List.fromList(utf8.encode(clientCertPem)));
    ctx.usePrivateKeyBytes(
      Uint8List.fromList(utf8.encode(clientKeyPem)),
      password: (certPassphrase ?? '').isEmpty ? null : certPassphrase,
    );
    // Касса OrangeData недоступна (сеть, файрвол) — соединение не ждём
    // минутами: экран оплаты ждёт этот ответ (только SaaS).
    return HttpClient(context: ctx)..connectionTimeout = kSaasMode ? const Duration(seconds: 15) : null;
  }

  String _sign(String body) {
    final pem = signKeyPem.trim().isNotEmpty ? signKeyPem : clientKeyPem;
    // Генератор ключей OrangeData выдаёт PKCS#1 («BEGIN RSA PRIVATE KEY»),
    // openssl genpkey — PKCS#8 («BEGIN PRIVATE KEY»): понимаем оба.
    final privateKey = pem.contains('BEGIN RSA PRIVATE KEY')
        ? CryptoUtils.rsaPrivateKeyFromPemPkcs1(pem)
        : CryptoUtils.rsaPrivateKeyFromPem(pem);
    final signer = RSASigner(SHA256Digest(), '0609608648016503040201');
    signer.init(true, PrivateKeyParameter<RSAPrivateKey>(privateKey));
    final sig = signer.generateSignature(Uint8List.fromList(utf8.encode(body)));
    return base64.encode(sig.bytes);
  }

  @visibleForTesting
  Map<String, dynamic> buildDocument(FiscalReceipt receipt) {
    final contact = splitReceiptContact(receipt.buyerContact);
    return {
      'id': receipt.receiptId,
      'inn': inn,
      if (group != null && group!.isNotEmpty) 'group': group,
      if (keyName != null && keyName!.isNotEmpty) 'key': keyName,
      'content': {
        'ffdVersion': 4, // ФФД 1.2
        'type': receipt.refund ? 2 : 1, // приход или возврат прихода
        'positions': receipt.items.map((i) {
          final marked = !receipt.fullPrepayment && !receipt.advance && i.hasCode;
          final info = i.industry;
          return {
            'quantity': i.quantity,
            'price': roundKopecks(i.price),
            'tax': orangeDataVatCode(i.vat),
            'text': i.name,
            'paymentMethodType': orangeDataPaymentMethod(receipt),
            'paymentSubjectType': i.paymentObject.ffd12Code(marked: marked),
            'quantityMeasurementUnit': i.byKg ? 11 : i.byLiter ? 41 : 0, // 0 — штуки, 11 — кг, 41 — литры
            if (marked) ...{
              'itemCode': i.markingCode,
              'plannedStatus': plannedMarkStatus(receipt, i),
              if (info != null)
                'industryAttribute': {
                  'foivId': IndustryInfo.federalId,
                  'causeDocumentDate': info.dateRu,
                  'causeDocumentNumber': info.number,
                  'value': info.value,
                },
            },
          };
        }).toList(),
        'checkClose': {
          'payments': receipt.payments
              .map((p) => {'type': orangeDataPaymentTypeCode(p.type), 'amount': roundKopecks(p.amount)})
              .toList(),
          'taxationSystem': taxationSystem.orangeDataCode,
        },
        if (contact.email != null || contact.phone != null)
          'customerContact': contact.email ?? contact.phone,
      },
    };
  }

  @override
  Future<FiscalReceiptResult> sendReceipt(FiscalReceipt receipt) async {
    HttpClient? client;
    try {
      client = _mtlsClient();
      final body = jsonEncode(buildDocument(receipt));
      final signature = _sign(body);

      final req = await client.postUrl(Uri.parse('$baseUrl/documents'));
      req.headers.set('Content-Type', 'application/json; charset=utf-8');
      req.headers.set('X-Signature', signature);
      req.add(utf8.encode(body));
      final resp = await req.close().timeout(const Duration(seconds: 15));
      final respBody = await resp.transform(utf8.decoder).join();

      // 409 — чек с этим номером уже есть (прошлый ответ до нас не дошёл):
      // не ошибка, берём его итог.
      if (resp.statusCode == 201 || resp.statusCode == 202 || resp.statusCode == 409) {
        // await, а не bare return: клиент mTLS закрывается в finally сразу,
        // как только этот try-блок отдаст управление — если вернуть Future
        // без ожидания, опрос статуса ниже останется без соединения.
        return await _pollStatus(client, receipt.receiptId);
      }
      if (isBusyStatus(resp.statusCode)) return FiscalReceiptResult.unreachable('OrangeData: очередь чеков заполнена (${resp.statusCode})');
      if (resp.statusCode == 401) {
        return const FiscalReceiptResult.failure(
            'OrangeData не принял подпись запроса (401) — проверьте «Ключ подписи» (private_key.pem) '
            'и что его открытая часть загружена в личный кабинет OrangeData.');
      }
      return FiscalReceiptResult.failure('Касса отклонила чек (${resp.statusCode}): $respBody');
    } on TlsException catch (e) {
      return FiscalReceiptResult.failure(
          'OrangeData: не удалось установить защищённое соединение — проверьте клиентский '
          'сертификат, его ключ и пароль, корневой сертификат OrangeData ($e)');
    } catch (e) {
      if (isNetworkError(e)) return FiscalReceiptResult.unreachable('Нет связи с OrangeData: $e');
      return FiscalReceiptResult.failure('Ошибка связи с кассой OrangeData: $e');
    } finally {
      client?.close(force: true);
    }
  }

  Future<FiscalReceiptResult> _pollStatus(HttpClient client, String id) async {
    for (var attempt = 0; attempt < 10; attempt++) {
      await Future.delayed(const Duration(seconds: 2));
      try {
        final req = await client.getUrl(Uri.parse('$baseUrl/documents/$inn/status/$id'));
        final resp = await req.close().timeout(const Duration(seconds: 10));
        final respBody = await resp.transform(utf8.decoder).join();
        if (resp.statusCode == 200) {
          final data = jsonDecode(respBody) as Map<String, dynamic>;
          return FiscalReceiptResult.success(
            fiscalDocumentNumber: data['documentNumber']?.toString(),
            fiscalSign: data['fp']?.toString(),
            fnNumber: data['fsNumber']?.toString(),
            fiscalTime: fiscalTimeOf(data['processedAt']),
          );
        }
        // 202 — документ ещё в очереди на обработку, пробуем ещё раз.
      } catch (_) {
        // Не мешаем повторной попытке из-за одиночного сетевого сбоя.
      }
    }
    return FiscalReceiptResult.success(fiscalDocumentNumber: id, pending: true);
  }
}

/// Сбой связи (нет сети, DNS, таймаут), а не отказ кассы — такой чек можно
/// безопасно отправить позже.
bool isNetworkError(Object e) =>
    e is SocketException || e is TimeoutException || e is http.ClientException;

class KassaException implements Exception {
  final String message;
  const KassaException(this.message);
  @override
  String toString() => message;
}

/// Единая точка получения активной кассы во всём приложении. Когда будет
/// выбран и оплачен реальный провайдер — меняется только это значение
/// (или инициализация в `main.dart`/экране настроек), экран оплаты трогать
/// не придётся.
KassaService kassaService = NoKassaService();

/// Чеки доставки пробиваются сами (SaaS): предоплата при оплате онлайн,
/// полный расчёт при вручении — Настройки → Интеграции → «Онлайн-касса»,
/// поле `deliveryAutoFiscal` (по умолчанию включено). См.
/// `delivery_fiscal_service.dart`.
bool deliveryAutoFiscal = true;

/// Ставка НДС заведения по умолчанию (Настройки → Интеграции → касса) —
/// для позиций меню, у которых своя ставка не задана.
FiscalVatRate kassaDefaultVat = FiscalVatRate.none;

/// Подтягивает сохранённые настройки кассы (settings/integrations) и
/// заполняет [kassaService] — вызывается один раз при старте приложения,
/// аналогично [loadSavedPrinterSettings] в `printer_service.dart`.
Future<void> loadSavedKassaSettings() async {
  try {
    final doc = await AppScope.col('settings').doc('integrations').get();
    final data = doc.data();
    if (data == null) return;
    kassaService = buildKassaService(data);
  } catch (_) {
    // Нет сети/документа при первом запуске — касса не подключена до
    // захода в Настройки → Интеграции.
  }
}

/// Собирает [KassaService] из сохранённых настроек — вынесено отдельной
/// функцией, чтобы экран настроек и загрузка при старте не расходились в
/// том, какие поля к какому провайдеру относятся.
KassaService buildKassaService(Map<String, dynamic> data) {
  kassaDefaultVat = FiscalVatRateX.fromId(data['kassaVat'] as String?);
  deliveryAutoFiscal = data['deliveryAutoFiscal'] != false;
  applyBillFirst(data);
  // Экран настроек собирает основную кассу без kassa2 — второе юрлицо
  // тогда не трогаем.
  if (data.containsKey('kassa2')) applySecondEntity(data['kassa2']);
  return kassaProviderFrom(data);
}

/// Второе юрлицо в заведении (SaaS): например, кальяны пробиваются на
/// другое ИП. Своя касса, ставка НДС и цеха, чьи позиции идут на неё.
/// Настройки — `settings/integrations.kassa2` (те же поля, что у основной
/// кассы, плюс `enabled`, `name`, `kinds`).
KassaService kassaService2 = NoKassaService();
Set<String> kassa2Kinds = const {};
String kassa2Name = '';
FiscalVatRate kassa2DefaultVat = FiscalVatRate.none;

/// Второе юрлицо включено и ему отданы цеха.
bool get kassa2Active => kSaasMode && kassa2Kinds.isNotEmpty;

void applySecondEntity(Object? raw) {
  final m = raw is Map ? Map<String, dynamic>.from(raw) : const <String, dynamic>{};
  if (!kSaasMode || m['enabled'] != true) {
    kassaService2 = NoKassaService();
    kassa2Kinds = const {};
    kassa2Name = '';
    return;
  }
  kassa2Kinds = {for (final k in (m['kinds'] as List? ?? const [])) if (k is String && k.isNotEmpty) k};
  kassa2Name = (m['name'] as String? ?? '').trim();
  kassa2DefaultVat = FiscalVatRateX.fromId(m['kassaVat'] as String?);
  kassaService2 = kassaProviderFrom(m);
}

/// Регистраторы в зале, на которых смену закрываем мы: основной и второго
/// юрлица (null — кассы нет или она облачная, там смену закрывает провайдер).
(LocalKkt?, LocalKkt?) get _localKkts {
  LocalKkt? of(KassaService k) => k is LocalKkt && k.isAvailable ? k : null;
  return (of(kassaService), kassa2Active ? of(kassaService2) : null);
}

bool get hasLocalKkt => _localKkts.$1 != null || _localKkts.$2 != null;

/// Закрыть смену (Z-отчёт) на всех кассах в зале. Раньше закрывалась только
/// основная: касса второго юрлица через 24 часа переставала пробивать чеки.
/// [was] — прошлая попытка: закрытую тогда кассу второй раз не трогаем.
/// null — касс в зале нет.
Future<ZFiscal?> closeLocalKkts(String uuid, {ZFiscal? was}) async {
  final (main, second) = _localKkts;
  Future<ZFiscal> run(LocalKkt k, String id, ZFiscal? before) async {
    if (before != null && before.ok) return before;
    try {
      return await k.closeShift(uuid: id);
    } catch (e) {
      return ZFiscal(ok: false, error: '$e');
    }
  }

  if (main == null && second == null) return null;
  if (FiscalHub.remote) return FiscalHub.closeShift(uuid, was: was);
  if (second == null) return run(main!, uuid, null);
  if (main == null) return run(second, uuid, null);
  final parts = was != null && was.parts.length == 2 ? was.parts : null;
  final a = await run(main, uuid, parts?[0]);
  final b = await run(second, '$uuid-2', parts?[1]);
  return ZFiscal.both(a, b, secondName: kassa2Name);
}

/// Касса для чека: второе юрлицо — его касса, иначе основная.
KassaService kassaFor(FiscalReceipt r) => r.entity == '2' ? kassaService2 : kassaService;

KassaService kassaProviderFrom(Map<String, dynamic> data) {
  final type = data['kassaType'] as String? ?? 'none';
  String s(String key) => data[key] as String? ?? '';
  final sno = FiscalTaxSystemX.fromId(data['kassaSno'] as String?);
  switch (type) {
    case 'atol_cloud':
      return AtolCloudKassaService(
        baseUrl: s('kassaBaseUrl'),
        groupCode: s('kassaGroupCode'),
        login: s('kassaLogin'),
        password: s('kassaPassword'),
        companyInn: s('kassaInn'),
        companyEmail: s('kassaEmail'),
        companyPaymentAddress: s('kassaPaymentAddress'),
        companySno: sno,
        apiVersion: s('kassaApiVersion'),
      );
    case 'orange_data':
      return OrangeDataKassaService(
        baseUrl: s('kassaBaseUrl'),
        inn: s('kassaInn'),
        group: s('kassaGroupCode'),
        keyName: s('kassaOrangeKeyName'),
        clientCertPem: s('kassaOrangeCertPem'),
        clientKeyPem: s('kassaOrangeKeyPem'),
        certPassphrase: s('kassaOrangeKeyPass'),
        signKeyPem: s('kassaOrangeSignKeyPem'),
        caCertPem: s('kassaOrangeCaPem'),
        taxationSystem: sno,
      );
    case 'atol_local':
      return AtolLocalKassaService(
        address: s('kassaBaseUrl'),
        taxSystem: sno,
        ffd12: s('kassaApiVersion') != 'v4',
        cashierName: s('kassaCashier'),
        cashierInn: s('kassaCashierInn'),
      );
    // Регистраторы ШТРИХ-М, РР-Электро, Дримкас-Ф, Эвотор, Меркурий — через
    // программу kkmserver на компьютере в зале (kassa_more.dart).
    case 'kkmserver':
      return KkmServerKassaService(
        address: s('kassaBaseUrl'),
        login: s('kassaLogin'),
        password: s('kassaPassword'),
        numDevice: int.tryParse(s('kassaDevice')) ?? 0,
        taxSystem: sno,
        cashierName: s('kassaCashier'),
        cashierInn: s('kassaCashierInn'),
      );
    case 'cloudkassir':
      return CloudKassirKassaService(
        baseUrl: s('kassaBaseUrl'),
        publicId: s('kassaLogin'),
        apiSecret: s('kassaPassword'),
        inn: s('kassaInn'),
        taxSystem: sno,
        cashierName: s('kassaCashier'),
      );
    // Смарт-терминал Эвотор: его встроенная ККТ (packages/zal_evotor).
    case 'evotor':
      return EvotorKassaService();
    case 'dreamkas':
      return DreamkasCloudKassaService(
        baseUrl: s('kassaBaseUrl'),
        token: s('kassaPassword'),
        deviceId: int.tryParse(s('kassaDevice')) ?? 0,
        taxSystem: sno,
        cashierName: s('kassaCashier'),
      );
    default:
      return NoKassaService();
  }
}

/// Название строки в кассовом чеке (тег 1030, до 128 знаков): своё из
/// карточки позиции или как в меню; выбранные добавки — в скобках.
String fiscalNameOf(OrderItem line, MenuItem? m) {
  final own = m?.fiscalName.trim() ?? '';
  final name = own.isEmpty
      ? line.displayName
      : line.mods.isEmpty
          ? own
          : '$own (${line.mods.join(', ')})';
  return name.length > 128 ? name.substring(0, 128) : name;
}

/// Юрлицо строки счёта: '2' — позиция цеха второго юрлица (Админ →
/// «Интеграции» → «Второе юрлицо» → цеха), '' — основное. Строка «Доставка»
/// и процент за обслуживание — всегда основному.
String entityOfLine(OrderItem line) => kassa2Active &&
        line.menuItemId != kDeliveryFeeItemId &&
        !ServiceCharge.isLine(line) &&
        kassa2Kinds.contains(line.effectiveKind)
    ? '2'
    : '';
