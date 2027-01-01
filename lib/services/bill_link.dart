import '../build_info.dart';
import 'app_scope.dart';
import 'gateway_api.dart';
import 'venue_service.dart';

/// QR на счёт стола (SaaS, saas-gateway/bill-pay.js): гость наводит камеру на
/// предчек или на экран официанта, видит свой счёт и платит весь или свою
/// часть. Сумма в QR не зашита: дозаказали — на странице уже новая.
class BillLink {
  const BillLink(this.url, this.reason);

  /// Адрес страницы счёта; null — платить по QR нельзя, [reason] — почему.
  final String? url;
  final String reason;

  /// Подключена ли онлайн-оплата: без неё сервер зря не спрашиваем.
  static bool get enabled => kSaasMode && (AppScope.isDemo || VenueService.instance.cached.onlinePayReady);

  static Future<BillLink> of(String sessionId, {Duration wait = const Duration(seconds: 12)}) async {
    if (!enabled) return const BillLink(null, 'Онлайн-оплата не подключена');
    try {
      final r = await ask({'sessionId': sessionId}, wait);
      final url = '${r['url'] ?? ''}';
      return r['ready'] == true && url.startsWith('https://') ? BillLink(url, '') : BillLink(null, '${r['reason'] ?? 'Счёт по QR сейчас не открыть'}');
    } on GatewayException catch (e) {
      return BillLink(null, e.message);
    } catch (_) {
      return const BillLink(null, 'Нет связи с сервером');
    }
  }

  /// Тесты подменяют сервер.
  static Future<Map<String, dynamic>> Function(Map<String, dynamic> body, Duration wait) ask =
      (body, wait) => GatewayApi.post('billLink', body, wait);
}
