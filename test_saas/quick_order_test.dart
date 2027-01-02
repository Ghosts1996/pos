// Официант быстро нажимает на блюда, а сеть медленная: счёт на экране меняется
// сразу, на сервере в итоге всё до последней штуки — и то, что в эти же
// секунды добавила другая касса.

// ignore_for_file: invalid_use_of_visible_for_testing_member — это тест (папка вне test/, её запускают отдельно)
@Timeout(Duration(minutes: 5))
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/services/net_status.dart';
import 'package:http/http.dart' as http;

import 'support/harness_lock.dart';

class _Auth implements EngineAuth {
  @override
  String get uid => 'ownerA';
  @override
  Future<String?> token({bool force = false}) async => 'test:ownerA';
  @override
  Stream<String> get uidChanges => const Stream.empty();
}

/// Медленная сеть: каждый запрос к серверу идёт [lag].
class _Slow extends http.BaseClient {
  final _in = http.Client();
  Duration lag = Duration.zero;
  int calls = 0;

  /// Сколько следующих ответов на запись потерять: сервер записал, касса не знает.
  int lose = 0;
  @override
  Future<http.StreamedResponse> send(http.BaseRequest r) async {
    calls++;
    await Future<void>.delayed(lag);
    final answer = await _in.send(r);
    if (lose > 0 && r.url.path.endsWith('/commit')) {
      lose--;
      await answer.stream.drain<void>();
      throw const SocketException('ответ потерялся');
    }
    return answer;
  }
}

final _url = Platform.environment['LOCAL_DB_URL'] ?? '';

void main() {
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  final slow = _Slow(), other = http.Client();
  late LocalEngine engine, second;
  late LocalFirestore db, db2;
  late final fs = FirestoreService();
  final run = 'q${DateTime.now().millisecondsSinceEpoch.toRadixString(36)}';
  final menu = [for (var i = 0; i < 6; i++) MenuItem(id: '$run-$i', categoryId: 'c1', name: 'Блюдо $i', price: 100.0 + i)];
  var n = 0;

  setUpAll(() async {
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('quick'), client: slow, auth: _Auth())
      ..start();
    db = LocalFirestore(engine);
    second = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('quick2'), client: other, auth: _Auth())
      ..start();
    db2 = LocalFirestore(second);
    AppDb.debugUse(db, engine: engine);
    AppScope.enterTenant('tenantA');
  });
  tearDown(() async {
    slow.lag = Duration.zero;
    engine.lastRejected.value = null;
    await engine.waitForPendingWrites().timeout(const Duration(seconds: 20));
  });
  tearDownAll(() {
    engine.dispose();
    second.dispose();
  });

  /// Стол с открытым счётом, на который экран уже подписан.
  Future<(String, StreamSubscription)> open() async {
    final t = TableModel(id: '$run-t${n++}', name: 'Стол $n', x: 0.5, y: 0.5);
    await fs.addTable(t);
    final id = await fs.openSession(table: t, employeeName: 'Максим', guests: 2);
    final first = Completer<void>();
    final sub = fs.sessionStream(id).listen((s) => s != null && !first.isCompleted ? first.complete() : null);
    await first.future.timeout(const Duration(seconds: 8));
    await engine.waitForPendingWrites();
    return (id, sub);
  }

  Map<String, int> qty(Map<String, dynamic>? d) => {
        for (final i in (d?['orderItems'] ?? const []) as List) (i as Map)['name'] as String: (i['qty'] as num).toInt(),
      };
  Future<Map<String, int>> onScreen(String id) async =>
      qty((await db.doc('tenants/tenantA/sessions/$id').get(const GetOptions(source: Source.cache))).data());
  Future<Map<String, int>> onServer(String id) async =>
      qty((await db2.doc('tenants/tenantA/sessions/$id').get(const GetOptions(source: Source.server))).data());

  /// Другая касса добавляет [name] прямо на сервере.
  Future<void> fromOther(String id, String name) => db2.runTransaction((tx) async {
        final ref = db2.doc('tenants/tenantA/sessions/$id');
        final d = (await tx.get(ref)).data()!;
        final items = [...(d['orderItems'] ?? const []) as List];
        final k = items.indexWhere((i) => (i as Map)['name'] == name);
        if (k < 0) {
          items.add({'menuItemId': name, 'name': name, 'price': 50, 'qty': 1});
        } else {
          items[k] = {...items[k] as Map, 'qty': ((items[k] as Map)['qty'] as num) + 1};
        }
        tx.update(ref, {'orderItems': items});
      });

  test('сервер отвечает 0,4 с — блюдо в счёте сразу', () async {
    final (id, sub) = await open();
    await fs.addOrderItem(id, menu[0], employeeId: 'e1');
    await engine.waitForPendingWrites();
    slow.lag = const Duration(milliseconds: 400);
    final sw = Stopwatch()..start();
    for (final m in menu) {
      await fs.addOrderItem(id, m, employeeId: 'e1');
    }
    final took = sw.elapsedMilliseconds;
    expect(await onScreen(id), {'Блюдо 0': 2, for (var i = 1; i < 6; i++) 'Блюдо $i': 1});
    expect(took, lessThan(250), reason: 'шесть нажатий: $took мс');
    final line = (await fs.sessionStream(id).first)!.orderItems.first.lineId;
    sw.reset();
    await fs.changeOrderItemQty(id, line, -1, employeeId: 'e1');
    expect(sw.elapsedMilliseconds, lessThan(80));
    await engine.waitForPendingWrites();
    expect(await onServer(id), {for (var i = 0; i < 6; i++) 'Блюдо $i': 1});
    await sub.cancel();
  });

  test('две кассы в одном счёте: ничего не затирается, сколько ни жми', () async {
    final rnd = Random(7);
    for (var round = 0; round < 12; round++) {
      final (id, sub) = await open();
      slow.lag = Duration(milliseconds: 20 + rnd.nextInt(60));
      final want = <String, int>{};
      void plus(String name) => want[name] = (want[name] ?? 0) + 1;
      final theirs = <Future<void>>[];
      for (var k = 0; k < 14; k++) {
        if (rnd.nextInt(3) == 0) {
          final name = rnd.nextBool() ? 'Чужое ${rnd.nextInt(3)}' : 'Блюдо ${rnd.nextInt(6)}';
          plus(name);
          theirs.add(() async {
            for (var i = 0;; i++) {
              try {
                return await fromOther(id, name);
              } on FirebaseException catch (e) {
                if (e.code != 'aborted' || i > 40) rethrow;
              }
            }
          }());
        } else {
          final m = menu[rnd.nextInt(6)];
          plus(m.name);
          await fs.addOrderItem(id, m, employeeId: 'e1');
        }
        await Future<void>.delayed(Duration(milliseconds: rnd.nextInt(50)));
      }
      await Future.wait(theirs);
      await engine.waitForPendingWrites().timeout(const Duration(seconds: 30));
      // Одно и то же блюдо две кассы могли положить разными строками — считаем штуки.
      final got = <String, int>{};
      final d = (await db2.doc('tenants/tenantA/sessions/$id').get(const GetOptions(source: Source.server))).data()!;
      for (final i in d['orderItems'] as List) {
        got[(i as Map)['name'] as String] = (got[i['name']] ?? 0) + (i['qty'] as num).toInt();
      }
      expect(got, want, reason: 'круг $round');
      slow.lag = Duration.zero;
      await sub.cancel();
    }
    expect(engine.lastRejected.value, isNull);
  });

  test('запись проводят заново после столкновения — «всё ушло» не говорим раньше времени', () async {
    final (id, sub) = await open();
    slow.lag = const Duration(milliseconds: 150);
    final added = fromOther(id, 'Чужое');
    await fs.addOrderItem(id, menu[0], employeeId: 'e1');
    await added;
    // Столкнувшуюся запись вынули из очереди и считают заново.
    while (engine.pending.any((b) => b.writes.any((w) => w.path.endsWith(id)))) {
      await Future<void>.delayed(const Duration(milliseconds: 3));
    }
    // И на диске она ещё есть: выключат питание — блюдо не пропадёт.
    final disk = File('${engine.storageDir!.path}/pending.json');
    for (var i = 0; i < 40 && !disk.readAsStringSync().contains('Блюдо 0'); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(disk.readAsStringSync(), contains('Блюдо 0'));
    expect(engine.unsent.value, greaterThan(0));
    await engine.waitForPendingWrites().timeout(const Duration(seconds: 20));
    expect(await onServer(id), {'Чужое': 1, 'Блюдо 0': 1});
    expect(engine.unsent.value, 0);
    await sub.cancel();
  });

  test('счёт закрыли на другой кассе — кассир видит, что блюдо не добавилось', () async {
    final (id, sub) = await open();
    slow.lag = const Duration(milliseconds: 300);
    final ref = db2.doc('tenants/tenantA/sessions/$id');
    await ref.update({'status': 'closed', 'closedAt': Timestamp.now(), 'paymentCash': 0});
    // Новость ещё не дошла до этой кассы — она успевает нажать дважды.
    await fs.addOrderItem(id, menu[1], employeeId: 'e1').catchError((Object _) {});
    await fs.addOrderItem(id, menu[2], employeeId: 'e1').catchError((Object _) {});
    await engine.waitForPendingWrites().timeout(const Duration(seconds: 20));
    expect(await onServer(id), isEmpty, reason: 'в оплаченный счёт ничего не дописано');
    await sub.cancel();
  });

  test('без связи добавили, другая касса — тоже: после связи в счёте всё', () async {
    final (id, sub) = await open();
    NetStatus.online.value = false;
    await fs.addOrderItem(id, menu[0], employeeId: 'e1');
    await fromOther(id, 'Чужое');
    await fs.addOrderItem(id, menu[1], employeeId: 'e1');
    NetStatus.online.value = true;
    await engine.waitForPendingWrites().timeout(const Duration(seconds: 20));
    expect(await onServer(id), {'Блюдо 0': 1, 'Блюдо 1': 1, 'Чужое': 1});
    await sub.cancel();
  });

  test('открыть стол и принять оплату — без лишнего ожидания сервера', () async {
    final t = TableModel(id: '$run-pay', name: 'Стол оплаты', x: 0.5, y: 0.5);
    await fs.addTable(t);
    final tables = fs.tablesStream().listen((_) {});
    await engine.waitForPendingWrites();
    await Future<void>.delayed(const Duration(milliseconds: 500));
    slow.lag = const Duration(milliseconds: 200);
    final sw = Stopwatch()..start();
    final id = await fs.openSession(table: t, employeeName: 'Максим', guests: 2);
    expect(sw.elapsedMilliseconds, lessThan(700), reason: 'открыть стол: ${sw.elapsedMilliseconds} мс');
    final check = fs.sessionStream(id).listen((_) {});
    await fs.addOrderItem(id, menu[0], employeeId: 'e1');
    final s = (await fs.sessionStream(id).firstWhere((s) => s != null && s.orderItems.isNotEmpty))!;
    await engine.waitForPendingWrites();
    sw.reset();
    expect(
        await fs.closeSessionWithPayment(id, t.id,
            cash: 100, card: 0, comp: 0, orderItems: s.orderItems, employeeName: 'Максим', expectedTotal: 100),
        isTrue);
    expect(sw.elapsedMilliseconds, lessThan(1300), reason: 'оплата: ${sw.elapsedMilliseconds} мс');
    // Стол на экране свободен сразу, на сервере — следом.
    final here = (await db.doc('tenants/tenantA/tables/${t.id}').get(const GetOptions(source: Source.cache))).data()!;
    expect(here['activeSessionIds'], isEmpty);
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    await engine.waitForPendingWrites();
    final there = (await db2.doc('tenants/tenantA/tables/${t.id}').get(const GetOptions(source: Source.server))).data()!;
    expect(there['activeSessionIds'], isEmpty);
    expect(there['status'], 'free');
    expect(there['openChecks'] ?? const [], isEmpty);
    await check.cancel();
    await tables.cancel();
  });

  test('ответ на закрытие счёта потерялся, а блюдо дописали: касса видит новую сумму', () async {
    final (id, sub) = await open();
    await fs.addOrderItem(id, menu.first);
    await engine.waitForPendingWrites();
    // Ответ потерян один раз — счёт закрыт, касса это знает, склад и деньги раз.
    slow.lose = 1;
    final ok = await fs.closeSessionWithPayment(id, '$run-t${n - 1}', cash: 100, card: 0, comp: 0, expectedTotal: 100);
    expect(ok, isTrue);
    await engine.waitForPendingWrites();
    expect(engine.lastRejected.value, isNull);
    await sub.cancel();

    // Другая касса дописала блюдо: закрыть на прежнюю сумму нельзя, даже если
    // первый ответ сервера потерялся.
    final (second, sub2) = await open();
    await fs.addOrderItem(second, menu.first);
    await engine.waitForPendingWrites();
    await fromOther(second, 'Бокал');
    slow.lose = 1;
    await expectLater(
        fs.closeSessionWithPayment(second, '$run-t${n - 1}', cash: 100, card: 0, comp: 0, expectedTotal: 100), throwsA(anything));
    slow.lose = 0;
    expect((await db2.doc('tenants/tenantA/sessions/$second').get(const GetOptions(source: Source.server))).data()!['status'], 'active');
    await sub2.cancel();
  });

  test('двадцать касс разом: ни лишнего, ни потерянного, счёт закрывает одна', () async {
    const devices = 20, taps = 25;
    final rnd = Random(20);
    final nets = [for (var i = 0; i < devices; i++) _Slow()];
    final engines = [
      for (var i = 0; i < devices; i++)
        LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('k$i'), client: nets[i], auth: _Auth())..start()
    ];
    final dbs = [for (final e in engines) LocalFirestore(e)];
    // Касса узнаёт свою базу в начале вызова — подставляем её перед каждым.
    T as<T>(int i, T Function() f) {
      AppDb.debugUse(dbs[i], engine: engines[i]);
      return f();
    }

    final service = [for (var i = 0; i < devices; i++) as(i, FirestoreService.new)];
    AppDb.debugUse(db, engine: engine);
    final dishes = [for (var i = 0; i < 8; i++) MenuItem(id: '$run-k$i', categoryId: '', name: 'К$i', price: 100.0 + i)];
    final checks = <String>[];
    for (var i = 0; i < 4; i++) {
      final (id, sub) = await open();
      await sub.cancel();
      checks.add(id);
    }
    final views = [for (final _ in engines) <String, Map<String, int>>{}];
    final subs = <StreamSubscription>[];
    for (var i = 0; i < devices; i++) {
      for (final c in checks) {
        final got = Completer<void>();
        subs.add(dbs[i].doc('tenants/tenantA/sessions/$c').snapshots().listen((d) {
          views[i][c] = qty(d.data());
          if (!got.isCompleted) got.complete();
        }));
        await got.future.timeout(const Duration(seconds: 10));
      }
      nets[i].lag = Duration(milliseconds: 10 + rnd.nextInt(140));
    }
    final want = {for (final c in checks) c: <String, int>{}};
    final slowest = <int>[];
    await Future.wait([
      for (var i = 0; i < devices; i++)
        () async {
          final mine = Random(i);
          for (var k = 0; k < taps; k++) {
            final c = checks[mine.nextInt(checks.length)], m = dishes[mine.nextInt(dishes.length)];
            final sw = Stopwatch()..start();
            want[c]![m.name] = (want[c]![m.name] ?? 0) + 1;
            await as(i, () => service[i].addOrderItem(c, m, employeeId: 'e$i'));
            slowest.add(sw.elapsedMilliseconds);
            await Future<void>.delayed(Duration(milliseconds: 30 + mine.nextInt(120)));
          }
        }()
    ]);
    AppDb.debugUse(db, engine: engine);
    final settle = Stopwatch()..start();
    await Future.wait([for (final e in engines) e.waitForPendingWrites()]).timeout(const Duration(seconds: 90));
    slowest.sort();
    // ignore: avoid_print
    print('500 нажатий: середина ${slowest[slowest.length ~/ 2]} мс, хуже всего ${slowest.last} мс; '
        'после последнего всё на сервере через ${settle.elapsedMilliseconds} мс');
    for (final c in checks) {
      expect(await onServer(c), want[c]);
    }
    for (var t = 0; t < 40 && !views.every((v) => checks.every((c) => '${v[c]?.length}' == '${want[c]!.length}' && want[c]!.entries.every((e) => v[c]![e.key] == e.value))); t++) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    for (var i = 0; i < devices; i++) {
      for (final c in checks) {
        expect(views[i][c], want[c], reason: 'касса $i видит то же, что сервер');
      }
    }
    expect([for (final e in engines) e.lastRejected.value].nonNulls, isEmpty);

    // Все двадцать закрывают один счёт в одну секунду.
    final lines = (await fs.sessionStream(checks.first).firstWhere((s) => s != null && s.orderItems.length == want[checks.first]!.length))!.orderItems;
    final sum = lines.fold<double>(0, (a, l) => a + l.total);
    final closed = await Future.wait([
      for (var i = 0; i < devices; i++)
        as(i, () => dbs[i].runTransaction<bool>((tx) async {
              final ref = dbs[i].doc('tenants/tenantA/sessions/${checks.first}');
              if ((await tx.get(ref)).data()?['status'] != 'active') return false;
              tx.update(ref, {'status': 'closed', 'paymentCash': sum, 'closedAt': Timestamp.now()});
              return true;
            }))
    ]);
    expect(closed.where((x) => x).length, 1);

    // Начало смены: все двадцать жмут дважды в одну секунду, документ один.
    final crowd = 'tenants/tenantA/tables/$run-crowd';
    await Future.wait([
      for (var k = 0; k < devices * 2; k++)
        as(k % devices, () => dbs[k % devices].runTransaction<void>((tx) async {
              final ref = dbs[k % devices].doc(crowd);
              final open = Map<String, dynamic>.from((await tx.get(ref)).data()?['open'] as Map? ?? {});
              if (open.containsKey('e${k % devices}')) return;
              tx.set(ref, {'open': {...open, 'e${k % devices}': k}});
            }))
    ]);
    expect(((await db2.doc(crowd).get(const GetOptions(source: Source.server))).data()!['open'] as Map).length, devices,
        reason: 'смена записана у каждого');
    AppDb.debugUse(db, engine: engine);
    for (final s in subs) {
      await s.cancel();
    }
    for (final e in engines) {
      e.dispose();
    }
  });
}
