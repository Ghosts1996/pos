import 'dart:convert';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

/// Открытые ключи сервера (GET /kassaLeaseKey): ими касса проверяет подпись
/// аренды. Закрытого ключа в приложении и в репозитории нет. Список пуст —
/// аренда без подписи, по прежним правилам.
const List<String> kLeaseKeys = [
  '0468ea3e692303c18db8dc221b8a4017948b46486cde26b16094e8b39357445219903aff66247c6186876159a0a21d52b743fd701cc55d461974606cd39202f7bc',
];

/// Аренда без связи, подписанная сервером (saas-gateway/kassa-lease.js):
/// до какого момента этой кассе можно работать без интернета. Поправить дату
/// в памяти устройства нельзя — подпись не сойдётся.
class SignedLease {
  final String tenantId, uid;

  /// Когда выдана, до какого момента оплачено и до какого действует (UTC).
  final DateTime at, until;
  final DateTime? paidUntil;

  const SignedLease({required this.tenantId, required this.uid, required this.at, required this.until, this.paidUntil});

  /// Разобрать и проверить; null — подпись чужая, испорчена или аренда не
  /// этой кассы.
  static SignedLease? parse(String? token, {required String tenantId, String uid = '', List<String> keys = kLeaseKeys}) {
    try {
      final parts = (token ?? '').split('.');
      if (parts.length != 2) return null;
      final body = base64.decode(parts[0]), sig = base64.decode(parts[1]);
      if (!keys.any((k) => _verify(k, body, sig))) return null;
      final m = jsonDecode(utf8.decode(body)) as Map<String, dynamic>;
      if (m['v'] != 1 || m['t'] != tenantId || (uid.isNotEmpty && m['u'] != uid)) return null;
      DateTime t(Object? v) => DateTime.fromMillisecondsSinceEpoch((v as num).toInt(), isUtc: true);
      final paid = (m['paid'] as num?)?.toInt() ?? 0;
      return SignedLease(
          tenantId: tenantId, uid: '${m['u']}', at: t(m['at']), until: t(m['until']), paidUntil: paid > 0 ? t(paid) : null);
    } catch (_) {
      return null;
    }
  }

  static bool _verify(String keyHex, Uint8List body, Uint8List sig) {
    if (sig.length != 64) return false;
    final curve = ECCurve_secp256r1();
    final point = curve.curve.decodePoint([
      for (var i = 0; i + 1 < keyHex.length; i += 2) int.parse(keyHex.substring(i, i + 2), radix: 16),
    ]);
    BigInt n(Uint8List b) => b.fold(BigInt.zero, (a, x) => (a << 8) | BigInt.from(x));
    final v = ECDSASigner(SHA256Digest())..init(false, PublicKeyParameter<ECPublicKey>(ECPublicKey(point, curve)));
    return v.verifySignature(body, ECSignature(n(sig.sublist(0, 32)), n(sig.sublist(32))));
  }
}
