import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/services/tapo/tapo_crypto.dart';

// Шифрование Tapo сверено с эталоном (открытый клиент pytapo на Python и
// криптография Node.js): те же входные данные — те же байты.
String hx(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
Uint8List seq(int n, [int from = 0]) => Uint8List.fromList(List.generate(n, (i) => i + from));

void main() {
  test('SHA-256-crypt — как в эталоне Drepper и у камеры', () {
    expect(sha256Crypt('Hello world!', r'$5$saltstring'), r'$5$saltstring$5B8vYYiY.CVt1RlTTf8KbXBH3hsxY/GNooZaBBGWEc5');
    expect(sha256Crypt('Hello world!', r'$5$rounds=10000$saltstringsaltstring'), r'$5$rounds=10000$saltstringsaltst$3xv.VbSHBb41AL9AvLeujZkZRBAwqFMz2.opqey6IcA');
    expect(sha256Crypt('8D777F385D3DFEC8815D20F7496026DC', r'$5$Q0tMbo3qFkMzDVOs'), r'$5$Q0tMbo3qFkMzDVOs$JC.0IOK7QGtqI3RdFnwFu4wztSwluDoemNoCqC6NVRA');
  });

  test('HKDF и PBKDF2', () {
    expect(hx(hkdfSha256(utf8.encode('ikm-bytes'), null, utf8.encode('SharedKey'), 32)), 'b595dfa674f5327aaaed7f258d6b5e8d16672211397aa1f52b6e99e64cd7f29a');
    expect(hx(pbkdf2Sha256(utf8.encode('cred'), utf8.encode('salty'), 1000, 80)), '7cdd8d32cf7ff2f9e9017b7a5ebc7595da013a55b41e512bd1e74222c2262485a6108bb2ad7de3f0ccc21462adae3b159600d02df193ae74bc09954571e491d83be494133fad00c8e654f9fc82e96323');
  });

  test('SPAKE2+ (вход TPAP новых прошивок) — байт в байт', () {
    final c = Spake2pClient(
      {'dev_salt': 'MDEyMzQ1Njc4OWFiY2RlZg==', 'iterations': 1000, 'dev_share': 'BPnr5GQUfMEC2SMk0JnZJ8GlDkLVegihFv/sCimBnYxlcLr30SiIkCpqDB1nrdEDEjyFmrab+OlDHJOEkw1Lfu4=', 'dev_random': 'UlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlJSUlI='},
      'VVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVU=',
      'credential-x',
      BigInt.parse('C0FFEE1234567890', radix: 16),
    );
    expect(hx(c.xb), '04d19556575cf82ac18165b1e921eb45c8dc4f497b9bed976fd92a0becc33f5ee490bc1d766a19922ceb9daa9bd72c0fefd9ad6361e44f645961afb808e07a6111');
    expect(hx(c.userConfirm), 'a0efbba5c8d80a8b868108a3ec357a78cdd140f30b2e60a3f4c2370d8944d52e');
    expect(hx(c.sharedKey), '10bdcee63f032a8aea49515ebdf3bc56b1b990db8beaf5195a07e664040bd2b4');
    final s = c.sessionKeyAndNonce();
    expect(hx(s.key), '8f5da9a98e0f224f3189d6bd660cc6c1');
    expect(hx(s.nonce), '227b06aae65c4db7a5e3640f');
  });

  test('AES-CCM и AES-CBC', () {
    final ccm = aesCcmEncrypt(seq(16), seq(12), Uint8List.fromList(utf8.encode('{"method":"multipleRequest"}')));
    expect(hx(ccm), '48379e02a8e8abd55329eb8d7786f1e91c3a7c60ae75c25d3d136ee0688272242a8bb42f2bf7be36ee0a919e');
    expect(utf8.decode(aesCcmDecrypt(seq(16), seq(12), ccm)), '{"method":"multipleRequest"}');
    final cbc = aesCbcEncrypt(seq(16), seq(16, 16), Uint8List.fromList(utf8.encode('video-chunk-data-123')));
    expect(hx(cbc), '3578ec129f82edc061bb20faf95c1471e76443ad48339deefdd2a8da25a2292a');
    expect(utf8.decode(aesCbcDecrypt(seq(16), seq(16, 16), cbc)), 'video-chunk-data-123');
    final bad = Uint8List.fromList(ccm)..[0] ^= 1;
    expect(() => aesCcmDecrypt(seq(16), seq(12), bad), throwsA(anything));
  });

  test('ключ потока записи из Key-Exchange', () {
    final hashed = md5HexUpper('cloud-pass');
    final k = TapoStreamCipher.fromKeyExchange('username="admin" nonce="ABCDEF0123"', hashed);
    expect(k.key, md5Bytes(utf8.encode('ABCDEF0123:$hashed')));
    expect(k.iv, md5Bytes(utf8.encode('admin:ABCDEF0123')));
    expect(() => TapoStreamCipher.fromKeyExchange('username="none" nonce="x"', hashed), throwsStateError);
  });
}
