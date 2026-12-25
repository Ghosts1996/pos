import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/data/missing_data.dart';

class _Auth implements EngineAuth {
  const _Auth();
  @override
  String get uid => 'u';
  @override
  Future<String?> token({bool force = false}) async => 't';
  @override
  Stream<String> get uidChanges => const Stream.empty();
}

/// Сервер перезапускался, и разовый запрос не прошёл: касса переспрашивает
/// сама, а «откройте экран заново» остаётся, только если данные правда другие
/// (видео владельца 26.12.2026).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  for (final changed in [false, true]) {
    test(changed ? 'на сервере другое — полоска остаётся' : 'на сервере то же — полоска уходит сама', () async {
      HttpOverrides.global = null;
      var asked = 0;
      final server = await HttpServer.bind('127.0.0.1', 0);
      server.listen((r) async {
        await utf8.decoder.bind(r).join();
        if (r.uri.path.endsWith('/db/query')) asked++;
        r.response.statusCode = asked == 1 ? 502 : 200;
        r.response.write(asked == 1
            ? 'bad gateway'
            : jsonEncode({
                'docs': [
                  if (changed) {'path': 'tenants/t/inventoryItems/a', 'exists': true, 'data': {'ware': true}, 'ver': 1}
                ]
              }));
        await r.response.close();
      });
      final engine = LocalEngine(baseUrl: 'http://127.0.0.1:${server.port}', storageDir: Directory.systemTemp.createTempSync('miss'), auth: const _Auth());
      final page = MaterialPageRoute<void>(builder: (_) => const SizedBox());
      MissingData.observer.didPush(page, null);
      addTearDown(() async {
        MissingData.observer.didPop(page, null);
        engine.dispose();
        await server.close(force: true);
      });
      final got = await LocalFirestore(engine).collection('tenants/t/inventoryItems').where('ware', isEqualTo: true).get();
      expect(got.docs, isEmpty);
      expect(MissingData.stale, isTrue, reason: 'пока не переспросили — честно предупреждаем');
      await Future<void>.delayed(const Duration(milliseconds: 2600));
      expect(asked, 2);
      expect(MissingData.stale, changed);
    });
  }
}
