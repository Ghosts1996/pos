// Кассы kkmserver (ШТРИХ-М, РР-Электро, Дримкас-Ф, Эвотор), CloudKassir и
// облако Дримкас — на подставных серверах по настоящему HTTP. Только test(),
// без testWidgets: в testWidgets Flutter подменяет HTTP заглушкой.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/models/fiscal_receipt.dart';
import 'package:hookah_pos/services/kassa_more.dart';
import 'package:hookah_pos/services/kassa_service.dart';

class _Fake {
  late HttpServer server;
  final requests = <({String method, String path, Map<String, String> headers, Object? body})>[];
  late Future<Object?> Function(String method, String path, Object? body, Map<String, String> headers) reply;
  int status = 200;

  String get url => 'http://127.0.0.1:${server.port}';

  Future<void> start() async {
    server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((req) async {
      final text = await utf8.decodeStream(req);
      Object? body;
      try {
        body = text.isEmpty ? null : jsonDecode(text);
      } catch (_) {}
      final headers = <String, String>{};
      req.headers.forEach((k, v) => headers[k.toLowerCase()] = v.join(','));
      requests.add((method: req.method, path: req.uri.path, headers: headers, body: body));
      status = 200;
      final out = await reply(req.method, req.uri.path, body, headers);
      req.response.statusCode = status;
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode(out));
      await req.response.close();
    });
  }

  Future<void> stop() => server.close(force: true);
}

FiscalReceipt receipt({
  String id = 'chk-1',
  bool refund = false,
  bool advance = false,
  String mark = '0104600',
  List<FiscalPayment> payments = const [FiscalPayment('cash', 300), FiscalPayment('card', 291.5)],
  List<FiscalReceiptItem>? items,
}) =>
    FiscalReceipt(
      receiptId: id,
      refund: refund,
      advance: advance,
      cashier: 'Анна',
      buyerContact: 'guest@mail.ru',
      items: items ??
          [
            const FiscalReceiptItem(name: 'Суп', price: 350, quantity: 1, vat: FiscalVatRate.vat22),
            const FiscalReceiptItem(name: 'Креветки', price: 690, quantity: 0.35, unit: 'kg'),
            FiscalReceiptItem(
                name: 'Пиво', price: 0, quantity: 0, paymentObject: FiscalPaymentObject.markedGood, markingCode: mark),
          ],
      payments: payments,
    );

void main() {
  group('общие коды ФФД', () {
    test('способ расчёта, предмет, мера, НДС, оплаты', () {
      expect(fiscalMethodCode(receipt()), 4);
      expect(fiscalMethodCode(receipt(advance: true)), 3);
      expect(fiscalMethodCode(receipt(payments: const [FiscalPayment('credit', 590.5)])), 6);
      expect(fiscalMethodCode(receipt(payments: const [FiscalPayment('cash', 100), FiscalPayment('credit', 490.5)])), 5);
      final r = receipt();
      expect(fiscalObjectCode(r, r.items[0]), 1);
      expect(fiscalObjectCode(r, r.items[2]), 33, reason: 'маркированный товар');
      expect(fiscalObjectCode(receipt(advance: true), r.items[2]), 1, reason: 'в аванс код маркировки не идёт');
      expect(fiscalUnitCode(r.items[1]), 11);
      expect(fiscalVatNumber(FiscalVatRate.vat22), 22);
      expect(fiscalVatNumber(FiscalVatRate.none), isNull);
      final p = fiscalPaymentSums(receipt(payments: const [FiscalPayment('cash', 100.004), FiscalPayment('prepayment', 50)]));
      expect(p.cash, 100);
      expect(p.advance, 50);
      final qr = parseReceiptQr('t=20261211T1430&s=590.50&fn=7380440700076549&i=1234&fp=987654321&n=1');
      expect(qr.fd, '1234');
      expect(qr.fp, '987654321');
      expect(qr.fn, '7380440700076549');
    });
  });

  group('kkmserver', () {
    late _Fake f;
    setUp(() async {
      f = _Fake();
      await f.start();
    });
    tearDown(() => f.stop());

    KkmServerKassaService kassa() => KkmServerKassaService(
        address: f.url, login: 'User', password: 'pw', numDevice: 2, pollEvery: const Duration(milliseconds: 5));

    test('чек: поля RegisterCheck, логин, фискальные признаки из QR', () async {
      f.reply = (m, p, b, h) async => {
            'Status': 0,
            'CheckNumber': 17,
            'QRCode': 't=20261211T1430&s=590.50&fn=7380440700076549&i=1234&fp=987654321&n=1',
            'Error': '',
          };
      final res = await kassa().sendReceipt(receipt());
      expect(res.success, isTrue);
      expect(res.fiscalDocumentNumber, '1234');
      expect(res.fiscalSign, '987654321');
      expect(res.fnNumber, '7380440700076549');
      final rq = f.requests.single;
      expect(rq.path, '/Execute');
      expect(rq.headers['authorization'], 'Basic ${base64.encode(utf8.encode('User:pw'))}');
      final b = rq.body as Map;
      expect(b['Command'], 'RegisterCheck');
      expect(b['IdCommand'], 'chk-1', reason: 'номер команды = номер чека: повтор не пробьёт второй чек');
      expect(b['NumDevice'], 2);
      expect(b['TypeCheck'], 0);
      expect(b['ClientAddress'], 'guest@mail.ru');
      expect(b['CashierName'], 'Анна');
      expect(b['Cash'], 300);
      expect(b['ElectronicPayment'], 291.5);
      final lines = (b['CheckStrings'] as List).map((e) => (e as Map)['Register'] as Map).toList();
      expect(lines[0]['Tax'], 22);
      expect(lines[0]['SignMethodCalculation'], 4);
      expect(lines[1]['MeasureOfQuantity'], 11);
      expect(lines[1]['Amount'], 241.5);
      expect(lines[2]['SignCalculationObject'], 33);
      expect((lines[2]['GoodCodeData'] as Map)['BarCode'], '0104600');
    });

    test('выполняется — касса дожидается итога через GetRezult', () async {
      var n = 0;
      f.reply = (m, p, b, h) async {
        final c = (b as Map)['Command'];
        if (c == 'RegisterCheck') return {'Status': 1};
        n++;
        return {
          'Status': 0,
          'Rezult': n < 2 ? {'Status': 1} : {'Status': 0, 'QRCode': 'fn=1&i=55&fp=77'},
        };
      };
      final res = await kassa().sendReceipt(receipt());
      expect(res.success, isTrue);
      expect(res.fiscalDocumentNumber, '55');
      expect(f.requests.where((r) => (r.body as Map)['Command'] == 'GetRezult').length, 2);
    });

    test('регистратор отказал — понятная ошибка; нет связи — в очередь; неверный логин', () async {
      f.reply = (m, p, b, h) async => {'Status': 2, 'Error': 'Нет бумаги'};
      var res = await kassa().sendReceipt(receipt());
      expect(res.success, isFalse);
      expect(res.errorMessage, contains('Нет бумаги'));
      f.reply = (m, p, b, h) async {
        f.status = 401;
        return {};
      };
      res = await kassa().sendReceipt(receipt());
      expect(res.errorMessage, contains('логин и пароль'));
      final k = kassa();
      await f.stop();
      res = await k.sendReceipt(receipt());
      expect(res.unreachable, isTrue, reason: 'чек уйдёт из очереди, когда kkmserver снова на связи');
    });

    test('закрытие смены и проверка связи', () async {
      f.reply = (m, p, b, h) async => (b as Map)['Command'] == 'CloseShift'
          ? {'Status': 0, 'SessionNumber': 42}
          : {'Status': 0, 'Info': {'SessionState': 2}};
      final z = await kassa().closeShift(uuid: 'z-1');
      expect(z.ok, isTrue);
      expect(z.shiftNumber, 42);
      expect((await kassa().checkStatus()).full, contains('смена открыта'));
      expect(kassa(), isA<LocalKkt>());
    });

    test('адрес: порт 5893 по умолчанию', () {
      expect(KkmServerKassaService.normalizeAddress('192.168.1.20'), 'http://192.168.1.20:5893');
      expect(KkmServerKassaService.normalizeAddress('http://10.0.0.5:8080/'), 'http://10.0.0.5:8080');
      expect(KkmServerKassaService(address: '').isAvailable, isFalse);
    });
  });

  group('CloudKassir', () {
    late _Fake f;
    setUp(() async {
      f = _Fake();
      await f.start();
    });
    tearDown(() => f.stop());

    CloudKassirKassaService kassa() => CloudKassirKassaService(
        baseUrl: f.url, publicId: 'pk_1', apiSecret: 'secret', inn: '7707083893', pollEvery: const Duration(milliseconds: 5));

    test('чек: поля, повтор по X-Request-ID, суммы оплат = сумме позиций, итог из receipt/get', () async {
      var polls = 0;
      f.reply = (m, p, b, h) async {
        switch (p) {
          case '/kkt/receipt':
            return {'Success': true, 'Message': 'Queued', 'Model': {'Id': 'r1', 'ErrorCode': 0}};
          case '/kkt/receipt/status/get':
            polls++;
            return {'Success': true, 'Model': polls < 2 ? 'Queued' : 'Processed'};
          case '/kkt/receipt/get':
            return {
              'Success': true,
              'Model': {
                'AdditionalData': {'DocumentNumber': '1323', 'FiscalNumber': '9999078900005430', 'FiscalSign': '13223', 'OfdReceiptUrl': 'https://ofd/check'},
              },
            };
        }
        return {};
      };
      final r = receipt();
      final res = await kassa().sendReceipt(r);
      expect(res.success, isTrue);
      expect(res.fiscalDocumentNumber, '1323');
      expect(res.fnNumber, '9999078900005430');
      expect(res.receiptUrl, 'https://ofd/check');
      final create = f.requests.first;
      expect(create.headers['x-request-id'], 'chk-1');
      expect(create.headers['authorization'], 'Basic ${base64.encode(utf8.encode('pk_1:secret'))}');
      final b = create.body as Map;
      expect(b['Type'], 'Income');
      expect(b['Inn'], '7707083893');
      final cr = b['CustomerReceipt'] as Map;
      final items = cr['Items'] as List;
      expect((items[0] as Map)['Vat'], 22);
      expect((items[1] as Map)['UnitCode'], 11);
      expect((items[2] as Map)['RawMarkCode'], '0104600', reason: 'как прочитал сканер');
      expect((items[2] as Map)['ExpectedMarkItemStatus'], 1);
      final a = cr['Amounts'] as Map;
      final paid = (a['Cash'] as num) + (a['Electronic'] as num) + (a['AdvancePayment'] as num) + (a['Credit'] as num) + (a['Provision'] as num);
      expect(paid, closeTo(r.total, 0.001));
    });

    test('возврат, отказ CloudKassir, ошибка чека, проверка без чека', () async {
      f.reply = (m, p, b, h) async => p == '/kkt/receipt'
          ? {'Success': false, 'Message': 'Неверный ИНН'}
          : p == '/test'
              ? {'Success': true, 'Message': 'x'}
              : {};
      var res = await kassa().sendReceipt(receipt(refund: true));
      expect(res.success, isFalse);
      expect(res.errorMessage, contains('Неверный ИНН'));
      expect(((f.requests.first.body as Map)['Type']), 'IncomeReturn');
      expect(((((f.requests.first.body as Map)['CustomerReceipt'] as Map)['Items'] as List)[2] as Map)['ExpectedMarkItemStatus'], 3);
      expect((await kassa().checkStatus()).text, contains('на связи'));
      f.reply = (m, p, b, h) async => p == '/kkt/receipt'
          ? {'Success': true, 'Model': {'Id': 'r2'}}
          : {'Success': true, 'Model': 'Error', 'Message': 'ФН переполнен'};
      res = await kassa().sendReceipt(receipt(id: 'chk-2'));
      expect(res.errorMessage, contains('ФН переполнен'));
    });
  });

  group('CloudKassir: обрыв после приёма чека', () {
    test('чек принят, дальше связи нет — второй раз не отправляем; перегружен — в очередь', () async {
      final f = _Fake();
      await f.start();
      final k = CloudKassirKassaService(
          baseUrl: f.url, publicId: 'pk_1', apiSecret: 'secret', inn: '7707083893', pollEvery: const Duration(milliseconds: 2));
      f.reply = (m, p, b, h) async {
        if (p == '/kkt/receipt') return {'Success': true, 'Model': {'Id': 'r7'}};
        f.status = 502;
        return {};
      };
      final ok = await k.sendReceipt(receipt());
      expect([ok.success, ok.unreachable, ok.pending, ok.fiscalDocumentNumber], [true, false, true, 'r7']);
      expect(f.requests.where((r) => r.path == '/kkt/receipt'), hasLength(1));
      f.reply = (m, p, b, h) async {
        f.status = 503;
        return {};
      };
      expect((await k.sendReceipt(receipt())).unreachable, isTrue);
      await f.stop();
    });
  });

  group('Дримкас (кабинет)', () {
    late _Fake f;
    setUp(() async {
      f = _Fake();
      await f.start();
    });
    tearDown(() => f.stop());

    DreamkasCloudKassaService kassa() =>
        DreamkasCloudKassaService(baseUrl: f.url, token: 'tok', deviceId: 1385, pollEvery: const Duration(milliseconds: 5));

    test('чек: копейки, количество в тысячных, оплаты, итог по операции', () async {
      f.reply = (m, p, b, h) async {
        if (p.startsWith('/operations/') && p != '/operations/op1') {
          f.status = 404;
          return {};
        }
        if (p == '/receipts') {
          f.status = 202;
          return {'id': 'op1', 'status': 'PENDING', 'createdAt': '2026-12-11T10:00:00Z'};
        }
        return {'id': 'op1', 'status': 'SUCCESS', 'data': {'receiptId': 'rc-77'}};
      };
      final res = await kassa().sendReceipt(receipt(mark: ''));
      expect(res.success, isTrue);
      expect(res.fiscalDocumentNumber, 'rc-77');
      final ext = DreamkasCloudKassaService.externalId('chk-1');
      expect(ext, matches(RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-a[0-9a-f]{3}-[0-9a-f]{12}$')));
      expect(f.requests.first.path, '/operations/$ext');
      final rq = f.requests[1];
      expect((rq.body as Map)['externalId'], ext);
      expect(rq.headers['authorization'], 'Bearer tok');
      final b = rq.body as Map;
      expect(b['deviceId'], 1385);
      expect(b['type'], 'SALE');
      expect(b['taxMode'], 'DEFAULT');
      final pos = (b['positions'] as List).cast<Map>();
      expect(pos[0]['price'], 35000);
      expect(pos[0]['quantity'], 1000);
      expect(pos[0]['tax'], 'NDS_22');
      expect(pos[1]['type'], 'SCALABLE');
      expect(pos[1]['quantity'], 350);
      final pays = (b['payments'] as List).cast<Map>();
      expect(pays.map((p) => p['type']), ['CASH', 'CASHLESS']);
      expect(pays.fold<int>(0, (a, p) => a + (p['sum'] as int)), (b['total'] as Map)['priceSum']);
      expect((b['attributes'] as Map)['email'], 'guest@mail.ru');
    });

    test('ответ потерялся, а чек уже в кабинете — второй раз не пробиваем', () async {
      f.reply = (m, p, b, h) async => {'id': 'op9', 'status': 'SUCCESS', 'data': {'receiptId': 'rc-9'}};
      final res = await kassa().sendReceipt(receipt(mark: ''));
      expect(res.fiscalDocumentNumber, 'rc-9');
      expect(f.requests.where((r) => r.method == 'POST'), isEmpty);
    });

    test('маркированный товар через облако не отправляем: код потерялся бы', () async {
      f.reply = (m, p, b, h) async => {};
      expect((await kassa().sendReceipt(receipt())).errorMessage, contains('Маркированный'));
      expect(f.requests, isEmpty);
    });

    test('аванс через облако не отправляется; неверный токен; касса отказала', () async {
      f.reply = (m, p, b, h) async => {};
      var res = await kassa().sendReceipt(receipt(advance: true));
      expect(res.success, isFalse);
      expect(f.requests, isEmpty);
      f.reply = (m, p, b, h) async {
        f.status = 401;
        return {};
      };
      res = await kassa().sendReceipt(receipt(mark: ''));
      expect(res.errorMessage, contains('токен'));
      f.reply = (m, p, b, h) async {
        if (p == '/receipts') return {'id': 'op2'};
        if (p != '/operations/op2') f.status = 404;
        return {'status': 'ERROR', 'error': {'message': 'Смена превысила 24 часа'}};
      };
      res = await kassa().sendReceipt(receipt(mark: ''));
      expect(res.errorMessage, contains('24 часа'));
    });

    test('выбор кассы по настройкам', () {
      expect(kassaProviderFrom({'kassaType': 'dreamkas', 'kassaPassword': 't', 'kassaDevice': '5'}), isA<DreamkasCloudKassaService>());
      expect(kassaProviderFrom({'kassaType': 'kkmserver', 'kassaBaseUrl': '10.0.0.2'}), isA<KkmServerKassaService>());
      expect(kassaProviderFrom({'kassaType': 'cloudkassir'}).isAvailable, isFalse);
    });
  });
}
