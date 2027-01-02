// ЕГАИС у общепита — весь путь на тестовом сервере данных и подставном УТМ:
// приёмка → перевод в торговый зал → списание вскрытой бутылки по марке.
// Та же марка второй раз не списывается; УТМ не принял — бутылка свободна.
//   node saas-gateway/test-data-harness.js 8787 &
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/egais_bottles_flow_test.dart
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 5))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart' show GetOptions, SetOptions, Source;
import 'package:flutter_test/flutter_test.dart';

import 'support/harness_lock.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/egais_bottles.dart';
import 'package:hookah_pos/services/egais_service.dart';

class _TestAuth implements EngineAuth {
  _TestAuth(this.uid);
  @override
  final String uid;
  @override
  Future<String?> token({bool force = false}) async => 'test:$uid';
  @override
  Stream<String> get uidChanges => const Stream.empty();
}

final _url = Platform.environment['LOCAL_DB_URL'] ?? '';

String _xml(String regSuffix, List<String> marks) => '''<ns:Documents xmlns:ns="x" xmlns:wb="y" xmlns:pref="p" xmlns:oref="o" xmlns:ce="c">
<ns:Document><ns:WayBill_v4><wb:Identity>W$regSuffix</wb:Identity>
<wb:Header><wb:NUMBER>N$regSuffix</wb:NUMBER><wb:Date>2026-12-19</wb:Date></wb:Header><wb:Content>
<wb:Position><wb:Identity>1</wb:Identity><wb:Product><pref:FullName>Коньяк Тест</pref:FullName><pref:AlcCode>0300000000009</pref:AlcCode>
<pref:Capacity>0.5</pref:Capacity><pref:AlcVolume>40</pref:AlcVolume><pref:ProductVCode>229</pref:ProductVCode>
<pref:Producer><oref:UL><oref:ClientRegId>010000000009</oref:ClientRegId><oref:FullName>Завод</oref:FullName></oref:UL></pref:Producer></wb:Product>
<wb:Quantity>${marks.length}</wb:Quantity><wb:InformF2><ce:MarkInfo><ce:boxpos><ce:amclist>
${marks.map((m) => '<ce:amc>$m</ce:amc>').join()}</ce:amclist></ce:boxpos></ce:MarkInfo></wb:InformF2></wb:Position>
</wb:Content></ns:WayBill_v4></ns:Document></ns:Documents>''';

void main() {
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;
  late Directory tmp;
  late HttpServer utmServer;
  final sent = <String, String>{};
  var failUtm = false;
  final tickets = <String, String>{}; // номер запроса → квитанция
  var n = 0;
  String? slow; // квитанция, которую эта касса читает долго
  Completer<void>? hold;

  setUpAll(() async {
    FieldValueRecorder.install();
    tmp = Directory.systemTemp.createTempSync('egais');
    engine = LocalEngine(baseUrl: _url, storageDir: tmp, auth: _TestAuth('ownerA'));
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
    utmServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    utmServer.listen((req) async {
      final body = await utf8.decoder.bind(req).join();
      final base = 'http://127.0.0.1:${utmServer.port}/opt/out';
      if (req.method == 'GET') {
        final id = req.uri.pathSegments.last;
        if (id == slow && hold != null) await hold!.future;
        req.response.write(id == 'out'
            ? '<A>${[for (final k in tickets.keys) '<url replyId="$k">$base/Ticket/$k</url>'].join()}</A>'
            : tickets[id]);
        await req.response.close();
        return;
      }
      sent[req.uri.pathSegments.last] = body;
      req.response.headers.contentType = ContentType('text', 'xml', charset: 'utf-8');
      req.response.write(failUtm ? '<A><error>Ключ не найден</error></A>' : '<A><url>req-${++n}</url></A>');
      await req.response.close();
    });
  });
  tearDownAll(() async {
    await utmServer.close(force: true);
    engine.dispose();
  });

  test('приёмка → торговый зал → списание по марке, без двойного списания', () async {
    final run = DateTime.now().microsecondsSinceEpoch.toString();
    String mark(String n) => (n + run).padRight(68, 'X').substring(0, 68);
    final m1 = mark('A'), m2 = mark('B');
    final regId = 'TTN-$run';
    final wb = EgaisWaybill.parse(_xml(run, [m1, m2]))!.withReg(
        EgaisRegInfo(identity: 'W$run', number: 'N$run', regId: regId, informF2ByPosition: const {'1': 'FB-9'}));
    final utm = EgaisUtmService(utmHost: '127.0.0.1', utmPort: utmServer.port, fsrarId: '030000000001');
    final actsRef = AppScope.col('settings').doc('egaisActs');

    expect(await EgaisBottles.registerWaybill(wb), 2);
    expect(await EgaisBottles.registerWaybill(wb), 2, reason: 'повтор приёмки ничего не ломает');

    // Накладная ещё не принята — в зал не переводится.
    await expectLater(EgaisBottles.transferWaybill(utm, wb), throwsA(isA<EgaisException>()));
    await actsRef.set({'acts': {regId: {'kind': 'accepted', 'number': 'N$run'}}}, SetOptions(merge: true));

    // Пока не в зале — списывать нельзя.
    final before = await EgaisBottles.lookup(m1);
    expect(before.problem, contains('торговый зал'));

    expect(await EgaisBottles.transferWaybill(utm, wb), contains('торговый зал'));
    expect(sent['TransferToShop'], contains('<tts:Quantity>2</tts:Quantity>'));
    await expectLater(EgaisBottles.transferWaybill(utm, wb), throwsA(isA<EgaisException>()), reason: 'второй раз нельзя');

    // УТМ не принял — бутылка снова свободна.
    failUtm = true;
    await expectLater(EgaisBottles.open(utm, m1, employeeName: 'Анна'), throwsA(isA<EgaisException>()));
    expect((await EgaisBottles.lookup(m1)).problem, isNull);
    failUtm = false;

    expect(await EgaisBottles.open(utm, m1, employeeName: 'Анна'), contains('Коньяк Тест'));
    final act = sent['ActWriteOffShop_v2']!;
    expect(act, contains('<MarkCode>$m1</MarkCode>'));
    expect(act, isNot(contains(m2)), reason: 'списана только отсканированная бутылка');

    await expectLater(EgaisBottles.open(utm, m1, employeeName: 'Анна'), throwsA(isA<EgaisException>()));
    expect((await EgaisBottles.lookup(m1)).problem, contains('уже списали'));
    expect((await EgaisBottles.lookup(m2)).problem, isNull, reason: 'соседняя бутылка не тронута');
    expect((await EgaisBottles.lookup(mark('Z'))).problem, contains('нет в принятых'));

    // ЕГАИС не провёл списание — причина видна, бутылку можно списать снова.
    String answer(String op) => '<x><Conclusion>Accepted</Conclusion><OperationResult><OperationResult>$op</OperationResult>'
        '<OperationComment>Марка не числится</OperationComment></OperationResult></x>';
    Future<Map<String, dynamic>> bottle(String m) async =>
        (await AppScope.col('egaisBottles').doc(EgaisBottles.idOf(m)).get(const GetOptions(source: Source.server))).data()!;
    tickets['${(await bottle(m1))['writeOffReq']}'] = answer('Rejected');
    await EgaisBottles.applyTickets(utm);
    expect((await bottle(m1))['rejected'], 'Марка не числится');
    expect((await EgaisBottles.lookup(m1)).problem, isNull);
    await EgaisBottles.open(utm, m1.toLowerCase(), employeeName: 'Анна');
    tickets['${(await bottle(m1))['writeOffReq']}'] = answer('Accepted');
    await EgaisBottles.applyTickets(utm);
    expect([(await bottle(m1))['proved'], (await bottle(m1))['rejected'], (await bottle(m1))['status']], [true, null, 'writtenOff']);

    // Перевод в зал отклонён — его можно повторить, бутылки ждут.
    Future<Map> actNow() async => ((await actsRef.get(const GetOptions(source: Source.server))).data()!['acts'] as Map)[regId] as Map;
    tickets['${(await actNow())['shopReq']}'] = answer('Rejected');
    await EgaisBottles.applyTickets(utm);
    expect([(await actNow())['shopAt'], (await actNow())['shopFailed']], [null, 'Марка не числится']);
    expect((await EgaisBottles.lookup(m2)).problem, contains('торговый зал'));
    await EgaisBottles.transferWaybill(utm, wb);
    expect((await EgaisBottles.lookup(m2)).problem, isNull);

    // Отказ читают две кассы. Одна задумалась, а бутылку тем временем
    // списывают заново — старый отказ новое списание не трогает.
    await EgaisBottles.open(utm, m2, employeeName: 'Анна');
    final first = '${(await bottle(m2))['writeOffReq']}';
    tickets[first] = answer('Rejected');
    slow = first;
    hold = Completer();
    final late1 = EgaisBottles.applyTickets(utm);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    slow = null;
    await EgaisBottles.applyTickets(utm);
    expect((await bottle(m2))['status'], isNull);
    await EgaisBottles.open(utm, m2, employeeName: 'Анна');
    final second = (await bottle(m2))['writeOffReq'];
    hold!.complete();
    await late1;
    expect([(await bottle(m2))['status'], (await bottle(m2))['writeOffReq']], ['writtenOff', second]);
  });
}
