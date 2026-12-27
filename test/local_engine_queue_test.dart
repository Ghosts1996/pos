// Очередь записей кассы: чек не теряется, что бы ни ответили вместо сервера —
// «слишком часто», страница входа в чужой Wi-Fi, заглушка провайдера, сбой.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';

class _Auth implements EngineAuth {
  @override
  String get uid => 'till';
  @override
  Future<String?> token({bool force = false}) async => 'test:till';
  @override
  Stream<String> get uidChanges => const Stream.empty();
}

typedef _Answer = ({int status, String body, String type});

void main() {
  late HttpServer server;
  late Directory tmp;
  late LocalEngine engine;
  final script = <_Answer>[];
  final got = <String>[]; // пути записей в принятых пачках
  var attempts = 0;

  const json = 'application/json';
  _Answer j(int status, Map<String, Object?> body) => (status: status, body: jsonEncode(body), type: json);
  const page = '<html><body>Войдите в сеть</body></html>';

  setUpAll(FieldValueRecorder.install);

  setUp(() async {
    script.clear();
    got.clear();
    attempts = 0;
    tmp = Directory.systemTemp.createTempSync('queue');
    server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((req) async {
      final body = await utf8.decoder.bind(req).join();
      final res = req.response;
      if (req.uri.path != '/db/commit') {
        res.statusCode = 503;
        res.headers.set('content-type', json);
        res.write('{"error":"стенд","code":"unavailable"}');
        return res.close();
      }
      attempts++;
      if (script.isNotEmpty) {
        final a = script.removeAt(0);
        res.statusCode = a.status;
        res.headers.set('content-type', '${a.type}; charset=utf-8');
        res.write(a.body);
        return res.close();
      }
      final writes = (jsonDecode(body) as Map)['writes'] as List;
      got.addAll([for (final w in writes) (w as Map)['path'] as String]);
      res.headers.set('content-type', json);
      res.write(jsonEncode({
        'results': [for (final w in writes) {'path': (w as Map)['path'], 'ver': DateTime.now().microsecondsSinceEpoch}]
      }));
      await res.close();
    });
    engine = LocalEngine(baseUrl: 'http://127.0.0.1:${server.port}', storageDir: tmp, auth: _Auth());
  });

  tearDown(() async {
    engine.dispose();
    await server.close(force: true);
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {}
  });

  /// Записи шлём подряд: каждая новая тут же пробует отправить всю очередь.
  Future<void> sell(LocalFirestore db, int n) async {
    for (var i = 0; i < n; i++) {
      unawaited(db.doc('tenants/a/sessions/s$i').set({'total': 100 + i}));
      await Future<void>.delayed(const Duration(milliseconds: 60));
    }
  }

  Future<void> until(bool Function() ok) async {
    // Windows: файл, который касса сейчас пишет, прочитать нельзя — ещё раз.
    bool now() {
      try {
        return ok();
      } on FileSystemException {
        return false;
      }
    }

    var done = now();
    for (var i = 0; i < 400 && !done; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      done = now();
    }
    expect(done, isTrue);
  }

  test('«слишком часто» и чужие страницы вместо сервера — чек ждёт в очереди и уходит', () async {
    await engine.load();
    final db = LocalFirestore(engine);
    script.addAll([
      j(429, {'error': 'подождите', 'code': 'too-many-requests'}),
      j(429, {'error': 'подождите', 'code': 'resource-exhausted'}),
      (status: 200, body: page, type: 'text/html'),
      (status: 403, body: page, type: 'text/html'),
      (status: 404, body: page, type: 'text/html'),
      (status: 302, body: page, type: 'text/html'),
      (status: 502, body: page, type: 'text/html'),
    ]);
    await sell(db, 9);
    await until(() => got.length == 9);
    expect(got, [for (var i = 0; i < 9; i++) 'tenants/a/sessions/s$i'], reason: 'по порядку, каждый один раз');
    expect(engine.lastRejected.value, isNull);
    // Сервер чек уже принял, а его ответ до кассы ещё идёт — ждём.
    await until(() => engine.unsent.value == 0);
  });

  test('сбой на сервере держится дольше пяти попыток — чек не выбрасывается, касса не ждёт', () async {
    await engine.load();
    final db = LocalFirestore(engine);
    script.addAll([for (var i = 0; i < 8; i++) j(500, {'error': 'сбой', 'code': 'internal'})]);
    final first = db.doc('tenants/a/sessions/first').set({'total': 1});
    await first.timeout(const Duration(seconds: 5), onTimeout: () => fail('экран кассы ждёт упавший сервер'));
    await sell(db, 10);
    await until(() => got.length == 11);
    expect(got.first, 'tenants/a/sessions/first');
    expect(engine.lastRejected.value, isNull);
    expect(attempts, greaterThanOrEqualTo(9));
  });

  test('сбой длится больше 15 минут — пачка снимается, чтобы не держать остальные', () {
    final b = PendingBatch(1, [PendingWrite('set', 'tenants/a/sessions/x', data: const {})]);
    final t0 = DateTime(2026, 12, 23, 21);
    for (var i = 0; i < 40; i++) {
      expect(b.keepTrying(t0.add(Duration(seconds: 20 * i))), isTrue);
    }
    expect(b.keepTrying(t0.add(const Duration(minutes: 16))), isFalse);
    // Касса ночь пролежала выключенной: старый счётчик не снимает пачку сразу.
    final c = PendingBatch(2, [PendingWrite('set', 'tenants/a/sessions/y', data: const {})]);
    expect(c.keepTrying(t0), isTrue);
    expect(c.keepTrying(t0.add(const Duration(hours: 9))), isTrue, reason: 'попыток ещё меньше пяти');
  });

  test('отказ по делу (нет прав) — сразу снимается и говорит кассиру', () async {
    await engine.load();
    final db = LocalFirestore(engine);
    script.add(j(403, {'error': 'нет прав', 'code': 'permission-denied'}));
    await expectLater(db.doc('tenants/a/sessions/z').set({'total': 1}), throwsA(isA<FirebaseException>()));
    expect(engine.unsent.value, 0);
  });

  test('диск медленный, питание пропало: решённая сервером правка не ложится поверх новой', () async {
    await engine.load();
    final ref = LocalFirestore(engine).doc('tenants/a/sessions/check');
    final open = ref.set({'status': 'открыт'});
    // Очередь с первой правкой — такой её файл и останется на медленном диске.
    final stale = [
      for (final b in engine.pending) {'key': b.key, 'writes': [for (final w in b.writes) w.toWire()]},
    ];
    await open;
    // Файл очереди уже переписан, а выключение питания вернёт прежний.
    final queue = File('${tmp.path}/pending.json');
    await until(() => queue.existsSync() && queue.readAsStringSync() == '[]');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await ref.set({'status': 'закрыт'});
    final log = File('${tmp.path}/cache.log');
    await until(() => log.existsSync() && log.readAsStringSync().contains('закрыт'));

    final off = Directory('${tmp.path}/off')..createSync();
    File('${tmp.path}/cache.log').copySync('${off.path}/cache.log');
    final waiting = {'key': 'ещё-не-отправлена', 'writes': [{'op': 'set', 'path': 'tenants/a/sessions/later', 'data': {'status': 'ждёт'}}]};
    File('${off.path}/pending.json').writeAsStringSync(jsonEncode([...stale, waiting]));
    final again = LocalEngine(baseUrl: 'http://127.0.0.1:9', storageDir: off, auth: _Auth());
    addTearDown(again.dispose);
    await again.load();
    final db = LocalFirestore(again);
    Future<Object?> status(String id) async =>
        (await db.doc('tenants/a/sessions/$id').get(const GetOptions(source: Source.cache))).data()?['status'];
    expect(await status('check'), 'закрыт');
    expect(await status('later'), 'ждёт', reason: 'неотправленное из очереди не пропало');
    expect(again.pending.map((b) => b.key), ['ещё-не-отправлена']);
  });

  test('файл очереди испорчен — не затирается, лежит рядом для поддержки', () async {
    File('${tmp.path}/pending.json').writeAsStringSync('[{"key":"a","writes":[{"op":"set"');
    await engine.load();
    await sell(LocalFirestore(engine), 1);
    await until(() => got.length == 1);
    final kept = tmp.listSync().whereType<File>().where((f) => f.path.contains('pending-broken-')).toList();
    expect(kept, hasLength(1));
    expect(kept.single.readAsStringSync(), contains('"writes"'));
  });
}
