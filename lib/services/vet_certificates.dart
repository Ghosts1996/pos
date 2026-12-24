import '../models/invoice_doc.dart';
import '../utils/invoice_match.dart';
import '../utils/stock_codes.dart';
import 'gateway_api.dart';

/// Ветеринарный сертификат «Меркурия», прочитанный по QR: строка прихода,
/// поставщик и погашен ли он уже.
class VetCertificate {
  final InvoiceLine line;
  final String supplier;
  final bool closed;
  const VetCertificate({required this.line, required this.supplier, required this.closed});

  factory VetCertificate.fromMap(String uuid, Map<String, dynamic> d) {
    final unit = '${d['unit'] ?? ''}';
    final gtin = stockKeyOf('${d['gtin'] ?? ''}');
    return VetCertificate(
      supplier: '${d['supplier'] ?? ''}',
      closed: d['closed'] == true,
      line: InvoiceLine(
        name: '${d['product'] ?? 'Продукция'}',
        qty: d['volume'] is num ? (d['volume'] as num).toDouble() : 0,
        unitLabel: unit,
        unit: unitFromLabel(unit),
        price: 0,
        expires: _date('${d['expires'] ?? ''}'),
        codes: gtin.length == 14 ? [gtin] : null,
        fixed: true,
        vet: uuid,
      ),
    );
  }

  /// «24.12.2026» или «12.2026» (срок до конца месяца).
  static DateTime? _date(String s) {
    final m = RegExp(r'^(?:(\d{1,2})\.)?(\d{1,2})\.(\d{4})').firstMatch(s);
    if (m == null) return null;
    final y = int.parse(m.group(3)!), mo = int.parse(m.group(2)!), d = m.group(1);
    if (mo < 1 || mo > 12) return null;
    return d == null ? DateTime(y, mo + 1, 0) : DateTime(y, mo, int.parse(d));
  }
}

/// «Меркурий» на кассе: сервер спрашивает Ветис.API доступом заведения
/// (кабинет → «Склад» → «Меркурий»), касса доступа не видит.
class VetCertificates {
  VetCertificates._();

  /// Запрос к серверу (тесты подменяют).
  static Future<Map<String, dynamic>> Function(String path, Map<String, dynamic> body, Duration timeout) gatewayPost =
      GatewayApi.post;

  /// Владелец разрешил гасить сертификаты с кассы (кабинет → «Меркурий»).
  static bool canClose = false;

  static Future<VetCertificate> load(String uuid) async {
    // «Меркурий» отвечает заявкой: обычно 5–15 секунд, изредка до минуты.
    final r = await gatewayPost('mercury', {'action': 'doc', 'uuid': uuid}, const Duration(seconds: 75));
    canClose = r['canAccept'] == true;
    if (r['doc'] is! Map) throw GatewayException('«Меркурий» не нашёл этот сертификат');
    return VetCertificate.fromMap(uuid, Map<String, dynamic>.from(r['doc'] as Map));
  }

  /// Погасить «принято полностью». Возвращает итог для кассира.
  static Future<String> close(List<String> uuids) async {
    final r = await gatewayPost('mercury', {'action': 'accept', 'uuids': uuids}, const Duration(seconds: 150));
    final done = (r['done'] as List?)?.length ?? 0;
    final failed = [for (final f in (r['failed'] as List? ?? const [])) if (f is Map) '${f['error'] ?? 'ошибка'}'];
    if (failed.isEmpty) return done == 1 ? 'Ветсертификат погашен.' : 'Ветсертификаты погашены: $done.';
    return 'Погашено: $done. Не погашено: ${failed.length} — ${failed.first}';
  }
}
