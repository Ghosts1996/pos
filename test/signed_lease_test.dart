// Аренда без связи с подписью сервера: дату в памяти планшета не поправить.
// Образец подписан кодом сервера (saas-gateway/kassa-lease.js).
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/offline_lease.dart';
import 'package:hookah_pos/data/server_clock.dart';
import 'package:hookah_pos/data/signed_lease.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  final f = jsonDecode(File('test/fixtures/lease/signed.json').readAsStringSync()) as Map<String, dynamic>;
  final keys = ['${f['key']}'], short = '${f['short']}', year = '${f['year']}';
  final at = DateTime.utc(2026, 12, 1, 12);
  Duration d(int n) => Duration(days: n);

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ServerClock.reset();
  });
  tearDown(() => OfflineLease.debugSet());

  test('подпись: своя сходится; чужой ключ, исправленная дата, чужая касса — нет', () {
    final l = SignedLease.parse(short, tenantId: 't', uid: 'dev1', keys: keys)!;
    expect([l.at, l.paidUntil, l.until], [at, at.add(d(5)), at.add(d(8))]);
    expect(SignedLease.parse(short, tenantId: 'другое', keys: keys), isNull);
    expect(SignedLease.parse(short, tenantId: 't', uid: 'dev2', keys: keys), isNull);
    expect(SignedLease.parse(short, tenantId: 't', keys: const []), isNull);
    final m = jsonDecode(utf8.decode(base64.decode(short.split('.')[0]))) as Map<String, dynamic>;
    final forged = '${base64.encode(utf8.encode(jsonEncode({...m, 'until': (m['until'] as int) * 2})))}.${short.split('.')[1]}';
    expect(SignedLease.parse(forged, tenantId: 't', keys: keys), isNull);
    for (final junk in [null, '', '.', 'a.b', 'e30=.e30=', short.substring(5)]) {
      expect(SignedLease.parse(junk, tenantId: 't', keys: keys), isNull, reason: '$junk');
    }
  });

  test('касса закрывается по подписанной дате, что бы ни лежало в памяти устройства', () async {
    OfflineLease.debugSet(keys: keys, lastContact: DateTime.utc(2030), paidUntil: DateTime.utc(2040));
    expect(await OfflineLease.acceptSigned(short, uid: 'dev1'), isTrue);
    expect(OfflineLease.expiredReason(at.add(d(7))), isNull);
    expect(OfflineLease.warning(at.add(d(7))), contains('остановится'));
    expect(OfflineLease.expiredReason(at.add(d(9))), contains('Оплаченный срок закончился'));
    expect(await OfflineLease.acceptSigned(year), isTrue);
    expect(OfflineLease.expiredReason(at.add(d(9))), isNull);
    expect(OfflineLease.expiredReason(at.add(d(15))), contains('не была на связи'));
    expect(await OfflineLease.acceptSigned('подделка'), isFalse);
    expect(OfflineLease.signed!.until, at.add(d(14)), reason: 'прежняя аренда на месте');
  });

  test('часы назад раньше выдачи аренды не отмотать; связь есть — решает сервер', () async {
    OfflineLease.debugSet(keys: keys, maxSeen: DateTime.utc(2000));
    await OfflineLease.acceptSigned('${f['none']}');
    expect(OfflineLease.now().isBefore(at), isFalse);
    expect(OfflineLease.expiredReason(at.add(d(1))), isNotNull);
    ServerClock.sync(at.add(d(1)));
    expect(OfflineLease.expiredReason(at.add(d(1))), isNull);
  });

  test('аренда переживает перезапуск; испорченная — касса работает с запаса, а не закрывается сразу', () async {
    OfflineLease.debugSet(keys: keys);
    await OfflineLease.acceptSigned(year);
    await OfflineLease.load('t');
    expect(OfflineLease.signed!.until, at.add(d(14)));
    SharedPreferences.setMockInitialValues({'lease:t:signed': 'мусор'});
    await OfflineLease.load('t');
    expect(OfflineLease.signed, isNull);
    expect(OfflineLease.expiredReason(), isNull);
  });

  test('ключ в приложение ещё не вписан — прежние правила', () {
    OfflineLease.debugSet(keys: const [], lastContact: at, paidUntil: at.add(d(2)));
    expect(OfflineLease.expiredReason(at.add(d(4))), isNull);
    expect(OfflineLease.expiredReason(at.add(d(6))), isNotNull);
  });
}
