import '../gateway_api.dart';

/// Айфон, который уже подключён к заведению.
class WebTwin {
  final String id, name, model;
  final DateTime? seenAt;
  const WebTwin({required this.id, required this.name, required this.model, this.seenAt});

  static Future<List<WebTwin>> load(String tenantId) async {
    final r = await GatewayApi.post('webDevices', {'tenantId': tenantId});
    return [
      for (final m in (r['devices'] as List? ?? const []).whereType<Map>())
        WebTwin(
          id: '${m['id']}',
          name: '${m['name'] ?? ''}',
          model: '${m['model'] ?? ''}',
          seenAt: (m['seenAt'] as num? ?? 0) > 0 ? DateTime.fromMillisecondsSinceEpoch((m['seenAt'] as num).toInt()) : null,
        ),
    ];
  }

  /// Эта касса — вместо прежней: место в тарифе и название переходят сюда.
  static Future<void> replace(String tenantId, String id) =>
      GatewayApi.post('webDeviceReplace', {'tenantId': tenantId, 'device': id});
}
