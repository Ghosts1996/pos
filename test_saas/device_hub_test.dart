// Оборудование заведения для айфона: ЕГАИС, весы, терминал, печать — через
// настоящий сервер данных. Айфон просит, касса заведения выполняет один раз.
//   node saas-gateway/test-data-harness.js 8787 &
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/device_hub_test.dart

// ignore_for_file: invalid_use_of_visible_for_testing_member — это тест
@Timeout(Duration(minutes: 5))
library;

import 'dart:convert';
import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/device_hub.dart';
import 'package:hookah_pos/services/egais_service.dart';
import 'package:hookah_pos/services/payment_terminal_service.dart';
import 'package:hookah_pos/services/print_hub.dart';
import 'package:hookah_pos/services/printer_service.dart';
import 'package:hookah_pos/services/scales/scale.dart';
import 'package:hookah_pos/services/signals/signal_hub.dart';
import 'package:hookah_pos/services/signals/signal_settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/harness_lock.dart';

class _TestAuth implements EngineAuth {
  @override
  String get uid => 'ownerA';
  @override
  Future<String?> token({bool force = false}) async => 'test:$uid';
  @override
  Stream<String> get uidChanges => const Stream.empty();
}

class _Terminal extends CliTerminalService {
  _Terminal(this.answer) : super(exe: 'x');
  final TerminalPaymentResult answer;
  final sums = <double>[];
  @override
  bool get isAvailable => true;
  @override
  Future<TerminalPaymentResult> pay(double amount, {BuildContext? context}) async {
    sums.add(amount);
    return answer;
  }
}

class _Printer extends ReceiptPrinter {
  final got = <List<int>>[];
  @override
  bool get isConnected => true;
  @override
  Future<bool> connect() async => true;
  @override
  Future<void> disconnect() async {}
  @override
  Future<void> printBytes(List<int> bytes) async => got.add(bytes);
}

final _url = Platform.environment['LOCAL_DB_URL'] ?? '';

void main() {
  HttpOverrides.global = null;
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;
  late HttpServer utm;
  final posts = <String>[];
  var big = '';

  Future<List<Map<String, dynamic>>> jobs() async =>
      [for (final d in (await AppScope.col(DeviceHub.collection).get(const GetOptions(source: Source.server))).docs) d.data()];

  /// Касса заведения включена; дальше говорим от лица айфона.
  Future<void> kassaOn() async {
    DeviceHub.debugRemote = false;
    DeviceHub.start();
    DeviceHub.debugRemote = true;
  }

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues({});
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('devhub'), auth: _TestAuth())..start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
    for (final c in [DeviceHub.collection, PrintHub.collection]) {
      for (final d in (await AppScope.col(c).get()).docs) {
        await d.reference.delete();
      }
    }
    utm = await HttpServer.bind('127.0.0.1', 0);
    utm.listen((r) async {
      if (r.method == 'POST') {
        posts.add('${r.uri.path}\n${await utf8.decodeStream(r)}');
        r.response.write('<A><url>req-${posts.length}</url></A>');
      } else if (r.uri.path == '/opt/out') {
        r.response.write('<?xml version="1.0"?><A><url>http://localhost:8080/opt/out/WayBill_v4/7</url><ver>2</ver></A>');
      } else if (r.uri.path == '/opt/out/WayBill_v4/7') {
        r.response.add(utf8.encode(big));
      } else {
        r.response.statusCode = 404;
      }
      await r.response.close();
    });
    big = '<доc>${List.generate(60000, (i) => '<поз n="$i">Водка особая 0,5</поз>').join()}</доc>';
    activeEgaisService = EgaisUtmService(utmHost: '127.0.0.1', utmPort: utm.port, fsrarId: '030000000001');
  });
  setUp(() => DeviceHub.takeFor = const Duration(seconds: 5));
  tearDown(() async {
    await DeviceHub.idle();
    await DeviceHub.stop();
    DeviceHub.debugRemote = null;
    paymentTerminalService = ManualTerminalService();
    ScalePrefs.type = '';
  });
  tearDownAll(() => utm.close(force: true));

  test('ЕГАИС: список, большой документ и акт списания — через кассу, ровно один раз', () async {
    await kassaOn();
    final s = activeEgaisService!;
    expect((await s.checkConnection()).ok, isTrue);
    expect(await s.fetch('http://localhost:8080/opt/out/WayBill_v4/7'), big, reason: 'документ на 2 МБ доехал без потерь');
    posts.clear();
    const bottle = EgaisProduct(alcCode: '0000000000001', fullName: 'Водка', capacity: '0.5', alcVolume: '40', productVCode: '200');
    expect(await s.writeOffOpened(bottle, ['1' * 68]), 'req-1');
    expect(posts.single, startsWith('/opt/in/ActWriteOffShop_v2'));
    expect(posts.single, contains('1' * 68));
    expect(posts.single, contains('filename="ActWriteOffShop_v2.xml"'));
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(await jobs(), isEmpty, reason: 'за собой прибрали');
  });

  test('касса выключена — понятный отказ, и потом старое списание не уходит', () async {
    DeviceHub.debugRemote = true;
    posts.clear();
    const bottle = EgaisProduct(alcCode: '0000000000001', fullName: 'Водка', capacity: '0.5', alcVolume: '40', productVCode: '200');
    await expectLater(activeEgaisService!.writeOffOpened(bottle, ['2' * 68]),
        throwsA(isA<EgaisException>().having((e) => e.message, 'текст', contains('Включите кассу'))));
    expect(await jobs(), isEmpty);
    // Просьба, которую айфон забрать не успел, через минуту уже не действует.
    await AppScope.col(DeviceHub.collection).doc('old').set({
      'status': 'new', 'kind': 'utm', 'method': 'POST', 'path': '/opt/in/ActWriteOffShop_v2',
      'body': DeviceHub.pack(utf8.encode('x')), 'createdAt': PrintHub.nowMs() - 61000,
    });
    await kassaOn();
    await Future<void>.delayed(const Duration(seconds: 2));
    await DeviceHub.idle();
    expect(posts, isEmpty);
    await DeviceHub.forget('old');
  });

  test('через кассу нельзя открыть чужой адрес', () {
    expect(DeviceHub.utmPathOk('GET', '/opt/out/WayBill_v4/12'), isTrue);
    expect(DeviceHub.utmPathOk('GET', '/opt/out/FORM2REGINFO/3'), isTrue);
    for (final p in ['/', '/opt/out/../../x', '/opt/in/WayBillAct_v4', '//evil.ru/', '/opt/out/WayBill_v4/1?x=1', '/reset']) {
      expect(DeviceHub.utmPathOk('GET', p), isFalse, reason: p);
    }
    expect(DeviceHub.utmPathOk('POST', '/opt/in/QueryPartner'), isFalse);
    expect(DeviceHub.utmPathOk('DELETE', '/opt/out/WayBill_v4/12'), isFalse);
    expect(DeviceHub.sbpPathOk('/v2/GetState'), isTrue);
    expect(DeviceHub.sbpPathOk('/v2/Charge'), isFalse);
  });

  test('весы: вес приходит с кассы', () async {
    final scale = await ServerSocket.bind('127.0.0.1', 0);
    scale.listen((c) {
      c.write('ST,GS,+  0.350kg\r\nST,GS,+  0.350kg\r\n');
      c.flush().then((_) => c.destroy()).catchError((Object _) {});
    });
    ScalePrefs.type = 'tcp';
    ScalePrefs.host = '127.0.0.1';
    ScalePrefs.port = scale.port;
    await ScalePrefs.save();
    await kassaOn();
    final r = await DeviceHub.weigh();
    expect(r.kg, closeTo(0.35, 1e-9));
    expect(r.stable, isTrue);
    await scale.close();
  });

  test('реле: заказ с айфона включает звонок на кухне через кассу', () async {
    final hits = <String>[];
    final relay = await HttpServer.bind('127.0.0.1', 0);
    relay.listen((r) {
      hits.add('${r.uri}');
      r.response.close();
    });
    final was = signalSettings;
    signalSettings = was.copyWith(relays: [
      RelayDevice(id: 'r', name: 'Звонок', kind: 'shelly1', address: '127.0.0.1:${relay.port}', events: const {SignalEvent.dishReady}),
    ]);
    await kassaOn();
    await SignalHub.instance.ring(SignalEvent.dishReady, table: 'Стол 1');
    expect(hits, hasLength(1));
    signalSettings = was;
    await relay.close(force: true);
  });

  test('терминал на кассе с Windows: сумма уходит один раз, отказ виден', () async {
    final t = _Terminal(const TerminalPaymentResult.success(operationId: '77', bank: 'Сбер'));
    paymentTerminalService = t;
    await kassaOn();
    final r = await HubTerminalService().pay(1234.56);
    expect((r.success, r.operationId, r.bank), (true, '77', 'Сбер'));
    expect(t.sums, [1234.56]);
    paymentTerminalService = _Terminal(const TerminalPaymentResult.failure('Терминал отклонил оплату (код 4)'));
    final no = await HubTerminalService().pay(10);
    expect((no.success, no.errorMessage), (false, 'Терминал отклонил оплату (код 4)'));
    paymentTerminalService = ManualTerminalService();
    final nobody = await HubTerminalService().pay(10);
    expect(nobody.errorMessage, contains('Деньги не списаны'));
  });

  test('настройки терминала на айфоне: QR — как на кассе, по кабелю — через кассу', () {
    DeviceHub.debugRemote = true;
    PaymentTerminalService of(String id) => buildTerminalService({'terminalProvider': id, 'terminalLogin': 'k', 'terminalPassword': 'p'});
    expect(of('online_qr'), isA<GatewayQrTerminalService>());
    expect(of('tinkoff_sbp'), isA<TinkoffSbpQrTerminalService>());
    expect(of('sber_upos'), isA<HubTerminalService>());
    expect(of('cli'), isA<HubTerminalService>());
    expect(of('manual'), isA<ManualTerminalService>());
  });

  test('печать: касса без включённой раздачи печатает айфону, но не другим', () async {
    PrintHub.waitFor = const Duration(seconds: 6);
    final p = _Printer();
    await PrintHub.start(p, webOnly: true);
    DeviceHub.debugRemote = true;
    await HubReceiptPrinter().printBytes([1, 2, 3]);
    expect(p.got, [
      [1, 2, 3]
    ]);
    DeviceHub.debugRemote = false;
    await expectLater(HubReceiptPrinter().printBytes([4]), throwsA(isA<PrinterException>()));
    expect(p.got, hasLength(1));
    PrintHub.stop();
  });

  testWidgets('айфон закрыли, пока гость платил: второй раз деньги не берём', (tester) async {
    HttpOverrides.global = null;
    final t = _Terminal(const TerminalPaymentResult.success(operationId: '9', bank: 'Сбер'));
    paymentTerminalService = t;
    late BuildContext ctx;
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (c) {
      ctx = c;
      return const SizedBox();
    })));
    await tester.runAsync(() async {
      await kassaOn();
      final lost = AppScope.col(DeviceHub.collection).doc('lost');
      final job = {'kind': 'pay', 'kop': 50000, 'createdAt': PrintHub.nowMs() - 90000};
      await expectLater(lost.set({...job, 'status': 'done'}), throwsA(isA<FirebaseException>()),
          reason: 'сразу «оплаченное» задание не создать');
      await lost.set({...job, 'status': 'new'});
      await lost.update({'status': 'done', 'result': {'ok': true, 'op': '8', 'bank': 'Сбер'}});
      await (await SharedPreferences.getInstance()).setString('zal_hub_pay', jsonEncode({'id': 'lost', 'kop': 50000}));
    });
    TerminalPaymentResult? r;
    await tester.runAsync(() async {
      HubTerminalService().pay(500, context: ctx).then((v) => r = v).ignore();
    });
    for (var i = 0; i < 40 && find.text('Да, засчитать').evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.textContaining('Терминал уже взял'), findsOneWidget);
    await tester.tap(find.text('Да, засчитать'));
    for (var i = 0; i < 20 && r == null; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect((r!.success, r!.operationId), (true, '8'));
    expect(t.sums, isEmpty, reason: 'на терминал второй раз ничего не ушло');
    await tester.runAsync(DeviceHub.stop);
  });
}
