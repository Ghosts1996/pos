import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as c;
import 'package:pointycastle/export.dart';

/// Шифрование для камер TP-Link Tapo (только SaaS): вход в камеру и
/// расшифровка записи с её карты памяти. Свой протокол TP-Link не публикует —
/// шаги сверены с открытым клиентом pytapo (вход encrypt_type 3, вход TPAP
/// на SPAKE2+ у новых прошивок, поток записи на порту 8800). Видео нигде,
/// кроме этой кассы, не расшифровывается и через серверы ZalPOS не идёт.

Uint8List _u8(List<int> b) => b is Uint8List ? b : Uint8List.fromList(b);
Uint8List utf8b(String s) => _u8(utf8.encode(s));

String md5Hex(String s) => c.md5.convert(utf8.encode(s)).toString();
String md5HexUpper(String s) => md5Hex(s).toUpperCase();
String sha256HexUpper(String s) => c.sha256.convert(utf8.encode(s)).toString().toUpperCase();
Uint8List md5Bytes(List<int> b) => _u8(c.md5.convert(b).bytes);
Uint8List sha256Bytes(List<int> b) => _u8(c.sha256.convert(b).bytes);
Uint8List hmacSha256(List<int> key, List<int> data) => _u8(c.Hmac(c.sha256, key).convert(data).bytes);

/// Случайная строка из [n] байт в шестнадцатеричном виде (как generate_nonce).
String randomHex(int n, [Random? rnd]) {
  final r = rnd ?? Random.secure();
  return List.generate(n, (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
}

Uint8List randomBytes(int n, [Random? rnd]) {
  final r = rnd ?? Random.secure();
  return Uint8List.fromList(List.generate(n, (_) => r.nextInt(256)));
}

// ------------------------------------------------------------------ AES

Uint8List aesCbcEncrypt(Uint8List key, Uint8List iv, Uint8List plain) {
  final cipher = PaddedBlockCipherImpl(PKCS7Padding(), CBCBlockCipher(AESEngine()))
    ..init(true, PaddedBlockCipherParameters(ParametersWithIV(KeyParameter(key), iv), null));
  return cipher.process(plain);
}

/// Бросает [ArgumentError], если ключ не тот (испорчено выравнивание).
Uint8List aesCbcDecrypt(Uint8List key, Uint8List iv, Uint8List data) {
  final cipher = PaddedBlockCipherImpl(PKCS7Padding(), CBCBlockCipher(AESEngine()))
    ..init(false, PaddedBlockCipherParameters(ParametersWithIV(KeyParameter(key), iv), null));
  return cipher.process(data);
}

/// AES-128-CCM, метка 16 байт (вход TPAP): шифр + метка в конце.
Uint8List aesCcmEncrypt(Uint8List key, Uint8List nonce, Uint8List plain) {
  final cipher = CCMBlockCipher(AESEngine())..init(true, AEADParameters(KeyParameter(key), 128, nonce, Uint8List(0)));
  return cipher.process(plain);
}

/// Бросает исключение, если метка не сошлась.
Uint8List aesCcmDecrypt(Uint8List key, Uint8List nonce, Uint8List cipherAndTag) {
  final cipher = CCMBlockCipher(AESEngine())..init(false, AEADParameters(KeyParameter(key), 128, nonce, Uint8List(0)));
  return cipher.process(cipherAndTag);
}

// ------------------------------------------------------------------ KDF

Uint8List hkdfSha256(List<int> ikm, List<int>? salt, List<int> info, int length) {
  final prk = hmacSha256(salt ?? Uint8List(32), ikm);
  final out = BytesBuilder();
  var t = <int>[];
  var i = 1;
  while (out.length < length) {
    t = hmacSha256(prk, [...t, ...info, i]);
    out.add(t);
    i++;
  }
  return Uint8List.sublistView(out.toBytes(), 0, length);
}

Uint8List pbkdf2Sha256(List<int> password, List<int> salt, int iterations, int length) {
  final d = PBKDF2KeyDerivator(HMac(SHA256Digest(), 64))..init(Pbkdf2Parameters(_u8(salt), iterations, length));
  return d.process(_u8(password));
}

// ------------------------------------------------------------------ SHA-256-crypt

const _crypt64 = './0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz';
const _cryptOrder = [
  [0, 10, 20], [21, 1, 11], [12, 22, 2], [3, 13, 23], [24, 4, 14],
  [15, 25, 5], [6, 16, 26], [27, 7, 17], [18, 28, 8], [9, 19, 29],
];

String _to64(int v, int n) {
  final b = StringBuffer();
  for (var i = 0; i < n; i++) {
    b.write(_crypt64[v & 0x3f]);
    v >>= 6;
  }
  return b.toString();
}

List<int> _repeat(List<int> d, int len) {
  final out = <int>[];
  while (out.length < len) {
    out.addAll(d);
  }
  return out.sublist(0, len);
}

/// SHA-256-crypt («$5$», Drepper) — так новая прошивка просит пароль
/// (password_shadow, passwd_id 5).
String sha256Crypt(String key, String prefix) {
  var rest = prefix.startsWith(r'$5$') ? prefix.substring(3) : prefix;
  var rounds = 5000;
  var explicit = false;
  if (rest.startsWith('rounds=')) {
    final cut = rest.indexOf(r'$');
    if (cut > 0 && cut < rest.length - 1) {
      rounds = (int.tryParse(rest.substring(7, cut)) ?? 5000).clamp(1000, 999999999);
      rest = rest.substring(cut + 1);
      explicit = true;
    }
  }
  final end = rest.indexOf(r'$');
  final saltLen = min(end > 0 ? end : rest.length, 16);
  final salt = rest.substring(0, saltLen);
  final k = utf8.encode(key), s = utf8.encode(salt);

  final b = sha256Bytes([...k, ...s, ...k]);
  final aIn = <int>[...k, ...s, ..._repeat(b, k.length)];
  var n = k.length;
  while (n > 0) {
    aIn.addAll((n & 1) != 0 ? b : k);
    n >>= 1;
  }
  final a = sha256Bytes(aIn);
  final p = _repeat(sha256Bytes([for (var i = 0; i < k.length; i++) ...k]), k.length);
  final sb = _repeat(sha256Bytes([for (var i = 0; i < 16 + a[0]; i++) ...s]), s.length);

  List<int> cc = a;
  for (var i = 0; i < rounds; i++) {
    final h = <int>[...((i & 1) != 0 ? p : cc)];
    if (i % 3 != 0) h.addAll(sb);
    if (i % 7 != 0) h.addAll(p);
    h.addAll((i & 1) != 0 ? cc : p);
    cc = sha256Bytes(h);
  }
  final enc = StringBuffer();
  for (final o in _cryptOrder) {
    enc.write(_to64((cc[o[0]] << 16) | (cc[o[1]] << 8) | cc[o[2]], 4));
  }
  enc.write(_to64((cc[31] << 8) | cc[30], 3));
  return '\$5\$${explicit ? 'rounds=$rounds\$' : ''}$salt\$$enc';
}

/// Пароль в том виде, какой камера попросила в ответе pake_register.
String applyExtraCrypt(String passcode, Map<String, dynamic>? extra) {
  if (extra == null || extra.isEmpty) return passcode;
  final kind = (extra['type'] ?? '').toString().toLowerCase();
  final params = extra['params'] is Map ? Map<String, dynamic>.from(extra['params'] as Map) : const <String, dynamic>{};
  if (kind == 'password_shadow') {
    final id = int.tryParse('${params['passwd_id'] ?? 0}') ?? 0;
    if (id == 5) return sha256Crypt(passcode, '${params['passwd_prefix'] ?? ''}');
    if (id == 2) return c.sha1.convert(utf8.encode(passcode)).toString();
    throw StateError('Камера просит пароль в неизвестном виде (passwd_id $id)');
  }
  throw StateError('Камера просит пароль в неизвестном виде ($kind)');
}

// ------------------------------------------------------------------ P-256 / SPAKE2+

final _p = BigInt.parse('FFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFF', radix: 16);
final _a = _p - BigInt.from(3);
final _b = BigInt.parse('5AC635D8AA3A93E7B3EBBD55769886BC651D06B0CC53B0F63BCE3C3E27D2604B', radix: 16);
final _n = BigInt.parse('FFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551', radix: 16);
final _g = Pt(
  BigInt.parse('6B17D1F2E12C4247F8BCE6E563A440F277037D812DEB33A0F4A13945D898C296', radix: 16),
  BigInt.parse('4FE342E2FE1A7F9B8EE7EB4A7C0F9E162BCE33576B315ECECBB6406837BF51F5', radix: 16),
);

/// Точка кривой P-256 (null — бесконечность).
class Pt {
  final BigInt x, y;
  const Pt(this.x, this.y);
  @override
  bool operator ==(Object o) => o is Pt && o.x == x && o.y == y;
  @override
  int get hashCode => Object.hash(x, y);
}

BigInt _mod(BigInt v) => v % _p;
BigInt _inv(BigInt v) => _mod(v).modInverse(_p);

Pt? ptAdd(Pt? p1, Pt? p2) {
  if (p1 == null) return p2;
  if (p2 == null) return p1;
  if (p1.x == p2.x && _mod(p1.y + p2.y) == BigInt.zero) return null;
  final BigInt m;
  if (p1 == p2) {
    m = _mod((BigInt.from(3) * p1.x * p1.x + _a) * _inv(BigInt.two * p1.y));
  } else {
    m = _mod((p2.y - p1.y) * _inv(p2.x - p1.x));
  }
  final x3 = _mod(m * m - p1.x - p2.x);
  return Pt(x3, _mod(m * (p1.x - x3) - p1.y));
}

Pt? ptMul(BigInt k, Pt? p) {
  k = k % _n;
  Pt? result;
  var addend = p;
  while (k > BigInt.zero) {
    if (k.isOdd) result = ptAdd(result, addend);
    addend = ptAdd(addend, addend);
    k = k >> 1;
  }
  return result;
}

Pt? ptNeg(Pt? p) => p == null ? null : Pt(p.x, _mod(-p.y));

BigInt _bigOf(List<int> b) => b.fold(BigInt.zero, (a, x) => (a << 8) | BigInt.from(x));
Uint8List _bytes32(BigInt v) {
  final out = Uint8List(32);
  for (var i = 31; i >= 0; i--) {
    out[i] = (v & BigInt.from(0xff)).toInt();
    v = v >> 8;
  }
  return out;
}

Pt decodePoint(List<int> b) {
  if (b.isEmpty) throw const FormatException('пустая точка');
  if (b[0] == 4 && b.length >= 65) return Pt(_bigOf(b.sublist(1, 33)), _bigOf(b.sublist(33, 65)));
  if ((b[0] == 2 || b[0] == 3) && b.length >= 33) {
    final x = _bigOf(b.sublist(1, 33));
    var y = (x.modPow(BigInt.from(3), _p) + _a * x + _b) % _p;
    y = y.modPow((_p + BigInt.one) >> 2, _p);
    if ((y.isOdd ? 1 : 0) != (b[0] & 1)) y = _p - y;
    return Pt(x, y);
  }
  throw const FormatException('неизвестный вид точки');
}

Uint8List encodePoint(Pt p) => Uint8List.fromList([4, ..._bytes32(p.x), ..._bytes32(p.y)]);

final _mPoint = decodePoint(_hex('02886e2f97ace46e55ba9dd7242579f2993b64e16ef3dcab95afd497333d8fa12f'));
final _nPoint = decodePoint(_hex('03d8bbd6c639c62937b04d997f38c3770719c629d7014d49a24b4f98baa1292b49'));

Uint8List _hex(String h) => Uint8List.fromList([for (var i = 0; i < h.length; i += 2) int.parse(h.substring(i, i + 2), radix: 16)]);

List<int> _lenPrefixed(List<List<int>> chunks) {
  final out = <int>[];
  for (final ch in chunks) {
    final l = ByteData(8)..setUint64(0, ch.length, Endian.little);
    out
      ..addAll(l.buffer.asUint8List())
      ..addAll(ch);
  }
  return out;
}

/// Клиентская сторона одного обмена SPAKE2+ (pake_register → pake_share).
class Spake2pClient {
  late final Uint8List xb;
  late final Uint8List userConfirm;
  late final Uint8List sharedKey;
  late final Uint8List _kcb;

  Spake2pClient(Map<String, dynamic> res, String userRandomB64, String credential, BigInt randomScalar) {
    final devSalt = base64.decode('${res['dev_salt']}');
    final dk = pbkdf2Sha256(utf8.encode(credential), devSalt, int.parse('${res['iterations']}'), 80);
    final w0 = _bigOf(dk.sublist(0, 40)) % _n;
    final w1 = _bigOf(dk.sublist(40)) % _n;
    final y = decodePoint(base64.decode('${res['dev_share']}'));
    final x = randomScalar % (_n - BigInt.one) + BigInt.one;
    final bigX = ptAdd(ptMul(x, _g), ptMul(w0, _mPoint))!;
    final h = ptAdd(y, ptNeg(ptMul(w0, _nPoint)))!;
    xb = encodePoint(bigX);
    final yb = encodePoint(y);
    final context = sha256Bytes([
      ...utf8.encode('PAKE V1'),
      ...base64.decode(userRandomB64),
      ...base64.decode('${res['dev_random']}'),
    ]);
    final transcript = _lenPrefixed([
      context,
      const [],
      const [],
      encodePoint(_mPoint),
      encodePoint(_nPoint),
      xb,
      yb,
      encodePoint(ptMul(x, h)!),
      encodePoint(ptMul(w1, h)!),
      _bytes32(w0),
    ]);
    final ke = sha256Bytes(transcript);
    final conf = hkdfSha256(ke, null, utf8.encode('ConfirmationKeys'), 64);
    _kcb = Uint8List.sublistView(conf, 32);
    userConfirm = hmacSha256(conf.sublist(0, 32), yb);
    sharedKey = hkdfSha256(ke, null, utf8.encode('SharedKey'), 32);
  }

  bool deviceConfirmOk(List<int> devConfirm) {
    final want = hmacSha256(_kcb, xb);
    if (want.length != devConfirm.length) return false;
    var diff = 0;
    for (var i = 0; i < want.length; i++) {
      diff |= want[i] ^ devConfirm[i];
    }
    return diff == 0;
  }

  ({Uint8List key, Uint8List nonce}) sessionKeyAndNonce() => (
        key: Uint8List.sublistView(hkdfSha256(sharedKey, utf8.encode('tp-kdf-salt-aes128-key'), utf8.encode('tp-kdf-info-aes128-key'), 32), 0, 16),
        nonce: Uint8List.sublistView(hkdfSha256(sharedKey, utf8.encode('tp-kdf-salt-aes128-iv'), utf8.encode('tp-kdf-info-aes128-iv'), 32), 0, 12),
      );

  static BigInt randomScalar([Random? rnd]) => _bigOf(randomBytes(32, rnd));
}

// ------------------------------------------------------------------ поток записи (порт 8800)

/// Ключи потока записи: из заголовка Key-Exchange и пароля аккаунта Tapo.
class TapoStreamCipher {
  final Uint8List key;
  final Uint8List iv;
  TapoStreamCipher(this.key, this.iv);

  /// [hashUpperHex] — пароль аккаунта в виде MD5/SHA-256 заглавными.
  factory TapoStreamCipher.fromKeyExchange(String keyExchange, String hashUpperHex) {
    final kv = <String, String>{};
    for (final part in keyExchange.split(' ')) {
      final i = part.indexOf('=');
      if (i <= 0) continue;
      kv[part.substring(0, i).trim().replaceAll('"', '')] = part.substring(i + 1).trim().replaceAll('"', '');
    }
    final nonce = kv['nonce'];
    final user = kv['username'] ?? '';
    if (nonce == null || nonce.isEmpty) throw StateError('Камера не прислала ключ записи');
    if (user == 'none') throw StateError('В камере выключено шифрование записи — включите его в приложении Tapo');
    return TapoStreamCipher(
      md5Bytes(utf8.encode('$nonce:$hashUpperHex')),
      md5Bytes(utf8.encode('$user:$nonce')),
    );
  }

  Uint8List decrypt(Uint8List data) => aesCbcDecrypt(key, iv, data);
  Uint8List encrypt(Uint8List data) => aesCbcEncrypt(key, iv, data);
}
