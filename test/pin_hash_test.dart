import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/utils/pin_hash.dart';

void main() {
  test('PIN-хэш: стабильный, зависит от заведения, совпадает с эталоном', () {
    final a = PinHash.hashSync('1234', 't1');
    expect(a, PinHash.hashSync('1234', 't1'));
    expect(a, isNot(PinHash.hashSync('1234', 't2')));
    expect(a, isNot(PinHash.hashSync('1235', 't1')));
    expect(a.length, 64);
    // Эталон — тот же расчёт в Node (crypto.pbkdf2Sync) и WebCrypto кабинета.
    expect(a, PIN_REF);
  });

  test('PIN-хэш с секретом заведения (pinHash2) совпадает с сервером и кабинетом', () {
    final pepper = 'ab' * 32;
    final h = PinHash.hashSync2('1234', 'tenantA', pepper);
    // Эталон — saas-gateway/test.pin-pepper.js (crypto.pbkdf2Sync).
    expect(h, PIN2_REF);
    expect(h, isNot(PinHash.hashSync2('1234', 'tenantA', 'cd' * 32)), reason: 'другой секрет — другой хеш');
    expect(h, isNot(PinHash.hashSync('1234', 'tenantA')));
  });

  test('поля PIN: без секрета — только старый хеш; с секретом — оба; после очистки — только новый', () async {
    PinHash.pepper = null;
    PinHash.v1Off = false;
    expect((await PinHash.fields('1234')).keys, ['pinHash']);
    PinHash.pepper = 'ab' * 32;
    expect((await PinHash.fields('1234')).keys.toSet(), {'pinHash', 'pinHash2'});
    PinHash.v1Off = true;
    expect((await PinHash.fields('1234')).keys, ['pinHash2']);
    PinHash.pepper = null;
    PinHash.v1Off = false;
  });
}

// ignore: constant_identifier_names
const PIN2_REF = '1e60c54c00add6eac0fd821d8912f5498d691840bdf8f4c9beffe4e2e27a6dd0';

// ignore: constant_identifier_names
const PIN_REF = '45063e30e69a4a2e0e87b3fd13cf0d947df466cbd6a9116d4d53fb7414163cea';
