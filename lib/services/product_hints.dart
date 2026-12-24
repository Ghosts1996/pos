import '../models/inventory_models.dart';
import 'gateway_api.dart';

/// Что за товар с таким кодом, если на складе его ещё нет: название из
/// другой точки сети, из общей базы или из открытого справочника штрихкодов
/// (сервер, /productHint). Только подсказка — подтверждает человек.
class ProductHint {
  final String name;
  final String category;
  final InventoryUnit? unit;

  /// Сколько продукта в упаковке, в единицах [unit]; 0 — неизвестно.
  final double pack;

  /// Название штуки, а код — короба с ней.
  final bool box;

  const ProductHint({required this.name, this.category = '', this.unit, this.pack = 0, this.box = false});

  static ProductHint? fromMap(Object? v) {
    if (v is! Map) return null;
    final name = '${v['name'] ?? ''}'.trim();
    if (name.isEmpty) return null;
    return ProductHint(
      name: name,
      category: '${v['category'] ?? ''}'.trim(),
      unit: v['unit'] is String ? InventoryUnitX.fromName(v['unit'] as String) : null,
      pack: v['pack'] is num ? (v['pack'] as num).toDouble() : 0,
      box: v['box'] == true,
    );
  }
}

class ProductHints {
  ProductHints._();

  /// Запрос к серверу (тесты подменяют).
  static Future<Map<String, dynamic>> Function(String path, Map<String, dynamic> body, Duration timeout) gatewayPost =
      GatewayApi.post;

  static final Map<String, ProductHint?> _known = {};

  /// Подсказка по коду. Нет связи или сервер молчит — null: приёмка не ждёт.
  static Future<ProductHint?> find(String key) async {
    if (key.isEmpty) return null;
    if (_known.containsKey(key)) return _known[key];
    try {
      final r = await gatewayPost('productHint', {'codes': [key]}, const Duration(seconds: 4));
      final items = r['items'];
      final hint = items is Map ? ProductHint.fromMap(items[key]) : null;
      if (_known.length > 500) _known.clear();
      return _known[key] = hint;
    } catch (_) {
      return null;
    }
  }
}
