// Случайная жизнь бара с ЕГАИС: накладные, переводы в зал, вскрытия с
// нескольких касс разом, отказы и обрывы УТМ, квитанции с опозданием.
// Подставной ЕГАИС ведёт свой учёт марок — в конце касса и он сходятся.
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/egais_simulation_test.dart
//   STEPS=400 SEED=7 — дольше и другая случайность
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 10))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/egais_bottles.dart';
import 'package:hookah_pos/services/egais_service.dart';

import 'support/harness_lock.dart';

class _TestAuth implements EngineAuth {
  @override
  String get uid => 'ownerA';
  @override
  Future<String?> token({bool force = false}) async => 'test:ownerA';
  @override
  Stream<String> get uidChanges => const Stream.empty();
}

final _url = Platform.environment['LOCAL_DB_URL'] ?? '';
final _steps = int.parse(Platform.environment['STEPS'] ?? '120');
final _seed = int.parse(Platform.environment['SEED'] ?? '1');

/// ЕГАИС с УТМ: принимает документы, проводит их позже и отвечает квитанцией.
class _Egais {
  _Egais(this.rnd);
  final Random rnd;
  late HttpServer server;
  final tickets = <String, String>{};
  final queue = <({String id, String doc, String xml})>[];

  /// Сколько бутылок по справке Б лежит на складе и сколько в зале.
  final stock = <String, int>{}, shop = <String, int>{};
  final f2OfMark = <String, String>{};
  final gone = <String>{}; // списанные марки
  final acts = <String, int>{}; // марка → сколько раз прислали акт
  final overdrawn = <String>[]; // списали то, чего в зале нет
  var calls = 0, n = 0;

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final body = await utf8.decoder.bind(req).join();
      final res = req.response;
      if (req.method == 'GET') {
        final id = req.uri.pathSegments.last;
        final base = 'http://127.0.0.1:${server.port}/opt/out';
        res.write(id == 'out'
            ? '<A>${[for (final k in tickets.keys) '<url replyId="$k">$base/Ticket/$k</url>'].join()}</A>'
            : tickets[id] ?? '');
        return res.close();
      }
      calls++;
      final doc = req.uri.pathSegments.last;
      // Иногда УТМ отвечает ошибкой сразу: документ не принят.
      if (rnd.nextInt(8) == 0) {
        res.write('<A><error>Ключ не найден</error></A>');
        return res.close();
      }
      final id = 'req-${++n}';
      queue.add((id: id, doc: doc, xml: body));
      if (doc == 'ActWriteOffShop_v2') {
        for (final m in RegExp('<MarkCode>([^<]+)</MarkCode>').allMatches(body)) {
          acts[m[1]!] = (acts[m[1]!] ?? 0) + 1;
        }
      }
      res.write('<A><url>$id</url></A>');
      return res.close();
    });
  }

  static String _ticket(bool ok) => '<x><Conclusion>Accepted</Conclusion><OperationResult><OperationResult>'
      '${ok ? 'Accepted' : 'Rejected'}</OperationResult><OperationComment>${ok ? '' : 'Отказ учёта'}</OperationComment></OperationResult></x>';

  /// Провести часть документов. Отказ — случайный или по делу.
  void work({bool all = false}) {
    while (queue.isNotEmpty && (all || rnd.nextInt(3) > 0)) {
      final q = queue.removeAt(0);
      final whim = !all && rnd.nextInt(6) == 0;
      var ok = !whim;
      if (q.doc == 'TransferToShop') {
        final f2 = RegExp('<[a-z]+:F2RegId>([^<]+)<').firstMatch(q.xml)![1]!;
        final qty = num.parse(RegExp('<tts:Quantity>([^<]+)<').firstMatch(q.xml)![1]!).toInt();
        if (ok && (stock[f2] ?? 0) < qty) ok = false;
        if (ok) {
          stock[f2] = stock[f2]! - qty;
          shop[f2] = (shop[f2] ?? 0) + qty;
        }
      } else {
        final mark = RegExp('<MarkCode>([^<]+)</MarkCode>').firstMatch(q.xml)![1]!;
        final f2 = f2OfMark[mark]!;
        if (ok && gone.contains(mark)) ok = false;
        // Перевод ещё не проведён или отклонён — в зале бутылки нет.
        if (ok && (shop[f2] ?? 0) < 1) ok = false;
        if (ok) {
          shop[f2] = shop[f2]! - 1;
          gone.add(mark);
        }
      }
      tickets[q.id] = _ticket(ok);
    }
  }
}

String _xml(String id, List<String> marks) => '''<ns:Documents xmlns:ns="x" xmlns:wb="y" xmlns:pref="p" xmlns:oref="o" xmlns:ce="c">
<ns:Document><ns:WayBill_v4><wb:Identity>W$id</wb:Identity>
<wb:Header><wb:NUMBER>N$id</wb:NUMBER><wb:Date>2026-12-19</wb:Date></wb:Header><wb:Content>
<wb:Position><wb:Identity>1</wb:Identity><wb:Product><pref:FullName>Джин Тест</pref:FullName><pref:AlcCode>0300000000009</pref:AlcCode>
<pref:Capacity>0.5</pref:Capacity><pref:AlcVolume>40</pref:AlcVolume><pref:ProductVCode>229</pref:ProductVCode>
<pref:Producer><oref:UL><oref:ClientRegId>010000000009</oref:ClientRegId><oref:FullName>Завод</oref:FullName></oref:UL></pref:Producer></wb:Product>
<wb:Quantity>${marks.length}</wb:Quantity><wb:InformF2><ce:MarkInfo><ce:boxpos><ce:amclist>
${marks.map((m) => '<ce:amc>$m</ce:amc>').join()}</ce:amclist></ce:boxpos></ce:MarkInfo></wb:InformF2></wb:Position>
</wb:Content></ns:WayBill_v4></ns:Document></ns:Documents>''';

void main() {
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;
  final rnd = Random(_seed);
  final egais = _Egais(rnd);

  setUpAll(() async {
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('egsim'), auth: _TestAuth());
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
    await egais.start();
  });
  tearDownAll(() async {
    await egais.server.close(force: true);
    engine.dispose();
  });

  test('$_steps случайных шагов: ни одной бутылки дважды, учёт кассы = учёт ЕГАИС', () async {
    final run = DateTime.now().microsecondsSinceEpoch.toString();
    final utm = EgaisUtmService(utmHost: '127.0.0.1', utmPort: egais.server.port, fsrarId: '030000000001');
    final actsRef = AppScope.col('settings').doc('egaisActs');
    final bills = <EgaisWaybill>[];
    final marks = <String>[];
    var opened = 0, refused = 0;

    Future<bool> quiet(Future<void> Function() job) async {
      try {
        await job();
        return true;
      } on EgaisException {
        return false;
      }
    }

    Future<Map<String, dynamic>> bottle(String m) async =>
        (await AppScope.col('egaisBottles').doc(EgaisBottles.idOf(m)).get(const GetOptions(source: Source.server))).data()!;
    Future<Map> acts() async => (await actsRef.get(const GetOptions(source: Source.server))).data()!['acts'] as Map;

    for (var i = 0; i < _steps; i++) {
      final dice = bills.isEmpty ? 0 : rnd.nextInt(12);
      if (dice == 0) {
        final id = '$run${bills.length}', f2 = 'FB-$id';
        final here = [for (var k = 0; k < 2 + rnd.nextInt(4); k++) 'M${marks.length + k}Q$id'.padRight(68, 'X').substring(0, 68)];
        final wb = EgaisWaybill.parse(_xml(id, here))!
            .withReg(EgaisRegInfo(identity: 'W$id', number: 'N$id', regId: 'TTN-$id', informF2ByPosition: {'1': f2}));
        await EgaisBottles.registerWaybill(wb);
        await actsRef.set({'acts': {wb.regId: {'kind': 'accepted', 'number': 'N$id'}}}, SetOptions(merge: true));
        egais.stock[f2] = here.length;
        for (final m in here) {
          egais.f2OfMark[m] = f2;
        }
        marks.addAll(here);
        bills.add(wb);
      } else if (dice < 4) {
        // Перевод в зал — иногда жмут на двух кассах сразу.
        final wb = bills[rnd.nextInt(bills.length)];
        await Future.wait([for (var k = 0; k <= rnd.nextInt(2); k++) quiet(() => EgaisBottles.transferWaybill(utm, wb))]);
      } else if (dice < 9) {
        final m = marks[rnd.nextInt(marks.length)];
        final got = await Future.wait(
            [for (var k = 0; k <= rnd.nextInt(3); k++) quiet(() => EgaisBottles.open(utm, m, employeeName: 'Касса $k'))]);
        expect(got.where((x) => x).length, lessThanOrEqualTo(1), reason: 'одну бутылку вскрыли дважды');
        got.contains(true) ? opened++ : refused++;
      } else {
        egais.work();
        // Квитанции читают все кассы разом, а бармен в это время сканирует.
        await Future.wait([
          for (var k = 0; k <= rnd.nextInt(3); k++) EgaisBottles.applyTickets(utm),
          if (rnd.nextBool()) quiet(() => EgaisBottles.open(utm, marks[rnd.nextInt(marks.length)], employeeName: 'Бар')),
        ]);
      }
    }
    egais.work(all: true);
    for (var k = 0; k < 3; k++) {
      await EgaisBottles.applyTickets(utm);
    }

    // Марка у кассы списана ровно тогда, когда её списал ЕГАИС.
    for (final m in marks) {
      final b = await bottle(m);
      expect(b['status'] == 'writtenOff', egais.gone.contains(m), reason: '$m: касса ${b['status']}, ЕГАИС ${egais.gone.contains(m)}; $b');
      if (egais.gone.contains(m)) expect(b['proved'], true);
      expect(b['status'], isNot('opening'));
    }
    // Накладная у кассы в зале — и в ЕГАИС тоже, ровно один раз.
    final a = await acts();
    for (final wb in bills) {
      final f2 = 'FB-${wb.regId.substring(4)}';
      final there = (egais.shop[f2] ?? 0) + marks.where((m) => egais.f2OfMark[m] == f2 && egais.gone.contains(m)).length;
      final all = marks.where((m) => egais.f2OfMark[m] == f2).length;
      expect((a[wb.regId] as Map)['shopAt'] != null, there == all, reason: '${a[wb.regId]} в зале $there из $all');
      expect(there, anyOf(0, all));
    }
    // ignore: avoid_print
    print('накладных ${bills.length}, бутылок ${marks.length}, списано ${egais.gone.length}, '
        'вскрытий $opened, отказов $refused, документов в УТМ ${egais.calls}');
    expect(egais.gone, isNotEmpty);
  });
}
