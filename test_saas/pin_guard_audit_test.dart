// Подбор PIN на кассе (SaaS): с пятой ошибки подряд — запись в журнал
// действий, по ней владельцу приходит сигнал. Четыре ошибки — просто опечатки.
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/pin_guard_audit_test.dart
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 10))
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/pin_guard.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/harness_lock.dart';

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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);

  test('пятая ошибка подряд — запись «подбор PIN-кода», четыре — нет', () async {
    SharedPreferences.setMockInitialValues({});
    final engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('pga'), auth: _TestAuth('ownerA'));
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
    final where = 'проверка ${DateTime.now().microsecondsSinceEpoch}';
    Future<List<int>> fails() async => [
          for (final d in (await AppScope.col('auditLog').where('action', isEqualTo: 'pin_bruteforce').get()).docs)
            if ((d.data()['details'] as Map)['where'] == where) (d.data()['details'] as Map)['fails'] as int,
        ];
    final g = PinGuard.instance..resetForTest();
    for (var i = 0; i < 4; i++) {
      await g.failed(where);
    }
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(await fails(), isEmpty);
    await g.failed(where);
    for (var i = 0; i < 50 && (await fails()).isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(await fails(), [5]);
    await g.succeeded();
  });
}
