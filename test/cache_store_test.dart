import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/cache_store.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';

// Память кассы на диске: изменения дописываются в журнал, а не переписывают
// весь файл; обрыв питания, прерванное слияние и переход с прежнего файла
// ничего не теряют.

class _OfflineAuth implements EngineAuth {
  @override
  String get uid => 'dev1';
  @override
  Future<String?> token({bool force = false}) async => 'test:dev1';
  @override
  Stream<String> get uidChanges => const Stream.empty();
}

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('cache'));
  tearDown(() => dir.deleteSync(recursive: true));

  String at(String n) => '${dir.path}/$n';
  bool has(String n) => File(at(n)).existsSync();
  String l(String p, Map<String, Object?>? d, int ver) => CacheStore.line(p, (p, d, ver, 1));
  Future<Map<String, (Object?, int)>> read([CacheStore? s]) async =>
      {for (final (p, d, v, _) in await (s ?? CacheStore(dir)).load()) p: (d?['n'], v)};

  test('последняя запись главная, забытое не возвращается', () async {
    final s = CacheStore(dir);
    expect(await s.load(), isEmpty, reason: 'первый запуск');
    await s.append([l('t/1/tables/a', {'n': 1}, 1), l('t/1/tables/b', {'n': 1}, 1), l('t/1/tables/в "кавычках" \\', {'n': 'ё'}, 3)]);
    await s.append([l('t/1/tables/a', {'n': 2}, 2), l('t/1/tables/gone', null, 7)]);
    await s.append([CacheStore.line('t/1/tables/b', null)]);
    expect(await read(), {
      't/1/tables/в "кавычках" \\': ('ё', 3),
      't/1/tables/a': (2, 2),
      't/1/tables/gone': (null, 7), // «такого документа нет» — тоже знание
    });
  });

  test('питание выключили посреди записи: пропала только оборванная строка', () async {
    await CacheStore(dir).append([l('t/a', {'n': 1}, 1), l('t/b', {'n': 1}, 1)]);
    final torn = l('t/a', {'n': 2, 'list': [1, 2]}, 2);
    // Обрывок заканчивается на «]» — похож на целую строку.
    File(at('cache.log')).writeAsStringSync(torn.substring(0, torn.indexOf(']') + 1), mode: FileMode.append);
    final s = CacheStore(dir);
    expect(await read(s), {'t/a': (1, 1), 't/b': (1, 1)});
    await s.append([l('t/b', {'n': 5}, 5)]);
    expect(await read(), {'t/a': (1, 1), 't/b': (5, 5)}, reason: 'новая строка не склеилась с обрывком');
    File(at('cache.log')).writeAsBytesSync(List.filled(4096, 0), mode: FileMode.append);
    expect((await read())['t/b'], (5, 5), reason: 'нули в хвосте после сбоя диска');
  });

  test('журнал вырос — сливается с основой; прерванное слияние повторяется', () async {
    final s = CacheStore(dir, minLogBytes: 2000);
    for (var k = 0; k < 40; k++) {
      await s.append([l('t/${k % 10}', {'n': k, 'text': 'x' * 60}, k)]);
    }
    await s.append([CacheStore.line('t/9', null)]);
    final want = {for (var i = 0; i < 9; i++) 't/$i': (30 + i, 30 + i)};
    expect(await read(), want);
    expect(s.mergeDue, isTrue);
    final log = File(at('cache.log')).readAsBytesSync();
    await s.mergeIfDue();
    expect([has('cache.base'), has('cache.log'), has('cache.log.1')], [true, false, false]);
    expect(File(at('cache.base')).lengthSync(), lessThan(log.length ~/ 3), reason: 'осталось по строке на документ');
    expect(await read(), want);
    // Новые изменения — в новый журнал, поверх основы.
    await s.append([l('t/0', {'n': 'новый'}, 99), CacheStore.line('t/1', null)]);
    final after = {...want, 't/0': ('новый', 99)}..remove('t/1');
    expect(await read(), after);
    // Выключили между «основа готова» и «старый журнал удалён».
    File(at('cache.log.1')).writeAsBytesSync(log);
    expect(await read(), after);
    final again = CacheStore(dir, minLogBytes: 10);
    await again.load();
    await again.mergeIfDue();
    expect([has('cache.log'), has('cache.log.1')], [true, false], reason: 'сначала закончили старое слияние');
    expect(await read(), after);
    expect(again.mergeDue, isFalse, reason: 'маленький журнал большую основу переписывать не заставляет');
    await again.append([for (var k = 0; k < 10; k++) l('t/8', {'n': k, 'text': 'x' * 60}, 100 + k)]);
    await again.mergeIfDue();
    expect(has('cache.log'), isFalse);
    expect(await read(), {...after, 't/8': (9, 109)});
  });

  test('пока журнал сливается, касса пишет дальше', () async {
    final s = CacheStore(dir, minLogBytes: 1000);
    await s.append([for (var k = 0; k < 2000; k++) l('t/$k', {'n': 0, 'text': 'x' * 200}, 1)]);
    final merging = s.mergeIfDue();
    for (var k = 0; k < 50; k++) {
      await s.append([l('t/$k', {'n': 'во время'}, 2)]);
    }
    await merging;
    final got = await read();
    expect(got.length, 2000);
    expect([for (var k = 0; k < 50; k++) got['t/$k']], everyElement(('во время', 2)));
    expect(got['t/1999'], (0, 1));
  });

  test('память прежней версии переезжает и больше не читается', () async {
    File(at('cache.json')).writeAsStringSync(jsonEncode({
      'v': 1,
      'docs': {'t/a': [{'n': 'старый'}, 4, 100], 't/b': [{'n': 'b'}, 2, 100], 't/none': [null, 3, 100]},
    }));
    expect(await read(), {'t/a': ('старый', 4), 't/b': ('b', 2), 't/none': (null, 3)});
    expect([has('cache.json'), has('cache.base')], [false, true]);
    await CacheStore(dir).append([l('t/a', {'n': 'новый'}, 5)]);
    // Касса ненадолго вернулась на прежнюю версию: берём то, что новее.
    File(at('cache.json')).writeAsStringSync(jsonEncode({'v': 1, 'docs': {'t/a': [{'n': 'старый'}, 4, 100], 't/b': [{'n': 'b2'}, 6, 100]}}));
    expect(await read(), {'t/a': ('новый', 5), 't/b': ('b2', 6), 't/none': (null, 3)});
    expect(await read(), {'t/a': ('новый', 5), 't/b': ('b2', 6), 't/none': (null, 3)});
    File(at('cache.json')).writeAsStringSync('{обрыв');
    expect((await read()).length, 3, reason: 'битый прежний файл не мешает');
    expect(has('cache.json'), isFalse);
  });

  test('одно изменение при памяти в 20 тысяч документов не занимает экран', () async {
    File(at('cache.base')).writeAsStringSync([
      for (var i = 0; i < 20000; i++)
        l('tenants/t1/inventoryMovements/m$i', {'n': i, 'itemName': 'Молоко 3,2 %', 'delta': -0.25, 'sessionId': 's$i', 'text': 'x' * 200}, 1),
    ].join('\n'));
    final before = File(at('cache.base')).lengthSync();
    final engine = LocalEngine(baseUrl: 'http://127.0.0.1:9', storageDir: dir, auth: _OfflineAuth());
    await engine.load();
    expect(engine.docs.length, 20000);
    expect(has('cache.log'), isFalse, reason: 'прочитанное с диска обратно не пишем');
    FieldValueRecorder.install();
    final db = LocalFirestore(engine);
    unawaited(db.doc('tenants/t1/inventoryMovements/m5').update({'n': -1}));
    await engine.flushToDisk();
    // Самая длинная пауза потока экрана, пока память сохраняется.
    var worst = 0;
    var last = DateTime.now().microsecondsSinceEpoch;
    final beat = Timer.periodic(const Duration(milliseconds: 1), (_) {
      final now = DateTime.now().microsecondsSinceEpoch;
      if (now - last > worst) worst = now - last;
      last = now;
    });
    engine.debugTouch(['tenants/t1/inventoryMovements/m5']);
    await engine.flushToDisk();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    beat.cancel();
    // ignore: avoid_print
    print('память ${(before / 1048576).toStringAsFixed(1)} МБ, изменение одного документа: журнал ${File(at('cache.log')).lengthSync()} Б, пауза ${(worst / 1000).toStringAsFixed(1)} мс');
    expect(File(at('cache.base')).lengthSync(), before, reason: 'весь файл не переписан');
    expect(File(at('cache.log')).lengthSync(), lessThan(2000));
    expect(worst, lessThan(60000));
    engine.dispose();
  });
}
